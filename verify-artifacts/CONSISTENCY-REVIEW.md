# CONSISTENCY-REVIEW — 收案前跨文档一致性交叉审查

- 审查人：cross-audit（子代理，tree-eef2e439d2f4c843）。
- 审查对象（全在 verify-artifacts/）：WAKESTATE-LAYOUT-AUDIT.md（42e2d09b0）、NSPROXY-PANIC-FORENSICS.md（e5105b9a2，含 §12 R6 勘误）、COW-RETIRE-SEMANTICS-AUDIT.md（38d6ea1f0）、PARKGEN-REAP-ANALYSIS.md（0833ccc06）、PARKGEN-FIX-DRAFT.md + .patch（1bbb071bc）、BGPIDS-UAF-ANALYSIS.md（646e4aa43）+ BGPIDS-FIX-BASH/RLIMIT/DRAFT.patch（9b2b4fa47）、NSPROXY-FIXTLB2-ADDENDUM.md（fix-tlb2 撰写中 WIP）。
- 方法：纯读文档 + 只读源码抽查 + 证据文件 md5/内容实测 + `git apply --check`（只读）复核补丁声明。**未改任何源码/他人文档，未跑 QEMU/串口/构建**（避免干扰并发 A/B 计时）。
- 快照声明：NSPROXY-FIXTLB2-ADDENDUM.md 为移动靶，审查期间被 fix-tlb2 持续编辑（19:30 首读与 19:51 复读已见 §0.5/§5.4 措辞更新）；本报告结论以 **2026-12-21 19:51 (+08)** 快照为准，§5.2/尾部【phase-2 回填】占位仍未填。
- 原则：矛盾只记录不代改。

---

## 0. 总览

| 类别 | 条数 | 编号 |
|---|---|---|
| 严重（证据/结论互相冲突） | 3 | C1 / C2 / C3 |
| 中（口径不一致，需统一表述） | 4 | C4 / C5 / C6 / C7 |
| 轻（记录失真/失效引用/自愈） | 6 | C8–C13 |
| 行号漂移（抽查 12 处） | 4 处准确、6 处漂移、2 处失效 | §3 |
| 补丁交叉 | 1 项轻微不符，互斥性与零冲突 ✓ | §4 |

---

## 1. 矛盾清单

### C1【严重】「R6」一名两义：两份文档的 R6 是两个不同崩溃、不同构建
- NSPROXY-PANIC-FORENSICS.md §12（R6 勘误）：R6 崩溃记录 `verify-artifacts/fix_r06_mixed.baseline.log`，`Unhandled #PF @ 0xffffffff80703765, fault_vaddr=VA:0x1, error_code=0x2 (WRITE)`，链模型 finish_page_publication+0x185（TrapFrame r12/r15）。
- NSPROXY-FIXTLB2-ADDENDUM.md §3.3：「R6 同族：`Unhandled #PF @ 0xffffffff808b6ae0, VA:0x1, READ`（rax=0x0），RIP 距 R5 +0x240 同函数区」（lower_bound 家族）。
- 实测两份引文各自属实：`fix_r06_mixed.baseline.log:301462` = 0xffffffff80703765 WRITE；`fix_r06_mixed.log:100108` = 0xffffffff808b6ae0 READ。但二者是**两个不同 soak 系列的 R6**：*.baseline.* 系列写入时间 04:48–05:04（FORENSICS §11.1 的 03:43 构建），现役 `fix_r*.log` 写入 08:16–08:22（ADDENDUM §1.1 的 soak A，07:03:24 起）。
- 冲突后果：读者会把 FORENSICS §12 的「R6=finish_page_publication 链」与 ADDENDUM §3.2/§3.3 的「R5/R6=lower_bound 双 HIT 定案」当成同一现场互相矛盾；且两文档的构建基准不同（R6 时代 ELF 已被覆盖→FORENSICS 降级 moot，ADDENDUM 用 build5 ELF 反汇编）。
- 任务书期望签名 0xffffffff808b68a0/0xffffffff808b6ae0 = soak A 系列（ADDENDUM 口径）；fix_r05_fork200.log:120760 实测 = 0xffffffff808b68a0 READ ✓。
- 建议：两处均改标「R6（baseline-03:43 系）」/「R6（soak A 系）」并互相引用说明非同一现场。

