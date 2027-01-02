# PARKGEN-REAP-ANALYSIS —「park_generation 异步轮/后台风暴无人收割」定罪分析

- 树：tree-eef2e439d2f4c843（启动速度全量检查 → mm-ab 组）
- 分析员：storm-reap（纯静态，未改任何源码/日志）
- 仓库：/workspace/tgoskits @ zeionl/dsh-on-starryos
- DWARF 参照：bin md5 353007461f21（**快照标签，随构建漂移**：当前 bin 已推进为 2108ce4781e7；本报告 DWARF 布局数值系 353007461f21 快照实测，跨构建引用需重取 DWARF 核对），WAKESTATE-LAYOUT-AUDIT.md §2.5（ThreadCore=896B，park_generation@336(0x150)、park_sequence@344、ordinary_park_generation@360、wake_batch_next(AtomicPtr)@392、wake_cpu_hint@880、execution_reclaimed@888）

---

## 0. 判定（TL;DR）

**主线候选判定：部分可行。**

- 「**无人**收割」字面形态**排除**：generation 无无限增长、wake batch 无跨边界攒批、退役链有唯一活消费者（ax-task-reaper），全程无丢失唤醒/丢批路径。
- 「**收割不及时**」成立，且有两个机制性缝隙 + 一个放大器：
  1. **reaper 吞吐天花板**：延迟工作服务每轮每类只消费 1 件，Retry 型 scheduler-tick 工作自续成风暴时，backlog 只能按「1 件/类/轮」节奏排空；
  2. **Unavailable 唤醒 requeue 缝隙**：notify_one 选中的 waiter 若 `select_wake_target` 失败会被 requeue 等下一次 notify，若那是最后一次通知则睡到超时；
  3. **idle no-WFI 自旋放大器**：`prepare_idle_wait` 四条件任一粘滞即不 hlt 空转烧满宿主核（qemu64 单核），挤压 QEMU 计时/IO 线程，把「等待收割」的墙钟时间成倍放大（与 TCG 6.5x 减速同向）。

storm_delta 相关性翻转可由此完整解释：洪水在场=高活动=doorbell 高频唤醒 reaper + CPU 活跃 → 收割及时（快，42-74）；洪水消失=低活动=reaper 长睡、Retry 风暴按 1 件/轮 推进、idle 可能自旋烧核 → 「无人收割模式」的观感（慢，543-634）。

---

## 1. 任务①：park_generation / ordinary_park_generation / park_sequence 全量读写点与闭环

### 1.1 字段定义

| 字段 | 定义 | DWARF 偏移 |
|---|---|---|
| `park_generation: AtomicU64` | components/ax-task/src/thread/handle/mod.rs:501（初始化 :577） | @336 (0x150) |
| `park_sequence: AtomicU64` | components/ax-task/src/thread/handle/mod.rs:502（初始化 :578） | @344 |
| `ordinary_park_generation: AtomicU64` | components/ax-task/src/thread/handle/mod.rs:504（初始化 :580） | @360 |

### 1.2 写点全表（全部收敛于 wake_state.rs 一处自增 + 一处快照）

| 写点 | 语义 |
|---|---|
| wake_state.rs:117-132 `next_park_generation()` | **generation 唯一产生器**：读 `park_sequence`(:118) → `compare_exchange_weak`(:123) 自增游标 → 成功后 `park_generation.store(next, Release)`(:130) 与 `ordinary_park_generation.store(next, Release)`(:132)。`park_sequence` 的唯一写点就是 :123 的 CAS。 |
| wake_state.rs:43-44 | 快照同步：`park_generation.store(ordinary_park_generation.load(Acquire))` —— 把 ordinary 值回填当前 generation。 |

除以上两处外全库无其他写点（已 grep 全库复核）。**generation 是单调计数令牌，不是累积容器**——没有链表/Vec/批结构以 generation 为键攒数据。

### 1.3 读点全表（全部是「令牌比对」）

