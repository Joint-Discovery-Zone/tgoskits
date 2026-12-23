#!/usr/bin/env bash
# rebuild-koffi-baseline.sh —— koffi.node 治本重建：消除 cnoke.cjs 硬编码的
# -march=x86-64-v2（SSE4.1+SSE4.2+POPCNT 基线）。
#
# 背景：guest 用纯 `-cpu qemu64`（SSE2-only）时，koffi 3.1.1 预编译 musl 变体的
# .text 中无条件烘入 173 条 SSE4.1 指令（pinsrq 等，如 0x65aef），FFI 分派即 SIGILL。
# 根因：koffi 包自带构建工具 cnoke.cjs:320-321 内嵌 CMake 模板硬编码
#   set(CMAKE_<lang>_FLAGS_RELEASE "... -march=x86-64-v2")
# 本脚本用 x86-64 基线重编两个变体（musl_x64 / linux_x64），扫描确认零 SSE4.1/4.2/
# POPCNT 指令，跑 FFI smoke，最后替换 rootfs 树里 koffi 的最终加载位置。
#
# 用法：bash rebuild-koffi-baseline.sh          # 在能访问 /tmp/rootfs-tree 的构建主机上执行
# 环境变量可覆盖：WORK / ROOTFS_TREE / SKIP_INSTALL=1
# 依赖：node(>=20) cmake ninja(或 make) g++(host, 供 glibc 变体) curl patch
#
# 工具链备注（实测）：
#   - musl.cc 的 x86_64-linux-musl-cross（GCC 11.2.1）不可用：其 musl 头无 statx，
#     koffi lib/native/base/base.cc:2955 使用 struct statx / STATX_* 编译失败。
#   - Bootlin buildroot x86-64 musl stable-2024.02-1（GCC 13.x + musl 1.2.5）可用。
#   - 本机 docker 在嵌套环境 overlayfs 挂载被禁（layer 解压失败），容器路线不通。
set -euo pipefail

WORK=${WORK:-/tmp/koffi-rebuild-work}
ROOTFS_TREE=${ROOTFS_TREE:-/tmp/rootfs-tree}
SKIP_INSTALL=${SKIP_INSTALL:-0}
TOOLCHAIN_URL="https://toolchains.bootlin.com/downloads/releases/toolchains/x86-64/tarballs/x86-64--musl--stable-2024.02-1.tar.bz2"
TOOLCHAIN_DIR="$WORK/x86-64--musl--stable-2024.02-1"
MU="$TOOLCHAIN_DIR/bin/x86_64-buildroot-linux-musl-gcc"
MUX="$TOOLCHAIN_DIR/bin/x86_64-buildroot-linux-musl-g++"
PATCH_FILE="$(cd "$(dirname "$0")" && pwd)/koffi-cnoke-march-x86-64.patch"
HERE="$(cd "$(dirname "$0")" && pwd)"

log() { echo "[rebuild-koffi] $*"; }
die() { echo "[rebuild-koffi] FATAL: $*" >&2; exit 1; }

# SSE4.1/SSE4.2/POPCNT 扫描：助记符 + 原始编码两种方法，命中数必须为 0
scan_sse() {
  local bin="$1" mnem raw
  mnem=$(objdump -d "$bin" | grep -cE 'pinsr[qdbw]|pextr[qdbw]|pminu[dbw]|pmaxu[dbw]|pmins[dbw]|pmaxs[dbw]|pmovzxdq|pmovsxdq|pmovzxbq|pmovsxbq|roundsd|roundss|roundpd|roundps|pblendvb|pblendw|pblendd|ptest|pcmpgtq|phminposuw|palignr|pmulld|pmuludq|insertps|extractps|dppd|dpps|mpsadbw|packusdw|pcmpistr|pcmpestr|popcnt|crc32' || true)
  raw=$(od -An -tx1 -v "$bin" | tr -s ' ' '\n' | tr '\n' ' ' | grep -o '66 0f 38\|66 0f 3a\|66 48 0f 38\|66 48 0f 3a\|66 49 0f 38\|66 49 0f 3a\|66 4c 0f 38\|66 4c 0f 3a\|f3 0f b8' | wc -l || true)
  log "SSE4.x scan $(basename "$(dirname "$bin")")/$(basename "$bin"): mnemonic=$mnem raw=$raw"
  [ "$mnem" = "0" ] && [ "$raw" = "0" ] || die "SSE4.x 指令残留（mnemonic=$mnem raw=$raw）: $bin"
}

