# dsh-start 快速上手（QUICKSTART）

一键启动 StarryOS x86_64 QEMU guest 并拉起 DSH，最后打印带 token 的访问 URL。

## 10 行上手

1. 登录开发容器（Linux），仓库在 `/workspace/tgoskits`，分支 `zeionl/dsh-on-starryos`。
2. `cd /workspace/tgoskits`（不在仓库根也能跑，脚本会自动 cd 到自身目录）。
3. 首次、或内核有改动：`bash dsh-start.sh`（构建 + 启动；TCG 下可能超过 10 分钟）。
4. 内核没改、镜像已在：`bash dsh-start.sh --no-build`（跳过构建，最快路径）。
5. 只想体检、不启动：`bash dsh-start.sh --check`（预检 + 生成 helper + koffi 守卫）。
6. 等输出 `=== DSH is up ===`，最后一行就是 `DSH ready: http://127.0.0.1:3080/?token=xxx`（token 已验证可用）。
7. **启动后在 VS Code PORTS 面板转发远程 3080 → 浏览器打开 ready URL**（见 FAQ ①）。
8. Windows 用户跑脚本本身：PowerShell 里 `.\dsh-start.ps1`（自动转发 WSL/Git Bash），或直接 ssh 到容器里跑。
9. 出问题先看三份日志：宿主机 `/tmp/qemu-dsh.log`、`/tmp/serial_out.log`、guest 内 `/tmp/dsh.log`。
10. 还不行 → 下面 FAQ 对症状查解法；`bash dsh-start.sh --help` 看全部参数。

## FAQ：「用不了」的 6 种典型情况

### ① 浏览器访问不到 DSH（3080 端口监听不到 / 连不上）
- 症状：`我这在 3080 端口监听不到任何信息`、浏览器一直转圈、`connection refused`。
- 解法（按顺序排查）：
  1. **VM/DSH 没在跑**（最常见）：远程机上 `pgrep -af qemu-system` 看有没有虚拟机；没有就先 `bash dsh-start.sh --no-build` 启动，等 `DSH ready: http://127.0.0.1:3080/?token=xxx` 打印出来。虚拟机跑着才有 3080。
  2. **本机访问要端口转发**：DSH 的 hostfwd 只绑定远程机的 `127.0.0.1:3080`（安全默认），Windows 本机浏览器不能直连远程端口。**用 VS Code Remote-SSH 的 PORTS 面板转发 3080**（Remote-SSH 自带，连上容器后在 PORTS 标签里 Forward a Port 填 3080），然后本机浏览器打开启动时打印的 ready URL。
  3. （备选方案）没有 VS Code 时手动开 SSH 隧道：`ssh -N -L 3080:127.0.0.1:3080 tgoskits-via-ecs`（Windows 10+ 自带 ssh.exe，PowerShell 里直接跑），保持窗口开着再访问。
  4. token URL 要带 `?token=...`，直接开裸 `http://...:3080/` 会被拒；token 以启动脚本最后打印的 ready URL 为准。
- 注：hostfwd 默认只绑环回是安全考虑。如需绕过转发、让局域网/Tailscale 直连，可把 dsh-start.sh 里 `hostfwd=tcp:127.0.0.1:3080-...` 改成 `tcp:0.0.0.0:3080-...`——⚠️ 这会把 DSH 暴露到所有网络接口，仅在可信内网使用，故不默认启用。

