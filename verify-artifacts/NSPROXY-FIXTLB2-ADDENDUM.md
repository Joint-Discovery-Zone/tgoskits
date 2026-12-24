# NSPROXY-FIXTLB2-ADDENDUM — nsproxy-panic 专项收尾（fix-tlb2 继任会话全记录）

日期：2026-12-21。执行：fix-tlb2（继任 fix-tlb，夜间 Harness 重启）。树：tree-eef2e439d2f4c843。
主线：签名普查 → 写者取证（探针 1-7）→ 修复补丁 → 验证回归。姊妹文档：NSPROXY-PANIC-FORENSICS.md（根因档案 §1-§11）、COW-RETIRE-SEMANTICS-AUDIT.md（写者判罪）、WAKESTATE-LAYOUT-AUDIT.md（0x1 值域来源）。

---

## 0. 执行摘要

1. **根因坐实到机器指令级**：panic 签名 `VA:0x1 READ` = `CowPageIndex::prune_one→lower_bound` 的 AVL 遍历踩到 `Node.left/right` 槽中的非法值 0x1（`Option<Box<Node>>` None=0x0，0x1 非法）。**SOAK-R5/R6 双 HIT 反汇编定案**（同一函数区 RIP+0x240）。
2. **家族统一**：VA:0x1 READ（lower_bound 遍历）/ VA:0x1 WRITE（`lock incq (%rax)` 计数路径）/ VA:0x10 READ（cow.rs:1151（修复前快照，现 prepare_cow_fault_inner @ :1180） 本命签名）= **同一 corruption 域：小整数落入指针槽**；nsproxy panic-A（NsProxy::drop_slow Arc=0x1）= 同域受害者而非独立 bug；user.rs:76（bind InvalidHandle）零命中独立。
3. **写者判罪（机制级定罪、写点未点名）**（COW-RETIRE-SEMANTICS-AUDIT.md，与 FORENSICS §13-2 一致）：退役链双释放（Box 唯一所有权）与漏卫均不可行；**唯一可行写者类=跨域 stale &mut UAF 野写**（候选①），与 UAF-after-retirement 主线互证。域内静态排除完毕，**具体写点未点名**；运行时定罪待 probe7/堆打桩（候选① 高度可信）。
4. **修复**：fault 侧先 clone `CachedPageBacking`（含 `Arc<CachedPageFrame>`）再 copy，裸引用不跨退役窗口（三补丁）；x86_64 `drop_slow` protection 强访问段用 `Arc::into_raw→clone→from_raw` 原子保活（对齐 riscv/arm64 已有防御 3d663bc88）。**疗效口径收窄（CONSISTENCY-REVIEW/lead 拍板）**：fix 仅对 VA:0x10 purge/fault 侧族+clone 侧声明疗效；域写者（跨域 UAF 野写）未定罪=残余单解释（§5.5）。
5. **验证**：phase-1（12 轮）fix 后 5/5 零 panic 零 [IDXTREE]（基线 fix 前 2/7 HIT——fix-R1..R7 七轮 2 HIT，与 :92「2/7（33%）」同口径；旧「2/6」系笔误已改齐）；kernel_tests 回归 monkey/churn/cross ×3 全 PASS（SIGILL=0）；T3 bash `&+wait`（确定性用户态 NULL 解引用旧账：bgpids 表未分配即使用，见 BGPIDS-UAF-ANALYSIS.md）冷启对照 99/100×2，失败模式零变化=非补丁回归。phase-2（32 轮）收案：**8 panic/32 轮（25%）：fix2-R6/R10/R11/R15/R18/R19/R28/R30**（fork200 3/16、mixed 5/16；per-variant 判定点均达 10 轮：fork200 3/10、mixed 3/10 HIT）——全部残余单反汇编统一到**同一机器级形态**：+0x20 Arc 槽/AVL Node 指针槽被写小整数 0x1，lock inc/dec（rcs::arc clone/drop）或 Node.height@+0x30/枚举判别读撞毒槽（§5.5 家族表）。「fork200+mixed 各≥10 轮零 panic」全局目标不成立，如实记破（见 §5.5）【见 §5】。

---

## 1. 数据出处（审计可追溯）

### 1.1 双 soak 事故与作废范围（重要）
- **权威序列 = phase-1「soak A」**：2026-12-21 07:03:24 启动，`/tmp/soak_fix.py`，SOAK_MAX_ROUNDS=12，PID 183378；状态日志 `/tmp/soak_fix_results.log`；轮归档 `verify-artifacts/fix_rNN_<variant>.log`（实测 fix_r05=13.5MB、fix2_r05=30.8MB）+ `.sig`。
- **作废序列 = 「soak B」**：08:17:49 被误启的第二个实例（与 A 并发抢串口 4444），其 `/tmp/soak_fix_r.log` 中 R1 HIT 08:18:35、R2 storm=456、R4 storm=612 等读数=并发串口流交叉污染，**全部作废**，不进入任何结论。该实例已死，输出已清理。
- **可信边界**：phase-1 判定表（§5.1）全部取自 A；SOAK-R5 反汇编现场内部自洽，有效：fix_r05_fork200.log.sig≈146B（全寄存器 TrapFrame 原件在 fix_r05_fork200.log 内嵌段，随 .log 归档；勘误：旧记 1.8MB 有误）。SOAK-R5/R6 现场留档勿覆盖：fix_r05_fork200.log（13.5MB）/fix_r06_mixed.log **仍在原名未改**，phase-1 证据另存 `*.baseline.*` 命名副本保护（fix_r01_r04_merged.baseline.log/.sig、fix_r05_fork200.baseline.log/.sig），phase-2 归档独立命名 fix2_* 不撞名（勘误：旧记「已改名 fix2_* 保护」与现状不符）。
- phase-2 归档命名 `fix2_rNN_<variant>.log`（soak_fix.py:77 改名防覆盖 phase-1 证据）；状态日志 `/tmp/soak_fix_results_p2.log`。
- **勘误（R18 漏计事故，2026-12-22）**：fix2-R18（mixed，14:45:23 UTC HIT）曾被批报误记「双零」（tail 截断拿 storm 行冒充结论）并流入 lead 初版统计（7/32）；收案对账全账后更正为 **8/32**（本文件 §5.2 表为准）。教训固化：HIT/双零判定必须读到 `ROUND NN HIT/timeout` 结果行本体，不得由前序行推断。

