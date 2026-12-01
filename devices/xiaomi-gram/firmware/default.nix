{ lib, runCommand, fetchFromGitHub }:

# Mirrors pmOS firmware-xiaomi-miatoll.
let
  src = fetchFromGitHub {
    owner = "sm7125-mainline";
    repo = "firmware-xiaomi-miatoll";
    rev = "a7073ad14a91a103d14effbc87a94e632e29011a";
    hash = "sha256-Zdg/HpGh+PA7fRz52KWHWOxo45Cmng2PWkBH/Smm3U0=";
  };
in
runCommand "xiaomi-gram-firmware" {
  inherit src;
  meta.license = lib.licenses.unfreeRedistributableFirmware;
} ''
  mkdir -p $out/lib
  cp -r $src/lib/firmware $out/lib/firmware

  # DSP-side files served to the ADSP by hexagonrpcd (sensor configs/registry,
  # audio calibration, DSP modules). hexagonrpcd also looks up "socinfo".
  mkdir -p $out/share
  cp -r $src/usr/share/qcom $out/share/qcom
  chmod -R u+w $out/share/qcom
  ln -s /sys/devices/soc0 $out/share/qcom/sm7125/Xiaomi/miatoll/socinfo
''
