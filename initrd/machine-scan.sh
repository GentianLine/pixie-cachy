#!/bin/bash
# machine-scan.sh — READ-ONLY analysis of the target machine + a proposed plan.
#
# This is the "the agent gets all that info, analyzes the current machine" step.
# It inspects the real hardware (disks, existing filesystems, network) and emits:
#   * a human-readable summary on stdout, and
#   * a machine-readable plan at /run/pixie/plan.json
#
# It makes NO destructive decisions — it only PROPOSES. The agent (human over SSH,
# or the LLM in USB local mode) shows this plan to the user and asks for changes
# before anything runs provision.sh. OS/filesystem/layout are emitted as fields so
# they can be overridden later without changing install code; today they carry our
# good defaults (CachyOS on btrfs).
#
# No jq dependency: JSON is emitted by hand (values are simple device/host names).
set -uo pipefail

RUN=/run/pixie
mkdir -p "$RUN"
PLAN_JSON="$RUN/plan.json"

MEDIUM_DEV=$(awk '$2=="/media"{print $1}' /proc/mounts 2>/dev/null)
HOST_HINT=""
for c in /run/pixie/pixie.conf /etc/pixie/pixie.conf; do
    [[ -f "$c" ]] && { HOST_HINT=$(sed -n 's/^[[:space:]]*hostname[[:space:]]*=[[:space:]]*//p' "$c" | head -1); break; }
done
[[ -z "$HOST_HINT" ]] && HOST_HINT=$(cat /proc/cmdline 2>/dev/null | grep -oP 'cachy_pixie\.host=\K[^ ]+' || true)

declare -a D_NAMES=() D_SIZES=() D_TYPES=() D_MODELS=() D_RM=()
# Read whole disks from plain `lsblk -d -b` (default columns are always present):
#   NAME MAJ:MIN RM SIZE RO TYPE [MOUNTPOINTS]
# The minimal initrd's lsblk rejects named -o columns like REM/REMovable, and it has
# no working /dev/fd, so we use default columns read from a temp file.
LSBLK_TMP=$(mktemp)
lsblk -d -b > "$LSBLK_TMP" 2>/dev/null || true
while read -r name _majmin rmc size ro type _rest; do
    [[ -z "$name" ]] && continue
    D_NAMES+=("$name"); D_SIZES+=("$size"); D_TYPES+=("$type")
    D_MODELS+=(""); D_RM+=("$rmc")
done < "$LSBLK_TMP"
rm -f "$LSBLK_TMP"

# A disk counts as "in use" if it or any of its partitions is a mount source.
disk_mounted() {
    local base=${1#/dev/}
    grep -qE "^/dev/$base([0-9]+)? " /proc/mounts 2>/dev/null && return 0 || return 1
}

WARN=()
REC="" REC_SIZE=0
CFG_DISK=$(for c in /run/pixie/pixie.conf /etc/pixie/pixie.conf; do
    [[ -f "$c" ]] && { sed -n 's/^[[:space:]]*disk[[:space:]]*=[[:space:]]*//p' "$c" | head -1; break; }
done)

for i in "${!D_NAMES[@]}"; do
    name=${D_NAMES[$i]}; size=${D_SIZES[$i]:-0}; type=${D_TYPES[$i]}; rm=${D_RM[$i]:-0}
    [[ "$type" == "disk" ]] || continue
    case "$name" in sr*|loop*|ram*) continue ;; esac
    if [[ -n "$MEDIUM_DEV" && "$name" == "$MEDIUM_DEV"* ]]; then
        WARN+=("skipped $name (boot medium)"); continue
    fi
    [[ "$rm" == "1" ]] && { WARN+=("skipped $name (removable)"); continue; }
    if disk_mounted "$name"; then
        WARN+=("skipped $name (already mounted / has an OS)"); continue
    fi
    if (( size > REC_SIZE )); then REC="/dev/$name"; REC_SIZE=$size; fi
done

