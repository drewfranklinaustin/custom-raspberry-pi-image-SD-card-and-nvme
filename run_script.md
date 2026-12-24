1. One-Line Download & Run

(Replace yourpassword, YourSSID, and YourWiFiPassword before running—or omit WIFI_SSID and WIFI_PASS if using Ethernet.)

curl -fsSL https://raw.githubusercontent.com/drewfranklinaustin/custom-raspberry-pi-image-SD-card-and-nvme/main/build-image.sh | \
  sudo TARGET_USER="pi" TARGET_PASS="yourpassword" WIFI_SSID="YourSSID" WIFI_PASS="YourWiFiPassword" bash

2. Download Locally First (To Inspect or Edit)

3. curl -fLO https://raw.githubusercontent.com/drewfranklinaustin/custom-raspberry-pi-image-SD-card-and-nvme/main/build-image.sh
chmod +x build-image.sh
sudo TARGET_USER="pi" TARGET_PASS="yourpassword" ./build-image.sh