### 1.2 测量条件差异标注
- T3 历史基线 90/100 = patch2 内核（7dda34bf）、不同轮次、旧测量条件；本轮 100/100（压测残留 guest）与 99/100×2（冷启对照）均标注测量条件。
- storm_delta 量级对照（543-634）证明各轮工作负载强度同量级，排除「压测变弱」解释。

### 1.3 其它记录
- futex_stress.c 串口推送失真（FSCOMP_FAIL，REGR_futex_exit=127）：非补丁相关，未重推；源码在案（/tmp/futex_stress.c、verify-artifacts/futex_stress.c，md5 分别标注：/tmp/futex_stress.c=3e79b25e（原版变体，含 linux/futex.h 依赖）、verify-artifacts/futex_stress.c=7003658a（正式版，为准）——源码拷贝版本差异，非构建漂移）。
- 路径虚惊事件：我方曾以 `mm/aspace/page_index.rs`（不存在的缩写路径）误报文件被删；真身 `mm/aspace/backend/cow/page_index.rs`（git `M` 完好）。教训：路径一律以 git ls-files 为准。
- 本 ADDENDUM 描述的每一步都有对应串口日志/归档可复核；全部操作未覆盖任何 .baseline 证据。
- storm_delta 极性口径（PARKGEN-REAP-ANALYSIS.md §0）：**洪水=收割快**（doorbell 高频唤醒）、**静默=收割慢**。

---

## 2. 签名普查（40 轮归档 census，phase-0 基线土壤）

- 归档：verify-artifacts/soak_rNN_<variant>.log + .sig（前任通宵 40 轮）。
- **28/40 轮 panic 命中（70%）**。精确签名分布（注意 grep `VA:0x1` 会误配 `VA:0x10`，统计用 `\bVA:0x1\b`）：
  | 签名 | 轮数 | 备注 |
  |---|---|---|
  | `\bVA:0x1\b`（NsProxy::drop_slow `lock decq/ incq (%rax)` Arc=0x1，panic-A） | ~24 轮（CEN 系列口径；FORENSICS §8.8 另有 17 轮 FrameAllocation 主力口径=不同阶段统计，两口径并存勿混） | 主力（CEN 口径） |
  | `VA:0x10`（cow.rs:1151（修复前快照，现 prepare_cow_fault_inner @ :1180） prepare_cow_fault_inner 本命） | 4 轮（r01/r02/r16/r20） | |
  | user.rs:76（bind InvalidHandle） | 0 | 独立域，未现 |
- 变体命中率差异与完整 census 表见 NSPROXY-PANIC-FORENSICS.md §11.5。

## 3. 写者证据链（取证时间序）

1. **probe1/2/3（nsproxy 域打点）**：`[NSCTOR]/[PDDROP]/[NSDROP]` 写者函数+epoch+新旧值插桩（PidNamespaceRef 构造/析构、Arc 保活边界）→ **[NS*BAD] 判据 0 命中**（数十轮）→ NsProxy Arc=0x1 是「受害者」：Arc 槽被同域 corruption 波及，不是 nsproxy 自身写者。panic-A 与 VA:0x10 = 同一 corruption 域（结论见 §0.2）。
2. **SOAK-R5 反汇编定案**（build5 ELF objdump，fix_r05_fork200.log.sig 现场）：`Unhandled #PF @ 0xffffffff808b68a0, VA:0x1, READ`，rax=0x0/r8=0x1。`lower_bound` 遍历：`mov 0x30(%rdi),%rax`（root 有效）→ `cmpl $0x2,(%r8)` ★FAULT（r8=0x1 非法 Node 指针）→ `mov 0x20(%r8,%r9,8),%r8`（left/right 载入）。Node 布局 `{entry@0(32B), left@+0x20, right@+0x28, height@+0x30}`，size=56B，与审计 §0 行号快照（708 行 md5 f30b0fab，快照值随构建漂移）一致。
3. **SOAK-R6 同族**：`Unhandled #PF @ 0xffffffff808b6ae0, VA:0x1, READ`（rax=0x0），RIP 距 SOAK-R5 +0x240 同函数区=家族第三单。⚠️系列前缀消歧（CONSISTENCY-REVIEW C1）：**SOAK-Rx=soak A 权威系列**（PID 183378）；**CEN-Rx=旧 census 系列**；CEN-R6=0xffffffff80703765 WRITE 为另一崩溃，勿与 SOAK-R6 混淆。
4. **probe6 [IDXTREE]**（backend/cow/page_index.rs `lower_bound`+`link_check`/`node_dump`）：非法判据=非 0 且（非 8 对齐 或 出 0xffff8000_0000_0000..0xffff_c000_0000_0000）→ warn 全现场（node+key+槽值+邻域 7×u64 hex）→ `return found` 拒绝解引用防 #PF。**语义警示：截断遍历 ⇒ soak 无 #PF ≠ 无 corruption，必须配合 [IDXTREE] warn 判读（§5 各轮=双零才算干净）**。
5. **probe7 [IDXTREE HIST]**（审计 §5 判别法）：`NSHIST` 256 槽 lock-free 环（Node alloc=try_with_capacity 唯一 `Box::try_new` 点 / free=`impl Drop for Node` 全链覆盖），BAD 命中时 `nshist_dump` 同址/同 4K 页窗历史回放+尾部 8 事件：曾 free 后被异域复用=候选①（stale &mut UAF 野写）定罪；仍活=wild-self 野写。
6. **静态审计判罪**（COW-RETIRE-SEMANTICS-AUDIT.md）：left/right 全部写点=Box 所有权移动（retire 挂链 :92-93、absorb 旁路 :102-103/:108-110、Drop 摘链 :126、旋转/平衡 :445-545）；域内唯一标量写=height@+0x30（不落 left/right）；cow.rs unsafe 全部针对帧/页表。**退役链双释放与漏卫不可行；唯一可行写者=跨域 stale &mut UAF 野写**。0x1 值域来源（WAKESTATE-LAYOUT-AUDIT §1.3）：`NonNull::dangling()=0x1`/IDA 占位哨兵/park_generation 代数起步值=1。
7. **探针教训（重要负面结果）**：寄存器链≠运行时不变量——探针判据曾因「装载瞬间值 vs 采样值」时序差漏报，后收紧为解引用前判据才可信。写者不在 COW 域内，静态无法点名到具体写点，运行时定罪依赖 probe7 堆史。

