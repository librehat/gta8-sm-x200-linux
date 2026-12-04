# CPUFreq & Hardware DVFS (`UMS512` / Tiger T618)

## Hardware & DTS

Unlike newer Unisoc SoCs (`UMS9230`) that delegate CPU frequency/voltage scaling to TrustZone SIP SMC (`sprd-cpufreq-v2`), `UMS512` (`sharkl5pro`) implements autonomous hardware DVFS across **`topdvfsctrl@322a0000`**, **`cpudvfs@322a8000`**, **`aon_i2c0@32060000`**, and the **`SC2730`** ADI hardware channel:

| Component | DTS Node / Bus | Driver / Config | Key Parameters |
| :--- | :--- | :--- | :--- |
| CPUFreq HW DVFS | `&cpudvfs` (`cpufreq@2a8000` / `0x322a8000`) | [`sprd-ums512-cpufreq.c`](../linux/drivers/cpufreq/sprd-ums512-cpufreq.c) (`CONFIG_ARM_SPRD_UMS512_CPUFREQ`) | Drives `lit-core`, `big-core`, `scu`, `periph`, `gic`, and `MPLL0`/`MPLL1`/`MPLL2` tuning tables via `syscon` regmaps |
| Top DVFS Controller | `&top_dvfs_apb_regs` (`0x322a0000`) | `syscon` (`top-dvfs`) | Programs `DCDC_CPU0` (`SC2730` ADI) and `DCDC_CPU1` (`aon_i2c0`) voltage grades, slew delays, and idle rails |
| AON HW-Channel I2C | `&aon_i2c0` (`i2c@60000` / `0x32060000`, alias `i2c5`) | [`i2c-sprd-hw.c`](../linux/drivers/i2c/busses/i2c-sprd-hw.c) (`CONFIG_I2C_SPRD_HW`) | `1 MHz` AON I2C (`HW_CTL = 0x30`), `26 MHz` source clock enabled while active for autonomous HW DVFS writes and gated across deep sleep via `syscore` ops |
| Big Cluster Buck (`CPU6–7`) | `fan53555: regulator@60` on `&aon_i2c0` | [`fan53555.c`](../linux/drivers/regulator/fan53555.c) (`CONFIG_REGULATOR_FAN53555`) | External buck at `0x60` (`600`–`1230 mV`, `10 mV` step, `64000 uV/us` ramp, `regulator-always-on`, Forced PWM, `regulator-off-in-suspend` on `VSEL1`) |
| Little Cluster + SCU Rail (`CPU0–5`) | `vddcpu` on `&sc2730` (`SC2730` PMIC `DCDC_CPU0`) | `sc2730-regulator` (`CONFIG_REGULATOR_SC2730`) | Controlled via `SC2730` ADI HW channel (`3.125 mV` step) |
| Cache eFuse Carveout | `cache_efuse: nvmem@804` (`0x804`, `0x60` B) | `nvmem-rmem` (`sprd,ums512-cache-efuse`) | `fixed-layout` cells `scu@13`, `cluster0@17`, `cluster1@1b` (`bits = <0 3>`) |
| Energy Aware Scheduling | `CPU0`–`CPU5` (`A55`), `CPU6`–`CPU7` (`A75`) | Mainline EAS + `schedutil` + `cpufreq_cooling` | `dynamic-power-coefficient = <110>` (A55) / `<520>` (A75), `#cooling-cells = <2>` |

