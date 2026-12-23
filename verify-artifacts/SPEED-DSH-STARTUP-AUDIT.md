# DSH 启动序列静态审计（dsh-fs，task=dsh-startup-audit，tree=eef2e439d2f4c843，2026-12-19）

> 方法：宿主侧「rootfs node 复用」dry-run（**未占 guest、未跑 QEMU/内核构建**）。用 rootfs 的 musl node（`/tmp/rootfs-tree/usr/bin/node` v24.22.3，经 `/tmp/rootfs-tree/lib/ld-musl-x86_64.so.1 --library-path …` 加载）+ rootfs 的 /opt/dsh 整棵 node_modules + 复制的 guest 配置（`/tmp/dsh-audit-home/.dsh` = `/tmp/rootfs-tree/root/.dsh` 副本），跑 `bin.js web --no-open --host 127.0.0.1 --port 399x`，strace -f 全量系统调用记账。
> 原始数据（宿主 /tmp，供复核）：`/tmp/dsh-audit-strace2.log`（19.7MB，60s 窗口，-s 0）、`/tmp/dsh-audit-analyze2.sh`（分析脚本）、`/tmp/dsh-audit-run2.sh`（运行脚本）、`/tmp/dsh-audit-app2.out`。
> ⚠️ 宿主环境差异声明：host ICU 与 rootfs node 不匹配，15 个插件行 import 失败（`RangeError: Invalid language tag: en-us-u-ca-indian` / `Internal error. Icu error.`，命中 session-persistence-jsonl、otel、subagent、tool-agent-team、session-controller、schedule 等）——**guest 里这些行会正常激活、模块更多**。故下列文件量是 guest 的**下界**。

## 一、启动序列时间线（每步量级 + 证据）

| 步骤 | 内容 | 量级（宿主实测） | 证据 |
| --- | --- | --- | --- |
| T0 spawn | musl loader + node 52MB ELF + 依赖库 mmap | ~0.1s | strace2 开头 ELF 加载段（node mmap 52,498,432B 等） |
| T1 模块图加载 | `lib/bin.js`(1.2KB) → `profile-boot-QhDEDXsF.js`(14.4KB) → cordis Loader → 插件树（dsh-base 99 行 + dsh-web-app 99 行，行行 dynamic import） | **9,597 open / 11,213 read / 66.9MB / 7,018 个不同文件**，0–26s 持续满速（350–500 open/s、~3MB/s） | strace2 计数（`/tmp/dsh-audit-analyze2.sh` 输出） |
| T1a 解析探测 | Node 模块解析 statx 风暴（每开 1 文件约 6.7 次 statx） | **47,017 statx** | 同上 |
| T2 大文件批量读入 | web UI client 包、LLM 供应商目录、MCP client、native addon（见下表） | 前 20 文件合计 ~8.4MB | read 字节按文件归因表 |
| T3 插件激活 | typert-loader 初始扫描（"the initial scan IS the incremental path"，对 configured+loader entries 逐包 dynamic import TYPERT manifest；manifest 有 Map 缓存）；skill-filesystem 根目录枚举（全 rootfs 仅 6 个 SKILL.md，内容懒读）；各服务按 inject 依赖链激活 | 与 T1 重叠进行 | `dsh-typert-loader/src/index.ts` 激活段；`dsh-skill-filesystem/src/index.ts:12`（fs/promises 枚举） |
| T4 HTTP listen | `dsh-host-webserver/src/index.ts:621` `this.server.listen(this.config.port, this.config.host, …)`（webserver 服务激活的 ctx.effect 内） | **t0+23.7s**（strace 拖慢）；**t0+4.7s**（纯原生，实测 LISTEN−START=4.72s） | strace2 `bind/listen` 时间戳 1797672160.39 vs t0 1797672136.68；原生 run `/tmp/dsh-native-wall.txt` |
| T5 收尾审计 | `auditStartupEntries`（`dsh-app-boot/lib/index.js:5239`）打「N entries did not activate」警告；CLI 打 `dsh web: http://…?token=…` | listen 后 ~1–2s | `/tmp/dsh-audit-app2.out` |
| T6 稳态 | 0 open/read；**148 statx/s 恒定**（watchFile 轮询：skill-filesystem `watch: true` 默认） | 持续 | strace2 27–59s 每秒桶 |

**节奏结论**：整个 spawn→listen 就是一场「加载 ~7,000 个文件 / 67MB JS + 47K 次 statx + V8 编译」的单线程风暴——listen 发生在加载风暴的 ~90% 处（23.7s/26s），加载完才 ready。宿主原生 4.7s；guest 226.2s ⇒ **约 48× 放大**，与 net-route 归因（TCG + 内核 mm shootdown）一致：应用侧提供的是这个被放大的负载本身。

### boot 期读入的大文件（read 字节 Top，全部落在 0–26s 加载窗内，非请求触发——全程 0 connect/0 入站请求）

