# SIMGate 协议说明（v1）

设备 API 以 `simgated` 的 HTTP 端口为根（默认 `:8080`）。经中继访问时前缀为 `/d/<deviceID>/`，路径与请求体完全相同。

## 1. 认证与配对

### 1.1 获取配对码（设备端本地）

```sh
simgated pair            # 写 /tmp/simgate-pair.json：{"code":"123456","expires":<unix>}
```

码 6 位数字，默认 120 秒有效，一次使用后立即删除。

### 1.2 配对

```
POST /api/v1/pair
Content-Type: application/json

{"code":"123456","name":"iPhone"}
```

成功 `200`：

```json
{
  "token": "<64 位 hex>",
  "device_id": "bd17e4b9",
  "name": "设备名称",
  "client": {"id":"e587215d","name":"iPhone","token_hash":"...","created_at":"..."}
}
```

失败：
- `403` `{"error":"配对未开启或已过期…"}` — 没有配对码 / 已过期 / 已用
- `403` `{"error":"配对码不正确"}`

### 1.3 鉴权

除 `/api/v1/info`、`/api/v1/pair` 外，一律带：

```
Authorization: Bearer <token>
```

`EventSource`（SSE）与 `fetch` 流可用查询参数：`?token=<token>`。服务端只保存 token 的 SHA-256。

## 2. 资源

### GET /api/v1/info（无鉴权）

```json
{"product":"SIMGate","version":"0.1.0","device_id":"bd17e4b9","name":"F50","backend":"at","paired":true,
 "audio":true,"https":"8443",
 "features":{"hold":true,"sms_delete":true,"region":true}}
```

`features` 告知客户端可选能力：`hold`（通话保持/恢复）、`sms_delete`（删除模块侧短信）、`region`（离线归属地查询）。

### GET /api/v1/status

```json
{
  "modem": {
    "backend":"at","present":true,"registered":true,"operator":"CHINA MOBILE",
    "signal":4,"number":"+86138...","model":"...","imei":"..."
  },
  "calls":[{"id":"at-1","number":"+8613800138000","dir":"in","state":"ringing","started_at":"..."}],
  "device":{"id":"bd17e4b9","name":"F50","version":"0.1.0","backend":"at","uptime":141685},
  "relay":"connected",
  "pair_open":false
}
```

`signal` 为 0–5。`call.state` ∈ `dialing|alerting|ringing|active|held|ended`。
`relay` ∈ `disabled|connecting|connected|disconnected`。

### GET /api/v1/sms → `{"sms":[...]}`

```json
{"id":"at-3","dir":"in","peer":"+8613800138000","text":"验证码 123456",
 "ts":"2026-12-26T09:10:00+08:00","read":false,"status":""}
```

`dir` ∈ `in|out`；`out` 的 `status` ∈ `pending|sent|failed`。新到在前。

### POST /api/v1/sms

```json
{"to":"10086","text":"余额"}
```

返回 `{"sms": {...}}`。文本经 UCS2 编码（中文可用）；单条 ≤ 70 字符（AT 文本模式限制）。

### DELETE /api/v1/sms/{id} → `{"ok":true}`

删除一条短信（同时删除模块内记录，AT 后端 `AT+CMGD=<idx>`；E5 调用 `e5-sms delete <id>`，固件不支持时返回 `502` 并带出服务回复）。不存在返回 `404`。

### GET /api/v1/region?number=+8613800138000 → `{"number":"...","region":"北京市"}`

离线号码归属地（内置 libphonenumber + ls0f/phone 数据集，`internal/region/zh86.txt.gz`，约 25 万前缀）。未收录返回 `region:""`。支持本地号、`+86`/`86` 国际格式与 `0` 长途前缀。

### 超时「状态未确认」

`dial`、`POST /sms`、`DELETE /sms/{id}`、`call/hold`、`call/resume` 在基带命令超时（deadline/timeout）时返回：

```json
HTTP 504 {"error":"拨号结果未确认，请先查看通话状态，不要重复拨号","code":"unconfirmed"}
```

客户端应刷新状态确认结果，不要直接重发。

### 通话

| 请求 | 说明 |
|---|---|
| `POST /api/v1/call/dial` `{"number":"10010"}` | 返回 `{"call":{...}}`，状态 `dialing` |
| `POST /api/v1/call/answer` `{"id":"at-1"}` | 接听来电（`ATA`） |
| `POST /api/v1/call/hangup` `{"id":"at-1"}` | 挂断（`ATH`），同时关闭该通话的音频会话 |
| `POST /api/v1/call/dtmf` `{"id":"call-1","digit":"5"}` | 通话中按键音（IVR 菜单/客服电话）：`digit` 为 `0-9*#` 单个字符。e5 后端执行 `mmcli -o <call> --send-dtmf=<digit>`；通话未接通返回 `409`，已结束返回 `409 {"error":"通话已结束"}` |
| `POST /api/v1/call/hold` `{"id":"at-1"}` | 保持当前通话，状态变为 `held`。AT：`AT+CHLD=2`；E5：`mmcli -o <call> --hold`，不支持时回退 `mmcli -m any --command=AT+CHLD=2`。非 `active` 返回 `409` |
| `POST /api/v1/call/resume` `{"id":"at-1"}` | 恢复保持中的通话，状态回到 `active`。AT：`AT+CHLD=1`；E5：`--resume` / `AT+CHLD=1`。非 `held` 返回 `409` |
| `GET /api/v1/calls` | `{"calls":[...]}` 活动通话 |

