# Display & GPU

## Display (`ums512_dpu_kms`)

### Hardware
- Panel: 1200×1920@60 MIPI-DSI video mode, mounted rotated (`rotation = <90>`). Panel vendors vary by unit (`nt36523b`, `hx83102e`, `ft8201ab`); LK reports the fitted one via `lcd_name=` on the kernel command line.
- Driver: [`ums512_dpu_kms.c`](../linux/drivers/gpu/drm/sprd/ums512_dpu_kms.c) (`"sprd,ums512-dpu-kms"`), a KMS driver for the DPU r4p0 with 4 planes, linear scanout from CMA (`cma=256M`), DCS backlight and DPMS/suspend support.

### Why a custom DPU driver
Bringing up DSI from scratch would need a per-vendor init sequence for every panel Samsung fits. Instead, `ums512_dpu_kms` **adopts the video link LK already set up** and only sends DCS commands (backlight, sleep in/out) in LP mode during blanking. This makes it work on all panel variants without per-panel init sequences. A `novatek-nt36523` panel driver is kept for reference only.

### DT handoff
- `framebuffer@9e000000` in `chosen` is `disabled` so `simpledrm` does not bind; the DPU driver gets it via `sprd,boot-framebuffer`.
- Upstream `&disp`, `&dpu`, `&iommu_disp` and `&dsi` are disabled so the new driver exclusively owns the DPU registers, IOMMU, DSI command range and IRQ.

### Gotchas
- **DPMS off ≠ panel sleep**: DPMS off only zeroes the backlight and blanks layers. The `NT36523B` is a TDDI part, so putting the glass to sleep would also wipe the touch controller SRAM.
- **System suspend** additionally sends Display Off + Sleep In (`panel_sleep=1`, saves ~95 mA). On `nt36523b`, `full_poweroff=1` (default) also powers down DPU, DSI, D-PHY, clocks and panel rails so `PD_AP_SYS` can switch off, then re-initialises everything on resume.
- **Registers without reset values**: after `PD_AP_SYS` power-off, `DPU_ENHANCE_CFG`, `WB_CTRL` and `WB_CFG` come back with random contents and corrupt colours, so resume clears them explicitly. Resume also re-runs `DPU_CFG2` init, drains the LP FIFO, checks the D-PHY PLL lock and starts the DPU before userspace re-enables the CRTC.
- **Partial resume (no full power-off)** must send the `nt36523b` unlock sequence before Sleep Out / Display On.
- **Orientation & scaling**: `rotation = <90>` becomes the DRM `panel orientation` property (`Right Side Up`), which rotates fbcon, Plymouth and compositors to 1920×1200 landscape. `device-samsung-gta8-kwin` installs [`kwinoutputconfig.json`](../pmaports/device/testing/device-samsung-gta8/kwinoutputconfig.json) containing both `"outputs"` (150 % scale, `Rotated270` for `DSI-1`, default `autoBrightnessCurve`) and the `"setups"` block required by KWin's `OutputConfigurationStore::load()` as the first-boot default.
- **No KWin env overrides needed**: KWin picks `card0` (DPU) as KMS, skips render-only `card1` (Panfrost) and renders on `renderD128`. The DPU has no cursor plane, so software cursor is used automatically.

---

## GPU (Mali-G52 MP2 / `panfrost`)

- `&gpu` (`"sprd,ums512-mali"`, `mali-supply = <&vddgpu>`) with Mesa `panfrost`.
- DVFS: 5 OPPs, 384–850 MHz at 700–800 mV, via Panfrost devfreq (`99-samsung-gta8-gpu-devfreq.rules` lowers `polling_interval` to `20 ms` for faster ramp-up).

### Why the patches exist
- **Power domains & clock runtime PM** (`pmdomain-sprd`, `ums512-clk`): lets `PD_MM` turn off when idle. `gpu_top` stays powered across runtime idle because `sprd_pmu` power transitions take ~50 ms and would lose the `gpu_clk` mux/divider state; Panfrost's own runtime PM still gates the Mali cores.
- **`vddgpu` is `regulator-always-on`** and Panfrost unprepares its clocks on system suspend, so resume never touches `gpu_clk` MMIO while unpowered.
- **`clk-sprd` composite clocks**: `determine_rate` considers every mux parent (needed to reach all GPU OPPs from different PLLs), rate/parent changes are sequenced safely, and gate/mux/div use `regmap_update_bits()` because several clocks share one register (e.g. `gpu-core-gate` and `gpu-core-clk`).
- **Panfrost stability fixes** shared with UMS9230 (clock gating, job handling).
- **PRIME `madvise`**: `PANFROST_MADV_DONTNEED` is rejected on shared (PRIME/flink) BOs and shared BOs are forced back to `WILLNEED`. Without this, multi-client WebGL (e.g. Angelfish) hits a `WARN_ON` in Panfrost.
- **Random page faults / compositor crashes** were caused by allocations in TrustZone-firewalled RAM, not by the GPU itself — see the `no-map` carveouts in [`boot.md`](boot.md).
