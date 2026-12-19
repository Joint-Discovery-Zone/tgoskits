# SPEED-FINAL-REPORT：启动速度六路对账终稿（task=startup-budget ④，tree=eef2e439d2f4c843）
# 状态：终稿（2026-12-19 晚）——冷/热二启三轮（R0/R1/R2）已实测回填；阶段②分段与 SPEED-KERNEL 仍未到料（标注保留）。

> 全部数字为 **TCG 实测值**（KVM 终审：WSL2 嵌套虚拟化未授权，/dev/kvm EPERM，不可外推 KVM——TCG 慢 5-20×；阶段占比/诊断排序不受影响）。环境：`-cpu qemu64` 纯模式、-smp 6、2G、NVMe rootfs 16GiB、guest node v24.22.3、DSH 0.2.2-rc.5。
> 对账六路：SPEED-KERNEL（fix-tlb，未到料）/ SPEED-NODE（net-route，阶段①静态✅+阶段②分段未到）/ SPEED-MM（mm-counters）/ SPEED-DSH（dsh-startup-audit）/ SPEED-MEASURE（env-infra）/ STARTUP-BUDGET（integrate，本文）。
> **测量口径**：R0/R1/R2 与 fix-tlb mm-ab（before/after 3+3）同口径（loginfo 构建+全套仪表+TCG）；内核 md5 641c0378c68728dee4f722d4b50bc1b1（=fix-tlb after，归因保持）。node 段用 spawn→ready（宿主 token 轮询，±10s）；spawn→listen 分段本轮不可测（仪表损坏，见 §3 注记）。冷臂缓存驱逐=posix_fadvise 逐文件（宿主 drop_caches EROFS 只读），弱于全局 drop_caches。

## 0. 一句话结论

DSH 启动 234-244s（旧内核 ~60s 基线不可溯源、不作归因）中 **≈89-92% 是 node 启动段（spawn→ready 682-731s 同口径实测 / 旧 spawn→listen 226.2s 量级）**；该段无单一大项，是三段叠加：**①模块解析风暴（zod 4.6.7 物理复制 68 份=4,657/5,456=85.8% 模块 LOAD）+ ②文件探测 syscall 风暴（statx 47,581+readlink 7,926（99.96% 白失败）+openat 13,694）× TCG 43× CPU 放大 + ③内核 mm 每缺页全 CPU shootdown+无条件 cpuid**。冷/热二启实测 **冷反快 6.6%（n=1/臂）→ IO/宿主页缓存非瓶颈**，与 CPU-bound 归因一致。内核 mm 侧三修复（fix1/2/3，md5 641c0378）mm-ab A/B 实测仅回收 **≈2-5%**（远低于 SPEED-MM 理想全价预测 60-73s）——**最大可压缩项确认是应用侧 zod 去重（预期模块段 -70%+、磁盘 -418MB）与 bundle 化**，内核 mm 红利已基本收割。

## 1. 启动全链预算表（实测：R1 冷 / R2 热；R0 平衡轮全程 800.3s、DSH 段 706.5s 参照）

| 段 | 冷启 R1 | 热启 R2 | 占比(R2) | 可压缩性（结论） |
|---|---|---|---|---|
| [0/6] preflight+koffi guard | <1 | <1 | ~0% | 小；debugfs 4 次 dump 可缓存 |
| [1/6] cargo 构建（增量） | 24.4 | 24.7 | 3.0% | 增量已优化（cargo 22-25s）；不在启动链优化目标内 |
| [2/6] ESP 组装 | 0.05 | 0.04 | ~0% | 秒级，不可压缩 |
| [3/6] QEMU 起 | 6.0 | 6.0 | 0.7% | 含固定 sleep 4s，可省 ~2-4s |
| [4/6] boot（OVMF+内核+OpenRC） | 14.0 | 14.0 | 1.7% | 已快（printk t≈7.1s）；探针 5s 粒度 ±5s |
| [4.5/6] 仪表上传 | 8.0 | 8.0 | 1.0% | 秒级，可并入 rootfs 免上传 |
| [5/6] node 段（spawn→ready） | **682.4** | **730.5** | **89.0%** | **主战场**：三段叠加（§2）；±10s；spawn→listen/listen→token 分段不可测（§3 注记） |
| smoke + [6/6] 仪表后处理 | 218.8* | 38.0* | 4.6% | 非启动链，可整体裁剪 |
| **总计**（RUN_START→RUN_DONE） | **953.8** | **821.3** | 100% | |

\* [6/6] 含 mmbench 全套：R1 真跑 218.8s；R0/R2 的 38s 为 MMBENCH_EXIT 等待 grep 自匹配碎行的假快路径（仪表损坏，见 §3 注记）。三轮 DSH 段 682.4/706.5/730.5（中位 706.5）。

## 2. node 段三段归因（各路交叉对账）

