# dsh-fs 问题：`fs.promises.readFile` 永久阻塞 —— 验证与集成指南

任务：修复 StarryOS 上 DSH `fs.promises.readFile` 永久阻塞（曾用 `readFileSync` 绕过，根因未修）。

## 根因结论（静态分析 + 历史调试记录 + 集成构建实测，已定案）

阻塞**不在** fs/文件系统层：同一进程内 `fs.readFileSync` 读同一文件 62ms 成功
（`docs/tests/dsh-on-starryos-debug-blocker.md`，commit `1ebb6eb92^` 的版本），且
`ax_task_io` 的同步读路径（`pthread_cond_wait` 带 EINTR 重试循环 + deadline/明文
超时兜底）本身完好。

根因是 **libuv fs 线程池的跨线程唤醒丢失**（`uv_queue_work` 的 handoff），
机制上由内核 COW/TLB shootdown 序列化缺陷（内存可见性）触发：

- `post()` 已返回（主线程回到事件循环并空转，见调试记录「主线程 5s 墙钟耗 11.8s
  CPU」），work 已入队、`pthread_cond_signal` 已发出；
- 4 个 libuv-worker 全部 S 状态、始终未执行任务（调试记录「线程池空闲」）；
- 因此唯一自洽解释：`pthread_cond_signal` 的唤醒丢失（等价于「任务没投递进去」）。

musl condvar 的唤醒协议（`/tmp/cond_wait.c`，musl 1.2.5）：waiter 在**自己栈上的
`node.barrier` 字**上 `futex(FUTEX_WAIT|PRIVATE)`（期望值 2），signaller 侧
`unlock(&first->barrier)` = `a_swap(l, 0)` 后 `futex(FUTEX_WAKE|PRIVATE, 1)`。若两侧
对该栈页的**跨 CPU 内存可见性**不一致（signaller 的写落在陈旧视图、waiter 重读到
陈旧 2 再次入睡），唤醒被消费且**永久丢失**——与已知内核 COW/TLB shootdown
序列化缺陷（`prepare_cow_fault` 的 `Transparent(PageOrder(9))` descriptor 交叠、
fork 栈损坏、THP+COW 红线告警）同源：libuv 线程池 worker 是**首次**
`uv_queue_work`（= 首次 `fs.promises` 调用）时惰性创建的，其栈页是刚 COW 的私有页。
内核 futex/park/placement 层静态审查未发现第二个独立缺陷（wake 侧 sticky 值 +
唤醒队列代际校验 + `publish_blocked_from_parking` 原子握手均正确；`check_access`
是地址类型无关的纯 VA 范围检查）。

**实测定案（fix-tlb，集成构建 `f1a16a1a6c0cb4cbb3665bada957a073`，TCG guest）**：
v2 全套 4/4 次 `PASS=8 FAIL=0`（NODE_FS_REPRO_OK），含 T1 v2 —— 即：

- T3 fs.promises.readFile、T5 zlib 线程池、T2 postMessage、T4a/T4b/T6 全绿 →
  原症状随内核修复消失，因果链（内存可见性 → cond 唤醒丢失 → readFile 永久阻塞）
  成立；
- T1（裸 futex，MAP_SHARED 字）v2 全绿 → **无独立内核 futex 唤醒缺陷**，v1 的
  「lost futex wake at round 11/33/36」是测试协议竞态假阳性（见下）。

注意：该集成构建为叠加改动（fix-tlb 的 cache.rs:369/425 + paging.rs:120 取指
序列化 + 他人新增 `flush_icache_all_cpus()` 等），转绿归因到集成构建整体，未做
单一补钉归因。

另一假说（事件完成回路 eventfd/epoll 丢失）被排除：主线程持续空转说明事件循环
不断被唤醒，任何 uv_async 完成都会被投递。

遗留异常：主线程在 epoll 中 100% 空转（不阻塞服务，成因待查，疑为
ax-net `blocked poll` 后 IRQ 重挂问题的另一面，commit `19b56e5a2` 附近）。

## 复现/验证脚本（纯 Node，无需 C 工具链，无需改内核）

`dsh-fs-async-repro.js` —— 6 个带 watchdog 的判别测试，把两条 handoff 拆开：

| 测试 | 覆盖 | 含义 |
|---|---|---|
| T1 Atomics.wait/notify 跨 worker（200 轮） | 裸 futex FUTEX_WAIT/WAKE（MAP_SHARED 字，无 musl cond、无 COW 栈页） | 内核 futex 唤醒本身 |
| T2 worker postMessage 往返（20 轮） | uv_async/eventfd + epoll 完成回路 | 假说 C |
| T3 `fs.promises.readFile` + watchdog | 原症状（线程池 handoff + 完成） | DSH serveStatic |
| T4 `fs.promises.stat` / `writeFile` | 线程池无大块读 IO | |
| T5 `zlib.deflate` 异步（64KB） | 线程池但 worker 内无 fs 系统调用 | handoff vs fs |
| T6 `fs.readFileSync` | 基线，必须恒过 | |

