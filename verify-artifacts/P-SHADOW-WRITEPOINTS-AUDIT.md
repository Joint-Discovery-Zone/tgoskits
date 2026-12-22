# P-SHADOW-WRITEPOINTS-AUDIT — 合法写点独立枚举（第二份，防锚定）

审计人：cow-retire-audit（子代理，tree-eef2e439d2f4c843 / probe8-impl 协作子线）。
目的：P-SHADOW（影子槽写者抓捕器）要求合法写点在同一临界区内同步影子副本；本清单独立枚举全部合法写点，供 lead 与 cow-reap 的清单做双清单 diff。**未参考 cow-reap 的清单**（防锚定）。
方法：纯静态只读；零改码零构建。范围：① `CowPageIndexEntry.owner` 槽；② starry-signal 四受害槽（proc、actions_slot、children-Weak、group_exit）。

## 0. 基线与行号

- 快照：HEAD `5bd648d37` 附近工作树，2026-12-22 13:44–13:50 (+08)。
- `page_index.rs` 808 行，md5 `2c997446aaa0f78c6955bd3a4b94a5b0`（含 PROBE7 nshist + PROBE8 P-IDX 探针；探针只读受害槽，不产生合法写点，见 §3）。
- `cow.rs` 4256 行（行号未变）；`signal/src/api/process.rs` 620+ 行、`thread.rs`、`api/group_exit.rs`、`kernel/src/task/process/topology.rs` 按当前树。
- 互斥语义：COW 侧全部在 `Arc<RawSpinLock<CowPageIndex>>`（`pages`）的 `lock_irqsave()` 临界区内；signal 侧为 `RawSpinLock`（actions_slot/pending/status 用 `lock_irqsave()`，children 注册表用裸 `.lock()`）+ topology 的 `tg: Mutex`。全范围**无 RCU**。

## 1. 槽位字节语义（影子挂载面）

| 槽 | 位置 | 槽字节 |
|---|---|---|
| `CowPageIndexEntry.owner` | `Node.entry.owner`，`OWNER_SLOT_OFF = offset_of!(Node,entry)+offset_of!(CowPageIndexEntry,owner)`（page_index.rs:511-512） | `CowPageIndexOwner` = `Pending(Arc<PageObject>)` / `Published(Weak<PageObject>)`，单指针宽 + 判别式 |
| `proc` | `ThreadSignalManager.proc: Arc<ProcessSignalManager>`（thread.rs:73） | Arc 指针 8B |
| `actions_slot` | `ProcessSignalManager.actions_slot: RawSpinLock<Arc<RawSpinLock<SignalActions>>>`（process.rs:65） | 锁内 Arc 指针 8B |
| `children-Weak` | `ProcessSignalManager.children: RawSpinLock<Vec<(u32, Weak<ThreadSignalManager>)>>`（process.rs:71） | Vec 头（ptr/cap/len）+ 每记录 (u32 tid, Weak 指针 8B) |
| `group_exit`（句柄） | `ProcessSignalManager.group_exit: Arc<GroupExit>`（process.rs:54）；`Process.group_exit`（topology.rs:115） | Arc 指针 8B（两处独立槽） |
| `group_exit`（决策） | `GroupExit.status: RawSpinLock<Option<i32>>`（group_exit.rs:13） | Option<i32>（非指针槽；一次发布） |

## 2. §A：`CowPageIndexEntry.owner` 槽合法写点（page_index.rs，全在 pages 锁内除注明）

