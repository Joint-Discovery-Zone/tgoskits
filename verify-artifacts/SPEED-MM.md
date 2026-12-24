# SPEED-MM：mmtelemetry 0 次之谜 + 启动期内核 mm 调用量总账（task=mm-counters，tree=eef2e439d2f4c843，2026-12-19）

> 取证方式：宿主静态 + 日志（remote_ssh_* 只读 + 本文件），未写 /tmp/serial_in、未重启 QEMU、未做 git 操作。
> 对账伙伴：STARTUP-BUDGET.md（六路清单里的 SPEED-MM 即本文）。

## 0. 一句话结论

**mmtelemetry 全机 0 次的根因是日志级过滤**：所有实测内核编译期 `AX_LOG=warn`（banner `log_level = warn`），而 mmtelemetry 全部走 `log::info!`——计数器代码已编入内核、挂在真实路径、阈值逻辑正常，只是输出被 warn 级屏蔽。与计数器 bug / 未编入 / 阈值无关。可信静态总账：启动期内核 mm ≈ **65–91s**；fix-tlb mm-ab（新映射免 shootdown + cpuid 门控）修复后预测 ≈ **15–40s**，净省 **≈60–73s**。

## 1. 0 次之谜——证据链（根因判定：日志级）

1. **运行内核 = 被分析二进制**：`starryos.bin` md5 `658e91835bfcbf1aeadd9c358c3f4019` == `starryos.esp/EFI/BOOT/BOOTX64.EFI`（ESP 已同步；dsh-start.sh:17-18 提醒手工同步）== net-route 实测的运行内核 md5。
2. **计数器确实编入**（双证）：
   - DWARF 行表（204MB ELF `starryos`，`objdump --dwarf=decodedline`）：report（components/axcpu/src/cache.rs:132-143）、maybe_report(:146-155)、count_serialize(:178-183)、count_publish(:191-200)、count_flush_batch(:158-160)、count_leaf_batch(:168-170) 均有生成代码行；
   - strings：`mmtelemetry[`、`]: invlpg=`、`pub`/`ser`/`rate` 字面量在 .rodata。
3. **输出被过滤**（实锤三件套）：
   - `os/arceos/modules/axruntime/src/bootstrap.rs:75` `let log_level = option_env!("AX_LOG").unwrap_or("info");` —— **编译期**定级，:84 banner 无条件打印、:98 `ax_log::set_max_level(log_level)`；
   - 全机 10 份日志（/tmp/check.log、check2.log、diag.log、diag2.log、dsh-run.log、dsh-run2-4.log、final.log、libc.log）中 5 个独立 boot banner **全部** `log_level = warn`；
   - **warn 级下 info! 全部消失**：info! 级的 `runtime console active`/`no runtime console`（bootstrap.rs:222/228）在全量启动日志 **0 命中**；而 warn! 级的 `eth0: DHCP acquired address`（net/ax-net/src/service.rs:1123 `warn!("{ifname}: DHCP acquired address {address}")`）可见——同批日志两级对照，过滤生效无疑。
4. **排除项**：阈值正常（1.3M 缺页应触发 pub/sd 各 ~130 行、rate 视 INV 量 0~数行、ser 视 EXEC 转换数）；未见 log-level-* feature 覆盖（否则 banner 与实际行为会不一致）；计数器未死剥（除 §2.3 的 BIGFLUSH 旁支）。

## 2. 计数点审计（链路挂载情况）

**实际链路**：`aspace.rs:825 handle_page_fault` → `backend.handle_page_fault` → `axmm/src/backend/alloc.rs:399-415 remap_frame_or_dealloc`（remap 成功即 `gather.invalidate(vaddr.align_down_4k(), PAGE_SIZE_4K)`——**含全新映射**）→ `finish_tlb_mutation` → `tlb_quarantine.commit` → `axhal/src/cache.rs:255 flush_tlb_range_all_cpus` → 每 CPU `flush_local`（:363-372，INVLPG + **无条件** `flush_icache_all()`）+ 串行 `run_on_cpu_sync(flush_tlb_range_thunk)`（:419-428，远端同样 INVLPG + 无条件 cpuid）。-smp 6 ⇒ **每缺页 = 6×INVLPG + 6×cpuid + 5×IPI 往返**。

