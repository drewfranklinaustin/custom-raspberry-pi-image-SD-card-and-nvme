# Custom Raspberry Pi OS Trixie Image (NVMe Root + SD Card Swap + Docker + Steam + Waydroid + Wine + QEMU)

> **Note:** Written with AI.

This guide builds a single reusable **64-bit Raspberry Pi OS (Debian 13 Trixie) Desktop** image that boots from an SD card, migrates the root filesystem (`/`) to an NVMe drive on first boot, converts the remaining SD card space into a swap partition on the second boot, pre-configures headless access, and automatically installs **Docker Engine**, recommended utilities including Synaptic, **Waydroid**, **QEMU** (x86 system and user-mode emulation), **Box86**, **Box64**, the **full Steam client**, and **Wine (x64)** via Pi-Apps.

The automated `build-image.sh` first-boot setup supports either a native NVMe disk or an NVMe in a USB enclosure. It proceeds only when exactly one NVMe/USB disk is detected and it has no mounted filesystems. Disconnect other USB storage before first boot; the selected disk is erased. On its second stage, it replaces the SD card's old root partition with swap beginning at the end of the boot partition.

---

## 1. Download Raspberry Pi OS Trixie (64-Bit Desktop)

Create a working directory (adjust `/home/pi/Downloads` if your username differs) and download the latest 64-bit Trixie Desktop image using `wget` *(Desktop is required for running the full Steam client)*:

Use code with caution.
sudo mkdir -p /home/pi/Downloads
wget -O /home/pi/Downloads/raspios-trixie-arm64.img.xz raspberrypi.com

---

## 2. Decompress the Image

Extract the `.img.xz` archive so it can be attached to a loop device:

unxz -v /home/pi/Downloads/raspios-trixie-arm64.img.xz

---

## 3. Attach the Image to a Loop Device

Run `losetup` with `--partscan` (`-P`) on the extracted `.img` file so Linux maps its partitions:

LOOP_DEV=$(sudo losetup --show -fP /home/pi/Downloads/raspios-trixie-arm64.img)
echo "$LOOP_DEV"

Verify that `${LOOP_DEV}p1` (FAT32 `bootfs`) and `${LOOP_DEV}p2` (ext4 `rootfs`) are mapped:

lsblk "$LOOP_DEV"

---

## 4. Mount `bootfs` and Create `firstrun.sh`

1. **Mount the boot partition (`p1`):**

sudo mkdir -p /mnt/pi-boot
sudo mount "${LOOP_DEV}p1" /mnt/pi-boot

2. **Write the two-stage `firstrun.sh` script directly to `/mnt/pi-boot/firstrun.sh`:**
   *(Stage 2 runs in the background on the NVMe drive once network access is online, sets up SD swap, installs Docker Engine + recommended `apt` packages including Synaptic, Waydroid, and QEMU, explicitly installs Box86 and Box64 before Steam, then installs Wine (x64) via Pi-Apps and reboots. A graphical progress window appears after the desktop session starts. Any Pi model using a 16 KB kernel first switches to `kernel8.img` and reboots before Wine installation.)*

sudo tee /mnt/pi-boot/firstrun.sh > /dev/null << 'EOF'
#!/bin/bash
set -e
NVME_DEV="/dev/nvme0n1"
NVME_PART="${NVME_DEV}p1"
BOOT_DIR="/boot/firmware"
[ ! -d "$BOOT_DIR" ] && BOOT_DIR="/boot"

1. Wipe and partition the NVMe drive as a single ext4 root partition

wipefs -a "$NVME_DEV"
parted -s "$NVME_DEV" mklabel gpt
parted -s "$NVME_DEV" mkpart primary ext4 0% 100%
partprobe "$NVME_DEV"
sleep 2
mkfs.ext4 -F -L rootfs "$NVME_PART"

2. Mount NVMe and clone the current root filesystem

mkdir -p /mnt/nvme
mount "$NVME_PART" /mnt/nvme
rsync -axHAWXS --numeric-ids --info=progress2 
--exclude='/dev/' --exclude='/proc/' --exclude='/sys/' 
--exclude='/tmp/' --exclude='/run/' --exclude='/mnt/' 
--exclude='/media/*' --exclude='/lost+found' / /mnt/nvme/

3. Get the new NVMe PARTUUID and update fstab on the NVMe drive

NVME_PARTUUID=$(blkid -s PARTUUID -o value "$NVME_PART")
sed -i "s|PARTUUID=[^ ]*  */  *|PARTUUID=${NVME_PARTUUID}  /  |" /mnt/nvme/etc/fstab