| 读点 | 语义 |
|---|---|
| wake_state.rs:54-55 `ordinary_park_generation()`、:141-142 `park_generation()` | 读取器 |
| components/ax-task/src/thread/park.rs:54 | **产生侧**：prepare park 时 `core.next_park_generation()?` 取新代际，装入 ParkTicket（park.rs:27-45 `ParkTicket{park_generation}`） |
| park.rs:84、park_exit/park_run_queue.rs:64、park_exit/park_commit.rs:100、dispatch/wake/request.rs:63 | stale 检查：`core.park_generation() != token.generation()` → 旧唤醒/旧提交按 StaleThreadId 丢弃 |
| dispatch/wake/request.rs:173、:209 | **唤醒侧收割**：wait-claim / wake 请求比对 `claim.park_generation()` 与 `ordinary_park_generation()`，不等=过期代际，唤醒不打到新 park |
| cpu/local/owner_deadline.rs:412-418 | **硬超时收割**：`thread.complete_sleep_timer(token.generation()) && thread.ordinary_park_generation() == park_generation` 才置 ready |
| task_system/deadline/soft_timer.rs:91、deadline/expiry.rs:20 | **软超时收割**：`kind.park_generation() == Some(handle.core.ordinary_park_generation())` 过滤后才给 wake handle |
| sync/wait_queue.rs:571-573、:605-608 | Waiter 注册携带 generation（`Waiter::new(thread, park.generation(), park.wake_handle())`，wait_queue.rs:393） |
| time/queue/node.rs:201-217 | `TaskDeadlineKind::ParkTimeout { park_generation }` —— 超时事件随身带代际 |

### 1.4 闭环：谁产生、谁收割、收割不及时会怎样

```
产生：  park.rs:54 prepare_park → wake_state.rs:117 next_park_generation（park_sequence CAS +1）
        → 令牌 (generation, wake_handle) 三路分发：
          ① ParkTicket（park.rs:27）         → 唤醒/超时二选一裁决
          ② Waiter（wait_queue.rs:393）      → 等待队列注册
          ③ ParkTimeout{g}（node.rs:201）    → 超时定时器
收割：  A. 唤醒路径：request.rs:63/173/209 比对 generation → 命中则 wake（WaitWakeClaim 状态机 Queued→Selected→Delivered）
        B. 超时路径：硬=owner_deadline.rs:418、软=soft_timer.rs:91/expiry.rs:20 比对 generation → 命中则 wake
        C. stale 路径：park.rs:84 / park_run_queue.rs:64 / park_commit.rs:100 比对不等 → 丢弃（防旧唤醒打新 park）
失效：  generation 单调递增 ⇒ 任何旧令牌（唤醒或超时）天然过期，比对失败即作废——**无「无限增长」**，
        增长的只是计数器数值本身，不携带任何待回收载荷。
```

**收割不及时会怎样**：唤醒/超时令牌比对本身是即时的；真正排队的是**唤醒后的派发与回收工作**（scheduler-tick Retry、exit 回调、coroutine/地址空间回收、退役链），它们进 deferred work 队列等 reaper 消费——见 §2.3。堆积的表现就是「低活动慢启动」：线程挂在 Blocked、回收不推进、内存与调度债滞留。

---

## 2. 任务②：wake_batch_next 与 wake_state 状态机——「攒批只在 park/wake 边界排空」是否存在

### 2.1 wake_batch_next（@392 AtomicPtr）的定位

退役链指针（exited execution 退役链），与 `execution_reclaimed`(@888) 配对：退出线程把执行体挂入退役链，**唯一消费者是 reaper**（`reclaim_exited_execution → reap_unreferenced_exited_inner`）。链上节点只增不丢，排空节奏= reaper 服务节奏。

### 2.2 wake batch 排空纪律（已逐路径核对：无跨调用攒批）

`ThreadWakeBatch` 是**栈局部**批，产生者在**同一函数尾部立即 `wake_all()`**：

