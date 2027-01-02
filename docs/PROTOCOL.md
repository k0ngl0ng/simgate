# SIMGate 协议说明（v1）

设备 API 以 `simgated` 的 HTTP 端口为根（默认 `:8080`）。经中继访问时前缀为 `/d/<deviceID>/`，路径与请求体完全相同。

## 1. 认证与配对

### 1.1 获取配对码（设备端本地）

```sh
simgated pair            # 写 /tmp/simgate-pair.json：{"code_hash":"<sha256 hex>","expires":<unix>}
```

码 6 位数字，默认 120 秒有效，一次使用后立即删除。**配对码文件只保存哈希**
（`sha256("simgate-pair/v1:" + code)`），不落盘明文；码本身只打印在生成它的终端上。

### 1.1.1 由已配对客户端生成配对码（v0.9.8+）

```
POST /api/v1/pair/code
Authorization: Bearer <token>
Content-Type: application/json

{"ttl_seconds": 600}        // 可选，缺省 600，范围 60–3600
→ 200 {"code":"042391","expires_at":1798869033,"expires_in":600}
```

与设备本地执行 `simgated pair` 等效：覆盖写入 `PairFile`（只存哈希），旧码立即失效；一次性，配对成功后删除。
8443 后台「设备 → 已配对客户端 → 生成配对码」按钮调用此接口，因此没有已配对客户端的新设备首次配对仍需命令行出码。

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
- `403` `{"error":"配对码不正确"}` — 码错误（计入失败次数）
- `429` `{"error":"配对尝试过于频繁，请稍后再试"}`，带 `Retry-After: <秒>` — 触发限速/锁定

限速规则（按来源 IP；经 relay 转发时取 `X-Forwarded-For`，仅当 TCP 对端是回环地址才信任）：
每 IP **5 次/分钟**、全局 **20 次/分钟**；同一 IP 连续 **10 次**码错误锁定 **5 分钟**，全局累计 **30 次**错误全局锁定 5 分钟；
配对成功清零失败计数。每次请求（包括窗口关闭时）都消耗配额，防止在线枚举 6 位码。

### 1.3 鉴权

除 `/api/v1/info`、`/api/v1/pair` 外，一律带：

```
Authorization: Bearer <token>
```

`EventSource`（SSE）与 `fetch` 流可用查询参数：`?token=<token>`。服务端只保存 token 的 SHA-256。

## 2. 资源

### GET /api/v1/info（无鉴权）

```json
{"product":"SIMGate","version":"0.9.9","device_id":"bd17e4b9","name":"F50","backend":"at","paired":true,
 "audio":true,"https":"8443",
 "features":{"hold":true,"sms_delete":true,"region":true,"audio_enc":true,"idempotency":true,"battery":true,"sms_card":true,"pair_code":true,"system_update":true}}
```

`features` 告知客户端可选能力：`hold`（通话保持/恢复）、`sms_delete`（删除模块侧短信）、`region`（离线归属地查询）、`audio_enc`（语音音频 v2 端到端加密帧，见 §4）、`idempotency`（`POST /sms` 与 `POST /call/dial` 支持 `request_id` 幂等，见下）、`battery`（`/status` 带 `battery`，并有 `/api/v1/battery`）、`sms_card`（`POST /api/v1/sms` 支持 `card` 指定卡一/卡二，v0.9.7+，E5 后端）、`pair_code`（`POST /api/v1/pair/code` 后台生成配对码，v0.9.8+）、`system_update`（`POST /api/v1/system/update` 签名自更新，v0.9.9+，仅在设备启用更新器时为 `true`）。

### GET /api/v1/status

```json
{
  "modem": {
    "backend":"at","present":true,"registered":true,"operator":"CHINA MOBILE",
    "signal":4,"number":"+86138...","model":"...","imei":"..."
  },
  "calls":[{"id":"at-1","number":"+8613800138000","dir":"in","state":"ringing","started_at":"..."}],
  "battery":{"present":true,"percent":82,"charging":false,"plugged":false,"status":"Discharging"},
  "device":{"id":"bd17e4b9","name":"F50","version":"0.1.0","backend":"at","uptime":141685},
  "relay":"connected",
  "pair_open":false
}
```

`signal` 为 0–5。`call.state` ∈ `dialing|alerting|ringing|active|held|ended`。
`relay` ∈ `disabled|connecting|connected|disconnected`。
`battery`（v0.9.7）读取 `/sys/class/power_supply`：`present=false` 表示无电池（插电设备）；
`percent` 0–100；`charging` 为 Charging/Full；`plugged` 表示 USB/AC 在线（即使因充电保护暂停充电）；`status` 为内核状态原文。

### GET /api/v1/battery → `{"battery":{...}}`

