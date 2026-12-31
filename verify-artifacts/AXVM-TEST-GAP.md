# AXVM TEST GAP — axvm vcpu_runtime 客侧夹具缺口（存量）

- 日期: 2026-12-22（fix3-writer2 钉板轮，probe8/fix4 批次窗口）
- 判定: **存量缺口，与 probe8 批（a988fb1cf/8c6b64485 等四 commit）零交集**（lead 裁决 2026-12-22）

## 现象

`cargo xtask ktest qemu` 全矩阵 126 执行单元，125 绿（x86_64，含 mm/aspace 行为回归），
1 例失败：

```
axvm --test vcpu_runtime --target aarch64-unknown-none-softfloat
  targeted_interrupts_and_host_policy_survive_reset
    sys_openat => Err(Vfs(NotFound))
    AXVM_TEST_FAILED No such file or directory (os error 2)
    BACKTRACE_BEGIN kind=panic arch=aarch64 alloc=false map=false
    BACKTRACE_END
    AXTEST_CASE status=fail
```

## 机制与独立性

- 失败机制 = 客侧 FS 夹具文件 NotFound（sys_openat Vfs(NotFound)）→ 测试逻辑在开夹具时
  即失败，BACKTRACE 空 panic，非内核逻辑错误形态。
- target 独立: aarch64-unknown-none-softfloat（axvm 虚拟化测试）vs 本批 x86_64 内核改动。
- 代码独立: 本批四 commit 仅涉 os/StarryOS/kernel/src/mm|namespace|task（x86_64 内核）
  + verify-artifacts/fix3_soak_driver.py，未触碰 axvm 测试、aarch64 目标、客侧 FS 镜像/夹具。

## 复现

```
cd /workspace/tgoskits && cargo xtask ktest qemu
# 期望: 125 单元过 + axvm vcpu_runtime (aarch64) 因夹具 NotFound 失败
```

## 待办

入遗留问题清单待用户拍板归属（虚拟化域无专职代理）：补齐 axvm vcpu_runtime 的客侧 FS
夹具文件（targeted_interrupts_and_host_policy_survive_reset 所需）或修其打包流程。
