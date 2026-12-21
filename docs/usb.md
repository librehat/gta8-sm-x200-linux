# USB Dual-Role (OTG Host & Peripheral Networking)

## Hardware

| Component | Node | Driver | Notes |
| :--- | :--- | :--- | :--- |
| USB 2.0 PHY | `&hsphy` | [`phy-sprd-usb2.c`](../linux/drivers/phy/phy-sprd-usb2.c) | High-Speed (`D+`/`D-`) only, supplied by `&vddusb33` |
| USB Controller | `&usb` (`0x5fff0000`) | [`sprd.c`](../linux/drivers/usb/musb/sprd.c) (`musb-sprd`) | Mentor `musb` in `dr_mode = "otg"` via `usb-role-switch` (`peripheral` default) |
| Type-C / PD Controller | `&pmic_typec_pd` (`SC2730`) | [`sc27xx_pd.c`](../linux/drivers/usb/typec/tcpm/sc27xx_pd.c) | Dual-role data/power (`try-power-role = "sink"`), CC detection, 5 V / 1 A source PDO, 5 V / 2 A & 9 V / 1.67 A sink PDOs |
| Host VBUS Supply | `charger@3b` / `charger@6a` (`usb-otg-vbus`) | [`sgm41542_charger.c`](../linux/drivers/power/supply/sgm41542_charger.c), [`bq25890_charger.c`](../linux/drivers/power/supply/bq25890_charger.c) | 5 V boost regulator on `&i2c4`, resolved dynamically by name (`"usb-otg-vbus"`) by `sc27xx_pd` in source/host mode |

### Peripheral Mode (ConfigFS Gadget)

- **Gadget**: ConfigFS (RNDIS/ECM/NCM/ACM). The tablet is `172.16.42.1`; run [`tools/usbnet-up.sh`](../tools/usbnet-up.sh) on the host (`172.16.42.2`), then `ssh user@172.16.42.1` (rootfs) or `root@172.16.42.1` / telnet (initramfs).

### OTG Host Mode

When a USB-C OTG adapter, hub, or peripheral is attached, `sc27xx_pd` detects `Rd` on CC, enables the `"usb-otg-vbus"` boost regulator from the populated charger IC, and switches `&usb` to host mode via `usb-role-switch`. Supported peripheral classes:

- **Mass storage (USB sticks / drives)**: Bulk-Only Transport (`USB_STORAGE`) and UASP (`USB_UAS`), SCSI disk/generic (`BLK_DEV_SD`, `CHR_DEV_SG`), and `vfat`, `exfat`, `ntfs3`, `iso9660` (Joliet/Rock Ridge/zISOFS), `udf`, `ext4` filesystems with UTF-8 NLS.
- **Security keys (YubiKey)**: USB HID (`USB_HID`, `HID_GENERIC`, `HIDRAW`, `USB_HIDDEV`) for OTP/FIDO2/U2F and `usbfs` for CCID/smartcard access.
- **Other common peripherals**: USB hubs, keyboards/mice/gamepads, USB audio DACs/headsets (`SND_USB_AUDIO`), USB-Ethernet (`AX8817X`, `AX88179_178A`, `RTL8152`, `CDCETHER`, `CDC_NCM`, `RNDIS_HOST`, etc.), UVC webcams, and USB serial adapters (`FTDI_SIO`, `CP210X`, `CH341`, `PL2303`, `USB_ACM`).

### No Display Output via USB-C

Wired HDMI / DisplayPort output via the USB-C port is **not supported** in hardware on `SM-X200` / `SM-X205`:

- The USB-C receptacle only routes USB 2.0 `D+`/`D-` (to `&hsphy`) and `CC1`/`CC2` (to `&pmic_typec_pd`).
- The SoC and board lack USB 3.x SuperSpeed TX/RX lanes, a DisplayPort TX controller, a USB-C Alt Mode mux/retimer, and any MHL/HDMI bridge IC.
- Standard USB-C to HDMI/DisplayPort adapters and passive cables cannot output video (only software/USB-2.0 display dongles such as DisplayLink over USB 2.0 could theoretically transfer compressed frames over bulk endpoints).

## Quirks & Why the Patches Exist

### USB2 PHY & MUSB Peripheral

