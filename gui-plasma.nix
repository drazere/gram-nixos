# Plasma Mobile as an alternative to Phosh. Select with
#   gram.gui.shell = "plasma-mobile";
# (configuration.nix). nixpkgs has the packages but no module for the mobile
# session, so: Plasma 6 + the plasma-mobile session, SDDM autologin into it.
# Telephony (plasma-dialer / spacebar) sits on ModemManager like GNOME Calls,
# so call audio (gram-call-audio, devices/xiaomi-gram/audio.nix) carries over.
{ config, lib, pkgs, ... }:

let
  cfg = config.gram.gui;
  user = "divay";
  kde = pkgs.kdePackages;
in
{
  options.gram.gui.shell = lib.mkOption {
    type = lib.types.enum [ "phosh" "plasma-mobile" ];
    default = "phosh";
    description = "Phone shell to run.";
  };

  config = lib.mkIf (cfg.shell == "plasma-mobile") {
    services.desktopManager.plasma6.enable = true;

    services.displayManager = {
      sessionPackages = [ kde.plasma-mobile ];
      defaultSession = "plasma-mobile";
      autoLogin = {
        enable = true;
        inherit user;
      };
      sddm = {
        enable = true;
        wayland.enable = true;
      };
    };

    # Desktop apps that make no sense on the phone.
    environment.plasma6.excludePackages = with kde; [
      konsole
      kate
      khelpcenter
      elisa
      okular
      gwenview
      ark
      dolphin
      spectacle
      krdp
      plasma-browser-integration
    ];

    environment.systemPackages = with kde; [
      plasma-mobile
      plasma-keyboard   # on-screen keyboard
      plasma-settings   # mobile Settings app
      plasma-dialer     # phone calls (ModemManager)
      spacebar          # SMS/MMS
      discover          # app store (Flatpak/Flathub)
      qmlkonsole        # terminal
      kclock            # alarms, timers
      kweather
      calindori         # calendar
      koko              # photo viewer
      alligator         # RSS
      kasts             # podcasts
      pkgs.gnome-calculator  # no Kirigami calculator in nixpkgs
    ];

    # Use plasma-keyboard (Plasma 6.8's OSK) rather than the ibus/stevia
    # setup Phosh wants.
    i18n.inputMethod.enable = lib.mkForce false;
  };
}
