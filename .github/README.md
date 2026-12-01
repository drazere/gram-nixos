# Mobile NixOS for the POCO M2 Pro (`gram`)

A port of [Mobile NixOS](https://github.com/mobile-nixos/mobile-nixos) to the
**Xiaomi POCO M2 Pro** (codename **`gram`**, model M2003J6CI, Qualcomm SM7125).
It runs a mainline Linux kernel and a full NixOS system, booted through U-Boot,
following the same boot approach as postmarketOS's `xiaomi-miatoll` port.

This repository is a **fork of Mobile NixOS** (branch `main`, based on upstream
`development` @ `820abae`). The Mobile NixOS tree is at the root as usual; the
gram-specific parts are `devices/xiaomi-gram/`, `flake.nix`, `configuration.nix`,
`gui.nix`, `keys/` and `scripts/`.

> [!WARNING]
> **Tested on exactly one device: a POCO M2 Pro (`gram`) with the Huaxing panel.**
> It has *not* been tested on any other miatoll variant (Redmi Note 9S `curtana`,
> Redmi Note 9 Pro `joyeuse`, Redmi Note 9 Pro Max `excalibur`, Redmi Note 10 Lite)
> or on the Tianma panel. See [Other devices](#other-devices).
>
> Installing this **erases the phone's data partition** and replaces the Android
> boot chain. You need an unlocked bootloader. You can brick your phone; you are
> on your own. Make backups first.

---

## Table of contents

- [What works](#what-works)
- [How it boots](#how-it-boots)
- [Requirements](#requirements)
- [Building](#building)
- [Installing](#installing)
- [First boot](#first-boot)
- [Updating a running phone](#updating-a-running-phone)
- [Going back to Android](#going-back-to-android)
- [Troubleshooting](#troubleshooting)
- [Repository layout](#repository-layout)
- [Development notes](#development-notes)
- [Other devices](#other-devices)
- [Credits](#credits)

---

## What works

Tested on a POCO M2 Pro (`gram`), Huaxing panel:

| Component | Status | Notes |
|---|---|---|
| U-Boot (EFI) | ✅ | sm7125-mainline U-Boot on the `boot` partition; picks the DTB by matching `androidboot.hwname=gram` |
| Linux kernel | ✅ | 6.14.7 from [sm7125-mainline](https://github.com/sm7125-mainline/linux) (`sm7125-6.14.7-r2`), postmarketOS config |
| Display | ✅ | DSI panel (Huaxing ft8756) with the curtana-huaxing device tree |
| Internal storage (UFS) | ✅ | all partitions visible |
| USB networking | ✅ | RNDIS gadget; phone `172.16.42.1`, computer gets `172.16.42.2` by DHCP |
| NixOS (stage-2), SSH | ✅ | |
| Phosh (GNOME mobile shell) | 🚧 | being brought up |
| GPU acceleration (Adreno 618) | 🚧 | firmware included, not verified yet |
| Touchscreen | 🚧 | firmware included, not verified yet |
| Wi-Fi, Bluetooth, modem, audio, sensors, cameras | ❌ | not set up yet (work in postmarketOS, so should be doable) |
| Charging | 🟡 | works at the PMIC default current (slow): USB-C port patched to dual-role/prefer-sink (upstream DT is source-only, which made the phone power the host). No SM7125 charger driver in mainline to raise the current |

---

## How it boots

```
Power on
  └─ Xiaomi bootloader (ABL)
       └─ boot partition:  U-Boot (as an Android boot.img, carries the device trees)
            └─ EFI ──▶ cache partition: FAT32 "ESP"
                         └─ EFI/boot/bootaa64.efi   (kernel + initrd + cmdline in one EFI file)
                              └─ Mobile NixOS stage-1 (initrd)
                                   └─ userdata partition: ext4 root filesystem (label NIXOS_SYSTEM)
                                        └─ NixOS (stage-2)
```

| Partition | Contents | Built by |
|---|---|---|
| `boot` (128 MiB) | U-Boot | `.#u-boot` |
| `dtbo` | **erased** (ABL refuses U-Boot otherwise) | — |
| `cache` (384 MiB) | FAT32 ESP with the kernel/initrd EFI file | `.#esp` |
| `userdata` (~45 GiB) | NixOS root filesystem (grows to fill the partition on first boot) | `.#rootfs` / `.#rootfs-sparse` |

Everything else (modem, persist, firmware partitions, `super`, ...) is left untouched.

---

## Requirements

**Phone**
- POCO M2 Pro (`gram`) with an **unlocked bootloader**
  (Xiaomi's official Mi Unlock process; this repo doesn't cover it).
- Firmware from a recent stock MIUI. The installed firmware partitions are reused.

**Computer**
- Nix with flakes enabled (`experimental-features = nix-command flakes`).
- `fastboot` (provided by the dev shell: `nix develop`).
- A USB cable that does data.

**Something that can build `aarch64-linux`**, one of:
- **A remote builder** (recommended): any x86_64 Linux machine with Nix, aarch64
  emulation (on NixOS: `boot.binfmt.emulatedSystems = [ "aarch64-linux" ];`), and
  your user in its `trusted-users`. The scripts here build there and only copy
  the results back.
- **This machine**, if it has aarch64 emulation itself (or is aarch64).

Most of the system is downloaded from `cache.nixos.org`. Only the kernel,
U-Boot, firmware and a few Mobile NixOS pieces are actually compiled; the kernel
is cross-compiled, so expect roughly 15–20 minutes on a decent machine the
first time.

---

## Building

Clone and enter the dev shell (it provides `fastboot`, `adb`, `zstd`, `mtools`
and puts `scripts/` on your `PATH`):

```sh
git clone https://github.com/drazere/gram-nixos && cd gram-nixos
nix develop
```

### Option A: build on a remote builder (recommended)

`scripts/rbuild` evaluates the flake locally, builds on the remote machine
(`nix build --store ssh-ng://$REMOTE`) and copies the results into `./out/<package>/`.

```sh
export REMOTE=you@your-build-server     # passwordless SSH required

rbuild u-boot          # -> out/u-boot/u-boot.img          (~1 MiB)
rbuild esp             # -> out/esp/esp.img                 (320 MiB, mostly empty)
rbuild rootfs-sparse   # -> out/rootfs-sparse/rootfs.simg.zst (~1.3 GiB)
```

The root filesystem is shipped as a **sparse, zstd-compressed** image so only
real data travels over the network. Unpack it and put everything in one place:

```sh
mkdir -p out/images
cp out/u-boot/u-boot.img out/esp/esp.img out/images/
zstd -d out/rootfs-sparse/rootfs.simg.zst -o out/images/rootfs.simg
```

### Option B: build locally

If your machine can build `aarch64-linux` itself:

```sh
nix build .#images -o result-images        # u-boot.img, esp.img, rootfs.img (raw, ~3 GiB)
mkdir -p out/images && cp -L result-images/* out/images/
```

`flash-gram` uses `out/images/rootfs.simg` if present, otherwise `rootfs.img`.

### Available outputs

| Output | What |
|---|---|
| `.#u-boot` | U-Boot boot image for the `boot` partition |
| `.#u-boot-ums` | U-Boot that immediately exposes the phone's storage over USB mass storage (backups, reading logs) |
| `.#u-boot-debug` | U-Boot with a 10 s autoboot delay and a USB serial console |
| `.#esp` | FAT32 ESP image for the `cache` partition |
| `.#rootfs` | raw ext4 root filesystem image |
| `.#rootfs-sparse` | the same as an Android sparse image, zstd-compressed |
| `.#images` | `u-boot.img` + `esp.img` + `rootfs.img` in one directory |
| `.#toplevel` | the NixOS system itself (used by `scripts/deploy`) |
| `.#kernel` | the kernel |

### Customizing

- `configuration.nix`: system settings (networking, SSH, users).
- `gui.nix`: the user account and Phosh. **Change the username and put your own SSH
  key in `keys/`** before building; otherwise you get mine.
- `devices/xiaomi-gram/`: hardware support. You normally don't need to touch this.

---

## Installing

> [!CAUTION]
> This wipes `userdata` (all your Android data) and replaces `boot`, `dtbo` and `cache`.

### 1. Back up

At minimum, keep copies of your stock **`boot`** and **`dtbo`** images. The easiest
way is to take them from the fastboot ROM for your exact MIUI version, or to dump
them from a custom recovery (TWRP/OrangeFox):

```sh
adb shell dd if=/dev/block/by-name/boot of=/sdcard/boot.img
adb shell dd if=/dev/block/by-name/dtbo of=/sdcard/dtbo.img
adb pull /sdcard/boot.img /sdcard/dtbo.img
```

Also back up anything on the phone you care about: **it will be erased**.

### 2. Boot into fastboot

Power off, then hold **Volume Down + Power** until the fastboot screen appears.
Plug the phone in and check:

```sh
fastboot devices
fastboot getvar product      # must say: gram
fastboot getvar unlocked     # must say: yes
```

### 3. (Optional) Test U-Boot without flashing anything

```sh
fastboot erase dtbo                   # required, see "How it boots"
fastboot reboot bootloader            # always start from a fresh bootloader
fastboot boot out/images/u-boot.img   # boots U-Boot from RAM only
```

You should see U-Boot's text screen. The Xiaomi bootloader's fastboot is still
there after a reboot: hold Volume Down while restarting.

### 4. Flash

With the phone in the **Xiaomi** fastboot mode (not U-Boot's):

```sh
flash-gram all
```

This asks for confirmation, then does:

```sh
fastboot erase dtbo
fastboot flash boot     out/images/u-boot.img
fastboot flash cache    out/images/esp.img
fastboot flash userdata out/images/rootfs.simg   # sent in chunks, takes a minute
fastboot reboot
```

You can run those commands by hand instead.

---

## First boot

1. The POCO logo, then a short U-Boot screen, then the Mobile NixOS splash.
2. On the first boot, the root filesystem is resized to fill `userdata`.
3. NixOS starts. Plug the phone into your computer: a USB network interface
   appears and your computer gets `172.16.42.2` from the phone.
4. Log in:

   ```sh
   ssh divay@172.16.42.1        # with the SSH key from keys/
   ssh root@172.16.42.1         # same key, or password "nixos"
   ```

**Default credentials, for bring-up only. Change them:**

| Account | Password | Where |
|---|---|---|
| `divay` | `1234` | Phosh lock screen, `sudo` |
| `root` | `nixos` | stage-2 |
| `root` | *(blank)* | stage-1 (initrd) SSH on port **2222**, only while the initrd is running |

Run `passwd` (and `sudo passwd root`) after the first login, or better, change
them in `gui.nix` / `configuration.nix` before building.

---

## Updating a running phone

No reflashing needed once the phone boots. With the phone connected over USB
and reachable at `172.16.42.1`:

```sh
export REMOTE=you@your-build-server
deploy               # build, copy, activate, write the new ESP, reboot
deploy --no-reboot   # same, without rebooting
deploy --direct      # server pushes straight to the phone over Tailscale (no USB needed)
```

With `--direct`, the build server copies to the phone itself over
[Tailscale](https://tailscale.com) (`PHONE_TS`, default the phone's tailnet IP),
so the laptop is only used to evaluate the flake. One-time setup: enable
Tailscale on the phone (`sudo tailscale up`) and put the build server's SSH
public key in `keys/nixos-server.pub` (authorized for root on the phone).

`scripts/deploy`:
1. builds the system (`.#toplevel`) and the ESP (`.#esp`) on `$REMOTE`,
2. copies only the missing store paths to the phone (`nix copy`),
3. points `/nix/var/nix/profiles/system` at the new system,
4. writes the new ESP (kernel + initrd) to the `cache` partition and verifies its checksum,
5. reboots.

To check what's inside an ESP image before flashing it:

```sh
check-esp out/images/esp.img     # prints the kernel cmdline and the initrd's stage-1 tasks
```

---

## Going back to Android

Flash your backups (from the Xiaomi fastboot mode) and wipe data:

```sh
fastboot flash boot boot.img
fastboot flash dtbo dtbo.img
fastboot erase cache
fastboot -w            # format userdata
fastboot reboot
```

Or simply flash a complete MIUI fastboot ROM with MiFlash / `flash_all.sh`
(**not** `flash_all_lock`).

---

## Troubleshooting

**Getting back into fastboot.** Hold **Power** for ~10 s until the phone
restarts, then immediately hold **Volume Down**.

**`fastboot boot` worked once, then the phone resets ~8 s after the second try.**
The Xiaomi bootloader doesn't like a second `fastboot boot` in the same session.
Run `fastboot reboot bootloader` first (`flash-gram ramboot` does).

**ABL accepts the image but stays on the POCO logo / goes back to fastboot.**
`dtbo` is not erased.

**U-Boot shows `Bad mode in "Synchronous Abort" handler` ... `malloc` ... `fat_*`.**
The ESP was formatted with 512-byte sectors. This phone's UFS uses 4096-byte
logical blocks; the ESP built here uses 4K sectors, so rebuild `.#esp`.

**Stage-1 shows `TASKS_HANG_TIMEOUT` waiting for `/dev/disk/by-label/NIXOS_SYSTEM`.**
The root filesystem isn't on `userdata`. Flash it (`flash-gram rootfs`).

**No USB network device appears on the computer.**
Check `dmesg` on the computer for `rndis_host`. If the phone reaches the login
screen but has no network, the boot is still usable: the USB gadget is set up by
stage-1, and a fix for a timing race is included (`stage-1/wait-for-udc-task.rb`).
Read logs of previous boots with `journalctl -b -1 -k` once you get in.

**Reading the phone's storage from the computer (logs, backups) without Android or recovery.**
Boot the mass-storage U-Boot from fastboot:

```sh
rbuild u-boot-ums
fastboot reboot bootloader && fastboot boot out/u-boot-ums/u-boot.img
```

The phone's UFS LUNs show up as USB disks (`cache` is partition 13 on the first
LUN, `userdata` partition 18). Be careful: these are raw disks.

**Stage-1 SSH (initrd debugging).** While the initrd runs, `ssh -p 2222
root@172.16.42.1` with an empty password. `scripts/grab-stage1` waits for the
phone and collects `dmesg` and the stage-1 log.

---

## Repository layout

```
flake.nix                      flake outputs; the system is evaluated natively for aarch64,
                               kernel and U-Boot are cross-compiled from x86_64
configuration.nix              system config: USB networking, sshd, dnsmasq on usb0, root login
gui.nix                        user account + Phosh
keys/                          SSH public keys for the user/root
devices/xiaomi-gram/
  default.nix                  device module: uefi boot, firmware, ESP with 4K sectors, USB gadget
  kernel/default.nix           kernel derivation (sm7125-mainline tag)
  kernel/config.aarch64        kernel config (from postmarketOS, adjusted for Mobile NixOS)
  firmware/default.nix         firmware-xiaomi-miatoll
  u-boot.nix                   U-Boot + Android boot image (normal, debug and mass-storage variants)
  stage-1/wait-for-udc-task.rb initrd fix: wait for the USB controller before setting up the gadget
  stage-1/ssh.nix              initrd SSH on port 2222
scripts/
  rbuild <pkg>                 build on $REMOTE, copy result to ./out/<pkg>/
  flash-gram <cmd>             fastboot helpers: all | uboot | esp | rootfs | test | ramboot
  deploy [--no-reboot]         update a running phone over SSH
  check-esp [image]            inspect an ESP image (kernel cmdline, stage-1 tasks)
  grab-stage1                  collect initrd logs over SSH
debug/                         experimental stage-1 debug task (currently broken, see configuration.nix)
```

---

## Development notes

Things learned the hard way while bringing this up:

- **4K-sector UFS.** FAT filesystems on this phone need 4096-byte sectors, and
  FAT32 at 4K needs more than 65525 clusters, so the ESP is 320 MiB.
- **ABL quirks.** `dtbo` must be erased. A second `fastboot boot` in one session gets reset.
- **U-Boot DTB selection.** sm7125 U-Boot selects the device tree by matching
  strings in the ABL command line. ABL reports `androidboot.hwname=gram`, which
  upstream doesn't know; `u-boot.nix` maps it to the curtana device trees.
- **USB gadget race.** Mobile NixOS binds the configfs gadget to the first entry
  of `/sys/class/udc` at that moment. The dual-role DWC3 controller here (role
  from the PM6150 Type-C port) sometimes registers later, leaving no `usb0`.
- **Stage-1 dropbear.** Upstream's stage-1 SSH server survives `switch_root` and
  keeps port 22 in stage-2, where it can't log anyone in. Replaced by our own
  on port 2222.
- **Kernel config.** Mobile NixOS's kernel config checks map `module` → `yes`,
  so the options it needs must be built in (`=y`).
- **mruby.** Stage-1 init is mruby: no `<<~` heredocs, and `spawn` with long
  multi-line scripts fails with `EINVAL`.
- **Tooling.** rsync skips files with equal size and mtime, and every Nix store
  image has a 1970 mtime. `rbuild` uses `--ignore-times`; verify ESPs with `check-esp`.

---

## Other devices

Only `gram` has been tested. The other miatoll phones share the SoC and most of
the hardware, and the kernel/U-Boot used here support them upstream, so porting
should mostly mean:

- a device directory with the right name and identity,
- U-Boot selecting the right device tree (curtana/joyeuse × huaxing/tianma),
  which upstream U-Boot already does for curtana and joyeuse,
- for Tianma panels, nothing extra in theory (both panels are in the kernel), but untested.

Reports and PRs are welcome. Please say which model and panel you have
(`fastboot getvar product`; the panel shows up in the stock kernel command line
as `msm_drm.dsi_display0=...`).

---

## Credits

- [Mobile NixOS](https://github.com/mobile-nixos/mobile-nixos)
- [postmarketOS](https://postmarketos.org) (`device-xiaomi-miatoll`,
  `device-qcom-sm7125`, `linux-postmarketos-qcom-sm7125`, `firmware-xiaomi-miatoll`)
- [sm7125-mainline](https://github.com/sm7125-mainline): kernel, U-Boot and firmware
- [NixOS](https://nixos.org)
