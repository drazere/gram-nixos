# System configuration on top of the device. Kept minimal for bring-up.
{ config, lib, pkgs, ... }:

{
  imports = [
    # Stage-1 dropbear on port 2222 (blank root pw); see the file for why.
    ./devices/xiaomi-gram/stage-1/ssh.nix
    # User `divay` + Phosh.
    ./gui.nix
  ];

  # Stage-1: USB networking (RNDIS) on 172.16.42.1, host gets .2.
  mobile.boot.stage-1.networking.enable = true;
  # Don't reboot-loop on stage-1 failure.
  mobile.boot.stage-1.fail.reboot = false;
  # Duplicate stage-1 init log into kmsg (visible in stage-2 `journalctl -b -1 -k`).
  mobile.boot.stage-1.bootlog.kmsg = true;

  # Stage-1 debugging (enable when needed):
  # mobile.boot.stage-1.bootConfig.log.level = "DEBUG";  # task scheduler detail
  # NOTE: debug/dump-to-cache-task.rb crashes init (mruby spawn EINVAL on the
  # long multi-line script) - needs reworking before use.

  # PM6150 charger driver (qcom_smbx SMB5 port): never auto-load until the
  # supervised bring-up in docs/charging.md is done. Load by hand: modprobe qcom_pmi8998_charger
  boot.blacklistedKernelModules = [ "qcom_pmi8998_charger" ];

  boot.kernelParams = [
    "console=tty0"
    "printk.devkmsg=on"
  ];

  # Stage-2: the stage-1 gadget (usb0) survives switch_root, but stage-1's
  # dropbear/udhcpd don't. Same addressing as stage-1: phone .1, host .2.
  networking.hostName = "gram";
  networking.usePredictableInterfaceNames = false;
  networking.interfaces.usb0.ipv4.addresses = [
    { address = "172.16.42.1"; prefixLength = 24; }
  ];
  services.dnsmasq = {
    enable = true;
    resolveLocalQueries = false;
    settings = {
      interface = "usb0";
      bind-interfaces = true;
      port = 0; # DHCP only, no DNS
      dhcp-range = [ "172.16.42.2,172.16.42.2,255.255.255.0,24h" ];
      dhcp-option = [ "3" "6" ]; # no gateway / DNS for the host
    };
  };
  networking.firewall.trustedInterfaces = [ "usb0" "tailscale0" ];

  # Tailscale: once Wi-Fi works, the build server can reach the phone directly
  # (no USB/laptop hop). First login: `sudo tailscale up` on the phone.
  services.tailscale.enable = true;
  # Started before Wi-Fi was up, tailscaled got stuck ("NoState", control
  # long-polls timing out) until restarted. Wait for the network.
  systemd.services.tailscaled = {
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
  };
  # Let the phone accept store paths pushed/built by root over SSH (deploys).
  nix.settings.trusted-users = [ "root" "@wheel" ];

  users.users.root.initialPassword = "nixos";
  services.openssh.enable = true;
  services.openssh.settings.PermitRootLogin = "yes";

  system.stateVersion = "26.05";
}
