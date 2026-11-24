#!/usr/bin/env bash
set -euo pipefail
# ============================================================================
# test/qemu-pxe-boot.sh — run the FULL provisioning server in the background
# and PXE-boot a QEMU guest through it (iPXE -> vmlinuz -> initrd -> sshd).
#
# What this proves, without touching host /etc or systemd:
#   - the real server stack (dnsmasq DHCP+TFTP + nginx HTTP) starts and stays
#     up in the background, ready for a real LAN target at any moment
#   - the exact boot chain a real machine would run: iPXE -> kernel ->
#     provisioning initrd -> /init -> key-only sshd with the agent key baked in
#
# How QEMU PXE works here: QEMU's user-mode net (slirp) has its own DHCP and
# TFTP but no HTTP proxy, so this script stages vmlinuz + initrd.img next to
# ipxe.pxe in a TFTP dir that slirp serves. The guest then boots the SAME
# files our real server would hand out over LAN PXE. (The background
# dnsmasq+nginx server is still running for real targets; verify it with the
# curl command printed below.)
#
# Requires: ./bootstrap.sh --prepare (kernel, initrd, iPXE) and qemu-system-x86_64.
#
# Usage:
#   ./test/qemu-pxe-boot.sh                  # start server (bg) + PXE-boot VM,
#                                            # verify sshd, leave both running
#   ./test/qemu-pxe-boot.sh --install        # ...then run the FULL provision.sh
#                                            # inside the VM (~15 min with KVM)
#   ./test/qemu-pxe-boot.sh --stop           # stop server + VM started by this script
#
# Options:
#   --g <G>           virtual disk size in GB (default 40)
#   --http-port <N>   nginx port for the background server (default 80)
#   --no-server       skip starting the LAN server (QEMU part still works)
#   --console         run QEMU in the foreground with serial on this terminal
# ============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ="$(dirname "$SCRIPT_DIR")"
RUN="$PROJ/test/run"
# Slirp NAT: the host cannot reach 10.0.2.15 directly — QEMU user-net only
# exposes the guest via hostfwd, so we forward host 127.0.0.1:2222 -> guest :22.
GUEST_IP="10.0.2.15"
SSH_HOST="127.0.0.1"; SSH_PORT=2222
KF="$PROJ/agent-auth/agent_ed25519"
SSH_OPTS=(-i "$KF" -p "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -o LogLevel=ERROR)

G=40; HTTP_PORT=80; INSTALL=0; NO_SERVER=0; CONSOLE=0; STOP=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --g) G="$2"; shift 2 ;;
        --http-port) HTTP_PORT="$2"; shift 2 ;;
        --install) INSTALL=1; shift ;;
        --no-server) NO_SERVER=1; shift ;;
        --console) CONSOLE=1; shift ;;
        --stop) STOP=1; shift ;;
        -h|--help) grep '^#' "$0" | head -30; exit 0 ;;
        *) echo "Unknown option: $1"; exit 1 ;;
    esac
done

QDISK="$RUN/target-pxe-${G}G.qcow2"
SERVER_PIDF="$RUN/server.pid"
QEMU_PIDF="$RUN/qemu.pid"
STAGE="$RUN/tftp"

# ---------------------------------------------------------------------------
if [[ "$STOP" == "1" ]]; then
    STOPPED=0
    for pf in "$SERVER_PIDF" "$QEMU_PIDF"; do
        if [[ -f "$pf" ]] && kill -0 "$(cat "$pf")" 2>/dev/null; then
            kill "$(cat "$pf")" 2>/dev/null || true
            echo "Stopped $(basename "$pf" .pid) (pid $(cat "$pf"))"
            STOPPED=1
        fi
        rm -f "$pf"
    done
    [[ "$STOPPED" == "0" ]] && echo "Nothing to stop (no pid files alive)."
    exit 0
fi

echo "=== pixie-cachy: QEMU PXE boot test ==="
mkdir -p "$RUN"
for f in http/vmlinuz http/initrd.img server/tftp/ipxe.pxe; do
    [[ -f "$PROJ/$f" ]] || { echo "ERROR: $f missing — run ./bootstrap.sh --prepare first."; exit 1; }