**T1 协议 v2 说明**：v1 的 ack 协议（ack 后 `store 0` 再重新 wait）与下一
round 的「`store 1` + notify」竞态——重新 arm 的旧值可能覆盖新值并烧掉 notify，
在健康内核上伪造「lost futex wake」（v1 实测 3/3 FAIL 即此假阳性）。v2 改为单调
seq-counter 协议（wait 期望值 = 最后观测 seq，入 wait 窗口内的写让
`Atomics.wait` 立即返回 `not-equal`，与 musl cond 的 `seq` 同款手法）：v2 的
round FAIL 才是真·内核侧丢唤醒（worker 的 5s wait 超时故意长于 2s round 预算，
避免静默自愈掩盖丢唤醒）。**v2 实测 PASS ×4，无丢唤醒。**

判定矩阵（已全部走完）：

- **T1（v2）失败** → 内核 futex 唤醒路径坏 → 实测未出现，排除。
- **T1 过 + T3/T5 失败** → cond 栈字/私有页可见性 → COW/TLB 缺陷（fix-tlb 域）。
  **修复前成立、修复后转绿 —— 即本问题的最终判定。**
- **T2 失败** → eventfd/epoll 完成回路坏 → 实测未出现，排除。
- 全过 → 问题已随内核修复消失。

## 集成阶段验证步骤（本智能体未跑内核构建/QEMU；T1-T6 已由 fix-tlb 代跑）

1. ~~跑 dsh-fs-async-repro.js 判别~~ ✅ 已完成（fix-tlb，集成构建 f1a16a1a…，
   4/4 全绿）。新内核构建可回归复跑：把本目录脚本放进 guest，
   `node dsh-fs-async-repro.js`，期望 `NODE_FS_REPRO_OK`。
2. 端到端（待集成阶段补，唯一遗留验证项）：启动 `nohup node
   /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js web --no-open
   --host 10.0.2.15 --port 3080`，host 侧 `curl -i localhost:3080/?token=...`
   应 303，`/`、`/favicon.svg` 应 200（原症状：永久挂起；对照 `GET /nonexistent`
   应 404）。
3. （可选压力）`FS_REPRO_TIMEOUT_MS=3000 node dsh-fs-async-repro.js` 多轮连跑。

串口使用注意：/tmp/serial_in 是共享资源，多 agent 同时推批会互相踩日志
（fix-tlb 实测批外出现过来源不明的 `ROUND_END_1_EXIT=0` 第 4 次运行），推批前
先互相知会。

## 备用 JS 层缓解（已不需要）

把 `dsh-host-frontend-static/lib/index.js` 的两处 `await readFile(...)` 换成
`fs.readFileSync(...)`（历史已验证有效，见 `git show 1ebb6eb92^:docs/tests/
dsh-on-starryos-debug-blocker.md` §3）。内核修复已实测生效，此缓解仅作回退备用。

## koffi SSE4.1 硬编码 治本重建（koffi-rebuild 任务，2026-12-17）

### 症状与根因
guest 用纯 `-cpu qemu64`（SSE2-only）时 DSH 进程 SIGILL。反汇编定位到 koffi.node
（`@koromix/koffi-linux-x64` musl 变体，3.1.1）FFI 分派路径（0x65aef 处 `pinsrq` 等），
.text 内无条件烘入 SSE4.1 指令 173 条。根因是 koffi 包自带构建工具
**cnoke.cjs:320-321** 内嵌 CMake 模板硬编码：

```
set(CMAKE_<lang>_FLAGS_RELEASE "${CMAKE_<lang>_FLAGS_RELEASE} -march=x86-64-v2")
set(CMAKE_<lang>_FLAGS_RELWITHDEBINFO "... -march=x86-64-v2")
```

