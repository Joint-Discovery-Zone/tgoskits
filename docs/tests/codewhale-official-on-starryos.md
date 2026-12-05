# 官方原版 Codewhale 在 StarryOS 上的安装与运行记录

> 记录日期：2026-12-04
> 仓库：`Joint-Discovery-Zone/tgoskits`，分支 `dev`，HEAD `7a4841d86`
> 结论：**Codewhale 静态二进制在 StarryOS x86_64 上成功运行**

> ⚠️ **重要更正**：本文档记录的是 **Codewhale**（`codewhale-hq/CodeWhale`，Rust 编写的第三方 TUI），
> **不是** DeepSeek 官方的 **DSH（DeepSeek Harness）**。
> 真正的 DSH 是 `deepseek-ai/deepseek-harness`（TypeScript/Node.js，Web UI），
> 见 [deepseek-harness-on-starryos.md](./deepseek-harness-on-starryos.md)。
> 两者是完全不同的项目，请勿混淆。

## 1. 背景与关键发现

### 1.1 Codewhale 简介

Codewhale 是一个 Rust 编写的终端 AI coding agent（前身 `DeepSeek-TUI`，仓库内 `apps/starry/deepseek-tui` 使用的 tag `v0.8.18`）：

- 官方仓库：<https://github.com/codewhale-hq/CodeWhale>
- 官方安装方式：`curl -fsSL https://codewhale.net/install.sh | sh`
- 安装产物：`codewhale`（主程序）与 `codew`（短别名），默认装到 `~/.local/bin`
- 最新版本：`v0.10.4`（commit `48669ad108fa`）

### 1.2 官方 Linux x64 二进制是静态链接

这是本次能直接运行的关键：

```text
$ file codewhale-linux-x64
ELF 64-bit LSB pie executable, x86-64, static-pie linked, stripped

$ readelf -l codewhale-linux-x64 | grep -i interpreter
（无输出，无动态解释器）

$ readelf -d codewhale-linux-x64 | grep NEEDED
（无输出，无动态依赖库）
```

与仓库内旧的 `deepseek-tui`（动态链接 musl + `libdbus-1.so.3`）不同，官方 `codewhale-linux-x64` 是 **static-pie**，不依赖 glibc/musl 动态库，因此可直接放入 StarryOS 的 Alpine（musl）rootfs 运行。

> 注：官方安装脚本对 Linux x64 下载的就是这个静态二进制；arm64 从 v0.9.6 起也是静态 musl。

## 2. 环境准备

### 2.1 宿主机依赖

| 依赖 | 用途 | 检查 |
| --- | --- | --- |
| Rust nightly | 编译 StarryOS | `cargo --version` |
| e2fsprogs（`debugfs`） | 注入二进制到 rootfs | `command -v debugfs` |
| QEMU（`qemu-system-x86_64`） | 运行 StarryOS | `command -v qemu-system-x86_64` |
| `curl` | 下载官方二进制 | `command -v curl` |

### 2.2 修复仓库权限（本次遇到）

之前用 root 跑过命令，导致 `target/`、`.git/`、`tmp/`、`download/` 等目录被 root 拥有，构建报 `Permission denied (os error 13)`。修复：

```bash
cd /workspace/tgoskits
sudo chown -R "$USER:$USER" .
```

## 3. 构建 StarryOS

```bash
cd /workspace/tgoskits

# 1) 准备 rootfs（已存在则跳过下载）
cargo xtask starry rootfs --arch x86_64

# 2) 构建内核
cargo xtask starry build --arch x86_64
```

产物：

```text
target/x86_64-unknown-none/release/starryos       # ELF
target/x86_64-unknown-none/release/starryos.bin   # 裸二进制
```

本次构建结果：`starry build ... done (23.78s)`，`rc=0`。

## 4. 安装官方原版 DSH

### 4.1 官方安装脚本（宿主机）

```bash
curl -fsSL https://codewhale.net/install.sh | sh
```

该脚本会：
1. 检测平台（`linux-x64`）；
2. 下载 `codewhale-linux-x64` 与 `codew-linux-x64`；
3. 用 `codewhale-artifacts-sha256.txt` 校验 SHA256；
4. 安装到 `~/.local/bin`（可用 `CODEWHALE_INSTALL_DIR` 覆盖）。

### 4.2 直接下载二进制（用于注入 StarryOS）

```bash
curl -fsSL \
  https://github.com/codewhale-hq/Codewhale/releases/download/v0.10.4/codewhale-linux-x64 \
  -o /tmp/codewhale-linux-x64
chmod +x /tmp/codewhale-linux-x64
```

宿主机验证：

```text
$ /tmp/codewhale-linux-x64 --version
codewhale 0.10.4 (48669ad108fa)
```

## 5. 注入 rootfs 并在 StarryOS 中运行

### 5.1 复制 rootfs 并注入二进制

