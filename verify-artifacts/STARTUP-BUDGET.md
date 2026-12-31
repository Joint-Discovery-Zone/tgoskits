# 启动全链预算表（startup-budget，task=startup-budget，tree=eef2e439d2f4c843）
# 状态：终稿（冷/热三轮 R0/R1/R2 于 2026-12-19 22:24-23:08 跑完，同口径 loginfo+仪表+TCG；§1/§2 已实测回填）

> 环境标注：**全部 TCG（无 KVM）**，`-cpu qemu64` 纯模式，-smp 6，2G 内存，NVMe rootfs（16GiB ext4 img）。
> **KVM 终审（SPEED-MEASURE §3）：WSL2 嵌套虚拟化未授权（kvm 模块已载但 /dev/kvm open=EPERM，需 Windows .wslconfig `nestedVirtualization=true`+重启 WSL），全部实测跑 TCG。凡绝对毫秒数均按「TCG 实测值」读，不可外推 KVM（TCG 慢 5-20×）；阶段占比/诊断排序不受影响。**
> 被测：dsh-start.sh @ HEAD 55aa5dcf2（自包含；自带 poll.sh/vmpoll.sh/mmbench.c 仪表与 t_start/t_end/t_ready 打点）。
> 测量方法：宿主侧 `bash dsh-start.sh` 逐行墙钟时间戳（speed-run.sh）+ guest 侧 /proc/uptime 打点（t_start/spawn、dsh_ts.log listen/token 行、t_ready）+ vmstat pgfault/pgpgin + node 0.2s 采样（minflt/majflt/utime/stime/syscall/wchan）。

## 1. 启动全链预算表（实测 R1 冷 / R2 热；R0 平衡轮全程 800.3s、DSH 段 706.5s 参照；node 段 ±10s=token 轮询粒度）

| 段 | 边界（dsh-start.sh 标记） | 冷启 R1 | 热启 R2 | 占比(R2) | 可压缩性 |
|---|---|---|---|---|---|
| [0/6] preflight+helper 生成+koffi guard | RUN_START→`[1/6]` | <1 | <1 | ~0% | debugfs 4 次 dump；压缩空间小 |
| [1/6] cargo 构建 | `[1/6]`→`[2/6]` | 24.4 | 24.7 | 3.0% | 增量已优化（cargo 22-25s）；冷构建另计 |
| [2/6] ESP 组装 | `[2/6]`→`[3/6]` | 0.05 | 0.04 | ~0% | 不可压缩 |
| [3/6] QEMU 起 | `[3/6]`→`[4/6]` | 6.0 | 6.0 | 0.7% | 含固定 sleep 4s，可省 ~2-4s |
| [4/6] boot（OVMF+内核+OpenRC+shell 探针） | `[4/6]`→`[4.5/6]` | 14.0 | 14.0 | 1.7% | 已快（printk t≈7.1s）；探针 5s 粒度 ±5s |
| [4.5/6] 仪表上传 | `[4.5/6]`→`[5/6]` | 8.0 | 8.0 | 1.0% | 可并入 rootfs 免上传 |
| [5/6] node 段（spawn→ready） | `[5/6]`→`=== DSH is up` | **682.4** | **730.5** | **89.0%** | **主战场**：三段叠加（§2 终稿§2）；±10s |
| smoke + [6/6] 仪表后处理 | `=== DSH is up`→RUN_DONE | 218.8* | 38.0* | 4.6% | 非启动链，可整体裁剪 |
| **总计**（RUN_START→RUN_DONE） | | **953.8** | **821.3** | 100% | |

## 2. 冷/热二启对比（实测 2026-12-19；冷臂方法=posix_fadvise 逐文件驱逐，见下）

控制变量：
- 宿主页缓存控制：**/proc/sys/vm/drop_caches 宿主只读（EROFS，root 亦然）**→冷臂改 `os.posix_fadvise(POSIX_FADV_DONTNEED)` 逐文件驱逐 rootfs 镜像+starryos.bin+BOOTX64.EFI+starryos.vars.fd（EVICT_BEFORE=1 于 [3/6] 前执行，实测 Cached 2,544,000→2,077,272 kB）——弱于全局 drop_caches，冷启数字按此口径读；**guest 重启≠宿主缓存冷**——每轮 dsh-start.sh 均完整重启 QEMU/guest，变量只有宿主缓存。
- guest 磁盘残留对称：R0 平衡轮统一状态；R1 继承 R0、R2 继承 R1，各含一次完整 DSH 运行痕迹。
- 三轮仪表开销一致（--cpu-prof、pollers），不进冷热比较。
- TCG 下宿主 CPU 负载波动为噪声源（六路并行任务），如实标注。

