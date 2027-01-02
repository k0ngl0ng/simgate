# SIMGate

> 开源、免费、可自部署的「随身 5G 设备通话 / 短信网关」——把中兴 F50 / U30 Air 这类刷了 OpenWrt 的 5G 随身 WiFi（或任何带 AT 口的 4G/5G 模块）变成一个可以被手机网页 / App 远程收短信、打电话的网关。

SIMGate 是把商用方案（如 AeroSIM 5G 的「服务封包」）用公开协议重做一遍：**设备侧守护进程 + 可选公网中继 + 内嵌 PWA 控制台**。

```
            同一局域网（LAN）                           外网（可选，走中继）
 ┌────────────────────────────┐           ┌─────────────────────────────────────┐
 │  iPhone / Android / 电脑    │           │  iPhone / Android / 电脑             │
 │  浏览器 PWA / 原生 App      │           │  https://relay.example.com/d/<id>/  │
 └───────────┬────────────────┘           └──────────────────┬──────────────────┘
             │ http(s)  :8080                                │ HTTP(S) 反向代理
             ▼                                               ▼
 ┌────────────────────────────┐                  ┌─────────────────────────────────┐
 │ simgated（设备 OpenWrt）    │◀──Yamux/TCP ─────│ simgaterelay（VPS / 小主机）     │
 │  ├ HTTP API + SSE + PWA     │  设备主动外拨     │  /d/<deviceID>/ → 反向代理到设备 │
 │  ├ 协议：配对码 / Bearer    │                  │  设备密钥鉴权                    │
 │  └ modem 后端               │                  └─────────────────────────────────┘
 │      ├ AT（串口）           │
 │      └ Mock（开发/演示）    │
 └─────────────┬──────────────┘
               ▼
        基带：短信 / 通话 / PCM
```

## 特性

- **短信**：收件箱、发送（UCS2 中文），AT 文本模式（`AT+CMGL/CMGS`）
- **通话控制**：拨号、接听、挂断、来电/去电状态（`ATD/ATA/ATH/AT+CLCC`）
- **通话双向语音**：8 kHz 单声道 S16LE PCM，经 HTTP 流式双向传输，在手机浏览器里用听筒/麦克风；e5 后端实测可用（见下文）
- **手机来电铃声**：无 SIM 卡的手机只要开着页面（PWA），来电即振铃 + 振动 + 弹到通话页
- **来电 Web Push（设备端 0.9.4）**：`simgated` 自生成 VAPID 密钥（`/etc/simgate/webpush/`），用标准库实现 RFC 8030/8291/8292（aes128gcm + ES256 VAPID）直推浏览器推送服务；主屏 PWA（需 HTTPS 信任设备 CA）在页面未打开时也能弹出「来电 · 号码」系统通知，点通知会打开页面并切到电话页。API：`GET /api/v1/push/key`、`POST /api/v1/push/subscribe|unsubscribe|test`；「设备」页有「开启通知 / 发送测试 / 关闭通知」。不需要付费开发者账号，也不需要额外服务器
- **自带本地 HTTPS**：设备自动生成 ECDSA 本地 CA 与服务器证书，监听 `:8443`，iPhone 安装并信任证书后即可用麦克风，无需外网/VPS
- **配对与鉴权**：6 位配对码（120 秒有效、一次性）+ 每客户端独立 Bearer Token（只存 SHA-256）；PWA 配对带本地 `instance`（localStorage），同一 PWA 重新配对会顶替自己的旧记录，不再堆重复客户端（设备端 0.9.6）
- **局域网发现**：mDNS / Bonjour `_simgate._tcp`（可选）
- **纯局域网即可用**：手机连设备热点 → 打开 `http://<设备IP>:8080/` → 配对码登录；中继完全可选
- **公网中继**：设备主动外拨到 relay，NAT 后也能用；HTTP 语义完整透传（含 SSE、流式音频）
- **原生 iOS App（SwiftUI）**：仿系统「电话 / 信息」的界面，支持来电全屏响铃、双向语音、短信会话、最近通话与本地通知；源码见 [`ios/`](ios/README.md)（含 Xcode 工程与 GitHub Actions 未签名 IPA 构建流程）
- **内嵌 PWA**：单文件页面，手机浏览器/主屏可用；状态、短信、拨号、配对管理
- **零依赖后端**：Go 静态编译，OpenWrt（aarch64）直接运行