| 计数量 | 挂点 | 覆盖什么 | 缺口 |
| --- | --- | --- | --- |
| PUB/PUBX | axcpu paging.rs:157（frame.rs:250/359/363/404 `T::publish_new_mapping`） | 每次新叶发布（≈缺页数）✓ | — |
| SD/SDP/CYC | axhal cache.rs:401/407（flush_tlb_range_all_cpus 内 count_shootdown） | 每次 shootdown（含周期/cycles）✓ | — |
| ISE | arch/x86_64/cache.rs:6（`flush_icache_all()` 入口 `count_icache()`） | **每次 cpuid**，含 flush_local/thunk 的无条件 cpuid ✓ | ISE 本身不触发 report，只随其它 report 显示 |
| INV/BATCH/LEAF | paging.rs:94/110（table.rs:1299/2076 等 flush_batch/flush_leaf_batch） | page-table-generic 的 PTE 变更路径逐页失效 | **不含** axhal flush_local/thunk 内的 INVLPG（asm 直刷）——每缺页 6×INVLPG 不进 INV |
| SER | paging.rs:130（serialize_instruction_fetch） | EXEC 相关区域尾部序列化（cf8f95e5a 后） | 不代表 flush_local 无条件 cpuid |

**结论**：链路挂载基本完备（PUB/SD/ISE 三大路径都有计数），但 INV 与 shootdown 内 INVLPG 之间有口径缺口——用 mmtelemetry 数「失效次数」时须知 INV≠全部 INVLPG。

### 2.3 BIGFLUSH 旁支
`count_flush_batch/count_leaf_batch` 里 `if n >= 10_000 { log::info!("mmtelemetry[BIGFLUSH]: n={} leaf=0|1") }`（cache.rs:161-162/171-172）在 08:06 构建中**整体无生成代码**（DWARF 无对应行 + strings 无 BIGFLUSH/leaf=0/leaf=1），而同函数其它行、report、maybe_report 均在。最可能是 LLVM 证明可达路径 n<10_000 后整体消除（与「每缺页单页 invalidate、无大批量 flush」一致），也可能是死剥。不影响 0 次主结论；但意味着「≥10k 大批量」事件在现内核里被编译器判定不可达。

## 3. 启动期内核 mm 调用量静态总账

**口径与单价**（net-route BOOT-VERIFY + mmbench 同环境：TCG 纯模拟、`-cpu qemu64`、-smp 6、2G）：
- 启动窗缺页：vmstat pgfault 40,904@28s → 1,488,226@332s ≈ **1.3M（≈4700/s）**；
- faultin 64MB：**66–70µs/page**；mprotect(2页)：**210µs/op-pair（≈105µs/次）**；mmap+unmap(1页)：167µs/op-pair。

### 修复前（运行内核：cf8f95e5a 已在 HEAD，序列化收窄至 EXECUTE 相关；但新映射仍全额 shootdown、flush_local/thunk cpuid 仍无条件）

| 项 | 事件量 | 单价 | 小计 |
| --- | --- | --- | --- |
| lazy 缺页（fault-in，含 PTE 安装+publish+shootdown 全链） | ~1.3M | 66–70µs | **86–91s** |
| mprotect | 未计数（估数百~数千） | 105µs | 0.03–0.3s |
| mmap+unmap | 未计数（估数百） | 167µs/op-pair | ~0.05s |
| **合计** | | | **86–91s（全价上限）；若仅归因 shootdown+cpuid 增量（~50µs/页）≈65s ⇒ 可信区间 65–91s** |

对账：60s→234–244s 的回归 ≈184s，缺页价占 **~47–50%**；其余为 TCG 放大 + JS 计算 + IO（与 3973b4f49「publish 全量序列化→6.5-7.5min」/cf8f95e5a「收窄→~4min」的版本对照一致：序列化/shootdown 成本主导已被内核 A/B 直接证明）。
单价张力注记：mprotect 固定成本 ~105µs > faultin 66µs/页——两条路径成本结构不同（单页链 vs 双页+区域逻辑），TCG 负载波动亦有贡献；区间按实测价取，不外推。