| 指标 | R1 冷 | R2 热 | 差值 | 判读 |
|---|---|---|---|---|
| node 段（spawn→ready） | 682.4s | 730.5s | −48.1s（冷快 6.6%） | **冷反而快**：方向与 IO/fault-in 假设相反，幅度≈1.2σ（fix-tlb 轮间 σ≈±40s）→ 宿主页缓存/IO 非瓶颈，与 CPU-bound 三段归因一致（n=1/臂，弱结论） |
| banner→ready（+boot≈14s） | ≈696.4s | ≈744.5s | 同上 | 同上 |
| node 段 A/B 分段（spawn→listen / listen→token） | 不可测 | 不可测 | — | dsh_ts.log 0 字节（仪表损坏注记 §2.1） |
| node minflt / majflt（procstat） | 不可测 | 不可测 | — | 同上（procstat.log 0 字节） |
| vmstat pgfault / pgpgin 增量 | 不可测 | 不可测 | — | 同上（vmstat.log 0 字节） |
| mmtelemetry 计数器（幸存口径，终值） | invlpg 1.62M / icache 3.36M / sd 240k | invlpg 1.42M / icache 3.02M / sd 280k | ±7% | 两轮同量级=正常轮间波动（R0：1.36M/2.91M/270k）；serialize=0×3 ✓ |
| mmbench 各项单价 | 不可测（mmbench.log 0 字节） | 不可测 | — | 对照 SPEED-MM-AB before/after 单价（§2.1） |

冷/热预期（SPEED-NODE-STATIC §5 + SPEED-MM）：宿主页缓存冷主要影响文件 fault-in/IO（zod 418MB 物理复制的 68 份、node_modules 1.3GB/94,651 文件、66.9MB 实读）；若冷热差显著 → IO 占比可观；若差小 → 模块编译 CPU（TCG 43×）主导。热启时 host 页缓存已在（R1 刚跑完），预期 R2 的 majflt/短读显著少于 R1。

可选 R3（**已决定归 fix-tlb，不进本序列**）：info 级构建计数器验证轮（mmtelemetry PUB/SD/ISE 对账）；fix-tlb 的 mm-ab「改前」基线轮兼做。

## 2.1 计数器终值、径向对照与仪表损坏注记

**mmtelemetry 计数器终值（三轮，guest uptime 末值；grep 口径幸存）**：

| 轮 | invlpg | batches | leafbatches | serialize | icache | sd shootdowns | sd pages | avg_cyc |
|---|---|---|---|---|---|---|---|---|
| R0 平衡 | 1,360,000 | 788,884 | 571,116 | 0（exec 0） | 2,908,678 | 270,000 | 8,031,184 | 1,633,248 |
| R1 冷 | 1,620,000 | 946,529 | 673,471 | 0（exec 0） | 3,359,578 | 240,000 | 8,155,077 | 1,632,604 |
| R2 热 | 1,420,000 | 830,161 | 589,839 | 0（exec 0） | 3,019,057 | 280,000 | 7,715,432 | 1,666,981 |

与 SPEED-MM-AB after（invlpg 1.72M / batches 1,010,543 / leafbatches 718,840 / icache 3.58-3.59M / sd 峰 230k）同量级 ✓；serialize=0×3=fix2 EXEC 门控语义在位。

**径向对照（spawn→ready，同口径 loginfo+仪表+TCG）**：

| 组 | 各值（s） | 中位 |
|---|---|---|
| SPEED-MM-AB before×3（内核 9c6f0e17） | 766.5 / 790.4 / 750.7 | 766.5 |
| SPEED-MM-AB after×3（内核 641c0378） | 706.2 / 730.4 / 790.2 | 730.4 |
| 本系列 R1/R0/R2（内核 641c0378） | 682.4 / 706.5 / 730.5 | 706.5 |

→ 本系列三值落在 after 分布内、低于 before 中位（−60s/−7.8%），**同口径径向一致** ✓。mmbench 单价（SPEED-MM-AB，before→after）：mprotect_rt_2p_10k 321.7→330.7µs（+2.8%，fix1 预查开销嫌疑）；mprotect_512MB_200rt 0.75→0.68ms（−9.3%，fix2 命中）；mmap_unmap_1p_10k 263.7→262.0µs（平）；faultin_64MB 199.9→230.9µs（+15.5%，query_occupied 多一次页表 walk）。

