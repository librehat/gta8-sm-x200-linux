# Touchscreen & Physical Buttons

Samsung ships three TDDI panel/touch combos. All share `&spi2`, reset `&ap_gpio 145` and IRQ `&eic_async 0`, so each driver checks `lcd_name=` on the kernel command line and returns `-ENODEV` **before touching the shared GPIOs** if its panel is not fitted.

All three are TDDI parts with no flash: firmware lives in SRAM and is lost whenever the display side resets. The drivers therefore re-download firmware on every resume, and the firmware has to be in the **initramfs** (probe happens there) as well as the rootfs. [`firmware-samsung-gta8/APKBUILD`](../pmaports/device/testing/firmware-samsung-gta8/APKBUILD) installs the blobs to `/usr/lib/firmware/` and lists them in a `mkinitfs` `.files` entry.

## Novatek `NT36523B` — Working

- `touchscreen@1` on `&spi2` CS1, `"novatek,NVT-ts-spi-a8"`, 9.6 MHz, firmware `nt36523b_qc_inx_fw.bin`.
- Driver: [`novatek_nt36xxx`](../linux/drivers/input/touchscreen/novatek_nt36xxx/) (downstream-derived host-download SPI driver), input device `sec_touchscreen`.

**Why the patches exist**
- **`spi-sprd`**: full-duplex transfers, zero word-delay and `num_chipselect` (CS1) were broken in mainline, and 4-wire PIO TX-only transfers stall waiting on `TX_END_IRQ` on short writes (breaking `spidev` and Himax commands). [`spi-sprd.c`](../linux/drivers/spi/spi-sprd.c) routes 4-wire PIO TX-only transfers through `TX+RX` with RX FIFO draining, clears all IRQ flags cleanly, sets default `CTL3`/`CTL6` FIFO thresholds and a `0x09` `CTL5` interval floor, and enforces a 10 ms minimum timeout.
- **ESD work on an unbound workqueue, ratelimited checksum dumps, `pr_debug` touch prints**: avoids stalls and log spam around early boot, touch press/release events (which otherwise block on synchronous `ttyS1` UART console output), and USB state changes. Console `loglevel=4` in [`kernel-cmdline.conf`](../pmaports/device/testing/device-samsung-gta8/kernel-cmdline.conf) keeps routine `pr_info` messages in `dmesg`/`ramoops` without stalling serial output.
- **Suspend does not send deep standby (`0x11`)**: the DPU driver never pulses display `RESX` on resume, and sending `0x11` without it locks the shared die into SPI reload storms (`0xA1`/`0xFD`) with display flicker. Suspend just cancels work and masks the IRQ; resume does a full firmware download 50 ms after panel sleep-out.
- **Not a wakeup source by default** (only with `aot_enable`), to avoid accidental wakes.
- **`power_supply` notifier returns `NOTIFY_DONE`/`NOTIFY_OK`**: the downstream `nvt_charger_notifier_callback()` called `power_supply_get_by_name("usb")` and returned `-EINVAL` when absent, which sets `NOTIFY_STOP_MASK` and aborts the `power_supply_notifier` chain for downstream listeners such as `sgm41542_charger`. It now inspects the `power_supply` passed in the notifier (matching `sgm4154x-charger`), puts references in `nvt_charger_init()`, and never returns a negative errno.

## Himax `HX83102E` — Working

- `touchscreen@0` on `&spi2` CS0, `"himax,hx83102e-spi"`, SPI mode 3, 9.6 MHz.
- Driver: [`himax_hx83102e_spi.c`](../linux/drivers/input/touchscreen/himax_hx83102e_spi.c), a mainline-style zero-flash driver verified on hardware (`83102E rev 00`, firmware upload and touch reporting).
- Firmware is chosen from `lcd_name=` (unless DT `firmware-name` overrides it):

| `lcd_name=` | Firmware |
| :--- | :--- |
| `lcd_hx83102e_xy_hsd_mipi_hdp` | `hx83102e_xy_hsd_firmware.bin` |
| `lcd_hx83102e_ls_hsd_mipi_hdp` | `hx83102e_ls_hsd_firmware.bin` |
| `lcd_hx83102e_xy_inx_mipi_hdp` | `hx83102e_xy_inx_firmware.bin` |
| `lcd_hx83102e_inx_mipi_hdp` | `hx83102e_inx_firmware.bin` |

- Firmware is requested asynchronously and retried (every 2 s, up to 12×) so it can still load after `switch_root`. The upload is CRC-checked and the image is cached in RAM for reloads on resume.
- Like Novatek, suspend sends no standby command; resume reloads SRAM 50 ms after panel sleep-out.

## FocalTech `FT8201AB` (BOE) — Pending hardware verification

- `touchscreen@2` on `&spi2` CS2, `"focaltech,ft8201ab-spi"`, SPI mode 0, 6 MHz, `lcd_name=lcd_ft8201ab_boe_boe_mipi_hdp`, firmware `focaltech_ts_fw_boe.bin`.
- Driver: [`focaltech_ft8201ab_spi.c`](../linux/drivers/input/touchscreen/focaltech_ft8201ab_spi.c), a mainline-style zero-flash SPI driver using FocalTech's SPI v2 framing (with CRC-16/KERMIT read checks) and PRAM host-download with AL2-FCS ECC verification.
- **Why `edt-ft5x06` does not apply**: mainline `edt-ft5x06` only supports I2C controllers, whereas Samsung wires the `FT8201AB` TDDI on `&spi2` with zero-flash PRAM boot rather than I2C.
- Like Himax and Novatek, firmware is requested asynchronously (retried every 2 s, up to 12×) and cached in RAM. The IRQ handler detects `0xEF` SRAM loss and reloads PRAM if the chip dropped back to ROM boot; suspend sends no standby command and resume reloads firmware 50 ms after panel sleep-out.

## Physical Buttons (`gpio-keys`) — Working

| Key | Line | Polarity |
| :--- | :--- | :--- |
| Power | `&pmic_eic 1` | active-low |
| Volume Up | `&ap_gpio 125` | active-low |
| Volume Down | `&pmic_eic 4` | **active-high** |

All three are wakeup sources. Volume Down's inverted polarity is a common gotcha.
