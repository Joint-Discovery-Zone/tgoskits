# DeepSeekHarness 环境准备

> 适用对象：在 StarryOS x86_64 QEMU 上运行 DeepSeek TUI（`apps/starry/deepseek-tui`）的开发者。
> 相关文档：[StarryOS 与 Alpine syscall 完整度对比](./starry-vs-alpine-syscall-coverage.md)

## 1. 概述

DeepSeekHarness 的完整运行链路：

```mermaid
flowchart LR
    A[cargo xtask starry app qemu<br/>-t deepseek-tui] --> B[准备标准 Alpine rootfs]
    B --> C[app runner 执行 prebuild.sh]
    C --> D[prepare_deepseek_assets.sh<br/>构建/复用 deepseek 资产]
    D --> E[写入 overlay:<br/>二进制 + 共享库 + CA + API Key/代理]
    E --> F[xtask 注入 overlay 到 rootfs]
    F --> G[启动 QEMU]
    G --> H[shell_check_steps 执行验证]
```

## 2. 宿主机依赖

| 依赖 | 用途 | 检查命令 |
| --- | --- | --- |
| Docker | 在 Alpine 容器中编译 musl 动态链接的 deepseek 二进制（推荐） | `docker info` |
| Rust 工具链（nightly） | 编译 StarryOS 内核与 xtask | `cargo --version` |
| `x86_64-unknown-linux-musl` target | 无 Docker 时本地交叉编译 | `rustup target list --installed` |
| e2fsprogs（`debugfs`） | 注入 overlay 到 rootfs | `command -v debugfs` |
| QEMU（`qemu-system-x86_64`） | 运行 StarryOS | `command -v qemu-system-x86_64` |
| `git` / `strip` / `install` | 无 Docker 时本地构建 | `command -v git strip install` |

### 2.1 一键自检

```bash
cd /workspace/tgoskits
./tg-app-test.sh check
```

该命令会打印 cargo/rustc/node/python/qemu/debugfs 版本与网络可达性。

### 2.2 安装缺失依赖（Debian/Ubuntu）

```bash
sudo apt-get update
sudo apt-get install -y e2fsprogs qemu-system-x86 git build-essential
```

### 2.3 Docker 权限

若 `docker info` 报 `permission denied`，把当前用户加入 docker 组：

```bash
sudo usermod -aG docker "$USER"
# 重新登录后生效
```

> 无 Docker 时 `prepare_deepseek_assets.sh` 会回退到本地构建，但可能因 dbus 交叉编译问题失败。

## 3. 构建 DeepSeek 资产

### 3.1 方式一：Docker（推荐）

```bash
bash apps/starry/deepseek-tui/prepare_deepseek_assets.sh
```

脚本检测到 `docker` 时，使用 `Dockerfile.build`（Alpine + musl + dbus-dev）构建：

- 克隆 `https://github.com/Hmbown/DeepSeek-TUI.git`，tag `v0.8.18`
- 编译 `deepseek` 与 `deepseek-tui` 两个二进制（`x86_64-unknown-linux-musl`，动态链接）
- 提取二进制与 `libdbus-1.so.3*`、`libgcc_s.so.1` 到 `target/deepseek/assets/`

### 3.2 方式二：本地构建（无 Docker）

```bash
rustup target add x86_64-unknown-linux-musl
bash apps/starry/deepseek-tui/prepare_deepseek_assets.sh
```

需要 `git`、`cargo`、`strip`，且宿主机需有 dbus 开发库。

### 3.3 产物

```text
target/deepseek/assets/
├── deepseek
├── deepseek-tui
└── lib/
    ├── libdbus-1.so.3*
    └── libgcc_s.so.1
```

若资产已存在，脚本会直接复用并跳过构建。

## 4. 运行模式

### 4.1 离线 smoke 测试（无需 API Key）

验证 `deepseek --version`、`deepseek-tui --version`、`deepseek --help`、`deepseek model list`。

```bash
cargo xtask starry app qemu -t deepseek-tui --arch x86_64
```

或：

```bash
bash apps/starry/deepseek-tui/run_me.sh --smoke
```

成功标志：输出包含 `STARRY_DEEPSEEK_STAGE_G_PASSED`。

### 4.2 在线 C 素数测试（需要 API Key + 网络）

向 DeepSeek 发送提示词，要求其编写 C 程序找出大于 998244352 的最小素数，编译运行并验证输出 `998244353`。

