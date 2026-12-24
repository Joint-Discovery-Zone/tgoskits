# RUNBOOK-IMPLEMENTATION —「soak 10/10 判定点之后」补丁实施与 A/B 验证运行手册

> 性质：**纯规划产物**（发布工程）。撰写期间零 QEMU / 零串口写入 / 零构建（另一 agent 正在跑 soak A/B 实验，零 CPU 干扰要求）；本文只整合 verify-artifacts/ 既有材料，不新增实验事实。
> 执行纪律：**全部步骤只在「soak 10/10 判定点」宣布之后才可启动**；判定点前动任何内核/rootfs 源码 = 污染 fix-tlb2 实验。执行者按阶段推进，串口保持单写者。
> 素材出处：PARKGEN-FIX-DRAFT.{patch,md}、BGPIDS-FIX-{BASH,RLIMIT}.patch、BGPIDS-UAF-ANALYSIS.md §9.5、NSPROXY-FIXTLB2-ADDENDUM.md §5/§8、PARKGEN-REAP-ANALYSIS.md §6、INTEGRATE2-REPORT.md（rootfs 重建口径）、dsh-start.sh（构建口径）。

---

## 0. 补丁清单与拆分口径（只读素材，本手册不应用任何补丁）

| 补丁文件 | 目标 | 规模 | 拆分/应用口径 |
|---|---|---|---|
| `verify-artifacts/PARKGEN-FIX-DRAFT.patch` | components/ax-task（Rust） | 7 文件 18 hunk（patch 内 `@@` 实测计数） | 三逻辑条目文件集**互斥**（已验证），可用 `git apply --include=` 按条拆分 |
| ├─ #3 idle 粘滞退避 | `components/ax-task/src/runtime/cpu.rs`、`components/ax-task/src/runtime/idle_telemetry.rs`、`components/ax-task/src/sched/system/cpu/local/owner_idle.rs`、`components/ax-task/src/sched/system/cpu/remote/mod.rs`、`components/ax-task/src/sched/system/cpu/remote/scheduler.rs` | 5 文件 | `IdleWaitDecision{may_wait,force_halt}`、`record_spin`、`FORCED_HALT_SPIN_STREAK=1024`、`count_forced_halt`；报告行新增 `forced_halt={}` |
| ├─ #1 deferred_work 收割吞吐 | `components/ax-task/src/sched/system/task_system/deferred_work.rs` | 1 文件 | `PER_CLASS_BURST=8`：每类每轮 1 件 → `min(remaining, 8)`，类内 FIFO 不变，Exit/Reap/Reclaim 保守维持 1 件/轮 |
| └─ #4 WaitQueue requeue 封缝 | `components/ax-task/src/sync/wait_queue.rs` | 1 文件 | 新增 `pub enum NotifyOneOutcome{Delivered,Empty,RequeuedUnavailable}` + `notify_one_outcome()`；`notify_one/notify_all` 行为完全等价（`matches!(...Delivered)`） |
| `verify-artifacts/BGPIDS-FIX-RLIMIT.patch` | `os/StarryOS/kernel/src/task/resources.rs` | 1 文件 | `Rlimits::default()` 补 Linux 语义（INIT_RLIMITS + fork_init）；新增 `AX_NPROC_LIMIT=8192`；零执法点，仅改 getrlimit 观测值 |
| `verify-artifacts/BGPIDS-FIX-BASH.patch` | bash-5.3 `jobs.c`（**仓外**，/tmp/bgpids-src/bash-5.3） | 2 hunk（jobs.c:785 `<0`→`<=0`；jobs.c:5413 `<0`→`<=0`） | 对 bash-5.3+001..003 行号零漂移；两 hunk 可独立取舍，建议同取（纵深防御） |

**建议实施顺序**：PARKGEN #3 → #1 → #4（互不依赖、可单独回滚）→ 内核 RLIMIT → bash 补丁。PARKGEN 三条与 BGPIDS 两条文件集互不相交（ax-task 组件 / StarryOS 内核 task 域 / bash 树）。

---

## 1. 前置条件检查清单（全部 ✅ 才可进入阶段 0）

