# 设备端部署与升级（e5 固件 / 畅行60）

> 本文只管**设备端**：装什么、怎么编译上传、怎么在设备上安装/升级/回滚、换一台畅行60 从零怎么部署、固件大版本升级后怎么恢复。
> 手机 App 侧见 [`../ios/README.md`](../ios/README.md) 与 [`DEPLOY.md`](DEPLOY.md)；畅行60 刷机/OpenClash/DNS 等系统级事项见 [`CHANGXING60-RUNBOOK.md`](CHANGXING60-RUNBOOK.md)。
> 设备上**全部自装服务**（simgated + UFI-TOOLS 插件 2333）的清单、固件更新/整机重刷的影响与备份恢复、另一台手机从零部署的顺序，见 [`DEVICE-FLASH-RESTORE.md`](DEVICE-FLASH-RESTORE.md)。**从 root、刷 OpenWrt 到部署 App 的完整新机流程**见 [`FROM-ROOT-TO-SIMGATE.md`](FROM-ROOT-TO-SIMGATE.md)。

## 0. 设备上到底有哪些 SIMGate 的东西

| 路径 | 来源 | 固件升级（安装器）后 |
|---|---|---|
| `/usr/bin/simgated` | 本仓库交叉编译（linux/arm64） | **丢失**，要重新部署 |
| `/etc/init.d/simgated` + `/etc/rc.d/S95simgated`、`K10simgated` | `deploy/simgated-e5.init`（`enable` 生成 rc.d 链接） | **丢失** |
| `/etc/simgate/state.json` | 首次启动自动生成；存设备 ID、配对令牌哈希 | **丢失**，从 `/etc/e5/simgate-backup.tar.gz` 恢复（丢了就得手机重新配对） |
| `/etc/simgate/tls/`（`ca.crt`/`ca.key`/`server.crt`/`server.key`） | 首次启动自动生成本地 CA；`:8443` HTTPS 用 | **丢失**，同上恢复（丢了手机要删旧 CA 描述文件并重新信任） |
| `/etc/config/e5-audio` | 厂商配置，我们只改 `volume='5'`、`call_volume='15'`、`enabled='1'` | 保留（`/etc/config` 在安装器保留清单里），升级后 `uci show e5-audio` 核对一次 |
| `/etc/config/e5-plugin-phone`、`/etc/config/e5-notify` | 厂商配置，我们关掉设备本体铃声/短信提示音 | 保留 |
| `/etc/sysupgrade.conf` | 标准 sysupgrade 保留清单（本项目写入 5 行） | **丢失**（且畅行60 安装器根本不读它，只是备用） |
| `/etc/e5/simgate-backup.tar.gz` | 设备端持久备份（含上面所有 + `etc/config/` 全量快照） | 保留（`/etc/e5` 在保留清单里），**每次升级 simgated 后应刷新** |

厂商固件**自带、不需要我们装**、但 e5 后端和通话音频依赖的部件（换新手机先自检这些在不在）：

| 部件 | 用途 |
|---|---|
| `/etc/init.d/e5-voice-audio` + `/usr/libexec/e5-voice-native` + `/usr/share/e5/voice-routes.json` | 厂商语音观察者：维护 `/run/e5-voice-audio/status.json`（通话状态 `dialing/ringing-out/ringing-in/waiting/active/held`），e5 后端靠它判断"能不能开 PCM"。**绝不能停它，也不要在它没就绪时开 `hw:0,9/18/5`**，DSP 卡死只能重启 |
| `mmcli`、`e5-sms`、`/usr/sbin/e5-modemd` | ModemManager 与短信收发（e5 后端调用它们，不开 AT 口） |
| `/usr/bin/arecord`、`/usr/bin/aplay`、`/usr/bin/amixer` | 通话音频 taps 与混音器控制（放在 `/usr/bin`，simgated 按绝对路径调用） |
| ALSA 设备 `hw:0,9`（下行采集）、`hw:0,18`（上行播放） | 8 kHz 单声道 S16_LE；e5 固件特有 |

自检命令（设备上 root）：