### C2【严重】40 轮 census 的 VA:0x1 轮数与归属冲突
- NSPROXY-FIXTLB2-ADDENDUM.md §2：「`\bVA:0x1\b`（NsProxy::drop_slow `lock decq/ incq (%rax)` Arc=0x1，panic-A）| **~24 轮** | 主力」。
- NSPROXY-PANIC-FORENSICS.md §8.8：Arc<FrameAllocation>::drop_slow ×13 + CowPageIndex::prune_one ×2 + index_new_frame ×1 + Arc<NsProxy>::drop_slow ×1 = **17 轮** VA:0x1，且明确勘误「主力 VA:0x1×13 实为 Arc<FrameAllocation>::drop_slow，非 NsProxy；真 NsProxy 仅 1 轮。『NsProxy panic』是 misnomer」。
- 冲突点两处：轮数（24 vs 17）与归属（N 秒 NsProxy vs FrameAllocation）。ADDENDUM §2 的表述实质推翻了 FORENSICS §8.8 的勘误结论。
- 无冲突项：28/40（70%）两文档一致 ✓；VA:0x10×4（r01/r02/r16/r20）与 FORENSICS 表（fork200 1+mixed 3）一致 ✓；user.rs:76 零命中一致 ✓。
- 未复算：soak_r*.log.sig 中无 `VA:0x1` 文本（grep 0 命中），且避免在 A/B 计时期间翻 40×47MB 日志；轮数以两文档互证为准，建议 fix-tlb2 复核 census 脚本口径（b2b2f61f9）后统一。

### C3【严重】panic-A 与 VA:0x10 的家族关系：同一文档内两说 + ADDENDUM 第三说
- NSPROXY-PANIC-FORENSICS.md §8.9：「panic-A（主力）与 VA:0x10 是**同一根因**（同 _anchor 字段），非独立 bug」。
- NSPROXY-PANIC-FORENSICS.md §11.3（后置勘误）：「panic-A（VA:0x1, Arc<NsProxy>::drop_slow）与 VA:0x10 判定为**不同根因、同族手法**」（反证=双签名不共现）。
- NSPROXY-FIXTLB2-ADDENDUM.md §0.2/§7：「同一 corruption 域的同族签名，非独立 bug」（站 §8.9 一边）。
- 建议统一口径：「同一 corruption 域（小整数落指针槽）、不同容器/不同触发链（_anchor fat-ptr 两半 vs Node Link 槽），非独立 bug 亦非同一崩溃链」——即 §11.3 的细化版，并在 §8.9/ADDENDUM §7 同步。

### C4【中】写者判罪强度三口径不一
- NSPROXY-PANIC-FORENSICS.md §8.9：「写者拍死：CowPageIndex 退役 free 路径 + slab 复用写坏（UAF-after-retirement）」（含运行时实证 lock incq (%rcx) rcx=0x1）。
- COW-RETIRE-SEMANTICS-AUDIT.md §1：候选①「需运行时证据——机制上是唯一可行的写者类，但写者不在 COW 域内，静态无法点名到具体写点」；§5 给出堆史打点判别法。
- NSPROXY-FIXTLB2-ADDENDUM.md §0.3：「唯一可行写者类=跨域 stale &mut UAF 野写（候选①）…定罪判别法=堆史打点（probe7 已落地）」——表述像已判罪，但 probe7 尚未响铃（phase-1 全程双零）。
- 实质同主线（UAF-after-retirement/跨域复用写坏），措辞强度「已定罪」vs「唯一可行、待运行时点名」不一致。建议统一为「机制级定罪（写者类=跨域 stale &mut 野写/UAF-after-retirement 主线），具体写点未点名（probe7 待命中）」。

