#!/usr/bin/env bash
# One-shot: build kernel + boot QEMU + start DSH (guest) + hand out token URL.
#
# Self-contained since 2026-12-19: helper scripts (serial_bridge.py / poll.sh /
# vmpoll.sh / mmbench.c) are generated from embedded copies on every run, and the
# SSE4-free koffi baseline is guarded inside the rootfs image, so the script no
# longer depends on anything left in /tmp and survives host reboots and image
# re-assembly.
#
# Usage:
#   bash dsh-start.sh            # build + sync ESP + boot + start DSH
#   bash dsh-start.sh --no-build # skip cargo build (still syncs ESP from existing bin)
#   bash dsh-start.sh --sse4     # legacy CPU flags (+ssse3,+sse4.1,+sse4.2,+popcnt)
#   bash dsh-start.sh --check    # preflight + helper gen + koffi guard only, no boot
#   bash dsh-start.sh --require-kvm  # fail instead of falling back to TCG
#   bash dsh-start.sh --instrument   # node-startup samplers + post-start microbench
#
# KVM: accel=kvm is selected automatically when /dev/kvm can be opened. Inside
#   the dev container /dev/kvm is blocked by the device cgroup (open() = EPERM
#   even as root), so QEMU used to SILENTLY fall back to tcg ("Permission
#   denied ... falling back to tcg" in /tmp/qemu-dsh.log). Enable real KVM by
#   giving the container the device: "runArgs": ["--device=/dev/kvm"] in
#   .devcontainer/devcontainer.json (already added there), or docker run
#   --device /dev/kvm (or --privileged), then rebuild the container. Without
#   KVM the script prints a loud warning and continues under TCG with longer
#   timeouts (or aborts with --require-kvm).
#
# Notes (hard-won lessons baked in):
#   * ESP sync is MANDATORY: `cargo xtask starry build` only refreshes starryos.bin,
#     it does NOT copy it into starryos.esp/EFI/BOOT/BOOTX64.EFI. Without the manual
#     cp below, QEMU keeps booting the OLD kernel.
#   * CPU defaults to PURE qemu64: the SSE4-free koffi rebuild (882b870da) removed the
#     SIGILL root cause, and futex-dig's AVX-512 CPUID/XCR0 bug makes feature bits unsafe.
#   * Only ONE DSH instance may run in the guest (boot autostart + manual start used to
#     fight over :3080 -> EADDRINUSE). We kill all node DSH processes before starting.
#   * DSH startup on current kernels can take up to ~8 min (mmap-heavy serialization);
#     we poll instead of sleeping a fixed amount.
#   * rootfs-dsh-live.img is assembled OUTSIDE the cargo pipeline (mke2fs -d tree);
#     the koffi guard below re-checks the 4 in-image koffi.node copies against the
#     SSE4-free baseline in apps/starry/deepseek-tui/verify/koffi-baseline/ and
#     repairs them via debugfs if a rebuild reintroduced SSE4.1. Copies absent
#     from the image are skipped with a note (warn-only, never fatal): the guard
#     only looks INSIDE the rootfs image via debugfs and never touches host paths.
# ---- 运行环境硬前置（清晰中文报错；FAQ 见 QUICKSTART.md）----
if [ -z "${BASH_VERSION:-}" ]; then
  if command -v bash >/dev/null 2>&1; then exec bash "$0" "$@"; fi
  echo "FATAL: 本脚本需要 bash，但当前 shell 不是 bash 且系统里找不到 bash。" >&2
  echo "  修复：apt-get install -y bash，然后用 'bash dsh-start.sh' 运行。" >&2
  exit 1
