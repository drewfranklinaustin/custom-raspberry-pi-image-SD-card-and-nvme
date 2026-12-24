1. Download & Run

Set `IMG_URL` to the direct URL of the Raspberry Pi OS `.img.xz` image you want to use. The example below uses the dated Trixie image; update the URL when choosing a different release.

```bash
WORK_DIR=/home/pi/Downloads
IMG_URL="https://downloads.raspberrypi.com/raspios_arm64/images/raspios_arm64-2026-12-24/2026-12-24-raspios-trixie-arm64.img.xz"
mkdir -p "$WORK_DIR" && cd "$WORK_DIR" &&
wget -O raspios-trixie-arm64.img.xz "$IMG_URL" &&
curl -fL "https://raw.githubusercontent.com/drewfranklinaustin/custom-raspberry-pi-image-SD-card-and-nvme/refs/heads/main/build-image.sh" -o build-image.sh &&
chmod +x build-image.sh &&
sudo env WORK_DIR="$WORK_DIR" IMG_URL="$IMG_URL" bash ./build-image.sh
```

The script prompts for a password for the configured target user if `TARGET_PASS` is not set. On first boot it erases the configured NVMe drive, then repartitions the SD card as swap; verify `NVME_DEV` and `SD_DEV` in `build-image.sh` before flashing and booting.
