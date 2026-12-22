# WRITER-TEMPLATE-16B：{1,6}/{1,0x21} 毒值对模板库比对

> fix-tlb2 · 2026-07-24 13:08（北京时间 21:08）。任务=probe8-impl（tree-eef2e439d2f4c843）；只读离线取证，未碰 QEMU/构建。
> 数据源：verify-artifacts/fix4_r01_fork200.log（fix3-writer2 探针实录）、ELF target/x86_64-unknown-none/release/starryos（objdump）、nightly-2026-11-13 定制 alloc 源码（library/alloc/src/rcs/）、os/StarryOS/kernel/src/{namespace/mod.rs,task/pid.rs,mm/aspace/objects.rs}。

## 0. fix4-R1 硬数据（本次固定）

- **[COWANCHOR] BAD ×2**：827.666386（CPU5，epoch=921119）/ 827.667353（CPU2，epoch=921120），alloc=0xffff800066853a90，slot=0xffff800066853aa0，**整 16B 双 qword={data:0x1, vt:0x6}**。前后紧邻 [NSCTOR] clone_all/clone_for_unshare 风暴（827.653-827.667）。
- **#PF 实录**：`Unhandled #PF @ 0xffffffff80752e66, fault_vaddr=VA:0x1, error_code=0x2 (WRITE)`；rax=0x1、r11=0x1、rbx=0xffff800066853a80（ArcInner 块基址）、r15=0xffff800066853aa0（=槽地址）、rcx=0x80000001、rdx=0x80000000。

## 1. RIP 0xffffffff80752e66 objdump 定性（fix3-writer2/lead 交办）

**结论：drop glue 实锤（推断→指令级实证）。** RIP 位于 `alloc::rcs::arc::Arc<starry_kernel::mm::aspace::objects::FrameAllocation>::drop_slow`（函数起 0xffffffff80752ab0，长 0x41b；ELF symtab 钉死函数边界，非最近符号推断）：

```
ffffffff80752e5e: 49 8b 07        mov    (%r15),%rax      ; rax = _anchor 槽 data 半 = 毒值 0x1
ffffffff80752e61: 48 85 c0        test   %rax,%rax        ; Option None 判
ffffffff80752e64: 74 13           je     ffffffff80752e79
ffffffff80752e66: f0 48 ff 08     lock decq (%rax)        ; ★#PF WRITE VA:0x1：毒值被当 ArcInner strong 计数器
ffffffff80752e6a: 75 0d           jne    ffffffff80752e79
ffffffff80752e6c: 48 8b 7b 20     mov    0x20(%rbx),%rdi  ; 归零后走真释放
```

即：FrameAllocation 的 rcs Arc drop_slow 读 _anchor 槽（r15=0xffff800066853aa0 与崩溃寄存器吻合），把毒 data 半 0x1 当 ArcInner 块基址（strong@0）`lock decq` → #PF WRITE @VA:0x1。日志 BT 的 read_dir/sort/quicksort = 最近符号垃圾（已知不可信），真链如 lead 所判含 aspace 帧。

## 2. rcs Arc 布局（工具链源码实证，模板坐标基准）

nightly-2026-11-13 **定制 alloc**（`alloc::rcs::arc`）：

- `Arc<T> = { ptr: NonNull<ArcInner<T>> }`（A=Global 时 **8B thin**）；`Weak<T> = { ptr }`，`Weak::new` 哨兵=**usize::MAX（≠0x1）**。
- `ArcInner<T> = { strong: Atomic<usize>@0, weak: Atomic<usize>@8, data@0x10 }`；handle 指向 **ArcInner 块基址**（drop_slow `lock decq (%rax)` dec strong@0；[PDDROP] probe `sc=*(v)` 读 strong=1 吻合此几何）。
- **构造路径只写 (strong,weak)=(1,1)/(0,1)**（arc.rs:441/609/704/832）——**rcs 无 {1,6} 构造写**；weak 计数经 Weak::clone 单词 inc，不会整 16B 写 {1,6}。

## 3. 地址交叉引用（任务③）

- **0xffff800066853aXX = NS 域块家族**：[PDDROP] ns=0x66853a10/0x66853a50/**0x66853a90**/0x66853ad0（步距 0x40=64B 块）。
- **毒块复用链**：0x66853a90 于 688.7s、718.98s 两次以 [PDDROP] ns= strong=1 出现（后一次=末引用落下释放；两次 strong=1 或含双主/重用），827.67s 同地址已是 FrameAllocation Arc pointee——**退役 NsProxy 块被回收成 FrameAllocation，{1,6} 踩踏落在复用块**（与 fix3-writer2/lead 定性一致）。
- **坐标双视图（第三次坐标系教训的显式标注）**：
  - 块基址视图（probe 几何实证）：[PDDROP] ns 值=ArcInner 块基址；{1,6} 落点=ns+0x10=**旧块 data 起点=NsProxy 数据 +0x00（uts_ns 槽位双 qword 覆盖 uts_ns+ipc_ns）**。
  - 对象基址视图（fix3-writer2 表述）：ns+0x10=「NsProxy +0x10=第 3 字段 pid_ns_for_children」——仅当 ns=数据指针时成立；probe `sc=*(v)` 几何支持前者。**两视图并列留档，探针按块基址视图设计（对象首字段 16B 对）**。