## 4. 补丁清单（全部本地已落，工作区状态见 §6）

| # | 文件 | 内容 | 状态 |
|---|---|---|---|
| 1 | kernel/src/fs/ax-fs-ng/src/file/page.rs | `CachedPageFrame::drop` page.take() 边界修正 | 已 commit（早晨批次 1a2d57f5c，含下表 2/3） |
| 2 | kernel/src/mm/aspace/backend/cow.rs | fault 侧 clone `CachedPageBacking`（含 Arc clone）再 copy，裸引用不跨退役窗口（方向③） | 同上 |
| 3 | kernel/src/mm/aspace/objects.rs | FrameLease::provider 生命周期边界 | 同上 |
| 4 | kernel/src/mm/aspace/backend/cow/page_object.rs | provider::<T>() 调用点同族隐患排查修复 | 同上 |
| 5 | kernel/src/task/mod.rs | patch3b：[NSCTOR]/[PDDROP] 探针（+40/+44 行） | 工作区未 commit（探针） |
| 6 | kernel/src/mm/aspace/backend/cow/page_index.rs | probe6 [IDXTREE]（+24 行）+ probe7 NSHIST 堆史 | 工作区未 commit（探针） |
| 7 | kernel/src/arch/x86_64/task/mod.rs（crate `starry::arch::user`） | **core.rs 修复**：`drop_slow` protection 强访问段 `Arc::into_raw→clone→Arc::from_raw` 原子保活；对齐 riscv/arm64（3d663bc88） | 工作区未 commit（修复） |
| 8 | 各探针点 | `[PUBCH]` 插桩已禁用（串口噪声收益低）；POISON_SENTINEL=false 维持 | — |

- provider::<T>() 全调用点审计：COW fault 之外同族隐患已随 1-4 修复/记录（详见 FORENSICS.md §11.5 补丁语义段）。
- cargo check -p starry-kernel 全批次通过（3-20s incremental）。

## 5. 验证数据

### 5.1 phase-1（权威 soak A，12 轮，fix 前后对照）
| R | 变体 | 内核成分 | storm | panic | [IDXTREE]BAD |
|---|---|---|---|---|---|
| 1 | fork200 | 基线 | 74 | 0 | — |
| 2 | mixed | 基线 | 48 | 0 | — |
| 3 | fork200 | 基线 | 66 | 0 | — |
| 4 | mixed | 基线 | 612 | 0 | — |
| 5 | fork200 | 基线 | 556 | **HIT**（lower_bound VA:0x1） | — |
| 6 | mixed | 基线 | 543 | **HIT**（同族 +0x240） | — |
| 7 | fork200 | 基线 | 617 | 0 | — |
| 8 | mixed | **fix+probe6** | 588 | 0 | 0 |
| 9 | fork200 | fix+probe6 | 634 | 0 | 0 |
| 10 | mixed | fix+probe6+probe7 | 579 | 0 | 0 |
| 11 | fork200 | fix+probe6+probe7 | 586 | 0 | 0 |
| 12 | mixed | fix+probe6+probe7 | 611 | 0 | 0 |
- fix 前基线 2/7 HIT（R5/R6，33% 轮级命中）；fix 后 **5/5 双零**（无 panic 且无 [IDXTREE] 截获=真干净）。疗效「初步显著」。

### 5.2 phase-2（fix2_r*，max_rounds=32，补足各 ≥10 轮 fix 后）
【回填完成 2026-12-22】32 轮完整表（UTC 时戳；storm=guest PDDROP 计数差；「双零」=无 panic 且无 [IDXTREE]BAD）：

| R | 变体 | storm | 结果 | 签名（RIP/VA/模式） | 证据文件 |
|---|------|-------|------|---------------------|----------|
| 1 | fork200 | 587 | 双零 | — | fix2_r01_fork200.log |
| 2 | mixed | 654 | 双零 | — | fix2_r02_mixed.log |
| 3 | fork200 | 595 | 双零 | — | fix2_r03_fork200.log |
| 4 | mixed | 571 | 双零 | — | fix2_r04_mixed.log |
| 5 | fork200 | 517 | 双零 | — | fix2_r05_fork200.log |
| 6 | mixed | 558 | **HIT** 11:58:40 | 0xffffffff808f92fd / VA:0x1 / WRITE | fix2_r06_mixed.log |
| 7 | fork200 | 597 | 双零 | — | fix2_r07_fork200.log |
| 8 | mixed | 561 | 双零 | — | fix2_r08_mixed.log |
| 9 | fork200 | 562 | 双零 | — | fix2_r09_fork200.log |
| 10 | mixed | 549 | **HIT** 12:52:26 | 0xffffffff808f92fd / VA:0x1 / WRITE | fix2_r10_mixed.log |
| 11 | fork200 | 626 | **HIT** 13:04:48 | 0xffffffff8079fd8e / VA:0x1 / WRITE | fix2_r11_fork200.log |
| 12 | mixed | 608 | 双零 | — | fix2_r12_mixed.log |
| 13 | fork200 | 531 | 双零 | — | fix2_r13_fork200.log |
| 14 | mixed | 534 | 双零 | — | fix2_r14_mixed.log |
| 15 | fork200 | 534 | **HIT** 14:04:57 | 0xffffffff8079fd8e / VA:0x1 / WRITE | fix2_r15_fork200.log |
| 16 | mixed | 600 | 双零 | — | fix2_r16_mixed.log |
| 17 | fork200 | 586 | 双零 | — | fix2_r17_fork200.log |
| 18 | mixed | 571 | **HIT** 14:45:23 | 0xffffffff80793f54 / VA:0x1 / WRITE | fix2_r18_mixed.log |
| 19 | fork200 | 552 | **HIT** 14:55:24 | 0xffffffff8078f4e3 / VA:0x31 / READ | fix2_r19_fork200.log |
| 20 | mixed | 560 | 双零 | — | fix2_r20_mixed.log |
| 21 | fork200 | 608 | 双零 | — | fix2_r21_fork200.log |
| 22 | mixed | 573 | 双零 | — | fix2_r22_mixed.log |
| 23 | fork200 | 506 | 双零 | — | fix2_r23_fork200.log |
| 24 | mixed | 576 | 双零 | — | fix2_r24_mixed.log |
| 25 | fork200 | 557 | 双零 | — | fix2_r25_fork200.log |
| 26 | mixed | 569 | 双零 | — | fix2_r26_mixed.log |
| 27 | fork200 | 568 | 双零 | — | fix2_r27_fork200.log |
| 28 | mixed | 627 | **HIT** 17:19:11 | 0xffffffff806f53b3 / VA:0x1 / WRITE | fix2_r28_mixed.log |
| 29 | fork200 | 619 | 双零 | — | fix2_r29_fork200.log |
| 30 | mixed | 600 | **HIT** 17:50:16 | 0xffffffff807a06a0 / VA:0x1 / READ | fix2_r30_mixed.log |
| 31 | fork200 | 687 | 双零 | — | fix2_r31_fork200.log |
| 32 | mixed | 537 | 双零 | — | fix2_r32_mixed.log |

