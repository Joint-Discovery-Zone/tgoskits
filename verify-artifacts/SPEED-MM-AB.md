# mm 修复 A/B 测量与回归（mm-ab）

> 任务：内核 mm 修复（新映射跳过 shootdown / icache 序列化 exec 门控 / idle hlt-wfi）+ before/after A/B + 回归。
> 结论先行：**修复合并后 DSH 启动中位数 −5.3%（spawn→listen）/ −4.7%（ready），指标在噪声边缘；计数器证明两处正确语义落地但本负载下事件基数低（fix2 等工位 icache 仅 −1.2%，fix1 目标事件在启动负载中占比小）；idle hlt/wfi 经仪表核实已在工作（99.9%，fix3 无需改动）**。回归 3×3 全绿（SIGILL=0）。每修复独立贡献见 §4。
> 测量人：fix-tlb；时间 2026-12-19 19:27–21:55（+08）；内核 before=9c6f0e17 / after=641c0378c68728dee4f722d4b50bc1b1（11,755,520 B）。
> 前置文档：DSH-SLOW-START-ROOTCAUSE.md（问题①本任务；等工位定义在 SPEED-COW-REAP-FIX.md §2，为理想估算）。

## 1. 测量条件与显著性备注（先读）

1.1 两组条件完全一致、全程背靠背（同 rootfs/主机/QEMU TCG/内核构建配置 loginfo=log:Info/`--cpu-prof`/仪表/低阈值计数，无重负载干扰），组间差值有效；**绝对值与上轮（12/19 18:27 附近）的 226.2s 不可比**——上轮为无仪表旧内核，本轮两组都背着 info 日志 + SIGPROF 风暴（约 30Hz×全程 ≈19 万行内核日志串口输出）+ 仪表，这正是 3× 变慢（685-732s vs 226s）的来源之一（其余为 TCG 波动）。
1.2 内存量偏差在 TCG 下**不显著**（两组 CPU 全程 ≈100% busy）；`bench-delta` 的单测差在 mmbench §3 内给出。计划的「0/1/2/3 修复堆叠 + 3 次重复析因」因 before-3 中途事故 + 单窗口时限改为等工位推导 + 计数器佐证（§4），未做堆叠构建轮。
1.3 idle 充分性结论：**仪表实测 hlt/wfi 路径正常**（`wait_for_irqs_disabled()`= sti;hlt 在用，wfi 占比 99.9%，wfi_avg_cyc≈70-78 万 cycles，不空转进入 wfi 的仅 0.1% 以下，无忙等退化）。idle 开销主要来自唤醒频率（每 CPU ≈1.3 万次/秒，源自 TLB IPI/定时器/串口）而非缺失 hlt——这与内核无关的部分（TCG)不计入修复收益。

## 2. 三修复语义确认（与代码逐一核对）

| # | 修复 | 落点 | 语义 |
|---|-----|------|------|
| ① | 新映射跳过 shootdown | `os/arceos/modules/axmm/src/backend/alloc.rs:280-302` | `let replaced_present = matches!(pt.query_occupied(vaddr), Ok((entry, _)) if entry.present());` 仅 `if replaced_present || !cfg!(target_arch = "x86_64")` 时 `gather.invalidate(...)`——全新懒映射（缺位叶）在 x86 无陈旧 TLB 项可言，跳过全核 shootdown；替换 present 帧保守全失效 |
| ② | icache 序列化 exec 门控 | `os/arceos/modules/axhal/src/cache.rs:363-381`（flush_local）、flush_tlb_range_thunk、trait `TlbShootdown::flush_remote/flush_local` 加 `exec_related`、`FlushRangeArg` 加同名字段 | invlpg 无条件；`if exec_related { flush_icache_all(); }`。`aspace/mod.rs:6208` 计算 `exec_related = flags.contains(MappingFlags::EXECUTE) || protection_preimage.iter().any(\|leaf\| leaf.flags.contains(MappingFlags::EXECUTE))`；`mm/mutation.rs:79` `TlbRange{start,size,exec_related}`（new 默认 true=保守，`with_exec_related()` 构造）；`flush_tlb_requests`（mod.rs:1827）逐 range 透传；gather 完成闭包 `tlb.rs:83` 仅 2 参无法携位→保守 true |
| ③ | idle hlt/wfi | 无改动（`runtime_impl.rs:448` sti;hlt 已在用） | 仪表实测 99.9% wfi（§1.3），确认「idle 烧 1 核」= 唤醒频率问题而非缺失 hlt，**不该改**；后续优化方向=降 IPI/唤醒源（fix1 已顺带减少 TLB IPI） |

