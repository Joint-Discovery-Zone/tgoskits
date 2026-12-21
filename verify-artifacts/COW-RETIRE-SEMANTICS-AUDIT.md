# COW-RETIRE-SEMANTICS-AUDIT — CowPageIndex 退役链语义静态审计（三写者候选定罪/排除）

审计人：cow-retire-audit（子代理，tree-eef2e439d2f4c843）。
审计对象：`os/StarryOS/kernel/src/mm/aspace/backend/cow/page_index.rs`（退役链/延迟释放语义）+ `os/StarryOS/kernel/src/mm/aspace/backend/cow.rs` 中全部 retire/absorb/bury/drain 调用面。
方法：纯静态（只读代码）；不动任何源码/证据文件。

## 0. 基线与行号说明

- 基线 = HEAD `e5105b9a2` + 已提交补丁②（`2e1c528dc`，CowPageIndexReservation::empty()/retire() leak guard/absorb()/graveyard）+ **未提交** IDXTREE 诊断探针（+24 行，`link_check`/`node_dump` 插入 `lower_bound`，由并发 fix-tlb2 会话在审计期间加入）。
- 行号快照：`page_index.rs` 708 行，md5 `f30b0fab2596d14b62ce500d3e5e8403`，2026-12-21 16:39 (+08)。若探针日后移除，206 行之后的行号回移约 9 行、426 行之后回移约 24 行；引用时以函数名为主。
- 结构布局（与崩溃现场一致）：`Node { entry: Option<CowPageIndexEntry> @0x00–0x1F, left: Link @0x20, right: Link @0x28, height: usize @0x30 }`，`size_of::<Node>() == 56B`（0x38；`node_dump` 取 7×usize=56B 恰为整节点，`d[4]=left@0x20`、`d[5]=right@0x28`、`d[6]=height@0x30`）。
- 背景 corruption：AVL 节点 left/right 槽（`Option<Box<Node>>`，None=0x0）出现 0x1 非法值 → `CowPageIndex::prune_one` 的 `lower_bound` 遍历 #PF（ELF 0x808b68a0 `cmpl $0x2,(%r8)` r8=0x1）。既有前提：树 API（insert_node/remove_node/rotate/take_min）内部无 0x1 来源；全库 pages 访问 lock_irqsave。

## 1. 候选①：跨域 stale &mut 写（UAF-write 把别处字段值写进 Node 槽）

**判定：需运行时证据——机制上是唯一可行的写者类，但写者不在 COW 域内，静态无法点名到具体写点。**

域内排除（COW 域自己不可能产生 0x1）：
- `left/right` 两个 Link 槽的**全部**写点均为 Box 所有权移动（take/replace/挂链），不存在标量写：
  - `page_index.rs:92-93`（retire 挂链：`node.right = self.retired.take(); self.retired = Some(node);`）
  - `page_index.rs:102-103`（absorb 的 prepared 旁路挂链）、`:108-110`（absorb 逐节点拼接：`chain = node.right.take(); node.right = self.retired.take();`）
  - `page_index.rs:126`（Drop 摘链：`self.retired = node.right.take();`）
  - 旋转/平衡（`rotate_left`/`rotate_right`/`rebalance`/`insert_node`/`take_min`/`remove_node`，`page_index.rs:445-545`）全部是 `take()`/赋值 Box。
- 域内唯一标量写入节点内存的是 `node.height = 1`（`page_index.rs:343`）与 `Node::refresh()` 的高度刷新——都落在 `height @0x30` 槽，**不落** left/right（0x20/0x28）。
- `cow.rs` 的 unsafe 写全部针对**物理帧内容/页表**，无一写 Node 堆内存：`cow.rs:616-621`、`:751-756`、`:1050`、`:1226-1258`（帧拷贝/初始化）、`:1473-1475`（`unsafe { deferred.reclaim() }` 回收未发布页表层）、`:3283/:3394`（测试专用 `write_volatile(0x5a)`）。
- `cow.rs:821` `core::mem::forget(core::mem::take(pages))`：回滚不完整时**故意泄漏** `Vec<(VirtAddr, Arc<PageObject>)>`（防悬挂 PTE 再引用帧），方向是「泄而不释」，不产出可复用槽。

机制可行性与外部写者：
- Node 经 `Box::try_new`（`page_index.rs:65-71`）从内核堆分配、在 `pages_drain`（`cow.rs:82-88`，锁外 `drop(graveyard)`）归还堆。56B 槽释放后可被任意域复用；反之异域 UAF 写者的悬挂指针可指向复用后的 Node——**双向都成立**，且跨域互斥无法在本模块内建立。
- 0x1 字面值的域外来源（与 WAKESTATE-LAYOUT-AUDIT §1.3 一致）：`NonNull::dangling() = 0x1` 约定（dma 空页）、IDA 占位哨兵（`ida_alloc_range` 的 `__xa_store` marker = dangling()=0x1）、`park_generation` 代数起步值=1。三者任一被落错槽即得同形签名，无法从崩溃值反推写者身份。
- 与 NSPROXY-PANIC-FORENSICS 探针数据吻合：`prune_one` 0x1 命中 2 次、`drop_slow` 0x1 命中 13 次——0x1 同时出现在 COW 索引域和 drop_slow（Arc drop）域，支持「同一批野写/复用事件跨域落点」而非 COW 域内逻辑错误。

