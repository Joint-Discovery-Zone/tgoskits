# PROBE8-DESIGN — [IDXTREE] entry 槽校验扩展（纯设计，零代码零构建）
<!-- 文档版本标注：§0-7 = 预研稿（commit 89eaaddf3，entry 槽）；§8-13 = 第二稿（commit d907f7ad8，signal [SLOTHANDLE]/写者抓捕器/实施边界/monomorphization 归并）。
两稿同文档连续可读，实施者无需跨档；单文档不拆分。 -->

> 状态：设计预研（probe8 设计预研派件）。实现属主 = fix-tlb2（page_index.rs 在途 WIP），本文不落任何代码。
> 依据：NSPROXY-FIXTLB2-ADDENDUM.md §5（fix2-R6 残余单）、NSPROXY-PANIC-FORENSICS.md §11.5（[PUBCH] 教训）、PARKGEN-REAP-ANALYSIS.md §6（storm_delta 基准）、CONSISTENCY-REVIEW.md C1（签名消歧）。
> 日期：2026-12-21（Asia/Shanghai）。

## 0. 背景与目标

fix2-R6 残余单（ADDENDUM :117）暴露探针覆盖缺口：`Unhandled #PF @ 0xffffffff808f92fd, fault_vaddr=VA:0x1, error_code=0x2 (WRITE)`，rax=0x1 → `lock incq/decq (%rax)` refcount 写穿族第三单——**Node entry 的 Arc 槽=0x1**（SOAK-R5 为 left/right 槽=0x1 READ，同「小整数落指针槽」域不同槽）。现有 probe6 [IDXTREE]（page_index.rs:214 lower_bound 遍历、:222 BAD warn）只校验 `node_dump` 的 d[4]/d[5]（left/right Link 槽），**entry 槽零覆盖**：R6 族写穿可直达 `lock incq` 崩溃而探针全程静默。

**命名勘误**（落地前须知）：派件称「Arc\<CachedPageFrame\>」，但内核源无 `CachedPageFrame` 类型。entry 槽实际承载 `CowPageIndexOwner`（cow.rs:49-52）：`Pending(Arc<PageObject>)` / `Published(Weak<PageObject>)`；`FrameLease`（objects.rs:76-80）内为 `Arc<FrameAllocation>`。本文按真实布局锚定，「Arc 槽」统指 entry.owner 指针字。

**目标**：① entry 槽不变量校验（写穿前拦截，崩溃取证→运行时告警）；② 与 probe7 NSHIST 回放联动沿用；③ 零误报（[PUBCH] 教训成防线）；④ storm_delta 不可劣化；⑤ fix3_* 验证计划。

## 1. entry 槽不变量与校验点挂载

### 1.1 布局锚定（禁止数格子）

`Node`（page_index.rs:13-18）：`{ entry: Option<CowPageIndexEntry>, left: Link, right: Link, height: usize }`。
`CowPageIndexEntry`（cow.rs:124-128）：`{ paddr: PhysAddr, size: usize, owner: CowPageIndexOwner }`。

probe6 `node_dump`（page_index.rs:499）已按 7 qword 读 node 头：经验布局 entry@+0..31（d[0..3]）、left@+32（d[4]）、right@+40（d[5]）、height@+48（d[6]）。**d[4]/d[5] 已被 SOAK-R5 实证**；entry 内部 d[0..3] 的字段顺序是假设（repr(Rust) 字段序无保证）。

| 槽 | 偏移 | 字段 | 类型 | 指针/整数 | probe8 处置 |
|---|---|---|---|---|---|
| d[0] | entry+0 | paddr 或 Option niche | PhysAddr=usize | **整数**（0x1000 合法物理地址） | 不查 |
| d[1] | entry+8 | size | usize | **整数**（0x1000 合法） | 不查 |
| d[2] | entry+16 | owner | CowPageIndexOwner（niche 指针字） | **指针** | **查（I1-I5）** |
| d[3] | entry+24 | Option tag/尾随 | 未实证 | **整数（0/1 陷阱！）** | 不查 |
| d[4] | +32 | left | Link | 指针 | probe6 已覆盖 |
| d[5] | +40 | right | Link | 指针 | probe6 已覆盖 |
| d[6] | +48 | height | usize | 整数 | 不查 |

owner 槽偏移的落地算法：`offset_of!(Node, entry) + offset_of!(CowPageIndexEntry, owner)`（`core::mem::offset_of!`，工具链 nightly-2026-11-13；仓内先例 io.rs:540/546/551），外加 const 布局断言块（`size_of::<Node>() <= PAGE_SIZE_4K` 同型）+ 类型注释登记「哪格是指针」。**禁止沿用 d[i] 数格子写法**。

