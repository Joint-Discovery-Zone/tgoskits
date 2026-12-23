# verify-artifacts — StarryOS × DSH 端到端取证（integrate，2026-12-17）

镜像：rootfs-dsh-live.img + starryos.bin md5=f1a16a1a6c0cb4cbb3665bada957a073（ESP BOOTX64.EFI 同步一致）。
guest：node v24.22.3（/usr/bin/node，52,297,024 字节，PIE 基址 0x1000，r-xp 段 0x14a000-0x1fb3000 / 文件偏移 0x149000）。
DSH web：`nohup node /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js web --no-open --host 10.0.2.15 --port 3080`，hostfwd tcp::3080。

## 崩溃现象（确定性，2/2）

触发条件：`POST /api/session/prompt`（mode=queue，text 内容）→ 立即返回 `{"ok":true,"value":{"accepted":true}}`，
之后 **≤10 秒内 node 进程必崩**：`Illegal instruction (core dumped)`（SIGILL）。dsh.log 无 V8 fatal 信息（静默 SIGILL）。
guest 内未找到 core 文件（/root、/root/dsh1、/tmp 均无 core*）。

两次崩溃内核现场（完整见 crash-kernel-log.txt）：

| 项 | crash-1（kernel t=2365.929929） | crash-2（kernel t=3030.158916） |
|---|---|---|
| rip | 0x453a5aef | 0x453e5aef |
| fault_addr/cr2 | 0x4548ec40 (1162406976) | 0x454cec40 (1162669120) |
| rsp | 0x000003ffffff8360 | 0x000003ffffff8360（同） |
| rflags | 0x10206 | 0x10206（同） |
| rax | 0x21fff | 0x21fff（同） |
| rsi | 0x0 | 0x0（同） |
| rdx | 0x20000 | 0x20000（同） |
| rdi | 0x45467018 | 0x454a7018 |
| kind/vector | IllegalInstruction / vector 6 (#UD) | 同 |
| 崩溃前 6ms 的 mprotect | MPROTDBUG range=VA:0x45465000..VA:0x45467000 flags=MappingFlags(READ \| USER) leaves=2 | MPROTDBUG range=VA:0x454a5000..VA:0x454a7000 flags=MappingFlags(READ \| USER) leaves=2 |

模式：
1. 两次 rip 页内偏移完全相同（…aef），绝对地址差 0x40000 = 进程装载基址 ASLR 差 → **同一代码位置的确定性 #UD**。
2. rdi 恰为「崩溃前 6ms 刚被 mprotect 成 READ|USER 的 2 页区域末尾 +0x18」（0x45467000+0x18 / 0x454a7000+0x18）。
3. fault_addr = rip + 0xE9151（两次一致；x86 #UD 时 cr2 无标准意义，疑 StarryOS handler 填充规则，待查）。
4. 寄存器形态（rdi=dst、rsi=0、rdx=0x20000、rax=0x21fff）像 memset/零填充类例程。
5. **崩溃 RIP 不在 node 二进制 text 段内**（node 映射仅 0x14a000-0x1fb3000）→ 位于其它映射：V8 JIT 代码空间或 dlopen 的原生插件（候选 `node-addon-system-linux-x64`，agent 轮次启动才加载）。

## 已排除

- 非通用内存分配问题：裸 `node -e Buffer.alloc(4096/131072/2097152,7)` 全部正常。
- 非 commands/execute：`/help` → `{"ok":true}` 正常；空 args 返回正常 schema 错误。
- 非 session/list、session/page：正常。
- prompt 的 HTTP 接口链路本身正常（accepted:true ×2），崩溃发生在下游 agent 轮次启动路径。

## 待根因智能体验证的假设（fix-tlb / futex-dig）

- H1 stale 翻译/取指：mprotect(READ|USER, 2页) 后 6ms 即 #UD，rdi 指向该区域边缘 —— icache/TLB 发布路径的 bug 类。
- H2 AVX/XSAVE：CPUID 若宣传 AVX 而 CR4.OSXSAVE/XCR0.AVX 未真正启用，VEX 指令 #UD；但 zlib.deflate（fs T5）与 Buffer.alloc 均过，需解释选择性。
- H3 原生插件 node-addon-system-linux-x64 的非法指令（仅 agent 路径 dlopen/调用）。
- H4 V8 故意 ud2 trap（fatal 但无 stderr 输出，少见）。

## 复现

见 dsh-e2e-repro.sh（curl 全序列）与 api-protocol.md（RPC 线协议 + schema）。
串口 FIFO /tmp/serial_in 为单写者（integrate）；fix-tlb/futex-dig 的 guest 命令经 lead 转达。
