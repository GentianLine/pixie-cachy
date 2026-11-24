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
