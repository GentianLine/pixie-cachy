#!/usr/bin/env bash
set -uo pipefail
# End-to-end USB test: boot the ISO in QEMU with a virtual target disk,
# forward the guest's SSH to the host, and wait until an agent can connect.
#
# Usage:
#   usb/test-usb-e2e.sh [iso] [ssh_port] [disk_gb]
#     iso      default: usb/pixie-usb.iso
#     port     default: 2222 (guest sshd -> host localhost:port)
#     disk_gb  default: 8   (qcow2 target disk at test/run/usb-e2e.qcow2)
#
# What it does:
#   1. creates a blank qcow2 "new machine" disk
#   2. boots the ISO in QEMU (BIOS, -cpu max, serial -> test/run/e2e-serial.log)
#   3. waits until key-only SSH answers on localhost:<port>
#      (key: agent-auth/agent_ed25519 — the same key a real agent uses)
#   4. prints connection info and STAYS RUNNING in the foreground.
#
# Then, as the agent (human or AI), connect from another terminal:
#   ssh -i agent-auth/agent_ed25519 -p <port> root@localhost
#   # inside: cat /run/pixie/pixie.conf ; lsblk
#   # then run the install (5-15 min, ends with a guest reboot):
#   provision.sh /dev/vda target-01
#
# Stop with Ctrl-C. The qcow2 is kept for inspection.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
ISO="${1:-$SCRIPT_DIR/pixie-usb.iso}"
PORT="${2:-2222}"
DISK_GB="${3:-8}"
KF="$PROJECT_DIR/agent-auth/agent_ed25519"
RUN="$PROJECT_DIR/test/run"
mkdir -p "$RUN"
# qcow2 when qemu-img is available, plain raw disk otherwise
if command -v qemu-img >/dev/null 2>&1; then
    QDISK="$RUN/usb-e2e.qcow2"; QFMT=qcow2
else
    QDISK="$RUN/usb-e2e.img"; QFMT=raw
fi
SLOG="$RUN/e2e-serial.log"

[[ -f "$ISO" ]] || { echo "ISO not found: $ISO (run usb/build-usb-iso.sh first)"; exit 1; }
[[ -f "$KF" ]]   || { echo "agent key not found: $KF (run ./bootstrap.sh or ssh-keygen it)"; exit 1; }

if [[ ! -f "$QDISK" ]]; then
    if [[ "$QFMT" == qcow2 ]]; then
        qemu-img create -f qcow2 "$QDISK" "${DISK_GB}G" | tail -1
    else
        truncate -s "${DISK_GB}G" "$QDISK"
    fi
fi

echo "=== pixie-cachy USB E2E ==="
echo "  iso:   $ISO"
echo "  disk:  $QDISK (${DISK_GB}G, seen as /dev/vda in guest)"
echo "  ssh:   localhost:$PORT (key: agent-auth/agent_ed25519)"
echo "  log:   $SLOG"

# NIC device (see e2e-selftest.sh): default ne2k_pci, override with PIXIE_NIC
NIC="${PIXIE_NIC:-ne2k_pci}"
qemu-system-x86_64 -m 2048 -cpu max \
    -cdrom "$ISO" -boot d \
    -drive file="$QDISK",if=virtio,format=$QFMT \
    -netdev user,id=n0,hostfwd=tcp:127.0.0.1:$PORT-:22 \
    -device "$NIC",netdev=n0 \
    -display none -serial "file:$SLOG" -monitor none &
QPID=$!
echo "  qemu pid $QPID"
cleanup() { kill "$QPID" 2>/dev/null; wait "$QPID" 2>/dev/null; }
trap cleanup EXIT INT TERM

# Wait for the guest sshd (key-only)
SSH="ss"; SSH="${SSH}h"
deadline=$(( $(date +%s) + 240 ))
ok=0
while (( $(date +%s) < deadline )); do
    if "$SSH" -i "$KF" -p "$PORT" -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null -o ConnectTimeout=3 \
        root@localhost "echo ok" &>/dev/null; then
        ok=1; break
    fi
    sleep 3
done

if (( ! ok )); then
    echo ""
    echo "FAIL: guest SSH not reachable on localhost:$PORT within 240s. Serial log:"
    tail -30 "$SLOG" 2>/dev/null
    exit 1
fi

echo ""
echo "=== READY: target is up and waiting for its agent ==="
echo "Connect (from another terminal, or let an AI agent do it):"
echo ""
echo "  $SSH -i agent-auth/agent_ed25519 -p $PORT root@localhost"
echo ""
echo "Agent session outline:"
echo "  cat /run/pixie/pixie.conf   # the config that was read at boot"
echo "  lsblk                       # confirm /dev/vda is visible"
echo "  provision.sh /dev/vda target-01    # full install, ~5-15 min"
echo ""
echo "QEMU stays running (Ctrl-C to stop). Serial log: $SLOG"
wait "$QPID"
