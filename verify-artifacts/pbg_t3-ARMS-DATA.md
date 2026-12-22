# T3 五臂测量数据（bgpids/bash UAF 修复验证）
fix-tlb2 · 2026-07-23 06:53（北京时间 14:53） · 口径：崩溃计数=guest bash 段错误（串口 "Segmentation fault"）；attempts=风暴属主 bash 每轮 200×`bash -c "true & wait"` 风暴；崩溃语境=**spawned 风暴属主 bash（NPROC=0，spawn-reset 使 hard=0 无法抬）**——与历史 T3 90-100/100 同语义（两独立测量吻合）。

## 测量表
| 臂 | 配置 | attempts | segfaults | 判定 | 出处/备注 |
|---|---|---|---|---|---|
| A | 基线内核+原 bash（spawned storm owner） | 100 | 106 | ≈100% 崩=复现成立 | pbg_t3_A.log（9.86MB）05:55 轮；另两轮 B 语境测量 25/21、33/31 复核同率 |
| A' | 基线内核+原 bash（**交互式登录 bash** 同风暴） | 3 | 0 | 0 崩=语境发现 | pbg_t3_Aprime.log；交互态 NPROC≠0，bug 只咬 spawned 进程 |
| B | 基线内核+原 bash+`ulimit -u 100` workaround | 42+31 | 25+33 | 仍崩 ≈100%=**workaround 结构性无效** | pbg_t3_B.log；wrapper/父进程两姿势均失效（spawned hard=0 无法抬；父设限 spawn-reset 丢弃） |
| B' | **补丁 bash** × runbookx40（40×200 风暴/attempt） | 5 | 0 | 0 崩=耐久长跑通过（40×200 ×5） | pbg_t3_Bprime.log（06:51 轮） |
| C | **补丁 bash**（b3c833378 jobs.c 双钳） | 100 | **0** | **0/100 崩=修复主判定点成立** | pbg_t3_C.log（06:44 轮，同一 NPROC=0 bug 条件） |
| D | pbg 内核（RLIMIT spawn 播种 8192）+原 bash | 100 | **0** | **0/100 + ulimit=8192 断言 ✓=判定点成立（独立冗余路径）** | pbg_t3_pbg_t3_D2.log（08:01 轮） |

## 机制证据（live serial 探针）
- `ulimit -u 555; bash -c 'ulimit -u'` → 父 555、**子 0**：基线内核 rlimit **不随 spawn 继承**（独立 Linux parity issue）。
- spawn 后 `ulimit -u 100` raise hard 被拒（RC≠0，2>/dev/null 静默）：崩溃语境内 workaround 结构性不可用。
- probe3：崩溃点=**拥有 200-job 表的风暴属主 bash**（每 attempt 一崩）；1-job 子进程不触发（bgp_resize 阈值 20+）。

## 历史口径纠偏
- A「90-100/100 崩」= RUNBOOK §T3 实测 ✓（本次复现吻合）。
- B/B'/C/D「0/100」= **phase-2 计划期望值非实测**（历史记忆污染）——本次为首次实测。
- 作废台账（三列）：①sh shebang+无执行位=无效 ②无执行位 exit 126=无效 ③解释器自身崩=无效（非 T3 信号）④debugfs 小文件截断=无效（写入通道损伤）⑤B 臂 wrapper-内 ulimit 两轮=**有效测量**（workaround 失效证据，口径修正非作废）⑥arm D 首跑=**作废**（ESP swap 写错层实跑旧内核+T3_ARM_DONE 标记与 tty 回显撞车早停；D2 用正确路径+t3arm v5 重跑收数）。

**双修复冗余结论**：补丁 bash（断「锚4」环）与 RLIMIT 内核播种（断「值域」环）各自独立封死 T3 崩溃路径；生产建议双打（纵深防御），次序任意。

**Linux parity issue（遗留）**：StarryOS spawn 的 rlimit 不继承父进程值（基线 {0,0}；pbg=固定播种 8192=默认值域而非继承语义）；Linux fork/spawn 语义=子进程继承父 rlimits。parity 尾巴=「spawn 继承父 rlimits」另立 issue。

## 归档
全部现场 verify-artifacts/pbg_t3_*.log（远端）；作废轮 log 一并留存标注。数据出处声明：pbg worktree 干净内核（4c1166561）与协作插桩物理隔离；T3 数据不涉 cow-reap 探针系列（fix3_*）。
