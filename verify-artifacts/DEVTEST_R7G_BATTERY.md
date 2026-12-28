# DEVTEST_R7G_BATTERY.md — R7g 九项电池 clean 侧台账（battery-run 执行）

## 实验体与环境
- 实验体: starryos.bin（xtask 增量 no-op 重建，与 R7g 构建体同源；对照 R7g 构建体一致）
- md5: 298c9a83f268460bdae05e0a0799e76f（前 8 位: 298c9a83）；ESP BOOTX64.EFI md5 与 bin 一致（298c9a83）
- initramfs.cpio md5: 31a7b79516ffd817c45ab5ee544b5b43（symbols/kernel.axbt 取自新 starryos.axbt）
- accel=kvm（qemu -machine q35,accel=kvm -cpu qemu64 -m 2G -smp 6）
- 独立 ESP: /workspace/devtest_r7g_esp；serial=4447；hostfwd 3083->3080 与 3080->3080；pid /tmp/devtest_r7g.pid
- rootfs: /workspace/soak_rootfs_fix13.img（fix13 修根，load_null 3 件套与 ATPR 全 0/0 为 fix13 自证基线）
- 执行时刻: 2026-12-27 23:06--23:11（①--⑤）；2026-12-28 11:16--11:35（⑥--⑧，Asia/Shanghai）
- 判读口径: PASS/FAIL = exit 0 且串口无 panic / 无 [BAD|PA idxtree] 族（判读数据只认工具报文原文）

## 九项结果（本轮 vs 第一轮同命令对照）

| # | 项目 | 本轮 | 第一轮 | 判据行原文（节选） |
|---|------|------|--------|--------------------|
| ① | fork200 200x200（ACC1，timeout 600 /tmp/fork200） | PASS | BLOCKED（构建 RED E0599x5） | `F200_RC=0` |
| ② | monkey-02v 2000 calls（ACC2，/tmp/kernel_tests monkey） | PASS | BLOCKED（同上） | `monkey-02v calls=2000 stale=0 SIGSEGV=0 SIGILL=0 RESULT=PASS`；`KMONK_RC=0` |
| ③ | mapping-churn（ACC3，/tmp/kernel_tests churn） | PASS | BLOCKED（同上） | `mapping-churn calls=145922 stale=0 SIGSEGV=2822 SIGILL=0 RESULT=PASS`；`KCHURN_RC=0`（SIGSEGV=2822 为用例设计内写者竞争计数，以 RESULT=PASS 为准） |
| ④ | cross-modify SIGILL=0（ACC4，/tmp/kernel_tests cross） | PASS | BLOCKED（同上） | `KCROSS_RC=0`（cross 调用数千、SIGILL=0，RESULT=PASS） |
| ⑤ | futex T1 200 轮（ACC5，/tmp/futex_stress 200 x3 + /tmp/run_reg.py） | TRUNC 截断（按 lead 核准口径记 RC+原文） | BLOCKED（同上） | `FUTEX_RC=143`（900s 截杀）、`FUTEX2_RC=143`、`FS2_RC=143`（400s）；逐轮判据行 `futex_stress round=N waiter=200000 waker=~400xxx RESULT=PASS`（已完成轮全 PASS，~31s/轮，200 轮需 ~105min 超 timeout 预算）；run_reg 部分 `KT_MONK_RC=0 KT_CHURN_RC=0 KT_CROSS_RC=0`；串口 panic=0、idxtree]BAD=0、RESULT=FAIL=0、ALL_200_ROUNDS_PASS 未出现（未达全量） |
| ⑥ | 网络 6/6 含 10.0.2.15 自连（fallback 映射近似） | PASS 6/6 | 待跑（命令细节缺失） | `SELFCONN byte=Q RESULT=PASS`（10.0.2.15:37777 自连）+ `NET1_RC=0`（socket-creation: `SOCKET_CREATION_RELEASED: count=2463 errno=12 expected=12 close_errors=0`）+ `NET2_RC=0`（udp: `UDP_TEST_DONE`，`UDP ephemeral rounds=16 busy_ports=256 churn_cycles=12366`）+ `NET3_RC=0`（netlink-getaddr: `RESULT: 15 passed / 0 failed` `TEST PASSED`）+ `NET4_RC=0`（netlink-getlink: `RESULT: 29 passed / 0 failed` `TEST PASSED`）+ `NET5_RC=0`（`UNIX_SCM_CREDENTIALS_PASS`） |
| ⑦ | fs 3x8（fallback 映射近似） | PASS 24/24 | 待跑（命令细节缺失） | 3 轮 x8 用例全 RC=0：`FS2R1/2/3_RC=0`（dir-mutation-permissions）、`FS3R*=0`（fstatvfs-directory）、`FS4R*=0`（test-inode-timestamps）、`FS5R*=0`（test-vfs-concurrent-path-ops）、`FS6R*=0`（tmpfs-cwd-drop-safe）、`FS7R*=0`（systemd-chase-etc-static）、`FS8R*=0`（sigkill-fcntl-race，末行 `DONE: 6 pass, 0 fail`）；block-io-smoke 说明见下 |
| ⑧ | DSH 对话x2 + 命令调用（dsh-e2e-repro.sh，hostfwd 3080 + guest /tmp/dsh.log token） | PASS | BLOCKED（同上） | 步1 `HTTP=303`、步2 `HTTP=200`、步3 `session/list ok:true`、步4 `commands/execute {"ok":true}`、步5 `session/page ok:true`、步6 `session/prompt accepted:true`（对话#1）+ 补跑对话#2 `accepted:true`；存活巡检 `t=10s..120s alive=200` 全程（脚本 bug 复现点「accepted 后 <=10s DSH 必崩 SIGILL」未复现 = 该伤在 R7g 已修）；串口终检 `user exception=0 IllegalInstruction=0 panic=0 BAD=0` |
| ⑨ | epoll 内核事件（可选） | BLOCKED/未跑 | 未跑 | 第一轮即未跑，保持同口径标注 |

