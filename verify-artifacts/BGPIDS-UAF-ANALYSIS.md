# BGPIDS-UAF-ANALYSIS — T3（bash `&`+wait 压测）SIGSEGV(VA:0x8) 根因报告

- 案件名：「bgpids bash-on-musl 用户态 UAF」
- 崩溃签名：`synchronous SIGSEGV memory fault at VA:0x8 PageFaultFlags(READ | USER)`（USER 态 bash 读 NULL+8）
- 方法：纯静态（只读源码 + 反汇编 dumped guest 二进制 + 交叉验证源码行号）；本报告为唯一写入物；未改任何源码；未触碰内核/page_index.rs/verify-artifacts 其他文件；未使用串口/QEMU。
- 分析对象版本：
  - guest `/bin/bash` = Alpine apk **bash-5.3.3-r1 (x86_64)**，动态链接 musl（`NEEDED ld-musl-x86_64.so.1`）。证据：`/tmp/apkfetch/APKINDEX:6578-6580`（`P:bash / V:5.3.3-r1 / A:x86_64`）、`/tmp/apkfetch/bash-5.3.3-r1.apk`、dumped 二进制 strings `@(#)Bash version 5.3.3(1) release GNU`。
  - bash-5.3.3-r1 = bash-5.3 + 官方补丁 bash53-001..003（APKBUILD 方案 `bash-5.3.tar.gz` + `ftp.gnu.org/gnu/bash/bash-5.3-patches/bash53-NNN`）。已核对补丁：**bash53-001 只改 jobs.c:3539 一行**（posix `wait -n` 限定进程集，`bgp_findone` 条件加 `(flags & JWAIT_WAITING) == 0`），002 只改 lib/sh/anonfile.c，003 只改 subst.c——**均不触碰 bgpids/set_maxchild，本文引用的 bash-5.3 行号全部不受影响**。
  - 任务书写「静态链接 musl」，实测为动态链接——不影响结论，仅记录纠偏。
- 目标树：tree-eef2e439d2f4c843，仓库 /workspace/tgoskits（分支 zeionl/dsh-on-starryos）。bash 源码不在仓库内（树内 `rootfs*/bash*` 无命中；base alpine rootfs 的 /bin 只有 busybox ash/sh，bash 由测试环境以 Alpine apk 注入）；本报告引用行号来自上游 bash-5.3 原版源码（`/tmp/bgpids-src/bash-5.3/`）+ guest 二进制反汇编交叉验证。

---

## 0. 结论（TL;DR）——定罪

**这不是 UAF，也不是内核堆腐蚀，是一条确定性的用户态 NULL 解引用链，且触发条件由 StarryOS 内核的 rlimit 默认值缺口跨边界提供。**

因果链（每一环都有 file:line 证据，见 §2–§5）：

```
StarryOS Rlimits::default() 未初始化 RLIMIT_NPROC → getrlimit(RLIMIT_NPROC) = {cur:0,max:0}
  → musl sysconf(_SC_CHILD_MAX) = 0（0 是合法返回值，不报错、不视为 indeterminate）
    → bash set_maxchild() 只钳负值不钳 0 → js.c_childmax = 0
      → bgp_resize(): nsize_cur=0 → 分配 guard `nalloc < nsize_cur` = `0 < 0` 恒假 → 从不分配
        → bgpids.storage = NULL，bgpids.head = 0
          → T3 wait 回收 async 作业 → delete_job(J_ASYNC) → bgp_add → bgp_getindex
            → pshash_delindex(psi=0)：ps = &storage[0] = NULL；读 ps->pid（+8）
              → 同步 SIGSEGV READ|USER @ VA:0x8 ✓（寄存器 RAX=RDI=RSI=RDX=0，RIP = pshash_delindex 内）
```

定罪结论分层：

