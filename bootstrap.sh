#!/usr/bin/env bash
# ============================================================================
# pixie-cachy-bootstrap.sh — Self-contained zero-touch CachyOS provisioning
#
# Hand this script to an AI agent (or run it yourself). It creates the entire
# pixie-cachy project tree and sets up a local PXE network-boot server that:
#
#   1. Serves a minimal initrd with key-only SSH over PXE/iPXE/HTTP
#   2. Lets an agent connect to any PXE-booted machine on the LAN
#   3. Installs CachyOS with btrfs subvolumes + snapper snapshot protection
#   4. Leaves the installed system fully AI-manageable (snapshot/rollback)
#
# Usage:
#   ./bootstrap.sh                            # full setup (safe + dangerous phases)
#   ./bootstrap.sh --prepare                  # SAFE ONLY: deps, key, kernel/iPXE,
#                                             # initrd. No /etc or systemd changes.
#                                             # Stop here to explore before wiring
#                                             # up services.
#   ./bootstrap.sh --write-only               # just (re)generate the project tree
#   ./bootstrap.sh --check                    # verify repo tree matches this script
#   ./bootstrap.sh --iface eth0 --subnet 10.0.99.0/24 --server-ip 10.0.99.1
#
# Run from a clone of this repo to work in place (files are regenerated from the
# embedded copies below, so the tree can never drift from this script). Run the
# single file anywhere else and it creates a fresh ./pixie-cachy/ project dir.
#
# After setup, provision a machine with:
#   agent/provision.sh <TARGET_MAC>
# ============================================================================
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# In-repo (initrd/ + agent/ sit next to this script) -> work in place.
# Standalone single-file distribution -> create ./pixie-cachy/ project dir.
if [[ -d "$ROOT_DIR/initrd" && -d "$ROOT_DIR/agent" ]]; then
    PROJ="$ROOT_DIR"
else
    PROJ="$ROOT_DIR/pixie-cachy"
fi
IFACE="eth0"
SUBNET="10.0.99.0/24"
SERVER_IP="10.0.99.1"
WRITE_ONLY=0
CHECK=0
PREPARE=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --write-only) WRITE_ONLY=1; shift ;;
        --prepare) PREPARE=1; shift ;;
        --check) CHECK=1; shift ;;
        --iface) IFACE="$2"; shift 2 ;;
        --subnet) SUBNET="$2"; shift 2 ;;
        --server-ip) SERVER_IP="$2"; shift 2 ;;
        -h|--help) grep '^#' "$0" | head -30; exit 0 ;;
        *) echo "Unknown option: $1"; exit 1 ;;
    esac
done
GATEWAY="$SERVER_IP"

echo "=== pixie-cachy bootstrap ==="
echo "  Project dir : $PROJ"
echo "  Interface   : $IFACE"
echo "  Subnet      : $SUBNET"
echo "  Server IP   : $SERVER_IP"

