# VERIFICATION-INDEX — verify-artifacts 战役文档总索引

> 用途：最终总汇报直接引用件。覆盖 nsproxy-panic → parkgen → bgpids → 一致性审计 → soak phase-2 判定预备 全战役 48 份文档/补丁/夹具/证据件 + 归档语料（共 201 项）。
> 编制口径：快照时间 2026-12-21 22:25（Asia/Shanghai，终刷）。状态列为快照值；「移动靶」随时变，引用前以 git log 复核。commit 哈希经 `git log --oneline`/`--name-only`/`--diff-filter=A` 逐条核对。
> 状态词典：**权威**=口径/结论出处，可直接引用｜**移动靶**=撰写中 WIP，引用须注记版本｜**已勘误**=经勘误流程修订过，当前版为准｜**被引用**=他文/流程已引用的支撑件。

## 1. 文档清单

### 1.1 核心报告与审计系

| 文件 | 一句话定位 | 对应 commit（创建→主要修订） | 状态 |
|---|---|---|---|
| NSPROXY-PANIC-FORENSICS.md | 崩溃取证主线报告：链模型/探针方法论/DWARF 判别式/§13 消歧与勘误记录 | 9bd458c93 → e5105b9a2, d20e21b6d, d834ccb68, 5b6f3c94c | 权威·已勘误·被引用 |
| NSPROXY-PANIC-INSTRUMENTED-REPRO.md | 七件套插桩 + fork 风暴复现记录（1/1 命中 user.rs:76 AS-bind 断言） | af569a46d | 权威 |
| COW-RETIRE-SEMANTICS-AUDIT.md | 退役链三写者候选静态定罪（②③排除/①需运行时证据） | 38d6ea1f0 | 权威 |
| WAKESTATE-LAYOUT-AUDIT.md | 0x1 句柄野写者候选排查 + wake_state 布局共识审计 + §2.5 DWARF 实测勘误 | c51fa47c7 → 42e2d09b0, d834ccb68, 5b6f3c94c | 权威·已勘误 |
| PARKGEN-REAP-ANALYSIS.md | park_generation reap-loop 静态分析（storm-reap）+ §6 storm_delta 口径统一 | 0833ccc06 → aa0c69f99, d834ccb68, 463a3d8ea, 5b6f3c94c, ae15da1a0, 8935ca56c | 权威·已勘误·被引用 |
| BGPIDS-UAF-ANALYSIS.md | bash-on-musl T3 SIGSEGV(VA:0x8) 根因 + §9.5 五臂 A/B 方案（T3 口径权威） | 646e4aa43 → 9b2b4fa47, 7cd8308a2 | 权威·已勘误·被引用 |
| CONSISTENCY-REVIEW.md | 收案前跨文档一致性审查：C1-C13 缺陷表 + §8/§8.6 复审销账终判（13/13 闭环） | 39f9802f3 → 9bf4f63fb, 463a3d8ea, ae15da1a0, 8935ca56c | 权威·被引用 |
| NSPROXY-FIXTLB2-ADDENDUM.md | fix-tlb2 手记（WIP）：soak 状态账 + §5.1 证据链 + §5.5 记破 + §8 双零判据 | b8b833a35 → 37641fe87（v4） | **移动靶**（§5.2 待回填；§5.5 记破滚动） |

### 1.2 补丁与设计件（均未应用，纯草案）

| 文件 | 一句话定位 | 对应 commit | 状态 |
|---|---|---|---|
| PARKGEN-FIX-DRAFT.patch | parkgen 三补丁 #3 idle 粘滞退避→#1 deferred_work 收割→#4 WaitQueue requeue 封缝（18 hunk/7 文件） | 1bbb071bc → aa0c69f99（hunk 计数勘误） | 权威（草案） |
| PARKGEN-FIX-DRAFT.md | 三补丁收益/风险/验证方法 + 回归口径（storm_delta 验收） | 1bbb071bc → aa0c69f99 | 权威（草案） |
| BGPIDS-FIX-DRAFT.patch | bgpids 三合一草案（历史件，以 FIX-BASH/FIX-RLIMIT 为准） | 9b2b4fa47 | 被引用 |
| BGPIDS-FIX-BASH.patch | bash 侧双 hunk：jobs.c:785/5413 | 9b2b4fa47 → 7cd8308a2（行号勘误） | 权威（草案）·已勘误 |
| BGPIDS-FIX-RLIMIT.patch | 内核侧 resources.rs Rlimits::default() 补 Linux 语义 | 9b2b4fa47 | 权威（草案） |
| PROBE8-DESIGN.md | [IDXTREE] entry 槽校验扩展设计（I1-I6 不变量/M1-M3 挂载/误报防线/fix3 验证计划） | 89eaaddf3 | 权威（设计，待落地） |

