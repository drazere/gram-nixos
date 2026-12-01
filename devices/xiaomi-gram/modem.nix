# Modem DSP plumbing: needed for Wi-Fi (WCN3991's firmware runs on the modem
# DSP: wlanmdsp.mbn) and later for the cellular modem itself.
#
# Modelled on mobile-nixos' quirks/qualcomm/sdm845-modem.nix, adjusted for
# this phone + kernel 6.14:
#  - rmtfs serves the modem's filesystem from the real partitions
#    (modemst1/modemst2/fsg/fsc: IMEI, RF calibration) -> `-P`
#  - no userspace qrtr-ns / pd-mapper: kernel 6.14 has the QRTR name service
#    and the protection-domain mapper (CONFIG_QCOM_PD_MAPPER) built in
#  - tqftpserv hands firmware files to the DSPs; it can't read the zstd-
#    compressed firmware NixOS installs, so expose an uncompressed copy of this
#    phone's firmware where nixpkgs' tqftpserv looks for it.
{ config, lib, pkgs, ... }:

{
  environment.pathsToLink = [ "/share/uncompressed-firmware" ];
  environment.systemPackages = [
    (pkgs.runCommand "xiaomi-gram-uncompressed-firmware-share" { } ''
      mkdir -p $out/share
      ln -s ${config.mobile.device.firmware}/lib/firmware $out/share/uncompressed-firmware
    '')
  ];

  systemd.services.rmtfs = {
    description = "Qualcomm remote filesystem service (modem storage)";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      # -P: use partitions, -r: start the modem remoteproc once ready, -s: sync
      ExecStart = "${pkgs.rmtfs}/bin/rmtfs -P -r -s";
      Restart = "always";
      RestartSec = "1";
    };
  };

  systemd.services.tqftpserv = {
    description = "Qualcomm TFTP server for DSP firmware";
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      ExecStart = "${pkgs.tqftpserv}/bin/tqftpserv";
      Restart = "always";
      RestartSec = "1";
    };
  };
}