1. **bash 自身崩溃点定罪成立**（行号 + 反汇编双证）：`pshash_delindex` 在 `bgpids.storage == NULL` 时无防护解引用（jobs.c:871-891），上游 bug（表未分配即使用）。
2. **为何表未分配：三方合谋**——StarryOS 内核 RLIMIT_NPROC 默认 {0,0}（缺口）× musl `sysconf` 对 0 的如实返回（合规）× bash `set_maxchild`/`bgp_resize` 只防负值不防 0（bash 缺陷）。缺任何一环都不崩。
3. **不是 UAF**：`bgpids.storage` 从未被 free，崩溃时是「未分配（NULL）」态而非悬垂指针；历史「xrealloc-vs-SIGCHLD 竞争 UAF」的定性不成立（signal-handler bgp_clear 路径见 §6 反证）。
4. **与内核堆腐蚀（小整数落指针槽）完全独立**：本崩溃是用户态读 NULL+0x8，指针值恒为 0（空表语义），无跨边界内存腐蚀证据；与 CowPageIndex/补丁域无关。
5. **99-100/100 高频是确定性、不是时序竞争**：`js.c_childmax==0` 时首个被 `delete_job` 回收的 async 作业**必然**触发；「fork 风暴+wait 回收时序窗口」的历史猜测不成立——fork 风暴只提高触发次数，不改变概率。每次 T3 迭代（`&`+`wait`）提供一次必然触发机会。

---

## 1. 崩溃现场（历史证据；原始记录未落档——早期引用的 REPRO-RESULTS.md **并不存在**，寄存器/T 变体数字系任务书/历史转录；崩溃签名与 T3 判别可实测溯源至 NSPROXY-FIXTLB2-ADDENDUM.md §5.3-§5.4）

- 6 例崩溃寄存器一致：`RIP=0x41499d`（guest 无 PIE；等价文件偏移 **0x3a87d**，已用 `bash version 5.3.3(1)` 字符串锚定映射），`RAX=RDI=RSI=RDX=0`，fault VA=0x8，READ|USER。
- rsi=0 恰是 `pshash_delindex` 的 `ps`（= `bgpids.storage + psi`，由入口 `mov rsi,[bgpids+0]` 装载）。
- 崩溃全部发生在 parent pid 239（DSH bash 工具）逐个拉起含 `wait` 的 job 的场景；T3 = bash 后台作业循环（`&`+`wait`）×100，fail 99-100/100；T3 冷启对照 99/100（稳定复现、非环境残留）。
- **T3 双口径互认注记**：另有两组历史测量并存——T3 fail=90/100（源=SPEED-COW-REAP-FIX-REPORT.md §3.1 约 :64，patch2 内核，`bash -c 'true & wait'`×100）与 fail=100/100×2 批（NSPROXY-FIXTLB2-ADDENDUM.md §5.3，压测残留 guest 批次）。三组测量条件不同（内核版本/批次/负载不同），**并存注明、不互相覆盖**；每组都是绝大多数必崩，不影响确定性定罪。
- 宿主 Linux recheck OK（同款 musl bash）：Linux 上 `getrlimit(RLIMIT_NPROC).rlim_cur > 0`（或 `RLIM_INFINITY`→musl 返回 -1→bash 钳到 MAX_CHILD_MAX=32768），链条在第 2 环断开，故不崩 ✓。
- 内核堆腐蚀修复后复测仍崩（历史结论）：与本链自洽——本链不依赖任何内核内存正确性。

## 2. 反汇编证据链（dumped guest bash：/tmp/sigsegv-bin/bash）

对崩溃二进制的反汇编与 bash-5.3 源码逐点吻合：