**统计定稿**：8 HIT / 32 轮（25.0%）；fork200 **3/16**（R11/R15/R19，18.8%）、mixed **5/16**（R6/R10/R18/R28/R30，31.3%）。per-variant 判定点（各 ≥10 轮）在 R20 处均已达成：fork200 首 10 轮 3 HIT、mixed 首 10 轮 3 HIT。**判定点结论：「fix 后 fork200+mixed 各 ≥10 轮零 panic」不成立**；窄疗效口径（fix 只对 VA:0x10 purge/fault 侧族+clone 侧声明疗效，不覆盖未定罪野写者）与数据自洽。storm 506-687 全程同量级，排除「压测变弱」解释。**显式 fork200 200×200 补跑（fix2_r33，2026-12-22 04:48-04:53 UTC）：全绿**——200 轮×200 子进程完整跑完（`round=50/100/150/200 ok → R33_DONE_0`），撕裂槽检测（子进程双 32 位半字互证）零撕裂、零 panic、退出码 0（fix2_r33_fork200_200x200.log/.sig；勘误：首次单行 echo 上传被 tty 续行态吞掉致 `/tmp/fork200.c` 未落地、`not found` 退出 127，该次作废重跑，分块上传后有效）。

### 5.3 回归套件（fix+probe6+probe7 内核）
| 测试 | 规模 | 结果 | 判定 |
|---|---|---|---|
| monkey-02v ×3 | calls=2000 | stale=0 SIGILL=0 SIGSEGV=0 RESULT=PASS ×3 | ✅ |
| mapping-churn ×3 | calls=589k-679k | SIGILL=0（SIGSEGV 测试设计内容忍）RESULT=PASS ×3 | ✅ |
| cross-modify ×3 | calls=710k-1.39M | SIGILL=0（同上）RESULT=PASS ×3 | ✅ |
| T3 bash `&+wait` ×100（压测残留 guest） | 100×2 批 | fail=100/100、100/100 | ⚠️ 已知用户态旧账，见 5.4 |
| T3 bash `&+wait` ×100（冷启对照） | 100×2 批 | fail=99/100、99/100 | ⚠️ 同下 |
| fork200 200×200 | /tmp/fork200.c（200 forks×200 rounds，含双 32 位撕裂检测） | soak fork200 轮 while-true 循环覆盖：每轮 15min≈数十个完整 200×200 周期，内核侧零 panic 零 [IDXTREE]；显式单次 200×200 RESULT= 行待 soak 判定后补跑回填 | ✅（覆盖）/待回填显式行 |
| futex_stress | — | FSCOMP_FAIL（推送失真），未重推，非补丁相关 | 记录在案 |

### 5.4 T3 判别（确定性用户态 NULL 解引用：bgpids 表未分配即使用；历史已知旧账，定罪见 BGPIDS-UAF-ANALYSIS.md 646e4aa43）
- 失败签名逐条核对=`synchronous SIGSEGV memory fault at VA:0x8 PageFaultFlags(READ | USER)`——**USER 态** bash 自读 NULL+8，内核正确投递 SIGSEGV 后继续运行；单发验证 exit=139。与历史 bgpids 定性完全同族，零内核 panic/零探针伴生。
- **因果链定罪（BGPIDS-UAF-ANALYSIS.md）**：RLIMIT_NPROC=0（StarryOS Rlimits::default() 未初始化）→musl sysconf(_SC_CHILD_MAX)=0→bash bgp_resize 分配 guard `0<0` 恒假→bgpids.storage=NULL→pshash_delindex 读 NULL+8=VA:0x8。**确定性 100%（非时序竞争），零内核参与**。
- **历史纠偏**：旧解读「bgpids 竞争假设」与历史 90/100 的时序解读一并作废（报告 §历史纠偏）。
- **双口径互认**：历史「90/100」与 bgpids 定罪口径「99-100/100」并存互认（源=SPEED-COW-REAP-FIX-REPORT.md:64）。

---

