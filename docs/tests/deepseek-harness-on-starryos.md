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
| `dsh web` 实际监听 3080 | ✅ token + Cookie 后根页面 200，JS 资源 200 |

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

> 注：修复前曾出现 THP+COW 内核警告；修复后 300 秒 DSH 启动窗口未再出现该警告。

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

补充诊断（2026-12-05）：

- `DSH_HOME/profiles/web` 的初始化结果正常：`package.json` 中包含
  `dsh-base` 和 `dsh-web-app`，不需要额外 `pnpm` 节点依赖才能解析配置。
- `--dump-config` 在快速窗口内可在约 30 秒内返回 `rc=0`，说明 profile
  初始化与配置组合不是卡点。
- `NODE_DEBUG=module` 下进程持续解析模块超过 180 秒，仍无监听日志，
  且进程状态仍为可运行态。
- 同一窗口复现了 P1 的 THP+COW warning：
  `preimage=Mapped ... page_size: 4096 ... descriptor=Transparent(PageOrder(9))`
  出现在约 184 秒，因此需要先修复 mapping_refs/THP 一致性，再继续以
  端口监听为验收标准；仅等待模块加载不是可靠修复。

修复与验收（2026-12-05）：
- COW 页故障不再在 `mapping_refs() == 0` 时直接返回 `BadState`；
  THP split 发布瞬间的反向映射空档会走独立页复制恢复。
- 修复后的内核已通过 release build。
- 冷启动约 6 分钟后打印 `dsh web: http://127.0.0.1:3080/?token=...`；
- token URL 返回 `303`，浏览器 Cookie 交换成功；
- Cookie 后根页面返回 `200`，首页 41184 bytes；
- 前端 JS 静态资源返回 `200`；
- 同次运行未再出现 `failed to prepare page fault` 警告。

额外启动要求：若持久化的 `$DSH_HOME/.credentials.yaml.lock` 残留，
启动可能超时。每次启动前执行：

```sh
rm -f /root/.dsh/.credentials.yaml.lock
```

### 5.2 THP+COW 内核警告（已修复）

修复前，部分场景会出现 `failed to prepare page fault ... Transparent { order: PageOrder(9) }`。
修复后，`mapping_refs() == 0` 的 COW 页故障会走独立页复制恢复，不再返回
`BadState`。修复后的 300 秒 DSH 启动验收中未再出现该警告。

## 6. 如何复现验证

### 6.1 前置产物

| 产物 | 路径 | 说明 |
| --- | --- | --- |
| 内核镜像 | `target/x86_64-unknown-none/release/starryos` | `cargo xtask starry build` 产出 |
| 含 DSH 的 rootfs | `/tmp/rootfs-dsh2.img` | 6 GiB ext4，`mke2fs -d` 重建 |
| QEMU 配置 | `/tmp/qemu-final.toml` | q35 + UEFI + nvme + virtio-net |

### 6.2 关键坑：`--qemu-config` 里的 `-drive` 会被覆盖

`cargo xtask starry qemu` 在 `diskless_explicit_qemu()` 返回 false 时，会调用
`patch_qemu_rootfs()` 把配置中的 `-drive ... file=...` **改写为默认 rootfs**
（`target/axbuild/rootfs/rootfs-x86_64-alpine.img`）。因此只在 toml 里写自定义镜像
路径是无效的，guest 里看到的是原版 Alpine（`/usr/bin` 190 项、`/opt` 只有 `ltp`），
表现为 `node: not found`。

必须用 `--rootfs` 显式指定，走 `explicit_rootfs = Some(...)` 分支：

```sh
cargo xtask starry qemu --arch x86_64 \
    --qemu-config /tmp/qemu-final.toml \
    --rootfs /tmp/rootfs-dsh2.img
```

### 6.3 验证配置

