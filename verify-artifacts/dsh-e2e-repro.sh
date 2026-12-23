#!/bin/sh
# DSH web 端到端复现脚本（宿主执行，经 hostfwd 127.0.0.1:3080 访问 guest）
# 用法: TOKEN=<token> sh dsh-e2e-repro.sh   （token 取自 guest /tmp/dsh.log）
set -u
BASE=http://127.0.0.1:3080
JAR=/tmp/dsh_cookies_e2e.txt
SID=session-9373ced5-f68c-4db4-bc64-76260d1cffac   # 按 session/list 实际值替换

echo "== 1. token 换 cookie（预期 303）=="
rm -f "$JAR"
curl -s -c "$JAR" -o /dev/null -w 'HTTP=%{http_code}\n' "$BASE/?token=${TOKEN:?need TOKEN env}"
echo "== 2. 带 cookie 访问 /（预期 200）=="
curl -s -b "$JAR" -c "$JAR" -o /dev/null -w 'HTTP=%{http_code}\n' "$BASE/"

rpc() { # rpc <method> <args-json>
  curl -s -b "$JAR" -H 'content-type: application/json' \
    -d "{\"type\":\"client-request\",\"rpcId\":\"$(date +%s%N)-$1\",\"method\":\"$1\",\"payload\":{\"args\":$2}}" \
    "$BASE/api/$1"
}

echo "== 3. session/list（预期 ok）=="
rpc session/list '{"_request":{}}' | head -c 300; echo

echo "== 4. commands/execute（能调命令；预期 {\"ok\":true}）=="
rpc commands/execute "{\"agentId\":\"$SID\",\"line\":\"/help\",\"submittedAttachments\":[]}"
echo

echo "== 5. session/page 读会话记录（预期 ok）=="
rpc session/page "{\"request\":{\"address\":{\"kind\":\"session\",\"sessionId\":\"$SID\"},\"maxMessages\":20}}" | head -c 400; echo

echo "== 6. session/prompt（能对话；accepted 后 ≤10s 内 DSH 必崩 SIGILL——本脚本的 bug 复现点）=="
rpc session/prompt "{\"request\":{\"requestId\":\"$(cat /proc/sys/kernel/random/uuid 2>/dev/null || date +%s)\",\"sessionId\":\"$SID\",\"mode\":\"queue\",\"content\":[{\"type\":\"text\",\"text\":\"hello, please reply with OK\"}],\"clientTimeZone\":\"Asia/Shanghai\"}}"
echo
echo "== 7. 观察存活（预期若干轮后 000 = 进程已崩）=="
i=0
while [ $i -lt 12 ]; do
  i=$((i+1))
  code=$(curl --max-time 3 -s -o /dev/null -w '%{http_code}' -b "$JAR" "$BASE/" || true)
  echo "t=$((i*10))s alive=$code"
  [ "$code" = "000" ] && { echo 'DSH DEAD (reproduced)'; break; }
  sleep 10
done
echo "== 8. guest 侧现场（串口）: grep -a 'user exception' /tmp/serial_out.log —— 预期看到 IllegalInstruction + register dump =="
