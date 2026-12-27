# WIP ↔ devtest cancel-outcome 映射对照（迁移安全性证据）

fix3-writer2 · 2026-12-27 · 依据 FIX14 取证清单（mark_cancelled WIP 形状 vs 13+4+3 修正点）
基线：WIP=origin/work-signal-perf，实现张量第 13 行（cancel 三态/移除两态/EarlyCancelLedger）
fix 系列 commit：2b4ff862d(fix14 17处)→964faf8b2(fix15 3处)→6a1c016df(fix16 4处allow)→R7g 绿→ktest AXTEST_SUITE_OK

## 一、构造级映射（超族最小改动法：cancel 出口 WokenDuringCancellation/Cancelled/AlreadyWoken 三态 1:1）

| # | devtest 构造 | WIP 对应 | 等价性 | 备注 |
|---|---|---|---|---|
| 1 | `type CancelOutcome = WaiterCancellation` | `WaiterCancellation`（api mod.rs:182） | 1:1 alias | fix14 |
| 2 | `enum WaiterCancellation{AlreadyWoken,WokenDuringCancellation,Cancelled}` | 同名同序（marker.rs:38-48） | 1:1 | fix14 |
| 3 | `enum QueueRemoveOutcome{Immediate,Deferred}` | 同名（marker.rs:50-58） | 1:1 | fix14 |
| 4 | `fn cancel_queue_waiter(...) -> CancelOutcome`（marker.rs:1168） | 同名 free fn（marker.rs:1110） | 1:1 | fix14 |
| 5 | `struct FutexWaitHandle{state,generation}`+park/cancel_waiter/is_generation/same_route | 同名同形（marker.rs:602-641） | 1:1 | fix14 |
| 6 | `fn retire(&self)` | WIP 同名 | 1:1 | fix14 |
| 7 | `fn cleanup_if_queued(...)`（set_cleanup_if_queued 链） | WIP 同名 | 1:1 | fix14 |
| 8 | `fn mark_cancelled(...) -> bool`（mod.rs:159） | WIP 同名 | 1:1 | fix14 保持 |
| 9 | dev-future.rs 钩子 mark_exited/append_zombie/dequeue_zombie_all | WIP 同名 | 1:1 | fix14 保持 |
| 10 | `is_finished()` 内联展开 2 处 | WIP 同名 | 1:1 | fix14 |
| 11 | EarlyCancelLedger 整体移除（环检结算入口/reclaim 清理槽/Edge 阶段） | WIP 无此账本（backlog 简化） | 构造级等价 | fix13；撤销即退休=retire() 语义（early-cancel 正名） |
| 12 | `enum Decision`（cancel.rs:67） | 无对应（dev 窄柄设计线） | 设计线差异 | fix14 接受口径；A 案后半退场 |

## 二、行为级映射（cancel_waiter/cancel_futex_waiter 调用点）

| 类别 | 处数 | 映射 | 备注 |
|---|---|---|---|
| resume 路径 deadline_expired/woken/interrupted/recheck（:561-590） | 4 | `.woken_by_waker()`→finish+Ok(true)；else park 挂账 | WIP :568-583 同形 |
| settle 路径（fn settle :1199-1243） | 4 | 同上 | WIP :1203-1235 同形 |
| requeue 路径（:1319） | 1 | 同上 | WIP :1309 同形 |
| condition-wait loop P1（:524）/P2（:538） | 2 | matches!(...Cancelled) | WIP :513/:526 同形 |
| bool 口径 13 处 | 13 | `if !cancel{Err(AlreadyWoken)}`→`if outcome.woken_by_waker(){finish+Ok(true)}else{Err(AlreadyWoken)}` | WIP 13 处 1:1 |
| begin_repark Notified-if-interrupted/Notified-general（:607/:614） | 2 | `.woken_by_waker()`→finish+Ok(true) | WIP :618-630 同形（fix15） |
| **dev-only guard（nofault Prepared-interrupted）** | **2** | WIP **无对应**（wait_if Prepared 臂 `=> park`）；1:1 映射沿用 | **待观察项**：电池 futex 异常第一时间回看点 |
| poison forensic helpers（POISON_SENTINEL/POISON_CANARY/poison_free_frame/poison_check_frame） | **2** | forensics 工具类，无 WIP 对应 | ax-mm alloc.rs cfg(probe)；kernel backend/mod.rs #[allow(dead_code)]（fix16） |

## 三、八层机械族清单（W1-W8，全部修复完成）

| 层 | 族 | 修复 |
|---|---|---|
| W1 | void diff 合对齐（缺失 trait 方法/联合方向取舍） | fix1 072aed62d |
| W2 | 类型错位/越界声明（transmute 尺寸/isize 索引/Device/MMU 寄存器声明） | fix2 a3c84c98e + 8f5344cc7 + tail |
| W3 | 可见性/导入残渣（pub use 裸露导出/marker 视图断链） | fix4 8f5344cc7 |
| W4 | 命名构造错配（preload_disk_inode_transmuted 假名） | fix4 |
| W5 | 改名死引用（RuntimeStackTrace/MutexSpinOnce→MsSpinOnce） | fix9 ab0d2bd12 |
| W6 | 路径基名轮转/默认基名错位（unix/.rs 短写/axfs_ng_vfs） | fix9/9b/12 |
| W7 | 显式 #[allow]（forensics 工具类死代码/未用导入） | fix13 0136776b4 + fix16 6a1c016df |
| W8 | cancel 签名族/三态映射（A 案） | fix14 2b4ff862d + fix15 964faf8b2 |

## 四、四条正名备注（fix13 8f5344cc7）
Ledger 移除=结构同步（非修复，early-cancel 正名）；FrameAllocRW 系=取证插件类；begin_repark 旗标块=dev-only guard（见 §2）；shadow_* 生产代码零改动（探针带观测不裁定，fix3-writer2 三不准则）。

## 五、验证状态
R7g build 绿（ELF 产出）；ktest AXTEST_SUITE_OK（--arch aarch64 姿势，8 case 全过）；电池 clean 侧=待跑（harness 归 lead 侧）。
