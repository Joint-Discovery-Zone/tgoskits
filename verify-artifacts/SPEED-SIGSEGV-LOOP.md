# SPEED-SIGSEGV-LOOP.md — bash `wait` 内建 SIGSEGV 循环（内核正确性 BLOCKER）

- 日期：2026-12-19
- 分析者：futex-dig（纯静态/日志分析，未启杀 QEMU）
- 定位：**内核正确性 BLOCKER**，优先于 speed 轮启动。与 fix-tlb 的 mm-ab KVM 实验并行、互不阻塞。
- 关联文档：
  - `verify-artifacts/MAPS-ANALYSIS.md` —— Dec-17 prompt→agent node-SIGILL(#UD) 族。**与本文的 bash-SIGSEGV 是两个不同的 crash 族**，请分开归档、分开修复：
    - node-SIGILL 族（Dec-17）：rip=0x54767aef 不在任何时刻 /proc/node/maps 内，"mprotect READ|USER 2页 → 0.3~6ms 执行到非法指令"，指向取指/翻译侧（页内容当代码执行→#UD）。
    - bash-SIGSEGV 族（本文，Dec-19）：rip=0x3b87d 落在 bash .text 映射内，读 NULL+8 数据页错误，指向**数据侧**（内核写坏 bash .bss）。

---

## ① 现象

guest（StarryOS/ArceOS 系，QEMU `-cpu qemu64 -m 2G -smp 6`）内 bash 的 `wait` 内建命令**偶发 SIGSEGV**，崩溃 rip 固定在 `0x3b87d`，故障地址 `VA:0x8`（NULL+8 读）。200 轮跨线程压力下 6 次崩溃（2 个 job 命中），全部发生在 parent pid 239 的 bash 工具进程上。

串口日志 6 条崩溃记录（原文）：

```
Process { pid: TgidNumber(173316), parent: TgidNumber(239), ... synchronous SIGSEGV memory fault at VA:0x8 PageFaultFlags(READ | USER) }
Process { pid: TgidNumber(173550), parent: TgidNumber(239), ... synchronous SIGSEGV memory fault at VA:0x8 PageFaultFlags(READ | USER) }
Process { pid: TgidNumber(175605), parent: TgidNumber(239), ... synchronous SIGSEGV memory fault at VA:0x8 PageFaultFlags(READ | USER) }
Process { pid: TgidNumber(176065), parent: TgidNumber(239), ... synchronous SIGSEGV memory fault at VA:0x8 PageFaultFlags(READ | USER) }
Process { pid: TgidNumber(176099), parent: TgidNumber(239), ... synchronous SIGSEGV memory fault at VA:0x8 PageFaultFlags(READ | USER) }
Process { pid: TgidNumber(177374), parent: TgidNumber(239), ... synchronous SIGSEGV memory fault at VA:0x8 PageFaultFlags(READ | USER) }
```

寄存器组（6 次一致）：`rip=0x3b87d rflags=0x10246 rax=rdi=rsi=rdx=0 rsp≈0x3ffffffdbb8–0x3ffffffee38`。

崩溃时间线：uptime 5109.27 / 5165.47 / 5188.03 / 5202.53 / 5208.51 / 5242.19 s，与 DSH bash 工具 6 个 job 的 SETTLED-killed 事件（epoch 1797672731588 / 2783259 / 2804784 / 2819242 / 2825004 / 2858847）**1:1 对应**，两两相对偏移恒定 4.5–5.8 s。

**这排除了「守护进程重试循环」的猜测**：不存在每 6–56 s 自动重启的重试体；真实形态是 **DSH bash 工具逐个拉起含 `wait` 的 job，每个都在 `wait` 处崩**，job 间隔由上层（prompt→agent 轮次）决定。

rip→文件偏移换算：StarryOS x86_64 uspace 基址 = `0x1000`（`os/StarryOS/kernel/src/mm/aspace/mod.rs:846-851` `pub const fn base(&self) -> VirtAddr { ... VirtAddr::from(0x1000) }`，ET_DYN 全部从 0x1000 起映射）。故 `0x3b87d = bash 文件偏移 0x3a87d + 0x1000`，落在 bash .text（0x1c000–0x8df7f）内。

## ② 崩溃点反汇编（bash 5.3.3(1)，x86_64-alpine-linux-musl，剥离符号）

```
3a86c: 48 8b 35 4d e3 08 00   mov  0x8e34d(%rip),%rsi   # c8bc0 <bgpids>   ; 读全局指针 bgpids
3a873: 48 63 ff               movslq %edi,%rdi                              ; idx
3a876: 48 c1 e7 04            shl  $0x4,%rdi                                ; idx*16（条目步长）
3a87a: 48 01 f7               add  %rsi,%rdi                                ; entry = bgpids + idx*16
3a87d: 8b 57 08               mov  0x8(%rdi),%edx        ← 崩溃指令          ; 读 entry+8 字段
3a880: 83 fa ff               cmp  $0xffffffff,%edx                         ; -1 哨兵判断
3a885: 8b 0f                  mov  (%rdi),%ecx
3a88c: 44 8b 47 04            mov  0x4(%rdi),%r8d
3a897: 44 89 44 06 04         mov  %r8d,0x4(%rsi,%rax,1)                    ; 回写相邻条目（摘除/压缩）
```

`readelf -sW bash`：`774: 00000000000c8bc0  24 OBJECT GLOBAL DEFAULT 23 bgpids`；.bss 起点 0xc1460 → `bgpids` 在 .bss。

语义：这是 bash `jobs.c` 中遍历/摘除 `bgpids` 数组条目的循环体（`bgp_delete`/`bgp_list_search` 族），`entry+8` 是条目的 status 字段（-1 为空槽哨兵）。**崩溃时 rdi=rsi=rax=rdx=0 → `bgpids` 全局指针 = NULL、idx = 0 → 读 VA:0x8**，即 bash 自己的后台任务簿记数组指针被写零。

附注：objdump 因剥离符号把 0x3a86c 误标进 `initialize_flags` 尾部，实为独立静态函数（相邻符号名溢出），不影响结论。

## ③ 触发条件判定（guest 内 T1–T6 对照实验）

| # | 场景 | 结果 |
|---|------|------|
| T1 | `cmd &`（不 wait） | 正常 |
| T2 | 顺序建 30 个进程 | 正常 |
| T3 | `cmd &` + `wait` | **必崩** |
| T4 | `wait`（无后台任务，空 wait） | 正常 |
| T5 | busybox sh 的 `wait` | 正常 |
| T6 | `kill -0` 轮询替代 `wait` | 正常 |
| — | fork-200（200 个 `/bin/true`） | 崩 bash 工具 |
| — | n=2 并行 `/bin/true &` | 崩 |
| — | 单个 node 后台任务 + wait | 崩 |

**触发条件 = bash 的 `wait` 内建命令 + 真实后台子进程**。`&` 本身不触发（T1），说明 fork/exit 路径单独不足以命中；必须有 `wait` 这个消费点走 reap/状态回收路径才暴露。

## ④ host 判别实验（决定性：排除 bash 自身 bug）

从镜像 dump 出同款二进制与依赖库到 `/tmp/sigsegv-bin/`：

- `bash` 789472 B（x86_64 ELF，`bash 5.3.3(1)-release (x86_64-alpine-linux-musl)`，NEEDED `libreadline.so.8`、`libc.musl-x86_64.so.1`）
- `libreadline.so.8 → libreadline.so.8.3`、`libncursesw.so.6 → libncursesw.so.6.5`、`libc.musl-x86_64.so.1 → ldmusl`（软链配齐后 `chmod +x`，此前 exit=126 是 dump 文件缺执行位）
- 反汇编留存：`bash.asm`（7.4 MB）、`bb.asm`（busybox，10 MB）

在 **Linux 宿主**跑 guest 同款命令：

| 命令 | 宿主结果 |
|------|----------|
| `sleep 0.2 & wait` | HOST_WAIT_OK |
| 空 `wait` | HOST_NOBG_OK |
| fork-200 `/bin/true` | FORK200_HOST_OK |
| n=2/3/5/8 并行 `/bin/true &` | 全部 OK |

**判定：bash 二进制自身无 bug。崩溃是 StarryOS 内核在 wait/reap 路径破坏了 bash 的 `bgpids` 状态（或使 wait 返回语义异常），属内核缺陷。**

## ⑤ 根因（静态定位）

内核在 wait/reap 交接路径把用户态 bash 的 `.bss` 全局 `bgpids`（文件偏移 0xc8bc0）写成了 0，而 `bgpids_index` 保持原值（2/3）——与「`bgpids_add()` 存储丢失 + 旧页为零内容」精确吻合。候选机制（与 issue-1 COW/TLB 内存破坏家族关联）：

1. **COW 单帧双面（最贴合观测）**：bash fork 后子进程与父进程共享 .bss/堆帧的 COW 映射。子进程 exit 时内核对共享帧写 `tgid=0u32`（或 execve 主写），而父进程观察到的仍是未写 `bgpids_add()` 的 NULL 初值。两个观测可完全自洽：同一物理帧对父子呈现两份不同内容（单帧双面），正是 issue-1 家族的典型形态。
2. **写零路径落错帧**：内核向用户地址写 0 的已知路径：`clone.rs:493` `thr.set_clear_child_tid(child_tid);`（CLONE_CHILD_CLEARTID，线程退出时向该地址写 0）、`execve.rs:410`、`thread.rs:84-90` `sys_set_tid_address`。若 `clear_child_tid` 地址陈旧/错误，0 会写进 bash .bss 的 `bgpids` → 与 NULL+8 崩溃观测一致。普通 fork 的 bash 子进程一般不带 CHILD_CLEARTID，但 pthread（node）场景带。
3. **wait 状态写的 COW 拷贝/PTE 发布-回滚窗口（lead 点名核对项）**：`sys_waitpid`（`os/StarryOS/kernel/src/syscall/task/wait.rs:373`）zombie 分支顺序是「先 `exit_code.vm_write(current, child_exit_code)?` 写用户，后 `reap_process(child)`」（wait.rs:435-450，注释明言 "Copy status before claiming the unique reap transition"）。`vm_write` → `copy_to_user`（`mm/access.rs:228`）慢路径逐页 fault-in：`aspace_pin.handle_page_fault_result(vaddr, access)` 匹配 Handled / Retry(yield_now) / AccessDenied（access.rs:186-199）；probe 快路径 `user_range_probe_ready`（access.rs:293-320）对 COW 页（present 只读）正确 miss 走慢路径做 COW 拷贝。**若该状态写落在 bash fork 后与子进程共享的 COW 页上，必经 COW 拷贝 + PTE 发布/回滚窗口**；此时若帧管理与 TLB shootdown 失序（issue-1 家族），写会落到错误的帧/旧内容帧，把 `bgpids` 区域打成 0 或丢失 `bgpids_add` 的存储。

`reap_process`（`os/StarryOS/kernel/src/task/process_identity.rs:78`）：`claim_reap` → `process.retire(); identity.finish_reap();` → wake `process_exit_event` → `tid_lease/tgid_lease.release()`（"Reaps one exact generation... number cannot be reused mid-retire"）。本身无用户写；但其前后紧跟的 `vm_write` 与子进程 exit 的内核侧用户写（写零路径）是仅有的两条「内核→用户内存」通道（`UserPtr::write`，access.rs:529 是唯一入口抽象）。

分工备注（两族归因边界）：发散镜像复现（node-SIGILL 族）需 page-fault/取指侧缺陷（MMU 级）；而 bash `wait` 写坏 `bgpids` **只需数据侧坏帧（COW 层）即可**，不必假定页表错误。本轮静态结论定为：**数据侧 COW 单帧双面为根因（确定性复现面小）**；page-fault/TLB 侧是 node-SIGILL 族的独立候选，两族分开归档。

## ⑥ 危害评估

- **崩溃面**：6/200 轮压力命中 2 个 job；但触发条件（`&`+`wait`）是 POSIX shell 的常规形态，任何用户脚本凡用 `cmd & ... wait` 都会随机崩，属**普适正确性问题**，不限于 benchmark。
- **CPU 浪费**：每次崩溃 = 一个 bash 工具进程被杀（fork+exec+bash 启动数十 ms guest CPU，TCG 下按此前放大系数折算更高），并由 DSH 上层重启下一轮；6 次崩溃散布在 5109–5242 s（约 133 s 窗口）。
- **测量污染**：① 崩溃进程的 minflt/majflt 统计被计入 guest 全局，污染 procstat/vmstat 采样基线（poll.sh 采样的正是这些计数）；② 每次崩溃 2 行内核串口日志 + 进程清理本身占 TCG CPU，叠加在 speed 轮窗口内会抬高 idle 基线；③ 上层 job 逐个失败重试的链条（①现象的时间线证据）会在测量期持续制造 fork/exec 突发。
- **数据破坏外溢**：`bgpids` 被写零只是「可见的症状」；同一坏帧机制若落到 bash 的其他 .bss/堆区域（或 shell 变量、管道缓冲）将导致静默数据错误，SIGSEGV 只是恰好 NULL 解引用才暴露。

## ⑦ 止血建议

**guest/工具侧规避（立即可用，不碰内核）**：
1. DSH bash 工具侧改用规避形态（T5/T6 已证正常）：`sh -c` 包裹 + `kill -0` 轮询等待替代 `& + wait`；或直接用 busybox sh 的 `wait`。
2. 在内核修复验证前，prompt→agent 的 bash job 尽量避免 `& + wait` 组合。

**内核修复方向（归属由 lead 裁决，fix-tlb/mm-ab 领地勿擅动）**：
1. 核对 issue-1 COW/TLB 家族的 COW 单帧双面：reap/exit 路径对共享帧的写（`exit_code.vm_write`、`clear_child_tid` 写零）是否可能绕过 COW 拷贝落到共享帧；PTE 发布/回滚窗口是否与帧回收/TLB shootdown 失序（`axmm/src/tlb.rs:103` "Address-space-owned retry queue for failed synchronous shootdowns"、`backend/alloc.rs:427` "Retains a frame removed from a PTE until shootdown confirmation" 是当前防线，重点核对 wait 路径是否绕过）。
2. 重点复核 `clone.rs:493` 的 `set_clear_child_tid` 写零落点校验（地址陈旧→0 写入错误帧）。
3. 验证判据：修后 guest 内 T3（`& + wait`）与 fork-200 压力 200 轮不再崩（复现脚本形态见 ③ 表）。

---

## 附：证据资产索引

- 会话取证：guest `/root/.dsh/sessions/--root--/session-aeec746e-...`（zstd JSONL，含 T1-T6 对照与 6 个 job SETTLED-killed 时间戳）
- 二进制/反汇编：`/tmp/sigsegv-bin/`（bash、bash.asm、bb.asm、busybox、ldmusl）
- 串口日志：`/tmp/serial_out.pre-sse4.log`（6 条崩溃记录原文所在）
- 反汇编取证细节（objdump 0x3a7e0 起、readelf 符号表）见交付消息附注。
