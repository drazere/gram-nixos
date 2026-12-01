# Charging on the POCO M2 Pro (gram) — status and plan

## Current state (works)
- Upstream DT declares the USB-C connector **source-only**: Linux enabled the
  VBUS boost and the phone powered whatever was plugged in. Fixed in
  `devices/xiaomi-gram/u-boot.nix` (DT patched in U-Boot, which hands the DT
  to Linux): dual-role, `try-power-role = "sink"`, 5V/3A sink PDO.
- No charger driver: the PM6150 charger runs at its hardware defaults.
  Measured: laptop port ~60 mA, **20W PD wall charger: −1.25 A into the
  battery at 4.23 V (~5 W)** with a 5V/3A PD contract.

## How Xiaomi does fast charging (downstream, LineageOS kernel `lineage-22.2`)
Source: LineageOS/android_kernel_xiaomi_sm6250 (`reference/`, not committed).
- PM6150 **SMB5** charger (`qpnp-smb5.c` + `smb5-lib.c`, regs `smb5-reg.h`).
  Downstream uses the **PM8150B parameter table for PM6150** with:
  `main_fcc_max = 3.5 A`, `SW_THERM_REGULATION_WA` (software die/connector/
  skin/SMB temperature regulation + snarl watchdog), `CHG_TERMINATION_WA`.
- **SMB1396 div-2 charge pump** (`smb1398-charger.c`) for >15 W: PD up to
  9.5 V / 4 A (`mi,pd_vbus_max_limit`, `mi,pd_max_curr_limit`).
- gram config `cust-high-charging.dtsi`: FCC up to 5.9 A, FV max 4.48 V (FFC),
  step charging 4.24 V→5.9 A, 4.44 V→4.8 A, 4.48 V→3.8 A, per-charger thermal
  tables. Battery authentication via Maxim DS28E16 (one-wire, GPIO 93).

## Mainline status (checked 2026-12-01)
- Mainline 7.4-rc5 `qcom_smbx.c`: SMB2 only (pmi8998, pm660).
  Our 6.14 kernel has the same driver as `qcom_pmi8998_charger.c` (~280 lines drift).
- qcom_smbx fixes (Robin Snyders, 5 patches, incl. watchdog writing a wrong
  register and float voltage one step too high): **merged 2026-09-09**.
- SMB5 support v4 (Casey Connolly, sent by Robin Snyders, 2026-08-20):
  `<20260820-submit-qcom-smbx-send-v1-v4-0-818dabb2771e@snyders.xyz>`,
  PM8150B (+PM7250B fallback). Bindings reviewed; driver awaiting v5. PM6150 not mentioned.
  SMB5 vs SMB2: reg offset 0x100 vs 0x600, ICL status 0x108, new charge-status
  enum, different temp/OV bits. pm8150b limits: FV 3.6–4.79 V/10 mV, FCC ≤8 A/50 mA, ICL ≤5 A/50 mA.

## Plan (step 1: SMB5 driver for PM6150, conservative, 5 V only)
1. Replace the 6.14 driver with mainline `qcom_smbx.c` (fixes included;
   revert the treewide `devm_kmalloc_obj` conversion for 6.14).
2. Apply SMB5 v4 (`b4 am 20260820-submit-qcom-smbx-send-v1-v4-2-818dabb2771e@snyders.xyz`).
3. Add `qcom,pm6150-charger` match data: FCC ≤ 3.0 A, FV 4.40 V (battery
   design max; NOT the 4.48 V FFC), ICL ≤ 3.0 A. Keep HW JEITA enabled.
4. Add the PM6150 charger node to the DT patched in U-Boot (base/interrupts
   from downstream `pm6150.dtsi` + v4 binding).
5. Bring-up: first observe only (status/currents/temps), then enable control
   with limits while watching die/connector temperature.
Later/out of scope: 9 V PD (needs supervision), SMB1396 charge pump (33 W),
battery authentication.