## 快速开始（本机演示，mock 调制解调器）

```sh
# 需要 Go 1.22+
go test ./...
go build -o bin/simgated ./cmd/simgated
go build -o bin/simgaterelay ./cmd/simgaterelay

# 终端 1：中继（可选）
./bin/simgaterelay -control 127.0.0.1:17443 -http 127.0.0.1:18081 -devices dev1:secret123

# 终端 2：设备（mock 模式）
./bin/simgated -listen 127.0.0.1:18080 -name "演示设备" -modem mock \
  -relay 127.0.0.1:17443 -relay-id dev1 -relay-secret secret123
```

浏览器打开 <http://127.0.0.1:18080/>（或经中继 <http://127.0.0.1:18081/d/dev1/>）。首次启动日志会打印 6 位配对码；输入配对码即可进入控制台。配对码过期后在设备上执行：

```sh
./bin/simgated pair            # 重新生成配对码（120 秒有效）
```

## 在 OpenWrt 设备上部署

```sh
# 交叉编译 aarch64 静态二进制
GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o simgated ./cmd/simgated

# 拷贝到设备（SCP / adb push / 路由后台都可以）
scp simgated root@192.168.1.1:/usr/bin/simgated
```

设备上：

```sh
chmod +x /usr/bin/simgated
# 先确认 AT 口：常见 /dev/ttyUSB2（Quectel）或厂商 tty
ls /dev/tty* | grep -iE 'usb|modem|sprd|ccci'

# 试用（前台）
simgated -listen :8080 -modem at -at /dev/ttyUSB2 -audio-in hw:0,0 -audio-out hw:0,0
```

长期运行用 procd 服务，见 [`deploy/simgated.init`](deploy/simgated.init) 与 [`docs/DEPLOY.md`](docs/DEPLOY.md)；e5 固件（畅行60）设备端怎么装、升级、回滚、换新机，见 [`docs/DEVICE-DEPLOY.md`](docs/DEVICE-DEPLOY.md) 与 `deploy/install-e5.sh`。设备上装过的所有服务（simgated + UFI-TOOLS 插件）的清单、固件更新/整机重刷会覆盖什么、怎么备份与恢复，见 [`docs/DEVICE-FLASH-RESTORE.md`](docs/DEVICE-FLASH-RESTORE.md)。**新机从 root 到刷 OpenWrt 再到 App 的完整流程**见 [`docs/FROM-ROOT-TO-SIMGATE.md`](docs/FROM-ROOT-TO-SIMGATE.md)（全部文件路径、下载链接与命令）。

### 原生 iOS App（SwiftUI，仿系统电话/信息）

`ios/` 目录是一个完整的 Xcode 工程（SwiftUI，iOS 16+）：

- 界面：底部「最近通话 / 拨号键盘 / 联系人 / 信息 / 设置」五个标签，iOS 风格通话全屏页（来电接听/拒绝、静音、免提、计时、DTMF 键盘）、气泡式短信会话、最近通话本地历史、系统联系人；未读短信 / 未接来电在 App 图标与标签上显示角标；
- 语音：`AVAudioEngine` + `.voiceChat`（回声消除），麦克风 8 kHz Int16 上行、下行转 Float 实时播放，自动在通话 `active` 后建立并重试；
- 证书：App 自动从 `http://<设备>:8080/ca.crt` 下载设备本地 CA 并在 `URLSession` 内固定，**无需在 iPhone 安装信任描述文件**；
- 后台：`UIBackgroundModes: audio + voip` + 静音循环保活，锁屏/后台也能收到 `call.update`；CallKit 系统全屏来电（失败/超时自动回退应用内铃声 + 重复通知，彻底杀进程后不行，无 Push 服务器）；新短信/未接来电用本地通知，未读计入 App 图标角标；静音模式下只振动不响铃；
- 安装：有 Mac 直接用 Xcode 跑（免费 Apple ID 7 天签名）；没有 Mac 用 GitHub Actions（`.github/workflows/ios.yml`，在 `xcode-27` 运行器用 Xcode 27.1 / iOS 27.1 SDK 构建，约 3 分钟；产物 `DTSDKName=iphoneos27.1`，iPhone Duo 内屏全屏显示）产出未签名 IPA，再用 Windows 上的 Sideloadly 侧载。仓库：<https://github.com/k0ngl0ng/simgate>，详见 [`ios/README.md`](ios/README.md)。

