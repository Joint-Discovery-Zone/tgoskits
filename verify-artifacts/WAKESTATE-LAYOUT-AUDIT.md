# WAKESTATE-LAYOUT-AUDIT — 「0x1 句柄野写者」假说静态排查与布局共识审计

- 作者：layout-audit（静态审计线，独立于 fix-tlb2 实验线）
- 日期：2026-12-21
- **DWARF 校准勘误（bin md5 353007461f21〔快照标签，随构建漂移〕）**：2026-12-21，audit-erratum（勘误人署名；勘误就地落档：本条 + §2.5，无独立 audit-erratum.md 文件）以 starryos ELF DWARF（rustc 1.102.0-nightly (8eb778d04 2026-11-12)，`-Cdebuginfo=2`，全量 dump `/tmp/dwarf_full.txt` 30,499,391 行）实测校准 §2 全部偏移；「声明序 8B 推演」表保留作对照，勘误正文见 **§2.5**。
- 仓库：/workspace/tgoskits @ zeionl/dsh-on-starryos（基线 HEAD 9bd458c93 取证时点；审计期间 fix-tlb2 补丁①② 未提交于工作区）
- 方法：纯静态（源码/grep/git 历史推演）。**未跑构建/未取 DWARF**（实验窗口归 fix-tlb2 独占）。
- 约束遵守：未修改任何代码文件；WTRACE/NSCTOR/NSDROP 插桩宏已与原始逻辑区分（wake_state.rs 写点周边无插桩宏，为原始逻辑）。
- 工具链：rust-toolchain.toml = `nightly-2026-11-13`；ax-task `lockdep` 特性不在 default（`default = []`，ax-task/Cargo.toml:11）。

---

## 0. 结论速览

**0x1 家族更支持假说 A（野写者/UAF-after-retirement），证据权重约 A 75% / B 20% / C（语义混淆）5%。**

1. 候选 3（dangling/ZST/判别式整数化）：**8 项排除、2 项坐实为「形态可疑但机制封闭」**。全库唯一以字面 0x1 写入指针形槽的生产写点是 IDR/IDA 哨兵（idr.rs:66-67），但其消费面只做空判/擦除，与对象指针 xarray 隔离，无引爆路径。
2. wake_state 布局共识：**kernel 侧对 park_generation/wake_state 零布局认知**（全树 grep 零命中），跨库边界仅 4 个 repr(Rust) by-value 类型（ThreadExtension/View/ThreadHandle/ThreadWakeHandle）+ 1 个 repr(C) ops 表。ThreadCore 是 ax-task 内部 pub(crate) 类型，「kernel 侧对 ThreadCore 布局认知 stale」**在源码层面结构上不存在**，仅可能经「混编（stale artifact/跨 rustc 布局方言）」成立。
3. 关键推演：**park_generation 的字节偏移全历史稳定**（#1..#23 字段自引入起零变化；#2357 的 3 字段插入发生在 #23 之后）——`park_generation.store(1)`（wake_state.rs:130）即使在混编下也落点正确，**无法**按「落错偏移盖 Arc 槽」机制产生 0x1 签名。能产生该签名的只剩 wild-self（对象基址错）场景，而它需要野指针先行存在 = 假说 A 的子机制。 **⚠️勘误（§2.5，bin md5 353007461f21〔快照标签，随构建漂移〕）**：「偏移全历史稳定」仅对**声明序**成立（DWARF 实测物理布局为对齐全局重排，park_generation 实测 @336/0x150，非推演 0x1F8）；「无法按落错偏移盖 Arc 槽」对 Arc 槽仍成立（最近 Arc sched@440，+104B），但第二写点 ordinary_park_generation@360 距 wake_batch_next(AtomicPtr)@392 仅 32B，跨方言漂移可命中原始指针槽（0x1 入指针形槽）——详见 §2.5.4。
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
| AtomicU64 vs Arc 槽偏移 | **⚠️勘误推翻本行末句（DWARF，bin md5 353007461f21〔快照标签，随构建漂移〕，见 §2.5）**。实测 Arc/指针槽分布：`scheduler_tick_work@16`（**无 Arc 槽**⚠️——`SchedulerTickGate.state` 为 `Atomic<u64>` 状态字，推演「内含 Arc gate」不成立）、`execution@112`（Option\<Arc\>）、`scheduler_tick_cpu_time@120`（Option\<Arc\>）、`affinity_completion@264`（72B，内含 VecDeque buf 堆指针 @+0）、`wake_batch_next@392`（AtomicPtr，原始指针）、`sched@440`、`state@448`、`reap_signal@456`（均 Arc）。`park_generation` 实测 **@336**。**实测 sched/state/reap_signal 三个 Arc 槽与 wake_batch_next 均在 park_generation 之后** |
| 构造 vs Drop | `ThreadCore::new`（handle/mod.rs:542+）**41/41 字段逐一初始化**；`ThreadHandle`/`ThreadWakeHandle` Drop 仅触达其 2 字段，与构造一致。无字段清单错位 |

