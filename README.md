# custom-raspberry-pi-image-SD-card-and-nvme

Warning Written With AI

Using the SD card as /boot/firmware and the NVMe drive as your root filesystem (/) is a classic, rock-solid setup on the Raspberry Pi 4. It completely avoids USB boot-order quirks and EEPROM changes because the Pi 4 always boots from the SD card first and immediately hands off the OS to the fast NVMe drive.

1. Flash Both Drives Identically

1. Use Raspberry Pi Imager (with your firstrun.sh or OS Customization settings applied) to flash the exact same Raspberry Pi OS image onto both the SD card and the USB-connected NVMe drive.
2. When Raspberry Pi Imager flashes the same image twice, both drives will temporarily share identical partition UUIDs (PARTUUID), which you must differentiate before booting.

2. Give the NVMe Drive Unique Partition UUIDs

Plug both drives into a Linux machine (or boot the Pi 4 from the SD card first with the NVMe unplugged, then plug in the NVMe):
1. Check device names with lsblk (usually /dev/mmcblk0 for SD and /dev/sda for the USB-NVMe adapter).
2. Assign a new disk identifier to the NVMe drive so its PARTUUID doesn't collide with the SD card:bash
sudo fdisk /dev/sda
Use code with caution.

	• Type x (expert mode), then i (change disk identifier), enter a new 8-character hex string (e.g., 0x12345678), then type r (return) and w (write and exit).
3. Find the new PARTUUID of your NVMe's second partition (rootfs):bash
sudo blkid /dev/sda2
Use code with caution.
(Copy the PARTUUID="12345678-02" value.)

3. Point SD Card Boot to NVMe Root

Now link the two drives together so the SD card boots the kernel and mounts the NVMe as /:
1. Edit cmdline.txt on the SD card's bootfs partition:
Change root=PARTUUID=xxxxxxxx-02 to match your NVMe's PARTUUID (root=PARTUUID=12345678-02). Keep everything on a single line.
2. Edit /etc/fstab on the NVMe's rootfs partition:
Mount /dev/sda2 temporarily (sudo mount /dev/sda2 /mnt) and open /mnt/etc/fstab. Ensure the two mount lines point to the SD card for /boot/firmware and the NVMe for /:text
PARTUUID=<SD_CARD_PARTUUID>-01  /boot/firmware  vfat    defaults          0       2
PARTUUID=12345678-02            /               ext4    defaults,noatime  0       1
Use code with caution.
(Keeping the SD card's PARTUUID on /boot/firmware ensures future apt kernel and firmware updates write directly to the SD card.)
3. Optional cleanup: You can delete or reformat the unused bootfs partition on the NVMe drive so it never causes confusion.

4. Boot & Verify

Insert the SD card, plug the NVMe drive into a blue USB 3.0 port, and power on the Pi 4. Once booted, verify the split layout by running:
bash
findmnt / && findmnt /boot/firmware
Use code with caution.
You should see / mounted on /dev/sda2 (NVMe) and /boot/firmware mounted on /dev/mmcblk0p1 (SD card).
If you'd like help automating this or setting up your first-boot script, let me know:
• Which host OS you are preparing the drives on (Windows, macOS, or Linux)
• What custom tasks you want inside firstrun.sh (so we ensure they execute cleanly on the NVMe root)
+4
• 
Raspberry Pi Forums
Booting NVMe on Dual NVMe board - Raspberry Pi Forums
May 25, 2024 — The best you can do is to have the boot partition on SD with the root portion on the SSD. In brief: - Create an ext4 portion on th...
• 
Raspberry Pi Forums
Clone bootable 2Tb nvme to 4Tb.
Feb 4, 2025 — Use lsblk to get device names. check the USB nvme partitions are mounted and have data.
• 
Raspberry Pi Forums
Pi4 boot from USB via SD boot folder - Raspberry Pi Forums
Nov 28, 2019 — This is so that kernel and firmware updates get written to the card (because the system is not booting from the SSD /boot partitio...
Show all
Im trying to cut out the work so it would be nice if I could run the process through first start.sh
9:21 PM
Yes—you can automate the entire SD boot + NVMe root migration inside firstrun.sh, so you only have to flash the SD card and attach a blank NVMe drive.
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
