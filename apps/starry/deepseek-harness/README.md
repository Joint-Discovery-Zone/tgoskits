# 在 StarryOS x86_64 上运行 DeepSeek Harness

本应用运行 [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) 的官方 npm 包 `@deepseek-ai/dsh`，版本由 [package.json](package.json) 和 [package-lock.json](package-lock.json) 固定为 `0.2.2-rc.5`。在仓库根目录执行下文的 `cargo xtask` 命令。自动检查均无需真实 API Key。

## 1. 分级验证

先执行离线检查，确认内核能启动 Node 和 DSH。其余配置可分别运行，共用一个镜像，每次启动只执行所选配置。测试退出后丢弃客户机写入。

### 1.1 离线启动

首次运行建议使用仓库的 Linux 构建容器，需要 npm、QEMU、qemu-x86_64-static、e2fsprogs、readelf 和 flock，并能访问镜像仓库、Alpine 软件源和 npm registry。[预构建脚本](prebuild.sh) 复用 [node-lang](../node-lang/prebuild.sh) 的 Node.js 24、ICU、Bash 及共享库，在宿主机执行 `npm ci` 安装 Linux x64 musl 依赖。客户机运行时无需 npm。

```bash
cargo xtask starry app qemu -t deepseek-harness --arch x86_64
```

[默认配置](qemu-x86_64.toml) 用多个参数启动 Node 并设置 `process.title`，覆盖 libuv 对参数字符串布局的依赖。随后加载 Shell 工具依赖的 Koffi 原生模块，检查 `dsh --version` 的准确版本和 `dsh --help` 的用法文本。四项均通过时输出 `DSH_OFFLINE_PASSED`。

### 1.2 单次工具任务

[任务配置](qemu-x86_64-task.toml) 启动 [task-smoke.mjs](task-smoke.mjs)，在客户机回环地址提供 Messages 流式接口。测试在 `/var/tmp` 下创建工作目录并确认它位于 ext4。模型响应依次要求真实的 `dsh headless` 读取 `input.txt`、用 `edit` 给原文件加上前缀、写出 Node 程序，再用 Bash 执行。DSH 把 `ctime` 纳入文件版本，普通读取若改变它，就可能导致编辑被拒绝。脚本核对工具结果、编辑后的原文件、程序和输出文件，再报告 `DSH_TASK_PASSED`。

```bash
cargo xtask starry app qemu -t deepseek-harness --arch x86_64 \
  --qemu-config qemu-x86_64-task.toml
```

该检查验证协议和工具执行，不评价真实模型的决策。StarryOS 环境未提供 DSH 默认 Shell 沙箱所需的后端。只有固定的本地模型任务显式使用 `danger-full-access`，工作目录和 DSH 状态都在临时目录，子进程使用测试密钥。不要把此权限授予不受信任的模型或任务。

### 1.3 终端多轮会话

该版本没有内置 `tui` 配置。[dsh-tui](tui.mjs) 把输入交给 `dsh headless --json`，从完成事件保存会话 ID，下一轮用 `--session-id` 恢复。[终端配置](qemu-x86_64-tui.toml) 通过串口发送两轮输入。只有第二次模型请求包含第一次回答的随机值，终端显示 `context restored` 并正常退出，才会报告 `DSH_TUI_PASSED`。

```bash
cargo xtask starry app qemu -t deepseek-harness --arch x86_64 \
  --qemu-config qemu-x86_64-tui.toml
```

每轮都会重新启动 DSH。没有 KVM 时 QEMU 使用 TCG，加载插件可能需要数分钟。每次只启动一项检查可以减少模拟器之间的资源争用。测试的两轮输入分别为 `remember` 和 `recall`，随后发送 `/exit`。

## 2. 手动使用

在仓库根目录按平台启动 QEMU，再到 StarryOS 启动 WebUI。

<a name="intel-mac-原生加速"></a>

### 2.1 macOS 启动 QEMU

**Intel Mac** 在 Mac 终端执行。首次制镜需将仓库挂载到构建容器的 `/workspace`。以后只运行最后一行。

```bash
# 仅首次
brew install qemu
cargo install cargo-binutils
docker start tgoskits-dsh
docker exec -w /workspace tgoskits-dsh cargo xtask starry app qemu -t deepseek-harness --arch x86_64

# 日常启动，避开 Docker 占用的 3080
DSH_WEB_PORT=3081 ./apps/starry/deepseek-harness/run-hvf.sh
```