x86-64-v2 = SSE4.1+SSE4.2+POPCNT 基线。上游预编译产物即由此产出（手写汇编
src/abi/*.S 无任何 SSE4.1，全部为编译器烘入）。

### 修复
`koffi-cnoke-march-x86-64.patch`：cnoke.cjs:320-321 两处 `-march=x86-64-v2` →
`-march=x86-64`（patch 对 3.1.1 原文件 `patch -p0` 干净应用，已验证）。
用 `rebuild-koffi-baseline.sh` 重建两个变体：
- **musl_x64**（guest 生效变体）：Bootlin buildroot x86-64 musl 工具链
  （GCC 13.x + musl 1.2.5，`x86_64-buildroot-linux-musl-gcc/g++`）
- **linux_x64**（glibc）：host gcc 13.3
产物均带 cnoke 输出 `build/koffi/linux_x64/koffi.node`（cnoke 不感知 libc）。

### 验证数据（构建主机，2026-12-17）
| 检查 | 原预编译 musl_x64 | 重建 musl_x64 | 重建 linux_x64 |
|---|---|---|---|
| SSE4.x 助记符（objdump -d 扫描） | 203 | **0** | **0** |
| SSE4.x 原始编码（66 0f 38/3a、REX 变体、f3 0f b8） | 217（16×66 0f 38、183×66 48 0f 3a、18×66 49 0f 3a） | **0** | **0** |
| pinsrq/pcmpistri/popcnt/crc32 | 有（含 0x65aef） | **0** | **0** |
| FFI smoke `add(2,3)=5` | — | **PASS**（rootfs node v24.22.3 + ld-musl 加载器直跑，且只留 musl 候选验证实际加载的就是该产物） | **PASS**（host node v24.11.1） |

安装后复检（rootfs 树 4 处）：md5 与产物一致、SSE4.x 扫描 0 命中。
经真实加载路径复测：`cd /tmp/rootfs-tree/opt/dsh && node -e "require('koffi')..."` →
`KOFFI_FFI_SMOKE_FINAL_OK`。

### 替换位置（rootfs 树，rootfs 镜像即由此打包）
- `/opt/dsh/node_modules/@koromix/koffi-linux-x64/{musl_x64,linux_x64}/koffi.node`
- `/usr/local/lib/node_modules/@deepseek-ai/dsh/node_modules/@koromix/koffi-linux-x64/{musl_x64,linux_x64}/koffi.node`

原文件备份：`/tmp/koffi-backup/koffi-linux-x64/`（含 musl_x64/linux_x64 两个原始
koffi.node 与该包 package.json/index.js）。md5：原 musl_x64=6e21ca2e…、原
linux_x64=b62caa3f…；新 musl_x64=16c05f2f…、新 linux_x64=05199f2b…。

### guest 集成验证步骤（待集成阶段执行）
1. 用已更新的 `/tmp/rootfs-tree` 重建 rootfs 镜像（沿用既有 `mke2fs -d` 流程）。
2. 用**纯 `-cpu qemu64`**（不加 `+sse4.1/+sse4.2/+popcnt`）启动 guest。
3. guest 内 FFI smoke（无需外部 so，直接 bind musl 的 abs）：
   `cd /opt/dsh && node -e "const koffi=require('koffi');const libc=koffi.load('/lib/ld-musl-x86_64.so.1');const abs=libc.func('int abs(int)');if(abs(-5)!==5)process.exit(1);console.log('KOFFI_GUEST_SMOKE_OK')"`
4. 启动 DSH web（原命令），正常对话与命令调用（常规流量即走 koffi FFI 分派路径），确认无 SIGILL。
5. 跑 `verify/dsh-fs-async-repro.js` 全套回归 + `curl` 303/200/404 端到端。

### 备注与不确定性
- 重建产物 DT_NEEDED 变化：原为 `libstdc++.so.6 + libc.musl-x86_64.so.1`，新为
  `libstdc++.so.6 + libgcc_s.so.1 + libc.so`；rootfs 的 `/usr/lib/libc.so → ld-musl-x86_64.so.1`
  存在，加载实测通过（smoke 即证）。
- 未跑 QEMU/内核构建（约束）；guest 端 3-5 步为集成阶段事项。
- 环境死路（记录）：docker 在嵌套环境 overlayfs 挂载被禁不可用；musl.cc 交叉工具链
  （GCC 11.2.1）musl 头缺 statx，编不过 koffi（lib/native/base/base.cc:2955 用 struct statx）。

## GNU bash 安装（install-bash.sh + bash-apks/）

StarryOS guest 是 Alpine/musl，rootfs 只有 busybox ash——DSH 的 bash 工具（模型 shell 执行）
与脚本硬依赖 /bin/bash，缺了会直接调不通。`install-bash.sh` 把 bash 5.3.3 + readline +
libncursesw（Alpine v3.23 x86_64，apk 即 gzip tar）展开进 rootfs 构建树，重建镜像后永久生效：

    sudo ./install-bash.sh /tmp/rootfs-tree   # 后按 deploy 记录 mke2fs -d 重建 rootfs-dsh-live.img

实证（2026-12-19）：guest 内安装后，DSH 会话经 session/prompt 让模型跑
`bash -c 'echo DSH_BASH_OK_20261219 > /tmp/dsh_bash_proof'`，留痕文件与
`GNU bash, version 5.3.3(1)-release (x86_64-alpine-linux-musl)` 均落地，PROOF_DONE 回复正常。

注意两个 API/运行时语义（实测）：
1. `commands/execute` 是**斜杠命令注册表**（Human-command registry，/help 这类），不是任意
   shell 执行；真跑命令要走 session/prompt 由模型调 bash 工具。信封格式：
   `{"type":"client-request","rpcId":...,"method":"session/prompt","payload":{"args":{"request":{...}}}}`。
2. guest DSH 的 bash 工具默认模式报 "Sandbox backend unavailable"（沙箱后端缺失），模型会
   自动改用 danger-full-access 重试并成功；要默认可用需补 DSH 沙箱后端或放开默认策略。
