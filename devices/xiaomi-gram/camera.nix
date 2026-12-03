# Cameras: CAMSS + CCI with four sensors, all probed by the sm7125-mainline kernel:
#   s5kgm2  48 MP main     (CCI0 bus0, csiphy1, VCM dw9800)
#   ov8856   8 MP wide     (CCI0 bus1, csiphy0)
#   s5k5e9   5 MP macro    (CCI0 bus1, csiphy2, VCM dw9714)
#   ov16a1q 16 MP front    (CCI1 bus0, csiphy3)
# There is no hardware ISP driver; libcamera's "simple" pipeline debayers and
# runs AE/AWB on the CPU (softisp). App: GNOME Snapshot, via PipeWire.
#
# Power: anything holding libcamera's CameraManager open keeps the camss
# power domains (titan_top/ife_0) and sensor rails on. The main WirePlumber
# therefore doesn't monitor cameras (gui.nix). Instead a second, camera-only
# WirePlumber instance (profile gram-camera) runs only while Snapshot does:
# the Snapshot launcher starts it, and it exits by itself once no Snapshot
# process is left. No restart of the main instance, so no audio interruption.
#
# CCI/MCLK power: kernel patch 0010 makes the sensors and their CCI runtime-PM
# consumers of camss (TITAN_TOP + camera NoC votes), so nothing needed here.
{ config, lib, pkgs, ... }:

let
  wireplumber = config.services.pipewire.wireplumber.package;
  pipewire = config.services.pipewire.package;

  # libcamera with contrast-detect AF in the software ISP (main and macro
  # cameras have VCMs; stock libcamera never moves them). Only the camera
  # WirePlumber instance loads it, via LD_LIBRARY_PATH: PipeWire's libcamera
  # SPA plugin finds libcamera through RUNPATH, so nothing that depends on
  # libcamera/PipeWire has to be rebuilt.
  libcameraAf = pkgs.libcamera.overrideAttrs (old: {
    patches = (old.patches or [ ]) ++ [
      ./libcamera/0001-softisp-contrast-detect-auto-focus.patch
    ];
  });

  # True while any Snapshot process of this user is alive (match on the
  # executable's store path; the wrapped binary's comm name is truncated).
  snapshotRunning = ''
    snapshot_running() {
      for e in /proc/[0-9]*/exe; do
        case "$(readlink "$e" 2>/dev/null)" in
          ${pkgs.snapshot}/bin/*) return 0 ;;
        esac
      done
      return 1
    }
  '';

  cameraSession = pkgs.writeShellScript "gram-camera-session" ''
    ${snapshotRunning}
    ${wireplumber}/bin/wireplumber -p gram-camera &
    wp=$!
    trap 'kill $wp 2>/dev/null; wait $wp' EXIT TERM INT
    # Grace period covers Snapshot's startup and its D-Bus activation.
    sleep 15
    while kill -0 $wp 2>/dev/null && snapshot_running; do
      sleep 5
    done
  '';

  # Start the camera session, give libcamera a moment to publish the camera
  # nodes (Snapshot picks the camera list up at start), then run Snapshot.
  launcher = pkgs.writeShellScript "snapshot" ''
    if ! ${pkgs.systemd}/bin/systemctl --user is-active -q gram-camera.service; then
      ${pkgs.systemd}/bin/systemctl --user start gram-camera.service
      for _ in $(seq 50); do
        ${pipewire}/bin/pw-cli ls Node 2>/dev/null | grep -q libcamera_input && break
        sleep 0.1
      done
    fi
    exec ${pkgs.snapshot}/bin/snapshot "$@"
  '';

  # Snapshot is DBusActivatable, so Phosh starts it through its D-Bus service
  # file, not the desktop Exec line: point that at the launcher too. No rebuild
  # of Snapshot itself.
  snapshot = pkgs.symlinkJoin {
    name = "snapshot-gram-${pkgs.snapshot.version}";
    paths = [ pkgs.snapshot ];
    postBuild = ''
      rm $out/bin/snapshot
      cp ${launcher} $out/bin/snapshot
      svc=share/dbus-1/services/org.gnome.Snapshot.service
      rm $out/$svc
      sed "s|^Exec=.*/bin/snapshot|Exec=$out/bin/snapshot|" ${pkgs.snapshot}/$svc > $out/$svc
      grep -q "^Exec=$out/bin/snapshot " $out/$svc
    '';
  };
in
{
  # Raw SPA-JSON: via extraConfig the inherits list comes out as ["base"] and
  # WirePlumber 0.5.19 then looks for a profile literally named '"base"'.
  services.pipewire.wireplumber.configPackages = [
    (pkgs.writeTextDir "share/wireplumber/wireplumber.conf.d/91-gram-camera-profile.conf" ''
      wireplumber.profiles = {
        gram-camera = {
          inherits = [ base ]
          monitor.libcamera = required
        }
      }

      # libcamera only says front/back, so all three rear cameras would show
      # up as "Built-in Back Camera". Name them.
      monitor.libcamera.rules = [
        { matches = [ { node.name = "~libcamera_input.*s5kgm2.*" } ]
          actions = { update-props = { node.description = "Main camera (48 MP)", node.nick = "Main" } } }
        { matches = [ { node.name = "~libcamera_input.*ov8856.*" } ]
          actions = { update-props = { node.description = "Ultra-wide camera (8 MP)", node.nick = "Wide" } } }
        { matches = [ { node.name = "~libcamera_input.*s5k5e9.*" } ]
          actions = { update-props = { node.description = "Macro camera (5 MP)", node.nick = "Macro" } } }
        { matches = [ { node.name = "~libcamera_input.*ov16a1q.*" } ]
          actions = { update-props = { node.description = "Front camera (16 MP)", node.nick = "Front" } } }
      ]
    '')
  ];

  systemd.user.services.gram-camera = {
    description = "Camera-only WirePlumber instance (while a camera app runs)";
    after = [ "pipewire.service" "wireplumber.service" ];
    bindsTo = [ "pipewire.service" ];
    # Same config search path (XDG_DATA_DIRS) as the main instance, plus
    # the AF-enabled libcamera.
    environment = config.systemd.user.services.wireplumber.environment // {
      LD_LIBRARY_PATH = "${libcameraAf}/lib";
    };
    serviceConfig = {
      Type = "simple";
      ExecStart = cameraSession;
      Slice = "session.slice";
    };
  };

  environment.systemPackages = [ snapshot ];

  # For debugging on the phone: nix build of the patched cam tool.
  system.extraDependencies = [ libcameraAf ];
}