See [`ums512.dtsi` (`nvmem@804`)](../linux/arch/arm64/boot/dts/sprd/ums512.dtsi#L35-L60), [`ums512.dtsi` (`aon_i2c0` & `cpudvfs`)](../linux/arch/arm64/boot/dts/sprd/ums512.dtsi#L1307-L1360), and [`ums512-samsung-gta8.dts`](../linux/arch/arm64/boot/dts/sprd/ums512-samsung-gta8.dts#L486-L510).

---

## T618 OPP Tables & Verified Hardware Scaling

The driver checks `/hwfeature/auto/efuse` (`"T618"`) and reads `cluster0` / `cluster1` bin cells from `cache_efuse: nvmem@804` (`Bin 1` lower-voltage or `Bin 2` conservative higher-voltage fallback):

- **Little Cluster (`policy0`, `CPU0`–`CPU5`, Cortex-A55, `vddcpu`) — 10 OPPs (`614.4–2002 MHz`)**:
  - **Bin 1:** `614.4..1228.8 MHz` @ `750.0 mV`, `1482 MHz` @ `825.0 mV`, `1536 MHz` @ `840.625 mV`, `1716 MHz` @ `903.125 mV`, `1820 MHz` @ `940.625 mV`, `2002 MHz` @ `1000.0 mV`
  - **Bin 2 (observed on `SM-X200`: `cluster0=2`):** `614.4..1144 MHz` @ `756.25 mV`, `1228.8 MHz` @ `787.5 mV`, `1482 MHz` @ `875.0 mV`, `1536 MHz` @ `890.625 mV`, `1716 MHz` @ `953.125 mV`, `1820 MHz` @ `990.625 mV`, `2002 MHz` @ `1050.0 mV`
- **Big Cluster (`policy6`, `CPU6`–`CPU7`, Cortex-A75, `fan53555`) — 6 OPPs (`1228.8–2002 MHz`)**:
  - **Bin 1:** `1228.8 MHz` @ `750 mV`, `1482 MHz` @ `800 mV`, `1536 MHz` @ `820 mV`, `1742 MHz` @ `900 mV`, `1872 MHz` @ `950 mV`, `2002 MHz` @ `1000 mV`
  - **Bin 2 (observed on `SM-X200`: `cluster1=2`):** `1228.8 MHz` @ `750 mV`, `1482 MHz` @ `850 mV`, `1536 MHz` @ `870 mV`, `1742 MHz` @ `950 mV`, `1872 MHz` @ `1000 mV`, `2002 MHz` @ `1050 mV`

Live verification across `#9`–`#11-samsung-gta8` ([`logs/v7_3_cpufreq_dvfs_verify.txt`](../logs/v7_3_cpufreq_dvfs_verify.txt)) confirmed active `schedutil` scaling across both policies, `sched_energy_aware=1`, exact hardware voltage tracking on both `vddcpu` (`756.25`–`1050 mV`) and `fan53555` (`750`–`1050 mV`), >170,000 DVFS transitions under load, and clean `SYSTEM_SUSPEND` (`rtcwake -m mem -s 5`) suspend/resume with zero warnings or I2C/DVFS errors in `dmesg`.

---

## Quirks & Bring-Up Fixes

1. **Second-Source `FAN53555` Option 14 Variant (`a66ee8de7ac9`)**:
   - The `SM-X200` board buck at `5-0060` reports `FAN53555 Option[14] Rev[1]` (`DIE_ID = 0x0e`), which mainline `fan53555.c` rejected prior to adding `FAN53555_CHIP_ID_14 = 14` (`vsel_min = 600000`, `vsel_step = 10000`, `enable_time = 400`).
2. **Tab A8 Forced PWM Quirk (`SL6215DEV-3988`)**:
   - `sprd-ums512-cpudvfs` sets `BIT(6)` (`FAN53555_VSEL_FORCE_PWM`) on every `DCDC_CPU1` I2C voltage grade written into `TOP_DVFS_CPU1_I2C_GRADE0/1` (`0x12c`/`0x130`), matching downstream Tab A8 stability requirements (confirmed live via `opmode=fast`).
3. **`aon_i2c0` r9p0 HW-Channel Protocol & Bus Serialization (`ad20bb6aded8`, `51235611cf12`, `5827df0e75a0`)**:
   - Unlike regular AP I2C controllers (`i2c-sprd`), `aon_i2c0@32060000` exposes ARM/HW-channel arbitration (`HW_CTL = 0x30`, `HW_CHNL_PRIL = 0x64`, `ARM_CMD_WR`/`ARM_RD_CMD`/`ARM_RD_DATA`) and keeps `CLK_AON_I2C` + `CLK_I2C_EB` enabled while active so `topdvfs` can drive `DCDC_CPU1` autonomously.
   - Across deep sleep, `i2c-sprd-hw` (`5827df0e75a0`) uses `syscore` ops (`sprd_i2c_hw_syscore_suspend`/`resume`) to poll `ARM_DEBUG1` (`CHNL_PENDING`) for up to `1 ms` and atomically call `clk_disable()`/`clk_enable()` on `aon-i2c-clk` and `i2c-eb` after `PSCI CPU_OFF` has parked secondary CPUs (`CPU1`–`CPU7`) and before `PSCI SYSTEM_SUSPEND`. Gating in `suspend_noirq` is unsafe because `PSCI CPU_OFF` for `CPU6`/`CPU7` runs afterwards and `PMU_DVFS_BLK_CPU1` blocks big-cluster power-down until `topdvfs` finishes its `aon_i2c0` write.
   - Reads require a `udelay(2)` after writing `ARM_RD_CMD` so the command syncs into the `26 MHz` domain before polling `ARM_RD_DATA` (`51235611cf12`), and big-cluster transitions hold `i2c_lock_bus(..., I2C_LOCK_ROOT_ADAPTER)` + a `50 us` delay around `CPUDVFS_BIG_WORK_IDX` writes to serialize against sysfs/driver accesses on `i2c-5`.
4. **SCU Voltage Coupling & `dcdc-idle-voltage` Parking**:
   - `scu-cluster` scales alongside `policy6` and shares `DCDC_CPU0` (`vddcpu`): when `policy6` jumps to `2002 MHz`, `vddcpu` hardware-tracks up to `1050 mV` even while `policy0` remains at `1482 MHz`.
   - Because `CPUDVFS_DFS_IDLE_DISABLE` (`0x0fdf`) is set, when both big cores enter `cpu-pd-big`, `topdvfs` parks `fan53555` at `TOP_DVFS_IDLE_VOL_REG` grade `5` (`1050 mV`) rather than dropping to `750 mV`, preventing wakeup brownouts.
5. **EAS Inefficient-OPP Filtering**:
   - On Bin 2, `614.4`, `768`, `962`, and `1144 MHz` share `756.25 mV`, so mainline Energy Model flags `614.4 MHz` and `768 MHz` as `inefficient` for normal EAS scheduling (`schedutil` idles down to `962 MHz`), while retaining them for `suspend_freq` (`614.4 MHz`) and thermal cooling (`cooling_device0`).
6. **GPU / Modem Domain Isolation**:
   - Only `dcdc-cpu0` and `dcdc-cpu1` tuning are enabled in `topdvfs`; `dcdc-mm` and `dcdc-modem` are left untouched so `panfrost` and `sc2730-regulator` retain exclusive control of `vddgpu`.
7. **Deep-Sleep Resume, Clock Gating & CPU Hotplug Preservation (`8267704fd131`, `34e32c0b1c15`, `321ffe2b0279`)**:
   - `ums512_cpudvfs_suspend()`/`ums512_cpudvfs_resume()` (`SYSTEM_SLEEP_PM_OPS`, `34e32c0b1c15`) disable/re-enable `top-dvfs-clk` after `cpufreq_suspend()` and before `cpufreq_resume()`, while `32080000.clock-controller` runtime PM is active (calling `clk_prepare_enable()` in `resume_noirq` fails with `-EACCES` because the PM core disables runtime PM across `late`/`noirq`/`early`).
   - `ums512_cpudvfs_resume_noirq()` (`NOIRQ_SYSTEM_SLEEP_PM_OPS`) re-asserts `CPUDVFS_DFS_IDLE_DISABLE` after `AP_SYS` deep sleep. `AON_APB_DVFS_EB` is intentionally kept enabled across `PSCI SYSTEM_SUSPEND` so `PMU_DVFS_BLK_CPU0` does not stall `CPU0` ADI idle transitions.
   - `fan53555: regulator@60` configures `regulator-state-mem { regulator-off-in-suspend; }` on `VSEL1` (`fcs,suspend-voltage-selector = <1>`, `321ffe2b0279`), silencing `fan53555: No configuration` warnings on suspend without touching active `VSEL0`.
   - `ums512_cpufreq_driver` implements lightweight `.online`/`.offline` callbacks and caches each cluster's full possible cpumask during probe (`cluster_cpus[]`) so offlining `CPU6` and `CPU7` during suspend does not tear down `policy6` or shrink `policy6/related_cpus` to `{6}` when ARM64's `remove_cpu_topology()` updates `topology_cluster_cpumask()` before `CPU7` comes back online (`rtcwake -m mem -s 5` verified warning-free on `#11-samsung-gta8`).
