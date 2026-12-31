# 部署指南

## 0. 构建

```sh
# 本机（开发 / 演示）
go build -o bin/simgated ./cmd/simgated
go build -o bin/simgaterelay ./cmd/simgaterelay

# OpenWrt aarch64（F50 / U30 Air / 多数 ARM 路由）
GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o bin/simgated-linux-arm64 ./cmd/simgated

# 中继（x86_64 Linux VPS）
GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o bin/simgaterelay-linux-amd64 ./cmd/simgaterelay
```

> 交叉编译只依赖纯 Go（`CGO_ENABLED=0`）。AT 后端的 termios 用 `golang.org/x/sys/unix`，无需 libc。

---

## 1. 设备端（OpenWrt）

### 1.1 先确认 AT 口

```sh
ls -l /dev/ttyUSB* /dev/ttyS* /dev/ttyACM* 2>/dev/null
ls /sys/class/tty/ | grep -iE 'usb|modem|acm'
```

常见情况：
- Quectel / 标准 USB 模组：`/dev/ttyUSB2` 是 AT 口（`ttyUSB0` 常是 DM/DIAG，`ttyUSB3` 可能被拨号占着）；
- 紫光展锐（UMS9620 / T760 等）：AT 通道名因固件而异（`ttyS*` 或厂商自建节点），需要按固件确认；
- 确认前先停掉占用 AT 口的服务（如 ModemManager / 拨号脚本），AT 口不能共享。

```sh
# 快速验证（无 echo）
printf 'AT\r' > /dev/ttyUSB2
```

### 1.2 安装二进制

```sh
scp bin/simgated-linux-arm64 root@192.168.1.1:/usr/bin/simgated
```

在设备上：

```sh
chmod +x /usr/bin/simgated
simgated version
```

### 1.3 前台试跑

```sh
simgated -listen :8080 -state /etc/simgate \
  -modem at -at /dev/ttyUSB2 -baud 115200 \
  -audio-in hw:0,0 -audio-out hw:0,0 \
  -name 'F50' -mdns=true
```

浏览器（与设备同一 LAN）打开 `http://<设备IP>:8080/`，按日志里的配对码配对。

若 `audio-in/out` 不确定，先不填（只测短信/通话控制）；填了但机器没有 `arecord/aplay` 会返回 501。

### 1.4 用 procd 常驻

```sh
cp deploy/simgated.init   /etc/init.d/simgated && chmod +x /etc/init.d/simgated
cp deploy/simgated.config /etc/config/simgated
# 编辑 /etc/config/simgated（至少改 at 设备路径、name）
/etc/init.d/simgated enable
/etc/init.d/simgated start
logread -e simgated
```

`/etc/config/simgated` 关键项：

```
option modem 'at'
option at '/dev/ttyUSB2'
option audio_in ''      # 例 'hw:0,0'，留空禁用音频
option audio_out ''
option relay 'relay.example.com:7443'   # 可选
option relay_id 'dev1'
option relay_secret 'xxxxxxxx'
```

配对窗口：

```sh
simgated pair          # 写 /tmp/simgate-pair.json，打印 6 位码（120 秒内有效）
```

### 1.5 防火墙

- LAN 访问 `8080/tcp` 一般默认放行（同一区域）；
- 不要让 WAN/公网直接访问 8080；
- 如果 OpenWrt 上没有 `arecord/aplay`：`opkg install alsa-utils`（apk 系统：`apk add alsa-utils`）。

### 1.6 局域网发现（可选）

`-mdns=true` 时会广播 `_simgate._tcp`（TXT：`id/version/backend`）。需要防火墙放行 5353/udp（LAN 区域通常已放行）。iOS 原生 App 可用 `NWBrowser`/`Bonjour` 自动发现。

---

## 2. 中继端（VPS）

> 中继不是必须的：只在家用可以跳过。

### 2.1 配置设备清单

`/etc/simgate/relay-devices.json`：

```json
{
  "dev1": "replace-with-a-long-random-secret"
}
```

- `dev1` 是 `-relay-id`，secret 由 `openssl rand -hex 24` 生成；
- 设备端 `-relay-id dev1 -relay-secret <同一个>`；
- 文件权限 `chmod 600`。

### 2.2 systemd

```sh
install -m755 simgaterelay-linux-amd64 /usr/local/bin/simgaterelay
cp deploy/simgaterelay.service /etc/systemd/system/
systemctl daemon-reload && systemctl enable --now simgaterelay
```

默认：控制端口 `:7443`（设备外拨），HTTP `127.0.0.1:8080`。

### 2.3 HTTPS（必须）

用 Caddy 做 TLS 终结：