| 二进制偏移 | 反汇编 | 源码对应 |
|---|---|---|
| 0x3a86c–0x3a8cc | `mov rsi,[bgpids+0]`（storage）→ `test` 守卫缺失 → `3a878: mov 0x8(%rsi),%rax; cmp $0xffffffff,%eax` | `pshash_delindex`（jobs.c:871-891）：`ps = &bgpids.storage[psi]; if (ps->pid == NO_PID)`。**0x3a87d 即崩溃 RIP**，读 `psi*24+8`（pid 字段） |
| 0x3ac2f | `mov bgpids+8,%edi; call pshash_delindex; mov bgpids+8,%eax; lea 1(%rax),%edx; mov %edx,bgpids+8; ret` | `bgp_getindex` 尾部（jobs.c:815-817）：`pshash_delindex(bgpids.head); return bgpids.head++;`（bgp_resize 以 inline 形式在 0x3ab59–0x3ac29） |
| 0x3b3ae | `mov bgpids,%rdx; test %rdx,%rdx; je ret`（先查 NULL）后 `call pshash_delindex` | `bgp_delete`（jobs.c:907-942，:922 `pshash_delindex(psi)`）——**该路径有 NULL 防护，可排除** |
| 0x3ab9a | `test edx,edx; mov $0x8000,%eax; cmovs eax,edx` | bgp_resize（jobs.c:784-786）：`nsize_cur = (ps_index_t)js.c_childmax; if (nsize_cur < 0) nsize_cur = MAX_CHILD_MAX;`——**只钳负值，0 穿透**（cmovs=cmov if sign） |
| 0x3abd0 | `cmp edx,esi; jge 3ac19` | bgp_resize（jobs.c:795）：`if (bgpids.nalloc < nsize_cur && bgpids.nalloc < nsize_max) <allocate>`——`nsize_cur==0 && nalloc==0` 时 `0<0` 恒假 → **不分配** |
| 结构布局 | `lea (%rax,%rax,2),shl $3`（条目 24B）、bucket_next/prev/pid/status、`bgpids{storage+0, head+8, nalloc+12, npid+16}` | jobs.h:173-190 `struct pidstat{ps_index_t bucket_next; ps_index_t bucket_prev; pid_t pid; bits16_t status;}`、`struct bgpids{struct pidstat *storage; ps_index_t head; ps_index_t nalloc; int npid;}`——pid 位于条目 +8 ✓，`NO_PIDSTAT=(ps_index_t)-1` = 0xffffffff ✓ |

两次崩溃 RIP 同、寄存器全 0 一致（SPEED-SIGSEGV-LOOP.md 记录）→ 确定性 NULL，非竞争残留。

## 3. bash 源码证据链（bash-5.3；= bash-5.3.3-r1 减去不相关补丁，行号有效）

1. **崩点**：`pshash_delindex`（jobs.c:871-891）
   ```c
   ps = &bgpids.storage[psi];            /* storage==NULL, psi==0 → ps == NULL */
   if (ps->pid == NO_PID)                /* jobs.c:875 附近 → 读 *(NULL+8) = VA:0x8 */
     return;
   ```
   无 storage 空指针防护。调用者两处：`bgp_getindex`（jobs.c:815，**无防护**）与 `bgp_delete`（jobs.c:922，其函数入口 jobs.c:909 附近有 `if (bgpids.storage == NULL) return;`，排除）。

2. **表为何为空**：`bgp_resize`（jobs.c:767-808）
   - jobs.c:772-779：`nalloc==0` 时清空 hash、`bgpids.head = 0`（storage 保持 NULL）；
   - jobs.c:784-786：`nsize_cur = (ps_index_t)js.c_childmax; if (nsize_cur < 0) nsize_cur = MAX_CHILD_MAX;` —— **0 不受限流钳制**；
   - jobs.c:795：`if (bgpids.nalloc < nsize_cur && bgpids.nalloc < nsize_max)` —— `0 < 0` 假，**跳过 xrealloc**；
   - jobs.c:805-806：`else if (bgpids.head >= bgpids.nalloc) bgpids.head = 0;` —— head=0。
   即 **nsize_cur==0 ⇒ storage 永远 NULL**。

3. **入口**：`bgp_getindex`（jobs.c:810-817）
   ```c
   if (bgpids.nalloc < (ps_index_t)js.c_childmax || bgpids.head >= bgpids.nalloc)
     bgp_resize ();                      /* nalloc==0、head==0 → 进入但不分配 */
   pshash_delindex (bgpids.head);        /* jobs.c:815 → NULL+8 读，SIGSEGV */
   return bgpids.head++;
   ```

4. **触发点**：`bgp_add`（jobs.c:838 `psi = bgp_getindex();`）由 `delete_job` 回收 **J_ASYNC** 作业时调用（jobs.c:1503-1506，dflags 不含 `DEL_NOBGPID` 时 `bgp_add(jobs[job]->wd->pid, ...)`）。