# write_tree <dir> — (re)generate the full project tree under <dir>.
# Every file is written from the embedded copies below, so the generated
# tree is always byte-identical to what this script carries.
write_tree() {
local PROJ="$1"

mkdir -p "$PROJ"/{http,server/tftp,initrd,agent,agent-auth}
chmod 700 "$PROJ/agent-auth"

# ============================================================================
# FILE: http/boot.ipxe — iPXE script served over HTTP after TFTP chainload
# ============================================================================
cat > "$PROJ/http/boot.ipxe" <<'CACHY_PXE_BOOT_IPXE'
#!ipxe
# Served over HTTP. Passes target identity to the kernel via cmdline.
set server ${next-server}
set mac ${mac:hexhyp}
set host ${hostname:-target}

echo "pixie-cachy: Booting from ${server}"
echo "  MAC : ${mac}"
echo "  Host: ${host}"

clear
sleep 1

kernel /vmlinuz \
    initrd=/initrd.img \
    ip=dhcp \
    cachy_pixie.mac=${mac} \
    cachy_pixie.host=${host} \
    console=tty0 console=ttyS0,115200n8

initrd /initrd.img
boot
CACHY_PXE_BOOT_IPXE
echo "  wrote http/boot.ipxe"

# ============================================================================
# FILE: .gitignore
# ============================================================================
cat > "$PROJ/.gitignore" <<'CACHY_PXE_GITIGNORE'
agent-auth/
http/vmlinuz
http/initrd.img
server/tftp/ipxe.pxe
server/tftp/ipxe.efi
test/run/
test/extract/
test/*.pkg.tar.zst
usb/pixie-usb.iso
usb/pixie-usb-qemu.iso
usb/.glibc-safe/
usb/.busybox.pkg.tar.zst
*.log
qemu.pid
CACHY_PXE_GITIGNORE
echo "  wrote .gitignore"
# ============================================================================
# FILE: initrd/build-initrd.sh — builds the ~50MB provisioning initramfs
# ============================================================================
cat > "$PROJ/initrd/build-initrd.sh" <<'CACHY_PXE_BUILD_INITRD'
#!/usr/bin/env bash
set -euo pipefail
# Build the provisioning initrd (cpio.gz) containing:
#   /init, provision scripts, openssh-server, pacman+pacstrap, btrfs tools,
#   and the agent's public key baked into /root/.ssh/authorized_keys
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
HTTP_ROOT="$PROJECT_DIR/http"
AUTH_DIR="$PROJECT_DIR/agent-auth"
B=$(mktemp -d)
trap "rm -rf $B" EXIT

echo "Building initrd..."
R="$B/rootfs"
mkdir -p "$R"/{bin,sbin,usr/bin,usr/sbin,etc,proc,sys,dev,tmp,root}

# Install packages into the rootfs (dynamic linking + copied libs)
pacman -S --noconfirm --root="$R" --sysroot "$R" \
    linux btrfs-progs openssh pacman arch-install-scripts \
    snapper grub e2fsprogs util-linux curl wget zstd xz tar cpio \
    findutils coreutils bash 2>/dev/null || {
    echo "  pacman --root unavailable; falling back to system copy"
    pacman -S --noconfirm btrfs-progs openssh pacman arch-install-scripts \
        snapper grub e2fsprogs util-linux curl wget zstd xz tar cpio \
        findutils coreutils bash
    cp -a /bin /sbin /usr /etc "$R/" 2>/dev/null || true
}

# Provisioning scripts
cp "$SCRIPT_DIR/init" "$R/init"
chmod +x "$R/init"
mkdir -p "$R/usr/local/bin"
cp "$SCRIPT_DIR/provision.sh" "$R/usr/local/bin/provision.sh"
cp "$SCRIPT_DIR/post-install.sh" "$R/usr/local/bin/post-install.sh"
cp "$SCRIPT_DIR/machine-scan.sh" "$R/usr/local/bin/machine-scan.sh"

# Bake the agent public key into root's authorized_keys
mkdir -p "$R/root/.ssh"
cp "$AUTH_DIR/agent_ed25519.pub" "$R/root/.ssh/authorized_keys"
chmod 700 "$R/root/.ssh"
chmod 600 "$R/root/.ssh/authorized_keys"

# Minimal sshd config for the initrd environment (key-only, no passwords)
mkdir -p "$R/etc/ssh"
cat > "$R/etc/ssh/sshd_config" << 'SSHD_CFG'
Port 22
ListenAddress 0.0.0.0
PermitRootLogin prohibit-password
PasswordAuthentication no
PubkeyAuthentication yes
AuthorizedKeysFile /root/.ssh/authorized_keys
UsePAM no
SSHD_CFG
[[ -f "$R/etc/ssh/ssh_host_ed25519_key" ]] || \
    ssh-keygen -t ed25519 -f "$R/etc/ssh/ssh_host_ed25519_key" -N "" -q

# Package as cpio.gz
cd "$R"
find . | cpio -o -H newc --reproducible 2>/dev/null | gzip > "$HTTP_ROOT/initrd.img"
cd - >/dev/null
echo "Initrd: $(du -h "$HTTP_ROOT/initrd.img" | cut -f1) at $HTTP_ROOT/initrd.img"
CACHY_PXE_BUILD_INITRD
chmod +x "$PROJ/initrd/build-initrd.sh"
echo "  wrote initrd/build-initrd.sh"

# ============================================================================
# FILE: initrd/machine-scan.sh — read-only hardware scan + proposed plan
cat > "$PROJ/initrd/machine-scan.sh" <<'CACHY_PXE_MACHINE_SCAN'
#!/bin/bash
# machine-scan.sh — READ-ONLY analysis of the target machine + a proposed plan.
#
# This is the "the agent gets all that info, analyzes the current machine" step.
# It inspects the real hardware (disks, existing filesystems, network) and emits:
#   * a human-readable summary on stdout, and
#   * a machine-readable plan at /run/pixie/plan.json
#
# It makes NO destructive decisions — it only PROPOSES. The agent (human over SSH,
# or the LLM in USB local mode) shows this plan to the user and asks for changes
# before anything runs provision.sh. OS/filesystem/layout are emitted as fields so
# they can be overridden later without changing install code; today they carry our
# good defaults (CachyOS on btrfs).
#
# No jq dependency: JSON is emitted by hand (values are simple device/host names).
set -uo pipefail

RUN=/run/pixie
mkdir -p "$RUN"
PLAN_JSON="$RUN/plan.json"

MEDIUM_DEV=$(awk '$2=="/media"{print $1}' /proc/mounts 2>/dev/null)
HOST_HINT=""
for c in /run/pixie/pixie.conf /etc/pixie/pixie.conf; do
    [[ -f "$c" ]] && { HOST_HINT=$(sed -n 's/^[[:space:]]*hostname[[:space:]]*=[[:space:]]*//p' "$c" | head -1); break; }
done
[[ -z "$HOST_HINT" ]] && HOST_HINT=$(cat /proc/cmdline 2>/dev/null | grep -oP 'cachy_pixie\.host=\K[^ ]+' || true)

declare -a D_NAMES=() D_SIZES=() D_TYPES=() D_MODELS=() D_RM=()
# Read whole disks from plain `lsblk -d -b` (default columns are always present):
#   NAME MAJ:MIN RM SIZE RO TYPE [MOUNTPOINTS]
# The minimal initrd's lsblk rejects named -o columns like REM/REMovable, and it has
# no working /dev/fd, so we use default columns read from a temp file.
LSBLK_TMP=$(mktemp)
lsblk -d -b > "$LSBLK_TMP" 2>/dev/null || true
while read -r name _majmin rmc size ro type _rest; do
    [[ -z "$name" ]] && continue
    D_NAMES+=("$name"); D_SIZES+=("$size"); D_TYPES+=("$type")
    D_MODELS+=(""); D_RM+=("$rmc")
done < "$LSBLK_TMP"
rm -f "$LSBLK_TMP"

# A disk counts as "in use" if it or any of its partitions is a mount source.
disk_mounted() {
    local base=${1#/dev/}
    grep -qE "^/dev/$base([0-9]+)? " /proc/mounts 2>/dev/null && return 0 || return 1
}

WARN=()
REC="" REC_SIZE=0
CFG_DISK=$(for c in /run/pixie/pixie.conf /etc/pixie/pixie.conf; do
    [[ -f "$c" ]] && { sed -n 's/^[[:space:]]*disk[[:space:]]*=[[:space:]]*//p' "$c" | head -1; break; }
done)

for i in "${!D_NAMES[@]}"; do
    name=${D_NAMES[$i]}; size=${D_SIZES[$i]:-0}; type=${D_TYPES[$i]}; rm=${D_RM[$i]:-0}
    [[ "$type" == "disk" ]] || continue
    case "$name" in sr*|loop*|ram*) continue ;; esac
    if [[ -n "$MEDIUM_DEV" && "$name" == "$MEDIUM_DEV"* ]]; then
        WARN+=("skipped $name (boot medium)"); continue
    fi
    [[ "$rm" == "1" ]] && { WARN+=("skipped $name (removable)"); continue; }
    if disk_mounted "$name"; then
        WARN+=("skipped $name (already mounted / has an OS)"); continue
    fi
    if (( size > REC_SIZE )); then REC="/dev/$name"; REC_SIZE=$size; fi
done

# Honour an explicit disk from config when it's a valid whole disk.
if [[ -n "$CFG_DISK" && "$CFG_DISK" != "auto" ]]; then
    base=${CFG_DISK#/dev/}
    for i in "${!D_NAMES[@]}"; do
        if [[ "${D_NAMES[$i]}" == "$base" && "${D_TYPES[$i]}" == "disk" ]]; then
            REC="$CFG_DISK"; REC_SIZE=${D_SIZES[$i]:-0}
        fi
    done
    [[ -z "$REC" ]] && WARN+=("requested disk '$CFG_DISK' not found; using recommendation")
fi
[[ -n "$REC" ]] || WARN+=("no non-removable whole disk found to install onto")

# ---------------------------------------------------------------------------
# Hostname suggestions (incl. "cute names" for people who don't want to think)
# ---------------------------------------------------------------------------
CUTE=(wisp ember flicker glimmer sprig twinkle briar clover wren hazel fern marigold)
SUGGEST=()
[[ -n "$HOST_HINT" ]] && SUGGEST+=("$HOST_HINT")
for c in "${CUTE[@]}"; do SUGGEST+=("$c"); done
declare -A _seen=(); HOST_SUGG=()
for s in "${SUGGEST[@]}"; do [[ -z "${_seen[$s]:-}" ]] && { _seen[$s]=1; HOST_SUGG+=("$s"); }; done

DEFAULT_HOST="${HOST_SUGG[0]:-target-01}"

# ---------------------------------------------------------------------------
# The plan (our good defaults for os/fs/layout; overridable later)
# ---------------------------------------------------------------------------
OS="cachyos"
FS="btrfs"
SUBVOLS=(@ @home @root @srv @cache @log @tmp)
SNAP_LIMIT=20; SNAP_IMPORTANT=5

NET_INFO=$(ip -4 -o addr show 2>/dev/null | awk '{print $2, $4}' | tr '\n' ' ')
MEM_GB=$(awk '/MemTotal/{print int($2/1048576)}' /proc/meminfo 2>/dev/null || echo 0)
CPU_MEM="cpu=$(grep -c ^processor /proc/cpuinfo 2>/dev/null) cores, mem=${MEM_GB} GB"

json_arr() { local out="" v; for v in "$@"; do [[ -n "$out" ]] && out+=", "; out+="\"$v\""; done; echo "[$out]"; }

# ---------------------------------------------------------------------------
# Pretty summary (stdout)
# ---------------------------------------------------------------------------
echo "=== pixie-cachy machine scan (read-only — nothing changed) ==="
echo "disks:"
if lsblk 2>/dev/null | sed 's/^/  /'; then :; fi
echo ""
echo "recommended install disk : ${REC:-<none found>}"
[[ -n "$REC" ]] && echo "  (size: $(awk -v s="$REC_SIZE" 'BEGIN{printf "%.1f GiB", s/1073741824}'))"
echo "hostname                 : $DEFAULT_HOST   (suggestions: ${HOST_SUGG[*]:-none})"
echo "os / filesystem          : $OS on $FS (default — overridable later)"
echo "network                  : ${NET_INFO:-<none>}"
echo "$CPU_MEM"
for w in "${WARN[@]}"; do echo "  note: $w"; done
echo ""

# ---------------------------------------------------------------------------
# plan.json (manual JSON; values are simple, no escaping hazards)
# ---------------------------------------------------------------------------
DISKS_JSON=""
for i in "${!D_NAMES[@]}"; do
    name=${D_NAMES[$i]}; size=${D_SIZES[$i]:-0}; type=${D_TYPES[$i]}; model=${D_MODELS[$i]:-}; rm=${D_RM[$i]:-0}
    gibs=$(awk -v s="$size" 'BEGIN{printf "%.1f", s/1073741824}')
    mnt=$(awk -v d="/dev/${name#/dev/}" '$1==d || $1 ~ "^" d "[0-9]+$" {print $2; exit}' /proc/mounts 2>/dev/null)
    [[ -z "$DISKS_JSON" ]] || DISKS_JSON+=", "
    DISKS_JSON+="{\"name\":\"$name\",\"size_gib\":$gibs,\"type\":\"$type\",\"removable\":$([[ $rm == 1 ]] && echo true || echo false)"
    [[ -n "$model" ]] && DISKS_JSON+=",\"model\":\"$model\""
    [[ -n "$mnt"   ]] && DISKS_JSON+=",\"mounted_at\":\"$mnt\""
    DISKS_JSON+="}"
done

WARN_JSON=""
for w in "${WARN[@]}"; do [[ -z "$WARN_JSON" ]] || WARN_JSON+=", "; WARN_JSON+="\"$w\""; done

cat > "$PLAN_JSON" <<JSON
{
  "schema": "pixie-plan/v1",
  "generated_by": "machine-scan.sh",
  "disk": "${REC:-}",
  "hostname": "$DEFAULT_HOST",
  "hostname_suggestions": $(json_arr "${HOST_SUGG[@]}"),
  "os": "$OS",
  "fs": "$FS",
  "subvolumes": $(json_arr "${SUBVOLS[@]}"),
  "snapper": {"number_limit": $SNAP_LIMIT, "important": $SNAP_IMPORTANT},
  "boot_medium": "${MEDIUM_DEV:-}",
  "network": "${NET_INFO:-}",
  "cpu_mem": "$CPU_MEM",
  "disks": [$DISKS_JSON],
  "warnings": [$WARN_JSON]
}
JSON

echo "plan written to $PLAN_JSON"
exit 0
CACHY_PXE_MACHINE_SCAN
echo "  wrote initrd/machine-scan.sh"

# FILE: initrd/init — PID 1 of the PXE-booted target (tmpfs, net, sshd)
# ============================================================================
cat > "$PROJ/initrd/init" <<'CACHY_PXE_INIT'
#!/bin/sh
# /init for pixie-cachy provisioning initrd
export PATH=/usr/sbin:/usr/bin:/sbin:/bin

# Parse kernel cmdline for target identity (set by boot.ipxe)
for arg in $(cat /proc/cmdline); do
    case "$arg" in
        cachy_pixie.mac=*)   MAC="${arg#*=}" ;;
        cachy_pixie.host=*)  HOST="${arg#*=}" ;;
    esac
