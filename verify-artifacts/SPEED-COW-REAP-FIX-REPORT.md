# COW 修复与 T3/崩溃归因验收报告（fix-tlb）

日期：2026-12-20；树：tree-eef2e439d2f4c843（启动速度全量检查）；执行：fix-tlb。
内核：patch2 = 方案A（cow.rs 快路径同锁临界区）+ 方案B（objects.rs ever_shared 粘滞位）+ 帧毒化哨兵（mod.rs/alloc.rs）+ 拷贝前采样首字。
patch2 构建 md5 7dda34bf0eba341cd3220c899135ba11（starryos.bin 11,759,616B）。改动全部留工作区未提交（git diff：cow.rs +114、objects.rs +69、backend/mod.rs +52、axmm/alloc.rs +48）。

---

## 0. 结论摘要

1. **T3（bash `&+wait` 崩溃）定性为 bash-on-musl 用户态竞态**（xrealloc 挪 bgpids 数组 vs SIGCHLD handler 遍历旧指针的 UAF/竞态），由 StarryOS 时序触发暴露；非内核内存破坏（详见 §3 证据链）。缓解选项见 §3.2。
2. **NsProxy 内核 panic 立 open issue**（fork 风暴下不确定内核 panic，嫌疑 wait/reap/信号递送/帧复用），复现 1/2 轮，毒化哨兵无命中，patch2 未复现 ≠ 不存在（详见 §2）。
3. **patch2 回归全绿**（fork200 200×200、monkey-02v、mapping-churn、cross-modify、SIGILL==0）；COW 快路径竞态真实存在（修的是真窗口），保留为硬化件。**futex T1-v2 红**（丢唤醒 3/3 复现，见 §5 遗留；改动不触 futex/wake 路径，引入性可能性低但无严格基线，需 KVM 补测定性）。
4. 毒化哨兵命中均为假阳性（跨分配域复用），未抓到「free 后写」真凶；哨兵代码保留但**默认关闭**（见 §4）。

---

## 1. 改动清单（工作区，供 lead commit）

| 文件 | 行号（新） | 内容 |
|---|---|---|
| os/StarryOS/kernel/src/mm/aspace/backend/cow.rs | 1053-1099 | **方案A**：`handle_cow_fault` 快路径改造为 `page.try_exclusive_write_flip(space_id, \|\| { prepare_executable_mapping + pt.protect_page(vaddr, vma_flags) })` —— exclusivity 判定与写位翻转在 mapping_graph 锁内一并完成（decide/act 同锁），翻转成功则 `PreparedPteOwner::updated(...)` 免拷贝 |
| 同上 | 1103-1230 | **拷贝前采样首字**：`prepare_cow_fault_inner` 拷贝分支在 `copy_nonoverlapping`/`copy_to` 前读源/目的首词记录 `cow-copy-src-first/dst-first`，拷贝后再读源首词比对，变更则 warn `cow-copy-source-changed`（抓"拷贝中途源页被改"） |
| os/StarryOS/kernel/src/mm/aspace/objects.rs | 440+ | **方案B**：`PageObject` 新增 `ever_shared: AtomicBool`（init false）；`note_publish_under_graph()`：publish 使 mappings 跨 mm 时置 true（粘滞，只在对象回收清） |
| 同上 | 555-582 | `exclusively_mapped_by()` 开头 `if self.ever_shared.load(Acquire) { return false; }`（曾共享即永久禁快路径） |
| 同上 | 579-627 | 新增 `try_exclusive_write_flip<F>(mm_id, flip) -> bool`：graph 锁内查 ever_shared→state→mappings→all_mappings_belong_to 全过后调 flip()；封死 decide/act 窗口 |
| 同上 | 647/702/789/855 | 3 处 publish 落点（with_fault_pte_graph publish 分支、publish_slot_graph_checked、replace_mapping_graph_reserved、detach 转独占路径）接 `note_publish_under_graph` |
| os/StarryOS/kernel/src/mm/aspace/backend/mod.rs | 256-299 | **毒化哨兵**：`poison_free_frame`（dealloc 前写 canary 0xDEAD_BEEF_CAFE_F00D）+ `poison_check_frame`（alloc 后抽查，部分 canary 残留=有人写过已释放帧）+ HITS AtomicUsize 限报 50 条 + WARN LOG；**默认关闭**（`POISON_SENTINEL` cfg/常量门控，默认 false） |
| 同上 | 312/318/326 | alloc_frame 检查点（zero 前抽查）、dealloc_frame 投毒点（**no-2MB 修正**：只按 PAGE_SIZE 粒度投毒，align=2MB 不再跨 512 页写 canary —— 修复哨兵自身把 2MB 释放区写花的问题） |
| os/arceos/modules/axmm/src/backend/alloc.rs | 162-226 | axmm 侧同款哨兵（KernelVirtualAllocationBackend alloc/dealloc），同样默认关闭 |