### 1.2 不变量（仅 owner 槽）

- **I1 对齐**：`(v & 7) == 0`（Arc/Weak 头指针至少 8 对齐）。
- **I2 域**：`0xffff_8000_0000_0000 <= v < 0xffff_c000_0000_0000`（与 link_check:492 同域）。
- **I3 小整数否决**：I1∧I2 即推出（0x1/0x10/0x1000 全部拒绝）——R6 形态 0x1 同时踩 I1、I2，双杀。
- **I4 白名单哨兵**：`Weak::new()` 哨兵（usize::MAX 系）、Option None 的 niche 形态——**以实证值登记**，未登记的值不豁免。
- **I5 强计数（deref 后）**：`Pending(Arc)` → strong ≥ 1；`Published(Weak)` → **允许 strong==0（过期 Weak 合法！）**，仅校验控制块 weak 可读。⚠️ 不得把过期 Weak 判 BAD（[PUBCH] 同类过严误报）。
- **I6 entry 见证**：树内节点 entry 必为 Some（page_index.rs:15-16 注释 + entry() :26 expect）。None = 独立告警形态（低危，单列计数不混入 BAD-ENTRY）。

**deref 前置门槛**：I5 的控制块读只对通过 I1∧I2∧I4 的值执行——探针自身永不 deref 可疑值（防探针自陷 #PF）；BAD 后立即截断，不解引用。

### 1.3 校验点挂载

| 挂载点 | 位置 | 时机 | 覆盖 | Tier |
|---|---|---|---|---|
| **M1 铰链点** | `Node::entry()`/`entry_mut()`（page_index.rs:25/31） | 解引用 entry 前 | 全域：get:397→predecessor:238→lower_bound、exact:198/exact_mut:202→publish:408/discard_pending:419、take_min:569→remove:283 | Tier-2 |
| **M2 遍历拦截** | lower_bound:214 现有 probe6 检查点（BAD warn :222）扩展 owner 槽 | 每访问节点与 left/right 同拍 | 写穿前暴露（R6 族预期在此拦截） | Tier-1 |
| **M3 慢路径** | take_min:569 递归下降 + exact_mut:202 | remove/publish 变更时 | 强计数校验（I5） | Tier-2 |

语义：M2 遍历时拦（取证前移），M1 拿走前兜底；两层任一命中都走 §2 联动回放。

## 2. 与 probe7 NSHIST 联动（口径沿用）

entry-BAD 命中 → `nshist_dump(node_addr)`（page_index.rs:461），与 probe6 :223 同一调用：
- **回放匹配口径沿用**：同址 `a == node` **OR** 同 4K 页窗 `(a & !0xfff) == (node & !0xfff)`（:473）；
- 输出沿用：`HIST-MATCH seq/kind/addr` 逐条 + `HIST-TAIL last 8`（:481-488）；256 槽环（NSHIST_SZ:443）滚动、HIST-TAIL 仅最近 8 事件——覆盖限制如实（ADDENDUM §5.2 语义警示同款）；
- BAD 行扩展槽位信息（probe8 新增，便于归因）：`[IDXTREE] BAD-ENTRY node={:#x} slot_off={:#x} val={:#x} kind=owner` + entry 全字 dump（d[0..3]）；
- 命中即 return 截断遍历（与 probe6 :226 一致）。⚠️ **无 #PF ≠ 无 corruption**（ADDENDUM §5.2）：每轮四列联读（storm_delta × 签名 × panic × [IDXTREE]BAD 双形态），双零才判干净。

## 3. 误报防线（[PUBCH] 教训逐条对位）

来源：NSPROXY-PANIC-FORENSICS.md :280/:293-306（[PUBCH] 两轮误报→正式禁用，方法论级教训：**崩溃现场寄存器链只能当取证线索，不能当运行时不变量移植进探针**）。