**隐含计数器预测值**（供 fix-tlb 以 info 级复测校验）：PUB≈1.3M（≈130 行 pub 报）、SD≈1.3M（≈130 行 sd 报）、ISE≈6×1.3M≈7.8M（每缺页 6×cpuid）、INV≈unmap/protect 页数（不含 shootdown INVLPG）、SER≈EXEC 转换区域数、BIGSD 仅当单批 ≥65536 页。

### 修复后预测（fix-tlb mm-ab = net-route 修复建议 1+2：新映射免 shootdown + cpuid 按 EXEC 门控）

- 新映射缺页（fault-in 主体，估 ≥85%）：免 shootdown 链与全部 cpuid ⇒ 单价 66–70µs → **~10–20µs**（PTE 安装+簿记，TCG）；
- 净省：1.3M × (46–56µs) ≈ **60–73s**；
- 残留：替换映射/CoW/mprotect 类（10–15% ≈ 130–200k 事件）× ~105µs ≈ 14–21s + mmap/unmap ~0.05s；
- 预测 node 段 A（spawn→listen 226.2s）→ **~150–175s**；banner→ready（234–244s）→ **~170–195s**（降 ~25–35%）；
- 计数器预测：PUB 不变 ~1.3M；SD → ~0.15–0.2M；ISE → 仅 EXEC 页转换；INV 不变。

**静态协同审查（mm-ab 设计面，三条注意）**：
1. alloc.rs:399-415 对 unused→present 跳过 `gather.invalidate` 时，需保证 `tlb_quarantine.commit`/`TlbGather` 语义不变（无旧项可留，quarantine 不得残留对该范围的引用）；
2. x86-only 语义：AArch64 break-before-make / RISC-V sfence 语义不同，优化必须按 arch cfg 收窄；
3. **回滚路径别一并跳过**：`rollback_populated_pages`（axmm alloc.rs）回滚的是「曾真实发布的映射」，旧翻译可能已被其它 CPU 观察，必须保留全额 invalidate（当前走 flush_tlb_range_all_cpus→thunk，序列化已被 axhal 修复覆盖）。

## 4. 修复建议（0 次之谜的收敛）

1. **计数器输出改 `ax_println!`（绕过级别过滤）或 `warn!`**；或诊断构建时 `AX_LOG=info` 编译（注意 bootstrap.rs:98 注释：若启用 `log-level-*` feature 则 set_max_level 无效）。
2. 补 INV 口径：flush_local/flush_tlb_range_thunk 的 INVLPG 未进任何计数（每缺页 6×INVLPG）；若要对账「失效总量」需在 asm 刷路径补计数或明确 INV 只代表 table.rs 路径。
3. 用 §3 预测值做复测校验：AX_LOG=info（或 warn! 化）+ 阈值下调（200k/10k→1k）跑一次启动，抓 `mmtelemetry[...]` 行与预测（PUB/SD≈1.3M、ISE≈7.8M）比对，即可把 65–91s 区间收紧。
4. 顺手项：cache.rs:118-119 注释写「Dev-only … Not for commit」，实际已随 f85357162 入库——正式化时改注释或转正式 tracing。

## 5. 不确定性

- mprotect/mmap 事件数无实测（mmtelemetry 无数据所致）；估数百~数千为量级猜测。
- 修复后单价 ~10–20µs/页为推算（缺「纯 PTE 安装」单价锚点；建议 mmbench 加 new-map-faultin 项）。
- 1.3M 缺页中「新映射 vs 替换/COW」比例未实测，按 fault-in 主导假设 ≥85%。
- BIGFLUSH 缺失（优化消除 vs 死剥）未最终分辨；不影响主结论。
- cold/hot 双启（STARTUP-BUDGET R1/R2）未完成；本文单价取单点实测，TCG 负载波动是噪声源。
- 08:06 构建的 AX_LOG 由哪条流水线 export 未定位到具体脚本行（guest-selfbuild.sh:97 默认 warn 是候选；dsh-start.sh 不设 AX_LOG）——经验事实是 10 份日志 5 个 banner 全 warn。
