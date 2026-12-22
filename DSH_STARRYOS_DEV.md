# 在 StarryOS 的 /root/workspace 中用 DSH 开发内核

你已经在 DeepSeek Harness（DSH）里添加了 **`/root/workspace`**。下一步是检查这个目录有没有源码。若目录为空，直接把上游 `dev` 克隆到这里，保留当前工作区。随后让运行在 StarryOS 里的 DSH 定位问题、编写测例和修复、执行 Git 提交。最终目标是至少一个这样的 PR 经审查合入 `rcore-os/tgoskits:dev`。

**先保留当前虚拟机。** [Web 配置](apps/starry/deepseek-harness/qemu-x86_64-web.toml)使用[默认临时磁盘快照](scripts/axbuild/src/rootfs/qemu/mod.rs#L135-L141)。`/root/workspace` 也在快照内。退出 QEMU、停止 Docker 容器或重启客户机前，先按第 3 节把提交保存到客机外。

## 1. 准备源码

Mac 浏览器显示 Web UI，Docker 的 `/workspace` 用于构建虚拟机，**StarryOS 客户机的 `/root/workspace` 才是这次开发的位置**。3080 端口只转发 Web 请求。以下 Git 命令都在客户机里执行，直到第 4 节才切换到外部验证环境。

### 1.1 检查已有工作区

如果 Web UI 已经打开，选中 `/root/workspace`，新建会话并选择已配置的模型（例如 MiMo）。可以先把下面这段话发给 DSH，无需停止 Web 服务或再启动 QEMU。

> 请只读检查当前工作区。执行 `pwd`、`ls -la /root/workspace`、`git --version` 和 `df -h /root/workspace`。如果当前目录或其 tgoskits 子目录已有 Git 仓库，请报告仓库根目录、分支、HEAD、远程名称和工作树状态。不要修改文件，不要输出密钥或带凭证的 URL。

根据结果只选择一条路径。遇到 `SANDBOX_UNAVAILABLE` 时，先看第 5 节。没有可用的 Shell 时，不能仅凭模型回复认定 Git 命令已经执行。

| 目录现状 | 下一步 | Web UI 最终选择 |
| --- | --- | --- |
| 只有 `.` 和 `..` | 用第 1.2 节的空目录命令 | `/root/workspace` |
| 已有 `.git`、`Cargo.toml` 和 `os/StarryOS` | 跳过克隆，核对第 1.3 节的仓库状态 | `/root/workspace` |
| 已有 `tgoskits/.git` 和 `tgoskits/os/StarryOS` | 直接进入已有子仓库 | `/root/workspace/tgoskits` |
| 有其他文件，且没有 `tgoskits` 子目录 | 用第 1.2 节的子目录命令，保留原文件 | `/root/workspace/tgoskits` |

若 `tgoskits` 目录已存在但内容不完整，先检查上次克隆的输出和目录内容。不要清空工作区或覆盖已有改动。

### 1.2 首次克隆

在客户机终端执行对应命令，或将命令交给当前 Web 会话中的 DSH 执行。先用 `git ls-remote` 确认客户机能访问 GitHub，成功时会打印上游 `dev` 的提交号。

```sh
git ls-remote https://github.com/rcore-os/tgoskits.git refs/heads/dev
```

**工作区为空时**，使用下面这条命令。最后一个参数就是仓库根目录，不会再创建一层 `tgoskits`。`--depth 1` 只下载最近一层历史，保留该版本的整棵源码树。

```sh
git clone --depth 1 --branch dev --origin upstream \
  https://github.com/rcore-os/tgoskits.git /root/workspace
```

**工作区有其他文件时**，改用下面这条命令。克隆成功后，在 Web UI 点击 **选择工作区 → 添加工作区**，选择 `/root/workspace/tgoskits`，打开新会话。

```sh
git clone --depth 1 --branch dev --origin upstream \
  https://github.com/rcore-os/tgoskits.git /root/workspace/tgoskits
```

### 1.3 创建开发分支

下文以 `/root/workspace` 直接作为仓库根目录。若使用子目录，把下文的 `cd /root/workspace` 换成 `cd /root/workspace/tgoskits`。每次打开新终端都先回到仓库根目录。核对远程名称、当前分支和文件布局。

```sh
cd /root/workspace
git rev-parse --show-toplevel
git remote
git status -sb
git log -1 --oneline
ls AGENTS.md Cargo.toml os/StarryOS/kernel/src test-suit/starryos
```

首次克隆后应看到 `dev` 跟踪 `upstream/dev`，工作树干净。将 `fix/starry-issue` 换成描述具体问题的分支名，将署名和邮箱换成自己的提交身份。已有开发分支时沿用原分支，跳过 `git switch -c`。已有仓库若缺少 `upstream`，先核对远程指向再继续。

```sh
git switch --no-track -c fix/starry-issue upstream/dev
git config --local user.name "你的提交署名"
git config --local user.email "your-email@example.com"
git rev-parse upstream/dev
git status -sb
```

记下 `upstream/dev` 的完整提交号，作为本次回归验证的基线。当前分支应显示为你新建的开发分支。

## 2. 让 DSH 完成开发

选择含有根 [AGENTS.md](AGENTS.md) 和 [Cargo.toml](Cargo.toml) 的目录作为工作区。[StarryOS](os/StarryOS/README_CN.md#1-工作区定位) 依赖仓库内的共享组件和测试工具，只选择内核子目录会漏掉这些文件。以下提示词可按顺序发送到同一个 DSH 会话。

### 2.1 定位一个可复现的问题

优先选择已有复现步骤的小问题。把实际命令、预期结果、实际结果和脱敏日志附在提示词后。若只有一条 `SIGSEGV` 日志，先查明退出进程、触发条件和故障地址，避免直接归因于 V8 或内核。

> 读取 AGENTS.md 和 os/StarryOS/README_CN.md。用 git rev-parse --show-toplevel、git status -sb 和 git rev-parse HEAD 确认仓库、分支与基线。根据我提供的现象查找相关代码和已有测例，给出最短复现步骤、关键函数、已知事实和待验证假设。先不要改代码。

可以根据症状检查 DSH 找到的源码范围。表中路径都相对工作区根目录。

| 现象 | 源码入口 | 相关测试 |
| --- | --- | --- |
| 进程参数、环境变量异常 | [进程加载器](os/StarryOS/kernel/src/mm/loader.rs) | [test-proc-environ](test-suit/starryos/qemu/standard/system/process/test-proc-environ/src/main.c) |
| 文件时间戳或编辑冲突 | [文件句柄](fs/ax-fs-ng/src/file/handle/mod.rs)、[ext4 后端](fs/axfs-backends/src/ext4/) | [syscall-test-utimensat](test-suit/starryos/qemu/standard/system/fs/syscall-test-utimensat/src/main.c) |
| 缺页异常、写时复制 | [地址空间管理](os/StarryOS/kernel/src/mm/aspace/) | [地址空间生命周期测试](os/StarryOS/kernel/src/mm/aspace/lifecycle.rs) |

这些是排查入口。先确认当前 `dev` 上能复现，并检查是否已有对应修复，再决定是否立项。

### 2.2 先证明旧实现失败

把范围缩小到一个可观察行为，优先增强已有测例。若客户机缺少 Rust 工具链或 QEMU，可让 DSH 先在客户机提交测例，按第 3、4 节把这笔提交送到独立环境验证。保留失败断言和提交号。

> 请先只修改能复现问题的测例，保留原实现。说明测试应观察到什么、错误实现为何会失败，以及对应的 cargo xtask 命令。若环境可用，运行并报告失败断言。若环境缺少工具，明确列出缺口。核对差异后只暂存这次的测试文件，在当前分支提交并报告提交号，不要推送。

只有测例因预期缺陷失败，才能用它验证修复。下载失败、编译失败和测试未被选中都不能证明缺陷已复现。

### 2.3 修复并提交

把失败日志交回原会话，让 DSH 在同一开发分支上修复。修改的源码需要重新构建后才能影响内核运行行为，当前承载 DSH 的虚拟机仍运行原内核。

> 根据刚才的失败证据实现最小修复，保持测例判定不变。遵循仓库规则进行格式化和验证，缺少工具时列出待验证项。检查 git diff --check、git diff 和 git status，只暂存本次修复文件，再检查 git diff --cached，在客户机内执行 git commit。返回提交号、改动文件和验证结果，不要推送。

## 3. 保存客户机内的提交

每完成一次需要保留的提交，都要检查它是否已经保存到虚拟机外。以下流程使用个人 Fork。`upstream` 指向上游仓库，`origin` 指向你有推送权限的 Fork。仓库目录和分支均沿用第 1 节的选择。

### 3.1 核对提交

在 StarryOS 客户机终端检查 DSH 报告的提交号和文件清单。若工作树还有未提交的文件，先检查它们是否属于这次任务。Git 推送只传输提交。

```sh
cd /root/workspace
git status -sb
git log --oneline upstream/dev..HEAD
git diff --stat upstream/dev...HEAD
git diff --check upstream/dev...HEAD
git remote -v
```

### 3.2 推送个人分支

先在 GitHub 上准备自己的 Fork。仅在没有 `origin` 时执行下面的命令，将 `YOUR_ACCOUNT` 换成实际账号。如果已有 `origin`，先确认它指向自己的 Fork。

```sh
git remote add origin https://github.com/YOUR_ACCOUNT/tgoskits.git
```

确认当前分支是自己的开发分支后，由本人在客户机终端执行推送。使用终端的认证提示，不要将 GitHub 令牌写入 URL、聊天记录或仓库文件。

```sh
branch=$(git branch --show-current)
git push -u origin "$branch"
git rev-parse HEAD
git ls-remote origin "refs/heads/$branch"
```

最后两行输出的提交号必须相同。若远程没有该分支、提交号不同或推送失败，先保持 QEMU 运行。确认全部提交已经同步，并将需要保留的脱敏日志保存到客机外，再考虑退出。

## 4. 验证与合入

在 StarryOS 里用 DSH 完成源码修改和 Git 提交。若任务允许在 Docker 中构建验证，使用单独的检出目录，避免干扰正在运行的 DSH 和 `/workspace` 下的构建产物。

### 4.1 验证同一份源码

在 **Mac 的另一个终端**进入现有 Docker 容器。这个命令只打开容器 Shell，不会再启动一台运行 DSH 的虚拟机。

```bash
docker exec -it tgoskits-dsh bash
```

在 **Docker 容器内**替换账号和分支名，首次克隆到独立目录。核对 `git rev-parse HEAD` 的输出与客户机提交号一致。

```bash
git clone --single-branch --branch fix/starry-issue \
  https://github.com/YOUR_ACCOUNT/tgoskits.git /tmp/tgoskits-check
cd /tmp/tgoskits-check
git rev-parse HEAD
```

若已在此目录验证过测例提交，等客户机推送修复后，在干净的验证分支执行 `git pull --ff-only`，再次核对提交号。按[项目验证规则](AGENTS.md#21-本地验证)选择受影响的软件包和用例。以进程启动参数问题为例，修复前后都运行同一条定向测试。

```bash
cargo xtask starry test qemu --arch x86_64 -c qemu/system/test-proc-environ
```

修改 Rust 后还要执行格式化和定向 Clippy 检查。下面的包名仅适用于本例。若涉及标准库测试，按仓库要求用 `cargo xtask test --since <基线提交号>`，确认选中受影响的软件包。若格式化产生差异，将差异交回客户机中的 DSH 修正并提交，再同步验证。

```bash
cargo fmt
git diff --exit-code
cargo xtask clippy --package starry-kernel
```

### 4.2 提交上游 PR

以个人 Fork 的开发分支为来源、`rcore-os/tgoskits:dev` 为目标创建 PR。按[项目模板](.github/PULL_REQUEST_TEMPLATE.md)说明现象、根因、修复思路、同一用例修复前后的结果，以及哪些工作在客户机和外部环境中完成。保留脱敏的 DSH 会话记录、Git 提交号和测试日志。审查通过并合入 `dev` 后，记录最终 PR 链接。

## 5. 启动与权限排查

遇到阻塞时，先区分 Web 服务、客户机终端和 Git 仓库这三个环节。不要为了切换工作区重启虚拟机。

### 5.1 Web 服务与端口

如果客户机已经在运行，但还没有启动 DSH，在 `root@starry:` 提示符下执行以下命令。Web 服务可以从 `/root` 启动，之后在浏览器单独选择源码工作区。

```sh
cd /root
dsh web --no-open --host 10.0.2.15 --port 3080 --public-url http://127.0.0.1:3080/
```

等终端打印完整登录链接再打开，勿分享其中的一次性令牌。若看到 `Could not set up host forwarding rule`，在 Mac 上用 `lsof -nP -iTCP:3080 -sTCP:LISTEN` 检查端口占用。优先保留原实例，避免丢失快照。

新建虚拟机时，Intel Mac 可按[原生 HVF 启动步骤](apps/starry/deepseek-harness/README.md#intel-mac-原生加速)运行 `apps/starry/deepseek-harness/run-hvf.sh`。已运行的 Docker 虚拟机无法原地切换加速器。若保留旧实例并用 `DSH_WEB_PORT=3081` 启动新实例，上面的 `--public-url` 改用 `http://127.0.0.1:3081/`，客户机仍监听 3080。新实例有独立快照，按第 1 节重新核对工作区。

### 5.2 Shell 与网络

如果 DSH 无法执行命令，优先使用可用的客户机终端核对 `pwd`、`git --version` 和第 1.2 节的连通性检查。若只有串口且 Web 服务占据前台，等任务和提交结束后按一次 Ctrl+C，等待 Shell 提示符再输入命令。Ctrl+A 再按 X 会退出 QEMU。

如果出现 `SANDBOX_UNAVAILABLE`，先核对[单次工具任务的权限限制](apps/starry/deepseek-harness/README.md#12-单次工具任务)。聊天成功只能证明模型请求可用。需另外确认 DSH 能在客户机执行 Git 命令，并在提交后核对实际提交号。若 GitHub 连接失败，先排查客户机 DNS、网络和证书，保留现有工作区。
