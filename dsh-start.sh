#!/usr/bin/env bash
# One-shot: build kernel + boot QEMU + start DSH
set -euo pipefail
cd /workspace/tgoskits

ROOTFS="target/axbuild/rootfs/rootfs-dsh-live.img"
ESP="target/x86_64-unknown-none/release/starryos.esp"
VARS="target/x86_64-unknown-none/release/starryos.vars.fd"
OVMF="/tmp/ostool/ovmf/x64/code.fd"

echo "[1/3] Building kernel..."
cargo xtask starry build --arch x86_64

echo "[2/3] Starting QEMU..."
pkill -9 -f "qemu-system" 2>/dev/null || true
pkill -9 -f serial_bridge 2>/dev/null || true
sleep 2
rm -f /tmp/serial_out.log /tmp/serial_in
mkfifo /tmp/serial_in 2>/dev/null || true

setsid nohup qemu-system-x86_64 \
  -machine q35,accel=kvm:tcg -nographic \
  -cpu qemu64,+ssse3,+sse4.1,+sse4.2,+popcnt \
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
echo "  Bridge started"

echo "[3/3] Waiting for boot..."
sleep 100
echo 'echo READY' > /tmp/serial_in
sleep 15

if grep -q "READY" /tmp/serial_out.log 2>/dev/null; then
  echo "  System ready! Starting DSH..."
  echo 'nohup node /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js web --no-open --host 10.0.2.15 --port 3080 > /tmp/dsh.log 2>&1 & echo DSH_STARTED' > /tmp/serial_in
  sleep 150
  echo 'cat /tmp/dsh.log' > /tmp/serial_in
  sleep 15
  echo ""
  echo "=== DSH Log ==="
  grep -a "token=" /tmp/serial_out.log | tail -1
  echo ""
  echo "=== Open in browser ==="
  echo "  http://127.0.0.1:3080/?token=<token>"
else
  echo "  WARNING: System not ready yet. Check /tmp/serial_out.log"
fi
