#!/usr/bin/env bash
set -euo pipefail
# Build a USB-bootable pixie-cachy ISO (BIOS El Torito + UEFI) around the same
# provisioning rootfs used for PXE, with an optional pixie.conf embedded.
#
# Usage:
#   usb/build-usb-iso.sh [pixie.conf] [output.iso]
#   default config:  usb/pixie.conf.example
#   default output:  usb/pixie-usb.iso
#
# Env:
#   PIXIE_SLIM=1      skip kernel modules in the initrd (smaller image; use on
#                     size-limited build sandboxes). Without it, the booted
#                     initrd can modprobe nvme/usb storage drivers.
#   PIXIE_CLOSURE=1   force the ldd-closure rootfs builder even as root.
#
# Rootfs population:
#   - as root (default): pacman --root installs the package set directly
#   - otherwise:         binaries are copied from the host with their
#                        shared-library closure resolved via ldd (no pacman
#                        metadata needed, works in restricted sandboxes)
#
# Flash to a stick with:  dd if=usb/pixie-usb.iso of=/dev/sdX bs=4M conv=fsync
# (or copy the .iso onto a Ventoy drive; put your own pixie.conf on Ventoy's
# data partition and it wins over the embedded one).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
CONF_IN="${1:-$SCRIPT_DIR/pixie.conf.example}"
OUT="${2:-$SCRIPT_DIR/pixie-usb.iso}"
AUTH_DIR="$PROJECT_DIR/agent-auth"

command -v grub-mkrescue >/dev/null || { echo "ERROR: install grub (provides grub-mkrescue)"; exit 1; }
[[ -f "$CONF_IN" ]] || { echo "ERROR: config not found: $CONF_IN"; exit 1; }

B=$(mktemp -d)
trap 'rm -rf "$B"' EXIT
R="$B/rootfs"
mkdir -p "$R"/{usr/bin,usr/sbin,etc,proc,sys,dev,tmp,root,media,mnt,var/log,run}
# Arch moved everything to /usr; kmod's modprobe still looks in /lib/modules
for l in lib:usr/lib bin:usr/bin sbin:usr/sbin; do
    ln -s "${l#*:}" "$R/${l%%:*}"
done

# ---------------------------------------------------------------------------
# [1/4] rootfs population
# ---------------------------------------------------------------------------
populate_pacman() {
    # Root: install the package set directly into the rootfs
    local PKGS=(btrfs-progs gptfdisk openssh pacman arch-install-scripts iproute2 jq \
                e2fsprogs util-linux curl wget zstd xz tar cpio findutils coreutils bash busybox)
    if [[ ${PIXIE_SLIM:-0} != 1 ]]; then
        local KPKG
        KPKG=$(pacman -Qq 2>/dev/null | grep -E '^linux' | head -1 || true)
        if [[ -n "$KPKG" ]]; then PKGS+=("$KPKG"); else echo "  (no linux* kernel package found; no modules)"; fi
    fi
    echo "  packages: ${PKGS[*]}"
    pacman -S --noconfirm --root="$R" --sysroot "$R" "${PKGS[@]}" \
        || { echo "ERROR: pacman --root failed"; exit 1; }
}

