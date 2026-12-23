# SPEED-NSPROXY-PANIC：fork 风暴内核 panic「指针被清零/置小值」统一根因（静态定案）

任务：nsproxy-panic 静态线（Timeline tree-eef2e439d2f4c843）
方法：**静态**代码走查（禁动 QEMU、禁改源码、禁编译；fix-tlb 在动态线跑插桩）。
范围：wait/reap 写穿面 + NsProxy/闭包对象生命周期 + 「指针清零」统一机制假说。
前情：bash `& + wait` SIGSEGV 根因（COW 双侧单帧）见 `SPEED-COW-REAP.md`（同源战役）。

---

## 0. 一句话结论

**三个签名（NsProxy net_ns=0x1、apply_prepared_page_fault 闭包 +0x28=0、bash bgpids=0）是同一个 bug 的三种表象：用户帧释放后被跨分配域复用为内核堆对象，而一条陈旧指针/陈旧映射仍指向该帧；wait/reap 与信号递送对「用户帧」的 `vm_write`（尤其 `SignalInfo::zeroed()` 批量清零）穿过复用窗口写进内核对象，把对象的指针字段抹成 0 或小值（0x1）。** 元凶是**帧复用跨域 + 生命周期窗口**，而非某个孤立的 memset 越界。

证据三支柱：
1. **单池跨域复用**（结构性，`memory/ax-alloc/src/lib.rs:147`）。
2. **dealloc_frame 自曝跨域别名**（作者注释，`backend/mod.rs:333`）。
3. **签名分化**（0 vs 0x1）证明不是单一 memset，而是「复用后被写入不同内容」。

---

## 1. 三签名与统一机制

| 签名 | 崩点/位置 | 被写坏字段 | 值 | 含义 |
|---|---|---|---|---|
| ① NsProxy | `NsProxy::drop_slow+0x50` `lock decq (%rax)` rax=0x1 | NsProxy+0x18 net_ns（Arc）/+0x20 user_ns | **0x1** | Arc 强计数指针变 0x1 = 小整数落入指针位 |
| ② 闭包 | `apply_prepared_page_fault` 闭包对象 | +0x28 指针 | **0** | 字段被批量清零 |
| ③ bgpids | bash `SIGSEGV@VA:0x8` | `bgpids` 全局指针（.bss） | **0** | 指针被清零，`bgpids_index` 存活 2/3（撕裂） |

**为什么是同一机制**：
- 0 与 0x1 并存 → **不是**一个恒定 memset（那会全为 0）。0x1 说明被写坏的帧**已被新占用者写入了自己的小整数**（Arc 引用计数、枚举判别值、Vec len/cap），陈旧指针读到的就是这个 0x1。
- bgpids 的**字段级撕裂**（指针=0 而 index=2/3）→ 是「同帧双侧各写不同字段」或「复用后部分写」，不是整页归零。
- 三者都落在**「活对象里的指针字段」**被抹成 0/小值 → 典型 **UAF + 帧复用**：对象 A 释放 → 帧被复用为对象 B → 陈旧引用按 A 的布局读字段，得到 B 的内容。

**统一机制假说（c 线定案）**：
> 某 `free` 路径把帧归还 `global_allocator()` 单池；该帧随即被跨域复用（内核堆 NsProxy / 闭包对象 / 页表 / 内核栈）。与此同时一条陈旧引用（父进程对子帧的 COW 映射、`nsproxy`/`mm_owner` 的旧 Arc、`apply_prepared_page_fault` 闭包捕获的裸指针）仍指向该物理帧。用户侧 `vm_write`（wait.rs 写 `wstatus`/`SignalInfo::zeroed()`）穿过此窗口写入 → 抹掉复用后的内核对象指针字段。

---

## 2. 候选写穿点排序（给 fix-tlb 插桩「指哪打哪」）

