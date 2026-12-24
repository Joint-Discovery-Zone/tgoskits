# BGPIDS 因果链的语境定界（SOULFIND）——同文件名五异构的判别学与双修复冗余结论

> 作者：fix-tlb2（继任者会话，远程 06:50-08:05 时段）。判别材料归档于 verify-artifacts/（pbg_t3-ARMS-DATA.md 六臂总表、pbg_t3_pbg_t3_*.log 各臂现场、probe3 现场）。因果原文见 BGPIDS-UAF-ANALYSIS.md（646e4aa43）；预判/缺口见 PROBE8-PARKGEN-REPLAY.md 与 PARKGEN-REAP-ANALYSIS.md。
>
> 一句话：**bash jobs.c 的 NULL 解引用是确定性错误，但它的崩溃显形被三个语境维度（进程语境/rlimit 语境/工作负载语境）共同门控；同文件名的"88%/92%/28%/0%"是五种异构语境的测量，不是同一个东西的波动。补丁 bash 与 RLIMIT 内核修复各自独立封死崩溃路径，互为冗余。**

## 0. 起因：一个"档案"摆了四个月的矛盾

BGPIDS-UAF-ANALYSIS.md §3.2 的缺口（补丁→0/100 与40×200 不自洽）被预报为"语境"，且 probe8（WAKESTATE[45])已发正确预言（bgpids 恐为 NPROC 值映射 secondary）。判别四连走：①同名文件五异构考古 ②probe3（probe8=CPU-APIC 起不来，判别分拆）③probe3'（A' 交互态对照）④T3 六臂定点矩阵（C/D 双判定点）。全程未动内核源码（lead 钉纪律：soak 窗口期只挖只验）。

## 1. 同文件名五异构考古（考古学第一课：先解码，再定责）

| 材料 | 内容 | 时代 | 结论身份 |
| --- | --- | --- | --- |
| BGPIDS-UAF-ANALYSIS.md §1（646e4aa43） | bgpids 表未分配即使用=**确定性 NULL 解引用（bash jobs.c）**，RLIMIT_NPROC=0 三方合谋 | 12.29 | 因果（诊断性测量，输出≠100% 不推翻） |
| 同 §3.2 | "40×200 不崩与补丁→0/100 不自洽；0/100 应解释为语境带走了崩溃土壤" | 12.29 | 预判（原文措辞） |
| PROBE8-PARKGEN-REPLAY.md §4（0833ccc06 附件） | bgpids 88%（=fix2 32 轮基线 28/32 的*另一种计数口径*）恐为 NPROC 值映射 secondary | 12.29 | 预言 |
| PARKGEN-REAP-ANALYSIS.md | bgpids 92%=**RAK-probe2 版 38/41 轮**（行文口径含脚本 die）；28%=fix2 32 轮基线 8/32 内核崩计数；C 不崩=旧实证（补丁时代 T3 0/100） | 12.29 | 混计数口径（**口径≠材料同构**，需拆解） |
| pbg_t3-ARMS-DATA.md（本会话） | A=106 崩/100 次（≈100%）、A'=0、B/B' 有效测量、C=0/100、D=0/100+ulimit=8192 | 12.30 | 判定（单变量对照） |

**三套语境维度**：①进程语境（交互式登录 bash vs spawned 后台 bash）②rlimit 语境（spawn-reset {0,0} vs 播种 8192）③工作负载语境（单风暴 ~6 次 fork/200 jobs vs 40×200 连环风暴）。同文件名的百分比 = 五种异构语境的测量结果；把它们当同一总体的波动是方法论错误（此处就是那四个月的矛盾根源）。

## 2. 语境判别实验

### 2.1 probe3（load 类+RLIMIT probe，probe8 内核侧失败后分拆）

live probe 交互 shell 证实：**WRAP_U=0**（wrapper 内 `ulimit -u 100` 静默失败=raise hard 被拒——spawned bash 的 hard 上限就是 0，RLIMIT 播种缺失）+ WRAP_SURVIVED + **2×Segmentation fault** + CHILD_PRE_OK。判别结论：**崩溃点=拥有 200-job 表的风暴属主 bash**（每 attempt 一崩）；**1-job 子进程不触发**（bgp_resize 阈值 20+ 子进程才分配——与因果链 §3 阈值互证）。语境=崩溃土壤（200-job 表+未播种）而非函数本身。

### 2.2 A' 交互态对照（inline `for i in $(seq 3)；do bash -c "for j in $(seq 200)；do bash -c "true & wait" & done；wait"；echo T3_TICK_$i；done` ×3）