fi
if [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
  echo "FATAL: bash 版本过低（当前 $BASH_VERSION，需要 >= 4.0；macOS 自带的 3.2 不够）。" >&2
  echo "  修复：brew install bash，然后用 'bash dsh-start.sh' 运行。" >&2
  exit 1
fi
if grep -q $'\r' "${BASH_SOURCE[0]}" 2>/dev/null; then
  echo "FATAL: 脚本文件含 Windows 换行符（CRLF），bash 会把回车当成命令内容，报各种诡异错误。" >&2
  echo "  修复：dos2unix dsh-start.sh 后重试，或用 git 重新检出（不要经过记事本/聊天工具中转）。" >&2
  exit 1
fi
export LC_ALL=C   # 稳定 cut/du/grep 输出解析；中文 locale 不受影响
set -euo pipefail
# 调用者在任何目录下都可以运行：脚本自动 cd 到自身所在目录（仓库根）
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

ROOTFS="target/axbuild/rootfs/rootfs-dsh-live.img"
BIN="target/x86_64-unknown-none/release/starryos.bin"
ESP="target/x86_64-unknown-none/release/starryos.esp"
VARS="target/x86_64-unknown-none/release/starryos.vars.fd"
OVMF="/tmp/ostool/ovmf/x64/code.fd"
HELPER_DIR="/tmp"
KOFFI_BASELINE="apps/starry/deepseek-tui/verify/koffi-baseline"

DO_BUILD=1
CHECK_ONLY=0
REQUIRE_KVM=0
INSTRUMENT=0
CPU_FLAGS="qemu64"
usage() {
  cat >&2 <<'UDEOF'
用法: bash dsh-start.sh [选项]
  （无参数）     构建内核 + 同步 ESP + 启动 QEMU + 启动 DSH + 打印 token URL
  --no-build     跳过 cargo 构建（仍用现有 starryos.bin 同步 ESP）
  --sse4         旧 CPU 特性位（+ssse3,+sse4.1,+sse4.2,+popcnt）
  --check        只做预检 + 生成 helper + koffi 守卫，不启动虚拟机
  --require-kvm  没有 KVM 直接失败（默认回退 TCG 并告警）
  --instrument   node 启动采样器 + 启动后微基准
  --help         显示本帮助
前置条件、FAQ 与排障见 QUICKSTART.md。
Windows 请用 dsh-start.ps1（自动转发 WSL/Git Bash），不要直接运行 .sh。
UDEOF
}
for arg in "$@"; do
  case "$arg" in
    --no-build) DO_BUILD=0 ;;
    --sse4) CPU_FLAGS="qemu64,+ssse3,+sse4.1,+sse4.2,+popcnt" ;;
    --check) CHECK_ONLY=1 ;;
    --require-kvm) REQUIRE_KVM=1 ;;
    --instrument) INSTRUMENT=1 ;;
    --help|-h) usage; exit 0 ;;
    *) echo "未知选项：$arg" >&2; usage; exit 2 ;;
  esac
done

die() { echo "FATAL: $*" >&2; exit 1; }
# need <命令> <用途> <Ubuntu/Debian 安装命令>
need() { command -v "$1" >/dev/null 2>&1 || die "缺少依赖命令：$1（用途：$2）。修复：$3"; }

# 端口占用检测：直接尝试 bind 127.0.0.1:<port>（不依赖 ss/netstat/lsof，本机也没装）
port_busy() {
  python3 - "$1" <<'PYEOF'
import socket, sys
p = int(sys.argv[1])
s = socket.socket()
try:
    s.bind(("127.0.0.1", p))
    sys.exit(0)
except OSError:
    sys.exit(1)
finally:
    s.close()
PYEOF
}

# 只接管“本脚本自己记录”的旧实例（pidfile + /proc/<pid>/cmdline 双重校验）。
# 绝不 pkill 全系统的 qemu/serial_bridge：共享主机上其它任务的虚拟机不可误杀。
takeover_old_instance() {
  local pid cmd
  pid=$(cat /tmp/qemu-dsh.pid 2>/dev/null || true)
  if [ -n "$pid" ] && [ -d "/proc/$pid" ]; then
    cmd=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)
    case "$cmd" in
      *qemu-system*)
        echo "  接管旧的 dsh-start QEMU 实例 (PID=$pid)..."
        kill -9 "$pid" 2>/dev/null || true
        sleep 2
        ;;
    esac
  fi
  pid=$(cat /tmp/bridge-dsh.pid 2>/dev/null || true)
  if [ -n "$pid" ] && [ -d "/proc/$pid" ]; then
    cmd=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)
    case "$cmd" in
      *serial_bridge*) kill -9 "$pid" 2>/dev/null || true; sleep 1 ;;
    esac
  fi
  rm -f /tmp/qemu-dsh.pid /tmp/bridge-dsh.pid
}

# ---------------------------------------------------------------- preflight
echo "[0/6] 预检..."
need qemu-system-x86_64 "启动 QEMU 虚拟机" "apt-get install -y qemu-system-x86"
need python3 "串口桥接/端口检测/镜像校验" "apt-get install -y python3"
need curl "DSH token 有效性验证" "apt-get install -y curl"
need md5sum "内核/koffi 校验" "apt-get install -y coreutils"
need debugfs "koffi 镜像守卫" "apt-get install -y e2fsprogs"
need mkfifo "串口 FIFO 创建" "apt-get install -y coreutils"
need setsid "QEMU 后台运行（脱离终端）" "apt-get install -y util-linux"
need pgrep "进程查找" "apt-get install -y procps"
need pkill "旧实例清理" "apt-get install -y procps"
if [ "$INSTRUMENT" = 1 ]; then
  need gcc "--instrument 微基准编译" "apt-get install -y build-essential"
  need base64 "--instrument 工件导出" "apt-get install -y coreutils"
fi
echo "  依赖命令齐备；$(qemu-system-x86_64 --version | head -1)"

# 磁盘空间：/tmp 放 helper 与 debugfs 临时文件，仓库分区放 ESP/镜像
for _d in /tmp "$SCRIPT_DIR"; do
  _avail_kb=$(df -Pk "$_d" 2>/dev/null | awk 'NR==2{print $4}')
  if [ -n "$_avail_kb" ] && [ "$_avail_kb" -lt 1048576 ]; then
    die "磁盘空间不足：$_d 可用 ${_avail_kb}KB（需要 >= 1GB）。清理后重试。"
  fi
