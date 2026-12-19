# SPEED-FINAL-REPORT：启动速度六路对账终稿（task=startup-budget ④，tree=eef2e439d2f4c843）
# 状态：骨架 + 已定结论；【TO-FILL】= 待实测/待来料补齐（冷/热二启、阶段②分段、SPEED-KERNEL）

> 全部数字为 **TCG 实测值**（KVM 终审：WSL2 嵌套虚拟化未授权，/dev/kvm EPERM，不可外推 KVM——TCG 慢 5-20×；阶段占比/诊断排序不受影响）。环境：`-cpu qemu64` 纯模式、-smp 6、2G、NVMe rootfs 16GiB、guest node v24.22.3、DSH 0.2.2-rc.5。
> 对账六路：SPEED-KERNEL（fix-tlb）/ SPEED-NODE（net-route，阶段①静态✅+阶段②分段【TO-FILL】）/ SPEED-MM（mm-counters）/ SPEED-DSH（dsh-startup-audit）/ SPEED-MEASURE（env-infra）/ STARTUP-BUDGET（integrate，本文）。

## 0. 一句话结论

DSH 启动 234-244s（旧内核 ~60s 基线不可溯源、不作归因）中 **92% 是 node 启动段（spawn→listen 226.2s）**；该段无单一大项，是三段叠加：**①模块解析风暴（zod 4.6.7 物理复制 68 份=4,657/5,456=85.8% 模块 LOAD）+ ②文件探测 syscall 风暴（statx 47,581+readlink 7,926（99.96% 白失败）+openat 13,694）× TCG 43× CPU 放大 + ③内核 mm 每缺页全 CPU shootdown+无条件 cpuid（10-86s，待分进程 minflt 定案）**。最大可压缩项是应用侧 zod 去重（预期模块段 -70%+、磁盘 -418MB），其次内核 mm 修复（fix-tlb mm-ab 预测净省 60-73s，若 mm 定案偏 10s 端则显著高估）。

## 1. 启动全链预算表【TO-FILL：R1 冷 / R2 热列】

（数据源：speed-coldhot.sh 三轮 + speed-analyze.sh；表结构见 verify-artifacts/STARTUP-BUDGET.md §1，实测回填后整体粘贴于此。）

| 段 | 冷启 R1 | 热启 R2 | 占比 | 可压缩性（结论） |
|---|---|---|---|---|
| [0/6] preflight+koffi guard | 【TO-FILL】 | 【TO-FILL】 | | 小；debugfs 4 次 dump 可缓存 |
| [1/6] cargo 构建（增量） | 【TO-FILL】 | 【TO-FILL】 | | 参考 ~24s；不在启动链优化目标内 |
| [2/6] ESP 组装 | 【TO-FILL】 | 【TO-FILL】 | | 秒级，不可压缩 |
| [3/6] QEMU 起 | 【TO-FILL】 | 【TO-FILL】 | | 含固定 sleep 4s，可省 ~2-4s |
| [4/6] boot（OVMF+内核+OpenRC） | 【TO-FILL】 | 【TO-FILL】 | | 13-15s（内核 printk t≈7.1s），已快 |
| [4.5/6] 仪表上传 | 【TO-FILL】 | 【TO-FILL】 | | 秒级 |
| [5/6] node 段 A（spawn→listen） | 【TO-FILL】 | 【TO-FILL】 | ~92% | **主战场**：三段叠加（§2） |
| [5/6] node 段 B（listen→token） | 【TO-FILL】 | 【TO-FILL】 | | ~5s |
| smoke + [6/6] 仪表后处理 | 【TO-FILL】 | 【TO-FILL】 | | 非启动链，可整体裁剪 |

## 2. node 段 226.2s 三段归因（各路交叉对账）

| 段 | 证据（来源） | 量化 | 折 guest（TCG） | 确定性 |
|---|---|---|---|---|
| ①模块解析风暴（zod 主导） | SPEED-NODE-STATIC §2：zod 68 物理份/418MB=node_modules 41%，4,657/5,456=85.8% LOAD；两波峰（2.0-2.5s/4.0-4.5s 宿主）全是 zod | 宿主 ESM 编译+resolve ≈2.5-3.0s CPU | ≈110-140s | 高（宿主实测+LOAD 钩子） |
| ②文件探测 syscall 风暴 | SPEED-NODE-STATIC §4 strace：statx 47,581+readlink 7,926（99.96% 失败）+openat 13,694+access 5,334=8 万次；**mprotect 仅 624（风暴假设证伪）** | 8 万 syscall × TCG 入口/出口放大 | 【TO-FILL：阶段②定】 | 中（计数实测，单耗未测） |
| ③内核 mm（每缺页全 CPU shootdown+6×cpuid+5×IPI） | SPEED-MM：机制链（alloc.rs:399-415→cache.rs:255→flush_local/thunk）；DSH-SLOW-START-ROOTCAUSE | guest pgfault 1.3M×66µs≈86s vs 宿主 node minflt 154k→≈10s | **10-86s【TO-FILL：分进程 minflt 定案（net-route 阶段②）】** | 低-中（区间过宽） |
| ④TCG 放大系数 | 226s/5.29 宿主 CPU-秒≈**43×**（wall 口径 55×；与 fix-tlb vCPU 采样 242 CPU-秒/5.29≈46× 交叉印证） | — | — | 高（三源一致） |

