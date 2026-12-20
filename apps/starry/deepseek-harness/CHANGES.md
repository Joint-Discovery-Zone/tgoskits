# DeepSeek Harness 在 StarryOS x86_64 上的适配改动

分支 `feat/starry-deepseek-harness` 将官方 npm 包 `@deepseek-ai/dsh` 装入 StarryOS 镜像，提供离线检查、单次工具任务、终端多轮对话和 Web UI。配套修复涉及进程启动时的字符串布局、并发写时复制和 ext4 读取时间戳。

## 1. 分支范围

以分支与 `dev` 的共同祖先 `5656c59f6` 为基线，统计到 `b0b1f2f7e` 的 9 个提交。按最终差异计算，共 **26 个文件，新增 15 个，修改 11 个，无删除**。本文在该提交之后编写，未计入统计。

| 范围 | 新增文件 | 修改文件 | 新增行 | 删除行 |
| --- | ---: | ---: | ---: | ---: |
| DSH 应用 | 15 | 0 | 11,471 | 0 |
| 共用 Node.js 构建脚本 | 0 | 1 | 14 | 2 |
| StarryOS 内存管理 | 0 | 3 | 39 | 32 |
| 文件系统 | 0 | 5 | 46 | 8 |
| StarryOS 系统测试 | 0 | 2 | 42 | 3 |
| **合计** | **15** | **11** | **11,612** | **45** |

其中 `package-lock.json` 占 10,766 行。排除锁文件后，另外 25 个文件共新增 846 行、删除 45 行。提交 `e05417e52` 撤销了对 `apps/starry/README.md` 的改动。已有的 `apps/starry/deepseek-tui/` 是独立应用，分支没有修改该目录。

## 2. 应用适配

应用的 15 个新增文件都位于 `apps/starry/deepseek-harness/`。本节按制镜、运行和验证三个环节列出文件，另标出在应用目录外修改的共用脚本。文件名可直接打开对应源码。

### 2.1 镜像构建

QEMU 配置通过 `rootfs_preparation.mode = "app-owned"` 指定应用自行制镜。构建脚本以 Alpine 为基础生成独立的 `rootfs-x86_64-dsh.img`。再次启动时，脚本检查基础镜像的大小、修改时间和构建输入的摘要，匹配时复用镜像。

| 文件 | 状态 | 作用 |
| --- | --- | --- |
| [build-x86_64-unknown-none.toml](build-x86_64-unknown-none.toml) | 新增 | 选择内核目标、日志级别和 NVMe、VirtIO 等驱动。 |
| [build-rootfs.sh](build-rootfs.sh) | 新增 | 用 `flock` 防止并发制镜，恢复客户机 DNS 配置，用 `mke2fs` 生成 5 GiB 的 ext4 镜像。 |
| [prebuild.sh](prebuild.sh) | 新增 | 复用 Node.js 24、ICU 和 Bash，在构建环境执行 `npm ci` 安装 Linux x64 musl 依赖，放入启动器和测试脚本。 |
| [apps/starry/node-lang/prebuild.sh](../node-lang/prebuild.sh) | 修改 | 新增默认关闭的 `NODE_LANG_WITH_BASH`。DSH 将其设为 `1`，在线和离线安装路径都准备 Bash 及其依赖。 |
| [package.json](package.json) | 新增 | 将 `@deepseek-ai/dsh` 固定为 `0.2.2-rc.5`。 |
| [package-lock.json](package-lock.json) | 新增 | 锁定传递依赖、下载地址和完整性信息，供 `npm ci` 复现安装。 |

客户机直接运行镜像里的 Node.js 和 DSH，无需在 StarryOS 内执行 npm。即使命中应用镜像缓存，宿主机的 `axbuild` 仍可能联网同步镜像注册表。

### 2.2 会话入口

命令 `dsh` 启动官方程序，`dsh-tui` 则为同一程序提供逐行输入的终端界面。Web UI 使用官方 `dsh web`，不依赖终端封装。

