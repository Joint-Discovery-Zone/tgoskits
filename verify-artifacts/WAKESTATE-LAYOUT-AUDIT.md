# WAKESTATE-LAYOUT-AUDIT — 「0x1 句柄野写者」假说静态排查与布局共识审计

- 作者：layout-audit（静态审计线，独立于 fix-tlb2 实验线）
- 日期：2026-12-21
- 仓库：/workspace/tgoskits @ zeionl/dsh-on-starryos（基线 HEAD 9bd458c93 取证时点；审计期间 fix-tlb2 补丁①② 未提交于工作区）
- 方法：纯静态（源码/grep/git 历史推演）。**未跑构建/未取 DWARF**（实验窗口归 fix-tlb2 独占）。
- 约束遵守：未修改任何代码文件；WTRACE/NSCTOR/NSDROP 插桩宏已与原始逻辑区分（wake_state.rs 写点周边无插桩宏，为原始逻辑）。
- 工具链：rust-toolchain.toml = `nightly-2026-11-13`；ax-task `lockdep` 特性不在 default（`default = []`，ax-task/Cargo.toml:11）。

---

## 0. 结论速览

**0x1 家族更支持假说 A（野写者/UAF-after-retirement），证据权重约 A 75% / B 20% / C（语义混淆）5%。**

1. 候选 3（dangling/ZST/判别式整数化）：**8 项排除、2 项坐实为「形态可疑但机制封闭」**。全库唯一以字面 0x1 写入指针形槽的生产写点是 IDR/IDA 哨兵（idr.rs:66-67），但其消费面只做空判/擦除，与对象指针 xarray 隔离，无引爆路径。
2. wake_state 布局共识：**kernel 侧对 park_generation/wake_state 零布局认知**（全树 grep 零命中），跨库边界仅 4 个 repr(Rust) by-value 类型（ThreadExtension/View/ThreadHandle/ThreadWakeHandle）+ 1 个 repr(C) ops 表。ThreadCore 是 ax-task 内部 pub(crate) 类型，「kernel 侧对 ThreadCore 布局认知 stale」**在源码层面结构上不存在**，仅可能经「混编（stale artifact/跨 rustc 布局方言）」成立。
3. 关键推演：**park_generation 的字节偏移全历史稳定**（#1..#23 字段自引入起零变化；#2357 的 3 字段插入发生在 #23 之后）——`park_generation.store(1)`（wake_state.rs:130）即使在混编下也落点正确，**无法**按「落错偏移盖 Arc 槽」机制产生 0x1 签名。能产生该签名的只剩 wild-self（对象基址错）场景，而它需要野指针先行存在 = 假说 A 的子机制。
4. 「KernelThreadHandle drop 7 字段 vs 构造 4 字段」线索：**证伪**（详见 §2.3），全库（含历史）无任何「drop 触达字段集 ≠ 构造字段集」的结构。

---

## 1. 候选 3 静态排除/坐实清单

扫描面：`os/StarryOS/kernel/src/`、`components/`、`memory/`（ax-alloc / buddy-slab-allocator / dma-api / memory_addr / memory_set / mmio-api / page-table-generic / ranges-ext）。模式：`dangling()`、ZST 标记、bool/枚举判别式整数化、`as u64`/`as usize` cast 入共享字段、`transmute`、AtomicPtr 常量写、指针 tag 操作（with_addr/map_addr/set_tag/expose_provenance）。

### 1.1 排除清单（逐条写点 + 为何安全）