populate_closure() {
    # Non-root / sandbox: copy host binaries + transitive shared-library
    # closure into the rootfs. No pacman metadata required.
    local manifest="$B/manifest"
    : > "$manifest"
    local NAMES=(sh bash mount umount mkdir cp mv rm ls cat sed grep awk find \
                 date hostname sync timeout sleep chmod chown touch head tail wc tr cut \
                 uname tee seq \
                 sort uniq mktemp dd blkid blockdev losetup lsblk sfdisk ip modprobe depmod sshd ssh-keygen \
                 curl wget jq mkfs.btrfs btrfs sgdisk mkfs.ext4 pacman pacstrap \
                 arch-chroot genfstab tar cpio zstd xz gzip)
    local queue=() n p rp lib
    for n in "${NAMES[@]}"; do
        # usr/bin first: guest PATH includes /usr/bin but not always /usr/sbin
        p=""
        for cand in "/usr/bin/$n" "/usr/sbin/$n"; do
            [[ -e "$cand" ]] && { p="$cand"; break; }
        done
        [[ -z "$p" ]] && p=$(command -v "$n" 2>/dev/null || true)
        if [[ -n "$p" ]]; then queue+=("$p"); else echo "  (not on host, skipped: $n)"; fi
    done
    # Critical interpreter paths, queued explicitly: /init's shebang needs
    # /bin/sh to exist in the initrd no matter where bash lives on the host
    for e in /bin/sh /usr/bin/sh /usr/bin/bash; do
        [[ -e "$e" ]] && queue+=("$e")
    done
    queue+=(/lib64/ld-linux-x86-64.so.2)
    while ((${#queue[@]})); do
        p="${queue[0]}"; queue=("${queue[@]:1}")
        rp=$(readlink -f "$p" 2>/dev/null || true)
        [[ -n "$rp" && -e "$rp" ]] || continue
        # Ensure the requested path exists in the rootfs (alias link or file)
        if [[ ! -e "$R/$p" && ! -L "$R/$p" ]]; then
            mkdir -p "$R/$(dirname "$p")"
            if [[ -L "$p" ]]; then
                ln -s "$(readlink "$p")" "$R/$p"
            else
                cp -p "$rp" "$R/$p" 2>/dev/null || true
            fi
        fi
        # Real file: copy once at its canonical path, then resolve libraries
        grep -qxF "$rp" "$manifest" && continue
        echo "$rp" >> "$manifest"
        if [[ ! -e "$R/$rp" && ! -L "$R/$rp" ]]; then
            mkdir -p "$R/$(dirname "$rp")"
            cp -p "$rp" "$R/$rp" 2>/dev/null || true
        fi
        # ELF binaries: enqueue their shared libraries (ldd resolves transitively)
        while IFS= read -r lib; do
            [[ -n "$lib" ]] && queue+=("$lib")
        done < <(ldd "$rp" 2>/dev/null | awk '/=>/{print $3}' | grep -v 'not found' || true)
    done
    # Replace host glibc (CachyOS builds may embed unconditional AVX-512 in
    # ld-linux) with standard Arch glibc if cached at usb/.glibc-safe/
    local SAFE_GLIBC="$SCRIPT_DIR/.glibc-safe"
    if [[ -f "$SAFE_GLIBC/ld-linux-x86-64.so.2" ]]; then
        cp -f "$SAFE_GLIBC/ld-linux-x86-64.so.2" "$R/lib64/ld-linux-x86-64.so.2"
        cp -f "$SAFE_GLIBC/libc.so.6" "$R/usr/lib/libc.so.6"
        echo "  (using standard glibc ld-linux + libc)"
    fi
    # OpenSSH helper binaries (sshd execs these; not found via ldd)
    if [[ -d /usr/lib/ssh ]]; then
        mkdir -p "$R/usr/lib/ssh"
        for hb in sshd-session sshd-auth sftp-server ssh-sk-helper; do
            if [[ -f "/usr/lib/ssh/$hb" ]]; then
                cp -p "/usr/lib/ssh/$hb" "$R/usr/lib/ssh/$hb"
                # Resolve their shared library deps into the rootfs too
                while IFS= read -r lib; do
                    [[ -n "$lib" && -f "$lib" ]] || continue
                    mkdir -p "$R/$(dirname "$lib")"
                    cp -p "$lib" "$R/$lib" 2>/dev/null || true
                done < <(ldd "/usr/lib/ssh/$hb" 2>/dev/null | awk '/=>/{print $3}' | grep -v 'not found' || true)
            fi
        done
        echo "  (sshd helpers: $(ls "$R/usr/lib/ssh" | tr '\n' ' '))"
    fi
    # DHCP client: without udhcpc/dhcpcd on the host, use busybox-static
    # (cached at usb/.busybox.pkg.tar.zst; fetched best-effort from a mirror)
    if ! command -v udhcpc >/dev/null 2>&1 && ! command -v dhcpcd >/dev/null 2>&1; then
        local CACHE="$SCRIPT_DIR/.busybox.pkg.tar.zst" m f
        [[ -f "$CACHE" ]] || for m in https://mirror.rackspace.com/archlinux https://ftp.archlinux.org; do
            f=$(curl -fsSL --connect-timeout 8 "$m/core/os/x86_64/" 2>/dev/null \
                 | grep -oE 'busybox-static-[0-9][^"]*\.pkg\.tar\.zst' | head -1 || true)
            if [[ -n "$f" ]] && curl -fsSL --connect-timeout 20 "$m/core/os/x86_64/$f" -o "$CACHE" 2>/dev/null; then
                break
            fi
        done || true
        if [[ -s "$CACHE" ]]; then
            tar --use-compress-program=zstd -xf "$CACHE" -C "$R" usr/bin/busybox 2>/dev/null \
                && ln -sf busybox "$R/usr/bin/udhcpc" \
                && echo "  (busybox-static added for udhcpc)"
        else
            echo "  (no dhcp client available; use net=static in pixie.conf or install busybox/dhcpcd)"
        fi
    fi
    # Kernel modules (skip in slim builds): lets init modprobe storage drivers.
    # PIXIE_MODULES=full (default) | essential (curated subset + depmod)
    if [[ ${PIXIE_SLIM:-0} != 1 ]]; then
        local KVER MODELS
        KVER=$(ls /usr/lib/modules 2>/dev/null | sort -V | tail -1 || true)
        MODELS="${PIXIE_MODULES:-full}"
        if [[ -n "$KVER" && -d "/usr/lib/modules/$KVER" ]]; then
            local DST="$R/usr/lib/modules/$KVER/kernel"
            case "$MODELS" in
            full) echo "  kernel modules: $KVER (full)"; cp -a "/usr/lib/modules/$KVER" "$R/usr/lib/modules/" ;;
            essential)
                echo "  kernel modules: $KVER (essential subset)"
                local D=/usr/lib/modules/$KVER/kernel
                mkdir -p "$DST"
                for sub in lib crypto drivers/ata drivers/scsi drivers/nvme \
                           drivers/block drivers/virtio drivers/mdio \
                           drivers/net/ethernet/intel drivers/net/ethernet/8390 \
                           drivers/usb/storage drivers/usb/core fs/fat fs/isofs; do
                    if [[ -d "$D/$sub" ]]; then
                        mkdir -p "$(dirname "$DST/$sub")"
                        cp -a "$D/$sub" "$DST/$sub"
                    fi
                done
                # depmod against the rootfs so modprobe resolves deps correctly
                ( cd "$R" && depmod -b "$R" "$KVER" 2>/dev/null ) || true
                ;;
            esac
        fi
    else
        echo "  (slim build: no kernel modules)"
    fi
}

echo "[1/4] Building rootfs..."
if [[ $(id -u) -eq 0 && ${PIXIE_CLOSURE:-0} != 1 ]]; then
    populate_pacman
else
    echo "  (using ldd-closure builder)"
    populate_closure
fi

# Minimal /etc for both modes (the package set above does not ship passwd/group)
cat > "$R/etc/passwd" << 'ETC'
root:x:0:0:root:/root:/usr/bin/bash
nobody:x:65534:65534:nobody:/:/usr/sbin/nologin
ETC
cat > "$R/etc/group" << 'ETC'
root:x:0:
nobody:x:65534:
ETC
printf '127.0.0.1\tlocalhost\n::1\tlocalhost ip6-localhost ip6-loopback\n' > "$R/etc/hosts"
printf 'passwd: files\ngroup: files\nshadow: files\n' > "$R/etc/nsswitch.conf"
echo "nameserver 1.1.1.1" > "$R/etc/resolv.conf"

# ---------------------------------------------------------------------------
# [2/4] scripts + config
# ---------------------------------------------------------------------------
echo "[2/4] Installing scripts + config..."
cp "$SCRIPT_DIR/init" "$R/init" && chmod +x "$R/init"
mkdir -p "$R/usr/local/bin" "$R/etc/pixie"
cp "$SCRIPT_DIR/local-agent.sh"  "$R/usr/local/bin/local-agent.sh"
cp "$PROJECT_DIR/initrd/provision.sh"    "$R/usr/local/bin/provision.sh"
cp "$PROJECT_DIR/initrd/post-install.sh" "$R/usr/local/bin/post-install.sh"
cp "$PROJECT_DIR/initrd/machine-scan.sh" "$R/usr/local/bin/machine-scan.sh"
chmod +x "$R"/usr/local/bin/*.sh
cp "$CONF_IN" "$R/etc/pixie/pixie.conf"   # embedded fallback copy
# Bake the agent public key if a PXE agent-auth dir exists (remote mode)
if [[ -f "$AUTH_DIR/agent_ed25519.pub" ]]; then
    mkdir -p "$R/root/.ssh"
    cp "$AUTH_DIR/agent_ed25519.pub" "$R/root/.ssh/authorized_keys"
    chmod 700 "$R/root/.ssh"; chmod 600 "$R/root/.ssh/authorized_keys"
fi
mkdir -p "$R/etc/ssh" "$R/usr/share/empty.sshd"   # sshd privsep dir
chown 0:0 "$R/usr/share/empty.sshd" 2>/dev/null || true   # no-op when non-root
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

# ---------------------------------------------------------------------------
# [3/4] initrd + kernel
# ---------------------------------------------------------------------------
echo "[3/4] Packaging initrd + locating kernel..."
( cd "$R" && find . | cpio -o -H newc --reproducible 2>/dev/null | zstd -q -19 > "$B/initrd.img" )
VMLINUXZ=$(for d in /usr/lib/modules/*/; do
        [[ -f "$d/vmlinuz" ]] && echo "${d%/}/vmlinuz"
    done | sort -V | tail -1)
