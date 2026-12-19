#!/usr/bin/env bash
# speed-extract.sh RUNID — decode FILEMARK_* artifacts from /tmp/serial_out.log
# 取每个 FILEMARK 的**最后一对**块（serial_out.log 跨多轮追加，历史块不覆盖）
set -u
RID="$1"
OUT="/tmp/speed-$RID-artifacts"
mkdir -p "$OUT"
cp /tmp/serial_out.log "$OUT/serial_out.snapshot.log" 2>/dev/null || true
# mmtelemetry 计数器行（auto-collector：先于任何后续 run 删除 serial_out.log 之前保存）
grep -a 'mmtelemetry' /tmp/serial_out.log > "$OUT/counters.txt" 2>/dev/null || true
echo "counters.txt $(wc -l < "$OUT/counters.txt" 2>/dev/null || echo 0) lines"
for f in procstat.log vmstat.log dsh_ts.log mmbench.log t_start t_end t_ready; do
  tac /tmp/serial_out.log | awk "/^ENDMARK_$f\$/,/^FILEMARK_$f\$/" | tac | sed '1d;$d' | base64 -d > "$OUT/$f" 2>/dev/null
  echo "$f $(wc -c < "$OUT/$f" 2>/dev/null || echo 0) bytes"
done
cp /tmp/speed-$RID.ts.log "$OUT/run_ts.log" 2>/dev/null
echo "EXTRACT_DONE $RID"