### 1.3 判定与运行手册系

| 文件 | 一句话定位 | 对应 commit | 状态 |
|---|---|---|---|
| RUNBOOK-IMPLEMENTATION.md | 判定点后补丁实施与 A/B 验证运行手册（阶段 0-5+五臂 T3+回滚+风险表） | a5136d85a → dbf34fd71, 18962e580, cdb5a66db | 权威·已勘误·被引用 |
| SOAK-STATS-TEMPLATE.md | soak phase-2 判定点统计口径模板（判定表骨架/HIT 率 CI/双零/记破/三分支出口） | 9c53ae7b5 → 8935ca56c | 权威·已勘误（口径已定死，待填数） |
| t3_arm.sh | 五臂 T3 可执行夹具（run_t3 逐字收录 §9.5，D 臂 8192 断言；bash -n 通过） | cdb5a66db | 权威（夹具） |

### 1.4 早期战役（启动速度线）文档

| 文件 | 一句话定位 | 对应 commit | 状态 |
|---|---|---|---|
| SPEED-DSH-STARTUP-AUDIT.md / SPEED-MEASURE-ANALYSIS.md / SPEED-MM.md / SPEED-MM-AB.md / SPEED-NODE-STATIC.md / SPEED-SIGSEGV-LOOP.md / SPEED-COW-REAP.md / SPEED-FINAL-REPORT.md / STARTUP-BUDGET.md | 启动速度测量/静态分析/预算系列（九件，437c05511 同批） | 437c05511 | 被引用（历史基线） |
| SPEED-COW-REAP-FIX-REPORT.md / SPEED-COW-REAP-FIX.patch.txt | COW 硬化（方案 A+B）+毒化哨兵（默认关）+T3 定性+NsProxy panic 立项 + §T1-v2 正式版转绿收官 | 179db0740 → 5a139e523 | 权威（历史）·被引用 |
| SPEED-NSPROXY-PANIC.md | nsproxy-panic 三签名同源假说 + 候选写穿点排序 + 插桩路线图 | 2e6a148f1 | 被引用 |
| DSH-SLOW-START-ROOTCAUSE.md | DSH 慢启动根因分析 | 3a393ba08 | 被引用 |
| BOOT-VERIFY.md / INTEGRATE2-REPORT.md / INTEGRATE2-FINAL-REPORT.md | 启动验证 + 两轮集成报告（rootfs 重建口径出处） | f85357162 | 被引用（RUNBOOK §5 引） |
| MAPS-ANALYSIS.md / README.md / api-protocol.md | maps 分析 / 证据仓 readme / API 协议 | 823c8905f | 被引用 |

### 1.5 证据件与脚本

| 文件 | 一句话定位 | 对应 commit | 状态 |
|---|---|---|---|
| POISON-FORK200-PANIC.txt / POISON-HITS-full.txt | 毒化哨兵命中原始件（md5 943f049955…，git 史仅 179db0740 一版） | 179db0740 | 证据件（只读保护） |
| INSTR-FORKSTORM-PANIC.txt | fork 风暴插桩崩溃原始记录 | af569a46d | 证据件 |
| crash-kernel-log.txt / dsh-log-crash1-excerpt.txt | 内核崩溃日志/DSH 日志摘录 | 823c8905f | 证据件 |
| futex_stress.c / dsh-e2e-repro.sh / dsh-start-coldhot.sh / speed-*.sh（4 件） | 回归压测源/E2E 复现/冷热启动/速度测量脚本（futex_stress.c= T1-v2 正式版 md5 7003658a，5a139e523 落库） | 早期战役随文入库 → 5a139e523（futex_stress.c 正式版） | 被引用（回归套件件） |

