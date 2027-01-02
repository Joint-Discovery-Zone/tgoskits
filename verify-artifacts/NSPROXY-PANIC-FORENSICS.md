# NsProxy 内核对象指针清零 — 取证报告（nsproxy-panic）

**任务**：抓「内核对象指针被清零」的肇事现场 → 根因到具体写路径（tree-eef2e439d2f4c843, task=nsproxy-panic）。
**方法**：写路径 owner 记账式插桩 + 4-branch 定位器 + fork/thread 风暴过夜 soak 复现。

---

## 1. 现场回顾（runA-panic）

- **panic-A**：`NsProxy::drop_slow+0x50`（objdump `mov 0x18(%rbx),%rax` 后 deref）；rbx=0xffff80006ab2aec0，rip=0xffffffff80765661。
  - **根因判定**：NsProxy 对象**本体**的 `net_ns` 字段（+0x18）被外部写成 `0x1`（非法内核指针），drop 时解引用崩。
  - 证据：verify-artifacts/POISON-FORK200-PANIC.txt（md5 8a2d8fba9b269bfb8b7fe6a4035a1e23）。
  - ⚠️md5 失效注记（§13-C8，2026-12-21）：声明 md5 8a2d8fba… **失效**——实测工作树与 `git show HEAD:` 均为 943f049955d20e45b237342667502ccb（git 历史仅 179db0740 一版，从未变更），8a2d8fba… 对应原件不明；`POISON-FORK200-PANIC-FULL.txt` 已消失（2026-12-21 19:51 不可读）。本行 md5 按**快照语义**理解：撰写时点声明，复核以入库实测为准。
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

---

## 7. 过夜 soak 部署的取证工程教训（QEMU+串口+插桩自动化）

在把 soak 做成无人值守自动化的路上踩了 3 个真坑，都与「插桩自伤 + 串口命令注入脆弱性」有关，值得记进取证注记：

1. **插桩自伤：WTRACE 洪泛淹串口**。原 WTRACE 在每个 kernel→user 写上打点（filter `head<=0xFFFF` 过松 + cap 20000 + 每次做 `pin_aspace+translate` 昂贵调用）→ 开机 ~43s 就刷 2 万条日志，把串口命令注入淹掉，guest shell 被冲进 `>` 续行态。**WTRACE 只追 user 写方向，未必抓得到「内核对象被写坏」（那是内核内 memcpy）——害处已证、收益存疑**。降噪（filter `head<=1` + cap 50）后 WTRACE 从 2 万降到 34 条，串口恢复可用。教训：取证打点的「每个热路径一记」必须设上限 + 严过滤，否则观测手段本身破坏被测时序。

2. **guest shell 续行态卡死**。多行 heredoc 上传被串口噪声吞掉 → shell 停在 `>` 续行态，后续每条命令都被当续行吞掉、从不执行。修法：**每条注入前发 Ctrl-C(0x03)** 清续行态，立刻恢复 `root@starry:~#` 干净提示符。

3. **风暴起不来：后台子 shell 被收割 + 误判**。storm.sh 用 `( while true; ... ) &` 后台子 shell，非交互 shell 退出时收割 → 进程全死。且我 host 侧 `pgrep -f fork200` 看到 0 是**误判**（fork200 跑在 guest 里，host pgrep 根本看不见）——真相要用 guest 侧 `ps` + **pddrop 计数趋势**（guest 内核活动）判断。修法：改用 `nohup sh -c "while true; do ...; done" &` 自包含脱离式启动。验证风暴真起的判据 = pddrop 计数在 10s 内爬升（如 storm_delta=529）。

**过夜 soak 最终架构**（宿主 `/tmp/soak.py`）：每轮 boot 该内核 → 单行 `echo B64|base64 -d` 上传 workload（无 heredoc）→ Ctrl-C 前缀注入 cc 编译 → `nohup sh -c while...&` 起自包含风暴 → 以 pddrop 趋势验证风暴活性 → 监控 panic/ASV/QEMU 死 → 命中即归档 `verify-artifacts/soak_rNN_<variant>.log`+`.sig` → 自动重启换变体（fork200 / mixed 线程 thrash）。SOAK_MAX_ROUNDS=40，每轮 15min 上限，过夜跑。

---

## 8. 根因定位（决定性 — soak 稳定复现 + objdump 反汇编）

### 8.1 确定性复现（2/2 字节级同签名）
soak 两变体各命中 1 次，签名完全一致：
```
panicked at components/axcpu/src/arch/x86_64/trap.rs:107:5:
Unhandled #PF @ 0xffffffff806cfa87, fault_vaddr=VA:0x10, error_code=0x0 (PageFaultFlags(READ)):
```
rip 固定 `0xffffffff806cfa87`、fault_vaddr 固定 `VA:0x10`、READ 页错误。**读 NULL+0x10 = 0x10 →「内核对象指针被清零→解引用」根因确凿**。

### 8.2 根因函数 + 写坏字段（objdump 反汇编 faulting rip，symbolizer 可用）
**`CowBackend::prepare_cow_fault_inner`**（`os/StarryOS/kernel/src/mm/aspace/backend/cow.rs:1151`，COW fault 路径；⚠️行号快照：1151 为修复前快照行号，现 `prepare_cow_fault_inner` @ :1180（漂移 +29），引用以函数名为主）：
```asm
mov    0x10(%r14),%rcx        ; rcx = *(r14+0x10)   某对象
mov    0x20(%rcx),%rax        ; rax = *(rcx+0x20)   test null → je 跳过
test   %rax,%rax
je     ...
mov    0x28(%rcx),%rcx        ; rcx = *(rcx+0x28)   ← 被清零的指针 = NULL
mov    0x10(%rcx),%rdx        ; ★FAULT @ rip=0xffffffff806cfa87：*(NULL+0x10) → #PF VA:0x10
```
**写坏的字段 = 某对象的 +0x28 指针字段被并发清成 0**，COW fault 解引用它。**精确对上 panic-B「apply_prepared_page_fault 闭包对象 +0x28 指针清零」**（同签名、同 +0x28 偏移）。→ 根因族：**COW fault 的 page / cached-source 对象 +0x28 指针字段被并发清零**。

### 8.3 ASV 4-branch 未命中的判读
ASV tag 一次没打（asv={}）——**这条 panic 不走 address-space-validation 路径**，是 COW fault 直接解引用坏指针。原先「panic 经 bind→validate→InvalidHandle」的假设是**另一条 panic 模式**，与实际复现的这条不是一条路。ASV 保留（对 bind/validate 类 panic 有用），但对 COW-fault 类无效。

