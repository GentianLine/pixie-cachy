#!/bin/bash
set -euo pipefail
# Full CachyOS install on the PXE-booted target.
# Called by the agent over SSH. Usage: provision.sh /dev/nvme0n1 [hostname]
DISK="${1:?Usage: provision.sh /dev/sdX [hostname]}"
HN="${2:-$(cat /proc/cmdline | grep -oP 'cachy_pixie\.host=\K[^ ]+' || echo cachyos)}"
MNT=/mnt

echo "=== Provisioning: disk=$DISK host=$HN ==="

# [1/7] Partition (UEFI or BIOS)
echo "[1/7] Partitioning $DISK..."
if [[ -s /sys/firmware/efi/fw_platform_size ]]; then UEFI=1; else UEFI=0; fi
if command -v sgdisk >/dev/null 2>&1; then
    sgdisk --zap-all "$DISK" 2>/dev/null || true
    if [[ $UEFI -eq 1 ]]; then
        sgdisk -n 1:1:+100M -t 1:ef00 -c 1:EFI "$DISK"
        sgdisk -n 2:0:0 -t 2:8300 -c 2:BTRFS "$DISK"
    else
        sgdisk -n 1:1:+500M -t 1:8300 -c 1:BOOT "$DISK"
        sgdisk -n 2:0:0 -t 2:8300 -c 2:BTRFS "$DISK"
    fi
else
    # sfdisk fallback (gptfdisk not in initrd)
    if [[ $UEFI -eq 1 ]]; then
        printf 'label: gpt\nname=EFI,size=+100M,type=ef00\nname=BTRFS,size=-,type=8300\n' | sfdisk "$DISK"
    else
        printf 'label: gpt\nname=BOOT,size=+500M,type=8300\nname=BTRFS,size=-,type=8300\n' | sfdisk "$DISK"
    fi
fi
if [[ $UEFI -eq 1 ]]; then EFI_P="${DISK}1"; BTR_P="${DISK}2"; else EFI_P=""; BTR_P="${DISK}2"; fi

# [2/7] btrfs + standard CachyOS subvolume layout
echo "[2/7] Creating btrfs subvolumes..."
mkfs.btrfs -L cachyos "$BTR_P"
mount "$BTR_P" $MNT
for sv in @ @home @root @srv @cache @log @tmp; do
    btrfs subvolume create "$MNT/$sv"
done
umount $MNT
mount -o compress=zstd,noatime,subvol=@ "$BTR_P" $MNT
mkdir -p "$MNT"/{home,root,srv,var/{cache,log,tmp},boot}
mount -o subvol=@home  "$BTR_P" "$MNT/home"
mount -o subvol=@root  "$BTR_P" "$MNT/root"
mount -o subvol=@srv   "$BTR_P" "$MNT/srv"
mount -o subvol=@cache "$BTR_P" "$MNT/var/cache"
mount -o subvol=@log   "$BTR_P" "$MNT/var/log"
mount -o subvol=@tmp   "$BTR_P" "$MNT/var/tmp"
if [[ -n "$EFI_P" ]]; then
    mkfs.fat -F 32 "$EFI_P"
    mkdir -p "$MNT/boot/efi" && mount "$EFI_P" "$MNT/boot/efi"
else
    mkfs.ext4 -L BOOT "${DISK}1" && mount "${DISK}1" "$MNT/boot"
fi

# [3/7] Pacstrap with CachyOS + Arch repos
echo "[3/7] pacstrap (5-15 min)..."
cat > /etc/pacman.conf << 'PAC_CONF'
[options]
SigLevel = Never
[core]
Include = /etc/pacman.d/mirrorlist
[extra]
Include = /etc/pacman.d/mirrorlist
[community]
Include = /etc/pacman.d/mirrorlist
[cachyos]
Server = https://mirror.cachyos.org/repo/$repo/os/$arch
PAC_CONF
echo "Server = https://geo.mirror.pkgbuild.com/$repo/os/$arch" > /etc/pacman.d/mirrorlist

pacstrap -K "$MNT" base base-devel linux linux-firmware btrfs-progs \
    openssh snapper grub grub-btrfs-support git curl wget zstd xz \
    sudo vim nano htop btop eza fd ripgrep fzf zsh \
    systemd-networkd systemd-resolved ufw

# [4/7] fstab
echo "[4/7] Writing fstab..."
genfstab -U "$MNT" > "$MNT/etc/fstab"
echo "tmpfs /tmp tmpfs defaults,noatime,mode=1777 0 0" >> "$MNT/etc/fstab"

# [5/7] Chroot configuration (hostname, network, key-only sshd, firewall)
echo "[5/7] Configuring in chroot..."
arch-chroot "$MNT" /usr/local/bin/post-install.sh "$HN"

# [6/7] Bootloader with snapshot support
echo "[6/7] Installing bootloader..."
if [[ -n "$EFI_P" ]]; then
    arch-chroot "$MNT" grub-install --target=x86_64-efi \
        --efi-directory=/boot/efi --bootloader-id=cachyos
else
    arch-chroot "$MNT" grub-install --target=i386-pc -p /boot "${DISK}"
fi
arch-chroot "$MNT" grub-mkconfig -o /boot/grub/grub.cfg

# [7/7] Snapper config tuned for AI-managed system + initial snapshot
echo "[7/7] Setting up snapper..."
arch-chroot "$MNT" bash -c '
cat > /etc/snapper/configs/root << SNAPPER_CFG
SUBVOLUME="/"
FSTYPE="btrfs"
SPACE_LIMIT="0.5"
FREE_LIMIT="0.2"
NUMBER_CLEANUP="yes"
NUMBER_MIN_AGE="3600"
NUMBER_LIMIT="20"
NUMBER_LIMIT_IMPORTANT="5"
TIMELINE_CREATE="no"
EMPTY_PRE_POST_CLEANUP="yes"
EMPTY_PRE_POST_MIN_AGE="3600"
SNAPPER_CFG
systemctl enable snapper-cleanup.timer
snapper --no-dbus create -d "fresh-install-$(date)"
'

# [usb] USB mode only: persist the local-agent capability onto the new
# system so it can keep managing itself after reboot (no-op in PXE mode —
# /run/pixie/pixie.conf exists only when booted from the USB ISO).
if [[ -f /run/pixie/pixie.conf ]]; then
    echo "[usb] Persisting pixie agent onto new system..."
    mkdir -p "$MNT/usr/local/bin" "$MNT/etc/pixie"
    cp /usr/local/bin/local-agent.sh "$MNT/usr/local/bin/local-agent.sh"
    chmod +x "$MNT/usr/local/bin/local-agent.sh"
    cp /run/pixie/pixie.conf "$MNT/etc/pixie/pixie.conf"
    arch-chroot "$MNT" pacman -S --noconfirm jq >/dev/null 2>&1 || \
        echo "  (warning: could not install jq on new system; local agent needs it)"
    cat > "$MNT/etc/systemd/system/pixie-agent.service" << 'SVC'
[Unit]
Description=pixie-cachy local LLM agent
After=network-online.target sshd.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/local-agent.sh
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
SVC
fi

umount -R "$MNT"
sync
echo "=== Install complete. Rebooting into installed system ==="
reboot -f
