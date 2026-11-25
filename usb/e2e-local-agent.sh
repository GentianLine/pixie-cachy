#!/usr/bin/env bash
# Local-agent LLM loop test: start the mock OpenAI server on the host, boot the
# USB ISO (agent=local) in QEMU with a target disk, and confirm the on-machine
# agent runs its scripted turns from the mock until it returns {"done":true}.
# Everything lives in ONE script so the background mock + QEMU survive together
# (sandbox kills bg procs between tool calls).
set -uo pipefail
cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUN=test/run
mkdir -p "$RUN"
SLOG="$RUN/local-agent-serial.log"
MLOG="$RUN/mock-llm.log"
rm -f "$SLOG" "$MLOG" 2>/dev/null || true

# 1. Mock LLM server (guest reaches it via slirp at 10.0.2.2:8901)
python3 usb/mock_llm.py 8901 > "$MLOG" 2>&1 &
MOCKPID=$!
sleep 1.5

# 2. Build the local-agent ISO (agent=local, llm_base_url -> mock)
ISO="$RUN/pixie-local.iso"
PIXIE_MODULES=essential ./usb/build-usb-iso.sh usb/pixie.conf.local "$ISO" \
    > "$RUN/local-build.log" 2>&1 || { echo "BUILD FAILED"; tail -30 "$RUN/local-build.log"; kill "$MOCKPID" 2>/dev/null; exit 1; }
echo "built $ISO ($(du -h "$ISO" | cut -f1))"

# 3. Target disk (96M raw: no qemu-img in sandbox, and 100MiB per-file cap)
QDISK="$RUN/local-agent-disk.img"
truncate -s 0 "$QDISK" 2>/dev/null || true
truncate -s 96M "$QDISK"

# 4. Boot QEMU (ne2k NIC matches the essential module set; no SSH hostfwd needed —
#    the local agent runs entirely inside the guest and talks to the mock LLM)
qemu-system-x86_64 -m 2048 -cpu max \
    -cdrom "$ISO" -boot d \
    -drive file="$QDISK",if=virtio,format=raw \
    -netdev user,id=n0 \
    -device ne2k_pci,netdev=n0 \
    -display none -serial "file:$SLOG" -monitor none &
QPID=$!
cleanup() { kill "$QPID" "$MOCKPID" 2>/dev/null; wait 2>/dev/null; }
trap cleanup EXIT INT TERM

# 5. Wait for the agent to log its DONE line (or time out)
echo "booting; waiting for local agent to reach DONE..."
deadline=$(( $(date +%s) + 300 ))
found=0
while (( $(date +%s) < deadline )); do
    if grep -q "DONE:" "$SLOG" 2>/dev/null; then found=1; break; fi
    sleep 2
done

# 6. Report
echo ""
echo "=== mock-llm transcript ==="
cat "$MLOG" 2>/dev/null
echo ""
echo "=== guest serial log (agent) ==="
cat "$SLOG" 2>/dev/null
echo ""
if (( found )); then
    echo "=== PASS: local agent ran its scripted LLM turns and returned done ==="
else
    echo "=== FAIL: no DONE line in the agent serial log ==="
    exit 1
fi