### 8.4 复现器 + 判活判据
- 两变体：a) 纯 fork200（8× nohup 循环）；b) mixed.c（6 线程 spawner thrash mmap/munmap + 40×40 fork/wait + SIGCHLD IGN）+ fork200。
- 风暴活性判据 = guest 内核 pddrop 计数在 10s 窗口爬升（storm_delta ~500）。
- 命中判据 = `Unhandled #PF ... fault_vaddr=VA:0x10` 或 `drop_slow`。

**下一步**：查 +0x28 是什么对象的哪个字段（page_object_for_frame / page.frame().provider::<CachedFilePage>() 链）、谁清的（并发 COW fork/exit vs cached-source backfill）。

### 8.5 +0x28 字段归属（定位进展 + 明日路线）
- **对象链已查明**（`prepare_cow_fault_inner` 内 `source.backing.copy_to(...)` 解引用链）：
  `page = page_object_for_frame(paddr) : Arc<PageObject>`（cow.rs:329）→ `page.frame().provider::<CachedFilePage>()`（file.rs:320 `CachedFilePage { backing: CachedPageBacking, page_number: u32 }`）→ `source.backing : CachedPageBacking`。
  `CachedPageBacking { frame: Arc<CachedPageFrame> }`（`fs/ax-fs-ng/src/file/page.rs:46`，#[derive(Clone)]）→ `CachedPageFrame { page: Option<Page>, bytes: Mutex<()> }`（page.rs:~66）。
- **faulting +0x28 解引用链**：objA=*(r14+0x10) 的 +0x28 指针（应指向 CachedPageFrame/其 page 内层）被清零 → `*(NULL+0x10)` = 读 `CachedPageFrame.page`（Option 内层）或 backing 内层字段。**写坏字段 = source.backing 页缓存 backing 链里的一个指针**（CachedPageBacking.frame 或 CachedPageFrame.page 的内层指针）。
- **谁清零（lead 问的判别）——倾向假说②「并发主动置 0」而非 UAF 复用**：`CachedPageFrame.page: Option<Page>` 与 `CachedPageBacking.frame: Arc<...>` 的**页缓存回收/退役路径**（cache eviction / writeback 完成 / `page = None` drop glue）会在 COW fault 读 `source.backing` 的同时把 backing 内层指针置 None/0。COW fault 用 `provider::<CachedFilePage>()` 拿到的是**对 backing 的能力引用**，但没有与 backing 退役互斥（`with_current_read_backing` 有 epoch/锁，`prepare_cow_fault_inner` 的 copy 路径未必持同一锁）→ 并发退役置 None vs fault 解引用 = 竞态。
- **明日路线**（精确定「对象类型+字段名+持有者」+ 坐实写者）：
  ① 反汇编把 `prepare_cow_fault_inner+0x1d0` 的 objA=*(r14+0x10) 逐寄存器对到源码局部变量（page vs cached_source vs backing），锁定 +0x28 是 `CachedPageBacking.frame` 还是 `CachedPageFrame.page` 内层。
  ② 找**写该字段的代码路径**：grep `page = None`、`CachedPageFrame` drop/replace、`CachedPageBacking` 构造/退役、`page.frame().set_provider/clear`、cache reclaim/evict/writeback 完成回调——确定「退役置 None」的精确写点。
  ③ owner 记账式写监听：在 +0x28 字段（backing 内层）写点前后打印「写者(函数+epoch)+新旧值」，配合已稳复现的 fork200/mixed 压测，抓到「谁在 COW fault 期间把它清零」。
  ④ 判别 UAF-复用 vs 主动置0：看 backing 退役是否伴随 Arc/CachedPageFrame 的 free（若 free 后复用写0=跨域复用假说；若退役路径显式 `page=None`/`frame=None` 而对象未 free=主动置0，即 Option drop glue）。
- 复现器（2/2 稳定）与根因函数（cow.rs:1151=修复前快照行号，现 :1180；prepare_cow_fault_inner）已固定；soak 持续跑攒命中率。

### 8.6 谁清零 —— 具体机制（假说②「退役/drop-glue 置 0」）
> **【勘误 2026-12-21 fix-tlb2】**：本节原结论「退役主动置 0（`_anchor=None` 置空点）」**不成立**——全仓 grep 证明 `_anchor` 构造后从不被写（仅 `objects.rs` 四个 FrameAllocation 构造点初始化（⚠️双锚标注勘误 2026-12-21：ctor 开行 `:121/:143/:171/:195`、`_anchor` 初始化行 `:125/:147/:178/:202`；原「121/143/174/198」系混锚，121/143 对 ctor 开行✓、174/198 与两锚均不符（对 ctor 开行 +3、对初始化行 −4））；`_anchor = None` / `take()` 形式的写者不存在；`CachedPageFrame::drop { self.page.take() }`（page.rs:225）是真实写点但写的是自身 page 槽，不是 _anchor）。精确写者 = 退役**释放路径**（对象 free 后 slab 复用/野写），机制级证据链见 §8.9。本节读侧分析仍有效；写侧结论以 §8.9 为准。

**读侧**（COW fault，`prepare_cow_fault_inner` → `source.backing.copy_to`）：
- `CachedPageBacking::copy_to`（`fs/ax-fs-ng/src/file/page.rs:170`）：`let _bytes = self.frame.bytes.lock(); let source = self.frame.address() as *const u64;`——读 `self.frame`（`Arc<CachedPageFrame>`）。
- `CachedPageFrame::address`（page.rs:~204）：`self.page.as_ref().expect("live cache backing owns its allocation").addr()`——**解引用 self.page 内层**。

**写侧/退役侧**（并发清零）：
- `Drop for CachedPageFrame`（page.rs:225）：`if let Some(page) = self.page.take() { crate::os::memory::dealloc_page(page); }`——**take() 把 self.page 置 None 并释放页**。
- `CachedPagePin::retire_invalidated`（page.rs:148）：退役 backing。
- `CachedFilePage.backing` 经 `page.frame().provider::<CachedFilePage>()`（cow.rs:1170）取得——**provider 返回裸引用指向 PageObject 的 frame-provider 槽，无生命周期 pin**。