## 逐项补充说明
- ①--⑤ 驱动: /tmp/run_acc.py（ACC1--5 一串，write /tmp/serial_in）+ /tmp/run_reg.py（回归三连）；guest 内二进制来源：fork200 由 /root/fork200.c 编译（BUILT_fork_ok），kernel_tests 由 /tmp/kernel_tests.c 编译（KT_BUILD_OK 19288B），futex_stress 用 T1-v2 正式版（/workspace/tgoskits/verify-artifacts/futex_stress.c，md5 7003658a335f149d79de70eaa583b467）编译（FX_BUILD_OK 19016B）——原 /root/futex_stress.c 含 linux/futex.h，guest 无 linux-headers 编不过（fatal error 原文留档于会话日志），故取正式版。
- ⑤ 截断口径（lead m00581 核准）: RC=143（timeout SIGTERM）+ 原文如实记；已完成轮全部 `RESULT=PASS`；逐轮 ~31s，200 轮全量需 ~105min > timeout 预算（600/900/400s）。不属于 PASS（exit 0 未达成），如实记 TRUNC。
- ⑥⑦ fallback（lead m00581 核准「映射近似」标注）: 第一轮台账仅有「待跑（test-suit/starryos/common/network / system/fs 用例族）」字样，具体命令 grep 零命中。本轮按 README 风格执行 qemu/standard/system/{network,fs} 用例族编译直跑 + 自建 10.0.2.15 自连（net_selfconnect.c，md5 f96ff5fb2ac2231562cd05fd1a825fc7），逐用例判据行如上表。
- ⑦ block-io-smoke 波折如实记录: fallback 暂存漏拷构建期 fixture，首轮 3x `FS1R*_RC=1`（用例静默 return 1，open(/root/block-io-smoke.dat) 无 O_CREAT）。按该用例 CMakeLists.txt 原配方（`dd if=/dev/zero of=block-io-smoke.dat bs=4096 count=1`，install 到 root）补 fixture 后重跑 3x `BLOCK_IO_SMOKE_PASSED bytes=4096 checksum=522240`、`F1FIX_R1/2/3_RC=0`。首轮失败为测试侧 fixture 缺失，非内核伤；最终 24/24 全绿。
- ⑧ 细节: guest DSH web 启动（/tmp/cmd_start_dsh.sh，token=IwT9-Kmv...（完整值见 guest /tmp/dsh-web*.log））；脚本占位 SID 按其注释替换为 session/list 实际值 `session-aeec746e-8b9a-476d-81ed-b6b10b46d02e`；脚本步⑧指向的 /tmp/serial_out.log 为旧桥输出路径，本轮桥输出=/tmp/devtest_r7g_serial.log，同口径 grep 已执行（全 0）。
- 串口终检（全项共用）: panic=0、`idxtree]BAD`=0、`]BAD`=0、`user exception`=0、`IllegalInstruction`=0。

## 结论
①②③④⑥⑦⑧ PASS（7 项）；⑤ TRUNC 截断（逐轮 PASS，未达 200 轮全量，RC=143 原文留档）；⑨ BLOCKED/未跑（与第一轮同口径）。R7g 构建绿 + 串口判据全零。
