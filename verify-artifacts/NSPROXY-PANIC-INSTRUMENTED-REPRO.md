# NSProxy / 对象生命周期取证 — 插桩 + fork 风暴复现报告

任务（lead 指派）：抓「内核对象指针被清零」肇事现场→根因到具体写路径。
Timeline: tree-eef2e439d2f4c843 / nsproxy-panic。

## 结论摘要

**已完成**：①对象生命周期 owner 记账式插桩七件套落树并编译通过；②fork 风暴加压**复现内核 panic**；③把崩溃精确定位到一条 stale/foreign 地址空间绑定断言；④**排除插桩自身污染**（毒化哨兵全部早期假阳性，panic 附近零命中）。

**关键判断（诚实结论）**：
- 本轮 fork 风暴复现的 panic **不是 runA-panic 的同一签名**。runA-panic 是 `NsProxy::drop_slow+0x50`（rbx=0xffff80006ab2aec0，rip=0xffffffff80765661，NsProxy+0x18=net_ns 被写 0x1）；本轮该签名 **0 命中**。
- 本轮 panic 站点=`os/StarryOS/kernel/src/task/user.rs:76:14` `UserExecutionContext::bind()` **在用户线程入口**失败：`"user register image must bind to its current runtime context: RuntimeFailure(2)"`。
- 解码：`RuntimeFailure(2)` == `RuntimeStatus::InvalidHandle`（`components/ax-task/src/runtime/mod.rs:101`，字面注释 "A supplied handle is stale or unknown to the runtime"）。
- **同族判断**：与 runA-panic **同属「fork+wait+reap 并发下对象生命周期竞态（free-while-referenced / stale-foreign 引用）」大家族**，但**不同对象、不同表现、可能不同具体根因**——
  - runA 表现：NsProxy 内存被复用/写坏，net_ns 字段读成 0x1 → drop_slow 解引用崩溃。
  - 本轮表现：地址空间绑定 handle 在线程入口 bind() 时是 stale/foreign → InvalidHandle 断言。
  - 二者都是 fork+reap 压力下的对象引用失效，但**不能断言同一行写**；runA 的「指针被写 0x1」未在本轮复现。

## 插桩七件套（owner 记账式，改动留工作区 lead commit）

| # | 文件:行 | 打点 | 语义 |
|---|--------|------|------|
| 1 | mm/access.rs:1016 | `[WTRACE]` | UserMemoryProvider::write 写 user 前记录 va+paddr+space_id+len+head8+epoch（cap 20000，buf 头 8B ≤0xFFFF 才记防洪泛）——「谁写过该帧」 |
| 2 | task/mod.rs:356/362 | `[NSNEW]/[NSDROP]` | ProcessNamespaceUpdate::publish：Arc::new 后 / drop(previous) 前打 obj 地址+Arc::strong_count —— NsProxy 生命周期 owner |
| 3 | task/mod.rs:337 | `[PDDROP]` | ProcessData::drop：procdata+nsproxy obj+strong |
| 4 | namespace/mod.rs:84/67 | `[NSCTOR]` | new_root/clone_all/clone_for_unshare 构造器出口 |
| 5 | file/mod.rs:1014 | `[CLOSEALL]` | close_all_fds 入口（fd 表窗口取证） |
| 6 | syscall/task/wait.rs:379 | `[WAIT]` | sys_waitpid 入口（reap 时机） |
| 7 | mm/aspace/backend/mod.rs:1333 + :353 + :303 | `[WCGB]/[DEALLOC]/[FALLOC]` | with_current_page_backing 闭包 self+page+closure 三地址（APFP +0x28 取证）/ dealloc 帧 / alloc 帧 paddr→vaddr→size；POISON_SENTINEL=true |

捕获量：WTRACE 11369 条、WCGB 1003 条、FALLOC 2110、DEALLOC 2686（cap 均未打满）。

## fork 风暴复现

- 内核：patch2-1 + 上述插桩（starryos.bin md5 35b185f4b3e44a9e9aa5de3ca0e299ab）。
- 环境：QEMU TCG qemu64 `-smp 6 -m 2G`（与 runA-panic 环境一致）。
- 负载：3× fork200 并发 = 3×(200 轮×200 子进程) = 12 万 fork；纯 fork+子进程立即 `_exit(0)`+父 waitpid 收尸。每 fork 触发内核 `clone_for_unshare`（fork 的命名空间克隆）+NSNEW+收尸 NSDROP/PDDROP。
- **崩溃时间 t=366s**，单轮即中。panic 后 QEMU 退出（serial closed）。

## 崩溃精确定位 + 根因方向

```
ARCEOS_PANIC_EMERGENCY
panicked at os/StarryOS/kernel/src/task/user.rs:76:14:
user register image must bind to its current runtime context: RuntimeFailure(2)
```

站点代码（`task/user.rs:73-76`，new_user_task 用户线程入口闭包）：
```rust
let mut uctx = UserExecutionContext::bind(uctx)
    .expect("user register image must bind to its current runtime context");
```