单独读取电量（字段同 `/status` 的 `battery`），用于只关心电量的轮询。

### GET /api/v1/sim（v0.9.7）→ `{"sim":{...}}`

```json
{"sim":{"active":0,"dual_sim":true,"operator":"中国移动",
  "slots":[{"card":0,"name":"SIM1","present":true,"active":true,"operator":"中国移动"},
           {"card":1,"name":"SIM2","present":true,"active":false}]}}
```

`active` 是当前数据/ModemManager 所在的卡（0=卡一，1=卡二）；`slots` 固定两张槽位，
`present` 表示插卡可用（E5 从 `e5-sms list` 的 `slots` 读取）。设备不支持时返回单槽默认值（`dual_sim:false`）。

### GET /api/v1/sms → `{"sms":[...]}`

```json
{"id":"at-3","dir":"in","peer":"+8613800138000","text":"验证码 123456",
 "ts":"2026-12-26T09:10:00+08:00","read":false,"status":""}
```

`dir` ∈ `in|out`；`out` 的 `status` ∈ `pending|sent|failed`。新到在前。
多卡设备（E5）每条记录带 `card`（0|1）与 `sim`（`SIM1`|`SIM2`），表示收发该条的卡，供界面标注。

### POST /api/v1/sms

```json
{"to":"10086","text":"余额","request_id":"5f0c2a1e-…","card":1}
```

返回 `{"sms": {...}}`。文本经 UCS2 编码（中文可用）；单条 ≤ 70 字符（AT 文本模式限制）。`request_id` 可选（见「幂等请求」）。
`card` 可选（v0.9.7，`features.sms_card=true`）：`0` 卡一 / `1` 卡二，仅指定这一条短信的发送卡，
**不切换数据卡**（E5 调用 `e5-sms send <号码> <文件> <card>`）；缺省用当前激活卡。无此能力的设备返回 `400`。
`request_id` 幂等哈希包含 `card`：同一 `request_id` 换卡发送会按载荷冲突返回 `409`。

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

### 幂等请求（`request_id`，v0.9.1）

`POST /api/v1/sms` 与 `POST /api/v1/call/dial` 的 JSON 可带 `request_id`：8–128 位字母、数字、`_.:-`（UUID 即可）。**同一次用户意图的重试沿用同一个 ID**；新意图换新 ID。

- 设备在调用基带**之前**把意图原子写入 `/etc/simgate/ops.json`（0600，按「客户端 + request_id」隔离），完成/不确定的结果保留：`done` 24 小时、`uncertain` 7 天，最多 512 条。
- 相同 ID、相同内容再次请求：
  - 已完成 → 重放原响应（`200`，响应头 `X-SIMGate-Replay: 1`，体内即原 `{"sms":…}` / `{"call":…}`），**不会再次下发 AT 命令**；
  - 仍在处理 → `202 {"status":"pending","request_id":"…"}`（带 `Retry-After: 1`），稍后同 ID 重试即可取结果；
  - 上次超时/设备重启导致不确定 → `504 {"code":"unconfirmed", …}`，**不会自动补发**，先核对再决定；
  - 同 ID 但内容不同 → `409 {"error":"request_id 已用于不同的请求内容","code":"request_id_conflict"}`。
- 明确失败（如号码无效、模块拒绝）：记录被清除，同 ID 重试会重新执行。
- 带 `request_id` 的请求与客户端连接解耦：手机连接中途断开时，设备侧命令仍会执行完并把结果写入记录，重试即可取回。
- 不带 `request_id`：行为与旧版一致，无去重。

### 通话

| 请求 | 说明 |
|---|---|
| `POST /api/v1/call/dial` `{"number":"10010","request_id":"…"}` | 返回 `{"call":{...}}`，状态 `dialing`；`request_id` 可选（幂等，同 `POST /sms`） |
| `POST /api/v1/call/answer` `{"id":"at-1"}` | 接听来电（`ATA`） |
| `POST /api/v1/call/hangup` `{"id":"at-1"}` | 挂断（`ATH`），同时关闭该通话的音频会话 |
| `POST /api/v1/call/dtmf` `{"id":"call-1","digit":"5"}` | 通话中按键音（IVR 菜单/客服电话）：`digit` 为 `0-9*#` 单个字符。e5 后端执行 `mmcli -o <call> --send-dtmf=<digit>`；通话未接通返回 `409`，已结束返回 `409 {"error":"通话已结束"}` |
| `POST /api/v1/call/hold` `{"id":"at-1"}` | 保持当前通话，状态变为 `held`。AT：`AT+CHLD=2`；E5：`mmcli -o <call> --hold`，不支持时回退 `mmcli -m any --command=AT+CHLD=2`。非 `active` 返回 `409` |
| `POST /api/v1/call/resume` `{"id":"at-1"}` | 恢复保持中的通话，状态回到 `active`。AT：`AT+CHLD=1`；E5：`--resume` / `AT+CHLD=1`。非 `held` 返回 `409` |
| `GET /api/v1/calls` | `{"calls":[...]}` 活动通话 |

