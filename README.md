Custom Raspberry Pi Image

Warning Written with AI

change directory if your user is another folder

sudo mkdir -p /home/pi/Downloads wget -P /home/pi/Downloads https://downloads.raspberrypi.com/raspios_arm64/images/raspios_arm64-2026-12-24/2026-12-24-raspios-trixie-arm64.img.xz

Image Preperation

unxz -v /home/pi/Downloads/raspios-bookworm-arm64-lite.img.xz


To bake firstrun.sh directly into a reusable .img file on a Linux host (or WSL2), mount the image's boot partition using a loop device, inject the script, and update cmdline.txt.

Step 1: Attach the Image to a Loop Device

Run losetup with --partscan (-P) so Linux automatically detects and maps the partitions inside the .img file:
bash
sudo losetup -fP /path/to/your-custom-raspios.img
Use code with caution.
Check which loop device was assigned (usually /dev/loop0):
bash
losetup -j /path/to/your-custom-raspios.img
Use code with caution.
You should see /dev/loop0p1 (the FAT32 bootfs partition) and /dev/loop0p2 (the ext4 rootfs partition).

Step 2: Mount bootfs and Inject firstrun.sh

1. Create a mount point and mount partition 1:bash
sudo mkdir -p /mnt/pi-boot
sudo mount /dev/loop0p1 /mnt/pi-boot
Use code with caution.
2. Copy firstrun.sh into the boot partition:bash
sudo cp /path/to/firstrun.sh /mnt/pi-boot/firstrun.sh
sudo chmod +x /mnt/pi-boot/firstrun.sh
Use code with caution.
(Ensure firstrun.sh has LF line endings; you can run sudo dos2unix /mnt/pi-boot/firstrun.sh if unsure.)

Step 3: Patch cmdline.txt