```toml
args = [
    "-machine", "q35",
    "-nographic",
    "-m", "2G",
    "-device", "nvme,drive=disk0,serial=tgoskits,max_ioqpairs=64,msix_qsize=65",
    "-drive", "id=disk0,if=none,format=raw,file=${workspace}/target/axbuild/rootfs/rootfs-dsh2.img",
    "-device", "virtio-net-pci,netdev=net0",
    "-netdev", "user,id=net0",
]
uefi = true
to_bin = true
fail_regex = ["(?i)\\bpanic(?:ked)?\\b"]
timeout = 300

[[shell_check_steps]]
shell_prefix = "root@starry:"
shell_cmd = '''
export HOME=/root
export PATH=/usr/local/bin:/usr/bin:/bin:/sbin
echo "=== node ==="
node --version
echo "=== dsh --version ==="
node /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js --version
echo "=== dsh web --help (前3行) ==="
node /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js web --help 2>&1 | head -3
echo "FINAL_END"
'''
success_regex = ["(?m)^FINAL_END\\s*$"]
```

### 6.4 期望输出

```
=== node ===
v24.22.3
=== dsh --version ===
0.2.2-rc.5
=== dsh web --help (前3行) ===
Usage: dsh --profile web [options]

Serve the DeepSeek Harness browser UI.
FINAL_END
```

### 6.5 分层验证清单

| 层级 | 验证点 | 命令 | 期望 |
| --- | --- | --- | --- |
| 1. 镜像 | 文件系统一致 | `sudo e2fsck -fn <img>` | 无错误、无 `needs_recovery` |
| 2. 镜像 | node 存在 | `debugfs -R "ls -l /usr/bin" <img>` | 有 `node`（100755） |
| 3. guest | node 可执行 | `node --version` | `v24.22.3` |
| 4. guest | argv 布局正确 | 见 6.6 | `ptcap` 合理、`memset ok` |
| 5. guest | DSH 加载 | `dsh --version` | `0.2.2-rc.5` |
| 6. guest | DSH 子命令 | `dsh web --help` | 打印 Usage |

### 6.6 单独验证 argv 布局修复

在 guest 内编译并运行，直接复现 libuv `uv_setup_args` 的算法：

```sh
apk add --no-cache gcc musl-dev
cat > /tmp/libuv2.c <<'CEOF'
#include <stdio.h>
#include <string.h>
int main(int argc, char **argv) {
    for (int i = 0; i < argc; i++)
        printf("  argv[%d] @%p len=%zu\n", i, (void *)argv[i], strlen(argv[i]));
    size_t ptcap = (size_t)(argv[argc-1] + strlen(argv[argc-1]) + 1 - argv[0]);
    printf("ptcap=%zu\n", ptcap);
    memset(argv[0], 0, ptcap);
    printf("memset ok\nLIBUV2_OK\n");
    return 0;
}
CEOF
gcc -O2 -o /tmp/libuv2 /tmp/libuv2.c
/tmp/libuv2 -e "process.title='npm'; console.log('x')"
```

修复前：`argv[0]` 地址最高，`ptcap` 下溢为 `18446744073709551613`，
`memset` 在栈顶 `0x40000000000` 触发 SIGSEGV。
修复后：`argv[0]` 地址最低，`ptcap` 为正常小值，输出 `LIBUV2_OK`。

### 6.7 常见失败排查

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| `node: not found`，但 debugfs 能看到 | `-drive` 被 patch 成默认镜像 | 加 `--rootfs` |
| `node: not found`，`/usr/bin` 只有 190 项 | 同上，guest 挂的是原版 Alpine | 加 `--rootfs` |
| `e2fsck` 报 `needs_recovery` | 镜像未干净卸载 | `sudo e2fsck -fy <img>` |
| `npm --version` SIGSEGV @ `0x40000000000` | argv 布局反转（已修） | 确认内核含本修复 |
| `dsh web` 不监听 3080 | profile 依赖未装（见 5.1） | 预装依赖或注入 pnpm |

## 7. 相关文档

- [DSH 安装与运行完整指南](./deepseek-harness-installation-on-starryos.md)
- [DSH 环境检查](./deepseek-harness-env-check.md)
- [Codewhale 运行记录（非 DSH）](./codewhale-official-on-starryos.md)
- [StarryOS 与 Alpine syscall 完整度对比](./starry-vs-alpine-syscall-coverage.md)
