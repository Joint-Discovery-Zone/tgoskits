# Mac 与官方 Docker 镜像在 DeepSeek Harness 中的分工

在 Intel Mac 上，Docker 容器负责准备虚拟机磁盘，Mac 负责启动虚拟机，StarryOS 负责运行 DeepSeek Harness 和 WebUI。**磁盘和编译依赖准备好后，日常启动可以关闭 Docker。**

## 1. 两种镜像的用途

Docker 使用官方镜像创建 Linux 构建容器。容器生成的另一个镜像是磁盘文件，供 QEMU 启动 StarryOS 时挂载。

### 1.1 Docker 构建镜像

[官方镜像](../../../README.md#31-environment-setup) `ghcr.io/rcore-os/tgoskits-container:latest` 提供 Rust、Linux 版 QEMU 和交叉编译工具。用它创建的容器 `tgoskits-dsh` 将 Mac 上的仓库挂载到 `/workspace`，两端可以读写同一份文件。

### 1.2 StarryOS 磁盘镜像

容器内的 [build-rootfs.sh](build-rootfs.sh) 将 Node.js、DSH 和依赖装入根文件系统，生成 `target/axbuild/rootfs/rootfs-x86_64-dsh.img`。文件保存在挂载的仓库里，容器停止后 Mac 仍能读取。更新 DSH 依赖时，在容器内重新执行[离线启动命令](README.md#11-离线启动)即可更新磁盘。

## 2. QEMU 在哪里运行

QEMU 的运行位置决定了启动时是否需要 Docker。两种方式下，`dsh web` 都在 StarryOS 内运行，浏览器在 Mac 上通过[端口转发](qemu-x86_64-web.toml)访问它。

### 2.1 Intel Mac 原生运行

[run-hvf.sh](run-hvf.sh) 在 Mac 上编译 StarryOS 内核，调用本机的 QEMU 加载磁盘并启用 HVF 硬件加速。容器自带的 Linux 版 QEMU 无法使用 macOS 的 HVF。本机已有支持 HVF 的 QEMU 时，无需重复安装。

若本机缺少 `x86_64-linux-musl-gcc`，首次启动时需保持容器运行。脚本会自动复制 musl 头文件并缓存到 `target/dsh-macos/host-tools`。之后在 Mac 的仓库根目录直接执行以下命令，默认使用本机端口 `3080`。

```bash
./apps/starry/deepseek-harness/run-hvf.sh
```

若容器已占用 `3080`，可按 [README 中的示例](README.md#21-macos-启动-qemu)用 `DSH_WEB_PORT=3081` 改用本机端口 `3081`。StarryOS 内的服务仍监听 `3080`。

### 2.2 Apple Silicon 容器运行

按仓库的 [Apple Silicon 启动步骤](README.md#21-macos-启动-qemu)，容器内的 QEMU 模拟 x86_64 处理器并运行 StarryOS。此时 Docker 还负责将 WebUI 端口映射到 Mac，停止容器会同时关闭虚拟机。
