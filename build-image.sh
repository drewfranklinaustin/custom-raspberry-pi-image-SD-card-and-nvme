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
set -o pipefail

BOOT_DIR="/boot/firmware"
[ ! -d "\$BOOT_DIR" ] && BOOT_DIR="/boot"
PLYMOUTH_ACTIVE=0

if command -v plymouth >/dev/null 2>&1 && plymouth --ping >/dev/null 2>&1; then
  PLYMOUTH_ACTIVE=1
fi

migration_progress() {
  local percent="\$1" message="\$2"
  if [ "\$PLYMOUTH_ACTIVE" -eq 1 ]; then
    if ! plymouth system-update --progress="\$percent"; then
      echo "Plymouth progress update failed; continuing NVMe migration." >&2
      PLYMOUTH_ACTIVE=0
      return 0
    fi
    if ! plymouth display-message --text="\$message"; then
      echo "Could not update the Plymouth migration message." >&2
    fi
  fi
}

report_migration_failure() {
  local status=\$?
  if [ "\$status" -ne 0 ] && [ "\$PLYMOUTH_ACTIVE" -eq 1 ]; then
    plymouth display-message --text="NVMe migration failed (exit \${status}); check system logs." || true
  fi
}
trap report_migration_failure EXIT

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
migration_progress 0 "Preparing NVMe migration."

# 1. Wipe and partition the selected disk as a single ext4 root partition
wipefs -a "\$TARGET_DEV"
parted -s "\$TARGET_DEV" mklabel gpt
parted -s "\$TARGET_DEV" mkpart primary ext4 0% 100%
partprobe "\$TARGET_DEV"
sleep 2
migration_progress 5 "Formatting NVMe root filesystem."
mkfs.ext4 -F -L rootfs "\$TARGET_PART"

# 2. Mount the target disk and clone the current root filesystem
mkdir -p /mnt/nvme
migration_progress 10 "Mounting NVMe root filesystem."
mount "\$TARGET_PART" /mnt/nvme
migration_progress 15 "Copying root filesystem to NVMe."
rsync -axHAWXS --numeric-ids --info=progress2 \\
  --exclude='/dev/*' --exclude='/proc/*' --exclude='/sys/*' \\
  --exclude='/tmp/*' --exclude='/run/*' --exclude='/mnt/*' \\
  --exclude='/media/*' --exclude='/lost+found' / /mnt/nvme/ 2>&1 |
tr '\\r' '\\n' |
while IFS= read -r line || [ -n "\$line" ]; do
  printf '%s\\n' "\$line"
  if [[ "\$line" =~ ([0-9]{1,3})% ]]; then
    copy_percent="\${BASH_REMATCH[1]}"
    migration_percent=\$((15 + copy_percent * 65 / 100))
    migration_progress "\$migration_percent" "Copying root filesystem to NVMe (\${copy_percent}%)."
  fi
done
migration_progress 80 "NVMe filesystem copy complete."

# 3. Get the new NVMe PARTUUID and update fstab on the NVMe drive
TARGET_PARTUUID=\$(blkid -s PARTUUID -o value "\$TARGET_PART")
sed -i "s|PARTUUID=[^ ]*  */  *|PARTUUID=\${TARGET_PARTUUID}  /  |" /mnt/nvme/etc/fstab
migration_progress 85 "Configuring NVMe boot."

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
FAILED_INSTALLS=()
FAILURE_MESSAGE=""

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
    if [ -n "\$FAILURE_MESSAGE" ]; then
      write_progress failed 100 "\$FAILURE_MESSAGE"
    else
      write_progress failed 100 "Setup failed (exit \${status}); inspect journalctl -u setup-stage2.service."
    fi
  fi
}
trap report_failure EXIT

install_apt_group() {
  local group="\$1"
  shift
  if apt-get install -y --no-install-recommends "\$@"; then
    return 0
  fi

  echo "Batch install failed for \${group}; retrying packages individually." >&2
  local package
  for package in "\$@"; do
    if dpkg-query -W -f='\${Status}' "\$package" 2>/dev/null | grep -q 'install ok installed'; then
      continue
    fi
    if ! apt-get install -y --no-install-recommends "\$package"; then
      FAILED_INSTALLS+=("\$package")
    fi
  done
}

