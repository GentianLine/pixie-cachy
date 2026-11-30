#!/bin/bash
# pixie-cachy local agent: an LLM drives the install ON THIS MACHINE using an
# OpenAI-compatible chat-completions API (OpenRouter, OpenAI, Groq, Ollama, ...).
# Runs inside the throwaway initrd (USB mode) or on the installed system.
#
# Flow (analyze -> plan -> confirm -> install):
#   A. run machine-scan.sh (read-only) to learn about the real hardware
#   B. ask the LLM for a proposed plan {disk, hostname} (it may inspect read-only first)
#   C. show the plan and WAIT for the user's decision in /run/pixie/decision
#      (approve [hostname=.. disk=..]  or  abort) — set it over SSH or the console
#   D. run provision.sh with the approved plan (or, if dry_run=1, just log it)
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
MAX_TURNS=${PIXIE_MAX_TURNS:-30}
CONFIRM_TIMEOUT=${PIXIE_CONFIRM_TIMEOUT:-1800}
DRY_RUN=$(cfg dry_run 0)

[[ -z "$API_KEY" || "$API_KEY" == REPLACE_ME ]] && { echo "local-agent: llm_api_key not set"; exit 1; }
BASE_URL="${BASE_URL%/}"
LOG=/var/log/pixie-agent.log
MSGFILE=$(mktemp)
RUN=/run/pixie
mkdir -p "$RUN"
DECISION_FILE="$RUN/decision"
PLAN_JSON="$RUN/plan.json"

log() { echo "[pixie-agent] $*" | tee -a "$LOG"; }

# Device of the boot medium (from /proc/mounts on /media) — must never be touched
MEDIUM_DEV=$(awk '$2=="/media"{print $1}' /proc/mounts 2>/dev/null)

# ---- Phase A: analyze the machine (read-only) ---------------------------------
log "phase A: scanning machine (read-only)"
SCAN_OUT=$(/usr/local/bin/machine-scan.sh 2>&1 || true)
echo "$SCAN_OUT"
if [[ ! -f "$PLAN_JSON" ]]; then log "WARNING: machine-scan did not produce $PLAN_JSON"; fi
RECDISK=$(sed -n 's/^  "disk": "\([^"]*\)",/\1/p' "$PLAN_JSON" 2>/dev/null | head -1)
DEF_HOST=$(sed -n 's/^  "hostname": "\([^"]*\)",/\1/p' "$PLAN_JSON" 2>/dev/null | head -1)
[[ -z "$DEF_HOST" ]] && DEF_HOST=target-01

# ---- Phase B: ask the LLM for a proposed plan ----------------------------------
ENV_INFO=$( {
    echo "uname: $(uname -a)"
    echo "--- machine-scan output ---"
    echo "$SCAN_OUT"
    echo "--- config ($CONF), api key masked ---"
    sed 's/^llm_api_key.*/llm_api_key = ***masked***/' "$CONF" | sed 's/^/  /'
} )

SYSTEM_PROMPT=$(cat <<EOF
You are the pixie agent, a pragmatic Linux install technician running inside a
throwaway initrd (tmpfs) on a brand-new machine. You will NOT run the install
yourself — a separate step does that AFTER the user confirms your plan. So:

1. Analyze the machine from the scan below. You MAY first run READ-ONLY
   inspection commands if you need more detail, e.g.:
       {"thought": "...", "command": "lsblk -f"}        (never destructive)
2. When ready, return your proposed plan and STOP:
       {"plan": {"disk": "/dev/sdX", "hostname": "wisp"}, "summary": "..."}

Rules:
- Reply with ONLY one JSON object per turn, no prose outside it.
- Choose the install disk: NEVER the boot medium ($MEDIUM_DEV), never a removable
  or /dev/sr* device, prefer the largest clean disk. If unsure, use the scan's
  recommendation.
- Pick a hostname (lowercase, no spaces). You may use one of these suggestions or
  invent a tasteful one: $DEF_HOST (more in plan.json).
- Do NOT run provision.sh, mkfs, sfdisk, pacstrap, or anything that writes to a disk.
EOF
)

jq -n --arg s "$SYSTEM_PROMPT" '[{role:"system", content:$s}]' > "$MSGFILE"
log "phase B: model=$MODEL api=$BASE_URL — requesting a plan"

append_msg() { local tmp; tmp=$(mktemp); jq --arg r "$1" --arg c "$2" '. + [{role:$r, content:$c}]' "$MSGFILE" > "$tmp" && mv "$tmp" "$MSGFILE"; }
ask_llm() {
    curl -fsS --max-time 300 "$BASE_URL/chat/completions" \
        -H "Authorization: Bearer $API_KEY" -H 'Content-Type: application/json' \
        -d "$(jq -n --arg m "$MODEL" --argjson msgs "$(cat $MSGFILE)" '{model:$m, messages:$msgs, temperature:0.2}')" 2>>"$LOG" || true
}

