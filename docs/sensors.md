# Sensors (`SM-X200` / `SM-X205`)

Applies to both `SM-X200` (Wi-Fi) and `SM-X205` (LTE).

## Architecture Overview

Sensors on the Galaxy Tab A8 are driven directly by Linux over AP `I2C0` (`0x70300000`) with mainline IIO drivers plus a direct AP GPIO for the smart-cover Hall switch:

| Sensor | Hardware | Kernel Driver / Interface | Status |
| :--- | :--- | :--- | :--- |
| Smart Cover / Lid | Hall effect switch (`ap_gpio 84`) | `gpio-keys` (`EV_SW` `SW_LID`, active-low) | Working |
| Accelerometer + Gyroscope | Bosch `BMI320` (`&i2c0` `0x69`) | [`bmi323_i2c.c`](../linux/drivers/iio/imu/bmi323/bmi323_i2c.c) (`bosch,bmi320`, `CHIP_ID` `0x41`) | Working |
| Magnetometer / Compass | `QMC6308` (`0x2c`) or `MMC5603` (`0x30`) on `&i2c0` | `qmc6308` / `mmc5633` (mainline IIO) | Working |
| Ambient Light (ALS) | `LTR-578ALS` (`0x53`) + `STK3311A` (`0x48`) on `&i2c0` | `ltrf216a` (`liteon,ltr308`) / `stk3310` (`sensortek,stk3311`) | Working |

Userspace (`iio-sensor-proxy`) reads `/sys/bus/iio/devices/iio:device*` directly for screen auto-rotation and adaptive brightness.

### Userspace (KWin & `iio-sensor-proxy`)
- `device-samsung-gta8-kwin` seeds a default `autoBrightnessCurve` in [`kwinoutputconfig.json`](../pmaports/device/testing/device-samsung-gta8/kwinoutputconfig.json) so fresh installs scale brightness with lux instead of clamping at 100%; KWin dynamically adapts the curve from manual brightness slider adjustments while Automatic Brightness is enabled.

## Direct AP I2C Routing (`&i2c0`)

