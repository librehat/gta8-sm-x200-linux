# Boot, SoC Platform, Watchdog & Crash Logging

## Overview

- **Board DTS**: [`ums512-samsung-gta8.dts`](../linux/arch/arm64/boot/dts/sprd/ums512-samsung-gta8.dts), compatible `"samsung,gta8", "sprd,ums512"`. One DTB covers both `SM-X200` and `SM-X205`.
- **SoC**: `UMS512` (2× Cortex-A75 + 6× Cortex-A55), `SC2730` PMIC over ADI. 3 GB and 4 GB RAM variants exist; the DTS declares 4 GiB at `0x80000000`.
- **Mainline coverage**: SMP, GICv3, timers, clocks, pinctrl, mailbox, DMA, I2C/SPI, serial and the `SC2730` regulator driver are all in `v7.3` — no out-of-tree PMIC regulator patches.
- **Console**: `ttyS1` (`&uart1`, `0x70100000`), `earlycon=sprd_serial,0x70100000,115200n8`.

## Bootloader (LK) Gotchas

### LK merges a DTBO — flash `dtbo-noop.img`
Samsung LK always picks a DTBO entry by `sprd,board_id = <0x1100>` and overlays it onto the DTB passed to Linux. The stock Android overlay corrupts a mainline DT, so [`tools/dtbo-noop.dts`](../tools/dtbo-noop.dts) builds an empty overlay that [`tools/extract-firmware.sh`](../tools/extract-firmware.sh) packages (DT table + AVB footer, 8 MiB) as `firmware/dtbo-noop.img`. Flash it once with `./tools/flash-gta8.sh ... --with-dtbo`.

### 2 MiB alignment shim (`reloc.S`)
LK loads the kernel at a stock-style `text_offset = 0x80000` that is not 2 MiB aligned, which mainline arm64 requires. [`tools/reloc.S`](../tools/reloc.S) is a small stub prepended to `Image` that copies the kernel up to the next 2 MiB boundary, flushes caches and jumps to it with `x0`–`x3` (DTB pointer) preserved.

### AVB footer is required even when unlocked
LK verifies an AVB hash footer on the 64 MiB `boot` partition. [`postprocess-bootimg.sh`](../pmaports/device/testing/device-samsung-gta8/postprocess-bootimg.sh) adds one with `avbtool add_hash_footer --algorithm NONE`.

### LK arms the PMIC watchdog
LK starts the `SC2730` watchdog before jumping to Linux; if nothing services it, the tablet resets shortly after boot. The `sc2730-wdt` MFD cell is enabled with `CONFIG_SC27XX_WATCHDOG`, and the AP watchdog (`&ap_wdt`) is disabled. Poweroff/reboot go through the `SC2730` poweroff/reset cells. `sc27xx` MFD children get an empty DMA mask to silence spurious DMA warnings.

## Kernel Command Line

[`kernel-cmdline.conf`](../pmaports/device/testing/device-samsung-gta8/kernel-cmdline.conf) sets `cma=256M` for DPU scanout buffers and `loglevel=4` so routine `pr_info` logs remain in `dmesg`/`ramoops` without stalling synchronous `ttyS1` UART output. `clk_ignore_unused` / `pd_ignore_unused` are **not** needed: clock runtime PM and correct gating of SDIO/eMMC `2x_enable` and `mm` clocks keep in-use domains alive while letting `PD_MM` and `PD_AP_SYS` power off (required for deep sleep).

## Memory & Scheduling Tuning

- **`CONFIG_NR_CPUS=8`**: trims per-CPU and `cpumask_t` allocations to the 8-core SoC.
- **MGLRU & THP**: `CONFIG_LRU_GEN_ENABLED=y` improves page reclaim under 4 GiB memory pressure, and `CONFIG_TRANSPARENT_HUGEPAGE_MADVISE=y` avoids `ShmemHugePages` bloat from eager `always` allocations.
- **ZRAM**: [`deviceinfo`](../pmaports/device/testing/device-samsung-gta8/deviceinfo) sets `deviceinfo_zram_swap_algo="lz4"` for faster swap compression/decompression than `zstd`.

## Reserved Memory

- `reserved-memory` mirrors the stock hardware map (`firmware/hardware_map.txt`): modem, audio, SIPC, TOS/SML, `sec_debug`, boot framebuffer, etc.
- **TrustZone-firewalled high RAM — must be `no-map`**: `drm-mem@e32ae000`, `faceid-mem@efaae000`, `vdsp-mem@f09ae000`, `framebuffer-mem@fd708000`, `writeback-mem@ff562000`. They only show up in the stock *live* FDT (`/proc/device-tree` on Android), not in the decompiled DTB. Non-secure writes there are silently dropped and read back as zeros; if the buddy/CMA allocator hands them out you get random userspace crashes, page-cache corruption and Panfrost page faults.
- **`ramoops@fff80000`** (256 KiB, 32 KiB each for records/console/pmsg). If a boot dies before USB networking, warm-reboot into recovery (TWRP/OrangeFox) or stock and read `/sys/fs/pstore/`.