### C5【中】storm_delta 极性与数值区间三口径不一致
- NSPROXY-PANIC-FORENSICS.md §11.5：「6.5x 减速谜：探针构建 storm_delta 42-74 vs 基线 **450-490**」（=grep -c PDDROP 10 秒窗口；低值=慢）。
- PARKGEN-REAP-ANALYSIS.md §0：「洪水在场…收割及时（**快，42-74**）；洪水消失…（**慢，543-634**）」——极性与 FORENSICS 相反（42-74 在 FORENSICS 是慢/探针构建）。
- NSPROXY-FIXTLB2-ADDENDUM.md §5.1 表：R1-R3=74/48/66 与 R4-R7=612/556/543/617 **均标「基线」**；§1.2「storm_delta 量级对照（543-634）证明各轮工作负载强度同量级」（高值=强负载）。
- 问题：①「基线 450-490」在 ADDENDUM R1-R12 表中无任何对应值（表内高值段 543-634）；②42-74 与 543-634 的快/慢极性在 PARKGEN 与 FORENSICS 间相反；③同一 soak 的低值轮（R1-R3）与高值轮（R4-R7）都被标「基线」，与 FORENSICS「探针构建 42-74」的归因不兼容。
- 建议：统一 storm_delta 定义（事件率=10s 窗口 PDDROP 增量，高=高活动）与极性标注，并注明 450-490 出自哪个序列（疑为另一轮次/旧测量）。

### C6【中】12 轮 soak 的身份与轮次-成分映射冲突
- NSPROXY-PANIC-FORENSICS.md §11.5：「探针轮早期数据（12 轮 soak，**PID 183376**，07:03 起）…R1 fork200 timeout 无 panic、R2 mixed 在跑（洪水核）、**R3 起=修复核**」。
- NSPROXY-FIXTLB2-ADDENDUM.md §1.1/§5.1：「phase-1 soak A：07:03:24 启动，**PID 183378**」；表中 **R1-R7=基线（fix 前，2/7 HIT）、R8 起=fix+probe6**。
- 冲突点：PID（183376 vs 183378）、修复核起点（R3 vs R8）、R2 成分（「洪水核」vs「基线」）。若 R3 起就是修复核，「fix 前基线 2/7 HIT（R5/R6）」不成立——R5/R6 会落在修复核上，与「fix 后 5/5 双零」的疗效叙事直接矛盾。
- 旁证：FORENSICS §11.5 描述的 fix_r01/r03/r06 现场实为 *.baseline.* 系列（04:48-05:04，03:43 构建），与「07:03 起」不符——疑「07:03」误写或系列混淆。

### C7【中】T3 历史基线双口径：90/100 vs 99-100/100
- NSPROXY-FIXTLB2-ADDENDUM.md §1.2/§5.4：「历史基线 90/100 = patch2 内核（7dda34bf）、不同轮次、旧测量条件」——出处实测 = SPEED-COW-REAP-FIX-REPORT.md:64「T3（bash -c 'true & wait' ×100，patch2 内核）fail=90/100」✓ 有源。
- BGPIDS-UAF-ANALYSIS.md §1/§7/§9.5-臂A：历史值「99-100/100」「冷启对照 99/100」，无 90/100，无测量条件标注。
- 两套「历史 T3 基线」并存且互不相认：BGPIDS 未提 90/100，ADDENDUM 未提 99-100/100 的出处。另 BGPIDS「冷启对照 99/100」（一批）vs ADDENDUM「99/100×2」（两批）。
- 建议：BGPIDS §10/§11 补一行「另有 patch2 内核旧测量 90/100（SPEED-COW-REAP-FIX-REPORT.md:64），测量条件不同」；ADDENDUM §1.2 补 99-100/100 的出处。

### C8【轻】md5 记录失效：POISON-FORK200-PANIC.txt
- NSPROXY-PANIC-FORENSICS.md §1 声明 md5 `8a2d8fba9b269bfb8b7fe6a4035a1e23`。
- 实测：工作树 = `943f049955d20e45b237342667502ccb`；`git show HEAD:verify-artifacts/POISON-FORK200-PANIC.txt` = 同 `943f049955d2…`；git 历史仅 179db0740 一版（从未变更）。
- 结论：文档记录的 md5 与入库证据从未吻合（记错或引用了未入库的另一份证据）。建议 FORENSICS §1 更正或注明 8a2d8fba 对应的原文件。另：曾存在的 POISON-FORK200-PANIC-FULL.txt 在 19:51 已不可读（md5sum 报 No such file），证据物去向需 fix-tlb2 确认。
- 已核对无误的 md5：futex_stress.c `7003658a…`（ADDENDUM §1.3）✓ 与实测一致。

