# StarryOS 与 Alpine Linux（Linux 内核）系统调用完整度对比

> 生成日期：2026-12-04
> 对比基准：Linux v6.12 x86_64 syscall 表（`arch/x86/entry/syscalls/syscall_64.tbl`）
> StarryOS 来源：`os/StarryOS/kernel/src/syscall/mod.rs` 的 `handle_syscall` 分发表

## 1. 结论速览

| 指标 | 数值 |
| --- | --- |
| Linux x86_64 syscall 总数 | 373 |
| StarryOS 已实现（分发表分支） | 301 |
| 真缺失（排除别名/旧入口） | 73 |
| 覆盖率 | **约 80.4%** |

> 说明：Alpine Linux 本身不定义 syscall，它运行在 Linux 内核上，因此「Alpine 的 syscall 集合」等价于「Linux 内核 syscall 集合」。本对比以 Linux v6.12 x86_64 表为基准。

## 2. 对比方法

1. 从 `os/StarryOS/kernel/src/syscall/mod.rs` 提取所有 `Sysno::xxx =>` 分支，得到 StarryOS 实际分发的 syscall 集合（301 个）。
2. 从 Linux 内核头 `asm/unistd_64.h` 提取 `__NR_*` 定义，得到 Linux x86_64 全集（373 个）。
3. 做差集，并排除**命名/别名差异**（StarryOS 用新入口覆盖旧入口，不算缺失）：
   - `futex_wait` / `futex_wake` / `futex_requeue` → 由 `futex` 统一入口覆盖
   - `getdents` → 由 `getdents64` 覆盖
   - `signalfd` → 由 `signalfd4` 覆盖
4. 对剩余 73 项逐一在源码中 `grep` 确认未实现（如 `mlockall`、`semctl`、`settimeofday`、`restart_syscall` 均无实现）。

## 3. 缺失 syscall 分类清单（73 项）

### 3.1 内存管理（11）

| syscall | 说明 |
| --- | --- |
| `mlockall` / `munlockall` | 锁定/解锁整个地址空间 |
| `migrate_pages` / `move_pages` | NUMA 页迁移 |
| `process_madvise` / `process_mrelease` | 跨进程内存建议/释放 |
| `remap_file_pages` | 文件页重映射（已废弃） |
| `map_shadow_stack` | CET 影子栈 |
| `set_mempolicy_home_node` | NUMA 策略 home node |
| `readahead` | 预读 |
| `userfaultfd` | 用户态缺页处理 |

### 3.2 System V 信号量（4）

| syscall | 说明 |
| --- | --- |
| `semget` / `semctl` / `semop` / `semtimedop` | System V 信号量族（消息队列 `msg*`、共享内存 `shm*` 已实现，唯独信号量缺失） |

### 3.3 密钥与安全（10）

| syscall | 说明 |
| --- | --- |
| `add_key` / `request_key` / `keyctl` | 内核密钥环 |
| `landlock_create_ruleset` / `landlock_add_rule` / `landlock_restrict_self` | Landlock LSM |
| `lsm_get_self_attr` / `lsm_list_modules` / `lsm_set_self_attr` | LSM 属性查询 |
| `security` | 旧安全钩子入口 |

### 3.4 IO 优先级与特权（7）

| syscall | 说明 |
| --- | --- |
| `ioprio_get` / `ioprio_set` | IO 调度优先级 |
| `ioperm` / `iopl` | x86 端口 IO 特权 |
| `modify_ldt` / `set_thread_area` / `get_thread_area` | x86 LDT / TLS 描述符 |

### 3.5 时间（4）

| syscall | 说明 |
| --- | --- |
| `adjtimex` / `clock_adjtime` | 时钟校准 |
| `settimeofday` | 设置系统时间（`gettimeofday` 已实现） |
| `futimesat` | 旧版文件时间设置（`utimensat` 已实现） |

### 3.6 模块、内核与杂项（37）

| syscall | 说明 |
| --- | --- |
| `create_module` / `query_module` / `get_kernel_syms` | 旧模块接口（已废弃） |
| `kexec_load` / `kexec_file_load` | kexec |
| `nfsservctl` | NFS 服务控制（已废弃） |
| `_sysctl` / `sysfs` | 旧 sysctl / sysfs 入口（已废弃） |
| `acct` | 进程记账 |
| `quotactl` / `quotactl_fd` | 磁盘配额 |
| `swapoff` / `swapon` | 交换分区 |
| `vhangup` | 挂断终端 |
| `ustat` | 文件系统统计（已废弃） |
| `uselib` | 加载共享库（已废弃） |
| `lookup_dcookie` | dcookie 查询 |
| `restart_syscall` | 重启系统调用（内核内部使用） |
| `kcmp` | 进程资源比较 |
| `pkey_alloc` / `pkey_free` / `pkey_mprotect` | 内存保护键 |
| `fanotify_mark` | fanotify 标记（`fanotify_init` 返回 `Unsupported`，整体未实现） |
| `timer_getoverrun` | POSIX 定时器溢出计数（`timer_create` 等已实现） |
| `tee` / `vmsplice` | 管道零拷贝 |
| `futex_waitv` | 多 futex 等待 |
| `statmount` / `listmount` | 新挂载信息接口 |
| `afs_syscall` / `tuxcall` / `vserver` / `getpmsg` / `putpmsg` | 历史/未使用入口 |
| `epoll_ctl_old` / `epoll_wait_old` | 旧 epoll 入口（已废弃） |