| # | 写点 | 形态 | 排除理由 |
|---|------|------|----------|
| E1 | `os/StarryOS/kernel/src/syscall/task/ctl.rs:734`、`os/StarryOS/kernel/src/syscall/sys.rs:1245` | `core::ptr::dangling()` 零长度参数校验 | 仅用于比较/校验，从不存储；无槽位写入 |
| E2 | `os/arceos/modules/axdrm/src/backend/kms.rs:1088-1098` | `ptr::dangling_mut::<Drm*>()` 6 处哨兵 | 全部位于 `#[cfg(test)]` 测试内（test-only，不进内核镜像） |
| E3 | `os/StarryOS/kernel/src/syscall/task/clone3.rs:109`、`os/StarryOS/kernel/src/mm/io.rs:148`、`os/StarryOS/kernel/src/mm/access.rs:1094` | `transmute::<&mut [u8], &mut [MaybeUninit<u8>]>` | u8→MaybeUninit<u8> 同尺寸重解释，无布局解释、无指针槽 |
| E4 | 全库 AtomicPtr 常量写点（`kernel/src/file/epoll.rs:557,570`、`pseudofs/dev/tpu/device.rs:375`、`drm-kapi/src/{workqueue.rs:688,shmem.rs:1329,1645,timer.rs:583,list.rs:25,kthread.rs:590,dma_resv.rs:307}`、`ax-task/src/thread/handle/wake_batch.rs:64,166` 等） | 指针槽写入 | 全部为 `ptr::null_mut()` 清空或真指针（`Arc::into_raw`/`Arc::as_ptr`）；无任何整数常量入 AtomicPtr 槽 |
| E5 | `as u64`/`as usize`/`as u8` cast 扫描（ax-task 全树 + kernel + memory/） | 整数化 | 全部为位图索引运算（trailing_zeros→slot）、编译期常量、lockdep 地址哈希（`ax-task/src/sync/spin/base.rs:278`、`sync/mutex/lockdep.rs:35,74` 等 `addr = self as *const _ as *const () as usize` 仅作 lock class key）；`ax-task/src/runtime/cpu.rs:277` `IDLE_OFFLINE_REJECTION.store(reason as u8, …)` 写入 AtomicU8 状态槽而非指针槽 |
| E6 | `components/ax-task/src/sync/irq/cell.rs:45-70` `WaiterSentinel`（`PENDING/NOTIFYING/NOTIFYING_PENDING` 三个 `#[repr(align(8))]` 静态哨兵，经 `waiter_sentinel()` 转 `*mut IrqWaitNode` 写入 `waiter: AtomicPtr<IrqWaitNode>` 槽） | **哨兵值写入指针槽**（与 koffi 哨兵同形态） | 哨兵值=静态对象**合法地址**（非 0x1/−1）；且所有解引用点先拒哨兵：notify 路径 `cell.rs:544-548` `if waiter.is_null() || waiter == pending || is_notification_sentinel(waiter) { return }` 之后才 `take_cell_owner`；CAS 快路径（:489-534）先把 pending/notifying/notifying_pending/null 全部短路才落到真实 waiter。范式正确，排除 |
| E7 | `components/ax-task/src/runtime/delivery/inbox/message.rs:43` `InboxMessage`（`payload: usize` 整数/指针同槽，`expose_provenance` 往返，如 `ax-task/src/sched/system/task_system/cancellation.rs:25` `InboxMessage::reclaim(core.id(), 0, retained.expose_provenance())`） | 判别式+整数/指针同槽 | `kind: InboxKind`/`operation: InboxOperation` 双判别式（均 repr(u8)）类型化路由 payload 解码；构造点 payload 均为真指针 provenance；`EMPTY`（payload=0）的 operation=Reclaim 且 thread_id=(0,0) 不可被消费路径当指针解码。单 crate 内类型封闭 |
| E8 | `memory/buddy-slab-allocator/src/buddy/page_meta.rs:74-124`（`next/prev` u32 PFN 链 + `PFN_NONE` 哨兵） | 小整数哨兵写槽 | 槽是 PFN 索引（u32 下标），不是指针槽；`PFN_NONE` 不会被当指针解引用 |

### 1.2 坐实清单（形态可疑，机制封闭，列入观察）

