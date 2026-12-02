# Carry the fuel gauge's coulomb count across reboots (kernel patch 0007).
#
# Without this the gauge restarts from an OCV-table estimate at every boot,
# and the voltage it reads then is skewed by load (reads low) or the charger
# (reads high): 65->77 % and 70->61 % jumps across reboots, and after a
# forced restart (hung resume, 2026-12-02) it came up at 100 % instead of 46 %.
#
# Save charge_now + RTC time at shutdown, before every suspend and every
# 5 minutes (so crashes and forced restarts are covered too); at boot, write
# it back if it is less than 12 h old (the RTC keeps counting while the phone
# is off; s2idle drains little, so an old count beats the OCV guess).
{ pkgs, ... }:

let
  qg = "/sys/class/power_supply/qcom_qg";
  rtc = "/sys/class/rtc/rtc0/since_epoch";
  state = "/var/lib/gram-battery/charge";
  maxAge = 12 * 3600;
  save = pkgs.writeShellScript "gram-battery-save" ''
    PATH=${pkgs.coreutils}/bin
    uah=$(cat ${qg}/charge_now 2>/dev/null) || exit 0
    mkdir -p /var/lib/gram-battery
    echo "$uah $(cat ${rtc})" > ${state}.tmp && mv ${state}.tmp ${state}
    sync -f ${state}
    echo "saved $uah uAh"
  '';
in
{
  systemd.services.gram-battery-charge = {
    description = "Save/restore the fuel gauge charge across reboots";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-modules-load.service" "local-fs.target" ];
    path = [ pkgs.coreutils ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      StateDirectory = "gram-battery";
      TimeoutStartSec = 60;
    };
    script = ''
      for i in $(seq 30); do [ -w ${qg}/charge_now ] && break; sleep 1; done
      [ -f ${state} ] || { echo "no saved charge"; exit 0; }
      read -r uah saved < ${state}
      rm -f ${state}
      now=$(cat ${rtc})
      age=$((now - saved))
      if [ "$age" -ge 0 ] && [ "$age" -lt ${toString maxAge} ]; then
        echo "$uah" > ${qg}/charge_now && echo "restored $uah uAh (saved $age s ago)"
      else
        echo "saved charge too old ($age s), using OCV estimate"
      fi
      ${save}
    '';
    preStop = "${save}";
  };

  # Periodic save (crash / forced-restart insurance).
  systemd.services.gram-battery-save = {
    description = "Save the fuel gauge charge";
    after = [ "gram-battery-charge.service" ];
    requisite = [ "gram-battery-charge.service" ];
    serviceConfig.Type = "oneshot";
    serviceConfig.ExecStart = "${save}";
  };
  systemd.timers.gram-battery-save = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnBootSec = "5min"; OnUnitActiveSec = "5min"; };
  };
  powerManagement.powerDownCommands = "${save} || true";
}
