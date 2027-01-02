# NSPROXY-CLONE-HIT：fix3 r3 首 panic 全帧取证（只读离线）

> fix-tlb2 · 2026-07-24 02:17（北京时间 10:17）。材料：verify-artifacts/fix3_r03_fork200.log（16.6MB，panic @149090）、fix2_r18_mixed.log:121643、fix2_r19_fork200.log、fix2_r30_mixed.log、target/.../starryos（fix3 系 ELF，objdump 只读）。全部只读，未改码未构建未碰 QEMU。

## 0. 一句话

**落点反转**：0xffffffff8082455e 不在 clone_all/NsProxy——objdump 铁证它在 `CowBackend::prepare_cow_fault_inner`（cow.rs:1151 同族）内，`lock incq (%rcx)`=修复③（fault 侧 Arc::clone）打在 **provider 对象 +0x20 Arc 槽的 0x1 残值**上；[PDDROP]→[NSCTOR]→#PF 是跨 CPU 日志交织的假邻接。这是「小整数落指针槽」写者家族的第 4+ 单，且**打穿了修复③的护栏**（护栏 clone 自己撞在毒值上）。

## 1. 落点与槽位（任务①）

- **指令链**（objdump，je/jle 目标自带 mangled 名 `CowBackend::prepare_cow_fault_inner`）：
  `mov 0x10(%rbx),%rax`（provider 对象=rax）→ `mov 0x20(%rax),%rcx`（**+0x20 Arc 槽**）→ `test %rcx,%rcx`（护栏过：0x1≠0）→ `lock incq (%rcx)`★#PF VA:0x1 WRITE（Arc::clone 引用计数自增打在槽值 0x1）→ 后续原链 `mov 0x28(%rax),%r15; mov 0x10(%r15),%rax`（+0x28=fat vtable 半→+0x10=vtable.align=旧 VA:0x10 READ 崩溃链）。
- **对象**：rax=0xffff80004d2603c0 = provider 侧对象（CachedFilePage/_anchor 宿主，FrameAllocation 系）；全 log 中仅在 trap 帧出现一次（无先前 tag）。
- **结论**：被击中槽 = **+0x20 Arc 指针槽（值 0x1）**= b59 已立「毒槽两类」第一类（+0x20 Arc 槽/AVL Node-Link 槽），**不是 NsProxy/ProcessData 的任何字段**。对照任务原始问题「clone_all 里哪个 Arc 槽」——该前提不成立：[NSCTOR] clone_all（namespace:111）与 [PDDROP]（task:337）均为其他 CPU 并发日志行（log 行内 core 列 0-5 交错），与故障 CPU 无因果。同 b23 教训（寄存器链/日志序≠运行时不变量）。

## 2. 指纹比对（任务②）——同一写者签名：**确认（置信 0.9）**

| 值类 | fix3_r03 | R18（Site B） | R19（mmap 段族） | R30（mmap 段族） |
| --- | --- | --- | --- | --- |
| 故障 | VA:0x1 WRITE `lock incq (%rcx)` | VA:0x1 WRITE（同指令形态，rcx=0x1） | VA:0x31 READ | VA:0x1 READ |
| rsi | **0xffffff0000900000** | **0xffffff0000900000（精确同值）** | 0x439fc000（用户段） | 0x1（残值） |
| rdx | 0xffffffff7fffff00（同形） | 0xffffffff7fffffff（同形） | 0xffff80006713fe00 | 0x286 |
| r10/r12 | 0x4d752000/0x4d752000（用户段，同值双持） | 0x7c3a9000/堆指针（用户段） | 0xa5/0x0 | 0x4673b000（用户段）/0xffffffff809dca60 |
| 残值槽 | rcx=0x1 | rcx=0x1 | rax=0x1（VA:0x31=0x1+0x30 读） | rcx=rsi=0x1 |

三条同源判据：①残值槽同族（0x1/小整数落指针槽，四单全中）；②fix3_r03↔R18 的 rsi=0xffffff0000900000 **精确同值**+rdx 同形（Arc 槽装载路径的同型寄存器约定=同一代码族）；③R19/R30/fix3_r03/R18 的 r10/rsi/r12 携 0x43-0x7cMB 用户段 vaddr（workload 页）+ fix3_r03(r13/r15=0xffffffff809dc9e0)↔R30(r12=0xffffffff809dca60) 同 kernel-static 区。差异仅在解引用**侧**（fix3=修复③ clone 的 WRITE incq；R18=同态 WRITE；R19/R30=READ）——残值先落、谁先谁后解引用决定死法，不影响写者同一性。

## 3. 时序判定（任务③）——假设排序

- **H2 主判（置信 0.85）：野写者提前撒 0x1 残值**。写者先于 COW fault 把 0x1 写进 provider 对象 +0x20 槽；修复③的护栏 `test %rcx,%rcx` 拦不住 0x1（非 0），clone 即撞。与全家族（§11.5 域、NSPROXY ×13 drop 侧 decq、R18/R19/R30）连续。PDDROP/NSCTOR 为旁观者。
- **H1 否证降权（≤0.05）：[PDDROP] 退役释放→UAF 读侧**。三条否证：①PDDROP 释放对象族=ProcessData/NsProxy（procdata=0xffff80004d731010 等、ns=0xffff800049f71ed0 等），与 rax=0xffff80004d2603c0（COW provider）**地址与族皆不匹配**；②槽值 0x1 非释放复用典型值（freelist=堆指针/毒关断，POISON_SENTINEL=false）；③provider 对象仍被 rbx+0x10 正常解到（对象本体未亡）。
- **H1' 次判（0.10）：UAF 复用小整数字段**（对象被 free 后被小结构复用，其计数/标志字段恰落 +0x20）。区分所需：alloc epoch/tombstone（PTRACE-DROP-EPOCH-PLAN.md）证明 0x4d2603c0 在 fault 前是否被 free。
- **现有全帧区分度**：能定「残值先在」（H2/H1' 共有），不能独立定「对象是否曾被 free」（H1/H1' 之别）——需要下述证据闭环。

## 4. 下一步取证建议（按序）

1. **provider 槽位探针**（fix3-writer2 的 [PUBCH]/[IDXSHADOW] 系扩展到 CachedFilePage/_anchor 宿主的 +0x20/+0x28 槽）：构造/退役/clone 三点打「槽地址+新旧值+epoch」，残值落槽即拍写者函数（本单已证明写者也会打 COW provider 对象，不止 Node/entry）。
2. **alloc epoch/tombstone**（PTRACE-DROP-EPOCH-PLAN.md 路线）：对 0x4d2603c0 族对象记录 free 时点，区分 H2/H1'。
3. 构造侧环形标签（park_sequence 级计数）判对象是否二次分配。
4. 修复③补强：Arc clone 前对槽值做**指针域合法性判据**（非 0 之外再查 8 对齐+canonical 域），毒值从 clone 撞死变为护栏拒绝+告警（与 [IDXTREE] link_check 同型），可把「打穿修复」的死法变成带现场的截获。

## 5. 附：现场原文索引

fix3_r03_fork200.log:149086-149145（TrapFrame+两段 BACKTRACE；BT 符号化为就近符号、不可信，以 objdump mangled 名为准——同 §11.5 教训）；objdump 窗口 0xffffffff80824530-0xffffffff80824578；R18 帧 fix2_r18_mixed.log:121643-121680；R19/R30 帧各自 log 尾段 Unhandled #PF 行起 25 行内。