```bash
DEEPSEEK_API_KEY=sk-your-key-here \
  cargo xtask starry app qemu \
    -t deepseek-tui \
    --arch x86_64 \
    --qemu-config apps/starry/deepseek-tui/qemu-x86_64-deepseek-prime-test.toml
```

带代理：

```bash
DEEPSEEK_API_KEY=sk-your-key-here \
DEEPSEEK_ONLINE_PROXY=http://10.0.2.2:7890 \
  cargo xtask starry app qemu \
    -t deepseek-tui \
    --arch x86_64 \
    --qemu-config apps/starry/deepseek-tui/qemu-x86_64-deepseek-prime-test.toml
```

或：

```bash
bash apps/starry/deepseek-tui/run_me.sh --test \
  --api-key sk-your-key-here --proxy http://10.0.2.2:7890
```

成功标志：输出包含 `STARRY_DEEPSEEK_PRIME_TEST_PASSED`。

### 4.3 CLI 离线检查

```bash
cargo xtask starry app qemu -t deepseek-tui --arch x86_64 \
  --qemu-config apps/starry/deepseek-tui/qemu-x86_64-shell.toml
```

## 5. 环境变量

| 变量 | 作用 | 默认 |
| --- | --- | --- |
| `DEEPSEEK_API_KEY` | 在线测试的 API Key，写入 guest `/root/.deepseek/starry-online-env` | 空 |
| `DEEPSEEK_ONLINE_PROXY` | 代理 URL，写入 guest 的 HTTP(S)/ALL_PROXY | 空 |
| `DEEPSEEK_ONLINE_ENV_FILE` | 直接注入现成的 env 文件（优先于上面两项） | 空 |
| `SSL_CERT_FILE` | 注入 guest 的 CA bundle | `/etc/ssl/certs/ca-certificates.crt` |
| `STARRY_WORKSPACE` | 仓库根目录 | 自动推断 |
| `STARRY_OVERLAY_DIR` | overlay 输出目录（由 xtask 传入） | 必填 |

## 6. 网络配置

QEMU 使用 user-mode 网络（`-netdev user,id=net0`），guest 内访问外网：

- guest 默认网关 `10.0.2.2` 指向宿主机。
- 若宿主机需要代理才能访问外网，设置 `DEEPSEEK_ONLINE_PROXY=http://10.0.2.2:<宿主机代理端口>`。
- 宿主机代理需监听 `0.0.0.0`（而非仅 `127.0.0.1`），否则 guest 无法连接。

## 7. 常见问题

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| `docker: permission denied` | 用户不在 docker 组 | `sudo usermod -aG docker $USER` 后重新登录 |
| `DeepSeek TUI assets are missing` | 资产构建失败 | 单独运行 `prepare_deepseek_assets.sh` 查看错误 |
| `STARRY_DEEPSEEK_PRIME_TEST_MISSING_API_KEY` | 未设置 API Key | 设置 `DEEPSEEK_API_KEY` |
| `STARRY_DEEPSEEK_PRIME_TEST_WRONG_OUTPUT` | 模型输出非 998244353 | 检查模型/提示词，重试 |
| `STARRY_DEEPSEEK_PRIME_TEST_NO_FILE` | 模型未生成文件 | 检查网络/代理，重试 |
| `sys_prctl: unsupported option 23` | `PR_SET_NO_NEW_PRIVS` 未实现 | 已在 `fail_regex` 中容忍，可忽略 |
| 在线测试超时 | 网络慢 | 配置代理；`timeout` 已设为 2400s |

## 8. 本地产物

| 路径 | 说明 |
| --- | --- |
| `target/deepseek/assets/` | deepseek 二进制与共享库 |
| `target/deepseek/build/` | DeepSeek-TUI 源码克隆 |
| `tmp/axbuild/starry-app/deepseek-tui/overlay/` | 最近一次 prebuild 生成的 overlay |
| `target/axbuild/rootfs/rootfs-x86_64-alpine.img` | 标准 Alpine rootfs |

以上均为不受版本控制的本地构建产物。

## 9. 边界

- 仅支持 x86_64 QEMU。
- 不覆盖 DeepSeek TUI 默认 Linux sandbox、CI 在线请求模型，或其他架构。
- 在线测试需要 `DEEPSEEK_API_KEY` 或 `run_me.sh --test --api-key`。
