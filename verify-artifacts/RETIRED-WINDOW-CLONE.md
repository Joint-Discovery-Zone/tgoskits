# RETIRED-WINDOW-CLONE：fix3 r3 的 COW provider 槽退役窗口分析

树 tree-eef2e439d2f4c843 · 静态只读审计 · 作者 cow-retire-audit · 前提以 fix-tlb2 取证 ef7d03224 为准

## 0. 前提更正（保留判读史）

- 初版任务前提（[PDDROP] strong=1 → [NSCTOR] clone_all → #PF 的因果链）已被 ef7d03224 推翻：**[PDDROP]/[NSCTOR] 是跨 CPU 日志交织的假邻接**。r3 落点 = `CowBackend::prepare_cow_fault_inner` 消费的 provider 对象（rax=0xffff80004d2603c0）**+0x20 Arc 槽，槽值 0x1 残值**。
- 现场签名（fix3_r03_fork200.log panic 块）：`Unhandled #PF @ 0xffffffff8082455e, fault_vaddr=VA:0x1, error_code=0x2 (WRITE)`，rcx=0x1、rax=0xffff80004d2603c0。= Arc clone 的 inc-strong 写落在槽值 0x1 上。
- 佐证假邻接成立：全 log 34,994 条 [PDDROP] 全部 `strong=1`（NsProxy 进程独占是常态，非异常信号），两行同现在 fork/exit 风暴下无判别力。

## 1. 对象与布局（0x30 同族对位——本案关键）

`FrameAllocation`（os/StarryOS/kernel/src/mm/aspace/objects.rs:43-62）：

```
struct FrameAllocation {            // 48B = 0x30
    base: PhysAddr,                 // +0x00
    bytes: usize,                   // +0x08
    release: Option<FrameRelease>,  // +0x10 (align + deallocate:fn = 16B)
    _anchor: Option<Arc<dyn Any+Send+Sync>>, // +0x20 (data ptr) / +0x28 (vtable)
}
```

- 消费点：`provider::<T>()`（objects.rs:105-108）`self.allocation._anchor.clone()?.downcast::<T>().ok()` —— r3 的 incq 就是这个 `.clone()`（cow.rs:1231 `let cached_source = page.frame().provider::<CachedFilePage>();`，:1251-1258 用 `source.backing.copy_to` 做缓存页拷贝）。
- 写点（唯一）：`FrameAllocation::borrowed()`（objects.rs:135-152，:147 `_anchor: anchor`；file.rs:320-323 `CachedFilePage{backing,page_number}` 是 anchor 类型）；`new()`/owning 构造写 `_anchor: None`（objects.rs:125/:178/:202）。**槽是 write-once，构造后无任何写屏障/影子/复检。**
- 其余读点：`is_exclusive_base_allocation()`（objects.rs:110-117，:114 读 `_anchor.is_none()`，不 inc）；Drop（objects.rs:65-70）只 take `release`，_anchor 随字段 drop 隐式 fetch_sub。
- **布局对位**：`CowPageIndex::Node`（page_index.rs）= entry(32B)+left@0x20+right@0x28——与 FrameAllocation 的 `_anchor` 两字**同偏移同 0x30 尺寸**。历史腐蚀域（Node.left/right 落 0x1、owner+8 落 0x1、POISON1-45H first_clobber_off 偏好）与本落点是同一偏移家族。

## 2. ①退役窗口时序：0x1 何时能进 +0x20 槽

```
borrowed() 构造写 _anchor=Some(Arc)          ← 唯一合法写点 (objects.rs:147)
   │  〔窗口 W-park〕mapping 退役但 frame lease 持有（CowReap 退役批
   │  "retired pages that still hold cached frames"）——对象存活但
   │  无读者、无哨兵，停放任意长
   ▼
H2 野写者把 0x1 撒进 +0x20/+0x28（或 H1' 对象已 free 复用）
   │  〔窗口 W-detonate〕下一次 COW fault 命中该页前，槽无任何校验；
   │  is_exclusive_base_allocation 之类只读不写，不会触发
   ▼
prepare_cow_fault_inner:1231 provider() → _anchor.clone() → incq @0x1 → #PF
```

- **H2（野写 0x1 残值）窗口 = 构造后至任意未来 fault，无界**。write-once 槽 + 引爆延迟到下次 fault ⇒ 「提前撒残值、引爆时机与写字完全解耦」——与 ef7d03224「假邻接」的判读自洽（真正写字发生在远处/更早，日志触发序只是引爆点）。
- **H1'（UAF 复用读）窗口**：末个 sublease 释放 FrameAllocation（objects.rs:65-70）后、陈旧 `&Frame`/`&PageObject` 别名仍走 `.provider()`。注意 objects.rs:100-104 注释自认的「unanchored-borrow UAF window」修复**只钉了 anchor 本体（Arc 计数），没有钉 Frame/FrameAllocation 自身**：若 PageObject/lease 记账有双释放或裸指针逃逸，`.frame().provider()` 读的就是已复用 chunk。
- **H0（释放清零/复用自写 0x1）≈ 排除**：free 路径只写真实 Arc/None，0x1 非本族 poison/复用典型值（与 H1 降权同一理由）。