### 客户端管理

- `GET /api/v1/clients` → `{"clients":[{"id","name","created_at"}]}`
- `DELETE /api/v1/clients/{id}` → `{"ok":true}`，该客户端的 token 立即失效

### 签名自更新（v0.9.9+）

```
POST /api/v1/system/update
Authorization: Bearer <token>
Content-Type: application/octet-stream

<SGUP1 更新包二进制>
→ 200 {"ok":true,"status":"restarting","version":"0.9.9","prev_version":"0.9.8","size":9830560,"sha256":"<hex>"}
```

请求体是单个 `SGUP1` 容器（不套 JSON/base64）：

```
偏移 0   6 字节    魔数 "SGUP1\n"
偏移 6   4 字节    清单 JSON 长度 N（大端 uint32，1..65536）
偏移 10  N 字节    清单 JSON（UTF-8，未知字段一律拒绝）
之后               二进制主体（长度必须等于清单 size，≤ 32 MiB）
```

清单字段：

```json
{"format":1,"key_id":"simgate-2027","version":"0.9.9","os":"linux","arch":"arm64",
 "size":9830560,"sha256":"<64 位小写 hex>","created_at":"2027-01-02T12:39:19Z","signature":"<base64>"}
```

签名：`signature` 是对以下 UTF-8 文本的 Ed25519 签名（公钥按 `key_id` 内嵌在设备端）：

```
simgate-update-v1\n<format>\n<key_id>\n<version>\n<os>\n<arch>\n<size>\n<sha256>\n<created_at>\n
```

设备校验顺序与拒绝条件（任何一项失败均返回 `400 {"error":"..."}`，设备文件不做任何修改）：

1. 容器魔数 / 清单长度 / 清单 JSON 结构（`format` 必须为 1，未知字段拒绝）；
2. 字段格式：`key_id`（`[A-Za-z0-9._-]{1,32}`）、`version`（`X.Y.Z` 可带 `-rc1` 等后缀）、`sha256`（64 位小写 hex）、`created_at`（RFC3339）；
3. `key_id` 必须在设备内嵌公钥表中，`signature` 必须通过 Ed25519 验签；
4. `os`/`arch` 必须等于设备（`linux`/`arm64`）；`size` 等于实际二进制长度；SHA-256 等于实际摘要；
5. `version` 不能等于当前运行版本（`409`）；另有更新正在进行时返回 `409`；
6. 设备有活动通话时拒绝（`409`，先挂断再更新）；
7. 新二进制写入目标同目录暂存并执行 `<暂存文件> version` 自检，输出版本必须等于清单 `version`，否则拒绝（`ErrStagedVerify`）。

通过后设备原子替换 `/usr/bin/simgated`、写入待确认标记并返回上述 200，约 0.5 秒后进程退出（由 procd 重新拉起新版本）。新版本启动后需在 20 秒内让 `/api/v1/info` 回报其版本才清除待确认标记；若启动失败/健康检查超时，每次启动计数，连续 3 次试用仍失败则自动用上一版本覆盖回滚（第 4 次启动执行回滚）。`simgated` 用 `-self-update=false` 可禁用该接口，`-update-target` 可改替换目标路径（默认 `/usr/bin/simgated`）。

### 诊断

`GET /api/v1/diag` → `{"now":"...","count":N,"lines":["HH:MM:SS.mmm …"],"audio":[{"call":"...","enc":true,"started_at":"...","out_frames":N,"out_bytes":N,"in_frames":N,"in_bytes":N,"dropped":N}]}`，返回最近 800 条内存日志与每个通话的音频帧计数（`out_*` 下行、`in_*` 上行、`dropped` 校验/解码失败帧数；保留最近 32 个通话）。日志：`call.update`/`sms.new` 事件、SSE 连接开关、`dial/answer/hangup/dtmf/hold/resume`、短信发送/删除结果与配对。空闲 `status` 轮询不再记录（仅通话进行中或基带报错时记一行），避免把 800 行环形缓冲刷满。用于排查「来电不响」：可判断设备是否发出 `ringing` 事件、App 是否还在轮询/保持 SSE。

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

## 4. 语音音频

- 格式：**PCM，8 kHz，单声道，S16LE（小端有符号 16 位）**，16000 字节/秒
- 下行（设备→客户端）：`GET /api/v1/audio/out?call=<callID>`，`application/octet-stream`，持续分块（chunked），随通话结束而结束
- 上行（客户端→设备）：`POST /api/v1/audio/in?call=<callID>`，body 流，可多次追加

