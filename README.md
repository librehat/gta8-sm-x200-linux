# gta8-sm-x200-linux
Nura (postmarketOS) Linux port for Samsung Galaxy Tab A8 10.5 (2021): SM-X200 (Wi-Fi) and SM-X205 (LTE).

## Supported Models

| Model | Variant | Status |
| --- | --- | --- |
| SM-X200 | Wi-Fi | Supported |
| SM-X205 | LTE | Supported (cellular modem not working) |

Both models share the same board, kernel, DTB and images.

## Installation

Read `INSTALL.md` for instructions on installing and flashing this Nura Edge port onto the tablet.

## Development

Read `DEVELOPMENT.md` for information on setting up the development environment and building the port.

## AI Agents
AI Agents must read `AGENTS.md` and follow the instructions outlined there for all development work.

## Status

| Feature | Status |
| --- | --- |
| eMMC | Working |
| microSD | Working |
| Physical Buttons | Working |
| Display | Working |
| Touchscreen | Working |
| GPU | Working |
| Audio | Working |
| Wi-Fi | Working |
| Bluetooth | Working |
| Camera | Partial |
| Battery Monitoring | Working |
| Charging | Working |
| Fast Charging | Working |
| USB OTG | Working |
| USB Networking | Working |
| Sensors | Working |
| Suspend / Deep Sleep | Partial |
| Cellular / LTE | Not working |

## Hardware Documentation

Subsystem notes, bring-up architecture, and SM-X200 / SM-X205 hardware/driver quirks are documented under [`docs/`](docs/README.md).