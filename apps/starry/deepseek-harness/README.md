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
