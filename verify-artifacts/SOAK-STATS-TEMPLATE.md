# SOAK-STATS-TEMPLATE — soak phase-2 判定点统计模板（口径定稿，先定死后填数）

> 用途：soak phase-2 跑满 32 轮后，fix-tlb2 按本模板填数出判定表。**统计口径以本文为准，填数不得改口径**——吸取 C5（storm_delta 极性/数值出处漂移）与 C2（census 轮数口径并存无互认注记）教训：口径事后漂移=证据链污染。
> 状态：模板（零数据承诺，骨架空表）；现状数字仅 §3 记破记录与 §6 引用锚为已核对事实（标注出处，勿改）。
> 依据：NSPROXY-FIXTLB2-ADDENDUM.md §5.1/§5.2/§5.5/§8、PARKGEN-REAP-ANALYSIS.md §6、CONSISTENCY-REVIEW.md C1/C2/C5、PROBE8-DESIGN.md §5。
> **2026-12-21 轮次重名消歧修订**（lead 派单，audit-erratum；按 §0.1 变更注记）：轮号全文加系列前缀（**fix-Rx**=phase-1 fix_r\*=SOAK-Rx、**fix2-Rx**=phase-2 fix2_r\*、**CEN-Rx**=旧 census \*.baseline.\* 档）；表 1 由「单序两段」拆为按系列分表（表 1a/1b）；「R8-R12 五轮双零」→「fix-R8..R12 五轮双零（phase-1）」（fix2-R10/R11 为 HIT，同名轮号反义）。
> 日期：2026-12-21（Asia/Shanghai）。

## 0. 纪律（总则）

1. **口径先定死后填数**：本模板的指标定义、分母规则、并入口径一经 commit 即冻结；需要变更=新版本模板+变更注记，不得就地改数改口径。
2. **引用必须连序列+归档名**（C5）：任何 storm_delta/HIT 率数字不得裸引用，必须带序列段与归档名（如「基线段 fix-R5 fix_r05_fork200.log storm=556」）。
3. **系列前缀消歧**（C1，2026-12-21 四系补全）：**fix-Rx**（=SOAK-Rx/「soak A」，phase-1，fix_r\* 档，12 轮）；**fix2-Rx**（phase-2，fix2_r\* 档，max_rounds=32）；**CEN-Rx**（旧 census，\*.baseline.\* 档，~13 轮，CEN-R6=fix_r06_mixed.baseline.log:301462）；soak_r\* 档（census 普查档，FORENSICS §8.8「40 轮」口径，带档名引用）。**禁裸轮号**（fix-R10=双零 vs fix2-R10=HIT，同名轮号反义；新命中禁裸「R6」）。归档名以实际文件为准（soak_r*/fix_r*/fix2_r* 前缀混杂属历史，表内逐行填实际名）。
4. **作废轮单列不进分母**（soak B 双实例抢串口 4444 交叉污染教训）：污染/中断/非标轮标「作废」行，不进任何分母，备注写明作废原因。
5. **四列联读**（ADDENDUM §8）：每轮 storm_delta × 签名 × panic × [IDXTREE]BAD 联读；**无 #PF ≠ 无 corruption**（[IDXTREE] 命中即截断遍历），双零才判干净。

## 1. 判定表结构

### 1.1 表 1 — 主判定表（按系列分表；2026-12-21 消歧修订）

原「基线段（R1-R7）+ fix+probe 段（R8 起至 R32）」单序两段结构与实际数据结构不符：fix_r\* 仅 12 轮、fix2_r\* 另起至多 32 轮，同名轮号非同轮（fix-R10=双零 vs fix2-R10=HIT），故拆为两表、系列间不合并。

列定义：轮号（系列前缀+R 序）| variant（fork200/mixed）| 归档名 | storm_delta（10s 窗口径）| panic 数 | 签名族 | [IDXTREE]BAD | 双零判定 | 用户目标 | 备注。

**表 1a：fix-Rx（=SOAK-Rx/「soak A」，phase-1，fix_r\* 12 轮）**——内核成分分段：fix-R1..R7=fix 前基线核、fix-R8..R12=fix+probe6(+7)：

