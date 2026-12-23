# WRITER-CANDIDATES：T4 写者静态枚举（(state,flags) 形 16B 小整数对写入函数）

> fix-tlb2 · 2026-07-25 10:35（北京时间 2026-12-23 18:35）。任务=T4 写者静态枚举（tree-eef2e439d2f4c843）；只读静态+ELF 定性。
> fix5 输入数据（lead/fix3-writer2）：3/13 HIT、同断点 0xffffffff80752f86 ×4；毒值对纹理 E1 [0x1,0x0]、E2 槽字 0xfff、E3/E4 [0x1,0x1000]、E5 [0x1,0x1]（N 非单调 → 游标说否）。

## 0. 断点 0xffffffff80752f86 定性（先行澄清，影响后续解读）

**= `Arc<FrameAllocation>::drop_slow` 内 `lock decq (%rax)`（fix5 构建基址漂移；= fix4 的 0xffffffff80752e66 同一条指令）**——ELF symtab 钉函数边界，指令字 `f0 48 ff 08`。
**这是受害者落点（毒值当 strong 计数器解引用的 #PF 处），不是写者存储指令。** 「同断点 ×4」=4 次毒值踩落同族，写者仍未被动态截获——静态点名必要性由此而立。若 arena 探针是在此地址断下，它监视的是受害者而非写者；建议探针域改盯「槽被写」事件（watchpoint 语义）。

## 1. 毒值对形态解读

首字恒 **0x1**；次字 ∈ {0x0, 0x1, 0x1000, 0xfff}。
- **0x1 = `registration_state(0, Attached)`**：IrqWaitNode 状态词打包 `(generation<<2 | phase)`（cell.rs:36），gen=0/phase=Attached=1 ⇒ 0x1——**fix3-writer2 自家 P-IRQCELL 探针把此形定义为 stomp-residual**（cell.rs:140 `state_is_stomp_residual`：`(state&3)==3` 或 `gen==0`）。
- 次字 0x1000=PAGE_SIZE、0xfff=PAGE_OFFSET_MASK（页常量）；0/1=布尔/枚举低位。两种解读：①同结构 (state, 另一字段) 对；②**跨对象对**（首字=某对象状态词 0x1，次字=邻对象首词 0x1000/0xfff=页域长度/掩码字段）。

## 2. 候选清单（模板匹配候选，非定罪）

| # | 写入函数 | 位置 | 形态匹配理由 | 可达性 | 受害面交集 | 置信 |
|---|---------|------|------------|--------|-----------|------|
| C1 | **IrqWaitNode 状态词写点族**：`reserve`(cell.rs:110)、`stomp_defend`(150)、`cancel`(164)、`begin_notification`(185)、`finish_notification`(224)、`IrqWaitNode::new`(103) | components/ax-task/src/sync/irq/cell.rs | 0x1=registration_state(0,Attached) 残值与 P-IRQCELL 哨兵定义**逐位吻合**；状态词正是「state」字 | fork 风暴/boot/风暴中段的 IRQ 通知都在打这些 CAS/store；**驱动/异步用户=vsock irq_runtime、queue_runtime/notify、ktimer、delivery/work.rs（用户怀疑面全中）** | IrqWaitCell/IrqWaitNode state 词=lead 点名受害面 ✓ | 0.50 |
| C2 | **IrqWaitCell.waiter 指针写点**：`register`(435, CAS @453)、`publish_cell_owner`(247)、`take_cell_owner`(251) | 同上 | waiter 槽存 sentinel（`WaiterSentinel{_tag:1/2/3}` 静态小整数指针，cell.rs:49-51）——**sentinel 小整数纹理**与 {1,N} 第二字形合；指针槽+状态词相邻=16B 对面 | 每次 IRQ 注册/通知都触碰；并发窗口大 | 同上（cell 在 net/ktimer/work 堆对象内） | 0.35 |
| C3 | **页域长度/掩码写点（跨对象对假设）**：CowPageIndex Node 插入/retire（page_index.rs）、页长度/掩码字段写 | os/StarryOS/kernel/src/mm/aspace/backend/cow/page_index.rs | 次字 0x1000/0xfff=PAGE_SIZE/PAGE_OFFSET_MASK 页常量纹理；若对跨对象，次字=邻对象长度/掩码首词 | fork200/mixed 全程页索引高频写 | FrameAllocation/_anchor 族=页域对象 ✓ | 0.25 |
| C4 | `PiWaitState::begin`（top/granted 同址两连写 0/0 + generation 自增） | components/ax-task/src/thread/pi.rs:153-166 | 同址 16B 对写形态在（0/0 对），但值纹理=生成数计数、无 0xfff/0x1000 | PI 锁风暴中可达 | PI 等待节点=task 域受害面 | 0.12 |
| C5 | wait_queue 等待者状态词写点 | components/ax-task/src/sync/wait_queue.rs | (state,flags) 双字形态在；值纹理未核 | 调度风暴高频 | WAKESTATE 域 | 0.15 |
| C6 | Task 状态机 state/flags 双字写点（含原子 RMW） | components/ax-task/src/thread/handle/mod.rs 等 | 形态在；值纹理未核 | 全程 | task 域 | 0.10 |

**排除清单**：rcs ArcInner 构造写（rcs/arc.rs:441/609/704/832 只产 (1,1)/(0,1)，无 {1,N}）；`Layout{size,align}`（顺序为 (size,align)=(0x1000,1) 形，与观测 (1,0x1000) 相反）；drm 0xffff 系（无 16B 小整数对形态）；Weak::new 哨兵 usize::MAX（≠0x1）。

