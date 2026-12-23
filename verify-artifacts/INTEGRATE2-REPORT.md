# INTEGRATE2 验证报告 — StarryOS (ArceOS 系) DSH 可用性重试

日期: 2026-12-18（Asia/Shanghai）· 执行: integrate（tree-ca5525a99abedcbb / task=integrate2）
前置任务: integrate（首建问题）+ maps 取证（MAPS-ANALYSIS.md）；根因线索: verify/README.md（koffi.node SSE4.x 指令）

## 结论摘要

| # | 验收项 | 判定 | 关键证据 |
|---|---|---|---|
| ① | QEMU/guest 现状排查 | DONE | 旧 QEMU PID 28926 `-cpu qemu64,+ssse3,+sse4.1,+sse4.2,+popcnt`；工作区 git clean，HEAD `882b870da`（无未提交改动，futex-dig/net-route 已入库） |
| ② | rootfs 重建（新 koffi）+ 重启 guest | **PASS** | 4 处 koffi.node 全部新 md5（见下）；`sudo mke2fs -F -t ext4 -b 4096 -d /tmp/rootfs-tree rootfs-dsh-live.img 4194304` + e2fsck（174238 files / 1260761 blocks）；debugfs dump 复检镜像内 md5 与树一致 |
| ③ | guest FFI smoke（koffi 纯 qemu64） | **PASS** | `KOFFI_GUEST_SMOKE_OK`（koffi.load + `int abs(int)` FFI 调用 + 回调路径），node v24.22.3 |
| ④ | DSH 端到端：能对话 ≥2 轮完整出话 + 能调命令 | **PASS** | 对话 R1/R2：`session/prompt` accepted → assistant/message 出话 `INTEGRATE2_R1_OK` / `INTEGRATE2_R2_OK`（各 1×10s 内，turn completed，模型 xiaomi-token-plan-cn/mimo-v2.6-pro）；命令：`commands/execute /help` → `{"ok":true}` HTTP 200 无挂起 |
| ⑤ | verify/dsh-fs-async-repro.js 全套 | **PASS** | 3 轮全部 `PASS=8 FAIL=0` + `NODE_FS_REPRO_OK`（T1–T6 全绿；T1 200 轮 Atomics.wait 无丢唤醒） |
| 附 | MPROTDBG 调试日志 | 正常 | 历史调试输出仍在（不必删） |

**最终判定（「能对话、能调命令」）：达成。** 对话与命令链路在 guest 内 DSH web 上均可实际出话/执行。

## 验证矩阵（明细）

| 用例 | 预期 | 实测 |
|---|---|---|
| guest FFI：`koffi.load('/lib/ld-musl-x86_64.so.1').func('int abs(int)')(-5)` | 返回 5，打印 KOFFI_GUEST_SMOKE_OK | ✅ PASS |
| 纯 `-cpu qemu64` 下进程存活（此前 4/4 SIGILL） | 无 SIGILL | ✅ 全程无崩溃（DSH 与 node 多轮存活） |
| DSH web HTTP `/` 带 token cookie | 200 | ✅ 200 |
| 对话 R1「请只回复一行文字：INTEGRATE2_R1_OK」 | assistant 出话 | ✅ `assistant/message` = `INTEGRATE2_R1_OK`，`turn/end reason=completed` |
| 对话 R2「INTEGRATE2_R2_OK」 | assistant 出话 | ✅ 同上 |
| `commands/execute /help` | ok:true | ✅ `{"ok":true}`，进程存活 |
| repro suite ×3（T1 Atomics.wait 200 轮、T2 worker postMessage、T3 fs.readFile、T4a/b stat/writeFile、T5 zlib async、T6 readFileSync） | 全绿 | ✅ 8/8 ×3 = NODE_FS_REPRO_OK |

## 能对话失败的根因链（此前 ❌ 的修复路径）

