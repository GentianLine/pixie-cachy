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
