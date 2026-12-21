# NSPROXY-FIXTLB2-ADDENDUM — nsproxy-panic 专项收尾（fix-tlb2 继任会话全记录）

日期：2026-12-21。执行：fix-tlb2（继任 fix-tlb，夜间 Harness 重启）。树：tree-eef2e439d2f4c843。
主线：签名普查 → 写者取证（探针 1-7）→ 修复补丁 → 验证回归。姊妹文档：NSPROXY-PANIC-FORENSICS.md（根因档案 §1-§11）、COW-RETIRE-SEMANTICS-AUDIT.md（写者判罪）、WAKESTATE-LAYOUT-AUDIT.md（0x1 值域来源）。

---

## 0. 执行摘要

1. **根因坐实到机器指令级**：panic 签名 `VA:0x1 READ` = `CowPageIndex::prune_one→lower_bound` 的 AVL 遍历踩到 `Node.left/right` 槽中的非法值 0x1（`Option<Box<Node>>` None=0x0，0x1 非法）。**SOAK-R5/R6 双 HIT 反汇编定案**（同一函数区 RIP+0x240）。
2. **家族统一**：VA:0x1 READ（lower_bound 遍历）/ VA:0x1 WRITE（`lock incq (%rax)` 计数路径）/ VA:0x10 READ（cow.rs:1151（修复前快照，现 prepare_cow_fault_inner @ :1180） 本命签名）= **同一 corruption 域：小整数落入指针槽**；nsproxy panic-A（NsProxy::drop_slow Arc=0x1）= 同域受害者而非独立 bug；user.rs:76（bind InvalidHandle）零命中独立。
3. **写者判罪（机制级定罪、写点未点名）**（COW-RETIRE-SEMANTICS-AUDIT.md，与 FORENSICS §13-2 一致）：退役链双释放（Box 唯一所有权）与漏卫均不可行；**唯一可行写者类=跨域 stale &mut UAF 野写**（候选①），与 UAF-after-retirement 主线互证。域内静态排除完毕，**具体写点未点名**；运行时定罪待 probe7/堆打桩（候选① 高度可信）。
4. **修复**：fault 侧先 clone `CachedPageBacking`（含 `Arc<CachedPageFrame>`）再 copy，裸引用不跨退役窗口（三补丁）；x86_64 `drop_slow` protection 强访问段用 `Arc::into_raw→clone→from_raw` 原子保活（对齐 riscv/arm64 已有防御 3d663bc88）。**疗效口径收窄（CONSISTENCY-REVIEW/lead 拍板）**：fix 仅对 VA:0x10 purge/fault 侧族+clone 侧声明疗效；域写者（跨域 UAF 野写）未定罪=残余单解释（§5.5）。
5. **验证**：phase-1（12 轮）fix 后 5/5 零 panic 零 [IDXTREE]（基线 fix 前 2/7 HIT——fix-R1..R7 七轮 2 HIT，与 :92「2/7（33%）」同口径；旧「2/6」系笔误已改齐）；kernel_tests 回归 monkey/churn/cross ×3 全 PASS（SIGILL=0）；T3 bash `&+wait`（确定性用户态 NULL 解引用旧账：bgpids 表未分配即使用，见 BGPIDS-UAF-ANALYSIS.md）冷启对照 99/100×2，失败模式零变化=非补丁回归。phase-2（32 轮配置）补样本中；**fix2-R6/R10/R11/R15/R19 残余单如实记破**（同域——R6/R10 同址 Site A refcount 写穿、R11/R15 同址 Site B 写穿 rcx=0x1、R19 读穿 Node.height@+0x30，四写一读，值全为 0x1 族；「fork200+mixed 各≥10 轮零 panic」全局目标不成立，见 §5.5）【见 §5】。

---

## 1. 数据出处（审计可追溯）