5. **T3 的 `wait` 路径**：`wait`（无参）→ `wait_for_background_pids` → `cleanup_dead_jobs`（jobs.c:1303-1327：`IS_NOTIFIED(i)` 或 `IS_FOREGROUND(i) && !job_killed_by_signal(i)` 的 DEADJOB → `delete_job(i, 0)`）→ §4 的 bgp_add → 崩。

6. **js.c_childmax 的来源**：`set_maxchild`（jobs.c:5404-5426）
   ```c
   lmaxchild = getmaxchild ();                       /* sysconf(_SC_CHILD_MAX) */
   if (lmaxchild < 0 && errno == 0) lmaxchild = MAX_CHILD_MAX;
   if (lmaxchild < 0) lmaxchild = DEFAULT_CHILD_MAX;
   if (nchild < lmaxchild) nchild = lmaxchild;
   else if (nchild > MAX_CHILD_MAX) nchild = MAX_CHILD_MAX;
   js.c_childmax = nchild;                           /* nchild=0, lmaxchild=0 → 0 */
   ```
   **只处理负值（indeterminate=-1）不处理 0**。调用点：`initialize_job_control`（jobs.c:4874）、`mark_dead_jobs_as_notified`（jobs.c:5233）、`sv_childmax`（variables.c:6512-6524，读 `CHILD_MAX` 环境变量）。
   `getmaxchild`（lib/sh/oslib.c:270-288）= `sysconf(_SC_CHILD_MAX)`，结果缓存于 static `maxchild`。

## 4. musl 接口语义（合规，但把 0 如实传回）

musl 1.2.5 `src/conf/sysconf.c`：
- :32 `[_SC_CHILD_MAX] = RLIM(NPROC),`（RLIM(x) = -32768 | RLIMIT_x）；
- :178-183 `getrlimit(values[name]&16383, &lim); if (lim.rlim_cur == RLIM_INFINITY) return -1; return ...lim.rlim_cur;`

`rlim_cur==0` 原样返回 **0**。POSIX 规定 `_SC_CHILD_MAX` 可返回 {min} 值或 indeterminate（-1），0 作为「可创建 0 个子进程」的如实上报虽刁钻但不违规；musl 1.2.5 的 `getrlimit` 为直通 syscall，无二次加工。**musl 侧无缺陷**，是链条的传导环节。

## 5. 跨边界触发源：StarryOS 内核 rlimit 默认值缺口（只读取证，未改内核）

`os/StarryOS/kernel/src/task/resources.rs:53-71` `impl Default for Rlimits` 显式设置的只有：
- RLIMIT_STACK = 8 MiB、RLIMIT_NOFILE = `AX_FILE_LIMIT`（1024）、RLIMIT_DATA = u64::MAX、RLIMIT_MEMLOCK = 8 MiB、RLIMIT_MSGQUEUE = 819200、RLIMIT_RTTIME = u64::MAX；
- **其余槽位（含 RLIMIT_NPROC=6）保持 `Default::default()` = `Rlimit { current: 0, max: 0 }`**；
- `syscall/resources.rs:150` `proc_data.rlimit(resource)` 直接把该值经 getrlimit 返回用户态。

对照：Linux `INIT_RLIMITS` 会给 RLIMIT_NPROC 非零默认（约 max_threads/2），RLIMIT_CPU/FSIZE/AS/CORE 等也不为 0。**StarryOS 的 rlimit 零默认值是本 bug 的跨边界触发源**——注意性质：这不是内核内存腐蚀/堆 bug，是内核默认策略缺口，与同战役内核堆腐蚀问题（小整数落指针槽）**互相独立**：本崩溃指针恒为 NULL（表未分配语义），不是被腐蚀的指针。

## 6. 反竞争假设与历史纠偏

