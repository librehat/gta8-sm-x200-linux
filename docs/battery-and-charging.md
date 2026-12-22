# Battery Monitoring & Charging

## Hardware

| Component | Node | Driver | Notes |
| :--- | :--- | :--- | :--- |
| Fuel gauge | `&sc2730_fgu` (`SC2730` PMIC) | `sc27xx_fuel_gauge` | 10 mΩ sense resistor, NTC voltage→temperature table |
| Battery | `bat: battery` (`simple-battery`) | power-supply core | Li-ion, 6804 mAh, 4.4 V max, OCV and resistance-vs-temperature tables |
| Charger (`0x3b` variant) | `sgm41542_chg: charger@3b` on `&i2c4` | [`sgm41542_charger.c`](../linux/drivers/power/supply/sgm41542_charger.c) | Second-sourced `SGM41542` (PN `0xd`), up to 2 A input ceiling, 4.5 V / 8.3 V VINDPM, 2.9 A max charge current, OTG VBUS regulator |
| Charger (`0x6a` variant) | `bq25890_chg: charger@6a` on `&i2c4` | [`bq25890_charger.c`](../linux/drivers/power/supply/bq25890_charger.c) | Second-sourced TI `BQ25890` (PN `3`) or Silergy `SY6970` (PN `1`), up to 2 A input ceiling, 4.5 V / 8.3 V VINDPM, 2.9 A max charge current, OTG VBUS regulator |

Both `0x3b` and `0x6a` charger nodes share the `ap_gpio 156` active-low IRQ on `&i2c4`; absent variants fail chip-ID I2C reads with `-ENODEV` at debug level. Battery state is exposed in `/sys/class/power_supply/` and used by UPower / Plasma Mobile. 15 W fast charging is supported via **USB-PD** (`9 V / 1.67 A` sink PDO with `8.3 V` `VINDPM` and up to `2.9 A` battery charge current; quantized to `1.6 A` `IINDPM` on `SGM41542` and `1.65 A` on `BQ25890`/`SY6970`); proprietary `D+`/`D-` fast-charge protocols (Samsung `gpio_afc` and Unisoc `sc2730-fast-charger`) are not supported.

## Why the Patches Exist

- **`i2c-sprd` transfer/NACK enable**: the controller needs `I2C_TRANS_EN` and `I2C_NACK_EN` set, otherwise transfers to the charger are unreliable.
- **`SC2730` support in `sc27xx_fuel_gauge`**: the mainline driver only knew `SC2731`. `SC2730` has different global register offsets and needs the NTC temperature table.
- **Current sign**: `CURRENT_NOW` is negative while discharging and has to be read as signed.
- **Recalibrate every boot**: Android stores a fractional capacity in PMIC registers that does not match mainline's model. The driver ignores it and calibrates from OCV at boot; capacity is clamped to 0–100 % and `CHARGE_COUNTER` is updated with it.
- **UPower charge and power reporting**: `sc27xx_fgu` exposes `CHARGE_FULL` and `POWER_NOW` so UPower reports accurate full charge capacity and instantaneous power draw.
- **Dynamic charger ↔ gauge & OTG VBUS linkage**: only one charger IC is populated per unit (`0x3b` or `0x6a`), so static DT phandles (`power-supplies = <&...>` on `&sc2730_fgu` or `vbus-supply = <&...>` on `&pmic_typec_pd`) would cause `fw_devlink` to defer both devices forever on the other variant. Instead, both charger drivers advertise `supplied_to = "sc27xx-fgu"` and register their OTG boost regulator under the shared name `"usb-otg-vbus"`, which `sc27xx_pd` resolves dynamically (with lazy lookup on VBUS transitions).
- **Dynamic USB-PD policy without a DT `power-supplies` cycle**: both `sgm41542_charger` and `bq25890_charger` (when `monitored-battery` is present) discover `tcpm-source-psy-*` and the fuel gauge dynamically via `power_supply_reg_notifier()` / `power_supply_for_each_psy()`, query peer supplies outside the charger mutex to avoid AB-BA deadlocks with `sc27xx_fuel_gauge`, and fall back to BC1.2 detection when `Rp` is default USB power.
- **`SY6970` & regmap quirks in `bq25890_charger`**: `SY6970` is register-compatible with `BQ25890` (`PN = 1` in reg `0x14[5:3]`) but stock firmware skips `REG_RST`, so the driver clears Hi-Z and enables charging without issuing a chip reset on `SY6970`. `bq25890_regmap_config` uses `REGCACHE_NONE` so self-clearing write-1 bits (`F_WD_RST` in reg `0x03`) are always issued on the bus instead of being elided by the cache.
- **Software JEITA temperature protection**: hardware JEITA is disabled on `SGM41542` (`JEITA_EN = 0`) and overridden in software on both drivers because battery temperature is read by `sc27xx_fuel_gauge` on the PMIC ADC. Both drivers poll battery temperature every 15 s while plugged in (with 3 °C hysteresis) and enforce stock-matched thermal caps, derating to 1.5 A / 1 A HV input if temperature is missing or out of range, keeping the 40 s hardware watchdog armed while charging (disabled in OTG boost and suspend), and derating charge/input currents during system suspend.

