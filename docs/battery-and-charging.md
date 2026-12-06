# Battery Monitoring & Charging

## Hardware

| Component | Node | Driver | Notes |
| :--- | :--- | :--- | :--- |
| Fuel gauge | `&sc2730_fgu` (`SC2730` PMIC) | `sc27xx_fuel_gauge` | 10 mΩ sense resistor, NTC voltage→temperature table |
| Battery | `bat: battery` (`simple-battery`) | power-supply core | Li-ion, 6804 mAh, 4.4 V max, OCV and resistance-vs-temperature tables |
| Charger | `sgm41542_chg: charger@3b` on `&i2c4` | [`sgm41542_charger.c`](../linux/drivers/power/supply/sgm41542_charger.c) | Up to 2 A input ceiling, 4.5 V / 8.3 V VINDPM, 2.9 A max charge current, OTG VBUS regulator |

Battery state is exposed in `/sys/class/power_supply/` and used by UPower / Plasma Mobile. 15 W fast charging is supported via **USB-PD** (`9 V / 1.67 A` sink PDO, quantized to the `SGM41542` 1.6 A `IINDPM` step with `8.3 V` `VINDPM` and `2.88 A` battery charge current); proprietary `D+`/`D-` fast-charge protocols (Samsung `gpio_afc` and Unisoc `sc2730-fast-charger`) are not supported.

## Why the Patches Exist

- **`i2c-sprd` transfer/NACK enable**: the controller needs `I2C_TRANS_EN` and `I2C_NACK_EN` set, otherwise transfers to the charger are unreliable.
- **`SC2730` support in `sc27xx_fuel_gauge`**: the mainline driver only knew `SC2731`. `SC2730` has different global register offsets and needs the NTC temperature table.
- **Current sign**: `CURRENT_NOW` is negative while discharging and has to be read as signed.
- **Recalibrate every boot**: Android stores a fractional capacity in PMIC registers that does not match mainline's model. The driver ignores it and calibrates from OCV at boot; capacity is clamped to 0–100 % and `CHARGE_COUNTER` is updated with it.
- **Charger ↔ gauge link**: `&sc2730_fgu` has `power-supplies = <&sgm41542_chg>` so the gauge reports charging state from the charger.
- **Dynamic USB-PD policy without a DT `power-supplies` cycle**: `&pmic_typec_pd` already consumes `&sgm4154x_otg_vbus` (`vbus-supply`), so adding `power-supplies = <&pmic_typec_pd>` on `sgm41542_chg` would create an infinite `-EPROBE_DEFER` cycle. Instead, `sgm41542_charger` discovers `tcpm-source-psy-*` and the fuel gauge dynamically via `power_supply_reg_notifier()` / `power_supply_for_each_psy()`, updates `IINDPM`/`VINDPM`/`ICHG` outside `sgm->lock` to avoid AB-BA deadlocks with `sc27xx_fuel_gauge`, and falls back to BC1.2 detection when `Rp` is default USB power.
- **Software JEITA temperature protection**: `SGM41542` hardware JEITA is disabled (`JEITA_EN = 0`) because battery temperature is read by `sc27xx_fuel_gauge` on the PMIC ADC. `sgm41542_charger` polls battery temperature every 15 s while plugged in (with 3 °C hysteresis) and enforces stock-matched thermal caps, derating to 1.5 A / 1 A HV input if temperature is missing or out of range, keeping the 40 s hardware watchdog armed while charging, and derating charge/input currents during system suspend.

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

Even with radios off, the `UWE5622` rails and `aux0` clock stay on (see [`wifi.md`](wifi.md#standby-power)).