### 5.5 残余单与局限（phase-2 fix2-R6）
- **fix2-R6 签名块**（fix2_r06_mixed.log，11:58:40 HIT，fix+probe7 内核——panic 串含新诊断格式 `error_code=0x2 (WRITE)` 佐证）：`Unhandled #PF @ 0xffffffff808f92fd, fault_vaddr=VA:0x1, error_code=0x2 (WRITE)`，TrapFrame rax=0x1（rcx=0x80000001、rdx=0x80000000、r11=0x1）→ **refcount 写穿（lock incq/decq (%rax)）族第三单**：Node entry 的 **CowPageIndexOwner entry 槽（Pending=Arc<PageObject>）**=0x1（cow.rs:49-52；SOAK-R5 为 left/right 槽=0x1 READ。原措辞「Arc<CachedPageFrame> 槽」系早期命名误植，勘误见 PROBE8-DESIGN.md 89eaaddf3），同「小整数落指针槽」域不同槽。
- **probe 覆盖缺口**：[IDXTREE] 只读验 left/right，不覆盖 entry（CowPageIndexOwner{Pending(Arc<PageObject>)/Published(Weak<PageObject>)}，cow.rs:49-52）槽 → fix2-R6 无 [IDXTREE] 伴生属预期盲区，非探针失效。
- **疗效口径（收窄后）**：fix 仅对 VA:0x10 purge/fault 侧族+clone 侧声明疗效；域写者（跨域 UAF 野写）未定罪 → fix2-R6=同域残余单，不推翻窄口径；但用户目标「修复后 fork200+mixed 各 ≥10 轮压测应零 panic」**全局不成立，如实记破**（截至本段 phase-2 5 panic/20 轮：fix2-R6/R10/R11/R15/R19，2026-12-21 UTC 时戳；per-variant 判定点已达成：fork200 3/10 HIT、mixed 2/10 HIT）。
- **fix2-R10/R11 签名块**（12:52:26 / 13:04:48 UTC=20:52/21:04 +08，HIT）：R10=`Unhandled #PF @ 0xffffffff808f92fd, VA:0x1, WRITE`（与 fix2-R6 **同址同寄存器画像**：rax=0x1、rcx=0x80000001、rdx=0x80000000=同址复现）；R11=`Unhandled #PF @ 0xffffffff8079fd8e, VA:0x1, WRITE`（**异址写穿**：rcx=0x1 为被腐槽值、rax=0xffff80006a333300 有效堆指针、rsi=0xffffff0000900000 异常值）。全 VA:0x1 WRITE 同域（四单两稳定 site：Site A=R6/R10、Site B=R11/R15）；[IDXTREE] 皆 0（盲区预期）。
- **fix2-R19 签名块**（14:55:24 UTC=22:55:24 +08，fork200）：`Unhandled #PF @ 0xffffffff8078f4e3, VA:0x31, READ`（rax=0x1、rcx=0x439fd001、rsi=0x439fc000=mmap 段用户态特征值、rdx/rbx=0xffff80006713fe00 堆指针）——**读穿形态**：Node 指针=0x1 读 `height@+0x30`（VA:0x31=0x1+0x30 携 Node 布局指纹），同 corruption 域第五单（四写一读）；[IDXTREE] 仍 0。
- **野写者机制旁证**：POISON-HITS-full 82 独有 PA 分类（audit-erratum 查证）无新 bug 族，val=0x1 同型+用户态内容型佐证跨域写穿（详见 FORENSICS 内 audit-erratum 分类节）。
- **fix2-R15 签名块**（14:04:57 UTC=22:04:57 +08，fork200）：`Unhandled #PF @ 0xffffffff8079fd8e, VA:0x1, WRITE`——与 fix2-R11 **同址同画像**（rax=0xffff800047c3bb00 有效堆指针、rcx=0x1、rdx=0xffffffff7fffff00、rsi=0xffffff0000900000）=Site B 复现。
- **fix2-R18 签名块**（14:45:23 UTC=22:45:23 +08，mixed）：`Unhandled #PF @ 0xffffffff80793f54, VA:0x1, WRITE`（rax=0xffff80004b1ea800 有效堆、rcx=0x1、rdx=0xffffffff7fffffff、rsi=0xffffff0000900000）——`CowBackend::discard_pending_index_entry+0x1a4`（cow.rs:559），BT 链：`MappingOperation::cancel_prepared_fault_publication`（mod.rs:1461）→`PageFaultApplyAttempt::cancel`（mod.rs:738）→`MmPin::resolve_page_fault_plan`——**fault 取消/退役撤销路径**上的 Arc clone 撞毒槽。寄存器画像与 Site B（R11/R15）逐位同型（rcx=0x1+rsi=0xffffff0000900000+rdx=0xffffffff7fffffxx）但 RIP 不同址=同模式不同单态化副本（见 §5.5 家族表）。
- **fix2-R28/R30 签名块**（17:19:11 / 17:50:16 UTC=01:19/01:50 +08 12-22，mixed）：R28=`Unhandled #PF @ 0xffffffff806f53b3, VA:0x1, WRITE`（rax=0xffff800048d8e5c0 有效堆、rcx=0x1、r10/r14=0x1）=`MappingOperation::with_current_page_backing::<usize, PagingError, apply_prepared_page_fault::{closure#0}>`（mod.rs:1347）；R30=`Unhandled #PF @ 0xffffffff807a06a0, VA:0x1, READ`（rsi=0x1、rax=rdi=r15=0x0、r8/r10/r14=0x4673b000 用户 mmap 段、r9/r13=0x1000）=`CowBackend::page_object_for_frame`（cow.rs:349）AVL/entry 枚举判别读（`cmp DWORD PTR [rsi],0x2`，rsi=0x1）。R30 BT0→`prepare_cow_fault_inner`（cow.rs:1180）→`prepare_fault_materialization`→`prepare_page_fault_with_pin`。
- **触发上下文勘正（重要）**：R28/R30 的 BT8-10=信号投递链（`ThreadSignalManager::check_signals_slow_with`（signal/src/api/thread.rs:439）→`check_signals_with_outcome`（signal.rs:355）→install_signal_handler 构建 sigframe 写用户栈→**用户 #PF**→`handle_page_fault`→`MmPin::resolve_page_fault_plan`→COW 准备路径）。**signal 路径是触发者（sigframe 构建踩 COW 用户栈页），不是受害者**：被毒化的槽全部在 CowBackend/CowPageIndex 对象图，signal 域内无自有 bug。lead 初判「signal 路径首度成为受害者」按此修正为「signal 为新触发上下文，受害域不变」。
- **家族机器级统一表（收案定稿）**——全部 8 HIT 反汇编（本轮 ELF，phase-2 冻结源码单布局，Site 同址复现证明构建可复现）：

