#!/bin/bash
set -euo pipefail

# ==============================================================================
# Configuration (override via environment variables or edit defaults below)
# ==============================================================================
WORK_DIR="${WORK_DIR:-$HOME/Downloads}"
IMG_URL="${IMG_URL:-https://downloads.raspberrypi.com/raspios_arm64/images/raspios_arm64-2026-12-24/2026-12-24-raspios-trixie-arm64.img.xz}"
IMG_NAME="${IMG_NAME:-raspios-trixie-arm64}"

TARGET_USER="${TARGET_USER:-pi}"
TARGET_PASS="${TARGET_PASS:-raspberry}"

# Optional Wi-Fi (leave WIFI_SSID empty to skip Wi-Fi setup)
WIFI_SSID="${WIFI_SSID:-}"
WIFI_PASS="${WIFI_PASS:-}"
WIFI_COUNTRY="${WIFI_COUNTRY:-US}"

SD_DEV="${SD_DEV:-/dev/mmcblk0}"

BOOT_MNT="/mnt/pi-boot"
ROOT_MNT="/mnt/pi-root"
LOOP_DEV=""

# ==============================================================================
# Cleanup trap (ensures mounts and loop devices are detached on exit or error)
# ==============================================================================
cleanup() {
  sync || true
  mountpoint -q "$BOOT_MNT" && umount "$BOOT_MNT" || true
  mountpoint -q "$ROOT_MNT" && umount "$ROOT_MNT" || true
  if [ -n "$LOOP_DEV" ] && losetup "$LOOP_DEV" &>/dev/null; then
    losetup -d "$LOOP_DEV" || true
  fi
}
trap cleanup EXIT

if [ "$(id -u)" -ne 0 ]; then
  echo "Please run as root (e.g., sudo ./build-image.sh)"
  exit 1
fi

for cmd in wget unxz losetup sed openssl uuidgen xz; do
  if ! command -v "$cmd" &>/dev/null; then
    echo "Missing required tool: $cmd"
    exit 1
  fi
done

mkdir -p "$WORK_DIR" "$BOOT_MNT" "$ROOT_MNT"
cd "$WORK_DIR"

# ==============================================================================
# 1. Download & Decompress Image
# ==============================================================================
if [ ! -f "${IMG_NAME}.img" ]; then
  if [ ! -f "${IMG_NAME}.img.xz" ]; then
    echo ">>> Downloading 64-bit Raspberry Pi OS Trixie..."
    wget -O "${IMG_NAME}.img.xz" "$IMG_URL"
  fi
  echo ">>> Decompressing ${IMG_NAME}.img.xz..."
  unxz -v "${IMG_NAME}.img.xz"
fi

# ==============================================================================
# 2. Attach Loop Device & Mount Boot Partition
# ==============================================================================
echo ">>> Attaching loop device..."
LOOP_DEV=$(losetup --show -fP "${IMG_NAME}.img")
echo "Attached at $LOOP_DEV"
mount "${LOOP_DEV}p1" "$BOOT_MNT"

# ==============================================================================
# 3. Write Two-Stage firstrun.sh
# ==============================================================================
echo ">>> Writing firstrun.sh to boot partition..."
cat << EOF > "${BOOT_MNT}/firstrun.sh"
#!/bin/bash
set -e

BOOT_DIR="/boot/firmware"
[ ! -d "\$BOOT_DIR" ] && BOOT_DIR="/boot"

find_target_disk() {
  local dev type tran
  local -a candidates=()

  while read -r dev type tran; do
    [ "\$type" = "disk" ] || continue
    case "\$tran" in
      nvme|usb) ;;
      *) continue ;;
    esac
    candidates+=("\$dev")
  done < <(lsblk -dnpo NAME,TYPE,TRAN)

  if [ "\${#candidates[@]}" -ne 1 ]; then
    echo "Expected exactly one NVMe or USB disk; found \${#candidates[@]}." >&2
    printf 'Candidate: %s\\n' "\${candidates[@]}" >&2
    return 1
  fi

  if lsblk -nrpo MOUNTPOINT "\${candidates[0]}" | grep -q '[^[:space:]]'; then
    echo "Target disk \${candidates[0]} has mounted filesystems; refusing to erase it." >&2
    return 1
  fi

  printf '%s\\n' "\${candidates[0]}"
}

