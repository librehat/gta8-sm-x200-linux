# Storage (eMMC & microSD)

| Controller | Alias | Use | Supplies | Notes |
| :--- | :--- | :--- | :--- | :--- |
| `&sdio3` | `mmc0` | 8-bit eMMC (`HS400ES`/`HS400`/`HS200`) | `vddemmccore` | `non-removable`, `cap-mmc-hw-reset` |
| `&sdio0` | `mmc1` | 4-bit microSD (`SDR104`/`SDR50`) | `vddsdcore`, `vddsdio` | CD on `&eic_sync 19`, active-low |

eMMC (`/dev/mmcblk0`) works. microSD is wired up but untested. The `sprd,phy-delay-*` values are Samsung's calibrated timings from the stock DTS — do not replace them with generic values.

## Why the `sdhci-sprd` Patches Exist

- **Power sequencing & UHS tuning**: mainline `sdhci-sprd` did not sequence power or pick tuning phases correctly for this controller revision; without the fixes `HS400ES` / `SDR104` are unreliable.
- **`dma_wmb()` before `SDHCI_COMMAND`**: ADMA/SDMA descriptors live in coherent memory and must be visible to the controller before the command is issued. The SDIO Wi-Fi link depends on this too (see [`wifi.md`](wifi.md)).
- **8-bank EIC in `gpio-eic-sprd`**: card detect is on `eic_sync` line 19, which needs the 8-bank EIC layout.
- **`CLK_AUTO` gating only on non-SDIO hosts**: auto clock gating breaks SDIO in-band IRQs, so it is suppressed only on hosts that use `MMC_CAP_SDIO_IRQ`. eMMC/microSD hosts (`no-sdio`) and `sdio1` (which uses an external GPIO IRQ) keep auto-gating for power savings.
