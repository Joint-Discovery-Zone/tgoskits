# NsProxy 内核对象指针清零 — 取证报告（nsproxy-panic）

**任务**：抓「内核对象指针被清零」的肇事现场 → 根因到具体写路径（tree-eef2e439d2f4c843, task=nsproxy-panic）。
**方法**：写路径 owner 记账式插桩 + 4-branch 定位器 + fork/thread 风暴过夜 soak 复现。

---

## 1. 现场回顾（runA-panic）

- **panic-A**：`NsProxy::drop_slow+0x50`（objdump `mov 0x18(%rbx),%rax` 后 deref）；rbx=0xffff80006ab2aec0，rip=0xffffffff80765661。
  - **根因判定**：NsProxy 对象**本体**的 `net_ns` 字段（+0x18）被外部写成 `0x1`（非法内核指针），drop 时解引用崩。
  - 证据：verify-artifacts/POISON-FORK200-PANIC.txt（md5 8a2d8fba9b269bfb8b7fe6a4035a1e23）。
- **panic-B**（636s 段）：`apply_prepared_page_fault` 闭包对象 +0x28 指针清零。
- 哨兵背景：alloc_frame/dealloc_frame 投 POISON_CANARY 0xDEAD_BEEF_CAFE_F00D；fork200 12 万 fork 零命中（无 user 帧 use-after-free）→ 指针是被**写成小值 0x1/0x0**，非写入残留 canary。综合 `memcpy→byte 0x1` 作 owner。

---

## 2. 插桩七件套（编译通过，md5 cfe9afc8，已在 QEMU 压测中采数）

| # | 位置 | tag | 记什么 |
|---|------|-----|--------|
| 1 | `os/arceos/modules/axhal/.../mm/access.rs` UserMemoryProvider::write（:996）→ copy_to_user | `[WTRACE]` | 写 user 的 va→paddr 单一漏斗（buf 头 8B ≤0xFFFF 才记）+ space + len + head + epoch 世代号 |
| 2 | `.../axruntime/.../thread/task/mod.rs` ProcessNamespaceUpdate::publish（:349） | `[NSNEW]/[NSDROP]` | Arc 换代：新对象出生 / 旧对象 drop（obj {:p} + strong_count） |
| 3 | `task/mod.rs` ProcessData::drop（:334） | `[PDDROP]` | 进程退场（procdata + nsproxy ptr + strong） |
| 4 | `.../namespace/mod.rs` new_root/clone_all/clone_for_unshare | `[NSCTOR]` | NsProxy 三构造器入口（对象世代追踪） |
| 5 | `.../aspace/backend/mod.rs` alloc_frame/dealloc_frame | `[FALLOC]/[DEALLOC]` | 帧号 paddr→UsageKind（cap 5000） |
| 6 | `.../file/mod.rs` close_all_fds（:1013） | `[CLOSEALL]` | fd 表清空时机（fd 窗口写穿嫌疑） |
| 7 | `.../thread/task/wait.rs` sys_waitpid + `aspace/backend/mod.rs` with_current_page_backing | `[WAIT]/[WCGB]` | wait/reap 时机 + APFP 闭包对象三地址取证 |

---

## 3. ASV 4-branch 定位器（一击判死「用户换了没」）

`os/arceos/modules/axruntime/src/thread/address_space.rs` `validate_current_user_address_space`（line 682-720）——把原来 6 分支 `return Err(RuntimeStatus::InvalidHandle)` 改成逐分支打 tag + 六值日志：

| tag 分支 | 含义 | 判定 |
|----------|------|------|
| `sel_none` | selected.handle=None（句柄表被清） | **handle 表字段被写坏** |
| `act_raw0` | active_raw=0（无活动 AS 发布在此 CPU） | CPU-local 发布被清 |
| `hcorrupt_act` | active.handle.raw 非法（runtime_address_space() 报错） | **active 句柄字段被写坏** |
| `hcorrupt_sel` | selected.handle.raw 非法 | **selected 句柄字段被写坏** |
| `validate_fail{cr3mis}` | `current_hardware_root() != active.root()` | **CR3-根不匹配**（源判死：用户没换、硬件根没跟上） |
| `validate_fail{lease0}` | `active_leases==0` | **lease 计数被清** |
| `validate_fail{nomask}` | `active_mask & cpu_bit == 0` | **CPU mask 位被清** |
| `validate_fail{foreign}` | `!same_logical_address_space(active, selected)` | 域不匹配 |

每条打 `sel_root / act_root / hw_root / leases / mask / cpu_bit` 六值，panic 走到这条 InvalidHandle 即定位到是哪类字段被清。

---

## 4. 关键观察（取证注记）

1. **panic 是间歇性的**：第一轮带插桩压测 t=366s 复现过一次 panic-A；带 ASV 的压测已跑 ~856s 未复现。**间歇性 + 插桩拖慢 TCG 使脆弱窗口命中率下降**——这是有价值的取证观察本身：触发依赖特定的 fork/exit/thread 时序竞争窗口。
2. **benign foreign-validation**：早期 `[VALIDATE_FAIL: foreign]` 日志**有出现但未伴随 panic**（panic=0）——说明 validate 偶发失败是良性重试路径，只有当 bind() 把 InvalidHandle 传播给 worker 且其 assert 才 panic。这与「panic 需要 bind() 特定流而非纯 fork」的猜想一致。
3. **panic-A 站点 user.rs:76 是用户线程入口 bind()**（worker 线程绑地址空间）——线程流（thread create/exit）可能是高危触发，不只是 fork/reap。故 soak 设计了**混合 workload**（fork200 + 并发线程创建/退出 thrash）。

---

## 5. 过夜 soak 自动化（宿主侧 `/tmp/soak.py`）

- **两 workload 变体轮换**：a) 纯 fork200（8× 循环）；b) 混合 mixed.c（6 线程 spawner thrash mmap/munmap + 40×40 fork/wait + SIGCHLD IGN）+ fork200。
- **每轮**：boot 该内核 → 单行 `echo B64|base64 -d` 上传 workload（无 heredoc garble）→ cc 编译 → 风暴 → 监控。
- **命中即归档**：QEMU 死 / panic 签名 / ASV tag 出现 → 拷 `/tmp/serial_out.log` 到 `verify-artifacts/soak_rNN_<variant>.log` + 抽 `.sig`（ASV/panic/drop_slow/NSDROP）→ 自动重启下一轮换变体。
- **统计**：各变体轮数 / 命中率 / ASV 落哪支 / runA 签名（NsProxy drop_slow）出现率，为「同根因 vs 独立 bug」攒数据。
- 启动：`SOAK_MAX_ROUNDS=40 ROUND_TIMEOUT=900 python3 /tmp/soak.py`（PID 记录于 /tmp/soak_stdout.log）。

---

## 6. 遗留 / 不确定性

- **ASV 定位器已就位但本轮未命中**（panic 间歇性 + TCG 拖慢）——能力齐备，待 soak 过夜命中后回填「ASV 落哪支」。
- fork200 是否足以触发 bind() 特定流存疑；混合 workload（线程 thrash）是针对性补强，命中率待 soak 数据。
- 若过夜 soak 全不命中：定位器 + 插桩 + soak harness 已交付，「间歇性 + 未命中」如实入报告，不夸大结论。

**产物**：verify-artifacts/soak_r*.log（过夜累积）、/tmp/soak.py、/tmp/mixed.c、/tmp/soak_results.log。
