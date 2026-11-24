#!/bin/bash
# Shared helpers for pixie-cachy agent scripts.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
AUTH_DIR="$PROJECT_DIR/agent-auth"
KF="$AUTH_DIR/agent_ed25519"

SSH_OPTS=(
    -i "$KF"
    -o StrictHostKeyChecking=no
    -o UserKnownHostsFile=/dev/null
    -o ConnectTimeout=10
    -o ServerAliveInterval=30
    -o LogLevel=ERROR
)

# Wait for a target to PXE-boot, appear in dnsmasq leases, and accept SSH.
wait_for_target() {
    local mac="$1" timeout="${2:-300}"
    local lf="/var/lib/dnsmasq.leases"
    echo "Waiting for $mac (timeout ${timeout}s)..."
    local el=0
    while (( el < timeout )); do
        local ip
        ip=$(awk -v m="$mac" 'tolower($3)==tolower(m){print $1}' "$lf" 2>/dev/null | head -1)
        if [[ -n "$ip" ]]; then
            echo "  Lease found: $ip (after ${el}s)"
            for i in $(seq 1 30); do
                if ssh "${SSH_OPTS[@]}" "root@$ip" "echo ok" &>/dev/null; then
                    TARGET_IP="$ip"
                    echo "  SSH ready at $ip"
                    return 0
                fi
                sleep 2
            done
        fi
        sleep 3
        el=$((el + 3))
    done
    echo "ERROR: $mac not reachable within ${timeout}s"
    return 1
}

target_exec() { ssh "${SSH_OPTS[@]}" "root@${TARGET_IP}" "$@"; }
target_cp()   { scp "${SSH_OPTS[@]}" "$1" "root@${TARGET_IP}:$2"; }