```sh
for f in /etc/init.d/e5-voice-audio /usr/libexec/e5-voice-native /usr/share/e5/voice-routes.json \
         /usr/bin/arecord /usr/bin/aplay /usr/bin/amixer /usr/bin/mmcli /usr/sbin/e5-modemd; do
  [ -e "$f" ] && echo "ok   $f" || echo "MISS $f"
done
cat /run/e5-voice-audio/status.json    # 无通话时应为 active:false
arecord -l | grep -E 'hw:0,(9|18)' || echo "没有 e5 语音设备，这不是 e5 固件？"
```

## 1. 编译（PC 上）

```sh
# 单元测试（Windows/Git Bash 在仓库根目录跑；Linux/macOS 同）
go test ./...

# 交叉编译（纯 Go，CGO 关掉；产物放哪都行，下面以 /tmp/simgated.new 为例）
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -o /tmp/simgated.new ./cmd/simgated
```

- 架构：畅行60 是 `aarch64_generic`（`uname -m` = `aarch64`）。
- **版本号**：`cmd/simgated/main.go` 的 `const version` 是设备端版本，**独立于** iOS 工程的 `MARKETING_VERSION`（两项各走各的序列：当前设备端 `0.9.8`，iOS `0.9.17`）。升级后别只看文件 md5 判断新旧——md5 会随 Go 工具链/构建环境变化，**以设备上 `simgated version` 与 `/api/v1/info` 的 `"version"` 为准**。
- 不要拿 `make linux-arm64` 的产物直接比对：那条带 `-ldflags="-s -w"`，体积更小、md5 与上面的命令不同，功能一样，混用会让"md5 对不对"失去意义。**统一用上面这条命令**。

## 2. 上传到设备（PC → 设备）

设备是 OpenWrt（busybox）：**没有 `base64`、没有 `python`**，但有 `/usr/bin/openssl`、`gzip`、`md5sum`、`tar`。设备 SSH：`root` / `root`，地址 `192.168.9.1`（USB NCM 时 PC 是 `192.168.9.2`；或连热点 `Changxing60-OpenWrt`）。

### Windows（Git Bash + plink）

```sh
D=192.168.9.1; PW=root
cd <仓库根目录>

# 1) 二进制：gzip 后单行 base64，经 plink 重定向写入（文本模式，不经过 sftp）
gzip -9 -c /tmp/simgated.new | base64 -w0 > /tmp/simgated.new.gz.b64
cat /tmp/simgated.new.gz.b64 | MSYS_NO_PATHCONV=1 plink -batch -pw $PW root@$D "cat > /tmp/new.gz.b64"

# 2) 设备上解码（注意必须 -A：单行 base64 不带 -A 会解出 0 字节且不报错）
MSYS_NO_PATHCONV=1 plink -batch -pw $PW root@$D \
  "openssl enc -base64 -d -A -in /tmp/new.gz.b64 -out /tmp/new.gz && \
   gzip -d -c /tmp/new.gz > /tmp/simgated.new && chmod +x /tmp/simgated.new && /tmp/simgated.new version"

# 3) 安装脚本 + 启动脚本（小文本，直接重定向）
MSYS_NO_PATHCONV=1 plink -batch -pw $PW root@$D "cat > /tmp/install-e5.sh"       < deploy/install-e5.sh
MSYS_NO_PATHCONV=1 plink -batch -pw $PW root@$D "cat > /tmp/simgated.init"      < deploy/simgated-e5.init
```

> 如果 `/tmp` 挂载成 noexec 导致第 2 步 `/tmp/simgated.new version` 报 Permission denied：跳过那一步校验，靠下一步安装脚本里的 `simgated version` 和自动回退兜底即可。

### Linux / macOS

```sh
scp /tmp/simgated.new    root@192.168.9.1:/tmp/simgated.new
scp deploy/install-e5.sh root@192.168.9.1:/tmp/install-e5.sh
scp deploy/simgated-e5.init root@192.168.9.1:/tmp/simgated.init
ssh root@192.168.9.1 "chmod +x /tmp/simgated.new && /tmp/simgated.new version"
```

## 3. 安装 / 升级（设备上执行）

```sh
sh /tmp/install-e5.sh /tmp/simgated.new --backup
```