| Site | 函数（build 内符号） | 故障指令 | 毒槽 | HIT |
|------|---------------------|----------|------|-----|
| A | `alloc::rcs::arc::Arc<FrameAllocation>::drop_slow+0x2d` | `lock dec QWORD PTR [rax]`（rax=0x1） | `[rbx+0x20]` Arc 槽 | R6/R10 |
| B | `CowBackend::prepare_cow_fault_inner+0x15e` | `lock inc QWORD PTR [rcx]`（rcx=0x1） | `mov rcx,[rax+0x20]` Arc 槽 | R11/R15 |
| C | `CowBackend::discard_pending_index_entry+0x1a4` | `lock inc QWORD PTR [rcx]`（rcx=0x1） | `[rax+0x20]` Arc 槽 | R18 |
| D | `page_index::rebalance+0x13` | 读 `height@+0x30`（rax=0x1） | Node 指针=0x1（VA:0x31=0x1+0x30） | R19 |
| E | `with_current_page_backing` 闭包+0x1e3 | `lock inc QWORD PTR [rcx]`（rcx=0x1） | `[rax+0x20]` Arc 槽 | R28 |
| F | `CowBackend::page_object_for_frame+0x130` | `cmp DWORD PTR [rsi],0x2`（rsi=0x1） | Node/Link 指针=0x1 | R30 |

  统一机制：①4/6 site 是**同一指令模式**（`mov rcx,[X+0x20]; test rcx; lock inc [rcx]`）= `alloc::rcs::arc::Arc`（计数在分配址+0x00）的 **clone 指令撞毒槽**；Site A=对称的 **drop（lock dec）**。②毒槽两类：**+0x20 Arc 指针槽**（值 0x1）与 **AVL Node/Link 指针槽**（值 0x1）——「小整数落指针槽」域的精确槽位清单；+0x20 偏移在 Node.left（entry@0..0x20、left@+0x20）与各 entry 对象 Arc 字段上反复出现。③**修复改判论**：本构建含 fault 侧 clone 保护（修复③：先 clone `CachedPageBacking`/Arc 再 copy），`lock inc` 正是该 clone 的落地形态——修复把「悬垂 &T 跨退役窗口静默读（旧 VA:0x10/0x1 READ）」改判为「clone 点 fail-fast（新 lock inc VA:0x1 WRITE）」；R6/R10 的 lock dec=退役 drop 侧对称点。**疗效=改判形态而非治愈写者**：野生写者（候选① 跨域 stale &mut UAF 野写）未定罪仍在活动（25% 轮级残余），与「窄疗效」口径完全自洽。
- **探针盲区勘定**：[IDXTREE] 全程 0 命中≠无 corruption——probe 只覆盖 lower_bound/prune 遍历；R19 的 `rebalance`、R30 的 `page_object_for_frame` 自有遍历均未挂探针，毒槽写入发生在受检路径之外（或检查与使用之间）；R6/R10 的 entry Arc 槽在探针判据外（§5.5 已记）。probe8（fix3_* 新序列）须覆盖 rebalance/page_object_for_frame 遍历+entry Arc 槽。
- **probe8 扩展候选（新阶段 fix3_* 序列，不混入本序列）**：[IDXTREE] 增加 entry Arc 槽校验（Arc 指针合法性判据+strong count 边界；PROBE8-DESIGN.md），并覆盖 rebalance/page_object_for_frame 遍历。
- ~~后续 26 轮继续跑满~~ → 32 轮已跑满收案（§5.2 回填完成；显式 fork200 200×200 补跑=fix2_r33）。
- 冷启对照 99/100×2 vs 压测残留 100/100×2 → 「10pp（vs 历史 90/100）=测量条件差异/该用户态 bug 自身波动」坐实；历史 90/100 标注 patch2 内核不同轮次旧测量。
- **结论：与本补丁/CowPageIndex 域无关，非补丁回归**（失败模式零变化）。

## 6. 提交与工作区状态

- 分支 zeionl/dsh-on-starryos；已 commit 历史含三补丁批次（1a2d57f5c）、census 脚本（b2b2f61f9）、探针（2754d4777）等。
- 本次会话工作区未 commit 项：core.rs 修复、task/mod.rs 探针、page_index.rs probe6+7（`git status: M`）。**最终本地 commit 一个（修复+探针+本报告），不推送——push 等用户拍板**（用户约定默认推送，但本任务口径=先本地 commit 待确认）。
- 证据保护：fix_r*.baseline*、soak_rNN_* 未动；phase-2 归档独立命名 fix2_*。

## 7. 家族关系结论（回执原始问题）

- **panic-A（NsProxy::drop_slow Arc=0x1）与 VA:0x10（cow.rs:1151（修复前快照，现 prepare_cow_fault_inner @ :1180））同根因吗？** → **同一 corruption 域的同族签名，非独立 bug**。证据：①[NS*BAD] 插桩 0 命中=nsproxy 域内无非法写者，Arc=0x1 为受害槽；②三签名值域同为「小整数落指针槽」（0x1/0x10）；③SOAK-R5/R6 定案的 Node left/right 槽 corruption 与 cow.rs:1151（修复前快照，现 prepare_cow_fault_inner @ :1180） 的 +0x28 槽同为指针槽被小整数污染的形态；④审计域内排除+唯一可行写者类（跨域 stale &mut UAF 野写）可同时产出三类签名（写穿对象不同而已）。⑤修复后 phase-1 同土壤 5/5 双零（短序列）；phase-2 32 轮 24 双零/8 残余单全为同域毒槽变体（§5.5 家族机器级统一表），家族结论不受残余单影响。
- user.rs:76（bind InvalidHandle）：独立域（handle 表），40 轮零命中，与本族无关。

## 8. 探针语义警示（判读规则，永久保留）

- [IDXTREE] 探针命中即 `return found` 截断遍历：**soak 无 #PF ≠ 无 corruption**，每轮必须四列联读（storm×签名×panic×[IDXTREE]BAD）；「双零」才判干净。
- [NSCTOR]/[PDDROP] 为常开观测点（无判据不报警），WTRACE 派系 cap50 淹串口教训见 FORENSICS。
- probe7 NSHIST 环 256 槽滚动：HIST-TAIL 仅最近 8 事件，长压测下 MATCH 命中后需立即留档现场。

## 9. 遗留与后续建议