if [ "\$(getconf PAGE_SIZE)" = "16384" ]; then
  PI_MODEL=\$(tr -d '\\0' < /proc/device-tree/model 2>/dev/null || true)
  case "\$PI_MODEL" in
    *"Raspberry Pi 5"*)
      BOOT_CONFIG="/boot/firmware/config.txt"
      [ -f "\$BOOT_CONFIG" ] || BOOT_CONFIG="/boot/config.txt"
      if [ ! -f "\$BOOT_CONFIG" ]; then
        echo "Cannot find Raspberry Pi boot config; skipping Wine (x64)." >&2
        SKIP_WINE=1
      elif [ -e "\$WINE_KERNEL_SWITCH_MARKER" ]; then
        echo "The Pi 5 remains on a 16 KB kernel after switching; skipping Wine (x64)." >&2
        SKIP_WINE=1
      else
        printf '\\n[pi5]\\nkernel=kernel8.img\\n' >> "\$BOOT_CONFIG"
        touch "\$WINE_KERNEL_SWITCH_MARKER"
        sync
        echo "Switching the Pi 5 to its 4 KB kernel before installing Wine (x64); rebooting."
        reboot
        exit 0
      fi
      ;;
    *)
      echo "The 16 KB kernel is incompatible with Wine (x64); skipping Wine installation." >&2
      SKIP_WINE=1
      ;;
  esac
fi

write_progress running 0 "Preparing first-boot setup."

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
write_progress running 20 "Installing system tools and the progress display."
if ! apt-get update; then
  FAILED_INSTALLS+=("APT update (base repositories)")
fi
install_apt_group "base utilities" \\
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
  zenity

# Add Docker's official GPG key and Debian Trixie ARM64 repository
write_progress running 35 "Configuring Docker and Waydroid repositories."
install -m 0755 -d /etc/apt/keyrings
DOCKER_REPO_READY=0
if curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc; then
  chmod a+r /etc/apt/keyrings/docker.asc
  cat << 'DOCKERREPO' > /etc/apt/sources.list.d/docker.sources
Types: deb
URIs: https://download.docker.com/linux/debian
Suites: trixie
Components: stable
Architectures: arm64
Signed-By: /etc/apt/keyrings/docker.asc
DOCKERREPO
  DOCKER_REPO_READY=1
else
  FAILED_INSTALLS+=("Docker repository configuration")
fi

# Add the official Waydroid repository for Debian Trixie
WAYDROID_REPO_READY=0
if curl -fsSL https://repo.waydro.id -o /tmp/waydroid-repo.sh &&
  bash /tmp/waydroid-repo.sh trixie; then
  WAYDROID_REPO_READY=1
else
  FAILED_INSTALLS+=("Waydroid repository configuration")
fi
rm -f /tmp/waydroid-repo.sh

# Install Docker Engine, CLI, Buildx, and Compose plugins
write_progress running 45 "Installing Docker and Waydroid."
if ! apt-get update; then
  FAILED_INSTALLS+=("APT update (external repositories)")
fi
if [ "\$DOCKER_REPO_READY" -eq 1 ]; then
  install_apt_group "Docker" \\
    docker-ce \\
    docker-ce-cli \\
    containerd.io \\
    docker-buildx-plugin \\
    docker-compose-plugin
else
  FAILED_INSTALLS+=("Docker packages (repository unavailable)")
fi
if [ "\$WAYDROID_REPO_READY" -eq 1 ]; then
  install_apt_group "Waydroid" waydroid
else
  FAILED_INSTALLS+=("Waydroid package (repository unavailable)")
fi

if command -v docker >/dev/null 2>&1; then
  if ! systemctl enable docker || ! systemctl start docker; then
    FAILED_INSTALLS+=("Docker service activation")
  fi
  if ! usermod -aG docker "\$TARGET_USER"; then
    FAILED_INSTALLS+=("Docker group configuration")
  fi
else
  FAILED_INSTALLS+=("Docker service setup")
fi