```bash
cd /workspace/tgoskits
cp --reflink=auto target/axbuild/rootfs/rootfs-x86_64-alpine.img /tmp/rootfs-codewhale.img

cat > /tmp/inject.debugfs <<'EOF'
mkdir /usr/local
mkdir /usr/local/bin
rm /usr/local/bin/codewhale
write /tmp/codewhale-linux-x64 /usr/local/bin/codewhale
sif /usr/local/bin/codewhale mode 0100755
quit
EOF

debugfs -w -f /tmp/inject.debugfs /tmp/rootfs-codewhale.img
```

### 5.2 QEMU 配置

```toml
# /tmp/qemu-codewhale-full.toml
args = [
    "-machine", "q35",
    "-nographic",
    "-m", "2G",
    "-device", "nvme,drive=disk0,serial=tgoskits,max_ioqpairs=64,msix_qsize=65",
    "-drive", "id=disk0,if=none,format=raw,file=${workspace}/target/axbuild/rootfs/rootfs-x86_64-alpine.img",
    "-device", "virtio-net-pci,netdev=net0",
    "-netdev", "user,id=net0",
]
uefi = true
to_bin = true
fail_regex = ["(?i)\\bpanic(?:ked)?\\b", "(?i)page fault", "(?i)segmentation fault"]
timeout = 240

[[shell_check_steps]]
shell_prefix = "root@starry:"
shell_cmd = '''
export HOME=/root
export USER=root
export SHELL=/bin/sh
export TERM=xterm-256color
export PATH=/usr/local/bin:/usr/bin:/bin:/sbin
set -e
codewhale --version
codewhale --help > /tmp/cw-help.txt 2>&1
grep -F "Usage:" /tmp/cw-help.txt
codewhale model list > /tmp/cw-models.txt 2>&1 || true
head -5 /tmp/cw-models.txt
echo "CODEWHALE_FULL_OK"
'''
success_regex = ["(?m)^CODEWHALE_FULL_OK\\s*$"]
```

### 5.3 运行

```bash
cargo xtask starry qemu --arch x86_64 \
  --qemu-config /tmp/qemu-codewhale-full.toml \
  --rootfs /tmp/rootfs-codewhale.img
```

## 6. 运行结果

```text
Welcome to Starry OS!
root@starry:~# codewhale --version
codewhale 0.10.4 (48669ad108fa)
root@starry:~# codewhale --help > /tmp/cw-help.txt 2>&1
root@starry:~# grep -F "Usage:" /tmp/cw-help.txt
Usage: codewhale [OPTIONS] [PROMPT]
root@starry:~# codewhale model list > /tmp/cw-models.txt 2>&1 || true
root@starry:~# head -5 /tmp/cw-models.txt
deepseek-flash (deepseek)
deepseek-v4-flash (deepseek)
deepseek-v4-flash-vision-exp (deepseek)
deepseek-v4-pro (deepseek)
deepseek-v4-pro-0813 (deepseek)
root@starry:~# echo "CODEWHALE_FULL_OK"
CODEWHALE_FULL_OK
[axbuild] qemu run ... done (11.26s)
```

| 检查项 | 结果 |
| --- | --- |
| `codewhale --version` | ✅ `codewhale 0.10.4 (48669ad108fa)` |
| `codewhale --help` | ✅ `Usage: codewhale [OPTIONS] [PROMPT]` |
| `codewhale model list` | ✅ 列出 deepseek-flash / deepseek-v4-flash 等模型 |
| 无 panic / page fault / segfault | ✅ |

## 7. 与旧 `apps/starry/deepseek-tui` 的对比

| 维度 | 旧 deepseek-tui（v0.8.18） | 官方 Codewhale（v0.10.4） |
| --- | --- | --- |
| 链接方式 | 动态 musl + `libdbus-1.so.3` | **static-pie** |
| 依赖注入 | 需注入二进制 + 共享库 + CA | 仅需注入单个二进制 |
| 构建方式 | Docker（Alpine + dbus-dev）或本地交叉编译 | 官方预编译，直接下载 |
| 运行验证 | 需 `prebuild.sh` + overlay | debugfs 直接写入即可 |

## 8. 后续可做

1. 将官方 Codewhale 静态二进制接入 `apps/starry/` 作为新 app（替代旧 deepseek-tui），prebuild 只需下载并注入单个二进制。
2. 在线模型请求测试：注入 `DEEPSEEK_API_KEY`，验证 `codewhale exec` 实际调用模型。
3. 补充 `codewhale` 运行路径的 syscall 覆盖分析（静态二进制无动态库，syscall 需求更集中）。

## 9. 相关文档

- [StarryOS 与 Alpine syscall 完整度对比](./starry-vs-alpine-syscall-coverage.md)
- [DeepSeekHarness 环境准备](./deepseek-harness-environment.md)
- [官方 DSH（deepseek-harness）在 StarryOS 上的安装与运行](./deepseek-harness-on-starryos.md)