# ---- 0. 工作区与源码 ----
mkdir -p "$WORK"
[ -f "$ROOTFS_TREE/opt/dsh/node_modules/koffi/cnoke.cjs" ] || die "找不到 $ROOTFS_TREE/opt/dsh/node_modules/koffi（koffi 源码包）"
[ -f "$PATCH_FILE" ] || die "找不到补丁 $PATCH_FILE"

if [ ! -d "$TOOLCHAIN_DIR" ]; then
  log "下载 Bootlin musl 工具链 ..."
  curl -sL -o "$WORK/bootlin-musl.tar.bz2" "$TOOLCHAIN_URL"
  tar xjf "$WORK/bootlin-musl.tar.bz2" -C "$WORK"
fi
[ -x "$MU" ] && [ -x "$MUX" ] || die "工具链不完整: $TOOLCHAIN_DIR"

for variant in glibc musl; do
  rm -rf "$WORK/koffi-$variant"
  cp -a "$ROOTFS_TREE/opt/dsh/node_modules/koffi" "$WORK/koffi-$variant"
  # 应用 -march=x86-64-v2 → -march=x86-64 补丁（cnoke.cjs:320-321，共 2 处）
  (cd "$WORK/koffi-$variant" && patch -p0 --forward < "$PATCH_FILE") \
    || (cd "$WORK/koffi-$variant" && sed -i 's/march=x86-64-v2/march=x86-64/g' cnoke.cjs)
  grep -q 'march=x86-64"' "$WORK/koffi-$variant/cnoke.cjs" || die "补丁未生效: $WORK/koffi-$variant/cnoke.cjs"
  grep -q 'x86-64-v2' "$WORK/koffi-$variant/cnoke.cjs" && die "x86-64-v2 残留: $WORK/koffi-$variant/cnoke.cjs" || true
done

# ---- 1. glibc 变体（host 编译器）----
log "构建 glibc 变体 ..."
(cd "$WORK/koffi-glibc" && node ./cnoke.cjs build -P . -D src/koffi --release > "$WORK/build-glibc.log" 2>&1) \
  || { tail -20 "$WORK/build-glibc.log"; die "glibc 构建失败"; }
GLIBC_NODE="$WORK/koffi-glibc/build/koffi/linux_x64/koffi.node"
[ -f "$GLIBC_NODE" ] || die "glibc 产物缺失: $GLIBC_NODE"
scan_sse "$GLIBC_NODE"

# ---- 2. musl 变体（Bootlin 交叉工具链）----
# 注意：cnoke 不感知 libc，输出目录同样叫 build/koffi/linux_x64/
log "构建 musl 变体 ..."
(cd "$WORK/koffi-musl" && CC="$MU" CXX="$MUX" node ./cnoke.cjs build -P . -D src/koffi --release > "$WORK/build-musl.log" 2>&1) \
  || { tail -20 "$WORK/build-musl.log"; die "musl 构建失败"; }
MUSL_NODE="$WORK/koffi-musl/build/koffi/linux_x64/koffi.node"
[ -f "$MUSL_NODE" ] || die "musl 产物缺失: $MUSL_NODE"
scan_sse "$MUSL_NODE"

# ---- 3. FFI smoke ----
# 3a. glibc 产物 + host node
SMOKE="$WORK/smoke"; mkdir -p "$SMOKE/node_modules/@koromix/koffi-linux-x64/linux_x64"
cp -a "$WORK/koffi-glibc/." "$SMOKE/node_modules/koffi/"
cp "$GLIBC_NODE" "$SMOKE/node_modules/@koromix/koffi-linux-x64/linux_x64/koffi.node"
cp "$ROOTFS_TREE/opt/dsh/node_modules/@koromix/koffi-linux-x64/package.json" "$ROOTFS_TREE/opt/dsh/node_modules/@koromix/koffi-linux-x64/index.js" \
   "$SMOKE/node_modules/@koromix/koffi-linux-x64/"