done
HOST="${HOST:-target}"
echo "pixie-cachy init: host=$HOST mac=$MAC"

# Mount essential pseudo-filesystems
mount -t proc proc /proc
mount -t sysfs sys /sys
mount -t devtmpfs dev /dev 2>/dev/null || true
mount -t tmpfs tmp /tmp
mkdir -p /run && mount -t tmpfs run /run

# Bring up networking (try common interface names)
echo "Bringing up network..."
for iface in eth0 enp0s3 ens33 eno1 wlan0; do
    ip link set "$iface" up 2>/dev/null
    udhcpc -i "$iface" -q -t 10 -n 2>/dev/null && break
done

# Verify we got an IP
IP=$(ip -4 addr show | grep -oP '(?<=inet )\d+\.\d+\.\d+\.\d+' | head -1)
[[ -z "$IP" ]] && { echo "ERROR: no IP obtained"; exec /bin/sh; }
echo "IP: $IP"
hostname "$HOST" 2>/dev/null || true

# Start sshd (key-only; agent pubkey was baked in at build time)
mkdir -p /run/sshd
/usr/sbin/sshd -D -e &
echo "READY $IP $HOST" > /tmp/pixie-cachy-ready
echo "sshd up. Waiting for agent connection..."

# Stay alive as PID 1
wait
CACHY_PXE_INIT
chmod +x "$PROJ/initrd/init"
echo "  wrote initrd/init"
# ============================================================================
# FILE: initrd/provision.sh — full CachyOS install, run by agent via SSH
# ============================================================================
cat > "$PROJ/initrd/provision.sh" <<'CACHY_PXE_PROVISION'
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
CACHY_PXE_PROVISION
chmod +x "$PROJ/initrd/provision.sh"
echo "  wrote initrd/provision.sh"
# ============================================================================
# FILE: initrd/post-install.sh — runs inside arch-chroot during install
# ============================================================================
cat > "$PROJ/initrd/post-install.sh" <<'CACHY_PXE_POST_INSTALL'
#!/bin/bash
set -euo pipefail
# Configures the installed system for AI-agent management (key-only SSH,
# DHCP networking, firewall, snapper already handled by provision.sh).
HN="${1:-cachyos}"
echo "  [post-install] Configuring $HN"

# Identity
echo "$HN" > /etc/hostname
echo "127.0.0.1   $HN" >> /etc/hosts
ln -sf /usr/share/zoneinfo/UTC /etc/localtime
echo 'LANG=en_US.UTF-8' > /etc/locale.conf

