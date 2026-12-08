# DSH on StarryOS：调试记录与当前卡点

> 记录日期：2026-12-06 ~ 2026-12-07
> 目标：让官方 DeepSeek Harness（DSH）`0.2.2-rc.5` 在 StarryOS x86_64 上正常提供 Web UI
> 状态：**已定位两个独立根因，其中一个已绕过，另一个是内核 bug 待修**

---

## 1. 一句话总结

DSH 的 Web UI 在 StarryOS 上**能启动、能监听、能完成 token 交换**，但**静态资源（首页 HTML / JS / CSS）请求永久挂起**。

经过逐层二分定位，确认是**两个独立问题叠加**：

| # | 问题 | 层级 | 状态 |
| --- | --- | --- | --- |
| 1 | `fs.promises.readFile` 在 DSH 进程中永久阻塞 | Node/libuv 线程池 | ✅ 已绕过（改 `readFileSync`） |
| 2 | 发往本机非 loopback 地址（`10.0.2.15`）的 TCP 连接无法建立 | **StarryOS 内核路由** | ❌ **未修复，当前卡点** |

---

## 2. 问题 1：`fs.promises.readFile` 永久阻塞（已绕过）

### 2.1 现象

DSH 启动后：

- `GET /?token=...` → **303**，正常返回 Cookie ✅
- `GET /` → **永久超时**，无任何响应 ❌
- `GET /favicon.svg` → **永久超时** ❌
- `GET /api`、`GET /connect` → **401**，正常 ✅
- `GET /nonexistent` → **404**，正常 ✅

规律：**凡是需要读文件的请求都挂起，不读文件的都正常。**

### 2.2 定位过程

在 `dsh-host-webserver` 和 `dsh-host-frontend-static` 中插入同步日志（`fs.writeSync(2, ...)`，避免 `console.error` 缓冲）：

```text
[DBG] handle path=/favicon.svg type=object
[DBG] serveResource before resource()
[DBG] serveStatic target=.../dist/favicon.svg
[DBG] serveStatic before readFile
        ← 卡死在这里，after readFile 永不打印
```

同时观察到：

- DSH 主线程状态 `R (running)`，5 秒墙钟消耗约 11.8 秒 CPU → **event loop 空转**
- 4 个 `libuv-worker` 线程全部 `S (sleeping)` → **线程池空闲，没有卡住**
- 在 DSH 进程内用 `fs.readFileSync` 读同一文件 → **62ms 成功**

### 2.3 结论

`fs.promises.readFile` 的完成回调没有回到主线程，主线程在 epoll 中空转。线程池空闲说明任务根本没投递进去，或完成通知丢失。

### 2.4 绕过方案（已验证有效）

把 `dsh-host-frontend-static/lib/index.js` 中的异步读改为同步读：

```js
// 原
body = renderIndex(await readFile(distIndex, "utf8"));
body = await readFile(target);

// 改
body = renderIndex(fs.readFileSync(distIndex, "utf8"));
body = fs.readFileSync(target);
```

改完后（guest 内测试）：

```text
cookie true
root    { st: 200, n: 41184 }     ← 首页 HTML
favicon { st: 200, n: 3634 }      ← SVG
js      { st: 200, n: 1065941 }   ← 前端 JS
css     { st: 200, n: 92250 }     ← 前端 CSS
```

**全部 200，DSH Web UI 在 guest 内完全可用。**

> 注：这是绕过，不是修复。根因在 Node/libuv 与 StarryOS 的 fs 异步路径交互，需要单独排查。

---

## 3. 问题 2：本机非 loopback 地址 TCP 不通（当前卡点）

### 3.1 现象

问题 1 绕过之后，guest 内一切正常，但**宿主机浏览器访问不到**。

逐层验证：

| 测试 | 结果 |
| --- | --- |
| guest 内 `127.0.0.1:3080` | ✅ 200 |
| guest 内 `10.0.2.15:3080` | ❌ **超时** |
| guest 内 `10.0.2.2:80`（网关） | ✅ `ECONNREFUSED`（说明外部 TCP 正常） |
| 宿主机 `127.0.0.1:3080`（hostfwd → 10.0.2.15） | ❌ 连接被重置 |
| 宿主机 `127.0.0.1:3080`（hostfwd → 127.0.0.1） | ❌ 连接被重置 |

**关键结论：guest 访问自己的 `10.0.2.15` 就超时，与宿主机无关。**

### 3.2 最小复现

在 guest 内起一个最小 HTTP 服务：

```js
// 监听 127.0.0.1:3092 → 200 OK ✅
// 监听 0.0.0.0:3093，通过 10.0.2.15 访问 → 超时 ❌
```

排除了 DSH 代码、compression 中间件、`ReadableStream`、`createHash`、`fs.watch`、`readFile` 本身等因素——**最小 Node HTTP 服务同样复现**。

### 3.3 根因定位（内核）

网络配置正常：

```text
2: eth0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500
    inet 10.0.2.15/24 brd 10.0.2.255 scope global dynamic eth0
default via 10.0.2.2 dev eth0 src 10.0.2.15 metric 100
```

问题在 `net/ax-net/src/router.rs` 的 `dispatch_unicast_packet()`：

```rust
let route = {
    let routes = table.read();
    let Some(route) = routes.select_route_for_source(&dst_addr, &src_addr) else {
        debug!("No route found for source {} destination {}", src_addr, dst_addr);
        return DispatchOutcome::Consumed(false);   // ← 包被丢弃
    };
    route
};
```