```
relay.example.com {
    reverse_proxy 127.0.0.1:8080
}
```

之后手机访问 `https://relay.example.com/d/dev1/`。

### 2.4 防火墙

- 只暴露 443 (Caddy) 和 7443（设备控制连接）；
- 建议限制 7443 的来源 IP；或直接把 relay 放进 WireGuard/Tailscale 网段；
- 控制连接协议是明文 TCP（`SIMGATE/1` 握手 + Yamux）；不要在不可信网络裸奔。想更进一步可在 relay 前放一个 `stunnel`/`wireguard`。

### 2.5 设备端接入

```sh
simgated ... -relay relay.example.com:7443 -relay-id dev1 -relay-secret <secret>
```

`/api/v1/status` 的 `relay` 字段会显示 `connecting/connected/disconnected: <原因>`。

---

## 3. 验证清单

```sh
# 局域网
curl http://<设备IP>:8080/api/v1/info
# 经中继
curl https://relay.example.com/d/dev1/api/v1/info
```

配对后（token 来自 `POST /api/v1/pair`）：

```sh
curl -H "Authorization: Bearer $TOKEN" http://<设备IP>:8080/api/v1/status
curl -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
     -d '{"to":"10086","text":"余额"}' http://<设备IP>:8080/api/v1/sms
```

## 4. 常见问题

| 现象 | 排查 |
|---|---|
| `at: no response to AT` | AT 口不对 / 被占用 / 波特率不对；用 `printf 'AT\r' > /dev/ttyXXX` 验证；确认没有被 ModemManager、qmi、pppd 占用 |
| 短信发不出去 | 模块不支持文本模式或 `AT+CSCS="UCS2"`；看设备日志；确认 SIM 能正常注册 |
| 拨号成功没声音 | 语音 PCM 需要基带暴露 ALSA 设备；先确认 `arecord -l` / `aplay -l` 有语音通路；没有就只能做通话控制 |
| 版本不显示 / 更新失败（OpenWrt 25.x） | 与本项目无关；那是 apk 数据库缺包记录的问题（见工作日志） |
| 通话接通后没声音（e5） | 看设备 `logread -e simgated` 是否有 `audio` 相关错误；确认 `/run/e5-voice-audio/status.json` `active=true`、混音器 `S_VOICE_CAP_C`/`S_VOICE_PCM_P` 在通话中为 on、`ps` 有 `arecord -D hw:0,9` 和 `aplay -D hw:0,18`；iPhone 必须用 `https://` 页面并已信任 CA；检查是否误停 `e5-voice-audio` 导致 DSP 卡死（`e5-audio-dsp status`，卡死需 `reboot`） |
| 能听到对方，但对方听不到我 | 检查 iPhone 麦克风权限（Safari 地址栏设置 / 系统设置→Safari→麦克风），以及上行 `aplay hw:0,18` 是否退出；重新挂断再拨一次 |
| relay 502 / device offline | 设备→relay 未连上：检查 7443 连通性、id/secret、设备日志 `relay: disconnected ...` |
| PWA 打开是 404 | 经 relay 访问必须带尾斜杠 `/d/<id>/`（relay 会自动 301 补上） |
| 裸 `http://` 被浏览器拦 | PWA 无需 HTTPS 也能用，但 `getUserMedia`（麦克风）只在 `https://` 或 `localhost` 下可用——经 relay 请用 Caddy 的 HTTPS |
| 端口被占用 | `-listen :8080` 换端口；OpenWrt 上 8080 常被 uhttpd 之外的插件占用，可改 `:8099` |


## 局域网-only 部署（e5 固件 / 无公网服务器）

不配置 `-relay` 即为纯局域网模式（`status` 里 `relay=disabled`），只需要设备端一个进程：

```sh
# 设备（upstream 192.168.9.1，热点 Changxing60-OpenWrt；host PC 经 USB NCM 为 192.168.9.2）
/usr/bin/simgated -modem e5 -listen 0.0.0.0:8080 -state /etc/simgate -name "Changxing-60" -mdns=false
# 默认同时监听 HTTPS :8443（本地 CA 在 /etc/simgate/tls/，可用 -tls-addr "" 关闭）
# 8443 收到明文 HTTP（漏写 https://）会 302 到同一路径的 https://…:8443/…（0.9.5+）

# 手机 / PC 浏览器：先打开引导页装并信任证书，再用 HTTPS 配对
http://192.168.9.1:8080/setup      # 下载 /ca.crt → 安装描述文件 → 证书信任设置 → 打开 https://192.168.9.1:8443/
https://192.168.9.1:8443/

# 生成配对码（默认 120s；-ttl 可延长）
/usr/bin/simgated pair -ttl 3600
```

