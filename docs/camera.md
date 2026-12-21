# Camera (`SM-X200` / `SM-X205`)

Applies to both `SM-X200` (Wi-Fi) and `SM-X205` (LTE).

## Hardware Overview

### SoC Pipeline Blocks
| Block | Address | Kernel Driver / DT Node | Notes |
| :--- | :--- | :--- | :--- |
| CSI-2 / DCAM frontend | `0x62300000` | [`camsys.c`](../linux/drivers/media/platform/sprd/camsys/camsys.c), [`hw-ums512.c`](../linux/drivers/media/platform/sprd/camsys/hw-ums512.c) (`&camsys`) | 3 CSI PHYs, 2 DCAM paths (`/dev/media0`, `video0..7`) |
| DCAM IOMMU | `0x62200000` | `&iommu_dcam` | Attached to `PD_MM` |
| ISP2.6 M2M | `0x62000000` | [`isp.c`](../linux/drivers/media/platform/sprd/isp/isp.c), [`isp-hw-ums512.c`](../linux/drivers/media/platform/sprd/isp/isp-hw-ums512.c) (`&isp`) | 4 ISP contexts (`/dev/media1`, `video8..19`); V4L2 M2M working, not yet wired in `libcamera` |
| ISP IOMMU | `0x62100000` | `&iommu_isp` | Attached to `PD_MM` |
| Pinmux I2C mux | `PIN_CTRL_REGS + 0x18` | `&i2c0_mux` (`mmio-mux`) + `&i2c0` | Switches `AP_I2C0` between cameras (`0x040`) and sensors (`0x101`) |

### Factory Camera Modules
Stock `/vendor/etc/sensor_config.xml` lists multiple second-sourced modules across production lots:

| Role / Slot | Bus / CSI / MCLK | Sensor & VCM (7-bit I2C) | Status |
| :--- | :--- | :--- | :--- |
| Rear 8 MP AF (Slot 0) | `i2c-6`, 4-lane CSI0, `sensor0` 24 MHz, `ap_gpio 44` reset (low), `ap_gpio 46` power-down | `GC08A3` (`0x31`) + `CN3927V` VCM (`0x0c`, `dongwoon,dw9714`) | Working (~28 fps capture, orientation, continuous AF) |
| Rear 8 MP AF (alt) | Same as above | `HI846` (`0x21`) + `FP5510` VCM (`0x0c`) | Wired in DT; untested (`-EIO` on `GC08A3` unit) |
| Rear 8 MP AF (alt) | Same as above | `GC8034` + `GT9769` VCM; `HI846` + `GT9772` VCM | Not yet wired |
| Front 5 MP FF (Slot 1) | `i2c-6`, 2-lane CSI1, `sensor1` 19.2 MHz, `ap_gpio 45` reset (low) | `HI556` (`0x28`) | Wired in DT; untested (`-EIO` on `GC08A3`/`GC5035` unit) |
| Front 5 MP FF (alt) | Same as above | `GC5035` (`0x6e` / `0x7e`) | Not yet wired |

Shared PMIC LDO rails are pinned to exact voltages in [`ums512-samsung-gta8.dts`](../linux/arch/arm64/boot/dts/sprd/ums512-samsung-gta8.dts) because mainline sensor and VCM drivers only toggle `regulator_enable()` without calling `regulator_set_voltage()`: `vddcamio` (`1.8 V`), `vddcama0`/`vddcama1` (`2.8 V`), `vddcamd0`/`vddcamd1` (`1.2 V`), and `vddcammot` (`2.8 V`).

---

## Kernel Architecture & Downstream Patches

