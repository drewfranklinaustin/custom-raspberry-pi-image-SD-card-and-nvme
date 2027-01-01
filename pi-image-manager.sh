#!/bin/bash
set -euo pipefail

# ==============================================================================
# All-in-One Raspberry Pi Image Manager, Local Flasher & QEMU Test Runner
# ==============================================================================

# Automatically use Chromebook external USB drive if available to save internal disk space
if [ -d "/mnt/chromeos/removable/UNTILED" ]; then
  BASE_DIR="/mnt/chromeos/removable/UNTILED"
else
  BASE_DIR="$HOME"
fi

WORK_DIR="${WORK_DIR:-$BASE_DIR/qemu-pi-test}"
DOWNLOADS_DIR="${DOWNLOADS_DIR:-$BASE_DIR/Downloads}"
SD_IMG="${WORK_DIR}/sdcard.img"
NVME_IMG="${WORK_DIR}/nvme.qcow2"
KERNEL_IMG="${WORK_DIR}/kernel8.img"
CMDLINE_EXTRA="${WORK_DIR}/cmdline-extra.txt"
MNT_DIR="/tmp/qemu-pi-boot"
LOOP_DEV=""
NBD_DEV=""
PREFERRED_IMG=""
# Kernel built by menu option 11 (the stock Pi kernel cannot boot on "virt")
QEMU_KERNEL="${QEMU_KERNEL:-$HOME/qemu-kernel8.img}"

RAM_SIZE="${RAM_SIZE:-2G}"
CPU_CORES="${CPU_CORES:-4}"
NVME_SIZE="${NVME_SIZE:-16G}"

# Keep curl and xz-utils out of purge list so basic tools stay intact
QEMU_FULL_PKGS=(
  ipxe-qemu
  qemu-efi-aarch64
  qemu-efi-arm
  qemu-system-arm
  qemu-utils
  qemu-block-extra
  qemu-system-gui
  virt-manager
  libvirt-daemon-system
  libvirt-clients
  seabios
  xauth
)

cleanup() {
  if mountpoint -q "$MNT_DIR" 2>/dev/null; then
    sudo umount "$MNT_DIR" || true
  fi
  if [ -n "$LOOP_DEV" ] && sudo losetup "$LOOP_DEV" &>/dev/null; then
    sudo losetup -d "$LOOP_DEV" || true
  fi
  if [ -n "$NBD_DEV" ]; then
    sudo qemu-nbd --disconnect "$NBD_DEV" &>/dev/null || true
  fi
}
trap cleanup EXIT

# ------------------------------------------------------------------------------
# Helper: Auto-Configure Display Environment Variables (Chromebook / Linux)
# ------------------------------------------------------------------------------
setup_display_env() {
  export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"

  # Auto-detect X11 socket if DISPLAY is unset
  if [ -z "${DISPLAY:-}" ]; then
    for sock in /tmp/.X11-unix/X*; do
      if [ -S "$sock" ]; then
        export DISPLAY=":${sock##*X}"
        break
      fi
    done
  fi

  # Auto-detect Wayland socket if WAYLAND_DISPLAY is unset
  if [ -z "${WAYLAND_DISPLAY:-}" ] && [ -d "$XDG_RUNTIME_DIR" ]; then
    for wsock in "$XDG_RUNTIME_DIR"/wayland-*; do
      if [ -S "$wsock" ]; then
        export WAYLAND_DISPLAY="$(basename "$wsock")"
        break
      fi
    done
  fi
}

# ------------------------------------------------------------------------------
# Helper: Install or Purge QEMU Packages
# ------------------------------------------------------------------------------
install_qemu_stack() {
  echo ">>> Installing full QEMU & virt-manager stack..."
  sudo apt-get update
  sudo apt-get install -y "${QEMU_FULL_PKGS[@]}" xz-utils curl
  echo ">>> QEMU installation complete!"
}

purge_qemu_stack() {
  echo ""
  read -rp "WARNING: This will purge QEMU, virt-manager, libvirt config and logs. Type YES to confirm: " CONFIRM </dev/tty
  if [ "$CONFIRM" != "YES" ]; then
    echo "Aborted."
    return
  fi

  echo ">>> Purging QEMU & libvirt packages..."
  sudo apt-get purge -y --ignore-missing "${QEMU_FULL_PKGS[@]}"
  sudo rm -rf /var/log/libvirt/qemu /etc/libvirt
  sudo apt-get autoremove --purge -y
  sudo apt-get clean
  echo ">>> Purge and disk cleanup complete!"
}

ensure_qemu_installed() {
  MISSING_PKGS=()
  command -v qemu-system-aarch64 &>/dev/null || MISSING_PKGS+=(qemu-system-arm qemu-system-gui)
  command -v qemu-img &>/dev/null || MISSING_PKGS+=(qemu-utils)
  command -v xz &>/dev/null || MISSING_PKGS+=(xz-utils)
  command -v xauth &>/dev/null || MISSING_PKGS+=(xauth)

  if [ ${#MISSING_PKGS[@]} -gt 0 ]; then
    echo ">>> Missing required QEMU packages: ${MISSING_PKGS[*]}"
    read -rp "Install full QEMU stack (1) or minimal CLI-only packages (2)? [1/2/n] (default: 2): " INSTALL_ANS </dev/tty
    case "${INSTALL_ANS:-2}" in
      1) install_qemu_stack ;;
      2) sudo apt-get update; sudo apt-get install -y "${MISSING_PKGS[@]}" ;;
      *) echo "Cannot continue without QEMU packages."; exit 1 ;;
    esac
  fi
}