## 3. ②退役/复用腐蚀清单对照（rust-reuse-1/2 映射）

说明：`rust-reuse-1/2` 字样在库内文档无命中（grep verify-artifacts/docs 皆空），按机制映射我审计清单（COW-RETIRE-SEMANTICS-AUDIT.md 三候选）：

| 我的清单 | 机制 | 本案判定 |
|---|---|---|
| 候选①跨域 stale &mut 写（UAF-write 把别处值写进 0x30 槽） | 野写 0x1 家族 | **对上 = H2（主判 0.85）**：同偏移（0x20/0x28）、同值族（0x1）、同尺寸类（0x30）。是已知腐蚀域的新落点（新宿主 FrameAllocation），非新漏洞类 |
| 候选②退役链别名双释放→复用泼脏 | = rust-reuse-2 | **未对上（需前置证据）**：本案无双释放迹象；H1' 需 PageObject/lease 记账先坏。0x1 非复用典型值，维持 ≤0.10 |
| 复用泼脏（读已复用 chunk） | = rust-reuse-1 | 机制同 H1'，同降权理由 |
| 候选③retire 漏卫（linked-node 卫不查父指向） | Node 域退役链 | 本案宿主非树节点，不直接适用；但若漏卫造成 Node 双属→其 left/right 写者变成跨域野写源，则是 H2 的**上游来源假说**（未证实，见排序 #2） |

## 4. 假设排序

1. **H2 跨域野写者提前撒 0x1（0.85，主判）**——Node/FrameAllocation 0x30 同槽位家族；写字与引爆解耦；probe8 五 judges（[SLOTHANDLE]/[SHADOW]/[IDXTREE] BAD/BAD-ENTRY/BAD-USERVAL）+ PDDROP storm 无一覆盖 `_anchor` 槽 ⇒ 全零与「落点在无哨字段」自洽。
2. **H2-上游（0.05）**：写字源若是 Node 域 stale &mut（候选③漏卫双属的遗留写者），则本窗口是其宿主漂移的新表现；需 [IDXTREE] 9 词 dump 与 [COWANCHOR] BAD 地址交叉引用定罪。
3. **H1' UAF 复用读（0.10，次判）**——前置：Frame/lease 双释放或裸指针逃逸；0x1 非复用典型值压低。
4. **H0（≈0）**——排除，无 0x1 写入的释放/复用路径。

## 5. ③探针补位建议（只写方案不动码）

1. **读侧形态哨（最关键）**：`provider::<T>()`（objects.rs:105-108）在 `._anchor.clone()` 前对 +0x20/+0x28 两字做形态检查（data=0⟺None；否则 data∈线性映射+8 对齐、vtable∈内核镜像域），失败 `warn!("[COWANCHOR] BAD obj={:p} slots=[{:#x} {:#x}] ep={}", ...)` 并**返回 None 防御性 bail**——`cached_source.is_none()` 本来就是 cow.rs:1237 合法分支，语义零改动，把 #PF 降级为可诊断日志+非缓存拷贝路径。
2. **构造点钉板**：`borrowed()`/`new()` 里做一次 0x30 对象 9 词 dump（[FALLOC-CTOR]，照搬 22bafedf2 的 full-node dump 风格）+ `const_assert!(offset_of!(FrameAllocation,_anchor)==0x20)` 布局钉（防探针覆盖随布局漂移静默失效）。
3. **driver 判据补正则**：fix3_soak_driver.py HIT 判据加 `[COWANCHOR] BAD`（顺带 `[NSDROPX] BAD`/`[NSCTOR-SRC] BAD` 若采纳 ns 侧哨）——现五 judges 对本槽族全盲，r3 全零正是这个洞的直接证据。
4. **跨域地址关联**：[COWANCHOR] BAD 打对象基址+epoch，与同 45H 窗口内 [IDXTREE]/[SHADOW]/[PDDROP] 的 0x30 chunk dump 交叉引用：同 chunk 先见 Node dump 后见 BAD ⇒ 宿主漂移/复用别名（H2-上游）；chunk 全新 ⇒ 纯野写（H2）。

## 6. 最小修复方向（方案，不动码）

- 短期：第 5.1 条读侧哨 + 防御性 None（唯一改语义处是把非法槽降级而非 panic，合法对象路径逐位不变）。
- 中期：第 5.2/5.3 条钉板+判据，让下一轮 soak 能把 H2/H1' 一次判开。
- 根治（若 H2 定罪）：回 Node 域找野写源（候选①/③收口，参见 COW-RETIRE-SEMANTICS-AUDIT.md 修复建议），_anchor 侧只做防御不做手术。

—— 全文完（本页仅新增本文件，未改任何源码/证据文件）