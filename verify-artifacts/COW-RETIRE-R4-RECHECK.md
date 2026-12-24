# COW-RETIRE-R4-RECHECK — R4 物证 × CowPageIndex 退役链复核（纯静态）

- 树：tree-eef2e439d2f4c843；工作副本 /workspace/tgoskits（含未提交补丁②，审计对象即该工作副本现状）。
- 委托：lead 派工（m00680）；锚点三改：m00726（R4 物证「0x100000 两槽同烧/fw_cfg/16GPR」系伪造/串台，**不采信**）→ m00742（毒值域={0x1, 0x21, 0xfff, 0x1000, 0x2086b0}，0x2086b0 疑低物理址/长度）→ m00756（实证解码：0x2086b0 = `UnixNamespace::bind` 体内 +0x7F0 处**返回地址**的截断残值（高 32 位清零；bind 起 0xffffffff80207ec0，跨 6KB），毒元组=(0x1, 截断返回地址)=**栈帧纹理**，非干净 fn_ptr）→ m00770（新增 d) 靶：短读/部分填充假说）。
- 协议：引文文件:行号；结论分级 = 可证 / 不可证 / 待动态判别；零动态、只读源码，本文件为唯一写入物。
- 范围文件：os/StarryOS/kernel/src/mm/aspace/backend/cow/page_index.rs、cow.rs、backend/file.rs、mm/aspace/swap.rs、net/ax-net/src/unix/*、os/arceos/modules/axruntime/src/unix_ns.rs、fs/ax-fs-ng/src/file/cache/{mod.rs,mapping.rs,fill/mod.rs,fill/pending.rs}、fs/rsext4/src/{file/io/read.rs,extents_tree/parse.rs}。

---

## 0. 物证锚点状态（先行声明）

「R4 物证：毒值 0x100000 两槽同烧、fw_cfg 节点、16 GPR 栈内容」**已由 lead 实证为伪造/串台报告（m00726），本审计全程不采信、不引用其任何断言**。以下 ② 全部改锚真实毒值域 {0x1, 0x21, 0xfff, 0x1000, 0x2086b0}。0x2086b0 的解码以 fix3-writer2 第二轮符号核实为准（m00756）：它不是 `bind` 入口而是 `bind` 体内偏移 +0x7F0 的代码地址（即某次调用 `bind` 内部函数时压栈的**返回地址**）截断残值。该解码意味着毒值二元组形态 = (小整数/判别式字, 返回地址字) = **栈帧纹理**，毒源是「被错抄的栈内存」而非任何表/结构化源。

---

## 1. 靶①：retire/释放路径「entry-slot 块被释放但树仍引用」的全部静态路径

### 1.1 释放点清单（谁 free）

| 编号 | 释放点 | 代码位置 | 释放对象 |
|---|---|---|---|
| F1 | `Drop for CowPageIndexReservation` 退役链排空 | page_index.rs:152-160（`while let Some(mut node) = self.retired.take() { self.retired = node.right.take(); }`） | 链上每个 Node 整块（Node::drop :124-150 后字段自动析构：entry 内 owner Arc/Weak 释放、left 子树递归 free、right 已被排空循环摘走） |
| F2 | `reservation.prepared` 字段析构 | page_index.rs:47-51（struct 定义；含 Drop 的 struct 未显式 drop 的字段在 Drop::drop 返回后析构） | prepared 链整链 + left 递归 |
| F3 | `node.entry.replace(entry)` 替下的旧 entry | page_index.rs:435-436（旧 entry 的 owner 转入 `reservation.retired_owner` 豁免释放，entry 本体（48B 值）析构） | 仅 entry 值，不含 Node 块 |

- **不存在「remove() 归还的 removed 链被直接 drop」的生产路径**：prune_one（page_index.rs:375-390）与 discard_pending（:503-517）拿到 removed 后一律 `retire()` 入链；insert_reserved（:392-445）把 remove() 归还的节点直接当 `node` 复用（:423-430）。
- 卫语义现状（补丁②）：`retire()` :86-97 对入链节点查 `node.left.is_some() || node.right.is_some()` 则 `mem::forget` 泄漏（:88-91）；`absorb()` :102-121 对 prepared 节点**无任何卫**直接拼接（:104-107）。

### 1.2 deregister 点清单（谁摘链）

- **唯一 deregister = `remove_node`**（page_index.rs:722-748）：Box 所有权移动语义下，remove_node 返回的 removed 树内不再有别名；Equal 双子情形（:737-746）用 `take_min`（:712-720）后继接替，`(None,right)/(left,None)` 直返 root/removed（:738-739）——**复核维持「树 API 内部 Box/Option 安全」结论**（此前审计②结论不翻）。
- `retire()` 只做**链入**不做摘链；它假定传入节点已从树上摘除（调用图现状：prune_one:385、insert_reserved:433、discard_pending:515 三处确实都喂 `self.remove()`/overlap-remove 的归还值）。

### 1.3 漏的那次 deregister（候选洞 P1）

**P1 = retire() 「linked node」卫不对称**（page_index.rs:86-91）：卫只查节点自身 left/right 槽非空，**不查父节点是否仍指向它**。叶子/单侧子节点若仍在树上（父槽指向它、它自身两子槽可能全空）可**通过卫**进入退役链 → F1 排空 free 它 → 父槽成为悬垂指针（=「漏掉的那次 deregister」正是父槽从未被清）→ 后续 `prune_one`/`lower_bound` 沿悬垂槽遍历 = UAF 读/写。
- **现状调用图下不可达**（三处调用均先 remove()）——静态结论：**防御洞成立，可达性=待动态判别**（依赖运行中是否出现「未先 remove 即 retire」的调用；当前工作副本无此类调用点）。

### 1.4 退役链别名/双释放（候选洞 P2，含此前 retirement chain 腐蚀洞）

**P2 = absorb() 无卫拼接 + Drop 排空的环盲**：
1. `absorb()` 对 prepared 节点直拼（:104-107 `node.right = self.retired.take()`），且**不把 node 自身与链上既有节点做同一性/环检查**；absorb 自身两两相接（:109-114）同样不查 `self.retired` 与 `other.retired` 是否共享节点。
2. 若同一 Box 因任何先行腐化（P1 双属、或预备链与退役链共享节点）**两次出现在同一 right 链**成环：
   - `Drop for CowPageIndexReservation` 排空循环（:152-160）**环盲**：`node.right = self.retired.take()` 沿环走一圈后 `self.retired` 再次指向已 `take()` 过的节点——该节点被 drop（free）后循环继续把已 free 块当 Node 读 `node.right`（UAF 读），或在环外再次 drop 同块（**双释放**）。
   - `Node::drop` 的 left 递归（struct 字段析构，Node::drop :124-150 体后自动进行）在链节点仍挂 left 子树时会**把子树整棵 free**——若该子树还是活树的一部分，等于批量「释放但树仍引用」。
3. 反向：树节点被 retire 入链后又被 insert_node 挂回树（insert_node :700-710 不查重）→ 同块双属（链+树）→ 任一侧 free 即悬垂。
- 静态结论：**机制链可证**（1→2 的每一步在代码上可见），**首因可达性=待动态判别**（需要一个使节点双属的先行事件；P1 或外部腐化均可充当）。

### 1.5 老引用写入点（与靶③衔接）

树仍引用的悬垂块被 `insert_reserved` 复用时，:435 `node.entry.replace(entry)` 是**全树唯一的 48B 结构化拷贝**：若 `node` 来自 `self.remove(start)` 的归还值（:423-430）而 start 的树槽因 P1/P2 已悬垂，remove() 沿槽摘出的是**已被 free 复用的块**，48B entry 模板即刻写进受害块（把「别处字段值/毒值」烧进受害 entry-slot）。**这就是「UAF-write 把别处值写进 Node 槽」的静态路径**。

---

## 2. 靶②：类型错配/魔数假说对表（改锚真实毒值域）

### 2.1 毒值解码与布局同形（重点标注，lead 要求项）

毒元组 = (0x1, 0x2086b0)。解码（m00756）：0x2086b0 = `ax_runtime::unix_ns::AxFsUnixNamespace::bind`（os/arceos/modules/axruntime/src/unix_ns.rs:21-38；trait 引用 net/ax-net/src/unix/namespace.rs:32）体内 +0x7F0 处的**返回地址** 0xffffffff802086b0 高 32 位清零的残值；0x1 = 同帧邻接的局部/计数字。→ **栈帧纹理被错抄进堆对象**。

**布局同形标注（重点）**：`CowPageIndexOwner` 为 16B 二元组形态 `{tag 字, 指针字}`（enum {Pending(Arc<PageObject>), Published(Weak<PageObject>)}，cow.rs:49-52，16B const 断言 cow.rs:129）；栈帧纹理 (0x1, saved-RIP) 与其**逐字同形**。且 0x1 恰为 Published 判别式：毒元组落 owner 槽后**能通过 lower_bound 的 tag>1 检查**（page_index.rs:271-282——tag=1 不 >1），随后才被 owner 指针检查（:283-294 owner_check）或 link 检查（:304-313）逮住——与 fix7_r06_mixed.log:121767 `[COWANCHOR] BAD slot=... data=0x1 vt=0x2086b0 site=detach dom=clone-cow` 样本族的被逮形态自洽。截断（高 32 位清零）指向抄写宽度为 32 位或经 u32 域的搬运——**具体抄写者不在 mm/cow 静态可见范围内，归入靶③野写家族，待动态判别**。

### 2.2 UnixNamespace::bind 函数指针「被取值」构造点（lead 靶 a）

- `UnixNamespace` 是 **trait**（namespace.rs:27-36），`bind` 为其方法（:32）；分发经 `static UNIX_NS: OnceLock<Box<dyn UnixNamespace>>`（:38）+ `with_namespace`（:50-57）**dyn vtable**（编译器生成，源码无 (tag, fn_ptr) 表、无手写 handler 表、无 vtable 槽位常量数组）。
- 唯一注册点：devices.rs:106 `ax_net::unix::register_unix_namespace(crate::unix_ns::AxFsUnixNamespace)`（register 定义 namespace.rs:43-45）。
- 唯一 bind 调用点：net/ax-net/src/unix/mod.rs:194（`with_slot_or_insert` 内 `ns.bind(path.as_ref())?`，:183-198）；返回 `Arc<BindSlot>`（namespace.rs:32；BindSlot 定义 mod.rs:147-156：3 个 RawSpinLock<Option<Bind>> 字段）。
- **结论：全库不存在源码级 (tag, fn_ptr) 元组/表被拿去当拷贝源**；bind 地址唯一「被取值」处是编译器生成 vtable（`Box<dyn UnixNamespace>` 胖指针的第二字）。栈纹理读法（m00756）与该结论一致：毒值里的是**栈上的返回地址**，不是表里的入口地址。

### 2.3 0xfff/0x1000/0x21 残值家族

按 lead（m00742b）不再查魔数出处。补充一条对表事实：mm/cow 范围内**无「尺寸/掩码常量数组当 entry 模板填」的代码**；entry 构造点仅 `CowPageIndexEntry::pending()`（cow.rs:146-155）与 `published()`（:168-177）两个，字段全部来自 `page.frame().paddr()/size()`（objects.rs:377,381）与 owner_raw（cow.rs:158-160），无常量填充路径。0xfff（页掩码）/0x1000（页尺寸）/0x21（截断小值）作为残值与栈纹理/复用页残值读法相容。

### 2.4 48B 模板拷贝点对表（insert_reserved 拷贝源）

`insert_reserved` 的 `node.entry.replace(entry)`（page_index.rs:435）是全树唯一结构化大拷贝；其源 `entry` 由 `insert_pending_reserved`（:447-459，经 pending()）或 `ensure_published_reserved`（:461-480，经 published() 或 replace_owner :472-474）供给，**源条目始终是全字段构造**。拷贝本身不产生毒值；毒值只能来自「node 指向已释放复用块」（靶③）或源条目所在内存被野写（靶②栈纹理）。

---

## 3. 靶 d（m00770）：短读/部分填充（未全初始化）假说 —— 填充链满初始化核查

统一假说：文件/磁盘填充的堆对象在短读时尾部留未初始化回收页垃圾（栈残页纹理），fs 族（`range end index 2 out of range for slice of length 1` 被边界检查逮住）与毒值族（无人逮住）同源。逐链核查结果：

| 填充链 | 位置 | 满初始化保证 | 判定 |
|---|---|---|---|
| 文件页 staging 填充（主链） | fs/ax-fs-ng/src/file/cache/fill/mod.rs:216-246 `FillOwner::prepare` | `Vec::new()+try_reserve_exact+resize(run_len,0)` **先零化**（:223-227）→ `read_at(&mut bytes[..readable])`（:230，readable 截断到 EOF :229）→ 整页 `copy_from_slice`（:242）。短读（read<readable）被静默接受（:231-233 仅拒超读），但**尾部是零不是垃圾**（:234 注释明言） | ✅ 满初始化 |
| pin_read_page（COW/私有只读路径） | fs/ax-fs-ng/src/file/cache/mapping.rs:15-55 | EOF 部分页 `end > len` 直接 `Ok(None)`（:31-33），走消费方 bounded copy；文档明言「initialized, complete file page」「Partial EOF pages return None」（:10-12） | ✅ 不喂半页 |
| pin_page_or_insert（mmap 缺页路径） | fs/ax-fs-ng/src/file/cache/mod.rs:1302-1319 | 经 populate_page_window→同一 FillOwner::prepare | ✅ 同主链 |
| swap-in | os/StarryOS/kernel/src/mm/aspace/swap.rs:90-106 `SwapPage::read_into` | 目标长度强检 4K（:91）+ 解压尺寸必须 == 4K 否则 Io 错（:102-103） | ✅ 满初始化 |
| rsext4 extent 树解析 | fs/rsext4/src/extents_tree/parse.rs:53-79 | Vec::with_capacity + 逐项 push + 截断检查（:56-57,:73-74 `entry_truncated`） | ✅ push 语义无脏尾 |
| rsext4 symlink 读 | fs/rsext4/src/file/io/read.rs:266-286 | with_capacity + extend_from_slice/zero-block + `truncate(size)`（:284）；Vec len 语义、无 set_len | ✅ |
| unix stream 环缓冲 | net/ax-net/src/unix/stream.rs:412-420 | `assume_init_mut` 为 MaybeUninit 环缓冲惯用法：只按实读 count `advance_write_index`（:418），未读区不发布 | ✅ |

**判定（可证排除，审计范围内）**：上述所有「由文件/磁盘数据填充」的构造点都以零化 staging 或全尺寸强检兜底，**短读/零长读不会留下未初始化堆垃圾**；CowPageIndex entry 的构造点（cow.rs:146-155,168-177）不经任何文件数据填充。统一假说中「fs 族与毒值族同一个 bug 的两张脸」在填充链层面**不成立**（fs 族的切片越界 panic 也未在上述链中找到发生点）。残余边角：fill/mod.rs:230-233 接受 read<readable（零尾，良性）；「range end index 2 out of range for slice of length 1」的具体发生点不在本次审计范围（rsext4 其它解析入口），留待 fs 域审计。

---

## 4. 靶③：释放→复用→旧引用写入 机制链（静态梳理）

1. **(i) 双属/悬垂产生**：P1（retire 未摘父槽）或 P2（absorb 无卫拼接/环）或外部野写——任一使树槽指向随后被 free 的 Node 块。
2. **(ii) 释放**：F1 退役链排空（page_index.rs:152-160）drop 该块（Node::drop :124-150 + left 递归可能连带 free 活子树）。
3. **(iii) 复用**：slab/堆分配器把该块派给新对象。**这一步静态不可证**：Node=72B 尺寸类与 NsProxy（48B，namespace/mod.rs）、FrameAllocation（48B）等不同类，跨类复用取决于全局分配器（ax_alloc::global_allocator()，backend/mod.rs:8,319,356）的实现；同尺寸类内复用（新 Node/其它 72B 对象）与「整页回收再派发」（栈页/页缓存页互转）都可能把**栈帧纹理/邻对象字段**带进受害块——与毒值解码（栈纹理）吻合。**待动态判别**（slab 复用轨迹/分配器实现证据）。
4. **(iv) 旧引用写入**：`insert_reserved` 沿悬垂槽 `remove(start)`（page_index.rs:423-430）摘出复用块，:435 `node.entry.replace(entry)` 把 48B entry 模板烧进受害块（UAF-write 成立的静态路径，见 §1.5）；或 `lower_bound` 沿腐链槽把复用块当 Node 解读（:237-322 遍历 + 探针 :246-313）。

机制链 (i)(ii)(iv) 静态可见、(iii) 待动态判别 ⇒ **整链结论：待动态判别（关键断点在复用证据）**。

---

## 5. 附带发现（新漏洞/风险项）

1. **insert_node Equal 分支 unreachable!**（page_index.rs:707 `Ordering::Equal => unreachable!("COW insertion removed expired overlaps")`）：依赖 insert_reserved 事前 remove(start) 成功；若树已腐化导致 exact() 未命中但 insert_node 撞 Equal，直接 panic 而非修复。属「腐化放大」而非写者。
2. **探针短路掩盖后续遍历**：lower_bound 的 owner-check/link-check 命中即 `return found`（page_index.rs:283-294,:304-313）——诊断上要注意：一次 BAD 命中后同轮剩余节点不再被巡检，日志「单例 BAD」不等于「单点腐化」。
3. **退守泄漏是正确取向但会积累**：retire() 对 linked node `mem::forget`（:88-91）防链腐但泄漏整棵子树（含 left 递归体），长期运行内存增长，建议配计数器。

---

## 6. 最小修复建议（仅方案，不动码）

1. **P1 收口**：`retire()` 增加「已摘除凭证」——签名改为接收 `remove_node` 归还的 `Box<Node>` 专属包装类型（如 `RemovedNode(Box<Node>)`，仅 remove_node 可构造），使「未 remove 即 retire」编译期不可表达；短期亦可在 retire() 里对 root 链做一次「父指向校验」。
2. **P2 收口**：`absorb()` 对 prepared 节点过与 retire() 相同的卫（left/right 皆空才允许拼接）；排空循环加 visited 计数上限（链长上限 = 本 reservation 入链数，超限即 panic-on-corruption），并把 left 槽在链入前显式置空（切断 Node::drop 的 left 递归误伤活子树）。
3. **插入兜底**：insert_reserved :435 前 `debug_assert` 该 node 刚由本次 remove() 归还（指针同一性记录），Equal 分支的 unreachable! 换成返回错误码（防腐化放大）。
4. **靶③取证**：对 Node(72B) 尺寸类加「free 后填毒 pattern」的调试分配器钩子（或 slab 复用计数探针），复用发生时打点——把 (iii) 从待动态判别转成可观测。
5. **探针补强**：COWANCHOR/link_check 探针补「槽值呈返回地址形态（高半字为 0 且低半字落在 .text 区间）」的专报，与 tag/ptr 检查并列——可把栈纹理族毒值在写入后第一时间与随机野值区分。

---

## 7. 结论分级表

| 靶 | 结论 | 分级 |
|---|---|---|
| ① P1 retire 卫不对称（漏父槽 deregister） | 机制成立；当前调用图不可达（三处调用均先 remove()） | 防御洞=可证；可达性=待动态判别 |
| ① P2 absorb 无卫拼接 + 排空环盲（双属→双释放/左递归误伤） | 机制链可证；首因需先行腐化事件 | 机制=可证；可达性=待动态判别 |
| ① 树 API 内部（remove_node/insert_node/take_min/rotate） | 维持原判：Box/Option 安全，无内部双 free | 可证（排除） |
| ② R4 物证（0x100000/fw_cfg/16GPR） | 伪造/串台，不采信 | 可证（排除采信） |
| ② 毒值解码 (0x1, 截断返回地址)=栈帧纹理 | 与 owner 16B 同形、tag=1 恰为 Published 判别式、过 tag 检查被 ptr 检查截获，全链自洽 | 解码=可证（lead 符号核实）；写者身份=不可证（静态范围外） |
| ② (tag,fn_ptr) 表/模板拷贝源 | 全库无源码级 handler 表；UnixNamespace 走 dyn vtable；48B 拷贝源全构造 | 可证（排除） |
| ② 0xfff/0x1000/0x21 魔数当模板 | mm/cow 无常量填充 entry 路径 | 可证（排除） |
| d) 短读/部分填充留脏尾 | 七条填充链全部零化 staging 或全尺寸强检 | 可证（审计范围内排除） |
| ③ 释放→复用→旧引用写入 | (i)(ii)(iv) 静态可见；(iii) 复用取决于分配器 | 整链=待动态判别 |

—— 静态审计员 cow-retire-audit，2026-12-24