printf 'int add(int a, int b) { return a + b; }\n' > "$WORK/libtest.c"
cc -shared -fPIC -O2 -o "$SMOKE/libtest-glibc.so" "$WORK/libtest.c"
cat > "$SMOKE/test-glibc.js" <<'EOF'
const koffi = require('koffi');
const add = koffi.load(process.argv[2]).func('int add(int, int)');
const r = add(2, 3);
console.log('FFI_RESULT add(2, 3) =', r);
if (r !== 5) { console.error('KOFFI_FFI_SMOKE_FAIL'); process.exit(1); }
console.log('KOFFI_FFI_SMOKE_OK');
EOF
log "glibc FFI smoke（host node）..."
(cd "$SMOKE" && node test-glibc.js "$SMOKE/libtest-glibc.so")

# 3b. musl 产物 + rootfs 内 musl node（借 rootfs 的 ld-musl 加载器在构建主机上直跑）
LOADER="$ROOTFS_TREE/lib/ld-musl-x86_64.so.1"
LP="$ROOTFS_TREE/lib:$ROOTFS_TREE/usr/lib:$ROOTFS_TREE/usr/local/lib"
"$MU" -shared -fPIC -O2 -o "$SMOKE/libtest-musl.so" "$WORK/libtest.c"
mkdir -p "$SMOKE/node_modules/@koromix/koffi-linux-x64/musl_x64"
cp "$MUSL_NODE" "$SMOKE/node_modules/@koromix/koffi-linux-x64/musl_x64/koffi.node"
mv "$SMOKE/node_modules/@koromix/koffi-linux-x64/linux_x64" "$SMOKE/node_modules/@koromix/koffi-linux-x64/linux_x64.off"  # 只留 musl 候选，确保加载的是 musl 变体
log "musl FFI smoke（rootfs node + ld-musl 加载器）..."
(cd "$SMOKE" && "$LOADER" --library-path "$LP" "$ROOTFS_TREE/usr/bin/node" test-glibc.js "$SMOKE/libtest-musl.so")

# ---- 4. 安装到 rootfs 树的最终加载位置（先备份原文件）----
# koffi 的加载器候选：node_modules/@koromix/koffi-linux-x64/{musl_x64,linux_x64}/koffi.node
# rootfs 树内两处安装（/opt/dsh 与 /usr/local/lib/.../dsh）都会被引用，一并替换。
if [ "$SKIP_INSTALL" = "1" ]; then
  log "SKIP_INSTALL=1，跳过安装。产物：$MUSL_NODE / $GLIBC_NODE"
  exit 0
fi
BK="$WORK/backup-koffi-$(date +%Y%m%d%H%M%S)"; mkdir -p "$BK"
for base in \
  "$ROOTFS_TREE/opt/dsh/node_modules/@koromix/koffi-linux-x64" \
  "$ROOTFS_TREE/usr/local/lib/node_modules/@deepseek-ai/dsh/node_modules/@koromix/koffi-linux-x64"; do
  [ -d "$base" ] || { log "跳过不存在的 $base"; continue; }
  mkdir -p "$BK/$(echo "$base" | tr / _)"
  cp "$base/musl_x64/koffi.node" "$base/linux_x64/koffi.node" "$BK/$(echo "$base" | tr / _)/" 2>/dev/null || true
  sudo cp "$MUSL_NODE" "$base/musl_x64/koffi.node"
  sudo cp "$GLIBC_NODE" "$base/linux_x64/koffi.node"
  log "已替换: $base（原文件备份于 $BK）"
done

# ---- 5. 安装后复检 ----
for base in \
  "$ROOTFS_TREE/opt/dsh/node_modules/@koromix/koffi-linux-x64" \
  "$ROOTFS_TREE/usr/local/lib/node_modules/@deepseek-ai/dsh/node_modules/@koromix/koffi-linux-x64"; do
  [ -d "$base" ] && scan_sse "$base/musl_x64/koffi.node" && scan_sse "$base/linux_x64/koffi.node" || true
done
log "全部完成。guest 验证步骤见同目录 README.md 的『koffi SSE4.1 治本重建』一节。"
