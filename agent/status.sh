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
