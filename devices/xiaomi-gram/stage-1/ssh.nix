# Stage-1 SSH on port 2222 (blank root password, stage-1 only).
#
# Copy of mobile-nixos' modules/initrd-ssh.nix with one change: the port.
# Why not the upstream module:
#  - its dropbear survives switch_root and squats port 22 in stage-2, where it
#    also can't authenticate stage-2 users -> stage-2 sshd unusable.
#  - but disabling it entirely made the USB gadget (usb0) not come up on this
#    phone: its dependency chain (SwitchRoot -> dropbear -> Networking target)
#    is evidently load-bearing for gadget bring-up here. So keep the exact
#    same dependencies, just move off port 22.
{ config, lib, pkgs, ... }:

{
  mobile.boot.stage-1.ssh.enable = false;

  mobile.boot.stage-1.tasks = [
    (pkgs.writeText "gram-stage1-root-password-task.rb" ''
      class Tasks::GramStage1RootPassword < SingletonTask
        def initialize()
          add_dependency(:Target, :Environment)
        end

        def run()
          # Blank root password, stage-1 initramfs only.
          System.run("passwd", "-d", "root")
        end
      end
    '')
    (pkgs.writeText "gram-stage1-dropbear-task.rb" ''
      class Tasks::GramStage1Dropbear < SingletonTask
        def initialize()
          add_dependency(:Target, :Networking)
          # Deliberately NOT a SwitchRoot dependency: if USB networking never
          # comes up, the boot must still continue to stage-2.
        end

        def run()
          FileUtils.mkdir_p("/etc/dropbear")
          System.spawn("dropbear", "-ERB", "-p", "2222")
        end
      end
    '')
  ];

  mobile.boot.stage-1.extraUtils = [
    { package = pkgs.dropbear; extraCommand = "cp -fpv ${pkgs.glibc.out}/lib/libnss_files.so.* $out/lib"; }
  ];
}
