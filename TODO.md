# TODO

Follow-up tasks remaining after the `#14-samsung-gtaba8` clean flash and RAM/display verification (2026-11-26).
Earlier diagnostic capture: [`logs/v7_3_plasma_gpu_diag.txt`](logs/v7_3_plasma_gpu_diag.txt).

## Kernel

### GPU DVFS stuck at 384 MHz / 700 mV
- [x] Make `gpu-core-clk` actually follow Panfrost devfreq requests.
  - **What we saw:** under load, `/sys/class/devfreq/60000000.gpu/cur_freq` moves between `384000000` and `850000000`. But `gpu-core-clk` stays at `384000000`, `vddgpu` stays at `700000` µV, and `gpll-gate` stays disabled.
  - **Root cause & fix (`linux/` `9d5357e988f4`):** updated `sprd_comp_determine_rate()` in `drivers/clk/sprd/composite.c` to evaluate all mux parents via `divider_determine_rate()`, added `sprd_comp_set_rate_and_parent()`, and replaced `regmap_read`/`regmap_write` with `regmap_update_bits()` in `drivers/clk/sprd/{gate,mux,div}.c`.
  - **Verified on `#14-samsung-gtaba8` ([`logs/v7_3_kernel_todo_verify.txt`](logs/v7_3_kernel_todo_verify.txt), [`logs/v7_3_kernel_todo_dmesg.txt`](logs/v7_3_kernel_todo_dmesg.txt)):**
    - `384 MHz`: `twpll-384m` → `gpu-core-clk=384000000`, `vddgpu=700000 uV`, `45.51 fps` (`glErr=0`)
    - `512 MHz`: `twpll-512m` → `gpu-core-clk=512000000`, `vddgpu=750000 uV`, `60.84 fps` (`glErr=0`)
    - `614.4 MHz`: `lpll-614m4` → `gpu-core-clk=614400000`, `vddgpu=750000 uV`, `72.75 fps` (`glErr=0`)
    - `768 MHz`: `twpll-768m` → `gpu-core-clk=768000000`, `vddgpu=800000 uV`, `90.27 fps` (`glErr=0`)
    - `850 MHz`: `gpll-gate` enabled (`Y`), `gpll` → `gpu-core-clk=850000000`, `vddgpu=800000 uV`, `99.99 fps` (`glErr=0`, 2.20× throughput vs 384 MHz)
    - `simple_ondemand` ramps up to `850 MHz` / `800 mV` under load (`194` devfreq transitions) with `0` Panfrost faults in `dmesg`.

### Validate & commit `ums512_dpu_kms.c` and `ums512-samsung-gtaba8.dts`
- [x] Finish hardware-validating `drivers/gpu/drm/sprd/ums512_dpu_kms.c` and commit both uncommitted kernel changes cleanly.
  - **Committed in `linux/`:** `4c11f3116cbb` (`arm64: dts: sprd: ums512-samsung-gtaba8: reserve TrustZone-firewalled high-RAM regions`) and `efa35a6c4539` (`drm/sprd: ums512_dpu_kms: declare linear modifiers, index layers by plane, and drain events on disable`).
  - **Verified on `#14-samsung-gtaba8` ([`logs/v7_3_kernel_todo_verify.txt`](logs/v7_3_kernel_todo_verify.txt), [`logs/v7_3_kernel_todo_dmesg.txt`](logs/v7_3_kernel_todo_dmesg.txt)):**
    - Direct DRM atomic test on `/dev/dri/card0`: all 4 planes report immutable `zpos` `0..3` and `DRM_FORMAT_MOD_LINEAR` (`0x0`); atomic commit with primary plane `0` + overlays `2` and `3` (leaving plane `1` disabled) and 3/3 DPMS `ACTIVE` `0↔1` cycles delivered flip events cleanly without timeout.
    - Live KWin (`kwin_wayland` + `plasmashell` + `plasma-keyboard`) started cleanly with `KWIN_DRM_USE_MODIFIERS=0` removed (`modifier=0x0`, `dma_addr=0xd3d00000`), passed 2/2 `kscreen-doctor --dpms off` / `on` cycles, and recorded `0` underflows/vblank/flip errors in `dmesg`. Dropped `KWIN_DRM_USE_MODIFIERS=0` in `pmaports` (`device-samsung-gtaba8` `pkgrel=8`).

