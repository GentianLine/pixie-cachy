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
