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
| Wi-Fi associated, BT on | ~45–50 mA |
| Wi-Fi down, BT off in UI | ~20–30 mA |

Even with radios off, `vddsim2`, `vddkpled`, and `aux0` remain active while `WBREQ` gates `vddwcn`/`vddwifipa` (see [`wifi.md`](wifi.md#standby-power)).

## Power-Management Defaults & Runtime PM

- **Plasma Mobile PowerDevil ([`powerdevilrc`](../pmaports/device/testing/device-samsung-gta8/powerdevilrc))**: installed at `/etc/xdg/powerdevilrc` via `device-samsung-gta8-plasma-mobile`. Sets short power button and lid actions to suspend (`PowerButtonAction=1`, `LidAction=1`, `AutoSuspendAction=1`, `SleepMode=1`) with tight dim → DPMS off → suspend windows:
  - AC: 180 s dim / 300 s off (30 s locked) / 360 s suspend
  - Battery: 60 s dim / 120 s off (20 s locked) / 150 s suspend
  - Low battery: 30 s dim / 60 s off (15 s locked) / 90 s suspend
- **Multimedia & sensor PM**: `PD_MM`, the multimedia IOMMU, and `camsys` use runtime PM to power down when idle; `dw9714` enables its VCM rail on demand only; `bmi323` implements system sleep PM across suspend/resume.
