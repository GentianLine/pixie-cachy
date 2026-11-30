#!/usr/bin/env bash
set -uo pipefail
# QEMU smoke test for the USB ISO: boot it, expect init to find the config,
# bring up sshd (remote mode / missing API key) or start the local agent.
#
# Usage: usb/test-usb-boot.sh [iso] [timeout_seconds]
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ISO="${1:-$SCRIPT_DIR/pixie-usb.iso}"
TIMEOUT="${2:-180}"
[[ -f "$ISO" ]] || { echo "ISO not found: $ISO (run usb/build-usb-iso.sh first)"; exit 1; }

LOG=$(mktemp)
# -cpu max: rootfs binaries from optimized (CachyOS) builds may use AVX-512,
# which QEMU's default qemu64 CPU cannot execute
qemu-system-x86_64 -m 2048 -cpu max -cdrom "$ISO" -boot d \
    -display none -serial "file:$LOG" -monitor none >/dev/null 2>&1 &
QPID=$!
trap 'kill $QPID 2>/dev/null || true' EXIT

echo "Booting $ISO in QEMU (timeout ${TIMEOUT}s)..."
deadline=$(( $(date +%s) + TIMEOUT ))
ok=0
while (( $(date +%s) < deadline )); do
    if grep -q "pixie-cachy USB init" "$LOG" 2>/dev/null \
       && grep -qE "sshd up|model=.*api=" "$LOG" 2>/dev/null; then
        ok=1; break
    fi
    sleep 2
done
kill $QPID 2>/dev/null || true
wait $QPID 2>/dev/null || true

if (( ok )); then
    echo ""
    echo "PASS: USB ISO boots, config loaded, agent ready. Serial log:"
    cat "$LOG"
else
    echo ""
    echo "FAIL — serial log:"
    cat "$LOG"
    exit 1
fi