## 3. 与 fix3-writer2 r4 arena 动态定罪的交叉验证设计

1. **探针域（按本清单排布）**：C1 六个写点全打「写者函数名+新旧值+epoch」（尤其 `stomp_defend`/`begin_notification` 的 state.store 与全部 CAS 失败/成功双侧）；C2 的 waiter CAS/publish 双点同打。
2. **watchpoint 语义修正**：断点盯「槽被写」而非 drop_slow 落点（§0）。
3. **跨对象对检测**：命中 {1,N} 时连带 dump 槽 ±16B 邻词——若邻词与 0x1000/0xfff 页常量域重合 → C3 升权。
4. **C1 判别器**：命中 state 半的低 2 位分布（应 ∈{0,1,3}=phase 位域）+ gen 域是否恒 0（stomp-residual 形）；若成立，写者=**IrqWaitCell 状态机某写点**点名成立。
5. **C3 判别器**：次字值域与页域常量集（0x1000/0xfff/0x200000/0x40…）的重合率。

## 4. 用户疑虑回应（「并发/异步驱动是写入函数」）

C1/C2 的全部用户都在**驱动/异步回调路径**：net/ax-net vsock irq_runtime（event: IrqWaitCell，net/ax-net/src/device/vsock/irq_runtime.rs:179）、queue_runtime/notify.rs:7、ax-task ktimer（sched/system/cpu/remote/ktimer.rs:19）、异步 work 交付（runtime/delivery/work.rs:20）——IRQ 通知→cell CAS→状态词写 = 用户猜测的「并发/异步/驱动写入路径」，静态面已实证存在，动态定罪待 r4 arena 探针按 §3 排布。

## 5. 升权（本轮新增，C0=新头号）：ThreadReapSignal {exited, external_leases} 对

**布局实证**（components/ax-task/src/thread/handle/mod.rs:366-370）：
```rust
struct ThreadReapSignal {
    exited: AtomicBool,          // @0（8B 槽）
    external_leases: AtomicUsize, // @8
    task_work: Option<Arc<TaskWorkDoorbell>>, // @16
}
```
**逐位纹理吻合**：观测对 {0x1, N} =（**exited=true=0x1**，external_leases=N）——
- 首字恒 0x1：`ThreadReapSignal::mark_exited`（mod.rs:439-440）`exited.store(true, Release)` = **全库恒值 0x1 首字的唯一结构性来源**；
- 次字 N∈{0,1,0x1000,0xfff}：**external_leases 租约计数**（`acquire_external_lease` mod.rs:449 fetch_add / `release_external_lease` mod.rs:457 fetch_sub），fork 风暴下一个 wake-handle 租约一个计数——0/1/4095/4096 量级纹理 ✓✓；E2 槽字 0xfff=计数 4095。
- E1 (1,0)=exited 后租约清零；E5 (1,1)=exited 后余一租约（迟到 handle 未放）；E3/E4 (1,0x1000)=exited 时 4096 租约在手。

**写者函数点名（用户死命令）**：
| 函数 | 位置 | 写什么 |
|------|------|--------|
| **`ThreadReapSignal::mark_exited`** | mod.rs:439（调用方 **runtime_accounting.rs:58 退出核算路径**） | 首字恒 0x1 |
| **`acquire_external_lease` / `release_external_lease`** | mod.rs:449 / 457 | 次字 N（租约 RMW） |
| `core::ptr::read(&handle.reap_signal)` 句柄搬运 | mod.rs:181 | 8B 位拷贝（stale 句柄的搬运口） |
| `ThreadReapSignal` 初始化 | mod.rs:433 区 | (false, 0) 对 |

**机制（与「并发/异步」疑虑合流）**：`Arc<ThreadReapSignal>` 块随线程退役释放→复用为 NsProxy/FrameAllocation→**迟到的退出核算/延迟租约释放**（ThreadWakeHandle::drop 在硬 IRQ/deferred 路径，task_work/doorbell 异步）把 (exited=1, leases=N) 写进复用块 = UAF-after-retirement。**PARKGEN-REAP 三机制（deferred_work 1 件/轮收割、Unavailable requeue、idle 粘滞）正是把窗口拉宽的迟到性来源**——用户猜「异步/驱动」切中：异步面=deferred task_work/reaper 路径。
**几何校验项（交 r4 探针钉一次）**：信号头写点在其 Arc 块 data+0x00（块基址+0x10）；受害槽 [COWANCHOR] 记录=alloc+0x10——两种坐标（块/对象）换算须按勘误规范显式对齐后再判 offset 是否严丝合缝。

**改判排序**：C0 0.55（ThreadReapSignal 对）＞C1 0.40（IrqWaitNode 状态残值说保留为并行解释）＞C2 0.30＞C3 0.20＞C5 0.15＞C4 0.12＞C6 0.10。

## 6. 交叉验证设计（更新，喂 fix3-writer2 r4 探针域）

1. 探针点位优先级：**mark_exited（439）/ acquire·release_external_lease（449/457）/ mod.rs:181 句柄搬运**——每点打「函数名+新旧值+epoch+块基址」；命中 {0x1,N} 对=写者点名成立。
2. §3 的 C1 IrqWaitCell 六写点维持第二优先（并行解释）。
3. watchpoint 语义盯「槽被写」；命中时 dump ±16B 邻词验几何对齐（§5 校验项）。
4. 判别器：若 C0 成立，次字应与 `external_lease_count()` 同时刻读数一致（探针旁证）；若 C1 成立，state 半低 2 位 ∈{0,1,3}。