### 长行 60 / E5 厂商固件（`-modem e5`）

中兴长行 60 刷 e5root OpenWrt 后，基带由 **ModemManager** 独占（`/dev/wwan0at0`），
短信与通话已有厂商进程（`e5-sms`、`e5-sms-receive`、`e5-voice-native`）。`e5` 后端不复刻
AT 协议，而是直接驱动这些所有者进程，避免第二个读者把回复拆坏甚至让基带 PS 任务断言：

```sh
simgated -modem e5 -listen 0.0.0.0:8080 -state /etc/simgate -name "Changxing-60" -mdns=false
```

LYM-10K（同平台 E5 固件，`profile=lym10k`）也用 `-modem e5`，启动脚本见
[`deploy/simgated-e5-lym.init`](deploy/simgated-e5-lym.init)（`-name "LYM-10K"`）。
它没有 `aw87xxx_profile_switch_0` 功放控制：vendor CallAudio 走 codec 的 EAR_HPL/AO 输出，
所以桥接通话期间本机静音改为关闭 codec 输出混音门（`EAR_HPL Mixer DACHPL Switch`、
`EAR_AOL Mixer DACAOL Switch`、`AO Mixer AOL/AOR Switch` = off）并同样把
`VBC ADC2 DG Set` 置 0,0；板上是否带 aw87xxx 由 `amixer contents` 自动识别，两端共用一套代码。
（LYM-10K 的通话双向 PCM 待插卡真机验证。）

| 能力 | 走什么 | 说明 |
|---|---|---|
| 状态 | `mmcli -K -m any` | 注册/运营商/信号/本机号/IMEI/型号 |
| 短信列表/发送 | `/usr/libexec/e5-sms list / send` | 双卡收件箱与 E5SMS PDU 提交，自动分片；正文经临时文件传参 |
| 通话 | `mmcli --voice-create-call / --start / --accept / --hangup` | 状态优先读 `e5-voice-native` 的 `/run/e5-voice-audio/status.json` 快照推送 `call.update`（通话中 300ms / 空闲 2s；不派生 mmcli，避免与轮询抢锁），观察者不可用时回退 `mmcli -J` |
| 新短信通知 | 4s 轮询 `e5-sms list` 差异 | `sms.new` 事件（SSE） |
| 通话双向 PCM | `arecord -D hw:0,9` / `aplay -D hw:0,18`（8k mono S16LE，period 640 / buffer 1280） | 通话中 `e5-voice-native` 持有 hostless `hw:0,5`（AP 不可读写）；AP 可用的前端是下行采集 `hw:0,9`（`FE_ST_VOICE_C`）与上行播放 `hw:0,18`（`FE_ST_VOICE_PCM_P`）。开流入口即保存并静音设备麦克风（`VBC ADC2 DG Set`=0,0）；场景就绪、置 `S_VOICE_CAP_C SWITCH`/`S_VOICE_PCM_P SWITCH`=on 后，再把功放 `aw87xxx_profile_switch_0` 置 3（Off）——这机听筒/外放共用 AOL 功放（`/etc/e5/receiver-wiring`=aol），功放关掉设备就不出声，而 VBC 下行链路未动、`hw:0,9` 采集照常（实测 RMS 3–6k）。**不要**用厂商自己的下行静音（`VBC DAC1 DSP MDG Set`=1,1024 或 `VBC_DL_MUTE`=1：二者在采集抽头之前，会把手机侧下行也变成全零）、`VBC DAC1 DG Set`=0,0（不是静音，0.9.2 用它设备照样出声）或板级 `Speaker/Earpiece Mute`（会卡死 DSP 采集）。功放只在场景就绪后才关（拨号/响铃早期就关会让厂商路由建立失败、6 s 超时）。guard 每 30 ms 盯 `status.json` 变更戳、250 ms 用 `amixer contents` 校验重压；结束恢复。场景就绪（`/run/e5-voice-audio/status.json` 中 `active=true` 且 `calls[]` 列出该通话）才打开 PCM：**外呼**只在 `ringing-out`（alerting）与 `active` 打开——`dialing` 阶段 DSP 还在建立 Profile（无早期媒体，tap 读到静音），跨 `dialing→ringing-out` 的 VBC Profile 切换会把已开的 tap 杀掉；等进入 `ringing-out` 再开即可稳定收到回铃音/彩铃/忙音，**来电**只在 `active` 后打开（避免设备铃声串到手机）；tap 静默/写失败时自动关开关→停 taps→300ms→重开（tap 代际计数防止并发回收误杀新 tap）。**DSP 很脆：场景未就绪时打开 PCM 会让 DSP 卡死（只能重启）**。通话音量由厂商 `e5_call_volume` 管（`uci set e5-audio.main.call_volume='15'` 为最大，默认 15；设备活动通话时驱动日志 `vbc_volume_put volume=10` 为下行） |

