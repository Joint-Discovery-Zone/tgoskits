# BOOT-VERIFY 报告（perf-narrow cf8f95e5a 启动时间恢复验证）

日期：2026-12-18；执行：integrate（串口单写者）；Timeline: tree-ca5525a99abedcbb / task=boot-verify
被测内核：HEAD `cf8f95e5a`（perf-narrow：取指序列化收窄至 EXECUTE 相关，region 尾部一次）

## 结论摘要

| # | 验收项 | 结果 |
|---|--------|------|
| ① | dsh-start.sh 重建+重启，新内核 md5 变化确认 | **PASS**：新 `starryos.bin` md5 `7be0e25059d209ac8aea094b03298645`（旧 5c0ccce7…），ESP `BOOTX64.EFI` md5 同值（bin=efi 同步核对通过） |
| ② | 内核 banner→DSH ready 耗时 | **部分恢复**：≈ **3.9–4.1 min**（慢版 6.5–7.5min → 4min），仍未回到旧内核 ~60s → 仍 >2min，boot 阶段时间戳见下（另立任务） |
| ③ | DSH smoke：对话 1 轮 + /help | **PASS**：prompt 出话 `BOOTVERIFY_SMOKE_OK`（turn completed）；commands/execute /help `{"ok":true}` |
| ④a | futex T1 快测 1 轮不丢唤醒 | **PASS**：T1_atomics_wait_notify_cross_thread（200 轮 futex ping）PASS；全套 `PASS=8 FAIL=0` `NODE_FS_REPRO_OK` |
| ④b | epoll CPU 30s 窗口 ≤50 ticks | **PASS**：guest 自定时 30s 窗口 utime+stime 增量 **45 ticks**（utime +10 / stime +35）≤50 |

## 启动时间线（QEMU PID 103694，纯 -cpu qemu64，KVM）

时间基准：内核 uptime（/proc/uptime 与 printk 单调时钟同源）；墙钟=宿主（CST）。

| 里程碑 | 内核 t | 墙钟 | 说明 |
|--------|--------|------|------|
| QEMU 起 | ≈ -1s | 23:32:09 | ps lstart |
| 内核 start（uptime 基准） | 0 | ≈23:32:20 | 由 273.36s@23:36:53 反推 |
| **串口最早 printk** | **7.073540** | — | `ax_gpu:128 No GPU device found` |
| DHCP acquired / router | 7.108905 / 7.109148 | — | `ax_net::service:1123/1125 eth0 10.0.2.15/… router 10.0.2.2` |
| vsock 探测 | 7.111342 | — | `ax_net:720 No vsock device found` |
| tracepoints/kmod | ~8s | — | `Initialized 13 tracepoints` / `kmod subsystem initialized`（无时间戳） |
| OpenRC 起 | ~9s | — | `OpenRC 0.63 is starting up Linux 10.0.0 (x86_64)` |
| **guest shell 就绪** | **≤13–15s** | ≤23:32:33 | `Welcome to Starry OS!`（dsh-start.sh [4/5] 探针过） |
| DSH 启动命令下发 | ~15s | ≈23:32:35 | dsh-start.sh [5/5] |
| **DSH token（=ready）** | **≈234–244s** | ≈23:36:14–24 | 轮询 10s 粒度窗口内首次可见 |
| 参考读数 | 273.36s | 23:36:53 | `cat /proc/uptime` |

派生：
- **内核 banner→DSH ready ≈ 234–244s（≈3.9–4.1min）**（banner 取 uptime≈0；旧内核 ~60s，慢版 6.5–7.5min）
- **boot 阶段（内核+OpenRC+shell）≈ 13–15s，完全正常**；对比旧内核同段 printk t=10.86s（ax_gpu/DHCP），cf8f95e5a 为 t=7.07s —— **内核侧初始化反而更快 3.8s**（序列化收窄生效）
- **慢的全部在 DSH/node 启动段 ≈ 220–230s**（占 95%）

## boot 阶段串口时间戳（lead 要的截取，>2min 分支）

`/tmp/serial_out.log`（本轮，桥接 4s 挂载后最早输出起）：

```
=== serial bridge attached ===
[  7.073540 0:4294967296 ax_gpu:128] No GPU device found
[  7.108905 0:4294967307 ax_net::service:1123] eth0: DHCP acquired address 10.0.2.15/…
[  7.109148 0:4294967307 ax_net::service:1125] eth0: DHCP router 10.0.2.2
[  7.111342 0:4294967296 ax_net:720] No vsock device found!
Initialized 13 tracepoints
kmod subsystem initialized
   OpenRC 0.63 is starting up Linux 10.0.0 (x86_64)
 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * Caching service dependencies ... [ ok ]
 * Preparing Starry runtime ... [ ok ]
 * Starting local ... [ ok ]
Welcome to Starry OS!
root@starry:~#
```

**判读**：boot 段时间戳连续无空洞（7.07→7.11→OpenRC→shell，秒级完成）。**不存在逐页树走查/invlpg 造成的 boot 段放大**；慢启动定界在 node/DSH userspace 启动段（加载模块/JIT/大量 mmap+缺页期间）。旁证（慢版 5c0ccce7 上的采样）：DSH 启动期 utime+stime 慢涨 ≈8% 单核——**并非 CPU 烧满**，更像 syscall/缺页路径上的每事件固定成本或等待放大，建议另立任务在 node 启动段做 strace/perf 级分段（mmap/munmap/缺页次数 × 单次成本），并对比 3973b4f49（publish_new_mapping 全量序列化）与 cf8f95e5a（收窄）之差。

## 其他记录

- DSH token（本轮，浏览器直开可用）：`5iMH34eku-Wio5U7kZGFocQGboo1FHhfi-96SYTYp8w`（http://127.0.0.1:3080/?token=…）
- smoke 会话：`session-e29b29c6-cc4a-4bf3-8bf6-2148e0ca2adf`；selectModel 路由返回 "not found"（无碍：agent-default-model patch 使新会话默认即 xiaomi-token-plan-cn/mimo-v2.6-pro，prompt 直接成功）
- api/session/create 返回形态备忘：`result.value.sessionId`（非 result.sessionId）
- futex 快测经 /tmp/repro.js（md5 308cb18ebce8bca3b4105a3b1826d8dc）；epoll 测量对象 DSH node PID 207
- 本轮构建增量、全量约 3.5min；dsh-start.sh 一键全流程 ~5.5min（含 build）内出 token URL