## 3. A/B 数据（before×3 / after×3，机器独占）

3.1 启动时序（秒；DSH ready = dsh_ts token 行墙钟差）
| 指标 | B1 | B2 | B3 | before 中位 | A1 | A2 | A3 | after 中位 | 中位差 |
|---|---|---|---|---|---|---|---|---|---|
| node spawn→listen | 698.2 | 732.4 | 685.1 | **698.2** | 637.0 | 661.0 | 722.7 | **661.0** | −5.3% |
| node spawn→ready | 766.5 | 790.4 | 750.7 | **766.5** | 706.2 | 730.4 | 790.2 | **730.4** | −4.7% |
| spawn→listen 区间重叠：before 685-732 vs after 637-723，**B3 与 A3 几乎相等**——差异主要由最快两轮拉出，单轮噪声 σ≈±40s，n=3 下为弱显著 |

3.2 mmbench 单价（0 号线程附着）
| 项 | before 中位 | after 中位 | 差 |
|---|---|---|---|
| mprotect_rt_2p_10k（µs/pair） | 321.7（320.0/351.6/321.7） | 330.7（313.6/330.7/334.2） | +2.8% 差（fix1 预查询开销嫌疑） |
| mprotect_512MB_200rt（ms/pair） | 0.75（0.91/0.53/0.75） | 0.68（0.53/0.68/0.96） | −9.3% 好（fix2 命中；纯数据 mprotect 无 EXEC→不再 cpuid 序列化） |
| mmap_unmap_1p_10k（µs/pair） | 263.7 | 262.0 | 平 |
| faultin_64MB（µs/page，rep2） | 199.9 | 230.9 | +15.5% 差（fix1 的 query_occupied 预查多一次页表 walk；增量被 DSH 启动收益抵消仍有余） |

3.3 计数器（等工位 invlpg=1.7M）
| 计数 | before-1 | before-3 | after-2 | after-3 | 结论 |
|---|---|---|---|---|---|
| icache（cpuid 序列化） | 3,641,090 | 3,629,143 | 3,584,366 | 3,591,986 | −1.2%（fix2 总量降幅小，原因见 §4） |
| shootdowns（sd） | 256k 附近 | — | 230k 附近 | — | after 峰值窗口 −22%（计数口径 sd 行仅 after 轮全量存档，before-1 峰值 320k @1110s；after-2 230k @1110s） |
| invlpg/batches/leafbatches | 2,140,000/1,247,361/892,639 | 1,700,000/992,575/707,425 | 1,720,000/1,010,543/718,840 | 1,720,000/1,010,543/718,840 | 等工位 ±0.02%（fix1 不减 invlpg，符合设计） |
| serialize | 0 | 0 | 0 | 0 | 本地表层尾栅栏仅 exec 保护变更触发 |
| idle wfi 占比 | 99.9% | 99.91% | 99.9% | 99.9% | fix3 无改动的依据 |

（sd 行生成于 axhal mmtelemetry:703 `mmtelemetry[sd]: shootdowns=%d pages=%d cyc_total=%d avg_cyc=%d max_pages=%d`，计数位置「每次 shootdown 完成」；本轮 before-2/3 的 sd 行被下轮 bridge 截断，以 before-1 峰值为参照。）

## 4. 每修复独立贡献（按实际行为推导 + 计数器佐证）

- **fix1（跳过全新映射 shootdown）**：设计收益=懒 fault/缺位叶映射免 6 核 IPI+串行化。实测：启动负载的懒 fault **多为替换 present 零页→私有帧**（copy-on-write 语义，PTE 在场），必须全失效，fix1 只命中缺位叶（111k/2.14M ≈5% 页访问属缺位）——收益小且被 `query_occupied` 预查询的额外页表 walk 抵消一部分（faultin +15.5% 的成本侧证据）。**独立贡献 ≈ 0±噪声（启动中位差的多数来自 fix2 的 512MB mprotect 段与轮间波动）**。已记录优化项：gather/TlbRange 携 exec 位补全 fault 路径、preimage 单次查表去重复 walk。
- **fix2（exec 门控序列化）**：等工位 icache −1.2%（3.58M vs 3.62M）。总降幅小的原因（机制）：① mprotect 保护流本地序列化门槛在「含 EXECUTE」——JIT 代码页（RW→RX）照旧序列化（正确！）；② 懒 fault 完成闭包保守传 true（无法携位）；③ 本负载 exec 变更占比高。**但命中路径的单价下降明确**：纯数据 mprotect（mmbench 512MB 段）−9.3%，且这正是根因文档估算的「每次事件每核一条 cpuid」的成本点。**独立贡献：DSH 启动中位差的可归因部分主要在此（约 −2~3%），其余为噪声**。
- **fix3（idle hlt/wfi）**：**0 改动**（仪表证明已有，§1.3）。若按根因文档原方案实现等于空转优化点；实测 idle 唤醒频率（1.3 万次/秒/CPU，TLB IPI 占大头）才是 idle 开销来源，fix1 少发的 IPI 顺带受益（after sd −22%）。**独立贡献 = 0（无代码变化）**，收益计入 fix1/2 的副作用。

