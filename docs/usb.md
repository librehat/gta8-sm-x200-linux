# USB Peripheral & Gadget Networking

## Hardware

- **PHY**: `&hsphy` (`phy-sprd-usb2`, `vddusb33`).
- **Controller**: `&usb`, Mentor `musb` (`musb-sprd`), `dr_mode = "peripheral"`.
- **Gadget**: ConfigFS (RNDIS/ECM/NCM/ACM). The tablet is `172.16.42.1`; run [`tools/usbnet-up.sh`](../tools/usbnet-up.sh) on the host (`172.16.42.2`), then `ssh user@172.16.42.1` (rootfs) or `root@172.16.42.1` / telnet (initramfs).
- **OTG host mode** is untested. The `usb_otg_vbus` / `sgm4154x-otg-vbus` regulators are already described for future work.

## Quirks & Why the Patches Exist

- **Keep the PHY trim register**: the UMS512 PHY table does a cold-boot clock/reset init but must leave the factory-calibrated trim register untouched instead of writing a generic value.
- **No D+ pull-up before gadget bind**: `musb-sprd` must keep the soft-connect masked until ConfigFS has bound its functions. Connecting early makes the host fail with `device descriptor read/64`.
- **DMA fixes**: TX/RX DMA sequencing, 36-bit addressing and the Unisoc EP0 FIFO erratum. `MUSB_G_NO_SKB_RESERVE` keeps RX buffers aligned, as the DMA engine stalls on unaligned addresses.
- **No unconditional wakeup IRQ** at probe.
- **`CONFIG_USB_G_SERIAL` disabled**: there is only one UDC, and a built-in legacy gadget grabs it before the ConfigFS gadget can bind.
- **Tear down the gadget before gating clocks on suspend**: `musb_suspend()` masks IRQs before the glue suspend runs, so just dropping the role left `f_ncm`'s TX timeout hrtimer armed. It then touched gated MMIO and caused a synchronous external abort. Suspend now clears soft-connect, calls `musb_g_disconnect()` and flushes pending work/timers before `clk_disable_unprepare()`.
