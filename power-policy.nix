# CPU power policy for the POCO M2 Pro (SM7125: cpu0-5 little @ 300 MHz-1.8 GHz,
# cpu6-7 big @ 652 MHz-2.3 GHz, qcom-cpufreq-hw, schedutil).
#
# Inspired by the EAS settings of the OnePlus 3 Octavi tree (init.oneplus3.rc,
# commit 9c83c17), translated to mainline:
#   - schedutil on both clusters; mainline has a single rate_limit_us knob
#     (their up/down_rate_limit_us) -> keep it short so clocks ramp quickly.
#   - schedtune boosts / cpu_boost input boost / msm_thermal / maple don't exist
#     in mainline (uclamp, thermal zones and mq-deadline/none replace them).
# Screen on: uclamp.min boost for the UI (phoc/phosh), see ui_boost.
# Plus the requested screen-off policy: when the display is off, take cpu1-7
# offline and cap cpu0 low; bring everything back when it turns on. A/B test
# 2026-12-03, screen off: parked 438 mW vs all cores online under EAS 470 mW.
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

    # Screen-on UI boost (like Android's top-app boost): schedutil only ramps
    # after load shows up; a uclamp.min floor on the compositor (phoc) and
    # shell (phosh) gets touch/scroll frames out at once while apps and
    # background work stay on plain schedutil/EAS. Per task (uclampset):
    # phosh's cgroup has no cpu controller, and a task's min is only bounded
    # by its group's max.
    UI_MIN=256          # of 1024 (25 %)
    boosted=""
    ui_boost() { # $1 = uclamp.min
      for n in phoc phosh; do
        for pid in $(pidof $n); do uclampset -m "$1" -a -p "$pid" >/dev/null 2>&1; done
      done
    }

    parked() {
      echo "$LOW" > $P0/scaling_max_freq
      ui_boost 0; boosted=""
      set_cpus_online 0
      log "screen off: cpu0 only, max $LOW kHz"
    }

    # GPU (Adreno 618, devfreq simple_ondemand, 180-750 MHz): it runtime-
    # suspends (powers off) when idle, so screen-off needs nothing. msm's
    # simple_ondemand (upthreshold 50) jumps straight to max_freq whenever a
    # 50 ms window is >50 % busy, so max_freq is what heavy loads run at.
    # Measured 2026-12-03 (glmark2, whole-phone power, screen on):
    #   60 fps UI-like load: stays at 180 MHz (idle clamp), ~0.95 W whatever the cap
    #   full load  267: 1.28 W 377 fps | 355: 1.42 W 444 | 430: 1.44 W 465
    #              565: 1.78 W 519     | 650: 1.97 W 603 | 750: 1.96 W 646
    # OPP voltage levels: 430 = SVS_L1, 565 = NOM (same bus vote as 430),
    # 650/750 = NOM_L1 (650 is never worth it). 430 gives 90 % of 565's
    # throughput for 0.34 W less, so cap there on battery; 750 on the charger.
    GPU=$(ls -d /sys/class/devfreq/*.gpu 2>/dev/null | head -1)
    GPU_BATT_MAX=430000000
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
        pids=$(pidof phoc phosh)
        if [ "$pids" != "$boosted" ]; then
          ui_boost $UI_MIN; boosted=$pids; log "ui boost $UI_MIN: $pids"
        fi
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
    path = [ pkgs.coreutils pkgs.gnugrep pkgs.gnused pkgs.util-linux pkgs.procps ];
    serviceConfig = {
      ExecStart = script;
      Restart = "always";
      RestartSec = 5;
    };
  };

  # Battery log every 5 min: /var/log/gram/battery-YYYYMMDD.csv
  # (current_uA uses the power-supply sign: positive = charging).
  systemd.services.gram-battlog = {
    description = "Append one battery sample to /var/log/gram";
    path = [ pkgs.coreutils ];
    serviceConfig.Type = "oneshot";
    script = ''
      B=/sys/class/power_supply/qcom_qg; C=/sys/class/power_supply/pm6150-charger
      mkdir -p /var/log/gram; F=/var/log/gram/battery-$(date +%Y%m%d).csv
      [ -f $F ] || echo "time,uptime_s,capacity,voltage_uV,current_uA,status,charger_online,screen,cpus_online,cpu0_max_kHz,temp_dC" > $F
      scr=$(cat /sys/class/drm/card0-DSI-1/dpms 2>/dev/null)
      echo "$(date -Is),$(cut -d. -f1 /proc/uptime),$(cat $B/capacity),$(cat $B/voltage_now),$(cat $B/current_now),$(cat $B/status),$(cat $C/online),$scr,$(cat /sys/devices/system/cpu/online),$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq),$(cat $B/temp)" >> $F
    '';
  };
  systemd.timers.gram-battlog = {
    wantedBy = [ "timers.target" ];
    timerConfig = { OnBootSec = "1min"; OnUnitActiveSec = "5min"; };
  };

  # s2idle freezes userspace, including hexagonrpcd, which hosts the ADSP
  # sensor PD; the DSP then dies with "sns_sig_remote" and, after recovery,
  # crashes again whenever hexagonrpcd reattaches (and the sound card doesn't
  # re-probe). Detaching the sensor stack before sleep avoids all of it
  # (verified 2026-12-02: no crash, sensors and audio fine after resume).
  powerManagement.powerDownCommands = ''
    ${pkgs.systemd}/bin/systemctl stop iio-sensor-proxy.service hexagonrpcd-adsp-sensorspd.service
  '';
  # Wake faster: the screen-off policy left cpu0 capped low; lift the cap
  # first thing on resume. Cores 1-7 come back via the policy loop (2 s poll):
  # onlining them right at resume coincided with a GPU context loss / black
  # screen after a 15 min suspend (2026-12-02), so that stays out for now.
  powerManagement.resumeCommands = ''
    p=/sys/devices/system/cpu/cpufreq/policy0; cat $p/cpuinfo_max_freq > $p/scaling_max_freq
    ${pkgs.systemd}/bin/systemctl start hexagonrpcd-adsp-sensorspd.service iio-sensor-proxy.service
  '';
}
