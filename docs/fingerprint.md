# Fingerprint (side-mounted, FPC or Goodix) — status and plan

Status: **TA loads and answers (no sensor yet)**. Investigated 2026-12-02 with REA (rea-agents 7.0.0) +
Ghidra 12.2 on the stock blobs read (read-only) from this phone.

## Where the blobs come from

- MIUI vendor (`super` → `vendor`, ro.vendor.build.fingerprint
  `Redmi/miatoll_global/miatoll:12/.../V14.0.3.0.SJZMIXM`):
  `lib64/hw/fingerprint.fpc.default.so`, `lib64/hw/fingerprint.goodix.default.so`,
  `libgf_ca.so`, `libgf_hal.so`, `libQSEEComAPI.so`,
  `bin/hw/android.hardware.biometrics.fingerprint-service.xiaomi`
- `modem` partition (`image/`): trustlets `fpctzapp.{mdt,b00-b07}` and
  `goodixfp.{mdt,b00-b07}`

The phone may carry either sensor; the Xiaomi service simply tries the
`fpc`, then `goodix` HAL. Which one this unit has is not known yet (needs the
kernel side below to probe).

## How the FPC stack works (recovered with REA)

```
fingerprint service (AIDL) -> fingerprint.fpc.default.so (fpc_tee_* API)
  fpc_tac_open():
    find /sys/bus/platform/devices/* with modalias "fpc1020", open it
    QSEECom_start_app(handle, "/vendor/firmware_mnt/image", "fpctzapp", 0x80)
  fpc_tac_transfer(cmd):
    req header 0x40 bytes, rsp header 0x40 bytes at +0x40
    QSEECom_send_modified_cmd(..., ion_fd_info{fd, offset 4})   # shared ION buffer
    rsp[0] < 0 -> TA error (fpc_error_str)
  fpc_tee_init_hw_auth(): also starts "keymaster64" TA to fetch the
    auth-token HMAC key (KEYMASTER_GET_AUTH_TOKEN_KEY, cmd 0x200000205)
    and hands it to fpctzapp (cmd 0x500000003)
```

The sensor sits on an SPI bus owned by TrustZone; Linux only handles power,
reset and the finger-down IRQ (downstream `fpc1020_tee.c`): regulators
`vdd_io`/`vdd_ana` 1.8 V, reset GPIO 91, IRQ GPIO 90, sysfs `irq`,
`hw_reset`, `wakeup_enable`, `device_prepare`, ...

## Working: loading and talking to the TA (2026-12-02)

Kernel patch 0005 exports `qcom_scm_qseecom_call_raw()`; the out-of-tree module
`devices/xiaomi-gram/qseecom-lite` (`/dev/qseecom-lite`) + `qseecom-cli` do the rest.
The modem partition is automounted read-only at `/run/firmware_mnt`.

```
modprobe qseecom_lite
qseecom-cli version          # 0x1400000 (QSEE 5.0); `version 15` -> whitelist 0x401000
qseecom-cli load cmnlib lib  # 32-bit common lib (cmnlib64 is preloaded by UEFI)
qseecom-cli load fpctzapp    # -> app_id (5 on first try)
# fpc_tee_get_build_info: cmd 0xc, shm {u32 0xc, u32 1, ..., u32@0x14 = 0x400}
qseecom-cli sendmod 5 00100000$(printf '0%.0s' $(seq 120)) 64 \
    0c000000010000000000000000000000000000000004000000 0x418 4 wl
```

Findings:
- **Image buffer must be 4 MiB aligned** (downstream `qseecom_ta_mem` has
  `alignment = <0x400000>`). A 1 MiB-aligned CMA buffer gave SMC `-EINVAL`
  (result 0xFFFFFFFF); 4 MiB-aligned loads `smplap64`, `cmnlib`, `fpctzapp`.
- Preloaded by the bootloader: `keymaster64` (id 1), `qcom.tz.uefisecapp` (id 2).
  Lookup by file name does not find our loaded apps (they register under
  internal names); keep the app_id from the load.
- SHM bridge is not supported by this TZ, so plain DMA buffers work.
- fpc request = 0x40 bytes `{u32 shm_size (page aligned), u32 shm_phys, 0...}`,
  response 0x40 bytes (`rsp[0]` < 0 = TA error); the command itself lives in
  the shared buffer. Sent with SEND_DATA_WITH_WHITELIST (owner 48, cmd 6,
  sglist `{BIT(31) | 4, shm_size}`).
- `get_build_info` returned JSON: FPC debug build 2019-12-31,
  ENGINEERING/SENSORTEST/NAVIGATION true.

### Sensor identified: FPC (2026-12-02)

No DT or kernel driver needed for bring-up: the sensor rail is PM6150 L10
(1.8 V, already always-on for BT UART/codec), and GPIO 90 (IRQ) / 91 (reset) on
TLMM (`gpiochip2`) are not TZ-reserved (reserved: 0-3, 34-37, 59-62; 0-3 is
likely the TZ-owned SPI SE). Sequence:

```
gpioset -z -c gpiochip2 -C fpc-reset 91=1   # release reset -> GPIO 90 goes high
Z=$(printf '0%.0s' $(seq 120))
qseecom-cli sendmod 5 00100000$Z 64 0a00000000000000 0x70 4 wl  # sensor_command(0): init -> 0
qseecom-cli sendmod 5 00100000$Z 64 0a00000006000000 0x70 4 wl  # sensor_command(6): OTP
```

OTP answer: hwid `0x1811` (device id 0x18xx, fab 1, rev 1), lot `S25711`,
date `2020-02-20` -> **FPC sensor, this unit has no Goodix**.
`fpc_tee_get_sensor_info` (`{6, 2}`) returns `0x0023`, `0x00a0`.

