# Sensors (`SM-X200` / `SM-X205`)

Applies to both `SM-X200` (Wi-Fi) and `SM-X205` (LTE).

## Architecture Overview

Physical sensors on the Galaxy Tab A8 are split between the Unisoc `UMS512` `PMSYS` Cortex-M4 sensor hub and a direct AP GPIO line:

| Sensor | Hardware | Kernel Driver / Interface | Status |
| :--- | :--- | :--- | :--- |
| Smart Cover / Lid | Hall effect switch (`ap_gpio 84`) | `gpio-keys` (`EV_SW` `SW_LID`, active-low) | Working |
| Accelerometer (3-axis) | Bosch `BMI320` (via `PMSYS`) | `sprd-shub-accel` (IIO kfifo) | Blocked (`TrustOS` `kernelbootcp`) |
| Gyroscope (3-axis) | Bosch `BMI320` (via `PMSYS`) | `sprd-shub-gyro` (IIO kfifo) | Blocked (`TrustOS` `kernelbootcp`) |
| Magnetometer / Compass | `QMC6308` or `MMC5603` (via `PMSYS`) | `sprd-shub-magn` / `sprd-shub-compass` (IIO kfifo) | Blocked (`TrustOS` `kernelbootcp`) |
| Ambient Light (ALS) | `dual_light` (via `PMSYS`) | `sprd-shub-light` (IIO kfifo) | Blocked (`TrustOS` `kernelbootcp`) |

Userspace (`iio-sensor-proxy`) reads IIO `kfifo` devices for auto-rotation, automatic brightness, and compass orientation once `sprd_shub` channels register.

## PMSYS Sensor Hub (`sprd_pmsys` + `sprd_sipc` + `sprd_shub`)

### Reserved memory split & DMA remapping (`0x88000000`)
- Stock `sp-ddr-mem@88000000` (`3 MiB`) is split in [`ums512-samsung-gta8.dts`](../linux/arch/arm64/boot/dts/sprd/ums512-samsung-gta8.dts) into:
  - `sipc_pmsys_region` (`0x88000000`, `256 KiB`, `shared-dma-pool`, `no-map`) for `sbuf` rings.
  - `pmsys_region` (`0x88040000`, `2.75 MiB`, `no-map`) for the Cortex-M4 runtime image (`pm_sys`).
- [`ums512.dtsi`](../linux/arch/arm64/boot/dts/sprd/ums512.dtsi) binds `&mailbox 1` (primary) and `&mailbox 6` (supplementary outbox), and sets `sprd,smem-remap = <0x18000000 0x0 0x88000000 0x08000000>` instead of DT `dma-ranges`.
  - **Why not DT `dma-ranges`:** arm64 `dma_limits_init()` scans all enabled DT nodes for `dma-ranges` and clamps global `ZONE_DMA` (`arm64_dma_phys_limit`) to `0x8fffffff`. Because that 256 MiB window is already fragmented by reserved-memory carveouts, `cma=256M` and `swiotlb` fail to reserve memory and DPU/KWin scanout fails with `-ENOMEM`.
  - [`sprd_sipc_core.c`](../linux/drivers/rpmsg/sprd_sipc_core.c) parses `sprd,smem-remap` directly into `dev->dma_range_map` before `of_dma_configure()`, preserving both full arm64 `ZONE_DMA` and `0x88000000` → `0x18000000` SMEM translation without triggering coherent-pool DMA limit warnings.

### Boot flow & TrustOS firewall blocker
- Samsung LK verifies and boots `l_agdsp`, **not** `pm_sys`: when Linux enters EL1, `AON_APB` `0x327d008c` (`SP_CORE_SOFT_RST` bit `0`) is `1` (`pmsys` held in reset).
- Stock `pm_sys` partition starts directly with raw Thumb-2 code (no `DHTB` header), and stock `sipc@d000` lists two SMEM pools: Pool 0 (`spipe_pm`, channel 4) in AON IRAM (`0x0000dc00` / CM4 `0x2000bc00`, 8 KiB) and Pool 1 in DDR (`0x88000000` / CM4 `0x18000000`, 256 KiB).
- [`sprd_pmsys.c`](../linux/drivers/remoteproc/sprd_pmsys.c) writes the 31-word `UMS512` Thumb-2 IRAM bootcode from `sprd,iram-data` into `0x00800000` and copies `sprd/pm_sys.bin` (served from `/dev/disk/by-partlabel/pm_sys` via [`90-firmware-loader.rules`](../pmaports/device/testing/device-samsung-gta8/90-firmware-loader.rules) and [`load-firmware.sh`](../pmaports/device/testing/device-samsung-gta8/load-firmware.sh)) to `0x88040000`.
- **TrustZone blocker:** Stock SPL and `TrustOS` (`tzfw`) firewall `AON_APB 0x327d008c` from Non-Secure EL1; direct writes to clear `bit 0` are silently dropped by hardware. Stock Android releases `pm_sys` (`SP_IMG`) in Secure World via the `TrustOS` TA `com.android.trusty.kernelbootcp` (`kbc_avb_verify_cm4` + `SEC_KBC_START_CP`), which requires Android's out-of-tree `Trusty` driver stack (`trusty-smc`, `trusty-virtio`, `trusty-ipc`). `sprd_pmsys_start()` reads back `0x327d008c` and returns `-EACCES` when reset remains asserted instead of leaving `remoteproc0` falsely in `running` state.
- For pre-booted subsystems, `sprd_pmsys_probe()` supports attaching in `RPROC_DETACHED` (`bit 0 == 0`) and calling `sprd_rproc_sipc_open_channels()` so the AP initiates `SMSG_TYPE_OPEN` / `SBUF_CMD_INIT`.

### Sensor power rails
- `vddldo0` and `vddkpled` (`2.8 V`) are marked `regulator-always-on` in [`ums512-samsung-gta8.dts`](../linux/arch/arm64/boot/dts/sprd/ums512-samsung-gta8.dts) to match the stock DT, preventing `regulator_init_complete()` or Wi-Fi power-down from cutting power to the sensor hub I2C devices.

## Hall Sensor & Excluded Stock DT Nodes

- **Hall effect sensor (`switch-hall`):** wired to `&ap_gpio 84` (`GPIO_ACTIVE_LOW`, `wakeup-source`, 20 ms debounce), reporting `SW_LID` (`0` open, `1` closed).
- **Excluded `&i2c4` nodes (`tcs3430@39`, `vl53l0@52`):** Unisoc `ums512_25c10` reference-board leftovers in the stock DTBO; the Tab A8 handles ambient light through `PMSYS` and has no VL53L0 ToF sensor fitted.
- **Excluded `&i2c1` SAR/grip sensors (`sx933x@28`, `hx9031a@29`):** Android cellular RF-backoff sensors with no mainline driver or Linux userspace consumer.