| # | [PUBCH] 教训 | probe8 防线 |
|---|---|---|
| 1 | 崩溃链 `*( *(self+0x10)+0x20 )` 被当不变量 → OOB 读垃圾（CachedPageBacking 仅 8-16B，+0x20 越界） | probe8 只编码**类型布局不变量**（owner 槽必为指针形），不移植任何崩溃寄存器链；不解引用链式派生指针；强计数只读一次控制块头（I5，deref 前置门槛后） |
| 2 | `CowBackend.page_size@8 = 0x1000` 合法整数被当指针（k10=0x1000 误报） | **「整数槽恒不查」成文规则**：paddr（0x1000 合法物理地址）、size、Option tag（0/1）、height 一律不进校验集；只查 offset_of 锚定的 owner 指针字 |
| 3 | probe_slots 六槽整对象盲扫 → [PROBE:BAD] 误报洪水 | 拒绝整对象盲扫；校验集=单槽（owner），偏移由编译期锚定而非数格子 |
| 4 | DWARF 判别式运行时不可用怎么办 | 三层替代：① `core::mem::offset_of!` 编译期偏移（工具链 nightly-2026-11-13，先例 io.rs:540）；② const 布局断言 + 类型注释（「哪格是指针」随结构定义登记）；③ 一次性对拍：构建后 gdb `ptype/o` 对 DWARF 现值核对偏移（FORENSICS :304 bin md5 353007461f21 先例），不一致即改锚 |
| 5 | 变体判别（Pending/Published）需要判别式？ | 不需要：CowPageIndexOwner 是 niche 编码无判别式字（cow.rs:49-52），两变体指针形不变量相同——绕开「判别式不可用」问题本身；I5 的 strong 规则差异（Pending≥1 / Published 允许 0）**不做在线变体判别**，改为「强计数==0 仅记 info 不判 BAD」的弱断言 |

## 4. 性能预算（storm_delta 不可劣化）

| Tier | 内容 | 每节点/操作成本 | 挂载 | 劣化通道 |
|---|---|---|---|---|
| Tier-1 | owner 槽 I1+I2（+I4 查表） | ≤5 条整数指令，**零新增访存**（node_dump:499 已加载 7 qword） | M2（lower_bound 遍历） | 无（不改访存画像） |
| Tier-2 | I5 控制块读 | ≤1 次冷访存/离开节点 | M1/M3（慢路径：insert/remove/publish/discard_pending/take_min） | fork200 热路径 get 不进 Tier-2 |

- 零输出纪律：仅 BAD/低危 warn，正常路径零串口输出（quiet_probes 静默模式教训，FORENSICS :274）。
- **判据**：storm_delta 同量级（PARKGEN-REAP-ANALYSIS.md §6 口径：10 秒窗口 [PDDROP] 行数；基准带 洪水在场 42-74 / 静默 543-634）；fix3 各轮 storm_delta 落 fix2 基线带内，附 wall-clock 轮耗时对照（15min/轮固定窗口）。
- 超预算回退：Tier-2 全撤仅留 M2/Tier-1（覆盖面退化为「遍历拦截」单层，如实记）。

## 5. 验证计划（fix3_* 新序列）

### 5.1 命名与轮次

- 归档：`fix3_rNN_<variant>.log` + `.sig`，NN 从 01 起——**绝不覆盖** fix_r*/fix2_r*/soak_r*/.baseline*（RUNBOOK-IMPLEMENTATION.md 归档纪律）。
- 轮次形态对齐 fix2：fork200 + mixed 15min/轮，≥6 轮（fix2_r01..r06 同构，保证可比）。
- 签名消歧（CONSISTENCY-REVIEW C1）：新命中用 **fix3-Rx** 前缀；SOAK-Rx=soak A 权威系列、CEN-Rx=census 旧系列、fix2-Rx=fix2 系列，禁裸「R6」。

### 5.2 每轮判据（PASS/FAIL）

| 判据 | 量化 | 不达标处置 |
|---|---|---|
| panic | 0 | 留档 fix3_rNN，panic-A/B 同族归因（ADDENDUM §5.5 口径） |
| [IDXTREE] BAD（node-link 形态） | 0 | 留档 + HIST-DUMP 归档 |
| [IDXTREE] BAD-ENTRY（probe8 形态） | 0 | 同上 + **回填 ADDENDUM §5.5** |
| 误报复核 | 0（BAD warn 槽值离线复核为合法值=误报） | 探针缺陷，修锚后作废该轮 |
| 探针自陷 #PF | 0 | 探针缺陷（deref 门槛被绕过），立即撤探针 |
| storm_delta | 同量级（fix2 基线带内） | 超带→回退 Tier-2（§4） |
| 低危（entry=None 形态） | 计数记录（非门禁） | — |

采集口径（guest 内）：
```sh
dmesg | grep -c 'IDXTREE\] BAD node='    # probe6 形态
dmesg | grep -c 'IDXTREE\] BAD-ENTRY'    # probe8 形态
dmesg | grep -c 'HIST-MATCH'             # 联动回放计数
dmesg | grep 'PDDROP'                    # storm_delta 原料（离线按 10s 窗口切行数）
```