### 1.6 归档语料（只读保护，不进文档表逐行）

- `baseline-12r/` + `*.baseline.log`/`*.baseline.sig`：基线 12 轮副本 + 105 文件证据改名保全（994b70cfd）。
- `soak_rNN_<variant>.baseline.log(+.sig)`：soak 系列轮归档（R31-R40 在列）；`fix_rNN_*`/`fix2_rNN_*`：探针/phase-2 轮归档（RUNBOOK 归档命名纪律 fix2_rNN_* 防覆盖）。fix2_r05_fork200.log.sig 为 0B（=clean 零签名，已销账澄清，见 §4.2 原#10）；fix2_rNN_* 归档滚动增补中（快照至 fix2_r16）。
- `serial_out.poison-1.log.gz` / `serial_out.old.log.gz`：**易失区抢救性转存（2026-12-21，audit-erratum）**——/tmp 原始串口全量日志抢入 git。①poison-1：poison-1 run 全量串口原件（25,725,908B→gz 1,797,891B；raw md5 `0446c11c25fa10c3eccc58eddeea5ebd`，gz md5 `6bf4b9512b234d4fb5a39f8244c5f360`）＝悬项 #3 FULL.txt 主位假说的重建源（POISON-FORK200-PANIC.txt 摘录逐行可对其 :211040，全 log 仅 1 panic=VA:0x10 pseudofs 场景）；②old：Dec 20 约 4.8h 长会话全量串口（426,987,533B→gz 26,366,631B；raw md5 `ba2d46fce4e733c37683552aee0f9e6e`，gz md5 `581106c6d86c6a751238a02017d2fc16`）＝含 `futex_stress/fix ALL_2_ROUNDS_PASS` 绿灯原始记录（#9 销账 primary evidence，SPEED-COW-REAP-FIX-REPORT「T1-v2 正式版」节之原始件）+ 82 个独有 POISON-HIT PA（与 POISON-HITS-full.txt 的 93 个 PA 仅 5 个重叠）。两件 `gzip -t` 校验通过。

## 2. commit 台账

### 2.1 docs(audit) 系（27 个，新→旧）

