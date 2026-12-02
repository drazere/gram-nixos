# Carry the fuel gauge's coulomb count across reboots (kernel patch 0007).
#
# Without this the gauge restarts from an OCV-table estimate at every boot,
# and the voltage it reads then is skewed by load (reads low) or the charger
# (reads high): today's log showed 65->77 % and 70->61 % jumps across reboots.
# At shutdown, save charge_now and the RTC time; at boot, write it back if
# less than an hour passed (the RTC keeps counting while the phone is off).
# A power loss / crash leaves no saved state -> normal OCV start.
{ pkgs, ... }:

let
  qg = "/sys/class/power_supply/qcom_qg";
  rtc = "/sys/class/rtc/rtc0/since_epoch";
  state = "/var/lib/gram-battery/charge";
  maxAge = 3600;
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
    '';
    preStop = ''
      uah=$(cat ${qg}/charge_now 2>/dev/null) || exit 0
      echo "$uah $(cat ${rtc})" > ${state}.tmp && mv ${state}.tmp ${state}
      sync -f ${state}
      echo "saved $uah uAh"
    '';
  };
}