**竞态窗口**：COW fault 用 `provider::<CachedFilePage>()` 拿到 `source`（裸引用），随后 `source.backing.copy_to()` 读 `self.frame.address()`。若**并发**发生页缓存退役/回收（`CachedPageFrame::drop` 的 `page.take()`，或 PageObject provider 槽被清），则 fault 读到的 backing 内层指针被置 0/torn → `*(NULL+0x10)` = #PF VA:0x10。
- **倾向「主动置 0」（假说②）**：退役路径显式 `page.take()` / provider 槽清空，对象未必 free；fault 侧 `provider::<CachedFilePage>()` 的裸引用**不 pin provider 生命周期**，与退役不互斥（copy_to 只锁 `frame.bytes`，不锁 provider 槽/生命周期）。
- **判别 UAF-复用**：若 backing Arc/CachedPageFrame 在 fault 读前已 free 后被复用写 0 → 跨域复用；但 `copy_to(&self)` 持 `&CachedPageBacking`（含 Arc clone）理应 keep frame 活——**除非 provider 槽被清导致 source 引用本身 dangling**，这才是真 UAF 窗口。→ **明日坐实点：provider::<CachedFilePage>() 的返回引用是否 pin 住 provider，还是裸引用可被并发清**（查 `frame().provider()` 实现：PageObject frame provider 的存储与生命周期）。
- **写监听落点**：`Drop for CachedPageFrame::drop` 的 `page.take()`、`CachedPagePin::retire_invalidated`、PageObject provider 槽写点——三处打「写者+epoch+新旧值」tag，配稳复现压测抓清零者。

### 8.7 provider() UAF 窗口（根因机制定案 —— UAF-after-retirement）
**关键实现**（`os/StarryOS/kernel/src/mm/aspace/objects.rs:99-103`；⚠️修复前快照：补丁①前 `provider` 为 `Option<&T>` @ :99-103，现状 provider @ :105-106 `Option<Arc<T>>`（`_anchor.clone()?.downcast`），引用以函数名为主）：
```rust
pub struct FrameLease { paddr: PhysAddr, bytes: usize, allocation: Arc<FrameAllocation> }
// FrameAllocation { base, bytes, release: Option<FrameRelease>, _anchor: Option<Arc<dyn Any + Send + Sync>> }
pub(crate) fn provider<T: Any + Send + Sync>(&self) -> Option<&T> {
    self.allocation._anchor.as_ref()?.downcast_ref()   // ← 返回裸 &T，指向 _anchor Arc 的堆内数据
}
```
**UAF 机制**：`provider::<CachedFilePage>()` 返回 `&CachedFilePage`，该引用指向 `_anchor: Option<Arc<dyn Any>>` 的 Arc 堆内数据，但**返回裸 `&T` 并不增加 `_anchor` Arc 的 strong count**（不 keep alive）。
- COW fault：`let cached_source = page.frame().provider::<CachedFilePage>()`（cow.rs:1170）拿到 `&CachedFilePage`（source），随后 `source.backing.copy_to(...)` 读 `self.frame.address()` → `CachedPageFrame.page.as_ref().expect(...)`。
- **并发退役**（勘误后表述）：`_anchor` 的 `Arc<dyn Any>` 被其持有者 drop（PageObject/FrameAllocation 退役释放路径）→ CachedFilePage 及其 `backing: CachedPageBacking{frame: Arc<CachedPageFrame>}` 被 **free**（非显式置 None）；`Drop for CachedPageFrame`（page.rs:225）`self.page.take()` 是真实写点但写自身 page 槽。
- 结果：fault 持有的 `source`/`source.backing` 变 dangling → 读到 free/复用/置 0 的内存 → **+0x28 backing 内层指针 = 0** → `*(NULL+0x10)` = #PF VA:0x10。

**判别结论（lead 问的②）**：**UAF-after-retirement**（机制=退役**释放**后 dangling 引用读到被 slab 复用/清零的内存；「显式置 0」表述见 §8.6 勘误——`_anchor` 从不被显式置 None）——退役释放路径（PageObject/FrameAllocation drop、CowPageIndex `reservation.retired` 链锁外 drop）free 掉 anchor/backing 后，fault 侧裸 `&T` 读到已回收内存。**这不是跨域随机复用**，而是**生命周期竞态**：`copy_to` 只锁 `frame.bytes`（page.rs:172 `let _bytes = self.frame.bytes.lock()`），**不锁 `_anchor`/provider 生命周期**，故 provider 可在 copy 期间被退役。
- **本质 bug**：`FrameLease::provider()` 返回裸 `&T` 而不 pin `_anchor` Arc 生命周期；调用方（COW fault copy 路径）在使用 `source.backing` 期间无 provider 槽锁，与退役互斥缺失。

**修复方向**：`provider()` 改返回 `Arc<dyn Any>` clone（或 `(Arc<_anchor>, &T)` 让调用方持 Arc）以 pin 住 backing；或 `copy_to` 全程持 `_anchor`/provider 槽锁与退役互斥；或 fault 侧 clone `CachedPageBacking`（含 `Arc<CachedPageFrame>` clone）后再 copy，不让裸引用跨退役窗口。

**写监听落点（已废弃路线）**：`FrameAllocation._anchor = None` 置空点、`CachedPageFrame::drop` 的 `page.take()`、`CachedPagePin::retire_invalidated`、PageObject frame provider 槽清空——四处打 tag 的 Live 插桩路线**未执行即被机制级证据取代**（§8.9：写者无需运行时抓取，反汇编+静态 grep 已闭环；且 _anchor 置空点不存在）。

## 8.8 签名普查（40 轮基线 soak_r* 归档，逐轮 PC 归属）

> ⚠️系列+日期标注（§13-C2，2026-12-21）：本节普查=**CEN 系列**（40 轮 soak_r*，*.baseline.* 归档 2026-12-21 04:48–05:04，03:43 构建基准）。「17 轮 VA:0x1、主力=Arc<FrameAllocation>::drop_slow、真 NsProxy 仅 1 轮」勘误与「『NsProxy panic』是 misnomer」**保留**；与 NSPROXY-FIXTLB2-ADDENDUM §2「~24 轮 VA:0x1」为**不同阶段口径并存**（系列/计数脚本口径不同，非互斥、非推翻），待 census 脚本口径（b2b2f61f9）复核后统一。
方法：对 verify-artifacts/soak_rNN_<variant>.log 提取 `Unhandled #PF @ (PC), fault_vaddr=VA:xxx`（\bVA:0x1\b 精确区分 VA:0x10），addr2line 符号化 8 PC（对象 starryos.1835e6b5 ELF，与 cfe9afc8 插桩镜像布局一致——8/8 PC 语义吻合印证）。

