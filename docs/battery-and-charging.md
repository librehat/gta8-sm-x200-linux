# Battery Monitoring & Charging

## Hardware

| Component | Node | Driver | Notes |
| :--- | :--- | :--- | :--- |
| Fuel gauge | `&sc2730_fgu` (`SC2730` PMIC) | `sc27xx_fuel_gauge` | 10 mΩ sense resistor, NTC voltage→temperature table |
| Battery | `bat: battery` (`simple-battery`) | power-supply core | Li-ion, 6804 mAh, 4.4 V max, OCV and resistance-vs-temperature tables |
| Charger | `sgm41542_chg: charger@3b` on `&i2c4` | [`sgm41542_charger.c`](../linux/drivers/power/supply/sgm41542_charger.c) | 1.5 A input limit, 4.5 V VINDPM, OTG VBUS regulator |

Battery state is exposed in `/sys/class/power_supply/` and used by UPower / Plasma Mobile. Fast charging is not supported.

## Why the Patches Exist

- **`i2c-sprd` transfer/NACK enable**: the controller needs `I2C_TRANS_EN` and `I2C_NACK_EN` set, otherwise transfers to the charger are unreliable.
- **`SC2730` support in `sc27xx_fuel_gauge`**: the mainline driver only knew `SC2731`. `SC2730` has different global register offsets and needs the NTC temperature table.
- **Current sign**: `CURRENT_NOW` is negative while discharging and has to be read as signed.
- **Recalibrate every boot**: Android stores a fractional capacity in PMIC registers that does not match mainline's model. The driver ignores it and calibrates from OCV at boot; capacity is clamped to 0–100 % and `CHARGE_COUNTER` is updated with it.
- **Charger ↔ gauge link**: `&sc2730_fgu` has `power-supplies = <&sgm41542_chg>` so the gauge reports charging state from the charger.

## Standby Current (deep sleep)

| Condition | Average |
| :--- | :--- |
| Domains forced on (`clk_ignore_unused`/`pd_ignore_unused`) | ~121 mA |
| Wi-Fi associated, BT on | ~45–50 mA |
| Wi-Fi down, BT off in UI | ~20–30 mA |

Even with radios off, the `UWE5622` rails and `aux0` clock stay on (see [`wifi.md`](wifi.md#standby-power)).