### C9【轻】ADDENDUM 证据体积声明与实测不符
- §1.1「轮归档 verify-artifacts/fix_rNN_<variant>.log（**47MB/轮**）」——实测 soak A 系列 11–13MB/轮（fix_r05_fork200.log 13.5MB、fix_r06_mixed.log 11.2MB），*.baseline.* 系列 33MB。
- §1.1「R5 反汇编现场（**fix_r05_fork200.log.sig 1.8MB** 全寄存器 TrapFrame）内部自洽，有效」——现 `fix_r05_fork200.log.sig` 实测 **146 字节**；1.8MB 的全寄存器 .sig 不在现名下（fix_r05_fork200.log.baseline.sig 6.2MB）。与「R5/R6 现场留档勿覆盖」的证据保全声明自相矛盾：同名文件疑似被后续轮次重写，R5 反汇编所依据的 TrapFrame 原件去向需补注（可能应引 .baseline.sig 或 1.8MB 副本路径）。

### C10【轻，审查期间已自愈】ADDENDUM「bgpids UAF」措辞
- 19:30 快照：§0.5/§5.4 曾以「bash-on-musl 用户态 bgpids UAF 旧账」表述，与 BGPIDS-UAF-ANALYSIS.md §0/§6 的定罪口径（「**不是 UAF**」「命名纠偏：bgpids UAF → bgpids NULL-deref（表未分配）」）冲突。
- 19:51 复读：fix-tlb2 已改为「确定性用户态 NULL 解引用旧账：bgpids 表未分配即使用」+ §5.4 标题同步 + 补「历史纠偏：旧解读『bgpids 竞争假设』与历史 90/100 的时序解读一并作废」✓。留档说明移动靶改稿过程，无需再修。
- 「无关」切分始终干净 ✓：两文档都断言与内核堆腐蚀/CowPageIndex 域无关、非补丁回归（BGPIDS §0.4/§6、ADDENDUM §5.4 结论）。

### C11【轻】失效引用：REPRO-RESULTS.md 不存在
- BGPIDS-UAF-ANALYSIS.md §1/§10 引「verify-artifacts/REPRO-RESULTS.md（remote worker 持有）」为崩溃寄存器、T 变体数字（99-100/100、99/100）的来源；实测 verify-artifacts/ 无此文件，SPEED-SIGSEGV-LOOP.md 亦无 T3 计数（仅「T3 必崩」）。
- BGPIDS §11 自认「T 变体数字转述非独立实验」——但被引源不可达，数据溯源落空。建议 lead 回收该文件入库或把 §1/§10 引用改标「任务书转述，原件缺失」。

### C12【轻】PARKGEN-FIX-DRAFT.md hunk 计数不符
- 声明「unified diff，7 文件 **20 hunk**」；实测 `grep -c '^@@'` = **18**（7 文件 ✓ 文件清单逐一对上）。

### C13【备注】快照类 md5 不可复核/已漂移（预期行为，需标注快照时间）
- 「bin md5 353007461f21」（WAKESTATE §2.5、PARKGEN §0、ADDENDUM）：当前 `target/x86_64-unknown-none/release/starryos.bin` md5 = `2108ce4781e7…`（构建已推进），历史 bin 不在树内，无法复核；属构建快照标签，建议补构建时间/commit。
- page_index.rs「708 行 md5 f30b0fab2596d14b62ce500d3e5e8403」（COW-RETIRE §0，ADDENDUM §3.2 引同快照 ✓ 两文档一致）：当前工作树 771 行 md5 `8e10f596…`（fix-tlb2 probe6+7 WIP），预期漂移；引用须带快照时间（COW-RETIRE §6 已有此约定 ✓）。

---

## 2. 一致性确认（抽查无矛盾项）

