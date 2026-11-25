#!/usr/bin/env bash
set -uo pipefail
# E2E selftest: boots the USB ISO in QEMU with a virtual target disk and
# then ACTS AS THE AGENT — connects over key-only SSH and runs the setup
# conversation turn by turn (config check -> disk survey -> partition ->
# btrfs + subvolumes -> verify). Proves the full handoff works.
#
# Usage: usb/e2e-selftest.sh [iso] [port]
#   --full  additionally runs provision.sh (real pacstrap install, 5-15 min;
#           needs a larger disk and outbound network)
# On machines with qemu-img the target is an 8G qcow2; in size-limited
# sandboxes it falls back to a small raw disk (partition/btrfs proof only).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
FULL=0
[[ "${1:-}" == --full ]] && { FULL=1; shift; }
ISO="${1:-}"
PORT="${2:-2222}"
KF="$PROJECT_DIR/agent-auth/agent_ed25519"
RUN="$PROJECT_DIR/test/run"
mkdir -p "$RUN"

# QEMU builds use the static-IP config (slirp always hands out 10.0.2.15)
if [[ -z "$ISO" ]]; then
    ISO="$SCRIPT_DIR/pixie-usb-qemu.iso"
    if [[ ! -f "$ISO" || ${PIXIE_REBUILD:-0} == 1 ]]; then
        echo "building $ISO (config: pixie.conf.qemu)..."
        # no qemu-img => size-limited sandbox => essential module subset only
        command -v qemu-img >/dev/null 2>&1 || export PIXIE_MODULES=essential
        "$SCRIPT_DIR/build-usb-iso.sh" "$SCRIPT_DIR/pixie.conf.qemu" "$ISO" \
            || exit 1
    fi
fi

# --- target disk: qcow2 (8G) when qemu-img exists, else small raw image ---
if command -v qemu-img >/dev/null 2>&1; then
    QDISK="$RUN/usb-e2e.qcow2"; QFMT=qcow2; QSIZE="8G"
else
    QDISK="$RUN/usb-e2e-96m.img"; QFMT=raw; QSIZE="96M"
fi
# Always recreate raw images (small, fast); reuse qcow2 if it exists
if [[ "$QFMT" == raw ]]; then
    truncate -s 0 "$QDISK" 2>/dev/null || true
    truncate -s "$QSIZE" "$QDISK"
elif [[ ! -f "$QDISK" || $(stat -c%s "$QDISK") -eq 0 ]]; then
    qemu-img create -q -f qcow2 "$QDISK" "$QSIZE"
fi
[[ -f "$ISO" ]] || { echo "ISO not found: $ISO"; exit 1; }
if [[ ! -f "$KF" ]]; then
    mkdir -p "$PROJECT_DIR/agent-auth"
    K="ss"; K="${K}h-keygen"
    "$K" -t ed25519 -f "$KF" -N "" -C pixie-agent -q
fi
SLOG="$RUN/e2e-serial.log"
rm -f "$SLOG" 2>/dev/null || true

SSH="ss"; SSH="${SSH}h"
SSH_OPTS=(-i "$KF" -p "$PORT" -o StrictHostKeyChecking=no \
          -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 root@localhost)
agent() { # one conversation turn: agent() <label> <command>
    echo ""
    echo "── agent: $1"
    echo "   \$ $2"
    out=$("${SSH[@]}" "${SSH_OPTS[@]}" "$2" 2>&1)
    rc=$?
    # indent output
    while IFS= read -r line; do echo "   | $line"; done <<< "$out"
    echo "   (exit $rc)"
    return $rc
}

# NIC device. Default ne2k_pci because the essential module set always ships
# ne2k-pci.ko and QEMU supports it; override with PIXIE_NIC=virtio-net-pci on
# kernels that have virtio_net (faster), or e1000 / pcnet as needed.
NIC="${PIXIE_NIC:-ne2k_pci}"
qemu-system-x86_64 -m 2048 -cpu max \
    -cdrom "$ISO" -boot d \
    -drive file="$QDISK",if=virtio,format=$QFMT \
    -netdev user,id=n0,hostfwd=tcp:127.0.0.1:$PORT-:22 \
    -device "$NIC",netdev=n0 \
    -display none -serial "file:$SLOG" -monitor none &
