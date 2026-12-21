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
- 冲突点：PID（183376 vs 183378）、修复核起点（R3 vs R8）、R2 成分（「洪水核」vs「基线」）。若 R3 起就是修复核，「CEN 系列（fix 前基线核） 2/7 HIT（R5/R6）」不成立——R5/R6 会落在修复核上，与「fix 后 5/5 双零」的疗效叙事直接矛盾。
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
（本表 R 序=建议修订项编号，非 soak 轮号；轮号引用见 §8.6 系列前缀体系。）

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

---

## 8. 复审销账表（2026-12-21 20:30 快照；回应 lead 复审派单）

> lead 派单称「§7 复审销账表」，因本文件 §7=局限，本节编为 §8。修复提交核读范围：7cd8308a2（bgpids）、d20e21b6d（audit-erratum，FORENSICS）、aa0c69f99（storm-reap，PARKGEN 二文）；ADDENDUM 为 fix-tlb2 移动靶，以下按 **2026-12-21 20:27 前落盘版** 核对。另 a5136d85a（RUNBOOK-IMPLEMENTATION）非本审查范围。
> 结论三态：**已闭环** = 矛盾对已消除或双向注记到位；**部分闭环** = 一侧修完/口径已立但残留悬项；**未闭环** = 矛盾原样。

### 8.1 C1–C13 逐条判定

