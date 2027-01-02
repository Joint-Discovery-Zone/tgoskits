# IRQWAIT-CELL-RACE-AUDIT — ax-task IRQ wait cell 注册复用竞态静态审计

> 任务（lead 派工，m00623）：fix4-R11 第 7 类 panic 签名 `panicked at
> components/ax-task/src/sync/irq/cell.rs:179:14: IRQ wait notification
> generation changed while in flight: 1`（assert 型，无 #PF）双假说静态裁决。
> 纯静态只读审计；不动代码、不进 QEMU、不占构建。本文件为唯一产出。

## 0. 结论（TL;DR）

| 假说 | 裁决 | 一句话 |
|---|---|---|
| (a) 注册复用竞态：waiter 观察 Detached 即复用注册，抢在 notifier 收尾 CAS 前 | **② 不可行——代码有防护，机械不可发生** | `reserve()` 相位门 + 「(g,Detached) 只能由收尾 CAS 自己发布」+ drain-先于-复用三重防护；且复用竞态即便存在也只能观察到合法复用值（5/9/13…），产生不了 `: 1` |
| (b) 野写/复用泼脏踩 state 词 | **机械自洽的唯一剩余写者——写者身份需动态证据（③）** | 观察值 1 = `registration_state(0, Attached)`，**落在合法状态空间之外**；合法写者无一能产出 1 |

**主判**：`: 1` 中的 `1` 是 `Result<u64,u64>::expect` 的 **Err 载荷 = 收尾 CAS 时刻观察到的 state 词值**（`cell.rs:171-179`），不是 generation。该值 = `(0<<2)|1` = gen-0/Attached，**全代码路径无写者能产生**（`reserve()` 恒 `checked_add(1)` 生成 generation ≥ 1，Attached 合法值 = 5, 9, 13…）。值 1 只能由**野写小整数 1**（与 fix3 `_anchor=0x1`、CowPageIndex `Node.left/right=0x1`、POISON1-45H first_clobber_off=0x0 94% 同族残值）或 **UAF-复用泼脏**（对象 1 值字段落 state 偏移）产生——与本案第一/二/五/六类 panic 的 0x1 族同源。lead 初判「值=1 结构规整（gen-0/Attached）」被 `reserve()` 递增不变式否证：gen-0/Attached 是**结构上不可能出现的值**，规整感是假象。

**三态口径**：①(a) 机械可发生=**否**；②(a) 有防护不可能=**是**（防护语句见 §2.3）；③(b) 写者身份、以及任何「Arc 双 take→refcount 咬穿→复用」变体的最终定罪=**需动态验证**（45H 探针批次/fix3 r4 arena 批）。

## 1. Panic 点精确定位

- `components/ax-task/src/sync/irq/cell.rs:171-180` `IrqWaitNode::finish_notification(generation)`：
  ```rust
  self.state
      .compare_exchange(
          registration_state(generation, RegistrationPhase::Notifying),
          registration_state(generation, RegistrationPhase::Detached),
          Ordering::Release, Ordering::Acquire,
      )
      .expect("IRQ wait notification generation changed while in flight");   // :179:14
  ```
  `Result<u64,u64>::expect` 失败时 panic 文本 = `"{msg}: {err:?}"` → `... while in flight: 1`，`err` = CAS 失败时读到的**当前 state 词** = 1。⇒ panic 语义 =「收尾 CAS 期待 `(g,Notifying)`，实际看到 1」。
- 注：文件里有**同名两个** `finish_notification`：node 侧 :171-180（本 panic 点）与 cell 侧 `IrqWaitCell::finish_notification(result)` :578-611（waiter 指针收尾，panic 文本不同："IRQ wait cell notification ownership changed while wake was in flight"）。fix4-R11 日志文本与 :179 精确匹配 node 侧。
- 调用序（`notify_claimed` :540-552 / :559-569）：
  `take_cell_owner(waiter)` → `wake_registration(®istration)`（= `begin_notification()` + `wake.wake()`，:574-577）→ cell 侧 `finish_notification(result)` → `registration.finish_notification(generation)`。传给收尾 CAS 的 `generation` 正是 `begin_notification()` 的返回值（:575），自洽无 stale 参数。