if [[ -z "${VMLINUXZ:-}" ]]; then
    VMLINUZ=$(ls /boot/vmlinuz-* 2>/dev/null | sort -V | tail -1 || true)
fi
if [[ ! -f "${VMLINUXZ:-/nonexistent}" ]]; then
    echo "ERROR: no vmlinuz found (install a linux kernel)"; exit 1
fi
echo "  kernel: $VMLINUXZ"

# ---------------------------------------------------------------------------
# [4/4] ISO assembly (grub-mkrescue: BIOS El Torito + UEFI)
# ---------------------------------------------------------------------------
echo "[4/4] Assembling ISO..."
ISO="$B/iso"
mkdir -p "$ISO/EFI/BOOT" "$ISO/boot/grub"
cp "$VMLINUXZ" "$ISO/vmlinuz"
cp "$B/initrd.img" "$ISO/initrd.img"
cp "$CONF_IN" "$ISO/pixie.conf"   # on-medium copy (highest priority)
for gc in "$ISO/EFI/BOOT/grub.cfg" "$ISO/boot/grub/grub.cfg"; do
    cat > "$gc" << 'GRUB_CFG'
set timeout=0
hiddenmenu
menuentry 'pixie-cachy USB' {
    linux /vmlinuz console=tty0 console=ttyS0,115200
    initrd /initrd.img
}
GRUB_CFG
done
grub-mkrescue -o "$OUT" "$ISO" 2>&1 | tail -3
echo ""
echo "Done: $OUT ($(du -h "$OUT" | cut -f1))"
echo "Flash: dd if=$OUT of=/dev/sdX bs=4M conv=fsync && sync"