脚本（`deploy/install-e5.sh`）做的事，按顺序：

1. 校验 root、新二进制存在；记下新 md5。
2. 旧二进制备份到 `/root/simgated.prev-<旧md5>`（同 md5 则不重复备份，只更新启动脚本/配置并重启）。
3. 停服务（最多等 8 秒，超时 `kill -9`），确保只有一个 simgated 实例。
4. 用 `/tmp/simgated.init` 覆盖 `/etc/init.d/simgated`（若上传了）；用新二进制覆盖 `/usr/bin/simgated`。
5. 执行 `simgated version`，不能执行就自动放回旧二进制并报错退出。
6. 写 uci（可用 `--no-audio-config` / `--no-ring-quiet` 跳过）：
   - `e5-audio.main.enabled=1`、`volume=5`、`call_volume=15`（通话最大音量；`volume` 是设备媒体/铃声档）
   - `e5-plugin-phone.settings.ring_sound=0`、`ring_tone=call`
   - `e5-notify.sms.sound=0`、`vibrate=1`
7. `/etc/sysupgrade.conf` 补 5 行保留清单（`/etc/simgate/`、`/etc/init.d/simgated`、`/etc/rc.d/S95simgated`、`/etc/rc.d/K10simgated`、`/usr/bin/simgated`）。
8. `enable` + `start`，轮询 `http://127.0.0.1:8080/api/v1/info` 最多 12 秒，打印 md5、pid、info；12 秒无响应则打印 `logread -e simgated | tail -20` 并报错。
9. `--backup`：刷新 `/etc/e5/simgate-backup.tar.gz`（`tar -C /` 打包 `etc/config`、`etc/simgate`、`etc/sysupgrade.conf`、`etc/init.d/simgated`、`etc/rc.d/S95simgated`、`etc/rc.d/K10simgated`、`usr/bin/simgated`；`--exclude=etc/simgate/update` 排除自更新的备份二进制与待确认标记）。

**不会动** `/etc/simgate`（配对状态、本地 CA）——升级后 iPhone 不用重新信任/配对。

### 改设备显示名（换手机时）

启动脚本里 `-name "Changxing-60"` 是写死的（在 `deploy/simgated-e5.init` 的 `procd_set_param command` 那一行，或设备上的 `/etc/init.d/simgated`）。另一台手机改成自己的名字后：

```sh
sed -i 's/-name "Changxing-60"/-name "新名字"/' /etc/init.d/simgated
/etc/init.d/simgated restart
```

`name` 只在 `/api/v1/info` / App 里显示，不影响配对。

### 回滚

```sh
sh /tmp/install-e5.sh --rollback
```

恢复 `/root/simgated.prev-*` 里**最新的一份**并重启校验。只回滚二进制，不碰 `/etc/config` 和 `/etc/init.d`；要连配置一起回退，从 `/etc/e5/simgate-backup.tar.gz` 里按 §5 选择性解包。

### 常用选项

| 选项 | 作用 |
|---|---|
| `--no-audio-config` | 不写 `e5-audio`（保留设备原值） |
| `--no-ring-quiet` | 不关设备本体铃声 |
| `--no-sysupgrade` | 不改 `/etc/sysupgrade.conf` |
| `--backup` | 安装成功后刷新 `/etc/e5/simgate-backup.tar.gz` |
| `--rollback` | 回滚到最近一份 `/root/simgated.prev-*` |

脚本对接口要求：设备 busybox 的 `sleep` 只接受整数秒（脚本里没有小数 sleep）；用到了 `pidof`、`uci`、`wget`、`md5sum`、`tar`、`logread`（畅行60 固件都有）。

### 签名自更新（v0.9.9+，免 SSH）

v0.9.9 起 `simgated` 支持 `POST /api/v1/system/update`：上传单个签名包 `.sgup`，设备离线校验 Ed25519 签名、平台、大小与 SHA-256 后原子替换 `/usr/bin/simgated` 并重启；启动后 20 秒内 `/api/v1/info` 正常回报新版本才提交，否则计数重试，3 次试用都失败则第 4 次启动自动用 `/etc/simgate/update/prev` 覆盖回滚。通话中拒绝更新（409）；固件升级（安装器 `--update`）不影响该功能，`/etc/simgate/update/` 不随 `--backup` 打包。