## 2. 假说 (a) 逐时序走查——机械不可发生

### 2.1 状态机（packed 单 qword，`cell.rs:56-98`）

`state: AtomicU64 = (generation << 2) | phase`（`REGISTRATION_PHASE_BITS=2`）：
`phase` 0=Detached / 1=Attached / 2=Notifying / 3=`unreachable!`（:89-91，不同 panic 签名）。
全部合法写者：

| 写者 | 转移 | 合法值域 |
|---|---|---|
| `IrqWaitNode::new()` :98-102 | — | `(0,Detached)` = **0** |
| `reserve()` :108-131 | `(g,Detached)→(g+1,Attached)`，`generation = registration_generation(state).checked_add(1)` | Attached = **5, 9, 13…**（最小 5） |
| `cancel(g)` :132-141 | `(g,Attached)→(g,Detached)` | Detached = 4, 8… |
| `begin_notification()` :145-160 | `(g,Attached)→(g,Notifying)` | Notifying = 6, 10… |
| `finish_notification(g)` :171-180 | `(g,Notifying)→(g,Detached)` | — |

### 2.2 假说 (a) 声称的交错窗口与逐步否证

声称窗口：notifier 已取走节点指针（cell waiter 槽已清/换 sentinel）→ `wake.wake()` → **[窗口]** → `registration.finish_notification(generation)`；waiter 在 [窗口] 内「观察到 Detached 即复用注册给 gen-1」。逐步走：

1. **「观察到 Detached」这一步就不成立**：`(g,Detached)` 的唯一发布者就是收尾 CAS 本身（:173-178；`cancel` 只能发布「原本 Attached」的 Detached，而 cancel 的 CAS 要求 `(g,Attached)`——Notifying 期间该 CAS 必失败且**先炸自己的** `.expect("only an attached IRQ wait registration can be cancelled")` :140，不同签名）。waiter 不可能在收尾 CAS 执行前观察到「收尾 CAS 的产物」。
2. **即使不观察、直接抢注**：`reserve()` :108-110 循环头 `if registration_phase(state) != Detached { return None; }`——Notifying 期间 phase≠Detached，抢注直接被拒（`IrqRegisterResult::Occupied`）。
3. **复用只能发生在 drain 收尾之后**（本树内全部调用点）：
   - `worker.rs:23,30`：`IrqWorkerWaiter.registration` 是**长命注册**，每轮 wait 复用（:41/:66 `event.register(&self.registration)`）——这正是 lead 说的「注册复用路径」；
   - `worker.rs:47-48`：`if !token.is_attached() { return quiesce_irq_wait(token); }`——非 Attached 一律先 quiesce 再返回；
   - `reclaim.rs:171-175` `quiesce_irq_wait` = `token.detach().finish()`，文档明确「publishes `Detached` last, so this quiesce step only waits for that publication **before storage may be reused**」；
   - `IrqWaitDrain::finish()` :308-312：`while !self.is_quiescent() { spin_loop(); }`，`is_quiescent(g)` :187-191 = `generation != g || phase == Detached`——Notifying 期间（generation==g、phase≠Detached）**自旋等待收尾 CAS**，不会提前放行复用。
4. **类型门**：`IrqWaitToken`/drain 链 `#[must_use]`，token 被 `detach()` 消费、drain 被 `finish()` 消费后才能进下一轮 register——API 层把「复用前必须 quiesce」钉死在所有权上。
5. **即便 (a) 窗口存在、复用真的抢先**：抢注写入的是 `(g+1,Attached)`（5, 9, 13…），收尾 CAS 的失败载荷只能是这些**合法复用值**——**永远不是 1**。观测 1 与任何复用交错都不相容（`reserve` 递增不变式）。这一点单独就否证「本次 panic 是 (a)」。

