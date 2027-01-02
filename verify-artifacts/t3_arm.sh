#!/usr/bin/env bash
# t3_arm.sh — BGPIDS A/B 五臂 T3 夹具（可执行版）
# 规格出处：verify-artifacts/BGPIDS-UAF-ANALYSIS.md §9.5（run_t3 逐字收录）；
# 编排口径：verify-artifacts/RUNBOOK-IMPLEMENTATION.md §6（每臂 3 轮、断言点、预期值）。
#
# 用法（guest 内执行）：
#   bash t3_arm.sh <arm> [rounds]
#   arm:    A | B | Bp (=B', 亦接受字面 B') | C | D
#   rounds: 每臂轮数，默认 3
#
# 环境准备由执行者按 RUNBOOK §6 表格切换（换内核/换 bash 是宿主动作，本脚本不代劳）：
#   A/B/Bp = 阶段 0 基线内核 + /bin/bash.orig（原版 bash）
#   C      = 补丁 bash（阶段 3 产物），内核建议基线（隔离变量）
#   D      = 阶段 2 RLIMIT 内核 + 原版 bash
#
# 判据（每轮）：exit=139 计数 + dmesg 'VA:0x8' READ|USER 新增条数。
# D 臂附加反向断言：bash -c 'ulimit -u' 必须 = 8192（链条第 1 环）。
#
# 异常分支（RUNBOOK §6 / §9.5，断言点=各臂 SIGSEGV 计数列）：
#   B≠0 而 C=0 → 仅 workaround 路径问题（预期内差异）；
#   C≠0        → Hunk1/Hunk2 之外第二崩溃路径，回查 §2 反汇编；
#   D≠0        → RLIMIT_NPROC 非唯一触发源，回查 §3 条件 3。
#
# 零副作用：只跑 bash -c 子进程与 dmesg 读取，不写宿主文件（输出走 stdout）。

set -u

usage() {
  echo "usage: bash t3_arm.sh <A|B|Bp|B'|C|D> [rounds]" >&2
  exit 2
}

[ $# -ge 1 ] || usage
ARM="$1"
ROUNDS="${2:-3}"
case "$ROUNDS" in
  ''|*[!0-9]*) echo "rounds must be a positive integer" >&2; exit 2 ;;
esac

# 计数 SIGSEGV 退出码 139 与 dmesg 差分（逐字收录自 BGPIDS-UAF-ANALYSIS.md §9.5）
run_t3() {  # $1 = arm label, $2 = 被测命令行
  before=$(dmesg | grep -c 'VA:0x8')
  fail=0
  for i in $(seq 1 100); do
    bash -c "$2"
    [ $? -eq 139 ] && fail=$((fail+1))
  done
  echo "$1: SIGSEGV=$fail/100 dmesg_delta=$(( $(dmesg | grep -c 'VA:0x8') - before ))"
}

# D 臂反向断言（RUNBOOK §6：guest bash -c 'ulimit -u' = 8192）
assert_nproc_8192() {
  got=$(bash -c 'ulimit -u')
  if [ "$got" != "8192" ]; then
    echo "D-ARM ASSERT FAIL: ulimit -u = $got (expected 8192) — RLIMIT 补丁未生效或 bash 非预期形态，结果不可采信" >&2
    exit 1
  fi
  echo "D-ARM ASSERT PASS: ulimit -u = 8192"
}

run_arm() {
  label="$1"; cmdline="$2"; rounds="$3"
  for r in $(seq 1 "$rounds"); do
    run_t3 "${label}_r${r}" "$cmdline"
  done
}

case "$ARM" in
  A)
    echo "# arm A: baseline /bin/bash, cmdline='true & wait', expect SIGSEGV≈99-100/100"
    run_arm "A" 'true & wait' "$ROUNDS"
    ;;
  B)
    echo "# arm B: CHILD_MAX workaround (in-script assignment, triggers sv_childmax), expect 0/100"
    run_arm "B" 'CHILD_MAX=32768; true & wait' "$ROUNDS"
    ;;
  Bp|B2|"B'")
    echo "# arm Bp (B'): export CHILD_MAX=32768 outer (env import, may not trigger sv_childmax), expect 0/100"
    export CHILD_MAX=32768
    run_arm "Bp" 'true & wait' "$ROUNDS"
    ;;
  C)
    echo "# arm C: patched bash (BGPIDS-FIX-BASH), expect 0/100"
    run_arm "C" 'true & wait' "$ROUNDS"
    ;;
  D)
    echo "# arm D: RLIMIT kernel + original bash, expect 0/100 + ulimit -u=8192"
    assert_nproc_8192
    run_arm "D" 'true & wait' "$ROUNDS"
    ;;
  *)
    usage
    ;;
esac

echo "# done: arm=$ARM rounds=$ROUNDS (判定矩阵见 RUNBOOK §6：A≈100 fail，B=Bp=C=D=0 fail)"