| # | 矛盾 | 判定 | 证据（文档:章节/行） |
|---|---|---|---|
| C1 | R6 一名两义（CEN-R6 vs SOAK-R6） | **部分闭环** | FORENSICS §13-1 已把 §12/§11.5 R6 统一改标 **CEN-R6**（census 系列，fix_r06_mixed.baseline.log:301462，RIP 0xffffffff80703765 WRITE），并给 SOAK-R6 下系列定义 ✓；但 ADDENDUM :52 仍裸称「R6 同族 VA:0x1 @ 0xffffffff808b6ae0」，通篇无 SOAK-R6 系列限定——限定仅存在于 FORENSICS 单方面，ADDENDUM 侧待 fix-tlb2 统一口径落盘 |
| C2 | census 90/100 轮 vs ~24 轮 | **部分闭环** | FORENSICS §8.8 已标 CEN 系列+日期（04:48-05:04、03:43 构建）并明示「与 ADDENDUM ~24 轮为不同阶段口径并存，待 census 脚本（b2b2f61f9）复核后统一」✓；ADDENDUM §2（:43）仍裸「~24 轮 VA:0x1 主力」无口径互认注记（fix-tlb2 待落盘）。「基线 450-490」出处悬项并入 C5 |
| C3 | 家族口径（同根因 vs 不同根因同族） | **已闭环** | 三方同向：FORENSICS §8.9/§11.3 已归一「同一 corruption 域（小整数落指针槽），VA:0x1/0x10/0x21 同域不同表现、非独立 bug」（§13-2）；ADDENDUM §7（:122）「panic-A 与 VA:0x10 同一 corruption 域的同族签名，非独立 bug」；COW-RETIRE §1 写者=跨域 stale &mut 野写 |
| C4 | 写者判罪强度（已判罪 vs 三候选/机制级） | **部分闭环** | FORENSICS §13-2 已统一「机制级定罪（写者类=UAF-after-retirement/跨域 stale &mut 野写），具体写点未点名（probe7/堆打桩待命中）」，与 COW-RETIRE §1「机制上唯一可行的写者类，静态无法点名」一致 ✓；ADDENDUM §0.3 仍「唯一可行写者类=…（候选①）…定罪判别法=堆史打点（probe7 已落地）」——方向一致但未降格为「机制级定罪、写点未点名」，字面仍像已判罪（fix-tlb2 待落盘） |
| C5 | storm_delta 极性/数值出处（6.5x、450-490） | **部分闭环** | aa0c69f99 在 PARKGEN-REAP 新增 §6 storm_delta 口径统一：canonical 定义=10s 窗口 [PDDROP] 事件行数（进程退场事件率）+ 极性基准（洪水在场=快 42-74；静默=慢 543-634）+ 四方引用对照表 +「6.5x 待定标口径，重标前仅作方向性线索」✓；FORENSICS §13-3 极性错误（「42-74=慢」）已作废 ✓；ADDENDUM §5.1 表数值经 /tmp/soak_fix_results.log（soak A 状态日志）逐轮核对全部一致（R1-R7=74/48/66/612/556/543/617）✓ 量级断言可保留。残留：①「基线 450-490」在 A 日志无任何对应值，出处仍不明（新线索：ADDENDUM :22 作废序列 soak B 有「R2 storm=456」恰落 450-490 区间，疑早期文档混入 soak B 交叉污染读数，待定标）；② 6.5x 定量结论仍挂起（两文已注明） |
| C6 | PID 183376 vs 183378；R3 起 vs R8 起 | **未闭环** | FORENSICS:285 原样「12 轮 soak，PID 183376，07:03 起…R3 起=修复核」；ADDENDUM :21「PID 183378、R1-R7=基线（R8 起=fix+probe6）」；soak A 状态日志（PID 183378）R1-R10 逐轮佐证 ADDENDUM 口径（R5/R6 panic 在 08:10/08:17=基线段）。d20e21b6d §13 尾注明示 C6 未处理、归各自文档责任人；PID 183376 需 FORENSICS 责任人核实（疑 183378 笔误或 python 父进程 PID） |
| C7 | T3 90/100 vs 99-100/100 | **已闭环** | 7cd8308a2 在 BGPIDS-UAF-ANALYSIS §1 落三口径互认注记（99-100/100 任务书 / 90/100 patch2 内核 SPEED-COW-REAP-FIX-REPORT.md:64 / 100/100×2 压测残留 guest，条件不同并存不覆盖）+ §9.5 A 臂标注；ADDENDUM :27/:102-103/:111「历史 90/100=patch2 内核 7dda34bf 不同轮次旧测量，100/100（压测残留）/99×2（冷启）均标测量条件」双向互认到位 |
| C8 | POISON md5 8a2d8fba 失效 | **已闭环** | FORENSICS §1 就地注记 + §13-5：声明 md5 实为 943f049955d20e45b237342667502ccb（git 史仅 179db0740 一版），8a2d8fba 无对应物，POISON-FORK200-PANIC-FULL.txt 已消失，md5 按快照语义理解。轻度残留：FULL.txt「去向」最终归属（谁清理）未记录，仅「已消失」——按证据保全口径可接受 |
| C9 | ADDENDUM 体积声明（47MB/轮、1.8MB .sig） | **未闭环** | 20:27 快照 ADDENDUM :21 仍「47MB/轮」、:23 仍「fix_r05_fork200.log.sig 1.8MB 全寄存器 TrapFrame」；实测 fix_r05_fork200.log=13.5MB、fix_r06_mixed.log=11.2MB、fix_r0*.sig=146B、fix2_r05_fork200.log=30.8MB——无一为 47MB、.sig 146B≠1.8MB。:23 新增「fix_r05/fix_r06 已被 phase-2 归档改名 fix2_* 保护」与现状矛盾（fix_r05/fix_r06 仍在原名；fix2_* 是 phase-2 自己的轮档，fix2_r0*.sig 多为 0 字节）。需更正数字或注明测量口径（如「47MB=串口原始流」） |
| C10 | bgpids UAF 表述残留 | **已闭环** | ADDENDUM §5.4（:107-111）现为「确定性用户态 NULL 解引用（bgpids 表未分配即使用）」+「历史纠偏：旧 bgpids 竞争假设…作废」；与 BGPIDS-UAF-ANALYSIS §1 定罪口径一致，无残留冲突 |
| C11 | REPRO-RESULTS.md 失效引用 | **已闭环** | 7cd8308a2 把 BGPIDS §1 改标「REPRO-RESULTS.md 并不存在」，溯源改指 ADDENDUM §5.3-§5.4 + SPEED-COW-REAP-FIX-REPORT.md §3.1，crash-register dump 标 transcribed；§10 历史引用行同步调整 |
| C12 | patch hunk 20 vs 18 | **已闭环** | aa0c69f99 把 PARKGEN-FIX-DRAFT.md 改「7 文件 18 hunk（以 patch 文件内 @@ 行实测计数为准）」，与 PARKGEN-REAP §4、patch 实测一致 |
| C13 | 快照 md5/行号未标快照语义 | **部分闭环** | 已标：PARKGEN-REAP 头部「bin md5 353007461f21（快照标签，随构建漂移：当前 bin=2108ce4781e7）」✓；FORENSICS §1 C8 md5 快照注记 ✓；COW-RETIRE §0「行号快照 708 行 md5 f30b0fab、引用以函数名为主」✓；ADDENDUM :51 引「审计 §0 行号快照」✓。残留（轻度）：WAKESTATE §2.5 三处「bin md5 353007461f21」仍裸 md5、无「随构建漂移」注 |