### Non-fatal `panfrost_gem_open` `WARN_ON` on PRIME dma-buf import
- [x] Fix or audit `WARNING: drivers/gpu/drm/panfrost/panfrost_gem.c:224 at panfrost_gem_open+0x1a0/0x1b8` (`WARN_ON(bo->base.madv != PANFROST_MADV_WILLNEED)`).
  - **Root cause & fix (`linux/` `ae414cec4630`):** rejects invalid madv modes and `PANFROST_MADV_DONTNEED` on PRIME-exported, PRIME-imported, or flink-named BOs in `panfrost_ioctl_madvise()`, and adds `panfrost_gem_ensure_willneed()` in `panfrost_gem_open()` and `panfrost_gem_prime_export()`.
  - **Verified on `#14-samsung-gtaba8` ([`logs/v7_3_kernel_todo_verify.txt`](logs/v7_3_kernel_todo_verify.txt), [`logs/v7_3_kernel_todo_dmesg.txt`](logs/v7_3_kernel_todo_dmesg.txt)):** launched `angelfish` with active WebGL/PRIME rendering (`3` Panfrost `renderD128` clients, shared PRIME BOs exported, shrinker purging active) with `0` `panfrost_gem_open` warnings or `WARNING`/`cut here` entries in `dmesg`.

### UMS512 Active CPUFreq / Hardware DVFS (`topdvfs` + `cpudvfs` + `fan53555`)
- [x] Port/implement active CPU frequency and voltage scaling for `UMS512` (`sharkl5pro`) with Energy Aware Scheduling (`EAS`).
  - **Implemented (`linux/` `ad20bb6aded8`, `559803de1621`, `fe646ef6fc96`, `5114a26d62b6`, `a66ee8de7ac9`, `51235611cf12`, `e9b72c1eb9ad`, `8267704fd131`; `pmaports/` `0ebad7730`, `866ea55b8`, `668897dc0`):** added the `aon_i2c0` r9p0 HW-channel I2C driver (`i2c-sprd-hw`), added `FAN53555` Option 14 (`0x0e`) second-source support in `fan53555.c`, added the `sprd-ums512-cpufreq` HW DVFS driver with T618 Bin 1/2 OPP + `MPLL`/`SCU`/`periph`/`gic` tables, Tab A8 Forced PWM (`SL6215DEV-3988`), and `.online`/`.offline` hotplug preservation, exposed `nvmem@804` (`sprd,ums512-cache-efuse`) and EAS `dynamic-power-coefficient` in DTS, fixed `musb-sprd` gadget disconnect + workqueue/timer flush on suspend, and enabled the drivers in `gta8_defconfig` and `pmaports`.
  - **Verified on `#9`–`#11-samsung-gta8` ([`logs/v7_3_cpufreq_dvfs_verify.txt`](logs/v7_3_cpufreq_dvfs_verify.txt), [`logs/v7_3_cpufreq_dvfs_dmesg.txt`](logs/v7_3_cpufreq_dvfs_dmesg.txt)):**
    - `fan53555` (`5-0060`, Option `14` Rev `1`, `opmode=fast`) and `sprd-ums512-cpudvfs` (`T618` `cluster0=2`, `cluster1=2`) probed cleanly with `sched_energy_aware=1` and `cpufreq-cpu0`/`cpufreq-cpu6` cooling devices.
    - `policy0` (`CPU0–5`, `614.4–2002 MHz`) scaled `vddcpu` (`regulator.4`) accurately across all Bin 2 grades (`756.25`–`1050 mV`, `166,188` transitions), and `policy6` (`CPU6–7`, `1228.8–2002 MHz`) scaled `fan53555` (`regulator.2`) across `750`–`1050 mV` (`4,151` transitions) with real throughput scaling and `0` I2C/DVFS/Panfrost errors in `dmesg`.
    - Clean `SYSTEM_SUSPEND` (`sudo rtcwake -m mem -s 5`) on `#11-samsung-gta8` with `0` warnings/crashes, intact `policy0` (`0 1 2 3 4 5`) and `policy6` (`6 7`) `related_cpus`/`affected_cpus`, and verified post-resume scaling on both `vddcpu` and `fan53555`.