### 2.3 防护语句清单（裁决 ② 的凭据）

| 防护 | 位置 | 作用 |
|---|---|---|
| `reserve()` 相位门 | `cell.rs:108-110` | Notifying/Attached 期间拒注（返 None→Occupied） |
| `cancel()` Attached-only CAS + expect | `cell.rs:132-141` | Notifying 期间无法把状态写成 Detached |
| `begin_notification()` Attached 断言 | `cell.rs:149-153` | 第二个 notifier 抢同一节点先炸不同签名 |
| 收尾 CAS 即最后访问（Release） | `cell.rs:173-178` | Detached 发布=claim 终点；`IrqWaitDrain` 不写 state（:286-288 注释） |
| drain-before-reuse | `worker.rs:47-48,72-73`；`reclaim.rs:171-175` | 复用前必须等 Detached 发布 |
| `finish()` 自旋至 quiescent | `cell.rs:308-312` | Notifying 期间 drain 不放行 |
| token/drain 所有权消费 + `#[must_use]` | `cell.rs:229-238` 族 | 静态挡「跳过 quiesce 直接复用」 |
| notify 的 `PreemptScope` | `cell.rs:481-487` | 任务上下文里压住 Notifying 窗口长度（不改正确性，只压竞态窗口） |

## 3. 「1」作为合法值出现的所有路径——**零路径**（packed 布局审计）

`1 = (0<<2) | 1` = gen-0/Attached。逐写者证伪：

- `new()` 只写 0（gen-0/Detached）；
- `reserve()`：`generation = registration_generation(state).checked_add(1)`——state≥0 ⇒ generation≥1 ⇒ Attached 值 ≥5。**gen-0/Attached 不存在产生者**；
- `cancel/begin/finish` 全部保持 generation 不变，只能在同 gen 的相位间转移（0↔4、5→6、6→4 族）；
- phase=3 触发 `unreachable!`（:89-91）——**不同签名**，不是本案；
- sentinel 静态的 `_tag:1/2/3` 是 **waiter 指针 sentinel 的字段**（:337-345），与 state 词无关，不会写进 state。

⇒ **值 1 的产生者只有两类**：(i) 野写小整数 1（本案 0x1 族残值；fix3 r3 `_anchor=0x1`、CowPageIndex `Node.left/right=0x1`、POISON1-45H first_clobber_off=0x0 94% 同族）；(ii) UAF-复用泼脏（freed `IrqWaitNode` chunk 被含 1 值字段的对象复用）。两者都属于假说 (b)。

**附带影响链（若 state=1 落地）**：`reserve()` 会因 phase=Attached 永久拒注（该 waiter 卡死）；`detach()` 的 cancel CAS 会因 token.generation≠0 失败先炸 "only an attached..."；`begin_notification` 的相位断言**会被骗过**（`registration_phase(1)` = Attached，断言只看低 2 位不看 generation，:149-153）——所以唯一能以「`: 1`」收尾的路径恰是本 panic，签名唯一性成立，与 fix4-R11 日志精确吻合。

## 4. UAF-复用变体（(b) 的子形态）静态检查——Arc 计数平衡

`take_cell_owner`（:362-367，`Arc::from_raw`，文档要求「callers invoke this **exactly once** after atomically removing a real node pointer」）的全部调用点与 `publish_cell_owner`（每轮 register 恰一次，:371 区）逐一配平：

| 发布 | 消费 |
|---|---|
| `register` publish（:371 区） | pending 分支 :401-405 take+drop（回滚）**或** CAS null→ptr 成功后由 notifier/detach/take 之一消费 |
| — | `detach()` CAS 成功分支 :449-458 take+drop |
| — | `notify_claimed` CAS/swap 成功 :542-544/:562-563 take（`registration` 局部 drop） |
| — | `Drop for IrqWaitCell` :640-643 take+cancel |

