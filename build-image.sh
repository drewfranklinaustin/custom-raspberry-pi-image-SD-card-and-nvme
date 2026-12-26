#!/bin/bash
set -euo pipefail

# ==============================================================================
# Configuration (override via environment variables or edit defaults below)
# ==============================================================================
WORK_DIR="${WORK_DIR:-$HOME/Downloads}"
IMG_URL="${IMG_URL:-https://raspberrypi.com}"
IMG_NAME="${IMG_NAME:-raspios-trixie-arm64}"

TARGET_USER="${TARGET_USER:-pi}"
TARGET_PASS="${TARGET_PASS:-raspberry}"

# Optional Wi-Fi (leave WIFI_SSID empty to skip Wi-Fi setup)
WIFI_SSID="${WIFI_SSID:-}"
WIFI_PASS="${WIFI_PASS:-}"
WIFI_COUNTRY="${WIFI_COUNTRY:-US}"

# Set to 1 if you explicitly want to re-compress to .img.xz (uses low-RAM settings)
COMPRESS_IMG="${COMPRESS_IMG:-0}"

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

for cmd in wget unxz losetup sed openssl uuidgen sfdisk; do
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
set -euo pipefail
exec > >(tee -a /var/log/firstrun-nvme.log) 2>&1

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
echo ">>> Partitioning and formatting \$TARGET_DEV..."

# 1. Wipe and partition the selected disk as a single GPT ext4 root partition using sfdisk
wipefs -a "\$TARGET_DEV"
printf 'label: gpt\ntype=linux\n' | sfdisk "\$TARGET_DEV"
partprobe "\$TARGET_DEV" || true
sleep 2
mkfs.ext4 -F -L rootfs "\$TARGET_PART"

# 2. Mount the target disk and clone the current SD root filesystem
echo ">>> Cloning root filesystem to \$TARGET_PART..."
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
set -euo pipefail
exec > >(tee -a /var/log/setup-stage2.log) 2>&1
export DEBIAN_FRONTEND=noninteractive

TARGET_USER="${TARGET_USER}"
USER_UID=\$(id -u "\$TARGET_USER")

echo ">>> Starting Stage 2 setup on NVMe root..."

# Wait up to 60s for the desktop session so the graphical progress bar can display
for i in \$(seq 1 60); do
  if [ -S /tmp/.X11-unix/X0 ] || [ -S "/run/user/\${USER_UID}/wayland-0" ]; then
    break
  fi
  sleep 1
done

# Create a named pipe for driving the Zenity progress bar safely
PROGRESS_FIFO="/tmp/stage2-progress.fifo"
rm -f "\$PROGRESS_FIFO"
mkfifo "\$PROGRESS_FIFO"
chmod 666 "\$PROGRESS_FIFO"

# Launch Zenity in the background if a display is available (non-fatal if headless)
if [ -S /tmp/.X11-unix/X0 ] || [ -S "/run/user/\${USER_UID}/wayland-0" ]; then
  sudo -u "\$TARGET_USER" DISPLAY=:0 XDG_RUNTIME_DIR="/run/user/\${USER_UID}" \
    zenity --progress --title="Raspberry Pi NVMe Setup (Stage 2)" \
    --text="Initializing setup..." --percentage=0 --auto-close --no-cancel --width=420 < "\$PROGRESS_FIFO" &
  ZENITY_PID=\$!
else
  cat "\$PROGRESS_FIFO" >/dev/null &
  ZENITY_PID=\$!
fi

# Open FIFO on file descriptor 3 so it stays open across all steps
exec 3>"\$PROGRESS_FIFO"
update_progress() {
  echo "\$1" >&3
  echo "# \$2" >&3
}

# --- Step 1: Convert SD Partition 2 to Swap ---
update_progress 10 "Converting SD card partition 2 to swap..."
BOOT_MNT="/boot/firmware"
[ ! -d "\$BOOT_MNT" ] && BOOT_MNT="/boot"
BOOT_PART=\$(findmnt -n -o SOURCE "\$BOOT_MNT")
SD_DEV="/dev/\$(lsblk -no PKNAME "\$BOOT_PART")"

case "\$SD_DEV" in
  /dev/nvme*|/dev/mmcblk*) SD_SWAP_PART="\${SD_DEV}p2" ;;
  *) SD_SWAP_PART="\${SD_DEV}2" ;;
esac

systemctl stop dphys-swapfile.service 2>/dev/null || true
systemctl disable dphys-swapfile.service 2>/dev/null || true
systemctl stop rpi-zram-swap.service 2>/dev/null || true
systemctl disable rpi-zram-swap.service 2>/dev/null || true

if [ -b "\$SD_SWAP_PART" ] && ! findmnt -rn -S "\$SD_SWAP_PART" >/dev/null; then
  echo ', +' | sfdisk --no-reread -N 2 "\$SD_DEV" || true
  partx -u "\$SD_DEV" || true
  sleep 2
  wipefs -a "\$SD_SWAP_PART"
  mkswap -L sd-swap "\$SD_SWAP_PART"
  SWAP_UUID=\$(blkid -s UUID -o value "\$SD_SWAP_PART")
  sed -i '/ swap /d' /etc/fstab
  echo "UUID=\${SWAP_UUID} none swap sw,pri=10 0 0" >> /etc/fstab
  swapon -a