- **排除「xrealloc-vs-SIGCHLD 竞争 UAF」**：`bgp_clear`（唯一 free storage 的地方）只在 `wait_for_background_pids` 尾部与 `delete_all_jobs` 路径调用，均非 SIGCHLD handler 的异步上下文；且崩溃寄存器 6 例全 0、每次必崩，不符合竞争形态。**storage 从未被释放过**——这是「未分配即使用（NULL-deref）」，不是 use-after-free。
- **排除 bgp_delete 路径**：该函数入口有 `if (bgpids.storage == NULL) return;`（jobs.c:909 附近，反汇编 0x3b34b 亦证），空表不可能走到 `pshash_delindex`。
- **排除内核堆腐蚀**：见 §5 尾注；无跨边界证据，默认独立问题。
- 命名纠偏：「bgpids UAF」应更正为「bgpids NULL-deref（表未分配）」；bash 为动态链接 musl 而非静态。

## 7. 触发矩阵：为何 T3 崩、其他不崩

| 测试 | 路径 | 结果 | 原因 |
|---|---|---|---|
| T3 `bash -c 'true & wait'`×100 | wait → wait_for_background_pids → cleanup_dead_jobs → **delete_job(J_ASYNC, 0)** → bgp_add → bgp_getindex → NULL+8 | **崩 99-100/100** | 唯一经 `delete_job`（无 DEL_NOBGPID）回收 async 作业的路径，必触 bgp_add |
| T1 `bash -c 'cmd &'`（无 wait） | shell 退出 → delete_all_jobs(..., DEL_NOBGPID) + bgp_clear | 不崩 | DEL_NOBGPID 明确跳过 bgp_add |
| T4 空 `wait` | 无 async 作业可回收 | 不崩 | 无 bgp_add |
| T6 `kill -0` 轮询 + 退出 | 同 T1 退出路径 | 不崩 | 同 T1 |
| T5 busybox ash `&`+wait | busybox 自有作业表实现 | 不崩 | 非 bash bgpids |

高频解释收口：**99-100/100 不是概率问题而是必然性问题**——只要 T3 的任一迭代走完「async 作业被 wait 回收」，就 100% 崩；唯一「不崩」的一次大概率是脚本在首个 async 回收前终止/未及回收（例如信号或超时截断），与「时序窗口」无关。fork 风暴的作用只是让 async 作业与 wait 回收事件高频出现，从而稳定命中。

## 8. 最小修复草案（只写方案，不动码）

按「改动最小、风险最低、可独立验证」排序：

1. **【首选·bash 补丁级】`bgp_resize` 把 0 视为不限**：jobs.c:785 `if (nsize_cur < 0)` → `if (nsize_cur <= 0)`（等价语义：`_SC_CHILD_MAX` 不可依赖时回退 MAX_CHILD_MAX）。
   - 风险：低。仅改变 `js.c_childmax==0` 的退化行为（当前该行为 100% 崩溃，无「正确行为」可破坏）；`MAX_CHILD_MAX`(32768) 硬顶不变。
   - 备选等价点：`set_maxchild`（块 jobs.c:5412-5414，检查行 5413）把 `lmaxchild < 0` 检查扩为 `<= 0`（顺带修 `js.c_childmax==0` 对其它消费方的影响，如 `mark_dead_jobs_as_notified`）——覆盖面更大，仍是一行级。
   - 向上游建议报 bug-bash：bash 应对 `_SC_CHILD_MAX` ∈ {0, -1} 都走默认值。

2. **【零补丁·立即可用的环境 workaround】** guest 测试环境 `export CHILD_MAX=32768`（bash 变量）：`sv_childmax`（variables.c:6512-6524）→ `set_maxchild(32768)`，走 `else if (nchild > MAX_CHILD_MAX)` 钳制后 `js.c_childmax = 32768` → bgp_resize 正常分配。
   - 风险：低但覆盖面有限：只影响设置变量之后启动的 bash；DSH bash 工具每次起新 shell，恰好覆盖 T3 场景。可作为 A/B 实验的最快验证变量（`CHILD_MAX=32768 bash -c 'true & wait'`×100 应 0 崩）。

3. **【内核侧·归属内核 agent，建议另立 issue】** `Rlimits::default()`（os/StarryOS/kernel/src/task/resources.rs:53-71）为 RLIMIT_NPROC（及 RLIMIT_CPU/FSIZE/AS/CORE 等零默认槽）填 Linux 语义默认值（NPROC ≈ max_threads/2 或 RLIM_INFINITY）。
   - 风险：中。改变全系统 fork 限制语义，需与 fork 失败/ENOMEM 返回语义对表；属内核策略变更，不应由本审计单方面落地。**注意：即使不修内核，修 bash 侧（方案 1）也足以根治 T3**；反之仅修内核也能断链。两处都修是纵深防御。

