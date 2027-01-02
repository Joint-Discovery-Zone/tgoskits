# POISON1-45H-HARVEST — poison-1（毒帧回收哨兵内核）45h 收割报告

- 执行：storm-reap（静态分析员，受 lead 收编令 m00274 / 授权 m00293）；收割归档 + 清树时间 2026-12-22T05:30Z。
- 本文时间戳统一 **UTC**（主机 TZ=Etc/UTC；Asia/Shanghai 本地=UTC+8）。±8h 混用曾导致「53h」误读，见 §5 教训①。
- 禁碰红线遵守：`rootfs-dsh-live.img` 未动；fix-tlb2 线进程（226536/226552/oneshot_r33*）未动；`verify-artifacts/fix_r*`/`soak_r*`/`NSPROXY-FIXTLB2-ADDENDUM.md` 未动；内核源码零改动。

---

## 0. TL;DR

1. **「45h poison-1」真相**：脚本树（speed-run.sh poison-1，PID 157473）存活 **45h33m20s**（12-20 07:57:08Z → 12-22 05:30:28Z 被清），但 guest 会话只有 **29m14s**（桥附着 08:01:34Z → `=== serial closed ===` 08:30:48Z），guest 实活约 **636s** 后死于 panic-A。所谓 45h 是「编排器在 [5/6] 卡死后空挂」——**没有 45h 的 soak 数据**，只有 29 分钟的死亡会话 + 45.5h 的静默悬挂。
2. **毒帧回收最终结论（两层）**：
   - **机制层：毒化哨兵有效，抓到活体 UAF 物证。** 三个会话合计 **221 次 POISON-HIT**（poison-1=100、old 风暴会话=92、fix-tlb2 R33r=29）：被 `poison_free_frame` 投毒的**释放帧**在 free→realloc 间隙被外部覆写，alloc 侧检查点（starry `mm::aspace::backend:292` / axmm `alloc:198` 双侧各 50 条）发现 canary 被打穿。clobber 画像（poison-1 100 条）：首 8B 值 = 全零 59×、size 字段 0x3000/0x2000 共 20×、内核指针 6×（0xffffffff8001efdf、0xffff80006d570600 等）；`first_clobber_off=0x0` 占 94%；canary 存活 61/496–489/496（部分跨度覆写）。命中窗口三会话一致落在**早期 churn 段**（poison-1 10.6–244.2s、old 7.2–343.9s、R33r 6.5–8.5s），panic 在其后 636s。
   - **实验层：poison-1 启动跑分 failed-to-read**——token/READY 从未出现（DSH 起到 NODEPID/POLLERS 但读数被卡死吞掉），**不能用于速度结论**。
3. **53h/45h 卡死机制（实锤）**：guest panic 后 QEMU 至 08:30:48Z 退出 → serial_bridge.py 见 socket EOF 写「=== serial closed ===」后退出 → `/tmp/serial_in` FIFO 失去读者 → `dsh-start-coldhot.sh:331` 的 `guest() { echo "$1" > /tmp/serial_in; sleep 2; }` **无超时地永久阻塞在 FIFO 写端**（kill 前实测 `wchan=wait_for_partner`）→ [5/6] token 轮询永不前进、:380「WARNING: no token within 12 min」永不触发。
4. 数据台账见 §2；两条方法论教训见 §5；收编/交接记录见 §6。

---

## 1. 实验语义

- **poison-1 = 毒帧回收哨兵内核的启动速度跑分**：`speed-run.sh poison-1` → `dsh-start-coldhot.sh`（build → 启 QEMU → guest 起 DSH → 轮询 token URL，度量 spawn→HTTP listen）。
- **毒帧回收** = cow-reap 的 `poison_free_frame` 投毒哨兵：`os/StarryOS/kernel/src/mm/aspace/backend/mod.rs:256-299`「毒化哨兵：poison_free_frame（dealloc 前写 canary 0xDEAD_BEEF_CAFE_F00D）」+ `:312/318/326` alloc_frame 检查点（no-2MB 修正只按 PAGE_SIZE 粒度投毒）；axmm 侧 `os/arceos/modules/axmm/src/backend/alloc.rs:162-226`（默认关闭）。语义出处 SPEED-COW-REAP-FIX-REPORT.md:28。帧级计数口径：4096B 帧 / 8B canary = 512 槽，报告计数器口径 496（扣头部）。
- 构建：`/tmp/poison-build.log` BUILD_EXIT=0（ax-mm/ax-runtime/starry-kernel/starryos 重编），bin md5 **77ef62a4cec597478b809407f3686094**（=ts.log 记录同值）。同一构建族在 SPEED-COW-REAP-FIX-REPORT.md:52 有记录：「runA-panic 轮（哨兵内核 77ef62a4，fork200 200×200）：t≈636s panic 复现，另有一例同族 panic（rip=0xffffffff806ee0b4…）」。
- 已知毒化缺口（解释 canary 部分存活与命中限早期）：SPEED-NSPROXY-PANIC.md:55-58「#2 高 dealloc_frame 部分毒化+自曝跨域别名（mod.rs:333 注释自曝 poisoning the whole align span…511 页无哨兵）」。

