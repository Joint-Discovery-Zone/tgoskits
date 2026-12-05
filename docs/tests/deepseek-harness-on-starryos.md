# 官方 DSH（DeepSeek Harness）在 StarryOS 上的安装与运行记录

> 记录日期：2026-12-05
> 仓库：`Joint-Discovery-Zone/tgoskits`，分支 `dev`，HEAD `7a4841d86`
> 目标：在 StarryOS x86_64 QEMU 上运行 DeepSeek 官方 **DSH（DeepSeek Harness）**

## 0. 重要澄清：DSH ≠ Codewhale

| 项 | 真正的 DSH | 之前误用的 Codewhale |
| --- | --- | --- |
| 仓库 | `deepseek-ai/deepseek-harness` | `codewhale-hq/CodeWhale` |
| 出品方 | **DeepSeek 官方** | 第三方 |
| 语言 | TypeScript / Node.js | Rust |
| 形态 | Web UI（`dsh web`） | TUI |
| 运行方式 | `npx @deepseek-ai/dsh web` | 静态二进制 |

Codewhale 的运行记录见 [codewhale-official-on-starryos.md](./codewhale-official-on-starryos.md)（已标注与 DSH 无关）。

## 0.1 最终结果

| 检查项 | 结果 |
| --- | --- |
| `node --version` | ✅ `v24.22.3` |
| `dsh --version` | ✅ `0.2.2-rc.5` |
| `dsh web --help` | ✅ `Usage: dsh --profile web [options]` |
| `dsh web` 实际监听 3080 | ⏳ 进程启动但未监听（见第 6 节） |

**结论：官方 DSH 的 CLI 与 web 子命令在 StarryOS 上可正常加载运行。**

## 1. 环境检查结论

详见 [deepseek-harness-env-check.md](./deepseek-harness-env-check.md)。

| 项 | 结果 |
| --- | --- |
| guest Node.js / npm | ❌ 未预装，需 `apk add nodejs npm` |
| 可安装 Node 版本 | ✅ `nodejs-24.22.3-r0`（满足 DSH `>=24.9.0`） |
| apk 源 | ✅ Alpine 3.23.6，清华 TUNA 镜像 |
| npm registry 网络 | ✅ 可达 |
| rootfs 可用空间 | ⚠️ 仅约 308MB，**不足以安装 DSH** |

## 2. 发现并修复的内核 bug：argv 布局反转

### 2.1 现象

在 StarryOS 中 `apk add nodejs npm` 成功，`node --version` 正常，但 **`npm --version` 必然 SIGSEGV**：

```text
synchronous SIGSEGV memory fault at VA:0x40000000000 PageFaultFlags(WRITE | USER)
rip=0x000000006016568a rdi=0x0000040000000000
```

`0x40000000000` = 4TB = `USER_STACK_TOP_MAX`（栈顶）。

### 2.2 定位过程

1. `node -e "console.log(...)"`、大量 `require` 均正常 → 不是模块加载问题。
2. `require('.../npm/lib/cli.js')` 正常，但执行返回的函数崩溃。
3. 逐步定位到 `process.title = 'npm'`（libuv `uv_set_process_title`）。
4. 用 C 程序复现 libuv 逻辑：`pt.cap = argv[argc-1] + strlen(argv[argc-1]) + 1 - argv[0]`，再 `memset(argv[0], 0, pt.cap)`。
5. 打印地址发现 **`argv[0]` 在最高地址、`argv[argc-1]` 在最低地址**（与 Linux 相反），导致 `pt.cap` 无符号下溢为 `2^64-3`，`memset` 越界写到栈顶 `0x40000000000` 崩溃。

### 2.3 根因

`os/StarryOS/kernel/src/mm/loader.rs` 的 `app_stack_region` 中，`push` 是**前插**（`rotate_right`），而 argv/envp 用 `.iter().map(...)` **正序** push，导致后 push 的 `argv[0]` 落在最高地址，布局与 Linux 相反。

### 2.4 修复

改为**逆序 push**，使 `argv[0]`/`envp[0]` 落在最低地址：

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

### 2.5 验证

修复后：

```text
argv[0] @0x3fffffffed1 len=11
argv[1] @0x3fffffffedd len=2
argv[2] @0x3ffffffee0 len=37
ptcap=53
memset ok
```

地址递增，`ptcap` 正常。**`npm --version` 成功输出 `11.11.0`**。

> 注：仍有一条独立的 THP+COW 内核警告（`failed to prepare page fault ... Transparent { order: PageOrder(9) }`），但不再崩溃，npm 正常工作。该警告是另一个待修问题。

## 3. 编译 StarryOS