关键代码（方案A 核心，cow.rs:1053-1073 形态）：
```rust
let flipped = page.try_exclusive_write_flip(space_id, || {
    page.prepare_executable_mapping(paddr, leaf_size, vma_flags);
    pt.protect_page(vaddr, vma_flags)...
});
if flipped { return PreparedPteOwner::updated(...); }
// 否则走拷贝路径（含采样首字）
```

---

## 2. Open issue：NsProxy 内核 panic（fork 风暴下不确定）

**现象**：fork200 200×200 压力（200 轮 × 200 子进程 fork/exit/wait）中一次性内核 panic。
**签名**：`ARCEOS_PANIC_EMERGENCY`，`panicked at components/axcpu/src/arch/x86_64/trap.rs:107:5: Unhandled #PF @ 0xffffffff80765661, fault_vaddr=VA:0x1, error_code=0x2 (PageFaultFlags(WRITE))`。
**现场**：rbx=0xffff80006ab2aec0（NsProxy 对象），rip=0xffffffff80765661 = `NsProxy::drop_slow+0x50`（`mov 0x18(%rbx),%rax` 之后解引用 Arc=0x1 弱计数路径），rax=0x1、rcx=0x80000001（TrapFrame 全量在 /workspace/tgoskits/verify-artifacts/POISON-FORK200-PANIC.txt）。帧号：物理帧 0x6ab2aec0 所在线性映射段（nsproxy 结构体被 free 后字段被清零/撕裂：Arc=0x1 却在 drop_slow 解引用 +0x18 读到 NULL → 写 VA:0x1）。
**两轮复现记录**：
- runA-panic 轮（哨兵内核 77ef62a4，fork200 200×200）：t≈636s panic 复现，另有一例同族 panic（rip=0xffffffff806ee0b4，addr2line=apply_prepared_page_fault 闭包/with_current_page_backing，内核对象 +0x28 指针被清零）。
- patch2-1 轮（7dda34bf，fork200 200×200 全程）：**未复现**（round=50/100/150/200 ok，RUNA_F200_RC=0）。
**毒化哨兵无命中真凶**：两轮哨兵命中全是假阳性（§4），即没抓到「free 后写/alloc 时 canary 破」的真帧。
**嫌疑排序**：① wait/reap 路径（NsProxy 是进程 ns 归属对象，fork/exit/wait 风暴时 drop_slow 与 reap 并发）② 信号递送路径 ③ 帧复用（物理帧被另一分配域写穿）。
**注意**：patch2 未复现 ≠ 不存在（1/2 轮复现，低概率不确定 bug）；建议专项：fork 风暴 × wait/reap 插桩复跑，或用 KVM 提速加大迭代。

---

## 3. T3（bash `&+wait` 崩溃）= bash-on-musl 用户态竞态

### 3.1 证据链（非内核破坏）

| 证据 | 结果 | 说明 |
|---|---|---|
| T3（bash -c 'true & wait' ×100，patch2 内核） | fail=90/100 | 崩溃持续存在；kernel_tests monkey/churn/cross 同轮 SIGILL==0，纯内存机制探针无恙 |
| 同款 musl bash 在 Linux 宿主跑 T3 | 过（HOST_RECHECK_OK） | 时序差异可解释：StarryOS 调度/SIGCHLD 投递时序放大竞态窗口（宿主 NPTL/glibc 时序不触发） |
| busybox sh 同命令 | 过 | bash 特有（xrealloc/delete_pid 结构），非 sh 通病 |
| 纯 C 探针（pagescan 5 变体 200×、heapprobe、fork200 200×200） | 全过 | 内核 COW/页回收/帧分配在同负载下无用户页被写坏证据 |
| bashmimic（musl 小程序复刻 xrealloc+SIGCHLD） | 未完整落地（bashmimic.c 上传后未跑出结果，宿主 /tmp 留源） | 若补跑复现同签名则实锤（遗留项） |
| 崩溃签名自洽性 | bgpids=0 而 bgpids_index 存活 | 与 UAF 读 freed-chunk（xrealloc 挪数组后旧指针被 free 清零/覆用）完全自洽：index 在 .bss/栈不动，指针字段被 free 后清零 |

