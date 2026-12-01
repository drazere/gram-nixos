# Fingerprint (side-mounted, FPC or Goodix) — status and plan

Status: **not working**. Investigated 2026-12-02 with REA (rea-agents 7.0.0) +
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

## What's missing on mainline

1. **TA loading in the kernel.** Mainline `qcom_scm`/`qcom_qseecom` only look up
   and talk to apps TrustZone already loaded (uefisecapp). Starting `fpctzapp`
   needs `QSEOS_APP_START_COMMAND` / `TZ_OS_APP_START_ID` with the image in
   contiguous memory, and `send_modified_cmd` needs the shared buffer's
   physical address patched into the request. Downstream `drivers/misc/qseecom.c`
   (GPL, in the LineageOS kernel) shows the exact SCM calls.
2. **fpc1020 platform device**: DT node + small driver for GPIOs/regulators/IRQ
   (or reuse the downstream one).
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