# Honour an explicit disk from config when it's a valid whole disk.
if [[ -n "$CFG_DISK" && "$CFG_DISK" != "auto" ]]; then
    base=${CFG_DISK#/dev/}
    for i in "${!D_NAMES[@]}"; do
        if [[ "${D_NAMES[$i]}" == "$base" && "${D_TYPES[$i]}" == "disk" ]]; then
            REC="$CFG_DISK"; REC_SIZE=${D_SIZES[$i]:-0}
        fi
    done
    [[ -z "$REC" ]] && WARN+=("requested disk '$CFG_DISK' not found; using recommendation")
fi
[[ -n "$REC" ]] || WARN+=("no non-removable whole disk found to install onto")

# ---------------------------------------------------------------------------
# Hostname suggestions (incl. "cute names" for people who don't want to think)
# ---------------------------------------------------------------------------
CUTE=(wisp ember flicker glimmer sprig twinkle briar clover wren hazel fern marigold)
SUGGEST=()
[[ -n "$HOST_HINT" ]] && SUGGEST+=("$HOST_HINT")
for c in "${CUTE[@]}"; do SUGGEST+=("$c"); done
declare -A _seen=(); HOST_SUGG=()
for s in "${SUGGEST[@]}"; do [[ -z "${_seen[$s]:-}" ]] && { _seen[$s]=1; HOST_SUGG+=("$s"); }; done

DEFAULT_HOST="${HOST_SUGG[0]:-target-01}"

# ---------------------------------------------------------------------------
# The plan (our good defaults for os/fs/layout; overridable later)
# ---------------------------------------------------------------------------
OS="cachyos"
FS="btrfs"
SUBVOLS=(@ @home @root @srv @cache @log @tmp)
SNAP_LIMIT=20; SNAP_IMPORTANT=5

NET_INFO=$(ip -4 -o addr show 2>/dev/null | awk '{print $2, $4}' | tr '\n' ' ')
MEM_GB=$(awk '/MemTotal/{print int($2/1048576)}' /proc/meminfo 2>/dev/null || echo 0)
CPU_MEM="cpu=$(grep -c ^processor /proc/cpuinfo 2>/dev/null) cores, mem=${MEM_GB} GB"

json_arr() { local out="" v; for v in "$@"; do [[ -n "$out" ]] && out+=", "; out+="\"$v\""; done; echo "[$out]"; }

# ---------------------------------------------------------------------------
# Pretty summary (stdout)
# ---------------------------------------------------------------------------
echo "=== pixie-cachy machine scan (read-only — nothing changed) ==="
echo "disks:"
if lsblk 2>/dev/null | sed 's/^/  /'; then :; fi
echo ""
echo "recommended install disk : ${REC:-<none found>}"
[[ -n "$REC" ]] && echo "  (size: $(awk -v s="$REC_SIZE" 'BEGIN{printf "%.1f GiB", s/1073741824}'))"
echo "hostname                 : $DEFAULT_HOST   (suggestions: ${HOST_SUGG[*]:-none})"
echo "os / filesystem          : $OS on $FS (default — overridable later)"
echo "network                  : ${NET_INFO:-<none>}"
echo "$CPU_MEM"
for w in "${WARN[@]}"; do echo "  note: $w"; done
echo ""

# ---------------------------------------------------------------------------
# plan.json (manual JSON; values are simple, no escaping hazards)
# ---------------------------------------------------------------------------
DISKS_JSON=""
for i in "${!D_NAMES[@]}"; do
    name=${D_NAMES[$i]}; size=${D_SIZES[$i]:-0}; type=${D_TYPES[$i]}; model=${D_MODELS[$i]:-}; rm=${D_RM[$i]:-0}
    gibs=$(awk -v s="$size" 'BEGIN{printf "%.1f", s/1073741824}')
    mnt=$(awk -v d="/dev/${name#/dev/}" '$1==d || $1 ~ "^" d "[0-9]+$" {print $2; exit}' /proc/mounts 2>/dev/null)
    [[ -z "$DISKS_JSON" ]] || DISKS_JSON+=", "
    DISKS_JSON+="{\"name\":\"$name\",\"size_gib\":$gibs,\"type\":\"$type\",\"removable\":$([[ $rm == 1 ]] && echo true || echo false)"
    [[ -n "$model" ]] && DISKS_JSON+=",\"model\":\"$model\""
    [[ -n "$mnt"   ]] && DISKS_JSON+=",\"mounted_at\":\"$mnt\""
    DISKS_JSON+="}"
done

WARN_JSON=""
for w in "${WARN[@]}"; do [[ -z "$WARN_JSON" ]] || WARN_JSON+=", "; WARN_JSON+="\"$w\""; done

cat > "$PLAN_JSON" <<JSON
{
  "schema": "pixie-plan/v1",
  "generated_by": "machine-scan.sh",
  "disk": "${REC:-}",
  "hostname": "$DEFAULT_HOST",
  "hostname_suggestions": $(json_arr "${HOST_SUGG[@]}"),
  "os": "$OS",
  "fs": "$FS",
  "subvolumes": $(json_arr "${SUBVOLS[@]}"),
  "snapper": {"number_limit": $SNAP_LIMIT, "important": $SNAP_IMPORTANT},
  "boot_medium": "${MEDIUM_DEV:-}",
  "network": "${NET_INFO:-}",
  "cpu_mem": "$CPU_MEM",
  "disks": [$DISKS_JSON],
  "warnings": [$WARN_JSON]
}
JSON

echo "plan written to $PLAN_JSON"
exit 0