| # | 写点 | 机制 | 风险评级 |
|---|------|------|----------|
| S1 | **IDA 0x1 哨兵**：`components/drm-kapi/src/idr.rs:66-67` `let marker = core::ptr::NonNull::<u8>::dangling().as_ptr();`（= **字面 0x1**）经 `xarray::__xa_store(&mut ida.xa, id, marker, 0)` 存入 xarray 槽（`ida_alloc_range` 占位标记） | 全库唯一「以字面 0x1 值写入可复用指针形槽」的生产代码。消费面 `idr.rs:64` 仅 `xa_load::<_, u8>(…).is_null()`、`ida_free`（:76-78）`xa_erase_irq` 丢弃旧值。同目录另有**按对象指针读 xarray** 的用户：`drm_syncobj_upstream.rs:1112` `xa_load::<_, DrmSyncobj>(xa, handle)`、`drm_drv_upstream.rs:165` `xa_store` 存真 minor 指针。当前 Ida/对象 xarray 为不同类型实例隔离（`idr.rs:34-38` 有 `size_of==16`、`offset_of(xa)==0` 静态断言），**引爆需 xarray 实例混用或 Ida 哨兵被对象路径枚举**——静态未见此路径，但这是与 0x1 家族签名同形的唯一写点 | 中（无当前引爆路径；签名同形性极高） |
| S2 | **零长度 DMA dangling=0x1**：`os/arceos/modules/axruntime/src/klib.rs:129,233` `dma_alloc_pages` 在 `num_pages==0` 时返回 `Ok(NonNull::dangling())`（u8 指针 = 0x1）；`components/axklib/src/dma.rs:141` `empty_dma_page_parts() -> (NonNull::dangling(), 0, 0)` | 「约定返回值本身=0x1」。安全依赖 `(ptr, len)` 元组中 len==0 的前提交叉验证；若调用方误配 len≠0 而 ptr 来自 empty 分支，即 0x1 解引用——与家族签名同值 | 低-中（需 len/ptr 失配先决条件；建议 patch4 加 debug_assert，见 §3.5） |

### 1.3 候选 3 小结

「语义混淆型（无需野写者）」路径**未坐实**：没有找到「bool/枚举判别式或 dangling/ZST 标记被写进随后被当 Arc 句柄解引用的槽」的直接路径。最接近的两个写点（S1/S2）机制封闭。**0x1 字面值在本库有三个独立来源**（dangling() 约定、IDA 哨兵、park_generation 代数起步值=1），三者同值是「0x1 家族签名」的巧合放大器：任何写者一旦把这三个值之一落错槽，崩溃签名完全一致、无法从崩溃值反推写者身份。

---

## 2. wake_state 布局共识审计

### 2.1 类型全景

**ax-task 侧（定义方）**：

- `ThreadCore`：`components/ax-task/src/thread/handle/mod.rs:471-521`，`pub(crate)`，**repr(Rust) 无标注**，41 字段（lockdep 特性 +1 = 42；lockdep 不在 default）。是 park_generation 的唯一宿主。
- wake_state **不是独立结构**，是 `impl ThreadCore` 模块 `components/ax-task/src/thread/handle/wake_state.rs`：
  - `wake_state.rs:43`（`restore_rt_lock_wait`）：`self.park_generation.store(self.ordinary_park_generation.load(Acquire), Release)` —— 恢复写（值 ≥1）；
  - `wake_state.rs:130`（`next_park_generation`）：`self.park_generation.store(next, Ordering::Release)`；`:132` `self.ordinary_park_generation.store(next, Ordering::Release)`。`next` 来自 `park_sequence` CAS +1 —— **代数计数从 1 起步（1,2,3…）**；
  - `wake_state.rs:141` `park_generation()` 读接口。
- `WaitWakeClaim`：`components/ax-task/src/thread/park.rs:25`，`{thread: ThreadId, park_generation: u64}` —— 代数校验唤醒（park 代数快照，唤醒时比对失效）。
- 代数值的跨结构流转（同 crate）：`components/ax-task/src/sync/wait_queue.rs:565-608` `Waiter { wake: Arc<WaiterWake>, last_attempted_by: u64 }`、`WaiterWake { wake: ThreadWakeHandle, claim: WaitWakeClaim }`，`Waiter::new(thread, park_generation, wake)` 把代数存进 claim。`WaitQueue`（`wait_queue.rs:47`）：`waiters: PreemptTicketLock<VecDeque<Waiter>>` + `notification_generation: AtomicU64` + `active_wait_attempts: AtomicUsize`。
- 句柄类型：`ThreadHandle`（handle/mod.rs:81，2 字段 `core: ManuallyDrop<Arc<ThreadCore>>` + `reap_signal: Arc<ThreadReapSignal>`）、`ThreadWakeHandle`（:237，同 2 字段）、`WeakThreadHandle`（:222，1 字段）。Drop 实现（:86、:251）先 `ManuallyDrop::drop(core)` 再 `reap_signal.release_external_lease()`。
- `ThreadExtension`（`components/ax-task/src/thread/spec.rs:356`，repr(Rust) 5 字段：`data: usize`、`ops: &'static ThreadExtensionOps`、`running_policy_applied_hook`、`scheduler_tick_cpu_time`、`scheduler_tick_work`；Drop :457 调 `(self.ops.drop)(self.data)`）；`ThreadExtensionView`（spec.rs:476，repr(Rust) Copy 3 字段）；`ThreadExtensionOps`（spec.rs:326，**#[repr(C)]**，5 个 `unsafe extern "Rust" fn` 指针）。