4. **【不建议】musl 侧**：sysconf 把 rlim_cur==0 转译为 -1 会破坏「0 是合法上限」的如实语义，且影响面为全部 musl 程序；不动。

## 9. 验证建议（供 lead 派 A/B 实验；本 agent 未跑 QEMU/串口）

1. guest 内 `export CHILD_MAX=32768` 后跑 T3×100：预期 0 崩（workaround 生效验证）。
2. 打方案 1 补丁后 T3×100：预期 0 崩，dmesg 不再出现 `VA:0x8 READ | USER`。
3. 反向验证诊断链：guest 内 `bash -c 'ulimit -u unlimited; true & wait'` 之类不可用（`ulimit -u` 设 NPROC 会被 0-max 卡住）；可用 `bash -c 'echo $BASH_CHILD_MAX'`…（无直接内省），建议改用 strace/ltrace 级确认 `getrlimit(RLIMIT_NPROC)` 返回 0（若 guest 具备）。
4. 回归：T1/T4/T5/T6 保持不崩（bgp_add 不再到达 NULL 解引用后，T3 也不崩）。

### 9.5 修复草案（review-ready，未应用）与 A/B 验证方案（2026-12-21 追加）

按 lead 续活要求（模式照 PARKGEN-FIX-DRAFT.patch：**只存 .patch 不应用**——fix-tlb2 soak A/B 判定点前动源码=污染实验）落三条修复路线的具体草案。产物（均在本目录，均为纯 unified diff，`git apply --check` 验证通过但**未应用**、工作树未动）：

- `BGPIDS-FIX-BASH.patch` —— bash `jobs.c` 双 hunk：
  - **Hunk 1（崩溃点最小修复，jobs.c:785）**：`if (nsize_cur < 0)` → `if (nsize_cur <= 0)`——`js.c_childmax==0` 时不再得到「表容量 0 → 永不分配」，回退 MAX_CHILD_MAX(32768)。
  - **Hunk 2（根因归一，jobs.c:5413）**：`set_maxchild` 里 `if (lmaxchild < 0 && errno == 0)` → `if (lmaxchild <= 0 && errno == 0)`——把 `getrlimit(RLIMIT_NPROC).rlim_cur==0`（musl `sysconf(_SC_CHILD_MAX)==0`）与 indeterminate(-1) 同等对待。注意该函数在 `getmaxchild()` 前有 `errno = 0;`，故 `errno==0` 判定可靠。
  - 两 hunk 可独立取舍（Hunk 1 足以止崩；Hunk 2 才修 `js.c_childmax==0` 本身，连带修 jobs.c:858 `bgpids.npid > js.c_childmax` 与 jobs.c:5237 `ndeadproc <= js.c_childmax` 的语义）；建议同取，纵深防御。
  - **行号漂移声明**：目标源 = bash-5.3（GNU）= Alpine bash-5.3.3-r1 内容（guest `/bin/bash` "5.3.3(1) release"）；bash53-001 只改 `jobs.c:3539`（posix `wait -n` 加 `(flags & JWAIT_WAITING) == 0`）、002 只改 `lib/sh/anonfile.c`、003 只改 `subst.c`/`tests/quotearray.right`——**均不触碰 jobs.c:782-790 与 jobs.c:5406-5418 的上下文**，两 hunk 对 bash-5.3 与 bash-5.3+001..003 均零漂移。
