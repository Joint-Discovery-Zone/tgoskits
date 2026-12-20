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

[交互配置](qemu-x86_64-web.toml) 保留 StarryOS 串口。**如果在 Mac 上使用 Docker 并想用浏览器访问 Web UI，请直接按[第 2.2 节](#22-浏览器访问)启动，跳过下面这条命令。** 直接在 Linux 宿主机运行 QEMU 时，使用默认交互配置即可。

```bash
cargo xtask starry app qemu -t deepseek-harness --arch x86_64 \
  --qemu-config qemu-x86_64-web.toml
```

进入 `root@starry:` 提示符后，可以直接运行 `dsh --help` 或使用下文的在线命令。按 Ctrl+A 再按 X 退出 QEMU。

### 2.1 真实模型

在客户机内先执行 `bash`，再逐行输入后续命令。等待密钥提示出现后单独输入个人密钥，Bash 会关闭回显。使用独立工作目录，避免把密钥写进 TOML、镜像或命令历史。在线请求会向服务商发送任务和相关上下文，可能产生费用。

```bash
bash
work=$(mktemp -d /tmp/dsh-work.XXXXXXXX) && cd "$work"
read -rsp 'DeepSeek API key: ' DEEPSEEK_API_KEY && echo
export DEEPSEEK_API_KEY
dsh headless 'Write a short hello.js using the write tool and read it back.'
cat hello.js
dsh-tui
```

[dsh 启动器](dsh.sh) 原样传递上游参数。终端支持 `/new` 开始新会话、`/exit` 退出。默认权限下 Shell 可能因缺少沙箱而拒绝执行。仅在无敏感数据的隔离测试虚拟机中，确认接受模型能执行任意客户机命令的风险后，才使用下列单次任务。完成所有在线操作后，执行 `unset DEEPSEEK_API_KEY` 清除变量。

```bash
printf 'starry\n' > input.txt
dsh headless --permission-mode danger-full-access \
  'Read input.txt. Write run.cjs to uppercase the file contents. Run node run.cjs > result.txt with Bash and read the result back.' &&
test "$(cat result.txt)" = STARRY && echo DSH_LIVE_RESULT_OK
```

### 2.2 浏览器访问

浏览器通过本机的 `127.0.0.1:3080` 访问 StarryOS 内的 DSH。若已在 Linux 宿主机直接启动 QEMU，跳到[启动 Web 服务](#222-启动-web-服务)。

#### 2.2.1 在 Mac 上通过 Docker 启动 QEMU

默认配置只让 QEMU 监听容器内的回环地址，Mac 浏览器无法通过 Docker 端口映射访问它。创建容器时需给 `docker run` 加上 `-p 127.0.0.1:3080:3080`。以仓库挂载在 `/workspace` 的现有容器 `tgoskits-dsh` 为例，在 **Mac 终端**启动容器并检查端口映射。

```bash
docker start tgoskits-dsh
docker port tgoskits-dsh 3080/tcp
```

确认输出为 `127.0.0.1:3080` 后，在 Mac 终端进入容器。如果没有映射，请先在创建容器的命令中补上上述 `-p` 参数。

```bash
docker exec -it -w /workspace tgoskits-dsh bash
```

在 **Docker 容器内**的仓库根目录执行以下命令。`sed` 只修改临时配置中的 `hostfwd` 监听地址，让 QEMU 接收 Docker 转发的连接。仓库原配置保持不变，Mac 端仍只向本机发布端口。

```bash
sed 's/hostfwd=tcp:127\.0\.0\.1:3080/hostfwd=tcp:0.0.0.0:3080/' \
  apps/starry/deepseek-harness/qemu-x86_64-web.toml \
  > /tmp/qemu-x86_64-web.toml

cargo xtask starry app qemu -t deepseek-harness --arch x86_64 \
  --qemu-config /tmp/qemu-x86_64-web.toml
```

#### 2.2.2 启动 Web 服务

看到 `root@starry:` 提示符后，在 **StarryOS 客户机内**运行以下命令。服务监听客户机网卡地址，`--public-url` 指定浏览器使用的本机地址。

```sh
dsh web --no-open --host 10.0.2.15 --port 3080 --public-url http://127.0.0.1:3080/
```

保持终端运行，在宿主机浏览器中打开终端输出的完整登录链接（含 `?token=…`）。链接包含一次性令牌，请勿分享。

## 3. 故障排查

镜像准备和 DSH 运行分属不同阶段。先查 `DSH: prepared` 或 `DSH: reusing`、内核启动和具体测试标记，再决定是否需要重建镜像。

### 3.1 Bash 工具触发 SIGILL

锁文件中的 Koffi musl 二进制使用 SSE4.1 的 `pinsrq` 指令。QEMU 默认的 `qemu64` 在加载该模块时会抛出非法指令异常，表现为读写工具成功而 Bash 工具中断。各配置统一选用支持该指令的 `Nehalem`。手动调整 CPU 型号后，请重新执行离线检查和单次工具任务。

### 3.2 Web 登录检查

[Web 检查](web-smoke.mjs) 单独验证 Bash、登录令牌交换、Cookie、首页和 JavaScript 资源。服务绑定客户机回环地址和动态端口，无需宿主机转发。通过时输出 `DSH_WEB_PASSED`。

```bash
cargo xtask starry app qemu -t deepseek-harness --arch x86_64 \
  --qemu-config qemu-x86_64-smoke.toml
```

Web 配置使用两个虚拟 CPU，脚本依次报告服务启动、令牌交换、首页和脚本下载进度。考虑到 TCG 下加载 Web 插件较慢，等待登录地址的上限为 1500 秒，令牌交换和首页请求各限 120 秒。脚本下载按 120 秒无进展判定超时，并逐段比对镜像内的 JavaScript 文件。整个 QEMU 检查的上限为 2100 秒。若先看到 `failed to prepare page fault`，保留地址、页大小、访问权限及 VMA 信息以定位内核故障。进程启动布局还可用 `cargo xtask starry test qemu --arch x86_64 -c qemu/system/test-proc-environ` 单独检查。

### 3.3 镜像缓存

[构建脚本](build-rootfs.sh) 通过 `app-owned` 模式生成独立的 `rootfs-x86_64-dsh.img`，保留原始 Alpine 镜像。在 Linux 临时目录中安装依赖后，脚本恢复客户机 DNS 配置，再用 `mke2fs -d` 一次写入整个目录，避免逐文件跨宿主机挂载点传输。镜像的逻辑大小为 5 GiB，临时目录和目标目录需要预留足够空间。

基础镜像的大小或修改时间、安装脚本、依赖清单、锁文件或客户机脚本内容变化时，下一次启动会重新制镜。需要更新 Alpine 软件包时，可在命令前加 `DSH_REBUILD=1`。交互模式也使用快照，关机前应另行保存需要保留的输出。
