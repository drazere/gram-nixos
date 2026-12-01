# Sensors (light, proximity, accelerometer, magnetometer, ...) live behind the
# ADSP's sensor framework (SSC), not as plain Linux devices. Same stack as
# postmarketOS xiaomi-miatoll:
#   hexagonrpcd (serves the DSP its sensor config/registry over FastRPC)
#   -> libssc -> iio-sensor-proxy (built with ssc-support in nixpkgs)
#   -> GNOME/Phosh auto-brightness, auto-rotate, proximity.
{ config, lib, pkgs, ... }:

let
  fwRoot = "${config.mobile.device.firmware}/share/qcom/sm7125/Xiaomi/miatoll";
in
{
  hardware.sensor.iio.enable = true;

  # hexagonrpcd serves these files read-only by design (writes return
  # AEE_EUNSUPPORTED); its "Tried to open ... temp.json for writing" lines are
  # harmless.
  systemd.services.hexagonrpcd-adsp-sensorspd = {
    description = "FastRPC file server for the ADSP sensor PD (Qualcomm SSC sensors)";
    wantedBy = [ "multi-user.target" ];
    before = [ "iio-sensor-proxy.service" ];
    serviceConfig = {
      ExecStart = "${pkgs.hexagonrpc}/bin/hexagonrpcd -f /dev/fastrpc-adsp -d adsp -s -R ${fwRoot}";
      Restart = "always";
      RestartSec = 2;
    };
  };

  # iio-sensor-proxy's stock rules only enable ssc-light/ssc-compass; the
  # accelerometer (Bosch BMI160) and proximity (Sensortek STK3x3x) must be
  # enabled per device. Mount matrix from pmOS 81-libssc-xiaomi-miatoll.rules.
  services.udev.extraRules = ''
    SUBSYSTEM=="misc", KERNEL=="fastrpc-adsp*", ENV{IIO_SENSOR_PROXY_TYPE}+="ssc-accel ssc-proximity"
    SUBSYSTEM=="misc", KERNEL=="fastrpc-*", ENV{ACCEL_MOUNT_MATRIX}+="-1, 0, 0; 0, -1, 0; 0, 0, -1"
  '';
}