- futex wake（components/ax-task/src/futex.rs:713-726）、requeue_to(:1291-1357)、wake_op(:1365-1443)：锁内 collect → 锁外 wake_batch → 尾部排空；
- **逐条查过所有 `?`/提前 return：所有 fallible 点（`condition()?`、FutexAccessError）都在任何 `push` 之前**，push 之后无任何可失败路径——不存在「批被丢弃丢唤醒」；
- posix_timer.rs:498 `batch.push(outcome)` 同型；
- 测试佐证 futex.rs:1878-1897（coalesced_scheduler_wake_still_counts_each_selected_wait）：两批各自 push 同 handle、各自 wake_all、各计 1。

**结论：「风暴攒下的 wake batch 只在下一次 park/wake 边界才排空」的机制形态不存在。** 排空永远在产生者函数尾部。Drop 丢唤醒仅剩防御性兜底（panic 展开路径）。

### 2.3 真正攒批的两个结构（都有消费者，但消费有节奏）

1. **deferred task work 队列**（components/ax-task/src/sched/system/task_system/deferred_work.rs:124-200 `service_deferred_task_work`）：
   - 6 类 round-robin（游标 `task_work_class_cursor` **持久轮转**）：Cancellation / Deadline(`dispatch_deadline_overruns_inner(1)`) / SchedulerTick(`dispatch_scheduler_tick_work_inner(1)`) / Exit / Reap / Reclaim（coroutine 与地址空间交替）；**每类每轮限额 1 件**，批总限 min(limit,64)，`classes_without_progress<6` 停。
   - **Retry 自续风暴**（deferred_work.rs:202-256）：`claim.invoke()` 返回 `SchedulerTickWorkDisposition::Retry` → `core.retry_scheduler_tick_work(&claim)` 成功则 `publish_claimed_scheduler_tick_work` 重新入队（deferred_work.rs:44-74，Arc 强计数进 `deferred_scheduler_ticks` inbox + `task_work.publish()`）——**回调整 Retry 即自续，吞吐被压到 1 件/类/轮**。
   - 消费者唯一：ax-task-reaper（components/ax-task/src/runtime/service/reclaim.rs:71-83 `start_deferred_task_work_service`，注释「The service is the only consumer of deferred Deadline, exit, and destruction work」）。
   - reaper 循环（reclaim.rs:88-154）：`claim_pending → service_task_work_pass(limit=64) → claim_pending 复查`；action：批饱和或仍有 pending→`yield_current_cpu`（自旋让出）；否则 `waiter.wait(doorbell.event())` 睡等。`ThreadBusy`→`reassert_pending()`+Yield。
   - TaskWorkDoorbell（runtime/delivery/work.rs）审计：**无丢失唤醒**（publish 递增 published_epoch + `event.notify()` 粘滞；claim=CAS claimed←published；`reassert_pending` 只前移 Epoch 不 notify，但仅在 reaper 自己 ThreadBusy 时调用，随后 Yield 循环兜底——只是浪费 CPU，不是丢失）。
2. **soft-expiry 批**（cpu/remote/deadline.rs:291 `expired_buffer: Vec<ExpiredTaskDeadline>`，容量= batch_limit(:317)）：
   - 写入：`promote_due_task_deadlines_in_base`（owner_deadline.rs:367-377，`queue.expire_soft(request, output)`，request 受 `budget.min(batch_limit).min(available)` 限）；
   - 消费者 ①：ktimer worker `claim_next_buffered_expiration`（deadline.rs:357-370）→ `complete_task_timer_execution`（soft_timer.rs:63-92，generation 过滤后给 wake）；
   - 消费者 ②：**park commit 自带兜底**（park_exit/park_commit.rs:50-56）：本次 park 自己的注册若 `may_enter_soft_expiry_buffer()`（time/queue/node.rs:285）则 `take_buffered_expiration(registration)` 直取自身超时 → `service_expired_park_deadline(event)`（owner_deadline.rs:481-483 注释：「Park commit uses this to resolve its own timeout without running an unrelated soft-timer batch inside the rq transition」）；
   - 消费者 ③：park 取消 `cancel_expired_task_deadline`（deadline.rs:386-400）摘除自身事件。
   - 溢出的到期项留在队列由 `batch.pending()` 驱动后续 pass。**有界 + 三重兜底，无泄漏**。

