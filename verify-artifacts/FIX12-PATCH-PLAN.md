# FIX12-PATCH-PLAN — CowPageIndex 退役链语义补丁方案集（只备不落）

- 树：tree-eef2e439d2f4c843 / 主仓 /workspace/tgoskits
- 基线：commit 99fa18c1e + 未提交补丁②（CowPageIndexReservation::empty()/retire() leak guard/absorb()/graveyard），行号基准 = `os/StarryOS/kernel/src/mm/aspace/backend/cow/page_index.rs` 当前工作副本
- 作者：cow-retire-audit（静态审计员）；上游报告：COW-RETIRE-R4-RECHECK.md（commit 99fa18c1e）
- 性质：**纯文档。所有 diff 一律不应用、不编译。** 上游红线（lead m00871）：点名写者前不许落会消灭证据的修复（P1/P2 若先修，panic 停了，写者就抓不到了）。
- 证据等级标注口径：A=机制可证（静态代码行级）；B=机制可证、场景可达性待动态判别；C=需运行时证据。
- 风险标注口径：【只备不落】=会消灭天然报警器/证据面；【可落】=纯观测不改控制流；【可落·有开销】=观测但带运行时成本。

---

## 总览

| # | 补丁 | 针对 | 证据等级 | 落地风险 | 判定 |
|---|------|------|---------|---------|------|
| ① | RemovedNode 所有权凭证 | P1 双属/父槽悬垂 | A（洞）B（场景） | 【只备不落】消灭 P1 触发点 | 禁先落 |
| ② | absorb 同卫 + 排空计数 | P2 别名双释放/成环 | A（洞）B（成环前提） | 【只备不落】消灭 P2 触发点 | 禁先落 |
| ③ | [SRCCHECK] 源校验探针 | 模板拷贝 :435 源合法性 | A | 【可落】 | 交 fix3-writer2 套用 |
| ④ | 72B 类复用探针点位 | 释放→复用链 (iii) | A（点位）C（判读） | 【可落·有开销】 | 交 fix3-writer2/probe8 |
| ⑤ | 返址形态专报模板 | (0x1,截断码址) 毒值族分类 | A | 【可落】 | 交 fix3-writer2 |

---

## ① RemovedNode 所有权凭证（retire 塔）

### 问题回顾（证据）
- `retire()` 的 linked-node 卫（page_index.rs:87-93）只检查 `node.left.is_some() || node.right.is_some()`，**不检查父节点槽位是否仍指向该节点**。leaf-child 通过卫但仍在树上的情形（remove_node 未实际摘除 / 同一 Box 双入口）→ 节点同时属退役链与树，排空 free 后树槽悬垂 → UAF-write / 释放复用。
- 扩散渠道：`Option<Box<Node>>` 作为 remove()/retire() 参数在调用点之间裸传，所有权凭证在去泛化过程中丢失；上游已定罪「非本人职责」+「证据权不可转移」教条 → 变成"不知情者通道"。
- retire 调用点：prune_one page_index.rs:385-388、insert_reserved :433、discard_pending :515；remove() :369-373。

### 草案 diff（page_index.rs，伪 diff，只备）

```rust
 // --- page_index.rs ---
-pub(super) fn retire(&mut self, mut node: Box<Node>) {
+/// Ownership token proving `node` was actually unlinked from the tree.
+/// Only remove()-return plumbing may construct it; retire() accepts nothing else.
+pub(super) struct RemovedNode(Box<Node>);
+
+impl RemovedNode {
+    pub(super) fn into_inner(self) -> Box<Node> { self.0 }
+}
+
+pub(super) fn retire(&mut self, removed: RemovedNode) {
+    let mut node = removed.into_inner();
     if node.left.is_some() || node.right.is_some() {
         // 二道防线保留：凭证失真时宁可泄漏
         warn!("COW retire of a linked node leaked it instead of freeing");
         core::mem::forget(node);
         return;
     }
     node.right = self.retired.take();
     self.retired = Some(node);
 }

-fn remove(&mut self, key: usize) -> Option<Box<Node>> {
+fn remove(&mut self, key: usize) -> Option<RemovedNode> {
     let (root, removed) = remove_node(self.root.take(), key);
     self.root = root;
-    removed
+    removed.map(RemovedNode)
 }
```