### 5.3 与 fix2 基线对比口径

三列并排：轮级命中率（fix2 = 33%，fix2-R5 left/right 槽 0x1 READ + fix2-R6 entry Arc 槽 0x1 WRITE，ADDENDUM :92/:117）、storm_delta 分布、panic 率。预期二分支：

1. **corruption 土壤仍在**：R6 族应从「`lock incq` 写穿崩溃（VA:0x1 WRITE）」前移为「[IDXTREE] BAD-ENTRY 运行时告警」——崩溃取证变留档告警，探针价值达成；
2. **土壤已除**（fix-tlb2 修复生效）：fix3 全程双零 + storm_delta 同量级 = 覆盖缺口闭环 + 无劣化。

## 6. 风险与开放问题

| # | 风险 | 处置 |
|---|---|---|
| R-a | repr(Rust) 字段序无保证，entry 内部 d[0..3] 顺序未实证 | offset_of! 强制锚定；落地第一件事=探针 init 打印一次 offset 自检行（单条 warn） |
| R-b | Option\<CowPageIndexEntry\> niche/tag 位置未知（可能在 paddr、owner 或独立字） | 仅 owner 字段锚定查；None 形态白名单待实证登记（I4） |
| R-c | 过期 Weak（strong=0）合法值被过严判罚 | I5 明确豁免；强计数==0 仅 info |
| R-d | Node 56B 可能跨 4K 页界 | 同页窗回放固有漏邻页事件限制（沿用口径），如实记录不夸大 |
| R-e | 探针自陷 | deref 前置门槛（I1∧I2∧I4）；BAD 即截断 |
| R-f | 与 fix-tlb2 在途 WIP（page_index.rs M +91/−4）同文件冲突面 | probe8 实现须 rebase 到 fix-tlb2 提交后落，避免互相覆盖 |
| R-g | [IDXTREE] 命中即截断语义 | 无 #PF ≠ 无 corruption：每轮四列联读（§2），双零判干净 |
| R-h | probe8 落地前 fix3 轮无法采集 | 验证计划以「probe8 合入后的 fix-tlb2 加固内核」为被测对象；本设计零代码承诺 |

## 7. 交付物与回填点

- 本文档：verify-artifacts/PROBE8-DESIGN.md（纯设计，零代码零构建）。
- ADDENDUM 回填点：§5 探针清单加 probe8 行（落地后）；§5.5 fix3_* 结果（验证后）；若 R6 族再现，新签名块按 fix3-Rx 归档。
- 实施归属：page_index.rs 修改属 fix-tlb2，本设计不触碰内核源码（soak 在跑，零干扰）。

---

# 补充节（第二稿：probe8 全 scope，fix3_* 序列）

> 依据：lead 口径更新（fix2 累计 **8 panic/32 = 25%**，非 7；R18 归并）、probe8 派件四点 scope（①entry 槽已覆盖=上文；②signal [SLOTHANDLE]；③写者抓捕器；④实施边界）。
> 命名口径（CONSISTENCY-REVIEW C1）：**SOAK-Rx**=soak A 权威系列；**CEN-Rx**=census 旧系列；**fix2-Rx**=fix2 系列；**fix3-Rx**=本序列新命中。禁裸「R6」。R28/R30=fix-tlb2 已取 TrapFrame 的 signal 域新签名。
> 日期：2026-12-22（Asia/Shanghai）。**纯设计零代码零构建**；实现属主 fix-tlb2（page_index.rs 在途 WIP），本设计不触内核源码。

## 8. 单态化归并与写者签名模式（lead 新口径，优先读）

### 8.1 问题：同码型多 monomorphization 被误当多 site

`ThreadSignalManager::check_signals_slow_with<I: VmIo, F, C>`（signal/src/api/thread.rs:439）是**泛型函数**，编译出多个单态化副本，各占不同 RIP。**R18（`0xffffffff80793f54`）与 Site B（R11/R15 `0xffffffff8079fd8e`）逐寄存器同型但 RIP 不同址**，正是同一泛型函数的两个 monomorphization，非两个独立 site。

**归并铁则（探针/统计双向）**：
- **按符号归属，不按 RIP 地址归属**。探针打点与聚类统计以 `fn check_signals_slow_with`（符号名）为聚合键；RIP 仅作辅助指纹，绝不作 site 主键。
- 否则把「同型多单态化」误判为多 site → **低估家族聚集度**（本应记为「Site B 复现 3 单」的被拆成 3 个独立 site，稀释写者定罪权重）。
- 落地：探针输出行加 `sym=check_signals_slow_with`（或符号 hash）字段；离线归并按 sym 分组，RIP 只进指纹串。