### 【#1 · 最高】wait/reap 对用户帧的 `vm_write`（含批量清零）穿入复用后的内核对象帧
- **代码点**（`os/StarryOS/kernel/src/syscall/task/wait.rs`）：
  - `:434/444/473 exit_code.vm_write(current, child_exit_code)` —— 写父 `wstatus`（4B 小值，**恰可产生 0x1 型小值**）。
  - `:581/610/631 infop.cast::<SignalInfo>().vm_write(current, siginfo)`。
  - `:647 let zeroed=SignalInfo::zeroed(); infop.cast::<SignalInfo>().vm_write(current, zeroed)` —— **128B 批量清零**，直接对应 ②③ 的「指针=0」。
- **写穿面**：`mm/access.rs:383 vm_write` → `starry_vm::VmMutPtr::vm_write` → 触发缺页 → `mm/aspace/lifecycle.rs:1082 resolve_page_fault_plan` → `apply_prepared_page_fault`。若目标用户帧已被 `dealloc_frame` 释放并**跨域复用为内核堆对象**（NsProxy/闭包），则这次 vm_write 把内核对象字段当用户帧写入。
- **触发时序**（fork-200 200×200）：
  1. 父 fork 200 子 → 子各自建地址空间、装入/共享 `bgpids`/`wstatus` 页（COW）。
  2. 子退出 → reap → `dealloc_frame` 归还子的用户帧到单池（仅毒 1 页，见 #2）。
  3. 帧被复用为某内核堆对象（NsProxy 或 `apply_prepared_page_fault` 闭包对象，RustHeap 域）。
  4. 父 `waitpid` 写 `wstatus`/`SignalInfo::zeroed()` 到**仍映射着该帧的陈旧 COW 页** → 写穿进内核对象 → 指针字段=0。
  5. 该内核对象随后被 drop（`NsProxy::drop_slow`）或闭包被调用 → 解引用 0/0x1 → panic。
- **验证建议（fix-tlb）**：在 `vm_write`（access.rs:383）与 `resolve_page_fault_plan`（lifecycle.rs:1082）加插桩：打印目标 `paddr`、`space_id`、`vm_epoch`；在 `alloc_frame`（backend/mod.rs:316）打 `paddr→UsageKind`。崩溃时比对「panic 对象 paddr」是否命中「近期 reap 归还又复用的用户帧 paddr」，且 `UsageKind` 从 `VirtMem` 变 `RustHeap`。

### 【#2 · 高】dealloc_frame 部分毒化 + 自曝跨域别名
- **代码点**（`os/StarryOS/kernel/src/mm/aspace/backend/mod.rs:333`）：注释原文自曝——「poisoning the whole `align` span (e.g. 512 pages for a 2MB mapping) **corrupts neighboring pages that may still be aliased cross-domain (kernel stack / page-table reuse)**」。实现：`poison_free_frame(vaddr, PAGE_SIZE_4K)` 只毒 **1 页**，但 `global_allocator().dealloc_pages(vaddr, num_pages=align/PAGE_SIZE_4K, UsageKind::VirtMem)` 释放 **num_pages** 页。
- **写穿面**：一次 2MB（512 页）映射释放 → 511 页**无哨兵**；若其中若干页被 kernel-stack / page-table **跨域别名**（作者明说），释放后即成为野别名页。新占用者写入 = 写穿。
- **触发时序**：THP/大页拆分或 `munmap` 大范围 → `dealloc_frame(2MB)` → 512 页回池、仅首页带毒 → 这些页被复用为页表/内核栈 → 存活对象的同帧字段被新占用者写坏（0/0x1）。
- **验证建议**：`POISON_SENTINEL`（backend/mod.rs:262 **当前=false，故「哨兵无命中」是因哨兵根本没开，非真无污染**）临时置 true 并把毒化半径改为整 `align` span，观察 `POISON-HIT … first_clobber_off=… val=…`（backend/mod.rs:304）：`first_clobber_off` 落在对象哪个字段、`val` 是什么内容——**val 若是 Arc 引用计数/页表项/栈内容即坐实跨域写穿**。

