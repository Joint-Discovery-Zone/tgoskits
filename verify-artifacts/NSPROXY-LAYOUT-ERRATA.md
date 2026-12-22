# NSPROXY-LAYOUT-ERRATA：FrameAllocation DWARF 布局勘误

> fix-tlb2 · 2026-07-24 12:29（北京时间 20:29）。来源：fix3-writer2（lead 裁定「报告历史不改」，本件为增量勘误，不改任何已提交报告正文）。

## 勘误内容

**FrameAllocation 布局**（DWARF 实证，rustc 对齐降序重排）：

- ❌ 旧推定（b6/NSPROXY-CLONE-HIT 引用）：base@0 / bytes@8 / release@16 / _anchor@32
- ✅ **DWARF 实证：release@0 / _anchor@16 / base@32 / bytes@40**

## 对既有取证结论的影响（逐条）

1. **+0x20/+0x28 槽位语义保持成立，字段名更正**：+0x20=base.data 半、+0x28=base.vtable 半（fat 指针两半的偏移对不变）。旧 VA:0x10 链（`mov 0x28(%rcx),%rcx`→`mov 0x10(%rcx),%rdx`=vtable.align）经 base.vtable 半解读，链路一致。若涉 _anchor（@16）则两半为 +0x10/+0x18——fix3_r03 实际命中 +0x20，故被击中 fat 指针字段按 DWARF 名为 **base**（非 _anchor）。
2. **对象类型推定的诚实边界重申**：rax=0xffff80004d2603c0 为 provider 侧对象（FrameAllocation/CachedFilePage 系），**具体类型未获 DWARF 实证**——槽位结论（fat 指针 data 半被 0x1 残值污染+clone 撞死）不依赖类型名；具体字段名以对象类型定案后为准（alloc epoch/tombstone 取证项可一并定型）。
3. **家族结论不变**：小整数落指针槽家族、同一写者 0.9、H2 主判 0.85——均只依赖「fat 指针槽两半被残值污染」，与字段名/声明序无关。
4. **探针建议更新**：fix3-writer2 的 provider 槽位探针覆盖 **+0x10/+0x18（_anchor）与 +0x20/+0x28（base）两组 fat 槽**（旧文只提 +0x20/+0x28）；构造/退役/clone 三点同打。

## 教训

WAKESTATE-LAYOUT-AUDIT 教训第二次兑现：**声明序≠布局序**，rustc 对齐降序重排；凡引用字段偏移必须以 DWARF/objdump 实证为准，推定布局需标注未证。

> **lead 裁决 2026-12-22**：中毒槽=_anchor（块基址坐标 +0x20），证据=r11 drop_slow 布局算术+provider() 语义路径；base 组（对象坐标 +0x20/+0x28）保持未污染状态，两组 fat 槽同打建议记 fix4 后扩面队列。
