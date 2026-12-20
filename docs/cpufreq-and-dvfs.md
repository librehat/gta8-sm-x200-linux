# CPUFreq & Hardware DVFS

## Hardware

Unlike `UMS9230` (which scales CPUs through TrustZone SMC calls), `UMS512` uses an autonomous hardware DVFS block: Linux programs frequency/voltage tables into `topdvfs` / `cpudvfs`, and the hardware itself writes the CPU rails over the `SC2730` ADI channel and a dedicated AON I2C bus. Mainline has no driver for this, hence the downstream drivers below.

| Component | Node | Driver | Notes |
| :--- | :--- | :--- | :--- |
| CPU DVFS | `&cpudvfs` (`0x322a8000`) | [`sprd-ums512-cpufreq.c`](../linux/drivers/cpufreq/sprd-ums512-cpufreq.c) | Little/big/SCU/periph/GIC tables, `MPLL0..2` tuning |
| Top DVFS | `&top_dvfs_apb_regs` (`0x322a0000`) | `syscon` | Voltage grades, slew delays, idle voltages |
| AON HW-channel I2C | `&aon_i2c0` (`0x32060000`, `i2c5`) | [`i2c-sprd-hw.c`](../linux/drivers/i2c/busses/i2c-sprd-hw.c) | Shared between Linux and the DVFS hardware |
| Big rail (CPU6–7) | `fan53555@60` on `&aon_i2c0` | `fan53555` | 600–1230 mV, 10 mV steps |
| Little + SCU rail (CPU0–5) | `vddcpu` (`SC2730` `DCDC_CPU0`) | `sc2730-regulator` | Written by hardware over ADI |
| Speed bin | `cache_efuse: nvmem@804` | `nvmem-rmem` | `scu`, `cluster0`, `cluster1` bin cells |

EAS is enabled (`capacity-dmips-mhz` 448 for A55 / 1024 for A75, `dynamic-power-coefficient` 110 / 520) with `schedutil`, `cpufreq_cooling`, and `UCLAMP_TASK`. Foreground and compositor boosting is handled by `clampazzo` rather than a global `user@.service` `uclamp_min` override, so background work can remain on the little cluster (`CPU0–5`) and drop into deep idle.

## OPPs

The driver checks for a `"T618"` efuse string and reads the per-cluster bin (1 = lower voltage, 2 = conservative). Retail units seen so far are **Bin 2**.

| Cluster | Range | Bin 2 voltage |
| :--- | :--- | :--- |
| Little (`policy0`, 10 OPPs) | 614.4–2002 MHz | 756.25–1050 mV |
| Big (`policy6`, 6 OPPs) | 1228.8–2002 MHz | 750–1050 mV |

## Quirks & Why the Patches Exist

- **`FAN53555` option 14**: the board buck reports `Option[14] Rev[1]`, which mainline `fan53555.c` did not know; the patch adds it (600 mV min, 10 mV step).
- **Forced PWM on the big rail**: every big-cluster voltage grade has `FAN53555_VSEL_FORCE_PWM` set, matching the downstream Tab A8 kernel (`SL6215DEV-3988` stability fix). Verify with `opmode=fast` in sysfs.
- **`aon_i2c0` is not a normal `i2c-sprd` controller**: it has ARM/HW-channel arbitration registers, so it needs its own driver. Its clocks must stay on while the hardware may write the buck.
  - Reads need a ~2 µs delay after `ARM_RD_CMD` so the command reaches the 26 MHz domain.
  - Big-cluster transitions take the I2C root-adapter lock so DVFS writes do not collide with Linux accesses to `i2c-5`.
  - Clock gating for suspend is done in **syscore** ops, not `suspend_noirq`: the big cores are only powered off (PSCI `CPU_OFF`) after `noirq`, and the hardware blocks that power-down until its last `aon_i2c0` write completes. Gating earlier hangs suspend.
- **Per-cluster `fast_switch` & rate limits**: cluster 0 (`policy0`) updates `CPUDVFS_LIT_WORK_IDX` with a single MMIO write under a `raw_spinlock_t`, so it supports `fast_switch` (no `sugov:0` RT kthread or IRQ-work IPI storm) with a `1 ms` `transition_delay_us`. Cluster 1 (`policy6`) takes the `aon_i2c0` root-adapter lock and `udelay(50)` under a mutex, so it uses the `schedutil` worker thread with a `4 ms` `transition_delay_us` to avoid thrashing and mid-launch frequency sag.
- **SCU shares `vddcpu`**: the SCU scales with `policy6`, so `vddcpu` can go to 1050 mV while the little cores are slow. Expected, not a bug.
- **Idle voltage parking**: with `DFS_IDLE_DISABLE` set, the hardware parks the big rail at 1050 mV (not 750 mV) when both big cores are power-collapsed, avoiding wakeup brownouts.
- **"Inefficient" OPPs**: on Bin 2, 614.4/768/962/1144 MHz share one voltage, so the Energy Model marks the lowest ones inefficient; `schedutil` floors at 1144 MHz in normal use. The low OPPs are still used for `suspend_freq` and thermal cooling.
- **GPU/modem rails left alone**: only `dcdc-cpu0`/`dcdc-cpu1` hardware tuning is enabled, so `panfrost` keeps exclusive control of `vddgpu`.
- **AON hardware timers**: `timer@32050000` and `timer@32050020` provide broadcast and suspend-nonstop timekeeping, allowing CPUs to enter deep idle without losing tick wakeups or timekeeping across suspend.
- **Suspend/resume**:
  - `top-dvfs-clk` is toggled in normal system-sleep ops, because the clock controller's runtime PM is disabled during `noirq` and `clk_prepare_enable()` there returns `-EACCES`.
  - `DFS_IDLE_DISABLE` is re-asserted in `resume_noirq` because `AP_SYS` deep sleep resets it. `AON_APB_DVFS_EB` stays enabled across suspend or CPU0 ADI idle transitions stall.
  - The `fan53555` declares `regulator-off-in-suspend` on `VSEL1` only, to silence "No configuration" warnings without touching the active `VSEL0`.
  - The cpufreq driver caches each cluster's full CPU mask at probe and implements `.online`/`.offline`, because arm64 shrinks the cluster topology mask when CPU6/7 are hot-unplugged for suspend, which otherwise tears down `policy6`.
