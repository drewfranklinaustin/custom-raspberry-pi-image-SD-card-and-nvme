1. Download & Run

WORK_DIR=/home/pi/Downloads
IMG_URL="https://downloads.raspberrypi.com/raspios_arm64/images/raspios_arm64-2026-12-24/2026-12-24-raspios-trixie-arm64.img.xz"
mkdir -p "$WORK_DIR" && cd "$WORK_DIR" &&
wget -O raspios-trixie-arm64.img.xz "$IMG_URL" &&
curl -fL "https://raw.githubusercontent.com/drewfranklinaustin/custom-raspberry-pi-image-SD-card-and-nvme/refs/heads/copilot/fix-build-image-inputs/build-image.sh" -o build-image.sh &&
chmod +x build-image.sh &&
sudo env WORK_DIR="$WORK_DIR" IMG_URL="$IMG_URL" bash ./build-image.sh