TA command framing: `sensor_command(sub)` = shm `{u32 10, u32 sub, payload...}`
(0x70 bytes, fpc_tee_init's shared buffer); HAL `fpc_tee_sensor_init` sends
sub 0, sets up the IRQ, then sub 5. TA status in `rsp[0]` (negative = error;
bits 26-30 / 20-25 encode a module/code pair, see `sensor_command`).

## What's missing on mainline

1. ~~**TA loading in the kernel.**~~ Done (above). Mainline `qcom_scm`/`qcom_qseecom` only look up
   and talk to apps TrustZone already loaded (uefisecapp). Starting `fpctzapp`
   needs `QSEOS_APP_START_COMMAND` / `TZ_OS_APP_START_ID` with the image in
   contiguous memory, and `send_modified_cmd` needs the shared buffer's
   physical address patched into the request. Downstream `drivers/misc/qseecom.c`
   (GPL, in the LineageOS kernel) shows the exact SCM calls.
2. ~~**fpc1020 platform device**~~: not needed for now: power is always on,
   reset/IRQ work from userspace via the GPIO chardev (gpiomon for finger-down).
3. **Userspace**: run the Android HAL via libhybris (heavy), or reimplement the
   handful of `fpc_tee_*` commands natively from the REA decompile and wire it
   into fprintd (libfprint driver). Templates are TA-encrypted blobs stored by
   the HAL under `/data/vendor/fpc`.

## Next step (needs reboots — do with the user around)

Prototype an out-of-tree module that loads `fpctzapp` through SCM
(`TZ_OS_APP_START_ID`) and does one `send_modified_cmd` round-trip. If
TrustZone refuses the load (e.g. it wants qseecomd listeners such as RPMB/SFS
registered first), that is the hard blocker.

Local tooling (not committed): `tools/rea` (verified npm tarball),
`tools/rea-env.sh` (Ghidra 12.2 + JDK 25), decompile output in
`reference/fingerprint/decomp-fpc`.

## Working: native enrol + identify (2026-12-02)

`fpc-tool` (devices/xiaomi-gram/qseecom-lite/fpc-tool.c) replaces the HAL's
fpc_tee layer: `fpc-tool enrol`, `fpc-tool identify`, `fpc-tool info|list`.
Template DB (TA-encrypted) at /var/lib/fpc/templates.db.

Sequence (all through the 0x70 shared buffer, `{group, cmd, ...}`):
- open: reset GPIO 91 low->high, `{10,0}` sensor init, `{10,5}` deep sleep,
  `{11,0}` bio init
- `{3,6,@8=0}` token validation off (engineering TA; no HAT/keymaster needed)
- DB load: `{4,0xe,@0xc=1,@0x10=size}` open, `{4,0x11,@8=len,data@0xc}`
  chunks (returns bytes left), `{4,0xf}` close; empty: `{11,7}`.
  Store: `{4,6}` size, open with @0xc=0, `{4,0x10}` read chunks, close.
- `{11,0x13}` load_instance_data, then `{11,10,@8=gid}` set_gid
  (HAL fpc_set_active_group order; without instance data identify ~never matches)
- finger down: `{10,3}` arm, wait GPIO 90 high; finger lost: `{10,2}` arm,
  wait, `{10,1}` == 1 when lifted
- capture `{10,4,@0x14=1}`: 0 ok, 1 retry, 3 finger lost, 7 low coverage
- enrol: `{3,3,@8=0x45,token@0xc}` authorize (zero token ok), `{11,1}` begin,
  per touch `{11,2}` (6 = progress, @8 = remaining; 0 = done), `{11,3}` end
  (@8 = finger id), then store DB. ~26-28 touches.
- identify: `{3,1,u64 challenge}`, capture, `{11,4}` (@8 id, @0xc coverage,
  @0x10 quality), then ALWAYS `{11,5}` update_template (else next identify
  fails with FPC_ERROR_STATE); @8 != 0 -> template learned, store DB.
- Status: < 0 error, code = -(bits 20-25): -17 STATE, -10 PARAMETER,
  -23 MAXIMUM_REACHED (bio contexts leak: bio_release sends nothing, so the
  tool reloads the TA each run; a daemon should init once).

Result: thumb enrolled (28 touches), matches in 0.3-2 s, other finger rejected.
Next: long-running service (init once, ~0.3 s identify) + libfprint/fprintd.

## fpc-fprintd: fprintd API + Phosh unlock (2026-12-02, working)

`fpc-fprintd` (systemd service, devices/xiaomi-gram/fingerprint.nix) owns the
sensor: loads fpctzapp once at start, keeps it loaded, sensor work in a worker
thread (cancellable via an eventfd polled alongside the IRQ line).

- Implements `net.reactivated.Fprint` (Manager + Device/0): Claim/Release,
  List/Delete fingers, VerifyStart/Stop, EnrollStart/Stop, the Status signals.
  fprintd's own CLI tools work as clients: `fprintd-enroll -f right-index-finger`,
  `fprintd-verify`, `fprintd-list divay`, `fprintd-delete divay`.
  (services.fprintd stays off; a D-Bus policy lets root own the name.)
  sd-bus refuses fprintd's dashed property names (`num-enroll-stages`) in a
  vtable, so Properties.Get/GetAll for them are answered by an object callback.
- Phosh 0.54 has no fingerprint code (PAM only sees the PIN), but it unlocks on
  logind's Session.Unlock. While a seat0 session has LockedHint, the daemon
  waits for a finger; a match of that session's user calls Session.Unlock.
  Verified: thumb on the sensor while locked -> unlocked, no PIN.
- Finger names -> TA ids in /var/lib/fpc/fingers ("user finger id").