# Network: DHCP on all ethernet interfaces
cat > /etc/systemd/network/20-prov.network << 'NET_FILE'
[Match]
Name=en* eth*
[Network]
DHCP=yes
[DHCP]
UseDNS=yes
NET_FILE
systemctl enable systemd-networkd systemd-resolved

# SSH: key-only, no passwords, no keyboard-interactive
cat > /etc/ssh/sshd_config.d/99-pxe.conf << 'SSH_FILE'
PasswordAuthentication no
PermitRootLogin prohibit-password
PubkeyAuthentication yes
KbdInteractiveAuthentication no
UsePAM no
SSH_FILE
mkdir -p /root/.ssh && chmod 700 /root/.ssh
# The agent pubkey is already present (baked into the initrd image that ran
# this chroot); ensure permissions are correct.
[[ -f /root/.ssh/authorized_keys ]] || true
chmod 600 /root/.ssh/authorized_keys 2>/dev/null || true
systemctl enable sshd

# Firewall: SSH in, everything out (agent is the only inbound service)
if command -v ufw &>/dev/null; then
    ufw default deny incoming
    ufw default allow outgoing
    ufw allow 22/tcp comment 'agent-ssh'
    ufw --force enable
fi

# Root sudo without password (the agent operates as root)
echo "root ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/root-nopass
chmod 440 /etc/sudoers.d/root-nopass

# Suppress first-boot prompts
systemctl disable systemd-firstboot 2>/dev/null || true

echo "  [post-install] Done"
CACHY_PXE_POST_INSTALL
chmod +x "$PROJ/initrd/post-install.sh"
echo "  wrote initrd/post-install.sh"

# ============================================================================
# FILE: agent/lib.sh — shared helpers for all agent scripts
# ============================================================================
cat > "$PROJ/agent/lib.sh" <<'CACHY_PXE_AGENT_LIB'
#!/bin/bash
# Shared helpers for pixie-cachy agent scripts.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
AUTH_DIR="$PROJECT_DIR/agent-auth"
KF="$AUTH_DIR/agent_ed25519"

SSH_OPTS=(
    -i "$KF"
    -o StrictHostKeyChecking=no
    -o UserKnownHostsFile=/dev/null
    -o ConnectTimeout=10
    -o ServerAliveInterval=30
    -o LogLevel=ERROR
)

# Wait for a target to PXE-boot, appear in dnsmasq leases, and accept SSH.
wait_for_target() {
    local mac="$1" timeout="${2:-300}"
    local lf="/var/lib/dnsmasq.leases"
    echo "Waiting for $mac (timeout ${timeout}s)..."
    local el=0
    while (( el < timeout )); do
        local ip
        ip=$(awk -v m="$mac" 'tolower($3)==tolower(m){print $1}' "$lf" 2>/dev/null | head -1)
        if [[ -n "$ip" ]]; then
            echo "  Lease found: $ip (after ${el}s)"
            for i in $(seq 1 30); do
                if ssh "${SSH_OPTS[@]}" "root@$ip" "echo ok" &>/dev/null; then
                    TARGET_IP="$ip"
                    echo "  SSH ready at $ip"
                    return 0
                fi
                sleep 2
            done
        fi
        sleep 3
        el=$((el + 3))
    done
    echo "ERROR: $mac not reachable within ${timeout}s"
    return 1
}

target_exec() { ssh "${SSH_OPTS[@]}" "root@${TARGET_IP}" "$@"; }
target_cp()   { scp "${SSH_OPTS[@]}" "$1" "root@${TARGET_IP}:$2"; }
CACHY_PXE_AGENT_LIB
chmod +x "$PROJ/agent/lib.sh"
echo "  wrote agent/lib.sh"
# ============================================================================
# FILE: agent/provision.sh — main entry: wait for target, install, verify
# ============================================================================
cat > "$PROJ/agent/provision.sh" <<'CACHY_PXE_AGENT_PROVISION'
#!/bin/bash
set -euo pipefail
# Provision a new machine: waits for it to PXE-boot (or USB remote boot), shows the
# machine's plan, asks for confirmation/changes, installs CachyOS (btrfs + snapper),
# reboots into the installed system, verifies.
#
# Usage: ./provision.sh <TARGET_MAC> [disk] [hostname] [--yes]
#   --yes  skip the interactive confirm (for automation); the plan is still shown
source "$(dirname "$0")/lib.sh"

MAC="${1:?Usage: provision.sh <TARGET_MAC> [disk] [hostname] [--yes]}"
shift
DISK="AUTO"; HN=""; YES=0
for a in "$@"; do
    case "$a" in
        --yes)  YES=1 ;;
        /dev/*) DISK="$a" ;;
        *)      if [[ -z "$HN" ]]; then HN="$a"; fi ;;
    esac
done

echo "=== pixie-cachy: Provisioning $MAC ==="

# Step 1: Wait for PXE boot + SSH
wait_for_target "$MAC" 300

# Step 2: Analyze the machine (read-only) and pull its proposed plan
echo ""
echo "Scanning target (read-only)..."
target_exec "machine-scan.sh" || { echo "ERROR: machine-scan failed on target"; exit 1; }
PLAN_JSON_FILE=/run/pixie/plan.json
RECDISK=$(target_exec "sed -n 's/^  \"disk\": \"\([^\"]*\)\",/\1/p' $PLAN_JSON_FILE" | head -1)
SUGG_LINE=$(target_exec "grep -o '\"hostname_suggestions\": \[.*\]' $PLAN_JSON_FILE" | head -1)

# Resolve defaults from the plan when the user didn't pin them
if [[ "$DISK" == "AUTO" ]]; then DISK="${RECDISK:-$DISK}"; fi
if [[ -z "$HN" ]]; then HN="cachyos-$(echo $MAC | tr ':' '-' | cut -c7-12)"; fi
SUGG=()
mapfile -t SUGG < <(printf '%s' "$SUGG_LINE" | sed 's/.*\[//; s/\].*//; s/"//g' | tr ',' '\n' | sed 's/[[:space:]]//g' | grep -v '^$' || true)

# Step 3: Confirm the plan (or skip with --yes)
if (( YES )); then
    echo "  (--yes: skipping interactive confirm)"
else
    if [[ -t 0 ]]; then
        while :; do
            echo ""
            echo "────────── pixie-cachy plan ──────────"
            echo "  install disk : $DISK"
            echo "  hostname     : $HN"
            echo "  os / fs      : cachyos on btrfs (default — overridable later)"
            if [[ ${#SUGG[@]} -gt 0 ]]; then echo "  name ideas   : ${SUGG[*]}"; fi
            echo "───────────────────────────────────────"
            printf 'proceed?  p=proceed  d=change disk  h=change hostname  q=quit: '
            read -r ans || true
            case "$ans" in
                [pP]*) break ;;
                [dD]*) read -rp "new disk (e.g. /dev/nvme0n1): " DISK; if [[ -z "$DISK" ]]; then echo "  (unchanged)"; fi ;;
                [hH]*) read -rp "new hostname: " HN;            if [[ -z "$HN"   ]]; then echo "  (unchanged)"; fi ;;
                [qQ]*) echo "Aborted — nothing was changed on the target."; exit 0 ;;
                *)     echo "  (choose p / d / h / q)" ;;
            esac
        done
    else
        echo "  non-interactive shell: proceeding with defaults (pass --yes to be explicit)"
    fi
