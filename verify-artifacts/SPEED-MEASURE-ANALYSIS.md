# SPEED-MEASURE 分析：poll.sh 解析修复 / vCPU idle 基线扣除法 / KVM 终审 / mmtelemetry 阈值建议

日期：2026-12-19。任务：env-infra 测量基建修复（tree-eef2e439d2f4c843「启动速度全量检查」）。
约束遵守：未写 /tmp/serial_in、未重启 QEMU、无 git 操作。改动 = /tmp/poll.sh（宿主 helper）+ dsh-start.sh 内嵌生成段（工作区，未提交）。

---

## 1. utime/stime 解析 bug：根因 + 修复 + 自检对账

### 根因（确定，已宿主复现）
poll.sh 用 `set -- $ST` 后取 `$10/$12/$13/$21/$22`。**POSIX sh 只自动展开 $1..$9；`$10` 展开为 `$1` + 字面量 `0`**，`$12`=`$1`+`2`，`$21`=`$2`+`1`，`$22`=`$2`+`2`。
- `$1` = state（R/S），`$2` = ppid → `majflt=R0 utime=R2 stime=R3`（数字是字面量 0/2/3！不是字段）、`vsize=2351 rss=2352`（= ppid 235 拼 '1'/'2'）。
- `$8`=minflt 一直正确（8<10），故日志里只有 8 号以后字段全坏。
- comm 含空格/括号是烟雾弹：`cut -d')' -f2` 本身对 comm 有效；字段序号按 stat(5) 核对无误。

### 修复
两处同步改（内容相同）：
- `/tmp/poll.sh`（宿主 helper）——整体重写，`${10}` 花括号展开 + 修复说明注释；
- `dsh-start.sh:113-131`（`cat > "$HELPER_DIR/poll.sh" <<'SHEOF'` 内嵌段）——echo 行改 `${8} ${10} ${12} ${13} ${21} ${22}`，并在 SHEOF 头部加同样注释。
- 生效方式：dsh-start.sh 的 `upload_file /tmp/poll.sh`（约 :350）会在下一次 run_* 上传修复版到 guest；guest 里旧 /tmp/poll.sh 在下次运行前保持旧版。

### 自检对账（宿主 QEMU PID=107261，修复版 poll.sh vs ps/top，CLK_TCK=100）
| 项 | poll.sh（修复后） | ps/top | 判定 |
|---|---|---|---|
| utime+stime | 813159+145305=958464 tick = 9584.6s = **02:39:45** | ps TIME+ **02:39:45** | ✅ 完全一致 |
| vsize | 4001923072 B | VSZ 3908128 KiB = 4001923072 B | ✅ |
| rss | 533632..541024 页 ×4KiB ≈ 2.09..2.12 GiB | RES 2.1g | ✅（页→字节换算一致） |
| minflt | 179660..179816 单调增 | — | ✅ 形态正常 |
| majflt | 0 | — | ✅ |
| wchan/iorb | poll_schedule_timeout... / read_bytes | — | ✅ 非空（旧日志恒空是字段错位副作用） |

旧版同进程实测输出对照（复现 bug）：`minflt=173089 majflt=S0 utime=S2 stime=S3 vsize=11 rss=12`（$1='S'、$2=1）。

---

## 2. vCPU idle 基线扣除法（净启动 CPU 时间口径）

**口径 A（首选，guest 内进程 CPU 时间，天然已"扣除 idle"）**
node 自身的 `utime+stime`（修复解析后，guest CLK_TCK=100，stat.rs 以 10ms jiffies 记账）在 [t_start, t_ready] 窗口内的增量 ÷100 = 净启动 CPU 秒。idle 烧核、QEMU/TCG 开销都不进 node 的 utime/stime，无需扣除。

