# Audio: ALSA UCM profile for the miatoll sound card ("Xiaomi-miatoll",
# long name "xiaomi-XiaomiRedmiNote9S{Huaxing,Tianma}-"), from
# sm7125-mainline/alsa-ucm-conf (same commit as postmarketOS'
# alsa-ucm-conf-qcom-sm7125). That repo is a full alsa-ucm-conf fork, so only
# the miatoll-specific files are taken and melded with nixpkgs' alsa-ucm-conf
# (which already has codecs/qcom-lpass/rx-macro).
#
# Speaker:    hw:0,0 MultiMedia1 -> TERT_MI2S_RX -> TI TAS2562 amp
# Headphones: hw:0,1 MultiMedia2 -> RX_CODEC_DMA_RX_0 -> WCD9375 (wcd937x)
# Mics:       hw:0,2 MultiMedia3 <- TX_CODEC_DMA_TX_3 (ADC1 / ADC2)
{ config, lib, pkgs, ... }:

let
  src = pkgs.fetchFromGitHub {
    owner = "sm7125-mainline";
    repo = "alsa-ucm-conf";
    rev = "059aa77e6ebc78f10f1d160fd9c4f07d50080912";
    hash = "sha256-bt8PsOWE9TGvtsdH15KPw+dpbbvvWtvfNFk+IDSGsWI=";
  };
  miatoll-ucm = pkgs.runCommand "alsa-ucm-conf-xiaomi-miatoll" { } ''
    u=$out/share/alsa/ucm2
    mkdir -p $u/Xiaomi $u/conf.d/sm8250 $u/codecs/wcd937x
    cp -r ${src}/ucm2/Xiaomi/miatoll $u/Xiaomi/
    cp -P ${src}/ucm2/conf.d/sm8250/Xiaomi-miatoll.conf \
          ${src}/ucm2/conf.d/sm8250/xiaomi-*.conf $u/conf.d/sm8250/
    cp ${src}/ucm2/codecs/wcd937x/HeadphoneEnableSeq.conf \
       ${src}/ucm2/codecs/wcd937x/HeadphoneDisableSeq.conf $u/codecs/wcd937x/
    # Voice call verb (q6voice, gram-nixos)
    chmod -R u+w $u/Xiaomi/miatoll
    cp ${./ucm/VoiceCall.conf} $u/Xiaomi/miatoll/VoiceCall.conf
    # Only when the q6voice controls exist (voice DT nodes present): a verb
    # whose controls are missing makes PipeWire drop UCM for the whole card.
    cat >> $u/Xiaomi/miatoll/miatoll.conf <<'EOF'

If.q6voice {
	Condition {
		Type ControlExists
		Control "name='TERT_MI2S_RX Voice Mixer VoiceMMode1'"
	}
	True {
		SectionUseCase."Voice Call" {
			File "/Xiaomi/miatoll/VoiceCall.conf"
			Comment "Phone call (q6voice)."
		}
	}
}
EOF
  '';

  # Holds the buffer-less q6voice PCM started (see voice-pcm-hold.c).
  voice-pcm-hold = pkgs.runCommandCC "voice-pcm-hold" { buildInputs = [ pkgs.alsa-lib ]; } ''
    mkdir -p $out/bin
    $CC -O2 -Wall -o $out/bin/voice-pcm-hold ${./voice-pcm-hold/voice-pcm-hold.c} -lasound
  '';