防火墙：默认 `lan` 区域 `input=ACCEPT`，`br-lan` 上 8080/8443 无需额外规则；
若自行暴露到 `wan`，请加仅允许内网段的规则，不要把 API 或 CA 下载暴露公网。

e5 后端 `GET /api/v1/info` 返回 `"audio": true`（检测到 `arecord/aplay/amixer` 时）与 `"https": "8443"`。

> 设备端怎么装、怎么升级/回滚、换一台畅行60 怎么从零部署、固件升级后怎么恢复，见 [`DEVICE-DEPLOY.md`](DEVICE-DEPLOY.md)（配套脚本 `deploy/install-e5.sh`）。

### iPhone 通话音频（e5 通话桥）

- 只有 **HTTPS 页面** 才能拿到麦克风（iOS Safari 安全上下文限制）；纯 HTTP 只能看状态/短信/拨号接听挂断。
- 设备端 `e5_audio.go` 只在 `e5-voice-native` 报告语音场景就绪（`/run/e5-voice-audio/status.json`）时打开 PCM：**外呼**在 `ringing-out`（App 显示 alerting，可带回铃音/彩铃/忙音）与 `active` 打开；**来电**只在 `active` 后打开；`dialing` 阶段不提前开 taps（设备端最多等 6 秒，未就绪/tap 静默返回 HTTP 501，由 App 保留引擎重试）。进入 `OpenAudio` 即保存并静音设备麦克风（`VBC ADC2 DG Set`=0,0）→ 等厂商语音场景就绪后置 `S_VOICE_CAP_C SWITCH`=on、`S_VOICE_PCM_P SWITCH`=on，并把功放 `aw87xxx_profile_switch_0` 置 3（Off；听筒/外放共用 AOL 功放，关功放即设备不出声而 `hw:0,9` 采集照常）→ 起 `arecord -D hw:0,9`（下行）与 `aplay -D hw:0,18`（上行），参数 `-f S16_LE -r 8000 -c 1 -t raw -q --period-size=640 --buffer-size=1280`。**不要**用 `VBC DAC1 DSP MDG Set`=1,1024 / `VBC_DL_MUTE`=1（在采集抽头之前，会把手机侧下行也变成全零）、`VBC DAC1 DG Set`=0,0（不是静音）、`Speaker/Earpiece Mute`（卡死 DSP 采集），也不要提前到拨号期关功放（厂商路由建立失败、6 s 超时）。会话存续期间 guard 每 30 ms 盯 `/run/e5-voice-audio/status.json` 变更戳并每 250 ms 用一次 `amixer contents` 校验，发现偏离即重压（诊断日志 `guard: re-applied …`）；挂断后停 taps 并恢复原值（通话仍在时恢复厂商功放 profile，通话已结束则保持 Off）。
- **DSP 很脆**：不要手动停 `e5-voice-audio` 或在非通话/场景未就绪时打开 `hw:0,9`/`hw:0,18`/`hw:0,5`，否则 `ipc->dsp_ready 0` + `Open hostless PCM: I/O error`，DSP 卡死只能 `reboot`。拨号→接听时 DSP 会从 NB 切 WB 重配场景，tap 若静默/写失败会自动「关开关→停 taps→300ms→重开」。
- 通话期间设备本体喇叭/听筒被静音，声音只在 iPhone；挂断后恢复。
- 来电时 PWA 会响铃（WebAudio 880 Hz 蜂鸣每 2.4 s 重复 + 振动 + 切到通话页）；页面在后台或 SSE 断开时靠 5 s 轮询 `status` 兜底，所以「添加到主屏幕」并保持页面/后台存活更可靠。
- 实测（PC 经 LAN，2026-12-26）：下行 6 s 收 93 KB 有效语音、上行写 15×1280 B 全 200、挂断后 `ps` 无残留 taps、混音器恢复、`e5-audio-dsp status` running。iPhone 实机（17e / 17 Air，v0.8.1 build 27）复测通过：接通前回铃音、免提、静音、通话音量均正常。

---

## 畅行60 刷机 / 升级 / 迁移恢复

升级固件或给另一台畅行60部署时，按 [`CHANGXING60-RUNBOOK.md`](CHANGXING60-RUNBOOK.md) 的清单执行：升级前备份与哈希记录、升级后 SIMGate 恢复、OpenClash 重装、防火墙 `wan` 区与 DNS 死端口排查、验收命令。

设备端本体（编译、上传、`deploy/install-e5.sh` 安装/回滚、换新机、固件升级后恢复）的具体命令见 [`DEVICE-DEPLOY.md`](DEVICE-DEPLOY.md)。
