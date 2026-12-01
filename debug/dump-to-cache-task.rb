# DEBUG: dump stage-1 state to the `cache` partition (our FAT ESP), twice:
# at ~10s (cache:/debug/t10) and ~40s (cache:/debug/t40). Every step's errors
# go into the dump itself (cache:/debug/tNN/errors.txt) so a failure can't be
# silent. Read back with the u-boot-ums image (USB mass storage).
# NOTE: init is mruby: no squiggly heredocs; keep this a single-quoted string.
class Tasks::DebugDumpToCache < SingletonTask
  SCRIPT = '
    dump() {
      tag=$1
      mount -t debugfs none /sys/kernel/debug 2>/dev/null
      w=/tmp/dbg-$tag; mkdir -p $w; E=$w/errors.txt
      {
        echo "== uptime"; cat /proc/uptime
        echo "== /sys/class/udc"; ls -la /sys/class/udc
        echo "== /sys/class/net"; ls -la /sys/class/net
        echo "== usb_role"; for r in /sys/class/usb_role/*; do echo "$r: $(cat $r/role)"; done
        echo "== typec"; for p in /sys/class/typec/*; do echo "$p data=$(cat $p/data_role) power=$(cat $p/power_role)"; done
        echo "== gadget UDC"; cat /sys/kernel/config/usb_gadget/*/UDC
        echo "== configfs"; find /sys/kernel/config/usb_gadget
        echo "== rndis ifname"; cat /sys/kernel/config/usb_gadget/*/functions/rndis.*/ifname
        echo "== mounts"; cat /proc/mounts
        echo "== cmdline"; cat /proc/cmdline
        echo "== deferred"; cat /sys/kernel/debug/devices_deferred
        echo "== processes"; ps
      } > $w/state.txt 2>>$E
      dmesg > $w/dmesg.txt 2>>$E
      cp /run/log/stage-1.log $w/stage-1.log 2>>$E

      dev=""
      for u in /sys/class/block/*/uevent; do
        if grep -q "^PARTNAME=cache$" "$u"; then dev="/dev/$(basename "$(dirname "$u")")"; fi
      done
      echo "cache dev: [$dev]" >> $E
      [ -n "$dev" ] || return 1
      mkdir -p /mnt-dbg
      mount -t vfat "$dev" /mnt-dbg 2>>$E || { echo "mount failed" >> $E; return 1; }
      mkdir -p /mnt-dbg/debug/$tag
      cp $w/* /mnt-dbg/debug/$tag/ 2>>$E
      cp $E /mnt-dbg/debug/$tag/errors.txt
      sync; umount /mnt-dbg; sync
      echo "gram-debug: dump $tag written" > /dev/kmsg
    }
    sleep 10; dump t10
    sleep 30; dump t40
  '

  def initialize()
    add_dependency(:Mount, "/sys")
    add_dependency(:Mount, "/proc")
    add_dependency(:Mount, "/dev")
    add_dependency(:Mount, "/run")
  end

  def run()
    System.spawn("sh", "-c", SCRIPT)
  end
end
