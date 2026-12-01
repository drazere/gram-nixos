# User + Phosh (GNOME's mobile shell). Based on mobile-nixos examples/phosh.
{ config, lib, pkgs, ... }:

let
  user = "divay";
in
{
  users.users.${user} = {
    isNormalUser = true;
    # Phosh's lock screen unlocks with this; numeric is easiest on the keypad.
    # CHANGE IT on the device with `passwd`.
    initialPassword = "1234";
    extraGroups = [ "dialout" "feedbackd" "networkmanager" "video" "wheel" ];
    openssh.authorizedKeys.keyFiles = [ ./keys/divay.pub ];
  };
  # Same key for root while bringing the device up.
  users.users.root.openssh.authorizedKeys.keyFiles = [ ./keys/divay.pub ];

  services.xserver.desktopManager.phosh = {
    enable = true;
    inherit user;
    group = "users";
  };

  networking.networkmanager.enable = true;
  # usb0 is configured statically (configuration.nix); keep NM off it.
  networking.networkmanager.unmanaged = [ "usb0" ];

  # programs.calls.enable = true;  # later, once the modem is brought up
  hardware.sensor.iio.enable = true;

  environment.systemPackages = with pkgs; [
    gnome-console
    # epiphany  # pulls webkitgtk (huge); add back later
  ];
}
