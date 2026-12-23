# SPEED-COW-REAP：bash `& + wait` SIGSEGV 根因（静态定案）

任务：kernel-wait-reap（Timeline tree-eef2e439d2f4c843）
方法：**静态**代码走查（工作区只读，未改源码、未编译、未跑 QEMU/内核）。
范围：StarryOS COW fork 写时复制 + 反向映射（rmap）一致性。

---

## 1. 症状（来自 futex-dig SPEED-SIGSEGV-LOOP.md，已交叉核对）

- bash `cmd &` 后 `wait` 必崩；`cmd &` 单独（T1）正常；busybox `wait`（T5）正常；`fork-200` 崩；**宿主同二进制全过**。
- 崩点 `rip=0x3b87d`（= 反汇编文件偏移 `0x3a87d` + uspace 基址 `0x1000`，见 `os/StarryOS/kernel/src/mm/aspace/mod.rs:846-851` `pub const fn base(&self) -> VirtAddr { VirtAddr::from(0x1000) }`）。
- 指令 `3a86c: mov 0x8e34d(%rip),%rsi # c8bc0 <bgpids>` → `3a87d: mov 0x8(%rdi),%edx`；`rdi=rsi=rax=rdx=0`。
- 即 **`bgpids` 全局指针 = NULL**（readelf: `774: 0xc8bc0 24 OBJECT GLOBAL bgpids`，`.bss` 起 `0xc1460`），读 `[ptr+8]` → `SIGSEGV @ VA:0x8`（串口原文 `synchronous SIGSEGV memory fault at VA:0x8 PageFaultFlags(READ | USER)`）。
- 关键：**`bgpids_index` 保留旧值 2/3**（结构未整体清零）。即 `bgpids` 结构里指针字段被写零、索引字段存活 → **撕裂/双侧单帧污染**，不是整页归零（否则 index 也应为 0）。
- 崩 6 次 vs DSH bash job `SETTLED-killed` 6 次 = 1:1。

---

## 2. 结论（根因）

**COW `Updated` 免拷帧快路径的「独占性检查」与「写位翻转」不在同一个 `mapping_graph` 锁临界区，存在发布/摘除竞态窗口，可让两个地址空间同时对同一物理帧持有可写 PTE（双侧单帧），一侧写入污染另一侧。**

具体：`prepare_cow_fault`（`cow.rs:1079`）调用
```rust
if !zero && cached_source.is_none() && page.exclusively_mapped_by(space_id) {
    return Ok(PreparedPteOwner::updated(...));   // 决定走「免拷帧，仅翻写位」
}
```
`page.exclusively_mapped_by(mm_id)`（`objects.rs:554`）**内部** `let _graph = self.mapping_graph.lock_irqsave();` 做检查后**返回即解锁**。随后 `handle_cow_fault`（`cow.rs:1044`）在锁外执行：
```rust
super::PteOwnerTransition::Updated => pt.protect_page(vaddr, vma_flags),  // 翻写位，不拷帧
```
于是**「判定独占」→「翻写位使本侧可写」之间有一个无锁窗口**。在该窗口内，另一个地址空间（fork 子侧的 `publish_prepared_pte_owners` / reap 时的 detach）可改变 `rmap` 键集与 `mapping_refs` 计数，使本帧变成共享，但本侧已按「独占」翻了自己的写位 → **父子两侧同帧皆可写**。

### 为什么 `& + wait` / `fork-200` 触发而 T1/T5 不触发
- `&`（T1）：父写 `bgpids_add()` 一次后即结束，父/子对 `bgpids` 页的写时复制窗口极短，未踩中竞态。
- `& + wait`、`fork-200`：父持续 fork/回收（`wait` 触发子侧 reap → 子键 detach → `mapping_refs` 递减），与父自身 `bgpids_add`/`bgp_delete` 写故障的 `Updated` 快路径高频交错。reap 把帧的键集降到「看似父独占」的瞬间，父的 `exclusively_mapped_by` 恰判 true 并翻写位；与此同时一次新 fork 又装入子只读 PTE 并即将发布子键 → **双侧同帧**。子随后写 `bgp_clear()` 把 `bgpids` 指针写零，父读到 0 → 崩。
- busybox `wait`（T5）不崩：其 fork/reap 节奏与 bash job 控制不同，未命中同一交错。

