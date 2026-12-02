# Things that must keep working when the phone suspends (s2idle):
#
#  - Alarms: GNOME Clocks never programs a hardware wakeup. Before each
#    suspend, arm the PMIC RTC for the earliest active Clocks alarm (its
#    `ring_time`, which includes snoozes) a little early, so the phone is
#    awake when Clocks rings it. Clocks itself is kept resident (gui.nix).
#  - Calls/SMS: incoming-call indications arrive from the modem over glink.
#    Kernel patch 0006 lets that IRQ wake the system; enable it for the modem
#    edge only (re-applied every suspend, the edge is re-created whenever
#    the modem restarts). The ADSP/CDSP edges stay non-waking.
{ config, lib, pkgs, ... }:

let
  user = "divay";
  # Seconds before the alarm to wake (resume + Clocks' 1 s tick + margin).
  alarmLead = 45;

  armAlarm = pkgs.writeShellScript "gram-arm-alarm" ''
    set -u
    PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.gnugrep pkgs.gnused pkgs.dconf pkgs.util-linux ]}
    RTC=/sys/class/rtc/rtc0/wakealarm
    echo 0 > $RTC
    raw=$(runuser -u ${user} -- env HOME=/home/${user} XDG_RUNTIME_DIR=/run/user/$(id -u ${user}) dconf read /org/gnome/clocks/alarms 2>/dev/null || true)
    now=$(date +%s); next=""
    for t in $(printf '%s' "$raw" | grep -o "'ring_time': <'[^']*'>" | sed "s/.*<'\(.*\)'>/\1/"); do
      s=$(date -d "$t" +%s 2>/dev/null) || continue
      [ "$s" -gt "$now" ] || continue
      if [ -z "$next" ] || [ "$s" -lt "$next" ]; then next=$s; fi
    done
    if [ -n "$next" ]; then
      wake=$((next - ${toString alarmLead}))
      [ "$wake" -gt $((now + 5)) ] || wake=$((now + 5))
      echo "$wake" > $RTC
      echo "gram-arm-alarm: next alarm $(date -d @$next), RTC wake at $(date -d @$wake)"
    else
      echo "gram-arm-alarm: no active alarm"
    fi
  '';

  modemWake = pkgs.writeShellScript "gram-modem-wake" ''
    for e in /sys/devices/platform/soc@0/4080000.remoteproc/remoteproc/remoteproc*/4080000.remoteproc:glink-edge; do
      [ -w "$e/power/wakeup" ] && echo enabled > "$e/power/wakeup" && echo "gram-modem-wake: $e"
    done
  '';
in
{
  powerManagement.powerDownCommands = lib.mkAfter ''
    ${armAlarm} || true
    ${modemWake} || true
  '';
}