### 【#3 · 高】NsProxy Arc 在 namespace_update 锁外释放 vs fork 浅拷并发
- **代码点**（`os/StarryOS/kernel/src/task/mod.rs:351 ProcessNamespaceUpdate::publish`）：`let previous={…core::mem::replace(&mut*current, replacement)}; drop(self); drop(previous);` —— **`drop(self)` 先释放 `namespace_update` 互斥锁，再 `drop(previous)` 释放旧 `Arc<NsProxy>`**，旧对象在锁外释放。`NsProxy` **无自定义 Drop**（`namespace/mod.rs:24`），`drop_slow` 是字段 Arc（`RawSpinLock<NetNamespace>` 等）的 drop glue。
- **对象图变动**（`syscall/task/clone.rs:350`）：fork 时 `prepared_nsproxy = old_proc_data.nsproxy.lock_irqsave().clone_all()`（浅拷 6 个 Arc）；CLONE_THREAD 直接 `old_proc_data.clone()`（全共享 Arc）。于是**父 fork 线程持浅拷 Arc 的同时，unshare/exit 路径可在锁外 drop 旧 NsProxy**。
- **写穿面 / UAF**：若 `clone_all` 浅拷某字段 Arc 的**强计数递增**与 `drop(previous)` 的**递减**跨 CPU 竞争（`lock decq (%rax)`），或 clone 读到的 Arc 指针来自已被复用的 NsProxy 帧 → rax=0x1（新占用者的小整数）。
- **触发时序**：fork-200 中某子 `unshare_net`/退出触发 `publish`（换 NsProxy）→ 锁外 drop 旧对象 → 同刻另一 fork 线程 `clone_all` 浅拷旧 NsProxy → 读到已释放/复用帧的 net_ns 字段=0x1 → 后续 drop_slow `lock decq (0x1)`。
- **验证建议**：在 `ProcessNamespaceUpdate::publish`（mod.rs:351）`drop(previous)` 前后打 `Arc::as_ptr(&previous)` 与 `strong_count`；在 `clone.rs:350 clone_all` 打每个浅拷 Arc 的 `as_ptr`。崩溃时看 ① drop 的 NsProxy paddr 是否与另一线程 clone 读到的重合 ② strong_count 是否在 clone 与 drop 间变负/跳变。

### 【#4 · 中】apply_prepared_page_fault 闭包对象 +0x28 指针
- **代码点**（`os/StarryOS/kernel/src/mm/aspace/backend/cow.rs:873` `with_current_page_backing(&page, || pt.try_map_page_with(deposit…))`；`backend/mod.rs:1333 with_current_page_backing`）。闭包对象 +0x28 = 捕获的 `deposit`/`page`/裸指针。
- **写穿面**：闭包对象本身若是栈上/临时分配，其捕获指针被上面 #1 的 vm_write 清零（复用帧），调用时解引用 0。
- **触发时序**：缺页处理中闭包捕获 `phys_to_virt` 裸指针 → 同帧被 reap 归还复用 → 闭包执行 `try_map_page_with` 读 +0x28=0。
- **验证建议**：`cow.rs:306 with_current_page_backing` 打闭包对象地址与捕获指针值；与 reap 归还帧 paddr 比对。

---

## 3. 生命周期图（b 线：谁持有/谁释放/Arc 世代）

```
fork (clone.rs:350):
  parent ProcessData.nsproxy ──lock──> old_proc_data.nsproxy.clone_all()
                                        └─> 新 NsProxy，6 Arc 浅拷（与父共享内层）
  子 ProcessDataInit 持 prepared_nsproxy（UnpublishedNsProxyArc）

unshare/exit (task/mod.rs:351 ProcessNamespaceUpdate::publish):
  mem::replace(current, replacement) -> previous (旧 Arc<NsProxy>)
  drop(self)     // 释放 namespace_update 互斥锁  ← 窗口起点
  drop(previous) // 锁外释放旧 NsProxy             ← UAF 竞争点（#3）

reap (process_identity.rs:78 reap_process):
  claim_reap -> process.retire() -> finish_reap -> wake exit_event
  -> tid_lease.release(); tgid_lease.release()
  retire() 触发地址空间/帧回收 -> dealloc_frame（#2）

apply_prepared_page_fault (lifecycle.rs:1082):
  prepared = prepare_page_fault_with_pin(..., Some(self))  // pin mm_owner
  attempt = prepared.into_apply_attempt()
  apply_prepared_page_fault(&mut attempt)  // 闭包 +0x28（#4）
```