### 4.1 加密帧（audio v2，`?enc=v2`）

`/api/v1/info` 的 `features.audio_enc` 为 `true` 时，客户端在两端 URL 加 `&enc=v2`，传输加密的帧流（v0.9.0 起 Web 控制台与 iOS build 32 默认启用）；省略 `enc` 仍为旧版裸 PCM（向后兼容旧 App，仅适合可信局域网/带 TLS 的隧道）。

- 密钥：`key = HKDF-SHA256(ikm = ASCII(hex(sha256(token))), salt = "simgate-audio/v2/" + deviceID, info = "out" | "in")`，32 字节 AES-256-GCM 密钥；`out` 用于设备→客户端，`in` 用于客户端→设备。设备端只保存 `token_hash`，无需额外持久化密钥。
- 帧格式（大端）：

| 偏移 | 长度 | 字段 |
|---|---|---|
| 0 | 1 | `type`（1 = PCM） |
| 1 | 4 | `seq`（uint32，从 1 递增，同一流内严格递增） |
| 5 | 4 | `ts`（uint32，Unix 毫秒截断） |
| 9 | 2 | `len`（uint16，负载字节数，2..1280，偶数） |
| 11 | 4 | `prefix`（每流随机 4 字节） |
| 15 | len | AES-256-GCM 密文（AAD = 前 15 字节头部） |
| 15+len | 16 | GCM tag |

- `nonce`（12 字节）= `prefix(4) || 0x00000000(4) || seq(4)`；`prefix` 每流随机，因此下行重连后 `seq` 可以从 1 重新开始而不重用 nonce。
- 上行每个 POST 可携带 1 个或多个完整帧；下行是连续帧流。接收方必须校验 `seq` 严格递增，认证/长度失败即拒绝（上行返回 `400` 并计入 `/diag.audio.dropped`，下行断开重连）。
- 实现：`internal/audioframe`（Go）、`internal/webui/static/audio_v2.js`（WebCrypto）、`ios/SIMGate/AudioFrame.swift`（CryptoKit）。三者共用测试向量：key=`DeriveKey("0123…cdef","58db19c4","out")`、`seq=1`、`ts=1000`、`prefix=11223344`、payload=`1000f0ff` → 帧 `0100000001000003e8000411223344fe244383e91385d80e689327c5dd5cca8262d307`（`go test ./internal/audioframe` 与 `node _dev/audio_v2_test.mjs` 均校验）。
- 无音频通路时返回 `501 {"error":"modem: voice audio not available"}`
- 建立时机（E5 后端）：外呼只在 `ringing-out`（App 侧 `alerting`，设备语音场景切到回铃音 Profile）与 `active` 才可打开 PCM，下行承载回铃音、彩铃、忙音等早期媒体，通话接通后同一会话继续使用；`dialing` 阶段无早期媒体且打开会在 Profile 切换时被杀，因此不在 `dialing` 期拉流（App 此时只预热引擎）。来电在 `active`（接通）后才打开，设备端本地铃声不会进入下行。未到可打开阶段时返回 `501`（`通话尚未接通` / `通话尚未稳定`），客户端保留引擎稍后重试。状态来源为 `/run/e5-voice-audio/status.json` 的 `active` 与 `calls[]`（`id`/`direction`/`state`）
- 不传 `enc=v2`（或老设备没有 `audio_enc`）时仍为裸 PCM：只在可信局域网或加密隧道中使用

## 5. 中继协议

### 5.1 设备 → 中继（控制连接）

设备主动 TCP 连接 relay 的控制端口（默认 `:7443`）。**默认启用 TLS**（v0.9.0 起）：relay 启动时在 `-tls-dir`（默认 `./relay-tls`）生成/加载自签证书 `relay-cert.pem` / `relay-key.pem`（ECDSA P-256，10 年），并在日志打印证书 DER 的 SHA-256 指纹；设备用 `-relay-fp <指纹>` 精确固定该证书（不依赖系统 CA），TLS 内首行握手：

```
SIMGATE/1 <deviceID> <secret>\n
```

随后在同一 TLS 连接上运行 [Yamux](https://github.com/hashicorp/yamux)（对称多路复用，整条隧道含 SSE 与音频均被 TLS 1.2/1.3 AES-GCM 保护）。relay 校验 `deviceID/secret`，拒绝不匹配的连接。设备未配 `-relay-fp` 或指纹不匹配时无法建立隧道；relay 可用 `-no-tls` 临时接受明文（仅兼容旧设备，不推荐）。

设备端启动示例：

```sh
simgated -modem e5 -listen 0.0.0.0:8080 -tls-addr :8443 \
  -relay relay.example.com:7443 -relay-id <deviceID> -relay-secret <secret> \
  -relay-fp <64位hex指纹>
```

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
