# SOAK-STATS-TEMPLATE — soak phase-2 判定点统计模板（口径定稿，先定死后填数）

> 用途：soak phase-2 跑满 32 轮后，fix-tlb2 按本模板填数出判定表。**统计口径以本文为准，填数不得改口径**——吸取 C5（storm_delta 极性/数值出处漂移）与 C2（census 轮数口径并存无互认注记）教训：口径事后漂移=证据链污染。
> 状态：模板（零数据承诺，骨架空表）；现状数字仅 §3 记破记录与 §6 引用锚为已核对事实（标注出处，勿改）。
> 依据：NSPROXY-FIXTLB2-ADDENDUM.md §5.1/§5.2/§5.5/§8、PARKGEN-REAP-ANALYSIS.md §6、CONSISTENCY-REVIEW.md C1/C2/C5、PROBE8-DESIGN.md §5。
> 日期：2026-12-21（Asia/Shanghai）。

## 0. 纪律（总则）

1. **口径先定死后填数**：本模板的指标定义、分母规则、并入口径一经 commit 即冻结；需要变更=新版本模板+变更注记，不得就地改数改口径。
2. **引用必须连序列+归档名**（C5）：任何 storm_delta/HIT 率数字不得裸引用，必须带序列段与归档名（如「基线段 R5 fix_r05_fork200.log storm=556」）。
3. **系列前缀消歧**（C1）：SOAK-Rx=soak A 权威系列；CEN-Rx=旧 census 系列；fix2-Rx=phase-2 系列；新命中禁裸「R6」。归档名以实际文件为准（soak_r*/fix_r*/fix2_r* 前缀混杂属历史，表内逐行填实际名）。
4. **作废轮单列不进分母**（soak B 双实例抢串口 4444 交叉污染教训）：污染/中断/非标轮标「作废」行，不进任何分母，备注写明作废原因。
5. **四列联读**（ADDENDUM §8）：每轮 storm_delta × 签名 × panic × [IDXTREE]BAD 联读；**无 #PF ≠ 无 corruption**（[IDXTREE] 命中即截断遍历），双零才判干净。

## 1. 判定表结构

### 1.1 表 1 — 主判定表（基线段 / fix+probe 段，同一 R 序逻辑轮号）

列定义：轮号（R 序）| variant（fork200/mixed）| 归档名 | storm_delta（10s 窗口径）| panic 数 | 签名族 | [IDXTREE]BAD | 双零判定 | 用户目标 | 备注。

**基线段（fix 前，R1-R7）**——已固化历史，填数时从 §6 引用锚转录：

| 轮号 | variant | 归档名 | storm_delta | panic 数 | 签名族 | [IDXTREE]BAD | 双零判定 | 用户目标 | 备注 |
|---|---|---|---|---|---|---|---|---|---|
| R1 | （填） | （填） | （填） | （填） | （填） | （填） | （填） | — | 基线段 |
| ... | | | | | | | | | |
| R7 | （填） | （填） | （填） | （填） | （填） | （填） | （填） | — | 基线段末轮 |

**fix+probe 段（R8 起，至 R32）**：

| 轮号 | variant | 归档名 | storm_delta | panic 数 | 签名族 | [IDXTREE]BAD | 双零判定 | 用户目标 | 备注 |
|---|---|---|---|---|---|---|---|---|---|
| R8 | （填） | （填） | （填） | （填） | （填） | （填） | （填） | （填） | |
| R9 | （填） | （填） | （填） | （填） | （填） | （填） | （填） | （填） | |
| ... | | | | | | | | | 按实际轮数增删行 |
| R32 | （填） | （填） | （填） | （填） | （填） | （填） | （填） | （填） | |

### 1.2 表 2 — census CEN 系列并列表（只并列，不混并）

> C2 口径互认注记（必带）：CEN 系列=census 阶段（~24 轮口径，CEN-R6=fix_r06_mixed.baseline.log:301462，RIP 0xffffffff80703765 WRITE），与主判定表为**不同阶段样本并存**，只作参照、不进主表分母、不做跨系列合并率。

| CEN 轮号 | 归档名 | 签名 | storm_delta（如采集） | 备注 |
|---|---|---|---|---|
| CEN-R6 | fix_r06_mixed.baseline.log | VA:0x1 WRITE @ 0xffffffff80703765 | （填/—） | 旧 census 定案单 |
| （填） | （填） | （填） | （填） | |