# Install Pi-Apps and full x86_64 Steam (with Box86/Box64) as the target user
write_progress running 60 "Installing Pi-Apps."
if su - "\$TARGET_USER" -c 'wget -qO "$HOME/pi-apps-install" https://raw.githubusercontent.com/Botspot/pi-apps/master/install && bash "$HOME/pi-apps-install" && rm -f "$HOME/pi-apps-install"'; then
  write_progress running 75 "Installing Steam."
  if ! su - "\$TARGET_USER" -c '~/pi-apps/manage install "Steam"'; then
    FAILED_INSTALLS+=("Steam (Pi-Apps)")
  fi
  if [ "\$SKIP_WINE" -eq 0 ]; then
    write_progress running 88 "Installing Wine (x64)."
    if ! su - "\$TARGET_USER" -c '~/pi-apps/manage install "Wine (x64)"'; then
      FAILED_INSTALLS+=("Wine (x64) (Pi-Apps)")
    fi
  fi
else
  FAILED_INSTALLS+=("Pi-Apps setup")
  FAILED_INSTALLS+=("Steam (Pi-Apps unavailable)")
  if [ "\$SKIP_WINE" -eq 0 ]; then
    FAILED_INSTALLS+=("Wine (x64) (Pi-Apps unavailable)")
  fi
fi

if [ "\${#FAILED_INSTALLS[@]}" -gt 0 ]; then
  FAILED_SUMMARY=\$(printf '%s, ' "\${FAILED_INSTALLS[@]}")
  FAILED_SUMMARY="\${FAILED_SUMMARY%, }"
  FAILURE_MESSAGE="Some installations failed: \${FAILED_SUMMARY}"
  echo "\${FAILURE_MESSAGE}" >&2
  exit 1
fi

write_progress running 97 "Finishing setup."
apt-get clean

# Self-destruct service and script, then reboot
write_progress complete 100 "Setup complete; rebooting."
systemctl disable setup-stage2.service
rm -f /etc/systemd/system/setup-stage2.service /usr/local/sbin/setup-stage2.sh \\
  /etc/xdg/autostart/setup-stage2-progress.desktop /usr/local/bin/setup-stage2-progress
reboot
STAGE2

chmod +x /mnt/nvme/usr/local/sbin/setup-stage2.sh

# Install the desktop monitor before the first NVMe boot so the desktop
# autostart entry is present even if Stage 2 begins after the session starts.
mkdir -p /mnt/nvme/usr/local/bin /mnt/nvme/etc/xdg/autostart
cat << 'PROGRESS_UI' > /mnt/nvme/usr/local/bin/setup-stage2-progress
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
chmod 0755 /mnt/nvme/usr/local/bin/setup-stage2-progress
cat << 'AUTOSTART' > /mnt/nvme/etc/xdg/autostart/setup-stage2-progress.desktop
[Desktop Entry]
Type=Application
Name=First-boot setup progress
Exec=/usr/local/bin/setup-stage2-progress
NoDisplay=true
AUTOSTART

# 5. Register one-shot systemd service on NVMe OS
cat << 'SERVICE' > /mnt/nvme/etc/systemd/system/setup-stage2.service
[Unit]
Description=Convert SD card to swap and install configured applications
After=local-fs.target network-online.target
Wants=network-online.target

[Service]
Type=oneshot
TimeoutStartSec=infinity
ExecStart=/usr/local/sbin/setup-stage2.sh

[Install]
WantedBy=multi-user.target
SERVICE

ln -sf /etc/systemd/system/setup-stage2.service /mnt/nvme/etc/systemd/system/multi-user.target.wants/setup-stage2.service

umount /mnt/nvme
migration_progress 95 "Finalizing NVMe migration."

# 6. Point cmdline.txt to NVMe root and remove firstrun trigger
sed -i "s|root=PARTUUID=[^ ]*|root=PARTUUID=\${TARGET_PARTUUID}|" "\${BOOT_DIR}/cmdline.txt"
sed -i 's| systemd.run=[^ ]*||g; s| systemd.run_success_action=[^ ]*||g; s| systemd.unit=[^ ]*||g' "\${BOOT_DIR}/cmdline.txt"

rm -f "\${BOOT_DIR}/firstrun.sh"
migration_progress 100 "NVMe migration complete; rebooting."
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

