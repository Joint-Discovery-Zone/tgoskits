#!/usr/bin/env bash
# One-shot: build kernel + boot QEMU + start DSH (guest) + hand out token URL.
#
# Usage:
#   bash dsh-start.sh            # build + sync ESP + boot + start DSH
#   bash dsh-start.sh --no-build # skip cargo build (still syncs ESP from existing bin)
#   bash dsh-start.sh --sse4     # legacy CPU flags (+ssse3,+sse4.1,+sse4.2,+popcnt)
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
set -euo pipefail
cd /workspace/tgoskits

ROOTFS="target/axbuild/rootfs/rootfs-dsh-live.img"
BIN="target/x86_64-unknown-none/release/starryos.bin"
ESP="target/x86_64-unknown-none/release/starryos.esp"
VARS="target/x86_64-unknown-none/release/starryos.vars.fd"
OVMF="/tmp/ostool/ovmf/x64/code.fd"

DO_BUILD=1
CPU_FLAGS="qemu64"
for arg in "$@"; do
  case "$arg" in
    --no-build) DO_BUILD=0 ;;
    --sse4) CPU_FLAGS="qemu64,+ssse3,+sse4.1,+sse4.2,+popcnt" ;;
    *) echo "unknown option: $arg" >&2; exit 2 ;;
  esac
done

echo "[1/5] Build kernel..."
if [ "$DO_BUILD" = 1 ]; then
  cargo xtask starry build --arch x86_64
else
  echo "  (skipped: --no-build)"
fi
[ -f "$BIN" ] || { echo "FATAL: $BIN missing" >&2; exit 1; }

echo "[2/5] Sync ESP (build does NOT do this)..."
cp "$BIN" "$ESP/EFI/BOOT/BOOTX64.EFI"
echo "  bin  md5: $(md5sum "$BIN" | cut -d' ' -f1)"
echo "  efi  md5: $(md5sum "$ESP/EFI/BOOT/BOOTX64.EFI" | cut -d' ' -f1)"
[ -f "$ROOTFS" ] || { echo "FATAL: $ROOTFS missing" >&2; exit 1; }
echo "  rootfs: $ROOTFS ($(du -h "$ROOTFS" | cut -f1))"

echo "[3/5] Start QEMU (cpu=$CPU_FLAGS)..."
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
setsid nohup python3 /tmp/serial_bridge.py > /tmp/bridge.log 2>&1 < /dev/null &
echo "  serial bridge started (FIFO single-writer: this script)"

# serial helper: write one command into the guest shell
guest() { echo "$1" > /tmp/serial_in; sleep 2; }

# probe marker trick: the echoed command line contains $(printf 'x') literally,
# only the real output line prints the expanded marker, so grep matches output only.
BOOT_MARK="PROBE_RESULT_xOK"

echo "[4/5] Wait for guest shell..."
READY=0
for i in $(seq 1 30); do
  guest "echo PROBE_RESULT_\$(printf 'x')OK"
  sleep 5
  if grep -aq "$BOOT_MARK" /tmp/serial_out.log 2>/dev/null; then READY=1; break; fi
done
if [ "$READY" != 1 ]; then
  echo "  WARNING: guest shell not ready after 150s; check /tmp/serial_out.log / /tmp/qemu-dsh.log" >&2
  exit 1
fi
echo "  guest shell ready."

echo "[4.5/6] Upload instrumentation scripts into guest..."
upload_file() {
  local dst="$1" src="$2"
  { printf "cat > %s <<'ZZEOF'\n" "$dst"; cat "$src"; printf 'ZZEOF\n'; } > /tmp/serial_in
  sleep 2
}
upload_file /tmp/poll.sh /tmp/poll.sh
upload_file /tmp/vmpoll.sh /tmp/vmpoll.sh
upload_file /tmp/mmbench.c /tmp/mmbench.c
guest 'ls -la /tmp/poll.sh /tmp/vmpoll.sh /tmp/mmbench.c | wc -l'

echo "[5/6] Start DSH in guest (single instance; poll for token, up to 12 min)..."
guest 'pkill -9 -f "bin.js web" 2>/dev/null; export DSH_HOME=/root/.dsh; rm -f "$DSH_HOME/.credentials.yaml.lock"; sleep 1; mkdir -p /root/prof; : > /tmp/dsh.log; : > /tmp/dsh_ts.log; : > /tmp/procstat.log; : > /tmp/vmstat.log; echo PREP_DONE'
guest '( tail -f /tmp/dsh.log | while IFS= read -r l; do echo "$(cut -d" " -f1 /proc/uptime) $l"; done >> /tmp/dsh_ts.log & ); ( sh /tmp/vmpoll.sh /tmp/vmstat.log & ); echo PRELAUNCH_TS_$(cut -d" " -f1 /proc/uptime)'
guest 'U=$(cut -d" " -f1 /proc/uptime); echo $U > /tmp/t_start; ( NODE_OPTIONS="--cpu-prof --cpu-prof-dir=/root/prof" node /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js web --no-open --host 10.0.2.15 --port 3080 > /tmp/dsh.log 2>&1; cut -d" " -f1 /proc/uptime > /tmp/t_end ) & echo DSH_LAUNCHED'
guest 'NPID=""; for i in $(seq 1 40); do NPID=$(pgrep -f "bin.js web" | head -1); [ -n "$NPID" ] && break; sleep 0.5; done; echo NODEPID_$NPID; ( sh /tmp/poll.sh $NPID /tmp/procstat.log & ); echo POLLERS_STARTED'

TOKEN=""
for i in $(seq 1 72); do
  sleep 10
  guest 'grep -ao "token=[A-Za-z0-9_-]*" /tmp/dsh.log | tail -1'
  TOKEN=$(grep -ao "token=[A-Za-z0-9_-]*" /tmp/serial_out.log 2>/dev/null | tail -1 | cut -d= -f2)
  if [ -n "$TOKEN" ]; then break; fi
done

guest 'cut -d" " -f1 /proc/uptime > /tmp/t_ready; echo READY_STAMPED'

if [ -z "$TOKEN" ]; then
  echo "  WARNING: no token within 12 min. DSH may still be starting (current kernels are slow at startup)" >&2
  echo "  Inspect inside guest:  cat /tmp/dsh.log" >&2
  echo "  Or host serial log:    /tmp/serial_out.log" >&2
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