TARGET_DEV=\$(find_target_disk)
case "\$TARGET_DEV" in
  /dev/nvme*|/dev/mmcblk*) TARGET_PART="\${TARGET_DEV}p1" ;;
  *) TARGET_PART="\${TARGET_DEV}1" ;;
esac
echo "Using unmounted target disk \$TARGET_DEV"

# 1. Wipe and partition the selected disk as a single ext4 root partition
wipefs -a "\$TARGET_DEV"
parted -s "\$TARGET_DEV" mklabel gpt
parted -s "\$TARGET_DEV" mkpart primary ext4 0% 100%
partprobe "\$TARGET_DEV"
sleep 2
mkfs.ext4 -F -L rootfs "\$TARGET_PART"

# 2. Mount the target disk and clone the current root filesystem
mkdir -p /mnt/nvme
mount "\$TARGET_PART" /mnt/nvme
rsync -axHAWXS --numeric-ids --info=progress2 \\
  --exclude='/dev/*' --exclude='/proc/*' --exclude='/sys/*' \\
  --exclude='/tmp/*' --exclude='/run/*' --exclude='/mnt/*' \\
  --exclude='/media/*' --exclude='/lost+found' / /mnt/nvme/

# 3. Get the new NVMe PARTUUID and update fstab on the NVMe drive
TARGET_PARTUUID=\$(blkid -s PARTUUID -o value "\$TARGET_PART")
sed -i "s|PARTUUID=[^ ]*  */  *|PARTUUID=\${TARGET_PARTUUID}  /  |" /mnt/nvme/etc/fstab

# 4. Create Stage 2 script (runs after reboot once NVMe is root & online)
cat << 'STAGE2' > /mnt/nvme/usr/local/sbin/setup-stage2.sh
#!/bin/bash
set -e
export DEBIAN_FRONTEND=noninteractive

TARGET_USER="${TARGET_USER}"
SD_DEV="${SD_DEV}"
SD_SWAP_PART="\${SD_DEV}p2"
SKIP_WINE=0
WINE_KERNEL_SWITCH_MARKER="/var/lib/setup-stage2-wine-kernel-switch-attempted"
PROGRESS_FILE="/var/lib/setup-stage2/progress"

write_progress() {
  local state="\$1" percent="\$2" message="\$3"
  mkdir -p /var/lib/setup-stage2
  printf '%s\t%s\t%s\n' "\$state" "\$percent" "\$message" > "\${PROGRESS_FILE}.tmp"
  chmod 0644 "\${PROGRESS_FILE}.tmp"
  mv -f "\${PROGRESS_FILE}.tmp" "\$PROGRESS_FILE"
}

report_failure() {
  local status=\$?
  trap - EXIT
  if [ "\$status" -ne 0 ]; then
    write_progress failed 100 "Setup failed (exit \${status}); inspect journalctl -u setup-stage2.service."
  fi
}
trap report_failure EXIT

cat << 'PROGRESS_UI' > /usr/local/bin/setup-stage2-progress
#!/bin/bash
set +e

PROGRESS_FILE="/var/lib/setup-stage2/progress"
while ! command -v zenity >/dev/null 2>&1; do
  if [ -r "\$PROGRESS_FILE" ]; then
    IFS=\$'\t' read -r state _ _ < "\$PROGRESS_FILE"
    [ "\$state" = failed ] && exit 0
  fi
  sleep 2
done

{
  last_message=""
  while true; do
    state=running
    percent=0
    message="Waiting for system setup to start."
    if [ -r "\$PROGRESS_FILE" ]; then
      IFS=\$'\t' read -r state percent message < "\$PROGRESS_FILE"
    fi
    if [ "\$message" != "\$last_message" ]; then
      printf '# %s\n' "\$message"
      last_message="\$message"
    fi
    case "\$state" in
      complete|failed)
        printf '100\n'
        break
        ;;
      *)
        printf '%s\n' "\$percent"
        ;;
    esac
    sleep 3
  done
} | zenity --progress --title="Raspberry Pi setup" --text="Preparing first-boot setup..." \
  --percentage=0 --no-cancel --auto-close --width=500

