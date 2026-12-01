# CPU power policy for the POCO M2 Pro (SM7125: cpu0-5 little @ 300 MHz-1.8 GHz,
# cpu6-7 big @ 652 MHz-2.3 GHz, qcom-cpufreq-hw, schedutil).
#
# Inspired by the EAS settings of the OnePlus 3 Octavi tree (init.oneplus3.rc,
# commit 9c83c17), translated to mainline:
#   - schedutil on both clusters; mainline has a single rate_limit_us knob
#     (their up/down_rate_limit_us) -> keep it short so clocks ramp quickly.
#   - schedtune boosts / cpu_boost input boost / msm_thermal / maple don't exist
#     in mainline (uclamp, thermal zones and mq-deadline/none replace them).
# Plus the requested screen-off policy: when the display is off, take cpu1-7
# offline and cap cpu0 low; bring everything back when it turns on.
{ config, lib, pkgs, ... }:

let
  script = pkgs.writeShellScript "gram-cpu-policy" ''
    set -u
    CPU=/sys/devices/system/cpu
    P0=$CPU/cpufreq/policy0
    GRACE=''${GRACE:-10}      # seconds the screen must stay off before parking cores
    INTERVAL=2

    log() { echo "gram-cpu-policy: $*"; }

    screen_on() {
      for c in /sys/class/drm/card*-DSI-*; do
        [ -r "$c/dpms" ] && [ "$(cat "$c/dpms")" = "Off" ] && return 1
      done
      for b in /sys/class/backlight/*; do
        [ -r "$b/brightness" ] || continue
        [ "$(cat "$b/brightness")" = "0" ] && return 1
        [ "$(cat "$b/bl_power" 2>/dev/null || echo 0)" != "0" ] && return 1
      done
      return 0
    }

    set_cpus_online() { # $1 = 0|1
      for c in $CPU/cpu[1-9]*; do
        [ -w "$c/online" ] && echo "$1" > "$c/online" 2>/dev/null
      done
    }

    tune_schedutil() {
      for p in $CPU/cpufreq/policy*; do
        [ -w "$p/scaling_governor" ] && echo schedutil > "$p/scaling_governor"
        [ -w "$p/schedutil/rate_limit_us" ] && echo 1000 > "$p/schedutil/rate_limit_us"
      done
    }

    # Low cap for cpu0 while the screen is off: 3rd-lowest available frequency.
    LOW=$(tr ' ' '\n' < $P0/scaling_available_frequencies | grep -v '^$' | sort -n | sed -n 3p)
    FULL=$(cat $P0/cpuinfo_max_freq)
    [ -n "$LOW" ] || LOW=$(cat $P0/cpuinfo_min_freq)

    awake() {
      set_cpus_online 1
      tune_schedutil
      for p in $CPU/cpufreq/policy*; do
        [ -w "$p/scaling_max_freq" ] && cat "$p/cpuinfo_max_freq" > "$p/scaling_max_freq"
        [ -w "$p/scaling_min_freq" ] && cat "$p/cpuinfo_min_freq" > "$p/scaling_min_freq"
      done
      log "screen on: all cores online, full range"
    }

    parked() {
      echo "$LOW" > $P0/scaling_max_freq
      set_cpus_online 0
      log "screen off: cpu0 only, max $LOW kHz"
    }

    # GPU (Adreno 618, devfreq simple_ondemand, 180-750 MHz): it runtime-
    # suspends (powers off) when idle, so screen-off needs nothing. With the
    # screen on, simple_ondemand jumps to 750 MHz readily; cap it on battery.
    GPU=$(ls -d /sys/class/devfreq/*.gpu 2>/dev/null | head -1)
    GPU_BATT_MAX=565000000
    gpu_state=""
    gpu_policy() {
      [ -n "$GPU" ] || return 0
      online=0
      for s in /sys/class/power_supply/*; do
        [ "$(cat "$s/type" 2>/dev/null)" = Battery ] && continue
        [ "$(cat "$s/online" 2>/dev/null)" = 1 ] && online=1
      done
      want=$([ "$online" = 1 ] && echo charger || echo battery)
      [ "$want" = "$gpu_state" ] && return 0
      if [ "$want" = charger ]; then
        max=$(tr ' ' '\n' < "$GPU/available_frequencies" | grep -v '^$' | sort -n | tail -1)
      else
        max=$GPU_BATT_MAX
      fi
      echo "$max" > "$GPU/max_freq" 2>/dev/null && log "gpu: $want, max $max Hz"
      gpu_state=$want
    }

    trap 'awake; exit 0' TERM INT
    awake
    state=on; off_since=0
    while :; do
      gpu_policy
      if screen_on; then
        off_since=0
        [ "$state" = on ] || { awake; state=on; }
      else
        now=$(cut -d. -f1 /proc/uptime)
        [ "$off_since" -gt 0 ] || off_since=$now
        if [ "$state" = on ] && [ $((now - off_since)) -ge "$GRACE" ]; then
          parked; state=off
        fi
      fi
      sleep "$INTERVAL"
    done
  '';
in
{
  systemd.services.gram-cpu-policy = {
    description = "CPU policy: full speed when the screen is on, one slow core when off";
    wantedBy = [ "multi-user.target" ];
    path = [ pkgs.coreutils pkgs.gnugrep pkgs.gnused ];
    serviceConfig = {
      ExecStart = script;
      Restart = "always";
      RestartSec = 5;
    };
  };
}