| 文件 | 字节 | 读次数 |
| --- | --- | --- |
| `@deepseek-ai/dsh-app-boot/package.json` | 1,172,016 | **915（同一文件！）** |
| `@deepseek-ai/dsh-api-remotes/lib/client.js` | 1,161,099 | 1 |
| `@deepseek-ai/dsh-tool-cordis/lib/types/api-catalog.js` | 842,103 | 1 |
| `@deepseek-ai/dsh-client-ui-conversation/lib/client.js` | 704,183 | 1 |
| `@deepseek-ai/dsh-client-ui-schedule/lib/client.js` | 550,340 | 1 |
| `@deepseek-ai/dsh-client-ui-chat/lib/client.js` | 509,182 | 1 |
| `@deepseek-ai/dsh-cordis-client-runner/lib/client.js` | 385,720 | 1 |
| `@deepseek-ai/dsh-client-ui-trajectory/lib/client.js` | 370,583 | 1 |
| `@deepseek-ai/dsh-client-ui-plugin-manager/lib/client.js` | 357,239 | 1 |
| `@earendil-works/pi-ai/dist/providers/data/openrouter.json` | 307,293 | 1 |
| `@modelcontextprotocol/client` 三个 dist | ~835K | 3 |
| `node-addon-require-builtin-linux-x64-musl` .node（×2 处，含 /tmp native-cache 提取） | ~600K | 4 |

## 二、三个嫌疑人定性

### 1. 沙箱后端 ——【排除】不是启动成本；是「首次受限命令」懒探测 + 缓存终局

- **「Sandbox backend unavailable」的确切来源**：`@deepseek-ai/dsh-sandbox/src/index.ts:141` `export const SANDBOX_UNAVAILABLE = 'SANDBOX_UNAVAILABLE'`；`:148` `class SandboxUnavailableError extends HarnessError`，消息：`sandbox mode "${mode}" is requested but no sandbox backend is usable on this host; refusing to run the command unconfined. Install bubblewrap or run a Landlock-enforcing kernel (Linux), …`。精确字符串 "Sandbox backend unavailable" 不在部署树里（全树 grep 仅命中我上一任务的 verify/README.md），是工具层对 `SANDBOX_UNAVAILABLE` 的转写。
- **探测时机：首次受限命令调用时，绝不在启动期**。`@deepseek-ai/dsh-sandbox-local/src/index.ts`：`private selectedRunner: SelectedRunner | 'unavailable' | undefined`（注释 "Cached chain verdict; undefined until the first confined wrap needs it"）；`selectRunner` 里 `this.selectedRunner ??= this.chainVerdict()`，chainVerdict = bwrap 探针 `spawnSync('bwrap', [...], {timeout: probeTimeoutMs(默认 5000), stdio:'ignore'})` + landlock 探针（`@deepseek-ai/node-addon-system/landlock-run`，同样 5s 超时），顺序链 Linux: bwrap→landlock。
- **失败语义：一次性缓存终局，无重试无退避**。`if (this.selectedRunner === 'unavailable') throw new SandboxUnavailableError(mode)` —— 首次探测失败后永远直接抛错（后续调用零成本也零恢复）。StarOS guest 上 bwrap 不存在（ENOENT 瞬败）+ landlock launcher 不可用 → 缓存 'unavailable' → 每个受限 bash 调用即报错；danger-full-access 不走 confinement 所以能跑——与症状完全吻合。
- 证据补充：strace 60s 窗口（覆盖完整启动）无 clone/无子进程、无 bwrap/exec 行为，时间线无 5s 停顿（若启动期探测会有 spawnSync 阻塞痕迹）。

### 2. 网络连通性 ——【排除】启动期零网络活动

- **整个 60s 窗口（含启动风暴+稳态）connect() = 0 次**，socket() 仅 1 次（监听套接字）。无 DNS、无模型端点 ping、无健康检查、无 telemetry 上报尝试。`xiaomi-token-plan-cn` 只是 LLM 供应商目录里的一条映射（`@deepseek-ai/dsh-llm-pi-ai/src/provider-data.generated.ts:48` `defaultBaseURL: 'https://token-plan-cn.xiaomimimo.com/v1'`），启动期不连。
- telemetry 配置佐证：dsh-base patch 行 `session-telemetry-otel`，`mode: !!js process.env.DSH_TELEMETRY_MODE || 'FEEDBACK_ONLY'`——FEEDBACK_ONLY =「仅在用户显式提交反馈时才上传会话」，启动期无导出；`DISABLED` 连 endpoint 都不读。`dsh-host-product-telemetry-otel` 的 15s timeout / 20s exportTimeout 只在真有导出时才可能烧时间，且导出是后台批处理、不挡 listen。
- 残余不确定性：宿主 run 里 otel 行因 ICU 假象没激活（见环境差异声明），其代码路径没被跑到；但 FEEDBACK_ONLY 语义 + 0 connect 足以定性。集成阶段如需铁证，guest 启动带 `DSH_TELEMETRY_MODE=DISABLED` 对比一次即可。

