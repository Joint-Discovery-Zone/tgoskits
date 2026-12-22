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
#     repairs them via debugfs if a rebuild reintroduced SSE4.1.
set -euo pipefail
cd /workspace/tgoskits   # PATCHED: copy lives in verify-artifacts; run against repo root

ROOTFS="target/axbuild/rootfs/rootfs-dsh-live.img"
BIN="target/x86_64-unknown-none/release/starryos.bin"
ESP="target/x86_64-unknown-none/release/starryos.esp"
VARS="target/x86_64-unknown-none/release/starryos.vars.fd"
OVMF="/tmp/ostool/ovmf/x64/code.fd"
HELPER_DIR="/tmp"
KOFFI_BASELINE="apps/starry/deepseek-tui/verify/koffi-baseline"

DO_BUILD=1
CHECK_ONLY=0
CPU_FLAGS="qemu64"
for arg in "$@"; do
  case "$arg" in
    --no-build) DO_BUILD=0 ;;
    --sse4) CPU_FLAGS="qemu64,+ssse3,+sse4.1,+sse4.2,+popcnt" ;;
    --check) CHECK_ONLY=1 ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

die() { echo "FATAL: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "missing tool: $1 ($2)"; }

# ---------------------------------------------------------------- preflight
echo "[0/6] Preflight..."
need qemu-system-x86_64 "boot the guest"
need python3 "serial bridge"
need md5sum "kernel/koffi verification"
need debugfs "koffi guard (package e2fsprogs)"
[ -f "$OVMF" ] || die "OVMF firmware missing: $OVMF (expected from /tmp/ostool)"
[ -f "$ROOTFS" ] || die "rootfs image missing: $ROOTFS"
[ -f "$VARS" ] || die "OVMF vars missing: $VARS"
if [ "$DO_BUILD" = 0 ] && [ ! -f "$BIN" ]; then
  die "$BIN missing (and --no-build given); run a build first"
fi
echo "  tools ok, rootfs $(du -h "$ROOTFS" | cut -f1)"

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

image_file_md5() { # $1 = path inside image
  local tmp="/tmp/.koffi_chk.$$"
  rm -f "$tmp"
  if debugfs -R "dump $1 $tmp" "$ROOTFS" >/dev/null 2>&1 && [ -s "$tmp" ]; then
    md5sum "$tmp" | cut -d' ' -f1
    rm -f "$tmp"
  else
    rm -f "$tmp"; echo "MISSING"
  fi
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
  local repaired=0 checked=0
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
    echo "  koffi STALE ($got != $want): $img_path -- repairing via debugfs" >&2
    [ -f "$local_src" ] || die "baseline file missing: $local_src"
    debugfs -w -R "rm $img_path" "$ROOTFS" >/dev/null 2>&1 || true
    debugfs -w -R "write $local_src $img_path" "$ROOTFS" >/dev/null 2>&1 \
      || die "debugfs write failed for $img_path"
    got=$(image_file_md5 "$img_path")
    [ "$got" = "$want" ] || die "koffi repair verification failed for $img_path (got $got)"
    echo "  koffi repaired+verified: $img_path"
    repaired=$((repaired + 1))
  done
  echo "  koffi guard: $checked checked, $repaired repaired"
}

generate_helpers
ensure_koffi

if [ "$CHECK_ONLY" = 1 ]; then
  echo "=== --check: preflight + helpers + koffi guard all OK (no boot) ==="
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
[ -f "$BIN" ] || die "$BIN missing"

echo "[2/6] Sync ESP (build does NOT do this)..."
cp "$BIN" "$ESP/EFI/BOOT/BOOTX64.EFI"
echo "  bin  md5: $(md5sum "$BIN" | cut -d' ' -f1)"
echo "  efi  md5: $(md5sum "$ESP/EFI/BOOT/BOOTX64.EFI" | cut -d' ' -f1)"
echo "  rootfs: $ROOTFS ($(du -h "$ROOTFS" | cut -f1))"

if [ "${EVICT_BEFORE:-0}" = 1 ]; then
  echo "  evicting host page cache for boot images (EVICT_BEFORE=1)"
  python3 /tmp/evict_cache.py /workspace/tgoskits/target/axbuild/rootfs/rootfs-dsh-live.img /workspace/tgoskits/target/x86_64-unknown-none/release/starryos.bin /workspace/tgoskits/target/x86_64-unknown-none/release/starryos.esp/EFI/BOOT/BOOTX64.EFI /workspace/tgoskits/target/x86_64-unknown-none/release/starryos.vars.fd || true
fi
echo "[3/6] Start QEMU (cpu=$CPU_FLAGS)..."
pkill -9 -f "qemu-system" 2>/dev/null || true
pkill -9 -f "serial_bridge" 2>/dev/null || true
sleep 2
rm -f /tmp/serial_out.log /tmp/serial_in
mkfifo /tmp/serial_in 2>/dev/null || true

setsid nohup qemu-system-x86_64 \
  -machine q35,accel=kvm:tcg -nographic \
  -cpu "$CPU_FLAGS" \
  -m 2G -smp 6 \
  -serial tcp:127.0.0.1:4444,server=on,wait=off \
  -device nvme,drive=disk0,serial=tgoskits,max_ioqpairs=64,msix_qsize=65 \
  -drive id=disk0,if=none,format=raw,file="$ROOTFS" \
  -device virtio-net-pci,netdev=net0 \
  -netdev user,id=net0,hostfwd=tcp::3080-10.0.2.15:3080 \
  -drive if=pflash,format=raw,unit=0,readonly=on,file="$OVMF" \
  -drive if=pflash,format=raw,unit=1,file="$VARS" \
  -drive format=raw,file=fat:rw:"$ESP" \
  > /tmp/qemu-dsh.log 2>&1 < /dev/null &
QEMU_PID=$!
echo "  QEMU PID=$QEMU_PID"
sleep 4
setsid nohup python3 "$HELPER_DIR/serial_bridge.py" > /tmp/bridge.log 2>&1 < /dev/null &
BRIDGE_PID=$!
echo "  serial bridge started (FIFO single-writer: this script) pid=$BRIDGE_PID"

# HARNESS-HARDEN: bridge exit is never a normal end mid-run: `=== serial closed ===`
# marks QEMU-socket EOF (guest/QEMU died); a killed bridge writes nothing, so also
# probe the captured pid. Callers must FAIL explicitly, never stall on a dead FIFO.
bridge_dead() {
  grep -aq '=== serial closed ===' /tmp/serial_out.log 2>/dev/null && return 0
  ! kill -0 "$BRIDGE_PID" 2>/dev/null
}

# serial helper: write one command into the guest shell
# HARNESS-HARDEN (poison-1 45h-zombie lesson): with no FIFO reader (dead bridge)
# a plain `echo > fifo` blocks forever at open(); route the write through
# timeout(1)+dd (dd opens the FIFO inside the timed process) so a dead bridge
# surfaces as a warning instead of hanging the control loop.
guest() {
  printf '%s\n' "$1" | timeout 15 dd of=/tmp/serial_in status=none 2>/dev/null \
    || echo "  [guest-warn] serial_in write failed/timed out (bridge/FIFO dead?)" >&2
  sleep 2
}

# probe marker trick: the echoed command line contains $(printf 'x') literally,
# only the real output line prints the expanded marker, so grep matches output only.
BOOT_MARK="PROBE_RESULT_xOK"

echo "[4/6] Wait for guest shell..."
READY=0
for i in $(seq 1 30); do
  guest "echo PROBE_RESULT_\$(printf 'x')OK"
  sleep 5
  if bridge_dead; then
    echo "FAIL_AT=$(date +%s) reason=bridge-exited stage=guest-shell-wait (serial closed != normal end)" >&2
    exit 1
  fi
  if grep -aq "$BOOT_MARK" /tmp/serial_out.log 2>/dev/null; then READY=1; break; fi
done
if [ "$READY" != 1 ]; then
  echo "  WARNING: guest shell not ready after 150s; last serial lines:" >&2
  tail -20 /tmp/serial_out.log 2>/dev/null >&2 || true
  echo "  also check /tmp/qemu-dsh.log" >&2
  exit 1
fi
echo "  guest shell ready."

echo "[4.5/6] Upload instrumentation scripts into guest..."
upload_file() {
  local dst="$1" src="$2"
  { printf "cat > %s <<'ZZEOF'\n" "$dst"; cat "$src"; printf 'ZZEOF\n'; } \
    | timeout 30 dd of=/tmp/serial_in status=none 2>/dev/null \
    || echo "  [upload-warn] serial_in write failed/timed out for $dst" >&2
  sleep 2
}
upload_file /tmp/poll.sh "$HELPER_DIR/poll.sh"
upload_file /tmp/vmpoll.sh "$HELPER_DIR/vmpoll.sh"
upload_file /tmp/mmbench.c "$HELPER_DIR/mmbench.c"
guest 'ls -la /tmp/poll.sh /tmp/vmpoll.sh /tmp/mmbench.c | wc -l'

echo "[5/6] Start DSH in guest (single instance; poll for token, up to 12 min)..."
guest 'pkill -9 -f "bin.js web" 2>/dev/null; export DSH_HOME=/root/.dsh; rm -f "$DSH_HOME/.credentials.yaml.lock"; sleep 1; mkdir -p /root/prof; : > /tmp/dsh.log; : > /tmp/dsh_ts.log; : > /tmp/procstat.log; : > /tmp/vmstat.log; echo PREP_DONE'
guest '( tail -f /tmp/dsh.log | while IFS= read -r l; do echo "$(cut -d" " -f1 /proc/uptime) $l"; done >> /tmp/dsh_ts.log & ); ( sh /tmp/vmpoll.sh /tmp/vmstat.log & ); echo PRELAUNCH_TS_$(cut -d" " -f1 /proc/uptime)'
guest 'U=$(cut -d" " -f1 /proc/uptime); echo $U > /tmp/t_start; ( NODE_OPTIONS="--cpu-prof --cpu-prof-dir=/root/prof" node /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js web --no-open --host 10.0.2.15 --port 3080 > /tmp/dsh.log 2>&1; cut -d" " -f1 /proc/uptime > /tmp/t_end ) & echo DSH_LAUNCHED'
guest 'NPID=""; for i in $(seq 1 40); do NPID=$(pgrep -f "bin.js web" | head -1); [ -n "$NPID" ] && break; sleep 0.5; done; echo NODEPID_$NPID; ( sh /tmp/poll.sh $NPID /tmp/procstat.log & ); echo POLLERS_STARTED'

TOKEN=""
POLL_DEADLINE=$(( $(date +%s) + 720 ))  # HARNESS-HARDEN: hard wall-clock cap for the nominal 12min window
for i in $(seq 1 72); do
  sleep 10
  if bridge_dead; then
    echo "FAIL_AT=$(date +%s) reason=bridge-exited stage=token-poll (serial closed != normal end)" >&2
    exit 1
  fi
  guest 'grep -ao "token=[A-Za-z0-9_-]*" /tmp/dsh.log | tail -1'
  TOKEN=$(grep -ao "token=[A-Za-z0-9_-]*" /tmp/serial_out.log 2>/dev/null | tail -1 | cut -d= -f2 || true)  # PATCHED: set -euo pipefail + empty grep = script death on first poll
  if [ -n "$TOKEN" ]; then break; fi
  if [ "$(date +%s)" -ge "$POLL_DEADLINE" ]; then
    echo "  [poll-warn] token-poll wall-clock deadline (720s) hit at iteration $i; falling through to no-token FAIL" >&2
    break
  fi
done

guest 'cut -d" " -f1 /proc/uptime > /tmp/t_ready; echo READY_STAMPED'

if [ -z "$TOKEN" ]; then
  echo "FAIL_AT=$(date +%s) reason=no-token-in-window stage=token-poll" >&2
  echo "  WARNING: no token within 12 min. DSH may still be starting (current kernels are slow at startup)" >&2
  echo "  last guest log lines:" >&2
  guest 'tail -20 /tmp/dsh.log'
  sleep 3
  tail -30 /tmp/serial_out.log 2>/dev/null >&2 || true
  exit 1
fi

echo ""
echo "=== DSH is up ==="
echo "  guest:   http://10.0.2.15:3080/?token=$TOKEN"
echo "  browser: http://127.0.0.1:3080/?token=$TOKEN   (via hostfwd)"
echo ""
HTTP=$(curl --max-time 8 -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:3080/?token=$TOKEN" || echo FAIL)
echo "  smoke check: GET /?token=... -> $HTTP (expect 303)"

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
