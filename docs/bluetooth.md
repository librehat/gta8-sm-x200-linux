# Bluetooth (`UWE5622` / Marlin3-Lite)

## Stack

- **Controller**: BT 5.0 (BR/EDR + LE) on the same `UWE5622` die as Wi-Fi, carried over `sdio1`.
- **Kernel**: out-of-tree `sprdbt_tty.ko` exposes `/dev/ttyBT0` and owns the BT rfkill. Mainline `hci_uart` (H4, built in) is attached on top as line discipline `N_HCI`. This works because `hci_uart` writes from a sleepable workqueue, which `sprdbt_tty`'s blocking write path requires.
- **Firmware config** (`firmware-samsung-gta8`, `/usr/lib/firmware/uwe5622/`): `bt_configure_pskey.ini`, `bt_configure_rf.ini`.
- **Userspace**: [`sprd-bt-attach.c`](../pmaports/device/testing/device-samsung-gta8/sprd-bt-attach.c) → `/usr/bin/sprd-bt-attach`, started by [`sprd-bt.service`](../pmaports/device/testing/device-samsung-gta8/sprd-bt.service) before `bluetooth.service`.
- **HID**: `CONFIG_UHID=y` and `CONFIG_HID_BATTERY_STRENGTH=y` are built in, so `/dev/uhid` exists even with a `boot.img`-only flash. BlueZ needs it for BLE HoG and for classic HID (`UserspaceHID=true` default). Common vendor HID drivers are built as modules.

## Gotchas & Why the Attach Daemon Exists

### rfkill starts blocked
`sprdbt_tty` registers rfkill soft-blocked. Unblocking calls `start_marlin(MARLIN_BLUETOOTH)`, which relies on `CONFIG_MEM_PD` in the Wi-Fi BSP driver to restore CP2's BT memory and start the BT thread (see [`wifi.md`](wifi.md)).

### Vendor commands before HCI
The controller ignores standard HCI until three Unisoc vendor commands are sent raw on `/dev/ttyBT0`:

1. `0xFCA0` — 160-byte PSKey block packed from `bt_configure_pskey.ini`
2. `0xFCA2` — 252-byte RF table packed from `bt_configure_rf.ini`
3. `0xFCA1` `00 00 01` — enable dual mode

Only after all three complete does `sprd-bt-attach` set `N_HCI` + H4, creating `hci0`. Android does this in its vendor HAL, which is why a userspace helper is needed.

### Park mode must be cleared
The stock PSKey advertises LMP Park (`pskey[5] = 0xFF`). BlueZ then sends `Write_Default_Link_Policy` with Park enabled, the firmware rejects it (`0x12`) and `hci0` setup aborts. `sprd-bt-attach` clears bit 0 (`0xFE`).

### Placeholder BD_ADDR
The stock INI has a fixed placeholder address (`6D:6D:8E:8E:8F:8F`). `sprd-bt-attach` replaces placeholder or all-zero addresses with a stable, locally administered address derived from `/etc/machine-id`.

### Packaging
`device-samsung-gta8` sets `!pmb:crossdirect`, because `crossdirect` cannot find `cc1` when compiling `sprd-bt-attach.c`.

### Suspend (`WOBLE_FUN` disabled)
`-DWOBLE_FUN` is disabled in [`tty-sdio/Makefile`](../linux/drivers/net/wireless/uwe5622/tty-sdio/Makefile) so `sprdbt_tty` does not send unused WOBLE commands during suspend.

### Harmless warning
`hci0: Bad flag given (0x1) vs supported (0x6)` when pairing HID devices: `hci_uart` does not support remote wakeup, so BlueZ's wake flag is refused. Input works; Bluetooth just cannot wake the tablet from suspend.