**kernel 侧（os/StarryOS）使用点**：

- `park_generation` / `wake_state` / `ThreadCore` 字段：**全树 grep 零命中** —— kernel 对该结构**没有任何布局认知**，不存在镜像定义。
- 交互全部经公开 API/句柄：`os/StarryOS/kernel/src/task/futex.rs:48,172,709`（`ThreadWakeHandle` push 进 kernel 自有 `Vec`、`into_wake_handle()`）、`syscall/fs/lock.rs:789-818`（kernel 自有 `WaitQueue`）、`syscall/fs/aio.rs:188-217`、`syscall/ipc/msg.rs:94-115`、`syscall/task/schedule.rs:224,293,462,478,830`、`task/thread.rs:621`、`task/scheduler_task.rs:30,94,280,634,809`（extension 注册：`Box::into_raw(…) as usize` 跨界 :575-580，ops 表 `STARRY_USER_TASK_EXTENSION_OPS` :721-728 恰 5 项对齐 repr(C) 表）、`task/signal.rs:681`、`file/pipe.rs:1556,1636,1885,1949`、`tracepoint/{sched.rs:240,registry.rs:217,mod.rs:546,574}`、`perf/task/model.rs:407` 等。
- 唯一按值跨边界持有的 ax-task 类型是 `ThreadWakeHandle`/`ThreadHandle`（kernel futex Vec 持有）与 `ThreadExtension`（kernel 构造、按值传入 `ThreadBuilder::extension`）。

### 2.2 布局共识逐项比对