- ThreadCore 偏移 park_generation@336/park_sequence@344/rt_lock_depth@352/ordinary_park_generation@360/wake_batch_next@392/reap_signal@456：WAKESTATE §2.5、PARKGEN §0/§1.1、FORENSICS §11.5 杂项三处完全一致 ✓（392−360=+32B 关键推论一致）。
- NsProxy 六槽（uts_ns+0x0/ipc_ns+0x8/pid_ns_for_children+0x10/net_ns+0x18/user_ns+0x20/cgroup_ns+0x28）：WAKESTATE §2.5.5、FORENSICS §11.2/§1（net_ns=+0x18）一致 ✓。
- 崩溃签名：VA:0x8 READ|USER（BGPIDS §1 vs ADDENDUM §5.4 措辞逐字一致）✓；VA:0x21（FORENSICS §8.8 take_min vs COW-RETIRE §0「Node.left=0x1 → *(0x1+0x20)」）一致 ✓；R5=0xffffffff808b68a0（COW-RETIRE §0「ELF 0x808b68a0 `cmpl $0x2,(%r8)` r8=0x1」vs ADDENDUM §3.2）一致且日志实证 ✓。
- Node 布局 {entry@0–0x1F, left@0x20, right@0x28, height@0x30} size 56B：COW-RETIRE §0、ADDENDUM §3.2 一致 ✓。
- 0x1 值域三来源（NonNull::dangling=0x1/IDA 哨兵/park_generation 起步值 1）：WAKESTATE §1.3、COW-RETIRE §1、ADDENDUM §3.6 一致 ✓。
- T3 定罪因果链（RLIMIT_NPROC=0 → musl sysconf=0 → bgp_resize 0<0 → storage=NULL → pshash_delindex 读 NULL+8）：BGPIDS §0 与 ADDENDUM §5.4（19:51 版）表述一致 ✓。

---

## 3. 行号漂移表（抽查 12 处，区分提交态/工作树）

| # | 文档:章节 | 声明 | 现行源码实测 | 判定 |
|---|---|---|---|---|
| 1 | WAKESTATE §2.5 / PARKGEN §1.1 | components/ax-task/src/thread/handle/mod.rs:501/:502/:504 字段定义；:577/:578/:580 初始化 | :501 park_generation、:502 park_sequence、:504 ordinary_park_generation、:577/:578/:580 初始化全中 | ✅ 准确 |
| 2 | WAKESTATE §3 / PARKGEN §1.2 | components/ax-task/src/thread/handle/wake_state.rs:43 快照回填、:117-132 next_park_generation、CAS :123、store :130/:132 | :43-45、:117-133、:123、:130、:132 逐行吻合 | ✅ 准确 |
| 3 | FORENSICS §8.2 / ADDENDUM §0.2 | os/StarryOS/kernel/src/mm/aspace/backend/cow.rs:1151 prepare_cow_fault_inner | 现 `fn prepare_cow_fault_inner` @ :1180（:1155 prepare_cow_fault；:1151 为注释行） | ⚠️ 漂移 +29（早晨补丁批次致移位） |
| 4 | FORENSICS §8.7 | os/StarryOS/kernel/src/mm/aspace/objects.rs:99-103 `fn provider<T>… -> Option<&T>` | 现 :105-106 且已改 `-> Option<Arc<T>> { self.allocation._anchor.clone()?.downcast::<T>().ok() }`（补丁①） | ⚠️ 快照性引用（修复前状态），行文需标「修复前」 |
| 5 | FORENSICS §8.6 | objects.rs:121/143/174/198 四构造点 | 现 :125/:147/:178/:202 | ⚠️ 漂移 +4 |
| 6 | FORENSICS §8.5/§8.6 | fs/ax-fs-ng/src/file/page.rs:46 CachedPageBacking、:170-172 copy_to、:225 Drop for CachedPageFrame | :46 ✓、:172 ✓、:225 ✓ | ✅ 准确 |
| 7 | COW-RETIRE §3 | page_index.rs:84-91 retire 卫、:92-93 挂链、:121-128 Drop（708 行快照） | 工作树（771 行，probe7 后）：retire @ :85-93、挂链 :94-95、Drop @ :129 | ⚠️ 漂移 +1~+8（WIP，文档自带「以函数名为主」约定 ✓） |
| 8 | COW-RETIRE §3/§4 | remove_node :516-545、take_min :506-514、node_dump :436-442 | 现 remove_node @ :579、node_dump @ :499（link_check :492） | ⚠️ 漂移 +39~+63（probe7 追加） |
| 9 | BGPIDS §3.2/§8 | /tmp/bgpids-src/bash-5.3/jobs.c:786-787（nsize_cur 钳制）、:5412（lmaxchild 判定） | 实测 :784-786（`if (nsize_cur < 0)` 在 :785）、:5413（`if (lmaxchild < 0 && errno == 0)`） | ⚠️ 漂移 +1~+2 |
| 10 | PARKGEN §2.4 | components/ax-task/src/sync/wait_queue.rs:328-332 Unavailable requeue | 现 `WaitWakeDelivery::Unavailable =>` @ :324-326（requeue_after_unavailable 调用 :326；fn @ :593/:628） | ⚠️ 漂移 −3~−5 |
| 11 | PARKGEN §3 | scheduler.rs:570 prepare_idle_wait（mm-ab 归因注释）、cpu.rs:97 idle_current_cpu_once、deferred_work.rs:124 service_deferred_task_work、owner_idle.rs:12（FIX-DRAFT） | :570 ✓（:575-576 mm-ab 注释 ✓）、:97 ✓、:124 ✓（cursor :134/:209）、:12 ✓ | ✅ 准确（finish_idle_wait 声明 :587-596 实测 :589，±2 内） |
| 12 | BGPIDS-FIX-BASH.patch | 头注「Hunk 1 (jobs.c:786)、Hunk 2 (jobs.c:5412)」 | hunk 内部自洽（改动行实为 :785/:5413），`git apply --check` PASS | ⚠️ 描述行号漂移 +1（补丁本身有效） |

