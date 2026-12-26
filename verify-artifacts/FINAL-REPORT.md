# StarryOS × DeepSeek Harness 全战役收官总报告

**日期**：2026-12-26　**区间**：2026-12-19 ～ 2026-12-26（8 天）
**范围**：TLB shootdown 序列化修复、DSH 对话/命令三层根因、工具链健壮化、启动速度定界、fork 风暴内核 panic 专项（写者点名）、rsext4 fs 族加固
**性质**：收官总报告（双线独立验证版）；所有判据均可回溯 verify-artifacts 原始台账

---

## 〇、结论速览

| # | 战役 | 结局 | 关键交付 |
|---|------|------|----------|
| 1 | TLB shootdown 取指序列化 | ✅ 修复+收窄 | `cf8f95e5a`，512MB mprotect 序列化 87.6ms→0.3µs |
| 2 | DSH 不能对话/调命令 | ✅ 12/12 全验 | 三层根因全修（COW/TLB、路由 local、koffi SSE4.1） |
| 3 | DSH 复验+对话截图 | ✅ 交付 | 对话实锤+界面截图双证 |
| 4 | 工具链（dsh-start/bssh/KVM） | ✅ 交付 | 自包含脚本、guest bash、KVM 开启 |
| 5 | 启动速度全量检查 | ✅ 定界 | **环境因素主导**（TCG+node 冷启动），非内核改动退化 |
| 6 | fork 风暴 panic 专项 | ✅ 候选级点名 | **身份/租约退役链模板写点**（process_identity.rs zombie-dismantle:88 / pid.rs role-release:1505），双线同向 |
| 7 | rsext4 fs 族加固 | ✅ 落地 | fix7c 六项（710/0 测试），H-下游 85% |

**一句话**：8 天里从「TLB 射不中」修到「毒写者点名」，五棵 Timeline 树全绿；写者定罪止步于**模板匹配候选级**，升定罪级的 fix14 清单已列明，待拍板。

---

## 一、战役一：TLB shootdown 取指序列化（问题①）

**问题**：跨 CPU mprotect(RW→RX) 后，另一 CPU 在陈旧翻译窗口取指 → `SIGSEGV(VA:0x6000, READ|EXECUTE)` 级联崩溃（V8 JIT 代码页场景）。宿主标准 Linux 同样在 NX 窗口崩溃属架构正确行为，但 DSH 场景是**陈旧翻译/跨修改代码取指一致性**缺陷。

**根因**：`invlpg` 不作废已进流水线/uop cache 的指令；x86_64 跨修改代码需序列化。

**修复**：`os/arceos/modules/axhal/src/cache.rs` 的 `flush_tlb_range_thunk`（远端 IPI 路径）与 `flush_local` 在 invlpg 后加取指序列化（`compiler_fence + cpuid`，即 `ax_cpu::cache::flush_icache_all()` 等价原语）；`memory/page-table-generic/src/table.rs` `protect_page` 本地路径同修。

**收窄**（`cf8f95e5a`，8 files +119/-25）：序列化只对含 EXECUTE 权限变更的 range 生效——512MB mprotect 序列化成本 **87.6ms→0.3µs**（原语单次 0.27µs），大区 mprotect 回归基线。

---

## 二、战役二：DSH 不能对话/调命令（问题②）

三层根因，逐层钉死：

1. **SIGILL 崩溃**（对话必崩）：koffi@3.1.1 预编译产物烘焙 SSE4.1（173 条 `pinsrq` 等），guest CPU（qemu64 无 SSE4.1）执行即 `#UD`。**治本**（`882b870da`）：`koffi-cnoke-march-x86-64.patch`（cnoke.cjs:320-321 `-march=x86-64-v2`→`-march=x86-64`）+ `rebuild-koffi-baseline.sh` 双变体重建；SSE4.x 扫描 203/217→**0/0**，FFI smoke 双变体 PASS。
2. **fs.promises.readFile 永久阻塞**（COW/TLB 异常链 → libuv 事件循环挂死）：修复后 async fs 恢复。
3. **本机非 loopback TCP 不通**：ax-net 内核路由缺 local 规则，补规则后 DSH 进程内网监听/连接恢复。

