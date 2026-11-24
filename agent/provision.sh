#!/bin/bash
set -euo pipefail
# Provision a new machine: waits for it to PXE-boot, installs CachyOS with
# btrfs + snapper, reboots into the installed system, verifies.
# Usage: ./provision.sh <TARGET_MAC> [disk] [hostname]
source "$(dirname "$0")/lib.sh"

MAC="${1:?Usage: provision.sh <TARGET_MAC> [disk] [hostname]}"
DISK="${2:-AUTO}"
HN="${3:-cachyos-$(echo $MAC | tr ':' '-' | cut -c7-12)}"

echo "=== pixie-cachy: Provisioning $MAC ==="
echo "  Hostname: $HN"
echo "  Disk: $DISK"
echo ""

# Step 1: Wait for PXE boot + SSH
wait_for_target "$MAC" 300

# Step 2: Auto-detect disk if needed
if [[ "$DISK" == "AUTO" ]]; then
    echo "Auto-detecting largest disk..."
    DISK=$(target_exec "lsblk -dnpo NAME,SIZE,TYPE | grep disk | sort -k2 -rn | head -1 | awk '{print \\"/dev/\\" \\$1}'")
    echo "  Selected: $DISK"
fi

# Step 3: Run full install on target (5-15 minutes)
echo ""
echo "Starting install..."
target_exec "provision.sh $DISK $HN"

# Step 4: Wait for reboot into installed system
echo ""
echo "Target rebooting. Waiting for installed system..."
sleep 30
wait_for_target "$MAC" 120

# Step 5: Verify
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