| PC | 函数 | fault VA | fork200 | mixed | 合计 |
|---|---|---|---|---|---|
| 0xffffffff807e87ed | `Arc<FrameAllocation>::drop_slow` | 0x1 | 10 | 3 | **13** |
| 0xffffffff806cfa87 | `CowBackend::prepare_cow_fault_inner`（cow.rs:1151，修复前快照行号，现 :1180） | 0x10 | 1 | 3 | **4** |
| 0xffffffff807e88b4 | `page_index::rebalance` | 0x31 | 2 | 2 | **4** |
| 0xffffffff807e90e0 | `CowPageIndex::prune_one` | 0x1 | 1 | 1 | **2** |
| 0xffffffff807e883e | `page_index::take_min` | 0x21 | 0 | 1 | 1 |
| 0xffffffff806c2200 | `CowBackend::index_new_frame` | 0x1 | 0 | 1 | 1 |
| 0xffffffff806d4c47 | `MappingOperation::with_current_page_backing`（§8.2 panic-B） | 0x11 | 0 | 1 | 1 |
| 0xffffffff807f2711 | `Arc<NsProxy>::drop_slow`（真 NsProxy） | 0x1 | 0 | 1 | 1 |
| 0x0 | call-NULL（rip=0） | 0x0 | 0 | 1 | 1 |
| — | clean（无 panic） | — | 6 | 6 | 12 |

- 命中率：fork200 14/20=70%，mixed 14/20=70%——**两变体命中率无差异**；mixed 签名谱更宽（8 种 vs fork200 的 4 种），mmap/munmap churn 放大树节点/退役链竞态面。
- user.rs:76（bind InvalidHandle）零命中。
- **勘误（推翻前任 panic-A 归因）**：主力 VA:0x1×13 轮实为 `Arc<FrameAllocation>::drop_slow`，非 NsProxy；真 `Arc<NsProxy>::drop_slow` 仅 1 轮。"NsProxy panic" 是 misnomer。

## 8.9 写者拍死 + 家族关系定论（补上 §8.7 前向引用）
**写者 = CowPageIndex 退役 free 路径 + slab 复用写坏**（UAF-after-retirement）。证据链：
1. **静态**：全仓 grep 无 `_anchor = None` 显式写点（§8.6 勘误：从不显式清零）——「写者」不是一行写代码，而是退役释放存储、随后被 allocator 复用写小整数/新对象的路径。
2. **free/drop 点全景**：`CowRollbackOwner::complete`（cow.rs:76 drop(retired)）、`publish_page_object`（cow.rs:349 drop(displaced)）、`ensure_weak_page_identity`（cow.rs:389/392 drop(reservation)/drop(displaced)）、`discard_pending_index_entry`（cow.rs:549 drop(retired)）、`insert_pending_page`（cow.rs:567 drop(reservation)）、`CowPageIndex::remove_node/take_min/prune_one` 链上 Box\<Node\> 退役 drop、`CachedPageFrame::drop`（page.rs:225 page.take()，写自身 page 槽）。节点经 `retire()` 入 reservation.retired 链，**锁外 drop 时 free 存储**。
3. **运行时实证**（补丁①落地后 round-1 复现）：panic PC 0xffffffff8095ad5e = `prepare_cow_fault_inner` 补丁① clone 动作 `lock incq (%rcx)`，rcx=0x1——**Arc 指针在 clone 之前已被写坏（=0x1）**，坏写落在 fault 持引用窗口内/之前，证明退役 free+复用与读侧并发交错。此证据亦证明补丁①（护读侧）不治本，需补丁②（治写侧时机）。
4. **字段级同根**：VA:0x10 = 读 `_anchor` fat-ptr **vtable 半边=0**（data≠0,vtable=0）→ `*(NULL+0x10)`；主力 VA:0x1@drop_slow = drop FrameAllocation 时对 `_anchor` ArcInner `lock decq (%rax)`，**data 半边=0x1** → `*(0x1)`。同一 `FrameAllocation._anchor` 字段的两个半边——**panic-A（主力）与 VA:0x10 同根**。VA:0x31/0x21 = `Node.left=0x1` → `*(0x1+0x30/0x20)`（rebalance/take_min），同 CowPageIndex 退役链 Node 存储被复用写坏。
5. **家族结论**：28 panic 中 27 轮同属一个对象图（FrameAllocation._anchor + CowPageIndex Node）退役 UAF-after-retirement 家族（含 §8.2 panic-B VA:0x11 一并符号化归入 with_current_page_backing 读 dangling backing）；真 NsProxy 1 轮 + rip=0 1 轮为邻近受害/不可判定。**panic-A 主力与 VA:0x10 是同一根因（同 _anchor 字段），非独立 bug**；前任「NsProxy drop_slow」标注系符号化缺位下的误标。

> ⚠️统一口径（§13-C3，2026-12-21）：本节「同一根因」与 §11.3「不同根因、同族手法」两说**归一**为 lead 口径：**同一 corruption 域（小整数落指针槽），VA:0x1/0x10/0x21 同域不同表现、非独立 bug；写者=跨域 UAF 野写（候选①）高度可信，运行时定罪待 probe7/堆打桩**。原文留档不删。「写者拍死」强度同步按 C4 统一：机制级定罪（写者类=UAF-after-retirement/跨域 stale &mut 野写），具体写点未点名（probe7/堆打桩待命中）。

## 9 修复补丁（3 文件 +118/-12，工作区未提交 diff）
### 补丁① provider() pin（objects.rs +10/-2）
`provider<T>() -> Option<Arc<T>>`：`self.allocation._anchor.clone()?.downcast::<T>().ok()`。调用方持 Arc clone，pin 住 `CachedFilePage`/`backing` 生命周期，裸 `&T` 不再跨退役窗口。8 处 `provider::<T>()` 调用点全部跟进（普查清单见 §8.7 修复方向；无同类裸引用残留，grep 零旧 API）。
### 补丁② CowPageIndex 退役 graveyard（cow.rs +45、page_index.rs +75）
把「退役存储立即 drop」改为「延迟到安全点 drop」，切断 free 与并发读者的竞态窗口：
- `CowPageIndex.graveyard: CowPageIndexReservation`：retire 链（`node.right=self.retired.take(); self.retired=Some(node)`）+ `retired_owner` 收容槽。
- `absorb()` **零分配**指针手术合并（prepared 无主节点入链；retired 链头插；owner 单槽，溢出交调用方锁外 drop）——IRQ 保存锁下合法（不触分配器析构）。
- API：`bury()/bury_owner()/take_graveyard()` + cow.rs 包装 `pages_drain/pages_bury/pages_bury_owner`。
- **安全点 drain**：六个入口函数开头 `pages_drain`（complete/page_object_for_frame/publish_page_object/restore_page_identity/discard_pending_index_entry/insert_pending_page）——take 出上一操作周期的 graveyard、锁外 drop，读者跨一个操作周期仍见活存储。
- 原 6 个 drop 点全部改 `pages_bury*`；`retire()` 增 release 防御：仍带 left/right 的节点直接 `mem::forget` 泄漏 + warn（泄漏优于腐化链）。
- 编译修复：`absorb` 解构改 `ref`（CowPageIndexReservation 实现 Drop，E0509 不可移出）+ 调用点类型对齐（E0308）。
- 构建：197s 干净通过（0 err 0 warn），内核 md5 `b53919643b61e3d7b650cd9c6b41d93f`，ESP BOOTX64.EFI 同步同 md5。
- **环境注记**：`dsh-start.sh` 的 koffi guard 在宿主 /opt/dsh 上误报 `FATAL: koffi repair verification failed (got MISSING)`（guard 对宿主 node 路径的兼容性问题，非内核构建问题）；本次绕行 = `cargo xtask starry build --arch x86_64` + 手动 cp starryos.bin→starryos.esp/EFI/BOOT/BOOTX64.EFI。guard 逻辑修复另行安排（lead 已确认不阻塞）。