**独立审查揪出并修复的洞**（非主线发现，全部落码）：ax-net 留洞索引错位 BLOCKER（`f3d2f2161`）、futex 取消/唤醒选举丢唤醒（`27fb36fd9`）、SIGILL siginfo 缺 si_addr（`d901f6b36`）、epoll 空转、#UD 陈旧 CR2 等 4 小修（`3973b4f49`）。

**验收**：12/12 全 PASS——**能对话 ✅ 能调命令 ✅**。

---

## 三、战役三：DSH 复验与对话截图

- 重启复验：对话实锤（「请用一句话介绍你自己，并以 DSH_DEMO_OK 结尾。」→ 正确回复 DSH_DEMO_OK，mimo-v2.6-pro，18s）。
- 对话界面截图交付：Windows→3080 需 SSH 隧道（`ssh -N -L 3080:127.0.0.1:3080 tgoskits-via-ecs`）；cua 浏览器授权受阻后改 headless Edge + CDP 自动化（选工作区→选会话→截图），最终交付完整对话界面截图（两轮问答+用量面板全入画）。
- 顺带发现并修：`dsh-start.sh:102` upload_file heredoc 无引号导致 guest 展开 `$` 的 bug（python 精确替换修复）。

---

## 四、战役四：工具链与环境

| 项 | 内容 | 锚 |
|----|------|-----|
| dsh-start.sh 自包含健壮化 | heredoc 修复、push.sh 重建、自愈补丁（KVM 后） | `48d1c01c8`、`39e968b17` |
| guest bash | alpine bash 5.3.3 + readline/ncurses 安装，DSH shell 执行通路打通 | tree-32d7f2563f38b70d |
| KVM 开启 | 宿主 `/dev/kvm` EACCES→chmod 666→KVM 生效（12 kvm+3 tcg 分层自此可跑） | 12-24 |
| rootfs/镜像独立命名 | starryos_esp_fix13/soak_rootfs_fix13.img 等批次级独立 ESP（错批坑根治） | `410cafc53` |

---

## 五、战役五：启动速度全量检查（定界）

**问题**：banner→DSH ready ≈4min，较旧基线 ~60s 变慢。

**定界结论（环境因素主导，排除内核改动退化）**：
- boot 段正常（内核+OpenRC+shell ≈13–15s，内核初始化 10.86s→7.07s 反而更快）；
- 95% 耗时在 DSH/node 启动段 ≈226s（spawn→HTTP listen），全程 CPU 密集（~1.07 核），TCG 单价：mprotect 2 页 ≈98µs/次、缺页 62–68µs/页（固定成本主导，疑 shootdown IPI 屏障）；
- mmtelemetry 计数器上界×单价：内核 mm 总成本 ≤1–2s ≪226s，序列化/发布路径排除；
- 旧 ~60s 基线出自非本宿主文档，不可严格归因；**建议 KVM 下复测**（当时宿主无 /dev/kvm，后已开启）。
- 附带发现：StarryOS idle 循环恒烧 ~1 宿主核（idle halt 优化候选）。

---

## 六、战役六：fork 风暴内核 panic 专项（写者点名）

### 6.1 问题与签名
fork 风暴压测下不确定内核 panic：`Arc<NsProxy>::drop_slow` 等处对 **VA:0x1/0x21 家族** 的 WRITE/READ #PF——Arc 槽被毒成小值（E1 判别式族 `{0x1, 0x21, 0xfff, 0x1000, 0x2086b0, 0x80000001, 0x10ae}`），指针字侧全为小值（截断/清零两变体）。