if [ -r "\$PROGRESS_FILE" ]; then
  IFS=\$'\t' read -r state _ message < "\$PROGRESS_FILE"
  if [ "\$state" = failed ]; then
    zenity --error --title="Setup failed" \
      --text="\$message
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

if [ "\$(getconf PAGE_SIZE)" = "16384" ]; then
  BOOT_DIR="/boot/firmware"
  [ -d "\$BOOT_DIR" ] || BOOT_DIR="/boot"
  BOOT_CONFIG="\$BOOT_DIR/config.txt"
  if [ ! -f "\$BOOT_CONFIG" ]; then
    echo "Cannot find Raspberry Pi boot config; skipping Wine (x64)." >&2
    SKIP_WINE=1
  elif [ ! -f "\$BOOT_DIR/kernel8.img" ]; then
    echo "Cannot find the 4 KB kernel image; skipping Wine (x64)." >&2
    SKIP_WINE=1
  elif [ -e "\$WINE_KERNEL_SWITCH_MARKER" ]; then
    echo "The system remains on a 16 KB kernel after switching; skipping Wine (x64)." >&2
    SKIP_WINE=1
  else
    write_progress running 5 "Switching to the 4 KB kernel; rebooting."
    printf '\\n[all]\\nkernel=kernel8.img\\n' >> "\$BOOT_CONFIG"
    touch "\$WINE_KERNEL_SWITCH_MARKER"
    sync
    echo "Switching to the 4 KB kernel before installing Wine (x64); rebooting."
    reboot
    exit 0
  fi
fi

# Disable default swapfile/zram swap services so we swap to the SD partition
write_progress running 10 "Preparing SD card swap."
systemctl stop dphys-swapfile.service 2>/dev/null || true
systemctl disable dphys-swapfile.service 2>/dev/null || true

# Replace the old SD root partition with swap, starting after the boot partition
SD_SWAP_START=\$(parted -m -s "\$SD_DEV" unit MiB print | awk -F: '\$1 == "1" { print \$3 }')
if [ -z "\$SD_SWAP_START" ]; then
  echo "Could not determine the end of SD boot partition 1 on \$SD_DEV." >&2
  exit 1
fi
if parted -m -s "\$SD_DEV" print | awk -F: '\$1 == "2" { found = 1 } END { exit !found }'; then
  parted -s "\$SD_DEV" rm 2
fi
parted -s "\$SD_DEV" mkpart primary linux-swap "\$SD_SWAP_START" 100%
partprobe "\$SD_DEV"
sleep 2

# Format as swap, add to fstab, and activate
mkswap -L sd-swap "\$SD_SWAP_PART"
SWAP_UUID=\$(blkid -s UUID -o value "\$SD_SWAP_PART")
echo "UUID=\${SWAP_UUID} none swap sw,pri=10 0 0" >> /etc/fstab
swapon -a

# Install base prerequisites and recommended utilities
write_progress running 20 "Installing system tools and QEMU."
apt-get update
apt-get install -y --no-install-recommends \\
  ca-certificates \\
  curl \\
  wget \\
  gnupg \\
  git \\
  htop \\
  btop \\
  tmux \\
  vim \\
  nvme-cli \\
  gparted \\
  synaptic \\
  vlc \\
  mesa-vulkan-drivers \\
  zenity \\
  qemu-system-x86 \\
  qemu-user-static \\
  binfmt-support

# Add Docker's official GPG key and Debian Trixie ARM64 repository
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

# Install Docker Engine, CLI, Buildx, and Compose plugins
write_progress running 45 "Installing Docker and Waydroid."
apt-get update
apt-get install -y \\
  docker-ce \\
  docker-ce-cli \\
  containerd.io \\
  docker-buildx-plugin \\
  docker-compose-plugin \\
  waydroid

systemctl enable docker
systemctl start docker
usermod -aG docker "\$TARGET_USER"

# Install Box86, Box64, Steam, and Wine through Pi-Apps as the target user
write_progress running 60 "Installing Pi-Apps."
su - "\$TARGET_USER" -c 'wget -qO- https://raw.githubusercontent.com/Botspot/pi-apps/master/install | bash'
write_progress running 65 "Installing Box86."
su - "\$TARGET_USER" -c '~/pi-apps/manage install "Box86"'
write_progress running 72 "Installing Box64."
su - "\$TARGET_USER" -c '~/pi-apps/manage install "Box64"'
write_progress running 80 "Installing Steam."
su - "\$TARGET_USER" -c '~/pi-apps/manage install "Steam"'
if [ "\$SKIP_WINE" -eq 0 ]; then
  write_progress running 90 "Installing Wine (x64)."
  su - "\$TARGET_USER" -c '~/pi-apps/manage install "Wine (x64)"'