## 2. 数据台账（收割归档，全部 UTC）

| 文件（verify-artifacts/；gz/log 副本**不入 git**，随 ⑤ 约定） | 大小 | sha256（内容） | 覆盖区间 | 事件计数 |
|---|---|---|---|---|
| serial_out.poison-1.log.gz（audit-erratum 12-21 15:05:11Z 抢救转存，VERIFICATION-INDEX.md:65） | 1,797,891B gz（解压 25,725,908B） | abdada3929dff19eb2efa9d4c7a9abc1281d70bffc6e42524de15ebc9de92cb9（gzip -t OK + 与 /tmp 原件 MATCH） | guest uptime 9.85s→会话结束；12-20 08:01:34Z 桥附着→08:30:48Z closed | NSCTOR=0 PDDROP=0 NSDROP=0（无探针行）；panic=3 行（1 起）；**POISON-HIT=100**；fork200 文本 20,588；token= 轮询回显 34；READY_STAMPED=0 |
| serial_out.old.log.gz（audit-erratum 12-21 15:05:52Z 抢救转存） | 26,366,631B gz（解压 426,987,533B） | 2a495a0d44756bcebc77dd35b5b686b26174fe101f02dc7ad5713078b632a0ab（同上已验） | uptime 6.34→17,202.93s（4.78h）；12-20 09:00:11Z→13:55:15Z | NSCTOR=0 PDDROP=0；panic=0；**POISON-HIT=92（窗口 7.2–343.9s）**；fork200=38,037；idletelemetry=159；WTRACE=0 |
| serial_out.r33r-20261222.log.gz（本次新转存） | 1,570,407B gz（源 16,215,434B） | gz=dc659e88398965280eea917aec50071b17cee2bd0cbbbc0636ce2ddfca245fef；源快照=6bd53e6e803ea51511f6146adfceceaed676ee4119a43d3af1a4810f25c5cf9c（截取 2026-12-22T05:30:14Z） | uptime 5.36→469.09s；12-22 04:48:08Z→04:55:53Z | NSCTOR=69,242 PDDROP=34,614；panic=0；**POISON-HIT=29（窗口 6.5–8.5s）**（fix-tlb2 R33r 会话） |
| speed-poison-1.ts.log（本次新归档） | 5,753B | 31357e5935ea698fd8c71499ea5dad0c65046b1bbed45d92131805faad05a047 | RUN_START 1797753429.845=12-20 07:57:09Z，末行 08:01:56Z | 逐行 epoch 时间戳 |
| poison-build.log（本次新归档） | 3,592B | a74b563610c380d83a7e8019f2b0df414277454e2080ad6d52052cb6d08a25e5 | 12-20 07:57:30Z–07:57:42Z | BUILD_EXIT=0 |
| POISON-HITS-full.txt（12-20 08:30 既有证据，与 serial 存档同刻产生，作者未署名） | 16,939B | —（原样引用，未改动） | poison-1 会话 uptime 10.61→244.16s | **100/100 完整提取**（=gz 内计数）；双源 backend:292 / alloc:198 各 50 条 |
| POISON-FORK200-PANIC.txt（同上既有） | 5,775B | —（原样引用） | uptime 636.46s→panic→serial closed | panic-A 全快照（TrapFrame+双回溯） |