**小计：已闭环 6（C3/C7/C8/C10/C11/C12）、部分闭环 5（C1/C2/C4/C5/C13）、未闭环 2（C6/C9）。**

> 注：以上为 20:30 快照状态；2026-12-21 20:55 终判见 §8.6（13/13 已闭环，残留如实标注）。

### 8.2 行号漂移 6 处 + 失效引用 2 处的注记状态

（沿用 §3 表编号；§0 口径「4 准确、6 漂移、2 失效」映射：漂移=#3/#5/#7/#8/#9/#10，失效=#4/#12）

| # | 位置 | 状态 | 证据 |
|---|---|---|---|
| #3 | cow.rs:1151→1180（prepare_cow_fault_inner） | **未标注** | FORENSICS :105/:137/:185、ADDENDUM :38 仍引旧值 1151，无快照/漂移注 |
| #4 | objects.rs:99-103（provider `Option<&T>`，补丁①前签名，现已失效） | **未标注** | FORENSICS :157 仍引 99-103 且未注「修复前」；现状 provider @ :105-106 `Option<Arc<T>>`（:106 `_anchor.clone()?.downcast`）与 §9 补丁①说明自洽，读者可对上，但缺显式标注 |
| #5 | objects.rs 四构造点 121/143/174/198 | **未标注，且本次复核发现口径本身混锚** | 实测（只读）：ctor 开行 `Arc::new(FrameAllocation {` @ :121/:143/:171/:195；_anchor 字段初始化行 @ :125/:147/:178/:202。文档 121/143 精确 ✓，174/198 与两种锚点均不符（−3 / −4）。注意 FORENSICS:140 fix-tlb2 勘误内嵌的「121/143/174/198」属新引入的同一漂移 |
| #7 | page_index.rs retire 84-91→85-93 等 | **已标注（快照语义）** | COW-RETIRE §0「行号快照 708 行 md5 f30b0fab、引用时以函数名为主」覆盖；且工作树 page_index.rs 已 +91/−4 WIP（fix-tlb2 probe），快照注记正当 |
| #8 | page_index.rs remove_node 516-545→579 | **已标注（快照语义）** | 同上，靠 §0 快照约定覆盖 |
| #9 | BGPIDS jobs.c 786-787→784-786、5412→5413 | **已就地更正** | 7cd8308a2：clamp-block 引用改 784-786/785、set_maxchild 检查行→5413（优于只标注） |
| #10 | wait_queue.rs:328-332→324-326 | **未标注** | PARKGEN-REAP §2.4 三处（:109/:132/:153）仍引 328-332；现 `WaitWakeDelivery::Unavailable =>` @ :120/:324。建议照 PARKGEN §6 头注样式补一行「行号快照」 |
| #12 | BGPIDS-FIX-BASH.patch 头注 786/5412 | **已就地更正** | 7cd8308a2 改 785/5413（hunk 内容 byte-exact 不变） |

另：文档级失效引用 2 处（REPRO-RESULTS.md、POISON md5/FULL.txt）注记状态见 C11/C8，均已注记 ✓。

### 8.3 补丁交叉（d 项）复核结论