- insert_reserved :423-430 的 node 来源是两类（exact-remove vs prepared.take()），prepared 节点**不是**被摘除节点，不得发放 RemovedNode；改为分类携带：

```rust
-        let mut node = if self.exact(start).is_some() {
-            self.remove(start)
-                .expect("expired exact node was validated")
-        } else if let Some(node) = reservation.prepared.take() {
-            node
-        } else {
-            return Err((CowPageIndexInsertError::StaleReservation, entry));
-        };
+        enum NodeSource { Removed(RemovedNode), Prepared(Box<Node>) }
+        let source = if self.exact(start).is_some() {
+            NodeSource::Removed(self.remove(start)
+                .expect("expired exact node was validated"))
+        } else if let Some(node) = reservation.prepared.take() {
+            NodeSource::Prepared(node)
+        } else {
+            return Err((CowPageIndexInsertError::StaleReservation, entry));
+        };
+        let mut node = match source {
+            NodeSource::Removed(r) => r.into_inner(),
+            NodeSource::Prepared(p) => p, // prepared 永不带树链接，卫照旧
+        };
```

- 调用点收敛：prune_one :385-388（`reservation.retire(self.remove(key).expect(...))` 类型自动匹配）、insert_reserved :433 同、discard_pending :515 同。take_min/remove_node 内部递归不动。

### 证据等级与风险
- 洞证据：A（page_index.rs:86-97 卫不对称，行级可证）；P1 场景可达性：B（双入口前提待动态判别）。
- 风险：编译期类型改动波及 3 个调用点 + 1 个来源分类；不改运行时行为；但 P1 场景下 warn/forget 会提前触发，panic 形态改变 → **【只备不落】**。落点顺序：写者指认之后。

---

## ② absorb 同卫 + 排空 visited 上限

### 问题回顾（证据）
- `absorb()`（page_index.rs:102-121）两处拼链**完全没有** retire() 的 linked-node 卫：prepared 直拼 :104-107、retired 链前插 :109-114。
- 排空环 `Drop for CowPageIndexReservation` :152-160 是纯 while-follow-right，无 visited 计数：链成环 → 无限排空（看门狗/挂死）；同一 Box 双入链 → 双 free → 释放复用（P2 机制 A 级可证，双入链前提 B 级）。

### 草案 diff（page_index.rs，伪 diff，只备）

```rust
     fn absorb(&mut self, mut other: Self) -> Option<CowPageIndexOwner> {
         // Unowned prepared storage joins the retirement chain as a plain node.
         if let Some(mut node) = other.prepared.take() {
-            node.right = self.retired.take();
-            self.retired = Some(node);
+            if node.left.is_some() || node.right.is_some() {
+                warn!("COW absorb of a linked prepared node leaked it");
+                core::mem::forget(node);
+            } else {
+                node.right = self.retired.take();
+                self.retired = Some(node);
+                self.retired_len += 1;
+            }
         }
         // Splice the other chain in front of ours, node by node.
         let mut chain = other.retired.take();
         while let Some(mut node) = chain {
             chain = node.right.take();
-            node.right = self.retired.take();
-            self.retired = Some(node);
+            if node.left.is_some() {
+                // 链节点永不应带 left；带了说明树/链双属（P1/P2 踪迹）
+                warn!("COW absorb chain node carried a left link; leaked");
+                core::mem::forget(node);
+                continue;
+            }
+            node.right = self.retired.take();
+            self.retired = Some(node);
+            self.retired_len += 1;
         }
         ...
     }

 // CowPageIndexReservation 增字段：retired_len: usize（empty()/try_with_capacity() 初始化 0；
 // retire() 成功入链时 += 1）
 impl Drop for CowPageIndexReservation {
     fn drop(&mut self) {
-        while let Some(mut node) = self.retired.take() {
-            self.retired = node.right.take();
-        }
+        // 按入链计数迭代，不按 right 追踪：成环不能无限转。
+        for _ in 0..self.retired_len {
+            let Some(mut node) = self.retired.take() else { break };
+            self.retired = node.right.take();
+        }
+        if self.retired.is_some() {
+            // 计数已尽但链未空 = 计数失真/成环尾巴；只报警不追链，泄漏保平安。
+            warn!("COW retirement chain exceeded admission count; tail leaked");
+        }
     }
 }
```