### 3. fs 调用 ——【定性】启动就是 fs 风暴，但走的是**同步主线程**路径；与 readFile 阻塞问题正交

- 启动窗 fs 清单：**9,597 open（open( 9,595 + openat 2，musl 走 legacy open）+ 11,213 read + 66.9MB + 47,017 statx**，集中在 0–26s。
- **线程归属：11,210/11,213 read 在主线程**（tid=111772）；仅 3 次 read 在其它 tid（libuv threadpool 线程，= async fs 路径）。open 全部主线程。⇒ 模块加载/包解析全部走同步读，**threadpool 在启动期近乎空转**。
- 推论（对应上次任务的 fs.promises.readFile 阻塞）：旧阻塞 bug 影响的是运行期 async fs（会话/文件读写走 threadpool），**不是启动慢的原因**；反向的关联是：启动期 68K 次 fs 系统调用每一个都直接暴露在 guest 慢速内核读/fault/shootdown 路径上，被 48× 放大。
- 与 net-route 1.3M 缺页对账：66.9MB 文件数据 ≈ 16.3K 个 4K 页，只占 1.3M 缺页的 **~1.2%**；缺页大头是 V8 堆/代码搅动（启动窗 mmap 35,493 / munmap 34,374，mprotect 57）与 JS 编译触页。即：**文件 IO 不是缺页主因，但 68K 次 fs 系统调用 + 67MB JS 编译 CPU 是 spawn→listen 被放大的主体**。
- 明确浪费：`dsh-app-boot/package.json` 被重复读 **915 次**（1.17MB）——typert-loader/解析器每轮 `require.resolve(pkg/package.json)` + `readFileSync` 不缓存（`dsh-typert-loader/src/index.ts` manifest 解析段）。

## 三、可优化清单（应用侧，收益从大到小；均可不进 guest 先做静态准备）

1. **listen 前装的东西太多 → 拆「listen 关键集」与「事后加载集」**。webserver 在 23.7s/26s（90% 处）才 bind，说明其依赖/先行行把大半个树拖在前面。把 session-controller、schedule、subagent/agent-team、MCP client、speech-to-text、各 ui-* client 包等改为 listen 后懒激活（cordis 按需插拔本来就支持）。预期 ready 时间砍半以上。
2. **web UI client 包启动期整包读入（ui-*/client.js 合计 ~4.7MB+）**：改为首请求时读取或构建期预算 hash/ETag（确认当前是否为注册期 hash 计算；若是，移到构建期）。在 guest 上这 4.7MB ≈ 数十秒级。
3. **typert-loader package.json 重复读 915 次**：manifest 解析加 per-path 缓存。改动点 `dsh-typert-loader/src/index.ts`。
4. **LLM 供应商目录懒加载**：`openrouter.json` 307KB + `provider-data.generated` 启动期全量读/解析 → 仅加载启用的 provider。
5. **MCP client dist（~835KB）懒加载**：guest 配置没有 MCP server，不该进启动路径。
6. **statx 风暴（47K 次）**：模块解析探测性 statx，依赖数/exports 靶点越多越贵——精简依赖（@aws-sdk/@babel/@swc 等大库如果只是个别功能用到，可裁剪或懒化）。
7. **稳态 148 statx/s（watchFile 轮询）**：非启动成本但恒定烧 CPU/系统调用；guest 单任务场景可把 skill-filesystem `watch` 关掉（配置 `watch: false`）或减小轮询集合。
8. 集成阶段度量补齐：guest 内 `node --cpu-prof` 跑一次同样的 web 启动，把 226s 拆成「JS 编译 CPU」vs「fs/fault 系统调用」两半，配合 net-route 的 A/B（新旧内核）交叉验证；另建议在 guest 实测一次 `DSH_TELEMETRY_MODE=DISABLED` 差值（预期 ≈0，闭环网络嫌疑）。

## 四、遗留与不确定性

- 宿主 ICU 假象：15 行 import 失败（名单见顶部声明），宿主文件量为 guest 下界；但对「三嫌疑人定性」结论无影响（失败行照样被加载到 import 阶段，且它们不是 listen 前置必需——宿主照样 listen 成功）。
- web UI client 包在启动期被读的确切动机（hash/ETag/injection）未逐行确认，已列入优化项 2 的集成确认点。
- 本审计全部为宿主静态/dry-run 证据；guest 侧 226.2s 的步级分解（哪一步占多少）无法在不占 guest 的约束下实测，留给集成阶段按优化项 8 执行。
- 数据位置：`/tmp/dsh-audit-strace{,2}.log`、`/tmp/dsh-audit-{run2,analyze2,native-run}.sh`、`/tmp/dsh-native-wall.txt`（宿主，可能被清理）。