### 8.2 写者签名模式（TrapFrame 指纹库，供 ③ 针对性捕获）

fix-tlb2 已取参考值，纳入误报面评估与抓捕器触发条件：

| 签名 | RIP | 类型 | 关键 TrapFrame | 模式归并 |
|---|---|---|---|---|
| fix2-R18 | `0xffffffff80793f54` | VA:0x1 WRITE | rcx=0x1、rsi=**0xffffff0000900000**、rdx=0xffffffff7fffffxx、rax=有效堆 | **Site B 同型**（同码型另一 monomorphization） |
| R28 | （signal 域） | VA:0x1 WRITE | rcx=0x1 | refcount 写穿族（`lock incq/decq (%rax)` rax=0x1） |
| R30 | （signal 域） | VA:0x1 READ | rsi/rcx=0x1、r8=r10=r14=**0x4673b000**(mmap 段)、rbx=0xffff80006234f180 | 小整数落指针槽·读穿 |
| fix2-R11/R15 | `0xffffffff8079fd8e` | VA:0x1 WRITE | rax=有效堆、rcx=0x1、rdx=0xffffffff7fffff00、rsi=**0xffffff0000900000** | **Site B** |
| fix2-R6/R10 | `0xffffffff808f92fd` | VA:0x1 WRITE | rax=0x1、rcx=0x80000001、rdx=0x80000000 | **Site A**（entry 槽 refcount） |
| fix2-R19 | `0xffffffff8078f4e3` | VA:0x31 READ | rax=0x1、rcx=0x439fd001、rsi=0x439fc000 | Node.height@+0x30 读穿（0x1+0x30 携布局指纹） |

**针对性捕获点**：`rsi=0xffffff0000900000` 模式在 **Site B/R18 重复出现** → 疑似同一写者签名，③抓捕器对带此模式的槽位加**定向影子比对**（见 §10）。`0x4673b000`/`0x439fc000`/`0x439fd000` 系 mmap 段用户态特征值（R30/R19）——**不是内核堆指针**，若信号域句柄槽被写入 mmap 段值，是「用户态值漏进内核指针槽」独立形态，[SLOTHANDLE] 须单列此误报面。

## 9. [SLOTHANDLE] signal 域句柄槽合法性校验（scope ②）

### 9.1 受害者句柄槽布局（signal 域可写穿目标）

R28/R30 崩于 `check_signals_slow_with`（thread.rs:439）内 #PF VA:0x1（读/写）。该函数解引用链上的**指针槽**（写 0x1 即崩）：

| 槽 | 定义 | 类型 | 解引用点 | 校验可行性 |
|---|---|---|---|---|
| `proc` | thread.rs:72 `proc: Arc<ProcessSignalManager>` | Arc 强 | thread.rs:155/187/271/… 全程 | **可校验**（Arc 指针形） |
| `actions_slot` | process.rs:63 `RawSpinLock<Arc<RawSpinLock<SignalActions>>>` | Arc 强（可换槽） | thread.rs:271 `self.proc.actions()` | **可校验**（slot 内 Arc 指针形） |
| `children` 元素 | process.rs:70 `Vec<(u32, Weak<ThreadSignalManager>)>` | Weak | `unregister_child`/遍历 | **可校验**（Weak 指针形，过期=合法 strong 0） |
| `group_exit` | process.rs:55 `Arc<GroupExit>` | Arc 强 | thread.rs:497 `status()` | 可校验 |
| `pending`/`blocked`/`stack`/`sigwait` | RawSpinLock<非指针> | 整数/结构 | — | **不查**（整数槽恒不查，[PUBCH] 教训 2） |

### 9.2 [SLOTHANDLE] 校验语义（严循 [PUBCH] 教训，防误报）

**只编码类型布局不变量**（指针槽必为指针形），**绝不移植崩溃寄存器链**（教训 1）；**整数槽恒不查**（教训 2）；**不解引用可疑值**（防探针自陷 #PF）。

