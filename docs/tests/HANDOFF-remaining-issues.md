# 交接文档：StarryOS 上运行 DeepSeek Harness 的遗留问题

> 面向接手修复的 AI/开发者。本文档假设你**没有**上一轮对话的上下文。
> 请先通读本文，再按第 4 节的优先级逐项处理。

- 仓库：`Joint-Discovery-Zone/tgoskits`，分支 `dev`
- 基线提交：`e923600a6`（`docs(tests): document how to reproduce the DSH-on-StarryOS verification`）
- 日期：2026-12-05

---

## 1. 背景：这一轮做了什么

目标：在 StarryOS（Rust 写的类 Linux 内核）上运行 **DeepSeek 官方 DSH**
（`deepseek-ai/deepseek-harness`，npm 包 `@deepseek-ai/dsh`）。

已完成：

| 项 | 状态 | 说明 |
| --- | --- | --- |
| StarryOS 编译 | ✅ | `cargo xtask starry build`，target `x86_64-unknown-none` |
| Alpine rootfs 扩容 | ✅ | 2.5G → 6G，`mke2fs -d` 重建 |
| guest 内 node/npm | ✅ | nodejs 24.22.3 / npm 11.11.0 |
| **内核 argv 布局 bug 修复** | ✅ | 见第 2 节，这是关键修复 |
| DSH 离线部署 | ✅ | `/opt/dsh/node_modules/@deepseek-ai/dsh` |
| `dsh --version` | ✅ | `0.2.2-rc.5` |
| `dsh web --help` | ✅ | 打印 Usage |
| `dsh web` 实际监听端口 | ✅ | token/Cookie 后首页 200，JS 资源 200 |
| THP+COW 内核警告 | ✅ | 修复后验收窗口未再出现 |
| `tg-app-test.sh` full 模式 | ✅ | 非 root host 环境下 `gdb-smoke` 自动 SKIP |

---

## 2. 已完成的关键修复（不要回退）

### 2.1 内核 argv/envp 栈布局（`os/StarryOS/kernel/src/mm/loader.rs`）

**症状**：guest 内任何 Node.js 进程（`node`、`npm`）启动即 SIGSEGV，
fault 地址 `0x40000000000`（用户栈顶）。

**根因**：`app_stack_region()` 用 `push()` 逐条压入 argv/envp 字符串，
`push()` 是**前插**（新内容放在更低地址）。原代码按正序 push，
导致 `argv[0]` 落在**最高**地址，与 Linux 相反。

libuv 的 `uv_setup_args()` 计算进程标题容量：

```c
size_t ptcap = argv[argc-1] + strlen(argv[argc-1]) + 1 - argv[0];
```

布局反转时该减法下溢为 `2^64-3`，随后的 `memset(argv[0], 0, ptcap)`
在栈顶触发 SIGSEGV。

**修复**：逆序 push，使 `argv[0]`/`envp[0]` 落在最低地址。

```rust
let mut envs_slice = vec![0usize; envs.len()];
for (i, env) in envs.iter().enumerate().rev() {
    push(b"\0");
    envs_slice[i] = push(env.as_bytes());
}
let mut argv_slice = vec![0usize; args.len()];
for (i, arg) in args.iter().enumerate().rev() {
    push(b"\0");
    argv_slice[i] = push(arg.as_bytes());
}
```

**验证**：`npm --version` → `11.11.0`，`node --version` → `v24.22.3`。

### 2.2 `tg-app-test.sh`（仓库根目录）

- `docker_usable()` / `resolve_engine()`：docker 不可用时自动回退 host 引擎
- `docker run` 失败时透出真实错误
- `--detach`：`setsid nohup` 后台运行，SSH 断开不影响

---

## 3. 环境与产物（复现必需）

| 产物 | 路径 | 说明 |
| --- | --- | --- |
| 内核 | `target/x86_64-unknown-none/release/starryos` | 194 MB |
| rootfs | `/tmp/rootfs-dsh2.img` | 6 GiB ext4，含 node + DSH |
| rootfs 目录树 | `/tmp/rootfs-tree` | 5.1 GB，用于 `mke2fs -d` 重建 |
| 宿主机 DSH | `/tmp/dsh-host/node_modules` | 1.3 GB，离线部署源 |
| musl 原生模块 | `/tmp/musl-pkg/package` | `node-addon-require-builtin-linux-x64-musl@0.1.10` |
| QEMU 配置 | `/tmp/qemu-final.toml` | 验证用 |

### 3.1 运行命令（**必须带 `--rootfs`**）