**panic 事件数汇总**：poison-1 会话 1 起（panic-A）；old 会话 0 起；R33r 会话 0 起。
**风暴轮次**：poison-1/old 构建无 [NSCTOR]/[PDDROP] 探针行，无法按事件计轮次；仅文本计数（fork200 行数）。

### 2.1 panic 详情（serial_out.poison-1.log:211049；POISON-FORK200-PANIC.txt 全文）

- 前一行（uptime **636.476s**）：`Send signal SIGCHLD to process 4838`（多线程/PID 池 churn 中）；
- `ARCEOS_PANIC_EMERGENCY` / `panicked at components/axcpu/src/arch/x86_64/trap.rs:107:5:` / **`Unhandled #PF @ 0xffffffff806ee0b4, fault_vaddr=VA:0x10, error_code=0x0 (PageFaultFlags(READ))`**；
- TrapFrame：vector=0xe（#PF），rax=0xffff80004753a2c0、rdx=0xffff800042e5d110、rbx=0xffffffff809d7938、r8=0x490、r12=0x2、r14=0x1、rsp=0xffff80007d3487d0；
- 回溯（**符号化不可靠，仅弱旁证**：含 `core::fmt::float::float_to_decimal_common_exact` 等幻影帧，栈深被腐败污染）；稳定重复出现的尾部帧：`entry::init_candidates`（entry.rs:29）、`CpuLocal::scheduler_work_due_from_rq_observation`、`RootDomain::deliver_fair_nohz_balance`（调度域）、`sys_tgkill`（syscall/signal.rs:387）、`sys_shmctl`（syscall/ipc/shm.rs:178）、`guard::assert_boot_preemption_held`（axruntime/src/guard/mod.rs:14）；
- 判读：panic-A 同签名（VA:0x10 = nsproxy 腐败域，NSPROXY-FIXTLB2-ADDENDUM.md §0.2）；rip 与 SPEED-COW-REAP-FIX-REPORT.md:52「另一例同族 panic（rip=0xffffffff806ee0b4）」精确一致。poison-1 与 runA-panic 两轮同为哨兵内核 77ef62a4、同在 t≈636s 附近击穿——击穿点对负载阶段敏感、非随机散布。

### 2.2 poison-1 会话 DSH 进度（grep -c）

`PREP_DONE=2 PRELAUNCH_TS=2 DSH_LAUNCHED=2 NODEPID=1 POLLERS_STARTED=2 token==34 READY_STAMPED=0 fork200=20588 bin.js=3 PROBE_RESULT=6`

即：guest 构建/DSH 启动走到 NODEPID+POLLERS，但 **token 从未出现**（[5/6] 轮询 34 次回显全空）；同时 fork200 负载在跑（uptime 313s 样本：`Task(98784247991, "fork200") exit with code: 0` + SIGPROF 打点，NODE_OPTIONS=--cpu-prof）。**启动速度主指标（spawn→listen/token）无读数**。

### 2.3 POISON-HIT 统计（毒帧回收判读核心）

- poison-1 100 条（POISON-HITS-full.txt 全文）：双检查点源 `starry_kernel::mm::aspace::backend:292`（mod.rs:292）与 `ax_mm::backend::alloc:198`（axmm alloc.rs:198）各 50 条；**计数序号重复交错（#5–#9 各 2 次），不是全局唯一流水号**。
- 首 8B clobber 值分布：`0x0`×59（清零类写）、`0x3000`×14 + `0x2000`×6（**size 字段形态**：12KB/8KB）、`0xfffffffc7fffffff`×6（掩码形态）、`0xffffffff8001efdf`×3 + `0xffff80006d570600`/`0xffff80006bf40200`/`0xffff8000000012f7` 各 1（内核/线性映射指针）。
- `first_clobber_off`：0x0×94、0x80×2、0x380×2、0x180×1、0x140×1——**94% 从帧首起覆写**（元数据/链表写特征，而非用户数据尾部）。
- canary 存活数/496 样本：489、392、189、148、137、122、61——部分跨度覆写（对齐 SPEED-NSPROXY-PANIC.md:55-58「部分毒化」讨论）。
- 时间窗三会话一致：poison-1 10.6–244.2s、old 7.2–343.9s、R33r 6.5–8.5s——**UAF 写集中在启动/风暴 churn 段**，命中停止于 panic（636s）之前，二者间隔约 390s。
- 判读（形态给到、不臆测定罪 writer）：「释放帧在 free→realloc 间隙被写入 size/清零/指针类元数据」= **dangling 写者踩进 allocator 帧池**，与 panic-A 的 VA:0x10 腐败域互为印证（写坏指针 → 后续 #PF 读 0x10）。候选域（waker/retire 链、waitqueue、page_index）交主线静态分析归因。