**「当前构建实际布局」vs「理论上不保证」**：rustc（nightly-2026-11-13）对 repr(Rust) 按对齐降序重排字段。ThreadCore 含 4/1 对齐字段（`wake_cpu_hint`/`sleep_timer_cpu`: AtomicU32、`execution_reclaimed`/`effective_deadline_active`/`wake_batch_linked`: AtomicBool）→ 实际布局**不等于**声明序（bool/u32 尾移）。本审计的偏移表为声明序 8B 粒度推演；精确值以 DWARF 为准（勘误：DWARF 已取，见 §2.5，bin md5 353007461f21〔快照标签，随构建漂移〕）。理论上 repr(Rust) 跨构建/跨 rustc 版本零保证。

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

偏移推演（声明序，8B 粒度，≈ 值；InboxNode≈72B、AtomicPolicy=40B、ThreadAffinityCompletion≈56B、TaskDeadlineNode=32B、PiWaitState=24B）——**⚠️ 本表为声明序推演（保留作对照，rustc 重排：声明序≠物理序），DWARF 实测偏移与差异清单见 §2.5**（尺寸勘误：InboxNode 实测 64B、ThreadAffinityCompletion 实测 72B、AtomicPolicy 40B ✓、PiWaitState 24B ✓）：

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

**推演结论（⚠️ 本段已被 §2.5 DWARF 勘误部分推翻，以下为原文留档）**：`park_generation.store(next=1)` 落错偏移盖 Arc 槽的**直接机制（B1/B2）不成立**——偏移全历史稳定、且最近 Arc 槽（reap_signal ≈0x1A0）距离写点约 −88B，布局方言漂移量级（±48B）够不到任何 Arc 槽。唯一能产生家族签名的布局向量是 B3 wild-self，而它以野指针为前提。

**勘误后结论（DWARF，bin md5 353007461f21〔快照标签，随构建漂移〕，详见 §2.5.4）**：实测写点 park_generation@336、reap_signal@456（写点在槽**前** 120B，方向与推演相反）；最近 Arc 槽 = sched@440（+104B）。**Arc 槽路径维持排除**（+104B/+80B > ±48B 漂移窗）；**⚠️勘误推翻原判断：指针槽路径翻案**——ordinary_park_generation 写点@360 距 wake_batch_next(AtomicPtr)@392 仅 +32B，落在漂移窗内，B2 可产生「代数=0x1 入原始指针槽」的家族同形签名；且 ±48B 漂移上界来自已被推翻的「声明序+尾移」模型（实测为对齐全局重排），跨方言漂移量无静态上界，B1/B2 由「不成立」降级为「Arc 槽路径排除、指针槽路径未排除」。B3 wild-self 仍以野指针为前提（= 假说 A 子机制）不变。
### 2.5 DWARF 实测勘误（bin md5 353007461f21〔快照标签，随构建漂移：当前 bin md5=2108ce4781e7（2026-12-21 实测）〕，2026-12-21，audit-erratum 就地勘误〔无独立 erratum 文件〕）