| # | 函数:行号 | 锁/RCU 上下文 | 写种类 | 说明 |
|---|---|---|---|---|
| A1 | `CowPageIndexReservation::try_with_capacity` page_index.rs:66-71（`Box::try_new(Node { entry: None, ... })`） | **无锁**（设计：锁外预分配；cow.rs:404、:587 在两个加锁周期之间构造） | 初始化（清空态 entry=None，owner 槽=0 零 niche） | :73 `nshist_log` 只写 PROBE7 静态环，非受害槽 |
| A2 | `insert_reserved` page_index.rs:365（`node.entry.replace(entry)`） | pages 锁内（cow.rs:407 `ensure_published_reserved`、:590 `insert_pending_reserved` 调用） | 交换（整 entry 覆写，owner 槽随换值） | 写值来源：`CowPageIndexEntry::pending` cow.rs:131-137 / `published` cow.rs:139-145（构造值，落槽即 A2） |
| A3 | `insert_reserved` page_index.rs:366（`reservation.retired_owner = Some(retired.owner)`） | 同 A2 临界区 | 转移（被顶替 entry 的 owner 进 `retired_owner` 槽） | A2 返回值流；仅在节点重用路径触发 |
| A4 | `ensure_published_reserved` page_index.rs:402-405（`core::mem::replace(&mut node.entry_mut().owner, Published(Arc::downgrade(page)))`） | pages 锁内（cow.rs:405-408，ensure_weak_page_identity 循环） | 交换（Pending→Published；旧 owner 返回） | 旧值经 cow.rs:416-417 `pages_bury_owner` 转移 |
| A5 | `publish` page_index.rs:431-434（`core::mem::replace(&mut entry.owner, Published(...))`） | pages 锁内（cow.rs:367-370 `publish_page_object`） | 交换（Pending→Published；旧 owner 返回） | 旧值经 cow.rs:371 `pages_bury_owner` 转移 |
| A6 | `bury_owner` page_index.rs:180-181（`self.graveyard.retired_owner = Some(owner)`） | pages 锁内（cow.rs:96-98 `pages_bury_owner`，单次 lock_irqsave） | 转移（owner 入墓园 `retired_owner` 槽） | 槽已占→整值溢出返回，调用方**锁外** drop |
| A7 | `absorb` page_index.rs:114-118 | pages 锁内（`bury`→`absorb`，cow.rs:90-93） | 转移/清空（`other.retired_owner.take()` 清空 other 槽；`self` 槽已占则整值溢出返回） | 另 :103-112 只写链指针（right/left 槽），不涉 owner 槽 |
| A8 | `take_graveyard` page_index.rs:189-191（`mem::replace(&mut self.graveyard, empty())`） | pages 锁内（cow.rs:84-88 `pages_drain`） | 交换（retired_owner 槽随整个 reservation 互换→置 None） | 返回值随后**锁外** drop（cow.rs:87-88） |
| A9 | `CowPageIndexReservation::empty` page_index.rs:54-60 | 无锁（const 构造/替换值） | 清空初始化 | A8 的替换值 |
| A10 | `Node::drop` page_index.rs:123-127 + `CowPageIndexReservation::drop` page_index.rs:129-137（迭代摘链逐 drop，entry→owner Arc/Weak 隐式销毁） | **锁外**（设计：graveyard drain 锁外；cow.rs:92/98 溢出 drop 锁外） | 销毁（槽生命周期终结；引用计数写/可能释放 PageObject） | 影子在此**撤销**而非同步 |
| A11 | 测试 page_index.rs:670（`.owner = Published(...)`） | 测试进程无锁 | 交换 | axtest 构建专用，生产写点不计；若 P-SHADOW 跑测试需单独同步 |

**注意（非写点）**：`discard_pending` page_index.rs:449 把整节点 Box 移入退役链——owner 槽字节**不写**（随盒转移），终结在 A10；`retire()` :85-96、`absorb` :101-113 只写 left/right 链槽；`insert_pending_reserved` :387 的 `CowPageIndexEntry::pending(page)` 只构值不落槽（落槽=A2）。

## 3. §B：starry-signal 受害槽合法写点

### B1 `proc`（ThreadSignalManager.proc，thread.rs:73）

| # | 函数:行号 | 锁上下文 | 写种类 |
|---|---|---|---|
| B1.1 | `new_with_blocked` thread.rs:117-128（`proc: proc.clone()` :119，Arc::try_new 结构字面量） | 无锁（构造期，对象未共享） | 初始化 |
| B1.2 | `Drop for ThreadSignalManager` thread.rs:95-102（字段隐式销毁） | 无锁（对象独占）；Drop 体 :100 先经 `self.proc.unregister_child`（children 锁内）再销毁字段 | 销毁 |

无其它写点（无重绑定）。SLOTHANDLE S3（thread.rs:154/177/462）为只读解引用前检查。

### B2 `actions_slot`（process.rs:65）