- `BGPIDS-FIX-RLIMIT.patch` —— `os/StarryOS/kernel/src/task/resources.rs`：`Rlimits::default()` 补齐 Linux 语义默认值 + 新增 `AX_NPROC_LIMIT: u64 = 8192` 常量 + 扩展单测断言。**取值出处**（Linux v6.6）：
  - `include/asm-generic/resource.h` `INIT_RLIMITS`：`RLIMIT_CPU/FSIZE/RSS/AS/LOCKS = {RLIM_INFINITY, RLIM_INFINITY}`；`RLIMIT_CORE = {0, RLIM_INFINITY}`；`RLIMIT_NPROC/SIGPENDING = {0, 0}`（初始种子！）；`RLIMIT_NICE/RTPRIO = {0, 0}`（照抄，维持现状）。
  - `kernel/fork.c` `fork_init()`：`init_task.signal->rlim[RLIMIT_NPROC].rlim_cur = max_threads/2; ...rlim_max = max_threads/2;`，`RLIMIT_SIGPENDING = RLIMIT_NPROC`——即 **Linux 自己也靠 fork_init 这一步才把 {0,0} 补成非零**，StarryOS 缺的正是这一步（对照 musl：`sysconf(_SC_CHILD_MAX)` 透传 `getrlimit(NPROC).rlim_cur`；对照 procps：`ulimit -u` 直读该值，0 显示为 0 会被脚本当「无进程额度」）。
  - `AX_NPROC_LIMIT = 8192`：StarryOS 无 max_threads 概念，取有限正值即可（bash 侧另有 MAX_CHILD_MAX=32768 硬顶；NPROC 语义上是「每用户可创建进程数」的软/硬限额，将来内核加 fork 限流时可再对表）。
  - **风险：低**。全内核 grep：`RLIMIT_NPROC/AS/CPU/FSIZE/CORE/RSS/LOCKS/SIGPENDING` **零执法点**（仅 STACK/DATA/NOFILE/MEMLOCK/MSGQUEUE/RTTIME/NICE/RTPRIO 有引用），本补丁只改变 getrlimit 观测值与用户态推导（bash 表容量、`ulimit -u` 显示等），不改变任何内核行为。若未来内核为这些槽加执法，需按「真限额」重新评审 8192 与 ∞ 的取值。
- `BGPIDS-FIX-DRAFT.patch` —— 上面两份 diff 的合并 review 单文件（含两份出处/风险 preamble）。分向验证命令见文件头：仓库内 `git apply --check --include='os/StarryOS/kernel/src/task/resources.rs'`；bash 树内 `git apply --check --include='jobs.c'`。
- 三份补丁的 `git apply --check` 实测结果（2026-12-21，**未 apply**）：BGPIDS-FIX-BASH.patch @ /tmp/bgpids-src/bash-5.3（bash-5.3 原版树）= PASS；BGPIDS-FIX-RLIMIT.patch @ /workspace/tgoskits = PASS；BGPIDS-FIX-DRAFT.patch 两个 --include 分向 = PASS。

#### A/B 验证脚本方案（交 A/B 执行 agent；本 agent 未跑 QEMU/串口）

约定：三条路线全部**等 fix-tlb2 soak A/B 判定点后**才可应用（应用本身也交给对应 owner：bash 补丁=本战役、内核补丁=内核 agent）；每臂 = T3 模式 `bash -c 'true & wait'` × 100，判据 = **exit=139 计数** + dmesg `VA:0x8` READ|USER 新增条数；建议 3 轮取稳定值。

```sh
# 夹具 t3_arm.sh —— 计数 SIGSEGV 退出码 139 与 dmesg 差分
run_t3() {  # $1 = arm label, $2 = 被测命令行
  before=$(dmesg | grep -c 'VA:0x8')
  fail=0
  for i in $(seq 1 100); do
    bash -c "$2"
    [ $? -eq 139 ] && fail=$((fail+1))
  done
  echo "$1: SIGSEGV=$fail/100 dmesg_delta=$(( $(dmesg | grep -c 'VA:0x8') - before ))"
}
```

| 臂 | 环境准备 | 被测命令行（$2） | 预期 |
|---|---|---|---|
| A 基线对照 | guest 原 `/bin/bash` | `true & wait` | **≈99-100/100 崩**（历史 90/100、100/100×2 口径见 §1 双口径注记） |
| B CHILD_MAX workaround（零补丁） | 同 A | `CHILD_MAX=32768; true & wait` | **0/100** |
| B' 副形态 | 同 A + 外层 `export CHILD_MAX=32768` | `true & wait` | 0/100（若仍崩=环境导入未触发 `sv_childmax`，记录为已知差异，不影响定罪） |
| C bash 补丁版 | bash-5.3.3-r1 源 + `BGPIDS-FIX-BASH.patch` 编译（musl 动态），原 bash 备份 `/bin/bash.orig` 后替换 | `true & wait` | **0/100** |
| D 内核补丁版（内核 agent 领取） | 打 `BGPIDS-FIX-RLIMIT.patch` 重建 guest，**原版 bash** | `true & wait` | **0/100** |