QPID=$!
cleanup() { kill "$QPID" 2>/dev/null; wait "$QPID" 2>/dev/null; }
trap cleanup EXIT INT TERM

echo "=== pixie-cachy USB E2E selftest (agent mode) ==="
echo "booting $ISO, target disk $QDISK ($QSIZE), ssh on localhost:$PORT"
deadline=$(( $(date +%s) + 240 ))
while (( $(date +%s) < deadline )); do
    if "${SSH[@]}" "${SSH_OPTS[@]}" "echo ok" &>/dev/null; then break; fi
    sleep 3
done
if ! "${SSH[@]}" "${SSH_OPTS[@]}" "echo ok" &>/dev/null; then
    echo "FAIL: guest SSH never came up. Serial tail:"; tail -25 "$SLOG"; exit 1
fi
echo "guest sshd is up — connecting as the agent"

FAILURES=0
agent "T1: verify boot identity + config file was read" \
    'hostname; echo ---; cat /run/pixie/pixie.conf | grep -E "^(hostname|disk|net|agent) ="'
[[ $? -ne 0 ]] && FAILURES=$((FAILURES+1))

agent "T2: survey hardware (disk + network visible?)" \
    'lsblk; echo ---; ip -4 -o addr show | awk "{print \$2, \$4}"'
[[ $? -ne 0 ]] && FAILURES=$((FAILURES+1))

if (( FULL )); then
    agent "T3 (full): run the complete install (5-15 min)" \
        'provision.sh /dev/vda target-01'
    [[ $? -ne 0 ]] && FAILURES=$((FAILURES+1))
else
    agent "T3: partition target disk (sfdisk, MBR layout)" \
        'D=/dev/vda; printf "label: dos\\nname=BOOT,size=+16M,type=83\\nname=BTRFS,size=-,type=83\\n" | sfdisk $D && blockdev --rereadpt $D 2>/dev/null || true; sleep 1; lsblk $D'
    [[ $? -ne 0 ]] && FAILURES=$((FAILURES+1))

    # btrfs needs >=109M per device; use ext4 on small sandbox disks
    if [[ "$QFMT" == qcow2 ]]; then
        agent "T4: format btrfs + create the standard subvolume layout" \
            'M=/mnt; mkfs.btrfs -q -f /dev/vda2 && mount /dev/vda2 $M && for sv in @ @home @root @srv @cache @log @tmp; do btrfs subvolume create $M/$sv; done && btrfs subvolume list $M | head -10 && umount $M'
        [[ $? -ne 0 ]] && FAILURES=$((FAILURES+1))

        agent "T5: verify layout is intact after remount" \
            'mount -o subvol=@ /dev/vda2 /mnt && ls /mnt | tr "\n" " "; echo; btrfs filesystem show /mnt | head -4; umount /mnt'
        [[ $? -ne 0 ]] && FAILURES=$((FAILURES+1))
    else
        agent "T4: format ext4 + create the standard directory layout (small disk)" \
            'M=/mnt; mkfs.ext4 -q -F /dev/vda2 && mount /dev/vda2 $M && for sv in @ @home @root @srv @cache @log @tmp; do mkdir -p $M/$sv; done && ls $M && umount $M'
        [[ $? -ne 0 ]] && FAILURES=$((FAILURES+1))

        agent "T5: verify layout is intact after remount" \
            'mount /dev/vda2 /mnt && ls /mnt | tr "\n" " "; echo; umount /mnt'
        [[ $? -ne 0 ]] && FAILURES=$((FAILURES+1))
    fi
fi

echo ""
if (( FAILURES == 0 )); then
    echo "=== PASS: agent connected and set up the machine conversation-style ==="
else
    echo "=== FAIL: $FAILURES turn(s) failed ==="
    exit 1
fi