### 2.4 Unavailable 唤醒 requeue 缝隙（唯一「通知可能没人接手」的路径）

sync/wait_queue.rs:328-332〔行号快照，随 WIP 漂移：现 324-328，requeue_after_unavailable 调用 @ :326〕：`WaitWakeDelivery::Unavailable` → `claim.cancel_selected()`（dispatch/wake/request.rs:185-191）+ `waiters[index].requeue_after_unavailable()` → waiter 回 Queued 等**下一次** notify。若该次 `notify_one` 是最后一次通知（条件已被消费、不再有事件），requeue 的 waiter 睡到 deadline；无 deadline 者长睡。触发条件：`select_wake_target` 返回 None（无可用目标 CPU——单核 + CPU 下线/迁移竞态窗口）。量级小、有 `arm_deadline` 的调用方有兜底，但这是闭环中**唯一**「产生完成、收割悬空」的真实缝隙。

---

## 3. 任务③：idle 路径 WFI/hlt 语义——不是缺 hlt，而是「may_wait=false 自旋」

- **hlt 指令存在**：components/axcpu/src/arch/x86_64/asm.rs:149 `asm!("hlt")`、:155-160 `sti; hlt`（注释「a pending wake cannot be consumed between enabling IRQs and HLT」）、:165 `pub fn halt()`。
- idle 循环（os/arceos/modules/axruntime/src/thread/bootstrap.rs:158-183 `run_idle()`）：loop { `schedule_current_cpu()`; `idle_current_cpu_once()` }。
- `idle_current_cpu_once`（components/ax-task/src/runtime/cpu.rs:97-122）：PreemptScope 内 `let may_wait = cpu.prepare_idle_wait();` **仅 `may_wait==true` 才 `wait_for_interrupt()`（sti;hlt）**，否则立即返回 → 下一轮再 schedule → **空转烧核**。
- `prepare_idle_wait`（components/ax-task/src/sched/system/cpu/remote/scheduler.rs:570-585）：`fetch_or(REQUEST_IDLE_POLLING)` 后评估**四个条件**（注释「Dev-only (mm-ab): evaluate every condition so idle-spin reasons are attributable」——mm-ab 组已加归因遥测）：`req`（REQUEST_REASON_MASK≠0）、`resched`（needs_reschedule）、`remote`（has_remote_work）、`queued`（queued_summary≠0）；`may_wait = !req && !resched && !remote && !queued`；`finish_idle_wait`(:587-596) 清 POLLING + SeqCst fence。
- 遥测：runtime/idle_telemetry.rs 记 iters/may_wait/wfi/wfi_avg_cyc/blocked(req,resched,remote,queue) 计数（「Not for commit」）。

**结论**：烧核的形态是「四条件之一粘滞 → no-WFI 自旋」，不是缺 hlt。qemu64 单核下自旋烧满宿主核 → QEMU 计时线程/IO 线程被挤压 → TCG 内时钟与 IO 墙钟变慢 → **把「等待收割」的墙钟时间成倍放大**（idle-halt 优化候选与 6.5x 减速同向）。粘滞项归因可直接读 mm-ab 的 idle_spin_blocked_* 计数。

---

## 4. 任务④：最小修复方案（只写方案，未动码）