注：③与②不独立（缺页主体是 ①的 7,018 文件 fault-in），定案后防止重复记账。SPEED-DSH 的 fs 风暴（9,597 open/11,213 read/66.9MB/47,017 statx、package.json 重复读 915 次）与 ①②同源（同一次启动的不同切面）。

## 3. 冷/热二启对比【TO-FILL：R1/R2 实测】

（表结构见 STARTUP-BUDGET.md §2。预期：冷热差主要来自文件 fault-in/IO；若差小 → 模块编译 CPU（TCG）主导。控制变量：drop_caches 显式控制宿主缓存、三轮仪表一致、完整冷启排除 SIGSEGV 污染、每轮 grep SIGSEGV 计数。）

## 4. 六路一致性结论

**一致项**：
1. TCG 无 KVM（KVM 终审：WSL2 `/dev/kvm` open=EPERM；9 份 qemu log `falling back to tcg`；旧报告 3 处「KVM」判读勘误：INTEGRATE2-FINAL-REPORT.md:11、BOOT-VERIFY.md:16、INTEGRATE2-REPORT.md:56）；
2. poll.sh 字段结案：序号核算双方一致（${8}=minflt(10)/${10}=majflt(12)/${12}=utime(14)/${13}=stime(15)）；真 bug=POSIX sh `$10` 展开 `$1`+`0`（majflt=R0 实锤），已修花括号，自检 utime+stime==ps TIME+；
3. TCG CPU 放大 43-46×（宿主 CPU 口径、wall 口径、vCPU 采样三源一致）；
4. mmtelemetry 全机 0 次=AX_LOG=warn 编译期过滤（bootstrap.rs:75+info.rs:673+preset.rs:21 默认 Warn），非计数器 bug；
5. mprotect/mmap 风暴假设证伪（mprotect 624 次）。

**矛盾/待定项**：
1. 【TO-FILL】内核 mm 归因 10-86s 区间——分进程 minflt 定案（net-route 阶段②，判定规则：Δwall≫ΔCPU 且 minflt 平=等待；minflt 线涨=mm 主导）；
2. BOOT-VERIFY「8% 单核」vs fix-tlb「1.07 核全程」（口径窗口/单位不同，poll.sh 因素已排除）——待阶段②同口径数据；
3. fix-tlb f85357162「内核 mm ≤6s」与 SPEED-MM「65-91s（全价）」方向性冲突——依赖 mmtelemetry 数据落定（fix-tlb R3 info 级+周期快照）；
4. SPEED-KERNEL 未到料【TO-FILL】；
5. 测量污染：guest 周期性 SIGSEGV 重试循环（rip=0x3b87d、VA:0x8 NULL+8 读、父进程=root shell）——抬高 idle 基线（实测 idle/背景 burn 1.5-2 核，per-vCPU CPU0 0.40→CPU5 0.08），建议另立 bug；冷/热轮完整冷启预期不受污染，每轮 SIGSEGV 计数留证。

## 5. 修复建议总排序（预期收益 × 落地成本）

| 序 | 措施 | 预期收益 | 侧 | 来源 |
|---|---|---|---|---|
| 1 | **zod 去重**（68 物理份→1，pnpm/overrides/符号链接） | 模块加载 -85%（-4,657 LOAD）、磁盘 -418MB；node 段预期 -70%+ | 应用/构建 | SPEED-NODE-STATIC §7 |
| 2 | 依赖 bundle 化（esbuild 单文件），消 statx/readlink 解析探测风暴 | 8 万 syscall → 个位数 | 应用/构建 | 同上 |
| 3 | 内核 mm：新映射免 shootdown + icache cpuid 按 EXEC 门控 | 65-91s→（定案后修正）~15-40s；node 段 226→~150-175s（SPEED-MM 预测） | 内核 | DSH-SLOW-START-ROOTCAUSE / SPEED-MM |
| 4 | mmtelemetry 专用 warn 通道/周期 5s 快照、阈值可配置 | 可观测性（定案成本） | 内核/测量 | SPEED-MEASURE §4 |
| 5 | dsh-start.sh 小项：[3/6] 固定 sleep 4s、[6/6] 仪表后处理裁剪 | 数秒 | 测量脚本 | 本文 §1 |

## 6. 遗留与不确定性

- ③区间 10-86s 未定案前，§5 序 3 的净省预测带 8× 不确定度；
- 旧 ~60s 基线不可溯源（dsh-openre-deploy-record.md 不在本宿主，搜索证据见 STARTUP-BUDGET.md §3），只作趋势参照，不作回归归因；
- 绝对毫秒数均为 TCG 实测值，KVM 下预期显著缩短（比例未测）；
- 【TO-FILL】冷/热比值：文件 fault-in/IO 占比的直接证据；
- 【TO-FILL】SPEED-KERNEL 要点并入；
- SIGSEGV 重试循环（rip 0x3b87d）未定根因，属独立 bug。