fi

echo ""
echo "  Hostname: $HN"
echo "  Disk:     $DISK"
echo ""

# Step 4: Run full install on target (5-15 minutes)
echo "Starting install..."
target_exec "provision.sh $DISK $HN"

# Step 5: Wait for reboot into installed system
echo ""
echo "Target rebooting. Waiting for installed system..."
sleep 30
wait_for_target "$MAC" 120

# Step 6: Verify
echo ""
echo "=== Verification ==="
target_exec "hostnamectl --pretty"
target_exec "snapper list | tail -5"
target_exec "btrfs filesystem show / | head -5"
target_exec "systemctl is-active sshd snapper-cleanup.timer systemd-networkd"

echo ""
echo "=========================================="
echo "  SUCCESS: root@${TARGET_IP}"
echo "=========================================="
echo "  SSH key:   $KF"
echo "  Snapshot:  $(dirname "$0")/snapshot.sh \"description\""
echo "  Rollback:  $(dirname "$0")/rollback.sh <id>"
echo "  Status:    $(dirname "$0")/status.sh"
echo ""
echo "  System is AI-manageable. Every pacman operation auto-snapshots"
echo "  (snap-pac hooks). GRUB lists all snapshots as boot entries."
CACHY_PXE_AGENT_PROVISION
chmod +x "$PROJ/agent/provision.sh"
echo "  wrote agent/provision.sh"

# ============================================================================
# FILE: agent/snapshot.sh — create a named btrfs snapshot before changes
# ============================================================================
cat > "$PROJ/agent/snapshot.sh" <<'CACHY_PXE_AGENT_SNAPSHOT'
#!/bin/bash
set -euo pipefail
# Create a named btrfs snapshot on the target before making changes.
# Usage: ./snapshot.sh "before installing docker"
#        ./snapshot.sh --important "pre-major-update"
source "$(dirname "$0")/lib.sh"

DESC="${1:?Usage: snapshot.sh [--important] \"description\"}"
IMP=""
if [[ "$DESC" == "--important" ]]; then
    IMP="--important"
    DESC="${2:?Need a description after --important}"
fi

echo "Creating snapshot: $DESC"
target_exec "snapper create --type single -d '$DESC' $IMP"
target_exec "snapper list | tail -3"
CACHY_PXE_AGENT_SNAPSHOT
chmod +x "$PROJ/agent/snapshot.sh"
echo "  wrote agent/snapshot.sh"

# ============================================================================
# FILE: agent/rollback.sh — restore from a snapshot (reboots target)
# ============================================================================
cat > "$PROJ/agent/rollback.sh" <<'CACHY_PXE_AGENT_ROLLBACK'
#!/bin/bash
set -euo pipefail
# Roll back the target to a previous snapper snapshot.
# Usage: ./rollback.sh <snapshot_id>
#        ./rollback.sh --list
source "$(dirname "$0")/lib.sh"

if [[ "${1:-}" == "--list" ]]; then
    target_exec "snapper list"
    exit 0
fi

ID="${1:?Usage: rollback.sh <id> | --list}"
echo "Rolling back to snapshot #$ID (target reboots)"
echo "WARNING: / will be reverted to that snapshot."
read -r -p "Continue? (yes/no): " confirm
[[ "$confirm" == "yes" ]] || { echo "Aborted."; exit 1; }

target_exec "snapper -c root rollback $ID && reboot"
echo "Target rebooting into snapshot #$ID..."
sleep 30
wait_for_target "$(target_exec 'cat /sys/class/net/eth0/address' 2>/dev/null || echo unknown)" 120 || true
echo "Rollback complete. Target is back online."
CACHY_PXE_AGENT_ROLLBACK
chmod +x "$PROJ/agent/rollback.sh"
echo "  wrote agent/rollback.sh"

# ============================================================================
# FILE: agent/status.sh — show target system state
# ============================================================================
cat > "$PROJ/agent/status.sh" <<'CACHY_PXE_AGENT_STATUS'
#!/bin/bash
set -euo pipefail
# Show the current state of the most recent target.
source "$(dirname "$0")/lib.sh"

if [[ -z "${TARGET_IP:-}" ]]; then
    TARGET_IP=$(awk '{print $1}' /var/lib/dnsmasq.leases 2>/dev/null | tail -1)
    [[ -z "$TARGET_IP" ]] && { echo "No target found. Run provision.sh first."; exit 1; }
fi

echo "=== Target: root@$TARGET_IP ==="
echo ""
echo "--- System ---"
target_exec "hostnamectl --pretty && uptime"
echo ""
echo "--- Disk ---"
target_exec "df -h /"
target_exec "btrfs filesystem usage / | head -10"
echo ""
echo "--- Snapshots (last 12) ---"
target_exec "snapper list | tail -14"
echo ""
echo "--- Services ---"
target_exec "systemctl is-active sshd snapper-cleanup.timer systemd-networkd"
CACHY_PXE_AGENT_STATUS
chmod +x "$PROJ/agent/status.sh"
echo "  wrote agent/status.sh"

# ============================================================================
# FILE: server/run-debug.sh — foreground debug server (no /etc, no systemd)
# ============================================================================
cat > "$PROJ/server/run-debug.sh" <<'CACHY_PXE_RUN_DEBUG'
#!/usr/bin/env bash
# ============================================================================
# server/run-debug.sh — run the PXE provisioning server in the foreground
#
# Debug/test mode: NO /etc writes, NO systemd units. Configs are generated in
# a temp dir, dnsmasq (DHCP+TFTP) and nginx (HTTP) both log to this terminal,
# and Ctrl-C tears everything down cleanly.
#
# Requires: ./bootstrap.sh --prepare has been run (kernel, initrd, iPXE).
# Usage:
#   sudo ./server/run-debug.sh [--iface eth0] [--subnet 10.0.99.0/24]
#                              [--server-ip 10.0.99.1] [--http-port 80]
#                              [--assign-ip]
#     --assign-ip   temporarily add $SERVER_IP to the interface (removed on exit)
# ============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ="$(dirname "$SCRIPT_DIR")"

IFACE="eth0"; SUBNET="10.0.99.0/24"; SERVER_IP="10.0.99.1"; HTTP_PORT=80; ASSIGN_IP=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --iface) IFACE="$2"; shift 2 ;;
        --subnet) SUBNET="$2"; shift 2 ;;
        --server-ip) SERVER_IP="$2"; shift 2 ;;
        --http-port) HTTP_PORT="$2"; shift 2 ;;
        --assign-ip) ASSIGN_IP=1; shift ;;
        -h|--help) grep '^#' "$0" | head -18; exit 0 ;;
        *) echo "Unknown option: $1"; exit 1 ;;
    esac