而 `select_route_for_source()` 要求 **`rule.src == source`**：

```rust
pub fn select_route_for_source(&self, dst: &IpAddress, source: &IpAddress)
    -> Option<RouteDecision> {
    self.rules
        .iter()
        .find(|rule| rule.filter.contains_addr(dst) && &rule.src == source)
        ...
}
```

再看路由表初始化 `net/ax-net/src/lib.rs` 的 `register_loopback()`：

```rust
let lo_ip = Ipv4Cidr::new(Ipv4Address::new(127, 0, 0, 1), 8);
router.add_rule(Rule::new(
    lo_ip.into(),          // dst = 127.0.0.0/8
    None,
    lo_dev,
    lo_id,
    lo_ip.address().into(), // src = 127.0.0.1
    0,
));
```

**只有 `127.0.0.0/8` 一条 loopback 路由，没有为 eth0 的地址（`10.0.2.15`）添加本地路由。**

于是访问 `10.0.2.15` 时：

- `src = 10.0.2.15`，`dst = 10.0.2.15`
- 路由表里没有 `dst=10.0.2.15 && src=10.0.2.15` 的规则
- `select_route_for_source` 返回 `None` → 包被丢弃 → 连接超时

### 3.4 Linux 的对照行为

Linux 为每个接口地址自动添加一条 `local` 路由：

```text
local 10.0.2.15 dev eth0 proto kernel scope host src 10.0.2.15
```

所以 Linux 上访问自己的 IP 会走 loopback，正常连通。**StarryOS 缺少这条规则。**

### 3.5 修复方向（未实施）

在接口地址配置时（`net/ax-net/src/service.rs` 的 `commit_network_state()` / `ipv4_rules()` 路径），为每个接口地址补一条本地路由：

```text
dst = <addr>/32, src = <addr>, dev = LOOPBACK
```

这样 `dispatch_unicast_packet` 会把发往本机地址的包注入 loopback RX，与 Linux 行为一致。

需要同时处理：

- 静态地址配置（`add_static_ipv4`）
- DHCP 获取地址（`DhcpEvent::Configured`）
- 地址删除时清理对应本地路由（`remove_static_ipv4` / `DhcpEvent::Deconfigured`）
- SoftAP 重配置（`reconfigure_as_ap`）

---

## 4. 为什么花了这么久

1. **串口是唯一通道**：QEMU 用 `-nographic`，所有调试都靠串口 FIFO 桥接，每次命令往返 10~30 秒，且多次遇到连接队列占满（`EAGAIN`）、续行卡死、输入被吞等问题。
2. **DSH 冷启动约 5~6 分钟**：每次改代码验证都要等一轮完整启动。
3. **问题 1 的假象**：`/api`、`/connect`、`/nonexistent` 都正常，只有读文件的请求挂起，很容易误判为"服务没起来"。
4. **问题 2 的假象**：宿主机连接被重置，看起来像 hostfwd 配置问题，实际是 guest 内部路由问题。
5. **两个问题叠加**：修好问题 1 才暴露出问题 2，修问题 2 时又反复被问题 1 的残留进程干扰（`EADDRINUSE`）。

---

## 5. 当前环境状态

| 项 | 状态 |
| --- | --- |
| QEMU | 已停止 |
| 串口桥接 | 已停止 |
| 端口 4444 / 3080 | 已释放 |
| rootfs 镜像 | `/tmp/rootfs-dsh-live.img`（6 GiB，含 DSH + 同步读补丁） |
| QEMU 配置 | `/tmp/qemu-dsh-6core-lo.toml`（6 核，hostfwd → 127.0.0.1） |
| 内核源码 | 未修改（问题 2 的修复尚未实施） |

### 已应用的 guest 内补丁（仅 rootfs 内，未入库）

- `dsh-host-frontend-static/lib/index.js`：`readFile` → `readFileSync`
- `dsh-host-webserver/lib/index.js`：调试日志（可回滚，备份在 `/tmp/ws-backup.js`）

---

## 6. 下一步

1. **修复内核本地路由**（问题 2）：在接口地址配置路径补 `<addr>/32 → loopback` 规则。
2. 重新构建内核，验证 guest 内 `10.0.2.15:3080` 可访问。
3. 宿主机通过 hostfwd 访问，完成浏览器端验收。
4. 回头排查问题 1 的根因（libuv 异步 fs 在 StarryOS 上的完成通知丢失）。
5. 把两个修复整理成正式 patch，更新文档与 issue。

---

## 7. 复现命令

```bash
# 启动（6 核，hostfwd 指向 guest 网卡地址）
cd /workspace/tgoskits
cargo xtask starry qemu --arch x86_64 \
  --qemu-config /tmp/qemu-dsh-6core-lo.toml \
  --rootfs /tmp/rootfs-dsh-live.img

# guest 内
export DSH_HOME=/root/.dsh
rm -f "$DSH_HOME/.credentials.yaml.lock"
node /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js \
  web --no-open --host 127.0.0.1 --port 3080
```

验证 guest 内本机地址连通性（当前会超时）：

```sh
node -e '
const net=require("net");
const s=net.connect(3080,"10.0.2.15",()=>{console.log("OK");s.destroy();});
s.on("error",e=>console.log("ERR",e.message));
s.setTimeout(8000,()=>{s.destroy();console.log("TIMEOUT");});
'
```