### 客户端管理

- `GET /api/v1/clients` → `{"clients":[{"id","name","created_at"}]}`
- `DELETE /api/v1/clients/{id}` → `{"ok":true}`，该客户端的 token 立即失效

### 诊断

`GET /api/v1/diag` → `{"now":"...","count":N,"lines":["HH:MM:SS.mmm …"]}`，返回最近 800 条内存日志：`call.update`/`sms.new` 事件、SSE 连接开关、`dial/answer/hangup/dtmf/hold/resume`、短信发送/删除结果与配对。空闲 `status` 轮询不再记录（仅通话进行中或基带报错时记一行），避免把 800 行环形缓冲刷满。用于排查「来电不响」：可判断设备是否发出 `ringing` 事件、App 是否还在轮询/保持 SSE。

> 挂断/接听是幂等的：对已结束的通话调用 `hangup` 返回 `200 {"ok":true}`；`answer` 对已结束的通话返回 `502 {"error":"通话已结束"}`，对已接通通话返回成功。

## 3. 事件流（SSE）

```
GET /api/v1/events?token=<token>
Accept: text/event-stream
```

响应：

```
retry: 3000

event: call.update
data: {"type":"call.update","call":{"id":"at-1","state":"active",...}}

event: sms.new
data: {"type":"sms.new","sms":{...}}

event: status
data: {"type":"status","status":{...}}
```

客户端每 5 秒可再轮询一次 `/status` 作为兜底。服务端每 20 秒发一行 `: ping` 心跳。

## 4. 语音音频（实验性）

- 格式：**PCM，8 kHz，单声道，S16LE（小端有符号 16 位）**，16000 字节/秒
- 下行（设备→客户端）：`GET /api/v1/audio/out?call=<callID>`，`application/octet-stream`，持续分块（chunked），随通话结束而结束
- 上行（客户端→设备）：`POST /api/v1/audio/in?call=<callID>`，原始 body 流，可多次追加
- 无音频通路时返回 `501 {"error":"modem: voice audio not available"}`
- 建立时机（E5 后端）：外呼只在 `ringing-out`（App 侧 `alerting`，设备语音场景切到回铃音 Profile）与 `active` 才可打开 PCM，下行承载回铃音、彩铃、忙音等早期媒体，通话接通后同一会话继续使用；`dialing` 阶段无早期媒体且打开会在 Profile 切换时被杀，因此不在 `dialing` 期拉流（App 此时只预热引擎）。来电在 `active`（接通）后才打开，设备端本地铃声不会进入下行。未到可打开阶段时返回 `501`（`通话尚未接通` / `通话尚未稳定`），客户端保留引擎稍后重试。状态来源为 `/run/e5-voice-audio/status.json` 的 `active` 与 `calls[]`（`id`/`direction`/`state`）
- 裸 PCM 未加密：只在可信局域网或加密隧道中使用

## 5. 中继协议

### 5.1 设备 → 中继（控制连接）

设备主动 TCP 连接 relay 的控制端口（默认 `:7443`），首行握手：

```
SIMGATE/1 <deviceID> <secret>\n
```

随后在同一连接上运行 [Yamux](https://github.com/hashicorp/yamux)（对称多路复用）。relay 校验 `deviceID/secret`，拒绝不匹配的连接。

### 5.2 中继 → 设备（每请求一个 Yamux 流）

对每个到达的 HTTP 请求，relay 打开一个新 Yamux 流，在线内写入一个标准的 HTTP/1.1 请求（`Connection: close`），读取响应后转发；HTTP 语义（方法、头、流式 body、SSE、chunked）原样保留。

请求路径映射：

```
GET https://relay.example.com/d/<deviceID>/api/v1/status
      ──►  设备 /api/v1/status
```

### 5.3 鉴权

relay 只验证设备身份（`SIMGATE/1` 首行）；应用的用户鉴权仍由设备的 Bearer 机制完成（relay 不解析、不缓存 token）。relay 应按设备 ID 暴露可读的日志，但不得泄露 secret。

## 6. AT 后端使用的命令

| 功能 | 命令 |
|---|---|
| 探测/初始化 | `AT`、`ATE0`、`AT+CSCS="UCS2"`（失败回退）、`AT+CMGF=1`、`AT+CNMI=2,1,0,0,0` |
| 短信列举 | `AT+CMGL="ALL"`（每 6 秒轮询，按内容去重） |
| 发送短信 | `AT+CMGS="<num>"` → 等待 `>` → UCS2 hex + `\x1A` → 等待 `OK`/`+CMGS:` |
| 通话状态 | `AT+CLCC`（每 2 秒轮询） |
| 拨号 / 接听 / 挂断 | `ATD<num>;` / `ATA` / `ATH` |
| 通话保持 / 恢复 | `AT+CHLD=2` / `AT+CHLD=1` |
| 删除短信 | `AT+CMGD=<idx>`（`at-<idx>` 记录） |
| 状态 | `AT+CSQ`、`AT+CREG?`、`AT+COPS?`、`AT+CGMM`、`AT+CGSN` |

SCTS 时间戳按 GSM 格式 `yy/MM/dd,hh:mm:ss±zz` 解析，`zz` 为 15 分钟单位。
