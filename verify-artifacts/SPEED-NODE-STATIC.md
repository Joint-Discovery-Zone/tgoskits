# SPEED-NODE-STATIC：node 启动段 226s 静态剖析（net-route，2026-12-19）

> 口径：任务 tree-eef2e439d2f4c843 / tasks=node-profile 的「阶段①静态准备」。全部取证在宿主（Linux 远程主机）用
> remote_ssh_* 完成，**未跑内核构建、未启动 QEMU、未占串口**。宿主侧原生 node 基线实验（不与 fix-tlb 的 cargo/QEMU
> 争抢：纯用户态、单核、数秒级）跑在 /tmp/rootfs-tree/opt/dsh（rootfs 树解包副本）上。所有数字标注宿主原生（无 TCG）
> 或 guest 推算（TCG）。

## 一句话结论

**node 启动段的成本大头是「模块加载图爆炸」：zod 4.6.7 被物理复制 68 份（418MB），运行时按 68 份独立实例加载，
zod 一家就贡献 4,657/5,456 = 85.8% 的模块加载**；宿主原生 4.1s 启动里 ESM 解析+编译+stat 探测占绝对主体
（非 V8 JIT、非 mprotect 风暴）。折算 TCG（≈43×CPU 放大）后该段 ≈140–190s，与 226s 同量级；
其余缺口在内核 mm 路径（每缺页全 CPU shootdown，见 DSH-SLOW-START-ROOTCAUSE.md）。

## 1. 启动入口链（plugin 图）

- 启动命令（dsh-start.sh:358）：`NODE_OPTIONS="--cpu-prof --cpu-prof-dir=/root/prof" node /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js web --no-open --host 10.0.2.15 --port 3080`（无任何 V8 内存参数）。
- 入口链：`dsh/lib/bin.js`（EsmTSs CLI）→ `bin-CwxESKe-.js` runCli → `dsh-app-boot/lib/index.js`
  （auditStartupEntries，profile-boot-QhDEDXsF.js 的 prepareProfile/initializeProfileFromDefault/runProfile）→
  `dsh-cordis-host-runner` → `cordis-plugin-loader`（28,635B，`import(name, ctx.baseUrl)` 运行时动态 import 每个插件）。
- plugin 图（dsh-base+web-app+presets cordis.patch.yml）：**206 个 @deepseek-ai 插件包**，全部物理存在；
  HOST 侧 ≈143 包 / 610 文件 / 14.3MB lib JS，CLIENT 侧 ≈63 包 / 146 文件 / 18.5MB。
- node_modules 总量：**1.3GB / 94,651 文件；JS 源 15,864 文件 / 179MB**。DSH 版本 0.2.2-rc.5；guest node v24.22.3（apk），
  宿主基线用 node v24.11.1。

## 2. 运行时模块加载普查（宿主原生实测，--import ESM loader hooks）

在 /tmp/rootfs-tree/opt/dsh 上带 `module.register` resolve/load 钩子跑 DSH web 到 HTTP 401（= webserver 已 listen）：

| 量 | 到 listen 时 | 全程（含 ready 后 lazy） |
| --- | --- | --- |
| LOAD 事件 | 3,595 | 5,456 |
| 唯一模块文件 | 3,565 | 5,426 |
| 模块字节 | 38.3MB | 55.0MB |
| 其中 zod | ≈3,000+ | **4,657（85.8%）** |