| # | 函数:行号 | 锁上下文 | 写种类 |
|---|---|---|---|
| B2.1 | `ProcessSignalManager::new` process.rs:124（`RawSpinLock::new(actions)`） | 无锁（构造期） | 初始化 |
| B2.2 | `reset_actions_for_exec` process.rs:437（`core::mem::replace(&mut *self.actions_slot.lock_irqsave(), replacement)`） | actions_slot 锁临界区内（临时 guard 至语句末） | 交换（execve 解绑共享表，换入新 Arc） |
| B2.3 | `ProcessSignalManager` Drop（字段隐式销毁） | 无锁（独占） | 销毁 |

关联但**不写槽**：:439 `drop(previous)`（旧 Arc 最后引用，锁外）；:159-167 `actions()`（锁内 Arc::clone，写控制块）；:396 `reset_actions`、:491 `actions[signo]=act`（经**内层** `RawSpinLock<SignalActions>` 写表内容，非本槽）。

### B3 `children-Weak`（process.rs:71；槽=Vec 头+缓冲区 (u32,Weak) 记录）

| # | 函数:行号 | 锁上下文 | 写种类 |
|---|---|---|---|
| B3.1 | `new` process.rs:126（`RawSpinLock::new(Vec::new())`） | 无锁（构造期；空 Vec 无缓冲） | 初始化 |
| B3.2 | `register_child` process.rs:195（`replacement.append(&mut children)`） | children 锁内（:189 `children.lock()`；**同时持 actions 锁** :187-188） | 转移（批量搬移，源 len→0；旧缓冲留死字节） |
| B3.3 | `register_child` process.rs:196（`replacement.push((tid, child))`） | 同 B3.2 临界区 | 初始化新记录（经 :197 swap 后成为受害缓冲） |
| B3.4 | `register_child` process.rs:197（`core::mem::swap(&mut *children, &mut replacement)`） | 同 B3.2 临界区 | 交换（**Vec 头整换，缓冲区身份变更**） |
| B3.5 | `unregister_child` process.rs:250（`children.swap_remove(index)`） | children 锁内（:239，裸 `.lock()`） | 清空/转移（尾记录搬入被删槽 + len−1；被删槽变死字节） |
| B3.6 | `rename_child` process.rs:451（`entry.0 = new_tid`） | actions 锁（:447）+ children 锁（:448） | 改值（记录**半写**：u32 tid 半，Weak 半不动） |
| B3.7 | `ProcessSignalManager` Drop（Vec 缓冲隐式释放） | 无锁（独占） | 销毁 |

关联但**不写槽**：:205 `drop(replacement)`（旧缓冲锁外释放）；:254 `drop(removed)`（最后 Weak drop 可释放目标，锁外）；:220 `snapshot.extend(...)` 写本地 snapshot；:231 死子时经 `unregister_child`→B3.5。SLOTHANDLE S4（:240-243）只读。

### B4 `group_exit`

| # | 函数:行号 | 锁上下文 | 写种类 |
|---|---|---|---|
| B4.1 | `ProcessSignalManager::new` process.rs:122（参数 move-in） | 无锁（构造期） | 初始化（Arc 槽①） |
| B4.2 | `Process` 构造 topology.rs:514-521（`try_arc(GroupExit::default())` + 字段 :521） | 无锁（构造期） | 初始化（Arc 槽②） |
| B4.3 | `GroupExit::begin` group_exit.rs:23（`*current = Some(status)`） | `status.lock_irqsave()` 临界区（:19）；调用方分别持：process.rs:327 `complete_fatal_signal`（actions/disposition 锁，经 publish_with_targets :305）；topology.rs:379 `exit_thread`（`tg.lock()` 线程组 Mutex :370）；thread.rs:667 `begin_group_exit`（经 publish_with_targets→actions 锁；注释 :658-659「disposition lock」） | 一次性发布（Some 后不可变） |
| B4.4 | 两处 Arc 槽随宿主 Drop 隐式销毁 | 无锁（独占） | 销毁 |

关联只读：:386 `group_exit_status`、topology.rs:420 `group_exit_state`（clone，写控制块不写槽）、:374/:482 status 读。

## 4. 易漏点 Top-N（影子同步最易被漏的写点）

