# DSH web typert RPC 线协议（从客户端 bundle 逆向 + 实测确认）

纯 HTTP，非 WebSocket。信道 `/api`，端点 `<namespace>/<method>`：

```
POST /api/<namespace>/<method>
Content-Type: application/json
Cookie: dsh-auth-<sessionId>=v1....
body: {"type":"client-request","rpcId":"<uuid>","method":"<namespace>/<method>","payload":{"args":{...}}}

resp: {"type":"server-response","rpcId":"<same>","result":{"ok":true,"value":...}}
      {"type":"server-response","rpcId":"<same>","result":{"ok":false,"error":{"code","message","details"}}}
```

（二进制响应变体 Content-Type multipart/form-data，正常调用不触发。WS 仅 /api/remote.mux 事件流，可忽略。）

## 认证

`GET /?token=<token>` → 303 + Set-Cookie `dsh-auth-*=v1.<base64>; HttpOnly; SameSite=Strict`，后续带 Cookie。
token 在 guest /tmp/dsh.log（`dsh web: http://10.0.2.15:3080/?token=...`），每次启动重新生成。

## 各方法 args schema（实测/源码确认）

- `session/list`   : `{"_request":{}}`
- `session/page`   : `{"request":{"address":{"kind":"session","sessionId":"session-..."},"maxMessages":20}}`
- `session/prompt` : `{"request":{"requestId":"<uuid>","sessionId":"session-...","mode":"queue"|"steer","content":[{"type":"text","text":"..."}],"clientTimeZone":"Asia/Shanghai"}}`
  → 返回 `{"ok":true,"value":{"accepted":true}}`（仅表示入队被受理）。
  content parts: `{type:'text',text}` | `{type:'image',mediaType,data,name?}` | `{type:'file',receiptId}`。
  空 content = 续跑可恢复的空闲失败会话。
- `commands/execute`: `{"agentId":"session-...","line":"/help","submittedAttachments":[]}` → `{"ok":true}`。
  （client 侧调用形如 remote.commands.execute(sessionId, line, [])。）
- 其它已知端点：session/{create,selectModel,modelCatalog,rename,fork,attachment,search,updateQueue,projections,control,follow}、subagents/{prompt,interruptByUser}。
- 字段校验错误形如 `gateway/arguments-invalid: args fields do not match the descriptor: missing "..."` / `unexpected "..."`，
  未知嵌套形状报 `gateway/input-invalid: wire field "..." failed boundary validation`。
- 源码（镜像内 /opt/dsh/node_modules/@deepseek-ai/dsh-api-session-controller/src/{types.ts,index.ts}，可用宿主 debugfs 从 rootfs-dsh-live.img 抽取）中
  SessionPromptRequest 定义见 types.ts:324；SessionAddress union 见 types.ts:407。

## 事件（仅供观察，走 /api/remote.mux WS）

assistant/message、assistant/live-chunk、assistant/attempt、command/run、command/done、
api-session/{added,removed,status,activity,error}、session/title 等。