in
{
  mobile.quirks.audio.alsa-ucm-meld = true;
  environment.systemPackages = [ miatoll-ucm ];

  # Call audio (q6voice): the modem and the ADSP exchange voice directly, but
  # the kernel only starts the voice session while the VoiceMMode1 PCM is open
  # (postmarketOS' q6voiced does this for oFono; this is the ModemManager
  # equivalent). Event-driven on ModemManager's Call.StateChanged signal:
  # DIALING/RINGING_OUT/RINGING_IN/ACTIVE (1-4) -> "Voice Call" UCM profile +
  # hold the PCM open (the modem expects the voice path during call setup),
  # TERMINATED (7) -> close it, back to HiFi.
  systemd.services.gram-call-audio = {
    description = "Open the q6voice PCM during phone calls";
    wantedBy = [ "multi-user.target" ];
    after = [ "ModemManager.service" "sound.target" ];
    path = with pkgs; [ alsa-utils coreutils gnugrep gnused glib util-linux pulseaudio procps ];
    script = ''
      voice_dev() {
        for f in /proc/asound/card0/pcm*p/info; do
          grep -q "VoiceMMode1" "$f" && basename "$(dirname "$f")" | sed 's/pcm\([0-9]*\)p/\1/' && return
        done
      }
      as_user() { runuser -u divay -- env XDG_RUNTIME_DIR=/run/user/1000 "$@"; }
      # Profile names carry the device combination, e.g. "Voice Call (Earpiece, Mic1)".
      profile() {
        as_user pactl list cards | sed -n "s/^\t\t\($1[^:]*\): .*/\1/p" > /run/gram-call-profiles
        grep -m1 "$2" /run/gram-call-profiles || head -n1 /run/gram-call-profiles
      }
      HOLD=""
      start() {
        [ -n "$HOLD" ] && return
        dev=$(voice_dev); [ -n "$dev" ] || { echo "no VoiceMMode1 PCM"; return; }
        as_user pactl set-card-profile alsa_card.platform-sound "$(profile "Voice Call" Earpiece)" || echo "profile switch failed"
        ${voice-pcm-hold}/bin/voice-pcm-hold hw:0,$dev & HOLD=$!
        echo "call setup: holding voice PCM hw:0,$dev"
      }
      stop() {
        [ -n "$HOLD" ] || return
        kill $HOLD 2>/dev/null; wait $HOLD 2>/dev/null; HOLD=""
        as_user pactl set-card-profile alsa_card.platform-sound "$(profile HiFi Mic1)" || true
        echo "call ended: voice PCM closed"
      }
      trap 'stop; exit 0' TERM INT
      gdbus monitor --system --dest org.freedesktop.ModemManager1 | while read -r line; do
        case "$line" in
          *Call.StateChanged*)
            new=$(printf '%s' "$line" | sed -nE 's/.*StateChanged \((-?[0-9]+), (-?[0-9]+),.*/\2/p')
            case "$new" in
              1|2|3|4) start ;;
              7) stop ;;
            esac ;;
        esac
      done
    '';
    serviceConfig = {
      Restart = "always";
      RestartSec = 2;
    };
  };

  # The UCM BootSequence (amp gain, ASI1 channel select, codec gains) only runs
  # when ALSA initializes the card from UCM, which nothing does here: the
  # TAS2562 gain sat at 0/110 -> very quiet speaker. The UCM Speaker device has
  # no PlaybackVolume, so PipeWire uses software volume on top of this gain.
  systemd.services.gram-audio-boot = {
    description = "Apply miatoll UCM BootSequence mixer values";
    wantedBy = [ "multi-user.target" ];
    after = [ "sound.target" ];
    path = [ pkgs.alsa-utils pkgs.coreutils ];
    script = ''
      for i in $(seq 1 30); do
        amixer -c0 cget "name=Digital Volume Control" >/dev/null 2>&1 && break
        sleep 1
      done
      set_ctl() { amixer -q -c0 cset "name=$1" "$2" || echo "failed: $1"; }
      # values from ucm2/Xiaomi/miatoll/miatoll.conf BootSequence
      set_ctl "ASI1 Sel" LeftRightDiv2
      set_ctl "Digital Volume Control" 109  # 110 is outside the dB table (UCM note)
      # TAS2562 analog gain: chip default 16 (16.5 dB); +2 dB. Not maxed (28):
      # there is no speaker protection (Android's smart-amp algorithm on the
      # DSP) here.
      set_ctl "Amp Gain Volume" 20
      set_ctl "HPHL Volume" 2
      set_ctl "HPHR Volume" 2
      set_ctl "RX_RX0 Digital Volume" 84
      set_ctl "RX_RX1 Digital Volume" 84
      # Mic: TX macro decoder gain +18 dB (84 = 0 dB): speech peaked at about
      # -35 dBFS at 0 dB. ADC1 is PipeWire's source volume (CaptureMixerElem).
      set_ctl "TX_DEC0 Volume" 102
      set_ctl "ADC1 Volume" 12
      set_ctl "ADC2 Volume" 12
    '';
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
  };

  # Speaker DSP (stock MIUI gets its loudness from smart-amp processing on
  # the DSP, not from the amp gain): high-pass the bass the small speaker
  # can't reproduce, compress + make-up gain, then a -1 dB look-ahead
  # limiter so nothing clips. A WirePlumber smart filter, so it only sits in
  # front of the speaker sink; headphones stay untouched.
  services.pipewire.extraConfig.pipewire."60-speaker-dsp" = {
    "context.modules" = [{
      name = "libpipewire-module-filter-chain";
      args = {
        "node.description" = "Speaker";
        "media.name" = "Speaker DSP";
        "filter.graph" = {
          nodes = [
            { type = "builtin"; name = "hp"; label = "bq_highpass";
              control = { Freq = 200.0; Q = 0.707; }; }
            { type = "ladspa"; name = "comp"; label = "sc4m";
              plugin = "${pkgs.ladspaPlugins}/lib/ladspa/sc4m_1916.so";
              control = {
                "RMS/peak" = 0.3;
                "Attack time (ms)" = 5.0;
                "Release time (ms)" = 150.0;
                "Threshold level (dB)" = -20.0;
                "Ratio (1:n)" = 3.0;
                "Knee radius (dB)" = 6.0;
                "Makeup gain (dB)" = 9.0;
              }; }
            { type = "ladspa"; name = "lim"; label = "fastLookaheadLimiter";
              plugin = "${pkgs.ladspaPlugins}/lib/ladspa/fast_lookahead_limiter_1913.so";
              control = {
                "Input gain (dB)" = 0.0;
                "Limit (dB)" = -1.0;
                "Release time (s)" = 0.1;
              }; }
          ];
          links = [
            { output = "hp:Out"; input = "comp:Input"; }
            { output = "comp:Output"; input = "lim:Input 1"; }
          ];
          inputs = [ "hp:In" ];
          outputs = [ "lim:Output 1" ];
        };
        "capture.props" = {
          "node.name" = "speaker_dsp";
          "media.class" = "Audio/Sink";
          "audio.channels" = 1;
          "audio.position" = [ "MONO" ];
          "filter.smart" = true;
          "filter.smart.name" = "speaker-dsp";
          "filter.smart.target" = {
            "node.name" = "alsa_output.platform-sound.HiFi__Speaker__sink";
          };
        };
        "playback.props" = {
          "node.name" = "speaker_dsp_output";
          "node.passive" = true;
          "audio.channels" = 1;
          "audio.position" = [ "MONO" ];
        };
      };
    }];
  };

  # The "Voice Call" UCM verb gets a much higher ACP priority (4400) than HiFi
  # (843), so WirePlumber picked it at boot and media went nowhere. Pin HiFi;
  # gram-call-audio switches to Voice Call only during calls.
  services.pipewire.wireplumber.extraConfig."52-default-hifi" = {
    "monitor.alsa.rules" = [{
      matches = [ { "device.name" = "alsa_card.platform-sound"; } ];
      actions.update-props."device.profile" = "HiFi (Headphones, Mic1, Speaker)";
    }];
  };

  # Crackling on the Qualcomm q6asm path: PipeWire's default small periods
  # underrun. From postmarketOS soc-qcom 51-qcom.conf.
  services.pipewire.wireplumber.extraConfig."51-qcom" = {
    "monitor.alsa.rules" = [
      {
        matches = [
          { "node.name" = "~alsa_input.*"; }
          { "node.name" = "~alsa_output.*"; }
        ];
        actions.update-props = {
          "audio.format" = "S16LE";
          "audio.rate" = 48000;
          "api.alsa.period-size" = 4096;
          "api.alsa.period-num" = 6;
          "api.alsa.headroom" = 512;
        };
      }
    ];
  };
}