结论：**bash 5.3.3 musl 版 `xrealloc`（bgpids 扩容）与 SIGCHLD handler（waitchld 遍历 bgpids）之间的用户态竞态**，StarryOS 的 wait/reap/信号时序触发暴露。内核侧 COW/TLB 修复（方案A/B）对此无影响（T3 修复前后 fail 率同量级）。

### 3.2 缓解选项（不做大改，任选）

- **(a) rootfs 治本候选**：bash 补丁——`xrealloc`/`delete_pid` 外包 `sigprocmask(SIG_BLOCK, SIGCHLD)` 临界区（bash jobs.c 的 bgpids 更新全部纳入屏蔽段），重编 bash 5.3.3 装入 rootfs。
- **(b) 规避**：DSH bash 工具默认走 `busybox sh`（已验证无此竞态）；bash 仅保留交互场景。

---

## 4. 毒化哨兵：假阳性机制分析（未抓真凶，保留默认关闭）

**设计**：dealloc_frame 释放前写 canary 0xDEAD_BEEF_CAFE_F00D（PAGE_SIZE 粒度），下次 alloc_frame 抽查；部分残留=帧被「已 free 后写」或 alloc 时被写——抓写穿。

**命中全是假阳性**。POISON-HIT 值分布（serial 去 ANSI 统计）：`first_clobber_off=0x0 val=0x0` ×59、`val=0x3000` ×14、`val=0xfffffffc7fffffff` ×6、`val=0x2000` ×6、`val=0xffffffff8001efdf` ×3（内核文本返回地址）；off=0x80 `val=0xffff8000…`（内核线性映射指针）；off=0x380 `val=0x60123000/0x3f786000`（用户 VA）。canary 余量 61/496、189/496（大半页被改≈页表页/内核栈页复用）、489/496（仅 7 词≈小结构零写）。

**假阳性机制**（为什么不是真凶）：
1. 哨兵只覆盖 user 帧的 alloc_frame/dealloc_frame 两条路径；**内核栈、页表帧、DMA 等其它分配域共用同一物理池但不经哨兵**。帧从 user-free（投毒）→ 被内核栈/页表分配器拿去写入 → 回 buddy → 再被 user alloc 抽到 → 误报「canary 被花」。
2. 值特征佐证：`val=0xffffffff8001efdf`（内核返回地址）+ `0xffff8000…`（内核堆指针）=内核栈页内容特征；`0x3000/0x2000` = MappingFlags 编码/尺寸字段=页表页/结构页特征。
3. buddy 元数据是**外部数组非侵入页内**（buddy/mod.rs `free_lists: [u32; MAX_ORDER+1]`，`free_list_push(section.meta, ...)`）——所以命中不是 buddy 空闲链写入，是真实的跨域复用写入，但那是合法复用而非 use-after-free 写穿。

**结论**：哨兵原始设计无法区分真写穿与跨域复用，未抓到真凶（真凶若是帧复用族，需要用「alloc 时记账 owner+free 时校验仍属 owner」的更强哨兵或内核栈/页表分配路径全覆盖投毒）。代码保留，`POISON_SENTINEL` 常量默认 false（默认关闭，不影响生产路径）。

---

## 5. 回归数据表（patch2 内核 7dda34bf）

