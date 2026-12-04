# Audio Subsystem (`UMS512` AGDSP + VBC v4 + `SC2730` + Quad `AW88266A`)

Applies to both `SM-X200` (Wi-Fi) and `SM-X205` (LTE).

## Architecture Overview

Audio runs through the Unisoc `AUDCP` (AGDSP) subsystem rather than direct AP-side I2S register control:

| Component | Hardware / Driver | Role |
| :--- | :--- | :--- |
| Bootloader DSP | Stock `l_agdsp` in `audiodsp-mem@89000000` | Cold-booted by LK before Linux starts (`no-map` reserved carveout) |
| IPC & Power Domain | [`sprd-agdsp.c`](../linux/drivers/soc/sprd/sprd-agdsp.c), [`sprd-mailbox.c`](../linux/drivers/mailbox/sprd-mailbox.c) (`sprd,ums512-mailbox`, ch 5) | Wakes AUDCP via `AON_APB` + R1 mailbox 5; exchanges ring-buffer commands in `audio_fixed_region` |
| DMA Engine & FIFO | `sprd-dma` (`dma-controller@33580000`), [`sprd-mcdt.c`](../linux/sound/soc/sprd/sprd-mcdt.c) (`mcdt@33490000`) | Interleaved PCM DMA between DDR (`audio_dma_region`) and MCDT rev-1 FIFOs |
| VBC DSP & Card | [`vbc-v4-dsp.c`](../linux/sound/soc/sprd/vbc-v4-dsp.c), [`ums9230-card.c`](../linux/sound/soc/sprd/ums9230-card.c) | DPCM frontends (`FE_FAST_PLAYBACK`, `FE_CAPTURE_DSP`) routed to `VBC_IIS0..2` |
| Analog / Digital Codecs | [`ums9230-digital.c`](../linux/sound/soc/codecs/ums9230-digital.c) (`33750000`) + [`sc2730.c`](../linux/sound/soc/codecs/sc2730.c) (`1000`) | 3.5 mm headphones (`HPL_OUT`/`HPR_OUT`) and mics (`MIC_IN`, `MIC2_IN`, `HPMIC_IN`) on `IIS0`/`IIS1` |
| Quad Speaker Amps | [`aw88261.c`](../linux/sound/soc/codecs/aw88261.c) (`awinic,aw88266` / `aw88261` on `&i2c3` `0x34..0x37`) | 4× smart PA (`SpkLU`, `SpkRD`, `SpkRU`, `SpkLD`) on `VBC_IIS2` (`IIS1` SoC pads) |
| Userspace Routing | [`ucm-HiFi.conf`](../pmaports/device/testing/device-samsung-gta8/ucm-HiFi.conf) | ALSA UCM2 profile switching PulseAudio between Speakers, Headphones, Internal Mics, and Headset Mic |

## Hardware Quirks & Downstream Patches

### AUDCP power management, mailbox, and IPC protocol
- LK already unlocks `AON_APB_AUDCP_BOOT_PROT`, configures `AUDCP_DSP_CTRL0`/`CTRL1` warm-resume vector, and releases AUDCP reset; AUDCP then enters auto-shutdown deep sleep (`PMU_APB_PWR_STATUS4_DBG` `[31:24] == 0x07`).
- Linux never reloads `l_agdsp.bin` (which would break the live DSP); `audiodsp-mem@89000000` must remain `no-map`.
- UMS512 uses revision-1 mailbox hardware (`sprd,ums512-mailbox`: `SPRD_MBOX_R1`, `supp_id = 6`) where inbox delivery bits sit in `FIFO_STS[23:16]` rather than R2's `[15:0]` (`sprd,ums9230-mailbox`). Using R2 leaves `mbox_chan_txdone()` uncalled, stalls the mailbox TX queue, and triggers spurious inbox IRQ lockups; [`sprd-mailbox.c`](../linux/drivers/mailbox/sprd-mailbox.c) also clears stale pre-boot inbox status on channel startup.
- [`sprd-agdsp.c`](../linux/drivers/soc/sprd/sprd-agdsp.c) requests mailbox channel 5 before registering the `genpd` provider, fixes `of_parse_phandle()` NULL checks, clears `AON_APB` bit 5 on power-on failure, and polls `PMU_APB_PWR_STATUS4_DBG` via `sprd,syscon-pmu-apb` until AUDCP wakes (`PD_WAKEUP_STATE == 0`) so early MMIO reads do not fault.
- Downstream AGDSP wakeup uses mailbox payload `100` (invalid command doorbell), while SMSG ring notifications send `((u64)cmd << 48) | ((u64)channel << 32) | param0` from persistent storage.

