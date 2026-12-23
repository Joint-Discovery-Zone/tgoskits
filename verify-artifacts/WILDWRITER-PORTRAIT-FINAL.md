# 野生写者终版画像（fix3 序列 × fix4 批次，24 轮收口）

- 战役：fix3-soak（run-3，12 轮）+ fix4-soak（12 轮），fork200/mixed 交替，900s/轮
- 归档：verify-artifacts/fix3_r01..r12_*.log+.sig、fix4_r01..r12_*.log+.sig（只增不覆写）
- 判读纪律（lead 裁定口径）：cowanchor_bad=严格下界；BAD=0+同族 panic=「检查点擦肩」非「非同族」；
  {1,N} 判别器结论必须带选择偏差脚注；模板措辞=「匹配候选」不用「定罪」；周期假说维持撤回口径
- 撰写：fix3-writer2（fix3-writer 接替者）；本节所有数据记录级，除标注「推断」处

## 0. 结论摘要

- **24 轮 HIT 账**：run-3 = 4 HIT（r3/r6/r9/r11）；fix4 = 3 HIT（R1/R7/R11）。fork200 合计 6 HIT/12 轮，mixed 合计 1 HIT/12 轮——fork200 侧偏显著。
- **七次死亡全落「0x1 残值族」**：6× `Unhandled #PF WRITE VA:0x1` + 1× 不变量断言（state=1 不可能值）。
- **写者身份：未定罪，两说并列**（游标说 T1/T2 vs 标志说 T4），样本 n=2 且带选择偏差脚注（详见 §5）。
- 探针体系实证有效：fix4-R1 两次 [COWANCHOR] BAD 首次把「野写→引爆」因果链实录化（BAD→0.17ms 后 drop glue #PF）。

## 1. 三死法统一叙事（0x1 残值族完整拼图）

四个死点，全落 aspace 后端对象生命周期（lead run-3 验收口径：clone incq×2 + drop decq + deallocate call*垃圾）：

| 死点 | 指令 | 本轮 RIP 实录 |
|---|---|---|
| clone incq #1 | `lock incq (%rcx)` Arc::clone strong | 0xffffffff8082455e（fix3 r3/r9，两轮同 monomorphization 归并） |
| clone incq #2（同码型） | 同上（inlined 变体） | 0xffffffff806dccd3（fix3 r6，drop_glue inlined with_current_page_backing） |
| drop decq | `mov (%r15),%rax; test; lock decq (%rax)` | 0xffffffff807db1dd（fix3 r11）；0xffffffff80752e66=`Arc<FrameAllocation>::drop_slow+0x3b6`（fix4 R1/R7，fix-tlb2 指令级钉死） |
| deallocate call*垃圾 | vtable/函数指针残留 | 历史 census 死点（本轮未复现） |

统一叙事（UAF-after-retirement）：野写者写**退役块地址**；受害身份由**块复用**决定：

- NsProxy 退役块未复用/被邻居访问 → **NSPROXY ×13 族收编为邻居宿主**（同一毒槽的另一引爆面，不再是孤立悬案）；
- 退役 NsProxy 块回收成 FrameAllocation → `_anchor` 族（fix4-R1 复用链实录：`[PDDROP] ns=0xffff800066853a90 strong=1` @688.7s/718.98s → 827.666s 该 alloc 已是 FrameAllocation._anchor 被毒 {1,6}）；
- IrqWaitCell state 词 → **第 7 受害面**（fix4-R11，lead 反转归族裁定）。

毒写窗口=退役释放后至首 BAD 前（R1 例：≤108.7s 窗口内，718.98s 释放 → 827.666386s 首 BAD → 827.7s 引爆，两 BAD 间隔仅 0.967ms）。

## 2. 签名面部分命中（诚实账 + 覆盖边界）

历史六类签名 vs 本轮：