| # | 检查项 | 命令/判据 |
|---|---|---|
| P1 | **soak 10/10 判定已宣布** | fix-tlb2 A/B 实验 10/10 完成且 lead 认可判定点；未宣布 = 本手册全线冻结 |
| P2 | **工作树干净（就补丁目标文件而言）** | `cd /workspace/tgoskits && git status --porcelain` 仅含已知在案项（如 `os/StarryOS/kernel/src/mm/aspace/backend/cow/page_index.rs` M=探针）；对本手册将触碰的每个文件 `git diff -- <file>` 必须为空 |
| P3 | **补丁预检全 PASS** | `git apply --check --include='components/ax-task/*' verify-artifacts/PARKGEN-FIX-DRAFT.patch`（三个 --include 分组分别预检）；`git apply --check verify-artifacts/BGPIDS-FIX-RLIMIT.patch`（仓根）；`git apply --check --include='jobs.c' .../BGPIDS-FIX-BASH.patch`（@ /tmp/bgpids-src/bash-5.3） |
| P4 | **证据归档收尾** | fix_r*、fix2_r*、soak_r*、*.baseline*、*.sig 无待收尾；`ls verify-artifacts/fix2_r* | sort` 记录现存最大序号（当前至 fix2_r06） |
| P5 | **串口单写者确认** | `/tmp/serial_in` FIFO 与 QEMU 串口 4444 仅一个消费实例（soak B 双实例抢串口 → 读数交叉污染 → 全部作废的教训，见 NSPROXY-FIXTLB2-ADDENDUM §1.1）；`pgrep -af 'soak|serial_bridge|qemu'` 清点为空或仅余单写者 |
| P6 | **零 CPU 干扰解除** | soak agent 实验结束、QEMU 已退、机器空闲；实施构建才可开始 |
| P7 | **rootfs/bash 组装材料在位** | `/tmp/rootfs-tree`（mke2fs -d 树）、`/tmp/bgpids-src/bash-5.3`（+官方 bash53-001..003）、OVMF `/tmp/ostool/ovmf/x64/code.fd` |
| P8 | **基线可回滚** | 阶段 0 快照完成（见下）；`/bin/bash.orig` 备份方案就绪（阶段 3） |

---

## 1.1 预检实测记录（2026-12-21，判定点前只读预检；零写入零构建零 QEMU）

> 实测背景：工作树含 fix-tlb2 WIP（`os/StarryOS/kernel/src/mm/aspace/backend/cow/page_index.rs` M +91/−4 未提交，探针改动），HEAD=dbf34fd71。以下全部在该 WIP 现状上实测。

### 1.1.1 三 patch `git apply --check` 对当前工作树（含 WIP）

| 补丁 | 目标位置 | 结果 | 与 page_index.rs WIP 互斥性 |
|---|---|---|---|
| PARKGEN-FIX-DRAFT.patch | 仓根（components/ax-task 7 文件） | **PASS** | ✅ 互斥：目标文件集不含 page_index.rs |
| BGPIDS-FIX-RLIMIT.patch | 仓根（os/StarryOS/kernel/src/task/resources.rs） | **PASS** | ✅ 互斥：task/resources.rs ≠ mm/cow/page_index.rs |
| BGPIDS-FIX-BASH.patch | bash 源树 /tmp/bgpids-src/bash-5.3 | **PASS**（仓根位置 FAIL 属预期：jobs.c 不在仓内，非冲突） | ✅ 互斥：bash 树在仓外 |

**结论：fix-tlb2 WIP 与三补丁文件集全部互斥，WIP 在场不阻塞任何补丁 apply。**（注意：互斥≠不冲突语义——WIP 提交前后 apply 结果应一致，实施时若 WIP 已演进需重跑本预检。）

### 1.1.2 `git apply --include` 分组拆分 dry-run（--check 版本，不落盘）

| 分组 | 命令（仓根执行） | 结果 |
|---|---|---|
| #3 idle 粘滞退避（5 文件） | `git apply --check --include=components/ax-task/src/runtime/cpu.rs --include=components/ax-task/src/runtime/idle_telemetry.rs --include=components/ax-task/src/sched/system/cpu/local/owner_idle.rs --include=components/ax-task/src/sched/system/cpu/remote/mod.rs --include=components/ax-task/src/sched/system/cpu/remote/scheduler.rs verify-artifacts/PARKGEN-FIX-DRAFT.patch` | **PASS** |
| #1 deferred_work（1 文件） | `git apply --check --include=components/ax-task/src/sched/system/task_system/deferred_work.rs verify-artifacts/PARKGEN-FIX-DRAFT.patch` | **PASS** |
| #4 WaitQueue（1 文件） | `git apply --check --include=components/ax-task/src/sync/wait_queue.rs verify-artifacts/PARKGEN-FIX-DRAFT.patch` | **PASS** |
| 三组并集 | 三 --include 组同时给出 | **PASS**（=全量补丁可干净应用，三组恰好覆盖 7 文件 18 hunk） |