| commit | 主题 | 动的文件 |
|---|---|---|
| 8935ca56c | SOAK-STATS-TEMPLATE 轮次重名消歧（fix-Rx/fix2-Rx/CEN-Rx 前缀 + 表 1 按系列分表） | SOAK-STATS-TEMPLATE.md, CONSISTENCY-REVIEW.md, PARKGEN-REAP-ANALYSIS.md, VERIFICATION-INDEX.md |
| ae15da1a0 | 悬项两小项销账（450-490 出处定标 CEN 系列 + fix2_r05 sig 0B 澄清） | CONSISTENCY-REVIEW.md, PARKGEN-REAP-ANALYSIS.md, VERIFICATION-INDEX.md |
| 37641fe87 | ADDENDUM v4（fix2-R10/R11 残余签名、CowPageIndexOwner 改名、快照漂移标签、cow.rs:1151 快照注记） | NSPROXY-FIXTLB2-ADDENDUM.md |
| 5b6f3c94c | audit-erratum 落盘口径处置（署名消歧 + 就地勘误指路，不建独立文件） | NSPROXY-PANIC-FORENSICS.md, WAKESTATE-LAYOUT-AUDIT.md, PARKGEN-REAP-ANALYSIS.md |
| f45724b6b | VERIFICATION-INDEX 总索引创建（本文件：48 件清单/commit 台账/口径锚/悬项表） | VERIFICATION-INDEX.md |
| 9c53ae7b5 | SOAK-STATS-TEMPLATE 判定点统计口径模板 | SOAK-STATS-TEMPLATE.md |
| 89eaaddf3 | PROBE8-DESIGN entry 槽校验扩展设计 | PROBE8-DESIGN.md |
| cdb5a66db | t3_arm.sh 夹具 + RUNBOOK §6.1 核验注记 | RUNBOOK-IMPLEMENTATION.md, t3_arm.sh |
| 18962e580 | RUNBOOK §1.1 预检实测记录 | RUNBOOK-IMPLEMENTATION.md |
| dbf34fd71 | RUNBOOK 勘误（归档体积实测值，废 47MB） | RUNBOOK-IMPLEMENTATION.md |
| 463a3d8ea | CONSISTENCY-REVIEW §8.6 终判 13/13 闭环 + 三口径终检 | CONSISTENCY-REVIEW.md, PARKGEN-REAP-ANALYSIS.md |
| d834ccb68 | C 系残留勘误（C6 口径/双锚/行号/bin md5 标签） | NSPROXY-PANIC-FORENSICS.md, PARKGEN-REAP-ANALYSIS.md, WAKESTATE-LAYOUT-AUDIT.md |
| b8b833a35 | ADDENDUM cross-audit C1/C2/C4/C9 + fix2-R6 残留注记 | NSPROXY-FIXTLB2-ADDENDUM.md |
| 9bf4f63fb | CONSISTENCY-REVIEW §8 复审销账表 C1-C13 | CONSISTENCY-REVIEW.md |
| a5136d85a | RUNBOOK-IMPLEMENTATION 运行手册 | RUNBOOK-IMPLEMENTATION.md |
| aa0c69f99 | parkgen C 系勘误（hunk 18/md5 快照/storm_delta 统一） | PARKGEN-FIX-DRAFT.md, PARKGEN-REAP-ANALYSIS.md |
| d20e21b6d | FORENSICS 一致性勘误（R6 消歧/家族归一/极性/census/POISON md5） | NSPROXY-PANIC-FORENSICS.md |
| 7cd8308a2 | bgpids errata（行号/出处/双口径 T3 注记） | BGPIDS-FIX-BASH.patch, BGPIDS-UAF-ANALYSIS.md |
| 39f9802f3 | CONSISTENCY-REVIEW 创建（收案前跨文档一致性审查） | CONSISTENCY-REVIEW.md |
| 9b2b4fa47 | BGPIDS 修复草案三件套 + §9.5 A/B 方案 | BGPIDS-FIX-BASH.patch, BGPIDS-FIX-DRAFT.patch, BGPIDS-FIX-RLIMIT.patch, BGPIDS-UAF-ANALYSIS.md |
| 1bbb071bc | parkgen fix draft #3/#1/#4（未应用） | PARKGEN-FIX-DRAFT.md, PARKGEN-FIX-DRAFT.patch |
| 646e4aa43 | BGPIDS bash-on-musl T3 SIGSEGV 根因报告 | BGPIDS-UAF-ANALYSIS.md |
| 0833ccc06 | park_generation reap-loop 静态分析 | PARKGEN-REAP-ANALYSIS.md |
| 38d6ea1f0 | COW-RETIRE 退役链三写者静态定罪 | COW-RETIRE-SEMANTICS-AUDIT.md |
| e5105b9a2 | FORENSICS R6 崩溃链模型勘误 | NSPROXY-PANIC-FORENSICS.md |
| 42e2d09b0 | WAKESTATE DWARF 勘误（ThreadCore/NsProxy 偏移校准） | WAKESTATE-LAYOUT-AUDIT.md |
| c51fa47c7 | WAKESTATE-LAYOUT-AUDIT 创建 | WAKESTATE-LAYOUT-AUDIT.md |

### 2.2 相邻非 docs(audit) 锚（证据保全/checkpoint，供溯源）

| commit | 主题 | 性质 |
|---|---|---|
| 994b70cfd | fix-tlb2：探针/基线证据保全（baseline-12r 副本 + 105 文件 *.baseline.* 改名 + fix_r01-03 归档） | 证据保全 |
| 2e1c528dc | fix-tlb2 checkpoint：写者插桩三轮修正 + 补丁①② + NSPROXY §11 | WIP checkpoint |
| 179db0740 | 内核写帧腐蚀调查收口：COW 硬化+毒化哨兵+T3 定性+panic 立项 | 早期主线 |
| af569a46d / 2e6a148f1 / 9bd458c93 | 插桩复现 / 静态假说 / ASV 取证报告（含全量 ls --stat=af569a46d 铁证） | 早期主线 |
| 437c05511 / 823c8905f / f85357162 / 3a393ba08 | 启动速度线九件套 / 证据件首批 / 启动验证集成 / 慢启动根因 | 早期战役 |