## 10 验证数据
（待补：fix_r* 20 轮 soak 结果表 + 回归套件 fork200 200×200 / monkey-02v / mapping-churn / cross-modify / T3 `&+wait` 不恶化对比）

## 11. round-1 地面真相与 panic-A / VA:0x10 家族关系（2026-12-21 夜间收尾，fix-tlb2）

### 11.1 panic-A 崩溃链（构建匹配符号表地面真相，勘误重写）

> **勘误（fix-tlb2，2026-12-21 12:35）**：本节初版误用「前任旧构建符号表」+ .sig 垃圾标签（把 drop_slow+0x22 标成 NetlinkSocket::local_pid 之类），并把 .sig BT 帧地址 0xffffffff80704859 误当崩溃 RIP、误报 READ。以下为 raw log + 构建匹配符号表（`nm -n target/x86_64-unknown-none/release/starryos`（204MB ELF，03:43 构建 = soak 运行内核）+ objdump 对齐解码）逐帧重符号化的地面真相。

- 崩溃签名（fix_r01 与 fix_r03 **同一现场**）：`Unhandled #PF @ 0xffffffff806c5881, fault_vaddr=VA:0x1, error_code=0x2 (WRITE)`。
- 崩溃指令（objdump 验证恰在指令边界）：`f0 48 ff 08  lock decq (%rax)` -> `je ...`，位于 `alloc::rcs::arc::Arc<starry_kernel::namespace::NsProxy>::drop_slow+0x21`（函数基址 0xffffffff806c5860），rax=0x1（被踩的 ArcInner 句柄）-> decq 递减强计数 = **WRITE 崩**。
- 真实调用链（trap BT raw ip 逐一重符号化）：
  `ax_task::runtime::service::reclaim::task_work_service_entry`（任务回收服务）
  -> `ax_task::sched::system::task_system::deferred_work::TaskSystem::*`（延迟任务工作）
  -> `starry_kernel::task::scheduler_task::starry_user_task_drop`
  -> `core::ptr::drop_glue<starry_kernel::task::thread::Thread>`
  -> `Arc<starry_kernel::task::ProcessData>::drop_slow`
  -> `Arc<NsProxy>::drop_slow`（六字段 0x0/0x8/0x10/0x18/0x20/0x28 逐个 decq 遍历）-> 某字段句柄=0x1 -> WRITE 崩。
- **性质修正**：panic-A 不是「进程退出直落」（旧链条是 .sig 垃圾标签的幻觉），而是**延迟任务回收（deferred reclaim）路径**：reclaim 服务收割已退出 task 时，其 ProcessData/NsProxy 内的字段句柄已被踩/复用。
- TrapFrame：rax=0x1，rcx=0x80000001，rdx=0x80000000，rdi=rbx=0xffff80004c73e880（drop_slow self），r13=0xffff80004c630010，r15=0xffff80004c73e340（与 self 同 slab 区域，相距 0x540）。
- 符号化勘误存档：fix 系列 .sig 标签全部不可信（符号器拿前任旧构建 sym 解新构建地址，连 NetlinkSocket::local_pid、sys_prctl 等幻觉标签都有）；40 轮旧归档 .sig 用的是当时构建的 sym，标签有效（census 的 `Arc<FrameAllocation>::drop_slow` 归属按旧构建成立）。旧构建 FrameAllocation、新构建 NsProxy——「drop_slow 踩 0x1 句柄」形态跨构建跨类型出现，是同族手法（UAF-after-retirement）的又一正证。
- 环境注记：仓库根 starryos_*.sym 与 os/StarryOS/starryos.bin 在 12:15-12:25 间被清理（疑与构建缓存管理有关）；真产物恒在 `target/x86_64-unknown-none/release/`（starryos ELF 带完整符号表、starryos.bin、starryos.esp）。符号表重建法：`nm -n target/x86_64-unknown-none/release/starryos > /tmp/starryos_regen.sym`。

### 11.2 NsProxy 内存布局（b27 详录）

`nsproxy: RawSpinLock<Arc<NsProxy>>`（task/mod.rs:340）；`NsProxy` 六字段 `Arc<RawSpinLock<..>>`：uts_ns(+0x0)/ipc_ns(+0x8)/pid_ns_for_children(+0x10)/net_ns(+0x18)/user_ns(+0x20)/cgroup_ns(+0x28)（namespace/mod.rs:23-37）。生命周期：`snapshot()`（clone Arc）、`publish()`（Arc::new(replacement) → mem::replace → drop(previous)）、`unshare_*`（clone_for_unshare → 事务发布）、`ProcessData::drop`（lock → [PDDROP]）。双 Drop 链：drop_slow_release 先 inc 再 dec 六字段。

### 11.3 家族关系结论（证据驱动）

**panic-A（VA:0x1, Arc<NsProxy>::drop_slow）与 VA:0x10（COW backlog 解引用）判定为不同根因、同族手法**：

- 反证（独立性）：30% 即命中的 fork200 稳定变体连跑多轮，round-1 只出 panic-A、**未同时再现 VA:0x10 COW 签名**。若同根因（同一写者清两处），高土壤下双签名应共现或交替。两签名落在完全不同的子系统（页缓存 COW vs NsProxy 生命周期），各自有独立的退役/发布机制。
- 正证（同族手法）：两案都是「Arc 生命周期退役/竞态 → 字段句柄被踩成微值（0x1/0x10）或置零 → 内层数据指针解引用 VA=微值」的 **UAF-after-retirement** 形态；panic-A 的 0x1 是外壳句柄（ArcInner 指针）微值，COW 的 0x10 是内层 backing 指针 NULL+0x10——「退役清零/微值入侵」同一手法、不同容器。
- 旧账处理：~13 轮旧 census 中 `.sig` 标签的 drop_slow 归属不可信（见 11.1 勘误），panic-A 旧账**归属存疑**；fix_r01/r03 实测归属 = `Arc<NsProxy>::drop_slow+0x21`（真链=延迟任务回收路径，见 11.1 勘误重写）。
- koffi `_mapping` 一次性所有权 → 退役 drop 免费 UAF = **双生命周期判死**（已写入报告 §10，保留）。

