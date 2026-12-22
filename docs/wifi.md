# Wi-Fi (`UWE5622` / `SC2355` Marlin3-Lite)

## Hardware

- **Chip**: Unisoc `UWE5622` (`SC2355` AB, chip ID `0x2355b001`), a Wi-Fi/BT/GNSS combo whose CP2 core runs Samsung's `wcnmodem.bin`. GNSS is not used.
- **Bus**: `&sdio1` (`mmc2`), 4-bit `SDR104` @ 208 MHz, `non-removable`, `keep-power-in-suspend`.
- **Control node** (`sprd-marlin3`): rails `vddwcn`, `vddwifipa`, `vddsim2`, `vddkpled`; `aux0` 32 kHz clock; enable/reset GPIOs and the out-of-band `m2-wakeup-ap` IRQ (`ap_gpio 32`).
- **Drivers**: out-of-tree `uwe5622_bsp_sdio.ko` + `sprdwl_ng.ko` (from Armbian's `sprd-ums512` tree) in `linux/drivers/net/wireless/uwe5622/`, creating `wlan0`.
- **Firmware** (`firmware-samsung-gta8`, from the stock `wcnmodem` partition via `tools/extract-firmware.sh --pull-wireless`): `uwe5622/wcnmodem.bin`, `uwe5622/wifi_board_config.ini`.

## Quirks & Why the Patches Exist

### Raw `wcnmodem` partition dump
A raw partition dump is 10 MiB, with a `SignerVer` footer at `0xe73b0`. `wcn_boot.c` stops the download at that footer instead of pushing 10 MiB into CP2 IRAM.

### SDIO bring-up
- `sdio1` is non-removable but the chip is only powered later by the driver, so `sdiohal_scan_card` forces a rescan once Marlin3 is up.
- The legacy `__stack_chk_guard` re-export is dropped because it does not build on arm64.

### Short CMD53 reads return zeros
On this SDHCI revision, 4-byte (and other short/unaligned) direct-transfer CMD53 **reads** return all zeros. Writes are fine. That breaks chip-ID, sync and CP2 memory reads. `sdiohal_readl()` / `sdiohal_dt_read()` therefore always read 64/512-byte DMA-aligned blocks and pick out the needed word. This also depends on the `dma_wmb()` fix in `sdhci-sprd` ([`storage.md`](storage.md)).

### Out-of-band IRQ instead of in-band SDIO IRQ
With in-band SDIO interrupts, `sdhci` re-arms the card interrupt without clearing it, so `mmc2` storms at ~38k IRQ/s while idle. That pins CPU0 and keeps the SDIO clock running. Stock Samsung uses the `m2-wakeup-ap` GPIO instead, and so do we: no `CONFIG_SDIO_INBAND_INT`, no `data-irq` / `cap-sdio-irq` in DTS. The driver looks up the GPIO and quiesces/drains RX and `pub_int` IRQs in the right order on suspend.

### SDMA, not ADMA
ADMA scatter-gather hangs packet-mode CMD53 (`-110`). The hardcoded ADMA build flags and `adma-tx`/`adma-rx` DT properties are removed, so the link runs in SDMA mode with contiguous 512-byte-aligned buffers.

### `CONFIG_MEM_PD` is mandatory with stock firmware
After calibration, Samsung's `wcnmodem.bin` raises `MEM_SAVE_BIN` and spins until the AP saves CP2's BT/Wi-Fi memory images, powers those RAMs down and replies `SAVE_CP_MEM`. Without `-DCONFIG_MEM_PD` every later command times out (`-110`). The same mechanism restores BT memory when Bluetooth is unblocked.

Gotcha: because `sdiohal_readl()` reads 64 bytes, polling one hardware spinlock register also "acquires" the next 15. The driver immediately releases (`0x55AA10C5`) any extra slots it grabbed.

### 60 s boot delay from firmware fallback
With `CONFIG_FW_LOADER_USER_HELPER_FALLBACK=y`, looking up the optional `wifi_2355b001_1ant.ini` blocked for 60 s before falling back to `wifi_board_config.ini`. Initial lookups use `request_firmware_direct()`, so `wlan0` appears ~7 s after boot.

### WPA3-SAE
The firmware offloads the SAE Commit/Confirm exchange (via a Unisoc vendor IE in `SET_IE` / `CONNECT`) and returns the PMK in a vendor IE in the connect event, but does **not** run the 4-way handshake. `wpa_supplicant` waits for `PORT_AUTHORIZED` in that mode, so `sprdwl_ng` ([`sae.c`](../linux/drivers/net/wireless/uwe5622/unisocwifi/sae.c)) strips the PMK IE, intercepts EAPOL-Key frames, performs the 4-way and group rekey handshakes in-kernel, installs PTK/GTK/IGTK and signals `cfg80211_port_authorized()`. The key table has 6 slots so IGTK indices 4/5 (802.11w) fit.

### Smaller driver bugs
- Channels 184–216 removed from the 5 GHz table; the ones ≥ 6000 MHz made NetworkManager report fake 6 GHz support.
- `WIFI_CMD_SET_REGDOM` copied 96-byte kernel `ieee80211_reg_rule`s into a 28-byte wire struct; rules are now converted field by field.
- `Chain1_153` / `Chain1_157` INI keys were mapped into the `chain0` TX scale table.
- Empty eFuse MACs fall back to a random locally-administered address (`eth_random_addr()`) instead of leaving `00:00:00:00:00:00` and logging `no valid mac address!` whenever `p2p-dev-wlan0` is created.

### Standby power
- `sdio_pub_int_RegCb` accepts sleep-callback registration (`REQ_SLP` / `WAKEUP_ACK`) before `sdio_pub_int_init()`, avoiding missed sleep handshake callbacks during probe/init.
- `sprdwl_ng` releases its `WIFI` sleep hold (`sprdwcn_bus_allow_sleep(WIFI)`) after system resume and firmware-wakeup handshakes so CP2 can enter runtime sleep between SDIO transfers instead of retrying `REQ_SLP` continuously while awake.
- `sprd-wlan` registers a stateless `device_link` to its `sdiohal` SDIO function device (and drains TX/cmd queues and waits on `suspend_completed` outside `cmd_lock`) so `wiphy_suspend()` completes before `sdiohal_suspend()` and `sdiohal_resume()` completes before `wiphy_resume()`, preventing `dpm_suspend()` deadlocks when suspending with active Wi-Fi/P2P interfaces.
- `SC2730` `WBREQ` hardware LDO gating controls `vddwcn` and `vddwifipa` across standby transitions, while `avdd12-parent-bound-chip` (`SC2730 0x1a4c[0]`) tracks Marlin3 chip power state (unbound while powered on, restored on power-off, remove, and shutdown) rather than `WBREQ` toggling.
- With Wi-Fi associated and BT enabled, Marlin3 adds `~32.5 mA` in short unplugged suspend legs (and up to `~100 mA` total over long PowerDevil sleeps) above the `~40–42 mA` Marlin3-off SoC floor. `sprdwl_ng` holds `MARLIN_WIFI` while loaded and `MARLIN_BLUETOOTH` only powers down when `rfkill0` (`bluetooth`) is blocked, so reaching full chip power-off requires both blocking `rfkill0` and unloading `sprdwl_ng` (see [`battery-and-charging.md`](battery-and-charging.md#standby-current-deep-sleep)).