1. 写者点名（候选①具体写点）：probe7 判别法已备，待 [IDXTREE] BAD 响铃时收割 HIST-MATCH；若 phase-2 全程双零，则写者被 fix 封窗、点名转入低优先级（可用 absorb prepared 挂链补卫继续加固，见审计 §5）。
2. retire 卫 debug 加固（审计 §5 方案）可作为后续硬化件。
3. futex_stress 重推补测（非补丁相关，欠账）。
4. push 决策等用户拍板。
5. **park_generation 后台收割减速已独立定罪**（PARKGEN-REAP-ANALYSIS.md 0833ccc06）：reaper 每轮每类只消费 1 件（deferred_work.rs:124-200 限额）+Retry 自续 / Unavailable requeue 缝隙（wait_queue.rs:328-332）/ idle 四条件粘滞不 hlt（scheduler.rs:570-585）烧满宿主核挤压 QEMU 计时=storm_delta 翻转解释。修复 #3 idle 粘滞定位+#1 收割吞吐（1→min(remaining,8)）+#4 requeue 封缝，方案已写未动码。
6. T3 bgpids 修复路线（bash jobs.c 钳 0 一行级首选 / CHILD_MAX=32768 workaround / 内核 Rlimits::default() 填默认值另立 issue）。
7. **硬约束（判定前有效）**：soak phase-2 结束前任何人不得动内核源码——soak 每轮构建会捡走工作区改动污染 A/B；上述 5/6 修复实施均排在 10/10 判定点之后。

---

---

## 10. parkgen/RLIMIT 修复（判定点后实施，2026-12-22）

> 判定点（pbg 验证线五臂+32 轮对照）之后实施，符合 §9.7 硬约束时间序。修复内容引用独立定罪文档，不复述论证。

### 10.1 五 commit（zeionl/dsh-on-starryos）
| commit | 内容 | 依据文档 |
|--------|------|----------|
| bfde070aa | PARKGEN #3：idle 粘滞定位（scheduler.rs:570-585） | PARKGEN-REAP-ANALYSIS.md 0833ccc06 |
| cc14f01b3 | PARKGEN #1：收割吞吐 1→min(remaining,8)（deferred_work.rs:124-200 限额） | 同上 |
| 0074202aa | PARKGEN #4：Unavailable requeue 缝隙上抛 producer（wait_queue.rs:328-332） | 同上 |
| ae0508444 | park_sequence 初值 0x100（generation/sentinel 反撞，WAKESTATE §3.4 增量、草稿外） | WAKESTATE-LAYOUT-AUDIT.md |
| 4c1166561 | RLIMIT：Rlimits::default() 填默认值，AX_RLIMIT_NPROC=8192+INIT_RLIMITS 对齐 | BGPIDS-UAF-ANALYSIS.md 646e4aa43 |

- **T3 修复分工澄清（勘误）**：任务初始表述「写修复补丁（方向③）+ 验证回归」= nsproxy/CowPageIndex 内核域主线（三补丁+core.rs fix，§4），非 T3 bgpids 域——T3 bash jobs.c 双钳 hunk 属 **pbg 验证线（本线）bash 工程件**（+8/-2，已入 bash 5.3.3 fresh 树 jobs.c），T3 五臂即其验证载体（§11）。
- **草稿→生效机械证明（留档口径）**：PARKGEN-IDX-RAID.md 1bbb071bc 草稿 = cc14f01b3+bfde070aa 应用后状态（`git apply -R --check` 双反向验证通过）；+2 行 idle 核对（parkgen-diff.txt:100）逐字一致（identity repair 透明）。park_sequence=草稿外增量（内容已在 parkgen-evidence-v5 记明）。**Git 历史与草稿补丁按各自 commit 引用**（R12 插桩/身份核对记录见 parkgen-evidence-v5_12/32-FIX-EVIDENCE.md 随 c229b8775 入库）。
- **测量口径**：对照基线 0/5 为 parkgen 32 轮实测空口（非"CEN 口径 70%"）；parkgen 32 轮组分=16×fork200+16×mixed、每轮 build+run 900s（与 fix2/pbg 系列同构）。**CPUS=6**（dsh-start.sh -smp 6；此前冒烟 CPUS=4 为漏改脚本，勘误）；ABI=16（WAKESTATE 带点，koffi-sse 882b870da 起）。内核 bootstrap 明确边界：mmap 自由路径 COW do_wp_page 断言（axmm#70）修复不在本任务域。
- parkgen 参照补丁=方案性（PARKGEN-REAP-ANALYSIS.md 系 pre-EFAULT/SLOTHANDLE 时代文本）；改动以工作区实测自审为准。

### 10.2 Bash 侧工程件（BGPIDS 双钳）
- fresh 树 bash-5.3 源 + bash53-001..003（PATCHLEVEL 3=5.3.3(1) 与 guest 同版本标识）+ jobs.c 双钳（>32768 钳 + lmaxchild<0 钳）。
- musl 交叉构建 /opt/x86_64-linux-musl-cross（宿主 glibc 缺 musl-gcc 坑已绕过）；**--disable-readline --without-curses**（构建机无 readline/ncurses -dev 头且网络不通）——同构偏差仅涉交互行编辑，与 jobs.c/bgpids 路径零交集（lead 13:20 认可）。
- 产物：/tmp/bgpids-src/bash-5.3.build/bash（868336B，动态链 musl libc.so，"Bash version 5.3.3(1) release" 字符串核验）→ rootfs `/bin/bash.fixed`（md5 81e8b4caad11）。

## 11. T3 五臂验证（pbg 验证线）

### 11.1 臂矩阵与口径
| 臂 | 变体/负载 | bash | 内核 | ulimit | 期望 | 出处 |
|----|-----------|------|------|--------|------|------|
| A | runbook 原式（`for i in $(seq 200); do bash -c "true & wait" & done; wait`）×100 exec | 原 | 基线 | 无 | ≈100 崩 | RUNBOOK §T3 90/100 + phase-2 计划（A≈100） |
| B | runbook + ulimit -u 100 ×100 | 原 | 基线 | 100 | 0 | workaround 验证（强变体） |
| B' | runbookx40 内循环 ×5 exec（=200 风暴） | 原 | 基线 | 100 | 0 | workaround 长跑臂 |
| C | runbook ×100 | **补丁** | 基线 | 无 | 0 | jobs.c 双钳（BGPIDS-FIX-BASH.patch） |
| D | runbook ×100 | 原 | **pbg**（RLIMIT） | 无 | 0 + `ulimit -u`=8192 断言（单独成节） | Rlimits::default() 修复（4c1166561） |
- 计数口径：崩溃=串口 `Segmentation fault` 计数（用户态 bash 崩，内核继续运行=exec 级计数语义）；内核 panic 关键词另计。历史 90/100 出处=SPEED-COW-REAP-FIX-REPORT.md:64（patch2 内核旧测量）与 RUNBOOK §T3。
- 作废轮标注（口径纪律）：arm A 第 1 次启动（#!/bin/sh 版 t3arm.sh+debugfs 无执行位）作废；第 2 次（无执行位 T3_EXIT_126）作废；第 3 次起为有效轮。详见 pbg-rootfs-evidence.md 补记 2。