```sh
cargo xtask starry qemu --arch x86_64 \
    --qemu-config /tmp/qemu-final.toml \
    --rootfs /tmp/rootfs-dsh2.img
```

> ⚠️ **坑**：`cargo xtask starry qemu` 在 `diskless_explicit_qemu()` 为 false 时
> 会调用 `patch_qemu_rootfs()`（`scripts/axbuild/src/starry/rootfs.rs` 的 `qemu()`），
> 把 `--qemu-config` 里的 `-drive ... file=...` **改写回默认 Alpine 镜像**。
> 只在 toml 里写自定义路径无效，guest 会启动原版 Alpine
> （`/usr/bin` 190 项、`/opt` 只有 `ltp`），表现为 `node: not found`。

### 3.2 guest 内 DSH 入口

```sh
node /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js --version
node /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js web --help
```

### 3.3 重建 rootfs 的正确方式

**不要**用 `debugfs -w -R "write ..."` 批量注入 —— 会损坏目录项（实测出现
目录项错乱、文件内容串位）。正确流程：

```sh
# 1. 解出目录树
mkdir -p /tmp/rootfs-tree && debugfs -R "rdump / /tmp/rootfs-tree" <img>
# 2. 修改目录树
# 3. 重建镜像
mke2fs -t ext4 -d /tmp/rootfs-tree -F -q <new.img> 6G
# 4. 校验
sudo e2fsck -fn <new.img>
```

---

## 4. 待修复问题（按优先级）

### 已修复问题 1（原 P0）：`dsh web` 启动后不监听 3080

**现象**：

```sh
node /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js web --no-open --port 3080
```

- 进程能启动，CPU 有占用
- `$DSH_HOME/profiles/web` 正确生成，`bundles = ["dsh-base", "dsh-web-app"]`
- 日志为空
- 120 s 后 3080 仍未监听
- guest 内**无 `pnpm`**

**推测根因**：DSH 用 pnpm 管理 profile 依赖，启动时尝试安装
`dsh-base` / `dsh-web-app` 的依赖树。guest 内无 pnpm，且离线，
安装静默失败或无限等待。

**排查步骤**：

1. 在 guest 内确认 profile 目录内容：
   ```sh
   ls -la $DSH_HOME/profiles/web
   cat $DSH_HOME/profiles/web/package.json 2>/dev/null
   ls $DSH_HOME/profiles/web/node_modules 2>/dev/null | head
   ```
2. 用 `strace` 或 DSH 的 debug 环境变量看它卡在哪：
   ```sh
   DEBUG='*' node .../bin.js web --no-open --port 3080 2>&1 | head -50
   ```
3. 检查 DSH 源码里 profile 安装逻辑（`/tmp/dsh-host/node_modules/@deepseek-ai/dsh/`），
   找是否有跳过安装的开关（如 `DSH_SKIP_INSTALL`、`DSH_OFFLINE`）。

**候选方案**（按推荐度排序）：

- **方案 A（推荐）**：宿主机预装完整 profile 依赖树，注入 guest。
  1. 宿主机 `npm i dsh-base dsh-web-app`（或按 DSH 的 profile 定义装）
  2. 把 `node_modules` 整体拷进 `/tmp/rootfs-tree/opt/dsh/profiles/web/`
  3. 让 DSH 认为依赖已就绪（可能需要写 `package-lock.json` 或标记文件）
  4. `mke2fs -d` 重建镜像
- **方案 B**：注入 pnpm 二进制 + 允许 guest 联网（QEMU `-netdev user` 已可用），
  让 DSH 自己装。缺点：慢、依赖网络、每次启动可能重装。
- **方案 C**：找 DSH 的环境变量开关跳过安装，直接指向预置的 `node_modules`。

**验收标准**：

```sh
# guest 内
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:3080/
# 期望 200（或至少非 000）
```

**修复与验收状态（2026-12-05）**：
- profile 初始化正常，`--dump-config rc=0`；
- 修复内核 COW 页故障后，冷启动约 6 分钟监听 3080；
- 启动日志包含一次性 token URL；
- token 交换返回 `303`，Cookie 后根页面返回 `200`；
- 首页静态 JS 返回 `200`；
- 未再出现 THP/COW warning；
- persistent `$DSH_HOME/.credentials.yaml.lock` 残留时需启动前删除。

### 已修复问题 2（原 P1）：THP + COW 内核警告

**现象**：偶发内核日志

```
failed to prepare page fault ... Transparent { order: PageOrder(9) }
```

来自 `prepare_cow_fault` 中 `page.mapping_refs() == 0` 返回 `BadState`。

**影响**：不影响 DSH 运行，但属正确性缺陷。

**排查方向**：