| 历史签名 | 本轮命中 |
|---|---|
| SIGSEGV/panic VA:0x1 | 全中（7/7 死亡面） |
| VA:0x21 面 | 未再暴露（仅历史 NSPROXY 记载） |
| R18/Site B 同码型（rsi=0xffffff0000900000） | fix3-r6 部分命中：RSI 差 /0x10（对象基址视图 vs 块基址视图两坐标系），R18/Site B 归并维持 |
| NsProxy / FrameAllocation / 发布链 / CowPageIndex 四结构 | NsProxy（邻居宿主）+ FrameAllocation（_anchor）+ CowPageIndex Node 槽均在叙事内；发布链面本轮未直接命中 |
| mmap 段用户态特征值（0x4673b000/0x439fc000） | 维持排除（误报面） |

探针覆盖边界（正式纪律）：

- BAD 在 probe 检查点**无条件无上限**（objects.rs:118-123；`kind=="BAD" || fetch_add<64` 对 BAD 豁免，objects.rs:127-130）；
- 但探针=**写点/落点检查**：毒槽只有在下一次合法写点途经时才会 BAD。fix4-R7=毒后无合法写点再碰、drop_slow 直接引爆=检查点擦肩、零 BAD；
- **cowanchor_bad 是野写检出的严格下界**；「BAD=0+同族 panic」按检查点擦肩记账；
- {1,N} 判别器样本偏向「毒后又被合法写点重读的槽」——**选择偏差脚注（强制）**。

读日志者须知：

- NEW/CLONE/RETIRE/NEWDUMP 信息行**合计 64 行封顶**（COWANCHOR_LOGS 共享计数）；风暴段静默=封顶耗尽，**非「无 COW 活动」**（epoch 仍在走）。fix4-R7 的 86 行探针记录全在 boot ~8s 即此因；受害块 alloc/NEWDUMP 历史缺失属封顶副作用。
- 信息行被封顶 ⇒ 复用链例行检查（alloc∈[PDDROP] 史）常无 alloc 史可用；以 [PDDROP] ns 邻域史替代（§1 R1 例、R7 三邻、R11 一邻均已归档）。

## 3. 时刻小表（暴露时刻非节照）

| 轮 | 变体 | 暴露时刻(guest s) | 死法 | 记录 |
|---|---|---|---|---|
| fix3 r3 | fork200 | 499.238 | clone incq | #PF@0x82455e VA:0x1 |
| fix3 r6 | mixed | 313.161 | inlined drop_glue | #PF@0x6dccd3 VA:0x1；RSI 面部分命中 |
| fix3 r9 | fork200 | 490.817 | clone incq | #PF@0x82455e（同 r3 monomorphization） |
| fix3 r11 | fork200 | 460.895 | drop decq | #PF@0x7db1dd VA:0x1 |
| fix4 R1 | fork200 | 827.666 BAD→827.7 panic | drop decq | #PF@0x80752e66；BAD epoch=921119/921120；受害者读=5:146028888120（fork200 风暴父）+2:29600914604095（dropper，0.17ms 即死） |
| fix4 R7 | fork200 | 811.21 | drop decq（检查点擦肩） | #PF@0x80752e66；rbx=0xffff8000659ad180 r15=rbx+0x20 |
| fix4 R11 | fork200 | 43.93 | 断言引爆 | cell.rs:179 `IRQ wait notification generation changed while in flight: 1` |

- 分布 43.9s~828s **无节律**；周期假说维持撤回（r11 打破 4 样本口径，不回头救）。
- fix4 内 fork200 3/6 HIT、mixed 0/6；run-3 内 fork200 3/6、mixed 1/6。

## 4. 布局勘误

- DWARF 实证（objdump --dwarf=info）：`FrameAllocation { release@0, _anchor@16, base@32, bytes@40 }`，size=48。
- **勘误注**：fix-tlb2 报告的声明序布局（base@0/bytes@8/release@16/_anchor@0x20）已由 DWARF 勘误；报告历史不改，勘误记录在案。「rustc 对齐降序重排」教训第二次兑现（WAKESTATE-LAYOUT-AUDIT 先例）。
- 断言值按实证落 + offset_of! 自证（钉板 const assert 全过=探针槽位坐标正确）。

## 5. 模板匹配候选（措辞纪律：候选不定罪）