- **H1 对齐**：`(v & 7) == 0`（Arc/Weak 头 8 对齐）。
- **H2 域**：`0xffff_8000_0000_0000 <= v < 0xffff_c000_0000_0000`（与 §1.2 I2 同域；`link_check:492` 同源）。
- **H3 小整数否决**：H1∧H2 推出（0x1 直接双杀）。R28（rcx=0x1 WRITE）/R30（rsi/rcx=0x1）形态 = 目标槽值 0x1，H1/H2 双杀命中。
- **H4 mmap 段值单列**（R30 特有误报面）：`0x4000_0000 <= v < 0x8000_0000`（用户态 mmap 段，如 0x4673b000）**不是内核堆指针**——判 `BAD-USERVAL`（独立形态，非 BAD-SLOT），单列计数。若 `check_signals` 句柄槽被写入 mmap 段值 = 用户态值漏进内核指针槽，与「小整数落槽」并列的第二腐败形态。
- **H5 Weak 过期豁免**：`Weak` 槽（children 元素）strong==0 合法（§1.2 I5 同款，[PUBCH] 教训 5「不做在线变体判别」）；仅校验控制块头可读，strong==0 记 info 不判 BAD。
- **H6 deref 前置门槛**：H5 控制块读只对 H1∧H2∧过白名单的值执行；BAD 后立即截断不解引用（§1.2 同款）。

### 9.3 [SLOTHANDLE] 挂载点（按符号归属，§8.1）

| 挂载点 | 位置 | 时机 | Tier |
|---|---|---|---|
| **S1** | `check_signals_slow_with`（thread.rs:439）入口 prologue | 解引用 `self.proc` 前 | Tier-1（H1+H2+H4 查表） |
| **S2** | `install_signal_handler`（thread.rs:329）/ `prepare_signal` 内 `self.proc.actions()`（thread.rs:271） | 取 `actions_slot` 内 Arc 前 | Tier-1 |
| **S3** | `dequeue_deliverable`→`self.proc.dequeue_signal`（thread.rs:155/183） | 每次 signal 出队解引用 proc 前 | Tier-1 |
| **S4** | `unregister_child`（thread.rs:99）/ `children` 遍历 | Weak 槽遍历（H5） | Tier-2（慢路径） |

**输出 tag**：`[SLOTHANDLE] BAD slot=<field> off={:#x} val={:#x} sym=check_signals_slow_with rip={:#x}`；`BAD-USERVAL`（H4）独立 tag。命中即截断该次信号递送路径（降级为 `SignalOSAction::NoFurtherAction` 或安全返回），防探针自陷，与 probe6 `return found` 同哲学。

## 10. 写者抓捕器：帧复用写穿现场捕获（scope ③）

结合七件套 `[NSCTOR]/[PDDROP]/[NSDROP]`（常开观测）+ probe6 [IDXTREE] + probe7 NSHIST + [PUBCH]（已禁用）。

### 10.1 影子值比对（Shadow-Slot Watch）——推荐主手段

对**受害槽位**（[IDXTREE] owner 槽 d[2]、[SLOTHANDLE] proc/actions_slot）维护**影子副本**，写点前后比对：

- **机制**：探针在槽位**被合法写点更新**时同步写影子（同值）；周期性/事件触发（fork 风暴每个 reap 节点）对**实槽 vs 影子**比对。不一致 = **非法写者在合法写点之间动了槽** → 立即抓现场。
- **抓现场**：`[SHADOW] MISMATCH slot=… real={:#x} shadow={:#x} sym=…` + **触发 probe7 NSHIST 同址回放**（§2 联动，`nshist_dump`）→ 若「曾 free 后被异域复用」= 候选①（跨域 stale &mut UAF 野写）**当场定罪**；「仍活」= wild-self 野写。
- **针对性**：对带 §8.2 写者签名模式（`rsi=0xffffff0000900000`）的槽**加权比对频率**（每节点 vs 每 8 节点）。
- **误报面**：合法写点必须全覆盖（漏一个合法写点=影子永久失同步=误报洪水，[PUBCH] 教训 3 同类）。防线：影子更新点与实槽写点**同函数同临界区**（`RawSpinLock` 内），保证无「写实槽不写影子」窗口。

### 10.2 硬件 watchpoint（DR0-DR3）——辅助手段（x86_64）

- **机制**：对受害槽虚拟地址设 DRn 写 watchpoint（4 槽，x86 调试寄存器）。写穿触发 #DB → 探针抓 TrapFrame = **写者现场**（含写者 RIP/rax，直接点名写点）。
- **优势**：无需覆盖合法写点，**零漏报**；直接拿写者指令地址 = 「写点未点名」（ADDENDUM §0.3 残留）的终极解。
- **代价/限**：① 只有 4 个 DR 槽，fork 风暴下受害帧地址动态变化 → 需**帧复用时重设 DRn**（配合 [NSHIST] alloc/free 钩子）；② #DB handler 开销；③ 跨 CPU 各核 DRn 独立 → 需 IPI 广播设 DRn（与 TLB shootdown 同路）。
- **默认开关**：**默认关**（开销+复杂度），仅在影子比对命中率>0 或需定罪写点时**单点开启**（一次盯一个槽）。