结论：COW 退役链语义**不能**产生 0x1；0x1 必由域外写者（或域外释放后的堆复用+悬挂写）产生。写者身份定位需要运行时证据（见 §5 建议 3 的 alloc/free/复用打桩判别法）。

## 2. 候选②：退役链别名双释放（同一 Box 双入链 → Drop 双 free → 复用）

**判定：不可行（安全 Rust 所有权唯一性直接排除；无任何双入链路径）。**

- 链入点只有两处：`retire()`（`page_index.rs:83-94`）与 `absorb()`（`page_index.rs:99-118`）。`Box<Node>` 按值移动：同一 Box 不可能进入两条链或同链两次。
- `retire()` 的入参全部来自 `self.remove(key)`（唯一所有权返回值）；`absorb(other)` 合并的 `other` 是被 move 的独立 `CowPageIndexReservation`，其链与 `self` 的链天然不相交。若两链共享节点需要**先前已存在的双重所有权**——那是另一个独立 bug，不属于 retire/absorb 合并逻辑。
- 拼接逐节点 `take()` 挂链（`page_index.rs:108-110`）：即使链上人为造环，`chain = node.right.take()` 会把环剪断（后果是丢节点/泄漏，不是双释放）。
- `Drop for CowPageIndexReservation`（`page_index.rs:121-128`）是**迭代**摘链（`while let Some(mut node) = self.retired.take() { self.retired = node.right.take(); }`），每个节点被 drop 时 left=None、right 已 take，链深任意也不会递归爆栈或二次释放。
- `absorb` 的 prepared 旁路（`page_index.rs:100-104`）绕过 `retire()` 的卫直接挂链，但 prepared 只能来自 `try_with_capacity(1)` 的全新叶子节点（left/right=None，`page_index.rs:62-77`），不可能携带子树或别名。
- `retired_owner` 合并（`page_index.rs:112-117`）单槽语义：`self` 已有则返回 `other` 的作溢出（调用方锁外 drop，`cow.rs:91-93` `drop(overflow)`），无双持。

## 3. 候选③：漏卫语义（「linked node」卫不查父指针，leaf 可过卫但仍在树上）

**判定：不可行（卫的缺口真实存在，但在当前调用面不可达）；记为防御缺口，建议加固。**

- 卫的位置与形态：`page_index.rs:84-91`——`if node.left.is_some() || node.right.is_some() { warn!("COW retire of a linked node leaked it instead of freeing"); core::mem::forget(node); return; }`。确实只查自身子指针、不查「是否有父节点仍指向它」：一个仍挂在父下的**叶子**节点（left=right=None）可过卫进链 → 后续 Drop 释放 → 父槽悬垂 → 正是「树节点与退役链双属→双释放」的形态。
- 但该形态要求同一个 `Box<Node>` 同时被「调用者 Box 所有权」和「树上父节点的 Link」持有（双重所有权），安全 Rust 所有权模型直接禁止；关键是 `remove_node`（`page_index.rs:516-545`）在**所有分支**都先 `take()` 掉被删节点的左右槽再返回：
  - Equal 分支（`:519-534`）先 `(root.left.take(), root.right.take())`；`(None, right) => (right, Some(root))`、`(left, None) => (left, Some(root))` 两分支 root 的 left/right 已被 take 为空；两子分支 `take_min(right)` 摘下 successor（`take_min` `:506-514` 保证 removed 节点 left=None、right 被 take 进返回链）后 `successor.left = Some(left); successor.right = right;` 重建，root 同样空槽返回。
  - 递归分支（`:521-530`）`remove_node(root.left.take(), key)` 先把子树从父槽**移出**再递归，`removed` Box 全程唯一持有，返回后父槽回填新 Link。
  - 叶子场景 `(None,None)` 命中第一个模式 `(None, right=None)` → `(None, Some(root))`：父槽在递归入参处已 take，返回的 root 是完全断开的唯一 Box。
- 三个 retire 调用点全部经 `remove()`：`prune_one` `page_index.rs:290-293`（`reservation.retire(self.remove(key).expect("selected COW node is still present"))`）、`insert_reserved` `:338`（`reservation.retire(self.remove(key).expect("overlap was validated"))`）、`discard_pending` `:424`（`retired.retire(self.remove(key).expect("pending COW node was validated"))`）。因此「叶节点过卫但仍在树上」在当前代码不可达，该卫实际是**死防御**（正常路径永远不触发 `mem::forget` 分支）。
- 残余风险是语义性的：卫与注释（`:85-87` "a retired node must already be unlinked"）给人「已验证 unlink」的错觉；实际它只验证「无子节点」。未来若有调用点绕过 `remove()` 直接 retire 别处取得的 Box，卫拦不住叶节点双属场景。

