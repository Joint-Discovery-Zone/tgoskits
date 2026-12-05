# 官方 DSH（DeepSeek Harness）在 StarryOS 上的环境检查

> 记录日期：2026-12-04
> 目标：在 StarryOS x86_64 QEMU 上运行 DeepSeek 官方 **DSH（DeepSeek Harness）**
> 仓库：<https://github.com/deepseek-ai/deepseek-harness>

## 1. DSH 是什么

DeepSeek Harness（`dsh`）是 **DeepSeek AI 官方**开源的 agent harness：

- 架构：**everything-is-a-plugin**，基于 [Cordis](https://github.com/cordiverse/cordis)
- 语言：**TypeScript / Node.js**
- 形态：**Web UI**（默认 `http://127.0.0.1:3080`），非 TUI
- 官方运行方式：
  ```sh
  npx @deepseek-ai/dsh web
  ```
- 源码运行：
  ```sh
  git clone https://github.com/deepseek-ai/deepseek-harness.git
  cd deepseek-harness
  pnpm install && pnpm run build && pnpm dsh web
  ```

> ⚠️ 注意：DSH **不是** Codewhale（`codewhale-hq/CodeWhale`，Rust TUI）。
> 两者是完全不同的项目，见 [codewhale-official-on-starryos.md](./codewhale-official-on-starryos.md)。

## 2. DSH 运行时要求

| 项 | 要求 | 来源 |
| --- | --- | --- |
| Node.js（npm 包） | `>=24.9.0` | `@deepseek-ai/dsh` 的 `engines` |
| Node.js（源码） | `^24.22.3 \|\| >=26.13.1` | 根 `package.json` 的 `engines` |
| npm 包 | `@deepseek-ai/dsh`（最新 `0.2.2-rc.5`） | npm registry |
| 包管理器（源码） | `pnpm@11.28.5` | `packageManager` |
| 网络 | 需访问 npm registry | — |

## 3. StarryOS guest 环境检查

### 3.1 检查方法

使用 `cargo xtask starry qemu` 启动 StarryOS，在 guest shell 中执行检查命令：

```toml
# /tmp/qemu-envcheck.toml（节选）
[[shell_check_steps]]
shell_prefix = "root@starry:"
shell_cmd = '''
export PATH=/usr/local/bin:/usr/bin:/bin:/sbin
command -v node && node --version || echo "NO_NODE"
command -v npm && npm --version || echo "NO_NPM"
command -v apk && apk --version || echo "NO_APK"
command -v wget || echo "NO_WGET"
wget -q -O /dev/null --timeout=10 https://registry.npmjs.org/ && echo "NPM_REGISTRY_OK" || echo "NPM_REGISTRY_FAIL"
echo "ENVCHECK_DONE"
'''
success_regex = ["(?m)^ENVCHECK_DONE\\s*$"]
```

```bash
cargo xtask starry qemu --arch x86_64 --qemu-config /tmp/qemu-envcheck.toml
```

### 3.2 检查结果

| 检查项 | 结果 |
| --- | --- |
| `node` | ❌ `NO_NODE`（未预装） |
| `npm` | ❌ `NO_NPM`（未预装） |
| `npx` | ❌ `NO_NPX`（未预装） |
| `apk` | ✅ `apk-tools 3.0.8-r0` |
| `wget` | ✅ `/usr/bin/wget` |
| `curl` | ❌ 未预装 |
| npm registry 网络 | ✅ `NPM_REGISTRY_OK` |

### 3.3 Alpine 软件源检查

```text
/etc/alpine-release → 3.23.6
/etc/apk/repositories:
  https://mirrors.tuna.tsinghua.edu.cn/alpine/v3.23/main
  https://mirrors.tuna.tsinghua.edu.cn/alpine/v3.23/community

apk update → OK: 27610 distinct packages available
apk search -x nodejs → nodejs-24.22.3-r0, nodejs-current-24.15.0-r0
apk policy nodejs → 24.22.3-r0 (main)
```

## 4. 结论

| 项 | 状态 |
| --- | --- |
| Node.js 预装 | ❌ 需通过 `apk add nodejs npm` 安装 |
| 可安装的 Node 版本 | ✅ `nodejs-24.22.3-r0`，满足 DSH `>=24.9.0` 与源码 `^24.22.3` |
| 包管理器 | ✅ `apk` 可用，镜像源为清华 TUNA |
| 网络 | ✅ npm registry 可达 |
| 下载工具 | ✅ `wget` 可用（无 `curl`） |

**结论：StarryOS guest 环境满足运行 DSH 的前提**，只需：

```sh
apk add --no-cache nodejs npm
```

即可获得 Node.js 24.22.3 + npm，随后可用 `npx @deepseek-ai/dsh web` 或 `npm install -g @deepseek-ai/dsh` 安装 DSH。

## 5. 下一步

1. 编译 StarryOS（`cargo xtask starry build --arch x86_64`）。
2. 在 guest 内 `apk add nodejs npm`，安装 `@deepseek-ai/dsh`。
3. 运行 `dsh web` 并验证 Web UI 启动。
4. 记录安装与运行结果（见 `deepseek-harness-on-starryos.md`）。

## 6. 相关文档

- [官方 DSH 在 StarryOS 上的安装与运行](./deepseek-harness-on-starryos.md)
- [Codewhale 在 StarryOS 上的运行记录](./codewhale-official-on-starryos.md)
- [StarryOS 与 Alpine syscall 完整度对比](./starry-vs-alpine-syscall-coverage.md)