## 3. 口径锚汇编（口径 → 权威出处）

| 口径 | 内容 | 权威出处（文档:节） |
|---|---|---|
| storm_delta 定义+极性 | 10 秒窗口 [PDDROP] 行数；洪水=快（42-74）、静默=慢（543-634）；450-490/6.5x 禁作判据（6.5x 已重算作废为定量，2026-12-21，SOAK-STATS-TEMPLATE.md §6.1） | PARKGEN-REAP-ANALYSIS.md §6；SOAK-STATS-TEMPLATE.md §6.1 |
| storm_delta 基线段锚值 | fix-R1..R7=74/48/66/612/556/543/617（逐轮核对值，phase-1 fix_r\* 系列）；全四序列逐轮实测+描述统计（median/IQR/带宽）见 SOAK-STATS-TEMPLATE.md §6.1 | NSPROXY-FIXTLB2-ADDENDUM.md §5.1 表；SOAK-STATS-TEMPLATE.md §6 转录锚 + §6.1 附表 |
| 系列前缀消歧（四系定稿） | fix-Rx（=SOAK-Rx/「soak A」，phase-1 fix_r\* 12 轮）/fix2-Rx（phase-2 fix2_r\*≤32 轮）/CEN-Rx（旧 census \*.baseline.\* ~13 轮）/soak_r\* 档（普查档带档名）；禁裸轮号（fix-R10=双零 vs fix2-R10=HIT 同名反义）；R6 必带前缀 | SOAK-STATS-TEMPLATE.md §0 纪律 3（8935ca56c 定稿）；CONSISTENCY-REVIEW.md C1 终判；NSPROXY-PANIC-FORENSICS.md §13-1 |
| PID 183378 | soak A 权威系列进程号；历史 183376（FORENSICS:285）带注记保留 | NSPROXY-FIXTLB2-ADDENDUM.md §1.1/§5.1；CONSISTENCY-REVIEW.md §8.6③（活口径零残留） |
| 双零判据 | panic=0 ∧ [IDXTREE]BAD=0，四列联读 | NSPROXY-FIXTLB2-ADDENDUM.md §8；SOAK-STATS-TEMPLATE.md §2.3 冻结 |
| HIT 率+CI | 轮级 HIT ⇔ panic≥1∨BAD≥1；95% Wilson score（z=1.96）；n<30 标「样本不足」不引 CI | SOAK-STATS-TEMPLATE.md §2.1 |
| fix2-R6 并入口径 | HIT 率不并入（族语义）/panic 如实并入/双零判非双零/BAD 不计（probe6 盲区） | SOAK-STATS-TEMPLATE.md §2.4 |
| 记破数字 | 「截至本段 phase-2 1 panic/6 轮」1/6 为时点引文如实保留，只增不改；滚动快照（22:25 终刷）：fix2 已完跑 16 轮、HIT 4 轮=fix2-R6/R10/R11/R15 | NSPROXY-FIXTLB2-ADDENDUM.md §5.5；SOAK-STATS-TEMPLATE.md §3 |
| 用户目标原文 | 「修复后 fork200+mixed 各 ≥10 轮压测应零 panic」 | NSPROXY-FIXTLB2-ADDENDUM.md §5.5 |
| T3 双口径互认 | 90/100（超时截断）≈ 99-100/100 ≈ 100/100×2 载荷，互认注记必带 | BGPIDS-UAF-ANALYSIS.md §1/§9.5；NSPROXY-FIXTLB2-ADDENDUM.md §5.4 |
| 五臂 T3 规格+夹具 | A/B/B'/C/D 每臂 3 轮+断言+预期（99-100/0/0/0/0） | BGPIDS-UAF-ANALYSIS.md §9.5；t3_arm.sh（核验注记 RUNBOOK-IMPLEMENTATION.md §6.1） |
| 归档命名纪律 | fix2_rNN_* 防覆盖；证据 .sig 配对 | RUNBOOK-IMPLEMENTATION.md 归档节；SOAK-STATS-TEMPLATE.md §5 |
| 探针语义警示 | 无 #PF ≠ 无 corruption，须查 [IDXTREE]BAD/panic warn | NSPROXY-FIXTLB2-ADDENDUM.md §8 |
| [PUBCH] 误报方法论 | 崩溃寄存器链≠运行时不变量；DWARF 现值为准（bin md5 快照标签） | NSPROXY-PANIC-FORENSICS.md §11.5 |
| 归档/results 日志时戳口径 | 日志内时戳=云机 UTC 时钟，+8h=Asia/Shanghai（2026-12-21 终刷以 ps/文件 mtime 对照核实）；跨文引用时间须注明时钟 | /tmp/soak_fix_results.log 与本地 CST 对照（终刷核） |
| rootfs 重建口径 | rootfs.sh 在 build/rootfs/，starryos-bash 源码已含修复，重建即入 rootfs | INTEGRATE2-REPORT.md（RUNBOOK-IMPLEMENTATION.md §5 引） |
| POISON-HITS 独有 PA 四型分类 | 82 独有 PA（92 条）五画像全落「帧复用跨域写穿」统一体、无新 bug 族；用户态内容型（写穿直接图像）+val=0x1（NsProxy Arc=0x1 同型）=候选① 硬旁证——**旁证级（机制相容），非写点定罪**（C4） | NSPROXY-PANIC-FORENSICS.md §14 |

