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
  # + the build server, so it can push builds straight to the phone (scripts/deploy-direct).
  users.users.root.openssh.authorizedKeys.keyFiles = [ ./keys/divay.pub ./keys/nixos-server.pub ];

  services.xserver.desktopManager.phosh = {
    enable = true;
    inherit user;
    group = "users";
  };

  # On-screen keyboard: nixpkgs pairs phosh/phoc 0.54 with stevia 0.59, which
  # requires ext_data_control_manager_v1 that phoc 0.54 doesn't offer
  # ("Failed to find all Wayland globals, giving up"). Use the stevia release
  # that matches phosh 0.54.
  nixpkgs.overlays = [
    (final: prev: {
      stevia = prev.stevia.overrideAttrs (old: {
        version = "0.54.0";
        src = final.fetchgit {
          url = "https://gitlab.gnome.org/World/Phosh/stevia.git";
          rev = "65cc045db346c65a47bb02370e1f82e81a327291"; # v0.54.0
          hash = "sha256-eCM2PSn0sDnL7iDbgt6phQsGmdeBfkVjOkxt42WxyXo=";
        };
        # 0.54 predates the govarnam (transliteration) option nixpkgs passes.
        mesonFlags = builtins.filter (f: !(lib.hasPrefix "-Dgovarnam" f)) old.mesonFlags;
      });
    })
  ];

  networking.networkmanager.enable = true;
  # usb0 is configured statically (configuration.nix); keep NM off it.
  networking.networkmanager.unmanaged = [ "usb0" ];
  # Wi-Fi channel/power rules (cfg80211 asked for regulatory.db).
  hardware.wirelessRegulatoryDatabase = true;

  # App store on the phone: GNOME Software + Flatpak (Flathub).
  services.flatpak.enable = true;
  systemd.services.flathub-remote = {
    description = "Add the Flathub Flatpak remote";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    path = [ pkgs.flatpak ];
    script = ''
      flatpak remote-add --system --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
    '';
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      # No network yet (e.g. Wi-Fi not set up): keep retrying.
      Restart = "on-failure";
      RestartSec = "60";
    };
  };

  # programs.calls.enable = true;  # later, once the modem is brought up

  # Development: never suspend. A suspended phone drops off Wi-Fi/Tailscale,
  # which kept breaking SSH and deploys. Screen blanking/locking still works.
  # Revisit once suspend/resume (and wakeup on modem/USB) are tested.
  systemd.targets.sleep.enable = false;
  systemd.targets.suspend.enable = false;
  systemd.targets.hibernate.enable = false;
  systemd.targets.hybrid-sleep.enable = false;

  # Slimming (each of these pulled hundreds of MiB into the closure):
  services.orca.enable = false;                         # screen reader
  services.speechd.enable = false;                      # speech-dispatcher -> mbrola voices (645 MiB)
  services.gnome.gnome-online-accounts.enable = false;  # pulls webkitgtk
  documentation.nixos.enable = false;                   # NixOS manual + options docs
  hardware.sensor.iio.enable = true;

  environment.systemPackages = with pkgs; [
    gnome-console
    gnome-software
    # epiphany  # pulls webkitgtk (huge); add back later
  ];
}