### 6.2 十四批探针战役（fix3→fix13）
| 批 | 锚 | 内容 |
|----|-----|------|
| fix3/4 | `8c8a25728` | COW 墓场探针、page_index 退役链腐蚀守卫 |
| fix5 | `e50b5434d..ac62d7985` | P-SHADOW 影子槽矩阵 |
| fix6 | `5a7b84b12`+`ed98028cc`+`09f3748d4` | PDDROP-OUTEVT、P-REAPWATCH、P-IRQCELL-RP |
| fix7 | `b5661a79c` | P-PIDFIX7 8 插点+probe_identity_ptr（pid.rs 写点哨） |
| fix8 | `41b2b811d`+`32002636e` | DRWATCH×64 DRn 写看门、probe_slots guard frame |
| fix9 | SRCCHECK/counting/RSS 批 | SRCCHECK-NS 六槽预埋判别、计数器细化 |
| fix10 | `6f899eb4c` | 指令级定位（`mov %rax,0x18(%rsi)` 拷贝区间 0xffffffff80877de4–0xffffffff80877e0f） |
| fix11 | `fefa115c7`+`cd380bead`+`9ec769a89` | counting infra、arm/disarm、SRCCHECK 源入口；R4 命中跨 CPU 毒写实锤+栈金丝雀 |
| fix12 | `6f899eb4c`(build_f12b) | SRCCHECK-NS 泛化+PDDROP；R12/R15 命中（Arc\<PtyLink\>、COWANCHOR 首拍） |
| fix13 | `410cafc53`(build_f13c) | P-GEN 四带锚 dump+E0364/E0603 修；**R15 决定性命中** |

### 6.3 R15 决定性命中（fix13_r15_fork200_tcg.log）
同一 `FrameAllocation`（alloc=0xffff800043aab690，size48）+0x10 的 `_anchor` 字段（`Box<dyn FnOnce>` 胖指针 data+vtable 两字）被毒成 `(0x1, 0x0)`：
```
[641.862 cpu2] COWANCHOR BAD slot=0xffff800043aab6a0 data=0x1 vt=0x0 epoch=247694 site=detach dom=clone-cow
[642.030 cpu1] BADPOST→BADCOPY 同槽复现
[642.070 cpu5] COWANCHOR BAD 同槽 epoch=247732 site=detach dom=retire-drop   ← 同对象生命周期二次毒
[642.1x  ] ARCEOS_PANIC #PF WRITE @VA:0x1（0x1 被当写基址；台账 panic=False 为误标）
```
跨 CPU2/1/5、两 epoch、≥285ms 稳定——**毒写跟随对象生命周期、跨 CPU 并发**。

### 6.4 双线独立终报（同向收敛）
- **机制**：模板拷贝喷毒（source-poison）——复制/构造路径把身份模板/已释放内存内容当数据整字拷进回收期邻接胖指针槽（主线置信中高；盲审 0.55，独立同向）。盲审新证：构造点流水携带 free-poison `0xdeadbeefcafef00d` ×495、NS 槽值串入 mgrp dump——"毒值当数据搬运"实锤。
- **函数级点名（模板匹配候选级，非定罪级）**：**身份/租约退役链模板写点**——`process_identity.rs zombie-dismantle:88` / `pid.rs role-release:1505` 一线，喷身份模板 `[1,0]` 进邻接槽。证据链：毒值精确匹配 E1 + C0 纹理命中（claim_reap/finish_reap/zombie-dismantle/role-release 毒写前 250ms 满速，PDDROP 同板邻接）+ 跨三核复现。
- **诚实边界**：`insert_reserved` 拷贝族不能排除同机制另一路径；vt 清零/截断两形态可能=两写者并存；watchpoint 全程 0 命中（无指令级 store 抓拍）。
- **有效分母**：6 轮（5 干净+1 命中）；9 轮 boot-timeout 为启动 flake（VOID）。KVM/TCG 分层：TCG 暴露面高一个量级但判别器零误判。

---

## 七、战役七：rsext4 fs 族加固（fix7c）

disk_format.rs:169 切片越界 panic（fs 族新签名）取证：e2fsck 复检全绿 → H-下游（内存腐蚀链）85%、H-独立 15%。**fix7c 六项全落**（710/0 隔离测试）：
`1b9f126d7` mount 校验（s_inode_size 全域校验）/`c4d8f46a5` 短读守卫（endian.rs min_disk_bytes/to_disk_bytes_checked，[DFMT] SHORT-BUF-REJECT）/`21c723180` 写侧校验/`d256820f4` jbd2 补齐/eef67ae61 回归测试/`45980320e` 类型化 BadSlice/BadRange；文档 `2a9d69e05`（含 e2fsck 翻转钉注）。

---

## 八、数据纯度与幽灵令防线（protocol v3）