- 可选强化（更小 diff）：排空环内 `debug_assert!(node.left.is_none())`；retire() 里现有卫移入 RemovedNode 构造约束后仍保留（见①）。
- retire() :86-97 的 leaked-guard warn（:91）与本补丁的 warn 一起构成 P1/P2 runtime 证据采集点——不修时它们是唯一报警器（见观测偏差节）。

### 证据等级与风险
- 洞证据：A（absorb :104-114 无卫、drain :152-160 无界，行级可证）；成环/双入链前提：B。
- 风险：修后 P2 触发的 drain hang / 双 free panic 消失 → **【只备不落】**，与①同批在写者指认后落。

---

## ③ [SRCCHECK] 源校验探针（insert_reserved :435 前，供 fix3-writer2 套用）

### 设计（替代原「:435 前 debug_assert」——debug_assert 会 panic 打断写者，改探针级非致命校验）
- 落点：`if let Some(retired) = node.entry.replace(entry)`（page_index.rs:435）**之前**，对传入 `entry` 做源合法性校验。`:435` 是 48B 模板拷贝点，也是 UAF-write 路径把「别处字段值」灌进 owner 槽的出口。
- 校验项（对 `entry.owner_raw() -> [usize;2]`，cow.rs:158-160）：
  1. **tag 域**（枚举判别式字，CowPageIndexOwner cow.rs:49-52）∈ {0,1}（Pending=0/Published=1）。注意 0x1 本身合法（Published 判别式），tag 单看不能定罪——必须与指针字域检查合取。
  2. **指针字域**：Pending=Arc 强指针 / Published=Weak 双字，必须落在内核堆域（观测样本 0xffff80006exxxxxx 族，建议域 [0xffff800000000000, 0xffff801000000000)）。若指针字高 32 位清零、低 32 位 ∈ [0x1000, 0xFFFFFF] 且低半落入内核 .text 偏移域（0x80000000-0x80900000 ELF 域 / 0xffffffff802xxxxx 运行域）→ 判 **[RETADDR] 截断码址形态**（0x2086b0=bind+0x7F0 家族）。
  3. **paddr/size 合法性**：size ∈ {0x1000} ∪ 已知 extent 尺寸；paddr 4K 对齐、低于物理内存上限。
  4. **shadow_owner 一致性**：`entry.shadow_owner == entry.owner_raw()`（现有 [SHADOW] 检查在 Node::drop :136-148 才比对；[SRCCHECK] 把比对提前到拷贝前，把「写者泼脏已发生」与「模板源本身脏」区分开）。
- 输出格式（非致命、只报、计入 probe 统计）：

```
[SRCCHECK] site=insert_reserved:435 epoch=<n> dom=<...> paddr=<hex> \
  old=<tag:ptr> new=<tag:ptr> shadow=<tag:ptr> verdict=OK|BAD-SRC|RETADDR
```

- 伪 diff：

```rust
+        // [SRCCHECK] source validation (probe-level, non-fatal; fix3-writer2 挂实现)
+        crate::probe::srccheck(
+            core::ptr::from_ref(&node) as usize,
+            entry.paddr.as_usize(),
+            entry.owner_raw(),
+            entry.shadow_owner,
+        );
         if let Some(retired) = node.entry.replace(entry) {
             reservation.retired_owner = Some(retired.owner);
         }
```

### 证据等级与风险
- 判据：A（(0x1,截断码址) 二元组=栈帧纹理，毒值域解码 m00742 定案；CowPageIndexOwner 16B{tag,ptr} 同形见 cow.rs:49-52,129）。
- 风险：【可落】纯观测不改控制流。**永不 panic**（panic 会打断写者现场）。

---

## ④ 72B 类复用探针点位

### 背景
- Node=72B（page_index.rs:602-616 const assert：entry 48B{owner@0,paddr@16,size@24,shadow@32} + left@48 + right@56 + height@64）。72B size-class 的释放→复用是「旧节点残值/异型对象进同槽」的通道——释放→复用机制链第 (iii) 环，静态不可证，需运行时证据。
- 复用探针正好是「谁知道写者身份」的对偶观测：复用事件点名的对象就是被泼脏槽的前占有者。

