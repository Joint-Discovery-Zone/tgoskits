# PROBE8-DESIGN — [IDXTREE] entry 槽校验扩展（纯设计，零代码零构建）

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
