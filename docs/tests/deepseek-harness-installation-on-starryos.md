# 在 StarryOS 上安装和运行 DeepSeek Harness（DSH）

> 本文说明已验证的离线安装方式、启动参数、浏览器访问和常见故障。
> 适用版本：StarryOS x86_64、Node.js 24.22.3、DSH 0.2.2-rc.5。

## 1. 结论

官方 DSH 可以在修复后的 StarryOS 上正常启动和提供 Web UI：

- CLI 和 `dsh web --help` 可用；
- 清除持久化 credentials lock 后，冷启动约 6 分钟；
- 启动后输出带一次性 token 的 URL；
- token 换取浏览器 Cookie 后，根页面返回 `200`；
- 前端 JavaScript 静态资源返回 `200`；
- 在同一验证窗口未再出现 THP/COW 页故障日志。

## 2. 推荐安装方式：宿主机离线部署

直接在 guest 中通过 npm 安装依赖体积约 1.3 GB，且容易超时。推荐由宿主机准备完整 `node_modules`，再注入 rootfs。

### 2.1 宿主机准备 DSH

```bash
mkdir -p /tmp/dsh-host
cd /tmp/dsh-host
npm install @deepseek-ai/dsh

# Node 原生包选择 musl 变体，不要只依赖 glibc 变体
mkdir -p /tmp/musl-pkg
cd /tmp/musl-pkg
npm pack node-addon-require-builtin-linux-x64-musl@0.1.10
tar xzf node-addon-require-builtin-linux-x64-musl-*.tgz
```

确认关键包存在：

```bash
test -f /tmp/dsh-host/node_modules/@deepseek-ai/dsh/lib/bin.js
test -f /tmp/musl-pkg/package/prebuilt/linux-x64-musl-napi-v9.node
```

### 2.2 解出并修改 rootfs

```bash
sudo mkdir -p /tmp/rootfs-tree
sudo debugfs -R "rdump / /tmp/rootfs-tree" /tmp/rootfs-dsh2.img

sudo rm -rf /tmp/rootfs-tree/opt/dsh
sudo mkdir -p /tmp/rootfs-tree/opt/dsh
sudo cp -a /tmp/dsh-host/node_modules /tmp/rootfs-tree/opt/dsh/

sudo cp -a /tmp/musl-pkg/package \
  /tmp/rootfs-tree/opt/dsh/node_modules/node-addon-require-builtin-linux-x64-musl

sudo ln -sfn ../@deepseek-ai/dsh/lib/bin.js \
  /tmp/rootfs-tree/opt/dsh/node_modules/.bin/dsh
```

如果 guest 中尚未安装 Node/npm：

```bash
sudo debugfs -R "rdump / /tmp/rootfs-tree" <原始 Alpine 镜像>
```

安装 Node/npm 应在 guest 内执行：

```sh
apk add --no-cache nodejs npm
```

已验证 Alpine 包版本：

```text
nodejs-24.22.3-r0
npm
```

### 2.3 重建 6 GiB rootfs

不要使用 `debugfs -w` 批量写入大量文件；目录项可能损坏。使用目录树重建：

```bash
truncate -s 6G /tmp/rootfs-dsh2.img
sudo mke2fs -t ext4 -d /tmp/rootfs-tree -F -q /tmp/rootfs-dsh2.img
sudo e2fsck -fn /tmp/rootfs-dsh2.img
```

若镜像被异常卸载：

```bash
sudo e2fsck -fy /tmp/rootfs-dsh2.img
```

## 3. 启动 StarryOS

必须显式传入 `--rootfs`，否则 xtask 可能把自定义镜像路径覆盖成默认 Alpine：

```bash
cd /workspace/tgoskits
cargo xtask starry qemu --arch x86_64 \
  --qemu-config /tmp/qemu-final.toml \
  --rootfs /tmp/rootfs-dsh2.img
```

宿主机验证：

```bash
node /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js --version
node /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js web --help
```

期望：

```text
0.2.2-rc.5
Usage: dsh --profile web [options]
```

## 4. 启动 Web UI

每次启动前清除可能遗留的 credentials writer lock：

```sh
export DSH_HOME=/root/.dsh
rm -f "$DSH_HOME/.credentials.yaml.lock"

node /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js \
  web --no-open --port 3080
```

冷启动可能需要约 6 分钟。启动完成后会输出：

```text
dsh web: http://127.0.0.1:3080/?token=...
```

打开该 URL 后，DSH 会把一次性 token 交换成浏览器 Cookie，并跳转到根页面。

不要把完整 token 提交到日志、截图或共享文档。

## 5. 从宿主机浏览器访问

默认监听的是 guest loopback。若宿主机浏览器需要直接访问，可让 DSH 绑定 guest 的 QEMU 地址，并配置 hostfwd：

```sh
rm -f /root/.dsh/.credentials.yaml.lock
node /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js \
  web --no-open --host 10.0.2.15 --port 3080
```

QEMU 的 netdev 配置中增加：

```toml
"-netdev", "user,id=net0,hostfwd=tcp::3080-10.0.2.15:3080",
```

然后在宿主机打开启动日志中的 advertised URL 对应地址，或使用：

```text
http://127.0.0.1:3080/
```

首次访问仍需要启动日志中的 token URL：

```text
http://127.0.0.1:3080/?token=<一次性令牌>
```

hostfwd 场景可能需要同时使用 `--trusted-host 127.0.0.1:3080` 或对应代理 authority。

## 6. 验收标准

### 6.1 CLI

```sh
node /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js --version
```

期望：`0.2.2-rc.5`。

### 6.2 Web 启动

成功标准：

1. `/tmp/dsh-web.log` 包含 `dsh web: http://.../?token=...`；
2. token URL 返回 `303`；
3. Cookie 后根页面返回 `200`；
4. 至少一个静态 JS/CSS 文件返回 `200`；
5. 日志中没有 `failed to prepare page fault`。

验证记录：

```text
exchange_status=303
exchange_location=./
set_cookie=present
index_status=200
index_bytes=41184
asset=./assets/index-Ciz7DZxv.js status=200
```

## 7. 可选的 guest 在线安装

网络可用且不介意下载时间时：

```sh
apk add --no-cache nodejs npm
npm install -g @deepseek-ai/dsh
dsh --profile web --no-open --port 3080
```

注意：

- npm 包占用约 1.3 GB；
- musl 原生模块可能需要单独处理；
- guest 联网和下载速度会显著影响首次启动；
- 离线部署是本仓库已验证的推荐方式。

## 8. 常见问题

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| `node: not found` | guest 挂载的是默认 Alpine 镜像 | 给 xtask 加 `--rootfs /tmp/rootfs-dsh2.img` |
| 启动超过 5 分钟无监听 | TCG 下大量模块冷加载较慢 | 等待 10 分钟并轮询日志，不要立即重启 |
| credentials writer lock 超时 | 持久化 lock 或异常退出残留 | 删除 `/root/.dsh/.credentials.yaml.lock` |
| 根路径直接返回 401/404 | 需要一次性 token 换 Cookie | 打开启动日志中的完整 token URL |
| 前端资源缺失 | rootfs 未注入完整 `node_modules` | 检查 `/opt/dsh/node_modules/@deepseek-ai/dsh` |
| `needs_recovery` | 镜像异常卸载 | `sudo e2fsck -fy <镜像>` |
| THP/COW warning | 已修复的反向映射窗口问题 | 确认内核包含 [COW 修复](/workspace/tgoskits/os/StarryOS/kernel/src/mm/aspace/backend/cow.rs) |