失效引用（另行）：BGPIDS §1/§10 → verify-artifacts/REPRO-RESULTS.md 不存在（见 C11）；FORENSICS §1 POISON md5 失效（见 C8）。

---

## 4. 补丁草案交叉（审查项 d）

| 检查 | 结果 |
|---|---|
| PARKGEN-FIX-DRAFT.patch 文件集 | 7 个：components/ax-task/src/runtime/cpu.rs、runtime/idle_telemetry.rs、sched/system/cpu/local/owner_idle.rs、sched/system/cpu/remote/mod.rs、sched/system/cpu/remote/scheduler.rs、sched/system/task_system/deferred_work.rs、sync/wait_queue.rs |
| BGPIDS-FIX-BASH.patch / BGPIDS-FIX-RLIMIT.patch / BGPIDS-FIX-DRAFT.patch | jobs.c（bash 外部树）；os/StarryOS/kernel/src/task/resources.rs；两者合并 |
| 文件集互斥 | ✅ 零交叠（ax-task 侧 vs bash/resources.rs 侧） |
| 与 fix-tlb2 page_index.rs WIP 冲突 | ✅ 零冲突：两组补丁均不含 page_index.rs；当前工作树唯一改动即 page_index.rs（`git diff --name-only HEAD` 实测） |
| `git apply --check`（只读复核） | ✅ PARKGEN-FIX-DRAFT.patch 干净；BGPIDS-FIX-DRAFT.patch --include='os/StarryOS/kernel/src/task/resources.rs' 干净（与文档声明一致） |
| 声明细节 | ⚠️ PARKGEN-FIX-DRAFT.md「20 hunk」实测 18（C12）；BGPIDS-FIX-BASH.patch 头注行号 786/5412 实为 785/5413（§3 #12） |

---

## 5. ADDENDUM 草稿校对（审查项 e，19:51 快照）