- **Keep the PHY trim register and settle analog power-on**: the UMS512 PHY table does a cold-boot clock/reset init but must leave the factory-calibrated trim register untouched instead of writing a generic value. `sprd_hsphy_power_on()` enables `ANA_EB` before clearing `ISO_SW_EN` / `PS_PD_L` / `PS_PD_S` and waits `1–1.5 ms` so the analog PHY and PLL settle before `musb_start()` asserts `MUSB_POWER_SOFTCONN`.
- **No D+ pull-up before gadget bind**: `musb-sprd` must keep soft-connect masked until ConfigFS has bound its functions. Connecting early makes the host fail with `device descriptor read/64`.
- **DMA fixes**: TX/RX DMA sequencing, 36-bit addressing, 4-byte address alignment bounce buffers, and the Unisoc EP0 FIFO erratum (`musb_dma_pause` around PIO FIFO reads/writes). `MUSB_G_NO_SKB_RESERVE` keeps RX buffers aligned, as the DMA engine stalls on unaligned addresses. `unmap_dma_buffer()` unmaps requests even after `nuke()` releases and clears `ep->dma` (and `musb_gadget_queue()` unmaps on `musb_queue_resume_work()` failure), preventing reused `u_ether` requests from staying `PRE_MAPPED` to freed buffers across `eth_stop()`/`eth_open()`. `sprd_dma`'s `dma_channel_abort()` clears EP DMA bits first, triggers and polls `CHN_CLR` synchronously, and disables/clears channel interrupts; `sprd_musb_dma_interrupt()` guards `CHN_CFG` clearing and completions on `MUSB_DMA_STATUS_BUSY`; and `sprd_musb_interrupt()` masks `MUSB_INTR{USB,RX,TX}` by `MUSB_INTR{USB,RX,TX}E`.
- **No unconditional wakeup IRQ** at probe.
- **`CONFIG_USB_G_SERIAL` disabled**: there is only one UDC, and a built-in legacy gadget grabs it before the ConfigFS gadget can bind.
- **Tear down the gadget, hold runtime PM, and defer suspend role switches**:
  - `musb_suspend()` masks IRQs before the glue suspend runs, so just dropping the role left `f_ncm`'s TX timeout hrtimer armed, which then touched gated MMIO and caused a synchronous external abort. Suspend now clears soft-connect, calls `musb_g_disconnect()`, and flushes pending work/timers (including `gadget_work`) before `clk_disable_unprepare()`.
  - `sc2730-pd` (`tcpm`) runs on an unfreezable kthread worker and leaves Type-C/PD active while a cable is attached, so `sprd_otg_switch_set()` could otherwise be called after `sprd_musb_suspend()` gates the MUSB clock (causing an asynchronous `SError`). `sprd_musb_suspend()` sets `glue->suspended` under `role_lock` so role switches during suspend/resume only update `glue->role_suspended`, and `sprd_musb_complete()` restores the role after child `musb_resume()` has restored context and unblocked runtime PM (avoiding `musb_restore_context()` clobbering `MUSB_POWER` / `MUSB_INTRUSBE`).
  - `sprd_otg_switch_set()` holds a `pm_runtime_resume_and_get()` reference on `musb->controller` while in a non-`NONE` role (and skips reading `MUSB_DEVCTL` when already in `USB_ROLE_NONE`), preventing `musb_runtime_resume()` from running `musb_restore_context()` with a stale unplugged snapshot (`power=0`, `intrusbe=0`) on the first plug after cold boot. On returning to `USB_ROLE_NONE`, it schedules `musb->irq_work` so `musb_pm_runtime_check_session()` drops any `musb->session` reference before releasing the glue reference.

### OTG Host Mode & Role Switching

- **Host TX/RX DMA sequencing & alignment**: Unisoc SPRD DMA requires `MUSB_TXCSR` (`AUTOSET | DMAMODE | DMAENAB | MODE`) to be programmed before starting the DMA channel and cleared in order (`AUTOSET | DMAENAB` then `DMAMODE`) on completion/abort. Host RX lacks working `AUTOREQ` pre-programming, so it uses per-packet mode-0 DMA after `RXPKTRDY` and falls back to PIO for 0-byte ZLPs (`RXCOUNT == 0`). `musb_map_urb_for_dma()` always enforces 4-byte bounce buffers for `MUSB_DMA_SPRD`.
- **OTG role-switch isolation & UDC linkage**: in `MUSB_OTG` mode, `musb_gadget_start()` / `musb_pullup()` / `musb_host_setup()` must not power on the PHY or assert `MUSB_POWER_SOFTCONN` while unplugged or in host mode; `sprd_otg_switch_set()` (serialized by `role_lock` and registered under the `musb-hdrc` controller device with `udc` set after `musb_init_controller()` finishes core/IRQ/host/gadget setup) solely owns PHY power, mode, session, and `softconnect` restoration, and exposes the UDC link to `usb-signaller`.
- **`sc27xx_pd` reliability fixes**:
  - Register `tcpm_port` before requesting PMIC Type-C/PD IRQs and resolve the OTG VBUS regulator from DT `vbus-supply` with a dynamic name fallback to `"usb-otg-vbus"` (including lazy lookup in `set_vbus()` so either second-sourced charger on `i2c4` can probe later without a static `fw_devlink` dependency), using `regulator_force_disable()` for any boot-enabled rail.
  - Honor the connector's `try-power-role` in `start_toggling()` and `set_cc()` so unplugging host peripherals clears any latched `Try.SRC` state and restores `Try.SNK` when reconnecting to a dual-role PC port.
  - Read 5-bit `typec_cc1_cal` / `typec_cc2_cal` efuse cells with `*val = 0` initialization so uninitialized stack bytes are not ORed into `SC27XX_TYPEC_RTRIM`.
  - Unlock `pd->lock` on `sc27xx_typec_irq()` error paths, mark `SC27XX_POWERED_CABLE` online, and skip 500 ms VBUS polling timeouts when VBUS is intentionally off or on during role transitions.
  - Clear `SC27XX_TYPEC_PD_CONSTRUCT` (and `pd->constructed`) on Type-C detach and PD hard resets so re-attaching a PD charger cleanly renegotiates a fresh contract.