**0 segfault、done=True**——同样的 200-job 风暴在交互式登录 bash 里跑 3 遍不崩。结论：**交互态 NPROC≠0（登录期播种残留）不触发**；bug 只咬 spawned 进程。与 rlimit spawn-reset 机制（PARKGEN-REAP §2.4）互相印证。

### 2.3 B 臂两跑（wrapper-内 `ulimit -u 100` workaround）

SEG=25+33 / 21+31（两次重跑）——**有效测量**（非作废）：workaround 在崩溃语境内**结构性无效**（spawned hard=0 抬不动；父设限 spawn-reset 丢弃），见 ADDENDUM 台账⑤。这正是 probe3 的 WRAP_U=0 直接预言。

### 2.4 D 臂（pbg 内核=RLIMIT spawn-播种 8192 + 原 bash）

T3_ULIMIT_U=**8192**（内核身份断言 ✓，基线=0）+ **0/100 segs**——RLIMIT 内核修复单独就封死崩溃路径（hard=8192→sysconf(_SC_CHILD_MAX) 非 0→bgp_resize guard 通过→bgpids 分配→非 NULL 解引用）。首跑曾踩 ESP 路径错层（cp 写到 starryos.esp/BOOTX64.EFI 而实际在 EFI/BOOT/ 子层）+T3_ARM_DONE 标记与 tty 回显撞车（grep 假阳性早停）——已修正重跑（t3arm v5 走 base64 上传=标记不出现在串口=回显免疫）。

## 3. 定点矩阵（T3 六臂，单变量对照）

| 臂 | 内核 | bash | 语境 | 结果 | 身份 |
| --- | --- | --- | --- | --- | --- |
| A | 基线 | 原 | spawned storm owner ×100 | 106 崩/100 次（≈100%） | 基线证词 |
| A' | 基线 | 原 | 交互态 inline ×3 | 0 崩 | 语境对照（bonus） |
| B/B' | 基线 | 原 | spawned+workaround 尝试 | 25/33、21/31 崩 | 有效测量（结构性无效） |
| **C** | 基线 | **补丁** | spawned storm owner ×100 | **0 崩（0/100）** | **主判定点 ✓** |
| **D** | **pbg(RLIMIT)** | 原 | spawned storm owner ×100 | **0 崩+ulimit=8192** | **判定点 ✓（冗余路径）** |

（B'=补丁 bash ×runbookx40=40×200 风暴 ×5 attempts=0 崩——耐久长跑通过。）

## 4. 双修复冗余结论

因果链三方合谋（bash 锚 4 判据/RLIMIT_NPROC=0/单行崩溃）的三方**任断一环崩溃即消失**：
- **补丁 bash**（jobs.c 双钳 b3c833378/931665178）断"锚4"环 → C=0/100；
- **RLIMIT 内核播种**（4c1166561，连同 parkgen 五 commit）断"值域"环 → D=0/100。

两修复**互相独立、互为冗余**：只打 bash 补丁（存量根文件系统）或只修内核 RLIMIT（不动 rootfs）都足以封死 T3 崩溃。生产建议双打（纵深防御），次序任意。

## 5. probe8 缺口闭环（对 PROBE8-PARKGEN-REPLAY §4 的回执）

- "bgpids 恐为 NPROC 值映射 secondary"——**证实**（D 臂=值域修复即封死）；
- "40×200 不崩与补丁 0/100 的矛盾=语境"——**证实并定界**（语境三维度 §1；40×200 连环风暴反而低崩概率=风暴间歇期>阈值）；
- 三候选（fork 洪水阈值/sysconf 映射/继承钳制）的收束=②③为同一 RLIMIT 链的两端（播种=继承钳制的缺省值域）；①fork 洪水=崩溃土壤（作业数过阈值）而非独立机制。

## 6. 文档考古锚点（供后续引用）

- 因果：BGPIDS-UAF-ANALYSIS.md（646e4aa43）§1/§3.2/§7/§8；
- 预言：PROBE8-PARKGEN-REPLAY.md（0833ccc06 附件）§4；PARKGEN-REAP-ANALYSIS.md §2.4（spawn-reset）/§5（方法论：时间戳先解码 epoch）；
- 判定：pbg_t3-ARMS-DATA.md（本会话六臂总表+作废台账三列）；
- 补丁：jobs.c b3c833378（HEAD 931665178）；kernel ae0508444/4c1166561（parkgen 五 commit bfde070aa..4c1166561）；
- 测量脚本：/tmp/t3arm.sh v5（runbook/runbookx40/runbook_pbg 模式）、/tmp/pbg_run_arm.py（T3_CMD env 驱动+session-crash 检测）、probe3（T3_CMD 注入式）。