- 臂 B 细节：`CHILD_MAX=32768` 必须在 bash **内部赋值**（`sv_childmax` 是赋值钩子；环境导入是否触发未验证，故主形态用脚本内赋值——赋值后 `set_maxchild(32768)`：`nchild=32768` 不小于 `lmaxchild=0`、不超过 MAX_CHILD_MAX → `js.c_childmax=32768`）。
- 臂 D 反向断言：新内核 guest 内 `bash -c 'ulimit -u'` 应显示 8192（替代原 0）；这是链条第 1 环的直接运行时确认（补 §11 局限中「未做运行时确认」的缺口）。
- 预期矩阵收口：A≈100 fail，B=B'=C=D=0 fail。异常分支：B≠0 而 C=0 → 仅 workaround 路径问题（预期内差异）；C≠0 → Hunk1/Hunk2 之外还有第二崩溃路径，回查 §2 反汇编（`bgp_getindex` guard jobs.c:812 与 `bgp_resize` 分配 guard jobs.c:795 已在 Hunk1 覆盖，理论上不存在）；D≠0 → RLIMIT_NPROC 非唯一触发源，回查 §3 条件 3（`sysconf` 返回 0 的另一种来源）。

## 10. 证据物清单（均在 remote 主机 /tmp，临时产物）

- `/tmp/sigsegv-bin/bash`：从崩溃现场（dmesg core dump）提取的 guest bash，版本 `5.3.3(1) release`，动态链接 musl；反汇编证据来源。
- `/tmp/bgpids-src/bash-5.3/`：上游 bash-5.3 原版源码（行号引用来源）。
- `/tmp/bgpids-src/bash53-001..003`：官方补丁（已核对不含 bgpids 改动）。
- `/tmp/apkfetch/bash-5.3.3-r1.apk` + `APKINDEX`：guest bash 的 Alpine 包来源证明。
- `/tmp/sigsegv-bin/{bash.d,pc2off.txt}`：反汇编/地址映射（先前 REPRO 工作区产物）。
- 溯源修正（cross-audit CONSISTENCY-REVIEW.md 39f9802f3）：早期引用的 verify-artifacts/REPRO-RESULTS.md **并不存在**，崩溃寄存器（RIP=0x41499d 等 6 例）原始记录未落档、系任务书/历史转录。可实测溯源的记录：NSPROXY-FIXTLB2-ADDENDUM.md §5.3（回归套件表：T3 ×100 两批 fail=100/100）与 §5.4（T3 判别：签名逐条核对 `VA:0x8 READ|USER`、单发 exit=139、因果链转录自本文 646e4aa43）、SPEED-COW-REAP-FIX-REPORT.md §3.1（T3 90/100，patch2 内核）、verify-artifacts/SPEED-SIGSEGV-LOOP.md（我方 18:50 后自写引用记录；其中 T 变体数字为任务书原文转述，非独立实验）。

## 11. 局限声明

- 未在 guest 运行时复现/验证（单写者制度 + 禁用串口/QEMU）；StarryOS rlimit 默认值结论基于源码静态阅读（resources.rs:53-71、syscall/resources.rs:150），未经 strace 级运行时确认。
- bash 行号以 bash-5.3 原版为准，已用反汇编交叉验证结构布局与钳制逻辑一致；bash53-001 对 jobs.c:3539 的一行改动不影响本文行号。
- T 变体结果数字（T3 99-100/100、T1/T4/T5/T6 不崩等）转述自任务书（原始记录未落档，REPRO-RESULTS.md 不存在），非本次独立实验；T3 另有 90/100 与 100/100×2 历史口径（见 §1 注记）。