| 轮号 | variant | 归档名 | storm_delta | panic 数 | 签名族 | [IDXTREE]BAD | 双零判定 | 用户目标 | 备注 |
|---|---|---|---|---|---|---|---|---|---|
| fix-R1 | （填） | fix_rNN_<variant>.log | （填） | （填） | （填） | （填） | （填） | — | 基线段 |
| ... | | | | | | | | | |
| fix-R7 | （填） | fix_rNN_<variant>.log | （填） | （填） | （填） | （填） | （填） | — | 基线段末轮 |
| fix-R8 | （填） | fix_rNN_<variant>.log | （填） | （填） | （填） | （填） | （填） | （填） | fix+probe6(+7) 起 |
| ... | | | | | | | | | |
| fix-R12 | （填） | fix_rNN_<variant>.log | （填） | （填） | （填） | （填） | （填） | （填） | phase-1 末轮 |

**表 1b：fix2-Rx（phase-2，fix2_r\* 档，max_rounds=32）**：

| 轮号 | variant | 归档名 | storm_delta | panic 数 | 签名族 | [IDXTREE]BAD | 双零判定 | 用户目标 | 备注 |
|---|---|---|---|---|---|---|---|---|---|
| fix2-R1 | （填） | fix2_rNN_<variant>.log | （填） | （填） | （填） | （填） | （填） | （填） | |
| ... | | | | | | | | | 按实际轮数增删行 |
| fix2-R32 | （填） | fix2_rNN_<variant>.log | （填） | （填） | （填） | （填） | （填） | （填） | |

「基线段/fix+probe 段」是 fix-Rx 表内内核成分分段，不是独立序列；系列间不合并、同名轮号不互认。
### 1.2 表 2 — census CEN 系列并列表（只并列，不混并）

> C2 口径互认注记（必带）：CEN 系列=census 阶段（轮数口径 C2 未统一：实测 13/~24/40 三口径并存，引用带档名+轮号；CEN-R6=fix_r06_mixed.baseline.log:301462，RIP 0xffffffff80703765 WRITE），与主判定表为**不同阶段样本并存**，只作参照、不进主表分母、不做跨系列合并率。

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
- 分段统计：基线段（fix-R1..R7）、fix+probe 段（fix-R8..R12 与 fix2-Rx 分列）分别出率；**不跨段合并、不跨系列合并**（C2：不同阶段口径并存须互认，不混并）。

### 2.2 storm_delta 带

- **canonical 定义**（PARKGEN-REAP-ANALYSIS.md §6）：10 秒窗口 [PDDROP] 事件行数（进程退场事件率）。
- **极性**：洪水在场=**快**（42-74）；静默=**慢**（543-634）。旧引「42-74=慢」已作废（C5）。
- 判据：fix+probe 段（fix-R8..R12/fix2-Rx）各轮 storm_delta 落基线段（fix-R1..R7）同量级带内（variant 对齐比较：fork200 对 fork200、mixed 对 mixed；跨序列/跨工作态对比禁作判据，VERIFICATION-INDEX §3）。
  - **悬项不引**（C5）：「基线 450-490」出处已定标（CEN 系列实测 444–491，CONSISTENCY-REVIEW §8.6.5①），但跨序列对比禁作判据故仍不引；「6.5x」随 C5 极性勘误作废、定量重算未复算——两者在判定表内禁止作为判据引用，只能注明挂起/作废。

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
- **现状：记破（如实记）**——phase-2 截至 6 轮 **1 panic/6 轮**（fix2-R6 残余单），全局目标不成立。此数字为已核对事实（ADDENDUM §5.5）【2026-12-21 现状更新：phase-2 已 13 轮 3 panic（fix2-R6/R10/R11，ADDENDUM :119）；「1 panic/6 轮」为 §5.5 时点引文保留】，进表方式：
  1. 表 1「用户目标」列逐行填：达标轮=「达标」、fix2-R6 所在轮=「**破**」、基线段=「—」（目标仅对 fix 后有效）、作废轮=「—」；
  2. 判定表头部固定一行现状摘要：「用户目标：零 panic（fork200+mixed 各≥10 轮）；现状：**1 panic/N 轮，记破**（N=填数时的 fix+probe 段有效轮数）」；
  3. 记破只增不改：后续轮次即使全部达标，记破记录保留（历史事实）。

## 4. 判定分支表（判定时刻三出口）

