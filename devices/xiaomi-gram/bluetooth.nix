# Bluetooth (WCN3950 on uart1, hci_uart_qca).
#
# The controller comes up with the placeholder address 39:98:00:00:5A:AD, so
# the kernel marks it "unconfigured". BlueZ then ignores it ("No default
# controller available"). The real address is in modem NV, the same place
# Android reads it from. QMI DMS Get MAC Address returns it with the bytes
# reversed (WLAN E0:1F:88:2A:C3:D7, BT ...:D8, Xiaomi OUI E0:1F:88). Read it
# once, cache it, and set it on every boot with mgmt Set Public Address.
{ pkgs, ... }:

let
  cache = "/var/lib/gram-bluetooth/bdaddr";
in
{
  hardware.bluetooth.enable = true;

  systemd.services.gram-bt-address = {
    description = "Give the Bluetooth controller its public address (from modem NV)";
    wantedBy = [ "bluetooth.service" ];
    after = [ "bluetooth.service" "rmtfs.service" ];
    path = with pkgs; [ bluez libqmi gnugrep gawk coreutils ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      StateDirectory = "gram-bluetooth";
      TimeoutStartSec = 120;
    };
    script = ''
      valid() { echo "$1" | grep -Eq '^([0-9A-F]{2}:){5}[0-9A-F]{2}$' && [ "$1" != 00:00:00:00:00:00 ]; }
      addr=$(cat ${cache} 2>/dev/null || true)
      if ! valid "$addr"; then
        for i in $(seq 1 30); do
          raw=$(qmicli --silent -pd qrtr://0 --dms-get-mac-address=bt 2>/dev/null \
                | grep -Eo '([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}' | head -1) && [ -n "$raw" ] && break
          sleep 2
        done
        addr=$(echo "$raw" | tr a-f A-F | awk -F: '{print $6":"$5":"$4":"$3":"$2":"$1}')
        valid "$addr" || { echo "no Bluetooth address from the modem (got '$raw')"; exit 1; }
        echo "$addr" > ${cache}
      fi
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