- PARKGEN-FIX-DRAFT.patch（7 文件 18 hunk）与 BGPIDS-FIX-*.patch（bgpids.c、bash.c 等）文件集**互斥** ✓（计数已由 C12 统一为 18）。
- 与 fix-tlb2 page_index.rs WIP（工作树 +91/−4 probe6+7）**零冲突** ✓：BGPIDS-FIX-BASH.patch 本次仅头注行号变更、hunk 内容 byte-exact；BGPIDS jobs.c hunk、PARKGEN task/mod.rs hunk 与 page_index.rs 无重叠。
- 另 a5136d85a（RUNBOOK-IMPLEMENTATION）不属本审查范围，未核。

### 8.4 ADDENDUM 移动靶核对（e 项，20:27 快照）

- **T3 定性** ✓ 干净切分：§5.4「确定性用户态 NULL 解引用（bgpids 表未分配即使用），零内核参与」，因果链（RLIMIT_NPROC=0→musl sysconf(_SC_CHILD_MAX)=0→bgp_resize 0<0 恒假→storage=NULL→pshash_delindex 读 NULL+8）完整，与 BGPIDS 定罪一致；与内核 corruption 家族（C3）无越界混同。
- **历史 90/100 标注** ✓ 双文互认（:27/:111 + BGPIDS §1 三口径注记）。
- **家族结论权重** ✓ 与归一口径一致（:122「同一 corruption 域、非独立 bug」）。
- **待 fix-tlb2 落盘**（统一口径修正已发其执行，本表为其落盘前快照）：R6 系列限定（:52，C1）、~24 轮口径互认（:43，C2）、§0.3 判罪措辞降格「机制级定罪、写点未点名」（C4）、体积数字（:21/:23，C9）。
- **新增佐证**：:21-23「soak A 权威 / soak B（08:17:49 误启第二实例，并发抢串口 4444）作废」声明与 /tmp/soak_fix_results.log 逐轮对上 ✓（soak B 读数「R2 storm=456」为 C5 悬项 450-490 的候选出处，见 C5）；但「fix_r05/fix_r06 已被 phase-2 归档改名 fix2_*」与文件现状矛盾（并入 C9）。

### 8.5 本轮残留建议（只记录不代改）

1. **C6**（FORENSICS:285）：PID 183376→核实 183378；「R3 起=修复核」→按 soak A 口径改「R1-R7=基线、R8 起=fix+probe6」（或注明另一实验序列的出处）。
2. **C9**（ADDENDUM :21/:23）：47MB/轮、1.8MB .sig 对表更正或注明测量口径；「改名 fix2_* 保护」叙述按实测改写（fix_r05/fix_r06 仍在原名；fix2_* 为 phase-2 轮档）。
3. **C1/C2/C4 ADDENDUM 侧**：等 fix-tlb2 统一口径落盘后复核三处措辞（:52 SOAK-R6 限定、:43 口径互认、§0.3 降格表述）。
4. **行号注记**：#3（cow.rs:1151）、#4（objects.rs:99-103 加「修复前」）、#5（四构造点改按 _anchor 锚点统一并注明锚点）、#10（wait_queue 328-332 加「行号快照」）。
5. **C5 悬项**：「基线 450-490」按 soak B 交叉污染线索定标（或删）；6.5x 重算后回填。
6. **C13 轻度**：WAKESTATE §2.5 三处 bin md5 补「随构建漂移」注（照 PARKGEN 头注样式）。

### 8.6 最终销账终判（2026-12-21 20:55 快照；回应 lead 终检派单）

核读范围追加：b8b833a35（fix-tlb2，C1/C2/C4/C9 修正）、d834ccb68（audit-erratum，C6/行号注记/md5 快照标签）、PARKGEN :109 行号实测修正（本次随本 commit）。以下逐条终判 13 条 + 行号 8 项终态 + 三口径全仓终检。

#### 8.6.1 三口径全仓终检