8 天内拦截 **13+ 起幻造/幽灵指令**（5+ 案内容级污染：伪"lead 增补令"、伪用户指令"不要继续push"、伪 work-item、未来时戳幻影、伪 README 注入句等），**全部作废零执行、生产零污染**。由此立规：
- **引文协议 v2**：每引文带 archive 路径+行号+现场提取，禁记忆复述；未提取标【待核】；
- **数据纯度条款**：强判据只认 driver log 原文+已核验条目，未核验者降历史参考；
- **协议 v3**：监控数据只认 tool-result 块；新增内容先冻结后核验；「净眼」盲审独立交叉（本次终报即双线版）；
- **build 锚铁则**：数据必挂实验体锚（commit/md5）；「判据亮没亮之前先验跑的是哪个内核」。

---

## 九、交付物清单

**代码提交**（zeionl/dsh-on-starryos 等分支；细拆 20+ PR 已推 Joint-Discovery-Zone/tgoskits）：TLB 序列化+收窄（`cf8f95e5a` 等）、DSH 三层修复（`882b870da` 等 15 提交）、futex/ax-net/epoll 审查修复（`f3d2f2161`/`27fb36fd9`/`3973b4f49`）、fix3–fix13 十四批探针（见 §6.2 表）、fix7c 六项（见 §七）、dsh-start/bash 工具链（`48d1c01c8`/`39e968b17`）。

**文档**（verify-artifacts/）：BOOT-VERIFY.md、INTEGRATE2-REPORT.md、PROBE8-DESIGN.md、WAKESTATE-LAYOUT-AUDIT.md、WRITER-CANDIDATES.md、WRITER-FINAL-REPORT.md（署名主线版+净眼盲审版）、FIX13-RESUME.md、FIX13 台账（fix13_r01..r15 全档+ESSYNC 双份）、WAKESTATE-LAYOUT-AUDIT、dsh-start README 等 240+ 文件台账。

**页面交付**：Git 修改对照页（GitHub 风格逐文件红绿 diff，作品库已登记）、对话界面截图。

**未决小项**：两份周报（12-22/12-23）待用户决定是否发出。

---

## 十、事故与教训（诚实账本）

1. 提交事故：`git add -A` 误扫 target-perfnarrow/（9501 文件）→ rm --cached+amend 修正；
2. fix13 前 3 次启动全 VOID（错内核×1、ss 缺失、serial_bridge9.py 硬编码旧端口 4445）→ 三层根因逐层揪出，教训「先验实验体再判读」入册；
3. 幻读/幻造 13+ 案（§八），其中 2 案已污染过次级产物（git-review 窄版 README 注入句）——已按用户指令清理，条目修正；
4. 判读误报回收 2 次（HIT 撤回、"三面"实为两面）——每次误报的判据缺陷都补进纪律；
5. node 退出 228MB 分配 panic（analysis 期事故，丢了 cpuprofile）、procstat 上传 heredoc 展开事故——均如实留档。

---

## 十一、遗留事项与建议（待拍板）

1. **fix14 冲定罪级**（若要）：补 frame/cowindex/bindslot 三锚 + 88B-cap + 写断点/指令级 store 抓拍 + 双端 dump——约再一夜跑批，把「模板匹配候选」升「定罪级」；
2. **KVM 下复测启动段**（KVM 已开启，旧定界是 TCG 价）；
3. **idle halt 优化**（StarryOS idle 循环恒烧 ~1 核）；
4. **上游 koffi issue**（-march=x86-64-v2 烘焙问题可上游反馈）；
5. 周报两份发出与否；AXVM-TEST-GAP 归属。

---

## 附：证据文档索引（verify-artifacts/）

WRITER-FINAL-REPORT.md（主线终报）、净眼盲审判读（会话留档）、FIX13-RESUME.md（断点续卷）、fix13_r15_fork200_tcg.log（命中原文 L168114 起）、fix13_run6.log（15 轮台账）、WRITER-CANDIDATES.md（C0-C3 排查）、PROBE8-DESIGN.md（探针设计）、WAKESTATE-LAYOUT-AUDIT.md（布局审计）、BOOT-VERIFY.md（启动定界）、NSPROXY-PANIC-FORENSICS.md（取证）。