每条 CAS/swap 胜者路径恰好 take 一次，输者路径零 take。**文件内无双 take 路径**（静态平衡，假设 `Arc` 自身健全）；refcount 咬穿→提前释放→复用泼脏的变体因此需要**外部证据**（`Arc` 溢出或跨文件误用）才能定罪——归 ③。

## 5. 备注（顺带发现，非定罪）

1. **`is_quiescent` 的 generation 短路**（:187-191）：`generation != g` 也判 quiescent——看似「漏卫」（generation 一动 drain 就放行，不等 Detached 发布）。但 generation 只能由 `reserve()` 推进、而 `reserve()` 被相位门锁在 Detached 之后，所以 generation 短路在合法状态下等价于「收尾已发布」。**当前被 (a) 防护链兜住，不是漏洞**；但它是「复用竞态」家族里唯一一处看起来松的闩，若未来有人绕过相位门直接写 state，此处第一个失守。建议纳入 pin 板。
2. `begin_notification` 断言只看相位不看 generation（:149-153）：state=1 可骗过该断言（见 §3 附带影响链）——该断言是所有权守卫不是抗腐蚀哨，不足以挡 (b)。
3. fork 风暴/unshare 的「注册复用路径」实际是 **`IrqWorkerWaiter` 长命注册的每轮复用**（worker.rs:23,41,66；audio/tpu/event/kpu/serial/console 等全部走此结构），不是按任务复制注册对象；风暴只是把复用频率推高、把 Notifying 窗口暴露给野写者的概率推高，不改变 (a) 的机械不可发生性。

## 6. 最小修复建议（只写方案不动码）

1. **读侧哨（对 (b)，照 fix3 r3 `COWANCHOR` 风格）**：`finish_notification` 的 CAS 失败分支（:179）与 `begin_notification` 读取（:147）做 state 词合法性哨：`s == 1 || (s & 0x3 == 1 && s >> 2 == 0)`（gen-0/Attached）、phase==3、或 `(s & 0x3) == 3` 等非法形态 → 打 `[IRQCELL] BAD state=... node=... gen=...` + 证据 dump；失败时防御性返回/转 pending 语义，不 panic（当前 expect 本身是签名源，非腐蚀源）。
2. **判据补位**：fix3_soak_driver.py 判据族加 `[IRQCELL] BAD`，与 `[COWANCHOR] BAD`/`[NSDROPX] BAD` 同批采集。
3. **45H 探针批次**把 `IrqWaitNode` chunk（Arc 分配，含 `wake`+`state` 两字段）纳入 chunk dump 交叉引用，与 `_anchor`/Node 槽同批对时，定「0x1 族野写」的落点分布。
4. **动态定罪写者**（归 fix3 r4/写者 arena 批）：state=1 落地的写者身份静态不可见；若 45H 窗口里 `IrqWaitNode` chunk 出现在 dump 中，则 UAF-复用变体（§4）升级重查（重点 `take_cell_owner` 的跨文件调用方）。
5. （可选 pin）把 §5.1 的 generation 短路改成 `phase == Detached` 单判据（严格化，行为不变），防止未来绕过相位门的写者把 quiescent 提前放行。

## 7. 审计边界

- 纯静态只读；未进 QEMU、未占构建、未动任何代码（`cell.rs` 仅读）。
- 结论 ② 只覆盖「(a) 机械可发生性」；(b) 的**写者身份**与 Arc 外部健全性需动态证据（③），故本案 panic 的机制归因=「(b) 族野写/复用泼脏，写者待 45H/fix3 r4 arena 批定罪」。
- 未核查：`loom_tests.rs`（测试模型，非产品路径）；`Arc` 实现健全性（信任 alloc 层）。