> ⚠️统一口径（§13-C3，2026-12-21）：本节「不同根因、同族手法」与 §8.9「同一根因」两说**归一**为 lead 口径：**同一 corruption 域（小整数落指针槽），VA:0x1/0x10/0x21 同域不同表现、非独立 bug；写者=跨域 UAF 野写（候选①）高度可信，运行时定罪待 probe7/堆打桩**（即本节细化版：不同容器/不同触发链，同一 corruption 域）。原文留档不删。

### 11.4 panic-A 写者假说与探针设计（patch3，lead 四点要求 m00771）

- 假说 A：NsProxy 构造/克隆时源句柄已被踩（clone_for_unshare/clone_all 复制点把 0x1 复制进来）。
- 假说 B：NsProxy Arc double-drop（UAF-after-retirement 同款）——同一对象两次 drop，第二次在退役/释放后。
- 假说 C：构造后被踩（外部写者在 NsProxy 存活期写坏 +0x8/+0x10 槽）。
- 探针（patch3_nsproxy_guard.py，已备好待 soak 后应用）：
  ① `NsProxy::audit()`：对象地址+六句柄+单调 epoch 一行 dump；构造（new_root/clone_all/clone_for_unshare 尾部）与 publish、Drop 时强制打，与 NSCTOR/NSDROP/PDDROP 环形日志配 epoch——可回答「drop 时字段是构造值还是已被踩」（区分假说 A/C）。
  ② clone_all/clone_for_unshare 入口 `audit(".src", false)`：源句柄廉价校验，可疑值（< 0xffff800000000000）才 warn（假说 A 入侵点）。
  ③ Drop 守卫 + 32 槽环：同一地址在无 ctor/publish 审计间隔内二次 drop → `[NSGUARD][CRIT] DOUBLE-DROP`（假说 B）。
  ④ 验证判据：修复补丁①②③ 20 轮 soak 零 VA:0x10 = COW 家族验收通过；panic-A 立为独立 issue 继续攻。

### 11.5 写者猎杀插桩实际部署与教训（fix-tlb2，2026-12-21 凌晨-下午）

> §11.4 的 patch3_nsproxy_guard.py 计划被实际实现替代（更轻量、只打 BAD）：**patch3_probes.py**（probe_slots 六槽扫描 + `impl Drop for NsProxy` 的 [NSDROPX] 双 drop 32 槽环）+ **quiet_probes.py**（静默模式：[NSPROBE] active 标记一次，仅 BAD 打 warn）+ **PUBCH 变体修复**（mod.rs:1437 `let skip = !(discr == 5usize || discr == 6usize);`）。探针埋点：NsProxy 构造（new_root/clone_all/clone_for_unshare）、publish()（[NSCTOR]/[NSDROP]/[NSNEW]）、task/mod.rs:354 发布链。NSPROXY_EPOCH 单调递增（发布时 fetch_add）配 stamp 标记法判写者。

**DWARF 实测布局（ground truth，勘误 supersedes 任何推演值）**：
- `MappingOperation` 176B：file_use@0、kind@8。`MappingOperationKind` 168B enum：判别式@144（=self+152）；**Linear=3 / Cow=DEFAULT（DW_TAG_variant 无 discr_value，Abbrev 20）/ Shared=5 / File=6**（变体 payload 均 struct{__0:@0}）。
- `CowBackend`{start@0, **page_size@8=0x1000（合法整数！）**, mapping_id@16, pages@24, cache_domain@32, name@40, file@64, shared@160}；`LinearBackend`{page_objects@0, start@8, start_paddr@16, mapping_id@24, anchor@32, shared@48}；`Node`{entry@0, left@32, right@40, height@48}。

**[PUBCH] 探针两轮误报教训（方法论级）**：
1. 把 CowBackend.page_size（0x1000）当指针链基址 → 每次 COW 发布误报一条 warn = 串口洪水（148,936 行/轮级）。
2. 变体判别修复 `skip if d==3||d==4` 失败于 **Cow=DEFAULT 变体**——niche/默认编码枚举**必须查 DW_AT_discr_value 是否存在**，不能假设连续编码。二次修复 `skip unless d==5||d==6`（仅 Shared/File 走链检查）后静默。
3. grep 探针标记要按原文写（`[NSPROBE] active` 的中括号导致一次误报「标记 0 次」）。

**探针轮早期数据（12 轮 soak，PID 183378，07:03 起）**：[NSNEW BAD]/[NSDROPX BAD] **零命中**（grep 不受串口洪水影响，可信）——NsProxy 六槽句柄路径暂无腐蚀迹象；[NSPROBE] active 在。R1 fork200 timeout 无 panic、R2 mixed 在跑（洪水核，基线轮），R1-R7=基线（fix 前）、R8 起=fix+probe6。〔⚠️C6 勘误 2026-12-21：原记「PID 183376…R3 起=修复核」有误——以 ADDENDUM §5.1/soak A 状态日志为准：PID 183378（183376 疑为 python 父进程 PID 或笔误）、R1-R7=基线、R8 起=fix+probe6（R5/R6 panic 08:10/08:17 落基线段佐证）〕

**6.5x 减速谜（open）**：探针构建 storm_delta（=grep -c PDDROP 10 秒窗口）42-74 vs 基线 450-490。已排除：串口流量（探针版流量远低于基线仍慢）、frame-pointers（rustc 调用行固有参数 `-Cdebuginfo=2 -Cstrip=none -Cforce-frame-pointers=yes`，全构建共有）。备选：①探针构建优化退化；②**减速本身是腐败症状**（page_index 树退化→遍历变慢；retirement 链腐蚀→内存压力）。判别实验：每轮记录 storm_delta × 崩溃签名相关性（page_index 族随减速同消长=假说②）。

> ⚠️极性勘误（§13-C5，2026-12-21）：上段「42-74=慢」**作废**——以 PARKGEN-REAP-ANALYSIS.md §0 为准：**42-74=洪水在场=快（收割及时）；543-634=静默=慢**。「探针构建 6.5x 减速」归因不成立；「基线 450-490」出处不明（ADDENDUM R1-R12 表无对应值，高值段为 543-634，见 CONSISTENCY-REVIEW C5）。本谜挂起，待 storm_delta 定义统一（事件率=10s 窗口 PDDROP 增量）后重算重述。

