# Things that must keep working when the phone suspends (s2idle):
#
#  - Alarms: GNOME Clocks never programs a hardware wakeup. Before each
#    suspend, arm the PMIC RTC for the earliest active Clocks alarm (its
#    `ring_time`, which includes snoozes) a little early, so the phone is
#    awake when Clocks rings it. Clocks itself is kept resident (gui.nix).
#  - Calls/SMS: incoming-call indications arrive from the modem over glink.
#    Kernel patch 0006 lets that IRQ wake the system, per edge via
#    power/wakeup. NOT enabled: the modem edge carries traffic constantly
#    (even without a SIM) and every message aborts suspend (2026-12-02: 14
#    wake events within 1 s, 0 successful suspends; with it off, a 16 s RTC
#    sleep works). Calls during suspend need a filter on what wakes (only
#    voice/SMS indications) before this can be turned on: gram.suspend.modemWake.
{ config, lib, pkgs, ... }:

let
  user = "divay";
  # Seconds before the alarm to wake (resume + Clocks' 1 s tick + margin).
  alarmLead = 45;

  # The PMIC RTC can't be set (TZ owns it) and runs ~50 years behind system
  # time, so wakealarm values are RTC seconds: convert via the current offset.
  armAlarm = pkgs.writeShellScript "gram-arm-alarm" ''
    set -u
    PATH=${lib.makeBinPath [ pkgs.coreutils pkgs.gnugrep pkgs.gnused pkgs.dconf pkgs.util-linux ]}
    RTC=/sys/class/rtc/rtc0/wakealarm
    OURS=/run/gram-arm-alarm
    now=$(date +%s); off=$((now - $(cat /sys/class/rtc/rtc0/since_epoch)))
    # Keep a wake time someone else set (rtcwake, systemd); drop only our own.
    cur=$(cat $RTC); mine=$(cat $OURS 2>/dev/null || true)
    other=""
    [ -n "$cur" ] && [ "$cur" != "$mine" ] && other=$((cur + off))
    echo 0 > $RTC; rm -f $OURS
    raw=$(runuser -u ${user} -- env HOME=/home/${user} XDG_RUNTIME_DIR=/run/user/$(id -u ${user}) dconf read /org/gnome/clocks/alarms 2>/dev/null || true)
    next=""
    for t in $(printf '%s' "$raw" | grep -o "'ring_time': <'[^']*'>" | sed "s/.*<'\(.*\)'>/\1/"); do
      s=$(date -d "$t" +%s 2>/dev/null) || continue
      [ "$s" -gt "$now" ] || continue
      if [ -z "$next" ] || [ "$s" -lt "$next" ]; then next=$s; fi
    done
    wake=""
    if [ -n "$next" ]; then
      wake=$((next - ${toString alarmLead}))
      [ "$wake" -gt $((now + 5)) ] || wake=$((now + 5))
    fi
    if [ -n "$other" ] && { [ -z "$wake" ] || [ "$other" -le "$wake" ]; }; then
      [ "$other" -gt "$now" ] && echo $((other - off)) > $RTC
      echo "gram-arm-alarm: keeping existing RTC wake $(date -d @$other)"
    elif [ -n "$wake" ]; then
      echo $((wake - off)) > $RTC && echo $((wake - off)) > $OURS
      echo "gram-arm-alarm: next alarm $(date -d @$next), RTC wake at $(date -d @$wake)"
    else
      echo "gram-arm-alarm: no active alarm"
    fi
  '';

  modemWake = pkgs.writeShellScript "gram-modem-wake" ''
    state=${if config.gram.suspend.modemWake then "enabled" else "disabled"}
    for e in /sys/devices/platform/soc@0/4080000.remoteproc/remoteproc/remoteproc*/4080000.remoteproc:glink-edge; do
      [ -w "$e/power/wakeup" ] && echo $state > "$e/power/wakeup" && echo "gram-modem-wake: $state"
    done
  '';
in
{
  options.gram.suspend.modemWake = lib.mkEnableOption "modem (glink) messages waking the phone from suspend";

  config.powerManagement.powerDownCommands = lib.mkAfter ''
    ${armAlarm} || true
    ${modemWake} || true
  '';
}