You need to strip the default partition resizer (so it doesn't waste time expanding the SD card before wiping it) and append the systemd.run trigger:
bash
sudo sed -i 's| init=/usr/lib/raspberrypi-sys-mods/firstboot||g; s| init=/usr/lib/raspi-config/init_resize.sh||g' /mnt/pi-boot/cmdline.txt
sudo sed -i 's|$| systemd.run=/boot/firstrun.sh systemd.run_success_action=reboot systemd.unit=kernel-command-line.target|' /mnt/pi-boot/cmdline.txt
Use code with caution.
Verify that /mnt/pi-boot/cmdline.txt is still a single continuous line with no accidental line breaks:
bash
cat /mnt/pi-boot/cmdline.txt
Use code with caution.

Step 4: Unmount and Detach

Flush writes, unmount the partition, and release the loop device so the .img file is cleanly saved and ready to flash:
bash
sync
sudo umount /mnt/pi-boot
sudo losetup -d /dev/loop0
Use code with caution.
(Optional) If you also want to pre-configure a user, SSH keys, or Wi-Fi inside the .img without using Raspberry Pi Imager's GUI customization (which would overwrite firstrun.sh), you can mount /dev/loop0p2 before detaching and drop a userconf.txt and empty ssh file into /mnt/pi-boot.
If you'd like to automate this further or add pre-configured settings into the .img, let me know:
• Your host OS (Linux, macOS, or Windows) if you aren't using Linux losetup
• Whether you need to bake in a default user, SSH key, or Wi-Fi credentials so it boots headless on the first try


You can achieve this using a single Raspberry Pi OS image by leveraging Raspberry Pi Imager's firstrun.sh mechanism (or placing firstrun.sh directly in the boot partition alongside systemd.run in cmdline.txt).
Because the Raspberry Pi 4 (based on your recent setup context) boots from the SD card first by default, the initial boot will happen cleanly off the SD card. During that first boot, firstrun.sh will execute as root and can partition the NVMe drive, migrate the root filesystem over to it, update the boot pointers, and repurpose the remainder of the SD card as swap.

How the Two-Stage Boot Process Works

Because you cannot modify or delete the root partition (/dev/mmcblk0p2) while the OS is actively booted from it, your firstrun.sh script needs to split the task across two boots:
1. First Boot (SD Card): firstrun.sh formats the NVMe drive, copies the root filesystem to it, updates cmdline.txt and /etc/fstab to point / to the NVMe drive, and queues a second cleanup script before rebooting.
2. Second Boot (NVMe Root, SD Boot): Now that the SD card's second partition (mmcblk0p2) is unmounted and idle, the cleanup script deletes it, recreates it as a swap partition spanning the rest of the SD card, and enables it.
(Note: Because the Raspberry Pi 4 lacks a native M.2 slot, make sure your NVMe drive appears as /dev/nvme0n1—which happens over a PCIe/Compute Module adapter—rather than /dev/sda, which happens with USB-to-NVMe enclosures. Adjust the device path in the scripts below if you are using a USB adapter.)

Step 1: Prepare firstrun.sh

Save the following script as firstrun.sh using Unix (LF) line endings (Windows CRLF endings will cause the script to fail silently on boot): [1] (https://raspberrypi.stackexchange.com/questions/135501/executing-sh-script-on-first-startup-using-systemd-run-causes-black-screen-shu)
bash
#!/bin/bash
set -e

NVME_DEV="/dev/nvme0n1"
NVME_PART="${NVME_DEV}p1"
BOOT_DIR="/boot/firmware"
[ ! -d "$BOOT_DIR" ] && BOOT_DIR="/boot"

# 1. Wipe and partition the NVMe drive as a single ext4 root partition
wipefs -a "$NVME_DEV"
parted -s "$NVME_DEV" mklabel gpt
parted -s "$NVME_DEV" mkpart primary ext4 0% 100%
partprobe "$NVME_DEV"
sleep 2
mkfs.ext4 -F -L rootfs "$NVME_PART"

# 2. Mount NVMe and clone the current root filesystem
mkdir -p /mnt/nvme
mount "$NVME_PART" /mnt/nvme
rsync -axHAWXS --numeric-ids --info=progress2 \
  --exclude='/dev/*' --exclude='/proc/*' --exclude='/sys/*' \
  --exclude='/tmp/*' --exclude='/run/*' --exclude='/mnt/*' \
  --exclude='/media/*' --exclude='/lost+found' / /mnt/nvme/

# 3. Get the new NVMe PARTUUID and update fstab on the NVMe drive
NVME_PARTUUID=$(blkid -s PARTUUID -o value "$NVME_PART")
sed -i "s|PARTUUID=[^ ]*  */  *|PARTUUID=${NVME_PARTUUID}  /  |" /mnt/nvme/etc/fstab

# 4. Create the stage-2 script (runs after reboot once NVMe is root)
cat << 'EOF' > /mnt/nvme/usr/local/sbin/setup-sd-swap.sh
#!/bin/bash
set -e

SD_DEV="/dev/mmcblk0"
SD_SWAP_PART="${SD_DEV}p2"

# Disable default dphys-swapfile so we don't swap to the NVMe drive
systemctl stop dphys-swapfile.service || true
systemctl disable dphys-swapfile.service || true

# Delete old SD root partition (partition 2) and recreate it to fill the SD card
parted -s "$SD_DEV" rm 2
parted -s "$SD_DEV" mkpart primary linux-swap 513MiB 100%
partprobe "$SD_DEV"
sleep 2

# Format as swap, add to fstab, and activate
mkswap -L sd-swap "$SD_SWAP_PART"
SWAP_UUID=$(blkid -s UUID -o value "$SD_SWAP_PART")
echo "UUID=${SWAP_UUID} none swap sw,pri=10 0 0" >> /etc/fstab
swapon -a

# Self-destruct service and script
systemctl disable setup-sd-swap.service
rm -f /etc/systemd/system/setup-sd-swap.service /usr/local/sbin/setup-sd-swap.sh
EOF

chmod +x /mnt/nvme/usr/local/sbin/setup-sd-swap.sh

# 5. Register a one-shot systemd service on the NVMe OS to run stage 2
cat << 'EOF' > /mnt/nvme/etc/systemd/system/setup-sd-swap.service
[Unit]
Description=Convert remaining SD card space to swap
After=local-fs.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/setup-sd-swap.sh

[Install]
WantedBy=multi-user.target
EOF

ln -sf /etc/systemd/system/setup-sd-swap.service /mnt/nvme/etc/systemd/system/multi-user.target.wants/setup-sd-swap.service

umount /mnt/nvme

# 6. Point cmdline.txt to NVMe root and strip the firstrun trigger so it doesn't loop
sed -i "s|root=PARTUUID=[^ ]*|root=PARTUUID=${NVME_PARTUUID}|" "${BOOT_DIR}/cmdline.txt"
sed -i 's| systemd.run=[^ ]*||g; s| systemd.run_success_action=[^ ]*||g; s| systemd.unit=[^ ]*||g' "${BOOT_DIR}/cmdline.txt"

rm -f "${BOOT_DIR}/firstrun.sh"
exit 0
Use code with caution.

Step 2: Inject firstrun.sh into Your Image

You can deploy this using either the Raspberry Pi Imager CLI or by manually modifying a flashed SD card/image:

Option A: Using Raspberry Pi Imager CLI (Recommended)

Flash your base .img directly to the SD card while injecting your script via the --first-run-script flag: [1] (https://www.raspberrypi.com/documentation/computers/imager.html)
bash
rpi-imager --cli --first-run-script /path/to/firstrun.sh /path/to/raspios.img /dev/sdX
Use code with caution.
(Replace /dev/sdX with your SD card reader device on your host computer.)

Option B: Manual Injection into bootfs

If you have already flashed a standard Raspberry Pi OS image (or mounted a custom .img loop device): [1] (https://opensource.com/article/21/7/custom-raspberry-pi-image)
1. Copy the script: Place firstrun.sh into the root of the FAT32 bootfs partition and ensure it is executable (chmod +x). [1] (https://github.com/RPi-Distro/pi-gen/issues/749)
2. Prevent default SD expansion: Open cmdline.txt on bootfs and remove init=/usr/lib/raspberrypi-sys-mods/firstboot (or init_resize.sh) if present. If the default resizer runs first, it will expand mmcblk0p2 across the whole SD card, making the rsync step take longer before it gets deleted anyway. [1] (https://forums.raspberrypi.com/viewtopic.php?t=348425), [2] (https://raspberrypi.stackexchange.com/questions/79759/how-to-create-a-bootable-image-for-raspberry-pi)
3. Trigger firstrun.sh: Append the following parameters to the end of the single line in cmdline.txt (separated by a space, with no line breaks):text
systemd.run=/boot/firstrun.sh systemd.run_success_action=reboot systemd.unit=kernel-command-line.target
Use code with caution.
(Note: Even on newer Raspberry Pi OS Bookworm/Trixie releases where the mount point is /boot/firmware, the early kernel command line still references /boot/firstrun.sh.) [1] (https://github.com/RPi-Distro/pi-gen/issues/749)

Important Caveats to Watch For

• Wear leveling on SD swap: Running heavy swap on a microSD card will degrade its flash memory faster than normal read-only boot usage. Consider lowering vm.swappiness (e.g., vm.swappiness=10 in /etc/sysctl.conf) so Linux only touches the SD swap under genuine memory pressure.
• Imager OS Customization: If you use the GUI version of Raspberry Pi Imager and apply username/Wi-Fi/SSH settings, Imager generates its own firstrun.sh and overwrites yours. Either bake your user/SSH settings directly into your custom image beforehand or append them to the top of the firstrun.sh script above.
To make sure the device paths and image build fit your exact setup, let me know:
• How your NVMe drive is connected to the Pi 4 (USB enclosure vs. Compute Module 4 PCIe board)
• Whether you want to bake this into a reusable .img file or just inject it at flash time
I can adjust the block device paths or give you the loop-mount commands to patch the .img directly.