1. **koffi.node SSE4.x 指令**（203 条：pinsrq/pcmpistri/popcnt/crc32，含 0x65aef 页内偏移）→ 纯 qemu64 上 SIGILL（integrate 首建 4/4 崩溃）→ 换 dsh-fs 重建的无 SSE4.x 版 koffi（SSE4.x 扫描 0 命中）解决崩溃。**治本 = koffi 换版**（纯 qemu64 验证成立；无需为 SSE4/AVX 启用 CPUID 特性——futex-dig 的 AVX-512 CPUID/XCR0 bug 仍未修，CPU 保持纯 qemu64）。
2. **凭据缺失/无效**：prompt 真实到 LLM 后端但 `no API key for provider route "deepseek-official"` → 注入旧 `.credentials.yaml`（307B，14-Dec 13:09，含 DEEPSEEK_API_KEY sk-a****9567 无效、XIAOMI_TOKEN_PLAN_CN_API_KEY tp-c****twk8）→ 变 `Authentication Fails, Your api key: ****9567 is invalid (401)`。
3. **cordis.patch.yml 缺注册**（根因配置）：旧镜像 /root/.dsh/profiles/web/cordis.patch.yml（640B，14-Dec 13:09）含 `agent-default-model`（xiaomi-token-plan-cn/mimo-v2.6-pro）与 `llm-pi-ai` providers（xiaomi-token-plan-cn → XIAOMI_TOKEN_PLAN_CN_API_KEY）；新镜像只有树默认 217B 模板，未注册时 modelCatalog routableProviders 仅 deepseek-official。同步旧 patch+凭据进镜像并重启 DSH 后：modelCatalog default=xiaomi-token-plan-cn/mimo-v2.6-pro，routable=['deepseek-official','xiaomi-token-plan-cn'] → 对话出话成功。

## 构建/环境备忘

- 仓库: /workspace/tgoskits，分支 zeionl/dsh-on-starryos，HEAD `882b870da`；**git status 空**（构建前已记录；futex-dig/net-route 改动已入库，本次未动任何源码）
- 本次**仅重建 rootfs**（内核/ESP 未动，沿用上轮构建产物）。镜像 target/axbuild/rootfs/rootfs-dsh-live.img（16GiB，4194304×4K blocks；完整镜像 md5 未跑，耗时）；旧镜像备份 rootfs-dsh-live.pre-integrate2.img
- 新 koffi md5（镜像内 4 处，debugfs 复检一致）:
  - `opt/dsh/node_modules/@koromix/koffi-linux-x64/{musl_x64/koffi.node=16c05f2fbd07c12d3fbae8224d343a0a, linux_x64/koffi.node=05199f2b5c20de23a81529e575a50df3}`
  - `usr/local/lib/node_modules/@deepseek-ai/dsh/node_modules/@koromix/koffi-linux-x64/{同上}`
  - 原始备份 /tmp/koffi-backup/；重建树 /tmp/rootfs-tree
- 启动: /tmp/restart-pure-qemu64.sh（`-cpu qemu64` 纯模式；QEMU PID 50558；serial_bridge 用既有 /tmp/serial_bridge.py，单写者=integrate）；旧串口日志备份 /tmp/serial_out.pre-integrate2.log
- DSH web: `DSH_HOME=/root/.dsh node /opt/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js web --no-open --host 10.0.2.15 --port 3080`；token `IVSe6fhrKumMgKlNmPLPOz1guW5qQSoIpWbUa1IQX0w`（凭据派生）；hostfwd tcp::3080-10.0.2.15:3080，宿主可 curl 127.0.0.1:3080
- 测试会话: session-0570f583-614c-47fe-95e0-5b5cbbe71d2d（agentPreset standard，cwd /opt/dsh）
- repro 脚本: guest /tmp/dsh-fs-async-repro.js md5 `308cb18ebce8bca3b4105a3b1826d8dc`（与树内 verify/dsh-fs-async-repro.js 一致；传输方式=宿主 http.server + guest wget，因串口长行丢字符）

## 遗留问题与不确定性

- **api-protocol.md 记载的 R1 循环轮发现在此版本可行**：session/prompt + session/page 轮询可稳定出话；早期「无会话/丢消息」现象未复现（疑与 koffi 崩溃同源或与此前旧 API 用法有关）。
- 整体 rootfs 镜像 md5 未跑（16GiB）；如需可用 `md5sum target/axbuild/rootfs/rootfs-dsh-live.img`。
- guest 内偶见双 DSH 实例抢端口（boot 自启 + 手动起）；重启 DSH 前先 `pkill`/kill 干净，否则端口冲突 `Done(1)`。
- 串口 FIFO 传输仅适合小文件/短行；大文件走宿主 HTTP（10.0.2.2）拉取。
- TCG/无 KVM 未复测（当前 KVM 可用）；纯 qemu64 无 SSE4.x 下 koffi/FS 全绿已证。