**① SOAK-R6/CEN-R6 系列前缀覆盖（grep 裸「R6」全仓扫描）**：崩溃-ID 用途处已全覆盖系列前缀 ✓——FORENSICS §12/§13-C1（CEN-R6）、ADDENDUM :10「SOAK-R5/R6 双 HIT 反汇编定案」/:53「3. **SOAK-R6 同族**」（b8b833a35）、PARKGEN-REAP §6、fix2-R6 自带系列名。残留裸 R6 **4 处如实标**（均在非我可动文件）：ADDENDUM :14「R6 残余单」（语义疑=fix2-R6 残余单，建议补前缀）、ADDENDUM :133「R5/R6 定案的 Node left/right 槽 corruption」（=SOAK-R5/R6，建议改 SOAK-R5/R6）、RUNBOOK-IMPLEMENTATION.md :242/:271「R5/R6 47MB 现场」（=fix_r05/fix_r06 轮档对；且 echo 已废 47MB 数字，与 C9 同类残留）。轮次对引用（ADDENDUM :92「R5/R6，33% 轮级命中」、FORENSICS :285/:324「R5/R6 panic 08:10/08:17」）与 C1 消歧记录自身（REVIEW §1、FORENSICS :300/:314/§13-C1）属轮次/历史语义，保留正当。

**② storm_delta 极性**：全仓一致 ✓（洪水在场=快 42-74；静默=慢 543-634）。PARKGEN-REAP §6 极性基准表（含四文参照表）为主锚；RUNBOOK:249「极性基准：洪水在场=快（42-74）；静默=慢（543-634」同向；FORENSICS :287 旧「42-74=慢」已被 :289 ⚠️极性勘误就地作废（双向注记到位）；ADDENDUM :28 仅引 543-634 作量级对照、无极性主张，不冲突。残留如实标：「基线 450-490」已定标销账（§8.6.5①：CEN 系列（旧 census ~13 轮，03:43 构建）实测 444–491，非 soak B 污染）；6.5x 定量重算 1 悬项仍挂起（VERIFICATION-INDEX #1）（FORENSICS/PARKGEN 两文均已标挂起），不影响极性口径一致性。

**③ PID 183378 口径**：零残留 183376 于活口径 ✓。全仓 183376 仅存 5 处历史引用，均带上下文标注、保留正当：FORENSICS :285（⚠️C6 勘误括号引原文）、:324（§13-6 勘误记录）、REVIEW :60/:62/:165/:198/:242（本审查矛盾记录）。

#### 8.6.2 C1–C13 最终终判（2026-12-21 20:55）

| 条目 | 终判 | 终态证据 / 残留 |
|---|---|---|
| C1 R6 一名两义 | **已闭环** | 双侧系列前缀落定：FORENSICS §12/§13-C1=CEN-R6（d20e21b6d/e5105b9a2）；ADDENDUM :10/:53=SOAK-R5/R6/SOAK-R6（b8b833a35）。残留：ADDENDUM :14/:133 裸 R6 2 处（fix-tlb2 文件禁碰，已随终检报告提请属主补前缀） |
| C2 census 轮数/归属 | **已闭环** | ADDENDUM :44「~24 轮（CEN 系列口径；FORENSICS §8.8 另有 17 轮 FrameAllocation…）」口径互认注记 ✓（b8b833a35）+ FORENSICS §8.8 CEN 标注（d20e21b6d） |
| C3 家族口径 | **已闭环** | 维持 20:30 判定：三方同向「同一 corruption 域、非独立 bug 亦非同一崩溃链」 |
| C4 写者判罪强度 | **已闭环** | ADDENDUM :12「**写者判罪（机制级定罪、写点未点名）**」降格 ✓（b8b833a35），与 FORENSICS §13-2/COW-RETIRE §1 同级 |
| C5 storm_delta 极性/数值 | **已闭环（极性统一）** | 极性全仓一致（见 8.6.1②）；「42-74=慢」旧引已就地作废。残留如实标：6.5x 重算 1 悬项挂起（VERIFICATION-INDEX #1）；「基线 450-490」已定标销账（§8.6.5①） |
| C6 soak 身份/轮次 | **已闭环** | FORENSICS :285「PID 183378；R1-R7=基线、R8 起=fix+probe6」+§13-6（d834ccb68）；ADDENDUM :21 PID 183378 ✓；183376 仅存历史引用（8.6.1③） |
| C7 T3 90/100 vs 99-100 | **已闭环** | 维持：双口径互认注记 ✓ |
| C8 POISON md5 失效 | **已闭环** | 维持：§1 就地注记+§13-5。轻度残留：FULL.txt 去向未记录（证据保全口径可接受） |
| C9 ADDENDUM 体积声明 | **已闭环** | b8b833a35：47MB/1.8MB 全清（grep 零命中）；:23 改「.sig≈146B（全寄存器 TrapFrame 原件在 fix_r05_fork200.log）」；:24 fix2_* 命名叙述按实改写（soak_fix.py:77 改名防覆盖 phase-1 证据，fix_r05/fix_r06 仍在原名）。残留如实标：RUNBOOK :242/:271 仍「47MB」echo（非本审查范围文件、非我可动，留 RUNBOOK 属主） |
| C10 bgpids UAF 措辞 | **已闭环** | 维持：措辞已改 NULL 解引用口径 ✓ |
| C11 REPRO-RESULTS 失效引用 | **已闭环** | 维持：注记到位 ✓ |
| C12 hunk 计数 | **已闭环** | 维持：18 hunk 统一 ✓ |
| C13 快照 md5/行号标注 | **已闭环** | WAKESTATE §2.5 头注+9 处〔快照标签，随构建漂移〕（d834ccb68）+ PARKGEN 头注 + COW-RETIRE §0 ✓。轻度残留：ADDENDUM 自身 2 处快照 md5（:31 futex_stress.c 源、:52 build5 ELF）未标随构建漂移（fix-tlb2 文件禁碰，待其补） |