### 10.3 开销量级估计与默认开关

| 手段 | 每节点/操作成本 | 覆盖 | 默认 | 何时开 |
|---|---|---|---|---|
| 影子比对（Tier-1 加权） | 受害槽：≤3 条指令+1 影子访存/合法写点；比对：≤2 指令/节点（fork 风暴 reap 节点触发） | 受害槽全覆盖 | **开**（默认，替代 [PUBCH]） | 常开 |
| 影子比对（普通） | ≤1 影子访存/合法写点 | 同上 | 开 | 常开 |
| DRn 硬件 watchpoint | #DB 进出 ~50-100 周期/写穿；DRn 重设 IPI | 单槽全写（零漏报） | **关** | 定罪写点时单点开 |

**默认开关汇总**：[SLOTHANDLE] Tier-1（S1-S3）+ 影子比对 **开**；[SLOTHANDLE] Tier-2（S4）+ DRn watchpoint **关**（预算超限先撤 Tier-2，§4 哲学）。零输出纪律沿用：正常路径零串口，仅 BAD/MISMATCH/USERVAL warn（quiet_probes 教训，FORENSICS :274）。

**storm_delta 判据沿用 §4**：fix3 各轮 storm_delta 落 fix2 基线带内（洪水 42-74 / 静默 543-634，10s 窗口 [PDDROP] 行数）；超带回退 Tier-2 + 加权降频。

## 11. 实施边界（scope ④：patch 清单 + hunk 组织 + 零冲突性）

### 11.1 补丁文件清单（仿 RUNBOOK `git apply --include` 分组）

| 组 | patch 文件 | 目标内核文件 | hunk 主题 | `git apply --include` |
|---|---|---|---|---|
| **P-IDX** | `PROBE8-IDXTREE.patch` | `os/StarryOS/kernel/src/mm/aspace/backend/cow/page_index.rs` | entry 槽 owner 校验（M1/M2/M3 + I1-I6）+ node_dump 扩 d[2] | `--include=os/StarryOS/kernel/src/mm/aspace/backend/cow/page_index.rs` |
| **P-SIG** | `PROBE8-SLOTHANDLE.patch` | `os/StarryOS/signal/src/api/thread.rs` + `process.rs` | [SLOTHANDLE] S1-S4 + H1-H6 + sym 归并 tag | `--include='os/StarryOS/signal/src/api/thread.rs' --include='os/StarryOS/signal/src/api/process.rs'` |
| **P-SHADOW** | `PROBE8-WRITERCATCH.patch` | `mm/aspace/backend/cow/page_index.rs` + `mm/aspace/backend/mod.rs` | 影子槽比对（[SHADOW]）+ DRn watchpoint（可选，默认关） | `--include=.../page_index.rs --include=.../backend/mod.rs` |

- **文件集互斥性**：P-IDX 只碰 page_index.rs；P-SIG 只碰 signal/；P-SHADOW 碰 page_index.rs + backend/mod.rs。**P-IDX 与 P-SHADOW 共享 page_index.rs** → 落地须**串行 apply**（先 P-IDX 再 P-SHADOW，或合并为单 patch），不可并行 `git apply`（RUNBOOK 三 patch 互斥才能并行的先例反用）。
- **hunk 组织**：每 patch 内 hunk 按「挂载点」归组（M1/M2/M3 或 S1-S4），每 hunk 单一逻辑点，仿 PARKGEN-FIX-DRAFT.patch 的「逻辑条目文件集互斥」风格。

### 11.2 零冲突性标注（与 fix-tlb2 收案期 / page_index.rs WIP）