- **Dynamic `AP_I2C0` multiplexing:** `&i2c0_mux` (`mmio-mux`) drives `i2c-mux` over `&i2c0` in [`ums512.dtsi`](../linux/arch/arm64/boot/dts/sprd/ums512.dtsi) and [`ums512-samsung-gta8.dts`](../linux/arch/arm64/boot/dts/sprd/ums512-samsung-gta8.dts), letting camera probing/VCM I2C on `i2c@40` (`i2c-6`) coexist cleanly with direct IIO sensors on `i2c@101` (`i2c-7`).
- **MM clocks & resets:**
  - [`ums512-clk.c`](../linux/drivers/clk/sprd/ums512-clk.c) chains `isppll` from `&isppll_gate.common.hw` rather than raw `ext-26m` so `CLK_ISPPLL_468M` is gated on properly and never leaves MM consumers clocked at `0 Hz` (which hangs AXI during `isp`/`camsys` probe), and saves/restores `mm_clk` (`0x20..0x54`) and `mm_gate` (`0x00`, `0x08`) registers across `PD_MM` power-off so MM clock parents and gate bits survive deep sleep.
  - [`ums512.dtsi`](../linux/arch/arm64/boot/dts/sprd/ums512.dtsi) parents `CLK_MM_AHB` on `CLK_TWPLL_153M6`, `CLK_MM_MTX` on `CLK_TWPLL_512M`, and `CLK_ISP` on `CLK_TWPLL_512M`, and adds MM AHB reset lines and gate parents.
- **IOMMU suspend/resume (`sprd-iommu`):**
  - [`sprd-iommu.c`](../linux/drivers/iommu/sprd-iommu.c) implements system suspend/resume (`DEFINE_SIMPLE_DEV_PM_OPS`) to disable `iommu_dcam`/`iommu_isp` and their gate clocks on suspend, and re-enable clocks, reprogram attached domain registers (`FIRST_PPN`, `FIRST_VPN`, `VPN_RANGE`, `DEFAULT_PPN`, `CFG`), and flush the TLB on resume so MM-domain IOMMU accesses after deep sleep do not trigger `SError` bus faults.
- **`sprd-camsys` UMS512 adaptation:**
  - [`hw-ums512.c`](../linux/drivers/media/platform/sprd/camsys/hw-ums512.c) adds UMS512 CSI/DCAM glue with `CAMSYS_CSI_2LANE`, 2-lane CSI1 (`sprd_csi1`), and fixed 1:1 `CSI0→DCAM0` / `CSI1→DCAM1` linking.
  - `sprd_csi_set_fmt()` and `sprd_dcam_set_fmt()` write back active pad formats so `libcamera` format propagation matches the configured sensor `SRGGB10_1X10` format (`1632×1224` or `3264×2448`).
  - [`camsys.c`](../linux/drivers/media/platform/sprd/camsys/camsys.c) allocates one `v4l2_async_notifier` per DT endpoint with a `.complete` callback calling `v4l2_device_register_subdev_nodes()`, allowing each fitted sensor and its ancillary `lens-focus` (`dw9714`) subdev to finish binding and receive `/dev/v4l-subdev*` nodes independently of absent second-source sensors.
- **Sensors & VCM:**
  - [`gc08a3.c`](../linux/drivers/media/i2c/gc08a3.c) adds `V4L2_SEL_TGT_NATIVE_SIZE` support required by `libcamera` `CameraSensorLegacy`, plus a 4-lane `1632×1224@30fps` 2×2 binned full-FOV mode (`V4L2_SEL_TGT_CROP` `3264×2448`, extracted from stock `libsensor_a803_gc08a3_backxl.so`, including PLL relock and `cisctl` reset).
  - [`hi556.c`](../linux/drivers/media/i2c/hi556.c) adds an `of_device_id` match table.
  - `camera-lens@c` (`dongwoon,dw9714`, `vcc-supply = <&vddcammot>`) drives the `CN3927V` 10-bit VCM DAC (`0..1023`) and is linked via `lens-focus` on `camera@31` (`gc08a3`) and `camera@21` (`hi846`). `dw9714` gates `vddcammot` (`2.8 V`) on non-zero focus and ramps smoothly down to `0` on park; `sprd-camsys` resets ancillary lens subdevs back to `0` on `STREAMOFF` so `vddcammot` powers down whenever capture stops, even if userspace exits without resetting focus.
