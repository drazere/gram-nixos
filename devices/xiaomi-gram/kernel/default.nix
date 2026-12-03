{ mobile-nixos
, fetchFromGitHub
, buildPackages
, ...
}:

# Same kernel as postmarketOS linux-postmarketos-qcom-sm7125.
# config.aarch64 is pmOS' config-postmarketos-qcom-sm7125.aarch64 (built with clang there;
# we build with gcc, `make oldconfig` adapts it).
mobile-nixos.kernel-builder {
  version = "6.14.7";
  configfile = ./config.aarch64;

  src = fetchFromGitHub {
    owner = "sm7125-mainline";
    repo = "linux";
    rev = "sm7125-6.14.7-r2";
    hash = "sha256-xzWNvWg5S4nQRXPvJT8g/CArBzKtnnWbs+3trmPAX6s=";
  };

  patches = [
    # PM6150 charger: mainline qcom_smbx (+fixes) + SMB5 v4 + PM6150 data.
    # See docs/charging.md. Module is blacklisted until bring-up is done.
    ./patches/0001-power-supply-qcom-smbx-SMB5-and-PM6150.patch
    # Fuel gauge: OCV-table state of charge (battery profile in DT).
    ./patches/0002-power-supply-qcom-qg-ocv-table-soc.patch
    # Touchscreen: dead touch after screen-on (jiffies/ms bug, IRQ race), leaks.
    ./patches/0003-input-ft8756-fix-dead-touch-after-resume-and-leaks.patch
    # Mono mic backend (q6voice call uplink).
    ./patches/0004-asoc-sm8250-mono-tx-codec-dma.patch
    # Raw QSEECOM call export (fingerprint TrustZone app loader).
    ./patches/0005-firmware-qcom-scm-export-raw-qseecom-call.patch
    # Modem (glink) messages can wake s2idle (enabled per edge from userspace).
    ./patches/0006-rpmsg-glink-smem-wakeup-events.patch
    # Fuel gauge: charge_now read/write (carried across reboots, battery.nix).
    ./patches/0007-power-supply-qcom-qg-writable-charge-now.patch
    # Cameras: more sensor modes (register lists from the stock CamX sensor
    # modules, tools/camx/sensormodule.py) and real per-mode pixel rates.
    ./patches/0008-media-i2c-s5kgm2-4000x3000-mode-real-pixel-rate.patch
    ./patches/0009-media-i2c-ov16a1q-4608x3456-mode.patch
    # Sensor MCLK / CCI clocks need camss up (TITAN_TOP + NoC votes).
    ./patches/0010-media-camss-runtime-pm-links-for-sensors-and-cci.patch
  ]
  # Call audio: q6voice (CVS/CVP/MVM + voice DAI) from sdm670-mainline
  # sdm670-v6.14.5, plus LPASS codec DMA ports for this board.
  ++ (map (p: ./patches/q6voice + "/${p}") (builtins.attrNames (builtins.readDir ./patches/q6voice))) ++ [
  ];

  # drm/msm generates headers with python
  nativeBuildInputs = [ buildPackages.python3 ];

  isModular = true;
  # The builder installs modules but leaves no modules.dep, and NixOS'
  # aggregateModules skips depmod when the module tree is a single read-only
  # symlink -> modprobe finds nothing in stage-2 (no evdev = no input = no Phosh).
  postInstall = ''
    echo ":: Generating module dependency index"
    ${buildPackages.kmod}/bin/depmod -b $out -a 6.14.7
    test -s $out/lib/modules/6.14.7/modules.dep
    # For out-of-tree modules (qseecom-lite).
    cp -v $buildRoot/Module.symvers $out/
  '';
  # Uncompressed Image: required for the EFI stub / UKI.
  isCompressed = false;
}
