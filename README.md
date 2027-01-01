Run this script to create image

sudo curl -fsSL https://raw.githubusercontent.com/drewfranklinaustin/custom-raspberry-pi-image-SD-card-and-nvme/refs/heads/main/pi-image-manager.sh | sudo bash

Build Instruction Written by AI

# Custom Raspberry Pi OS Trixie (64-bit)

Build a customized arm64 Raspberry Pi OS Trixie image for a Raspberry Pi 4 or 5, in one of two layouts. Everything is run from `pi-image-manager.sh`.

## Contents

1. [Layouts](#layouts)
2. [Requirements](#requirements)
3. [Build](#build)
4. [Flash](#flash)
5. [First boot](#first-boot)
6. [Check and troubleshoot](#check-and-troubleshoot)
7. [Test in QEMU (dual-drive only)](#test-in-qemu-dual-drive-only)

## Layouts

| | Dual-drive (option 12) | Single-drive (option 13) |
|---|---|---|
| Flash to | SD card | SD card, USB or NVMe |
| Runs from | NVMe or USB, cloned on first boot | The drive you flashed |
| SD card use | Boot files and swap | Default swap |
| Image | `raspios-trixie-arm64-custom.img.xz` | `raspios-trixie-arm64-single.img.xz` |

**Installed:** Docker Engine (with Buildx and Compose), Waydroid, Google Chrome, Pi-Apps, Steam, Wine (x64), OpenJDK 21, Android command line tools, `adb`, `aapt`, git, htop, btop, tmux, vim, nvme-cli, gparted, synaptic, vlc, openssh-server, openssh-client, ufw, uuid-runtime and mesa-vulkan-drivers.

## Requirements

- **Build host:** Debian, Ubuntu or Raspberry Pi OS with `sudo`, and these packages:
  ```bash
  sudo apt-get update
  sudo apt-get install -y wget xz-utils openssl uuid-runtime mount util-linux python3
  ```
- **Network:** Ethernet or Wi-Fi on the target Pi, since first-boot setup downloads software.
- **Dual-drive:** exactly one NVMe or USB target disk attached at first boot, with nothing mounted from it. **It will be erased.**
- **Single-drive from USB or NVMe:** the Pi's boot order must allow it.

## Build

Run without `sudo`, then choose 12 or 13:

```bash
chmod +x pi-image-manager.sh
./pi-image-manager.sh
```

Images are saved to `~/Downloads`. Settings go in front of the command:

```bash
WIFI_SSID="MyNetwork" WIFI_PASS="MyWifiPassword" SERVE_HTTP=0 ./pi-image-manager.sh
```

| Variable | Default | Description |
|---|---|---|
| `PIWIZ` | `1` | `1` shows the first-boot wizard; `0` creates `TARGET_USER` for headless setups |
| `TARGET_USER` | `pi` | Used only when `PIWIZ=0` |
| `TARGET_PASS` | `raspberry` | Used only when `PIWIZ=0`. **Change it.** |
| `WIFI_SSID`, `WIFI_PASS` | empty | Optional Wi-Fi |
| `WIFI_COUNTRY` | `US` | Wi-Fi regulatory country code |
| `SERVE_HTTP` | asked | `0` skips the HTTP server |
| `COMPRESS_IMG` | `1` | `0` leaves the output as `.img` |
| `DOWNLOADS_DIR` | `~/Downloads` | Where images are saved |
| `IMG_URL` | 2026-12-24 Trixie arm64 | Source image |
| `IMG_NAME` | `raspios-trixie-arm64` | Filename prefix |

Every build starts from the untouched `.base.img.xz` download. If you change `IMG_URL`, delete that file or change `IMG_NAME`.

The HTTP server shares the image on port 8000 with your network. The image can contain your Wi-Fi password and password hash, so press Ctrl+C once downloaded.

## Flash

Use option 2, or Raspberry Pi Imager with **Use custom**. Answer **No** to OS customization.

## First boot

1. **Dual-drive only:** the system is cloned to the NVMe or USB drive, then the Pi reboots.
2. With `PIWIZ=1`, create your account in the setup wizard (screen and keyboard needed). Installation waits for it.
3. Software installs. Your user gets Docker access and **passwordless sudo**, which stays.
4. The Pi reboots when setup succeeds.

SSH is on port 22 with password and key logins.

## Check and troubleshoot

```bash
tail -f /var/log/setup-stage2.log   # progress
lsblk -f                            # drive layout
swapon --show
docker info
```

- Package installs are tried up to three times. A failed step is listed under `Failed steps:` and retried on the next boot.
- Steam, Wine and Android SDK package failures only log a warning.
- The dual-drive clone log is `/var/log/firstrun-nvme.log` on the SD card's second partition.
- Run `sudo waydroid init` before using Waydroid.
- `ufw` is not enabled. Run `sudo ufw allow 22/tcp` before enabling it.

**Known issue:** `android-35` and the build tools fail to install on ARM with `Exec format error`.

## Test in QEMU (dual-drive only)

From a desktop terminal on a Pi:

1. **Option 11**, once: builds the test kernel (an hour or more).
2. **Option 5**, display 1: runs the clone. Close the window if it stays open after `Stage 1 complete!`.
3. **Option 7**, display 1: finish the wizard and let setup run.

Options 4 and 5 erase the previous test drives. QEMU can't test Pi firmware, `config.txt` or hardware drivers, so try important images on a spare card too.