# ------------------------------------------------------------------------------
# Helper: Fetch New Image from Builder Pi (HTTP Server)
# ------------------------------------------------------------------------------
fetch_from_pi() {
  echo ""
  read -rp "Builder Pi IP, server URL, or image URL (e.g. 192.168.1.50): " PI_INPUT </dev/tty
  PI_INPUT="$(echo "$PI_INPUT" | xargs)"
  PI_INPUT="${PI_INPUT%/}"

  if [ -z "$PI_INPUT" ]; then
    echo "ERROR: No address entered."
    exit 1
  fi

  if [[ "$PI_INPUT" =~ \.img(\.xz)?$ ]]; then
    FULL_URL="$PI_INPUT"
    [[ "$FULL_URL" =~ ^https?:// ]] || FULL_URL="http://${FULL_URL}"
  else
    if [[ "$PI_INPUT" =~ ^https?:// ]]; then
      BASE_URL="$PI_INPUT"
    elif [[ "$PI_INPUT" == *:* ]]; then
      BASE_URL="http://${PI_INPUT}"
    else
      BASE_URL="http://${PI_INPUT}:8000"
    fi
    echo ">>> Checking $BASE_URL for available images..."
    if command -v curl &>/dev/null; then
      PAGE_HTML=$(curl -fsSL "$BASE_URL/")
    else
      PAGE_HTML=$(wget -qO- "$BASE_URL/")
    fi
    REMOTE_FILE=$(echo "$PAGE_HTML" | grep -oE 'href="[^"]+\.img(\.xz)?"' | sed -E 's/href="|"$//g' | head -n 1 || true)
    if [ -z "$REMOTE_FILE" ]; then
      echo "ERROR: Could not find any .img or .img.xz file at $BASE_URL"
      exit 1
    fi
    FULL_URL="${BASE_URL}/${REMOTE_FILE#/}"
  fi

  FILENAME=$(basename "$FULL_URL")
  DEST_PATH="${DOWNLOADS_DIR}/${FILENAME}"
  echo ">>> Downloading $FULL_URL -> $DEST_PATH..."
  if command -v curl &>/dev/null; then
    curl -fL --progress-bar "$FULL_URL" -o "${DEST_PATH}.part"
  else
    wget --show-progress -O "${DEST_PATH}.part" "$FULL_URL"
  fi
  mv -f "${DEST_PATH}.part" "$DEST_PATH"
  PREFERRED_IMG="$DEST_PATH"
  echo ">>> Download complete: $DEST_PATH"
}

# ------------------------------------------------------------------------------
# Helper: Select Image from Downloads or Work Dir
# ------------------------------------------------------------------------------
select_source_image() {
  if [ -n "$PREFERRED_IMG" ]; then
    SOURCE_IMG="$PREFERRED_IMG"
    echo ">>> Using downloaded image: $SOURCE_IMG"
    return
  fi

  mapfile -t IMAGES < <(ls -t "$DOWNLOADS_DIR"/*.img* "$WORK_DIR"/*.img* 2>/dev/null | grep -E '\.img(\.xz)?$' | grep -vE '/(sdcard|local-inspect)\.img$|\.base\.img\.xz$' || true)

  if [ ${#IMAGES[@]} -eq 0 ]; then
    read -rp "No images found in $DOWNLOADS_DIR. Enter full path to .img or .img.xz: " SOURCE_IMG </dev/tty
  elif [ ${#IMAGES[@]} -eq 1 ]; then
    SOURCE_IMG="${IMAGES[0]}"
    echo ">>> Using only image found: $SOURCE_IMG"
  else
    echo ""
    echo "Available Raspberry Pi OS images (newest first):"
    for i in "${!IMAGES[@]}"; do
      echo "  $((i+1))) ${IMAGES[$i]}"
    done
    read -rp "Choose image [1-${#IMAGES[@]}] (default: 1): " IMG_IDX </dev/tty
    IMG_IDX="${IMG_IDX:-1}"
    if ! [[ "$IMG_IDX" =~ ^[1-9][0-9]*$ ]] || [ "$IMG_IDX" -gt "${#IMAGES[@]}" ]; then
      echo "ERROR: Invalid choice."
      exit 1
    fi
    SOURCE_IMG="${IMAGES[$((IMG_IDX-1))]}"
  fi

  if [ ! -f "$SOURCE_IMG" ]; then
    echo "ERROR: File not found: $SOURCE_IMG"
    exit 1
  fi
}

# ------------------------------------------------------------------------------
# Helper: Decompress or copy an image, never leaving a partial destination
# ------------------------------------------------------------------------------
unpack_image() {
  local src="$1" dest="$2"
  case "$src" in
    *.xz)
      echo ">>> Verifying $src..."
      xz -t "$src"
      echo ">>> Decompressing $src -> $dest..."
      xz -dc "$src" > "${dest}.part"
      ;;
    *.img)
      echo ">>> Copying $src -> $dest..."
      cp "$src" "${dest}.part"
      ;;
    *)
      echo "ERROR: Unsupported format (expected .img or .img.xz)"
      exit 1
      ;;
  esac
  mv -f "${dest}.part" "$dest"
}

# ------------------------------------------------------------------------------
# Helper: Refuse to write to anything but a whole, non-root disk
# ------------------------------------------------------------------------------
assert_safe_target() {
  local target="$1" root_src root_parent
  root_src=$(findmnt -n -v -o SOURCE /)
  root_parent=$(lsblk -dno PKNAME "$root_src" 2>/dev/null | head -n 1 || true)

  if [ -z "$root_parent" ]; then
    echo "ERROR: Cannot identify the root disk (root is $root_src). Refusing to continue."
    exit 1
  fi
  if [ ! -b "$target" ]; then
    echo "ERROR: $target is not a valid block device."
    exit 1
  fi
  if [ "$(lsblk -dno TYPE "$target")" != "disk" ]; then
    echo "ERROR: $target is not a whole disk (enter e.g. sda, not sda1)."
    exit 1
  fi
  if [ "$(readlink -f "$target")" == "/dev/${root_parent}" ]; then
    echo "ERROR: Refusing to overwrite the currently booted OS drive (/dev/${root_parent})!"
    exit 1
  fi
}

# ------------------------------------------------------------------------------
# Helper: Flash Image Directly to a Physical SD Card or NVMe Drive (RPi Local)
# ------------------------------------------------------------------------------
flash_physical_drive() {
  select_source_image

  echo ""
  echo "Available physical disks:"
  lsblk -d -o NAME,SIZE,MODEL,TRAN,TYPE | grep -E "NAME|disk"
  echo ""
  read -rp "Enter target device name to flash (e.g. sda, mmcblk0, nvme0n1): " TARGET_NAME </dev/tty
  TARGET_DEV="/dev/${TARGET_NAME#/dev/}"
  assert_safe_target "$TARGET_DEV"

  echo ""
  echo "WARNING: ALL DATA ON $TARGET_DEV ($(lsblk -dn -o SIZE,MODEL "$TARGET_DEV" | xargs)) WILL BE ERASED!"
  read -rp "Type YES to confirm flashing $SOURCE_IMG -> $TARGET_DEV: " CONFIRM </dev/tty
  if [ "$CONFIRM" != "YES" ]; then
    echo "Aborted."
    exit 0
  fi

  if [[ "$SOURCE_IMG" == *.xz ]]; then
    echo ">>> Verifying archive before writing..."
    xz -t "$SOURCE_IMG"
  fi

  echo ">>> Unmounting any mounted partitions on $TARGET_DEV..."
  for part in $(lsblk -nrpo NAME "$TARGET_DEV" | tail -n +2); do
    if findmnt -n -S "$part" &>/dev/null; then
      sudo umount --all-targets "$part"
    fi
  done

  echo ">>> Flashing $SOURCE_IMG to $TARGET_DEV..."
  case "$SOURCE_IMG" in
    *.xz)
      xz -dc "$SOURCE_IMG" | sudo dd of="$TARGET_DEV" bs=4M status=progress conv=fsync
      ;;
    *.img)
      sudo dd if="$SOURCE_IMG" of="$TARGET_DEV" bs=4M status=progress conv=fsync
      ;;
    *)
      echo "ERROR: Unsupported format (expected .img or .img.xz)"
      exit 1
      ;;
  esac

  sync
  sudo partprobe "$TARGET_DEV" 2>/dev/null || true
  echo ""
  echo ">>> Flash complete! $TARGET_DEV is ready to boot."
}

# ------------------------------------------------------------------------------
# Helper: Attach an image to a loop device and mount its boot partition
# ------------------------------------------------------------------------------
mount_boot_partition() {
  LOOP_DEV=$(sudo losetup --show -fP "$1")
  sudo partprobe "$LOOP_DEV" 2>/dev/null || true
  sudo udevadm settle 2>/dev/null || sleep 1
  if [ ! -b "${LOOP_DEV}p1" ]; then
    echo "ERROR: No boot partition found in $1 (file may be incomplete or truncated)."
    exit 1
  fi
  sudo mount "${LOOP_DEV}p1" "$MNT_DIR"
}

unmount_boot_partition() {
  sudo umount "$MNT_DIR"
  sudo losetup -d "$LOOP_DEV"
  LOOP_DEV=""
}

# ------------------------------------------------------------------------------
# Helper: Test Image Locally on This Pi (Inspection or Live Execution)
# ------------------------------------------------------------------------------
test_locally_on_pi() {
  echo ""
  echo "============================================================"
  echo "  RPi Local Test Options (Native Hardware)"
  echo "============================================================"
  echo "  1) Inspect & Syntax-Check firstrun.sh inside Built Image"
  echo "  2) Live SD-to-NVMe Clone Now (extract firstrun.sh & run on this Pi)"
  echo "  3) Run Stage 2 Setup Script Directly (/usr/local/sbin/setup-stage2.sh)"
  echo "  4) Quit"
  echo "============================================================"
  read -rp "Select local test mode [1-4] (default: 1): " LOCAL_MODE </dev/tty
  LOCAL_MODE="${LOCAL_MODE:-1}"

  case "$LOCAL_MODE" in
    4) exit 0 ;;
    1|2)
      select_source_image
      LOCAL_IMG="${WORK_DIR}/local-inspect.img"
      rm -f "$LOCAL_IMG"
      unpack_image "$SOURCE_IMG" "$LOCAL_IMG"
      mount_boot_partition "$LOCAL_IMG"

      if [ "$LOCAL_MODE" == "1" ]; then
        echo ""
        echo ">>> Boot partition files:"
        ls -la "$MNT_DIR"
        echo ""
        echo ">>> cmdline.txt:"
        cat "${MNT_DIR}/cmdline.txt"
        echo ""
        echo ">>> config.txt [pi5] section:"
        grep -A 3 "\[pi5\]" "${MNT_DIR}/config.txt" || echo "(No [pi5] section found)"
        echo ""
        if [ -f "${MNT_DIR}/firstrun.sh" ]; then
          echo ">>> Checking firstrun.sh bash syntax (bash -n)..."
          if sudo bash -n "${MNT_DIR}/firstrun.sh"; then
            echo "PASS: firstrun.sh syntax is valid."
          else
            echo "FAIL: Syntax error detected in firstrun.sh!"
          fi
        else
          echo "WARNING: firstrun.sh not found on boot partition."
        fi
        unmount_boot_partition
        rm -f "$LOCAL_IMG"
      else
        if [ ! -f "${MNT_DIR}/firstrun.sh" ]; then
          echo "ERROR: firstrun.sh not found in $SOURCE_IMG."
          exit 1
        fi
        cp "${MNT_DIR}/firstrun.sh" "${WORK_DIR}/extracted-firstrun.sh"
        unmount_boot_partition
        rm -f "$LOCAL_IMG"

        echo ""
        echo "Available target disks on this Pi:"
        lsblk -d -o NAME,SIZE,MODEL,TRAN,TYPE | grep -E "NAME|disk"
        echo ""
        echo "WARNING: Running firstrun.sh live will WIPE the target disk and clone this Pi's root filesystem onto it!"
        read -rp "Enter target disk (e.g. /dev/nvme0n1): " FORCED_DEV </dev/tty
        if [ -z "$FORCED_DEV" ]; then
          echo "ERROR: A target disk is required for a live run."
          exit 1
        fi
        FORCED_DEV="/dev/${FORCED_DEV#/dev/}"
        assert_safe_target "$FORCED_DEV"
        read -rp "Type YES to run firstrun.sh live against $FORCED_DEV: " CONFIRM </dev/tty
        if [ "$CONFIRM" != "YES" ]; then
          echo "Aborted."
          exit 0
        fi
        sudo FORCED_TARGET_DISK="$FORCED_DEV" bash "${WORK_DIR}/extracted-firstrun.sh"
      fi
      ;;
    3)
      if [ ! -x /usr/local/sbin/setup-stage2.sh ]; then
        echo "ERROR: /usr/local/sbin/setup-stage2.sh not found on this system."
        exit 1
      fi
      echo ">>> Running /usr/local/sbin/setup-stage2.sh locally..."
      sudo /usr/local/sbin/setup-stage2.sh
      ;;
    *)
      echo "Invalid selection."
      exit 1
      ;;
  esac
}

# ------------------------------------------------------------------------------
# Helper: Show firstrun-nvme.log from the cloned NVMe image
# ------------------------------------------------------------------------------
inspect_nvme_log() {
  local part log found=0
  sudo modprobe nbd max_part=8
  if [ "$(cat /sys/block/nbd0/size)" != "0" ]; then
    echo "ERROR: /dev/nbd0 is already in use."
    exit 1
  fi
  sudo qemu-nbd --connect=/dev/nbd0 "$NVME_IMG"
  NBD_DEV="/dev/nbd0"
  sudo partprobe "$NBD_DEV" 2>/dev/null || true
  sudo udevadm settle 2>/dev/null || sleep 1

  # p2 is the root filesystem, p1 the boot partition
  for part in p2 p1; do
    [ -b "${NBD_DEV}${part}" ] || continue
    sudo mount -o ro "${NBD_DEV}${part}" "$MNT_DIR" || continue
    for log in "$MNT_DIR/var/log/firstrun-nvme.log" "$MNT_DIR/firstrun-nvme.log"; do
      if sudo test -f "$log"; then
        echo ">>> ${part}:${log#"$MNT_DIR"}"
        sudo cat "$log"
        found=1
      fi
    done
    sudo umount "$MNT_DIR"
  done

  [ "$found" == "1" ] || echo "Log file not found."
}

# ------------------------------------------------------------------------------
# Helper: Build a kernel that boots on QEMU's "virt" machine
# (runs in a subshell so its directory change stays local)
# ------------------------------------------------------------------------------
build_qemu_kernel() (
SRC="${SRC:-$HOME/linux-rpi}"
OUT="$QEMU_KERNEL"
CROSS=""
[ "$(uname -m)" == "aarch64" ] || CROSS="aarch64-linux-gnu-"

PKGS=(git bc bison flex libssl-dev libncurses-dev make gcc)
[ -z "$CROSS" ] || PKGS+=(gcc-aarch64-linux-gnu)
sudo apt-get update
sudo apt-get install -y "${PKGS[@]}"

[ -d "$SRC" ] || git clone --depth=1 -b rpi-6.12.y https://github.com/raspberrypi/linux "$SRC"
cd "$SRC"

kmake() { make ARCH=arm64 CROSS_COMPILE="$CROSS" "$@"; }

kmake bcm2711_defconfig
# Built in (=y), because QEMU gets no initramfs to load modules from
for opt in PCI PCI_HOST_GENERIC VIRTIO VIRTIO_MENU VIRTIO_PCI VIRTIO_NET \
           VIRTIO_BLK DRM DRM_VIRTIO_GPU SCSI BLK_DEV_SD USB USB_XHCI_HCD \
           USB_XHCI_PCI USB_STORAGE USB_HID BLK_DEV_NVME EXT4_FS VFAT_FS \
           NLS_CODEPAGE_437 NLS_ASCII SERIAL_AMBA_PL011 SERIAL_AMBA_PL011_CONSOLE; do
  scripts/config --enable "$opt"
done
kmake olddefconfig

for opt in PCI_HOST_GENERIC VIRTIO_PCI BLK_DEV_NVME USB_STORAGE USB_XHCI_PCI; do
  grep -q "^CONFIG_${opt}=y" .config || { echo "ERROR: CONFIG_${opt} is not built in."; exit 1; }
done

kmake -j"$(nproc)" Image
cp arch/arm64/boot/Image "$OUT"
echo ">>> Kernel ready: $OUT"
)

# ------------------------------------------------------------------------------
# Embedded image builders (each is written to a temp file and run as root)
# ------------------------------------------------------------------------------
write_dual_builder() {
cat > "$1" << '__DUAL_BUILDER__'
#!/bin/bash
set -euo pipefail

# ==============================================================================
# Configuration (override via environment variables or edit defaults below)
# ==============================================================================
INVOKING_USER="${SUDO_USER:-$(logname 2>/dev/null || true)}"
if [ -n "$INVOKING_USER" ] && [ "$INVOKING_USER" != "root" ]; then
  REAL_HOME="$(getent passwd "$INVOKING_USER" | cut -d: -f6)"
fi
WORK_DIR="${WORK_DIR:-${REAL_HOME:-$HOME}/Downloads}"
IMG_URL="${IMG_URL:-https://downloads.raspberrypi.com/raspios_arm64/images/raspios_arm64-2026-12-24/2026-12-24-raspios-trixie-arm64.img.xz}"
IMG_NAME="${IMG_NAME:-raspios-trixie-arm64}"
BASE_XZ="${IMG_NAME}.base.img.xz"   # untouched download, never modified
OUT_IMG="${IMG_NAME}-custom.img"    # rebuilt from BASE_XZ on every run

TARGET_USER="${TARGET_USER:-pi}"
TARGET_PASS="${TARGET_PASS:-raspberry}"
# 1 = show the first-boot wizard (you pick the user); 0 = pre-create TARGET_USER
PIWIZ="${PIWIZ:-1}"

# Optional Wi-Fi (leave WIFI_SSID empty to skip Wi-Fi setup)
WIFI_SSID="${WIFI_SSID:-}"
WIFI_PASS="${WIFI_PASS:-}"
WIFI_COUNTRY="${WIFI_COUNTRY:-US}"

# Set to 0 to skip re-compressing to .img.xz
COMPRESS_IMG="${COMPRESS_IMG:-1}"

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

for cmd in wget xz losetup sed openssl uuidgen; do
  if ! command -v "$cmd" &>/dev/null; then
    echo "Missing required tool: $cmd"
    exit 1
  fi
done

mkdir -p "$WORK_DIR" "$BOOT_MNT" "$ROOT_MNT"
cd "$WORK_DIR"

# ==============================================================================
# 1. Download once, then always start from a clean copy
# ==============================================================================
if [ ! -f "$BASE_XZ" ] || ! xz -t "$BASE_XZ" 2>/dev/null; then
  echo ">>> Downloading 64-bit Raspberry Pi OS Trixie..."
  wget -O "${BASE_XZ}.part" "$IMG_URL"
  xz -t "${BASE_XZ}.part"
  mv -f "${BASE_XZ}.part" "$BASE_XZ"
fi
echo ">>> Creating a fresh ${OUT_IMG}..."
rm -f "$OUT_IMG" "${OUT_IMG}.xz"
xz -dc "$BASE_XZ" > "$OUT_IMG"

# ==============================================================================
# 2. Attach Loop Device & Mount Boot Partition
# ==============================================================================
echo ">>> Attaching loop device..."
LOOP_DEV=$(losetup --show -fP "$OUT_IMG")
echo "Attached at $LOOP_DEV"
mount "${LOOP_DEV}p1" "$BOOT_MNT"

# ==============================================================================
# 3. Write Two-Stage firstrun.sh
#    The heredoc is quoted, so nothing inside it needs backslash escaping.
# ==============================================================================
echo ">>> Writing firstrun.sh to boot partition..."
cat <<'EOF' > "${BOOT_MNT}/firstrun.sh"
#!/bin/bash
set -euo pipefail
exec > >(tee -a /var/log/firstrun-nvme.log) 2>&1

BOOT_DIR="/boot/firmware"
[ ! -d "$BOOT_DIR" ] && BOOT_DIR="/boot"

find_target_disk() {
  local dev type tran
  local -a candidates=()
  local root_disk
  root_disk=$(lsblk -dno PKNAME "$(findmnt -n -v -o SOURCE /)" | head -n 1)
  if [ -z "$root_disk" ]; then
    echo "Cannot identify the boot disk; refusing to continue." >&2
    return 1
  fi

  while read -r dev type tran; do
    [ "$type" = "disk" ] || continue
    [ "$dev" != "/dev/$root_disk" ] || continue
    [ -z "${FORCED_TARGET_DISK:-}" ] || [ "$dev" = "$FORCED_TARGET_DISK" ] || continue
    case "$tran" in
      nvme|usb) ;;
      *) continue ;;
    esac
    candidates+=("$dev")
  done < <(lsblk -dnpo NAME,TYPE,TRAN)

  if [ "${#candidates[@]}" -ne 1 ]; then
    echo "Expected exactly one NVMe or USB disk; found ${#candidates[@]}." >&2
    printf 'Candidate: %s\n' "${candidates[@]}" >&2
    return 1
  fi

  if lsblk -nrpo MOUNTPOINT "${candidates[0]}" | grep -q '[^[:space:]]'; then
    echo "Target disk ${candidates[0]} has mounted filesystems; refusing to erase it." >&2
    return 1
  fi

  printf '%s\n' "${candidates[0]}"
}

TARGET_DEV=$(find_target_disk)
case "$TARGET_DEV" in
  /dev/nvme*|/dev/mmcblk*) TARGET_PART="${TARGET_DEV}p1" ;;
  *) TARGET_PART="${TARGET_DEV}1" ;;
esac
echo ">>> Partitioning and formatting $TARGET_DEV..."

# 1. Wipe and partition the selected disk as a single GPT ext4 root partition
wipefs -a "$TARGET_DEV"
printf 'label: gpt\ntype=linux\n' | sfdisk "$TARGET_DEV"
partprobe "$TARGET_DEV" || true
sleep 2
mkfs.ext4 -F -L rootfs "$TARGET_PART"

# 2. Mount the target disk and clone the current SD root filesystem
echo ">>> Cloning root filesystem to $TARGET_PART..."
mkdir -p /mnt/nvme
mount "$TARGET_PART" /mnt/nvme
rsync -axHAWXS --numeric-ids --info=progress2 \
  --exclude='/dev/*' --exclude='/proc/*' --exclude='/sys/*' \
  --exclude='/tmp/*' --exclude='/run/*' --exclude='/mnt/*' \
  --exclude='/media/*' --exclude='/lost+found' / /mnt/nvme/

# 3. Get the new PARTUUID and update fstab on the target drive
TARGET_PARTUUID=$(blkid -s PARTUUID -o value "$TARGET_PART")
sed -i "s|PARTUUID=[^[:space:]]*[[:space:]]\+/[[:space:]]\+|PARTUUID=${TARGET_PARTUUID}  /  |" /mnt/nvme/etc/fstab

# 4. Create Stage 2 script (runs after reboot once NVMe is root & online)
cat << 'STAGE2' > /mnt/nvme/usr/local/sbin/setup-stage2.sh
#!/bin/bash
set -euo pipefail
exec > >(tee -a /var/log/setup-stage2.log) 2>&1
export DEBIAN_FRONTEND=noninteractive

TARGET_USER="@TARGET_USER@"
if [ "@PIWIZ@" = "1" ]; then
  # Hold apt until the first-boot wizard has finished
  echo ">>> Waiting for the first-boot wizard to finish..."
  while [ -f /etc/xdg/autostart/piwiz.desktop ] || pgrep -x piwiz >/dev/null \
        || ! id -nu 1000 >/dev/null 2>&1 \
        || [ "$(id -nu 1000)" = "rpi-first-boot-wizard" ]; do
    sleep 3
  done
  echo ">>> Wizard finished."
  TARGET_USER=$(id -nu 1000)
  # Give the network up to 5 minutes to come up
  for i in $(seq 1 60); do
    curl -fsI --max-time 5 http://deb.debian.org >/dev/null 2>&1 && break
    sleep 5
  done
else
  # The user is created during first boot, so wait for it
  for i in $(seq 1 120); do
    id "$TARGET_USER" >/dev/null 2>&1 && break
    sleep 2
  done
fi
USER_UID=$(id -u "$TARGET_USER")

echo ">>> Starting Stage 2 setup on NVMe root..."

# Wait up to 60s for the desktop session so the graphical progress bar can display
USER_RUNTIME_DIR="/run/user/${USER_UID}"
WAYLAND_SOCK=""
if systemctl is-active --quiet display-manager 2>/dev/null || systemctl is-enabled --quiet display-manager 2>/dev/null; then
  for i in $(seq 1 60); do
    for sock in wayland-0 wayland-1; do
      if [ -S "${USER_RUNTIME_DIR}/${sock}" ]; then
        WAYLAND_SOCK="$sock"
        break 2
      fi
    done
    if [ -S /tmp/.X11-unix/X0 ]; then
      break
    fi
    sleep 1
  done
fi

# Ensure zenity is installed before launching the progress window (desktop only)
if { [ -n "$WAYLAND_SOCK" ] || [ -S /tmp/.X11-unix/X0 ]; } && ! command -v zenity >/dev/null 2>&1; then
  apt-get update && apt-get install -y --no-install-recommends zenity || true
fi

# Create a named pipe for driving the Zenity progress bar safely
PROGRESS_FIFO="/tmp/stage2-progress.fifo"
rm -f "$PROGRESS_FIFO"
mkfifo "$PROGRESS_FIFO"
chmod 666 "$PROGRESS_FIFO"

# Launch Zenity in the background if installed and a display is available (non-fatal if headless)
if command -v zenity >/dev/null 2>&1 && { [ -n "$WAYLAND_SOCK" ] || [ -S /tmp/.X11-unix/X0 ]; }; then
  ZENITY_ENV=(
    "DISPLAY=:0"
    "XDG_RUNTIME_DIR=${USER_RUNTIME_DIR}"
  )
  [ -n "$WAYLAND_SOCK" ] && ZENITY_ENV+=("WAYLAND_DISPLAY=${WAYLAND_SOCK}")
  [ -S "${USER_RUNTIME_DIR}/bus" ] && ZENITY_ENV+=("DBUS_SESSION_BUS_ADDRESS=unix:path=${USER_RUNTIME_DIR}/bus")

  sudo -u "$TARGET_USER" env "${ZENITY_ENV[@]}" \
    zenity --progress --title="Raspberry Pi NVMe Setup (Stage 2)" \
    --text="Initializing setup..." --percentage=0 --auto-close --no-cancel --width=420 < "$PROGRESS_FIFO" &
else
  cat "$PROGRESS_FIFO" >/dev/null &
fi

# Open FIFO on file descriptor 3 so it stays open across all steps
exec 3>"$PROGRESS_FIFO"
update_progress() {
  ( echo "$1"; echo "# $2" ) >&3 2>/dev/null || true
}

# Retry a command, refreshing the package list between attempts
retry() {
  local n
  for n in 1 2 3; do
    "$@" && return 0
    echo "Attempt $n failed: $*" >&2
    sleep 15
    apt-get update || true
  done
  return 1
}

# Run a step in its own shell so a failure is logged and the rest still run
FAILED_STEPS=()
run_step() {
  local rc
  set +e
  ( set -e; "$1" )
  rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    echo "WARNING: $1 failed (exit $rc); continuing." >&2
    FAILED_STEPS+=("$1")
  fi
}

step_swap() {
# --- Step 1: Convert SD Partition 2 to Swap ---
update_progress 10 "Converting SD card partition 2 to swap..."
BOOT_MNT="/boot/firmware"
[ ! -d "$BOOT_MNT" ] && BOOT_MNT="/boot"
BOOT_PART=$(findmnt -n -o SOURCE "$BOOT_MNT")
SD_DEV="/dev/$(lsblk -no PKNAME "$BOOT_PART")"

case "$SD_DEV" in
  /dev/nvme*|/dev/mmcblk*) SD_SWAP_PART="${SD_DEV}p2" ;;
  *) SD_SWAP_PART="${SD_DEV}2" ;;
esac

systemctl stop dphys-swapfile.service 2>/dev/null || true
systemctl disable dphys-swapfile.service 2>/dev/null || true
systemctl stop rpi-zram-swap.service 2>/dev/null || true
systemctl disable rpi-zram-swap.service 2>/dev/null || true

if swapon --show=NAME --noheadings | grep -qx "$SD_SWAP_PART"; then
  echo "SD swap already active."
elif [ -b "$SD_SWAP_PART" ] && ! findmnt -rn -S "$SD_SWAP_PART" >/dev/null; then
  echo ', +' | sfdisk --no-reread -N 2 "$SD_DEV" || true
  partx -u "$SD_DEV" || true
  sleep 2
  wipefs -a "$SD_SWAP_PART"
  mkswap -L sd-swap "$SD_SWAP_PART"
  SWAP_UUID=$(blkid -s UUID -o value "$SD_SWAP_PART")
  sed -i '/ swap /d' /etc/fstab
  echo "UUID=${SWAP_UUID} none swap sw,pri=10 0 0" >> /etc/fstab
  swapon -a
else
  echo "WARNING: $SD_SWAP_PART not found or still mounted; skipping SD swap setup." >&2
fi
}

step_packages() {
# --- Step 2: Install Base Packages ---
update_progress 25 "Installing system utilities and Vulkan drivers..."
dpkg --configure -a
retry apt-get update
retry apt-get install -y --no-install-recommends \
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
  openjdk-21-jdk-headless \
  aapt \
  adb \
  unzip \
  openssh-server \
  openssh-client \
  ufw \
  uuid-runtime \
  mesa-vulkan-drivers
}

step_android() {
# --- Step 3: Install Android SDK Command Line Tools ---
update_progress 30 "Installing Android SDK Command Line Tools..."
ANDROID_HOME="/opt/android-sdk"
mkdir -p "${ANDROID_HOME}/cmdline-tools"
ZIP_NAME=$(curl -fsSL --retry 5 https://dl.google.com/android/repository/repository2-3.xml | grep -oE 'commandlinetools-linux-[0-9]+_latest\.zip' | sort -V | tail -n 1 || true)
CMDLINE_ZIP="${ZIP_NAME:+https://dl.google.com/android/repository/${ZIP_NAME}}"
if [ -n "$CMDLINE_ZIP" ] && wget -qO /tmp/cmdline-tools.zip "$CMDLINE_ZIP"; then
  rm -rf "${ANDROID_HOME}/cmdline-tools/latest" "${ANDROID_HOME}/cmdline-tools/cmdline-tools"
  unzip -q /tmp/cmdline-tools.zip -d "${ANDROID_HOME}/cmdline-tools"
  mv "${ANDROID_HOME}/cmdline-tools/cmdline-tools" "${ANDROID_HOME}/cmdline-tools/latest"
  rm -f /tmp/cmdline-tools.zip

  chown -R "${TARGET_USER}:$(id -gn "$TARGET_USER")" "$ANDROID_HOME"

  cat << 'ANDROIDENV' > /etc/profile.d/android-sdk.sh
export ANDROID_HOME=/opt/android-sdk
export ANDROID_SDK_ROOT=/opt/android-sdk
export PATH="$PATH:$ANDROID_HOME/cmdline-tools/latest/bin:$ANDROID_HOME/platform-tools"
ANDROIDENV
  chmod 0644 /etc/profile.d/android-sdk.sh

  # Configure Gradle on ARM64 to use native /usr/bin/aapt2
  mkdir -p "/home/${TARGET_USER}/.gradle"
  if ! grep -q "android.aapt2FromMavenOverride" "/home/${TARGET_USER}/.gradle/gradle.properties" 2>/dev/null; then
    echo "android.aapt2FromMavenOverride=/usr/bin/aapt2" >> "/home/${TARGET_USER}/.gradle/gradle.properties"
  fi
  chown -R "${TARGET_USER}:$(id -gn "$TARGET_USER")" "/home/${TARGET_USER}/.gradle"

  yes | sudo -u "$TARGET_USER" ANDROID_HOME="$ANDROID_HOME" "${ANDROID_HOME}/cmdline-tools/latest/bin/sdkmanager" --licenses >/dev/null || true
  sudo -u "$TARGET_USER" ANDROID_HOME="$ANDROID_HOME" "${ANDROID_HOME}/cmdline-tools/latest/bin/sdkmanager" \
    "platforms;android-35" \
    "build-tools;35.0.0" || echo "WARNING: sdkmanager package install encountered an issue." >&2
else
  echo "Could not download Android command line tools." >&2
  return 1
fi
}

step_docker() {
# --- Step 4: Add Docker & Waydroid Repositories ---
update_progress 45 "Adding Docker and Waydroid repositories..."
install -m 0755 -d /etc/apt/keyrings
curl -fsSL --retry 5 https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc

cat << 'DOCKERREPO' > /etc/apt/sources.list.d/docker.sources
Types: deb
URIs: https://download.docker.com/linux/debian
Suites: trixie
Components: stable
Architectures: arm64
Signed-By: /etc/apt/keyrings/docker.asc
DOCKERREPO

# --- Step 5: Install Docker & Waydroid ---
update_progress 60 "Installing Docker Engine and Waydroid..."
retry apt-get update
retry apt-get install -y \
  docker-ce \
  docker-ce-cli \
  containerd.io \
  docker-buildx-plugin \
  docker-compose-plugin

systemctl enable docker
systemctl start docker
usermod -aG docker "$TARGET_USER"
}

step_waydroid() {
# --- Step 5b: Waydroid ---
curl -fsSL --retry 5 https://repo.waydro.id -o /tmp/waydroid-repo.sh
bash /tmp/waydroid-repo.sh trixie
rm -f /tmp/waydroid-repo.sh
retry apt-get update
retry apt-get install -y waydroid
}

# --- Step 5c: Google Chrome ---
step_chrome() {
  update_progress 68 "Installing Google Chrome..."
  curl -fsSL --retry 5 https://dl.google.com/linux/direct/google-chrome-stable_current_arm64.deb -o /tmp/chrome.deb
  retry apt-get install -y /tmp/chrome.deb
  rm -f /tmp/chrome.deb
}

step_pi_apps() {
# --- Step 6: Ensure User Runtime & Passwordless Sudo ---
update_progress 70 "Preparing user environment for Pi-Apps..."
USER_ENV=(
  "HOME=/home/${TARGET_USER}"
  "USER=${TARGET_USER}"
  "LOGNAME=${TARGET_USER}"
  "DEBIAN_FRONTEND=noninteractive"
)

if [ -n "$WAYLAND_SOCK" ] || [ -S /tmp/.X11-unix/X0 ]; then
  USER_ENV+=(
    "XDG_RUNTIME_DIR=${USER_RUNTIME_DIR}"
    "DISPLAY=:0"
  )
  [ -n "$WAYLAND_SOCK" ] && USER_ENV+=("WAYLAND_DISPLAY=${WAYLAND_SOCK}")
fi

DBUS_PREFIX=()
if [ -S "${USER_RUNTIME_DIR}/bus" ]; then
  USER_ENV+=("DBUS_SESSION_BUS_ADDRESS=unix:path=${USER_RUNTIME_DIR}/bus")
elif command -v dbus-run-session >/dev/null 2>&1; then
  DBUS_PREFIX=("dbus-run-session" "--")
fi

# Guarantee passwordless sudo so Pi-Apps apt calls never block
echo "${TARGET_USER} ALL=(ALL) NOPASSWD: ALL" > "/etc/sudoers.d/010_${TARGET_USER}-nopasswd"
chmod 0440 "/etc/sudoers.d/010_${TARGET_USER}-nopasswd"

# --- Step 7: Install Pi-Apps, Steam, and Wine (x64) ---
update_progress 75 "Installing Pi-Apps..."
sudo -u "$TARGET_USER" env "${USER_ENV[@]}" "${DBUS_PREFIX[@]}" \
  bash -c 'wget -qO- https://raw.githubusercontent.com/Botspot/pi-apps/master/install | bash' || {
  echo "WARNING: Pi-Apps installer returned non-zero; checking if ~/pi-apps/manage exists..." >&2
}

if [ -x "/home/${TARGET_USER}/pi-apps/manage" ]; then
  update_progress 82 "Installing Steam via Pi-Apps (this may take several minutes)..."
  sudo -u "$TARGET_USER" env "${USER_ENV[@]}" "/home/${TARGET_USER}/pi-apps/manage" install "Steam" || {
    echo "WARNING: Steam installation failed; check /home/${TARGET_USER}/pi-apps/logs/" >&2
  }

  update_progress 90 "Installing Wine (x64) via Pi-Apps..."
  if [ "$(getconf PAGE_SIZE)" = "4096" ]; then
    sudo -u "$TARGET_USER" env "${USER_ENV[@]}" "/home/${TARGET_USER}/pi-apps/manage" install "Wine (x64)" || {
      echo "WARNING: Wine (x64) installation failed; check /home/${TARGET_USER}/pi-apps/logs/" >&2
    }
  else
    echo "WARNING: Kernel page size is $(getconf PAGE_SIZE) (not 4096); skipping Wine (x64)." >&2
  fi
else
  echo "ERROR: /home/${TARGET_USER}/pi-apps/manage not found; Pi-Apps failed to download." >&2
fi
}

run_step step_swap
run_step step_packages
run_step step_android
run_step step_docker
run_step step_waydroid
run_step step_chrome
run_step step_pi_apps

apt-get clean

if [ "${#FAILED_STEPS[@]}" -ne 0 ]; then
  update_progress 100 "Finished with errors. See /var/log/setup-stage2.log"
  echo "ERROR: Failed steps: ${FAILED_STEPS[*]}. Setup will retry on the next boot."
  echo "To stop retrying: sudo systemctl disable setup-stage2.service"
  exec 3>&-
  rm -f "$PROGRESS_FIFO"
  exit 1
fi

# --- Step 8: Finish & Reboot ---
update_progress 100 "Setup complete! Rebooting into your new system..."
sleep 2
exec 3>&-
rm -f "$PROGRESS_FIFO"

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
Type=simple
ExecStart=/usr/local/sbin/setup-stage2.sh

[Install]
WantedBy=multi-user.target
SERVICE

mkdir -p /mnt/nvme/etc/systemd/system/multi-user.target.wants
ln -sf /etc/systemd/system/setup-stage2.service /mnt/nvme/etc/systemd/system/multi-user.target.wants/setup-stage2.service

sync
umount /mnt/nvme

# 6. Point cmdline.txt to NVMe root and remove firstrun trigger
sed -i "s|root=PARTUUID=[^ ]*|root=PARTUUID=${TARGET_PARTUUID}|" "${BOOT_DIR}/cmdline.txt"
sed -i 's| systemd.run=[^ ]*||g; s| systemd.run_success_action=[^ ]*||g; s| systemd.unit=[^ ]*||g' "${BOOT_DIR}/cmdline.txt"

rm -f "${BOOT_DIR}/firstrun.sh"
echo ">>> Stage 1 complete! Rebooting to NVMe root..."
exit 0
EOF

sed -i "s|@TARGET_USER@|${TARGET_USER}|g" "${BOOT_MNT}/firstrun.sh"
sed -i "s|@PIWIZ@|${PIWIZ}|g" "${BOOT_MNT}/firstrun.sh"
bash -n "${BOOT_MNT}/firstrun.sh"
# bash -n above skips the embedded Stage 2 script, so check it separately
awk "/^cat << 'STAGE2'/{f=1;next} /^STAGE2\$/{f=0} f" "${BOOT_MNT}/firstrun.sh" | bash -n
chmod +x "${BOOT_MNT}/firstrun.sh"

# ==============================================================================
# 4. Pre-Configure Headless User, SSH, and Optional Wi-Fi
# ==============================================================================
echo ">>> Configuring headless user (${TARGET_USER}) and SSH..."
PASS_HASH=$(openssl passwd -6 "$TARGET_PASS")
if [ "$PIWIZ" = "1" ]; then
  rm -f "${BOOT_MNT}/userconf.txt"   # a userconf.txt would skip the wizard
else
  echo "${TARGET_USER}:${PASS_HASH}" > "${BOOT_MNT}/userconf.txt"
fi
touch "${BOOT_MNT}/ssh"

mount "${LOOP_DEV}p2" "$ROOT_MNT"
mkdir -p "${ROOT_MNT}/etc/systemd/system/multi-user.target.wants"
ln -sf /usr/lib/systemd/system/ssh.service \
  "${ROOT_MNT}/etc/systemd/system/multi-user.target.wants/ssh.service"

mkdir -p "${ROOT_MNT}/etc/ssh/sshd_config.d"
cat <<'EOF' > "${ROOT_MNT}/etc/ssh/sshd_config.d/99-custom-ssh.conf"
PasswordAuthentication yes
KbdInteractiveAuthentication yes
PubkeyAuthentication yes
EOF
chmod 644 "${ROOT_MNT}/etc/ssh/sshd_config.d/99-custom-ssh.conf"

if [ -n "$WIFI_SSID" ]; then
  echo ">>> Configuring Wi-Fi (${WIFI_SSID})..."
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
fi
umount "$ROOT_MNT"

if ! grep -q "cfg80211.ieee80211_regdom=" "${BOOT_MNT}/cmdline.txt"; then
  sed -i "s/$/ cfg80211.ieee80211_regdom=${WIFI_COUNTRY}/" "${BOOT_MNT}/cmdline.txt"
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

OUTPUT_FILE="${WORK_DIR}/${OUT_IMG}"
if [ "$COMPRESS_IMG" = "1" ]; then
  echo ">>> Re-compressing ${OUT_IMG} with low-RAM settings..."
  xz -v -1 -T2 "$OUT_IMG"
  OUTPUT_FILE="${WORK_DIR}/${OUT_IMG}.xz"
fi

if [ -n "$INVOKING_USER" ] && [ "$INVOKING_USER" != "root" ]; then
  chown "${INVOKING_USER}:$(id -gn "$INVOKING_USER")" "$OUTPUT_FILE" "$BASE_XZ"
fi

echo "=============================================================================="
echo "Build complete: ${OUTPUT_FILE}"
echo "Flash with Raspberry Pi Imager (Choose OS -> Use custom) and select 'No'"
echo "when asked to apply OS customization settings."
echo "=============================================================================="

# Serve the built image over HTTP automatically on local runs (set SERVE_HTTP=0 to disable)
if [ "${SERVE_HTTP:-1}" = "1" ] && [ "${GITHUB_ACTIONS:-}" != "true" ]; then
  if command -v python3 >/dev/null 2>&1; then
    PI_IP="$(hostname -I | awk '{print $1}')"
    FILE_NAME="$(basename "$OUTPUT_FILE")"
    # Serve a folder holding only the new image, not all of Downloads
    SERVE_DIR="$(mktemp -d)"
    ln -s "$OUTPUT_FILE" "${SERVE_DIR}/${FILE_NAME}"
    echo ">>> Serving on http://${PI_IP}:8000/${FILE_NAME} (press Ctrl+C to stop)"
    cd "$SERVE_DIR" && python3 -m http.server 8000
  else
    echo "WARNING: python3 not found; skipping HTTP server." >&2
  fi
fi
__DUAL_BUILDER__
}

write_single_builder() {
cat > "$1" << '__SINGLE_BUILDER__'
#!/bin/bash
set -euo pipefail

# ==============================================================================
# Configuration (override via environment variables or edit defaults below)
# ==============================================================================
INVOKING_USER="${SUDO_USER:-$(logname 2>/dev/null || true)}"
if [ -n "$INVOKING_USER" ] && [ "$INVOKING_USER" != "root" ]; then
  REAL_HOME="$(getent passwd "$INVOKING_USER" | cut -d: -f6)"
fi
WORK_DIR="${WORK_DIR:-${REAL_HOME:-$HOME}/Downloads}"
IMG_URL="${IMG_URL:-https://downloads.raspberrypi.com/raspios_arm64/images/raspios_arm64-2026-12-24/2026-12-24-raspios-trixie-arm64.img.xz}"
IMG_NAME="${IMG_NAME:-raspios-trixie-arm64}"
BASE_XZ="${IMG_NAME}.base.img.xz"   # untouched download, never modified
OUT_IMG="${IMG_NAME}-single.img"    # rebuilt from BASE_XZ on every run

TARGET_USER="${TARGET_USER:-pi}"
TARGET_PASS="${TARGET_PASS:-raspberry}"
# 1 = show the first-boot wizard (you pick the user); 0 = pre-create TARGET_USER
PIWIZ="${PIWIZ:-1}"

# Optional Wi-Fi (leave WIFI_SSID empty to skip Wi-Fi setup)
WIFI_SSID="${WIFI_SSID:-}"
WIFI_PASS="${WIFI_PASS:-}"
WIFI_COUNTRY="${WIFI_COUNTRY:-US}"

# Set to 0 to skip re-compressing to .img.xz
COMPRESS_IMG="${COMPRESS_IMG:-1}"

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
  echo "Please run as root (e.g., sudo ./build-image-single.sh)"
  exit 1
fi

for cmd in wget xz losetup sed openssl uuidgen; do
  if ! command -v "$cmd" &>/dev/null; then
    echo "Missing required tool: $cmd"
    exit 1
  fi
done

mkdir -p "$WORK_DIR" "$BOOT_MNT" "$ROOT_MNT"
cd "$WORK_DIR"

# ==============================================================================
# 1. Download once, then always start from a clean copy
# ==============================================================================
if [ ! -f "$BASE_XZ" ] || ! xz -t "$BASE_XZ" 2>/dev/null; then
  echo ">>> Downloading 64-bit Raspberry Pi OS Trixie..."
  wget -O "${BASE_XZ}.part" "$IMG_URL"
  xz -t "${BASE_XZ}.part"
  mv -f "${BASE_XZ}.part" "$BASE_XZ"
fi
echo ">>> Creating a fresh ${OUT_IMG}..."
rm -f "$OUT_IMG" "${OUT_IMG}.xz"
xz -dc "$BASE_XZ" > "$OUT_IMG"

# ==============================================================================
# 2. Attach Loop Device & Mount Boot Partition
# ==============================================================================
echo ">>> Attaching loop device..."
LOOP_DEV=$(losetup --show -fP "$OUT_IMG")
echo "Attached at $LOOP_DEV"
mount "${LOOP_DEV}p1" "$BOOT_MNT"

# ==============================================================================
# 3. Install the first-boot setup service on the root partition
# ==============================================================================
echo ">>> Installing setup service..."
mount "${LOOP_DEV}p2" "$ROOT_MNT"
cat << 'STAGE2' > "${ROOT_MNT}/usr/local/sbin/setup-stage2.sh"
#!/bin/bash
set -euo pipefail
exec > >(tee -a /var/log/setup-stage2.log) 2>&1
export DEBIAN_FRONTEND=noninteractive

TARGET_USER="@TARGET_USER@"
if [ "@PIWIZ@" = "1" ]; then
  # Hold apt until the first-boot wizard has finished
  echo ">>> Waiting for the first-boot wizard to finish..."
  while [ -f /etc/xdg/autostart/piwiz.desktop ] || pgrep -x piwiz >/dev/null \
        || ! id -nu 1000 >/dev/null 2>&1 \
        || [ "$(id -nu 1000)" = "rpi-first-boot-wizard" ]; do
    sleep 3
  done
  echo ">>> Wizard finished."
  TARGET_USER=$(id -nu 1000)
  # Give the network up to 5 minutes to come up
  for i in $(seq 1 60); do
    curl -fsI --max-time 5 http://deb.debian.org >/dev/null 2>&1 && break
    sleep 5
  done
else
  # The user is created during first boot, so wait for it
  for i in $(seq 1 120); do
    id "$TARGET_USER" >/dev/null 2>&1 && break
    sleep 2
  done
fi
USER_UID=$(id -u "$TARGET_USER")

echo ">>> Starting Stage 2 setup on NVMe root..."

# Wait up to 60s for the desktop session so the graphical progress bar can display
USER_RUNTIME_DIR="/run/user/${USER_UID}"
WAYLAND_SOCK=""
if systemctl is-active --quiet display-manager 2>/dev/null || systemctl is-enabled --quiet display-manager 2>/dev/null; then
  for i in $(seq 1 60); do
    for sock in wayland-0 wayland-1; do
      if [ -S "${USER_RUNTIME_DIR}/${sock}" ]; then
        WAYLAND_SOCK="$sock"
        break 2
      fi
    done
    if [ -S /tmp/.X11-unix/X0 ]; then
      break
    fi
    sleep 1
  done
fi

# Ensure zenity is installed before launching the progress window (desktop only)
if { [ -n "$WAYLAND_SOCK" ] || [ -S /tmp/.X11-unix/X0 ]; } && ! command -v zenity >/dev/null 2>&1; then
  apt-get update && apt-get install -y --no-install-recommends zenity || true
fi

# Create a named pipe for driving the Zenity progress bar safely
PROGRESS_FIFO="/tmp/stage2-progress.fifo"
rm -f "$PROGRESS_FIFO"
mkfifo "$PROGRESS_FIFO"
chmod 666 "$PROGRESS_FIFO"

# Launch Zenity in the background if installed and a display is available (non-fatal if headless)
if command -v zenity >/dev/null 2>&1 && { [ -n "$WAYLAND_SOCK" ] || [ -S /tmp/.X11-unix/X0 ]; }; then
  ZENITY_ENV=(
    "DISPLAY=:0"
    "XDG_RUNTIME_DIR=${USER_RUNTIME_DIR}"
  )
  [ -n "$WAYLAND_SOCK" ] && ZENITY_ENV+=("WAYLAND_DISPLAY=${WAYLAND_SOCK}")
  [ -S "${USER_RUNTIME_DIR}/bus" ] && ZENITY_ENV+=("DBUS_SESSION_BUS_ADDRESS=unix:path=${USER_RUNTIME_DIR}/bus")

  sudo -u "$TARGET_USER" env "${ZENITY_ENV[@]}" \
    zenity --progress --title="Raspberry Pi NVMe Setup (Stage 2)" \
    --text="Initializing setup..." --percentage=0 --auto-close --no-cancel --width=420 < "$PROGRESS_FIFO" &
else
  cat "$PROGRESS_FIFO" >/dev/null &
fi

# Open FIFO on file descriptor 3 so it stays open across all steps
exec 3>"$PROGRESS_FIFO"
update_progress() {
  ( echo "$1"; echo "# $2" ) >&3 2>/dev/null || true
}

# Retry a command, refreshing the package list between attempts
retry() {
  local n
  for n in 1 2 3; do
    "$@" && return 0
    echo "Attempt $n failed: $*" >&2
    sleep 15
    apt-get update || true
  done
  return 1
}

# Run a step in its own shell so a failure is logged and the rest still run
FAILED_STEPS=()
run_step() {
  local rc
  set +e
  ( set -e; "$1" )
  rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    echo "WARNING: $1 failed (exit $rc); continuing." >&2
    FAILED_STEPS+=("$1")
  fi
}

step_packages() {
# --- Step 2: Install Base Packages ---
update_progress 25 "Installing system utilities and Vulkan drivers..."
dpkg --configure -a
retry apt-get update
retry apt-get install -y --no-install-recommends \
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
  openjdk-21-jdk-headless \
  aapt \
  adb \
  unzip \
  openssh-server \
  openssh-client \
  ufw \
  uuid-runtime \
  mesa-vulkan-drivers
}

step_android() {
# --- Step 3: Install Android SDK Command Line Tools ---
update_progress 30 "Installing Android SDK Command Line Tools..."
ANDROID_HOME="/opt/android-sdk"
mkdir -p "${ANDROID_HOME}/cmdline-tools"
ZIP_NAME=$(curl -fsSL --retry 5 https://dl.google.com/android/repository/repository2-3.xml | grep -oE 'commandlinetools-linux-[0-9]+_latest\.zip' | sort -V | tail -n 1 || true)
CMDLINE_ZIP="${ZIP_NAME:+https://dl.google.com/android/repository/${ZIP_NAME}}"
if [ -n "$CMDLINE_ZIP" ] && wget -qO /tmp/cmdline-tools.zip "$CMDLINE_ZIP"; then
  rm -rf "${ANDROID_HOME}/cmdline-tools/latest" "${ANDROID_HOME}/cmdline-tools/cmdline-tools"
  unzip -q /tmp/cmdline-tools.zip -d "${ANDROID_HOME}/cmdline-tools"
  mv "${ANDROID_HOME}/cmdline-tools/cmdline-tools" "${ANDROID_HOME}/cmdline-tools/latest"
  rm -f /tmp/cmdline-tools.zip

  chown -R "${TARGET_USER}:$(id -gn "$TARGET_USER")" "$ANDROID_HOME"

  cat << 'ANDROIDENV' > /etc/profile.d/android-sdk.sh
export ANDROID_HOME=/opt/android-sdk
export ANDROID_SDK_ROOT=/opt/android-sdk
export PATH="$PATH:$ANDROID_HOME/cmdline-tools/latest/bin:$ANDROID_HOME/platform-tools"
ANDROIDENV
  chmod 0644 /etc/profile.d/android-sdk.sh

  # Configure Gradle on ARM64 to use native /usr/bin/aapt2
  mkdir -p "/home/${TARGET_USER}/.gradle"
  if ! grep -q "android.aapt2FromMavenOverride" "/home/${TARGET_USER}/.gradle/gradle.properties" 2>/dev/null; then
    echo "android.aapt2FromMavenOverride=/usr/bin/aapt2" >> "/home/${TARGET_USER}/.gradle/gradle.properties"
  fi
  chown -R "${TARGET_USER}:$(id -gn "$TARGET_USER")" "/home/${TARGET_USER}/.gradle"

  yes | sudo -u "$TARGET_USER" ANDROID_HOME="$ANDROID_HOME" "${ANDROID_HOME}/cmdline-tools/latest/bin/sdkmanager" --licenses >/dev/null || true
  sudo -u "$TARGET_USER" ANDROID_HOME="$ANDROID_HOME" "${ANDROID_HOME}/cmdline-tools/latest/bin/sdkmanager" \
    "platforms;android-35" \
    "build-tools;35.0.0" || echo "WARNING: sdkmanager package install encountered an issue." >&2
else
  echo "Could not download Android command line tools." >&2
  return 1
fi
}

step_docker() {
# --- Step 4: Add Docker & Waydroid Repositories ---
update_progress 45 "Adding Docker and Waydroid repositories..."
install -m 0755 -d /etc/apt/keyrings
curl -fsSL --retry 5 https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc

cat << 'DOCKERREPO' > /etc/apt/sources.list.d/docker.sources
Types: deb
URIs: https://download.docker.com/linux/debian
Suites: trixie
Components: stable
Architectures: arm64
Signed-By: /etc/apt/keyrings/docker.asc
DOCKERREPO

# --- Step 5: Install Docker & Waydroid ---
update_progress 60 "Installing Docker Engine and Waydroid..."
retry apt-get update
retry apt-get install -y \
  docker-ce \
  docker-ce-cli \
  containerd.io \
  docker-buildx-plugin \
  docker-compose-plugin

systemctl enable docker
systemctl start docker
usermod -aG docker "$TARGET_USER"
}

step_waydroid() {
# --- Step 5b: Waydroid ---
curl -fsSL --retry 5 https://repo.waydro.id -o /tmp/waydroid-repo.sh
bash /tmp/waydroid-repo.sh trixie
rm -f /tmp/waydroid-repo.sh
retry apt-get update
retry apt-get install -y waydroid
}

# --- Step 5c: Google Chrome ---
step_chrome() {
  update_progress 68 "Installing Google Chrome..."
  curl -fsSL --retry 5 https://dl.google.com/linux/direct/google-chrome-stable_current_arm64.deb -o /tmp/chrome.deb
  retry apt-get install -y /tmp/chrome.deb
  rm -f /tmp/chrome.deb
}

step_pi_apps() {
# --- Step 6: Ensure User Runtime & Passwordless Sudo ---
update_progress 70 "Preparing user environment for Pi-Apps..."
USER_ENV=(
  "HOME=/home/${TARGET_USER}"
  "USER=${TARGET_USER}"
  "LOGNAME=${TARGET_USER}"
  "DEBIAN_FRONTEND=noninteractive"
)

if [ -n "$WAYLAND_SOCK" ] || [ -S /tmp/.X11-unix/X0 ]; then
  USER_ENV+=(
    "XDG_RUNTIME_DIR=${USER_RUNTIME_DIR}"
    "DISPLAY=:0"
  )
  [ -n "$WAYLAND_SOCK" ] && USER_ENV+=("WAYLAND_DISPLAY=${WAYLAND_SOCK}")
fi

DBUS_PREFIX=()
if [ -S "${USER_RUNTIME_DIR}/bus" ]; then
  USER_ENV+=("DBUS_SESSION_BUS_ADDRESS=unix:path=${USER_RUNTIME_DIR}/bus")
elif command -v dbus-run-session >/dev/null 2>&1; then
  DBUS_PREFIX=("dbus-run-session" "--")
fi

# Guarantee passwordless sudo so Pi-Apps apt calls never block
echo "${TARGET_USER} ALL=(ALL) NOPASSWD: ALL" > "/etc/sudoers.d/010_${TARGET_USER}-nopasswd"
chmod 0440 "/etc/sudoers.d/010_${TARGET_USER}-nopasswd"

# --- Step 7: Install Pi-Apps, Steam, and Wine (x64) ---
update_progress 75 "Installing Pi-Apps..."
sudo -u "$TARGET_USER" env "${USER_ENV[@]}" "${DBUS_PREFIX[@]}" \
  bash -c 'wget -qO- https://raw.githubusercontent.com/Botspot/pi-apps/master/install | bash' || {
  echo "WARNING: Pi-Apps installer returned non-zero; checking if ~/pi-apps/manage exists..." >&2
}

if [ -x "/home/${TARGET_USER}/pi-apps/manage" ]; then
  update_progress 82 "Installing Steam via Pi-Apps (this may take several minutes)..."
  sudo -u "$TARGET_USER" env "${USER_ENV[@]}" "/home/${TARGET_USER}/pi-apps/manage" install "Steam" || {
    echo "WARNING: Steam installation failed; check /home/${TARGET_USER}/pi-apps/logs/" >&2
  }

  update_progress 90 "Installing Wine (x64) via Pi-Apps..."
  if [ "$(getconf PAGE_SIZE)" = "4096" ]; then
    sudo -u "$TARGET_USER" env "${USER_ENV[@]}" "/home/${TARGET_USER}/pi-apps/manage" install "Wine (x64)" || {
      echo "WARNING: Wine (x64) installation failed; check /home/${TARGET_USER}/pi-apps/logs/" >&2
    }
  else
    echo "WARNING: Kernel page size is $(getconf PAGE_SIZE) (not 4096); skipping Wine (x64)." >&2
  fi
else
  echo "ERROR: /home/${TARGET_USER}/pi-apps/manage not found; Pi-Apps failed to download." >&2
fi
}

run_step step_packages
run_step step_android
run_step step_docker
run_step step_waydroid
run_step step_chrome
run_step step_pi_apps

apt-get clean

if [ "${#FAILED_STEPS[@]}" -ne 0 ]; then
  update_progress 100 "Finished with errors. See /var/log/setup-stage2.log"
  echo "ERROR: Failed steps: ${FAILED_STEPS[*]}. Setup will retry on the next boot."
  echo "To stop retrying: sudo systemctl disable setup-stage2.service"
  exec 3>&-
  rm -f "$PROGRESS_FIFO"
  exit 1
fi

# --- Step 8: Finish & Reboot ---
update_progress 100 "Setup complete! Rebooting into your new system..."
sleep 2
exec 3>&-
rm -f "$PROGRESS_FIFO"

systemctl disable setup-stage2.service
rm -f /etc/systemd/system/setup-stage2.service /usr/local/sbin/setup-stage2.sh
reboot
STAGE2
sed -i "s|@TARGET_USER@|${TARGET_USER}|g" "${ROOT_MNT}/usr/local/sbin/setup-stage2.sh"
sed -i "s|@PIWIZ@|${PIWIZ}|g" "${ROOT_MNT}/usr/local/sbin/setup-stage2.sh"
bash -n "${ROOT_MNT}/usr/local/sbin/setup-stage2.sh"
chmod +x "${ROOT_MNT}/usr/local/sbin/setup-stage2.sh"

cat << 'SERVICE' > "${ROOT_MNT}/etc/systemd/system/setup-stage2.service"
[Unit]
Description=Install configured applications on first boot
After=local-fs.target network-online.target userconfig.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/sbin/setup-stage2.sh

[Install]
WantedBy=multi-user.target
SERVICE
mkdir -p "${ROOT_MNT}/etc/systemd/system/multi-user.target.wants"
ln -sf /etc/systemd/system/setup-stage2.service "${ROOT_MNT}/etc/systemd/system/multi-user.target.wants/setup-stage2.service"
umount "$ROOT_MNT"

# ==============================================================================
# 4. Pre-Configure Headless User, SSH, and Optional Wi-Fi
# ==============================================================================
echo ">>> Configuring headless user (${TARGET_USER}) and SSH..."
PASS_HASH=$(openssl passwd -6 "$TARGET_PASS")
if [ "$PIWIZ" = "1" ]; then
  rm -f "${BOOT_MNT}/userconf.txt"   # a userconf.txt would skip the wizard
else
  echo "${TARGET_USER}:${PASS_HASH}" > "${BOOT_MNT}/userconf.txt"
fi
touch "${BOOT_MNT}/ssh"

mount "${LOOP_DEV}p2" "$ROOT_MNT"
mkdir -p "${ROOT_MNT}/etc/systemd/system/multi-user.target.wants"
ln -sf /usr/lib/systemd/system/ssh.service \
  "${ROOT_MNT}/etc/systemd/system/multi-user.target.wants/ssh.service"

mkdir -p "${ROOT_MNT}/etc/ssh/sshd_config.d"
cat <<'EOF' > "${ROOT_MNT}/etc/ssh/sshd_config.d/99-custom-ssh.conf"
PasswordAuthentication yes
KbdInteractiveAuthentication yes
PubkeyAuthentication yes
EOF
chmod 644 "${ROOT_MNT}/etc/ssh/sshd_config.d/99-custom-ssh.conf"

if [ -n "$WIFI_SSID" ]; then
  echo ">>> Configuring Wi-Fi (${WIFI_SSID})..."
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
fi
umount "$ROOT_MNT"

if ! grep -q "cfg80211.ieee80211_regdom=" "${BOOT_MNT}/cmdline.txt"; then
  sed -i "s/$/ cfg80211.ieee80211_regdom=${WIFI_COUNTRY}/" "${BOOT_MNT}/cmdline.txt"
fi

# ==============================================================================
# 5. Patch config.txt (4 KB Kernel for Pi 5)
# ==============================================================================
echo ">>> Configuring 4 KB kernel for Pi 5 compatibility (Steam & Wine)..."
if [ -f "${BOOT_MNT}/config.txt" ] && ! grep -q "kernel=kernel8.img" "${BOOT_MNT}/config.txt"; then
  printf '\n[pi5]\nkernel=kernel8.img\n' >> "${BOOT_MNT}/config.txt"
fi

# ==============================================================================
# 6. Detach Loop Device & Optional Compression
# ==============================================================================
echo ">>> Unmounting and detaching loop device..."
sync
umount "$BOOT_MNT"
losetup -d "$LOOP_DEV"
LOOP_DEV=""

OUTPUT_FILE="${WORK_DIR}/${OUT_IMG}"
if [ "$COMPRESS_IMG" = "1" ]; then
  echo ">>> Re-compressing ${OUT_IMG} with low-RAM settings..."
  xz -v -1 -T2 "$OUT_IMG"
  OUTPUT_FILE="${WORK_DIR}/${OUT_IMG}.xz"
fi

if [ -n "$INVOKING_USER" ] && [ "$INVOKING_USER" != "root" ]; then
  chown "${INVOKING_USER}:$(id -gn "$INVOKING_USER")" "$OUTPUT_FILE" "$BASE_XZ"
fi

echo "=============================================================================="
echo "Build complete: ${OUTPUT_FILE}"
echo "Flash with Raspberry Pi Imager (Choose OS -> Use custom) and select 'No'"
echo "when asked to apply OS customization settings."
echo "=============================================================================="

# Serve the built image over HTTP automatically on local runs (set SERVE_HTTP=0 to disable)
if [ "${SERVE_HTTP:-1}" = "1" ] && [ "${GITHUB_ACTIONS:-}" != "true" ]; then
  if command -v python3 >/dev/null 2>&1; then
    PI_IP="$(hostname -I | awk '{print $1}')"
    FILE_NAME="$(basename "$OUTPUT_FILE")"
    # Serve a folder holding only the new image, not all of Downloads
    SERVE_DIR="$(mktemp -d)"
    ln -s "$OUTPUT_FILE" "${SERVE_DIR}/${FILE_NAME}"
    echo ">>> Serving on http://${PI_IP}:8000/${FILE_NAME} (press Ctrl+C to stop)"
    cd "$SERVE_DIR" && python3 -m http.server 8000
  else
    echo "WARNING: python3 not found; skipping HTTP server." >&2
  fi
fi
__SINGLE_BUILDER__
}

run_builder() {
  local writer="$1" tmp rc=0 ans
  # Set SERVE_HTTP=0 or 1 beforehand to skip this question
  if [ -n "${SERVE_HTTP:-}" ]; then
    ans="$SERVE_HTTP"
  else
    read -rp "Serve the finished image over HTTP afterwards? [y/N]: " ans </dev/tty
    if [[ "$ans" =~ ^[Yy]$ ]]; then ans=1; else ans=0; fi
  fi
  tmp=$(mktemp)
  "$writer" "$tmp"
  sudo --preserve-env=TARGET_USER,TARGET_PASS,PIWIZ,WIFI_SSID,WIFI_PASS,WIFI_COUNTRY,COMPRESS_IMG,IMG_URL,IMG_NAME \
    WORK_DIR="$DOWNLOADS_DIR" SERVE_HTTP="$ans" bash "$tmp" || rc=$?
  rm -f "$tmp"
  return "$rc"
}

# ==============================================================================
# Main Interactive Menu
# ==============================================================================
mkdir -p "$WORK_DIR" "$DOWNLOADS_DIR" "$MNT_DIR"
echo ">>> Working directory: $WORK_DIR"

echo ""
echo "============================================================"
echo "  All-in-One Raspberry Pi Image & QEMU Manager"
echo "============================================================"
echo "  --- Build Images ---"
echo " 12) Build Dual-Drive Image (SD boot + NVMe/USB root)"
echo " 13) Build Single-Drive Image"
echo ""
echo "  --- Receiver & Local RPi Actions ---"
echo "  1) Download New Image from Builder Pi (HTTP)"
echo "  2) RPi Local: Flash Image to Physical SD / USB / NVMe Drive"
echo "  3) RPi Local: Test / Inspect Image & Scripts on This Pi"
echo ""
echo "  --- QEMU Virtual Machine Tests ---"
echo "  4) QEMU: Download from Pi & Run Fresh SD-to-NVMe Test"
echo "  5) QEMU: Fresh SD-to-NVMe Test (use local image)"
echo "  6) QEMU: Resume SD Boot (existing sdcard.img + nvme.qcow2)"
echo "  7) QEMU: Boot Cloned NVMe Drive Directly (Stage 2 / Desktop)"
echo "  8) QEMU: Inspect firstrun-nvme.log on Cloned NVMe"
echo ""
echo "  --- System Maintenance ---"
echo "  9) System: Install Full QEMU & virt-manager Stack"
echo " 10) System: Purge & Remove QEMU / libvirt Completely"
echo " 11) System: Build / Rebuild QEMU Test Kernel (slow, 1+ hour)"
echo "  0) Quit"
echo "============================================================"
read -rp "Select an option [0-13] (default: 4): " MODE_CHOICE </dev/tty
MODE_CHOICE="${MODE_CHOICE:-4}"

case "$MODE_CHOICE" in
  0) exit 0 ;;
  1)
    fetch_from_pi
    exit 0
    ;;
  2)
    flash_physical_drive
    exit 0
    ;;
  3)
    test_locally_on_pi
    exit 0
    ;;
  4)
    ensure_qemu_installed
    fetch_from_pi
    echo ">>> Wiping previous test drives in $WORK_DIR..."
    rm -f "$SD_IMG" "$NVME_IMG" "$KERNEL_IMG" "$CMDLINE_EXTRA"
    BOOT_TARGET="sd"
    ;;
  5)
    ensure_qemu_installed
    echo ">>> Wiping previous test drives in $WORK_DIR..."
    rm -f "$SD_IMG" "$NVME_IMG" "$KERNEL_IMG" "$CMDLINE_EXTRA"
    BOOT_TARGET="sd"
    ;;
  6)
    ensure_qemu_installed
    BOOT_TARGET="sd"
    ;;
  7)
    ensure_qemu_installed
    if [ ! -f "$NVME_IMG" ]; then
      echo "ERROR: $NVME_IMG does not exist yet. Run Option 4 or 5 first."
      exit 1
    fi
    BOOT_TARGET="nvme"
    ;;
  8)
    ensure_qemu_installed
    if [ ! -f "$NVME_IMG" ]; then
      echo "ERROR: $NVME_IMG not found."
      exit 1
    fi
    inspect_nvme_log
    exit 0
    ;;
  9)
    install_qemu_stack
    exit 0
    ;;
  10)
    purge_qemu_stack
    exit 0
    ;;
  11)
    build_qemu_kernel
    exit 0
    ;;
  12)
    run_builder write_dual_builder
    exit 0
    ;;
  13)
    run_builder write_single_builder
    exit 0
    ;;
  *)
    echo "Invalid selection."
    exit 1
    ;;
esac

# ------------------------------------------------------------------------------
# Prepare SD Image & Extract Kernel for QEMU
# ------------------------------------------------------------------------------
if [ ! -f "$SD_IMG" ] && { [ "$BOOT_TARGET" == "sd" ] || [ ! -f "$KERNEL_IMG" ]; }; then
  select_source_image
  unpack_image "$SOURCE_IMG" "$SD_IMG"
fi

# SD boots re-read these every time, since the guest may have edited cmdline.txt
if [ "$BOOT_TARGET" == "sd" ] || [ ! -f "$KERNEL_IMG" ]; then
  echo ">>> Extracting kernel8.img and cmdline.txt flags..."
  mount_boot_partition "$SD_IMG"
  cp "${MNT_DIR}/kernel8.img" "$KERNEL_IMG"
  tr -d '\r\n' < "${MNT_DIR}/cmdline.txt" | sed -E 's/(^| )(root|console)=[^ ]+//g' | xargs > "$CMDLINE_EXTRA"
  unmount_boot_partition
fi

if [ ! -f "$NVME_IMG" ]; then
  echo ">>> Creating ${NVME_SIZE} virtual NVMe drive..."
  qemu-img create -f qcow2 "$NVME_IMG" "$NVME_SIZE"
fi

if [ ! -f "$QEMU_KERNEL" ]; then
  read -rp "Test kernel $QEMU_KERNEL not found. Build it now (1+ hour)? [y/N]: " BUILD_ANS </dev/tty
  if [[ ! "$BUILD_ANS" =~ ^[Yy]$ ]]; then
    echo "Cannot start QEMU without the test kernel."
    exit 1
  fi
  build_qemu_kernel
fi

# ------------------------------------------------------------------------------
# Auto-Detect Display & Launch QEMU
# ------------------------------------------------------------------------------
setup_display_env

echo ""
echo "Display Mode (DISPLAY=${DISPLAY:-none}, WAYLAND=${WAYLAND_DISPLAY:-none}):"
if [ -n "${DISPLAY:-}" ] || [ -n "${WAYLAND_DISPLAY:-}" ]; then
  echo "  1) GTK Window [default]"
  echo "  2) VNC Server (localhost:5900)"
  echo "  3) Headless Serial Console (-nographic)"
  DEFAULT_DISP="1"
else
  echo "  1) GTK Window (no active display socket detected)"
  echo "  2) VNC Server (localhost:5900)"
  echo "  3) Headless Serial Console (-nographic) [default]"
  DEFAULT_DISP="3"
fi
read -rp "Select display mode [1-3] (default: $DEFAULT_DISP): " DISP_CHOICE </dev/tty
DISP_CHOICE="${DISP_CHOICE:-$DEFAULT_DISP}"

# Always initialize USB controller BEFORE attaching usb-kbd / usb-tablet / usb-storage
USB_CTRL_FLAGS=(-device qemu-xhci,id=xhci)

case "$DISP_CHOICE" in
  1)
    if [ -n "${DISPLAY:-}" ]; then
      export GDK_BACKEND=x11
    fi
    DISPLAY_FLAGS=(-display gtk,zoom-to-fit=on -device virtio-gpu-pci -device usb-kbd,bus=xhci.0 -device usb-tablet,bus=xhci.0 -serial mon:stdio)
    ;;
  2)
    DISPLAY_FLAGS=(-display vnc=127.0.0.1:0 -device virtio-gpu-pci -device usb-kbd,bus=xhci.0 -device usb-tablet,bus=xhci.0 -serial mon:stdio)
    ;;
  *)
    DISPLAY_FLAGS=(-nographic)
    ;;
esac

if [ "$(uname -m)" == "aarch64" ] && [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
  echo ">>> KVM detected: hardware acceleration enabled"
  ACCEL_FLAGS=(-M virt,gic-version=host -enable-kvm -cpu host)
else
  echo ">>> KVM unavailable: using TCG emulation"
  ACCEL_FLAGS=(-M virt -cpu cortex-a72)
fi

EXTRA_ARGS=""
[ -f "$CMDLINE_EXTRA" ] && EXTRA_ARGS=$(cat "$CMDLINE_EXTRA")

DRIVE_FLAGS=(
  -drive file="$SD_IMG",format=raw,id=sd0,if=none
  -device usb-storage,bus=xhci.0,drive=sd0
  -drive file="$NVME_IMG",format=qcow2,id=nv0,if=none
  -device nvme,drive=nv0,serial=testnvme
)

# The clone still mounts /boot/firmware from the SD image, so both drives stay attached
if [ "$BOOT_TARGET" == "nvme" ]; then
  CLEAN_ARGS=$(echo "$EXTRA_ARGS" | sed -E 's/systemd\.(run|unit)[^ ]*//g' | xargs)
  APPEND_LINE="rw root=/dev/nvme0n1p1 rootwait console=ttyAMA0,115200 console=tty1 ${CLEAN_ARGS}"
else
  APPEND_LINE="rw root=/dev/sda2 rootwait FORCED_TARGET_DISK=/dev/nvme0n1 console=ttyAMA0,115200 console=tty1 ${EXTRA_ARGS}"
fi

echo ""
# Print kernel messages from the very start of boot
APPEND_LINE="earlycon=pl011,0x9000000 ${APPEND_LINE}"

echo ">>> Starting QEMU ($BOOT_TARGET boot) with $QEMU_KERNEL..."
echo ">>> SSH into guest: ssh -p 2222 pi@localhost"
echo ">>> Quit QEMU: close the window, or Ctrl+A then X in the terminal"
echo ""

REBOOT_FLAGS=()
[ "$BOOT_TARGET" == "sd" ] && REBOOT_FLAGS=(-no-reboot)
# The last console= receives the boot script output
[ "$DISP_CHOICE" == "3" ] && APPEND_LINE="${APPEND_LINE} console=ttyAMA0,115200"

qemu-system-aarch64 \
  "${REBOOT_FLAGS[@]}" \
  "${ACCEL_FLAGS[@]}" \
  -m "$RAM_SIZE" -smp "$CPU_CORES" \
  -kernel "$QEMU_KERNEL" \
  "${USB_CTRL_FLAGS[@]}" \
  "${DISPLAY_FLAGS[@]}" \
  "${DRIVE_FLAGS[@]}" \
  -device virtio-net-pci,netdev=net0 -netdev user,id=net0,hostfwd=tcp::2222-:22 \
  -append "$APPEND_LINE"
