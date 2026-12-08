# 在 StarryOS 上运行 DeepSeek Harness

此应用在 x86_64 QEMU 中运行 [DeepSeek 官方的 DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness)，提供 `dsh` 命令和 Web 界面。它与同目录下使用不同上游的 [deepseek-tui](../deepseek-tui/) 应用无关。

## 1. QEMU 运行

两种启动方式使用同一份应用根文件系统：默认配置适合自动检查，Web 配置则保留串口并将服务转发到宿主机浏览器。

### 1.1 无密钥检查

默认的 [QEMU 配置](./qemu-x86_64.toml) 在 StarryOS 内执行 [web-smoke.mjs](./web-smoke.mjs)。它创建临时 `DSH_HOME`，先验证 Node 能按命令名在指定目录启动 Bash，再启动 `dsh web`，用一次性登录令牌换取 Cookie，并检查已认证的首页及其 JavaScript 资源。全部通过后输出 `DSH_WEB_PASSED`，退出前停止服务并删除临时状态。这条路径不需要 API Key，也不发送模型请求。

```bash
cargo xtask starry app qemu -t deepseek-harness --arch x86_64
```

默认检查的 QEMU 参数 `q35,accel=kvm:tcg` 优先使用 KVM，Docker 容器需要允许 QEMU 访问宿主的 `/dev/kvm`。没有 KVM 时会回退到 TCG；应用初始化可能超过冒烟脚本等待登录 URL 的 300 秒，即使根文件系统已经命中缓存也会失败。

### 1.2 浏览器访问

[Web 配置](./qemu-x86_64-web.toml) 将宿主机的 `127.0.0.1:3080` 转发到虚拟机的 3080 端口。先从有交互式终端的宿主机启动虚拟机：

```bash
cargo xtask starry app qemu -t deepseek-harness --arch x86_64 --qemu-config qemu-x86_64-web.toml
```

进入 StarryOS 串口后，运行以下命令。DSH 不接受 `0.0.0.0`，因此绑定 QEMU 用户网络分配给来宾的地址 `10.0.2.15`；`--public-url` 则让 DSH 打印宿主机浏览器实际访问的地址。

```sh
dsh web --no-open --host 10.0.2.15 --port 3080 --public-url http://127.0.0.1:3080/
```

打开 DSH 输出的完整登录 URL（含一次性令牌），之后可在 Web 界面配置模型凭据。按 `Ctrl+C` 停止 Web 服务，再按 `Ctrl+A`、`X` 退出 QEMU。根磁盘的写入只保存在本次运行的临时快照，退出后不会保留会话或凭据。

### 1.3 根文件系统缓存

两种 QEMU 配置通过相同的 `rootfs_preparation.cache_inputs` 复用镜像。首次运行安装依赖并注入镜像，[应用运行器](../../../scripts/axbuild/src/app/starry/rootfs.rs)校验完成后将镜像保存到 `tmp/axbuild/starry-app/deepseek-harness/cache/rootfs/`。后续看到 `app rootfs cache: hit` 时，不再执行 npm 安装、扩容或注入。基础镜像、预构建脚本或配置声明的输入变化时会重新构建。

要临时验证完整构建过程，可在启动命令前加 `AXBUILD_DISABLE_ROOTFS_CACHE=1`；这次运行不会读取或更新缓存。持续集成也不复用此本地缓存。

## 2. 运行时与依赖

[prebuild.sh](./prebuild.sh) 调用 [node-lang 的预构建脚本](../node-lang/prebuild.sh)，复用 Alpine musl Node.js 24、共享库和 ICU 数据，并为 DSH 启用可选的 GNU Bash 安装，并将 /bin/bash 及其共享库加入镜像。它用宿主机的 npm 按 [锁文件](./package-lock.json) 安装 `@deepseek-ai/dsh`，为目标选择 Linux x64 musl 原生依赖，再通过应用叠加层装入 `/opt/deepseek-harness`。[dsh 启动脚本](./dsh.sh) 将参数原样传给上游 CLI；虚拟机内不需要 npm，也不需要在线安装 DSH。首次准备需要能访问 Alpine 软件源及 npm registry，并具备与 `node-lang` 相同的宿主工具。