### 点位清单
1. **alloc 点**：`try_with_capacity` page_index.rs:66-72（`Box::try_new(Node{...})`）+ nshist [PROBE7] alloc 记录（:73-74）。
2. **free 点**：`Node::drop` :124-150（[PROBE7] free :127、[SHADOW] MISMATCH :136-148）+ 排空环 :156-158。
3. **复用判定**：alloc 命中 nshist 近期 free 过的地址 → `[REUSE] alloc_addr=<hex> epoch=<n> prev_free=<epoch> class=72B`。
4. **同槽异型判定**：72B 槽新 alloc 后首 16 字节不再呈 CowPageIndexOwner 形态（tag∉{0,1} 或指针字出堆域）→ `[REUSE-X] 异型复用`——这正是「栈帧 (0x1,ret) 纹理」可能经 72B 异型对象流入的点。
5. **watchpoint 联动**：probe8/P-DRN 批次（commit 41b2b811d）已有 DRn watchpoint 框架，可对复用槽挂 watch，捕获写者现场（配合 PROBE8-SIGNAL-DSHADOW-DESIGN.md 的信号侧方案）。

### 证据等级与风险
- 点位：A（alloc/free 全部已插桩，扩展计数即可）；判读：C（需 soak 运行数据）。
- 风险：【可落·有开销】（watchpoint 有运行时成本；REUSE 计数无）。

---

## ⑤ 返址形态专报模板

### 目的
把 (0x1, 截断码址) 毒值族从散落的 BAD/MISMATCH 行里统一分类出来，供 fix3-writer2 的证据管线一键归并。

### 模板
```
[RETADDR] kind=trunc-code-pair site=<file:line> slot=<hex> dom=<detach|clone-cow|retire-drop|...> \
  epoch=<n> word0=<hex> word1=<hex> decoded=<bind+0x7F0|symbol+off|?> \
  truncate_hi=<0xffff????00000000> src_guess=<stack-frame|vtable|handler-pair|?>
```

### 判定规则
- `word1` 高 32 位清零 且 低 32 位 ∈ 内核 .text 符号偏移域 → kind=trunc-code（0x2086b0=bind+0x7F0 家族，m00742 定案）。
- `word0` ∈ {0x1, 0x21, 0xfff, 0x1000} 残值族 → tag=pair-tag；word0=0x1 且 word1=截断码址 → 判「(0x1 判别式字, 截断码址指针字) 二元组」=栈帧纹理完整匹配。
- 采集点合并：lower_bound owner 检查 BAD（page_index.rs:283-294）、link 检查 BAD（:304-313）、[SHADOW] MISMATCH（:139-145）、[SRCCHECK] verdict=RETADDR（见③）、COWANCHOR BAD 行——五路汇一分类器。

### 证据等级与风险
- 形态：A。风险：零【可落】。

---

## 观测偏差节（lead 点名单独成节）

1. **探针 return-found 短路**：`lower_bound` 的 owner 检查（page_index.rs:283-294）与 link 检查（:304-313）发现 BAD 立即 `return found`——**每轮只报第一处腐化，同轮剩余节点被掩盖**。判读铁律：单轮单 BAD ≠ 单点腐化；腐化面的完整读数需要不短路的 counting 模式探针（只计数不 return）供取证轮使用（交 fix3-writer2，probe 侧加 `continue_after_bad` 计数开关）。
2. **三台天然报警器**（不修①②时的证据面，红线的操作化依据）：
   - retire 泄漏卫 warn（:91）——P1 触发即响（节点带链被 retire）；
   - [SHADOW] MISMATCH warn（:136-148）——UAF-write 进 owner 槽、模板拷贝源脏的观测器；
   - 排空环异常（drain hang / 看门狗）——P2 成环的表征。
   **修①② = 三台报警器熄火**；写者指认前只留③④⑤探针观测，正是红线要求。
3. **泄漏 ≠ 无害**：retire 泄漏累积（:92 mem::forget）本身是内存增长源，soak 长跑的 RSS 斜率可作 P1 频度的代理指标。

---

## 落地顺序建议（写者指认后）
1. ③+⑤ 先落（纯观测，取证期即可）；
2. ④ 跟进（有开销，按需）；
3. 写者指认、证据固化后，①+② 同批落（先②后卫序，编译期一次收敛）。

——完——
