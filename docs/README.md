# Hardware Support & Quirks (`SM-X200` / `SM-X205`)

Technical notes for **Nura Edge** (postmarketOS-based) on the **Samsung Galaxy Tab A8 10.5 (2021)**, `SM-X200` (Wi-Fi) and `SM-X205` (LTE). Both models share the **Unisoc Tiger T618** (`UMS512` / `sharkl5pro`) board, DTB and kernel (mainline **Linux v7.3**); the `SM-X205` cellular modem is not supported.

Each document describes the hardware, the quirks and gotchas, and *why* the downstream patches in `linux/` and `pmaports/` exist. They describe the current state, not the history of how it was reached.

## Subsystem Index

| Hardware | Document | Kernel Driver / Userspace | Status |
| :--- | :--- | :--- | :--- |
| Boot, SoC, Watchdog & Ramoops | [`boot.md`](boot.md) | `LK` handoff, `reloc.S`, `dtbo-noop`, `sc27xx_wdt`, `sc27xx-poweroff`, `ramoops` | Working |
| CPUFreq & Hardware DVFS | [`cpufreq-and-dvfs.md`](cpufreq-and-dvfs.md) | `sprd-ums512-cpufreq`, `i2c-sprd-hw`, `fan53555`, EAS | Working |
| Storage (eMMC & microSD) | [`storage.md`](storage.md) | `sdhci-sprd` | Working |
| USB Dual-Role (OTG Host & Peripheral) | [`usb.md`](usb.md) | `musb-sprd`, `phy-sprd-usb2`, `sc27xx_pd`, ConfigFS gadget | Working |
| Display & GPU | [`display-and-gpu.md`](display-and-gpu.md) | `ums512_dpu_kms`, `panfrost` | Working |
| Touchscreen & Buttons | [`touchscreen.md`](touchscreen.md) | `nt36xxx`, `himax_hx83102e_spi`, `gpio-keys` | Working (Himax untested) |
| Battery & Charging | [`battery-and-charging.md`](battery-and-charging.md) | `sc27xx_fuel_gauge`, `sgm41542_charger` | Working |
| Wi-Fi (`UWE5622`) | [`wifi.md`](wifi.md) | `uwe5622_bsp_sdio`, `sprdwl_ng` | Working |
| Bluetooth (`UWE5622`) | [`bluetooth.md`](bluetooth.md) | `sprdbt_tty`, `hci_uart`, `sprd-bt-attach` | Working |
| Audio (`AGDSP` + Quad `AW88266A`) | [`audio.md`](audio.md) | `sprd-agdsp`, `vbc-v4-dsp`, `sc2730`, `aw88261`, UCM2 | Working (3.5 mm jack auto-detect pending) |
| Sensors (`PMSYS` Hub & Hall) | [`sensors.md`](sensors.md) | `sprd_pmsys`, `sprd_sipc`, `sprd_shub`, `gpio-keys` (`SW_LID`) | Hall working; `PMSYS` sensors blocked (`TrustOS`) |