PLAN_DISK=""; PLAN_HOST=""
for attempt in $(seq 1 "$MAX_TURNS"); do
    log "--- plan turn $attempt ---"
    resp=$(ask_llm)
    content=$(echo "$resp" | jq -r '.choices[0].message.content // empty' 2>/dev/null)
    if [[ -z "$content" ]]; then log "empty/invalid reply"; append_msg user "(no valid reply; please continue)"; continue; fi
    log "model: $content"
    obj=$(printf '%s' "$content" | jq -c '.' 2>/dev/null) || obj=""
    if [[ -z "$obj" ]]; then obj=$(printf '%s' "$content" | sed '/^[[:space:]]*```/d' | jq -c '.' 2>/dev/null) || obj=""; fi
    if [[ -z "$obj" ]]; then append_msg user "Your reply was not valid JSON. Reply again with ONLY one JSON object."; continue; fi

    # Plan given?
    d=$(echo "$obj" | jq -r '.plan.disk // empty' 2>/dev/null)
    h=$(echo "$obj" | jq -r '.plan.hostname // empty' 2>/dev/null)
    if [[ -n "$d" && -n "$h" ]]; then
        PLAN_DISK="$d"; PLAN_HOST="$h"
        log "proposed plan: disk=$d hostname=$h — $(echo "$obj" | jq -r '.summary // ""')"
        break
    fi

    # Or an inspection command?
    cmd=$(echo "$obj" | jq -r '.command // empty' 2>/dev/null)
    if [[ -n "$cmd" ]]; then
        if [[ -n "$MEDIUM_DEV" && "$cmd" == *"$MEDIUM_DEV"* ]] || [[ "$cmd" == *'/dev/sr'* ]]; then
            log "BLOCKED (boot medium): $cmd"; append_msg user "BLOCKED: you may not touch the boot medium ($MEDIUM_DEV, /dev/sr*). Give me your plan instead."; continue
        fi
        log "inspect: $cmd"
        out=$(timeout 120 bash -c "$cmd" 2>&1); rc=$?
        if (( ${#out} > 4000 )); then out="${out: -4000}"; fi
        append_msg user "command exited $rc. output:\n$out"
        continue
    fi

    append_msg user 'I need your plan now: return {"plan":{"disk","hostname"},"summary"}.'
done

# Fallback to the scan's defaults if the LLM never produced a plan
if [[ -z "$PLAN_DISK" ]]; then PLAN_DISK="${RECDISK:-AUTO}"; fi
if [[ -z "$PLAN_HOST" ]]; then PLAN_HOST="$DEF_HOST"; fi
log "final plan: disk=$PLAN_DISK hostname=$PLAN_HOST"

# ---- Phase C: show the plan and wait for the user's decision -------------------
# Refresh plan.json so it reflects the disk/hostname we will actually use.
if [[ -f "$PLAN_JSON" ]]; then
    sed -i -e "s/^  \"disk\": .*/  \"disk\": \"$PLAN_DISK\",/" \
          -e "s/^  \"hostname\": .*/  \"hostname\": \"$PLAN_HOST\",/" "$PLAN_JSON" 2>/dev/null || true
fi

log "phase C: showing plan — waiting for decision in $DECISION_FILE (timeout ${CONFIRM_TIMEOUT}s)"
{
    echo ""
    echo "================ pixie-cachy PLAN ================"
    echo "  install disk : $PLAN_DISK"
    echo "  hostname     : $PLAN_HOST"
    echo "  os / fs      : cachyos on btrfs (default — overridable later)"
    echo "  machine scan : see above; full plan in $PLAN_JSON"
    echo "---------------------------------------------------"
    echo "To PROCEED, write 'approve' to $DECISION_FILE, e.g.:"
    echo "    echo approve > $DECISION_FILE"
    echo "To change something:   echo 'approve hostname=other disk=/dev/sdb' > $DECISION_FILE"
    echo "To CANCEL the install:  echo abort > $DECISION_FILE"
    echo "==============================================="
} | tee -a "$LOG"

FINAL_DISK="$PLAN_DISK"; FINAL_HOST="$PLAN_HOST"
now=$(date +%s); deadline=$(( now + CONFIRM_TIMEOUT ))
while (( $(date +%s) < deadline )); do
    if [[ -f "$DECISION_FILE" ]]; then break; fi
    sleep 2
done

if [[ ! -f "$DECISION_FILE" ]]; then
    log "no decision within ${CONFIRM_TIMEOUT}s — not installing. System stays up; write to $DECISION_FILE and re-run the agent."
    exit 1
fi

DECISION=$(cat "$DECISION_FILE")
log "decision: $DECISION"
first=${DECISION%% *}
if [[ "$first" != "approve" ]]; then
    log "decision was not 'approve' (got '$first') — not installing."
    exit 1
fi
for kv in $DECISION; do
    case "$kv" in
        hostname=*) FINAL_HOST="${kv#hostname=}" ;;
        disk=*)     FINAL_DISK="${kv#disk=}" ;;
    esac
done
log "approved — will install disk=$FINAL_DISK hostname=$FINAL_HOST"

# ---- Phase D: install (or dry-run) ---------------------------------------------
if [[ "$DRY_RUN" == "1" ]]; then
    log "phase D: DRY-RUN — would run: provision.sh $FINAL_DISK $FINAL_HOST"
    echo "[pixie-agent] DRY-RUN OK: provision.sh $FINAL_DISK $FINAL_HOST" | tee -a "$LOG"
    exit 0
fi

log "phase D: installing (this reboots the machine)..."
echo "[pixie-agent] INSTALL: provision.sh $FINAL_DISK $FINAL_HOST" | tee -a "$LOG"
/usr/local/bin/provision.sh "$FINAL_DISK" "$FINAL_HOST"
log "provision.sh returned (expected: it reboots)"
