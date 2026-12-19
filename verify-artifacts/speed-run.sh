#!/usr/bin/env bash
# speed-run.sh RUNID — run dsh-start.sh with per-line wall timestamps
set -u
RID="$1"
TS="/tmp/speed-$RID.ts.log"
: > "$TS"
cd /workspace/tgoskits
echo "RUN_START $RID $(date +%s.%N) mem_Cached_kb=$(grep -m1 '^Cached:' /proc/meminfo | tr -s ' ' | cut -d' ' -f2)" >> "$TS"
bash "/workspace/tgoskits/verify-artifacts/dsh-start-coldhot.sh" 2>&1 | while IFS= read -r line; do printf '%s %s\n' "$(date +%s.%N)" "$line" >> "$TS"; done
echo "RUN_DONE $RID $(date +%s.%N) mem_Cached_kb=$(grep -m1 '^Cached:' /proc/meminfo | tr -s ' ' | cut -d' ' -f2)" >> "$TS"