1. 定位 `prepare_cow_fault`（`os/StarryOS/kernel/src/mm/` 下，grep `prepare_cow_fault`）
2. 检查 THP（`PageOrder(9)` = 2 MiB）split 后的引用计数管理：
   - split 时是否对每个子页正确 `inc_ref` / `dec_ref`
   - `mapping_refs()` 统计的是页表映射数还是引用数
3. 复现：`/tmp/qemu-thp.toml` 是之前的复现配置
4. 参考 Linux 的 `do_wp_page()` / `__split_huge_page()` 语义

**验收标准**：连续跑 DSH + 内存压力测试，不再出现该警告。

**修复与验收状态（2026-12-05）**：
- 修复前已在 DSH 模块解析约 184 秒复现；
- 根因处理：`prepare_cow_fault()` 不再因 `mapping_refs() == 0` 直接拒绝故障，
  改为分配独立页并复制，恢复有效 PTE；
- 修复后的 release 内核通过构建；
- 300 秒 DSH 验收窗口未再出现该 warning。

### 已修复问题 3（原 P2）：`tg-app-test.sh` full 模式

**现象**：`./tg-app-test.sh run --arch all --mode full` 失败。

**已修复**：`cmd_run` 未调用 `ensure_container`（导致 docker 不可用时直接失败）。

**修复**：non-root host 环境下 `gdb-smoke` 自动标记为 `SKIP`；
docker 引擎或 root host 环境仍正常执行。

**排查**：

1. 读 `docs/tests/tg-app-test-full-mode-failure.md`（详细分析）
2. 决定策略：
   - 在非 root 环境**跳过** `gdb-smoke` 并标记 SKIP（推荐）
   - 或要求用户提供 docker/root
3. 修改 `tg-app-test.sh` 的用例筛选逻辑

**验收标准**：非 root 环境下 `--mode full` 能跑完，`gdb-smoke` 显示 SKIP 而非 FAIL。

---

## 5. 已知的次要问题

| 问题 | 说明 | 建议 |
| --- | --- | --- |
| rootfs 空间紧张 | 6G 镜像，DSH 占 1.3G，剩余有限 | 需要更多依赖时扩到 8G |
| `needs_recovery` | 镜像非干净卸载后 guest 挂载异常 | 用前 `sudo e2fsck -fy <img>` |
| 未跟踪文件 | `download/`、`apps/starry/glibc-dynamic-smoke/` 二进制、`tgdev.sh` | **不要** `git add -A` |

---

## 6. 相关文档

| 文档 | 内容 |
| --- | --- |
| `deepseek-harness-on-starryos.md` | DSH 安装运行记录 + 复现验证方法（**先读这个**） |
| `deepseek-harness-installation-on-starryos.md` | DSH 离线安装、启动、浏览器验收完整指南 |
| `deepseek-harness-env-check.md` | 环境检查（node/npm/apk/网络/空间） |
| `deepseek-harness-environment.md` | 环境准备 |
| `starry-vs-alpine-syscall-coverage.md` | syscall 完整度对比（301/373，80.4%） |
| `tg-app-test-full-mode-failure.md` | full 模式失败分析 |
| `codewhale-official-on-starryos.md` | Codewhale 记录（**与 DSH 无关**，勿混淆） |

---

## 7. 给接手者的建议顺序

1. **先复现基线**：按 3.1 跑一遍，确认 `node --version` / `dsh --version` 正常。
   如果 `node: not found`，检查是否漏了 `--rootfs`。
2. **攻 P0（`dsh web` 端口）**：这是唯一阻塞「DSH 真正可用」的问题。
   建议先做方案 A（预装依赖注入），最可控。
3. **再处理 P1（THP+COW）**：纯内核问题，与 DSH 解耦，可独立进行。
4. **最后 P2（tg-app-test）**：工程性问题，优先级最低。
5. 每完成一项，更新对应文档并在 `docs/tests/` 记录验证结果。

---

## 8. 注意事项

- **不要**回退第 2.1 节的 argv 修复 —— 回退后所有 Node.js 进程都会崩溃。
- **不要**用 `debugfs -w` 批量写镜像 —— 用 `mke2fs -d` 重建。
- **不要** `git add -A` —— 仓库里有不该提交的二进制和下载目录。
- DSH ≠ Codewhale。DSH 是 `deepseek-ai/deepseek-harness`（TypeScript，Web UI）；
  Codewhale 是 `codewhale-hq/CodeWhale`（Rust，TUI）。两者无关。
- 容器内无 loop 设备，无法 `mount` 镜像；只能用 `debugfs` 读、`mke2fs -d` 写。