### 1.3 表 3 — 残余单单列（fix2-R6，不并入轮级 HIT，理由见 §2.4）

| 签名 ID | 归档名 | 签名块 | 归属 | 处置 |
|---|---|---|---|---|
| fix2-R6 | fix2_r06_mixed.log（11:58:40） | `#PF @ 0xffffffff808f92fd, VA:0x1, error_code=0x2 (WRITE)`，rax=0x1，refcount 写穿族（entry Arc 槽=0x1） | 同域残余单（probe6 盲区，非探针失效） | 单列；panic 计数如实并入（§2.4） |

## 2. 关键指标定义（冻结）

### 2.1 轮级 HIT 率

- **HIT 定义**：该轮 `panic≥1 ∨ [IDXTREE]BAD≥1`（corruption 暴露，含探针截获）；双零 ⇔ 非 HIT。
- **轮级 HIT 率** = HIT 轮数 / 有效轮数。有效轮数 = 总轮数 − 作废轮（§0.4）。
- **置信区间**：95% Wilson score（z=1.96）；报告格式「HIT 率 x/n，95% CI [lo, hi]（Wilson）」。
- **样本标注**：n<30 → 一律标「**样本不足**」，不引用 CI 数值（32 轮全有效亦仅勉强过线；分段（基线段 n=7）必须标样本不足）。
- 分段统计：基线段、fix+probe 段分别出率；**不跨段合并**（C2：不同阶段口径并存须互认，不混并）。

### 2.2 storm_delta 带

- **canonical 定义**（PARKGEN-REAP-ANALYSIS.md §6）：10 秒窗口 [PDDROP] 事件行数（进程退场事件率）。
- **极性**：洪水在场=**快**（42-74）；静默=**慢**（543-634）。旧引「42-74=慢」已作废（C5）。
- 判据：fix+probe 段各轮 storm_delta 落基线段同量级带内（variant 对齐比较：fork200 对 fork200、mixed 对 mixed）。
- **悬项不引**（C5）：「基线 450-490」出处未定标（疑 soak B 交叉污染读数）、「6.5x」待重算——两者在判定表内禁止作为判据引用，只能注明挂起。

### 2.3 双零判据

**双零 = 该轮 `panic=0 ∧ [IDXTREE]BAD=0`**（含 node-link 与 entry 两形态；fix3 段再分列 BAD-ENTRY）。四列联读后仍以双零为「干净」唯一判词；单看 panic=0 不判干净（[IDXTREE] 命中即截断，无 #PF ≠ 无 corruption）。

### 2.4 fix2-R6 并入口径（单列不并入轮级 HIT，理由）

| 指标 | fix2-R6 处置 | 理由 |
|---|---|---|
| 轮级 HIT 率 | **不并入**，表 3 单列 | HIT 率量的是「主签名族是否复现」（VA:0x10 purge/fault 侧族+clone 侧）；fix2-R6 是同域**残余单**（entry Arc 槽=0x1 写穿，与 left/right 槽/VA:0x10 不同槽族，疗效收窄口径 ADDENDUM §5.5 已知暴露）。并入会把「主签名族复现」与「已知残余暴露」混为一谈——即 C5 式口径漂移 |
| panic 计数 | **如实并入** | panic 是事实，抹掉=证据链污染；「1 panic/6 轮」必须进 §3 记破记录与 panic 列 |
| 双零判定 | 该轮判**非双零** | 双零定义含 panic=0，不可豁免 |
| [IDXTREE]BAD | 不计 | probe6 对 entry 槽是已知盲区，无伴生属预期（非探针失效），计 0 不计「漏报」 |
| storm_delta | 并入该轮数值 | 逐轮事实 |

一句话：**HIT 率单列（族语义），panic 如实并入（事实语义），两者分开记，不合算**。

## 3. 用户目标列与记破记录

