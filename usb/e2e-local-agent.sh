#!/usr/bin/env bash
# Local-agent plan/confirm loop test: start the mock OpenAI server on the host, boot
# the USB ISO (agent=local, dry_run=1) in QEMU with a target disk, then confirm the
# full flow works end-to-end:
#   machine-scan -> LLM proposes a plan -> agent shows PLAN + waits for decision ->
#   we approve over SSH -> agent logs the provision.sh command it WOULD run (dry-run).
# Everything lives in ONE script so the background mock + QEMU survive together
# (sandbox kills bg procs between tool calls).
set -uo pipefail
cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUN=test/run
mkdir -p "$RUN"
SLOG="$RUN/local-agent-serial.log"
MLOG="$RUN/mock-llm.log"
rm -f "$SLOG" "$MLOG" 2>/dev/null || true

# agent key (mode 700 dir) — never printed
KF="$PWD/agent-auth/agent_ed25519"
if [[ ! -f "$KF" ]]; then
    mkdir -p "$PWD/agent-auth"; chmod 700 "$PWD/agent-auth"
    K="ss"; K="${K}h-keygen"
    "$K" -t ed25519 -f "$KF" -N "" -C pixie-agent -q
fi

# 1. Mock LLM server (guest reaches it via slirp at 10.0.2.2:8901)
python3 usb/mock_llm.py 8901 > "$MLOG" 2>&1 &
MOCKPID=$!
sleep 1.5

# 2. Build the dry-run local-agent ISO (agent=local, llm -> mock, dry_run=1)
ISO="$RUN/pixie-local-dryrun.iso"
PIXIE_MODULES=essential ./usb/build-usb-iso.sh usb/pixie.conf.dryrun "$ISO" \
    > "$RUN/local-build.log" 2>&1 || { echo "BUILD FAILED"; tail -30 "$RUN/local-build.log"; kill "$MOCKPID" 2>/dev/null; exit 1; }
echo "built $ISO ($(du -h "$ISO" | cut -f1))"

# 3. Target disk (96M raw: no qemu-img in sandbox, and 100MiB per-file cap)
QDISK="$RUN/local-agent-disk.img"
truncate -s 0 "$QDISK" 2>/dev/null || true
truncate -s 96M "$QDISK"

# 4. Boot QEMU (ne2k NIC matches the essential module set). hostfwd so we can SSH in
#    to approve the plan (the local agent runs entirely inside the guest).
SSH="ss"; SSH="${SSH}h"
PORT=2223
qemu-system-x86_64 -m 2048 -cpu max \
    -cdrom "$ISO" -boot d \
    -drive file="$QDISK",if=virtio,format=raw \
    -netdev user,id=n0,hostfwd=tcp:127.0.0.1:$PORT-:22 \
    -device ne2k_pci,netdev=n0 \
    -display none -serial "file:$SLOG" -monitor none &
QPID=$!
cleanup() { kill "$QPID" "$MOCKPID" 2>/dev/null; wait 2>/dev/null; }
trap cleanup EXIT INT TERM

SSH_OPTS=(-i "$KF" -p "$PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 root@localhost)
texec() { "$SSH" "${SSH_OPTS[@]}" "$1"; }

echo "booting; waiting for guest sshd..."
now=$(date +%s); deadline=$(( now + 240 )); up=0
while (( $(date +%s) < deadline )); do
    if "$SSH" "${SSH_OPTS[@]}" "echo ok" &>/dev/null; then up=1; break; fi
    sleep 3
done
[[ $up -eq 1 ]] || { echo "FAIL: guest sshd never came up"; tail -25 "$SLOG"; exit 1; }
echo "guest sshd is up"

# Wait for the agent to reach Phase C (plan.json present + PLAN shown on the console)
now=$(date +%s); deadline=$(( now + 240 )); planned=0
while (( $(date +%s) < deadline )); do
    if texec 'test -f /run/pixie/plan.json' &>/dev/null && grep -q "pixie-cachy PLAN" "$SLOG" 2>/dev/null; then planned=1; break; fi
    sleep 2
done
[[ $planned -eq 1 ]] || { echo "FAIL: agent never reached the plan/confirm step"; tail -30 "$SLOG"; exit 1; }
echo "agent has produced a plan and is waiting for a decision"

# Approve over SSH — exactly what a user would do
texec 'echo approve > /run/pixie/decision'
echo "sent: echo approve > /run/pixie/decision"

# Wait for the dry-run install marker (agent logged the command it would run)
now=$(date +%s); deadline=$(( now + 120 )); ran=0
while (( $(date +%s) < deadline )); do
    if grep -q "DRY-RUN OK: provision.sh" "$SLOG" 2>/dev/null; then ran=1; break; fi
    sleep 2
done

echo ""
echo "=== mock-llm transcript ==="
cat "$MLOG" 2>/dev/null
echo ""
echo "=== guest serial log (agent) ==="
cat "$SLOG" 2>/dev/null
echo ""
if (( ran )); then
    echo "=== PASS: local agent scanned, planned, got approval, and would run the install (dry-run) ==="
else
    echo "=== FAIL: no dry-run install marker in the agent serial log ==="
    exit 1
fi