**结论：§3 的 F3/F1/F4 拆分命令语法与 hunk 归属实测正确，可直接投产。**

### 1.1.3 材料在位核查（ls 只读）

| 材料 | 状态 | 备注 |
|---|---|---|
| /tmp/rootfs-tree | ✅ 在位（bin/bash 789,472 B） | mke2fs -d 树就绪 |
| /tmp/rootfs-tree/bin/bash.orig | ⚠️ **尚不存在** | 属预期：阶段 3 第 3 步才创建备份（`cp bin/bash bin/bash.orig`）；P8 的备份方案就绪≠备份已存在 |
| /tmp/ostool/ovmf/x64/code.fd | ✅ 在位（3,653,632 B） | OVMF 固件 |
| /tmp/soak_fix.py | ✅ 在位（5,519 B） | soak 负载脚本 |
| /tmp/fork200.c | ✅ 在位（2,286 B） | 阶段 5 显式 200×200 用 |

### 1.1.4 补丁目标文件 git diff 状态清单（供阶段 0 基线快照直接引用）

| 文件 | 状态 | 归属 |
|---|---|---|
| components/ax-task/src/runtime/cpu.rs | +0/−0 CLEAN | PARKGEN #3 |
| components/ax-task/src/runtime/idle_telemetry.rs | +0/−0 CLEAN | PARKGEN #3 |
| components/ax-task/src/sched/system/cpu/local/owner_idle.rs | +0/−0 CLEAN | PARKGEN #3 |
| components/ax-task/src/sched/system/cpu/remote/mod.rs | +0/−0 CLEAN | PARKGEN #3 |
| components/ax-task/src/sched/system/cpu/remote/scheduler.rs | +0/−0 CLEAN | PARKGEN #3 |
| components/ax-task/src/sched/system/task_system/deferred_work.rs | +0/−0 CLEAN | PARKGEN #1 |
| components/ax-task/src/sync/wait_queue.rs | +0/−0 CLEAN | PARKGEN #4 |
| os/StarryOS/kernel/src/task/resources.rs | +0/−0 CLEAN | BGPIDS-RLIMIT |
| /tmp/bgpids-src/bash-5.3/jobs.c | clean（md5 0c638a88…） | BGPIDS-BASH（仓外） |
| os/StarryOS/kernel/src/mm/aspace/backend/cow/page_index.rs | **+91/−4 M（WIP）** | 非补丁目标（fix-tlb2 探针 WIP）；回滚锚点勿 `git checkout` 此文件 |

**预检总判定：P2/P3/P7 实测 PASS（bash.orig 空档为阶段 3 计划内动作）；实施第一道门通过。** WIP 警示：任何回滚命令严禁波及 page_index.rs（本手册所有 R* 回滚点均按显式文件集列出，已满足）。

## 2. 阶段 0 — 基线快照（回滚锚点 R0）

```sh
cd /workspace/tgoskits
git rev-parse HEAD                                        # 记录基线 commit
git status --porcelain | tee /tmp/impl_base_gitstatus.txt # 工作树状态快照
md5sum target/x86_64-unknown-none/release/starryos.bin
md5sum target/x86_64-unknown-none/release/starryos.esp/EFI/BOOT/BOOTX64.EFI
```

**验收判据**：

| 判据 | PASS | FAIL |
|---|---|---|
| bin md5 == efi md5 | 两值一致（ESP 同步一致；dsh-start.sh 构建后自检也打印 bin/efi md5） | 不一致 → 先跑 `bash dsh-start.sh --no-build` 强制 ESP 同步再重测 |
| 工作树状态 | 与 P2 清单一致，快照已留档 | 出现未知改动 → 停，上报 lead |

**回滚点 R0**：任何阶段可 `git checkout -- <已应用文件集>` + 还原 rootfs/ESP 至本快照 md5，回到纯基线。

---

## 3. 阶段 1 — PARKGEN：#3 → #1 → #4（逐条 apply + 构建 + 单轮冒烟）

**构建口径（dsh-start.sh，全文一致）**：
- `bash dsh-start.sh --check`：预检 + helper 生成 + koffi guard，不 boot。
- `bash dsh-start.sh`：`cargo xtask starry build --arch x86_64` → **ESP 同步（必须**：cargo 只刷 starryos.bin，不拷 BOOTX64.EFI，不同步则 QEMU boot 旧内核**）** → QEMU boot（CPU=纯 qemu64）→ DSH 启动（轮询，最长 ~8min）→ token URL；结束打印 bin/efi md5。
- `bash dsh-start.sh --no-build`：跳过 cargo build，仍同步 ESP（换 bin 用）。