> 校准源：starryos ELF DWARF（rustc 1.102.0-nightly (8eb778d04 2026-11-12)，`-Cdebuginfo=2`；全量 dump `/tmp/dwarf_full.txt` 30,499,391 行，grep/awk 查询）。ThreadCore DIE 全 66 个 CGU 一致（byte_size=896、align=8），`reap_signal` 全 CU 同偏移。**rustc 对齐降序重排确认：声明序≠物理序**，本节全部为物理实测值。

#### 2.5.1 reap_signal 实测位置

- `reap_signal` 在 **ThreadCore 内部**（decl#21），实测 **offset 456（0x1C8）**，类型 `Arc<ThreadReapSignal>`（8B；`ThreadReapSignal` 实测 24B：`external_leases@0`、`task_work@8`、`exited@16`）。
- 同名字段另见 `ThreadHandle`/`ThreadWakeHandle`（各 16B）：`core@0` + `reap_signal@8`（同 Arc），与 §2.1 描述一致。
- 原推演 0x1A0（416）偏差 **+40B**；且「写点在 reap_signal 之后约 −88B」的**方向判断相反**（实测写点在 reap_signal 之前 120B）。

#### 2.5.2 ThreadCore 实测物理布局（896B；DWARF 实列 43 个成员，原文档源码计数 41/42，计数差异不影响偏移勘误）

| 实测偏移 | 字段 | 类型 / 槽性质 | 声明序 |
|---|---|---|---|
| 0 (0x000) | pi_wait_nodes | PiWaitNodeStorage(16B) | #1 |
| 16 (0x010) | scheduler_tick_work | SchedulerTickWork(16B)：`gate{state: Atomic<u64>}@0` + `callback@8`，**无 Arc 槽**⚠️ | #10 |
| 32 (0x020) | id | ThreadId(8B) | #3 |
| 40 (0x028) | membarrier_identity | Atomic\<usize\> | #4 |
| 48 (0x030) | runqueue_nodes | RunQueueNodeStorage(40B) | #5 |
| 88 (0x058) | extension | Option\<ThreadExtensionView\>(24B) | #6 |
| 112 (0x070) | execution | Option\<Arc\<ThreadExecution\>\> — **Arc 槽** | #7 |
| 120 (0x078) | scheduler_tick_cpu_time | Option\<Arc\<SchedulerTickCpuTime\>\> — **Arc 槽** | #9 |
| 128 (0x080) | scheduler_tick_work_generation | Atomic\<u64\> | #11 |
| 136 (0x088) | scheduler_tick_observed_ns | Atomic\<u64\> | #12 |
| 144 (0x090) | base_policy | AtomicPolicy(40B) | — |
| 184 (0x0B8) | effective_policy | AtomicPolicy(40B) | — |
| 224 (0x0E0) | effective_key_sequence | Atomic\<usize\> | — |
| 232 (0x0E8) | effective_deadline_ns | Atomic\<u64\> | — |
| 240 (0x0F0) | reap_gate | Atomic\<usize\> | — |
| 248 (0x0F8) | scheduler_activity_gate | Atomic\<usize\> | — |
| 256 (0x100) | scheduler_inbox_deliveries | Atomic\<usize\> | — |
| 264 (0x108) | affinity_completion | ThreadAffinityCompletion(72B)：`waiters: WaitQueue(64B)@0`（内含 **VecDeque buf 堆指针 @+0**）+ `completed_generation@64`（→ ThreadCore+328） | #25 |
| **336 (0x150)** | **park_generation** | **Atomic\<u64\> ★ 写点 wake_state.rs:43/130** | #26 |
| **344 (0x158)** | **park_sequence** | Atomic\<u64\> — **patch4-④ 目标字段 ✓ 实测存在** | #27 |
| 352 (0x160) | rt_lock_depth | Atomic\<usize\> | #28 |
| **360 (0x168)** | **ordinary_park_generation** | **Atomic\<u64\> ★ 写点 wake_state.rs:43/132** | #29 |
| 368 (0x170) | wake_affinity | WakeAffinityState(24B，全整数) | — |
| **392 (0x188)** | **wake_batch_next** | **AtomicPtr\<ThreadCore\> — 原始指针槽（侵入批链）** | #34 |
| 400 (0x190) | sleep_timer_generation | Atomic\<u64\> | — |
| 408 (0x198) | committed_runtime_ns | Atomic\<u64\> | — |
| 416 (0x1A0) | pi_wait_state | PiWaitState(24B) | — |
| 440 (0x1B8) | sched | Arc\<ThreadSchedCell\> — **Arc 槽** | #2 |
| 448 (0x1C0) | state | Arc\<ThreadLifecycle\> — **Arc 槽** | #20 |
| **456 (0x1C8)** | **reap_signal** | **Arc\<ThreadReapSignal\> — Arc 槽** | #21 |
| 464 / 496 / 528 | sleep_timer / deadline_cbs_timer / deadline_zero_lag_timer | 定时器节点(各 32B) | — |
| 560 / 624 / 688 / 752 / 816 | scheduler_tick_work_node / deadline_callback_node / affinity_update_node / deadline_refresh_node / migration_node | InboxNode(64B)×5 | — |
| 880 / 884 | wake_cpu_hint / sleep_timer_cpu | Atomic\<u32\>（align 4） | — |
| 888 / 889 / 890 | execution_reclaimed / effective_deadline_active / wake_batch_linked | AtomicBool（align 1，尾移实锤） | — |

