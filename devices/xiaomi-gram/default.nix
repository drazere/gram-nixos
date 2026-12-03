# Xiaomi POCO M2 Pro (gram). Hardware-wise a curtana (Redmi Note 9S / 9 Pro India).
#
# Boot chain (same as postmarketOS xiaomi-miatoll):
#   ABL -> boot partition: U-Boot (Android boot.img, picks DTB by cmdline match)
#       -> U-Boot EFI -> cache partition (FAT32 ESP) -> EFI/boot/bootaa64.efi (UKI)
#       -> rootfs on userdata (label NIXOS_SYSTEM)
#   dtbo must be erased. The kernel uses the DTB handed over by U-Boot.
{ config, lib, pkgs, crossPkgs, ... }:

{
  imports = [
    ./u-boot.nix
    ./modem.nix
    ./audio.nix
    ./sensors.nix
    ./fingerprint.nix
    ./battery.nix
    ./mac-address.nix
    ./camera.nix
  ];

  mobile.device.name = "xiaomi-gram";
  mobile.device.identity = {
    name = "POCO M2 Pro";
    manufacturer = "Xiaomi";
  };
  mobile.device.supportLevel = "unsupported";

  mobile.hardware = {
    # SM7125 is an SC7180 derivative; the upstream soc entry only sets aarch64.
    soc = "qualcomm-sc7180";
    ram = 1024 * 6;
    screen = {
      width = 1080;
      height = 2400;
    };
  };

  mobile.system.type = "uefi";

  mobile.boot.stage-1 = {
    compression = "xz";
    # Cross-built from x86_64 (see crossPkgs in flake.nix). The kernel builder
    # needs the system's structured kernel config, which mobile-nixos exposes
    # via an overlay on the *system* pkgs -> forward it into the cross set.
    kernel.package = (crossPkgs.extend (_: _: {
      inherit (pkgs) systemBuild-structuredConfig;
    })).callPackage ./kernel { };
    kernel.modular = true;
    # From pmOS modules-initfs (panel + touch + backlight).
    kernel.modules = [
      "nt36xxx-spi"
      "ft8756"
      "panel_ft8756_huaxing"
      "panel_nt36675_tianma"
      "qcom_wled"
    ];
    gui.waitForDevices.enable = true;
    # The dual-role DWC3 UDC registers late; without this, stage-1's gadget
    # setup sometimes finds no UDC -> never binds -> no usb0 (seen ~50% boots).
    tasks = [ ./stage-1/wait-for-udc-task.rb ];
  };

  mobile.device.firmware = pkgs.callPackage ./firmware { };
  hardware.firmware = [ config.mobile.device.firmware ];

  # Firmware needed while stage-1 is running: the built-in msm DRM driver and
  # touchscreen drivers request these at probe time (seen failing with -2).
  # Adreno 618 uses a630_sqe + a630_gmu; zap shader is device-signed.
  mobile.boot.stage-1.firmware = [
    (pkgs.runCommand "xiaomi-gram-initrd-firmware" { } ''
      fw=$out/lib/firmware
      mkdir -p $fw/qcom/sm7125/miatoll
      cp ${pkgs.linux-firmware}/lib/firmware/qcom/a630_sqe.fw $fw/qcom/
      cp ${pkgs.linux-firmware}/lib/firmware/qcom/a630_gmu.bin $fw/qcom/
      d=${config.mobile.device.firmware}/lib/firmware
      cp $d/qcom/sm7125/miatoll/a615_zap.mbn $fw/qcom/sm7125/miatoll/
      cp $d/focaltech_ts_fw_huaxing.bin $d/novatek_ts_tianma_fw.bin $fw/
    '')
  ];
  hardware.enableRedistributableFirmware = true;

  # UFS here has 4096-byte logical blocks. U-Boot's FAT driver overflows its
  # buffers (heap corruption -> crash in malloc) on a 512-byte-sector FAT.
  # FAT32 with 4K sectors needs >= 65525 clusters -> > 256 MiB; cache is 384 MiB.
  mobile.generatedFilesystems.boot = {
    sectorSize = 4096;
    blockSize = 4096;
    size = lib.mkForce (pkgs.image-builder.helpers.size.MiB 320);
  };

  mobile.usb.mode = "gadgetfs";
  mobile.usb.idVendor = lib.mkDefault "18D1";
  mobile.usb.idProduct = lib.mkDefault "D001";
  mobile.usb.gadgetfs.functions = {
    adb = "ffs.adb";
    mass_storage = "mass_storage.0";
    rndis = "rndis.usb0";
  };
}