**签名（在操作机，仓库根）**

```sh
GO="$GOROOT/bin/go"
# 仅首次：生成签名密钥（私钥只保存在操作机工作区 .workbuddy/keys/simgate-update.key，勿入仓库/勿放设备）
"$GO" run ./cmd/simgate-release keygen -out ../.workbuddy/keys/simgate-update.key
# 把输出的公钥 hex 填进 internal/selfupdate/keys.go 的 ProductionKeys（key_id 默认 simgate-2027）

# 每次发版：编译 → 签名 → 本地校验（sign 内部也会用内嵌公钥自检）
"$GO" run ./cmd/simgate-release sign \
  -key ../.workbuddy/keys/simgate-update.key \
  -version 0.9.9 -os linux -arch arm64 \
  -in bin/simgated-linux-arm64 \
  -out dist/simgated-0.9.9-linux-arm64.sgup
"$GO" run ./cmd/simgate-release verify -in dist/simgated-0.9.9-linux-arm64.sgup
```

**推送（设备已在 v0.9.9+）**

- 8443 后台「设备 → 系统更新」选择 `.sgup` 后点「上传并更新」；或
- 命令行：

```sh
curl --noproxy '*' -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/octet-stream" \
  --data-binary @dist/simgated-0.9.9-linux-arm64.sgup \
  http://192.168.9.1:8080/api/v1/system/update
# → {"ok":true,"status":"restarting","version":"0.9.9","prev_version":"0.9.8",...}
```

约 0.5 秒后进程退出，procd 5 秒后拉起新二进制；约 25 秒内 `simgated version` / `/api/v1/info` 应显示新版本且 `/etc/simgate/update/pending.json` 消失（已提交）。状态文件：`/etc/simgate/update/prev`（上一版二进制）、`pending.json`（试用标记，含 attempts）；`logread -e simgated | grep 自更新` 可看试用/提交/回滚日志。仅首次从旧版本（≤0.9.8）升到 0.9.9 仍需按 §2/§3 用 SSH 安装，之后即可用自更新。协议细节见 `docs/PROTOCOL.md`「签名自更新」。

## 4. 换一台新手机从零部署

### 4.1 另一台畅行60（同款 e5 固件）

1. **系统**：按 [`CHANGXING60-RUNBOOK.md`](CHANGXING60-RUNBOOK.md) §4 刷机并配好 LAN/热点、`wan_cell`/`wan_wifi` 网络与防火墙 `wan` 区（那是"手机能上网"的前提，和 SIMGate 独立）。
2. **自检厂商部件**：跑 §0 的自检命令，全部 `ok`、`status.json` 可读、`hw:0,9`/`hw:0,18` 存在。缺任何一个先别装 simgated（不是 e5 固件或固件版本不对）。
3. **部署 simgated**：按 §1–§3 编译、上传、`sh /tmp/install-e5.sh /tmp/simgated.new --backup`。脚本会顺带写好音频与铃声配置；**新设备不要套用旧设备的 `/etc/e5/simgate-backup.tar.gz`**（那会把旧 CA、旧配对、旧 `/etc/config` 一起克隆过来——只有"故意克隆旧设备让旧 iPhone 直接用"才这么干）。
4. **配对**：
   ```sh
   /usr/bin/simgated pair -ttl 3600      # 打印 6 位码，写 /tmp/simgate-pair.json
   ```
   iPhone 连新设备局域网 → App 里输入配对码；首次会把新设备的本地 CA 装进系统（`http://<设备IP>:8080/setup` 也有引导页）。**新设备 = 新 CA**，旧设备的 `SIMGate Local CA` 描述文件要先删再装新的。
5. **验收**：§6 清单 + 手机拨一通电话（回铃音/免提/静音/挂断后混音器恢复）。

### 4.2 不是畅行60 / 不是 e5 固件