| 新增文件 | 作用 |
| --- | --- |
| [dsh.sh](dsh.sh) | 将命令行参数原样传给 Node.js 执行的 DSH 入口 `lib/bin.js`。 |
| [tui.mjs](tui.mjs) | 每轮调用 `dsh headless --json`，从完成事件读取 `sessionId`，下一轮用 `--session-id` 恢复上下文。支持 `/new` 和 `/exit`。 |
| [README.md](README.md) | 记录构建依赖、各模式启动命令、在线模型配置、浏览器端口转发和故障排查方法。 |

### 2.3 QEMU 配置与检查

五份 QEMU 配置共用同一个镜像，选择支持 SSE4.1 的 `Nehalem` CPU，以满足 Koffi 原生模块的指令要求。默认配置检查离线启动。要手动使用 Web UI，应选择带 `-web` 的配置，带 `-smoke` 的配置会自动检查并退出。

| 新增文件 | 执行内容与判定 |
| --- | --- |
| [qemu-x86_64.toml](qemu-x86_64.toml) | 验证 Node.js 的 `process.title`、Koffi 加载、DSH 版本和帮助输出。成功标记为 `DSH_OFFLINE_PASSED`。 |
| [qemu-x86_64-task.toml](qemu-x86_64-task.toml) | 运行单次工具任务，等待 `DSH_TASK_PASSED`。 |
| [qemu-x86_64-tui.toml](qemu-x86_64-tui.toml) | 通过串口依次输入 `remember`、`recall` 和 `/exit`，检查回答及 `DSH_TUI_PASSED`。 |
| [task-smoke.mjs](task-smoke.mjs) | 在客户机回环地址模拟流式 Messages API。单次任务核对 ext4 上的读取、编辑、写入和 Bash 执行结果。传入 `--tui` 时检查第二轮请求是否包含第一轮回答的随机值。 |
| [qemu-x86_64-web.toml](qemu-x86_64-web.toml) | 保留交互式串口，将 QEMU 所在环境的 `127.0.0.1:3080` 转发到客户机 `10.0.2.15:3080`，由用户启动 `dsh web`。 |
| [qemu-x86_64-smoke.toml](qemu-x86_64-smoke.toml) | 使用两个虚拟 CPU 执行客户机内的 Web 检查，等待 `DSH_WEB_PASSED`。 |
| [web-smoke.mjs](web-smoke.mjs) | 检查 Bash 工作目录、登录令牌交换、会话 Cookie 和首页，逐段比较下载的前端脚本与镜像原文件，确认传输完整。 |

## 3. 系统兼容性修复

系统侧共修改 10 个文件。两个 C 测试分别覆盖进程启动和文件时间戳，写时复制的回归断言放在已有的 Rust 测试中。本节路径均相对仓库根目录。

### 3.1 进程启动

Node.js 的 libuv 通过参数字符串地址计算进程标题可用空间。用户栈向低地址增长，按参数顺序依次压栈会让字符串地址逆序。提交 `4c8f3bc3b` 调整压栈次序，并直接检查用户态看到的地址。

| 修改文件 | 作用 |
| --- | --- |
| [os/StarryOS/kernel/src/mm/loader.rs](../../../os/StarryOS/kernel/src/mm/loader.rs) | `app_stack_region()` 先压入环境变量，再压入参数。每组逆序压栈、按原索引保存地址，使字符串从 `argv[0]` 到最后一个环境变量连续排列。 |
| [test-suit/starryos/qemu/standard/system/process/test-proc-environ/src/main.c](../../../test-suit/starryos/qemu/standard/system/process/test-proc-environ/src/main.c) | 分别通过 `execve` 和 `execveat` 启动程序，检查参数与环境字符串的相邻关系，保留对 `/proc/self/environ` 的验证。 |

### 3.2 并发写时复制

两个写者可能同时针对一份只读映射准备写时复制。第一个写者完成后，第二个写者持有的缺页处理计划可能已经过期。提交 `bced2ad64` 在报告准备失败前重新核对映射，过期时重试，仍有效时保留原有错误处理。