真机已验证（2026-12-26，r20261130 / 6.18.54）：`status`、`sms` 列表、**真实发送**（自发自收）、
入站 `sms.new` SSE、拨打 10010 → `dialing` → `active` → 挂断 → `ended` 全部通过（设备喇叭出声）。
设备端安装：`/usr/bin/simgated` + `/etc/init.d/simgated`（procd，开机自启，参考 `deploy/simgated-e5.init`）。

#### 局域网使用（默认，不用中继）

手机直接连设备热点即可，`-relay` 留空即可保持 `relay=disabled`：

1. 手机连热点 `Changxing60-OpenWrt`（默认密码 12345678），设备地址 `192.168.9.1`；
2. 手机 Safari 打开 `http://192.168.9.1:8080/setup`（纯 `http://192.168.9.1:8080/` 的通话页也会在提示里给出该链接）；
3. 按页面 4 步一次搞定 iPhone 音频权限：
   - 点「下载 SIMGate 证书」→ 允许下载描述文件；
   - **设置 → 通用 → VPN 与设备管理 → SIMGate Local CA → 安装**；
   - **设置 → 通用 → 关于本机 → 证书信任设置 → 打开 SIMGate Local CA**；
   - 点「打开 https://192.168.9.1:8443/」。
4. 在设备上生成配对码（默认 120 秒，`-ttl` 可延长），在 HTTPS 页面输入：

   ```sh
   /usr/bin/simgated pair -ttl 3600     # 或手机开 ttyd http://192.168.9.1:7681 自己执行
   ```

5. 配对通过后把页面「添加到主屏幕」，之后直接打开即可。

为什么必须 HTTPS：iOS Safari 只在安全上下文（HTTPS）给 `getUserMedia` 麦克风权限，纯 HTTP 下只能看状态/短信/控制拨号-接听-挂断。
设备端自签本地 CA（ECDSA P-256）和服务器证书（SAN 含 `127.0.0.1`、`::1`、`192.168.9.1`、本机非环回 IPv4、`localhost`、`simgate.local`），存于 `/etc/simgate/tls/`；IP 变化或证书 30 天内过期时自动重签服务器证书，**CA 不变，手机无需重新信任**。`GET /ca.crt` 可直接下载 CA，`GET /setup` 是中文引导页；`-tls-addr ""` 可关闭 HTTPS。直接访问 `http://192.168.9.1:8443/…`（漏了 `https://`）会自动 **302 跳转**到同一路径的 `https://192.168.9.1:8443/…`，不再返回 400（设备端 0.9.5）。

