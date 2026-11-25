#!/bin/bash
# pixie-cachy local agent: an LLM drives the install ON THIS MACHINE using an
# OpenAI-compatible chat-completions API (OpenRouter, OpenAI, Groq, Ollama, ...).
# Runs inside the throwaway initrd (USB mode) or on the installed system.
set -uo pipefail

CONF=""
for c in /run/pixie/pixie.conf /etc/pixie/pixie.conf; do
    [[ -f $c ]] && { CONF="$c"; break; }
done
[[ -z "$CONF" ]] && { echo "local-agent: no pixie.conf found"; exit 1; }

cfg() {
    local v
    v=$(sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$CONF" | head -1)
    echo "${v:-${2:-}}"
}

BASE_URL=$(cfg llm_base_url https://openrouter.ai/api/v1)
API_KEY=$(cfg llm_api_key "")
MODEL=$(cfg llm_model openai/gpt-4o)
HOSTNAME_C=$(cfg hostname target-01)
DISK_CFG=$(cfg disk auto)
MAX_TURNS=${PIXIE_MAX_TURNS:-30}

[[ -z "$API_KEY" || "$API_KEY" == REPLACE_ME ]] && { echo "local-agent: llm_api_key not set"; exit 1; }
BASE_URL="${BASE_URL%/}"
LOG=/var/log/pixie-agent.log
MSGFILE=$(mktemp)
jq -n '[]' > "$MSGFILE"

log() { echo "[pixie-agent] $*" | tee -a "$LOG"; }

# Device of the boot medium (from /proc/mounts on /media) — must never be touched
MEDIUM_DEV=$(awk '$2=="/media"{print $1}' /proc/mounts 2>/dev/null)

ENV_INFO=$( {
    echo "uname: $(uname -a)"
    echo "disks (NAME SIZE TYPE MODEL RM):"
    lsblk -dnpo NAME,SIZE,TYPE,MODEL,REMovable 2>/dev/null | sed 's/^/  /'
    echo "network: $(ip -4 -o addr show 2>/dev/null | awk '{print $2, $4}' | tr '\n' ' ')"
    echo "config ($CONF), api key masked:"
    sed 's/^llm_api_key.*/llm_api_key = ***masked***/' "$CONF" | sed 's/^/  /'
} )

SYSTEM_PROMPT=$(cat <<EOF
You are the pixie agent, a pragmatic Linux install technician running inside a
throwaway initrd (tmpfs) on a brand-new machine. Everything you do is safe to
redo except disk writes.

Your goal: verify hardware and configuration, then run:
    /usr/local/bin/provision.sh <disk> <hostname>
which installs CachyOS (btrfs subvolumes + snapper snapshots) and FINISHES BY
REBOOTING the machine. That reboot is the expected success state — once you
have issued that command, reply done.

Environment:
$ENV_INFO

Rules:
- Reply with ONLY one JSON object per turn, no prose outside it.
  To run a command: {"thought": "...", "command": "<single shell command>"}
  When finished:    {"done": true, "summary": "..."}
- The install disk comes from config (disk= above). If 'auto', pick the
  LARGEST non-removable disk from lsblk. NEVER choose a removable/USB device,
  never touch $MEDIUM_DEV or any /dev/sr* device, never partition a disk you
  have not verified.
- Never create users or passwords. The system is managed by SSH key only.
- If provision.sh fails, diagnose from its output and retry the specific step
  manually (partitioning, btrfs, pacstrap, ...) before re-running it.
- Commands may run a long time (pacstrap: up to 15 minutes). That is normal.
EOF
)

jq -n --arg s "$SYSTEM_PROMPT" '[{role:"system", content:$s}]' > "$MSGFILE"
log "model=$MODEL api=$BASE_URL turns<=$MAX_TURNS"

append_msg() { # append_msg <role> <content>
    local tmp; tmp=$(mktemp)
    jq --arg r "$1" --arg c "$2" '. + [{role:$r, content:$c}]' "$MSGFILE" > "$tmp" && mv "$tmp" "$MSGFILE"
}

for turn in $(seq 1 "$MAX_TURNS"); do
    log "--- turn $turn ---"
    resp=$(curl -fsS --max-time 300 "$BASE_URL/chat/completions" \
        -H "Authorization: Bearer $API_KEY" -H 'Content-Type: application/json' \
        -d "$(jq -n --arg m "$MODEL" --argjson msgs "$(cat $MSGFILE)" \
             '{model:$m, messages:$msgs, temperature:0.2}')" 2>>"$LOG") || {
        log "API error (turn $turn); retrying next turn"
        append_msg user "(api call failed; please continue with the same plan)"
        continue
    }
    content=$(echo "$resp" | jq -r '.choices[0].message.content // empty' 2>/dev/null)
    if [[ -z "$content" ]]; then log "empty/invalid reply: $(echo "$resp" | head -c 300)"; continue; fi
    log "model: $content"

    # Extract the JSON object. Primary: parse the content as-is (the agent is
    # told to reply with ONLY one JSON object). Fallback: strip ```json fence
    # lines, then retry. Note: jq exits 0 on EMPTY input, so detect failure by
    # checking for an empty result, not by exit code.
    obj=$(printf '%s' "$content" | jq -c '.' 2>/dev/null) || obj=""
    if [[ -z "$obj" ]]; then
        obj=$(printf '%s' "$content" | sed '/^[[:space:]]*```/d' | jq -c '.' 2>/dev/null) || obj=""
    fi
    if [[ -z "$obj" ]]; then
        append_msg user "Your reply was not valid JSON. Reply again with ONLY the JSON object."
        continue
    fi

    if echo "$obj" | jq -e '.done' &>/dev/null; then
        log "DONE: $(echo "$obj" | jq -r '.summary')"
        exit 0
    fi

    cmd=$(echo "$obj" | jq -r '.command // empty')
    thought=$(echo "$obj" | jq -r '.thought // empty')
    [[ -z "$cmd" ]] && { append_msg user 'No "command" field. Provide one, or set done=true.'; continue; }

    # Safety guard: never touch the boot medium
    if [[ -n "$MEDIUM_DEV" && "$cmd" == *"$MEDIUM_DEV"* ]] || [[ "$cmd" == *'/dev/sr'* ]]; then
        log "BLOCKED (boot medium): $cmd"
        append_msg user "BLOCKED: you may not touch the boot medium ($MEDIUM_DEV, /dev/sr*). Choose another action."
        continue
    fi

    log "run: $cmd"
    timeout_s=300; [[ "$cmd" == *provision* || "$cmd" == *pacstrap* ]] && timeout_s=2700
    out=$(timeout "$timeout_s" bash -c "$cmd" 2>&1)
    rc=$?
    # Trim huge outputs, keep the tail (errors are usually at the end)
    if (( ${#out} > 6000 )); then out="...[truncated]...\n${out: -6000}"; fi
    log "exit=$rc output:
$out"
    append_msg user "command exited $rc. output:\n$out"
done

log "gave up after $MAX_TURNS turns"
exit 1
