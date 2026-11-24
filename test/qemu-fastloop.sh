#!/usr/bin/env bash
set -euo pipefail
# ============================================================================
# pixie-cachy fast-loop VM test — exercises the FULL provisioning chain
# (initrd -> /init -> sshd -> provision.sh -> installed system) inside QEMU,
# without needing real PXE firmware or a dedicated subnet.
#
# How: QEMU loads our exact http/vmlinuz + http/initrd.img directly
# (-kernel/-initrd), slirp user-net gives the guest 10.0.2.15, /init starts
# sshd with the baked-in agent key, and we drive provision.sh over SSH —
# exactly like a real target. After install, QEMU is relaunched WITHOUT
# -kernel/-initrd so the VM boots from the installed qcow2 for verification.
#
# Usage:
#   ./test/qemu-fastloop.sh [disk-size-G]     # default 40G
# Requires: qemu-system-x86_64, and a completed ./bootstrap.sh on this machine.
# ============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ="$(dirname "$SCRIPT_DIR")"
DISK_G="${1:-40}"
WORK="$PROJ/test/run"
QDISK="$WORK/target-${DISK_G}G.qcow2"
GUEST_IP="10.0.2.15"
# Slirp NAT: the host cannot reach 10.0.2.15 directly — QEMU user-net only
# exposes the guest via hostfwd, so forward host 127.0.0.1:2222 -> guest :22.
SSH_HOST="127.0.0.1"; SSH_PORT=2222
KF="$PROJ/agent-auth/agent_ed25519"
SSH_OPTS=(-i "$KF" -p "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR)

KVM=""
[[ -w /dev/kvm ]] && KVM="-enable-kvm"

mkdir -p "$WORK"
echo "=== pixie-cachy fast-loop test ==="
echo "  Project : $PROJ"
echo "  Disk    : $QDISK (${DISK_G}G)"
echo "  Guest   : $GUEST_IP (slirp)"
[[ -f "$PROJ/http/vmlinuz" && -f "$PROJ/http/initrd.img" ]] || {
    echo "ERROR: http/vmlinuz or http/initrd.img missing. Run ./bootstrap.sh first."; exit 1; }

qemu_base=(
    qemu-system-x86_64 $KVM -m 4G -smp 2
    -drive "file=$QDISK,format=qcow2"
    -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$SSH_PORT-$GUEST_IP:22" -device virtio-net-pci,netdev=n0
    -nographic -serial stdio
)

wait_ssh() {
    local timeout="${1:-300}" el=0
    echo "Waiting for sshd at $GUEST_IP (timeout ${timeout}s)..."
    while (( el < timeout )); do
        if ssh "${SSH_OPTS[@]}" "root@$GUEST_IP" "echo ok" &>/dev/null; then
            echo "  SSH ready (${el}s)"; return 0
        fi
        sleep 3; el=$((el+3))
    done
    echo "ERROR: guest never came up at $GUEST_IP"; return 1
}

# ---------------------------------------------------------------------------
echo ""
echo "[Phase 1] Booting initrd directly (kernel+initrd from http/)"
[[ -f "$QDISK" ]] && rm -f "$QDISK"
qemu-img create -f qcow2 "$QDISK" "${DISK_G}G" >/dev/null

# Phase 1: PXE-equivalent boot — same kernel+initrd a real target would load
"${qemu_base[@]}" \
    -kernel "$PROJ/http/vmlinuz" \
    -initrd "$PROJ/http/initrd.img" \
    -append "ip=dhcp console=ttyS0 cachy_pxe.host=pixie-test" >"$WORK/phase1.log" 2>&1 &
QPID=$!
echo "  QEMU pid $QPID (serial log: $WORK/phase1.log)"

wait_ssh 300

# Find the virtual disk device name inside the guest
VDEV=$(ssh "${SSH_OPTS[@]}" "root@$GUEST_IP" \
    "lsblk -dnpo NAME,TYPE | awk '\$2==\"disk\"{print \"/dev/\"\$1}' | head -1")
echo "[Phase 2] Running provision.sh on $VDEV (5-15 min)..."
ssh "${SSH_OPTS[@]}" "root@$GUEST_IP" "provision.sh $VDEV pixie-test" \
    >"$WORK/provision.log" 2>&1 || {
        echo "NOTE: install session ended (expected — 'reboot -f' drops SSH)."
        echo "      Last lines of provision log:"; tail -5 "$WORK/provision.log"; }

echo "[Phase 3] Relaunching QEMU to boot the installed system from disk..."
kill "$QPID" 2>/dev/null || true; wait "$QPID" 2>/dev/null || true
sleep 3

"${qemu_base[@]}" >"$WORK/phase2.log" 2>&1 &
QPID=$!
echo "  QEMU pid $QPID (serial log: $WORK/phase2.log)"

wait_ssh 300

echo "[Phase 4] Verifying installed system..."
ssh "${SSH_OPTS[@]}" "root@$GUEST_IP" "hostnamectl --pretty && uptime"
ssh "${SSH_OPTS[@]}" "root@$GUEST_IP" "snapper list | tail -5"
ssh "${SSH_OPTS[@]}" "root@$GUEST_IP" "systemctl is-active sshd snapper-cleanup.timer systemd-networkd"
ssh "${SSH_OPTS[@]}" "root@$GUEST_IP" "btrfs filesystem show / | head -4"

echo ""
echo "=== FAST-LOOP TEST PASSED ==="
echo "  Installed system is running in QEMU (pid $QPID); guest is $GUEST_IP"
echo "  Snapshot test: ssh -i $KF -p $SSH_PORT root@$SSH_HOST 'snapper create -d fastloop-test'"
echo "  Stop the VM:   kill $QPID    (disk kept at $QDISK)"