- **用户目标（原文口径）**：「修复后 fork200+mixed 各 ≥10 轮压测应零 panic」（ADDENDUM §5.5）。
- **现状：记破（如实记）**——phase-2 截至 6 轮 **1 panic/6 轮**（fix2-R6 残余单），全局目标不成立。此数字为已核对事实（ADDENDUM §5.5），进表方式：
  1. 表 1「用户目标」列逐行填：达标轮=「达标」、fix2-R6 所在轮=「**破**」、基线段=「—」（目标仅对 fix 后有效）、作废轮=「—」；
  2. 判定表头部固定一行现状摘要：「用户目标：零 panic（fork200+mixed 各≥10 轮）；现状：**1 panic/N 轮，记破**（N=填数时的 fix+probe 段有效轮数）」；
  3. 记破只增不改：后续轮次即使全部达标，记破记录保留（历史事实）。

## 4. 判定分支表（判定时刻三出口）

| 分支 | 条件（全量填数后） | 出口 | 备注 |
|---|---|---|---|
| **A 双零达标** | 双零达 **10/10×2 载荷**：fork200 ≥10 轮 ∧ mixed ≥10 轮**全部双零**（含 R8 起累计） | **进 RUNBOOK-IMPLEMENTATION.md 实施序列**（阶段 1-5：PARKGEN #3→#1→#4→RLIMIT→bash→A/B 五臂→回归） | 即用户目标口径 |
| **B 仍偶发** | 双零为主但残余单再现（fix2-R6 同族新单）或偶发 HIT ≤ 基线带 | **fix3 probe8 序列分支**（PROBE8-DESIGN.md §5：fix3_rNN_* 新序列，覆盖缺口收口） | 残余单再现=probe8 价值实证场景 |
| **C 恶化** | panic 率超基线带（>2/7 同量级）或**新签名族**出现或 storm_delta 超带 | **回滚分支**（RUNBOOK 回滚点 R0-R3：退 fix 前基线 bin + ESP 重同步 + 现场留档） | 新签名族>率恶化，优先停跑 |

分支优先级：C > B > A（恶化先停，偶发再收口，全净才实施）。判定人：fix-tlb2；判定依据=本表+四列联读。

## 5. 采集与引用纪律

每轮采集（guest 内，轮末跑一次）：

```sh
dmesg | grep -c 'panic\|Unhandled'        # panic 数原料（按签名块拆族）
dmesg | grep -c 'IDXTREE\] BAD'           # [IDXTREE]BAD（fix3 段分 node/ENTRY 形态）
dmesg | grep 'PDDROP'                     # storm_delta 原料（离线按 10s 窗口切行数）
dmesg | grep -c 'HIST-MATCH'              # probe7 联动回放计数（判读辅助，非门禁）
```

- 归档命名沿用：`fix2_rNN_<variant>.log` + `.sig`（判定点后新轮续 fix3_rNN_*，**绝不覆盖** fix_r*/fix2_r*/soak_r*/.baseline*）。
- 每轮行必须落表当日填，不批量回填（防事后口径漂移）。
- 引用格式：「段|轮号|归档名|数字」四要素齐（C5）。

## 6. 引用锚（已核对事实，勿改，转录用）

- **基线段 R1-R7 storm_delta**（ADDENDUM §5.1 表，经 /tmp/soak_fix_results.log 逐轮核对一致，C5 结论）：

| 轮号 | R1 | R2 | R3 | R4 | R5 | R6 | R7 |
|---|---|---|---|---|---|---|---|
| storm_delta | 74 | 48 | 66 | 612 | 556 | 543 | 617 |

- 基线段 HIT：R5/R6 双 HIT（SOAK-R5 left/right 槽 0x1 READ、SOAK-R6 同族 +0x240），2/7，33% 轮级命中引用口径（ADDENDUM :92）。
- fix+probe 段 phase-1 已有 R8-R12 五轮双零（ADDENDUM §5.1）；phase-2 现状 6 轮 1 panic（fix2-R6）。
- 用户目标记破数字：**1/6**（phase-2 口径，ADDENDUM §5.5 原文「截至本段 phase-2 1 panic/6 轮」）。

## 7. 交付物与归属

- 本文档为统计口径模板，零数据承诺；表 1-3 骨架由 fix-tlb2 填数。
- 填数完成后回填 ADDENDUM §5.2【判定时刻回填：轮次表 + 统计】（引用本模板口径，不再另立口径）。
- 本模板不触碰内核源码/soak 产物；填数只写 verify-artifacts/ 内判定表文档。