| 段 | 证据（来源） | 量化 | 折 guest（TCG） | 确定性 |
|---|---|---|---|---|
| ①模块解析风暴（zod 主导） | SPEED-NODE-STATIC §2：zod 68 物理份/418MB=node_modules 41%，4,657/5,456=85.8% LOAD；两波峰（2.0-2.5s/4.0-4.5s 宿主）全是 zod | 宿主 ESM 编译+resolve ≈2.5-3.0s CPU | ≈110-140s | 高（宿主实测+LOAD 钩子） |
| ②文件探测 syscall 风暴 | SPEED-NODE-STATIC §4 strace：statx 47,581+readlink 7,926（99.96% 失败）+openat 13,694+access 5,334=8 万次；**mprotect 仅 624（风暴假设证伪）** | 8 万 syscall × TCG 入口/出口放大 | ≈70-110s（TCG 单耗未测，**阶段②未到料，此项保持估算**） | 中（计数实测，单耗未测） |
| ③内核 mm（每缺页全 CPU shootdown+6×cpuid+5×IPI） | SPEED-MM 机制链（alloc.rs:399-415→cache.rs:255→flush_local/thunk）；**SPEED-MM-AB A/B 实测（before×3/after×3）**：listen 中位 −5.3%、ready −4.7%（弱显著，σ≈±40s）；fix1≈0±噪声（启动负载多为 COW present 零页→私有帧必须全失效，缺位叶仅 111k/2.14M≈5%）、fix2≈−2~3%（JIT RW→RX 照旧序列化=正确）、fix3=0（hlt/wfi 已 99.9% 在用） | 理想全价 1.3M×66µs≈86s；**实测可回收 ≈15-35s（2-5%）** | **已收敛**：可回收 ≈2-5%，其余 mm 成本为不可避免的 COW present 失效与 IPI 唤醒开销（1.3 万次/s/CPU） | 中-高（A/B 实测，n=3+3） |
| ④TCG 放大系数 | 226s/5.29 宿主 CPU-秒≈**43×**（wall 口径 55×；fix-tlb vCPU 采样 242/5.29≈46×） | — | — | 高（三源一致） |

注：③与②不独立（缺页主体是 ①的 7,018 文件 fault-in），已避免重复记账。SPEED-DSH 的 fs 风暴（9,597 open/11,213 read/66.9MB/47,017 statx、package.json 重复读 915 次）与 ①②同源。

## 3. 冷/热二启对比（实测 2026-12-19；R1 冷 / R2 热）

| 指标 | R1 冷 | R2 热 | 差值 | 判读 |
|---|---|---|---|---|
| node 段（spawn→ready） | 682.4s | 730.5s | **−48.1s（冷快 6.6%）** | **冷反而快**：方向与 IO/fault-in 假设相反，幅度≈1.2σ（轮间 σ≈±40s）→ **宿主页缓存/IO 非启动瓶颈**，与 CPU-bound 三段归因一致（n=1/臂，弱结论） |
| banner→ready（+boot≈14s） | ≈696.4s | ≈744.5s | 同上 | 同上 |
| node 段 A/B 分段 | 不可测 | 不可测 | — | dsh_ts.log 0 字节（仪表损坏注记） |
| node minflt/majflt、vmstat pgfault/pgpgin | 不可测 | 不可测 | — | 同上 |
| mmtelemetry 计数器（幸存，终值） | invlpg 1.62M / icache 3.36M / sd 240k | invlpg 1.42M / icache 3.02M / sd 280k | ±7% | 同量级=轮间正常波动（R0：1.36M/2.91M/270k）；serialize=0×3 ✓ |
| mmbench 单价 | 不可测 | 不可测 | — | 对照 SPEED-MM-AB：mprotect_rt 321.7→330.7µs(+2.8%)、mprotect_512MB 0.75→0.68ms(−9.3%)、mmap_unmap 263.7→262.0µs(平)、faultin_64MB 199.9→230.9µs(+15.5%) |

控制变量：三轮完整冷启（dsh-start.sh 重启 QEMU/guest）；冷臂=EVICT_BEFORE=1 于 [3/6] 前 posix_fadvise(DONTNEED) 逐文件驱逐（4 文件；Cached 2,544,000→2,077,272 kB）——**宿主 /proc/sys/vm/drop_caches 只读（EROFS）无法全局驱逐，冷启数字按此弱口径读**；三轮仪表开销一致；SIGSEGV 污染计数（快照 grep）：**R0/R1/R2 均 0 次**，无污染。

## 3.1 仪表损坏注记（重要环境发现）

AX_LOG=Info 构建下 SIGPROF 内核日志（starry_kernel::task::signal:722，~30Hz）与 console 行交错（实证半截行 `cho MMBENCH_EXIT_$?;`；FILEMARK_t_start=0 而 ENDMARK_t_ready=1=随机行丢失）→ FILEMARK/base64 回传协议被摧毁：procstat/vmstat/dsh_ts/mmbench/t_* 全 0 字节；MMBENCH_EXIT 等待 grep 自匹配碎行（R0/R2 [6/6] 38s 假快路径）。幸存：counters.txt（grep 口径）+ 宿主墙钟。**后果**：spawn→listen 分段本轮不可测（§1/§3 均用 spawn→ready 合并口径）。未来修复：guest 开机 `dmesg -n 3` 或网络采集仪表。

