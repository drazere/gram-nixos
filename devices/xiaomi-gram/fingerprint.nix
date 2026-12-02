# Fingerprint (see docs/fingerprint.md): QSEE app loader module + CLIs, and
# fpc-fprintd, an fprintd-compatible service for the FPC TrustZone sensor
# that also unlocks Phosh (which has no fingerprint support of its own).
{ config, lib, pkgs, crossPkgs, ... }:

let
  qseecom-lite = crossPkgs.callPackage ./qseecom-lite {
    kernel = config.mobile.boot.stage-1.kernel.package;
  };
  src = ./qseecom-lite;
  qseecom-cli = pkgs.runCommandCC "qseecom-cli" { buildInputs = [ pkgs.systemd ]; } ''
    mkdir -p $out/bin
    $CC -O2 -Wall -Werror -I${src} -o $out/bin/qseecom-cli ${src}/qseecom-cli.c
    # Native fpctzapp client (enrol / identify), replaces the Android HAL.
    $CC -O2 -Wall -Werror -I${src} -o $out/bin/fpc-tool ${src}/fpc-tool.c
    # The same, as a daemon speaking fprintd's D-Bus API.
    $CC -O2 -Wall -Werror -Wno-unused-function -I${src} -o $out/bin/fpc-fprintd \
      ${src}/fpc-fprintd.c -lsystemd -lpthread
  '';
in
{
  boot.extraModulePackages = [ qseecom-lite ];
  boot.kernelModules = [ "qseecom_lite" ];
  system.build.qseecom-lite = qseecom-lite;
  system.build.qseecom-cli = qseecom-cli;

  # fprintd's CLI tools (fprintd-enroll/-verify/-list/-delete) as clients of
  # fpc-fprintd. services.fprintd stays off: fpc-fprintd owns the bus name.
  environment.systemPackages = [ qseecom-cli pkgs.fprintd ];

  systemd.services.fpc-fprintd = {
    description = "Fingerprint service (FPC TrustZone sensor, fprintd API)";
    wantedBy = [ "multi-user.target" ];
    after = [ "dbus.service" "systemd-logind.service" "systemd-modules-load.service" ];
    unitConfig.RequiresMountsFor = [ "/run/firmware_mnt" "/var/lib/fpc" ];
    # runuser + fbcli: haptic feedback per touch.
    path = [ pkgs.kmod pkgs.util-linux pkgs.feedbackd pkgs.coreutils ];
    serviceConfig = {
      ExecStart = "${qseecom-cli}/bin/fpc-fprintd";
      Restart = "on-failure";
      RestartSec = 3;
      StateDirectory = "fpc";
      StateDirectoryMode = "0700";
    };
  };

  services.dbus.packages = [
    (pkgs.writeTextDir "share/dbus-1/system.d/fpc-fprintd.conf" ''
      <!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-BUS Bus Configuration 1.0//EN"
        "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
      <busconfig>
        <policy user="root">
          <allow own="net.reactivated.Fprint"/>
        </policy>
        <policy context="default">
          <allow send_destination="net.reactivated.Fprint"/>
        </policy>
      </busconfig>
    '')
  ];

  # TrustZone app images (cmnlib, fpctzapp, goodixfp, ...) live in modem/image.
  fileSystems."/run/firmware_mnt" = {
    device = "/dev/disk/by-partlabel/modem";
    fsType = "vfat";
    options = [ "ro" "nofail" "noauto" "x-systemd.automount" "umask=0022" ];
  };
}