done
[ -w /tmp ] || die "/tmp 不可写，无法生成 helper 脚本/串口 FIFO。请检查挂载与权限。"

# rootfs 镜像（由外部 mke2fs -d tree 组装，不在 cargo 管线内）
[ -f "$ROOTFS" ] || die "rootfs 镜像不存在：$ROOTFS。修复：先在仓库根跑一次完整构建（bash dsh-start.sh，不带 --no-build），或按 QUICKSTART.md 重新组装镜像。"
[ -r "$ROOTFS" ] || die "rootfs 镜像不可读：$ROOTFS。修复：检查文件权限/属主后重试。"

# OVMF 固件：历史位置在 /tmp/ostool（重启清空 /tmp 会丢），缺失时从发行版路径自愈
if [ ! -f "$OVMF" ]; then
  for _cand in /usr/share/OVMF/OVMF_CODE_4M.fd /usr/share/OVMF/OVMF_CODE.fd /usr/share/ovmf/OVMF.fd /usr/share/qemu/ovmf-x86_64-code.bin; do
    if [ -f "$_cand" ]; then
      mkdir -p "$(dirname "$OVMF")"
      cp "$_cand" "$OVMF"
      echo "  OVMF 固件缺失，已从 $_cand 自愈到 $OVMF"
      break
    fi
  done
fi
[ -f "$OVMF" ] || die "OVMF 固件不存在：$OVMF。修复：apt-get install -y ovmf 后重跑（脚本会自动自愈），或手动把 OVMF code 固件拷到该路径。注意 /tmp 重启会被清空。"

# OVMF 变量盘（NVRAM）：缺失时从 /tmp/ostool 备份自愈
if [ ! -f "$VARS" ]; then
  if [ -f /tmp/ostool/ovmf/x64/vars.fd ]; then
    mkdir -p "$(dirname "$VARS")"
    cp /tmp/ostool/ovmf/x64/vars.fd "$VARS"
    echo "  OVMF vars 盘缺失，已从 /tmp/ostool/ovmf/x64/vars.fd 自愈到 $VARS"
  else
    die "OVMF vars 盘不存在：$VARS，且 /tmp/ostool/ovmf/x64/vars.fd 备份也不在。修复：重跑一次完整构建，或把 OVMF 发行包里的 OVMF_VARS*.fd 拷贝为该文件。"
  fi
fi

# ESP 目录（fat:rw 挂给 UEFI 启动）
[ -d "$ESP" ] || die "ESP 目录不存在：$ESP。修复：先跑一次完整构建生成。"
[ -w "$ESP" ] || die "ESP 目录不可写：$ESP。修复：检查权限/属主（chmod/chown）后重试。"
if [ "$DO_BUILD" = 0 ] && [ ! -f "$BIN" ]; then
  die "内核镜像不存在：$BIN（且给了 --no-build）。修复：去掉 --no-build 跑一次完整构建。"
fi

# 端口预检：3080=DSH web(hostfwd)、4444=QEMU 串口 TCP
for _p in 3080 4444; do
  if ! port_busy "$_p"; then
    if [ "$CHECK_ONLY" = 1 ]; then
      echo "  注意：端口 $_p 当前被占用（--check 不启动虚拟机，仅提示；真正启动时会先自动接管本脚本的旧实例）。" >&2
      pgrep -af qemu-system >&2 || true
    else
      die "端口 $_p 已被占用。若是旧的 dsh-start 实例（见 /tmp/qemu-dsh.pid），重跑本脚本会自动接管；否则先停掉占用进程（参考：pgrep -af qemu-system）。"
    fi
  fi
done
echo "  预检通过，rootfs $(du -h "$ROOTFS" | cut -f1)"

# --------------------------------------------------------------- KVM detect
# /dev/kvm may exist yet be unopenable (container device cgroup -> EPERM), so
# detection is an actual open() test, not a mere existence test. QEMU must NOT
# silently fall back to tcg behind our back: we pick the accel explicitly.
ACCEL="tcg"
if [ -e /dev/kvm ] && (exec 3<>/dev/kvm) 2>/dev/null; then
  ACCEL="kvm"
fi
if [ "$ACCEL" = "kvm" ]; then
  echo "  KVM: /dev/kvm openable -> accel=kvm"
else
  echo "  KVM: /dev/kvm NOT openable (device cgroup denies it in this container)." >&2
  echo "       To enable real KVM, start the container with the device:" >&2
  echo "         .devcontainer/devcontainer.json -> \"runArgs\": [\"--device=/dev/kvm\"]" >&2
  echo "       (or: docker run --device /dev/kvm ... / --privileged), then rebuild." >&2
  if [ "$REQUIRE_KVM" = 1 ]; then
    die "--require-kvm 已指定，但 /dev/kvm 在本环境不可用。修复：给容器加 --device=/dev/kvm（.devcontainer/devcontainer.json 的 runArgs）后重建容器，或去掉 --require-kvm 走 TCG。"
  fi
  echo "  WARNING: falling back to TCG -- boot and DSH startup will be SLOW." >&2