| JEITA Zone | Enter / Exit Temp | Max `ICHG` | Max `VREG` | Notes |
| :--- | :--- | :--- | :--- | :--- |
| Cold | `< 0 °C` / `>= 3 °C` | `0 mA` (disabled) | `4208 mV` | Charging disabled |
| Very cool | `< 5 °C` / `>= 8 °C` | `540 mA` | `4208 mV` | — |
| Cool | `< 12 °C` / `>= 15 °C` | `1500 mA` | `4400 mV` | — |
| Normal | `12–45 °C` | `2000 mA` (5 V) / `2900 mA` (9 V) | `4400 mV` | Full 15 W USB-PD rate |
| Warm | `>= 45 °C` / `<= 42 °C` | `1500 mA` | `4208 mV` | — |
| Hot | `>= 50 °C` / `<= 47 °C` | `0 mA` (disabled) | `4208 mV` | Charging disabled |

## Standby Current (deep sleep)

| Condition | Average |
| :--- | :--- |
| Domains forced on (`clk_ignore_unused`/`pd_ignore_unused`) | ~121 mA |
| Marlin3 ON (Wi-Fi associated, BT enabled, unplugged) | ~75–100 mA (~75 mA short `rtcwake` legs; ~100 mA long PowerDevil sleep) |
| Marlin3 OFF (`rfkill0` blocked + `sprdwl_ng` unloaded, unplugged or USB HIZ) | ~40–42 mA |

### PMU & WCN standby patches

- **Explicit domain power-off & status polling** ([`pm-domains.c`](../linux/drivers/pmdomain/sprd/pm-domains.c), [`pm-domains.h`](../linux/drivers/pmdomain/sprd/pm-domains.h), [`ums512-pm-domains.h`](../linux/drivers/pmdomain/sprd/ums512-pm-domains.h)): splits `AUTO_SHUTDOWN` (`BIT(24)`) from `FORCE_SHUTDOWN` (`BIT(25)`) so power-off clears `AUTO_SHUTDOWN` and asserts `FORCE_SHUTDOWN`, and polls each domain's hardware power-status register instead of a fixed 50 ms sleep. `PD_GPU_TOP`, `PD_MM`, `PD_AUDCP`, and `PD_PUBCP` all reach `0x7` (OFF) before `PSCI SYSTEM_SUSPEND`.
- **Parking idle `SP_SYS`** ([`pm-domains.c`](../linux/drivers/pmdomain/sprd/pm-domains.c), [`ums512.dtsi`](../linux/arch/arm64/boot/dts/sprd/ums512.dtsi)): without `pm_sys` firmware loaded, the Cortex-M4 `SP_SYS` stays held in reset (`AON_APB 0x008c[0]=1`) and never votes for deep sleep. The power-controller detects an in-reset `SP_SYS` at probe and parks its bus and PMU deep-sleep control (`AON_APB 0x0124[0]=1`, `PMU_APB 0x00cc[20]=1`).
- **`avdd12` parent sleep-rail binding** ([`wcn_boot.c`](../linux/drivers/net/wireless/uwe5622/unisocwcn/platform/wcn_boot.c)): binds `SC2730 0x1a4c[0]` (`avdd12-parent-bound-chip`) to Marlin3 chip power state rather than `WBREQ` toggling and clears `WBREQ` bindings during chip power-off.