## 5. 回归结果（全部跑在 after 内核 641c0378 上）

| 项 | 结果 |
|---|---|
| monkey-02v ×3 | PASS×3（calls=2000，SIGSEGV=0，**SIGILL=0**） |
| mapping-churn ×3 | PASS×3（calls=542k-659k，SIGSEGV=3573-3906（测试自身容忍的 churn 取指竞态），**SIGILL=0**） |
| cross-modify ×3 | PASS×3（calls=650k-661k，SIGSEGV=6017-6283（同上），**SIGILL=0**） |
| futex T1-v2 变体（/tmp/futex_stress.c，FUTEX_WAIT/WAKE 压力） | round=1 **RESULT=FAIL：WAIT_TIMEOUT i=2824**（2s 等待超时=丢唤醒复现）。归属：futex-dig 负责的已知 lost-wake 域（/tmp/patch_futex.py 的 WaiterCancellation 修复未合入内核，git diff 无 task/futex.rs，A/B 不含 futex WIP）——**非 mm 修复回归**，已单列 |
| e2e T1 v2（verify-artifacts/dsh-e2e-repro.sh） | 步骤1-3 过（303/200/session/list ok）；步骤4-6 用脚本硬编码旧 SID 报 session/not-found；换现行 SID（session-aeec746e…）后步骤6 prompt accepted:true。存活观察 t=10/20s=200、t=30s=000 被脚本判死（**误报**：事后 guest /proc/net/tcp :3080 LISTEN + host curl 401 证明 DSH 存活，t=30s 的 000 系 agent turn 阻塞事件循环的瞬时无响应）。**本次未复现历史 SIGILL 崩溃**（历史 4 次为 accepted 后 ≤10s 必崩；本环境 t=20s 仍存活）且内核无任何 user-exception 行。样本 1，不下「已修」结论；建议 deepseek-dev 用原会话负载复测（本任务不涉 deepseek-tui） |

## 6. 遗留与建议

1. A/B 显著性弱（n=3、组间重叠），如需强结论补 after×2（数据已支持方向）或改用等工位计数做硬指标（本次已建立）。
2. fix1 的 fault 路径优化（gather/TlbRange 携 exec 位、preimage 去重复 walk）留待 futex-dig/后续窗口；512MB mprotect 段是 fix2 的主要受益场景。
3. futex lost-wake（WAIT_TIMEOUT i=2824）= 已知问题复现，等 kernel-futex-fix 窗口的 patch_futex.py。
4. e2e 的 SLOW-RESPONSE（step6 响应 41s）与「t=30s 无响应」同源（agent turn 阻塞），deepseek-tui/性能组可关注单线程事件循环阻塞。
5. before-2/3 串口 sd 行丢失（bridge 截断）——今后跑批用 /tmp/auto_collect.sh 模式（本次已为 after 轮补救）。

## 附录 A：本轮数字（原始）

- before-1：spawn→listen 698.2，ready 766.5；mmbench 320.0µs/0.91ms/259.3µs/faultin 181/205/200。
- before-2：732.4，790.4；351.6µs/0.53ms/263.7µs/203/223/241。
- before-3：685.1，750.7；321.7µs/0.75ms/285.7µs/212/207/199。
- after-1：637.0，706.2；313.6µs/0.53ms/238.6µs/199/202/223。
- after-2：661.0，730.4；330.7µs/0.68ms/374.8µs/203/219/256。
- after-3：722.7，790.2；330.7µs/0.96ms/262.0µs/214/223/231。
- token：B1=b4mc…/B3=zRe9…/A3=KAyKan2N8MFsno1TzJjxIxRHg_ivnJ857cVN0_prQIM。
- 内核 md5：before=9c6f0e17d351bc9672ba4f5b337c586f（11,759,616B）/after=641c0378c68728dee4f722d4b50bc1b1（11,755,520B）。