## 4. 新发现/补充核查（未发现新可引爆漏洞）

1. **未提交 IDXTREE 探针改变 lower_bound 语义**（审计期间由并发会话加入）：`node_dump`（`page_index.rs:436-442`）经裸指针**只读** 7×usize，不可能是 0x1 写者；但 `link_check` 触发时 `return found`（探针位于 `lower_bound` `:206` 循环内）提前截断遍历——**soak 日志「无 #PF」不等于「无 corruption」，须查 `[IDXTREE] BAD` warn**。解读 fix_r*/soak_r* 证据时注意崩溃形态已被探针从 #PF 转为日志告警。
2. `insert_reserved` 的 exact 节点重用路径（`page_index.rs:329-335` + `:340-342`）：`remove(start)` 摘下过期节点 → `node.entry.replace(entry)` 旧 entry 的 owner 收进 `retired_owner`（`:340-341`），节点本体 `node.height = 1`（`:343`）后 `insert_node` 回树——无泄漏、无双释放、无残留引用。
3. 不重叠不变量成立：插入前逐项验证重叠项全部 `!is_live`（`:307-323`）并在安装前逐个 remove+retire（`:336-339`）→ 树内 entry 恒互不重叠，`first_overlap`（`:243-251`）只查单前驱 + lower_bound 后继的策略是充分的。
4. 无「锁内 drop」：cow.rs 所有 reservation 生命周期严格遵循「锁外 `try_with_capacity` 建 → 单次加锁消费 → 锁外 `pages_bury`」（`cow.rs:397-423` ensure_weak_page_identity、`:580-605` insert_pending_page、`:559-578` discard_pending_index_entry、`:66-80` CowRollbackOwner::complete）；溢出 owner/链的 drop 全部发生在锁外（`cow.rs:82-98`）。`Err` 路径无 reservation 在锁内析构（`try_with_capacity(0/1)` 不分配失败路径外的对象）。
5. `prune_one` 游标语义（`page_index.rs:280-295`）：`prune_after = key.checked_add(1)` 单调推进防饿死；溢出回落 0 重启。无写槽行为。
6. `CowPageIndex` 整树 Drop 为递归（root Link），但 AVL 平衡保证 O(log n) 深度；退役链 Drop 为迭代。均无爆栈/双释风险。

## 5. 最小修复建议（只写方案，不动码）

1. **retire() 卫加固（防未来调用面扩张）**：debug 构建在挂链前做一次整树可达性扫描（`debug_assert!` 该 node 地址不在 `self.root` 可达集合中），或给 Node 加 `#[cfg(debug_assertions)] unlinked: bool`，由 `remove_node` 返回路径置位、`retire()` 校验。release 保持现卫（现卫无害）。
2. **修正 retire() 注释/文档**：明确卫验证的是「无子节点」而非「已从树摘除」；unlink 保证由 `remove_node` 的 take 语义承担。避免后人误信卫覆盖全部双属场景。
3. **跨域定罪的运行时判别法（供 fix-tlb2 参考，不在本审计范围）**：对 `pages_drain` 的 Node free 打点（free 时记录地址+PC），对 `Box::try_new(Node)` 的 alloc 复用打点；当 `[IDXTREE] BAD` 命中时 dump 该地址的 alloc/free 历史：
   - 若 BAD 地址**曾是 Node、已 free、后被异域 alloc 拿走** → 坐实「Node 释放后跨域复用 + 异域野写」（候选①定罪，写者在复用域）；
   - 若 BAD 地址**仍是活 Node（未 free）** → 写者是能到达该堆地址的野指针（WAKESTATE 假说 A/B3 wild-self），与退役链无关。
4. **IDXTREE 探针长期化时的两点改进**：`node_dump` 改为通过 `&Node` 引用逐字段读（避免裸指针绕过布局假设、避免读 padding）；`link_check` 命中由提前 `return` 改为「告警后继续遍历」，防止语义改变掩盖其它 corruption。
5. 可选：`CowPageIndexReservation::try_with_capacity` 的 prepared 节点挂链（absorb `:100-104`）处补同款卫断言（left/right 必须为空），把防御面从 retire() 扩到全部链入点。

## 6. 局限

- 纯静态；候选①的写者身份、跨域复用时序需运行时证据（堆打桩/探针命中 dump）。
- 审计期间 `page_index.rs` 被并发会话修改（684→708 行）；已按 16:39 快照（md5 `f30b0fab2596d14b62ce500d3e5e8403`）核对全部引用行号，若后续再变动需按函数名重定位。
- 未审计 PageTable/FrameLease/页缓存域的释放语义（属 NSPROXY-PANIC-FORENSICS §8 的「退役/drop-glue 置 0」方向），仅在候选①的跨域机制层面引用其结论。