## 3. 时间线（UTC，照实记录）

| 时刻 | 事件 |
|---|---|
| 12-20 07:57:08 | speed-run.sh poison-1 起（PID 157473，父 157472 bash，PPID=1） |
| 07:57:09–08:01:56 | ts.log：[0] preflight→[1] build 3m54s→[2] Sync ESP（77ef62a4）→[3] QEMU 157824 起 08:01:30→bridge 附着 08:01:34→[4] guest shell ready 08:01:48→[4.5] 上传插件 08:01:56→[5/6]「poll for token, up to 12 min」**末行** |
| ~08:01:44–08:05:38 | 毒帧命中窗口（guest uptime 10.6–244.2s，100 次，§2.3） |
| ~08:12:07 | guest panic-A（uptime 636.476s，§2.1）；DSH token 读数永久缺失 |
| 08:30:48 | QEMU 退出→`=== serial closed ===`→bridge 退出→FIFO 失去读者；同刻 serial_out.log 存为 .poison-1.log 并提取 POISON-HITS-full.txt / POISON-FORK200-PANIC.txt |
| 08:30:48 → 12-22 05:30:28 | 编排器卡死在 guest() FIFO 写端（wchan=wait_for_partner）**45h28m32s** 静默悬挂 |
| 12-20 09:00:11–13:55:15 | （他线）serial_out.old.log 会话：疑 patch2-1 speed run，fork200 风暴 4.78h、92 次毒帧命中、无 panic（非 poison-1，其编排器已卡死） |
| 12-22 04:48:03–04:55:53 | （fix-tlb2 线）oneshot_r33/retry：孤儿 QEMU 226536+bridge 226552 起停、R33r 数据（=serial_out.log，29 次毒帧命中、NSCTOR 69,242）；04:55:53 后静默 |
| 12-22 05:30:14 | 本次收割：/tmp/serial_out.log 快照转存 |
| 05:30:23 | fix-tlb2 新 soak QEMU 249378 起（其孤儿 226536/226552 已由其自清，交接完成） |
| 05:30:28 | 本次清树：kill -9 157481/157473/157482，验证 GONE |

**「45h vs 53h」勘定**：树存活=45h33m20s、编排器静默=45h28m32s（均 UTC 精算）。流传的「53h」= 本地 +8 时间戳（13:30）与 UTC 起点（07:57）相减的错觉，差恰 8h。**以 UTC 数字为准**。

## 4. 控制环弱点（为什么 12 分钟窗口变成 45 小时）

dsh-start-coldhot.sh（/tmp 与 verify-artifacts/ 副本同源）：

- **:331** `guest() { echo "$1" > /tmp/serial_in; sleep 2; }` — 无超时、无读者探测；FIFO 无读者时 `echo` 写端永久阻塞（本次实测 wchan=wait_for_partner）。
- :305-308 pkill 旧 QEMU/bridge + `rm -f /tmp/serial_out.log /tmp/serial_in; mkfifo`；:311-323 `setsid nohup qemu-system … -serial tcp:127.0.0.1:4444,server=on`；:327 `setsid nohup serial_bridge.py`。
- :363 `[5/6] Start DSH in guest (single instance; poll for token, up to 12 min)`；:364-367 guest 内 prep/launch（DSH :3080，NODE_OPTIONS=--cpu-prof）；:370-373 token 轮询 `TOKEN=$(grep -ao "token=…" /tmp/serial_out.log … || true)`（PATCHED 注释自证：set -euo pipefail 下空 grep 会杀脚本，改为 `|| true`——**修了会死的那一半，没修会卡的那一半**）；:377 READY_STAMPED；**:380「WARNING: no token within 12 min」从未到达**（卡死在轮询循环的 guest() 调用里）。
- serial_bridge.py：tcp 连 4444、mkfifo、O_RDWR|O_NONBLOCK 开 FIFO、追加写 /tmp/serial_out.log（`=== serial bridge attached ===`；socket EOF 时写 `=== serial closed ===` 后退出——**bridge 退出=编排器唯一 IO 后端消失，但无人通知编排器**）。

