1. Download & Run

mkdir -p /home/pi/Downloads && cd /home/pi/Downloads && wget -O raspios-trixie-arm64.img.xz "https://downloads.raspberrypi.com/raspios_arm64/images/raspios_arm64-2026-12-24/2026-12-24-raspios-trixie-arm64.img.xz" && curl -fsSL -H "Accept: application/vnd.github.v3.raw" "https://raw.githubusercontent.com/drewfranklinaustin/custom-raspberry-pi-image-SD-card-and-nvme/refs/heads/main/build-image.sh" -o build-image.sh && chmod +x build-image.sh && sudo bash ./build-image.sh