**仪表损坏注记（本轮重要环境发现）**：AX_LOG=Info 构建下 SIGPROF 内核日志（starry_kernel::task::signal:722，~30Hz）与 console 输出同串口行交错（实证半截行 `cho MMBENCH_EXIT_$?;`；FILEMARK_t_start=0 而 ENDMARK_t_ready=1=随机行丢失）→ **FILEMARK/base64 回传协议被摧毁**：procstat/vmstat/dsh_ts/mmbench/t_start/t_end/t_ready 全部 0 字节，且 MMBENCH_EXIT 等待 grep 自匹配碎行（R0/R2 的 [6/6] 38s 为假快路径，R1 218.8s 才是真跑）。幸存：counters.txt（grep 口径）+ 宿主侧墙钟阶段戳。**后果**：spawn→listen 与 listen→token 分段本轮不可测，node 段用 spawn→ready 合并口径（±10s）。未来修复：guest 开机 `dmesg -n 3` 降 console 噪声或改走网络采集仪表数据。

## 3. 旧内核 ~60s 基线溯源

**结论：不可溯源。** `dsh-openre-deploy-record.md` 不在本宿主。搜索证据（2026-12-19）：
- /workspace 全文 grep `deploy-record|openre|open-re`：仅 nixpkgs OpenResty/OpenRepGrid/openresolv 等假阳性，无记录文件；
- 文件名 glob `*deploy-record*`（/）与 `*openre*`（/root）：0 命中；
- `sudo find /root /home /opt /var -maxdepth 4 -iname '*deploy-record*' -o -iname '*openre*'`：0 命中；
- /var/tmp 内容 grep：0 命中；/home/zeionl 内容 grep：仅 app bundle（textmate 语法表）假阳性。
→ 60s 测的是什么 app/环境无第一手记录，**不与现测做归因对比**（仅作趋势参考：~60s → 234-244s）。

## 4. 六路一致性对账（待各路报告齐后写 SPEED-FINAL-REPORT.md）

待对账文件：SPEED-KERNEL / SPEED-NODE / SPEED-MM / SPEED-DSH / SPEED-MEASURE + 本文件。
已到料（2026-12-19）：SPEED-MM.md ✅、SPEED-DSH-STARTUP-AUDIT.md ✅、SPEED-NODE-STATIC.md ✅（node-profile 阶段①）、SPEED-MEASURE-ANALYSIS.md ✅（env-infra：poll.sh 修复/vCPU idle 扣除/KVM 终审/mmtelemetry 阈值建议）；未到：SPEED-KERNEL、SPEED-NODE 阶段②（分段实测）。
已知需点名的矛盾（见 DSH-SLOW-START-ROOTCAUSE.md）：
1. fix-tlb f85357162「内核 mm 路径 ≤6s」所依赖的 mmtelemetry 计数器从未产出数据（全机 0 命中）；
2. 「vCPU 采样 1.07 核」混杂 idle 烧核（TCG idle 恒烧 ~1 宿主核）与 JS/内核缺页；
3. BOOT-VERIFY「启动期 utime+stime ≈8% 单核」vs「1.07 核全程」互斥——**poll.sh 字段疑点已结案（双方一致）**：字段序号核算正确（${8}=minflt(10)、${10}=majflt(12)、${12}=utime(14)、${13}=stime(15) 对齐无误），且 futex-dig 实证真 bug 是 POSIX sh `$10` 不带花括号展开成 `$1`+字面量 `0`（旧日志 majflt=R0/utime=R2 的 R=state 字符实锤），已修花括号（/tmp/poll.sh + dsh-start.sh:113-131 内嵌段）并自检对账全绿（utime+stime=02:39:45==ps TIME+）。**剩余**：8% vs 1.07 核主体分歧（口径窗口/单位不同）待阶段②分进程数据定案；
4. 历史报告三处「KVM」判读勘误：INTEGRATE2-FINAL-REPORT.md:11、BOOT-VERIFY.md:16、INTEGRATE2-REPORT.md:56——实测环境为 **TCG**（/dev/kvm 不存在，全部 /tmp/qemu*.log 均 `falling back to tcg`）；
5. **1.3M 缺页归因分歧（新）**：guest vmstat pgfault 1.3M×66µs≈86s vs 宿主 node 自身 minflt 154,063→≈10s——1.3M 含轮询 curl/bash/杂项，**mm 段原标「待分进程定案（区间 10-86s）」；**2026-12-19 晚 SPEED-MM-AB A/B 实测：三修复仅回收 ≈2-5%（fix1≈0、fix2≈−2~3%），86-91s 为理想全价高估，区间上界大幅下修**（终稿见 SPEED-FINAL-REPORT §2③）**（net-route 阶段② /proc/PID/stat minflt 定案；判定规则：Δwall≫ΔCPU 且 minflt 平=等待；minflt 线涨=mm 主导）。