- **Hardware ISP (`sprd-isp`):**
  - [`isp-hw-ums512.c`](../linux/drivers/media/platform/sprd/isp/isp-hw-ums512.c) adds ISP2.6 register init and per-context format setup (`ISP_BP_*_PIXEL_RDY` bypass bits in `ISP_CFG_PARAMETER`, `ISP_ARBITER_ENDIAN_COMM`, `ISP_COMMON_SHADOW_CTRL_CH0`, per-context `ISP_INT_ALL_DONE_CTRL`, pipeline dispatch/timing defaults, and store shadow/read control `ISP_STORE_READ_CTRL`/`ISP_STORE_SHADOW_CLR*` in `ums512_isp_cfg_map`). Without `ISP_BP_*_PIXEL_RDY`, offline M2M stalls waiting for online pixel-ready handshakes and never asserts `ISP_IRQ_ALL_DONE`.
  - [`isp-hw-ums9230.c`](../linux/drivers/media/platform/sprd/isp/isp-hw-ums9230.c) writes `ISP_CFG0_BUF`/`ISP_CFG1_BUF` before enabling `ISP_CFG_PARAMETER`, re-runs `init_regs()` after hardware reset in `sprd_isp_hw_stop()`, and logs `ISP_IRQ_CFG_ERR`/`ISP_IRQ_MMU_ERR`/`ISP_IRQ_AXI_TIMEOUT`.
  - [`isp.c`](../linux/drivers/media/platform/sprd/isp/isp.c) allocates persistent IRQ names via `devm_kasprintf()`, requests IRQs after enabling clocks with pending `ISP_INT_CLR0` cleared before `ISP_INT_EN0`, checks `ctx->cfg_dma_addr` alignment, stops hardware in `sprd_isp_try_stop()` once no context is streaming so `STREAMOFF` never deadlocks, and wires `SET_SYSTEM_SLEEP_PM_OPS(pm_runtime_force_suspend, pm_runtime_force_resume)` so active ISP contexts suspend and re-run `init_regs()` on resume.

---

## Userspace (`libcamera` & `plasma-camera`)

### `libcamera` (`pmaports/temp/libcamera`)
- [`pmaports/temp/libcamera/APKBUILD`](../pmaports/temp/libcamera/APKBUILD) enables `sprd-camsys` in the `simple` pipeline handler (`{ "sprd-camsys", {}, true }` with Software ISP / `DebayerEGL` on Panfrost) and installs [`gc08a3.yaml`](../pmaports/temp/libcamera/gc08a3.yaml) (`BlackLevel` `4096`, `Af`, `Awb`, `Ccm`, `Adjust`, `Agc`).
- [`gc08a3.yaml`](../pmaports/temp/libcamera/gc08a3.yaml) caps Software ISP output to `1624×1224` (`options.max_output_width` / `max_output_height`, accounting for the 8 px horizontal debayer border) so `SimplePipelineHandler` selects the `1632×1224` 2×2 binned sensor mode (~28 fps, ~1.1 s AF convergence); `0001-libcamera-software_isp-Allow-limiting-output-sizes.patch` fixes `min_output_height` / `max_output_height` key typos so height caps take effect.
- `0004-libcamera-software_isp-Autofocus-basics.patch` adds Software ISP contrast-detection autofocus with downstream fixes needed for `sprd-camsys` + `gc08a3`:
  - `SimpleCameraData::setSensorControls()` applies `CameraLens::setFocusPosition()` even when `frameStartEmitter_` (`V4L2_EVENT_FRAME_SYNC`) is active on `sprd_dcam0`.
  - `SwStatsCpu` accumulates 2D center `50% × 50%` luminance gradient energy (`gx² + gy²`, 8-bit luminance), normalized in `ipa::softisp::algorithms::Af` by `meanG²` so AE brightness changes do not bias focus.
  - `AfAlgorithmBase` / `AfAlgorithm` fixes `uint32_t` truncation in `afIsOutOfFocus()`, separates coarse and fine jumps across frames, resets scan state in `configure()`, clamps step bounds before V4L2 writes, and tunes SoftISP steps (`coarse=64`, `fine=16`, `ignore=1`, `outOfFocusTolerance=0.15`).

