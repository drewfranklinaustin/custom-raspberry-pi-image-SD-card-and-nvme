1. Download & Run Wifi

curl -fsSL https://raw.githubusercontent.com/drewfranklinaustin/custom-raspberry-pi-image-SD-card-and-nvme/main/build-image.sh -o build-image.sh && chmod +x build-image.sh && sudo bash ./build-image.sh | sudo TARGET_USER="pi" TARGET_PASS="yourpassword" WIFI_SSID="YourSSID" WIFI_PASS="YourWiFiPassword" bash

2. Download & Run Ethernet

curl -fsSL -o /home/pi/Downloads/build-image.sh https://raw.githubusercontent.com/drewfranklinaustin/custom-raspberry-pi-image-SD-card-and-nvme/main/build-image.sh -o build-image.sh && chmod +x build-image.sh && sudo bash ./build-image.sh

3. Download Locally First (To Inspect or Edit)

curl -fsSL https://raw.githubusercontent.com/drewfranklinaustin/custom-raspberry-pi-image-SD-card-and-nvme/main/build-image.sh 

chmod +x build-image.sh

sudo TARGET_USER="pi" TARGET_PASS="yourpassword" ./build-image.sh