**最终小计：13/13 已闭环**（C1/C5/C8/C9/C13 附轻度残留或悬项，已逐条如实标注；残留均位于非本审查可改文件或属待定标悬项，不构成口径矛盾）。

#### 8.6.3 行号漂移 6 处 + 失效 2 处最终状态

| # | 位置 | 终态 | 证据 |
|---|---|---|---|
| #3 | cow.rs:1151→:1180 | **部分闭环** | FORENSICS :105/:137/:185 已注「修复前快照行号，现 prepare_cow_fault_inner @ :1180（漂移 +29），引用以函数名为主」（d834ccb68）；ADDENDUM :11/:45/:133 仍裸 1151——fix-tlb2 文件禁碰，留待其补 |
| #4 | objects.rs:99-103（补丁①前） | **已闭环** | FORENSICS :157 注「补丁①前快照（provider Option<&T>），现状 provider @ :105-106 Option<Arc<T>>」（d834ccb68） |
| #5 | objects.rs 四构造点混锚 | **已闭环** | FORENSICS :140 双锚标注（ctor 开行 :121/:143/:171/:195、_anchor 初始化行 :125/:147/:178/:202；174/198 双不符已注明）（d834ccb68） |
| #7 | page_index.rs retire 84-91→85-93 等 | **已标注（快照语义）** | 维持：COW-RETIRE §0 快照约定 ✓ |
| #8 | page_index.rs remove_node 516-545→579 | **已标注（快照语义）** | 维持：同上 ✓ |
| #9 | BGPIDS jobs.c 786-787/5412→784-786/5413 | **已就地更正** | 维持：7cd8308a2 ✓ |
| #10 | wait_queue.rs:328-332→现值 | **已闭环（实测修正）** | PARKGEN §2.4 三处快照注（d834ccb68）；本次终检实测（components/ax-task/src/sync/wait_queue.rs，注意不在 os/StarryOS 下）：`WaitWakeDelivery::Unavailable` 分支现 @ **:324-328**、`requeue_after_unavailable()` 调用 @ **:326**——原注「现 324-332」右端有误、§8.2 估值「→324-326」右端亦偏，PARKGEN :109 注记已按实测改「现 324-328，requeue_after_unavailable 调用 @ :326」 |
| #12 | BGPIDS-FIX-BASH.patch 头注 | **已就地更正** | 维持：7cd8308a2 ✓ |

另：文档级失效引用 2 处（REPRO-RESULTS.md、POISON md5/FULL.txt）终态=注记到位 ✓（C11/C8）。

### 8.6.4 audit-erratum.md 落盘去向处置（VERIFICATION-INDEX 悬项 #11，2026-12-21）