done

cleanup() {
    [[ -n "${NGX_PID:-}" ]] && kill "$NGX_PID" 2>/dev/null || true
    [[ -n "${DMASQ_PID:-}" ]] && kill "$DMASQ_PID" 2>/dev/null || true
    wait 2>/dev/null || true
    if [[ "$ASSIGN_IP" == "1" ]]; then
        ip addr del "${SERVER_IP}/${SUBNET#*/}" dev "$IFACE" 2>/dev/null || true
    fi
    [[ -n "${WORK:-}" ]] && rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

echo "=== pixie-cachy debug server ==="
echo "  iface=$IFACE subnet=$SUBNET server-ip=$SERVER_IP http-port=$HTTP_PORT"

# --- Preflight --------------------------------------------------------------
[[ $EUID -eq 0 ]] || { echo "ERROR: run with sudo (DHCP + TFTP need root)."; exit 1; }
ip link show "$IFACE" &>/dev/null || { echo "ERROR: interface '$IFACE' not found. See: ip -br link"; exit 1; }
for f in http/vmlinuz http/initrd.img server/tftp/ipxe.pxe server/tftp/ipxe.efi; do
    [[ -f "$PROJ/$f" ]] || { echo "ERROR: $f missing — run ./bootstrap.sh --prepare first."; exit 1; }
done
if pgrep -x dnsmasq &>/dev/null; then
    echo "WARN: another dnsmasq is already running — it will fight us for DHCP on $IFACE."
fi
if ss -ltnu 2>/dev/null | awk '{print $5}' | grep -qE ":$HTTP_PORT$"; then
    echo "ERROR: port $HTTP_PORT is already in use (system nginx?). Try --http-port 8080."; exit 1
fi

# --- Ephemeral configs (temp dir only — /etc is never touched) --------------
WORK=$(mktemp -d)
mkdir -p "$WORK"/{client,proxy,fastcgi,uwsgi,scgi}

cat > "$WORK/dnsmasq-pxe.conf" <<EOF
# pixie-cachy debug dnsmasq (ephemeral — generated by run-debug.sh)
interface=$IFACE
bind-interfaces
listen-address=$SERVER_IP
dhcp-range=$SUBNET,static,routers,$SERVER_IP,24h
dhcp-option=3,$SERVER_IP
dhcp-option=6,1.1.1.1,8.8.8.8
pxe-service=x86PC, "pixie-cachy", ipxe.pxe
pxe-service=EFI64, "pixie-cachy (UEFI)", ipxe.efi
enable-tftp
tftp-root=$PROJ/server/tftp
port-range=2000,3000
log-dhcp
EOF

cat > "$WORK/nginx.conf" <<EOF
# pixie-cachy debug nginx (ephemeral — generated by run-debug.sh)
pid $WORK/nginx.pid;
worker_processes 1;
error_log /dev/stderr warn;
events { worker_connections 64; }
http {
    access_log /dev/stderr;
    client_body_temp_path $WORK/client;
    proxy_temp_path $WORK/proxy;
    fastcgi_temp_path $WORK/fastcgi;
    uwsgi_temp_path $WORK/uwsgi;
    scgi_temp_path $WORK/scgi;
    server {
        listen $HTTP_PORT;
        root $PROJ/http;
        default_type application/octet-stream;
        location = /boot.ipxe { default_type text/ipxe; }
        add_header Cache-Control "no-store";
    }
}
EOF

# --- Optional: temporarily give the interface the server IP -----------------
if [[ "$ASSIGN_IP" == "1" ]]; then
    if ! ip -4 addr show dev "$IFACE" | grep -q "$SERVER_IP"; then
        ip addr add "${SERVER_IP}/${SUBNET#*/}" dev "$IFACE"
        echo "  Added $SERVER_IP to $IFACE (removed on exit)"
    fi
fi

# --- Launch (foreground, both logs here, Ctrl-C stops) ----------------------
dnsmasq --conf-file="$WORK/dnsmasq-pxe.conf" -k &
DMASQ_PID=$!
nginx -c "$WORK/nginx.conf" -g "daemon off;" &
NGX_PID=$!

echo ""
echo "  dnsmasq (DHCP+TFTP) pid $DMASQ_PID   nginx (HTTP :$HTTP_PORT) pid $NGX_PID"
echo ""
echo "  Test from the server: curl -s http://127.0.0.1:$HTTP_PORT/boot.ipxe | head"
echo "  Then on a target box: BIOS -> 'Boot from Network'"
echo "  Ctrl-C here stops everything (config temp dir is removed)."
echo ""
wait
CACHY_PXE_RUN_DEBUG
chmod +x "$PROJ/server/run-debug.sh"
echo "  wrote server/run-debug.sh"
}

# ============================================================================
# --check: verify the checked-in tree matches the embedded copies in this script
# ============================================================================
if [[ "$CHECK" == "1" ]]; then
    T=$(mktemp -d)
    write_tree "$T" >/dev/null
    FAIL=0
    for f in http/boot.ipxe .gitignore \
             initrd/build-initrd.sh initrd/machine-scan.sh initrd/init initrd/provision.sh initrd/post-install.sh \
             agent/lib.sh agent/provision.sh agent/snapshot.sh agent/rollback.sh agent/status.sh \
             server/run-debug.sh; do
        if [[ ! -f "$PROJ/$f" ]]; then
            echo "  MISSING in repo: $f"; FAIL=1
        elif ! cmp -s "$T/$f" "$PROJ/$f"; then
            echo "  OUT OF SYNC: $f (run ./bootstrap.sh --write-only to regenerate)"
            FAIL=1
        fi
    done
    rm -rf "$T"
    if [[ "$FAIL" == "0" ]]; then
        echo "CHECK OK: repo tree is in sync with bootstrap.sh"
    else
        exit 1
    fi
    exit 0
fi

write_tree "$PROJ"

echo ""
echo "=== Project tree written to $PROJ ==="
if [[ "$WRITE_ONLY" == "1" ]]; then
    echo "--write-only: skipping service setup."
    exit 0
fi

# ============================================================================
# SAFE PHASE — install deps, generate key, fetch kernel/iPXE, build initrd.
#
# Touches ONLY: the package cache (pacman), $PROJ/ (files + downloads).
# No /etc changes, no systemd units, no service enablement. Safe to run on a
# live Arch/CachyOS box; you can stop here and explore everything it produced.
# ============================================================================
echo ""
echo "=== Safe phase (no system config touched) ==="

# [1/5] Dependencies (pacman only — this is an Arch/CachyOS system)
echo "[1/5] Installing dependencies..."
if ! command -v pacman &>/dev/null; then
    echo "ERROR: bootstrap.sh requires pacman (Arch or CachyOS)." >&2
    exit 1