### Verify overnight unplugged `AP_SYS` deep-sleep discharge
- [x] Measure unplugged overnight standby drain (`sc27xx-fgu` `CHARGE_NOW` delta) on `#9-samsung-gta8`+ with full `PD_AP_SYS` deep sleep enabled (`clk_ignore_unused`/`pd_ignore_unused` removed, `full_poweroff=1`).
  - **Measured on `#11`–`#12-samsung-gta8`:**
    - `#11` (Wi-Fi associated + BT ON, `15.5+ h` across `3` `PD_AP_SYS` deep sleeps, `0` failures/spurious wakeups): **`~45–50 mA`** avg (`~49.6 mA` over `6h 52m` Sleep #1; `~45–48 mA` across `8h 42m` Sleeps #2–#3), down from `~121 mA` pre-`AP_SYS` baseline.
    - `#12` (Wi-Fi OFF / `wlan0 DOWN` + BT off in UI, `47m 56s` sleep, `-30.5 mAh` net incl. `~5 min` awake idle): **`~20–30 mA`** avg (`~20–25 mA` saved; `i2c-sprd-hw` `syscore` gating and `fan53555` `VSEL1` suspend-off verified warning-free).
  - **Verified on `#13-samsung-gta8`:** `sprd-ums512-cpufreq` `SYSTEM_SLEEP_PM_OPS` fix (`34e32c0b1c15`) resolved the `-EACCES` (`-13`) `top-dvfs-clk` re-enable error across 2 consecutive `systemctl suspend -i` cycles (`success=2`, `fail=0`, `last_failed_dev=""`, `top-dvfs-clk`, `aon-i2c-clk`, `i2c-eb` all `1/1`, `0` warnings).
  - **Deferred follow-up:** investigate powering off `sprd-marlin3` rails (`vddwcn`, `vddsim2`, `vddwifipa`, `vddkpled`, `aux0-clk`) when Wi-Fi/BT are off and auditing `sc2730.dtsi` always-on cellular rails (`vddmodem`, `vddrf18`, `vddrf1v25`) on the Wi-Fi-only `SM-X200`.

### 3.5 mm headset jack auto-detection (`sprd-headset`)
- [ ] Implement automatic 3.5 mm jack plug/unplug and mic/button detection (`sprd,headset`).
  - **Current state:** `Headphones` playback (`IIS0`) and `Headset` mic capture (`HPMIC_IN` / `IIS1`) work via manual profile/port selection in PulseAudio/Plasma, while automatic insertion detection via `pmic_eic 6` and SC2730 ADC channel 20 is not yet implemented.

## Tablet userspace

### `ActionDrawer.qml` & `QuickSettings.qml` QML TypeErrors on Qt 6.12
- [ ] Track/fix upstream `plasma-mobile-6.8.3-r0` QML errors on `qt6-qtdeclarative-6.12.0-r2`.
  - **Current state on clean flash:** the temporary on-device `.orig` QML workarounds were wiped by the clean install, and `plasmashell --no-respawn` now stays running cleanly once RAM is uncorrupted, but `journalctl` still logs:
    - `qrc:/org/kde/plasma/private/mobileshell/ActionDrawer.qml:101: TypeError: Cannot read property 'Landscape' of undefined`
    - `qrc:/org/kde/plasma/private/mobileshell/actiondrawer/private/QuickSettings.qml:102-104: TypeError: Cannot read property 'text'/'status'/'icon' of undefined`
  - Consider reporting upstream (`ActionDrawer.qml:101` self-reference when width ÷ scale `1200 / 1.65 = 727` exceeds `largePortraitThreshold`, and unguarded `modelData` / `width == 0` bindings in `QuickSettings.qml`) or verifying once Alpine Edge updates `plasma-mobile`.

### KWin `udmabuf` warnings
- [ ] Investigate repeated `kwin_core: Could not create udmabuf: Invalid argument` messages in `journalctl`.
  - **Where to look:** `CONFIG_UDMABUF` kernel settings / limits (`size_limit_mb`) and why KWin's `/dev/udmabuf` (`llvmpipe`) render device path is attempting invalid allocations alongside Panfrost.

### postmarketos-mkinitfs failure
- [ ] Investigate and fix the failure of postmarketos-mkinitfs.trigger
  - **Observation on `#12-samsung-gta8`:** `dmesg` logged `EXT4-fs error (device loop0p1): ext4_validate_block_bitmap:435`, pointing to `/boot` (`loop0p1`) filesystem metadata corruption as the likely cause of `find: /boot/dtbs: Data consistency error`.

```
Executing postmarketos-mkinitfs-2.12.2-r0.trigger
* 21:18:53.496318 Generating for kernel version: 7.3.6-sprd-ums512
* 21:18:53.497625 Output directory: /boot
* 21:18:53.497636 Unknown or no compression format set, using zstd
* 21:18:53.497641 == Generating initramfs ==
* 21:18:53.497648 - Using compression format zstd with level "default"
* 21:18:53.497700 - Searching for directories specified in /usr/share/mkinitfs/dirs
* 21:18:53.497806 -- Creating directories from: /usr/share/mkinitfs/dirs/00-initramfs-base.dirs
* 21:18:53.497956 - Searching for directories specified in /etc/mkinitfs/dirs
* 21:18:53.498349 - Searching for file lists from /usr/share/mkinitfs/files
* 21:18:53.498455 -- Including files from: /usr/share/mkinitfs/files/00-initramfs-base.files
* 21:18:53.499336 --- Unable to find optional path, skipping...
* 21:18:53.499396 --- Unable to find optional path, skipping...
* 21:18:53.506122 -- Including files from: /usr/share/mkinitfs/files/10-wireless-regdb.files
* 21:18:53.507310 -- Including files from: /usr/share/mkinitfs/files/30-initramfs-firmware-samsung-gta8.files
* 21:18:53.509365 -- Including files from: /usr/share/mkinitfs/files/postmarketos-base.files
* 21:18:53.509809 - Searching for file lists from /etc/mkinitfs/files
* 21:18:53.510192 - Searching for hook scripts from /usr/share/mkinitfs/hooks
* 21:18:53.510534 - Searching for hook scripts from /etc/mkinitfs/hooks
* 21:18:53.510857 - Searching for hook scripts from /usr/share/mkinitfs/hooks-cleanup
* 21:18:53.510905 -- Unable to find dir, skipping...
* 21:18:53.510932 - Searching for hook scripts from /etc/mkinitfs/hooks-cleanup
* 21:18:53.510964 -- Unable to find dir, skipping...
* 21:18:53.511351 - Searching for kernel modules from /usr/share/mkinitfs/modules
* 21:18:53.511451 -- Including modules from: /usr/share/mkinitfs/modules/00-default.modules
* 21:18:53.524558 - Searching for kernel modules from /etc/mkinitfs/modules
* 21:18:53.527327 - Searching for file lists from /usr/share/mkinitfs/files-extra
* 21:18:53.527451 -- Including files from: /usr/share/mkinitfs/files-extra/00-initramfs-extra-base.files
* 21:18:53.582256 -- Including files from: /usr/share/mkinitfs/files-extra/01-initramfs-base-systemd.files
* 21:18:53.584822 -- Including files from: /usr/share/mkinitfs/files-extra/30-postmarketos-bootsplash.files
* 21:18:53.651519 - Searching for file lists from /etc/mkinitfs/files-extra
* 21:18:53.652203 - Searching for hook scripts from /usr/share/mkinitfs/hooks-extra
* 21:18:53.652557 - Searching for hook scripts from /etc/mkinitfs/hooks-extra
* 21:18:53.653182 - Searching for kernel modules from /usr/share/mkinitfs/modules-extra
* 21:18:53.653276 -- Including modules from: /usr/share/mkinitfs/modules-extra/00-default-extra.modules
* 21:18:53.655308 - Searching for kernel modules from /etc/mkinitfs/modules-extra
* 21:18:55.374049 initramfs completed in: 1.88s
* 21:18:55.374123 == Using boot-deploy to finalize/install files ==
* ==> Running hooks
* ==> kernel: device-tree blob operations
* find: /boot/dtbs: Data consistency error
* ERROR: Unable to find sprd/ums512-samsung-gta8.dtb in the following locations:
*     - /boot/dtbs*
*     - /usr/share/dtb/
* ==> initramfs: creating boot.img
* find: /boot/dtbs: Data consistency error
* ERROR: Unable to find sprd/ums512-samsung-gta8.dtb in the following locations:
*     - /boot/dtbs*
*     - /usr/share/dtb/
* 21:18:55.704024 boot-deploy completed in: 0.33s
* 21:18:55.704076 exit status 1
* 21:18:55.704095 boot-deploy failed
* 21:18:55.715390 mkinitfs completed in: 2.22s
ERROR: lib/apk/exec/postmarketos-mkinitfs-2.12.2-r0.trigger: exited with error 1
```