- **page_index.rs WIP（`git status: M`，M+91/−4）**：probe6/7 在途改动属 fix-tlb2。P-IDX/P-SHADOW 目标含 page_index.rs → **必须 rebase 到 fix-tlb2 提交后落**（R-f 风险），或由 fix-tlb2 统一落地本设计。**本设计期（收案中）零源码改动**，probe8 实现等 lead 拍板。
- **signal/ 文件**：`signal/src/api/thread.rs`/`process.rs` **不与 fix-tlb2 WIP（page_index.rs）冲突** → P-SIG 可独立、零冲突先落（若需先行验证 signal 域）。
- **backend/mod.rs**：含 [PUBCH]（已禁用，`skip=true`）+ POISON_SENTINEL。P-SHADOW 触碰它时**不得复用 [PUBCH] 槽**（教训：崩溃链非不变量），新建 [SHADOW] 独立打点。
- **内核其它源**：本设计（P-IDX/P-SIG/P-SHADOW）目标文件集 ⊆ {page_index.rs, backend/mod.rs, signal/thread.rs, signal/process.rs}，与 PARKGEN（ax-task 7 文件）/BGPIDS（task/resources.rs + bash jobs.c）**文件集互斥** → 可与它们共存同一工作树，`git apply --check` 各自独立预检（RUNBOOK §1.1.1 先例）。

### 11.3 验证计划（fix3_* 新序列）——§5 的全 scope 扩展

- 归档 `fix3_rNN_<variant>.log` + `.sig`，NN 从 01 起，**绝不覆盖** fix_r*/fix2_r*/soak_r*/.baseline*。轮形态对齐 fix2（fork200+mixed，15min/轮，≥6 轮）。
- 每轮判据（扩 §5.2）：panic=0；[IDXTREE] BAD node=0；**[IDXTREE] BAD-ENTRY=0**；**[SLOTHANDLE] BAD slot=0**；**[SLOTHANDLE] BAD-USERVAL 计数**（非门禁，单列）；**[SHADOW] MISMATCH=0**；误报复核=0；探针自陷 #PF=0；storm_delta 同量级。
- 采集：`dmesg | grep -c` 分别计 `IDXTREE] BAD node=`、`IDXTREE] BAD-ENTRY`、`SLOTHANDLE] BAD slot=`、`SLOTHANDLE] BAD-USERVAL`、`SHADOW] MISMATCH`、`HIST-MATCH`。
- 二分支判定（§5.3）：① 土壤在 → R6/R28/R30 族从「#PF 崩溃」前移为「[IDXTREE]/[SLOTHANDLE] 运行时告警」，且 [SHADOW]+NSHIST 回放**点名写者写点**（候选① 定罪）；② 土壤除（fix-tlb2 生效）→ 全程双零 + storm_delta 同量级。

## 12. 风险与开放问题（全 scope 增补）

| # | 风险 | 处置 |
|---|---|---|
| R-i | **monomorphization 归并**：同码型多 RIP 被当多 site | §8.1 铁则：探针/统计按 sym 归并，RIP 仅指纹 |
| R-j | [SLOTHANDLE] H4 mmap 段值（0x4673b000 等）误报 | BAD-USERVAL 独立 tag，与 BAD-slot 分列；登记实证值入 H4 白名单 |
| R-k | 影子比对合法写点漏覆盖 → 误报洪水 | 影子写点与实槽写点同函数同 `RawSpinLock` 临界区 |
| R-l | DRn watchpoint 跨 CPU DRn 独立 + 只 4 槽 | 默认关；帧复用时经 IPI 重设（与 TLB shootdown 同路）；单点开 |
| R-m | P-IDX/P-SHADOW 共享 page_index.rs → 串行 apply | 落地 rebase 到 fix-tlb2 后，P-IDX 先、P-SHADOW 后 |
| R-n | Weak 过期（strong=0）被误判 | H5 豁免（§1.2 I5/教训 5 同款） |
| R-o | 整数槽（pending/blocked/stack/sigwait）被误查 | 「整数槽恒不查」成文（教训 2）；仅查 offset_of 锚定指针槽 |
| R-p | 探针自陷 #PF | deref 前置门槛（H1∧H2∧白名单）；BAD/MISMATCH 即截断 |

## 13. 交付物与回填点（全 scope）

- 本文档：verify-artifacts/PROBE8-DESIGN.md（纯设计，零代码零构建；第一稿 §0-7=entry 槽 + 本稿 §8-13=signal/写者/边界）。
- **ADDENDUM 回填点**（落地后，本设计期不碰 ADDENDUM）：§5 探针清单加 probe8 行（P-IDX/P-SIG/P-SHADOW）；§5.5 fix3_* 结果；R6/R28/R30 族若再现按 fix3-Rx 归档；§8.1 monomorphization 归并口径回填 CONSISTENCY-REVIEW C1。
- **实施归属**：page_index.rs/backend/mod.rs 修改属 fix-tlb2（在途 WIP），signal/ 可独立零冲突；本设计不触内核源码（收案期零干扰）。
