# qseecom-lite: out-of-tree kernel module (QSEE app loader).
#
# The module is built against the same kernel source, patches and final
# .config as `kernel` (CONFIG_MODVERSIONS and module signing are off, so only
# vermagic has to match), with the same cross toolchain.
{ lib, stdenv, buildPackages, kernel }:

let
  modDir = kernel.modDirVersion;
  makeFlags = [
    "ARCH=arm64"
    "CROSS_COMPILE=${stdenv.cc.targetPrefix}"
    "CC=${stdenv.cc}/bin/${stdenv.cc.targetPrefix}cc"
    "HOSTCC=${buildPackages.stdenv.cc}/bin/${buildPackages.stdenv.cc.targetPrefix}cc"
    "O=$NIX_BUILD_TOP/kbuild"
  ];
in
stdenv.mkDerivation {
  pname = "qseecom-lite";
  version = "0.1-${modDir}";

  inherit (kernel) src patches;

  depsBuildBuild = [ buildPackages.stdenv.cc ];
  nativeBuildInputs = with buildPackages; [ bison flex bc perl openssl elfutils python3 kmod ];

  hardeningDisable = [ "all" ];
  dontStrip = true;

  configurePhase = ''
    runHook preConfigure
    patchShebangs scripts
    mkdir -p $NIX_BUILD_TOP/kbuild
    cp ${kernel}/build.config $NIX_BUILD_TOP/kbuild/.config
    make ${toString makeFlags} -j$NIX_BUILD_CORES olddefconfig modules_prepare
    cp ${kernel}/Module.symvers $NIX_BUILD_TOP/kbuild/
    runHook postConfigure
  '';

  buildPhase = ''
    runHook preBuild
    cp -r ${./.} $NIX_BUILD_TOP/qseecom-lite
    chmod -R u+w $NIX_BUILD_TOP/qseecom-lite
    make ${toString makeFlags} M=$NIX_BUILD_TOP/qseecom-lite modules
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    ko=$NIX_BUILD_TOP/qseecom-lite/qseecom_lite.ko
    vm=$(modinfo -F vermagic $ko)
    echo "vermagic: $vm"
    case "$vm" in "${modDir} "*) ;; *) echo "vermagic mismatch (want ${modDir})"; exit 1 ;; esac
    install -Dm644 $ko $out/lib/modules/${modDir}/extra/qseecom_lite.ko
    # nixpkgs' aggregateModules merges module signing certs (modules.cer +
    # <module>.ko.cer); signing is off here, so ship empty ones.
    touch $out/lib/modules/${modDir}/modules.cer $out/lib/modules/${modDir}/extra/qseecom_lite.ko.cer
    install -Dm644 $NIX_BUILD_TOP/qseecom-lite/qseecom_lite_uapi.h $out/include/qseecom_lite_uapi.h
    runHook postInstall
  '';

  meta.platforms = [ "aarch64-linux" ];
}
