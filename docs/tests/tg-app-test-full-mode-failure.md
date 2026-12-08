# `./tg-app-test.sh run --arch all --mode full` 失败原因分析

## 结论速览

该命令失败由**两个独立问题**叠加导致：

| # | 问题 | 层级 | 状态 |
|---|------|------|------|
| 1 | `cmd_run` 未调用 `ensure_container`，`ENGINE` 未回退到 `host`，`run_one` 仍走 docker 分支 | 脚本 bug | 已修复 |
| 2 | 部分用例（如 `gdb-smoke`）的 `prebuild.sh` 在非 root 的 host 环境下 `debugfs rdump` 无法恢复文件属主 | 用例/环境限制 | 需用 docker 或 root 运行 |

---

## 已实现：non-root host 环境自动 SKIP

`tg-app-test.sh` 已增加用例筛选：

- `ENGINE=host` 且当前用户不是 root：`gdb-smoke` 标记为 `SKIP`，不计入失败数。
- Docker 引擎：正常执行。
- Host 引擎且以 root 运行：正常执行。

验收 dry-run：

```text
SKIP gdb-smoke host 引擎且非 root，需 root/docker 权限
全部通过
```

汇总 TSV 中该项的 `rc` 列为 `SKIP`。

## 问题 1：脚本引擎回退失效（已修复）

### 现象

```
$ ./tg-app-test.sh run --arch x86_64 --mode full --only gdb-smoke
==> run [x86_64] gdb-smoke
  FAIL gdb-smoke   rc=1 0s  log=.../gdb-smoke.log
```

日志内容只有一行：

```
permission denied while trying to connect to the docker API at unix:///var/run/docker.sock
```

注意耗时 `0s`，说明命令根本没真正执行，而是立刻因 docker 权限失败。

### 根因

脚本中 `ENGINE` 默认是 `docker`，只有在 `ensure_container()` 内部才会调用 `resolve_engine()` 做「docker 不可用 → 回退 host」的判断。

- `cmd_check`、`cmd_board` 都调用了 `ensure_container`，所以正常。
- `cmd_list` 通过 `default_apps()` 间接调用了 `ensure_container`，也正常。
- **`cmd_run` 只调用了 `need_repo`，从未调用 `ensure_container`**，因此 `ENGINE` 始终是 `docker`。

`run_one()` 依据 `ENGINE` 选择执行分支：

```bash
if [ "$ENGINE" = docker ]; then
    timeout ... docker exec ... "$CONTAINER" bash -lc "cargo xtask ..."
else
    ( cd "$REPO" && timeout ... bash -lc "...cargo xtask ..." )
fi
```

由于 `ENGINE` 未回退，`run_one` 走了 `docker exec` 分支，而当前用户 `zeionl` 不在 `docker` 组，直接 `permission denied`。

### 修复

在 `cmd_run` 的 `need_repo` 之后补上 `ensure_container`：

```bash
    done
    need_repo
    ensure_container

    local arch_list=()
```

这样 `cmd_run` 会先解析引擎（docker 不可用时自动回退 host 并打印警告），`run_one` 才能走正确的分支。

### 验证

修复后同一命令耗时从 `0s` 变为真实执行时间（如 `43s`），说明已走 host 分支：

```
$ ./tg-app-test.sh run --arch x86_64 --mode full --only qemu/python-hello
  PASS qemu/python-hello   74s
全部通过
```

---

## 问题 2：`gdb-smoke` 等用例在非 root host 下失败

### 现象

修复问题 1 后，`gdb-smoke` 仍失败，日志关键片段：

```
cd /workspace/tgoskits/apps/starry/gdb-smoke && bash .../prebuild.sh
rdump: Operation not permitted while changing ownership of .../staging-root//lost+found
rdump: Operation not permitted while changing ownership of .../staging-root//tmp
dump_file: Operation not permitted while changing ownership of .../opt/ltp/runtest/sched
...
Error: failed to run /workspace/tgoskits/apps/starry/gdb-smoke/prebuild.sh
Caused by:
    command exited with status exit status: 1
```

### 根因

`apps/starry/gdb-smoke/prebuild.sh` 中：

```bash
set -euo pipefail
...
extract_base_rootfs() {
    debugfs -R "rdump / $staging_root" "$base_rootfs" >/dev/null
}
```

`debugfs rdump` 会尝试恢复 rootfs 中文件的**属主/权限**。在非 root 用户下，`chown` 到其他用户会失败并打印 `Operation not permitted`。由于脚本启用了 `set -euo pipefail`，`debugfs` 的非零退出码使整个 `prebuild.sh` 失败。

这是 **host 引擎（非 root）的固有限制**，与脚本本身无关。docker 引擎以 root 运行，不会出现该问题。

### 处理方式

任选其一：

1. **使用 docker 引擎**（推荐，最接近 CI 环境）：
   ```bash
   sudo usermod -aG docker "$USER"   # 加入 docker 组后重新登录
   ./tg-app-test.sh run --arch all --mode full
   ```
2. **以 root 运行 host 引擎**：
   ```bash
   sudo TG_ENGINE=host ./tg-app-test.sh run --arch all --mode full
   ```
3. **跳过此类用例**：用 `--only` 指定要跑的用例，或从 full 列表中排除 `gdb-smoke`。

---

## 其他注意事项

- `--mode full` 会先跑每个架构的默认矩阵（`cargo xtask starry app qemu --all --arch <arch>`），再逐个跑默认集之外的用例，**总耗时非常长**（单架构默认矩阵就可能超过 5 分钟，全架构 full 可达数小时）。建议先用 `--dry-run` 确认计划，或用 `--only` 缩小范围。
- 单个用例超时由 `TG_TIMEOUT`（默认 7200s）控制。
- 日志与汇总位于 `$TG_LOG_DIR/<时间戳>/`，`summary.tsv` 记录每个用例的 `arch/app/rc/seconds/log`。

## 长时间运行：SSH 断开怎么办

`run --mode full` 耗时数小时，**不能直接在前台跑然后关 SSH**——终端收到 `SIGHUP` 会连带杀掉 `cargo xtask` / `qemu` 子进程。

脚本提供 `--detach` 选项，用 `setsid nohup` 让进程脱离终端后台运行，SSH 可安全退出：

```bash
./tg-app-test.sh run --arch all --mode full --detach
# ==> 已在后台启动（PID 12345），可安全退出 SSH
# ==> 实时日志: tail -f ~/tg-app-test-logs/detach-<时间戳>.log
# ==> 停止:     kill 12345
```

- 实时进度：`tail -f ~/tg-app-test-logs/detach-<时间戳>.log`
- 停止：`kill <PID>`
- 各用例详细日志仍在 `$TG_LOG_DIR/<时间戳>/`，`summary.tsv` 记录结果。

也可用 `tmux` / `screen` 手动脱离终端，效果相同。

## 相关文件

- 脚本：`tg-app-test.sh`
- 失败用例示例：`apps/starry/gdb-smoke/prebuild.sh`