## 5. 六路来料对账笔记（本节随来料滚动更新）

### 5.1 SPEED-MM（mm-counters，mmtelemetry 0 次之谜 + mm 总账）
- **0 次根因=日志级过滤**：全机实测内核编译期 `AX_LOG=warn`（banner `log_level = warn`×5/5），mmtelemetry 全走 `log::info!`（components/axcpu/src/cache.rs:134/162/172、os/arceos/modules/axhal/src/cache.rs:672/686）；定级点 os/arceos/modules/axruntime/src/bootstrap.rs:75 `option_env!("AX_LOG").unwrap_or("info")`（编译期）。计数器已编入（DWARF+strings 双证）、挂在真实路径、阈值正常。**AX_LOG=warn 来源已定位（补 SPEED-MM §5）**：scripts/axbuild/src/build/info.rs:673 从 config.log 注入 AX_LOG，preset 默认 Warn（components/ax-config/src/preset.rs:21）——全部 xtask 构建默认 warn；info 级需 `-c` 稀疏 TOML 覆盖 log=info。
- **mm 归因 65-91s**：启动窗 lazy 缺页 ~1.3M（vmstat pgfault 40,904@28s→1,488,226@332s，≈4700/s）× faultin 单价 66-70µs/页 ≈ 86-91s；仅归因 shootdown+cpuid 增量（~50µs/页）≈65s ⇒ 可信区间 65-91s，占 60s→234-244s 回归（≈184s）的 **47-50%**。**⚠️ 按 SPEED-NODE-STATIC §5 修正为「10-86s 待分进程定案」**（见 §4 矛盾 5）。
- 机制（每缺页）：6×INVLPG + 6×cpuid + 5×IPI 往返（-smp 6；alloc.rs:399-415 remap 成功即 gather.invalidate **含全新映射**→cache.rs:255 flush_tlb_range_all_cpus→flush_local :363-372+thunk :419-428）。
- **修复后预测**（fix-tlb mm-ab）：node 段 A 226.2s→**~150-175s**，banner→ready 234-244s→**~170-195s**（降 25-35%）；净省 60-73s（若 mm 段按 86s 全价；若定案在 10s 量级则该预测显著高估，以阶段②为准）。
- **复测校验预测值**（info 级构建；R3 归 fix-tlb）：PUB≈1.3M（≈130 行）、SD≈1.3M（≈130 行）、ISE≈7.8M（每缺页 6×cpuid）、BIGSD 仅单批 ≥65536 页；口径缺口：INV 不含 flush_local/thunk 内 INVLPG（INV≠全部失效次数）。BIGFLUSH 两条 log::info 在现构建被 LLVM 判定不可达整体消除（DWARF 无行表）。

### 5.2 SPEED-DSH-STARTUP-AUDIT（dsh-startup-audit）
- DSH 启动窗（spawn→listen 226.2s）fs 风暴：9,597 open / 11,213 read / 66.9MB / 7,018 文件 / 47,017 statx；package.json 重复读 **915 次**；稳态 148 statx/s=watchFile 轮询。
- **宿主原生 4.7s vs guest 226.2s ≈ 48× 放大**（SPEED-NODE-STATIC 用 CPU 口径修正为 43×：226s/5.29 CPU-秒）；沙箱排除（懒一次性探测、启动期零子进程）、网络排除（connect()=0）。
- §8 建议：guest `--cpu-prof` 步级分解可并入实验（dsh-start.sh 已开 NODE_OPTIONS=--cpu-prof；注意 cpuprofile 退出必须 kill -INT，SIGKILL 丢 profile）；DSH_TELEMETRY_MODE=DISABLED 对比闭环为可选项。