`bind()`（`axruntime/src/thread/user_entry.rs:40`）经 `with_current_cpu_pin` 调
`validate_current_user_address_space(pin, selected_address_space)?` → `.map_err(runtime_status_error)`，
返回 `RuntimeStatus::InvalidHandle`。

`validate_current_user_address_space`（`axruntime/src/thread/address_space.rs:677-701`）在**任一**条件下返回 `InvalidHandle`：
```rust
if selected.is_none() { return Err(InvalidHandle); }          // 选中 handle 为空
if active_raw == 0 { return Err(InvalidHandle); }              // CPU 本地 active 发布为 0
let active = runtime_address_space(...)?;                      // handle 原始指针 0/未对齐=损坏
let selected = runtime_address_space(...)?;
if !same_logical_address_space(active, selected)               // CPU active AS ≠ 任务自身 AS（foreign！）
    || active.active_leases.load(Acquire) == 0                 // 无活动租约（已释放）
    || active.cpu_state.active_mask() & cpu_bit == 0           // 本 CPU 不在 active 掩码
    || current_hardware_root() != active.root()                // CR3 ≠ active AS root（陈旧翻译！）
{ return Err(InvalidHandle); }
```
→ **崩溃语义 = 「线程入口 bind() 时，当前 CPU 的 active 地址空间 / 硬件根与该任务地址空间不一致或已失效」**，正是陈旧/外来地址空间绑定，与跨 CPU TLB/外来地址空间主题同源。四种可能：AS 已被 reap 释放（active_leases==0）、父子 AS 交叉（foreign）、CR3 未切/陈旧、handle 损坏。

**根因方向**：fork+立即 exit+waitpid 收尸并发下，子线程 `new_user_task→bind()` 与其地址空间的建立/激活/释放存在**free-while-referenced 或 not-yet-active 竞态**——子线程入口 bind() 时其 AS 已被父 reap 释放、或尚未在本 CPU 激活、或父子 AS 交叉。建议下一步在 `bind()`/`validate_current_user_address_space` 的 4 个 InvalidHandle 分支各打一行 tag（区分 foreign vs lease0 vs CR3-mismatch vs handle-corrupt），并记录 selected.handle / active.root / hardware_root 三值，即可一击定位是「释放过早」还是「激活过晚」。

## 排除插桩污染（重要，保证结论真实）

POISON_SENTINEL=true 毒化哨兵本轮**全部命中均为早期启动假阳性，panic 附近零命中**：
- POISON-HIT 22 条全部 t≈11s：`first_clobber_off=0x0 val=0x0000000000003000`（页表/结构描述符 0x3000，跨分配域复用已知假阳性），无一在 t=366s panic 附近。
- cow-copy-dst-nonzero `dst_first=0xdeadbeefcafef00d` 全部 t≈11s（COW 拷贝前采样到目的帧残留 canary，拷贝覆盖即消，良性）。
→ **本轮 InvalidHandle 崩溃是真实内核完整性失败，不是毒化/插桩写坏内存所致。**

## 遗留问题与不确定性

1. **runA-panic（NsProxy+0x18=0x1「指针被写坏」）本轮未复现**（0 命中）。它与本轮的 AS-bind InvalidHandle 可能是**两个不同 bug**，也可能同一 free-while-referenced 根因的不同切面；现有证据不足以断言同一行写路径。需单独隔离 NsProxy 收尸路径（去掉 AS 相关插桩噪声）多轮统计其复现率与签名。
2. 本轮只跑了 1 次风暴即中 InvalidHandle；崩溃分布（哪个签名、复现率）需多轮统计才能区分「同根因多表现」vs「多独立 bug」。
3. backtrace 符号化不可靠（BT1 float_to_decimal/BT2 CStr::fmt/BT3 ModuleLoader::new 均为 stripped 符号表错配），仅 panic 站点 task/user.rs:76 与 BT4 sys_dup3(fd_ops.rs:642) 可信；符号须靠 objdump 反汇编比对确认。
4. WTRACE 头部阈值（≤0xFFFF 才记）可能漏记「非小值写坏」路径；若怀疑指针写坏需放宽阈值或改为全量环形缓冲。
5. 交叉判据（崩溃对象 paddr==近期 reap 归还帧）本轮未直接命中（InvalidHandle 是 handle 判定非 paddr 解引用），需在 AS-handle 释放/复用处补 paddr 级记账才能做帧交叉。

## 证据

- verify-artifacts/INSTR-FORKSTORM-PANIC.txt（panic 前 120 行遥测 + panic + backtrace）
- /tmp/serial_out.log（84314 行全量遥测，QEMU 已退出）
- starryos.bin md5 35b185f4b3e44a9e9aa5de3ca0e299ab（patch2-1 + 插桩）
- 插桩改动：os/StarryOS/kernel/src/{mm/access.rs,task/mod.rs,task/namespace/mod.rs,file/mod.rs,syscall/task/wait.rs,mm/aspace/backend/mod.rs}