### Pinmux switching (`PIN_CTRL_REGS + 0x18`)
- At boot, `PIN_CTRL_REGS` (`0x32450000 + 0x18`) holds `0x00197040`, connecting the sensor hub I2C pads to the Cortex-M4 (`SP_I2C0`) while `AP_I2C0` (`0x70300000`) points to cameras (`0x040`).
- Writing `[11:0] = 0x101` (`0x00197101`, identical to Samsung LK's `sprd_sensor_get_id_name()`) switches `AP_I2C0` directly onto the sensor pads (`SCL2/SDA2`).
- [`ums512.dtsi`](../linux/arch/arm64/boot/dts/sprd/ums512.dtsi) and [`ums512-samsung-gta8.dts`](../linux/arch/arm64/boot/dts/sprd/ums512-samsung-gta8.dts) wrap `&i2c0` with an `i2c-mux` controlled by `mmio-mux` (`&i2c0_mux` on `PIN_CTRL_REGS + 0x18`), dynamically switching `&i2c0` between cameras (`i2c@40` → `i2c-6`) and IIO sensors (`i2c@101` → `i2c-7`) on each transfer and across runtime/system resume.

### Sensor variants & downstream patches
- **Bosch `BMI320` (`0x69`):** Stock `prodnv/sensorhub/shub_fw_accelerometer_bmi320` and `shub_fw_gyroscope_bmi320` confirm Bosch `BMI320` uses the `BMI323` register map (`0x00` chip ID with 2 I2C dummy bytes) but reports chip ID `0x41` instead of `0x43`. [`bmi323.h`](../linux/drivers/iio/imu/bmi323/bmi323.h), [`bmi323_core.c`](../linux/drivers/iio/imu/bmi323/bmi323_core.c), and [`bmi323_i2c.c`](../linux/drivers/iio/imu/bmi323/bmi323_i2c.c) add `bosch,bmi320` and accept both `0x43` and `0x41`.
- **IMU orientation (`mount-matrix`):** `imu@69` sets `mount-matrix = "0", "1", "0", "-1", "0", "0", "0", "0", "1"` in [`ums512-samsung-gta8.dts`](../linux/arch/arm64/boot/dts/sprd/ums512-samsung-gta8.dts) to rotate the PCB-mounted `BMI320` 90° into the native `1200×1920` panel frame so `iio-sensor-proxy` and KWin 6.8 auto-rotate align across all four orientations. `qmc6308` currently uses the identity matrix pending compass calibration.
- **Magnetometer (`0x2c` / `0x30`):** Stock LK probes `qmc6308` (`0x2c`, `CHIP_ID = 0x80`, fitted on verified `SM-X200`) and second-source `mmc5603` (`0x30`, `CHIP_ID = 0x10`), handled by mainline `qmc6308` and `mmc5633`.
- **Ambient Light (`0x53` / `0x48`):** Stock `prodnv/sensorhub/` descriptors define Lite-On `ltr578als` at `0x53` (`PART_ID = 0xb1` at `0x06`, handled by mainline `ltrf216a` as `liteon,ltr308`) and Sensortek `stk3x1x` at `0x48` (`CHIP_ID = 0x15`, handled by mainline `stk3310` as `sensortek,stk3311`). `SM-X200` populates both front light sensors (stock `dual_light`); `iio-sensor-proxy` reads live lux from `stk3310` and safely ignores its unused proximity channel because no `PROXIMITY_NEAR_LEVEL` udev property is set.

### Sensor power rails
- `vddldo0` and `vddkpled` (`2.8 V`) are marked `regulator-always-on` in [`ums512-samsung-gta8.dts`](../linux/arch/arm64/boot/dts/sprd/ums512-samsung-gta8.dts) to match the stock DT, preventing `regulator_init_complete()` or Wi-Fi power-down from cutting power to the sensor I2C devices. `BMI320` also references `vdd-supply = <&vddldo0>` and `vddio-supply = <&avdd18>`.

## Why `PMSYS` (`sprd_pmsys` + `sprd_sipc` + `sprd_shub`) Is Disabled

- Samsung LK verifies and boots `l_agdsp`, **not** `pm_sys`: when Linux enters EL1, `AON_APB` `0x327d008c` (`SP_CORE_SOFT_RST` bit `0`) is `1`.
- Stock SPL and `TrustOS` (`tzfw`) firewall `AON_APB 0x327d008c` from Non-Secure EL1; direct writes to clear `bit 0` are silently dropped by hardware (`sprd_pmsys` reads back `0x327d008c` and returns `-EACCES`). Releasing `pm_sys` from reset in Secure World requires calling the `TrustOS` `com.android.trusty.kernelbootcp` TA via Android's out-of-tree `Trusty` driver stack (`trusty-smc`, `trusty-virtio`, `trusty-ipc`).
- Because `&i2c0` provides direct access to the same physical I2C sensors with 100% mainline IIO drivers, `&pmsys` remains disabled in [`ums512.dtsi`](../linux/arch/arm64/boot/dts/sprd/ums512.dtsi).
- Stock `sp-ddr-mem@88000000` (`3 MiB`) remains `no-map` in [`ums512-samsung-gta8.dts`](../linux/arch/arm64/boot/dts/sprd/ums512-samsung-gta8.dts) (`sipc_pmsys_region` + `pmsys_region`), and [`sprd_sipc_core.c`](../linux/drivers/rpmsg/sprd_sipc_core.c) uses `sprd,smem-remap` instead of DT `dma-ranges` because DT `dma-ranges` on `pmsys` causes arm64 `dma_limits_init()` to clamp global `ZONE_DMA` to `0x8fffffff`, breaking `cma=256M`, `swiotlb`, and DPU scanout.

## Hall Sensor & Excluded Stock DT Nodes

- **Hall effect sensor (`switch-hall`):** wired to `&ap_gpio 84` (`GPIO_ACTIVE_LOW`, `wakeup-source`, 20 ms debounce), reporting `SW_LID` (`0` open, `1` closed).
- **Excluded `&i2c4` nodes (`tcs3430@39`, `vl53l0@52`):** Unisoc `ums512_25c10` reference-board leftovers in the stock DTBO; the Tab A8 has neither chip on `i2c4`.
- **Excluded `&i2c1` SAR/grip sensors (`sx933x@28`, `hx9031a@29`):** Android cellular RF-backoff sensors with no mainline driver or Linux userspace consumer.