使用方式（默认局域网、无中继，`relay=disabled`）：
- **来电**：设备收到来电后，已打开页面的手机会响铃（WebAudio 蜂鸣 + 振动，页面自动切到通话页，SSE 断线时 5s 轮询兜底），点「接听」即可；挂断/结束后铃声停止。
- **页面未打开时的来电通知**：把 HTTPS 页面「添加到主屏幕」→ 从主屏图标打开 → 「设备」页点「开启通知」（iOS 16.4+ 主屏 Web App 的 Web Push，需要已信任 `SIMGate Local CA`）；之后页面关闭/未打开时来电会收到系统推送通知，点开即可接听。
- **拨号/接听**：第一次点按即预先解锁 `AudioContext` 和麦克风（须在用户手势内）；通话 `active` 后自动开始双向语音，也可用「音频」按钮开关。
- 通话期间设备本机听筒/喇叭被静音，声音只在手机端；挂断后混音器恢复原值。
- `GET /api/v1/info` 返回 `"audio": true`（e5 有 `arecord/aplay/amixer` 时）、`"https": "8443"`；若在纯 HTTP 下打开，页面会提示去 `/setup` 装证书。

短信、状态、拨号/接听/挂断、双向语音、来电铃声全部在局域网内完成，不需要 VPS。

**注意（重要）**：
- `-modem at` 的 AT 口与短信/通话行为取决于基带固件。UMS9620（紫光展锐）类平台通常需要确认存在可用的 AT 通道；`AT+CLCC` 支持程度因固件而异；在 E5 固件上**不要**用 `-modem at` 直连 `/dev/wwan0at0`，用 `-modem e5`。
- **语音音频是实验性功能**：需要基带暴露 ALSA 语音通路（`arecord`/`aplay` 设备）。没有音频通路时通话控制可用，但听不到声音；这正是商用「服务封包」通常要额外做的部分。
- 若模组 AT 口已被 ModemManager / 其他拨号工具占用，请先停用它们（AT 串口是独占的）。

## API 概览

完整定义见 [`docs/PROTOCOL.md`](docs/PROTOCOL.md)。基础路径 `/api/v1/`，JSON；除 `/info` 与 `/pair` 外均需 `Authorization: Bearer <token>`。

| 方法 | 路径 | 说明 |
|---|---|---|
| GET | `/api/v1/info` | 设备信息（无需鉴权）：含 `backend`、`paired`、`audio`（后端是否提供语音 PCM）、`https`（HTTPS 端口） |
| GET | `/ca.crt`、`/setup` | 本地 CA 证书（无鉴权，供手机安装信任）/ 中文 HTTPS 开启引导页 |
| POST | `/api/v1/pair` | `{code,name}` → `{token}` |
| POST | `/api/v1/pair/code` | 需 token（v0.9.8+）：`{ttl_seconds?}` → `{code,expires_at,expires_in}`，后台一键生成配对码（默认 600 秒，60–3600） |
| POST | `/api/v1/system/update` | 需 token（v0.9.9+）：原始 body 为 SGUP1 签名更新包（Ed25519 + SHA-256）；校验后原子替换并重启，启动健康检查失败自动回滚，通话中 409 |
| GET | `/api/v1/status` | 基带状态、活动通话、设备电量（`battery`）、中继状态 |
| GET | `/api/v1/battery` | 设备电量 `{present,percent,charging,plugged,status}`（读 `/sys/class/power_supply`） |
| GET | `/api/v1/sim` | SIM 槽位与当前激活卡（`active`/`dual_sim`/`slots`，v0.9.7） |
| GET/POST | `/api/v1/sms` | 短信列表 / 发送 `{to,text,request_id?,card?}`（`card` 0 卡一 / 1 卡二，单条指定不切数据卡） |
| POST | `/api/v1/call/dial` | `{number}` |
| POST | `/api/v1/call/answer` | `{id}` |
| POST | `/api/v1/call/hangup` | `{id}` |
| POST | `/api/v1/call/dtmf` | `{id,digit}` 通话中按键音（`0-9*#`） |
| GET | `/api/v1/events` | SSE：`sms.new` / `call.update` / `status` |
| GET | `/api/v1/audio/out?call=<id>` | 下行 PCM 流（8 kHz mono S16LE） |
| POST | `/api/v1/audio/in?call=<id>` | 上行 PCM（原始 body） |
| GET/DELETE | `/api/v1/clients[/{id}]` | 已配对客户端 |

中继对外路径：`http(s)://<relay>/d/<deviceID>/` → 等价于设备的 `/`。

## 真实设备拓扑建议