fi

# ------------------------------------------------- helper scripts (embedded)
generate_helpers() {
  cat > "$HELPER_DIR/serial_bridge.py" <<'PYEOF'
#!/usr/bin/env python3
"""Persistent serial bridge for StarryOS using select."""
import socket, time, os, select

HOST, PORT = "127.0.0.1", 4444
IN = "/tmp/serial_in"
OUT = "/tmp/serial_out.log"

if not os.path.exists(IN):
    os.mkfifo(IN)

s = socket.create_connection((HOST, PORT), timeout=10)
s.setblocking(False)

# O_RDWR keeps the FIFO open for both ends, avoiding EOF when writers close.
infd = os.open(IN, os.O_RDWR | os.O_NONBLOCK)
outf = open(OUT, "ab", buffering=0)
outf.write(b"\n=== serial bridge attached ===\n")

while True:
    r, _, _ = select.select([s, infd], [], [], 0.5)
    if s in r:
        try:
            d = s.recv(65536)
            if not d:
                outf.write(b"\n=== serial closed ===\n")
                break
            outf.write(d)
        except Exception as e:
            outf.write(f"\n=== serial recv err: {e} ===\n".encode())
            break
    if infd in r:
        try:
            c = os.read(infd, 4096)
            if c:
                s.sendall(c)
        except Exception:
            pass
PYEOF

  cat > "$HELPER_DIR/poll.sh" <<'SHEOF'
#!/bin/sh
# NOTE: POSIX sh only auto-expands $1..$9; fields >=10 need ${10} braces
# (the old $10 form expanded as $1+'0' -> bogus majflt=R0 utime=R2 ...).
# node startup sampler (node-startup-seg): 0.2s samples of stat/syscall/wchan/io
# timestamps from /proc/uptime (aligned with kernel printk t=)
P="$1"
OUT="$2"
U() { cut -d' ' -f1 /proc/uptime; }
echo "POLLER_START $(U) pid=$P" >> "$OUT"
while kill -0 "$P" 2>/dev/null; do
  ST=$(cut -d')' -f2 /proc/$P/stat 2>/dev/null)
  [ -z "$ST" ] && break
  set -- $ST
  SC=$(cut -d' ' -f1 /proc/$P/syscall 2>/dev/null | tr -d '\n')
  WC=$(cat /proc/$P/wchan 2>/dev/null | tr -d '\n')
  RB=$(grep '^read_bytes' /proc/$P/io 2>/dev/null | cut -f2 | tr -d '\n')
  echo "$(U) minflt=${8} majflt=${10} utime=${12} stime=${13} vsize=${21} rss=${22} sys=$SC wchan=$WC iorb=$RB" >> "$OUT"
  sleep 0.2
done
echo "POLLER_EXIT $(U)" >> "$OUT"
SHEOF

  cat > "$HELPER_DIR/vmpoll.sh" <<'SHEOF'
#!/bin/sh
# vmstat sampler (node-startup-seg): fault/disk counters every 2s, /proc/uptime ts
OUT="$1"
U() { cut -d' ' -f1 /proc/uptime; }
echo "VMSTAT_START $(U)" >> "$OUT"
for i in $(seq 1 200); do
  PF=$(grep '^pgfault ' /proc/vmstat | cut -d' ' -f2)
  PM=$(grep '^pgmajfault ' /proc/vmstat | cut -d' ' -f2)
  RD=$(grep '^pgpgin ' /proc/vmstat | cut -d' ' -f2)
  echo "$(U) pgfault=$PF pgmajfault=$PM pgpgin=$RD" >> "$OUT"
  sleep 2
done
echo "VMSTAT_END $(U)" >> "$OUT"
SHEOF

  cat > "$HELPER_DIR/mmbench.c" <<'CEOF'
/* microbench: per-op cost of mprotect/mmap/fault on this kernel (node-startup-seg) */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/mman.h>
#include <unistd.h>

static double now(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec * 1e-9;
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    long psz = sysconf(_SC_PAGESIZE);
    char *p = mmap(NULL, 2 * psz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (p == MAP_FAILED) { printf("mmap2 fail\n"); return 1; }
    p[0] = 1;

    /* 1) mprotect round-trip, 2 pages, 10k iterations */
    double t0 = now();
    for (int i = 0; i < 10000; i++) {
        mprotect(p, 2 * psz, PROT_READ);
        mprotect(p, 2 * psz, PROT_READ | PROT_WRITE);
    }
    double t1 = now();
    printf("mprotect_rt_2p_10k: %.3f s total, %.1f us/op-pair\n", t1 - t0, (t1 - t0) * 1e6 / 10000);

    /* 2) big-range mprotect: 512MB span, 200 round-trips (full-range flush cost) */
    size_t big = (size_t)512 * 1024 * 1024;
    char *q = mmap(NULL, big, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (q == MAP_FAILED) { printf("mmap512 fail\n"); return 2; }
    q[0] = 1; q[big - 1] = 1;
    t0 = now();
    for (int i = 0; i < 200; i++) {
        mprotect(q, big, PROT_READ);
        mprotect(q, big, PROT_READ | PROT_WRITE);
    }
    t1 = now();
    printf("mprotect_512MB_200rt: %.3f s total, %.2f ms/op-pair\n", t1 - t0, (t1 - t0) * 1e3 / 200);

    /* 3) mmap/munmap round-trip, 10k */
    t0 = now();
    for (int i = 0; i < 10000; i++) {
        void *m = mmap(NULL, psz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        munmap(m, psz);
    }
    t1 = now();
    printf("mmap_unmap_1p_10k: %.3f s total, %.1f us/op-pair\n", t1 - t0, (t1 - t0) * 1e6 / 10000);

    /* 4) first-touch fault-in of 64MB, 3 reps */
    size_t f = (size_t)64 * 1024 * 1024;
    for (int r = 0; r < 3; r++) {
        char *b = mmap(NULL, f, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (b == MAP_FAILED) { printf("mmap64 fail\n"); return 3; }
        t0 = now();
        for (size_t off = 0; off < f; off += psz) b[off] = 1;
        t1 = now();
        printf("faultin_64MB_rep%d: %.3f s total, %.2f us/page\n", r, t1 - t0, (t1 - t0) * 1e6 / (f / psz));
        munmap(b, f);
    }
    printf("MMBENCH_DONE\n");
    return 0;
}
CEOF
  echo "  helpers generated in $HELPER_DIR: serial_bridge.py poll.sh vmpoll.sh mmbench.c"
}

# ------------------------------------------------------- koffi image guard
# Expected md5 of the SSE4-free koffi rebuild (882b870da):
KOFFI_MD5_MUSL="16c05f2fbd07c12d3fbae8224d343a0a"
KOFFI_MD5_GLIBC="05199f2b5c20de23a81529e575a50df3"

# NOTE on path classes: the four checked paths below are INSIDE the rootfs image
# (read via debugfs against $ROOTFS only). They look like host paths (/opt/dsh/...,
# /usr/local/lib/...) but the host filesystem is never read or written here.
# Policy (koffi guard false-positive fix): present+matching = ok; present+stale =
# repair in image and FATAL only if the in-image repair cannot be verified;
# absent or unreadable = skip with a note (warn only, never FATAL).
image_file_md5() { # $1 = path inside the IMAGE (debugfs path), never a host path
  local tmp="/tmp/.koffi_chk.$$"
  rm -f "$tmp"
  debugfs -R "dump $1 $tmp" "$ROOTFS" >/dev/null 2>&1 || true
  if [ ! -s "$tmp" ]; then
    rm -f "$tmp"
    # Read-only fallback for dirty live images: an unrecovered journal or bad
    # bitmap checksums make the normal debugfs open fail ("Filesystem not open");
    # catastrophic mode (-c) skips bitmap reads and can still dump the file.
    # -c never writes, so it is safe on images we must not disturb.
    debugfs -c -R "dump $1 $tmp" "$ROOTFS" >/dev/null 2>&1 || true
  fi
  if [ -s "$tmp" ]; then
    md5sum "$tmp" | cut -d' ' -f1 || echo "MISSING"
  else
    echo "MISSING"
  fi
  rm -f "$tmp"
}

ensure_koffi() {
  if [ ! -d "$KOFFI_BASELINE" ]; then
    echo "  koffi baseline not found at $KOFFI_BASELINE -- skipping guard (warn only)" >&2
    return 0
  fi
  local pairs=(
    "/opt/dsh/node_modules/@koromix/koffi-linux-x64/musl_x64/koffi.node:$KOFFI_MD5_MUSL:$KOFFI_BASELINE/musl_x64/koffi.node"
    "/opt/dsh/node_modules/@koromix/koffi-linux-x64/linux_x64/koffi.node:$KOFFI_MD5_GLIBC:$KOFFI_BASELINE/linux_x64/koffi.node"
    "/usr/local/lib/node_modules/@deepseek-ai/dsh/node_modules/@koromix/koffi-linux-x64/musl_x64/koffi.node:$KOFFI_MD5_MUSL:$KOFFI_BASELINE/musl_x64/koffi.node"
    "/usr/local/lib/node_modules/@deepseek-ai/dsh/node_modules/@koromix/koffi-linux-x64/linux_x64/koffi.node:$KOFFI_MD5_GLIBC:$KOFFI_BASELINE/linux_x64/koffi.node"
  )
  local repaired=0 checked=0 skipped=0
  for entry in "${pairs[@]}"; do
    IFS=':' read -r img_path want local_src <<< "$entry"
    # paths contain ':'? no -- but they contain '/', safe under IFS=':'
    checked=$((checked + 1))
    local got
    got=$(image_file_md5 "$img_path")
    if [ "$got" = "$want" ]; then
      echo "  koffi ok: $img_path"
      continue
    fi
    if [ "$got" = "MISSING" ]; then
      # absent from the image (or image unreadable even in -c mode): skip with a
      # note, never FATAL -- this die-on-missing is what used to block builds
      # for kernel-unrelated reasons.
      echo "  koffi skip (absent in image or image unreadable): $img_path -- warn only" >&2
      skipped=$((skipped + 1))
      continue
    fi
    echo "  koffi STALE ($got != $want): $img_path -- repairing in-image copy via debugfs" >&2
    [ -f "$local_src" ] || die "koffi 基线文件缺失：$local_src（修复镜像内 $img_path 需要它）。修复：检查 apps/starry/deepseek-tui/verify/koffi-baseline/ 是否完整。"
    debugfs -w -R "rm $img_path" "$ROOTFS" >/dev/null 2>&1 || true
    debugfs -w -R "write $local_src $img_path" "$ROOTFS" >/dev/null 2>&1 \
      || die "debugfs 写入镜像内路径 $img_path 失败（镜像被占用/损坏？）。修复：对 $ROOTFS 先跑 e2fsck -fy 再重试。"
    got=$(image_file_md5 "$img_path")
    [ "$got" = "$want" ] || die "镜像内 koffi 修复校验失败：$img_path（got=$got want=$want）。注意目标是 rootfs 镜像内副本（$ROOTFS），不是宿主机路径。修复：对 $ROOTFS 跑 e2fsck -fy 后重试。"
    echo "  koffi repaired+verified: $img_path"
    repaired=$((repaired + 1))
  done
  echo "  koffi guard: $checked checked, $repaired repaired, $skipped skipped (skips are warn-only)"
}

generate_helpers
ensure_koffi

if [ "$CHECK_ONLY" = 1 ]; then
  echo "=== --check 通过：预检 + helper 生成 + koffi 守卫全部 OK（未启动虚拟机）==="
  echo "  下一步：bash dsh-start.sh --no-build 启动（或不带 --no-build 完整构建后启动）。"
  exit 0
fi

# ------------------------------------------------------------------ build
echo "[1/6] Build kernel..."
if [ "$DO_BUILD" = 1 ]; then
  # BUILD_XTRA: optional extra args, e.g. "-c /tmp/loginfo.toml" (mm-ab)
  # shellcheck disable=SC2086
  cargo xtask starry build --arch x86_64 ${BUILD_XTRA:-}
else
  echo "  (skipped: --no-build)"
fi
[ -f "$BIN" ] || die "内核镜像不存在：$BIN。修复：先跑一次完整构建（不带 --no-build）。"

echo "[2/6] Sync ESP (build does NOT do this)..."
cp "$BIN" "$ESP/EFI/BOOT/BOOTX64.EFI"
echo "  bin  md5: $(md5sum "$BIN" | cut -d' ' -f1)"
echo "  efi  md5: $(md5sum "$ESP/EFI/BOOT/BOOTX64.EFI" | cut -d' ' -f1)"
echo "  rootfs: $ROOTFS ($(du -h "$ROOTFS" | cut -f1))"

echo "[3/6] 启动 QEMU (cpu=$CPU_FLAGS, accel=$ACCEL)..."
# 只清理本脚本自己记录的旧实例（takeover_old_instance），不 pkill 全系统 qemu
takeover_old_instance
sleep 2
# 串口双向通道：/tmp/serial_in（host→guest 命令）、/tmp/serial_out.log（guest 输出）
rm -f /tmp/serial_out.log /tmp/serial_in
mkfifo /tmp/serial_in 2>/dev/null || true
# 启动前再确认端口没被别的进程抢走
for _p in 3080 4444; do
  port_busy "$_p" || die "端口 $_p 在启动前又被占用，请停掉占用进程后重试（参考：pgrep -af qemu-system）。"
done

setsid nohup qemu-system-x86_64 \
  -machine q35,accel="$ACCEL" -nographic \
  -cpu "$CPU_FLAGS" \
  -m 2G -smp 6 \
  -serial tcp:127.0.0.1:4444,server=on,wait=off \
  -device nvme,drive=disk0,serial=tgoskits,max_ioqpairs=64,msix_qsize=65 \
  -drive id=disk0,if=none,format=raw,file="$ROOTFS" \
  -device virtio-net-pci,netdev=net0 \
  -netdev user,id=net0,hostfwd=tcp:127.0.0.1:3080-10.0.2.15:3080 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file="$OVMF" \
  -drive if=pflash,format=raw,unit=1,file="$VARS" \
  -drive format=raw,file=fat:rw:"$ESP" \
  > /tmp/qemu-dsh.log 2>&1 < /dev/null &
QEMU_PID=$!
echo "$QEMU_PID" > /tmp/qemu-dsh.pid
echo "  QEMU PID=$QEMU_PID"
sleep 4
setsid nohup python3 "$HELPER_DIR/serial_bridge.py" > /tmp/bridge.log 2>&1 < /dev/null &
BRIDGE_PID=$!
echo "$BRIDGE_PID" > /tmp/bridge-dsh.pid
echo "  serial bridge started (FIFO single-writer: this script)"

# serial helper: 写一条命令进 guest shell。
# 陷阱：FIFO (/tmp/serial_in) 没有读端时写入会永久阻塞（症状：脚本卡住不动、无任何报错）。
# 因此先确认串口桥接进程活着，再带超时地写。
ensure_bridge() {
  if ! pgrep -f "serial_bridge.py" >/dev/null 2>&1; then
    die "串口桥接进程（serial_bridge.py）已退出，无法与 guest 通信。排查 /tmp/bridge.log；重跑本脚本可恢复。"
  fi
}
guest() {
  ensure_bridge
  ( printf '%s\n' "$1" > /tmp/serial_in ) &
  local wpid=$!
  local t
  for t in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 "$wpid" 2>/dev/null || break
    sleep 1
  done
  if kill -0 "$wpid" 2>/dev/null; then
    kill -9 "$wpid" 2>/dev/null || true
    die "写 /tmp/serial_in 超时（FIFO 无读端）。排查 /tmp/bridge.log 与 /tmp/serial_out.log。"
  fi
  wait "$wpid" 2>/dev/null || true
  sleep 2
}

# Probe marker trick (SHREDDING-PROOF): the guest kernel printk can interleave
# with tty echo at CHARACTER level (e.g. "entry" arrives split as "en"/"try"),
# which shreds any one-shot marker so host-side `grep` never matches -- this is
# exactly why the old ready/token polls timed out and the script exited 1.
# Fix: the guest PRINTS THE MARKER REPEATEDLY from a background loop until a
# stop-file exists, and the marker embeds $(printf O) so the echoed INPUT never
# contains the expanded form. A contiguous regex match in the host log can then
# only come from a clean output line that slipped through a printk gap.
RB_ARM='[ -f /tmp/rb.started ] || { : > /tmp/rb.started; while [ ! -f /tmp/rb.stop ]; do echo "RB<<$(printf O)K>>RB"; sleep 2; done & }'
TOK_ARM='[ -f /tmp/tok.started ] || { : > /tmp/tok.started; while [ ! -f /tmp/tok.stop ]; do T=$(grep -ao "token=[A-Za-z0-9_-]*" /tmp/dsh.log | tail -1 | cut -d= -f2); [ -n "$T" ] && echo "TT<<${T}>>TT"; sleep 3; done & }'
BOOT_MARK="RB<<OK>>RB"

# timeouts: KVM boots are fast; the TCG fallback needs much longer
if [ "$ACCEL" = "kvm" ]; then BOOT_TRIES=40; TOK_TRIES=60; else BOOT_TRIES=120; TOK_TRIES=100; fi

echo "[4/6] Wait for guest shell (repeat-marker poll)..."
READY=0
for i in $(seq 1 "$BOOT_TRIES"); do
  guest "$RB_ARM"
  if grep -aq "$BOOT_MARK" /tmp/serial_out.log 2>/dev/null; then READY=1; break; fi
  sleep 5
done
if [ "$READY" != 1 ]; then
  echo "  错误：guest shell 等待超时（${BOOT_TRIES} 次探测未见 ready 标记）。排查：" >&2
  echo "    1) /tmp/qemu-dsh.log —— QEMU 本身是否报错（端口被占/固件缺失/镜像损坏）" >&2
  echo "    2) /tmp/serial_out.log —— guest 是否卡在 UEFI/内核启动早期" >&2
  echo "    3) 无 KVM 时 TCG 很慢：直接重跑一次（--no-build）再等" >&2
  tail -20 /tmp/serial_out.log 2>/dev/null >&2 || true
  exit 1
fi
echo "  guest shell ready."

upload_file() {
  local dst="$1" src="$2"
  ensure_bridge
  { printf "cat > %s <<'ZZEOF'\n" "$dst"; cat "$src"; printf 'ZZEOF\n'; } > /tmp/serial_in
  sleep 2
}
if [ "$INSTRUMENT" = 1 ]; then
  echo "[4.5/6] Upload instrumentation scripts into guest..."
  upload_file /tmp/poll.sh "$HELPER_DIR/poll.sh"
  upload_file /tmp/vmpoll.sh "$HELPER_DIR/vmpoll.sh"
  upload_file /tmp/mmbench.c "$HELPER_DIR/mmbench.c"
  guest 'ls -la /tmp/poll.sh /tmp/vmpoll.sh /tmp/mmbench.c | wc -l'
else
  echo "[4.5/6] Instrumentation skipped (pass --instrument for samplers+microbench)."
fi

echo "[5/6] Start DSH in guest (single instance; repeat-marker token poll)..."
guest 'pkill -9 -f "bin.js web" 2>/dev/null; export DSH_HOME=/root/.dsh; rm -f "$DSH_HOME/.credentials.yaml.lock"; sleep 1; : > /tmp/dsh.log; : > /tmp/dsh_ts.log; : > /tmp/procstat.log; : > /tmp/vmstat.log; echo PREP_DONE'
if [ "$INSTRUMENT" = 1 ]; then
  guest '( tail -f /tmp/dsh.log | while IFS= read -r l; do echo "$(cut -d" " -f1 /proc/uptime) $l"; done >> /tmp/dsh_ts.log & ); ( sh /tmp/vmpoll.sh /tmp/vmstat.log & ); echo PRELAUNCH_TS_$(cut -d" " -f1 /proc/uptime)'
  guest 'U=$(cut -d" " -f1 /proc/uptime); echo $U > /tmp/t_start; ( NODE_OPTIONS="--cpu-prof --cpu-prof-dir=/root/prof" node /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js web --no-open --host 10.0.2.15 --port 3080 > /tmp/dsh.log 2>&1; cut -d" " -f1 /proc/uptime > /tmp/t_end ) & echo DSH_LAUNCHED'
  guest 'NPID=""; for i in $(seq 1 40); do NPID=$(pgrep -f "bin.js web" | head -1); [ -n "$NPID" ] && break; sleep 0.5; done; echo NODEPID_$NPID; ( sh /tmp/poll.sh $NPID /tmp/procstat.log & ); echo POLLERS_STARTED'
else
  guest '( node /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js web --no-open --host 10.0.2.15 --port 3080 > /tmp/dsh.log 2>&1 ) & echo DSH_LAUNCHED'
fi

# Token poll: the guest repeats "TT<<TOKEN>>TT" every few seconds; the host only
# accepts a CONTIGUOUS match (shredded lines break the char-class run), and the
# candidate is then validated with a real HTTP request before being trusted.
guest "$TOK_ARM"
TOKEN=""
for i in $(seq 1 "$TOK_TRIES"); do
  RAW=$(grep -aoE "TT<<[A-Za-z0-9_-]{20,}>>TT" /tmp/serial_out.log 2>/dev/null | tail -1) || true
  if [ -n "$RAW" ]; then
    CAND="${RAW#TT<<}"; CAND="${CAND%>>TT}"
    HTTP=$(curl --max-time 8 -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:3080/?token=$CAND" 2>/dev/null || echo FAIL)
    if [ "$HTTP" = "303" ] || [ "$HTTP" = "200" ]; then
      TOKEN="$CAND"
      break
    fi
  fi
  if [ $((i % 6)) = 0 ]; then guest "$TOK_ARM"; fi   # re-arm if the loop got lost
  sleep 8
done
guest ': > /tmp/rb.stop; : > /tmp/tok.stop'
guest 'cut -d" " -f1 /proc/uptime > /tmp/t_ready; echo READY_STAMPED'

if [ -z "$TOKEN" ]; then
  echo "  错误：超时未拿到有效 token。DSH 可能仍在启动（TCG 下 node 启动很慢），可直接重跑一次。" >&2
  echo "  guest 日志末尾：" >&2
  guest 'tail -20 /tmp/dsh.log'
  sleep 3
  tail -30 /tmp/serial_out.log 2>/dev/null >&2 || true
  exit 1
fi

echo ""
echo "=== DSH is up ==="
echo "DSH ready: http://127.0.0.1:3080/?token=$TOKEN"
echo "  guest:   http://10.0.2.15:3080/?token=$TOKEN"
echo "  本机浏览器访问：VS Code PORTS 面板转发远程 3080 后打开上面的 ready URL（备选：ssh -N -L 3080:127.0.0.1:3080 隧道）。"
echo ""
HTTP=$(curl --max-time 8 -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:3080/?token=$TOKEN" || echo FAIL)
echo "  smoke check: GET /?token=... -> $HTTP (expect 303)"

if [ "$INSTRUMENT" = 1 ]; then
  echo "[6/6] Post-start microbench + artifact dump..."
  guest 'cd /tmp && gcc -O2 -o /tmp/mmbench /tmp/mmbench.c && { echo MMBENCH_START; /tmp/mmbench; echo MMBENCH_EXIT_$?; } > /tmp/mmbench.log 2>&1; echo MMBENCH_DISPATCHED'
  for i in $(seq 1 90); do
    if grep -aq "MMBENCH_EXIT" /tmp/serial_out.log 2>/dev/null; then break; fi
    sleep 2
  done
  for f in procstat.log vmstat.log dsh_ts.log mmbench.log t_start t_end t_ready; do
    guest "echo FILEMARK_$f; base64 /tmp/$f; echo ENDMARK_$f"
    sleep 2
  done
  echo "  artifacts embedded in /tmp/serial_out.log between FILEMARK_*/ENDMARK_*"
  echo "  cpu profiles in guest /root/prof/*.cpuprofile"
else
  echo "[6/6] Instrumentation artifacts skipped (use --instrument to collect)."
fi
echo "done."
echo "（FAQ 与排障见 QUICKSTART.md）"