| 修改文件 | 作用 |
| --- | --- |
| [os/StarryOS/kernel/src/mm/aspace/mod.rs](../../../os/StarryOS/kernel/src/mm/aspace/mod.rs) | `prepare_fault_materialization()` 遇到错误时通过 `page_fault_plan_is_current()` 检查计划，过期则返回 `FaultResult::Retry`。 |
| [os/StarryOS/kernel/src/mm/aspace/lifecycle.rs](../../../os/StarryOS/kernel/src/mm/aspace/lifecycle.rs) | `MmPin::resolve_page_fault_plan()` 直接传递重试结果。原有双写者测试增加准备阶段的断言，检查旧计划不会覆盖已生效的可写映射。 |

### 3.3 ext4 读取时间戳

DSH 在编辑前会检查文件版本，其中包含状态变更时间 `ctime`。旧实现把普通读取后的访问时间更新当作显式元数据修改，导致只读文件关闭时也可能改变 `ctime`。提交 `f4e246a47` 引入原提交 `5da2f44d4`，将自动记录读取与显式修改元数据分开。

| 修改文件 | 作用 |
| --- | --- |
| [fs/ax-fs-ng/src/file/handle/mod.rs](../../../fs/ax-fs-ng/src/file/handle/mod.rs) | `File::drop()` 在只有读取时调用 `record_read_access()`，涉及写入时沿用 `update_metadata()`。 |
| [fs/axfs-ng-vfs/src/mount/mod.rs](../../../fs/axfs-ng-vfs/src/mount/mod.rs) | `Location::record_read_access()` 检查挂载点是否只读，再向目录项转发。 |
| [fs/axfs-ng-vfs/src/node/mod.rs](../../../fs/axfs-ng-vfs/src/node/mod.rs) | 为 `NodeOps` 提供默认的访问时间更新方法，并增加 `DirEntry` 转发接口，允许文件系统单独实现。 |
| [fs/axfs-backends/src/ext4/rsext4/inode/metadata.rs](../../../fs/axfs-backends/src/ext4/rsext4/inode/metadata.rs) | ext4 后端在 inode 写锁保护下调用 `record_inode_read_access()`，随后完成元数据更新。 |
| [fs/rsext4/src/ext4/owned/inode.rs](../../../fs/rsext4/src/ext4/owned/inode.rs) | 检查文件系统可写后调用 `touch_inode_atime_if_needed()`，按需更新访问时间，保留 `ctime`。 |
| [test-suit/starryos/qemu/standard/system/fs/syscall-test-utimensat/src/main.c](../../../test-suit/starryos/qemu/standard/system/fs/syscall-test-utimensat/src/main.c) | 在 `test_ext4_whole_times()` 中以只读方式打开文件，读取一个字节并关闭，逐项比较 `ctime` 和 `mtime` 的秒与纳秒。 |

## 4. 验证记录

以下记录来自分支开发过程中的 x86_64 QEMU 测试。离线启动、单次任务、终端多轮和 Web 自动检查均曾通过。各阶段的验证范围不同，判断某项修复是否生效时应查看对应断言。

### 4.1 应用与系统的验证边界

提交 `b0b1f2f7e` 将单次任务工作区放在 `/var/tmp`，检查文件系统类型后再读写同一文件。该任务在 ext4 修复前后都通过，未复现 DSH 文件版本冲突。直接复现错误的是 `syscall-test-utimensat`，修复前报告 `read and close changed ctime`，修复后同一用例通过。

单次任务和终端测试由本地接口提供固定模型响应，DSH 在客户机中实际执行工具。只有固定的单次测试显式使用 `danger-full-access`。这些结果不能证明真实 MiMo API 已连通，也不能证明默认 Shell 沙箱可用。Web 检查验证登录和静态资源传输，浏览器交互仍需单独确认。

### 4.2 差异复核

在仓库根目录使用固定提交可复核本文的统计，避免后续 `dev` 或功能分支推进导致数字变化。第一条命令列出文件状态，第二条列出各文件增删行数，第三条列出 9 个提交。

```bash
git diff --name-status 5656c59f6...b0b1f2f7e
git diff --numstat 5656c59f6...b0b1f2f7e
git log --oneline --reverse 5656c59f6..b0b1f2f7e
```