### 5.3 SPEED-NODE-STATIC（node-profile 阶段①，net-route）
- **模块加载图爆炸是应用侧最大单项**：zod 4.6.7 物理复制 **68 份（418MB，node_modules 1.02GB 的 41%）**，每份 ~95 文件 → **4,657/5,456=85.8% 的 LOAD 事件**；两个加载波峰（宿主 2.0-2.5s 峰 1,519/500ms、4.0-4.5s 峰 1,279）全是 zod（preset/插件注册 + plugin-manager 扫描）。node_modules 总量 1.3GB/94,651 文件；206 个 @deepseek-ai 插件包。
- 宿主原生基线（无 TCG，node v24.11.1）：spawn→HTTP 401 wall **4.10s**，CPU 5.29s（1.29 核），minflt 154,063，majflt 0；cpuprofile：0.4-1.8s node-internal 70%+（compileSourceTextModule 0.99s=13.7%）；1.8-4.0s zod 20-29%+cordis；**GC 仅 2.5%——V8 JIT/GC 不是启动主成本**。
- **mprotect/mmap 风暴假设证伪**：strace 显示 mprotect 仅 **624** 次（≈0.13s）、mmap+unmap 1,455 对（≈0.24s），即使 TCG×10 也 ~4s；真正放大源=**statx 47,581 + readlink 7,926（99.96% 失败白探测）+ openat 13,694** 等 8 万次文件探测 syscall × TCG syscall 放大 + 模块编译 CPU。
- **TCG 放大系数 43×**（CPU 口径 226/5.29；wall 口径 55×；与 fix-tlb 采样 1.07 核×226s=242 CPU-秒/5.29≈46× 交叉印证）。
- 三段对账主线（覆盖旧「fs 风暴→缺页」两段式）：**①模块解析风暴（zod 主导，宿主 ≈2.5-3.0s CPU→guest ≈110-140s）+ ②文件探测 syscall 风暴（8 万次×TCG）+ ③内核 mm（每缺页全 CPU shootdown+cpuid；10-86s 待分进程定案）**，无单一大项，合计 ≈120-190s+与 226s 量级吻合。
- 修复建议排序（用户态/构建期）：zod 去重（-85% 模块加载、-418MB）→ bundle 依赖消解析风暴 → 内核侧 fix-tlb（免 shootdown+icache 门控）→ 口径统一 t_start→t_ready。
- 阶段②设计（等串口窗口）：NODE_OPTIONS 加 `--import file:///tmp/count-modules.mjs`（LOAD 钩子分段）+ 核对 poll.sh utime/stime 字段（经核算 ${12}/${13} 已对齐 utime/stime，保持原样）+ /proc/PID/stat minflt 分进程定案 + 对账表模板（段/Δwall/ΔCPU/Δminflt/模块数/内核mm成本）。

### 5.4 分进程 minflt 定案规则（net-route 阶段②，用于矛盾 5）
判定规则：段内 Δutime+stime≈Δwall→CPU 密集；Δwall≫ΔCPU 且 minflt 平→等待/阻塞；minflt 随 wall 线涨→mm 主导。定案后把 §5.1 mm 归因区间收敛为单值并回填 §1 表 node 段 A 的「可压缩性」。

### 5.5 SPEED-MEASURE-ANALYSIS（env-infra，futex-dig）
- **poll.sh $10 展开 bug 结案**（见 §4 矛盾 3）：POSIX sh `$10`=`$1`+字面量 `0`，旧日志 majflt=R0/utime=R2/vsize=11 rss=12 全是拼接垃圾；$8=minflt（<10）一直正确。已修 ${8}/${10}/${12}/${13}/${21}/${22} 花括号并自检（utime+stime 与 ps TIME+ 完全一致、vsize/rss 与 ps 一致）。guest 内旧 /tmp/poll.sh 待下次 dsh-start.sh 上传生效（我的 R0-R2 自动用新版本）。
- **vCPU idle 扣除法**（口径 B 交叉校验）：净启动 CPU = Δ(QEMU utime+stime) − idle_baseline×T_window；idle_baseline 取 guest 完全静默时 3×30s 窗中位数。实测 idle/背景 burn ≈ **1.5-2 核**（per-vCPU：CPU0 0.40/CPU1 0.36/CPU2 0.30/CPU3 0.22/CPU4 0.13/CPU5 0.08+主线程 0.07）。口径 A（首选）= guest 内 node utime+stime 增量÷100，天然已扣 idle。
- **测量污染警告（新）**：当前 guest 串口存在周期性 SIGSEGV 重试循环（`synchronous SIGSEGV memory fault at VA:0x8 READ|USER, rip=0x000000000003b87d`，约 6-56s 一次，父进程=root shell 239；rip 恒定+NULL+8 读，疑某命令入口崩溃重试）——会抬高 idle 基线、污染窗口测量。我的冷/热三轮是完整冷启（dsh-start.sh 重启 QEMU），预期不受此循环污染，但**每轮取证后 grep serial_out 快照计 SIGSEGV 次数做污染检查**，非零即标注。
- mmtelemetry 阈值建议（转 fix-tlb R3）：一次性阈值取证价值低，推荐每 5s 周期快照增量（或阈值降到 1k/100/200 的 boot 取证 profile）；先解日志级（info 或 mmtelemetry 专用 warn 通道）。
