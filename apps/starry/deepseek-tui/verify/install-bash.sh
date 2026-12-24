#!/usr/bin/env bash
# 为 rootfs 树安装 GNU bash（StarryOS guest 是 Alpine/musl，默认只有 busybox ash）。
#
# 用途：DSH 的 bash 工具与大量脚本硬依赖 /bin/bash；rootfs 构建树缺 bash 时用本脚本补齐，
# 之后按 deploy 记录重建 rootfs-dsh-live.img（mke2fs -d <树> ...）即可永久带上 bash。
#
# 用法：
#   sudo ./install-bash.sh /tmp/rootfs-tree        # 展开进 rootfs 树
#   sudo ./install-bash.sh /                       # 直接修正在运行的 guest 根（调试用）
#
# 依赖链（Alpine v3.23 main x86_64，apk 副本在本目录 bash-apks/，也可从镜像重下）：
#   bash 5.3.3-r1 -> readline 8.3.1-r0 -> libncursesw 6.5_p20251123-r0
# 展开即安装：apk 就是 gzip tar，tar -xzf 即可，排除 .PKGINFO/.SIGN*/脚本元数据。
set -euo pipefail

ROOT="${1:-/tmp/rootfs-tree}"
HERE="$(cd "$(dirname "$0")" && pwd)"
APKS="$HERE/bash-apks"

[ -d "$ROOT" ] || { echo "根目录不存在: $ROOT" >&2; exit 1; }
[ -w "$ROOT" ] || { echo "需要 root 权限写入 $ROOT（树目录多为 root 属主）: 请 sudo 重跑" >&2; exit 1; }

for p in bash-5.3.3-r1 readline-8.3.1-r0 libncursesw-6.5_p20251123-r0; do
    f="$APKS/$p.apk"
    if [ ! -f "$f" ]; then
        echo "本地缺 $f，从清华镜像下载..."
        curl -fsSL -o "$f" "https://mirrors.tuna.tsinghua.edu.cn/alpine/v3.23/main/x86_64/$p.apk"
    fi
    echo "-- 展开 $p"
    tar -xzf "$f" -C "$ROOT" \
        --exclude=".PKGINFO" --exclude=".SIGN*" \
        --exclude=".post-install" --exclude=".post-upgrade" --exclude=".pre-deinstall" \
        2> >(grep -v "Ignoring unknown extended header" >&2 || true)
done

echo "=== 校验 ==="
fail=0
for f in "$ROOT/bin/bash" "$ROOT/usr/lib/libreadline.so.8.3" "$ROOT/usr/lib/libncursesw.so.6.5"; do
    if [ -f "$f" ]; then echo "OK  $f"; else echo "MISS $f"; fail=1; fi
done
if [ -x "$ROOT/bin/bash" ]; then
    echo "bash 文件类型: $(file -b "$ROOT/bin/bash" | cut -c1-60)"
fi
[ "$fail" = 0 ] && echo "BASH_INSTALL_OK" || { echo "BASH_INSTALL_FAIL" >&2; exit 1; }