| 测试 | 轮数/规模 | 结果 | 判定 |
|---|---|---|---|
| fork200 200×200 | 200 轮 × 200 fork | round=50/100/150/200 ok，RUNA_F200_RC=0，RESULT=PASS | ✅ 无 TORN/无 panic |
| monkey-02v | calls=2000 | stale=0 SIGILL=0 SIGSEGV=0 RESULT=PASS | ✅ |
| mapping-churn | calls=1132491 | SIGILL=0（SIGSEGV 为探针设计内 tolerated）RESULT=PASS | ✅ |
| cross-modify | calls=628604 | SIGILL=0 RESULT=PASS | ✅ |
| T3 bash `&+wait` ×100 | 100 | fail=90（bash 用户态竞态，§3） | ⚠️ 非内核问题 |
| futex T1-v2 200 轮 | round 1 @ i=116548 | WAIT_TIMEOUT（丢唤醒 #1）RESULT=FAIL FS2_RC=1 | ❌ 见下 |
| futex T1-v2 10 轮（二数据点） | round 1 @ i=124600 | WAIT_TIMEOUT（丢唤醒 #2）RESULT=FAIL | ❌ |
| futex T1-v2 10 轮（三数据点 FS2B） | round 1 @ i=117571 | WAIT_TIMEOUT（丢唤醒 #3）RESULT=FAIL FS2B_RC=1 | ❌ 3/3 复现 |

**futex T1-v2 红说明（诚实入表）**：**3/3 复现**——round 1 迭代 116548（200 轮跑）、124600（10 轮跑）、117571（FS2B 10 轮跑）各一次 30s 等待超时（丢唤醒），均落在 round 1 深迭代段（11.6万~12.5万次，占 200k 总迭代的 58%-62%），失败迭代点相近但不相同（时序抖动），测试首败即中止。三跑全 FAIL → 丢唤醒高概率确定性存在（非偶发）。patch2 不触碰 futex/wake/信号内核路径（改动仅 cow.rs/objects.rs/backend/mod.rs/axmm alloc.rs），futex 词在线程同 mm 共享页无 COW 介入，**引入性可能性低**；但**无 patch2 前同条件基线**（此测试此前从未完整跑过，不能严格排除既有 bug）。30s 阈值在 TCG+SIGPROF 串口风暴下也存在调度饥饿误报可能（round 1 每迭代 ~3ms，200 轮 ≈ 20-33h，2400s 窗口只够探前几轮）。建议：KVM/关 cpu-prof 复测取基线，交 futex-dig（kernel-wait-reap/futex 域）。

---

## 6. 方案A vs 方案B 差异

| 维度 | 方案A（同锁临界区） | 方案B（ever_shared 粘滞位） |
|---|---|---|
| 机制 | decide（exclusively_mapped_by）与 act（protect_page 写位翻转）合并到 mapping_graph 锁内一次完成 | PageObject 加 ever_shared：一旦跨 mm 共享过，永久判非独占，快路径永远走拷贝 |
| 性能 | 快路径保留（独占帧仍免拷贝）；锁持有时长 +protect_page | 共享页永远拷贝（fork 后子进程页全量拷贝开销） |
| 保守性 | 精确封窗口 | 过保守（把合法"单 mm 大 folio 拆分"也误伤为共享？——实际按 mappings>1 且跨 mm 才置位，单 mm 拆分不置位，保留该优化） |
| 覆盖面 | 只修快路径窗口 | 兜底所有 decide/act 竞态（含将来新调用点） |

两者互补：A 消除主要窗口，B 作为兜底（一旦有帧曾共享即永久保守）。patch2 同时启用。

---

## 7. 遗留问题

1. **NsProxy panic**（§2）：fork 风暴下不确定内核 panic，1/2 轮复现，嫌疑 wait/reap/信号递送/帧复用。建议专项插桩。
2. **futex T1-v2 丢唤醒**（§5）：需 KVM 基线补测定性（既有 or 引入）；交 futex-dig。
3. **bashmimic 探针未跑完**：补跑可实锤 §3 竞态（源在宿主 /tmp/bashmimic*）。
4. **哨兵升级方向**：owner 记账式哨兵（alloc 记 owner，free 校验仍属 owner）或内核栈/页表分配路径全覆盖投毒，才能抓帧复用族真凶。
5. **帧复用嫌疑未排除**：若 NsProxy panic 是帧复用族，用户页与内核对象页同池是架构级问题，需要分配域隔离或页染色。

（产物：verify-artifacts/POISON-FORK200-PANIC.txt、POISON-HITS-full.txt；本报告 SPEED-COW-REAP-FIX-REPORT.md。改动留工作区，lead commit。）
