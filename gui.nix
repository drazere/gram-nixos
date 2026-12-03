# User + phone shell. Phosh (GNOME's mobile shell, default) or Plasma Mobile:
# set gram.gui.shell (option + Plasma Mobile bits in gui-plasma.nix).
# Based on mobile-nixos examples/phosh.
{ config, lib, pkgs, ... }:

let
  user = "divay";
  isPhosh = config.gram.gui.shell == "phosh";
in
{
  imports = [ ./gui-plasma.nix ];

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
    enable = isPhosh;
    inherit user;
    group = "users";
  };

  # On-screen keyboard: nixpkgs pairs phosh/phoc 0.54 with stevia 0.59, which
  # requires ext_data_control_manager_v1 that phoc 0.54 doesn't offer
  # ("Failed to find all Wayland globals, giving up"). Use the stevia release
  # that matches phosh 0.54.
  nixpkgs.overlays = [
    (final: prev: {
      # Alarms only ring while Clocks runs: keep it resident (patches/).
      gnome-clocks = prev.gnome-clocks.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [ ./patches/gnome-clocks-resident-alarms.patch ];
      });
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
  # nmap/zenmap without root: raw-socket capabilities on a wrapper, and tell
  # nmap to use them (it otherwise assumes it needs uid 0).
  security.wrappers.nmap = {
    owner = "root"; group = "root";
    capabilities = "cap_net_raw,cap_net_admin,cap_net_bind_service+eip";
    source = "${pkgs.nmap}/bin/nmap";
  };
  environment.variables.NMAP_PRIVILEGED = "1";

  # Battery thresholds from postmarketOS soc-qcom (UPower.conf): power off
  # cleanly at 3% instead of browning out.
  services.upower = {
    percentageLow = 10;
    percentageCritical = 5;
    percentageAction = 3;
    criticalPowerAction = "PowerOff";
  };

  services.flatpak.enable = true;
  systemd.services.flathub-remote = {
    description = "Add the Flathub Flatpak remote";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    path = [ pkgs.flatpak ];
    # Only needed once. At boot Wi-Fi usually isn't up yet, so retry quietly
    # for a few minutes instead of failing (and showing it on the boot log).
    script = ''
      flatpak remotes --system --columns=name | grep -qx flathub && exit 0
      for i in $(seq 1 60); do
        flatpak remote-add --system --if-not-exists flathub \
          https://dl.flathub.org/repo/flathub.flatpakrepo 2>/dev/null && exit 0
        sleep 5
      done
      echo "could not reach Flathub; will retry next boot"
    '';
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
  };

  # WirePlumber's camera monitors keep the camss subdevices open, which
  # holds the camera ISP power domains (titan_top/ife_0) and the camera
  # sensor/actuator rails on. Don't monitor cameras here; on gram a separate
  # camera-only instance runs only while Snapshot is open (devices/xiaomi-gram/camera.nix).
  services.pipewire.wireplumber.extraConfig."90-no-camera-monitor" = {
    "wireplumber.profiles" = {
      main = {
        "monitor.libcamera" = "disabled";
        "monitor.v4l2" = "disabled";
      };
    };
  };

  # Phone calls (GNOME Calls) and SMS/MMS (Chatty), via ModemManager.
  programs.calls.enable = isPhosh;
  # Chatty depends on olm (Matrix E2EE library) which nixpkgs marks insecure
  # (deprecated, known side-channel issues). Only Chatty's Matrix support
  # uses it; it's needed here for SMS/MMS. Don't add Matrix accounts to Chatty.
  nixpkgs.config.permittedInsecurePackages = [ "olm-3.2.16" ];

  # Suspend = s2idle (the only mode this kernel offers). Tested 2026-12-02:
  # RTC and power button wake it, Tailscale is back ~1 s after resume; the
  # sensor stack is detached around sleep (power-policy.nix). No hibernation
  # (no swap/resume device).
  systemd.targets.hibernate.enable = false;
  systemd.targets.hybrid-sleep.enable = false;
  systemd.sleep.settings.Sleep = {
    AllowHibernation = "no";
    AllowHybridSleep = "no";
    AllowSuspendThenHibernate = "no";
  };

  # Slimming (each of these pulled hundreds of MiB into the closure):
  services.orca.enable = false;                         # screen reader
  services.speechd.enable = false;                      # speech-dispatcher -> mbrola voices (645 MiB)
  services.gnome.gnome-online-accounts.enable = false;  # pulls webkitgtk
  documentation.nixos.enable = false;                   # NixOS manual + options docs
  hardware.sensor.iio.enable = true;

  # Browser. Touch: pixel-precise scrolling and pinch-zoom on Wayland.
  programs.firefox = {
    enable = true;
    preferences = {
      "apz.allow_zooming" = true;
      "apz.allow_double_tap_zooming" = true;
      "dom.w3c_touch_events.enabled" = 1;
      "browser.tabs.inTitlebar" = 1;
    };
  };

  # Start Clocks hidden at login so alarms ring even if it was never opened
  # (resident-alarms patch above; arming the RTC across suspend: suspend.nix).
  environment.etc."xdg/autostart/gram-clocks-alarms.desktop" = lib.mkIf isPhosh {
    text = ''
      [Desktop Entry]
      Type=Application
      Name=Clocks alarms
      Exec=${pkgs.gnome-clocks}/bin/gnome-clocks --gapplication-service
      NoDisplay=true
      X-GNOME-AutoRestart=true
    '';
  };

  # Backends the GNOME apps below need.
  services.gnome.evolution-data-server.enable = isPhosh;  # Calendar, Contacts
  services.geoclue2.enable = true;                     # Weather, Maps, Clocks
  services.gvfs.enable = true;                         # Files (trash, MTP, ...)

  environment.systemPackages = with pkgs; [
    alsa-utils   # amixer/aplay/speaker-test for audio debugging
    zenmap       # nmap + GUI
  ] ++ lib.optionals isPhosh [
    gnome-console
    gnome-software
    chatty       # SMS/MMS
    # Everyday apps (adaptive GNOME/libadwaita apps, fit the phone screen).
    gnome-control-center   # Settings (Wi-Fi, mobile network, sound, ...)
    phosh-mobile-settings  # Phosh-specific settings (OSK, lock screen, ...)
    gnome-contacts
    gnome-clocks           # alarms, timers, stopwatch
    gnome-calculator
    gnome-weather
    gnome-maps
    gnome-calendar
    nautilus               # Files
    gnome-text-editor
    loupe                  # Image viewer
    amberol                # Music player
  ];
}