### Orientation (`pmaports/temp/plasma-camera`)
- Both panel (`rotation = <90>`) and rear camera sensors (`orientation = <1>; rotation = <270>`) are defined relative to the native `1200×1920` portrait display frame, matching `BMI320`'s `mount-matrix`, `QWaylandScreen`, and stock Android `Orientation = 90` CW.
- [`pmaports/temp/plasma-camera/APKBUILD`](../pmaports/temp/plasma-camera/APKBUILD) adds `0002-Counter-rotate-viewfinder-for-screen-orientation.patch` to fix upstream viewfinder orientation mismatch:
  - Listens to `QScreen::orientationChanged()` and computes the rotation delta from the screen's unrotated `physicalSize()` (`136×225 mm` → native portrait).
  - Counter-rotates viewfinder frames by `(softwareRotationDegrees + screenOrientationDegrees) % 360` using a separate `QVideoFrame` instance from video recording so `QExplicitlySharedDataPointer` mutation never clobbers viewfinder rotation.
  - Normalizes `outputOrientationDegrees()` modulo 360 so saved photos and videos align with gravity in all four orientations.

---

## Gotchas

- **DCAM capture stride & Panfrost zero-copy DMABuf:** UMS512 DCAM DMA ignores `DCAM_FULL_PITCH` (`DCAM_FULL_CFG[30:20]`) and pads lines only to its 128-bit (16-byte) AXI bus beat (`SPRD_DCAM_PITCH_STEP = 16`). At `1632×1224` `SRGGB10P` (`2040` active bytes/row), hardware pads each row to `2048` bytes, meeting Panfrost WSI (64 B) and `DebayerEGL` (256 B) alignment for zero-copy DMABuf import. Full `3264×2448` `SRGGB10P` (`4080` bytes/row) is not 64-byte aligned, so `DebayerEGL` falls back to texture upload if full-resolution capture is selected.
- **Built-in kernel config:** `CONFIG_VIDEO_SPRD_CAMSYS`, `CONFIG_VIDEO_SPRD_ISP`, `CONFIG_VIDEO_GC08A3`, `CONFIG_VIDEO_DW9714`, and `CONFIG_I2C_MUX_MMIO` dependencies are built in (`=y`) in `gta8_defconfig` and [`config-samsung-gta8.aarch64`](../pmaports/device/testing/linux-samsung-gta8/config-samsung-gta8.aarch64).

---

## To Do

- **Front 5 MP camera:** Add `GC5035` driver and DT node (`a801_gc5035_frontly` / `a803_gc5035_frontdd`) on 2-lane CSI1 (`sensor1` `19.2 MHz`), verify `HI556` (`a802_hi556_fronthlt`) on matching units, and add front camera tuning YAML.
- **Second-source rear modules:** Wire and verify `GC8034` (`GT9769` VCM), `HI846` (`FP5510` / `GT9772` VCM), and calibrate `gc08a3.yaml` CCM/AWB curves.
- **Hardware ISP pipeline (`libcamera`) & full-res still capture:** Wire `sprd-isp` (ISP2.6 M2M) into `libcamera` (e.g. via the `ums9230-mainline` `unisoc` pipeline handler) to offload debayering/scaling/3A from Panfrost/CPU and enable full-resolution `3264×2448` still capture alongside the `1632×1224` viewfinder.
- **Upstream cleanup:** Submit/track the `plasma-camera` screen-orientation viewfinder fix upstream and drop [`pmaports/temp/libcamera`](../pmaports/temp/libcamera/APKBUILD) / [`pmaports/temp/plasma-camera`](../pmaports/temp/plasma-camera/APKBUILD) overrides once upstream `libcamera` and `plasma-camera` include them.
- **Kernel package source bump:** Update `_commit` and the source tarball checksum in [`pmaports/device/testing/linux-samsung-gta8/APKBUILD`](../pmaports/device/testing/linux-samsung-gta8/APKBUILD) once `linux/` `gta8-v7.3.10` is pushed to the remote.