### Key findings & open constraints

- **`~40–42 mA` Marlin3-off SoC floor**: identical when truly unplugged (`VBUS = 0 V`) and on plugged-in `SGM41542` HIZ. Board peripherals and tested blocks are ruled out: display (`ums512_dpu_kms` `full_poweroff=Y`), touch, SDHCI (`mmc1`), speaker amps (`AW88266A` `PWDN=1`), I2C sensors, `PD_GPU_TOP`/`PD_MM`/`AUDCP`/`PUBCP` (all OFF at suspend), `vddldo0`/`vddkpled`, `SC2730` `ANA_AUD_EN`, and Type-C DRP/PD clocks. Enabling `SP_SYS` full sleep bits, `PUB_SYS` light-sleep, or `PMU_APB 0x00cc[28]` / `0x0360[0]` without `PD_PUB_SYS` power-down does not trigger `CHIP_SLEEP` (status counters `0x0770`/`0x0784` stay `0`), leaving `SC2730` regulators out of hardware sleep mode.
- **`PD_PUB_SYS` / `SML` resume constraint**: setting `PMU_APB 0x006c[24]=1` (`PD_PUB_SYS AUTO_SHUTDOWN`) without `pm_sys` firmware hangs resume permanently because EL3 `SML`'s IRAM resume stub spins on `PMU_APB 0x0250 == 1`, which stock `pm_sys` (`pub_wake_irq`) restores after `PD_PUB_SYS` power-down.
- **`DCDC_MODEM` (`vddmodem`) rail sharing**: on `UMS512`, `DCDC_MODEM` supplies `AP_SYS` as well as modem domains and must remain `regulator-always-on` while awake; disabling it hangs the SoC immediately.
- **Marlin3-ON standby delta (`+32.5 mA` short-leg / up to `~100 mA` long sleep)**: active Wi-Fi/BT accounts for the gap above the `~40–42 mA` SoC floor. Full chip power-off requires both blocking `rfkill0` (`bluetooth`) and unloading `sprdwl_ng` (see [`wifi.md`](wifi.md#standby-power)).

## Power-Management Defaults & Runtime PM

- **Plasma Mobile PowerDevil ([`powerdevilrc`](../pmaports/device/testing/device-samsung-gta8/powerdevilrc))**: installed at `/etc/xdg/powerdevilrc` via `device-samsung-gta8-plasma-mobile`. Sets short power button and lid actions to suspend (`PowerButtonAction=1`, `LidAction=1`, `AutoSuspendAction=1`, `SleepMode=1`) with tight dim → DPMS off → suspend windows:
  - AC: 180 s dim / 300 s off (30 s locked) / 360 s suspend
  - Battery: 60 s dim / 120 s off (20 s locked) / 150 s suspend
  - Low battery: 30 s dim / 60 s off (15 s locked) / 90 s suspend
- **Multimedia & sensor PM**: `PD_MM`, the multimedia IOMMU, and `camsys` use runtime PM to power down when idle; `dw9714` enables its VCM rail on demand only; `bmi323` implements system sleep PM across suspend/resume.