1. **`core::mem::swap` 换容器**（process.rs:197）：受害缓冲区身份整体互换。影子若按缓冲区地址挂载必须跟随 swap；只同步「新内容」而不同步「新指针」即永久失同步。
2. **`swap_remove` 搬尾记录**（process.rs:250）：一次删索引却**写另一个受害槽**（尾记录搬入被删槽）+ len−1 留死字节。影子按 len 还是按 capacity 取槽集必须与此一致。
3. **`entry.0 = new_tid` 半写**（process.rs:451）：记录内 u32 半写；若影子按整记录 (u32, Weak) 比对，这是合法写但只写一半——diff 工具最易漏列。
4. **drop 隐写家族**：`drop(replacement)`（process.rs:205）、`drop(removed)`（:254）、`drop(previous)`（:439）、链/node drop（page_index.rs:123-137）、cow.rs 溢出 drop（cow.rs:92/98）。drop 不改槽值但**终结槽生命周期**；影子须在此撤销，否则复用即误报洪水。
5. **`mem::replace`/`Option::replace` 返回值语义**：page_index.rs:365/:402/:431/:437/:190——旧值被「取走」而非「赋值」，`grep "&mut .*="` 搜不到；必须按 `replace(` 全模式扫。
6. **`append` 批量转移后的死字节**（process.rs:195）：源 Vec len=0 但缓冲仍持旧 Weak 值直至 :205 释放；影子若扫描缓冲而非 len 内槽即误报。
7. **`ptr::write` 隐藏写**：本范围**零命中**（page_index.rs/cow.rs/signal api 均无；`node_dump` :539、`owner_check` 输入 :223 为裸指针**只读**）。但结论仅限本范围（见 §5）。
8. **Vec 头 Drop 整缓冲释放**（B3.7/B2.3）：同 4，撤销影子。
9. **探针自身**：P-IDX（page_index.rs:218-242）、nshist（:73/:125/:465-472 只写静态环）、SLOTHANDLE（process.rs:86-110）——全部不写受害槽，**无需影子同步**；P-SHADOW 自己的影子写必须插在 A1-A8/B1-B4 各临界区内。

## 5. 覆盖声明与遗漏风险自评（诚实边界）

**覆盖声明**：
- page_index.rs 全文逐段读过（808 行），owner/entry 写点以全模式 grep（`owner|entry|replace|mem::|ptr::write|swap|take`）兜底 + 逐函数核对，§A 为全集（生产代码）。
- process.rs 全文（1-620）逐行读；thread.rs 以 `proc` 全 grep + Drop/构造/begin_group_exit 区段核对；group_exit.rs 全文；topology.rs group_exit 全 grep + 关键区段（:360-430、:505-530）。
- signal/src 全目录 grep `children`/`actions_slot`/`group_exit`/`proc:` 确认无第四写者；children 字段虽 `pub(crate)`，全 crate 写点收敛于 process.rs 三处。

**遗漏风险自评**：
1. **cow.rs 未逐行通读**（4256 行）：owner 相关靠全模式 grep + 上下文抽查。若存在宏展开/derive/`DerefMut` 间接写 entry.owner 可能漏——但 `CowPageIndexEntry` 为普通结构（cow.rs:125-160），无 IndexMut/Deref 实现，风险低（~5%）。
2. **tests/axtest 路径未穷尽**：§A A11 已知一处；cow.rs 测试区、signal/tests 可能有构造性直写（测试内存不受生产影子约束，但 P-SHADOW 跑自测时需豁免）。
3. **`park`/内核其它域的野写**（0x1 真凶候选）**不在本清单**——那是 P-SHADOW 的抓捕对象而非合法写点，无需同步，恰恰要靠影子失配去抓。
4. **布局假设**：owner 槽偏移以 `offset_of!` 编译期锚定（page_index.rs:511-512）✓；children Vec 记录布局 `(u32, Weak)` 为 repr(Rust)——若跨编译单元影子按字节比对，须先做 DWARF/offset_of 确认（WAKESTATE §2.5 教训）。
5. **锁语义**：children 注册表用裸 `.lock()`（非 irqsave）——B3.2-B3.6 的影子同步必须保持同锁同临界区，且不得在 IRQ 上下文介入该表（现有代码均任务上下文）。
6. 本清单在 2026-12-22 13:44 快照上编制；page_index.rs 正被 fix-tlb2/probe 系并发修改，行号可能漂移（以函数名+写点表达式定位）。