| # | 方案 | 预期收益 | 风险 |
|---|---|---|---|
| 1 | **收割点前移/加吞吐**：`service_deferred_task_work`（deferred_work.rs:124-200）把 Deadline 与 SchedulerTick 类限额从每轮 1 提到小批（如 `min(remaining, 8)`，仍按类内序消费）；或对 Retry 自续风暴（deferred_work.rs:202-256）单次 claim 多件 | 风暴 backlog 排空时间 ∝N → ∝N/8；低活动段 reaper 醒一次多吃一批，直接针对「收割不及时」 | Deadline 回调顺序语义：类内谓词已保证次序，批量仍按序消费即可保住；需复核 exit 回调依赖次序（类间 round-robin 游标不变即安全） |
| 2 | **Retry 风暴退避**：SchedulerTick Retry 项改为「自续前先让出并标记 pending，由 reaper 下轮批量取」，避免 1 件/轮 空转循环 | 降低 Retry 风暴期 reaper yield 自旋占比 | Retry 语义是刻意的（RT 抢占决策一致性）；退避会拉长单件处理延迟，需确认无 deadline 隐含约束 |
| 3 | **idle hlt（实际是「消粘滞 + 自旋退避」）**：先用 mm-ab 的 idle_spin_blocked_{req,resched,remote,queue} 定位粘滞项；对 `queued≠0 但不可选`/`remote 恒真` 类粘滞加退避（自旋 N 轮后强制 sti;hlt 一拍），或修正粘滞谓词本身 | 释放宿主核给 QEMU 计时/IO 线程 → 墙钟恢复；预期对 6.5x 减速与 storm_delta 翻转同时见效 | hlt 到 IPI/时钟中断的唤醒延迟增加（µs 级）；退避参数过激会拉长唤醒延迟。注意：唤醒语义已由 sti;hlt 窗口注释保证，不会丢中断 |
| 4 | **Unavailable requeue 兜底**（sync/wait_queue.rs:328-332〔行号快照，随 WIP 漂移〕 + dispatch/wake/request.rs:185-191）：`notify_one` 遍历后若曾发生 Unavailable requeue，返回值携带「需重试」给生产者，或给 requeue waiter 强制 arm 一个短 deadline 兜底 | 封闭唯一「通知悬空」缝隙 | 触发窗口窄（select_wake_target 失败）；改动小、风险低 |
| 5 | （旁证联动）soft-expiry 批消费节奏：ktimer worker 的 `promote_due_task_deadlines_in_base` budget 与 batch_limit 若风暴期不足，超时唤醒整体延后——调 budget 或 park commit 兜底覆盖面（现只兜自身注册） | 超时类唤醒延迟下降 | 与 mprotect ~100µs shootdown IPI 屏障同属 mm-ab 组议题，仅参考、不在本单修 |

**推荐最小集：#3（idle 粘滞定位 + 退避）+ #1（收割吞吐）**；#4 顺手封缝，#2/#5 观察后再定。

---

## 5. 任务⑤：判定与证据行号

**判定：部分可行。**「park_generation 异步轮/后台风暴**无人**收割」→ 排除（三形态全有消费者）；「**收割不及时**（吞吐/节奏 + idle 自旋放大墙钟）」→ 定罪成立，解释 storm_delta 翻转与 TCG 6.5x。

关键证据行号速查：

| 结论 | 证据 |
|---|---|
| generation 唯一产生器（CAS 自增，无累积容器） | components/ax-task/src/thread/handle/wake_state.rs:117-132（CAS :123，写 :130/:132）；字段定义 thread/handle/mod.rs:501-504 |
| 读点全为令牌比对 | thread/park.rs:54,84；park_exit/park_run_queue.rs:64；park_exit/park_commit.rs:100；dispatch/wake/request.rs:63,173,209；cpu/local/owner_deadline.rs:412-418；task_system/deadline/soft_timer.rs:91；task_system/deadline/expiry.rs:20；sync/wait_queue.rs:393,571-573,605-608；time/queue/node.rs:201-217 |
| wake batch 无跨调用攒批、无 fallible 丢批 | futex.rs:713-726,1291-1357,1365-1443；posix_timer.rs:498；futex.rs:1878-1897（测试） |
| deferred work 每类每轮 1 件 + Retry 自续风暴 | task_system/deferred_work.rs:124-200（游标 round-robin）、:202-256（Retry）、:44-74（publish） |
| reaper 唯一消费者、循环与 Doorbell 无丢失唤醒 | runtime/service/reclaim.rs:71-83,88-154；runtime/delivery/work.rs（publish/claim_pending/reassert_pending） |
| soft-expiry 批有界 + park commit 自身兜底 | cpu/remote/deadline.rs:291,317,357-370,386-400,423-455；park_exit/park_commit.rs:50-56；cpu/local/owner_deadline.rs:367-377,481-483 |
| Unavailable requeue 缝隙 | sync/wait_queue.rs:328-332〔行号快照，随 WIP 漂移〕；dispatch/wake/request.rs:185-191 |
| hlt 存在、自旋是 may_wait=false | axcpu/src/arch/x86_64/asm.rs:149,155-160,165；axruntime/src/thread/bootstrap.rs:158-183；ax-task/src/runtime/cpu.rs:97-122；cpu/remote/scheduler.rs:570-596（四条件 + mm-ab 归因遥测） |