fi

write_progress running 97 "Finishing setup."
apt-get clean

# Self-destruct service and script, then reboot
write_progress complete 100 "Setup complete; rebooting."
systemctl disable setup-stage2.service
rm -f /etc/systemd/system/setup-stage2.service /usr/local/sbin/setup-stage2.sh \
  /etc/xdg/autostart/setup-stage2-progress.desktop /usr/local/bin/setup-stage2-progress
reboot
STAGE2

chmod +x /mnt/nvme/usr/local/sbin/setup-stage2.sh

# 5. Register one-shot systemd service on NVMe OS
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

# 6. Point cmdline.txt to NVMe root and remove firstrun trigger
sed -i "s|root=PARTUUID=[^ ]*|root=PARTUUID=\${TARGET_PARTUUID}|" "\${BOOT_DIR}/cmdline.txt"
sed -i 's| systemd.run=[^ ]*||g; s| systemd.run_success_action=[^ ]*||g; s| systemd.unit=[^ ]*||g' "\${BOOT_DIR}/cmdline.txt"

rm -f "\${BOOT_DIR}/firstrun.sh"
exit 0
EOF

chmod +x "${BOOT_MNT}/firstrun.sh"

# ==============================================================================
# 4. Pre-Configure Headless User, SSH, and Optional Wi-Fi
# ==============================================================================
echo ">>> Configuring headless user (${TARGET_USER}) and SSH..."
PASS_HASH=$(openssl passwd -6 "$TARGET_PASS")
echo "${TARGET_USER}:${PASS_HASH}" > "${BOOT_MNT}/userconf.txt"
touch "${BOOT_MNT}/ssh"

if [ -n "$WIFI_SSID" ]; then
  echo ">>> Configuring Wi-Fi (${WIFI_SSID})..."
  mount "${LOOP_DEV}p2" "$ROOT_MNT"
  cat << EOF > "${ROOT_MNT}/etc/NetworkManager/system-connections/preconfigured.nmconnection"
[connection]
id=preconfigured
uuid=$(uuidgen)
type=wifi
autoconnect=true

[wifi]
mode=infrastructure
ssid=${WIFI_SSID}

[wifi-security]
key-mgmt=wpa-psk
psk=${WIFI_PASS}

[ipv4]
method=auto

[ipv6]
method=auto
EOF
  chmod 600 "${ROOT_MNT}/etc/NetworkManager/system-connections/preconfigured.nmconnection"
  sed -i "s|$| cfg80211.ieee80211_regdom=${WIFI_COUNTRY}|" "${BOOT_MNT}/cmdline.txt"
  umount "$ROOT_MNT"
fi

# ==============================================================================
# 5. Patch cmdline.txt
# ==============================================================================
echo ">>> Patching cmdline.txt..."
sed -i 's| init=/usr/lib/raspberrypi-sys-mods/firstboot||g; s| init=/usr/lib/raspi-config/init_resize.sh||g' "${BOOT_MNT}/cmdline.txt"
sed -i 's|$| systemd.run=/boot/firmware/firstrun.sh systemd.run_success_action=reboot systemd.unit=kernel-command-line.target|' "${BOOT_MNT}/cmdline.txt"

# ==============================================================================
# 6. Detach Loop Device & Re-Compress for Raspberry Pi Imager
# ==============================================================================
echo ">>> Unmounting and detaching loop device..."
sync
umount "$BOOT_MNT"
losetup -d "$LOOP_DEV"
LOOP_DEV=""

echo ">>> Re-compressing ${IMG_NAME}.img into ${IMG_NAME}.img.xz..."
xz -v -T0 "${IMG_NAME}.img"

echo "=============================================================================="
echo "Build complete: ${WORK_DIR}/${IMG_NAME}.img.xz"
echo "Flash with Raspberry Pi Imager (Choose OS -> Use custom) and select 'No'"
echo "when asked to apply OS customization settings."
echo "=============================================================================="

