Make Custom Image

you can automate the entire SD boot + NVMe root migration inside firstrun.sh, so you only have to flash the SD card and attach a blank NVMe drive.
On the very first boot, the SD card will run your firstrun.sh script to partition the NVMe drive, clone the live root filesystem over to it, rewrite cmdline.txt and /etc/fstab with the new PARTUUID, clean itself up, and reboot directly into the NVMe root.

1. Prepare the Drives

1. Flash only the SD card using Raspberry Pi Imager (with your Wi-Fi, SSH, and user settings applied, or with a plain OS image).
2. Leave the NVMe drive blank (or unformatted) in its USB 3.0 enclosure—no need to flash it separately.

2. Create firstrun.sh on the SD Card

Open the bootfs partition on your SD card and create firstrun.sh (make sure it uses LF / Unix line endings):
bash
#!/bin/bash
set -e

NVME_DEV="/dev/sda"
BOOT_DIR="/boot/firmware"
[ ! -d "$BOOT_DIR" ] && BOOT_DIR="/boot"

# 1. Wait up to 15 seconds for the USB-NVMe drive to appear
for i in {1..15}; do
  [ -b "$NVME_DEV" ] && break
  sleep 1
done

if [ ! -b "$NVME_DEV" ]; then
  echo "ERROR: $NVME_DEV not found. Aborting migration." >&2
  exit 1
fi

# 2. Wipe NVMe and create a single full-drive ext4 root partition
wipefs -af "$NVME_DEV"
parted -s "$NVME_DEV" mklabel msdos
parted -s "$NVME_DEV" mkpart primary ext4 4MiB 100%
partprobe "$NVME_DEV"
sleep 2

NVME_PART="${NVME_DEV}1"
mkfs.ext4 -F -L rootfs "$NVME_PART"

# 3. Mount NVMe and clone the SD root filesystem over
mkdir -p /mnt/nvme
mount "$NVME_PART" /mnt/nvme
rsync -axHAWX --numeric-ids --info=progress2 \
  --exclude=/proc --exclude=/sys --exclude=/dev --exclude=/tmp \
  --exclude=/run --exclude=/mnt --exclude=/media --exclude=/lost+found \
  / /mnt/nvme/

# Recreate excluded virtual directories on NVMe
mkdir -p /mnt/nvme/{proc,sys,dev,tmp,run,mnt,media}
chmod 1777 /mnt/nvme/tmp

# 4. Point SD cmdline.txt and NVMe /etc/fstab to the new NVMe PARTUUID
SD_BOOT_PARTUUID=$(blkid -s PARTUUID -o value /dev/mmcblk0p1)
NVME_ROOT_PARTUUID=$(blkid -s PARTUUID -o value "$NVME_PART")

sed -i "s|root=PARTUUID=[^ ]*|root=PARTUUID=${NVME_ROOT_PARTUUID}|g" "${BOOT_DIR}/cmdline.txt"

cat <<EOF > /mnt/nvme/etc/fstab
PARTUUID=${SD_BOOT_PARTUUID}  ${BOOT_DIR}  vfat    defaults          0       2
PARTUUID=${NVME_ROOT_PARTUUID}  /            ext4    defaults,noatime  0       1
EOF

# 5. Add any extra custom setup commands here (optional)
# Example: chroot /mnt/nvme apt-get update && chroot /mnt/nvme apt-get install -y git htop

# 6. Clean up firstrun.sh and reboot into the NVMe root
umount /mnt/nvme
rm -f "${BOOT_DIR}/firstrun.sh"
sed -i 's| systemd.run=[^ ]*||g; s| systemd.run_success_action=[^ ]*||g; s| systemd.unit=[^ ]*||g' "${BOOT_DIR}/cmdline.txt"

reboot
Use code with caution.

3. Trigger firstrun.sh in cmdline.txt

Open cmdline.txt on the SD card's bootfs partition and append this to the end of the existing single line (separated by one space):
text
systemd.run=/boot/firmware/firstrun.sh systemd.run_success_action=reboot systemd.unit=kernel-command-line.target
Use code with caution.
(If you already used Raspberry Pi Imager's OS Customization, it will have created its own firstrun.sh and cmdline.txt entry—you can simply paste the migration block above into the bottom of Imager's existing firstrun.sh right before its self-delete lines.)

4. First Boot

1. Insert the SD card and plug the NVMe drive into a blue USB 3.0 port (with no other USB storage drives connected, so the NVMe is guaranteed to be /dev/sda).
2. Power on the Pi 4 and wait 2–4 minutes. It will clone the OS, update the boot pointers, and automatically reboot onto the NVMe drive.
3. Verify with findmnt / && findmnt /boot/firmware.
If you'd like to customize this script further, let me know:
• Whether you want to combine this with Raspberry Pi Imager's generated firstrun.sh (so Wi-Fi, SSH, and user setup run first)
• Any extra packages or Docker/service configs you want installed automatically during that first boot