**未做**：动态验证（本单为纯静态）；`idle_spin_blocked_*` 具体粘滞项需 mm-ab 遥测数据回填；#2 Retry 退避的 deadline 约束需人工确认。

## 6. storm_delta 口径统一（audit-erratum 勘误补记〔就地落档，无独立 erratum 文件〕：只统一定义，不重算）

> 背景：CONSISTENCY-REVIEW.md C5【中】判定 storm_delta 极性与数值区间存在三口径不一致，「6.5x 减速谜」随之被 audit-erratum（勘误人署名）挂起。本节以**本报告 §0 的极性（洪水=快、静默=慢）为基准**统一定义与引用纪律。

**定义（canonical）**：`storm_delta` = **10 秒窗口内 guest 内核串口日志中的 `[PDDROP]` 事件行数**（测量：`grep -c PDDROP`）。`[PDDROP]` 为 `ProcessData::drop` 进程退场事件插桩（task/mod.rs:337 附近，procdata+nsproxy 引用+strong 计数释放），故 storm_delta 度量**进程退场事件率**：数值高=该 10s 窗口进程活动强，数值低=低活动。引用 storm_delta 必须连同测量序列（构建、轮次、负载）一并给出，禁止跨文档裸引数字。

> 出处定标（2026-12-21 audit-erratum）：「基线 450-490」= CEN 系列（旧 census ~13 轮，03:43 构建）实测区间（/tmp/soak_fix_results.baseline.log CEN-R1..R13，03:45–06:07，storm_delta 444–491，CEN-R2=456），**非 soak B 污染读数**；与 543-634（soak A 静默段）/42-74（soak A 洪水段）分属不同序列，跨序列对比禁作判据。

**极性基准（以 §0 为准）**：串口洪水在场=快（storm_delta 42-74）；洪水消失/静默=慢（543-634，甚至超基线 450-490）。「相关性翻转」的规范表述即：**慢与低活动/无人收割模式同现，而非被事件洪水拖累**（机制见 §0/§3）。

**各文档引用对照表**：

| 文档 | 引用处 | 数值/极性表述 | 与统一口径的差异 |
|---|---|---|---|
| PARKGEN-REAP-ANALYSIS.md（本报告） | §0 | 洪水在场=快（42-74）、洪水消失=慢（543-634，超基线 450-490） | **基准口径** |
| NSPROXY-PANIC-FORENSICS.md | §11.5 | 探针构建 storm_delta 42-74 vs 基线 450-490，「低值=慢」 | 极性相反：42-74 被挂「慢」；与基准冲突，属不同测量序列混引未定标 |
| NSPROXY-FIXTLB2-ADDENDUM.md | §5.1 表、§1.2 | R1-R3=74/48/66 与 R4-R7=612/556/543/617 均标「基线」；「543-634 证明各轮工作负载强度同量级」（高值=强负载） | 只用数值量级、不标快慢极性；量级断言可保留，但缺与基准序列的对照 |
| CONSISTENCY-REVIEW.md | C5 | 判定三口径不一致，建议「事件率=10s 窗口 PDDROP 增量，高=高活动」，并注明 450-490 出处 | 与本节定义一致；450-490 的序列出处仍待定标 |

**结论（一句）**：**「6.5x 减速谜」待定标口径**——同一 storm_delta 数字在不同文档挂载了相反快慢极性，须在同一定义下用同一测量序列重标后方可定量；在此之前 6.5x 仅作方向性线索（idle 烧核与收割滞后同向，见 §3/§4），不作定量结论。
