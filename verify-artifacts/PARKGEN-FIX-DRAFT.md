# PARKGEN-FIX-DRAFT：#3/#1/#4 最小修复补丁草案（review-ready，未应用）

- 配套判罪报告：`verify-artifacts/PARKGEN-REAP-ANALYSIS.md`（commit 0833ccc06，结论：主线候选「部分可行」）。
- 补丁文件：`verify-artifacts/PARKGEN-FIX-DRAFT.patch`（unified diff，7 文件 18 hunk（以 patch 文件内 `@@` 行实测计数为准），`git apply --check` 已在本树验证干净通过）。
- **本草案绝不应用到源码**：fix-tlb2 的 soak A/B 每轮构建会捡走工作区改动，10/10 判定点前动内核源码=污染实验。补丁只作为评审材料存在。
- 对齐 mm-ab 已有 idle 归因遥测（`components/ax-task/src/runtime/idle_telemetry.rs`，mm-ab 任务产物），#3 是**扩展**该接口（新增 SPIN_STREAK/FORCED_HALTS 计数与 `record_spin` 决策函数），不重复造遥测。
- 补丁中所有新增行为均带 `// Dev (storm-reap):` 注释，便于实验后整体移除。

---

## #3（推荐首选）idle 粘滞定位 + 自旋退避：远程/入队粘滞自旋满退避阈值后强制一次恢复性 WFI

### 机制与落点
- `components/ax-task/src/runtime/idle_telemetry.rs`：新增 `SPIN_STREAK`（连续被阻 idle 迭代数）、`FORCED_HALTS`、`FORCED_HALT_SPIN_STREAK = 1024`；`record_spin(may_wait, req, resched) -> bool`——req/resched 粘滞**永不**强制 halt（它们承诺立即有活，halt=丢吞吐）；remote/queue 粘滞 ≥1024 轮返回 true。`count_forced_halt(cyc)` 计数并在报告行输出 `forced_halt={}`。
- `components/ax-task/src/sched/system/cpu/remote/scheduler.rs:570` `prepare_idle_wait` 返回值 bool → `IdleWaitDecision { may_wait, force_halt }`；决策在**阻塞原因仍可见处**做出（req/resched/remote/queued 四位归因就是 mm-ab 现有 count_block 口径，直接复用）。
- `components/ax-task/src/sched/system/cpu/remote/mod.rs:33` 前新增 `pub(crate) struct IdleWaitDecision`。
- `components/ax-task/src/sched/system/cpu/local/owner_idle.rs:12` `prepare_idle_wait` 包装器签名同步（有第二个调用者，改签名必须带上）。
- `components/ax-task/src/runtime/cpu.rs:97-122` `idle_current_cpu_once`：`if decision.may_wait || decision.force_halt` 进入 `wait_for_interrupt()`；force 分支计入 `count_forced_halt` 而非 count_wfi。

### 丢唤醒安全性论证（关键风险的封堵）
强制 halt 发生时 `REQUEST_IDLE_POLLING` 已被 `prepare_idle_wait` 的 `!may_wait → finish_idle_wait()` 清除（scheduler.rs:583-585），而 `wait_for_interrupt()` 是 `sti;hlt`（x86_64，mattri/axcpu）：此时后续 waker 走 physical doorbell（TASK_WORK_APIC_ID 兜底 fallback，request.rs:325-337），doorbell 是真中断→hlt 必被唤醒，**不存在丢唤醒窗口**。与 park_generation 语义（`:668: wakers wake the following request`）一致：本次迭代发布请求后「下一轮请求」被唤醒，最多损失一次轮询间隔（≤1ms tick 粒度），不是正确性问题。

### 预期收益
- 直接打击「idle 恒烧约 1 个宿主核」：remote/queue 粘滞自旋（storm 后无人收割形态的空转部分）从全速烧 vCPU 变为每 1024 轮一次 hlt 等待+tick 驱动恢复，TCG 单核环境里烧满宿主核=qemu64 不调度其他 vCPU 线程，退避后墙钟等待段被压缩。
- 呼应 storm_delta 相关性翻转机制（慢=低活动/无人收割模式）：自旋归因计数（idle_telemetry 报告行 forced_halt+blocked 四位）给出「慢时刻到底在等什么」的直接读数。
- 预期：spawn→listen 段墙钟降低（幅度取决于风暴后 remote/queue 粘滞占比，待 A/B 定量）；idle 烧核时长显著下降。

### 风险
- 吞吐回退：1024 轮阈值下，真 remote_work 粘滞后多等一个 tick 才重拉（≤1ms/轮），风暴期 remote 工作到达率高时可能可测；req/resched 不受影响，紧急路径零延迟。
- 阈值拍脑袋：1024 需 A/B 校准（128/1024/8192 三档）。
- 与 mm-ab 遥测的接口耦合：idle_telemetry 是 dev-only 内容，实验后移除时本补丁的 record_spin/forced_halt 一并移除。

### 验证方法（A/B 口径）
- 口径：同 storm 负载（fork200/mixed，与 storm_delta 实测同源），对比「基线（无补丁）」vs「补丁」两组各 ≥5 轮：
  1. **idle 自旋归因计数**：读 idle_telemetry 报告行——`forced_halt`>0 证明退避触发；`blocked(req,resched,remote,queue)` 分布确认粘滞位（预期 remote/queue 位降、req/resched 不变）。
  2. **墙钟**：spawn→HTTP listen 段耗时 + storm_delta 10s 窗口事件行数，验证「低活动窗口墙钟下降且事件行数不回升」（即没把慢换成事件洪水）。
  3. 回归：12 轮压测口径下 panic 计数不升、Deadline 超时不升（吞吐回退检查）。

---

## #1 收割吞吐：deferred work 每类每轮 1 件 → min(remaining, 8)，保类内 FIFO 序