- {1,N} 值域+时间序（第二字段）：N=6（fix4-R1，827.666s，{1,6} 落 _anchor）；N=33=0x21（历史 NSPROXY VA:0x21 面）。时间序 33→6 **非单调**；样本 n=2 且带 §2 选择偏差脚注 ⇒ **无法判别，双说并列**：
  - 游标说（T1/T2：id=根ns 恒 1 + next_number/PidNumber 游标）；
  - 标志说（T4：state/flags，0x21=0x20+1 位图解读）。
- 最强判别器=后续 {1,N} 时间序列：小连续计数→游标说强成立；位图稀疏值(1,2,4,0x20,0x21…)→标志说上调。
- 模板库：WRITER-TEMPLATE-16B.md（89c3c04d5）六候选。

**排除清单**（任务一「点名或排除清单」交付）：

1. rcs ArcInner 搬运说（T5）降权排除：构造只写 (1,1)/(0,1)，无 {1,6} 构造写（fix-tlb2 工具链源码实证）；
2. mmap 段用户态特征值误报面（0x4673b000/0x439fc000）维持排除；
3. ax-task IRQ-wait 竞态假说 (a) **机械不可发生**排除（IRQWAIT-CELL-RACE-AUDIT.md 5da18e580：packed state=(gen<<2)|phase，「1」=registration_state(0,Attached)，reserve() checked_add(1)⇒gen≥1⇒Attached 最小 5，其余写者全保 gen ⇒ 值 1 零合法写路径）；
4. 「aspace 写点自身漏同步」排除：page_index 写点全量审计=构造源+replace_owner 同步完整，shadow 无假阳性面（建议3 落地前置审计）。

## 6. R11 专节（新口径）

- 原始记录：`panicked at components/ax-task/src/sync/irq/cell.rs:179:14: IRQ wait notification generation changed while in flight: 1`（fix4_r11_fork200.log:10469-10471），断言型 panic，无寄存器 dump。
- 失效不变量：finish_notification() 的 CAS `Notifying(gen)→Detached(gen)` 失败，state=1。
- 判定演进：初报双假说并列（竞态 (a) vs 野写 (b)，值 1 结构规整似 (a)）→ cow-retire-audit 静态审计反转：**(a) 机械不可能（不可能值论证），归 (b) 野写族=第 7 受害面（IrqWaitCell state 词）**，写者身份待动态定罪。
- 邻域史（0.3ms）：[WAIT]#570-572 收尸+[CLOSEALL]×2+[NSCTOR] clone_for_unshare×2+[PDDROP] ns=0xffff800076ad9650 strong=1（风暴邻居证据第 4 批）。

## 7. 探针批队列（下一批统一拍板，lead m01424）

1. cell.rs :179/:147 state 合法性哨 [IRQCELL] BAD + 防御转 pending；
2. driver 判据族 + [IRQCELL] BAD（第 7 判据）；
3. 45H chunk dump 纳 IrqWaitNode 分配对时；
4. （fix3-writer2 评估）NEW/NEWDUMP 环形缓冲：**非 cheap**（内存环需 panic hook/周期 drain 才有意义，日志行不可回收）；cheap 替代=封顶后稀疏采样（每 k 行留 1）或 cap 64→512。

## 8. 工件索引

- 驱动：verify-artifacts/fix3_soak_driver.py（753bccedf；a988fb1cf 六判据族）
- 探针：a988fb1cf（P-ANCHOR 3+2 批：_anchor 哨兵+槽探针）、8c6b64485（扩面 NsProxy+MappingSlot）
- 钉板：cargo xtask ktest qemu 125/126（唯一失败=vm/axvm aarch64 例 = 存量夹具缺口，AXVM-TEST-GAP.md c8eafa5d0 待用户拍板归属）
- 报告：WRITER-TEMPLATE-16B.md（89c3c04d5）、IRQWAIT-CELL-RACE-AUDIT.md（5da18e580）
- 台账：/tmp/fix4_run.log、/tmp/soak_fix4_results.log（12 轮 SUMMARY 判据表）