- e5 后端（`-modem e5`）只适用于这套 e5 固件（`/etc/e5`、`e5-modemd`、`e5-voice-native`、`hw:0,9/18` 都是它特有的）。别的 OpenWrt 机器用通用路径：
  - 启动脚本用 `deploy/simgated.init` + `deploy/simgated.config`（`/etc/config/simgated` 里 `option modem 'at'`、`at` 口、`audio_in/audio_out`、`name`），按 `DEPLOY.md` §1 部署；
  - 语音能不能通取决于那台机器有没有语音 PCM（`arecord -l`），没有就只能短信/来电提醒/拨号控制，不能用 e5 的双向语音桥。
- 只是想先跑通流程：`-modem mock` 不需要任何硬件。

## 5. 固件升级（安装器 `--update`）之后怎么恢复

背景（详见 runbook §2）：畅行60 的安装器 `--update` **只保留写死在安装器里的目录**（`etc/config`、`etc/e5`、`etc/dropbear` 等），**不读 `/etc/sysupgrade.conf`**。所以升级后必然丢：`/usr/bin/simgated`、`/etc/init.d/simgated`、`/etc/simgate`（状态与 CA）、`/etc/sysupgrade.conf`；保留：`/etc/config/*`（含 `e5-audio`）、`/etc/e5/*.tar.gz`。

升级完成后按下面顺序恢复（UFI-TOOLS 插件 2333 的恢复见 [`DEVICE-FLASH-RESTORE.md`](DEVICE-FLASH-RESTORE.md) §3.2，同样会被 `--update` 清掉，备份在 `/etc/e5/ufi-backup.tar.gz` 与 `/etc/e5/ufi-tools-1.3.3-r15.apk`）：

```sh
# 1) 先看 /etc/e5 里的备份还在不在（应保留）
ls -lh /etc/e5/simgate-backup.tar.gz

# 2) 核对保留的音频配置是否还是我们要的值（应该还是，安装器保留 /etc/config）
uci show e5-audio        # 期望 enabled='1' volume='5' call_volume='15'

# 3) 恢复状态与 CA —— 只解这几个路径，不要把 etc/config 从包里解出来盖掉当前配置
tar -xzf /etc/e5/simgate-backup.tar.gz -C / etc/simgate
chmod 700 /etc/simgate/tls

# 4) 部署当前版本二进制与启动脚本（tar 里那份是备份当时的旧版本，别依赖它）
#    按 §1 编译 / §2 上传 / §3 执行；脚本会自动写 init、e5 配置、sysupgrade.conf 并重启
sh /tmp/install-e5.sh /tmp/simgated.new --backup
```

说明：

- 第 3 步只解 `etc/simgate`（`state.json` + `tls/`），**配对令牌与 CA 原样回来**，iPhone 端不需要重新信任或重新配对。
- 如果连**旧版本的二进制/启动脚本**也只是想先恢复可用：`tar -xzf /etc/e5/simgate-backup.tar.gz -C / etc/simgate etc/init.d/simgated etc/rc.d/S95simgated etc/rc.d/K10simgated usr/bin/simgated` 然后 `/etc/init.d/simgated enable && /etc/init.d/simgated start`，之后仍建议按 §1–§3 升到当前版本（`--backup` 会刷新 tar）。
- 想**彻底干净重来**：第 3 步不做，直接删掉旧 `/etc/simgate` 再安装，首启会生成新 CA 与空状态，手机端删旧 CA 描述文件、重新装证书并重新配对。
- 恢复后在 iPhone 上确认 App 可用（旧 token 有效）即可；`http://127.0.0.1:8080/api/v1/info` 的 `paired` 应为 `true`。

## 6. 设备端验收清单

