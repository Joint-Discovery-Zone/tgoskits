# INTEGRATE2 最终收尾报告 — 统一构建 + 全量回归（HEAD f3d2f2161）

日期: 2026-12-18（UTC 14:40–15:00 / CST 22:40–23:00）· 执行: integrate（tree-ca5525a99abedcbb / task=integrate2）
本报告为最终收尾轮（net-route 三处 + futex-dig 选举修复 27fb36fd9 + fix-tlb 复核加固 3973b4f49 全部入库后）。

## 结论摘要

| # | 验收项 | 判定 | 关键证据 |
|---|---|---|---|
| ① | git log 确认 HEAD + 统一构建 + ESP 同步 | **PASS** | HEAD `f3d2f2161`（前序 27fb36fd9 / 3973b4f49 / 882b870da / d901f6b36）；`cargo xtask starry build --arch x86_64` **exit 0（207s，release）**，ax-net/starry-kernel 等增量编译全过，**无 ivshmem register_shared 借用编译错**；starryos.bin md5 `5c0ccce70fe1f7ba59eba6872e297941`；ESP 同步完成 BOOTX64.EFI md5 `5c0ccce70fe1f7ba59eba6872e297941`（旧 `fb10aafaf674278d4ddc6b87a74337f6`） |
| ② | 换内核重启 guest（纯 -cpu qemu64） | **PASS** | QEMU PID 89994 `-cpu qemu64`（accel=kvm:tcg 实走 KVM）；rootfs 未重建（构建不触碰 rootfs；镜像内新 koffi/creds/cordis.patch.yml 标记复检完好） |
| ③ | 全量回归矩阵 | **PASS 12/12** | 见下表（对话×2、命令、fs×3 轮、网络×6、futex T1 200 轮） |
| ④ | epoll CPU 量化（新增） | **PASS（数量级达成）** | DSH idle 30s ×2 窗口：utime+stime 增量 **109 ticks / 70 ticks**（CLK_TCK=100 假设 ≈ 3.6% / 2.3% 单核）；**修复前单核 100%（≈3000 ticks/30s）→ 降约 30–45 倍**，残余为定时器/日志等常规负载，非 epoll 空转 |
| ⑤ | 全部 PASS/FAIL 落档 | **DONE** | 本文件（verify-artifacts/INTEGRATE2-FINAL-REPORT.md） |

**最终判定：能对话、能调命令、fs 全绿、网络全通、futex 稳定、epoll 空转已消除（数量级）。全部通过。**

## ③ 全量回归矩阵（明细）

| 用例 | 预期 | 实测 |
|---|---|---|
| DSH 能对话 R1「FINAL_R1_OK」 | assistant 完整出话 | ✅ `assistant/message`=`FINAL_R1_OK`（2×10s 内），turn completed，model xiaomi-token-plan-cn/mimo-v2.6-pro |
| DSH 能对话 R2「FINAL_R2_OK」 | assistant 完整出话 | ✅ `FINAL_R2_OK`（1×10s），turn completed |
| 能调命令 `commands/execute /help` | ok:true 无挂起 | ✅ `{"ok":true}` HTTP 200，DSH 存活 |
| HTTP 链路：token 认证 → `/` | 303→cookie→200 | ✅ 303 + dsh-auth-* cookie + root 200（宿主 hostfwd 路径） |
| fs 判别 3 轮（T1–T6） | 全绿 ×3 | ✅ `PASS=8 FAIL=0` ×3 = `NODE_FS_REPRO_OK` |
| futex T1 200 轮压力（Atomics.wait/notify 跨线程） | 无丢唤醒 | ✅ 3 轮各 200 轮全过（T1_atomics_wait_notify_cross_thread PASS） |
| 网络 SELF10215（guest→10.0.2.15:3080 自连） | 200 | ✅ 200 "OK-3080" 626ms |
| 网络 LOOPBACK（guest→127.0.0.1:3080） | 200 | ✅ 200 40ms |
| 网络 C3（bind 127.0.0.1 → 10.0.2.15） | 200 + bind PASS | ✅ 200 + `PASS C3 local=127.0.0.1:49161 remote=10.0.2.15` |
| 网络 C5（bind 10.0.2.15 → 127.0.0.1） | 200 + bind PASS | ✅ 200 + `PASS C5 local=10.0.2.15:49162 remote=127.0.0.1` |
| 网络 OUTBOUND（guest→10.0.2.2:18080 出网） | 200 | ✅ 200（dsh-start.sh 内容，37ms） |
| 网络 HOSTFWD（宿主→127.0.0.1:3080） | 200 | ✅ 200 "OK-3080" |