### 机制与落点
- `components/ax-task/src/sched/system/task_system/deferred_work.rs:136-200` `service_deferred_task_work`：新增 `const PER_CLASS_BURST: usize = 8`；每类 visit 的 budget 从硬编码 `1` 改为 `class_budget = (limit - batch.processed()).min(PER_CLASS_BURST)`，喂给 `dispatch_deadline_overruns_inner(class_budget)` 与 `dispatch_scheduler_tick_work_inner(class_budget)`（Exit/Reap/Reclaim 保守维持 1 件/轮，避免长临界区饿死轮转；确认低风险后再放开）。
- 类内序不变：两个 inner dispatch 都是 FIFO drain（deadline/overrun.rs:70-80 `drain(limit.min(64))` FIFO），`dispatch_*_inner(n)` 只是 n 次 FIFO 弹出，Deadline 先于 exit/Reap 的保序谓词（exit/reap 的 process-op FIFO）不受影响。
- `scheduler_tick_retry_deferred` 防饿死 flag 原样保留，Retry 风暴仍受 cursor 轮转保护。

### 预期收益
- 攒批后的 storm 吞吐：单轮 service 从 ≤6 件 → 最多 ~34 件，回边(task_work.publish)自续一轮内多消化 8 倍——直接缩短「风暴攒批后排队等下一次 service 边界」的墙钟段。
- 对应判罪报告 §2 的机制形态（攒批消费滞后），把「无人收割」的时延尾巴压短。

### 风险
- 单轮持锁/临界区变长：每类 8 件的处理在 lock 内的时长×8，可能拉长其他 CPU 的 state.lock 等待（需 A/B 看 state.lock 争用指标，若恶化回落到 4 或 2）。
- batch limit 语义：`batch.processed()` 计数包含全部六类，`class_budget` 用 `(limit - processed)` 封顶，不会超出 `DEFAULT_BATCH_LIMIT` 总预算。
- Deadline 类集中 8 件突发可能造成瞬时调度抖动（预期小于收益，验证方法第 3 条监控）。

### 验证方法（A/B 口径）
- 同 storm 负载，对比每类每轮 1 件（基线）vs 8 件（补丁）各 ≥5 轮：
  1. **idle 自旋归因计数**：`blocked(...,queue)=N` 位的均值/峰值应显著下降（队列消化变快=queue 粘滞自旋缩短）。
  2. **墙钟**：spawn→listen 段 + 事件行数 storm_delta；另看 per-class 派发计数（qperf-metrics record_task_work_classes）确认单轮件数上升、类分布不变。
  3. 回归：Retry 风暴下无饿死（scheduler_tick_retry_deferred 仍生效）、panic/Deadline 超时不升。

---

## #4（封缝）WaitQueue Unavailable requeue 结果上浮给生产者

### 机制与落点
- `components/ax-task/src/sync/wait_queue.rs`：
  - 新增 `pub enum NotifyOneOutcome { Delivered, Empty, RequeuedUnavailable }`。
  - `notify_one_preempt_disabled` 返回值 bool → `NotifyOneOutcome`：`unavailable_requeued` 标记记录本 claim epoch 内发生过 `requeue_after_unavailable()`（:593-595，claim.requeue_cancelled()），循环终结时区分「队列空」（Empty）与「已选 waiter 全部 requeue」（RequeuedUnavailable）；Delivered 行为不变。
  - `notify_one`/`notify_all` 映射为 `matches!(...Delivered)`，**行为完全等价**（notify_all 对 requeue 维持退出，避免与 DEQ006 周期 runner 打架）。
  - 新增 `pub fn notify_one_outcome(&self) -> NotifyOneOutcome`：一次性通知生产者用，看到 `RequeuedUnavailable` 可重试或自设兜底。
- 语义依据：注册令牌路径已有「需重试」先例（:100-128 `requeue_after_unavailable() -> bool` → `WaitQueueWakeOutcome::Retry`）；Unavailable 产生于 request.rs:270-273（无 committed_migration_target 时）。per-waiter per-generation 只试一次（waiter.rs:575-584 `last_attempted_by`）意味着 requeue 后同一次 notify 不会再试它。

### 预期收益
- 正确性封缝（防丢通知类超时/stranding），对应判罪报告 §2.4 缺口：一次性通知若遇 Unavailable requeue，当前返回 false 被生产者当「队列空」，waiter 挂到 deadline——造成偶发 timeout 型慢（与 storm 窗口 panic/超时相关性一致）。收益是消除该类尾延迟，不是主路径吞吐。

### 风险
- 调用面变化：`notify_one` 签名不变、行为等价，风险集中在新枚举与新 API 的编译面；notify_all 不追逐 requeue（刻意保守，注释说明）。
- 无现有生产者立即改用 notify_one_outcome（本草案只提供能力）；接线是后续独立改动，避免本次波及 DEQ006。

### 验证方法（A/B 口径）
- 正确性验证为主：复刻 Unavailable requeue 场景（无 migration target 时 notify_one），断言 notify_one_outcome()==RequeuedUnavailable 且 waiter 不丢失（deadline 到点前被重试唤醒）。
- storm 口径：同负载下 timeout 型慢事件计数（Deadline 超时）应下降；`forced_halt`/idle 归因计数作旁证（stranding 减少→queue 粘滞位下降）。

---

## 应用顺序建议（实验解禁后）
1. #3（独立、收益面最大、机制与判罪主线直连）→ 2. #1（独立、吞吐）→ 3. #4（正确性封缝，可与 1/2 任一并行）。三条补丁互不依赖，可单独 `git apply` 任一（每条 hunks 与其他条目无交叠文件之外的耦合；#3 与 #1/#4 文件集不相交，#1/#4 也不相交）。