**单轮冒烟口径**：soak 轮格式 fork200（15min/轮，/tmp/soak_fix.py 同源负载）；每轮结束四列联读：storm × panic 签名 × panic × [IDXTREE]BAD（见 §9 探针警示——**双零才判干净**）；同时抓 idle_telemetry 报告行。

### 3.1 #3 idle 粘滞退避（5 文件）

```sh
cd /workspace/tgoskits
F3='--include=components/ax-task/src/runtime/cpu.rs --include=components/ax-task/src/runtime/idle_telemetry.rs --include=components/ax-task/src/sched/system/cpu/local/owner_idle.rs --include=components/ax-task/src/sched/system/cpu/remote/mod.rs --include=components/ax-task/src/sched/system/cpu/remote/scheduler.rs'
git apply --check $F3 verify-artifacts/PARKGEN-FIX-DRAFT.patch && git apply $F3 verify-artifacts/PARKGEN-FIX-DRAFT.patch
bash dsh-start.sh            # 构建+ESP 同步+boot
# 冒烟：fork200 单轮 15min；随后抓报告行
# 串口/日志 grep 'idletelemetry:' 观察 forced_halt= 与 blocked(req,resched,remote,queue)=
```

| 判据 | PASS | FAIL |
|---|---|---|
| 构建 | 零新增错误/告警 | 编译失败 → R1.1 回滚 |
| 冒烟四列 | panic=0 且 [IDXTREE]BAD=0（双零） | 任一非零 → R1.1 回滚 + 留档现场 |
| 退避触发 | `forced_halt>0`（退避确实在跑） | 恒 0 → 检查 `record_spin` 接线/阈值，不判 PASS |
| 自旋归因 | `blocked(remote/queue)` 位不升、req/resched 不变（预期 remote/queue 降） | req/resched 位变化 = 误伤紧急路径 → 回滚 |
| storm_delta | 与基线同量级（10s 窗口 `[PDDROP]` 行数，`grep -c PDDROP`） | 量级突变（如 500+ ↔ 50）→ 标注测量序列后复测一轮再判 |

**回滚点 R1.1**：`git checkout -- components/ax-task/src/runtime/cpu.rs components/ax-task/src/runtime/idle_telemetry.rs components/ax-task/src/sched/system/cpu/local/owner_idle.rs components/ax-task/src/sched/system/cpu/remote/mod.rs components/ax-task/src/sched/system/cpu/remote/scheduler.rs` → `bash dsh-start.sh` 重建。

### 3.2 #1 deferred_work 收割吞吐（1 文件）

```sh
F1='--include=components/ax-task/src/sched/system/task_system/deferred_work.rs'
git apply --check $F1 verify-artifacts/PARKGEN-FIX-DRAFT.patch && git apply $F1 verify-artifacts/PARKGEN-FIX-DRAFT.patch
bash dsh-start.sh
# 冒烟：fork200 单轮 15min
```

| 判据 | PASS | FAIL |
|---|---|---|
| 冒烟四列 | 双零 | 非零 → R1.2 回滚 |
| queue 粘滞 | `blocked(queue)` 位均值/峰值下降趋势（队列消化变快） | 显著上升 → 回滚或降档 `PER_CLASS_BURST` 8→4→2（改值重测） |
| 派发计数 | per-class 派发计数（qperf-metrics record_task_work_classes，如可用）单轮件数上升、类分布不变 | 类分布漂移 → 检查 FIFO 保序，回滚 |
| storm_delta | 同量级 | 同 3.1 处理 |

**回滚点 R1.2**：`git checkout -- components/ax-task/src/sched/system/task_system/deferred_work.rs` → 重建。

### 3.3 #4 WaitQueue requeue 封缝（1 文件）

```sh
F4='--include=components/ax-task/src/sync/wait_queue.rs'
git apply --check $F4 verify-artifacts/PARKGEN-FIX-DRAFT.patch && git apply $F4 verify-artifacts/PARKGEN-FIX-DRAFT.patch
bash dsh-start.sh
# 冒烟：fork200 单轮 15min
```