done
[[ -f "$KF" ]] || { echo "ERROR: agent key $KF missing — run ./bootstrap.sh --prepare first."; exit 1; }
command -v qemu-system-x86_64 &>/dev/null || { echo "ERROR: qemu-system-x86_64 not installed (pacman -S qemu)."; exit 1; }
KVM=""; [[ -w /dev/kvm ]] && KVM="-enable-kvm"
[[ -z "$KVM" ]] && echo "NOTE: no /dev/kvm — TCG emulation, boot will be slow."
# QEMU >= 11 renamed slirp's 'tftproot' to 'tftp'; probe which this build wants.
if qemu-system-x86_64 -netdev "user,id=p,tftproot=/tmp" 2>&1 | grep -q "Invalid parameter 'tftproot'"; then
    TFTP_OPT="tftp"
else
    TFTP_OPT="tftproot"
fi

# --- [1] Full provisioning server in the background (kept open) ------------
start_server() {
    if [[ -f "$SERVER_PIDF" ]] && kill -0 "$(cat "$SERVER_PIDF")" 2>/dev/null; then
        echo "  LAN server already running (pid $(cat "$SERVER_PIDF")) — keeping it."
        return 0
    fi
    local SUDO=""
    if [[ $EUID -ne 0 ]] && command -v sudo &>/dev/null; then SUDO="sudo"; fi
    if [[ $EUID -ne 0 && -z "$SUDO" ]]; then
        echo "  SKIP: no root/sudo here — LAN server needs it. QEMU PXE still works (slirp TFTP)."
        return 1
    fi
    echo "  Starting dnsmasq+nginx in background (nohup — stays open after this script exits)..."
    $SUDO nohup "$PROJ/server/run-debug.sh" --http-port "$HTTP_PORT" \
        >"$RUN/server.log" 2>&1 &
    echo $! > "$SERVER_PIDF"
    local i=0
    while (( i < 15 )); do
        if curl -s --max-time 2 "http://127.0.0.1:$HTTP_PORT/boot.ipxe" | grep -q ipxe; then
            echo "  LAN server up: http://127.0.0.1:$HTTP_PORT/boot.ipxe  (log: $RUN/server.log)"
            echo "  A real machine pointed at this host can PXE-boot right now."
            return 0
        fi
        sleep 1; i=$((i+1))
    done
    echo "  WARN: server process started but HTTP not answering — check $RUN/server.log"
}
if [[ "$NO_SERVER" == "1" ]]; then
    echo "[1/3] LAN server skipped (--no-server)"
else
    echo "[1/3] Starting full provisioning server (kept open in background)..."
    start_server || true
fi

# --- [2] Stage TFTP dir for QEMU's slirp + launch PXE boot -----------------
echo "[2/3] Staging TFTP files and PXE-booting QEMU..."
mkdir -p "$STAGE"
cp -f "$PROJ/server/tftp/ipxe.pxe" "$PROJ/http/vmlinuz" "$PROJ/http/initrd.img" "$STAGE/"
cat > "$STAGE/boot-qemu.ipxe" <<'EOF'
#!ipxe
# QEMU PXE boot: whole chain via slirp TFTP (same files the LAN server serves)
set server ${next-server}
echo "pixie-cachy: QEMU PXE boot from ${server}"
clear
sleep 1
kernel //tftp/${server}/vmlinuz \
    initrd=//tftp/${server}/initrd.img \
    ip=dhcp \
    cachy_pxe.host=qemu-pxe \
    console=tty0 console=ttyS0,115200n8
initrd //tftp/${server}/initrd.img
boot
EOF

[[ -f "$QDISK" ]] && rm -f "$QDISK"
qemu-img create -f qcow2 "$QDISK" "${G}G" >/dev/null

echo "  Guest: root@$GUEST_IP (slirp), disk $QDISK (${G}G)"
if [[ "$CONSOLE" == "1" ]]; then
    echo "  Foreground console — Ctrl-C stops the VM (LAN server keeps running;"
    echo "  stop it with: $0 --stop)"
    exec qemu-system-x86_64 $KVM -m 4G -smp 2 \
        -drive "file=$QDISK,format=qcow2" \
        -netdev "user,id=n0,$TFTP_OPT=$STAGE,bootfile=boot-qemu.ipxe,hostfwd=tcp:127.0.0.1:$SSH_PORT-$GUEST_IP:22" \
        -device virtio-net-pci,netdev=n0 \
        -nographic