| 比对维度 | 结论 |
|----------|------|
| repr 标注 | ThreadCore/ThreadHandle/ThreadWakeHandle/ThreadExtension/ThreadExtensionView 均 **repr(Rust)**；仅 `ThreadExtensionOps` 有 repr(C)（有意为之的 ABI 面）。repr(Rust) 布局=编译器自由（理论不保证） |
| 字段顺序/字段数 | kernel 侧无镜像结构 → 无「两边认知」可比对。跨库共识唯一载体 = by-value 传递的 4 个 repr(Rust) 类型：ThreadHandle/ThreadWakeHandle（2×Arc=16B，**自 5a5e66935 引入起字段零变化**）、ThreadExtension（5 字段）、ThreadExtensionView（3 字段） |
| AtomicU64 vs Arc 槽偏移 | ThreadCore 内 Arc/指针槽分布：`sched`(decl#2)、`execution`(#7)、`scheduler_tick_cpu_time`(#9)、`scheduler_tick_work`(#10，内含 Arc gate)、`state`(#20)、`reap_signal`(#21)、`wake_batch_next: AtomicPtr<ThreadCore>`(#34，原始指针)、`affinity_completion`(#25，经 `PreemptTicketLock<VecDeque<Waiter>>` 间接含堆指针 + `Waiter.wake: Arc<WaiterWake>`)。`park_generation` 在 decl#26。**除 wake_batch_next 外所有 Arc 槽在 park_generation 之前** |
| 构造 vs Drop | `ThreadCore::new`（handle/mod.rs:542+）**41/41 字段逐一初始化**；`ThreadHandle`/`ThreadWakeHandle` Drop 仅触达其 2 字段，与构造一致。无字段清单错位 |

**「当前构建实际布局」vs「理论上不保证」**：rustc（nightly-2026-11-13）对 repr(Rust) 按对齐降序重排字段。ThreadCore 含 4/1 对齐字段（`wake_cpu_hint`/`sleep_timer_cpu`: AtomicU32、`execution_reclaimed`/`effective_deadline_active`/`wake_batch_linked`: AtomicBool）→ 实际布局**不等于**声明序（bool/u32 尾移）。本审计的偏移表为声明序 8B 粒度推演；精确值以 DWARF 为准（本线未取，构建归 fix-tlb2）。理论上 repr(Rust) 跨构建/跨 rustc 版本零保证。

### 2.3 「KernelThreadHandle drop 7 字段 vs 构造 4 字段」线索复核 → **证伪**

| 候选类型 | Drop 触达字段 | 构造初始化字段 | 比对 |
|----------|---------------|----------------|------|
| 历史 `KernelThreadHandle`（`git show 4d784aed2^:components/ax-task/src/thread_start.rs:114`） | 无自定义 Drop（默认 drop 1 字段 `thread: Option<ThreadHandle>`） | `Self { thread: Some(handle) }`（:286，1 字段） | 1 = 1 ✓ |
| 历史 `KernelThreadData`（同文件 :293） | 默认 drop 5 字段 | `new()`（:302）5 字段全初始化 | 5 = 5 ✓ |
| 历史/当前 `KernelThreadSpec`/`ThreadBuilder` | builder 7 字段（name/stack_size/stack_alignment/guard_size/policy/affinity/os_extension）默认 drop | `new()` 全 7 字段初始化（spawn.rs:36-46） | 7 = 7 ✓ |
| 当前 `ThreadCore`（handle/mod.rs:471） | 默认 drop 41 字段 | `new()` 41 字段全初始化 | 41 = 41 ✓ |
| `StarryUserTaskExtension`（kernel scheduler_task.rs:637） | `starry_user_task_drop`（:787）Box 整体释放 4 字段 | 构造 4 字段 | 4 = 4 ✓ |

**全库（含 git 历史）不存在「drop 7 字段 vs 构造 4 字段」型结构。** 线索最可能源自 `ThreadBuilder`（7 字段）与 `StarryUserTaskExtension`（4 字段）两个相邻类型的记忆混淆。旁证价值：不成立 → 不支持「构造/drop 字段清单错位写坏 Arc 槽」机制。

### 2.4 park_generation 代数=1 落错偏移推演表

**前提事实**：ThreadCore 字段演进对比（`git show 5a5e66935:…/handle/mod.rs` 38 字段 vs HEAD 41 字段）：#2357（a99d7af5c）在 `park_generation`(decl#23) **之后**插入 `park_sequence`/`rt_lock_depth`/`ordinary_park_generation`（3×8B）；**decl#1..#23 全历史字节稳定**。

偏移推演（声明序，8B 粒度，≈ 值；InboxNode≈72B、AtomicPolicy=40B、ThreadAffinityCompletion≈56B、TaskDeadlineNode=32B、PiWaitState=24B）：

| decl# | 字段 | 类型 | ≈偏移 | 槽性质 |
|-------|------|------|-------|--------|
| 2 | sched | Arc<ThreadSchedCell> | 0x008 | **Arc 槽** |
| 7 | execution | Option<Arc> | 0x068 | **Arc 槽** |
| 9 | scheduler_tick_cpu_time | Option<Arc> | 0x078 | **Arc 槽** |
| 10 | scheduler_tick_work | Option<SchedulerTickWork> | 0x080 | 含 **Arc 槽**（gate） |
| 20 | state | Arc<ThreadLifecycle> | 0x198 | **Arc 槽** |
| 21 | reap_signal | Arc<ThreadReapSignal> | 0x1A0 | **Arc 槽** |
| 25 | affinity_completion | ThreadAffinityCompletion | 0x1C0 | 含堆指针（VecDeque buf）+ Arc（Waiter.wake） |
| **26** | **park_generation** | **AtomicU64** | **≈0x1F8** | ★ 写点（wake_state.rs:130） |
| 27 | park_sequence | AtomicU64 | ≈0x200 | 计数 |
| 28 | rt_lock_depth | AtomicUsize | ≈0x208 | 计数 |
| 29 | ordinary_park_generation | AtomicU64 | ≈0x210 | ★ 写点（wake_state.rs:132） |
| 34 | wake_batch_next | AtomicPtr<ThreadCore> | ≈0x288 | 原始指针槽（侵入批链） |

**落错偏移场景推演**（「代数=1 store」误写落点）：

| 场景 | 机制 | 误写落点 | 命中槽 | 后果 | 可否产生 0x1-家族签名 |
|------|------|----------|--------|------|----------------------|
| B1 混编 stale rlib（38 字段旧 ax-task 目标文件混入 41 字段新构建） | 旧代码写 park_generation | ≈0x1F8（**偏移不变**，插入在 #23 后） | park_generation 本尊 | 无害（代数合法值） | **否** |
| B1′ 混编（旧代码写 #24+ 字段，如 old#28 `wake_batch_next.store(ptr)`） | 旧偏移 −24B 漂移 | 新 #27..#31 区（park_sequence/rt_lock_depth/ordinary_park_generation/affinity_update_node/`InboxNode.next`） | 计数字段或 **InboxNode.next: AtomicPtr**（侵入链表指针） | 链表错位 → 后续遍历/摘链 = **野写者机制源** | 写入值是真指针/0，非 0x1；但可衍生二次野写 |
| B2 跨 rustc 布局方言（声明序 vs 对齐降序重排差异 = 尾移 3×bool + 2×u32，±0x10~0x30B） | 旧方言偏移写 park_generation | 0x1F8±(0x10~0x30) | park_sequence / rt_lock_depth / ordinary_park_generation / affinity_completion 尾部（VecDeque buf 槽） | 计数错乱；若命中 VecDeque buf=0x1 → Vec 操作解引用 0x1 | **近似**（崩点在 Vec 而非 Arc::drop_slow，签名不同族） |
| B3 wild-self（`self` 基址错——野指针/混叠对象） | store(1) 落在错误对象 +0x1F8 | 取决于底对象布局 | 若底对象是 NsProxy/ProcessData 规模结构，**可命中 Arc 槽** | decq (0x1) in drop_slow —— **正中家族签名** | **是** —— 但需野指针先行存在（= 假说 A 子机制） |

**推演结论**：`park_generation.store(next=1)` 落错偏移盖 Arc 槽的**直接机制（B1/B2）不成立**——偏移全历史稳定、且最近 Arc 槽（reap_signal ≈0x1A0）距离写点约 −88B，布局方言漂移量级（±48B）够不到任何 Arc 槽。唯一能产生家族签名的布局向量是 B3 wild-self，而它以野指针为前提。

---

## 3. patch4：布局固化修复方案（文档，不改码；实施由 fix-tlb2/lead 决定）

目标：把「repr(Rust) 跨库共享 + 布局认知无校验」从结构上钉死。按收益排序：

### 3.1 跨边界类型 repr(C) 化 + offset_of! 静态断言（收益最高）

- 对象：`ThreadExtension`（spec.rs:356）、`ThreadExtensionView`（spec.rs:476）——按值跨 crate 的 repr(Rust) 类型；`ThreadExtensionOps`（spec.rs:326）已 repr(C)。
- 形态：
  ```rust
  #[repr(C)]
  pub struct ThreadExtensionView { data: usize, ops: &'static ThreadExtensionOps, running_policy_applied_hook: Option<RunningPolicyAppliedHook> }
  const _: () = assert!(core::mem::size_of::<ThreadExtensionView>() == 24);
  const _: () = assert!(core::mem::offset_of!(ThreadExtensionView, ops) == 8);
  ```
- 先例可循：`components/drm-kapi/src/idr.rs:34-38` 已用 `size_of==16`/`offset_of==0` 静态断言钉住 Ida 布局。
- 注意双刃性：断言把「理论不保证」变成「本构建钉死」，rustc 升级布局漂移会**编译期暴露**（这是目的，不是副作用）。

### 3.2 ThreadCore 构造/drop/写点一致性 lint（CI 脚本，syn 解析）

- 核对每个共享结构：`定义字段集 == 构造表达式字段集 == Drop 触达字段集`；重点 `ManuallyDrop` 字段（`ThreadHandle.core`/`ThreadWakeHandle.core`）的显式 drop 顺序。
- 检出面即 §2.3 的反面：本次靠人工比对证伪 7vs4 线索，该 lint 让此类线索未来可机器判定。
- 形态：CI 内 `syn` 遍历 `components/ax-task/src/thread/**`，输出字段集合 diff；不侵入 rustc。

### 3.3 单一布局源 + API 封闭

- kernel 侧禁止 struct literal 构造 ax-task 共享类型（`ThreadExtension::new` 封闭构造已有基础）；对 `ThreadExtension`/`ThreadExtensionView` 加 `#[non_exhaustive]` 或字段私有化+构造函数，防止外部按字段序拼装。
- kernel 已合规的使用模式（opaque 句柄 + 方法调用 + repr(C) ops 表）作为规范写入 ax-task API 文档。

### 3.4 代数计数防撞（消除 0x1 巧合放大器）

- `wake_state.rs:130/132` 的 `next` 从 1 起步，与 `dangling()=0x1`/IDA 哨兵同值。建议 `park_sequence` 初值改为 `0x100`（或代数高位置 magic 位），使「代数落错槽」的值不再与指针形哨兵同值。
- 同时在 store 前 `debug_assert!(next >= 0x100)`，把误写尽早暴露。

### 3.5 小整数哨兵消除（S1/S2 收口）

- IDA 哨兵（idr.rs:66）改用对齐静态地址哨兵（`WaiterSentinel` 范式，irq/cell.rs:45）或 `NonNull::new(usize::MAX)` 反向哨兵；静态断言 Ida 的 xarray 与对象 xarray 类型不互换（newtype 包装 `IdaXa`/`ObjectXa`）。
- 零长度 DMA（klib.rs:129,233、dma.rs:141）返回值处 `debug_assert_eq!(num_pages, 0)` 并在消费端断言 `len == 0 || ptr != NonNull::dangling()`。

---

## 4. 最终结论：假说 A 还是 B？

**0x1 家族更支持假说 A（野写者，且具体形态=fix-tlb2 已定案的 UAF-after-retirement + slab 复用写坏）。** 证据权重：

| 证据 | 指向 | 权重 |
|------|------|------|
| 取证（NSPROXY-PANIC-FORENSICS.md）：0x1/0x10/0x21/0x31 全族 = 退役 free 路径 + slab 复用写；补丁①② 针对该机制 | **A** | 高 |
| park_generation 偏移全历史稳定（§2.4）：代数 store 无法按「落错偏移」机制盖 Arc 槽 | **排除 B 的主路径** | 高 |
| ThreadCore 为 ax-task pub(crate) 内部类型，kernel 零布局认知（§2.1）：「kernel 侧 stale 布局」源码层面不存在 | **排除 B** | 高 |
| 全库无构造/drop 字段清单错位（§2.3，7vs4 线索证伪） | **排除 B 旁证** | 中 |
| 唯一字面 0x1 写点（IDA 哨兵 S1）与家族签名同形但机制封闭（§1.2） | 中性（写点存在、路径不通） | 中 |
| B′ 混编（stale artifact/跨 rustc 方言）可产生链表野写（B1′）或近似签名（B2），但需构建卫生异常为前提，且其直接产出是「真指针/计数错乱」而非 0x1 | **B 仅存子场景 ≈20%** | 中低 |
| B3 wild-self 可命中 Arc 槽，但以野指针先行存在为前提 = A 的子机制 | 并入 A | — |
| 语义混淆型（候选 3）未坐实任何直接路径 | C ≈5% | 低 |

**一句话**：静态审计把「布局共识脆弱」的理论风险坐实为「结构上窄」（4 个 repr(Rust) by-value 类型 + 混编前提），把「0x1 落 Arc 槽」的布局机制**推演排除**；0x1 家族签名的产生仍以野写者（UAF-after-retirement）为最优解释。patch4 的价值在于收窄残余 20%（混编/方言子场景）并消除 0x1 巧合放大器。

---

*附：审计方法备注——本线未执行 cargo/构建（fix-tlb2 独占实验窗口）；偏移表为代码推演（声明序 8B 粒度），「当前构建实际布局」需 DWARF/反汇编旁证后校准。WTRACE/NSCTOR/NSDROP 插桩宏干扰已排除（wake_state.rs:43/130/132 为原始逻辑，周边无插桩）。*