| 判据 | PASS | FAIL |
|---|---|---|
| 编译面 | 零错误（行为等价改动，风险集中编译面） | 编译失败 → R1.3 回滚 |
| 冒烟四列 | 双零 | 非零 → R1.3 回滚 |
| timeout 型慢 | Deadline 超时事件不升（预期降） | 上升 → 回滚并记录（疑 notify_all 保守退出边界） |
| 正确性抽查（可选） | 复刻 Unavailable requeue 场景（无 migration target 时 notify_one）：`notify_one_outcome()==RequeuedUnavailable` 且 waiter 在 deadline 前被唤醒 | waiter 丢失 → 回滚，上报 |

**回滚点 R1.3**：`git checkout -- components/ax-task/src/sync/wait_queue.rs` → 重建。三条均带 `// Dev (storm-reap):` 注释，实验后可整体摘除。

---

## 4. 阶段 2 — 内核侧 BGPIDS-FIX-RLIMIT + ulimit -u 验证

```sh
cd /workspace/tgoskits
git apply --check verify-artifacts/BGPIDS-FIX-RLIMIT.patch && git apply verify-artifacts/BGPIDS-FIX-RLIMIT.patch
bash dsh-start.sh
# guest 内（串口 shell 或 DSH exec）：
bash -c 'ulimit -u'        # 预期 8192（替代原 0）
bash -c 'ulimit -a | grep -i processes'
# 单测断言（补丁扩展了 resources.rs 内断言）：cargo test -p starry-kernel resources（若该 crate 测试可达）
# 冒烟：fork200 单轮 15min
```

| 判据 | PASS | FAIL |
|---|---|---|
| `ulimit -u` | **8192**（=AX_NPROC_LIMIT；链条第 1 环运行时确认，补 BGPIDS-UAF-ANALYSIS §11 局口） | 0 或其它值 → R2 回滚，回查 resources.rs 应用是否完整 |
| 冒烟四列 | 双零 | 非零 → R2 回滚 |
| 观测面 | 仅 getrlimit 观测值变化（零执法点前提不变） | 出现 fork 被拒/异常 → 立即回滚 |

**回滚点 R2**：`git checkout -- os/StarryOS/kernel/src/task/resources.rs` → `bash dsh-start.sh` 重建。回滚后再确认 `ulimit -u` 回到 0（回到基线形态）。

---

## 5. 阶段 3 — bash 侧 BGPIDS-FIX-BASH + rootfs 重建

```sh
# 1) 打补丁（bash 源树，行号对 bash-5.3+001..003 零漂移）
cd /tmp/bgpids-src/bash-5.3
git apply --check --include='jobs.c' /workspace/tgoskits/verify-artifacts/BGPIDS-FIX-BASH.patch
git apply    --include='jobs.c' /workspace/tgoskits/verify-artifacts/BGPIDS-FIX-BASH.patch
# 2) 编译（口径照 BGPIDS-UAF-ANALYSIS §9.5 C 臂：bash-5.3.3-r1 等价源 + 补丁，musl 动态链接）
#    ./configure && make   （目标产物 bash：5.3.3(1) release，动态 musl，与 guest /bin/bash 同构）
# 3) rootfs 替换（先备份）
cp /tmp/rootfs-tree/bin/bash /tmp/rootfs-tree/bin/bash.orig   # 若尚未备份
cp ./bash /tmp/rootfs-tree/bin/bash
# 4) 重建镜像（INTEGRATE2-REPORT 口径：mke2fs -d 树 + e2fsck + debugfs 复检）
cd /workspace/tgoskits
sudo mke2fs -F -t ext4 -b 4096 -d /tmp/rootfs-tree target/axbuild/rootfs/rootfs-dsh-live.img 4194304
e2fsck -fy target/axbuild/rootfs/rootfs-dsh-live.img
debugfs -R 'dump /bin/bash /tmp/bash.imgcopy' target/axbuild/rootfs/rootfs-dsh-live.img
md5sum /tmp/bash.imgcopy /tmp/rootfs-tree/bin/bash            # 必须一致
bash dsh-start.sh
# guest 内：
bash --version          # 5.3.3(1) release
```

| 判据 | PASS | FAIL |
|---|---|---|
| 镜像内 bash md5 | == 树内补丁 bash md5（debugfs dump 复检） | 不一致 → 重建镜像；`e2fsck -fy` 后重试 |
| `bash --version` | 5.3.3(1) release | 版本不符 → 检查替换路径 |
| T3 单批快验 | `true & wait` × 100 = **0/100 崩** | 非 0 → R3 回滚，异常分支按 §7 收口表处置 |
| 冒烟四列 | 双零 | 非零 → R3 回滚 |