1. **T3 定性**：✅ 已与 BGPIDS 对齐（NULL-deref 口径，C10）；「无关/非补丁回归」声明干净。
2. **历史 90/100 标注**：出处真实（SPEED-COW-REAP-FIX-REPORT.md:64，patch2 内核 7dda34bf），标注「测量条件差异」得当；遗留问题是与 BGPIDS 的 99-100/100 双口径互不相认（C7），建议互引。
3. **家族结论权重**：§0.1「根因坐实到机器指令级」+ §7「同一 corruption 域…非独立 bug」与 FORENSICS §11.3「不同根因、同族手法」冲突（C3）；与 WAKESTATE §0/§4 的 A≈75%/B≈20%/C≈5% 权重未互引——ADDENDUM 坐实的是崩溃形态（Node 槽 0x1）与写者类，0x1 值域来源仍按 WAKESTATE 三分（§3.6 已引 ✓），建议 §7 补一句「0x1 值域来源权重见 WAKESTATE §4，B2 指针槽路径（wake_batch_next@392）未排除」。
4. **§2 census 行**需按 FORENSICS §8.8 勘误重写归属与轮数（C2）。
5. **§1.1 证据保全段**：PID/系列标注、47MB/轮、1.8MB .sig 三处需与实况对表（C1/C6/C9）。
6. **占位未填**：§5.2 phase-2 表与文末「【本节回填：phase-2 判定数据】」仍空——收案前必须回填或显式标注「pending」。
7. 移动靶风险：本文档 30 分钟内已两处实质改稿；最终 commit 前建议 fix-tlb2 冻结一次，本审查结论按 19:51 快照复核即可。

---

## 6. 建议修订项汇总（只列不代改）

| # | 位置 | 建议 |
|---|---|---|
| R1 | FORENSICS §12 + ADDENDUM §3.2/§3.3 | 「R6」加系列限定（baseline-03:43 系 vs soak A 系），互引声明非同一现场（C1） |
| R2 | ADDENDUM §2 | VA:0x1 行按 FORENSICS §8.8 勘误重写：轮数与归属（FrameAllocation 主力、NsProxy 仅 1 轮、misnomer）；或给出 24 的复算脚本口径（C2） |
| R3 | FORENSICS §8.9/§11.3 + ADDENDUM §7 | 家族关系统一为「同 corruption 域、不同容器/触发链」三处同步（C3） |
| R4 | ADDENDUM §0.3、FORENSICS §8.9 | 写者判罪强度统一措辞（机制级定罪/写点未点名）（C4） |
| R5 | FORENSICS §11.5、PARKGEN §0、ADDENDUM §5.1 | storm_delta 定义/极性/数值区间统一，450-490 出处补注（C5） |
| R6 | FORENSICS §11.5 | PID 183376→核对、R3 起=修复核→与 ADDENDUM §5.1（R8 起）对表（C6） |
| R7 | BGPIDS §10/§11、ADDENDUM §1.2 | 90/100 与 99-100/100 互引标注测量条件（C7） |
| R8 | FORENSICS §1 | POISON md5 更正为 943f049955d20e45b237342667502ccb 或注明 8a2d8fba 对应原件；补 POISON-FORK200-PANIC-FULL.txt 去向（C8） |
| R9 | ADDENDUM §1.1 | 47MB/轮、fix_r05_fork200.log.sig 1.8MB 与实测对表，R5 TrapFrame 原件路径补注（C9） |
| R10 | BGPIDS §1/§10 | REPRO-RESULTS.md 引用标注「原件缺失/任务书转述」或补入库（C11） |
| R11 | PARKGEN-FIX-DRAFT.md 头部 | 「20 hunk」→18（C12）；BGPIDS-FIX-BASH.patch 头注行号 786/5412→785/5413 |
| R12 | ADDENDUM §5.2/文末 | phase-2 回填或标 pending（§5.6） |

---

## 7. 局限

- 纯读审查；未运行 QEMU/串口/构建；40 轮 census 轮数未独立复算（.sig 无 `VA:0x1` 文本，且避免在并发 A/B 计时期间扫 40×~30MB 日志）。
- bash 行号抽查以 /tmp/bgpids-src/bash-5.3（上游原版）为基准，未含 bash53-001..003 应用态（BGPIDS 已声明三补丁不触碰相关上下文，抽样未见反例）。
- COW-RETIRE 的 page_index.rs 行号抽查基于 fix-tlb2 工作树（probe6+7 在内，771 行）；探针移除后行号将按该文档自己的回移规则变化。
- ADDENDUM 审查期间持续被编辑，结论以 19:51 快照为准。
