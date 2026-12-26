# fix8-batch 12 轮收批报告（accel=tcg，PID 315280 已退出）

## 一、跑批事实（/tmp/fix8_run.log 原文驱动）
- FIX8 SOAK 02:42:13 UTC 起跑 → 05:09:22 UTC complete 12/12（全部 12 轮归档 fix8_r01..r12，含 .sig）。
- **本轮未受 19:48 容器重建影响**：soak 在 05:09 UTC（北京 13:09）已自然收批，早于重建（北京 19:48）；driver/QEMU 进程当时已退出，无需重跑。
- 判据表（原文）：
  | 轮 | 变体 | 结局 | panic | cowanchor_bad | wpt_hit | cowwp |
  |----|------|------|-------|---------------|---------|-------|
  | 1 | fork200 | timeout | 0 | 0 | 48 | 32 |
  | 2 | fork200 | **HIT** | 1 | **1** | 48 | 30 |
  | 3 | mixed | timeout | 0 | 0 | 48 | 32 |
  | 4 | fork200 | timeout | 0 | 0 | 48 | 32 |
  | 5 | fork200 | **HIT** | 1 | 0 | 48 | 31 |
  | 6 | mixed | timeout | 0 | 0 | 48 | 28 |
  | 7 | fork200 | timeout | 0 | 0 | 48 | 31 |
  | 8 | fork200 | **HIT** | 1 | 0 | 48 | 32 |
  | 9 | mixed | **HIT** | 1 | 0 | 48 | 30 |
  | 10 | fork200 | timeout | 0 | 0 | 48 | 32 |
  | 11 | fork200 | timeout | 0 | 0 | 48 | 32 |
  | 12 | mixed | timeout | 0 | 0 | 48 | 30 |
- panic 4/12 = 33%（fix2 25% / 基线 75% 之间）；4 轮 panic 点位均为 `components/axcpu/src/arch/x86_64/trap.rs:107:5`（#PF 未处理路径=0x1/野指针家族）。
- wpt_hit=48 = warn 封顶值（WARN_CAP=48）；真实命中总数 10^5 量级（[DRWATCH] cap total=105984 overflow=105780 @ boot 尾）——watchpoint 在大量合法 allocator 复用上触发（见下「判读修正」）。

## 二、R2 COWANCHOR BAD（字段前置首胜，全文）
```
[434.195022 1:4294967336 starry_kernel::mm::aspace::objects:149] [COWANCHOR] BAD slot=0xffff80006f7974e0 data=0x1 vt=0xffff800071a13ee0 epoch=222417 site=detach dom=retire-drop alloc=0xffff80006f7974d0
```
- slot=alloc+0x10=_anchor 槽（与 DWARF release@0/_anchor@16 自洽）；**data=0x1**=「0x1 残值族」再现（fix3/4 NSPROXY drop_slow WRITE 0x1、fix6 R6 BAD data=0x1 同族第三例）；vt=0xffff800071a13ee0=真实内核指针（fix6 R6 的 vt=0x2086b0 为小整数形态，两例 vt 形态不同）；site=detach dom=retire-drop（fix6 R6 为 dom=clone-cow）；epoch=222417。
- **BADCOPY 未出现**：全批 grep 'BADCOPY' 零命中——resend 未生效（疑 fix7 批 b5661a79c 的 objects.rs BADCOPY 代码路径未真正发射或1ms spin 后 warn 被 drop；待审计）。BADCOPY 缺失=双行存活目标未达成，但本次 BAD 单行完整未截断。

## 三、DRWATCH RIP 分层（写者点名素材，addr2line -fC 解析，ELF=target/x86_64-unknown-none/release/starryos）
全部轮次合计 RIP 频次前排（已解析符号）：
- **CowBackend::prepare_new_at_sized**（0xffffffff806f6ee4/6eec）≈44 次：COW 准备路径直写退役槽（val=0xc4000/0x1000/0xffff8000...）。
- **ax_fs_ng::file::cache::pages::CachedPages::get_mut**（0xffffffff8014f9dc/f9ec/f9f8）≈30 次 + **CachedPages::put**（0xffffffff8014f469/f5c0/f5cd）：fs 页缓存路径写退役槽（val=0x1000=长度字段复写）。
- **FrameLease::borrowed**（0xffffffff808ac4da/4ea）≈10 次：借出租约时写锚点。
- **occupied_leaf_ranges**（0xffffffff80622146/14b）≈8 次：**读路径函数出现写**（val=0xc4000）——疑点。
- VolumeLease::fork_io / BufferedBlockDevice::fork_io / RuntimeNotification::wait_inner / WaitQueue::wait_once_inner / Arc<Vec<u8>>::clone_from_ref_in / ProcessData::new / FillOwner::prepare / ReadAheadState::loaded / IrqWaitRegistration::new / IrqWaitCell::register / CompletionSender::complete / IndependentBlockRead::block_image / prepare_cow_fault_inner（0xffffffff806f791d）/ VmaMap::group_for_descriptor（0xffffffff8070b616）。

**val=0x1 写者（0x1 残值族嫌疑人）**：
- **DeviceRef::submit_batch_owned_retained**（0xffffffff8002c7c2）×4
- **VmaMap::group_for_descriptor**（0xffffffff8070b616）×2

## 四、判读修正（重要）
DRWATCH 裸 watchpoint 无法区分「野生写」与「allocator 复用后再初始化」：退役槽地址被 slab/buddy 复用后新分配者初始化字段即触发命中，故 10^5 命中中绝大多数是复用初始化（prepare_new_at_sized/CachedPages/ProcessData::new 等构造路径）。有效信号=**写值形态异常（0x1 残值）或写者函数与槽位语义无关**。下一轮改进方向：watchpoint 只在 shadow mismatch/BAD 发生后的窗口内启用（早触发迟发），或对 hit 做值域过滤（val<0x1000 且非 size 字段语义=可疑）。
- occupied_leaf_ranges（读路径写）与 DeviceRef::submit_batch_owned_retained（block 生命周期写 0x1）列为次轮重点复核对象。

## 五、待办
1. BADCOPY 发射路径审计（fix7 批 objects.rs）。
2. 下一轮（accel=kvm）：新轮次命名 fix9_rNN_*、台账标注 accel=kvm、与 TCG 池分层统计勿混池；4444/3080 端口被 DSH guest 占用，需改 boot_instr.sh 串口端口（如 4445）或与 lead 错峰。
3. 0x1 写者两函数源码复核（submit_batch_owned_retained 的 retained 标志写、group_for_descriptor 的 group 标志写）。