```bash
cargo xtask starry rootfs --arch x86_64
cargo xtask starry build --arch x86_64
```

产物：`target/x86_64-unknown-none/release/starryos{,.bin}`。

## 4. 部署 DSH（离线方式）

### 4.1 为什么用离线方式

在 guest 内直接 `npm install -g @deepseek-ai/dsh` 会因下载/解压耗时超过 QEMU 超时（900s）而失败。改用宿主机预装 + 注入。

### 4.2 宿主机安装并打包

```bash
mkdir -p /tmp/dsh-host && cd /tmp/dsh-host
npm install @deepseek-ai/dsh          # 671 个包，约 1.3GB
tar czf /tmp/dsh-node_modules.tgz node_modules
```

### 4.3 补 musl 原生模块

DSH 的 `dsh web` 依赖原生模块 `node-addon-require-builtin-linux-x64-musl`，宿主机 npm 只装了 glibc 变体（`-gnu`）。需单独下载 musl 变体：

```bash
mkdir -p /tmp/musl-pkg && cd /tmp/musl-pkg
npm pack node-addon-require-builtin-linux-x64-musl@0.1.10
tar xzf *.tgz    # → package/prebuilt/linux-x64-musl-napi-v9.node
```

### 4.4 构建 rootfs（关键：用 mke2fs -d，不要用 debugfs 批量写）

> ⚠️ **踩坑记录**：用 `debugfs` 的 `write` 批量注入 9.4 万文件时，目录项会损坏（`node_modules` 被写成普通文件、目录为空但 `head` 能读到内容、tar 文件内容错乱 `invalid tar magic`）。**debugfs 不适合大批量/大文件注入。**

正确做法：解出原 rootfs 目录树 → 加入 node_modules → 用 `mke2fs -d` 重建镜像。

```bash
# 1) 解出原 rootfs（需 sudo 保留属主）
sudo mkdir -p /tmp/rootfs-tree
sudo debugfs -R "rdump / /tmp/rootfs-tree" target/axbuild/rootfs/rootfs-x86_64-alpine.img

# 2) 放入 DSH
sudo rm -rf /tmp/rootfs-tree/opt/dsh
sudo mkdir -p /tmp/rootfs-tree/opt/dsh
sudo cp -a /tmp/dsh-host/node_modules /tmp/rootfs-tree/opt/dsh/
sudo cp -a /tmp/musl-pkg/package \
  /tmp/rootfs-tree/opt/dsh/node_modules/node-addon-require-builtin-linux-x64-musl
sudo ln -sf ../@deepseek-ai/dsh/lib/bin.js \
  /tmp/rootfs-tree/opt/dsh/node_modules/.bin/dsh

# 3) 重建 6G 镜像
truncate -s 6G /tmp/rootfs-dsh2.img
sudo mke2fs -t ext4 -d /tmp/rootfs-tree -F -q /tmp/rootfs-dsh2.img
```

### 4.5 运行

```bash
cargo xtask starry qemu --arch x86_64 \
  --qemu-config /tmp/qemu-dsh.toml \
  --rootfs /tmp/rootfs-dsh2.img
```

guest 内：

```sh
apk add --no-cache nodejs
node /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js --version   # 0.2.2-rc.5
node /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js web --help
```

## 5. 已知问题

### 5.1 `dsh web` 启动后未监听端口

`dsh web --no-open --port 3080` 进程能启动（CPU 有占用），profile 目录 `$DSH_HOME/profiles/web` 正确生成（bundles = `dsh-base` + `dsh-web-app`），但：
- 日志为空
- 120s 后 3080 端口仍未监听
- guest 内无 `pnpm`

推测卡在 profile 依赖安装/解析阶段（DSH 用 pnpm 管理 profile 依赖）。后续可：
1. 在宿主机预装 profile 依赖（`dsh-base`、`dsh-web-app` 的完整依赖树）并注入；
2. 或注入 pnpm 并允许 guest 内联网安装；
3. 或设置 `DSH_*` 环境变量跳过安装。

### 5.2 THP+COW 内核警告（偶发）

部分场景仍出现 `failed to prepare page fault ... Transparent { order: PageOrder(9) }`，来自 `prepare_cow_fault` 中 `page.mapping_refs() == 0` 返回 `BadState`。不影响 DSH 运行，但属待修问题。

## 6. 相关文档

- [DSH 环境检查](./deepseek-harness-env-check.md)
- [Codewhale 运行记录（非 DSH）](./codewhale-official-on-starryos.md)
- [StarryOS 与 Alpine syscall 完整度对比](./starry-vs-alpine-syscall-coverage.md)