#### 2.5.3 推演 vs 实测差异清单

| 字段 | 推演(声明序 8B) | DWARF 实测 | Δ | 备注 |
|---|---|---|---|---|
| sched | 0x008 | 0x1B8 (440) | **+432** | rustc 重排：decl#2 → 物理 440 |
| scheduler_tick_work | 0x080 | 0x010 (16) | −112 | 且**无 Arc 槽**⚠️（推演「含 Arc gate」不成立） |
| execution | 0x068 | 0x070 (112) | +8 | |
| scheduler_tick_cpu_time | 0x078 | 0x078 (120) | **0** ✓ | 唯一零偏差 |
| state | 0x198 | 0x1C0 (448) | +40 | |
| reap_signal | 0x1A0 | 0x1C8 (456) | +40 | 距写点方向相反（§2.5.4） |
| affinity_completion | 0x1C0 | 0x108 (264) | −184 | 尺寸 56B → 72B |
| park_generation | 0x1F8 | 0x150 (336) | **−168** | ★ 写点 |
| park_sequence | 0x200 | 0x158 (344) | −168 | patch4-④ ✓ |
| rt_lock_depth | 0x208 | 0x160 (352) | −168 | |
| ordinary_park_generation | 0x210 | 0x168 (360) | −168 | ★ 写点 |
| wake_batch_next | 0x288 | 0x188 (392) | **−256** | |

尺寸勘误：InboxNode 72→**64B**、ThreadAffinityCompletion 56→**72B**；AtomicPolicy 40B ✓、PiWaitState 24B ✓。

#### 2.5.4 重做「写点距最近 Arc 槽」算术（DWARF 实测）

- `park_generation.store(next)`（wake_state.rs:43/130）写点 **@336**：最近 **Arc 槽 = sched@440，+104B**（原推演「reap_signal≈0x1A0，−88B」距离与方向均错）；reap_signal@456 = **+120B**；state@448 = +112B。
- `ordinary_park_generation.store(next)`（wake_state.rs:43/132）写点 **@360**：最近 Arc（sched@440）+80B；距 **wake_batch_next(AtomicPtr)@392 仅 +32B**。
- 最近**指针形槽**：高侧 wake_batch_next@392（park_generation 写点 +56B）；低侧 affinity_completion 内 VecDeque buf 堆指针@264（park_generation 写点 −72B）。

**对「布局方言漂移(±48B)够不到 Arc 槽」判断的修正**：