## 4. 关键结论

1. **核心 POSIX 覆盖良好**：文件 IO、进程/线程、信号、套接字、epoll、futex、共享内存、消息队列、AIO、io_uring、xattr、mount 系列均已实现，足以支撑 Alpine 上的绝大多数用户态程序（busybox、python、node、gcc、java 等）。
2. **主要缺口集中在**：
   - **System V 信号量**（`sem*`）—— 部分依赖 SysV 信号量的老程序会失败；
   - **密钥环 / Landlock / LSM** —— 安全相关高级特性；
   - **NUMA / 内存策略**（`migrate_pages`、`move_pages`、`mlockall` 等）—— 服务器类负载；
   - **x86 特权指令**（`ioperm`、`iopl`、`modify_ldt`）—— 少数底层程序；
   - **大量已废弃/历史入口**（`_sysctl`、`uselib`、`nfsservctl`、`epoll_*_old` 等）—— 实际影响很小。
3. **命名差异不是缺失**：`futex`、`getdents64`、`signalfd4`、`uname`、`umount2` 等新入口已覆盖对应旧入口。

## 5. 复现命令

```bash
# StarryOS 已实现集合
grep -oP 'Sysno::\K[a-z0-9_]+(?=\s*=>)' \
  os/StarryOS/kernel/src/syscall/mod.rs | sort -u > /tmp/starry_syscalls.txt

# Linux x86_64 全集
grep -oP '#define __NR_\K[a-z0-9_]+' \
  /usr/include/x86_64-linux-gnu/asm/unistd_64.h | sort -u > /tmp/linux_x86_64.txt

# 真缺失（排除别名）
comm -23 /tmp/linux_x86_64.txt /tmp/starry_syscalls.txt \
  | grep -vE '^(futex_wait|futex_wake|futex_requeue|getdents|signalfd)$'
```

## 6. 其他架构说明

aarch64 / riscv64 / loongarch64 使用 `asm-generic/unistd.h`（355 个），与 x86_64 的差异主要是 x86 专有入口（`ioperm`、`iopl`、`modify_ldt`、`arch_prctl`、`set_thread_area` 等）。StarryOS 分发表中已用 `#[cfg(target_arch = "x86_64")]` 区分，非 x86 架构不涉及这些入口，因此非 x86 架构的实际覆盖率略高于 x86_64。

## 7. DeepSeekHarness 所需系统调用

> DeepSeekHarness 指在 StarryOS 上运行 DeepSeek TUI（`apps/starry/deepseek-tui`）所需的完整用户态运行环境。DeepSeek TUI 是 Rust 编写的 AI agent，依赖 tokio 异步运行时、TLS 网络栈、dbus 与文件系统操作。

### 7.1 关键 syscall 实现状态

以下为 DeepSeek TUI 运行路径上必须的 syscall，**全部已在 StarryOS 实现**：

| 功能域 | syscall | 状态 |
| --- | --- | --- |
| 异步 IO 多路复用（tokio） | `epoll_create1` `epoll_ctl` `epoll_pwait` | ✅ |
| 事件通知 | `eventfd2` | ✅ |
| 定时器 | `timerfd_create` `timerfd_settime` `timerfd_gettime` | ✅ |
| 网络（TLS/HTTP） | `socket` `connect` `sendto` `recvfrom` `getsockopt` `setsockopt` | ✅ |
| 文件控制 | `fcntl` `ioctl` | ✅ |
| 进程控制 | `prctl` `clone3` `execve` `wait4` | ✅ |
| 信号 | `rt_sigaction` `rt_sigprocmask` `sigaltstack` | ✅ |
| 随机数 | `getrandom` | ✅ |
| 同步 | `futex` | ✅ |
| 内存 | `mmap` `mprotect` `memfd_create` | ✅ |
| 文件系统 | `getdents64` `statx` `openat2` `faccessat2` | ✅ |
| pidfd | `pidfd_open` `pidfd_send_signal` | ✅ |

### 7.2 与缺失清单的交集

DeepSeek TUI 的常规运行路径**不依赖**第 3 节列出的 73 个缺失 syscall。需要注意的边界：

- **`prctl` 部分选项**：QEMU 配置的 `fail_regex` 中显式排除了 `sys_prctl: unsupported option 23`（`PR_SET_NO_NEW_PRIVS` 相关），说明该选项未实现但被容忍。
- **`fanotify`**：`fanotify_init` 返回 `Unsupported`，DeepSeek TUI 不使用。
- **System V 信号量 / 密钥环 / Landlock**：DeepSeek TUI 不使用，不影响运行。
- **`mlockall`**：部分 Rust 运行时可能尝试，但 tokio 默认不调用；若遇到可忽略。

### 7.3 结论

DeepSeekHarness 所需的 syscall 覆盖**完整**，StarryOS 现有实现足以支撑 DeepSeek TUI 的离线 smoke 测试与在线模型请求。环境准备（Docker 构建、rootfs 注入、API Key/代理）见 [deepseek-harness-environment.md](./deepseek-harness-environment.md)。
