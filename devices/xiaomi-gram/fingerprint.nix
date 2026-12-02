# Fingerprint bring-up (see docs/fingerprint.md): QSEE app loader module,
# its CLI, and the modem partition's TrustZone images at /run/firmware_mnt.
{ config, lib, pkgs, crossPkgs, ... }:

let
  qseecom-lite = crossPkgs.callPackage ./qseecom-lite {
    kernel = config.mobile.boot.stage-1.kernel.package;
  };
  qseecom-cli = pkgs.runCommandCC "qseecom-cli" { } ''
    mkdir -p $out/bin
    $CC -O2 -Wall -Werror -I${./qseecom-lite} -o $out/bin/qseecom-cli ${./qseecom-lite/qseecom-cli.c}
    # Native fpctzapp client (enrol / identify), replaces the Android HAL.
    $CC -O2 -Wall -Werror -I${./qseecom-lite} -o $out/bin/fpc-tool ${./qseecom-lite/fpc-tool.c}
  '';
in
{
  # Not autoloaded: bring-up only (modprobe qseecom_lite).
  boot.extraModulePackages = [ qseecom-lite ];
  environment.systemPackages = [ qseecom-cli ];
  system.build.qseecom-lite = qseecom-lite;
  system.build.qseecom-cli = qseecom-cli;

  # TrustZone app images (cmnlib, fpctzapp, goodixfp, ...) live in modem/image.
  fileSystems."/run/firmware_mnt" = {
    device = "/dev/disk/by-partlabel/modem";
    fsType = "vfat";
    options = [ "ro" "nofail" "noauto" "x-systemd.automount" "umask=0022" ];
  };
}
