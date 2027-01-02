# DSH agent 轮次崩溃 maps 差异分析（补充，crash #3/#4）

采集方法：崩溃前起采样器 `(while [ $i -lt 90 ]; do cat /proc/$(pidof node)/maps >> /tmp/maps_run.txt; sleep 0.3; done) &`，与 idle 态 /tmp/maps_idle.txt（1558 行）做 `grep -avFf` 差分；maps_all=1573 行（sort -u）。

## crash #4（2026-12-17 20:06，DSH 第 4 实例，probe-15 同款 prompt）
kernel t=4592.428292: `user exception: ip=0x54767aef, fault_addr=0x54850c40, kind=IllegalInstruction, esr=0x0, ec=0x6, iss=0x0, cr2: 1418005568`
- 页内偏移 …aef **第 4/4 次一致**；fault_addr=rip+0xE9151 **第 4/4 次一致**（cr2 对 #UD 无意义，是上次缺页残留）。

## agent 轮次启动新建的映射（idle 没有）
1. **原生插件 dlopen**（崩溃现场新证据）：
   - `/tmp/node-addon-native-custom-loader-0/native-cache/node-addon-require-builtin-linux-x64-musl/0.1.10/linux-x64-musl/linux-x64-musl-napi-v9.node` → 0x40010000 起，r-xp 0x40019000-0x4002f000（88KB 代码体）
   - `/opt/dsh/node_modules/@deepseek-ai/node-addon-system-linux-x64/bin/musl/system.node` → 0x4959b000 起，r-xp 1 页
   - 注意 guest node 加载的是 **musl** 变体插件
2. `1f200000-3f1c0000 rwxp` 512MB 匿名 RWX（V8 代码/堆区）
3. 大量匿名 rw-p 堆增长（0x3f40xxxx-0x3ffaxxxx、0x54240000-0x542c0000）

## 核心结论
- **崩溃 rip（0x54767aef / 0x541a5aef / 0x453a5aef）不在任何时刻的 /proc/pid/maps 中**（含崩溃当轮全程采样），也不在 node 二进制 text（R E 仅 0x14a000-0x1fb3000）。
- 结合 #UD（ec=6，取指走到非法编码）与「mprotect READ|USER 2页 → 0.3~6ms 后执行到非法指令」×4 的序列：指向 **H1 陈旧翻译/取指取到错误页内容**（把数据/垃圾字节当代码执行 → 解码到非法指令），或至少是「新建映射后立即执行其内容」的竞态。rdi=被 mprotect 区域末尾+0x18 ×3 一致，很像 V8 代码发布（写→置只读→跳转执行）路径。
- 已排除：通用分配/AVX memset（裸 Buffer.alloc 正常）、网络/session 路径（commands/execute 正常）、core/NodeStackTrace 获取（V8 屏蔽 SIGILL）。

## 复现脚本
dsh-e2e-repro.sh（verify-artifacts/）内 step 1-8 即全套；prompt payload `{"type":"client-request","rpcId":"probe-N","method":"session/prompt","payload":{"args":{"request":{"requestId":"<uuid>","sessionId":"session-9373ced5-f68c-4db4-bc64-76260d1cffac","mode":"queue","content":[{"type":"text","text":"hi"}],"clientTimeZone":"Asia/Shanghai"}}}}` → accepted:true 后 ≤10s 崩，3/3（probe-15/16/17 共 4 次含独立验证轮）。
