# Custom Raspberry Pi OS Trixie Image (NVMe Root + SD Card Swap + Docker + Steam)

> **Note:** Written with AI.

This guide builds a single reusable **64-bit Raspberry Pi OS (Debian 13 Trixie) Desktop** image that boots from an SD card, migrates the root filesystem (`/`) to an NVMe drive on first boot, converts the remaining SD card space into a swap partition on the second boot, pre-configures headless access, and automatically installs **Docker Engine**, recommended utilities, and the **full Steam client** (via Box86/Box64).

---

## 1. Download Raspberry Pi OS Trixie (64-Bit Desktop)

Create a working directory (adjust `/home/pi/Downloads` if your username differs) and download the latest 64-bit Trixie Desktop image using `wget` *(Desktop is required for running the full Steam client)*:

```bash
sudo mkdir -p /home/pi/Downloads
wget -O raspios_arm64/images/raspios_arm64-2026-12-24/2026-12-24-raspios-trixie-arm64.img.xz https://raspberrypi.com

Use code with caution.

2. Decompress the Image

Extract the .img.xz archive so it can be attached to a loop device:
bash
unxz -v /home/pi/Downloads/r2026-12-24-raspios-trixie-arm64.img.xz

Use code with caution.

3. Attach the Image to a Loop Device

Run losetup with --partscan (-P) on the extracted .img file so Linux maps its partitions:

bash
LOOP_DEV=\$(sudo losetup --show -fP /home/pi/Downloads/raspios-trixie-arm64.img)
echo "\$LOOP_DEV"
Use code with caution.
Verify that ${LOOP_DEV}p1 (FAT32 bootfs) and ${LOOP_DEV}p2 (ext4 rootfs) are mapped:
bash
lsblk "\$LOOP_DEV"
Use code with caution.

4. Mount bootfs and Create firstrun.sh

1. Mount the boot partition (p1):bash

sudo mkdir -p /mnt/pi-boot

sudo mount "\${LOOP_DEV}p1" /mnt/pi-boot

Use code with caution.

2. Write the two-stage firstrun.sh script directly to /mnt/pi-boot/firstrun.sh:
(Stage 2 runs on the NVMe drive once network access is online, sets up SD swap, installs Docker Engine + recommended apt packages, installs full Steam via Pi-Apps/Box86/Box64, and reboots.)bash

sudo tee /mnt/pi-boot/firstrun.sh > /dev/null << 'EOF'
#!/bin/bash
set -e

NVME_DEV="/dev/nvme0n1"
NVME_PART="\${NVME_DEV}p1"
BOOT_DIR="/boot/firmware"
[ ! -d "\$BOOT_DIR" ] && BOOT_DIR="/boot"

# 1. Wipe and partition the NVMe drive as a single ext4 root partition
wipefs -a "\$NVME_DEV"
parted -s "\$NVME_DEV" mklabel gpt
parted -s "\$NVME_DEV" mkpart primary ext4 0% 100%
partprobe "\$NVME_DEV"
sleep 2
mkfs.ext4 -F -L rootfs "\$NVME_PART"

# 2. Mount NVMe and clone the current root filesystem
mkdir -p /mnt/nvme
mount "\$NVME_PART" /mnt/nvme
rsync -axHAWXS --numeric-ids --info=progress2 \
  --exclude='/dev/*' --exclude='/proc/*' --exclude='/sys/*' \
  --exclude='/tmp/*' --exclude='/run/*' --exclude='/mnt/*' \
  --exclude='/media/*' --exclude='/lost+found' / /mnt/nvme/

# 3. Get the new NVMe PARTUUID and update fstab on the NVMe drive
NVME_PARTUUID=\$(blkid -s PARTUUID -o value "\$NVME_PART")
sed -i "s|PARTUUID=[^ ]*  */  *|PARTUUID=\${NVME_PARTUUID}  /  |" /mnt/nvme/etc/fstab

# 4. Create the stage-2 script (runs after reboot once NVMe is root & online)

cat << 'STAGE2' > /mnt/nvme/usr/local/sbin/setup-stage2.sh
#!/bin/bash
set -e
export DEBIAN_FRONTEND=noninteractive

TARGET_USER="pi"
SD_DEV="/dev/mmcblk0"
SD_SWAP_PART="\${SD_DEV}p2"

# Disable default swapfile/zram swap services if active so we swap to the SD partition
systemctl stop dphys-swapfile.service 2>/dev/null || true
systemctl disable dphys-swapfile.service 2>/dev/null || true

# Delete old SD root partition (partition 2) and recreate it to fill the SD card
parted -s "\$SD_DEV" rm 2
parted -s "\$SD_DEV" mkpart primary linux-swap 513MiB 100%
partprobe "\$SD_DEV"
sleep 2

# Format as swap, add to fstab, and activate
mkswap -L sd-swap "\$SD_SWAP_PART"
SWAP_UUID=\$(blkid -s UUID -o value "\$SD_SWAP_PART")
echo "UUID=\${SWAP_UUID} none swap sw,pri=10 0 0" >> /etc/fstab
swapon -a

# Install base prerequisites and recommended utilities

apt-get update
apt-get install -y --no-install-recommends \
  ca-certificates \
  curl \
  wget \
  gnupg \
  git \
  htop \
  btop \
  tmux \
  vim \
  nvme-cli \
  gparted \
  vlc \
  mesa-vulkan-drivers

# Add Docker's official GPG key and Debian Trixie ARM64 repository
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc

cat << 'DOCKERREPO' > /etc/apt/sources.list.d/docker.sources
Types: deb
URIs: https://download.docker.com/linux/debian
Suites: trixie
Components: stable
Architectures: arm64
Signed-By: /etc/apt/keyrings/docker.asc
DOCKERREPO

# Install Docker Engine, CLI, Buildx, and Compose plugins
apt-get update
apt-get install -y \
  docker-ce \
  docker-ce-cli \
  containerd.io \
  docker-buildx-plugin \
  docker-compose-plugin

systemctl enable docker
systemctl start docker
usermod -aG docker "\$TARGET_USER"

# Install Pi-Apps and full x86_64 Steam (with Box86/Box64) as the target user
su - "\$TARGET_USER" -c 'wget -qO- https://raw.githubusercontent.com/Botspot/pi-apps/master/install | bash'
su - "\$TARGET_USER" -c '~/pi-apps/manage install "Steam"'

apt-get clean

# Self-destruct service and script, then reboot so Steam/Box64 and docker group take effect

systemctl disable setup-stage2.service

rm -f /etc/systemd/system/setup-stage2.service /usr/local/sbin/setup-stage2.sh

reboot

STAGE2

chmod +x /mnt/nvme/usr/local/sbin/setup-stage2.sh

# 5. Register a one-shot systemd service on the NVMe OS to run stage 2 once online

cat << 'SERVICE' > /mnt/nvme/etc/systemd/system/setup-stage2.service
[Unit]
Description=Convert SD card to swap and install Docker and Steam
After=local-fs.target network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/setup-stage2.sh

[Install]
WantedBy=multi-user.target
SERVICE

ln -sf /etc/systemd/system/setup-stage2.service /mnt/nvme/etc/systemd/system/multi-user.target.wants/setup-stage2.service

umount /mnt/nvme

# 6. Point cmdline.txt to NVMe root and strip the firstrun trigger so it doesn't loop

sed -i "s|root=PARTUUID=[^ ]*|root=PARTUUID=\${NVME_PARTUUID}|" "\${BOOT_DIR}/cmdline.txt"
sed -i 's| systemd.run=[^ ]*||g; s| systemd.run_success_action=[^ ]*||g; s| systemd.unit=[^ ]*||g' "\${BOOT_DIR}/cmdline.txt"

rm -f "\${BOOT_DIR}/firstrun.sh"
exit 0
EOF
Use code with caution.
3. Make firstrun.sh executable:bash
sudo chmod +x /mnt/pi-boot/firstrun.sh
Use code with caution.

5. Pre-Configure Headless User, SSH, and Wi-Fi

(Note: If you use a username other than pi, update TARGET_USER="pi" inside firstrun.sh above to match.)
1. Create userconf.txt on bootfs (replace pi and yourpassword with your desired credentials):bash
PASS_HASH=\$(openssl passwd -6 'yourpassword')
echo "pi:\${PASS_HASH}" | sudo tee /mnt/pi-boot/userconf.txt > /dev/null
Use code with caution.
2. Enable the SSH server on first boot:bash
sudo touch /mnt/pi-boot/ssh
Use code with caution.
3. (Optional) Pre-configure Wi-Fi via NetworkManager on rootfs:
If you are booting wirelessly without Ethernet, mount partition 2 (p2) and add a NetworkManager profile (replace US, YourSSID, and YourWiFiPassword as needed):bash
sudo mkdir -p /mnt/pi-root
sudo mount "\${LOOP_DEV}p2" /mnt/pi-root

sudo tee /mnt/pi-root/etc/NetworkManager/system-connections/preconfigured.nmconnection > /dev/null << 'EOF'
[connection]
id=preconfigured
uuid=\$(cat /proc/sys/kernel/random/uuid)
type=wifi
autoconnect=true

[wifi]
mode=infrastructure
ssid=YourSSID

[wifi-security]
key-mgmt=wpa-psk
psk=YourWiFiPassword

[ipv4]
method=auto

[ipv6]
method=auto
EOF

sudo chmod 600 /mnt/pi-root/etc/NetworkManager/system-

connections/preconfigured.nmconnection

sudo sed -i 's|\$| cfg80211.ieee80211_regdom=US|' /mnt/pi-boot/cmdline.txt
sudo umount /mnt/pi-root
Use code with caution.

6. Patch cmdline.txt

Strip the default SD-card resizer and append the systemd.run trigger so firstrun.sh runs on first boot:

bash
sudo sed -i 's| init=/usr/lib/raspberrypi-sys-mods/firstboot||g; s| init=/usr/lib/raspi-config/init_resize.sh||g' /mnt/pi-boot/cmdline.txt
sudo sed -i 's|\$| systemd.run=/boot/firstrun.sh systemd.run_success_action=reboot systemd.unit=kernel-command-line.target|' /mnt/pi-boot/cmdline.txt
Use code with caution.
Verify that /mnt/pi-boot/cmdline.txt is still one continuous line:
bash
cat /mnt/pi-boot/cmdline.txt

Use code with caution.

7. Unmount, Detach, and Re-Compress for Imager

1. Unmount bootfs and detach the loop device:bash
sync
sudo umount /mnt/pi-boot
sudo losetup -d "\$LOOP_DEV"
Use code with caution.
2. Re-compress into .img.xz for Raspberry Pi Imager:bash
xz -v -T0 /home/pi/Downloads/raspios-trixie-arm64.img
Use code with caution.
3. Flash with Raspberry Pi Imager:
	• Select Choose OS → Use custom and pick raspios-trixie-arm64.img.xz.
	• When prompted to apply OS customization settings, select No so Imager does not overwrite your custom firstrun.sh.

8. Post-Boot Verification

Insert the microSD card and NVMe drive into your Raspberry Pi and power it on. Because Stage 2 downloads Docker Engine, Box86/Box64, and Steam before automatically rebooting a final time, wait 8 to 12 minutes, then SSH in and run:
bash
lsblk -f
swapon --show
docker run --rm hello-world
which steam box64
Use code with caution.
Confirm the final layout and services match:
• /dev/nvme0n1p1 mounted at / (ext4)
• /dev/mmcblk0p1 mounted at /boot/firmware (vfat)
• /dev/mmcblk0p2 active as [SWAP] (swap)
• Docker runs hello-world without sudo
• Steam is available from the Desktop menu (Games → Steam) or via /usr/local/bin/steam

*(Note: When pasting into GitHub, replace any escaped `\$` with `$` if your browser retains the backslashes.)*