### 1.1 双 soak 事故与作废范围（重要）
- **权威序列 = phase-1「soak A」**：2026-12-21 07:03:24 启动，`/tmp/soak_fix.py`，SOAK_MAX_ROUNDS=12，PID 183378；状态日志 `/tmp/soak_fix_results.log`；轮归档 `verify-artifacts/fix_rNN_<variant>.log`（实测 fix_r05=13.5MB、fix2_r05=30.8MB）+ `.sig`。
- **作废序列 = 「soak B」**：08:17:49 被误启的第二个实例（与 A 并发抢串口 4444），其 `/tmp/soak_fix_r.log` 中 R1 HIT 08:18:35、R2 storm=456、R4 storm=612 等读数=并发串口流交叉污染，**全部作废**，不进入任何结论。该实例已死，输出已清理。
- **可信边界**：phase-1 判定表（§5.1）全部取自 A；SOAK-R5 反汇编现场内部自洽，有效：fix_r05_fork200.log.sig≈146B（全寄存器 TrapFrame 原件在 fix_r05_fork200.log 内嵌段，随 .log 归档；勘误：旧记 1.8MB 有误）。SOAK-R5/R6 现场留档勿覆盖：fix_r05_fork200.log（13.5MB）/fix_r06_mixed.log **仍在原名未改**，phase-1 证据另存 `*.baseline.*` 命名副本保护（fix_r01_r04_merged.baseline.log/.sig、fix_r05_fork200.baseline.log/.sig），phase-2 归档独立命名 fix2_* 不撞名（勘误：旧记「已改名 fix2_* 保护」与现状不符）。
- phase-2 归档命名 `fix2_rNN_<variant>.log`（soak_fix.py:77 改名防覆盖 phase-1 证据）；状态日志 `/tmp/soak_fix_results_p2.log`。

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
【判定时刻回填：轮次表 + 统计】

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
- **probe8 扩展候选（新阶段 fix3_* 序列，不混入本序列）**：[IDXTREE] 增加 entry Arc 槽校验（Arc 指针合法性判据+strong count 边界；PROBE8-DESIGN.md）。
- 后续 26 轮继续跑满拿完整分布（同探针口径不动保持序列可比）。
- 冷启对照 99/100×2 vs 压测残留 100/100×2 → 「10pp（vs 历史 90/100）=测量条件差异/该用户态 bug 自身波动」坐实；历史 90/100 标注 patch2 内核不同轮次旧测量。
- **结论：与本补丁/CowPageIndex 域无关，非补丁回归**（失败模式零变化）。

## 6. 提交与工作区状态

- 分支 zeionl/dsh-on-starryos；已 commit 历史含三补丁批次（1a2d57f5c）、census 脚本（b2b2f61f9）、探针（2754d4777）等。
- 本次会话工作区未 commit 项：core.rs 修复、task/mod.rs 探针、page_index.rs probe6+7（`git status: M`）。**最终本地 commit 一个（修复+探针+本报告），不推送——push 等用户拍板**（用户约定默认推送，但本任务口径=先本地 commit 待确认）。
- 证据保护：fix_r*.baseline*、soak_rNN_* 未动；phase-2 归档独立命名 fix2_*。

## 7. 家族关系结论（回执原始问题）

- **panic-A（NsProxy::drop_slow Arc=0x1）与 VA:0x10（cow.rs:1151（修复前快照，现 prepare_cow_fault_inner @ :1180））同根因吗？** → **同一 corruption 域的同族签名，非独立 bug**。证据：①[NS*BAD] 插桩 0 命中=nsproxy 域内无非法写者，Arc=0x1 为受害槽；②三签名值域同为「小整数落指针槽」（0x1/0x10）；③SOAK-R5/R6 定案的 Node left/right 槽 corruption 与 cow.rs:1151（修复前快照，现 prepare_cow_fault_inner @ :1180） 的 +0x28 槽同为指针槽被小整数污染的形态；④审计域内排除+唯一可行写者类（跨域 stale &mut UAF 野写）可同时产出三类签名（写穿对象不同而已）。⑤修复后同土壤 5/5 双零（phase-2【回填】）。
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
【本节回填：phase-2 判定数据】