```sh
# 版本与进程（应只有一个 simgated）
/usr/bin/simgated version                 # 期望: simgated 0.9.9
pidof simgated
md5sum /usr/bin/simgated                   # 与上传时打印的 md5 一致

# API 自检
wget -qO- "http://127.0.0.1:8080/api/v1/info?nc=$RANDOM"
# 期望: {"audio":true,"backend":"e5","features":{…,"audio_enc":true,"idempotency":true,"battery":true,"sms_card":true,"pair_code":true,"system_update":true},"https":"8443","name":"…","paired":…,"version":"0.9.9"}
# 0.9.9 新增：
#   POST /api/v1/system/update（需 token，原始 body 为 SGUP1 签名包）→ {"ok":true,"status":"restarting","version":…,"prev_version":…}
#   校验 Ed25519 签名/SHA-256/平台/版本并自检，原子替换后重启；健康检查失败自动回滚；通话中 409
# 0.9.8 新增：
#   POST /api/v1/pair/code（需 token，body 可带 {"ttl_seconds":300}，范围 60–3600，默认 600）
#                    → {"code":"6位数字","expires_at":unix,"expires_in":秒}；与命令行 simgated pair 等效，8443 后台「生成配对码」按钮调用它
# 0.9.7 新增：
#   GET /api/v1/status（带 token）→ "battery":{"present":true,"percent":…,"charging":…,"plugged":…}
#   GET /api/v1/sim    → {"sim":{"active":0|1,"dual_sim":…,"slots":[{card,name,present,active}…]}}
#   POST /api/v1/sms   → {"to":"10086","text":"测试","card":1}（指定卡二，不切数据卡）

# 日志无启动错误
logread -e simgated | tail -20

# 音频配置
uci show e5-audio                          # enabled='1' volume='5' call_volume='15'
uci show e5-plugin-phone | grep ring       # ring_sound='0'
uci show e5-notify | grep -E 'sound|vibrate'  # sound='0' vibrate='1'

# 带 token 看诊断（TOKEN 用已配对手机的；只看最近事件）
wget -qO- --header="Authorization: Bearer $TOKEN" \
  "http://127.0.0.1:8080/api/v1/diag?nc=$RANDOM" | tail -c 1500
```

一通外呼正常时应能在 diag 里看到（顺序即时间）：

```
path ready dir=outgoing state=ringing-out (+0ms)
… opened (+8x ms)
200 sent at +8x ms
```

以及 `stalls=0`、没有 `recycle(...)`。拨 10086/10010 时响铃期 `downlink` 约 0.1 s 内 200 并带 RMS 非零的采样段；通话中看混音器（`amixer`）应保持 `VBC ADC2 DG Set=0,0` 与 `aw87xxx_profile_switch_0=3`（Off），而 `VBC DAC1 DSP MDG Set=0,1024`、`VBC_DL_MUTE=0`、`Speaker Mute=off`、`Earpiece Mute=off` 保持厂商值（下行静音控件会把采集也静掉，不要动）；内核日志能看到 `aw87xxx_profile_switch_put: set profile [Off]`，diag 在下行/上行正常时没有 `guard: re-applied`。挂断后 `VBC ADC2 DG Set` 恢复 24,24、功放保持 Off。

## 7. 容易踩的坑

- **上传**：设备没有 `base64`，用 `openssl enc -base64 -d -A`（`-A` 不能少）；写文件用 `plink "cat > 文件"` 重定向，别指望 sftp-server。
- **don't**：不要手动停 `e5-voice-audio`；不要在通话前/场景未就绪时手动开 `hw:0,9/18/5`——DSP 会卡死只能重启。simgated 自己会在 `ringing-out`/`active` 后才开。
- **`call_volume` 是 uci 配置项**：驱动读它并由厂商脚本生效；运行时控件 `VBC_VOLUME` 是只读的（`cset` 返回 `Operation not permitted`），别去改它。
- **升级后先看 `uci show e5-audio`**：安装器保留 `/etc/config`，正常情况下不需要重设；若被固件重置，安装脚本会再写一次。
- **备份 tar 含敏感信息**（`state.json`、`ca.key`、全量 `/etc/config` 含 OpenClash 订阅）：只留在设备 `/etc/e5/`，**不要提交仓库**。
- **磁盘**：备份 tar 约 6.5 MB（含 12 MB 的 simgated 压缩后 + 全量 `/etc/config`）；`/etc/simgate` 里若残留早期手工部署的 `simgated.bak.old` / `simgated.bak.prev`（各约 8 MB）会涨到 13 MB 左右，删掉即可，部署脚本不产生这类文件。
- **设备端 `sleep` 不支持小数**：写设备脚本别用 `sleep 0.5`。
- **`/api/v1/diag` 有缓存**：查询时带个随机参数（`?nc=...`）+ `Cache-Control: no-cache`。