## 4. 悬项表（2026-12-21 22:25 终刷：按现状重排，已销账项移入 §4.2）

### 4.1 未决悬项（现行 4 项）

| # | 悬项 | 现状（快照 2026-12-21 22:25） | 待谁 | 待什么条件 | 出处 |
|---|---|---|---|---|---|
| 4 | soak phase-2 收尾 | **进行中（终刷快照仍在跑：soak_fix.py+qemu 在线）**：fix2 序列 16 轮完跑、fix2-R17 在跑（log 末笔 14:21:25 ROUND 17 start，时戳=云机 UTC）；**HIT 4 轮：fix2-R6/R10/R11/R15**——fix2-R15（fork200，log 14:04:57 panic=True，=22:04 CST）为 ADDENDUM :119「3 panic/13 轮」记破段之后新增 HIT，待 fix-tlb2 滚动记破；判定表未出 | fix-tlb2 | 32 轮跑满 + SOAK-STATS-TEMPLATE 填数 + ADDENDUM §5.2 回填 + 三分支判定出口 | NSPROXY-FIXTLB2-ADDENDUM.md §5.5；SOAK-STATS-TEMPLATE.md §4 |
| 6 | probe8 落地 | 纯设计已入库（89eaaddf3），零代码；fix-tlb2 工作树 page_index.rs WIP 未提交（CowPageIndexOwner 改名等，37641fe87 手记），落地须 rebase 其 WIP | fix-tlb2 | WIP 收敛后实现 I1-I6 + fix3_* 验证 | PROBE8-DESIGN.md §6 |
| 7 | RUNBOOK 实施 | 手册+夹具就绪，待判定点 | 发布线（执行方） | 判定分支 A（双零 10/10×2 载荷）成立 | RUNBOOK-IMPLEMENTATION.md |
| 8 | fork200 显式 RESULT 行 | run_one fork200 分支仍无显式 RESULT= 行（ADDENDUM :105 维持「待 soak 判定后补跑回填」） | fix-tlb2 | soak 判定后补跑回填（不进统计口径） | NSPROXY-FIXTLB2-ADDENDUM.md §5.3 |

### 4.2 已销账/已处置（2026-12-21 audit-erratum 销账段）

