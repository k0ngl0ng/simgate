# 架构说明

## 1. 目标与取舍

商用「随身 WiFi 通话网关」（如 AeroSIM 5G）的核心是两部分：

1. 设备侧有一个**常驻服务**，把基带（SIM）的短信、通话、语音 PCM 暴露成局域网 API；
2. 手机端是一个**客户端**（App / 网页），通过局域网或云端 Relay 访问这个 API。

它的壁垒在 1 里与芯片/固件强相关的部分（语音通路、厂商封包）。SIMGate 把这层拆成可替换的 **Modem 后端**：先用 `mock` 把整条链路跑通（协议、鉴权、中继、UI），再把与设备相关的 AT 后端接进来，任何能跑 OpenWrt + 有 AT 口的 4G/5G 模组都能复用上层。

## 2. 组件

```
simgated（设备进程）
├─ net/http mux               /api/v1/* + 内嵌 PWA（go:embed）
├─ internal/server            配对码、Bearer token、SSE 广播、音频会话表
├─ internal/modem
│   ├─ Modem 接口             Status/ListSMS/SendSMS/Dial/Answer/Hangup/OpenAudio/Events
│   ├─ at.go                  AT 串口（termios）+ 文本模式 SMS(UCS2) + CLCC 轮询
│   ├─ mock.go                内存模拟（演示/测试）
│   └─ audio_linux.go         arecord/aplay 子进程做 PCM 收发
├─ internal/relay.Client      （可选）外拨到 relay，AcceptStream → 本地 HTTP API
└─ mdns                       （可选）_simgate._tcp 广播，Port/TXT(id,version,backend)

simgaterelay（VPS 进程）
├─ TCP :7443                  设备控制连接：SIMGATE/1 握手 + Yamux server
├─ HTTP :8080
│   ├─ /healthz
│   └─ /d/<deviceID>/...      per-request OpenStream + HTTP/1.1 反向代理
└─ sync.Map<deviceID, *yamux.Session>
```

## 3. 关键流程

### 3.1 配对

1. 设备上运行 `simgated pair`（或首次无客户端时自动）→ 写 `pair.json`，6 位码 120 秒有效；
2. 客户端 `POST /api/v1/pair {code, name}`；
3. 服务端比对、生成 32 字节 token，只存 `sha256(token)` 到 `state.json`，删除 `pair.json`（一次性）；
4. 后续每个请求 `Authorization: Bearer <token>` → 查表。

状态文件 `state.json`：

```json
{"device_id":"bd17e4b9","clients":[{"id":"e587215d","name":"iPhone","token_hash":"...","created_at":"..."}]}
```

### 3.2 短信

- 发送：`SendSMS` → `AT+CMGS="<num>"` → 等 `> ` → 发送 UCS2 hex + `0x1A` → 等 `OK/+CMGS`；
- 接收：后台每 6 秒 `AT+CMGL="ALL"`，解析 `+CMGL:` 头 + 文本行，按 `dir|peer|text|ts` 去重后写入内存并推 `sms.new`。
- 所有 AT 交互经一个 `cmdMu` 串行化；收到 `ERROR/+CMS ERROR/+CME ERROR` 即提前返回。

### 3.3 通话

- 拨号：`ATD<num>;` → 返回 `dialing`；后台每 2 秒 `AT+CLCC` 刷新真实状态（1 → active 等），结束时推 `call.update(state="ended")`；
- 接听 `ATA`、挂断 `ATH`；
- 状态在 `internal/server.fanout()` 里监听，`ended` 时关闭并删除该 call 的音频会话。

### 3.4 语音 PCM

- 服务端按 `call` 懒创建 `AudioSession`（`modem.OpenAudio`）：
  - AT 后端：`arecord -D <in> -f S16_LE -r 8000 -c 1 -t raw` 取基带语音，`aplay -D <out> ...` 送回基带；
  - Mock 后端：生成 440 Hz 正弦，便于测试；
- `GET /api/v1/audio/out` 持续 flush 下发给客户端；`POST /api/v1/audio/in` 把请求 body 写进会话；
- 浏览器端（`app.js`）：WebAudio 采集（`getUserMedia`）→ 线性降采样到 8k → Int16 → POST；下行 `fetch().body.getReader()` → 重采样到 `AudioContext.sampleRate` → 环形缓冲 → `ScriptProcessorNode` 播放。**这是实验性实现**，延迟和回声消除依浏览器而异。

### 3.5 公网中继（reverse tunneling）

- 设备启动时若配置了 `-relay addr -relay-id id -relay-secret s`，`relay.Client` 外拨并发送 `SIMGATE/1 id s\n`；
- 之后双方跑 Yamux。**Relay 侧**每收到一个发往 `/d/<id>/...` 的 HTTP 请求，就 `OpenStream()`，在流上写一个 HTTP/1.1 请求并读响应；**设备侧** `AcceptStream()` 后把它 `net.Dial` 到 `127.0.0.1:<listenPort>`，双向 `io.Copy`；
- 因为一条 stream 承载一次完整的 HTTP 交换，**SSE、chunked 音频流、任意方法/头都透传**，不需要为每种流式协议单独实现；
- 反向代理使用 `httputil.ReverseProxy` + 自定义 `Transport`（`FlushInterval: -1` 保证低延迟刷新），并对 `/d/<id>` 无尾斜杠做 301 补 `/`，保证 PWA 相对路径正确。

### 3.6 发现

- `mdns.NewServer` 广播 `_simgate._tcp`，TXT: `id=..., version=..., backend=...`，供原生 App 自动发现局域网设备；
- 与 AeroSIM 的「自动发现 192.168.4.1 网关」思路相同，但用标准 Bonjour，不绑定某个 IP。

## 4. 并发与健壮性

- `atPort`: 单读者 goroutine 追加到缓冲区；`cmdMu` 串行化命令；`expect` 用轮询读取 + 超时，遇 `ERROR` 立即返回；
- `server.fanout`: 读 `modem.Events()` 轮询分发给所有 SSE 订阅者（每订阅者缓冲 32，满了丢弃以免阻塞）；
- relay 断线由 `Client.Run` 指数退避重连（1s→30s），`OnState` 回写 `/status.relay`；
- HTTP 服务器在 `SIGINT/SIGTERM` 时优雅关闭并关闭音频子进程。

## 5. 已知限制与改进点

| 项 | 说明 |
|---|---|
| AT 兼容性 | 依赖模块支持文本模式 + UCS2；部分模组 `AT+CLCC` 号码/状态格式有差异，需要实测微调正则 |
| 长短信 / emoji | 未做分条拼接；UCS2 下 emoji 是代理对，受 70 字符限制 |
| 音频 | 依赖固件暴露的 ALSA 语音通路；未做回声消除/抖动缓冲；单会话 |
| 多路通话 | `AT+CLCC` 可解析多条，但 UI 只展示优先级最高的一条 |
| 安全 | relay 控制连接与 HTTP 均为明文 TCP；生产必须前置 TLS 终结（Caddy/Nginx）或跑在 WireGuard/Tailscale 里 |
| 未实现 | ModemManager/ubus 后端、原生 iOS App、来电通知推送、录音 |