**杂项**：CEN-R6（旧 census 系列，§12/§13-C1）精确反汇编重推降级 moot（CEN-R6 时代 ELF 已被构建覆盖；结构布局类结论以 DWARF 现值为准，代码变更不影响布局）；CEN-R6 链模型修正（r12 可能是内联 callee 上下文；Cow 变体下 self+0x10=page_size 整数，若 r12=MappingOperation 则 CEN-R6 应崩 VA:0x1020 而非 VA:0x1）已报 lead 转取证勘误。audit-erratum 就地勘误（42e2d09b0，落档于本节）要点：**wake_batch_next(AtomicPtr)@392 = B2 代数 store(1) 优先落点**（与 ordinary_park_generation 写点@360 仅 +32B）；reap_signal@456；±48B 漂移上界作废；判读基准=ThreadCore@336/344/360/392/456 + NsProxy 六槽。数据保全：verify-artifacts/ 基线 fix_r*/soak_r* 共 105 文件已改名 *.baseline.*（R11/R12 page_index 签名原件=fix_r11_fork200.log.baseline.log、fix_r12_mixed.log.baseline.log）+ 副本 baseline-12r/。

### 11.5-补 [PUBCH] 探针正式禁用（三号真相）
R3（静默 skip 后）洪水仍续且 page= 为真堆指针（0xffff8000…）触发点 slot<0x10000——链探针 `*( *(self+0x10)+0x20 )` 对 File/Shared 变体同样 OOB 误读（CachedPageBacking 仅 8-16B，+0x20 越界读垃圾值）。**定案：[PUBCH] 编码的是 CEN-R6 崩溃时寄存器链、不是运行时不变量，整体方法论错误**。处置：mod.rs:1437 `let skip = true;`（注释指向本节）；k/slot 读保留（guarded，无害）。教训：崩溃现场寄存器链只能当取证线索，不能当通用不变量移植进探针。
- 工程坑：`-D warnings` 下 skip 改常量后 `discr` 未用即编译失败（unused variable），改 `_discr`。教训：探针静默化时同步清点变量使用。
- 现役探针（唯一有效）：[NSNEW BAD]/[NSDROPX BAD]（NsProxy slot 扫描）；[NSDROP BAD] 已静默。

## 12. CEN-R6 崩溃链模型勘误（2026-12-21）