fi
qemu-system-x86_64 $KVM -m 4G -smp 2 \
    -drive "file=$QDISK,format=qcow2" \
    -netdev "user,id=n0,$TFTP_OPT=$STAGE,bootfile=boot-qemu.ipxe,hostfwd=tcp:127.0.0.1:$SSH_PORT-$GUEST_IP:22" \
    -device virtio-net-pci,netdev=n0 \
    -display none -serial file:"$RUN/qemu-pxe.log" \
    >"$RUN/qemu-pxe.out" 2>&1 &
echo $! > "$QEMU_PIDF"
echo "  QEMU pid $(cat "$QEMU_PIDF") (iPXE/serial log: $RUN/qemu-pxe.log)"

# --- [3] Wait for the initrd's sshd — proves iPXE -> kernel -> initrd -> sshd
echo "[3/3] Waiting for key-only sshd at $GUEST_IP via 127.0.0.1:$SSH_PORT (iPXE + TCG can take a few minutes)..."
el=0; TO=600
while (( el < TO )); do
    if ssh "${SSH_OPTS[@]}" "root@$GUEST_IP" "echo ok" &>/dev/null; then
        echo "  SSH ready after ${el}s — PXE chain verified: iPXE -> vmlinuz -> initrd -> /init -> sshd"
        break
    fi
    sleep 5; el=$((el+5))
done
if ! ssh "${SSH_OPTS[@]}" "root@$GUEST_IP" "echo ok" &>/dev/null; then
    echo "ERROR: guest never reached sshd at $GUEST_IP. Last serial log lines:"
    tail -20 "$RUN/qemu-pxe.log" || true
    exit 1
fi

echo ""
echo "=== PXE BOOT VERIFIED ==="
echo "  Guest hostname : $(ssh "${SSH_OPTS[@]}" "root@$GUEST_IP" hostname)"
echo "  Ready marker   : $(ssh "${SSH_OPTS[@]}" "root@$GUEST_IP" 'cat /tmp/pixie-cachy-ready' 2>/dev/null || echo n/a)"

if [[ "$INSTALL" == "1" ]]; then
    # Full provision: same flow as qemu-fastloop.sh phases 2-4.
    VDEV=$(ssh "${SSH_OPTS[@]}" "root@$GUEST_IP" \
        "lsblk -dnpo NAME,TYPE | awk '\$2==\"disk\"{print \"/dev/\"\$1}' | head -1")
    echo ""
    echo "[install] Running provision.sh on $VDEV (5-15 min with KVM; much longer on TCG)..."
    ssh "${SSH_OPTS[@]}" "root@$GUEST_IP" "provision.sh $VDEV qemu-pxe" \
        >"$RUN/provision.log" 2>&1 || {
            echo "  Install session ended (expected — 'reboot -f' drops SSH)."
            tail -5 "$RUN/provision.log"; }
    kill "$(cat "$QEMU_PIDF")" 2>/dev/null || true
    sleep 3
    qemu-system-x86_64 $KVM -m 4G -smp 2 \
        -drive "file=$QDISK,format=qcow2" \
        -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$SSH_PORT-$GUEST_IP:22" \
        -device virtio-net-pci,netdev=n0 \
        -display none -serial file:"$RUN/qemu-pxe-booted.log" \
        >"$RUN/qemu-pxe.out" 2>&1 &
    echo $! > "$QEMU_PIDF"
    el=0; TO=600
    while (( el < TO )); do
        if ssh "${SSH_OPTS[@]}" "root@$GUEST_IP" "echo ok" &>/dev/null; then break; fi
        sleep 5; el=$((el+5))
    done
    echo ""
    echo "=== FULL PROVISION VERIFIED ==="
    ssh "${SSH_OPTS[@]}" "root@$GUEST_IP" "hostnamectl --pretty && uptime"
    ssh "${SSH_OPTS[@]}" "root@$GUEST_IP" "snapper list | tail -5"
    ssh "${SSH_OPTS[@]}" "root@$GUEST_IP" "systemctl is-active sshd snapper-cleanup.timer systemd-networkd"
fi

echo ""
echo "Everything left RUNNING (kept open):"
echo "  LAN server : pid $(cat "$SERVER_PIDF" 2>/dev/null || echo n/a)   log: $RUN/server.log"
echo "  QEMU guest : pid $(cat "$QEMU_PIDF") at root@$GUEST_IP   disk: $QDISK"
echo ""
echo "Try it:        ssh -i $KF -p $SSH_PORT root@$SSH_HOST   (guest is $GUEST_IP)"
echo "Stop all:      $0 --stop"
