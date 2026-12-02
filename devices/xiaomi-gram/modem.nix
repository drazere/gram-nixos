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

  # --- Cellular: ModemManager over QMI/QRTR (built with qrtr in nixpkgs) ---
  networking.modemmanager.enable = true;
  # Start ModemManager at boot in its own right (it was only pulled in via
  # D-Bus activation, so nothing restarted it after a stop) and keep it up.
  systemd.services.ModemManager = {
    wantedBy = [ "multi-user.target" ];
    serviceConfig.Restart = "always";
    serviceConfig.RestartSec = 3;
  };

  # Qualcomm modems often don't provision the SIM application by themselves;
  # activate the primary GW provisioning session on the first present card
  # before ModemManager starts. From mobile-nixos quirks/qualcomm/sdm845-modem.nix.
  systemd.services.msm-modem-uim-selection = {
    description = "Select the SIM (UIM) provisioning session on the Qualcomm modem";
    before = [ "ModemManager.service" ];
    wantedBy = [ "ModemManager.service" ];
    after = [ "rmtfs.service" ];
    path = with pkgs; [ libqmi gawk gnugrep coreutils ];
    script = ''
      QMICLI_MODEM="qmicli --silent -pd qrtr://0"
      # Wait for the modem to answer on QRTR (it boots after rmtfs).
      for i in $(seq 1 30); do
        $QMICLI_MODEM --uim-get-card-status >/dev/null 2>&1 && break
        sleep 2
      done
      # The card can show up a few seconds after the modem answers.
      for i in $(seq 1 15); do
        QMI_CARDS=$($QMICLI_MODEM --uim-get-card-status)
        printf "%s" "$QMI_CARDS" | grep -q "Card state: 'present'" && break
        sleep 2
      done
      if ! printf "%s" "$QMI_CARDS" | grep -Fq "Primary GW:   session doesn't exist"
      then
          $QMICLI_MODEM --uim-change-provisioning-session='activate=no,session-type=primary-gw-provisioning' > /dev/null
      fi
      if ! printf "%s" "$QMI_CARDS" | grep -q "Card state: 'present'"; then
        echo "no SIM card present; nothing to provision"; exit 0
      fi
      FIRST_PRESENT_SLOT=$(printf "%s" "$QMI_CARDS" | grep "Card state: 'present'" -m1 -B1 | head -n1 | cut -c7-7)
      FIRST_PRESENT_AID=$(printf "%s" "$QMI_CARDS" | grep "usim (2)" -m1 -A3 | tail -n1 | awk '{print $1}')
      $QMICLI_MODEM --uim-change-provisioning-session="slot=$FIRST_PRESENT_SLOT,activate=yes,session-type=primary-gw-provisioning,aid=$FIRST_PRESENT_AID" > /dev/null
    '';
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
  };
}