1. **只在家/局域网用**：设备跑 `simgated`，手机连热点后打开 `http://<设备IP>:8080/` 并「添加到主屏幕」。
2. **在外面用**：VPS 跑 `simgaterelay`，设备配置 `-relay` 主动外拨；手机访问 `https://relay/d/<id>/`。强烈建议用 Caddy/Nginx 给 relay 提供 HTTPS，或只经 Tailscale/WireGuard 访问。
3. **不改路由**：`simgated` 只占一个端口，不需要改 LuCI 或防火墙；如需局域网他机访问，在 OpenWrt 防火墙放行 8080（仅 LAN 区域）。

## 安全模型

- 配对码一次性、120 秒过期、6 位数字；默认只在首次无客户端时自动生成。
- Token 为 32 字节随机数，服务端只存 SHA-256；可在 PWA「设备」页移除客户端（立即失效）。
- 语音音频默认走 **audio v2 端到端加密帧**（HKDF-SHA256 派生密钥 + AES-256-GCM，见 `docs/PROTOCOL.md §4.1`）；旧客户端不传 `enc=v2` 时退回裸 PCM，仅适合可信局域网。
- relay 设备隧道默认 **TLS + 证书指纹固定**（`simgaterelay` 启动打印指纹，`simgated -relay-fp <指纹>`）；不建议再用 `-no-tls` 明文。
- 配对码只落盘哈希，`/api/v1/pair` 有按 IP/全局限速与 10 次错误锁定 5 分钟；不要把设备 API（8080）直接暴露公网，外网请走 relay 或 VPN。
- 拨打紧急号码请用原生手机网络，本软件不保证可用性。

## 项目结构

```
cmd/simgated         设备守护进程（HTTP API + 中继客户端 + mDNS）
cmd/simgaterelay     中继服务
internal/modem       Modem 接口、AT 串口后端、E5 固件后端、Mock 后端、PCM 音频
internal/server      设备 HTTP API、配对/令牌、SSE、音频流
internal/relay       Yamux 隧道 + 反向代理
internal/webui       内嵌 PWA（static/）
deploy/              OpenWrt procd 脚本、systemd unit、示例配置
docs/                ARCHITECTURE.md / PROTOCOL.md / DEPLOY.md / DEVICE-DEPLOY.md / DEVICE-FLASH-RESTORE.md / FROM-ROOT-TO-SIMGATE.md / CHANGXING60-RUNBOOK.md
```

## 状态与路线图

| 能力 | 状态 |
|---|---|
| Mock 后端、配对、短信、拨号控制、SSE、中继、PWA | ✅ 已实现并有单测/冒烟验证 |
| AT 后端（文本模式 UCS2、CLCC 轮询） | ✅ 已实现，**待真机验证**（不同基带 AT 兼容性有差异） |
| **E5 后端（长行 60 / e5root：mmcli + e5-sms）** | ✅ 真机验证：状态/短信收发/SSE/拨号/挂断 |
| **E5 双向通话 PCM 桥（`hw:0,9`/`hw:0,18`）** | ✅ 真机验证：下行动 8k PCM、上行注入、挂断恢复混音器、DSP 保持 running；iPhone 实机（17e / 17 Air，v0.8.1 build 27 四项通话音频；build 30 保持/恢复、归属地、短信删除、双向录音；v0.9.0 build 32 加密音频双向通话）复测通过 |
| **自带本地 CA + HTTPS（`:8443`）+ `/setup` 引导** | ✅ 已实现并在设备运行，`/ca.crt`、`/setup`、`/info` 正常 |
| **PWA 双向语音 + 来电铃声/振动** | ✅ 已实现（HTTPS 下自动/手动开关音频；SSE + 5s 轮询兜底） |
| 语音 PCM（arecord/aplay） | ✅ AT/Mock 后端沿用 |
| 原生 iOS App（CallKit / AudioQueue） | 📝 协议就绪，未实现；PWA 可替代基本功能 |
| ModemManager 后端（ubus/DBus） | 📝 待做 |
| Relay TLS / 鉴权增强 | 📝 建议前置 TLS 终结（Caddy） |

## 许可证

MIT，见 [LICENSE](LICENSE)。
