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
  '';
in
{
  mobile.quirks.audio.alsa-ucm-meld = true;
  environment.systemPackages = [ miatoll-ucm ];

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
      set_ctl "Digital Volume Control" 109
      set_ctl "HPHL Volume" 2
      set_ctl "HPHR Volume" 2
      set_ctl "RX_RX0 Digital Volume" 84
      set_ctl "RX_RX1 Digital Volume" 84
      set_ctl "TX_DEC0 Volume" 84
      set_ctl "ADC1 Volume" 12
      set_ctl "ADC2 Volume" 12
    '';
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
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
