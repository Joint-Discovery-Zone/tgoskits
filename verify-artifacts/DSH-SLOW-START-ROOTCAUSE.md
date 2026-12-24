# DSH 启动慢根因分析（net-route，2026-12-19）

> 全部取证经 remote_ssh_* 在 /workspace/tgoskits 完成，未跑构建/QEMU。

## 一句话结论

**主因是内核 mm 路径的「每事件全 CPU 同步 shootdown + 每 CPU 无条件 cpuid 取指序列化」成本，叠加实测环境根本没有 KVM（全部数据实际跑在 TCG 纯模拟上）的放大**；boot 段 13–15s 完全正常，慢的 234–244s 全部集中在 node/DSH 启动段。fix-tlb 在 f85357162 给出的「排除内核退化、TCG+依赖演变为主因」结论有三处证据缺陷（见下），需要修正。

## 机制根因（代码位置）

**每次 lazy 缺页都会触发一次全 CPU 同步 TLB shootdown**：

- `os/arceos/modules/axmm/src/aspace.rs:825` `handle_page_fault` → `TlbGather::new()` + `backend.handle_page_fault(...)` + `finish_tlb_mutation` → `tlb_quarantine.commit(gather)` → `TlbGather::finish` → `complete_tlb_gather_with(..., ax_hal::cache::flush_tlb_range_all_cpus, ...)`；
- `os/arceos/modules/axmm/src/backend/alloc.rs:399-415` `remap_frame_or_dealloc`：remap 成功即执行 publish 闭包 `|_| gather.invalidate(vaddr.align_down_4k(), PAGE_SIZE_4K)` —— **包括全新映射（not-present→present）**，而 x86 上新映射根本不存在陈旧 TLB 项，这次 invalidate/shootdown 是纯浪费；
- `os/arceos/modules/axhal/src/cache.rs:255` `flush_tlb_range_all_cpus`：`advance_kernel_tlb_generation()` 后对 `KERNEL_TLB_READY_CPUS | 当前 CPU` 调 `flush_tlb_range_on_cpus_with`（:371）：SeqCst fence → 本 CPU `flush_local`（INVLPG + **无条件** `flush_icache_all()`，即 x86_64 的 compiler_fence+cpuid 全序列化）→ **串行**对每个远端 CPU `run_on_cpu_sync(flush_tlb_range_thunk)`（:419-428，远端同样 INVLPG + **无条件 cpuid**）；`run_on_cpu_sync` 定义于 `os/arceos/modules/axruntime/src/ipi_delivery.rs:4`（`ax_ipi::call_on_cpu` 同步 IPI+ack）。

即 **-smp 6 下每次缺页 = 1×本地 INVLPG+cpuid + 5×(远端 IPI 往返 + 远端 INVLPG + cpuid)**。mprotect/mmap/unmap 同理走同一条 shootdown 链——fix-tlb 实测的「mprotect ~100µs 固定成本疑 IPI 屏障」正与此吻合。

## 环境实锤：无 KVM，全部实测是 TCG

- `ls /dev/kvm` → 不存在；
- **所有 9 份** `/tmp/qemu*.log`（2026-12-11 → 2026-12-19）开头均为 `qemu-system-x86_64: Could not access KVM kernel module ... falling back to tcg`；当前存活 QEMU（PID 107261，`/tmp/qemu-dsh.log`）同样回退 TCG，ps 实占 238% CPU（TCG 多线程 + idle 烧核）。
- 因此 `verify-artifacts/INTEGRATE2-FINAL-REPORT.md:11`「accel=kvm:tcg 实走 KVM」、`BOOT-VERIFY.md:16` 标题「KVM」、`INTEGRATE2-REPORT.md:56`「当前 KVM 可用」**三处判读与日志矛盾**——node 的 CPU 密集冷启动在 TCG 下天然慢，且每次 cpuid/INVLPG/IPI 单价都被放大。（本文件即该三处的勘误记录。）

## 量化归因