**回滚点 R3**：`cp /tmp/rootfs-tree/bin/bash.orig /tmp/rootfs-tree/bin/bash` → 重跑 mke2fs+e2fsck → `bash dsh-start.sh --no-build`（或全量）。

---

## 6. 阶段 4 — A/B 五臂 T3（BGPIDS 定罪收口）

**夹具（照 BGPIDS-UAF-ANALYSIS §9.5，逐字）**：

```sh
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

**判据 = exit=139 计数 + dmesg `VA:0x8` READ|USER 新增条数；每臂 3 轮取稳定值。**

| 臂 | 环境准备 | 被测命令行（$2） | 预期 |
|---|---|---|---|
| A 基线对照 | 阶段 0 基线内核 bin（ESP 重同步旧 bin）+ `/bin/bash.orig` | `true & wait` | **≈99-100/100 崩**（历史 90/100、100/100×2、99/100×2 三口径注记见 §9.5/§5.4） |
| B CHILD_MAX workaround（零补丁） | 同 A | `CHILD_MAX=32768; true & wait` | **0/100**（必须 bash **内部赋值**触发 `sv_childmax`；赋值后 `set_maxchild(32768)`） |
| B' 副形态 | 同 A + 外层 `export CHILD_MAX=32768` | `true & wait` | 0/100（仍崩=环境导入未触发 `sv_childmax`，记为已知差异，不影响定罪） |
| C bash 补丁版 | 补丁 bash（阶段 3），内核建议用基线隔离变量 | `true & wait` | **0/100** |
| D 内核补丁版 | 阶段 2 RLIMIT 内核 + **原版 bash**（临时还原 bash.orig） | `true & wait` | **0/100**；反向断言：guest `bash -c 'ulimit -u'` = **8192** |

**预期矩阵收口**：A≈100 fail，B=B'=C=D=0 fail。

**异常分支**：B≠0 而 C=0 → 仅 workaround 路径问题（预期内差异）；C≠0 → Hunk1/Hunk2 之外还有第二崩溃路径，回查 §2 反汇编（`bgp_getindex` guard jobs.c:812 与 `bgp_resize` 分配 guard jobs.c:795 已被 Hunk1 覆盖，理论上不存在）；D≠0 → RLIMIT_NPROC 非唯一触发源，回查 §3 条件 3（`sysconf` 返回 0 的另一来源）。

**回滚**：各臂环境切换后恢复「全补丁」形态（阶段 3 bash + 阶段 2 内核），臂间切换必须 ESP 同步 + md5 复核，防串臂。

### 6.1 夹具核验注记（t3_arm.sh，实测核验）

**结论**：① 本节 `run_t3()` 代码块与 BGPIDS-UAF-ANALYSIS.md §9.5 原文 diff 逐字一致；② 核验前 /tmp、verify-artifacts/ 均无独立可执行夹具（仅 §9.5 代码块收录），3 轮编排与 D 臂断言仅存于表格文字 → 已补 **`verify-artifacts/t3_arm.sh`**（`bash -n` 校验通过，未执行——零 CPU 纪律）。

**t3_arm.sh 要点**（用法 `bash t3_arm.sh <A|B|Bp|B'|C|D> [rounds]`，rounds 默认 3）：
- `run_t3` 逐字收录 §9.5；每臂循环 rounds 轮，label 带 `_rN` 后缀；
- B' 接受 `Bp`/`B2`/`B'` 别名，实现为外层 `export CHILD_MAX=32768` + 被测行 `true & wait`（环境导入形态）；
- D 臂前置反向断言 `assert_nproc_8192`：`bash -c 'ulimit -u'` ≠ 8192 即 FAIL 中止（链条第 1 环不成立，结果不可采信）；
- 环境切换（换内核/换 bash/`/bin/bash.orig` 还原）是宿主动作，脚本不代劳，执行者按上表准备环境后跑对应臂。

**逐臂一致性核对（夹具 cmdline/预期 vs §9.5）**：A=`true & wait`≈99-100/100 崩 ✓；B=`CHILD_MAX=32768; true & wait`（脚本内赋值→sv_childmax）0/100 ✓；B'=export 外层+`true & wait` 0/100（仍崩=已知差异）✓；C=补丁 bash+`true & wait` 0/100 ✓；D=RLIMIT 内核+原 bash 0/100+ulimit -u=8192 断言 ✓。

**异常分支 ↔ 断言点对应**：B≠0 而 C=0 → workaround 路径问题（预期内）；C≠0 → 第二崩溃路径回查 §2 反汇编；D≠0 → RLIMIT_NPROC 非唯一触发源回查 §3 条件 3——三条分支均以各臂 `SIGSEGV` 计数列为判据，与夹具输出一一对应；D 臂另有 ulimit -u 断言前置门槛。回查指引已内嵌 t3_arm.sh 头注释。


---

## 7. 阶段 5 — 回归套件全量 + soak 补样

### 7.1 回归套件（不劣化验收；口径照 NSPROXY-FIXTLB2-ADDENDUM §5.3 / SPEED-MM-AB §5）

| 测试 | 规模 | 验收判据（不劣化=与历史 PASS 基线同形态） |
|---|---|---|
| monkey-02v ×3 | calls=2000 | stale=0 SIGILL=0 SIGSEGV=0 RESULT=PASS ×3 |
| mapping-churn ×3 | calls≈589k-679k | SIGILL=0（SIGSEGV 为测试设计内容忍）RESULT=PASS ×3 |
| cross-modify ×3 | calls≈710k-1.39M | SIGILL=0（同上）RESULT=PASS ×3 |
| T3 bash `&+wait` ×100 ×2 批 | 100×2 | **补丁后 0/100 ×2**（历史 99-100/100 为已知用户态旧账，修复后应归零） |
| fork200 200×200 显式单次 | /tmp/fork200.c（200 forks×200 rounds，双 32 位撕裂检测） | RESULT= 行显式落档（补 §5.3 待回填项） |
| futex_stress | — | 重推补测（历史 FSCOMP_FAIL=串口推送失真欠账，非补丁相关；md5 7003658a 在案） |

### 7.2 soak 补样（PARKGEN 验证口径：各 ≥5 轮）

- 负载：fork200 / mixed，15min/轮（/tmp/soak_fix.py 同源，max_rounds 自定 ≥10）。
- **归档命名防覆盖**：沿用 `fix2_rNN_<variant>.log` + `.log.sig` 规则；**NN 必须续接现存最大序号 +1**（当前至 fix2_r06 → 新轮从 r07 起），或改用新世代前缀 `impl_rNN_*`。落档前防覆盖 guard：

```sh
out="verify-artifacts/fix2_r${NN}_${variant}.log"
[ ! -e "$out" ] || { echo "REFUSE overwrite $out"; exit 1; }
```

- **绝不覆盖**任何 `fix_r*`、`fix2_r*`、`soak_r*`、`*.baseline*`、`*.sig` 既有证据（R5/R6 现场为定案证据：实测 fix_r05=13.5MB、fix2_r05=30.8MB，.sig≈146B，fix2_r05.sig 为 0B 空档）。
- storm_delta 采集（canonical，PARKGEN-REAP-ANALYSIS §6）：**10 秒窗口内串口日志 `[PDDROP]` 事件行数**：

```sh
grep -c PDDROP <本轮串口日志>        # 或按 10s 窗口切片后逐窗计数
```

  极性基准：洪水在场=快（42-74）；静默=慢（543-634，可超基线 450-490）。**引用 storm_delta 必须连测量序列（构建/轮次/负载）一并给出，禁止跨文档裸引**；「6.5x 减速谜」未定标，只作方向性线索。
- 每轮同步抓取：idle_telemetry 报告行（`forced_halt=` + `blocked(req,resched,remote,queue)=`）+ panic 签名 + [IDXTREE]BAD 计数。

| 判据 | PASS | FAIL |
|---|---|---|
| 四列联读 | 全轮 panic=0 且 [IDXTREE]BAD=0（双零） | 任一命中 → 停线留档（含 probe7 NSHIST 现场），上报 |
| storm_delta | 与基线同量级（量级对照法，不比快慢极性） | 量级突变 → 标注序列复测 |
| idle 归因 | forced_halt>0（#3 后）；blocked(remote/queue) 降、req/resched 不变（#3/#1 预期） | 分布反向 → 回查 #1 阈值/降档 |
| 回归 | §7.1 全表不劣化 | 任一劣化 → 定位到条目对应补丁，回滚该条（R1.x/R2/R3） |

---

## 8. 风险表

| 风险域 | 条目 | 说明 / 防线 |
|---|---|---|
| 补丁相互作用 | PARKGEN #3/#1/#4 | 文件集互斥已验证（5+1+1 文件零交叠），可独立 apply/回滚；#1 每类 8 件突发可能拉长 state.lock 临界区 → 预案降档 8→4→2；#3 遥测报告行新增 `forced_halt=` 字段，日志解析器需容忍新字段；#4 为行为等价改动（`notify_one/notify_all` 映射 `matches!(...Delivered)`），风险在编译面 |
| | PARKGEN × BGPIDS | 文件集不相交（ax-task 组件 / StarryOS task 域 / bash 树），无合并冲突；但 #1 改变 deferred work 消费节奏 → storm_delta 数值可能整体平移，验收只比**量级**不比绝对值 |
| | BGPIDS BASH 两 hunk | 独立取舍：Hunk1（jobs.c:785）足以止崩；Hunk2（jobs.c:5413）修 `js.c_childmax==0` 根因（连带 jobs.c:858/5237 语义）；建议同取 |
| | BGPIDS RLIMIT | 全内核零执法点（NPROC/AS/CPU/FSIZE/CORE/RSS/LOCKS/SIGPENDING），只改 getrlimit 观测；未来加执法需重评 8192/∞ 取值 |
| A/B 污染防线 | 判定点前零源码改动 | 本手册全部步骤 gated on soak 10/10 判定；PARKGEN/BGPIDS patch 只存不应用直至判定点 |
| | 串口单写者 | 双实例抢 4444 = 读数交叉污染全作废（soak B 事故）；P5 清点 + 归档前 `pgrep` 复查 |
| | 归档防覆盖 | `fix2_rNN_*` NN 续接 + `[ ! -e ]` guard；R5/R6 现场（实测 fix_r05=13.5MB、fix2_r05=30.8MB，.sig≈146B）与全部 *.baseline* 只读 |
| | 臂间串染 | 阶段 4 每臂切换后 ESP 同步 + bin md5 复核；C/D 臂变量隔离（C 建议基线内核，D 必须原版 bash） |
| 探针语义警示 | **无 #PF ≠ 无 corruption** | probe6 [IDXTREE] 命中即 `return found` 截断遍历（防 #PF），soak 无 #PF 可能只是 corruption 被截断；每轮必须四列联读（storm×签名×panic×[IDXTREE]BAD），**双零才判干净**（NSPROXY-FIXTLB2-ADDENDUM §8，永久规则） |
| | [NSCTOR]/[PDDROP] | 常开观测点，无判据不报警；WTRACE 派系 cap50 淹串口教训在案 |
| | probe7 NSHIST | 256 槽滚动环，HIST-TAIL 仅最近 8 事件；[IDXTREE] BAD 命中后**立即**留档 HIST-MATCH 现场（同址/同 4K 页窗回放） |
| | storm_delta 极性 | 同一数字曾被挂相反快慢极性（三文档三口径，CONSISTENCY-REVIEW C5）；只用量级对照，定量结论待同序列重标 |

---

## 9. 交付物清单与 ADDENDUM 回填点

**交付物（实施完成后）**：
1. 本手册（规划产物，已随 docs(audit) commit）。
2. 各阶段归档：`fix2_rNN_*`（或 `impl_rNN_*`）轮日志 + `.sig`、阶段 0 基线快照（bin/efi md5、git status、HEAD）。
3. 阶段 4 五臂矩阵实测表（每臂 3 轮 SIGSEGV/100 + dmesg_delta）。
4. 阶段 5 回归套件结果表 + soak 补样四列联读表（含 idle 归因计数与 storm_delta 对比）。

**ADDENDUM / 报告回填点**：
| 文件 | 回填位置 | 内容 |
|---|---|---|
| NSPROXY-FIXTLB2-ADDENDUM.md | §5.2【判定时刻回填：轮次表 + 统计】 | fix2/impl 轮次表 + 统计 |
| NSPROXY-FIXTLB2-ADDENDUM.md | §5.3 fork200 行 | 显式单次 200×200 `RESULT=` 行 |
| NSPROXY-FIXTLB2-ADDENDUM.md | §9 遗留 3 | futex_stress 重推补测结果销账 |
| BGPIDS-UAF-ANALYSIS.md | §9.5 预期矩阵收口 | A/B/B'/C/D 实测 vs 预期（含异常分支是否触发） |
| PARKGEN-FIX-DRAFT.md | #3/#1/#4 各「验证方法」 | forced_halt/归因计数/墙钟/storm_delta 实测数值 |
| PARKGEN-REAP-ANALYSIS.md | §6 | storm_delta 同序列定标（定标前 6.5x 只作方向性） |

**收尾纪律**：全部回填完成后本地 commit（`docs(audit)` 前缀），**不 push**（push 等用户拍板）；任何 FAIL 分支先留档现场再回滚，回滚不覆盖既有证据。
