# SRCCHECK-GEN 方案稿（fix13 批）—— fix3-writer2 呈 lead 审定版（已按 lead 两点补充）

版本锚：build_f12b@6f899eb4c（fix12 批）；目标=下一命中点名写者函数（死命令）。

## 目标
把 SRCCHECK-NS（现只挂 NSNEW）泛化到**所有 Arc 构造点**（六类），每构造点 pre/post 双端
dump（dst±64B）+ src 形态，把毒写现场从「毒已就位」升级为「毒从哪来」的三分类判读。

## 六类 Arc 构造点（含锚）
1. NsProxy::new — os/StarryOS/kernel/src/namespace/mod.rs:29（现 SRCCHECK-NS-pre 位点）
2. PtyLink — os/StarryOS/kernel/src/pseudofs/dev/tty/pty（R12 引爆家族；构造点待 grep 定位）
3. FrameAllocation::new CowPage — os/StarryOS/kernel/src/mm/aspace/objects.rs:130-132
4. CowPageIndex（backend() 链）— os/StarryOS/kernel/src/mm/aspace/backend/cow.rs:48-53
5. Arc<BindSlot> — os/arceos/modules/axruntime/src/unix_ns.rs:21（bind 返回）
6. MappingGroup — os/StarryOS/kernel/src/mm/aspace/vma.rs（现 arm_new("mgrp") 位点）

## dump 格式（字段前置防截断，BADCOPY 1ms 重发）
`[SRCCHECK-GEN] kind=<name> arc=<pointee> epoch=<e> alloc=<slot_alloc> q0..q5=<6 qwords> src=<src form>`
- kind=构造点名；arc=Arc 点对象地址；epoch=与 COWANCHOR 同源 epoch 计数器（lead 补充 (a)：
  同 alloc 时间线对齐，首现命中自带生命周期叙事——epoch/site 记录与本 dump 关联）。
- q0..q5=点对象前 6 qword（与 probe_slots 同视角）。
- src 形态=源模板/字节数（src.len() 实测；无源构造记 none）。

## 三分类判读（PROV-D 规则扩展）
1. 预埋毒（pre-embedded）：post-dump 即毒（构造完成即坏）→ 写者=构造器/其调用的 memcpy。
2. 源毒（source-poison）：src 侧已毒、dst=post-copy 形态→写者=模板源写者。
3. 现场毒写（live-write）：post 干净、下一次 dump 毒（或 BADARM-epoch 间隙）→ 写者=并发喷洒者
   （R4 跨 CPU 实锤的形态）。

## 88B-cap 带锚补（lead 补充 (b)）
- src.len() 实测值首现后落码：锚=代码位点+实测值双证（如 88B 叙事待核——无锚不落码）。
- 在 SRCCHECK-GEN dump 处实测 src 长度首现值→带锚补 88B-cap 判据（src.len() 超 cap 告警）。

## 落码纪律
- patch+git add+git commit 单条命令原子；落盘自证（grep 计数/字节）；-D warnings 干净。
- 判据进 driver（fix13）：srcheck_gen_bad>0 或三分类命中→judge_hit；双证硬门槛（tool-result 原文+grep）。
- 版本锚=build_f13@<commit>；跑批=fix13_rNN（12 kvm+3 tcg）。

## lead 裁定引用
- 三点判向（m04881）：泛型 Arc 槽毒写坐实（NsProxy→PtyLink 同机制）；rcx=0x80000001 记标志系
  （PIDWRAP 0 条双证→嫌疑下调）；SRCCHECK-GEN 泛化照准。
- 两点补充（m04925）：(a) COWANCHOR epoch/site 与 SRCCHECK-GEN dump 关联（同 alloc 时间线）；
  (b) 88B-cap 带锚落码（锚=代码位点+实测值）。