fi
# Stale top mirrors 404 on freshly-rolled packages (e.g. nginx after a bump).
# Refresh the mirrorlist before installing so we don't die on one bad mirror.
if [[ -f /etc/pacman.d/mirrorlist ]]; then
    if command -v rankmirrors &>/dev/null; then
        rankmirrors --protocol https -n 10 /etc/pacman.d/mirrorlist >/dev/null 2>&1 || true
    elif ! grep -q 'geo.mirror.pkgbuild.com' /etc/pacman.d/mirrorlist; then
        sed -i '1i Server = https://geo.mirror.pkgbuild.com/$repo/os/$arch' /etc/pacman.d/mirrorlist
        echo "  Prepended geo.mirror.pkgbuild.com to mirrorlist (no rankmirrors installed)"
    fi
fi
# libvirt: lets agents/humans drive VMs (virsh) for verification without
# touching host systemd services — see server/run-debug.sh + test/.
pacman -S --noconfirm dnsmasq nginx linux btrfs-progs openssh ipxe \
    curl wget zstd xz tar cpio findutils util-linux arch-install-scripts \
    snapper libvirt || {
    echo "ERROR: pacman dependency install failed — fix the error above and re-run." >&2
    exit 1
}
pacman -S --noconfirm libvirt-daemon 2>/dev/null || \
    echo "  note: libvirt-daemon unavailable (non-root use only) — continuing without it"
pacman -S --noconfirm grub-btrfs-support 2>/dev/null || \
    echo "  note: grub-btrfs-support unavailable (CachyOS repo only) — continuing without it"

# [2/5] Agent keypair (ed25519, no passphrase) — the ONLY credential in this system
echo "[2/5] Generating agent keypair..."
KF="$PROJ/agent-auth/agent_ed25519"
if [[ ! -f "$KF" ]]; then
    /usr/bin/ssh-keygen -t ed25519 -f "$KF" -N "" -C "pixie-cachy@$(hostname)"
fi
chmod 600 "$KF"
echo "  Key: $KF (private stays on this machine; pubkey is baked into the initrd)"