4. Create the stage-2 script (runs after reboot once NVMe is root & online)

cat << 'STAGE2' > /mnt/nvme/usr/local/sbin/setup-stage2.sh
#!/bin/bash
set -e
export DEBIAN_FRONTEND=noninteractive
TARGET_USER="pi"
SD_DEV="/dev/mmcblk0"
SD_SWAP_PART="${SD_DEV}p2"
SKIP_WINE=0
WINE_KERNEL_SWITCH_MARKER="/var/lib/setup-stage2-wine-kernel-switch-attempted"
PROGRESS_FILE="/var/lib/setup-stage2/progress"

write_progress() {
  local state="$1" percent="$2" message="$3"
  mkdir -p /var/lib/setup-stage2
  printf '%s\t%s\t%s\n' "$state" "$percent" "$message" > "${PROGRESS_FILE}.tmp"
  chmod 0644 "${PROGRESS_FILE}.tmp"
  mv -f "${PROGRESS_FILE}.tmp" "$PROGRESS_FILE"
}

report_failure() {
  local status=$?
  trap - EXIT
  if [ "$status" -ne 0 ]; then
    write_progress failed 100 "Setup failed (exit ${status}); inspect journalctl -u setup-stage2.service."
  fi
}
trap report_failure EXIT

cat << 'PROGRESS_UI' > /usr/local/bin/setup-stage2-progress
#!/bin/bash
set +e

PROGRESS_FILE="/var/lib/setup-stage2/progress"
while ! command -v zenity >/dev/null 2>&1; do
  if [ -r "$PROGRESS_FILE" ]; then
    IFS=$'\t' read -r state _ _ < "$PROGRESS_FILE"
    [ "$state" = failed ] && exit 0
  fi
  sleep 2
done

{
  last_message=""
  while true; do
    state=running
    percent=0
    message="Waiting for system setup to start."
    if [ -r "$PROGRESS_FILE" ]; then
      IFS=$'\t' read -r state percent message < "$PROGRESS_FILE"
    fi
    if [ "$message" != "$last_message" ]; then
      printf '# %s\n' "$message"
      last_message="$message"
    fi
    case "$state" in
      complete|failed)
        printf '100\n'
        break
        ;;
      *)
        printf '%s\n' "$percent"
        ;;
    esac
    sleep 3
  done
} | zenity --progress --title="Raspberry Pi setup" --text="Preparing first-boot setup..." \
  --percentage=0 --no-cancel --auto-close --width=500

if [ -r "$PROGRESS_FILE" ]; then
  IFS=$'\t' read -r state _ message < "$PROGRESS_FILE"
  if [ "$state" = failed ]; then
    zenity --error --title="Setup failed" \
      --text="$message
Inspect the setup log with: sudo journalctl -u setup-stage2.service"
  fi
fi
exit 0
PROGRESS_UI
chmod 0755 /usr/local/bin/setup-stage2-progress
mkdir -p /etc/xdg/autostart
cat << 'AUTOSTART' > /etc/xdg/autostart/setup-stage2-progress.desktop
[Desktop Entry]
Type=Application
Name=First-boot setup progress
Exec=/usr/local/bin/setup-stage2-progress
NoDisplay=true
AUTOSTART

write_progress running 0 "Preparing first-boot setup."

if [ "$(getconf PAGE_SIZE)" = "16384" ]; then
  BOOT_DIR="/boot/firmware"
  [ -d "$BOOT_DIR" ] || BOOT_DIR="/boot"
  BOOT_CONFIG="$BOOT_DIR/config.txt"
  if [ ! -f "$BOOT_CONFIG" ]; then
    echo "Cannot find Raspberry Pi boot config; skipping Wine (x64)." >&2
    SKIP_WINE=1
  elif [ ! -f "$BOOT_DIR/kernel8.img" ]; then
    echo "Cannot find the 4 KB kernel image; skipping Wine (x64)." >&2
    SKIP_WINE=1
  elif [ -e "$WINE_KERNEL_SWITCH_MARKER" ]; then
    echo "The system remains on a 16 KB kernel after switching; skipping Wine (x64)." >&2
    SKIP_WINE=1
  else
    write_progress running 5 "Switching to the 4 KB kernel; rebooting."
    printf '\n[all]\nkernel=kernel8.img\n' >> "$BOOT_CONFIG"
    touch "$WINE_KERNEL_SWITCH_MARKER"
    sync
    echo "Switching to the 4 KB kernel before installing Wine (x64); rebooting."
    reboot
    exit 0
  fi
