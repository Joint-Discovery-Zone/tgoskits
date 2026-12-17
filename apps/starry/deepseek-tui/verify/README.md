# dsh-fs 问题：`fs.promises.readFile` 永久阻塞 —— 验证与集成指南

任务：修复 StarryOS 上 DSH `fs.promises.readFile` 永久阻塞（曾用 `readFileSync` 绕过，根因未修）。

## 根因结论（静态分析 + 历史调试记录 + 集成构建实测，已定案）

阻塞**不在** fs/文件系统层：同一进程内 `fs.readFileSync` 读同一文件 62ms 成功
（`docs/tests/dsh-on-starryos-debug-blocker.md`，commit `1ebb6eb92^` 的版本），且
`ax_task_io` 的同步读路径（`pthread_cond_wait` 带 EINTR 重试循环 + deadline/明文
超时兜底）本身完好。

根因是 **libuv fs 线程池的跨线程唤醒丢失**（`uv_queue_work` 的 handoff），
机制上由内核 COW/TLB shootdown 序列化缺陷（内存可见性）触发：

- `post()` 已返回（主线程回到事件循环并空转，见调试记录「主线程 5s 墙钟耗 11.8s
  CPU」），work 已入队、`pthread_cond_signal` 已发出；
- 4 个 libuv-worker 全部 S 状态、始终未执行任务（调试记录「线程池空闲」）；
- 因此唯一自洽解释：`pthread_cond_signal` 的唤醒丢失（等价于「任务没投递进去」）。

musl condvar 的唤醒协议（`/tmp/cond_wait.c`，musl 1.2.5）：waiter 在**自己栈上的
`node.barrier` 字**上 `futex(FUTEX_WAIT|PRIVATE)`（期望值 2），signaller 侧
`unlock(&first->barrier)` = `a_swap(l, 0)` 后 `futex(FUTEX_WAKE|PRIVATE, 1)`。若两侧
对该栈页的**跨 CPU 内存可见性**不一致（signaller 的写落在陈旧视图、waiter 重读到
陈旧 2 再次入睡），唤醒被消费且**永久丢失**——与已知内核 COW/TLB shootdown
序列化缺陷（`prepare_cow_fault` 的 `Transparent(PageOrder(9))` descriptor 交叠、
fork 栈损坏、THP+COW 红线告警）同源：libuv 线程池 worker 是**首次**
`uv_queue_work`（= 首次 `fs.promises` 调用）时惰性创建的，其栈页是刚 COW 的私有页。
内核 futex/park/placement 层静态审查未发现第二个独立缺陷（wake 侧 sticky 值 +
唤醒队列代际校验 + `publish_blocked_from_parking` 原子握手均正确；`check_access`
是地址类型无关的纯 VA 范围检查）。

**实测定案（fix-tlb，集成构建 `f1a16a1a6c0cb4cbb3665bada957a073`，TCG guest）**：
v2 全套 4/4 次 `PASS=8 FAIL=0`（NODE_FS_REPRO_OK），含 T1 v2 —— 即：

- T3 fs.promises.readFile、T5 zlib 线程池、T2 postMessage、T4a/T4b/T6 全绿 →
  原症状随内核修复消失，因果链（内存可见性 → cond 唤醒丢失 → readFile 永久阻塞）
  成立；
- T1（裸 futex，MAP_SHARED 字）v2 全绿 → **无独立内核 futex 唤醒缺陷**，v1 的
  「lost futex wake at round 11/33/36」是测试协议竞态假阳性（见下）。

注意：该集成构建为叠加改动（fix-tlb 的 cache.rs:369/425 + paging.rs:120 取指
序列化 + 他人新增 `flush_icache_all_cpus()` 等），转绿归因到集成构建整体，未做
单一补钉归因。

另一假说（事件完成回路 eventfd/epoll 丢失）被排除：主线程持续空转说明事件循环
不断被唤醒，任何 uv_async 完成都会被投递。