### ② 在 Windows 上双击 / PowerShell 直接跑 `dsh-start.sh`
- 症状：`无法识别`、`此应用无法在你的电脑上运行`、`bash: command not found`、或者打开一堆乱码；也可能报 `'\r': command not found`（文件被记事本存成了 CRLF）。
- 解法：Windows 不能直接跑 bash 脚本。三选一：
  1. PowerShell 里 `.\dsh-start.ps1`（自动找 WSL 或 Git Bash 并转发，找不到会打印安装指引）；
  2. 装 [Git Bash](https://git-scm.com/download/win) 或 WSL（`wsl --install`）后 `bash dsh-start.sh`；
  3. （推荐）直接 ssh 到开发容器里跑——QEMU/内核构建本来就在 Linux 侧。
  若文件经过 Windows 中转变成 CRLF：`dos2unix dsh-start.sh` 后重试。

### ③ 前置文件缺失（rootfs 镜像 / OVMF 固件 / 内核 bin / OVMF vars）
- 症状：`FATAL: rootfs 镜像不存在：...`、`FATAL: OVMF 固件不存在：...`、`FATAL: 内核镜像不存在：...`。
- 解法：
  - rootfs/内核：先跑一次完整构建 `bash dsh-start.sh`（不要加 `--no-build`）。
  - OVMF 固件在 `/tmp/ostool/ovmf/x64/code.fd`（历史路径，**重启清空 /tmp 就会丢**）：脚本会自动从 `/usr/share/OVMF` 等发行版路径自愈拷贝；都没有就 `apt-get install -y ovmf` 后重跑。
  - OVMF vars 盘（`target/x86_64-unknown-none/release/starryos.vars.fd`）：脚本会从 `/tmp/ostool/ovmf/x64/vars.fd` 自愈；备份也不在就重跑一次完整构建。

### ④ 依赖命令缺失
- 症状：`FATAL: 缺少依赖命令：qemu-system-x86_64 / debugfs / curl ...`。
- 解法：照报错里给的 `apt-get install -y ...` 装齐（qemu-system-x86 / e2fsprogs / curl / procps / util-linux / coreutils / python3）；非 Debian 系用对应包管理器。bash 需要 ≥ 4.0（macOS 自带 3.2 不够：`brew install bash`）。

### ⑤ 端口 3080 / 4444 被占
- 症状：`FATAL: 端口 3080 已被占用`，或 QEMU 日志里 `bind: Address already in use`。
- 解法：旧的 dsh-start 实例直接重跑本脚本即可（按 `/tmp/qemu-dsh.pid` 自动接管，不会误杀别的虚拟机）；若是别的进程占用，先停掉它（`pgrep -af qemu-system` 看可疑进程），或改脚本里的 hostfwd 端口。

### ⑥ 启动超时 / 拿不到 token
- 症状：`错误：guest shell 等待超时` 或 `错误：超时未拿到有效 token`。
- 解法：
  - 先看 `/tmp/qemu-dsh.log`：如果提示 `falling back to tcg`，说明没 KVM，TCG 下 guest 启动 + DSH（mmap 密集序列化）可达 ~8 分钟——直接重跑一次 `bash dsh-start.sh --no-build` 再等；
  - 要真 KVM：给容器加 `--device=/dev/kvm`（`.devcontainer/devcontainer.json` 的 `runArgs`）后重建容器，或 `docker run --device=/dev/kvm ...`；
  - `--require-kvm` 可让脚本在没有 KVM 时直接失败而不是慢慢等；
  - 卡在 UEFI/内核早期：看 `/tmp/serial_out.log` 末尾定位。

## 其它已处理的隐含前置

- **cwd**：脚本自动 cd 到自身所在目录，任何目录下执行都可以。
- **无 tty / 非交互 SSH**：支持。QEMU 用 `setsid nohup` 脱离终端，日志落盘，断开 SSH 不影响。
- **locale**：脚本强制 `LC_ALL=C` 解析输出，中文 locale 不受影响。
- **权限**：`/tmp` 需可写（helper + 串口 FIFO）；ESP 目录需可写（同步 BOOTX64.EFI）。
- **磁盘空间**：`/tmp` 与仓库分区各需 ≥ 1GB 可用。
- **CRLF**：脚本自带检测，遇 Windows 换行符会明确报错并给出 `dos2unix` 修法。
- **共享主机安全**：只按 pidfile 接管本脚本自己启动的 QEMU/串口桥，不再 `pkill` 全系统 qemu。

## 参数速查

| 参数 | 作用 |
| --- | --- |
| （无） | 构建 + 同步 ESP + 启动 QEMU + 启动 DSH + 打印 token URL |
| `--no-build` | 跳过 cargo 构建（仍用现有 starryos.bin 同步 ESP） |
| `--check` | 只预检 + 生成 helper + koffi 守卫，不启动 |
| `--sse4` | 旧 CPU 特性位（+ssse3,+sse4.1,+sse4.2,+popcnt） |
| `--require-kvm` | 没有 KVM 直接失败（默认回退 TCG 并告警） |
| `--instrument` | node 启动采样器 + 启动后微基准 |
| `--help` | 显示用法 |

## 启动后的产物与端口

- 启动结尾打印 ready URL：`DSH ready: http://127.0.0.1:3080/?token=xxx`（token 经 HTTP 校验，直接复制到浏览器即可）。
- guest DSH：`http://10.0.2.15:3080/?token=...`；宿主机转发：`http://127.0.0.1:3080/?token=...`。
- hostfwd 只绑定远程 `127.0.0.1:3080`（安全默认）；Windows 本机浏览器经 **VS Code PORTS 转发 3080** 或 SSH 隧道访问（见 FAQ ①）。
- 串口双向：host→guest 命令写 `/tmp/serial_in`（FIFO）；guest 输出追加在 `/tmp/serial_out.log`。
- QEMU 日志：`/tmp/qemu-dsh.log`；串口桥日志：`/tmp/bridge.log`。