## 4. 模板普查（任务①）：16B 双字段「小整数对」候选

判定标准：谁会在运行时把 (1, V) 或 (1, 6) 成对写到 8B 对齐地址；「写者以为自己写的是什么」按 stale NsProxy/PidNamespace 布局展开。

| # | 模板 | 字段语义 | 写入路径 | {1,6} 拟合 | {1,0x21} 拟合 |
|---|------|---------|---------|-----------|--------------|
| T1 | **(id, cursor) 命名空间分配器对** | PidNamespaceId(NonZeroU64)=1（**根 ns id 恒为 1 ✓ 首字段稳定**）× next_number/PidNumber 游标（fork 风暴增长 6/33 ✓ 可变） | PidNumber 分配/reserve（task/pid.rs，next_number++）；若写者持退役 PidNamespaceState/NsProxy 陈旧指针把 (id,cursor) 快照成对写回 = 合法小结构踩踏 | ★★★★ | ★★★★（33=fork 游标） |
| T2 | **(uid, gid) cred 对** | uid=1(daemon) × gid=6(disk)/33(www-data)（真实用户对 ✓ 可变 ✓） | unshare_user(owner_uid)（namespace/mod.rs:165）、chown/cred 初始化 | ★★★ | ★★★（0x21=33 亦为真实 gid） |
| T3 | (len, cap) 小缓冲对 | (1,6)/(1,33) | Vec/ring 扩容、page 缓冲 raw parts | ★★ | ★★ |
| T4 | (state, flags) 状态机对 | state=1 × flags=6(0b110)/0x21(0b100001=bit0\|bit5) | PollSet/PidSlot/fd 表 (state,flags) 写入；**0x21=0x20+1 位图解读下第二字段可变=标志组合** | ★★ | ★★★（lead 注：0x21=0x20+1 别硬拉同值） |
| T5 | rcs ArcInner 状态整块搬运 | {strong=1, weak=6/33}=活状态 memcpy（weak≈子 Weak 数量级 ✓） | ArcInner 整块 memcpy/重建（rcs 构造只写 (1,1)/(0,1)，此模板仅在搬运路径成立，优先级降） | ★ | ★★ |
| T6 | (fd, flags)/(idx, cnt) 系 | (fd=1=stdout, flags=6) | 文件表/poll 登记 | ★ | ★ |

**普查结论**：无任何构造器直接产 {1,6}；**头号嫌疑=T1/T2「陈旧指针按旧布局成对写」**——写者写的是自己对象里合法的 16B 小结构，落点因 UAF-after-retirement/复用变成别人的锚点槽。T1 首字段常量 1（根 ns id）+ 第二字段随 fork 量变化，与两样本 (6/33) 形态最合。

## 5. {1,6} vs {1,0x21} 判定（任务②）

**同一写者、不同 payload：0.75**。
- 同写者证据：首字段 0x1 恒定（两样本）+ 落点同族（Arc 锚点/句柄槽域）+ 同 corruption 域（NSPROXY ×13 与 _anchor 族同批抖动）。
- payload 差异（6 vs 0x21）两说并存：①计数系（T1 游标/T2 gid）——6/33 为不同运行的不同合法值；②标志系（T4）——0x21=0x20+1 位图、0x6=0b110 位图。**不硬拉同值**（lead 注照办）。
- **最强判别器=fix4 后续轮次 {1,N} 第二字段值域分布**：聚集于小计数（≤256 连续增长）→ T1/T2 定；呈位图稀疏值（1,2,4,0x20,0x21…）→ T4 定。

## 6. 建议探针补位

1. **T1 路径**：PidNumber 分配/reserve（task/pid.rs next_number/by_number 写点）打「(id,cursor) 值对+地址+epoch」tag。
2. **T2 路径**：unshare_user/cred 写点打 (uid,gid) tag。
3. **stale 布局写者**：NsProxy 各字段写点（unshare_*/set_ns_*，namespace/mod.rs:143-215）在 probe_slots 基础上加「NEW 值」记录（现只验旧值）。
4. **值域留档**：fix4 后续轮次所有 {1,N} 第二字段全量入档（§5 判别器）。
5. 两组 fat 槽同打（+0x10/+0x18 与 +0x20/+0x28，fix4 后扩面队列）。

## 7. 教训

坐标系混淆三记之落地：块基址（ArcInner，strong@0）vs 对象基址（data@块+0x10）换算在本报告全部显式标注；probe `sc=*(v)` 几何与 drop_slow `lock decq (%rax)` 互证了 rcs Arc 的「handle=ArcInner 基址」几何。