**并发窗口**：fork 浅拷 Arc（读）∥ publish 锁外 drop（写）∥ reap 帧回收（复用）三者交错，配 #1 的 vm_write 就构成「陈旧引用 + 复用帧 + 写穿」。

---

## 4. 三线回答（对 lead 任务 a/b/c）

- **(a) wait/reap 写穿点**：见 §2 #1（`wait.rs` 写 `wstatus`/`SignalInfo::zeroed()` 经 `vm_write` 触发缺页写入）+ #2（`dealloc_frame` 部分毒化）。批量清零点 = `wait.rs:647 SignalInfo::zeroed()` 的 128B `vm_write`。所有写指针/清零最终经 `mm/access.rs:383 vm_write` 这一漏斗，是首选插桩点。
- **(b) NsProxy/闭包生命周期**：见 §3。关键：`ProcessNamespaceUpdate::publish` 把旧 `Arc<NsProxy>` 的释放放到 `namespace_update` 锁外（`drop(self)`→`drop(previous)`），与 fork `clone_all` 浅拷并发 → Arc 强计数（`lock decq`）竞争/复用帧读到 0x1。闭包对象生命周期见 #4。
- **(c) 统一「指针清零」机制**：见 §1。**帧复用跨分配域（单池）+ 陈旧引用 + 用户帧写穿**。0 vs 0x1 分化 = 复用后被新占用者写入小整数，非统一 memset。

---

## 5. 已排除（非猜测）

1. **`frame_zero.rs:10 clear_owned` 整页清零越界**：边界正确，测试 `clearing_an_owned_page_preserves_its_neighbor_frames` 证明保留邻居帧（`frame_zero.rs`）。
2. **`mapping/churn.rs` write_file_byte_page 把整帧写字节模式**（0x1 的候选）：该函数是 **testing/fixture 代码**，非内核运行路径。
3. **`memset/copy_from_user` 本身越界**：`copy_to_user`(access.rs:228)、`vm_write_slice`(access.rs:400) 等均按 user-provided 长度；无内建越界。真正的越界来自「目标帧已被复用」，非函数长度错。

---

## 6. 诚实边界

- **纯静态定案**，未动态复现（禁改源码/禁编译/禁跑 QEMU）。统一机制由代码结构 + 签名分化 + 作者自曝注释（dealloc_frame 跨域别名）共同支撑；**具体到「哪次 reap 归还的哪个 paddr 被复用为哪个内核对象」需 fix-tlb 动态插桩实测**。
- §2 每个候选的「触发时序」是**代码推演的最可能交错**，非实测时间线。排序按「与签名吻合度 + 证据强度」给，供 fix-tlb 优先插桩 #1（vm_write 漏斗）与 #2（POISON_SENTINEL 置 true）。
- 建议 fix-tlb 首轮插桩（成本最低、信息量最大）：① `access.rs:383 vm_write` 打 paddr+space_id+epoch ② `backend/mod.rs:316 alloc_frame` 打 paddr→UsageKind ③ `backend/mod.rs:262` 置 `POISON_SENTINEL=true`、毒化半径改整 align span，收集 `POISON-HIT first_clobber_off/val`。三者交叉即可把「复用帧 paddr == 崩溃对象 paddr」直接坐实或证伪。

---

## 7. 交付

- 本报告：`verify-artifacts/SPEED-NSPROXY-PANIC.md`
- 关联：`SPEED-COW-REAP.md`（COW 双侧单帧，同源）、`SPEED-COW-REAP-FIX-REPORT.md` §2（现场）、`POISON-FORK200-PANIC.txt`（panic 现场）。