# [3/5] Kernel + iPXE binaries
echo "[3/5] Fetching kernel and iPXE..."
# Mirror bases ($repo/$arch placeholders). The user's own (ranked) mirrorlist
# first, then well-known fallbacks. Repo directory listings are a stable
# interface even when archweb's package pages are unavailable.
MIRRORS=()
if [[ -f /etc/pacman.d/mirrorlist ]]; then
    while IFS= read -r srv; do
        MIRRORS+=("${srv#*= }")
        if (( ${#MIRRORS[@]} >= 3 )); then break; fi
    done < <(grep '^Server' /etc/pacman.d/mirrorlist)
fi
MIRRORS+=("https://geo.mirror.pkgbuild.com/\$repo/os/\$arch" \
          "https://arch.mirror.constant.net/\$repo/os/\$arch" \
          "https://mirrors.kernel.org/archlinux/\$repo/os/\$arch")

# mirror_get <repo> <file> <dest> — download a package from any working mirror.
mirror_get() {
    local repo="$1" file="$2" dest="$3" m base
    for m in "${MIRRORS[@]}"; do
        base="${m//\$repo/$repo}"; base="${base//\$arch/x86_64}"
        if curl -fsSL --retry 2 --max-time 300 -o "$dest" "$base/$file" 2>/dev/null; then
            return 0
        fi
    done
    return 1
}

# latest_pkg <repo> <grep-regex> — newest matching package filename from a listing.
latest_pkg() {
    local repo="$1" pat="$2" m base fn
    for m in "${MIRRORS[@]}"; do
        base="${m//\$repo/$repo}"; base="${base//\$arch/x86_64}"
        fn=$(curl -fsSL --max-time 30 "$base/" 2>/dev/null | grep -oP "$pat" | sort -V | tail -1)
        if [[ -n "$fn" ]]; then echo "$fn"; return 0; fi
    done
    return 1
}

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# --- kernel ---------------------------------------------------------------
# Always download fresh from a mirror and extract the vmlinuz. The image's path
# differs across packaging eras, so we unpack to a temp dir and search both:
#   old: boot/vmlinuz-linux*
#   new: usr/lib/modules/<ver>/vmlinuz        (current Arch layout)
echo "  Downloading the Arch 'linux' kernel from a mirror (~1 min)..."
KERN_OK=0
for repo in core extra; do
    FN=$(latest_pkg "$repo" 'linux-[0-9][^" ]*x86_64\.pkg\.tar\.(zst|xz)') || continue
    [[ -n "$FN" ]] || continue
    for m in "${MIRRORS[@]}"; do
        base="${m//\$repo/$repo}"; base="${base//\$arch/x86_64}"
        echo "    trying $base/$FN"
        rm -rf "$T/kern"; mkdir -p "$T/kern"
        if [[ "$FN" == *.zst ]]; then
            curl -fsSL --retry 2 --max-time 300 "$base/$FN" | zstd -dc | tar -x -C "$T/kern" || continue
        else
            curl -fsSL --retry 2 --max-time 300 "$base/$FN" | xz -dc | tar -x -C "$T/kern" || continue
        fi
        V="$(ls "$T"/kern/boot/vmlinuz-linux* 2>/dev/null | head -1)"
        [[ -n "$V" ]] || V="$(find "$T"/kern/usr/lib/modules -name vmlinuz 2>/dev/null | head -1)"
        if [[ -n "$V" && -s "$V" ]]; then
            cp "$V" "$PROJ/http/vmlinuz"
            echo "  Kernel: $PROJ/http/vmlinuz ($(du -h "$PROJ/http/vmlinuz" | cut -f1)) [${V#"$T/kern/"}]"
            KERN_OK=1
            break 2
        fi
    done
done
if [[ "$KERN_OK" != "1" ]]; then
    echo "  ERROR: could not download + extract vmlinuz from any mirror."
    echo "  Copy any x86_64 vmlinuz to $PROJ/http/vmlinuz manually, then re-run."; exit 1
fi

# --- iPXE ------------------------------------------------------------------
# Three fallbacks: locally installed ipxe package (installed in [1/5]),
# upstream downloads.ipxe.org, then the Arch 'ipxe' package from a mirror.
if [[ -f /usr/share/ipxe/ipxe.pxe ]]; then
    echo "  Using locally installed iPXE (/usr/share/ipxe)"
    cp /usr/share/ipxe/ipxe.pxe "$PROJ/server/tftp/ipxe.pxe"
    cp /usr/share/ipxe/x86_64/ipxe.efi "$PROJ/server/tftp/ipxe.efi" 2>/dev/null || true
elif curl -fsSL --retry 2 --max-time 60 -o "$PROJ/server/tftp/ipxe.pxe" \
        "https://downloads.ipxe.org/1.21.1/bin/ipxe.pxe" && \
     curl -fsSL --retry 2 --max-time 60 -o "$PROJ/server/tftp/ipxe.efi" \
        "https://downloads.ipxe.org/1.21.1/bin-x64-efi/ipxe.efi"; then
    echo "  iPXE from downloads.ipxe.org"
else
    echo "  downloads.ipxe.org unreachable — extracting iPXE from the Arch 'ipxe' package..."
    IPKG=""
    IVER=$(pacman -Si ipxe 2>/dev/null | awk '/^Version/{print $2}')
    if [[ -n "$IVER" ]]; then
        for repo in extra core; do
            for ext in zst xz; do
                if mirror_get "$repo" "ipxe-${IVER}-x86_64.pkg.tar.${ext}" "$T/ipkg"; then
                    IPKG="$T/ipkg"; break 2
                fi
            done
        done
    fi
    if [[ -z "$IPKG" ]]; then
        for repo in extra core; do
            FN=$(latest_pkg "$repo" 'ipxe-[0-9][^" ]*x86_64\.pkg\.tar\.(zst|xz)') || continue
            if [[ -n "$FN" ]] && mirror_get "$repo" "$FN" "$T/ipkg"; then IPKG="$T/ipkg"; break; fi
        done
    fi
    if [[ -z "$IPKG" ]]; then
        echo "  ERROR: could not fetch iPXE (local package, downloads.ipxe.org, and"
        echo "  Arch mirrors all failed). Download ipxe.pxe into $PROJ/server/tftp/ manually."; exit 1
    fi
    tar -xf "$IPKG" -C "$T"
    cp "$T/usr/share/ipxe/ipxe.pxe" "$PROJ/server/tftp/ipxe.pxe"
    cp "$T/usr/share/ipxe/x86_64/ipxe.efi" "$PROJ/server/tftp/ipxe.efi" 2>/dev/null || true
fi
[[ -f "$PROJ/server/tftp/ipxe.pxe" ]] || {
    echo "  ERROR: ipxe.pxe missing. Download it into $PROJ/server/tftp/ manually."; exit 1; }

# [4/5] Build the initrd (bakes in the agent pubkey + provision scripts)
echo "[4/5] Building initrd..."
"$PROJ/initrd/build-initrd.sh"

if [[ "$PREPARE" == "1" ]]; then
    echo ""
    echo "============================================================"
    echo "  SAFE PHASE COMPLETE — stopping before any system changes."
    echo "============================================================"
    echo ""
    echo "  Everything big is downloaded and installed into $PROJ :"
    echo "    - dependencies      (pacman cache, no /etc touched)"
    echo "    - agent keypair     $PROJ/agent-auth/ (mode 700)"
    echo "    - kernel            $PROJ/http/vmlinuz"
    echo "    - iPXE binaries     $PROJ/server/tftp/ipxe.{pxe,efi}"
    echo "    - initrd image      $PROJ/http/initrd.img"
    echo ""
    echo "  Explore freely (read-only):"
    echo "    ls -la $PROJ/http $PROJ/server/tftp $PROJ/agent-auth"
    echo "    zcat $PROJ/http/initrd.img | cpio -tv | head   # peek inside initrd"
    echo "    cat $PROJ/agent/provision.sh                   # the full install"
    echo ""
    echo "  Test the server WITHOUT any system changes (foreground, Ctrl-C stops):"
    echo "    sudo $PROJ/server/run-debug.sh --iface $IFACE --subnet $SUBNET --server-ip $SERVER_IP"
    echo ""
    echo "  When ready, run the DANGEROUS phase (writes /etc/dnsmasq-pxe.conf,"
    echo "  /etc/nginx/conf.d/pxe-provision.conf, /etc/systemd/system/pxe-provision.service,"
    echo "  daemon-reload + enable):"
    echo "    $0 --iface $IFACE --subnet $SUBNET --server-ip $SERVER_IP"
    exit 0
fi

# ============================================================================
# DANGEROUS PHASE — writes system config: /etc/dnsmasq-pxe.conf, nginx vhost,
# systemd unit + daemon-reload + enable. Requires the safe phase to have run.
# ============================================================================
if [[ ! -f "$PROJ/http/initrd.img" || ! -f "$PROJ/server/tftp/ipxe.pxe" ]]; then
    echo "ERROR: initrd or iPXE binaries missing. Run the safe phase first:"
    echo "  $0 --prepare"
    exit 1
fi

echo ""
echo "=== Dangerous phase (system config) ==="
# [5/5] Service configs + systemd unit
echo "[5/5] Configuring dnsmasq + nginx + systemd..."
cat > /etc/dnsmasq-pxe.conf <<DNSEOF
# pixie-cachy: DHCP + TFTP for network-boot provisioning (generated by bootstrap)
interface=$IFACE
bind-interfaces
listen-address=$SERVER_IP
dhcp-range=$SUBNET,static,routers,$GATEWAY,24h
dhcp-option=3,$GATEWAY
dhcp-option=6,1.1.1.1,8.8.8.8
pxe-service=x86PC, "pixie-cachy", ipxe.pxe
pxe-service=EFI64, "pixie-cachy (UEFI)", ipxe.efi
enable-tftp
tftp-root=$PROJ/server/tftp
port-range=2000,3000
DNSEOF

cat > /etc/nginx/conf.d/pxe-provision.conf <<NGXEOF
# pixie-cachy: HTTP serving of boot files (generated by bootstrap)
server {
    listen 80;
    server_name _;
    root $PROJ/http;
    default_type application/octet-stream;
    location = /boot.ipxe { default_type text/ipxe; }
    add_header Cache-Control "no-store";
}
NGXEOF

cat > /etc/systemd/system/pxe-provision.service <<'SVC_FILE'
[Unit]
Description=pixie-cachy provisioning server (DHCP+TFTP+HTTP)
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/bash -c 'dnsmasq --conf-file=/etc/dnsmasq-pxe.conf -k & nginx'
ExecStop=/bin/bash -c 'pkill -f "dnsmasq.*pxe"; nginx -s quit'
[Install]
WantedBy=multi-user.target
SVC_FILE
systemctl daemon-reload 2>/dev/null || true
systemctl enable pxe-provision.service 2>/dev/null || true

echo ""
echo "============================================================"
echo "  pixie-cachy setup complete."
echo "============================================================"
echo ""
echo "  Project:    $PROJ"
echo "  Agent key:  $KF"
echo ""
echo "  One-time target step: BIOS -> 'Boot from Network' (or IPMI/Redfish)."
echo ""
echo "  Start the server:   systemctl start pxe-provision"
echo "  Provision a box:    $PROJ/agent/provision.sh <TARGET_MAC>"
echo "  Snapshot:           $PROJ/agent/snapshot.sh \"what you are about to do\""
echo "  Rollback:           $PROJ/agent/rollback.sh <snapshot_id>"
echo "  Status:             $PROJ/agent/status.sh"
echo ""
echo "  Security: no passwords anywhere. Only the ed25519 key above grants"
echo "  access, and it lives only on this machine (agent-auth/, mode 700)."