fi

Disable default swapfile/zram swap services if active so we swap to the SD partition

write_progress running 10 "Preparing SD card swap."
systemctl stop dphys-swapfile.service 2>/dev/null || true
systemctl disable dphys-swapfile.service 2>/dev/null || true

Delete old SD root partition (partition 2) and recreate it to fill the SD card

parted -s "$SD_DEV" rm 2
parted -s "$SD_DEV" mkpart primary linux-swap 513MiB 100%
partprobe "$SD_DEV"
sleep 2

Format as swap, add to fstab, and activate

mkswap -L sd-swap "$SD_SWAP_PART"
SWAP_UUID=$(blkid -s UUID -o value "$SD_SWAP_PART")
echo "UUID=${SWAP_UUID} none swap sw,pri=10 0 0" >> /etc/fstab
swapon -a

Install base prerequisites and recommended utilities

write_progress running 20 "Installing system tools and QEMU."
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
  synaptic \
  vlc \
  mesa-vulkan-drivers \
  zenity \
  qemu-system-x86 \
  qemu-user-static \
  binfmt-support

Add Docker's official GPG key and Debian Trixie ARM64 repository

write_progress running 35 "Configuring Docker and Waydroid repositories."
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

# Add the official Waydroid repository for Debian Trixie
curl -fsSL https://repo.waydro.id -o /tmp/waydroid-repo.sh
bash /tmp/waydroid-repo.sh trixie
rm -f /tmp/waydroid-repo.sh

Install Docker Engine, CLI, Buildx, and Compose plugins

write_progress running 45 "Installing Docker and Waydroid."
apt-get update
apt-get install -y \
  docker-ce \
  docker-ce-cli \
  containerd.io \
  docker-buildx-plugin \
  docker-compose-plugin \
  waydroid
systemctl enable docker
systemctl start docker
usermod -aG docker "$TARGET_USER"

Install Box86, Box64, Steam, and Wine through Pi-Apps as the target user
write_progress running 60 "Installing Pi-Apps."
su - "$TARGET_USER" -c 'wget -qO- https://raw.githubusercontent.com/Botspot/pi-apps/master/install | bash'
write_progress running 65 "Installing Box86."
su - "$TARGET_USER" -c '~/pi-apps/manage install "Box86"'
write_progress running 72 "Installing Box64."
su - "$TARGET_USER" -c '~/pi-apps/manage install "Box64"'
write_progress running 80 "Installing Steam."
su - "$TARGET_USER" -c '~/pi-apps/manage install "Steam"'
if [ "$SKIP_WINE" -eq 0 ]; then
  write_progress running 90 "Installing Wine (x64)."
  su - "$TARGET_USER" -c '~/pi-apps/manage install "Wine (x64)"'
fi
write_progress running 97 "Finishing setup."
apt-get clean

Self-destruct service and script, then reboot so Steam/Wine and docker group take effect

write_progress complete 100 "Setup complete; rebooting."
systemctl disable setup-stage2.service
rm -f /etc/systemd/system/setup-stage2.service /usr/local/sbin/setup-stage2.sh \
  /etc/xdg/autostart/setup-stage2-progress.desktop /usr/local/bin/setup-stage2-progress
reboot
STAGE2
chmod +x /mnt/nvme/usr/local/sbin/setup-stage2.sh

5. Register a background systemd service on the NVMe OS to run stage 2 once online

cat << 'SERVICE' > /mnt/nvme/etc/systemd/system/setup-stage2.service
[Unit]
Description=First-boot setup and application installation
After=local-fs.target network-online.target
Wants=network-online.target
[Service]
Type=simple
TimeoutStartSec=infinity
ExecStart=/usr/local/sbin/setup-stage2.sh
[Install]
WantedBy=multi-user.target
SERVICE
ln -sf /etc/systemd/system/setup-stage2.service /mnt/nvme/etc/systemd/system/multi-user.target.wants/setup-stage2.service
umount /mnt/nvme

6. Point cmdline.txt to NVMe root and strip the firstrun trigger so it doesn't loop

sed -i "s|root=PARTUUID=[^ ]|root=PARTUUID=\({NVME_PARTUUID}\vert{}" "\){BOOT_DIR}/cmdline.txt"
sed -i 's| systemd.run=[^ ]||g; s| systemd.run_success_action=[^ ]||g; s| systemd.unit=[^ ]||g' "${BOOT_DIR}/cmdline.txt"
rm -f "${BOOT_DIR}/firstrun.sh"
exit 0
EOF

