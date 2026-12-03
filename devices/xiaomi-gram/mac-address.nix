# Real Wi-Fi and Bluetooth MAC addresses, from modem NV (where Android gets them).
#
# Bluetooth (WCN3950 on uart1, hci_uart_qca) comes up with the placeholder
# address 39:98:00:00:5A:AD. The kernel then marks it "unconfigured" and BlueZ
# ignores it ("No default controller available").
# Wi-Fi (ath10k_snoc) has no address in DT, so the driver makes up a random
# one at every boot.
#
# QMI DMS Get MAC Address returns them (BT byte-reversed): WLAN
# E0:1F:88:2A:C3:D7, BT ...:D8 (Xiaomi OUI E0:1F:88). Read them once,
# cache them, and apply them at every boot: Wi-Fi before NetworkManager
# starts (its default cloned-mac-address "preserve" keeps it; per-network
# randomisation can still be picked in Settings), and Bluetooth through mgmt
# Set Public Address.
{ pkgs, ... }:

let
  dir = "/var/lib/gram-bluetooth";
  getMac = pkgs.writeShellScript "gram-get-mac" ''
    # $1 = bt|wlan; prints the cached or freshly read address (upper case).
    PATH=${pkgs.lib.makeBinPath (with pkgs; [ libqmi gnugrep gawk coreutils ])}
    f=${dir}/$([ "$1" = bt ] && echo bdaddr || echo wlanaddr)
    valid() { echo "$1" | grep -Eq '^([0-9A-F]{2}:){5}[0-9A-F]{2}$' && [ "$1" != 00:00:00:00:00:00 ]; }
    addr=$(cat $f 2>/dev/null || true)
    valid "$addr" && { echo "$addr"; exit 0; }
    for i in $(seq 1 30); do
      raw=$(qmicli --silent -pd qrtr://0 --dms-get-mac-address=$1 2>/dev/null \
            | grep -Eo '([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}' | head -1) && [ -n "$raw" ] && break
      sleep 2
    done
    # The modem returns the BT address byte-reversed, the WLAN one in order.
    addr=$(echo "$raw" | tr a-f A-F)
    [ "$1" = bt ] && addr=$(echo "$addr" | awk -F: '{print $6":"$5":"$4":"$3":"$2":"$1}')
    valid "$addr" || { echo "no $1 address from the modem (got '$raw')" >&2; exit 1; }
    mkdir -p ${dir}; echo "$addr" > $f; echo "$addr"
  '';
in
{
  hardware.bluetooth.enable = true;

  systemd.services.gram-wlan-address = {
    description = "Give wlan0 its real MAC address (from modem NV)";
    wantedBy = [ "NetworkManager.service" ];
    before = [ "NetworkManager.service" ];
    after = [ "rmtfs.service" ];
    path = with pkgs; [ iproute2 coreutils ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      StateDirectory = "gram-bluetooth";
      TimeoutStartSec = 120;
    };
    script = ''
      addr=$(${getMac} wlan) || exit 0
      for i in $(seq 1 30); do [ -e /sys/class/net/wlan0 ] && break; sleep 1; done
      [ -e /sys/class/net/wlan0 ] || { echo "no wlan0"; exit 0; }
      cur=$(tr a-f A-F < /sys/class/net/wlan0/address)
      [ "$cur" = "$addr" ] && { echo "wlan0 already $addr"; exit 0; }
      ip link set wlan0 down
      ip link set wlan0 address "$addr"
      echo "wlan0 address set: $addr"
    '';
  };

  systemd.services.gram-bt-address = {
    description = "Give the Bluetooth controller its public address (from modem NV)";
    wantedBy = [ "bluetooth.service" ];
    after = [ "bluetooth.service" "rmtfs.service" ];
    path = with pkgs; [ bluez gnugrep coreutils ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      StateDirectory = "gram-bluetooth";
      TimeoutStartSec = 120;
    };
    script = ''
      addr=$(${getMac} bt) || exit 1
      for i in $(seq 1 30); do
        btmgmt config 2>/dev/null | grep -q "Unconfigured controller" && break
        btmgmt info 2>/dev/null | grep -q "addr $addr" && { echo "already configured: $addr"; exit 0; }
        sleep 1
      done
      btmgmt -i hci0 public-addr "$addr"
      echo "Bluetooth address set: $addr"
    '';
  };
}
