#!/usr/bin/env bash
# speed-coldhot.sh — 三轮编排（startup-budget 实验）：
#   R0 平衡轮（统一 guest 磁盘残留状态，丢弃结果）
#   → sudo sync + drop_caches（记录 /proc/meminfo Cached 前后值）
#   → R1 冷启（宿主页缓存冷）→ R2 热启（宿主页缓存热，紧接 R1）
# 说明：每轮 dsh-start.sh 都完整重启 QEMU/guest（guest 重启≠宿主缓存冷）；
#       R1/R2 各继承上一轮 guest 磁盘残留（方向对称）；
#       NODE_OPTIONS=--cpu-prof 等仪表开销三轮一致，不进冷热比较。
set -u
S="$(cd "$(dirname "$0")" && pwd)"
DROPLOG=/tmp/speed-drop.log
: > "$DROPLOG"

echo "=== R0 (equalizer) $(date +%s.%N) ==="
bash "$S/speed-run.sh" R0
bash "$S/speed-extract.sh" R0

echo "=== drop_caches $(date +%s.%N) ==="
sudo sync
echo "MEM_BEFORE $(date +%s.%N) $(grep -E '^(Cached|Dirty|MemFree|MemAvailable):' /proc/meminfo | tr '\n' ';')" >> "$DROPLOG"
if sudo sh -c 'echo 3 > /proc/sys/vm/drop_caches' 2>/dev/null; then
  echo "  cache-drop method: drop_caches"
else
  echo "  cache-drop method: posix_fadvise DONTNEED (drop_caches EROFS on this host)"
  python3 /tmp/evict_cache.py /workspace/tgoskits/target/axbuild/rootfs/rootfs-dsh-live.img /workspace/tgoskits/target/x86_64-unknown-none/release/starryos.bin /workspace/tgoskits/target/x86_64-unknown-none/release/starryos.esp/EFI/BOOT/BOOTX64.EFI /workspace/tgoskits/target/x86_64-unknown-none/release/starryos.vars.fd || true
fi
echo "MEM_AFTER  $(date +%s.%N) $(grep -E '^(Cached|Dirty|MemFree|MemAvailable):' /proc/meminfo | tr '\n' ';')" >> "$DROPLOG"
cat "$DROPLOG"

echo "=== R1 (COLD) $(date +%s.%N) ==="
EVICT_BEFORE=1 bash "$S/speed-run.sh" R1
bash "$S/speed-extract.sh" R1

echo "=== R2 (HOT) $(date +%s.%N) ==="
bash "$S/speed-run.sh" R2
bash "$S/speed-extract.sh" R2

cp "$DROPLOG" /tmp/speed-R1-artifacts/drop_caches.log 2>/dev/null || true
cp "$DROPLOG" /tmp/speed-R2-artifacts/drop_caches.log 2>/dev/null || true
echo "COLDHOT_DONE $(date +%s.%N)"