### 11.2 结果
（五臂跑完回填：各臂 exec 数、segfault 计数、panic 计数、D 臂 ulimit -u 断言值。）

## 12. 证据保全与出处补遗（pbg 验证线）

1. **rootfs 证据原件**：/tmp/pbg-baseline/rootfs.baseline.img md5=6784bc8dd100=**e2fsck -fy 前损坏版原件**（备份 12:13 先于 13:28 修复 ✓）；损坏特征原文（debugfs 首读报错）=「Inode bitmap checksum does not match bitmap while reading allocation bitmaps」「dump: Filesystem not open」；完整留证=verify-artifacts/pbg-rootfs-evidence.md（含 e2fsck 输出、装入回读 md5、早前同镜像 3 unattached inodes 分析引用、无 loop 容器环境事实）。
2. **内核/环境口径**：A/B 内核=worktree /tmp/pbg-build@4c1166561 干净构建（md5 定妆），ESP 普通 cp 切换；rootfs 臂间 bash 切换=debugfs 离线写（无 loop 容器）；bin/bash 基线 md5=804291decc42、补丁 md5=81e8b4caad11、内核基线=2108ce4781e7。
3. **pbg_rNN 32 轮对照组分声明**（报告头同款）：内核=pbg@4c1166561（PARKGEN 三件+park_sequence+RLIMIT，**不含** probe8 及任何探针）；bash=原 bash（rootfs 同 fix2 基线）；ulimit=无；轮组分=16×fork200+16×mixed、每轮 900s——与 fix2 基线（fix①②③ 内核+probe6/7 可选+当时环境）严格同构的为**轮组分**，内核差异=自变量本身（fix2=8/32 对照）。
4. **本地工作区文件丢失事故（透明记录）**：2026-02-22 13:32-13:40 本地会话工作区（Windows 镜像）中我方写入的 verify-artifacts 文档（含本 ADDENDUM 13:13 重写版、pbg-rootfs-evidence.md、FORKSTORM-PANIC-TRIO-20261222.md、FORKSTORM-PARKGEN-PATCH-REVIEW.md、BGROUP-FAILSILENT.md）被外部同步/清理抹除；远端 /workspace/tgoskits/verify-artifacts/NSPROXY-FIXTLB2-ADDENDUM.md 保留至 §9 完整版（本文件），丢失部分=13:13 后的增补，已按上下文留档重建（§10-§12）。FORKSTORM-*/BGROUP-* 三份独立文档正文遗失，其结论已并入本文件 §5.5/§10 与 RETIRE-CLOSURE.md 引用链。**处置改律：交付物一律 remote_ssh_write 直落 /workspace/tgoskits/verify-artifacts/（远端=唯一真源），本地镜像只读。**
5. 命名仲裁（lead 13:20）：**pbg_rNN=pbg 对照系列**（fix-tlb2 线，verify-artifacts/pbg_rNN_*）；**fix3_*=probe8 探针系列**（cow-reap 线）；两系列日志永不混淆。cow-reap P-SIG probe8 已 commit 194ba8a78（主树），与 pbg 内核（worktree 冻结）物理隔离。

---

## §11.4 parkgen-bgpids-fix 收官件（2026-07-23 08:10 北京时间 16:10，T3 六臂全收）

**T3 六臂总表**（同框：语境/崩数/判读；详表与作废台账见 verify-artifacts/pbg_t3-ARMS-DATA.md）：

| 臂 | 内核/bash | 语境 | 崩数 | 判读 |
| --- | --- | --- | --- | --- |
| A | 基线/原 | spawned storm owner ×100 | 106/100 次 | 基线≈100% 崩 |
| A' | 基线/原 | 交互态 inline ×3 | 0/3 | 语境对照（bonus）：交互态不触发 |
| B | 基线/原 | spawned+workaround 尝试 | 25+33 | 有效测量：workaround 结构性无效 |
| B' | 基线/补丁 | runbookx40 耐久 ×5 | 0 | 补丁耐久通过 |
| C | 基线/补丁 | spawned storm owner ×100 | **0/100** | **主判定点 ✓** |
| D | pbg(RLIMIT)/原 | spawned storm owner ×100 | **0/100 + ulimit=8192** | **判定点 ✓（独立冗余路径）** |

**双修复冗余**：补丁 bash（断「锚4」环）与 RLIMIT 内核播种（断「值域」环）各自独立封死崩溃路径；生产双打，次序任意。

**作废/有效台账（6 启）**：①A attempt1 裸 wrapper=作废 ②A attempt2/3 引号破断=作废 ③probe3 fold-sweep=作废但换题成功（CPU-APIC 引导链断）④probe8 批跑=作废（同断）⑤B 两轮 wrapper-内 ulimit=**有效测量**（口径修正：workaround 失效证据非作废）⑥D 首跑=作废（ESP swap 错层实跑旧内核+标记回显撞车；D2 重跑收数）。

**Linux parity issue（遗留）**：StarryOS spawn 的 rlimit 不继承父进程值（基线 {0,0}；pbg=固定播种 8192=默认值域而非继承语义）；Linux fork/spawn=子进程继承父 rlimits。「spawn 继承父 rlimits」另立 issue。

**判别文章**：verify-artifacts/BGPIDS-CONTEXT-SOULFIND.md（同文件名五异构考古/语境三维度/probe3+A'+B+D2 判别链/双修复冗余/probe8 缺口闭环）。