| 分支 | 条件（全量填数后） | 出口 | 备注 |
|---|---|---|---|
| **A 双零达标** | 双零达 **10/10×2 载荷**：fork200 ≥10 轮 ∧ mixed ≥10 轮**全部双零**（含 fix-R8 起累计：fix-R8..R12 与 fix2-R\*） | **进 RUNBOOK-IMPLEMENTATION.md 实施序列**（阶段 1-5：PARKGEN #3→#1→#4→RLIMIT→bash→A/B 五臂→回归） | 即用户目标口径 |
| **B 仍偶发** | 双零为主但残余单再现（fix2-R6 同族新单）或偶发 HIT ≤ 基线带 | **fix3 probe8 序列分支**（PROBE8-DESIGN.md §5：fix3_rNN_* 新序列，覆盖缺口收口） | 残余单再现=probe8 价值实证场景 |
| **C 恶化** | panic 率超基线带（>fix-Rx 基线段 2/7 同量级）或**新签名族**出现或 storm_delta 超带 | **回滚分支**（RUNBOOK 回滚点 R0-R3：退 fix 前基线 bin + ESP 重同步 + 现场留档） | 新签名族>率恶化，优先停跑 |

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
- 引用格式：「段|轮号（系列前缀）|归档名|数字」四要素齐（C5）。

## 6. 引用锚（已核对事实，勿改，转录用）

- **基线段（fix-R1..R7）storm_delta**（ADDENDUM §5.1 表，经 /tmp/soak_fix_results.log 逐轮核对一致，C5 结论；系列=fix-Rx（=SOAK-Rx））：

| 轮号 | fix-R1 | fix-R2 | fix-R3 | fix-R4 | fix-R5 | fix-R6 | fix-R7 |
|---|---|---|---|---|---|---|---|
| storm_delta | 74 | 48 | 66 | 612 | 556 | 543 | 617 |

- 基线段 HIT：fix-R5/R6 双 HIT（=SOAK-R5/R6：SOAK-R5 left/right 槽 0x1 READ、SOAK-R6 同族 +0x240），2/7，33% 轮级命中引用口径（ADDENDUM :92）。
- fix+probe 段 fix-R8..R12 五轮双零（phase-1，ADDENDUM §5.1）；fix2-Rx phase-2 现状 6 轮 1 panic（fix2-R6；此为 ADDENDUM §5.5 时点引文，2026-12-21 已 13 轮 3 panic：fix2-R6/R10/R11）。
- 用户目标记破数字：**1/6**（phase-2 口径，ADDENDUM §5.5 原文「截至本段 phase-2 1 panic/6 轮」）。

### 6.1 storm_delta 全序列表 + 描述统计 + 6.5x 重算记录（2026-12-21 canonical 重提取，audit-erratum 补数）

> 口径注记：测量=soak_fix.py:113-118（`a=grep -c PDDROP SER_OUT; sleep(10); b=grep -c PDDROP; storm_delta=b-a`），与 §2.2 canonical 定义（10 秒窗口 [PDDROP] 事件行数）一致；取样点=每轮风暴启动后 ≈52-70s（ROUND start 后构建+launch_storm 完成时）；日志内时戳=云机 UTC（+8h=Asia/Shanghai）。数据源=/tmp/soak_fix_results*.log、/tmp/soak_results.log（只读重提取，未跑新实验）。

**附表 A — 各序列逐轮实测（canonical 口径）**

| 序列 | 轮次 | storm_delta 逐轮值 | 数据源（云机 UTC 段） |
|---|---|---|---|
| fix-R1..R12（phase-1，=SOAK-Rx/「soak A」） | 12 | 74, 48, 66, 612, 556, 543, 617, 588, 634, 579, 586, 611 | /tmp/soak_fix_results.log 07:03-09:45（max_rounds=12） |
| fix2-R1..R16（phase-2，定格集） | 16 | 587, 654, 595, 571, 517, 558, 597, 561, 562, 549, 626, 608, 531, 534, 534, 600 | /tmp/soak_fix_results_p2.log 10:34-14:06（max_rounds=32 滚动；与 soak_fix_results.log 10:34 段同镜像） |
| fix2-R17/R18（滚动，不入统计） | 2 | 586, 571 | 同上，快照至 14:38（R19+ 未完跑） |
| CEN-R1..R13（旧 census ~13 轮，03:43 构建） | 13 | 444, 456, 476, 475, 457, 465, 455, 450, 486, 477, 488, 491, 489 | /tmp/soak_fix_results.baseline.log 03:44-06:07 |
| soak_r1..r40（普查档，参照不判） | 40 | 529, 507, 456, 473, 464, 497, 429, 441, 488, 416, 485, 463, 475, 469, 453, 407, 483, 463, 477, 465, 462, 506, 465, 442, 511, 432, 449, 505, 481, 471, 493, 466, 476, 447, 459, 451, 470, 469, 454, 452 | /tmp/soak_results.log（Dec 20 15:05-22:02，max_rounds=40） |

