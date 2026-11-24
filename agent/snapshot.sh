#!/bin/bash
set -euo pipefail
# Create a named btrfs snapshot on the target before making changes.
# Usage: ./snapshot.sh "before installing docker"
#        ./snapshot.sh --important "pre-major-update"
source "$(dirname "$0")/lib.sh"

DESC="${1:?Usage: snapshot.sh [--important] \"description\"}"
IMP=""
if [[ "$DESC" == "--important" ]]; then
    IMP="--important"
    DESC="${2:?Need a description after --important}"
fi

echo "Creating snapshot: $DESC"
target_exec "snapper create --type single -d '$DESC' $IMP"
target_exec "snapper list | tail -3"