**结论：无独立 erratum 文件，勘误就地落档**。「audit-erratum」为勘误人署名（同 storm-reap/fix-tlb2 惯例），非文件指针——勘误落点：FORENSICS:291/302/326、WAKESTATE:5/132（§2.5）、PARKGEN-REAP:158-160，各处自带 commit 锚（42e2d09b0/d20e21b6d/d834ccb68）自证身份；全仓字面「audit-erratum.md」仅出现在 VERIFICATION-INDEX 悬项行自身。

**不建 AUDIT-ERRATUM-NOTES.md 的理由**：独立汇编页=第五本账，此后每次勘误都需双写同步，制造新的跨文漂移面——本轮 C1–C13 全部源于双账/双口径漂移，不再添同类风险源；现有「就地勘误小节 + FORENSICS §13 跨文汇总 + 本审查表」三层落档已覆盖检索需求。

**7 处署名消歧/指向修正（随本次 commit）**：FORENSICS:291（补「就地勘误，落档于本节」）、:302（勘误人署名消歧注）、:326（原「见 WAKESTATE-LAYOUT-AUDIT.md 2026-12-21 audit-erratum 勘误」→「WAKESTATE-LAYOUT-AUDIT.md:132 §2.5」文档:行指路）；WAKESTATE:5（署名消歧注）、:132（§2.5 标题补「就地勘误〔无独立 erratum 文件〕」）；PARKGEN-REAP:158（标题补「就地落档，无独立 erratum 文件」）、:160（补「勘误人署名」）。

### 8.6.5 悬项销账：450-490 出处定标 + fix2_r05.log.sig 0B 语义澄清（2026-12-21，只读比对销账）

**① 「基线 450-490」出处定标（VERIFICATION-INDEX 悬项 #2 销账）**：**= CEN 系列（旧 census ~13 轮，03:43 构建） 的实测区间，非 soak B 污染读数**。序列与轮次：`/tmp/soak_fix_results.baseline.log` CEN-R1..R13（03:45:34–06:07:37，即 fix_r\*.baseline.log 对应的 CEN 档（旧 census 系列）），storm_delta 实测 444/456/476/475/457/465/455/450/486/477/488/491/489（≈444–491，「450-490」为其区间概括）。原「疑 soak B R2 storm=456 交叉污染混入」假说**不成立**：456 系 CEN-R2 @ 03:56:54 读数，早于 soak B 起点（08:17:49 误启第二实例）逾 4 小时，且 soak B 无独立结果文件（数据混写 soak A 日志，见 ADDENDUM :21-22）。引用纪律不变：450-490（CEN 系列）、543-634（soak A 静默段）、42-74（soak A 洪水段）分属不同序列/工作态，**跨序列对比禁作判据**（VERIFICATION-INDEX §3 口径维持）；「6.5x 减速谜」= 旧极性（「低值=慢」）+ 跨序列对比的双重伪对比，随 C5 极性勘误作废，定量重算仍挂 VERIFICATION-INDEX #1。

**② fix2_r05_fork200.log.sig 0B 语义澄清（VERIFICATION-INDEX 悬项 #10 销账）**：**0B = 该轮 clean、签名 grep 零匹配产物，非写入失败/流程漏步/中断**。机制：.sig 由 soak.py / soak_fix.py:79 同一口径生成（`grep -i 'ASV] BRANCH|panic|drop_slow|RuntimeFailure|InvalidHandle|Multiple Errors|NSDROP|reason' %s > %s.sig`），0B=零匹配、146B=HIT 轮签名摘录；全 24 档 fix_r\*/fix2_r\*.log.sig 与各轮 panic 标志**一一对应**：fix_r05/r06（fix-R5/R6（=SOAK-R5/R6） panic=True）+ fix2_r06/r10/r11（fix2-R6/R10/R11 HIT panic=True）= 146B，其余 19 档 panic=False = 0B。fix2_r05 直接证据：11:39:06 start → 11:55:05 `timeout asv={} panic=False` → ARCHIVE 正常落盘（/tmp/soak_fix_results.log:68-70）。**不可补亦无需补**：该轮无签名可摘，补签=伪造；不标作废，以语义澄清销账。（fix_r\*.baseline.log.sig 为同 grep 在基线日志上的产物，基线日志匹配行众、量纲 MB 级，不在本判定。）