- **zod 放大机制**：`node_modules/` 下有 **68 个物理 zod 目录**（每个 8.2MB，合计 **418MB**，占 node_modules 1.02GB 的
  41%！）——每个 `@deepseek-ai/*` 插件包内嵌自己的 `node_modules/zod`（`dsh-agent/node_modules/zod` 等，实目录非软链）。
  zod 4.x 的 ESM 是 ~68 个小文件（v4/classic/*、v4/locales/*.js 全量 locale 也加载），于是
  **每份拷贝 × ~95 文件 = 4,657 次模块实例化**：每份都独立 parse/compile/注册，ESM 缓存按 URL 不合并。
- 加载波形（LOAD/500ms）：0–2s 缓升（337→633/500ms）；**2.0–2.5s 峰 1,519**（zod 1,463）；2.5–4.0s 平台；
  **4.0–4.5s 峰 1,279**（zod 1,278）——两个 zod 加载波分别对应 preset/插件注册与 plugin-manager 扫描阶段。
- 其余大头：`@earendil-works/pi-ai` 61、execa/got 等 HTTP 客户端链 ~55、@modelcontextprotocol/client。

## 3. 宿主原生启动基线（无 TCG）

- wall spawn→HTTP 401：**4.10s**；CPU：utime 4.28s + stime 1.01s = **5.29s**（≈1.29 核）；minflt **154,063**，majflt 0。
- cpuprofile（7.23s 采样含 ready 后 3s 空闲）自时间切片（0–4.2s 活跃段）：
  - 0.4–1.8s：**node-internal 70%+**（compileSourceTextModule 单函数 0.99s=13.7% 全profile自时间，ESM 编译）；
  - 1.8–4.0s：**zod 20–29% + dep-js**（zod schema 构造是真实 JS 执行）+ cordis 35%（3.6–4.0s 插件激活）；
  - **GC 仅 2.5%、(program) 0.9%**——V8 JIT/GC 不是启动主成本；idle 41.5% 全部是 ready 后的等待尾巴。
- 阶段占比（活跃 4.1s 内，主线程）：模块机器（node-internal+native syscall+GC）≈42%、dep JS 执行 ≈19%、
  cordis/app-boot/plugin-loader ≈13%。

## 4. syscall 事件普查（strace -c -f，%file,%memory,%process；注意 strace 拖慢到 14s，计数不受影响）

| syscall | calls | errors | 说明 |
| --- | --- | --- | --- |
| statx | **47,581** | 10,427 | ESM 解析路径探测（resolve 每个 specifier 试多个候选） |
| openat | 13,694 | 4,271 | 打开模块/package.json |
| readlink | 7,926 | **7,923** | **99.96% 失败**——realpath 探测纯浪费 |
| access | 5,334 | 3,711 | |
| mmap | 1,489 / munmap 1,455 / madvise 1,459 | | |
| **mprotect** | **624** | | **不是风暴！**（假设证伪） |
| brk | 223 | | |
| 合计 | 79,866 | 26,339 | |

**mprotect/mmap 风暴假设（任务描述）被证伪**：624 次 mprotect ×（mmbench 210µs/op-pair）≈0.13s、
1,455 对 mmap+unmap × 167µs ≈0.24s——即使 TCG 放大 10× 也仅 ~4s，不构成 226s 的主项。
真正放大项是 **8 万次文件探测 syscall**（TCG 下每次 syscall 入口/出口放大）+ **模块编译 CPU** + **内核 mm 每事件 shootdown**。

## 5. TCG 单价折算（模块加载字节 × TCG 单价）

- 总放大系数（同 workload）：guest 226s / 宿主 5.29s CPU ≈ **43×**（CPU 口径）；226/4.10 ≈ 55×（wall 口径）。
  与 fix-tlb 采样 vCPU ≈1.07 核 × 226s = 242 CPU-秒、宿主 5.29 CPU-秒 一致（242/5.29 ≈ 46×）。
- 模块加载段（宿主 ≈2.5–3.0s CPU：ESM 编译 0.99s + resolve/stat 机器 ~1.5s）→ **guest ≈110–140s**。
- 内核 mm 段：guest 窗口 vmstat pgfault ≈1.3M × mmbench 66µs/fault ≈ **86s**（但 1.3M 含轮询 curl/bash，
  宿主 node 自身 minflt 仅 154k → 若 guest node 也只有 ~154k 则此项 ≈10s；**分歧点，待阶段②用
  /proc/PID/stat minflt 分进程定案**）。
- 段合计 ≈120–190s + TCG syscall 放大，与 226s 量级吻合；**即「模块图爆炸」+「TCG 放大」+「mm 路径每事件 shootdown」
  三者叠加，无单一大项**。

## 6. 阶段②（串口实测窗口）分段计时与统计口径设计

**目标分段**（spawn→HTTP listen 226s 内）：
S1 node V8 init+bin.js 入口 → S2 插件依赖解析+模块加载（两个 zod 波 2.0–2.5s/4.0–4.5s 对应点）→
S3 插件 activate/cordis → S4 webserver listen → S5（若算）listen→token。

**埋点（零内核改动，全部用户态）**：
1. `NODE_OPTIONS="--import file:///tmp/count-modules.mjs --cpu-prof --cpu-prof-dir=/root/prof"`：
   LOAD 钩子给 /tmp/dsh_modules.log 每模块毫秒时间戳（已宿主验证可行）→ S2 直接可测；
2. cpuprofile：**退出必须 kill -INT**（SIGKILL 会丢 profile——上轮教训），profile 先落盘再取；
3. `/proc/PID/stat` 每 0.2s 采样（dsh-start.sh:358 已有，**修 utime/stime 字段解析**）：
   minflt(字段10)/majflt(12)/utime(14)/stime(15) 差分 → 每段 CPU vs 等待判定 + 分段缺页数；
4. vmstat 2s 采样（已有）对账 pgfault 总量；
5. 时间戳：t_start(已有) + LOAD 首/末 + /tmp/t_ready(已有) + curl token（S5）。
**判定规则**：段内 Δutime+stime ≈ Δwall → CPU 密集；Δwall≫ΔCPU 且 minflt 平 → 等待/阻塞；
minflt 随 wall 线涨 → mm 路径主导。

**对账表模板**（实测后填）：
| 段 | Δwall | Δutime+stime | Δminflt | 模块数/字节 | CPU密集? | 折算内核mm成本(minflt×66µs) |

## 7. 修复建议（按预期收益排序，均用户态/构建期）

1. **zod 去重**（最大头）：node_modules 物理 68 份 zod→1 份（pnpm/overrides/符号链接即可），模块加载 -85%、
   磁盘 -418MB；或把 zod 换成 bundle 进单一 chunk。预期启动模块段 -70%+。
2. **ESM 解析探测削减**：8 万次 statx/readlink（99.96% readlink 白失败）——bundle 依赖（esbuild 单文件）或
   生产环境用 `--experimental-require-module`/预打包，消掉解析风暴。
3. 内核侧（fix-tlb 已立项）：新映射免 shootdown + icache 按可执行性门控（见 DSH-SLOW-START-ROOTCAUSE.md）。
4. guest 侧复测口径统一 t_start→t_ready；kill -INT 保 cpuprofile。

## 待集成验证清单（阶段②，等串口窗口）

1. 带 LOAD 钩子 + cpu-prof 的 guest 启动一次，取分段表（§6 模板）；
2. /proc/PID/stat 分进程 minflt 定案 §5 的 1.3M vs 154k 分歧；
3. zod 去重 A/B：改 rootfs 布局前后各 3 次取中位数（需 rootfs 重建或 guest 内改 /opt/dsh/node_modules）；
4. mmtelemetry 低阈值跑一轮（fix-tlb 侧）对账内核 mm 成本。

## 勘误（2026-12-19，lead 代记；net-route 收工前未落盘）
§6「修 poll.sh utime/stime 字段偏移（${12}/${13}→${14}/${15}）」建议**作废**。三方对账结论：
1. 字段数字本身正确：`cut -d')' -f2` + `set -- $ST` 后 $1=state(字段3)，故 ${8}=minflt(10)、${10}=majflt(12)、${12}=utime(14)、${13}=stime(15) 一一对齐（integrate 逐字段核算 + net-route 复核收回原建议）；
2. 真 bug 是 POSIX sh `$10` 不带花括号展开为 `$1`+字面量 '0'（futex-dig 实证：majflt=R0、utime=R2 的 'R' 即 state 字符；详见 SPEED-MEASURE-ANALYSIS.md §①），已改花括号修复，自检对账全绿（utime+stime=02:39:45 == ps TIME+）；
3. 最终态 = 花括号 + 原数字序号，不改数字。