### 为什么「`bgpids_index` 存活、`bgpids` 指针为 0」
`bgpids` 结构（`.bss` 24B）：指针字段被**另一侧的 `bgp_clear()` 写 0**；`bgpids_index` 是父随后/先前自增到 2/3 且未被这次污染覆盖（或落在另一缓存行/另一次写），形成**字段级撕裂**——正是「同帧双侧各自写不同字段」的签名，而非单侧整页归零。

---

## 3. 已排除（逐项，非猜测）

1. **子 PTE 写位未剥离**：`cow.rs:1699` `clone_map` 明确 `let cow_flags = flags - MappingFlags::WRITE;`，子只读，正确。
2. **fork 顺序颠倒**：`mod.rs:7507 try_clone` 顺序为 `prepare_fork_parent_mutation`（捕预镜像）→ 建子 aspace + `clone_map` + `publish_prepared_pte_owners`（注册子 rmap，refs++）→ **"Only now may the published parent lose write permission"** 才 `apply_fork_parent_mutation`（父失写）→ 子侧 mutation receipt。父失写发生在子发布之后，顺序正确。
3. **rmap 键碰撞/覆盖**：`objects.rs:275` `MappingSlotKey{space_id, va}`，Hash 用 `(space_id, va)`；子注册用子 `space_id`，不覆盖父键。
4. **`mapping_refs` 与键数脱钩**：`objects.rs:687 publish_slot_graph_checked` 与 `objects.rs:584 with_fault_pte_graph` 均在 graph 锁内 `replace_reserved` 增键 + `mapping_refs.store(next)` 同步递增；`objects.rs:412 all_mappings_belong_to(mm_id, expected)` 要求 `keys.len()==expected && all space_id==mm_id`。
5. **`CowChildCloneTransaction::commit` 漏注册 rmap**：`cow.rs:1285 commit` 仅 `committed=true`（防 Drop 回滚），子 rmap 由稍后 `publish_prepared_pte_owners` 注册，非漏洞本身（但制造了「PTE 先于键」的时序面）。
6. **wait.rs / execve.rs 直接写 .bss**：`syscall/task/wait.rs` zombie 分支 `exit_code.vm_write(current, child_exit_code)?` 写父 `wstatus`（栈，非 .bss）；`execve.rs:410 thr.set_clear_child_tid(0)` 仅清线程内指针。

> 诚实边界：本结论为**静态定案**，未在内核上动态复现。竞态窗口的存在由代码结构（检查/翻写位分处两临界区 + fork/reap 并发改键集）证明；具体到某条交错指令的时间线未用内核插桩实测（按约束禁改源码/禁跑 QEMU）。修复设计因此取「闭合窗口」而非「依赖特定交错」。

---

## 4. 安全不变量（应成立而被破坏的）

> **对任一物理帧，任一时刻至多一个地址空间对其持有可写 PTE。**

该不变量在 `exclusively_mapped_by` 判 true 后到 `protect_page` 翻写位之间的窗口内可被破坏：判定依据（rmap 键集 + `mapping_refs`）与生效动作（写位翻转）非原子。

---

## 5. 交付物

- 本报告：`verify-artifacts/SPEED-COW-REAP.md`
- 最小修复设计（patch 草图，未应用）：`verify-artifacts/SPEED-COW-REAP-FIX.patch.txt`

详见修复文件。核心：把「独占判定」与「写位翻转」合并进同一 `mapping_graph` 临界区（精确修），或加粘滞「曾共享」位彻底禁用共享帧的免拷快路径（保守兜底）。