**口径 B（宿主 vCPU 采样扣除法，用于交叉校验）**
```
净启动 CPU = Δ(QEMU 进程 utime+stime)  −  idle_baseline × T_window
```
- `Δ(QEMU utime+stime)`：宿主 /proc/PID/stat f14+f15（= Σ 6 个 TCG vCPU 线程 + QEMU 主线程）。
- `idle_baseline`（核·秒/秒）：guest **完全静默**（无 POLLER、无 workload）时 3×30s 窗口取中位数；每 30s 窗口取 per-thread 采样（/proc/PID/task/*/stat f14+f15）求和。
- 三口径互校：A ≈ B 时测量可信；B 明显大于 A 的差值即 TCG/host 侧开销。

### 实测数据（2026-12-19，guest 非完全静默，见污染警告）
- 30s 全进程窗口：3.80 / 2.21 / 1.56 核（窗口间波动大）。
- per-vCPU 线程 30s burn（jiffies→核）：CPU0 0.40、CPU1 0.36、CPU2 0.30、CPU3 0.22、CPU4 0.13、CPU5 0.08、QEMU 主线程 0.07，合计 ≈ **1.56 核**。
- 结论：idle/背景 burn ≈ 1.5–2 核量级（与此前「idle 循环恒烧 ~1 宿主核」的量级相符，6 vCPU 全有基线但集中在低编号 CPU）。

**⚠️ 测量污染警告**：串口日志里存在周期性 SIGSEGV 重试循环——`Process { pid: ..., parent: TgidNumber(239) } synchronous SIGSEGV memory fault at VA:0x8 READ|USER, rip=0x000000000003b87d`（当前日志 6 次，约 6–56s 一次；父进程 239 = guest root shell）。它抬高 idle 基线、污染窗口测量。做基线测量前须先停掉该循环（属另一问题，建议另立 bug：rip 恒定 0x3b87d、rax/rdi/rsi/rdx 全 0 = NULL+8 读，疑某命令入口崩溃重试）。

---

## 3. KVM 终审（确定结论）

**结论：本环境无法使用 KVM，全部实测跑在 TCG 上；旧报告 3 处「KVM」判读确认勘误。**

证据链：
1. **宿主是 WSL2 虚机**（非裸金属）：`systemd-detect-virt` = `wsl`；内核 `6.18.58.1-microsoft-standard-WSL2`；CPU i9-10900KF（20 线程，/proc/cpuinfo 含 vmx）。
2. **kvm 模块已加载**：`kvm_intel 368640 0 Live`、`kvm 1007616 1 kvm_intel`、`irqbypass 16384 1 kvm`；/sys/module/{kvm,kvm_intel} 存在。
3. **/dev/kvm 默认不存在**（WSL2 无 udev）；手工 `mknod /dev/kvm c 10 232` 成功（crw-r--r-- root）。
4. **root 打开 /dev/kvm 返回 EPERM**（Errno 1；KVM_GET_API_VERSION ioctl 未达）→ 嵌套虚拟化未被授权：WSL2 的 KVM 需 Windows 侧 `%UserProfile%\.wslconfig` 设 `nestedVirtualization=true` 并 `wsl --shutdown` 重启 WSL VM 才通。本环境 EPERM = Hypervisor 未下发嵌套权限。
5. QEMU 命令行 `-machine q35,accel=kvm:tcg -cpu qemu64`：kvm 不可用时回退 TCG（9 份 qemu log "falling back to tcg" 与此一致）。

**代价评估**：TCG 单核 CPU 密集代码慢约 5–20×，6 vCPU 有 MTTCG 并行但无硬件加速；**墙钟启动时间在 TCG 下不可外推到 KVM**（绝对值虚高、阶段占比也可能被解释器开销扭曲）。但 guest 内 tick 口径（utime/stime）反映的是 guest 自身执行量，算法/架构性分析（阶段占比、诊断点排序）仍然成立；结论里凡涉及绝对毫秒数的建议都标注「TCG 实测值，KVM 下预期显著缩短」。

**启用 KVM 的路径（需用户操作，代价与风险）**：Windows 写 `.wslconfig` 加 `nestedVirtualization=true` → `wsl --shutdown`（会杀掉本 QEMU 环境，需重跑整个启动测量）→ 重启后 /dev/kvm 应由 udev/默认节点出现（仍需确认属组权限）→ QEMU 的 `accel=kvm:tcg` 自动走 kvm。若 Hyper-V 端还有嵌套策略限制（企业机），可能仍 EPERM——先小成本验证（mknod+open 测试即本文脚本）再决定是否重建环境。

---

## 4. mmtelemetry 阈值建议（配合 mm-audit/mm-counters）

前提（mm-audit 已定）：0 次出现的根因是**日志级过滤**——banner `log_level = warn` 屏蔽了 `log::info!`（axcpu cache.rs:133），不是阈值本身。因此：

1. **必须先解日志级**（二选一）：
   - 测量期把 banner `log_level` 提到 `info`；或
   - mmtelemetry 专用输出通道/级别（`log::warn!` 或 tracepoint），免得 info 海量刷屏。若怕启动期 info 噪声，可给 mmtelemetry 单独 `mm_telemetry_log_level`。
2. **阈值改法**：现值 200k invlpg / 5k serialize / 10k publish 是一次性阈值，等触发时窗口已过，取证价值低。建议：
   - 启动取证模式：**周期快照**（每 5s 打一行增量计数）替代/叠加一次性阈值；
   - 或降低一次性阈值到 1k/100/200（boot 取证专用 profile）；
   - 阈值做成可配置（bss config / env），避免每轮改代码。
3. 打点语义提醒：threshold 只报「到过」不报「时序」，做启动诊断要用 delta 快照看拐点。

---

## 附：改动清单
- `/tmp/poll.sh`：整体重写（`${10}` 修复 + 注释）。
- `/workspace/tgoskits/dsh-start.sh`：内嵌 poll.sh 段 echo 行 `minflt=$8 majflt=$10 ...` → `minflt=${8} majflt=${10} utime=${12} stime=${13} vsize=${21} rss=${22}`，头部加注释（python 精确替换，1 处）。
- 未 git 提交；guest 端 /tmp/poll.sh 待下次 dsh-start.sh 运行上传生效。