| 原# | 悬项 | 销账结论 | 销账依据 |
|---|---|---|---|
| 2 | 450-490 出处定标 | **已销账**：= CEN 系列（旧 census ~13 轮，03:43 构建）实测区间（/tmp/soak_fix_results.baseline.log CEN-R1..R13，03:45:34–06:07:37，storm_delta 444–491，CEN-R2=456）；非 soak B 污染（456 系 CEN-R2 @03:56:54，早于 soak B 起点 08:17:49 逾 4 小时）；跨序列对比禁作判据维持 | CONSISTENCY-REVIEW §8.6.5① |
| 5 | C1 残留裸 R6 2 处 | **已销账（37641fe87 ADDENDUM v4 补前缀）**：:14→「fix2-R6/R10/R11 残余单」、:134（原 :133）→「SOAK-R5/R6 定案的 Node left/right 槽 corruption」；:92 轮次对引用（R5/R6，33%）按 C1 终判属轮次语义保留正当 | CONSISTENCY-REVIEW C1 终判；37641fe87 |
| 10 | fix2_r05_fork200.log.sig 0B 空档 | **已销账**：0B=该轮 clean 零签名（soak.py/soak_fix.py:79 同一口径 grep 零匹配；fix2-R5 11:39:06–11:55:05 timeout 完跑、panic=False、ARCHIVE 正常）；0B/146B 二值与 24 档各轮 panic 标志一一对应；不可补亦无需补（补签=伪造），语义澄清销账、不标作废 | CONSISTENCY-REVIEW §8.6.5② |
| 11 | audit-erratum.md 落盘去向 | **已处置**：无独立 erratum 文件，勘误就地落档；「audit-erratum」系勘误人署名、非文件指针，7 处署名消歧/指向已改（FORENSICS:291/302/326、WAKESTATE:5/132、PARKGEN-REAP:158-160） | CONSISTENCY-REVIEW.md §8.6.4 |
| 9 | futex_stress FSCOMP_FAIL 未重推 | **已销账（2026-12-21 audit-erratum 查证）**：性质=测试管线测量噪声+脚本判定口径问题，**非真实功能缺陷**。FSCOMP_FAIL 系 /tmp/regress_run.sh:26 的 in-guest 用户态测试程序编译失败标记（`cc … /tmp/fs.c && echo FSCOMP_OK || echo FSCOMP_FAIL`），REGR_futex_exit=127=「/tmp/fs 未产出」自洽，与内核无关；二因并存均属测试管线：①串口 heredoc 推送失真（push() 经 /tmp/serial_in 粘源码、无回读校验，fix-tlb2 当时归因）；②当版源码 `#include <linux/futex.h>` 而 guest 无 linux-headers（futex_stress_diag.c 头注「去掉 linux/futex.h 依赖（guest 无 linux-headers），常量内联」）。事件原始串口日志已不可考（/tmp/serial_out.log 17 万行现为 soak 会话日志，无 FSCOMP/REGR_ 残留），旧测试桩无需亦不可补重推。**其本应覆盖的 futex 回归面已被更强证据覆盖**：futex-dig 对照实验收口（内核 futex/wake 无丢唤醒、与 patch2 无关，3/3 红=测试桩 end-of-stream 缺陷，签名恒 WAIT_TIMEOUT f0=f1=400000）；T1-v2 正式版（fsfix 语义，verify-artifacts/futex_stress.c md5 7003658a）在 patch2-1 内核 7dda34bf 2 轮×200000 全绿（ALL_2_ROUNDS_PASS，40 万次唤醒零丢唤醒） | /tmp/regress_run.sh:26；NSPROXY-FIXTLB2-ADDENDUM.md :31/:106/§9 遗留 3；SPEED-COW-REAP-FIX-REPORT.md「T1-v2 正式版」节（5a139e523 收官） |
| 3 | POISON-FORK200-PANIC-FULL.txt 去向 | **已销账（2026-12-21 audit-erratum 全链条查证）**：①去向终局=从未入 git（`git log --all -- '*POISON*'` 仅 PANIC.txt+POISON-HITS-full.txt 于 179db0740 添加，无任何删除记录）；无备份/副本/转录（全仓 grep 仅勘误注记自身提及；REPRO-RESULTS.md 不存在）；「谁清理」不可考（bash_history 与全部脚本零痕迹）——维持 C8 终判按证据保全口径接受。②内容损失评估：FULL.txt 字节级原件丢失；**但 poison-1 run 全量串口原件仍在 `/tmp/serial_out.poison-1.log`（25,725,908B，Dec 20 08:30 serial_bridge.py 产，含 `=== serial closed ===` 尾标）**，PANIC.txt 摘录逐行可对（[636.462133…] 在其 :211040），全 log 仅 1 个 ARCEOS_PANIC=VA:0x10 pseudofs 场景——若 FULL.txt 系该 run 完整转录（主位假说）可无损重建。次位假说=C8「未入库的另一份证据」（FORENSICS §1 声明 md5 8a2d8fba 之载体）：若是，损失面=NsProxy drop_slow 全量 TrapFrame——**SPEED-COW-REAP-FIX-REPORT:48 引「TrapFrame 全量在 POISON-FORK200-PANIC.txt」系引用错位**（该文件=VA:0x10 pseudofs 场景、零 NsProxy 痕迹；serial_out.poison-1.log/old.log 亦零命中），NsProxy 现场关键内容已转录于报告 :47-48（签名行+rax=0x1/rcx=0x80000001/rbx=0xffff80006ab2aec0/rip=0xffffffff80765661+解引用路径解读）与 SPEED-NSPROXY-PANIC.md §1 表①，仅全量 TrapFrame 块无处可寻。净损失=FULL.txt 字节级原件（真身未定）；已入库证据零损失（PANIC.txt 943f0499/HITS-full.txt 完好）。⚠️ 转办：SPEED-COW-REAP-FIX-REPORT:48 引用错位应勘误（超出本单文件权限，交 lead/fix-tlb2） | CONSISTENCY-REVIEW C8/R8 终判；git log --all 取证；/tmp/serial_out.poison-1.log 对读；SPEED-COW-REAP-FIX-REPORT.md:47-48 |
| 12 | ADDENDUM 基线 HIT 分母 2/6 vs 2/7 并存 | **已销账（7c502b979 ADDENDUM v5 改齐，audit-erratum 只读核实现文）**：:14 现文已改「基线 fix 前 **2/7** HIT——fix-R1..R7 七轮 2 HIT，与 :92『2/7（33%）』同口径；旧『2/6』系笔误已改齐」；分母统一 2/7=fix-R1..R7 七轮 2 HIT（33% 轮级命中），:14/:92 双口径消除，C7 同类问题收口 | 7c502b979（NSPROXY-FIXTLB2-ADDENDUM.md v5）；NSPROXY-FIXTLB2-ADDENDUM.md :14/:92 现文核对 |
| 1 | 6.5x 重算 | **已销账（2026-12-21 audit-erratum 只读重算）**：旧对比=「探针构建 42-74 vs 基线 450-490」（FORENSICS §11.5，旧极性「低值=慢」）；出处全定标：42-74↔fix 洪水段 fix-R1..R3 实测 48-74（「42」端点无归档读数）、450-490↔CEN-R1..R13 实测 444-491、543-634↔fix 静默段 fix-R4..R12 实测 min-max。重算=**跨序列事件率比值 ≈7.2x**（CEN 中位 475 ÷ fix 洪水段中位 66；旧 6.5x 为端点约数）→ 按定稿口径（跨序列禁作判据）**定量结论作废**；旧极性勘误后方向反转（42-74=快），「探针构建 6.5x 减速」归因一并作废；保留为方向性线索（收割不及时+idle 自旋放大=storm_delta 翻转旁证，PARKGEN §4 同向）。同序列内合法比（参照）：fix 静默/洪水段中位比 588/66≈8.9x。剩余不可算（如实标注，不阻塞销账）：「42」端点出处不明；「探针构建 vs 基线构建」成对对照序列缺档（须新实验）。全序列逐轮实测+描述统计见 SOAK-STATS-TEMPLATE.md §6.1 | SOAK-STATS-TEMPLATE.md §6.1 附表 A/B/C（本次重提取）；NSPROXY-PANIC-FORENSICS.md §11.5/§13-C5；PARKGEN-REAP-ANALYSIS.md §6；CONSISTENCY-REVIEW C5 |