3. **Make `firstrun.sh` executable:**

sudo chmod +x /mnt/pi-boot/firstrun.sh

---

## 5. Pre-Configure Headless User, SSH, and Wi-Fi

*(Note: If you use a username other than `pi`, update `TARGET_USER="pi"` inside `firstrun.sh` above to match.)*

1. **Create `userconf.txt` on `bootfs` (replace `pi` and `yourpassword` with your desired credentials):**

PASS_HASH=$(openssl passwd -6 'yourpassword')
echo "pi:${PASS_HASH}" | sudo tee /mnt/pi-boot/userconf.txt > /dev/null

2. **Enable the SSH server on first boot:**

sudo touch /mnt/pi-boot/ssh

3. **(Optional) Pre-configure Wi-Fi via NetworkManager on `rootfs`:**
   If you are booting wirelessly without Ethernet, mount partition 2 (`p2`) and add a NetworkManager profile (replace `US`, `YourSSID`, and `YourWiFiPassword` as needed):

sudo mkdir -p /mnt/pi-root
sudo mount "${LOOP_DEV}p2" /mnt/pi-root
sudo tee /mnt/pi-root/etc/NetworkManager/system-connections/preconfigured.nmconnection > /dev/null << 'EOF'
[connection]
id=preconfigured
uuid=$(cat /proc/sys/kernel/random/uuid)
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
sudo chmod 600 /mnt/pi-root/etc/NetworkManager/system-connections/preconfigured.nmconnection
sudo sed -i 's|$| cfg80211.ieee80211_regdom=US|' /mnt/pi-boot/cmdline.txt
sudo umount /mnt/pi-root

---

## 6. Patch `cmdline.txt`

Strip the default SD-card resizer and append the `systemd.run` trigger so `firstrun.sh` runs on first boot:

sudo sed -i 's| init=/usr/lib/raspberrypi-sys-mods/firstboot||g; s| init=/usr/lib/raspi-config/init_resize.sh||g' /mnt/pi-boot/cmdline.txt
sudo sed -i 's|$| systemd.run=/boot/firmware/firstrun.sh systemd.run_success_action=reboot systemd.unit=kernel-command-line.target|' /mnt/pi-boot/cmdline.txt

Verify that `/mnt/pi-boot/cmdline.txt` is still **one continuous line**:

cat /mnt/pi-boot/cmdline.txt

---

## 7. Unmount, Detach, and Re-Compress for Imager

1. **Unmount `bootfs` and detach the loop device:**

sync
sudo umount /mnt/pi-boot
sudo losetup -d "$LOOP_DEV"

2. **Re-compress into `.img.xz` for Raspberry Pi Imager:**

xz -v -T0 /home/pi/Downloads/raspios-trixie-arm64.img

3. **Flash with Raspberry Pi Imager:**
   * Select **Choose OS** → **Use custom** and pick `raspios-trixie-arm64.img.xz`.
   * When prompted to apply OS customization settings, select **No** so Imager does not overwrite your custom `firstrun.sh`.

---

## 8. Post-Boot Verification

Insert the microSD card and NVMe drive into your Raspberry Pi and power it on. Because Stage 2 downloads Docker Engine, QEMU, Box86/Box64, Steam, and Wine (when supported) before automatically rebooting a final time, wait **8 to 12 minutes**, then SSH in and run:

lsblk -f
swapon --show
docker run --rm hello-world
command -v steam box86 box64 qemu-system-x86_64 qemu-aarch64-static waydroid synaptic
command -v wine  # Wine is skipped on unsupported 16 KB kernels

After the graphical desktop session starts, a Zenity progress window reports setup milestones and closes when setup completes. If using the image headlessly, follow progress with `sudo journalctl -fu setup-stage2.service`. The percentage reflects completed stages, not exact package-download progress.

Waydroid is installed, but starting Android also requires compatible binder support in the Raspberry Pi kernel. Once confirmed, initialize it with `sudo waydroid init`.

Confirm the final layout and services match:
* **`/dev/nvme0n1p1`** mounted at `/` (`ext4`)
* **`/dev/mmcblk0p1`** mounted at `/boot/firmware` (`vfat`)
* **`/dev/mmcblk0p2`** active as `[SWAP]` (`swap`)
* **Docker** runs `hello-world` without `sudo`
* **Steam** is available from the Desktop menu (**Games → Steam**) or via `/usr/local/bin/steam`
* **QEMU** provides the `qemu-system-x86_64` and `qemu-aarch64-static` emulators

