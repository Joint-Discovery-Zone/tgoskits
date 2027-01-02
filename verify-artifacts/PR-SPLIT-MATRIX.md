# PR 拆分与 rcore-os/tgoskits#3217 对表矩阵（终版）

- 任务：pr-refine-split（tree-eef2e439d2f4c843）
- 源分支：zeionl/dsh-on-starryos@09e049384（285 文件改动，merge-base 472d5f4c）
- 对表对象：rcore-os/tgoskits#3217（上游 ext4 ctime/utimensat 同题材实现）
- 方法：文件单归属；每 PR 基于 origin/dev@07e010fd0 squash 单提交；干净 worktree（checkout -f -B）逐 PR cargo check 实测。

## 285 文件的完整去向（git 精确归类，合计 285 = 6+3+135+136+4+1）

| 类 | 文件数 | 去向 |
|---|---|---|
| E 让位（#3217 已吸收，本地不带） | 6 | 由 rcore-os/tgoskits#3217 承担；旧 PR（fs-ext4-ctime）关闭并显式引用上游 |
| A 互补保留（与 #3217 同文件并存，语义面互补） | 3 | 归入 kernel-instrum-logs / kernel-mm-cow-probe，PR 描述标注「同文件与 #3217 互补」 |
| 零交集（与 #3217 无同函数同语义冲突） | 135 | 随 20 个 fine PR 拆分携带（明细见各 PR 文件清单） |
| 大体积实验件（.log/.sig/.gz） | 136 | 不进 PR；仅存 zeionl/dsh-on-starryos 分支 verify-artifacts/ 目录 |
| glibc-dynamic-smoke 测试产物 ELF | 4 | 不进 PR（测试产物，与 #3217 无关） |
| wait_queue.rs（本地改动与 dev 等价，仅空行差异） | 1 | 主动放弃，dev 版即终态 |

## E 类（全让位，0 文件本地保留）

1. fs/ax-fs-ng/src/file/handle/mod.rs
2. fs/axfs-backends/src/ext4/rsext4/inode/metadata.rs
3. fs/axfs-ng-vfs/src/mount/mod.rs
4. fs/axfs-ng-vfs/src/node/mod.rs
5. fs/rsext4/src/ext4/owned/inode.rs（ctime 更新逻辑主体）
6. test-suit/starryos/qemu/standard/system/fs/syscall-test-utimensat/src/main.c

裁定：#3217 为同题材上游实现，按对表裁定以链接为主；本地同题材保留的仅 verify-artifacts 文档（审计/实验记录）。

## A 类（3 文件互补保留）

1. os/StarryOS/kernel/src/file/mod.rs → pr/kernel-instrum-logs（CLOSEALL 插桩，warn! 裸调用带出）
2. os/StarryOS/kernel/src/mm/aspace/backend/mod.rs → pr/kernel-mm-cow-probe（P-ANCHOR/P-SHADOW 探针接口）
3. os/StarryOS/kernel/src/mm/aspace/mod.rs → pr/kernel-mm-cow-probe（mmtelemetry 探针埋点）

裁定：本地改动为探针/插桩面，#3217 为 ext4/utimensat 面，同文件不同函数，合并取并集即可。

## 零交集（135 文件）

口径：逐文件比对 `git diff 472d5f4c...09e049384` 的改动与 #3217 涉及面，无同函数同语义修改即归零交集。明细归属见 20 个 fine PR 的文件清单（本矩阵所在 verify 文档 PR 亦为其一）。

## 备注

- lead 记忆中的 utimensat_test.py 在本地 285 文件中不存在（属 #3217 侧命名），以 #3217 链接为准。
- E 让位后本地无 ext4 ctime 对应实现，语义细节对齐不适用（无需逐语义对表）。
- 数字更正：此前报告中「零交集 132」为口算；本矩阵按 git 精确归类为 135（138 fine 覆盖 − 3 A 文件）。