else
  echo "WARNING: \$SD_SWAP_PART not found or still mounted; skipping SD swap setup." >&2
fi

# --- Step 2: Install Base Packages ---
update_progress 25 "Installing system utilities and Vulkan drivers..."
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
  mesa-vulkan-drivers

# --- Step 3: Add Docker & Waydroid Repositories ---
update_progress 45 "Adding Docker and Waydroid repositories..."
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://docker.com -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc

cat << 'DOCKERREPO' > /etc/apt/sources.list.d/docker.sources
Types: deb
URIs: https://docker.com
Suites: trixie
Components: stable
Architectures: arm64
Signed-By: /etc/apt/keyrings/docker.asc
DOCKERREPO

curl -fsSL https://waydro.id -o /tmp/waydroid-repo.sh
bash /tmp/waydroid-repo.sh trixie
rm -f /tmp/waydroid-repo.sh

# --- Step 4: Install Docker & Waydroid ---
update_progress 60 "Installing Docker Engine and Waydroid..."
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

# --- Step 5: Install Pi-Apps & Steam ---
update_progress 75 "Installing Pi-Apps and Steam (this may take several minutes)..."
su - "\$TARGET_USER" -c 'wget -qO- https://githubusercontent.com | bash'
su - "\$TARGET_USER" -c 'DISPLAY=:0 ~/pi-apps/manage install "Steam"'

# --- Step 6: Install Wine (x64) ---
update_progress 90 "Installing Wine (x64)..."
if [ "\$(getconf PAGE_SIZE)" = "4096" ]; then
  su - "\$TARGET_USER" -c 'DISPLAY=:0 ~/pi-apps/manage install "Wine (x64)"'
else
  echo "WARNING: Kernel page size is not 4 KB; skipping Wine (x64)." >&2
fi

apt-get clean

# --- Step 7: Finish & Reboot ---
update_progress 100 "Setup complete! Rebooting into your new system..."
sleep 2
exec 3>&-
rm -f "\$PROGRESS_FIFO"

systemctl disable setup-stage2.service
rm -f /etc/systemd/system/setup-stage2.service /usr/local/sbin/setup-stage2.sh
reboot
STAGE2

chmod +x /mnt/nvme/usr/local/sbin/setup-stage2.sh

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

sync
umount /mnt/nvme

# 6. Point cmdline.txt to NVMe root and remove firstrun trigger
sed -i "s|root=PARTUUID=[^ ]*|root=PARTUUID=\${TARGET_PARTUUID}|" "\${BOOT_DIR}/cmdline.txt"
sed -i 's| systemd.run=[^ ]*||g; s| systemd.run_success_action=[^ ]*||g; s| systemd.unit=[^ ]*||g' "\${BOOT_DIR}/cmdline.txt"

rm -f "\${BOOT_DIR}/firstrun.sh"
echo ">>> Stage 1 complete! Rebooting to NVMe root..."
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
# 5. Patch config.txt (4 KB Kernel for Pi 5) and cmdline.txt
# ==============================================================================
echo ">>> Configuring 4 KB kernel for Pi 5 compatibility (Steam & Wine)..."
if [ -f "${BOOT_MNT}/config.txt" ] && ! grep -q "kernel=kernel8.img" "${BOOT_MNT}/config.txt"; then
  printf '\n[pi5]\nkernel=kernel8.img\n' >> "${BOOT_MNT}/config.txt"
fi

echo ">>> Patching cmdline.txt..."
sed -i 's| init=/usr/lib/raspberrypi-sys-mods/firstboot||g; s| init=/usr/lib/raspi-config/init_resize.sh||g' "${BOOT_MNT}/cmdline.txt"
sed -i 's|$| systemd.run=/boot/firmware/firstrun.sh systemd.run_success_action=reboot systemd.unit=kernel-command-line.target|' "${BOOT_MNT}/cmdline.txt"

# ==============================================================================
# 6. Detach Loop Device & Optional Compression
# ==============================================================================
echo ">>> Unmounting and detaching loop device..."
sync
umount "$BOOT_MNT"
losetup -d "$LOOP_DEV"
LOOP_DEV=""

OUTPUT_FILE="${WORK_DIR}/${IMG_NAME}.img"
if [ "$COMPRESS_IMG" = "1" ]; then
  echo ">>> Re-compressing ${IMG_NAME}.img with low-RAM settings..."
  xz -v -1 -T2 "${IMG_NAME}.img"
  OUTPUT_FILE="${WORK_DIR}/${IMG_NAME}.img.xz"
fi

echo "=============================================================================="
echo "Build complete: ${OUTPUT_FILE}"
echo "Flash with Raspberry Pi Imager (Choose OS -> Use custom) and select 'No'"
echo "when asked to apply OS customization settings."
echo "=============================================================================="