## 4. 六路一致性结论

**一致项**：
1. TCG 无 KVM（KVM 终审：WSL2 `/dev/kvm` open=EPERM；9 份 qemu log `falling back to tcg`；旧报告 3 处「KVM」判读勘误：INTEGRATE2-FINAL-REPORT.md:11、BOOT-VERIFY.md:16、INTEGRATE2-REPORT.md:56）；
2. poll.sh 字段结案：真 bug=POSIX sh `$10` 展开 `$1`+`0`（majflt=R0 实锤），已修花括号，自检 utime+stime==ps TIME+；
3. TCG CPU 放大 43-46×（三源一致）；
4. mmtelemetry 全机 0 次（旧轮）=AX_LOG=warn 编译期过滤（bootstrap.rs:75+info.rs:673+preset.rs:21），非计数器 bug；loginfo 构建（-c /tmp/loginfo.toml）后计数器正常出数（本系列 counters.txt）；
5. mprotect/mmap 风暴假设证伪（mprotect 624 次）；
6. **径向一致**：本系列 spawn→ready 682.4/706.5/730.5（中位 706.5）落在 SPEED-MM-AB after 分布（706-790）内、低于 before 中位 766.5（−7.8%），同口径互证 ✓。

**矛盾/待定项（截至终稿）**：
1. ~~内核 mm 归因 10-86s 区间~~ → **已收敛**：SPEED-MM-AB A/B 实测三修复仅回收 ≈2-5%（≈15-35s），86-91s 为理想全价高估；剩余 mm 成本（COW present 失效、IPI 唤醒）为结构性、暂无修复红利；分进程 minflt 定案（SPEED-NODE 阶段②）仍可作最后校验，但已不改变排序；
2. BOOT-VERIFY「8% 单核」vs fix-tlb「1.07 核全程」（口径窗口/单位不同）——待 SPEED-NODE 阶段②同口径数据（未到料）；
3. ~~fix-tlb f85357162「内核 mm ≤6s」vs SPEED-MM「65-91s」~~ → **A/B 实测折中落定**：可回收端 ≈15-35s（2-5%），两端旧数分别高/低估；
4. SPEED-KERNEL 仍未到料（fix-tlb 已交 SPEED-MM-AB 覆盖 mm 侧实测；kernel 侧独立报告仍缺）；
5. 测量污染：guest 周期性 SIGSEGV 重试循环（rip=0x3b87d、VA:0x8 NULL+8 读、父进程=root shell）——**本系列三轮快照 grep 计数均 0**，未受污染；其根因仍属独立 bug；
6. **新增：仪表损坏**（§3.1）——AX_LOG=Info 串口洪泛摧毁 FILEMARK/base64 回传，spawn→listen 分段本轮不可测；修复建议：dmesg -n 3 / 网络采集。

## 5. 修复建议总排序（预期收益 × 落地成本，按实测修正）

| 序 | 措施 | 预期收益 | 侧 | 状态 |
|---|---|---|---|---|
| 1 | **zod 去重**（68 物理份→1，pnpm/overrides/符号链接） | 模块加载 -85%（-4,657 LOAD）、磁盘 -418MB；node 段预期 -70%+ | 应用/构建 | 待做（最大项） |
| 2 | 依赖 bundle 化（esbuild 单文件），消 statx/readlink 解析探测风暴 | 8 万 syscall → 个位数；②段 ≈70-110s 量级 | 应用/构建 | 待做 |
| 3 | 内核 mm 三修复（新映射免 shootdown+icache EXEC 门控+空闲态门控） | **已落地**（内核 md5 641c0378）；mm-ab 实测回收 ≈2-5%（远低于原预测 60-73s） | 内核 | ✅ 已落地（fix-tlb） |
| 4 | mmtelemetry 专用 warn 通道/周期 5s 快照；**仪表数据改 dmesg -n 3 或网络采集**（防串口洪泛毁 FILEMARK） | 可观测性+测量有效性 | 内核/测量 | 建议 |
| 5 | dsh-start.sh 小项：[3/6] 固定 sleep 4s、[6/6] 仪表后处理裁剪、仪表上传并入 rootfs | 数秒 | 测量脚本 | 建议 |

## 6. 遗留与不确定性

- 冷/热各 1 臂：「冷快 6.6%」只到方向性结论（IO 非瓶颈），比值本身不作定量引用；
- spawn→listen 与 listen→token 分段本轮不可测（仪表损坏）；SPEED-NODE 阶段②分段与 SPEED-KERNEL 仍未到料（§4-2/4-4）；
- 旧 ~60s 基线不可溯源（dsh-openre-deploy-record.md 不在本宿主），只作趋势参照；
- 绝对毫秒数均为 TCG 实测值，KVM 下预期显著缩短（比例未测，需 .wslconfig nestedVirtualization=true+wsl --shutdown 后复测）；
- SIGSEGV 重试循环（rip 0x3b87d）未定根因，属独立 bug；本系列三轮未见（计数 0）；
- 本轮仪表开销（--cpu-prof+pollers+mmbench）与极限裁剪版启动时间未测。