**弱点定性**：①guest() 无超时（墙钟失控根因）；②「12 min」只是循环次数×sleep 的名义值，无墙钟兜底（名义窗口 08:13:56Z 应触发 :380，实际永不触发）；③bridge 退出后编排器无 FAIL-PATH（ts.log 无 FAIL_AT/FAIL）。修复建议（供 lead 派工）：guest() 加 `timeout`/回读探测、token 轮询加 `date +%s` 墙钟 deadline、bridge 退出写哨兵文件由编排器检测后自杀。

## 5. 方法论教训（照 lead ④ 指定两条，各附本次实证）

**教训①：epoch 时间戳不解码=必然误读。** ts.log/编排器时间是 epoch 秒，ps/ls 是 UTC 文本，会话叙事是 +8 本地——三种时钟混排导致本次「双开 7 秒」与「53h」两起误读（后者差恰 8h）。**引用任何时间先换算 UTC 并标注时区；跨源对时（ts.log × serial × ps lstart）先建统一时间轴**。

**教训②：nohup/setsid 脱壳起的进程=PPID=1 泄漏孤儿，ps 只见「孤儿」不见「所有者」。** 226536/226552 的 PPID=1 来自 oneshot_r33.py `boot()` 的 `nohup $BOOT &` 且收尾不 kill（函数头 pkill 只清前任）——**凡用 nohup 拉长跑进程，必须登记 PID+cmdline+归属任务到台账，并在收尾 kill**；辨认归属要靠 cmdline/证据文件名（fix2_r33*）与脚本内容互证，而非 PID 猜测。

## 6. 收编与交接记录

**已做**：
1. 收割归档（§2 台账，sha256 落账；快照截取 2026-12-22T05:30:14Z，此后 bridge 若续写属增量未捕获）。
2. 清树：`kill -9 157481 157473 157482` @ 05:30:28Z，验证无 speed-run/dsh-start-coldhot 残留（157481 死前 wchan=wait_for_partner，卡死位置实锤入档 §4）。
3. 未动清单（红线）：`rootfs-dsh-live.img` 未动；105378 ALIVE_CHECK 探针（12-19 起）未动；fix-tlb2 线 226536/226552/oneshot_r33* 未动（lead 已令其自清，05:30:23Z 其新 soak QEMU 249378 已起=交接完成）。
4. git：仅本报告入库（docs(audit)，本地不 push）；日志副本/gz/既有证据 txt 按 ⑤ 约定留在 verify-artifacts/ 不入 git。

**待 lead 处理**：
- §4 三条控制环修复建议派工（guest() 超时/墙钟 deadline/bridge 哨兵）。
- **毒帧回收判读移交主线**：221 次命中是 UAF 写活体物证（形态见 §2.3），writer 归因（waker/retire 链、waitqueue、page_index）属静态分析范畴，建议并入 park_generation/retire 链调查与 fix-tlb2 的 nsproxy 腐败域结论互证；poison-1 速度读数需重跑（修复 §4 弱点后）。

## 7. 关联证据索引

- POISON-HITS-full.txt / POISON-FORK200-PANIC.txt（12-20 08:30 既有提取，本报告 §2.1/§2.3 全部数据出处）
- SPEED-COW-REAP-FIX-REPORT.md:28（毒化哨兵语义）:312/318/326（检查点）:52（runA-panic t≈636s + 同族 rip 记录）
- SPEED-NSPROXY-PANIC.md:55-58（#2 部分毒化/跨域别名缺口）
- NSPROXY-FIXTLB2-ADDENDUM.md §0.2（VA:0x10 腐败域）；NSPROXY-PANIC-FORENSICS.md（panic-A 背景）
- VERIFICATION-INDEX.md:65（易失区抢救性转存=两份 .gz 出处）:153（POISON-FORK200-PANIC-FULL.txt 从未入 git）:154（speed-*.ts.log 清理候选）
- 源文件定位：dsh-start-coldhot.sh:305-380、serial_bridge.py（全 62 行）、oneshot_r33.py boot()（nohup 起停）、/tmp/qemu_oneshot.log（QEMU_PID=226536）