**Apple Silicon** 使用已映射 `127.0.0.1:3080:3080` 的构建容器。

```bash
docker start tgoskits-dsh
docker exec -it -w /workspace tgoskits-dsh bash

# 在容器内执行
sed 's/127\.0\.0\.1:3080/0.0.0.0:3080/' apps/starry/deepseek-harness/qemu-x86_64-web.toml \
  > /tmp/qemu-x86_64-web.toml
cargo xtask starry app qemu -t deepseek-harness --arch x86_64 \
  --qemu-config /tmp/qemu-x86_64-web.toml
```

### 2.2 Linux 启动 QEMU

在宿主机执行，首次运行会自动制镜。

```bash
cargo xtask starry app qemu -t deepseek-harness --arch x86_64 \
  --qemu-config qemu-x86_64-web.toml
```

### 2.3 启动 WebUI

在 `root@starry:` 下按平台执行一条命令。

```sh
# Intel Mac
dsh web --no-open --host 10.0.2.15 --port 3080 --public-url http://127.0.0.1:3081/

# Apple Silicon / Linux
dsh web --no-open --host 10.0.2.15 --port 3080 --public-url http://127.0.0.1:3080/
```

在宿主机浏览器打开终端输出的完整登录链接（含 `?token=…`）。

## 3. 故障排查

镜像准备和 DSH 运行分属不同阶段。先查 `DSH: prepared` 或 `DSH: reusing`、内核启动和具体测试标记，再决定是否需要重建镜像。

### 3.1 Bash 工具触发 SIGILL

锁文件中的 Koffi musl 二进制使用 SSE4.1 的 `pinsrq` 指令。QEMU 默认的 `qemu64` 在加载该模块时会抛出非法指令异常，表现为读写工具成功而 Bash 工具中断。各配置统一选用支持该指令的 `Nehalem`。手动调整 CPU 型号后，请重新执行离线检查和单次工具任务。

### 3.2 Web 登录检查

[Web 检查](web-smoke.mjs) 单独验证 Bash、登录令牌交换、Cookie、首页和 JavaScript 资源。服务绑定客户机回环地址和动态端口，无需宿主机转发。通过时输出 `DSH_WEB_PASSED`。

Intel Mac 在仓库根目录执行 `./apps/starry/deepseek-harness/run-hvf.sh smoke`。在 QEMU 启动日志中确认 `-machine q35,accel=hvf`。脚本只修改临时配置，HVF 初始化失败时会退出，不会回退到 TCG。也可把 `smoke` 换成 `offline`、`task` 或 `tui`，分别运行第 1 节的检查。

Linux 或 Docker 环境使用原来的 KVM/TCG 配置执行同一项 Web 检查。

```bash
cargo xtask starry app qemu -t deepseek-harness --arch x86_64 \
  --qemu-config qemu-x86_64-smoke.toml
```

Web 配置使用两个虚拟 CPU，脚本依次报告服务启动、令牌交换、首页和脚本下载进度。考虑到 TCG 下加载 Web 插件较慢，等待登录地址的上限为 1500 秒，令牌交换和首页请求各限 120 秒。脚本下载按 120 秒无进展判定超时，并逐段比对镜像内的 JavaScript 文件。整个 QEMU 检查的上限为 2100 秒。若先看到 `failed to prepare page fault`，保留地址、页大小、访问权限及 VMA 信息以定位内核故障。进程启动布局还可用 `cargo xtask starry test qemu --arch x86_64 -c qemu/system/test-proc-environ` 单独检查。

### 3.3 镜像缓存

[构建脚本](build-rootfs.sh) 通过 `app-owned` 模式生成独立的 `rootfs-x86_64-dsh.img`，保留原始 Alpine 镜像。在 Linux 临时目录中安装依赖后，脚本恢复客户机 DNS 配置，再用 `mke2fs -d` 一次写入整个目录，避免逐文件跨宿主机挂载点传输。镜像的逻辑大小为 5 GiB，临时目录和目标目录需要预留足够空间。

基础镜像的大小或修改时间、安装脚本、依赖清单、锁文件或客户机脚本内容变化时，下一次在 Linux 运行会重新制镜。需要更新 Alpine 软件包时，可在 Linux 命令前加 `DSH_REBUILD=1`。Mac 端直接复用已有镜像。交互模式也使用快照，关机前应另行保存需要保留的输出。