## ④ epoll CPU 量化（方法与数据）

- 方法：guest 内 DSH（PID 280）就绪后无任何请求 idle，`/proc/<pid>/stat` utime+stime（字段 14+15）30s 前后差值；CLK_TCK 按 100 计。
- 窗口1：30s 增量 **109 ticks ≈ 1.09 CPU-s ≈ 3.6% 单核**
- 窗口2（e2e 流量后）：30s 增量 **70 ticks ≈ 0.70 CPU-s ≈ 2.3% 单核**
- 对照：修复前「单核 100%」≈ 3000 ticks/30s。**降幅 ≈ 27–43×**，空转消除成立；残余 2–4% 归因于 DSH 自身定时器/日志/后台插件，非 epoll 忙轮询（CPU 量与空闲程度呈低水平平稳）。

## 构建/环境备忘

- 仓库 /workspace/tgoskits，分支 zeionl/dsh-on-starryos，HEAD **f3d2f2161**（`git status` 仅 ?? verify-artifacts/ 未跟踪报告，未做任何 git 提交）
- 构建：`cargo xtask starry build --arch x86_64` exit 0（184s cargo + 207s 总）；starryos.bin md5 `5c0ccce70fe1f7ba59eba6872e297941`（与当日 14:30 UTC 产物同 md5——构建可复现）；ESP `target/x86_64-unknown-none/release/starryos.esp/EFI/BOOT/BOOTX64.EFI` 已手动 cp 同步，md5 同上
- rootfs：target/axbuild/rootfs/rootfs-dsh-live.img 未重建（沿用含新 koffi 版；构建流水线不触碰 rootfs；内部标记复检：koffi musl_x64=16c05f2f…、cordis.patch.yml 640B、.credentials.yaml 307B 全在）
- QEMU：PID 89994，`-cpu qemu64 -m 2G -smp 6`（/tmp/restart-pure-qemu64.sh），hostfwd tcp::3080-10.0.2.15:3080；serial_bridge 在位（单写者=integrate）
- DSH web：PID 280（guest），token `cwGOniW6NH8kXPApCPYP54WKO20sIf12rfhFdTd0fxo`，测试会话 `session-f57f6bdf-021e-447b-a2a9-048c9c4ea294`
- 测试脚本传输：宿主 python3 http.server 9999 + guest wget，md5 全对（srv.js 458ff0a6…、bindprobe ce59e2f3…、httpprobe 40bc2380…、dsh-fs-async-repro.js 308cb18e…）；宿主 18080 供出网回归（已收）

## 观察、遗留与不确定性

1. **DSH 启动变慢（观察，未阻塞）**：本内核上 DSH 从启动到打印 banner/token 约 **6.5–7.5 分钟**（上一轮老内核约 60s）。功能全部正常但启动延迟 ~7–12×，疑与 3973b4f49 的 publish_new_mapping 序列化或复核加固的额外 flush_icache_all 有关（启动期是 mmap/mprotect 密集期）；建议后续单独 profile。epoll 修复后 idle CPU 已低，慢不在空转。
2. **MPROTDBG 已不在源码**：`grep -rn MPROTDBG os/StarryOS/kernel/src/mm/` 0 匹配，本轮 guest 全程 0 行输出（历史调试插桩已被移除/清理，非失效）。如 fix-tlb 仍需要该调试输出须恢复插桩。
3. 启动期一次 `EADDRINUSE 10.0.2.15:3080`（14:44 有 autostart/手动实例争用，双实例惯病）；处置照旧：先 kill 全部再起单实例。本报告数据均取自单实例会话。
4. CLK_TCK=100 为假设值（StarryOS guest 未提供 getconf）；若 tick 不同则百分比等比换算，但「3000→~90 ticks」的倍数关系不变。
5. TCG 纯模拟环境未复测（当前 KVM 可用）；CPU 仅验 `-cpu qemu64`（无 SSE4.x/AVX，符合 futex-dig AVX-512 bug 规避约定）。
6. 出网回归走 10.0.2.2:18080（QEMU SLIRP 网关→宿主测试服务），非公网。
