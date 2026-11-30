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