遗留异常：主线程在 epoll 中 100% 空转（不阻塞服务，成因待查，疑为
ax-net `blocked poll` 后 IRQ 重挂问题的另一面，commit `19b56e5a2` 附近）。

## 复现/验证脚本（纯 Node，无需 C 工具链，无需改内核）

`dsh-fs-async-repro.js` —— 6 个带 watchdog 的判别测试，把两条 handoff 拆开：

| 测试 | 覆盖 | 含义 |
|---|---|---|
| T1 Atomics.wait/notify 跨 worker（200 轮） | 裸 futex FUTEX_WAIT/WAKE（MAP_SHARED 字，无 musl cond、无 COW 栈页） | 内核 futex 唤醒本身 |
| T2 worker postMessage 往返（20 轮） | uv_async/eventfd + epoll 完成回路 | 假说 C |
| T3 `fs.promises.readFile` + watchdog | 原症状（线程池 handoff + 完成） | DSH serveStatic |
| T4 `fs.promises.stat` / `writeFile` | 线程池无大块读 IO | |
| T5 `zlib.deflate` 异步（64KB） | 线程池但 worker 内无 fs 系统调用 | handoff vs fs |
| T6 `fs.readFileSync` | 基线，必须恒过 | |

**T1 协议 v2 说明**：v1 的 ack 协议（ack 后 `store 0` 再重新 wait）与下一
round 的「`store 1` + notify」竞态——重新 arm 的旧值可能覆盖新值并烧掉 notify，
在健康内核上伪造「lost futex wake」（v1 实测 3/3 FAIL 即此假阳性）。v2 改为单调
seq-counter 协议（wait 期望值 = 最后观测 seq，入 wait 窗口内的写让
`Atomics.wait` 立即返回 `not-equal`，与 musl cond 的 `seq` 同款手法）：v2 的
round FAIL 才是真·内核侧丢唤醒（worker 的 5s wait 超时故意长于 2s round 预算，
避免静默自愈掩盖丢唤醒）。**v2 实测 PASS ×4，无丢唤醒。**

判定矩阵（已全部走完）：

- **T1（v2）失败** → 内核 futex 唤醒路径坏 → 实测未出现，排除。
- **T1 过 + T3/T5 失败** → cond 栈字/私有页可见性 → COW/TLB 缺陷（fix-tlb 域）。
  **修复前成立、修复后转绿 —— 即本问题的最终判定。**
- **T2 失败** → eventfd/epoll 完成回路坏 → 实测未出现，排除。
- 全过 → 问题已随内核修复消失。

## 集成阶段验证步骤（本智能体未跑内核构建/QEMU；T1-T6 已由 fix-tlb 代跑）

1. ~~跑 dsh-fs-async-repro.js 判别~~ ✅ 已完成（fix-tlb，集成构建 f1a16a1a…，
   4/4 全绿）。新内核构建可回归复跑：把本目录脚本放进 guest，
   `node dsh-fs-async-repro.js`，期望 `NODE_FS_REPRO_OK`。
2. 端到端（待集成阶段补，唯一遗留验证项）：启动 `nohup node
   /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js web --no-open
   --host 10.0.2.15 --port 3080`，host 侧 `curl -i localhost:3080/?token=...`
   应 303，`/`、`/favicon.svg` 应 200（原症状：永久挂起；对照 `GET /nonexistent`
   应 404）。
3. （可选压力）`FS_REPRO_TIMEOUT_MS=3000 node dsh-fs-async-repro.js` 多轮连跑。

串口使用注意：/tmp/serial_in 是共享资源，多 agent 同时推批会互相踩日志
（fix-tlb 实测批外出现过来源不明的 `ROUND_END_1_EXIT=0` 第 4 次运行），推批前
先互相知会。

## 备用 JS 层缓解（已不需要）

把 `dsh-host-frontend-static/lib/index.js` 的两处 `await readFile(...)` 换成
`fs.readFileSync(...)`（历史已验证有效，见 `git show 1ebb6eb92^:docs/tests/
dsh-on-starryos-debug-blocker.md` §3）。内核修复已实测生效，此缓解仅作回退备用。