> **⚠️ C1 消歧（§13，2026-12-21）**：本节 R6 改标 **CEN-R6**（旧 census/*.baseline.* 系列，`fix_r06_mixed.baseline.log:301462`，RIP 0xffffffff80703765，WRITE，03:43 构建、04:48–05:04 归档），与 NSPROXY-FIXTLB2-ADDENDUM §3.3 的 **SOAK-R6**（soak A 系列，`fix_r06_mixed.log:100108`，RIP 0xffffffff808b6ae0，VA:0x1 READ、rax=0x0，lower_bound 家族，07:03 起）是**两个系列的两个崩溃**、各自属实；「R6」一名两义的标签冲突已消解，凡引 R6 必须带系列限定，两份引文不得互当同一现场。

> 勘误人：audit-erratum（勘误人署名，同 storm-reap/fix-tlb2 惯例；勘误就地落档于本节，无独立 audit-erratum.md 文件）。证据基线：CEN-R6 崩溃记录 `verify-artifacts/fix_r06_mixed.baseline.log`（`Unhandled #PF @ 0xffffffff80703765, fault_vaddr=VA:0x1, error_code=0x2 (WRITE)`，TrapFrame r12=0xffff8000722c7300、r15=0xffff8000722c7390=r12+0x90；BT 标签为旧符号表产物、同 §11.1 勘误不可信）+ DWARF 现值（bin md5 353007461f21）。

1. **CEN-R6 签名 `finish_page_publication+0x185` 崩溃链 `*( *(self+0x10)+0x20 )` 修正**：该链**仅在非 Cow 变体（Linear/Shared/File）下成立**；Cow 变体下 +0x10 落 CowBackend.page_size@8 = 0x1000，是**合法整数字段**、不是指针（[PUBCH] 探针 k10=0x1000 实测吻合；若 r12=MappingOperation，CEN-R6 应崩 VA:0x1020 而非 VA:0x1）。崩溃时 r12 很可能不是 MappingOperation 而是内联 callee 上下文（`finish_page_publication` 已内联，nm 无独立符号）。重建精确链需 CEN-R6 时代 objcopy 前 ELF，已被构建覆盖（`/tmp/build_syms` 已空）→ **降级 moot**；结构布局以 DWARF 现值（bin md5 353007461f21）为准，代码变更不影响布局。

2. **[PUBCH] 探针方法论教训**：崩溃寄存器链只能当取证线索，**不能当运行时不变量移植进探针**。R3 实样 page= 真堆指针（0xffff8000…）触发 slot<0x10000 误报；CachedPageBacking 仅 8-16B，+0x20 为 OOB 读垃圾。探针已禁用（mod.rs:1437 `skip=true`）。

3. **DWARF 判别式教训**：niche 编码枚举的默认变体（Cow=DEFAULT 无 `DW_AT_discr_value`）判别**必须查 discr_value 是否存在**，不能假设连续编码。

## 13. FORENSICS 一致性勘误（2026-12-21，照 lead 统一口径）

> 来源：cross-audit 跨文档一致性审查 CONSISTENCY-REVIEW.md（39f9802f3）C1/C2/C3/C5/C8。本节只改本文件，ADDENDUM 侧对应项不在本文件范围。原文一律留档不删；就地标注与本节同口径。

1. **C1 R6 消歧（严重）**：本文件的 R6（§12、§11.5 杂项）改标 **CEN-R6**——旧 census/*.baseline.* 系列，`fix_r06_mixed.baseline.log:301462`，`Unhandled #PF @ 0xffffffff80703765, VA:0x1, WRITE`（03:43 构建，04:48–05:04 归档）；NSPROXY-FIXTLB2-ADDENDUM §3.3 的 **SOAK-R6** 为 soak A 系列，`fix_r06_mixed.log:100108`，`Unhandled #PF @ 0xffffffff808b6ae0, VA:0x1, READ`（rax=0x0，lower_bound 家族，07:03 起 soak）。**两个系列两个崩溃、各自属实**，「R6」一名两义的标签冲突已消解：凡引 R6 必须带系列限定（CEN-R6 / SOAK-R6），两份引文不得互当同一现场。

2. **C3 家族口径归一（严重）**：§8.9「panic-A 与 VA:0x10 同一根因」与 §11.3「不同根因、同族手法」两说**归一**为 lead 口径：**同一 corruption 域（小整数落指针槽），VA:0x1/0x10/0x21 同域不同表现、非独立 bug；写者=跨域 UAF 野写（候选①）高度可信，运行时定罪待 probe7/堆打桩**。即 §11.3 的细化版：不同容器/不同触发链（_anchor fat-ptr 两半 vs Node Link 槽）、同一 corruption 域，非独立 bug 亦非同一崩溃链。写者判罪强度同步统一（C4）：**机制级定罪**（写者类=跨域 stale &mut UAF 野写/UAF-after-retirement），**具体写点未点名**（probe7/堆打桩待命中），「拍死」类措辞按此理解。

3. **C5 storm_delta 极性勘误（中）**：§11.5「42-74=慢（探针构建 6.5x 减速）」**作废**——以 PARKGEN-REAP-ANALYSIS.md §0 为准：**42-74=洪水在场=快（收割及时）；543-634=静默=慢**。「基线 450-490」出处不明（ADDENDUM R1-R12 表无对应值，高值段为 543-634）。「6.5x 减速谜」连同归因备选一并挂起，待 storm_delta 定义统一（事件率=10s 窗口 PDDROP 增量）后重算重述。

4. **C2 census 归属标注（严重）**：§8.8 普查为 **CEN 系列**（40 轮 soak_r*，*.baseline.* 04:48–05:04 归档，03:43 构建）。「17 轮 VA:0x1、主力=Arc<FrameAllocation>::drop_slow、真 NsProxy 仅 1 轮、『NsProxy panic』是 misnomer」勘误**保留**；与 ADDENDUM §2「~24 轮 VA:0x1」为**不同阶段口径并存**（系列/计数脚本口径不同，非互斥、非推翻），待 census 脚本口径（b2b2f61f9）复核后统一。

5. **C8 POISON md5 失效注记（轻）**：§1 声明 md5 `8a2d8fba9b269bfb8b7fe6a4035a1e23` **失效**——实测工作树与 `git show HEAD:` 均为 `943f049955d20e45b237342667502ccb`（git 历史仅 179db0740 一版，从未变更），8a2d8fba… 对应原件不明（记错或未入库副本）；`POISON-FORK200-PANIC-FULL.txt` 已消失（2026-12-21 19:51 报 No such file）。§1 证据行按**快照语义**理解：md5 为撰写时点快照声明，复核以入库文件实测为准。

6. **C6 soak 身份/轮次-成分勘误（闭环，2026-12-21）**：§11.5 探针轮早期数据段「PID 183376…R3 起=修复核」**更正**为 **PID 183378、R1-R7=基线（fix 前）、R8 起=fix+probe6**（ADDENDUM §5.1 口径正确，soak A 状态日志 R1-R10 逐轮佐证，R5/R6 panic 08:10/08:17 落基线段）；PID 183376 疑为 python 父进程 PID 或笔误。

> 本次未处理（CONSISTENCY-REVIEW 其余项，归各自文档责任人）：C7（T3 基线双口径 90/100 vs 99-100/100）、C9（ADDENDUM 体积/.sig 声明）、C10（已自愈）、C11（REPRO-RESULTS.md 失效引用）、C12（hunk 计数）——见 CONSISTENCY-REVIEW §6 建议表 R7/R9–R12。（C6 已由本节第 6 条闭环；C13 中本文件部分已闭环，WAKESTATE bin md5 快照标签注记见 WAKESTATE-LAYOUT-AUDIT.md:132 §2.5（2026-12-21 就地勘误）。）

## 14. POISON-HITS 82 独有 PA 分类（2026-12-21 补搜）

- **来源**：`serial_out.old.log.gz`（Dec 20 约 4.8h 长会话全量串口；易失区抢救性转存，f6e4919a1）内 92 条 POISON-HIT / 82 个独有 PA——与 `POISON-HITS-full.txt` 的 93 个 PA 仅 5 个重叠，系**另一次毒化哨兵运行的独有命中语料**。时间窗 t=7.2–343.9s，canary 残留 32–140+/496，first_clobber_off 分布 89×0x0 + 2×0x380 + 1×0x180。
- **背景**：同批补搜证实 NsProxy drop_slow 全量 TrapFrame 已灭失（runA 会话串口被覆盖，两份抢救档+全 /tmp 均无），本节分类是该批语料的独立产出。

### 14.1 四型画像表（92 条全覆盖）

| 型 | 条数 | 值画像 | 与主线关联判读（旁证级：机制相容，非写点定罪） |
|---|---|---|---|
| 清零型 | 43 | val=0×43 | 与「用户帧释放后跨分配域复用、批量清零穿窗」机制相容（SPEED-NSPROXY-PANIC 统一机制假说「0 端」） |
| 结构描述符/边界图案型 | 25 | 0x3000×13、0x2000×6、0xfffffffc7fffffff×6 | 页表/结构描述符值落帧＝已知早期假阳性域（跨分配域复用，同 POISON-HITS-full.txt 已录型）；0xfffffffc7fffffff＝47-bit canonical 边界图案 |
| 内核文本指针型 | 9 | val=0xffffffff8001efdf×9（**同值定点重复写**） | 内核 .text/.rodata 指针值写入帧、9 次同值，与「陈旧指针/陈旧映射指向已释放帧」机制相容 |
| 用户态内容型 | 6 | 用户 mmap 地址×5（0x4af84000/0x4b3d1000/0x4b7b8000/0x4b7c9000/0xcb000）＋ ASCII 字符串碎片×1（val=0x657a69732c6b3030＝"0k,size"） | **用户态字符串落帧＝跨分配域用户内容写穿的直接图像**（本批旁证最强一款）：用户态页面内容出现在内核帧 canary 区，与「帧复用跨域＋生命周期窗口」统一体机制相容 |
| 小整数型 | 6 | **#19 val=0x1**（PA:0x6f02f000，t=341.6s，457/496 canary）＋ 0x7/0x37f/0x2db2/0x4000/0x7000 | **val=0x1 与 NsProxy Arc=0x1 主线签名同型**（小整数落入指针槽族，VA:0x1 READ/WRITE 域）；0x37f/0x2db2 等计数/长度样值同类 |
| （次类）内核堆/线性映射指针型 | 3 | 0xffff800001200000×2、0xffff80007237f380×1 | 内核堆/线性映射指针值落帧，与「复用后被写入内核内容」机制相容 |

### 14.2 结论

**无 NsProxy/pseudofs 之外的新 bug 族——92 条全落「帧复用跨域写穿」统一体**（清零/结构描述符/内核指针/用户态内容/小整数五画像）。其中用户态内容型（写穿直接图像）与 val=0x1（主线签名同型）为「跨域 UAF 野写（候选①）」提供**硬旁证**。

**强度纪律（C4）**：本节全部判读均为**旁证级（机制相容），非写点定罪**——具体写点仍未点名，运行时定罪待 probe7/堆打桩；候选① 高度可信的口径不变（§8.9/§13-2）。本节仅落分类与关联判读，不改任何既有定罪段。