### Reserved memory split
- Stock `audio-mem@87500000` (`3 MiB`) is split in [`ums512-samsung-gta8.dts`](../linux/arch/arm64/boot/dts/sprd/ums512-samsung-gta8.dts) into `audio_dma_region` (`2 MiB`, `shared-dma-pool`), `audio_dump_region` (`512 KiB`), and `audio_fixed_region` (`512 KiB`, AGDSP SMSG ring buffer), all `no-map`.

### MCDT rev-1 address translation & runtime PM
- UMS512 uses MCDT revision 1 (`sprd,sc9860-mcdt`), unlike UMS9230 revision 2.
- AGCP DMA sees MCDT at local offset `0x01490000` rather than the AP physical address `0x33490000`, so [`sprd-mcdt.c`](../linux/sound/soc/sprd/sprd-mcdt.c) subtracts `sprd,ap-addr-offset = <0x32000000>` from `chan->fifo_phys`.
- [`sprd-mcdt.c`](../linux/sound/soc/sprd/sprd-mcdt.c) gates `CLK_AUDCP_MCDT_EB` and takes runtime PM references (outside the spinlock) on `power-domains = <&agdsp>` so MCDT register accesses only occur while AUDCP is powered on.
- `sprd_pcm` uses AGCP hardware DMA request IDs (`voice_c = 12`, `fast_p = 9`, `dspcap_c = 14`), not downstream DT software channel indices.

### Three-port VBC routing & I2S master mode for Quad Speakers
- `VBC_IIS0` (24-bit `frame-inversion`, external clock) carries headphone playback; `VBC_IIS1` (24-bit `frame-inversion`, external clock) carries mic capture. Both require `AUDCP_AHB_SYS_CTRL` (`0x335e003c`) bits `0`/`1` set high via `sprd,syscon-audcp-ahb`.
- `VBC_IIS2` (16-bit Philips I2S, normal frame polarity, VBC as clock master via `sprd,iis-master`) drives the 4× AW88266A/AW88261 amplifiers.
- [`vbc-v4-dsp.c`](../linux/sound/soc/sprd/vbc-v4-dsp.c) muxes SoC `PIN_IIS_MATRIX_MTX_CFG` (`0x3245000c`) bits `[9:6]` to `0x0f` (`vbc_iism0`) via `sprd,syscon-pin-ctrl`, binds `VBC_CTL_IIS_PORT_DO` for port `4` (`VBC_IIS_PORT_MST_IIS0`), sends the 4-byte `VBC_CTL_IIS_MASTER_WIDTH_SET` command, and starts `VBC_CTL_IIS_MASTER_START` during `be_hw_params()`. Both `vbc_tx_mux_put()` and `vbc_rx_mux_put()` update DSP routing before `snd_soc_dapm_mux_update_power()` so live DPCM switches see the updated route before `be_hw_params()` and `be_prepare()`.
- UCM2 sets `TX0 MIXER0 Mode` to `INTERCHANGE` when routing to `Speaker` to preserve left/right stereo channel mapping across the speaker pair.

### Quad AW88266A (`0x2013`) & second-source AW88261 (`0x2113`)
- Both hardware variants share `&i2c3` (`0x34..0x37`), `awinic,audio-channel` `<0..3>`, distinct `sound-name-prefix` (`SpkLU`, `SpkRD`, `SpkRU`, `SpkLD`), and a single shared reset GPIO (`<&ap_gpio 51 GPIO_ACTIVE_LOW>`).
- [`aw88261.c`](../linux/sound/soc/codecs/aw88261.c) coordinates the shared GPIO once globally, handles optional `dvdd` supplies, starts and stops amplifiers in DAI `.mute_stream` (rather than DAPM `PRE_PMU`/`POST_PMD`) so live DPCM mux switches (`Headphones` -> `Speaker`) check PLL lock only after `be_hw_params()` starts VBC I2S master clocks, selects `aw882xx_pid_2013_acf.bin` vs `aw882xx_pid_2113_acf.bin` by probed chip ID, and applies PID `0x2013` register differences (`CCO_MUX` in `PLLCTRL3 0x55` bit 2, single-register 10-bit signed `VCALB` efuse in `EFRH`/`EFRM2` `0x78`/`0x79`, `I2STXEN` kept disabled in `I2SCTRL1 0x06` bit 14 to avoid shared-bus contention, and skipping `ULS_HMUTE`, `DBGCTRL`, `I2SCTRL3`, and `frcset` register accesses).
- Because `CONFIG_SND_SOC_AW88261=y` loads ACF firmware during early kernel boot, [`firmware-samsung-gta8/APKBUILD`](../pmaports/device/testing/firmware-samsung-gta8/APKBUILD) bundles `aw882xx_pid_*_acf.bin` into both `/usr/lib/firmware/` and the initramfs via `30-initramfs-firmware-samsung-gta8.files`.