- 锚校验：fix-R1..R7 = 74/48/66/612/556/543/617 ✓ 与 §6 基线段锚表逐位一致；CEN-R1..R13 实测 444-491 ✓ 与 CONSISTENCY-REVIEW §8.6.5① 定标逐位一致。

**附表 B — 描述统计（中位数 / Q1-Q3（IQR）/ 带宽 min-max）**

| 序列段 | n | 中位数 | Q1-Q3（IQR） | 带宽 min-max | 态标注 |
|---|---|---|---|---|---|
| fix-R1..R3（洪水段） | 3 | 66 | —（n=3 不分位） | 48-74 | 洪水在场=快 |
| fix-R4..R12（静默段） | 9 | 588 | 567.5-614.5 | 543-634 | 静默=慢 |
| fix-R1..R7（ADDENDUM §5.1 锚集，跨态双峰） | 7 | 543 | 66-612（双峰，IQR 无意义） | 48-617 | 洪水 3 轮+静默 4 轮 |
| fix-R8..R12（fix+probe 尾段） | 5 | 588 | 582.5-622.5 | 579-634 | 静默 |
| fix2-R1..R16 | 16 | 566.5 | 541.5-598.5 | 517-654 | 静默段量级 |
| CEN-R1..R13 | 13 | 475 | 455.5-487 | 444-491 | 旧 census 构建 |
| soak_r1..r40（参照） | 40 | 465.5 | 452.5-482 | 407-529 | 普查档 |

**附表 C — 「6.5x 减速谜」重算记录（VERIFICATION-INDEX 悬项 #1 销账）**

1. **旧说法对比**（NSPROXY-PANIC-FORENSICS.md §11.5）：「探针构建 storm_delta 42-74 vs 基线 450-490」，旧极性「低值=慢」→「探针构建 6.5x 减速」。
2. **两个数对的出处（现已全部定标）**：42-74 ↔ fix 系列洪水段（fix-R1..R3 实测 48/66/74=48-74；「42」端点无任何归档读数，疑旧文约数/口算，更正为 48-74）；450-490 ↔ CEN-R1..R13（实测 444-491，§8.6.5① 已定标）；另 543-634 ↔ fix 系列静默段（fix-R4..R12 实测 min-max 恰为 543-634 ✓）。
3. **重算**：该对比实为**跨序列事件率比值**（CEN 段 ÷ fix 洪水段）：中位比 475/66 ≈ **7.2x**（区间中值比 467.5/61 ≈ 7.7x；旧文 6.5x 为端点约数，无精确算法可考）。
4. **判定**：按定稿口径（跨序列对比禁作判据）**6.5x 定量结论作废**；且旧极性「低值=慢」已勘误作废、方向解读反转（42-74=洪水在场=快）——「探针构建 6.5x 减速」归因**不成立，一并作废**。保留为方向性线索：CEN/静默段高读数 vs 洪水段低读数的落差支持 PARKGEN-REAP §4「收割不及时+idle 自旋放大墙钟」的 storm_delta 翻转解释（同向旁证）；wall-clock 慢本身是真（BOOT-VERIFY：banner→DSH ready ≈3.9-4.1min vs 旧内核 ~60s），但 storm_delta 比值不是它的度量。
5. **同序列内合法比（供参照）**：fix 系列段间翻转 = 静默段中位 588 / 洪水段中位 66 ≈ **8.9x**（同序列、不同工作态段，不涉跨序列纪律）。
6. **剩余不可算部分（如实标注）**：①「42」端点出处不明（无归档读数可考）；②若「探针构建」指独立的成对对照实验（探针构建 vs 基线构建同测 storm），现有归档无该成对序列（fix/CEN/fix2/soak_r 各自只有单序列读数）——成对对照须新实验，超出本次只读范围，不阻塞本项销账。

## 7. 交付物与归属

- 本文档为统计口径模板，零数据承诺；表 1-3 骨架由 fix-tlb2 填数。
- 填数完成后回填 ADDENDUM §5.2【判定时刻回填：轮次表 + 统计】（引用本模板口径，不再另立口径）。
- 本模板不触碰内核源码/soak 产物；填数只写 verify-artifacts/ 内判定表文档。
