#!/usr/bin/env bash
# speed-analyze.sh [RID...] — 汇总 speed-extract.sh 产物（默认 R1 R2）
# 输出：宿主阶段墙钟、guest 打点、node 采样首末、vmstat 增量、mmbench、listen/token 事件
set -u
RIDS="${*:-R1 R2}"
for RID in $RIDS; do
  D="/tmp/speed-$RID-artifacts"
  echo "==================== $RID ===================="
  echo "--- host stage wall (run_ts.log) ---"
  if [ -f "$D/run_ts.log" ]; then
    grep -E 'RUN_START|RUN_DONE|\[0/6\]|\[1/6\]|\[2/6\]|\[3/6\]|\[4/6\]|\[4\.5/6\]|\[5/6\]|\[6/6\]|=== DSH is up' "$D/run_ts.log" \
      | awk '{printf "%s %s\n", $1, substr($0, index($0,$2))}'
  else echo "(missing run_ts.log)"; fi
  echo "--- guest stamps (uptime s) ---"
  for f in t_start t_end t_ready; do
    printf '%s=%s ' "$f" "$(cat "$D/$f" 2>/dev/null | tr -d '\r\n')"
  done; echo
  echo "--- dsh_ts listen/token events ---"
  grep -aE 'listen|Listen|LISTEN|token=|http' "$D/dsh_ts.log" 2>/dev/null | head -10
  echo "--- procstat first/last (minflt/majflt/utime/stime) ---"
  grep -aE 'POLLER_START|minflt=' "$D/procstat.log" 2>/dev/null | head -1
  grep -a 'minflt=' "$D/procstat.log" 2>/dev/null | tail -1
  echo "--- vmstat first/last + delta ---"
  grep -a 'pgfault=' "$D/vmstat.log" 2>/dev/null | head -1
  grep -a 'pgfault=' "$D/vmstat.log" 2>/dev/null | tail -1
  echo "--- mmbench ---"
  cat "$D/mmbench.log" 2>/dev/null
  echo
done
echo "ANALYZE_DONE"