1. **Arc 槽部分：结论保留且余量变大**——写点到最近 Arc 距离 +104B（park_generation）/+80B（ordinary_park_generation），超出 ±48B 漂移窗的余量分别为 56B/32B（原推演余量仅 40B）；漂移落点够不到任何 Arc 槽。
2. **⚠️勘误推翻原判断（指针槽）**：ordinary_park_generation@360 → wake_batch_next(AtomicPtr)@392 仅 +32B，**在 ±48B 漂移窗内**：B2 跨方言漂移可把代数 store(1) 落到 wake_batch_next，**0x1 进入原始指针槽** → 批链遍历/摘链解引用 0x1，与家族签名同形。B2 落点候选由「affinity_completion 尾部 VecDeque」修正为「**wake_batch_next 优先**」。
3. **⚠️勘误推翻原判断（漂移上界）**：±48B 上界来自「布局≈声明序+尾移」模型，实测为对齐全局重排（sched 从 decl#2 移至 440，Δ+432），不同 rustc 方言的 park_generation 物理偏移差**无静态上界**；B2 漂移范围应视为未定，±48B 仅作参考下界。
4. **⚠️勘误推翻原判断（B1）**：B1「38→41 字段插入在 decl#23 后 ⇒ park_generation 偏移不变、写点无害」建立在声明序推演上；全局重排下 3 字段插入可整体改变布局，旧方言写点物理偏移≠336 无法排除。B1 从「无害」降级为「**未定**」（前提仍是 stale rlib 混编这一构建卫生异常，无正证据）。
5. B3 wild-self 结论不变（需野指针先行 = 假说 A 子机制）；NsProxy 对照见 §2.5.5。

#### 2.5.5 NsProxy 实测对照

NsProxy 实测 48B、align 8、**6 槽全 Arc、声明序即物理序**：`uts_ns@0`、`ipc_ns@8`、`pid_ns_for_children@16`（8B 单句柄）、`net_ns@24`、`user_ns@32`、`cgroup_ns@40`。B3 场景中 wild-self +0x150(336) 超出 NsProxy 本体（48B），命中邻接对象、可命中 Arc 槽的原结论不变。

**结论框架影响**：A≈75% / B≈20% / C≈5% 权重维持（DWARF 未给出 B 的正证据，仅修正排除论据算术）；候选 3 排除清单不受影响。§2.4/§0.3 的「B1/B2 直接机制不成立」按本节降级为「Arc 槽路径排除、wake_batch_next 指针槽路径未排除」。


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
- DWARF 勘误确认（bin md5 353007461f21〔快照标签，随构建漂移〕）：**patch4-④ 目标字段实测存在**——`park_sequence@344(0x158)`（Atomic<u64>）、`park_generation@336(0x150)`、`ordinary_park_generation@360(0x168)`，字段名与两处写点（wake_state.rs:130/132）均无误。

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

> **⚠️ 勘误补充（DWARF，bin md5 353007461f21〔快照标签，随构建漂移〕，§2.5）**：本节权重框架维持 A≈75%/B≈20%/C≈5%、候选 3 排除清单不受影响（勘误只修正排除论据的算术，未产生 B 的正证据）。但上表「park_generation 偏移全历史稳定（§2.4）：代数 store 无法按落错偏移机制盖 Arc 槽」一条按 §2.5.4 修正：Arc 槽部分维持排除（实测 +104B/+80B），wake_batch_next 指针槽路径翻案为未排除（ordinary_park_generation +32B 落入漂移窗）；B1 偏移不变性论证失效（物理布局为全局重排）；B′ 行「其直接产出是真指针/计数错乱而非 0x1」修正为「漂移落 wake_batch_next 时产出即 0x1 入指针槽」。

**一句话**：静态审计把「布局共识脆弱」的理论风险坐实为「结构上窄」（4 个 repr(Rust) by-value 类型 + 混编前提），把「0x1 落 Arc 槽」的布局机制**推演排除**；0x1 家族签名的产生仍以野写者（UAF-after-retirement）为最优解释。patch4 的价值在于收窄残余 20%（混编/方言子场景）并消除 0x1 巧合放大器。

---

*附：审计方法备注——本线未执行 cargo/构建（fix-tlb2 独占实验窗口）；偏移表为代码推演（声明序 8B 粒度），「当前构建实际布局」需 DWARF/反汇编旁证后校准（✅ 已由 §2.5 DWARF 勘误完成校准，bin md5 353007461f21〔快照标签，随构建漂移〕）。WTRACE/NSCTOR/NSDROP 插桩宏干扰已排除（wake_state.rs:43/130/132 为原始逻辑，周边无插桩）。*