| 量 | 数值 | 出处 |
| --- | --- | --- |
| banner→DSH ready | 234–244s（旧内核 ~60s） | `verify-artifacts/BOOT-VERIFY.md` |
| 启动窗缺页数 | ≈1.3M（≈4700/s，vmstat pgfault 40904@28s→1,488,226@332s） | BOOT-VERIFY |
| faultin 64MB | 66–70µs/page | mmbench（同环境实测） |
| → 纯缺页开销 | 1.3M × 66µs ≈ **86s** | 推算 |
| mprotect(2页) | 210µs/op-pair（≈105µs/次） | mmbench |
| mmap+unmap(1页) | 167µs/op-pair | mmbench |
| 回归总量 | 60s→244s ≈ 184s；若全摊到缺页 = 142µs/fault，与实测同量级 | |

**最强因果证据**：3973b4f49（publish_new_mapping 补全量序列化）把启动打到 6.5–7.5min，cf8f95e5a 仅收窄序列化就回收到 4min——序列化成本主导启动时间已被这两版内核直接证明，剩余 60s→240s 缺口即「每事件 shootdown + 无条件 cpuid」+ TCG 放大（+ 可能的依赖演变）。

## 对 fix-tlb（f85357162）结论的三处修正

1. **「内核 mm 路径 ≤6s」不成立**：所依赖的 `mmtelemetry` 计数器（`components/axcpu/src/cache.rs:113` `pub mod mmtelemetry`，每 200k invlpg/5k serialize/10k publish 报 `log::info!("mmtelemetry[...]")`）在**全机所有** `/tmp/*.log`、`serial_out.log`、`bridge.log`、`verify-artifacts/` 中出现 **0 次**——计数器从未产出数据，上界无从谈起。
2. **「vCPU 采样 1.07 核」不能排除内核**：这是宿主侧 QEMU 线程占用，混杂 node JS + guest 内核缺页/shootdown + idle 烧核（idle 恒烧 ~1 宿主核）。
3. 两个读数互相矛盾：BOOT-VERIFY「启动期 utime+stime ≈8% 单核」vs「1.07 核全程」（procstat 的 utime/stime 字段解析有 bug）。

## 修复建议（最小收敛）

1. **新映射免 shootdown**：`alloc.rs:284` 的 `gather.invalidate(...)` 闭包只在「替换旧映射」时需要；对 unused→present 的全新 lazy 映射跳过 invalidate（x86 无陈旧 TLB 项）。预期收益最大。
2. **`flush_icache_all()` 按可执行性门控**：`cache.rs:347-353` `flush_local` 与 `:419-428` `flush_tlb_range_thunk` 的 cpuid 序列化目前无条件执行；纯数据缺页/mprotect 不取指，6×cpuid/缺页可全部省掉（仅在改可执行页时保留）。
3. idle 循环 hlt/wfi（fix-tlb 侧，已知项）。
4. 复测前修 `/proc/PID/stat` utime/stime 解析，否则归因数据继续不可用。

## 待集成验证清单

1. **A/B 定位**：同 rootfs+同 app（INTEGRATE2 记「rootfs 未重建」，混杂可控），旧内核 vs 新内核各 3 次取中位数；
2. **事件计数**：调低 mmtelemetry 阈值跑一次启动，抓 `mmtelemetry[...]` 行，事件数 × mmbench 单价 = mm 总账；
3. **对照实验**：临时去掉新映射的 shootdown，跑 faultin_64MB 对比 66µs/page 降幅；mprotect/munmap 同测；
4. mprotect/mmap 调用计数分层（V8 JIT 风暴贡献）；
5. 宿主侧 vCPU 采样须先扣 idle 烧核基线；
6. guest 侧复测口径统一：`verify-artifacts/t_start`→`t_ready`、banner 时间、curl token URL 可用性。

## 遗留问题

- **git push 云端仍阻塞**：远端 /workspace/tgoskits 无 git 凭据（无 credential.helper、无 ~/.git-credentials、无 SSH key），`git push` 报 `could not read Username for 'https://github.com'`；需提供 PAT 或部署 SSH key 后同步（本地 commit 已就绪：HEAD `39e968b17`，分支 `zeionl/dsh-on-starryos`）。
- 未做：内核修改与 QEMU 复测（当前仅分析；改动涉及 axmm/axhal，建议与 fix-tlb 的 cache.rs 改动协调后再动）。
- 「旧内核 60s」基线是否与现测同 app 无第一手记录，A/B 步骤 1 会一并确认。
