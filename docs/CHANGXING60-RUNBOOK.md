# 畅行60 刷机 / 升级 / 迁移恢复手册

> 记录当前设备的完整定制状态与恢复步骤，避免升级固件、重刷或给另一台畅行60部署时遗漏。
> 记录时间：2026-12-26，2026-12-31 更新（设备端 v0.9.6：同一 PWA 重新配对自动顶替旧客户端（`instance` 字段）；设备端 v0.9.5：8443 收到明文 HTTP（漏写 `https://`）自动 302 到同路径 HTTPS；设备端 v0.9.4：来电 Web Push（`simgated` 自生成 VAPID + aes128gcm，主屏 PWA 页面未打开也能收到来电通知）；iOS v0.9.10 build 53：挂断响应修复——点挂断立即「正在挂断…」、结束后「通话已结束」约 0.8 s 过渡、按键按压反馈、通话页关闭后 1 s 内屏蔽拨号呼叫键防误触重拨；2026-12-30 更新（iOS v0.9.9 build 51：免提响度提升——扬声器模式下下行增益目标 RMS 0.16→0.32、上限 6×→14×（约 +6 dB），`dl` 日志新增 `spk=`）；2026-12-28 更新（设备端 v0.9.3：通话期间设备本体静音（麦克风 `VBC ADC2`=0,0 + 功放 `aw87xxx_profile_switch_0`=Off，场景就绪后才关功放；guard 30 ms/250 ms 重压）；此前 v0.9.1：幂等发送/拨号 + P0 安全加固；iOS v0.9.8 build 49：iPhone Duo 适配 + 来电接听/上行音频修复 + 杂音治理 + 日志导出）。设备端装/升/回滚细节见 [`DEVICE-DEPLOY.md`](DEVICE-DEPLOY.md)。

## 1. 当前设备基线

| 项 | 值 |
|---|---|
| 设备 | ZTE 7552N 畅行60（e5root，双槽） |
| 固件 | `changxing60-r20261224.165618-gd5664e78-s70133a4f`（OpenWrt 25.12.5 / apk） |
| 内核 | `6.18.54-changxing60-bringup4` |
| 主机名 / 热点 | `Changxing-60` / `Changxing60-OpenWrt`（密码 `12345678`） |
| 设备地址 | `192.168.9.1`（USB NCM 时为 `192.168.9.2/24`；热点 LAN 也是同网段） |
| 登录 | SSH / LuCI / ttyd 均为 `root` / `root`；ttyd `:7681` |
| 已装组件 | SIMGate 守护 + OpenClash（手动部署，apk 库无记录）+ e5 静音配置 + 防火墙 wan 区修正 |

### 1.1 本机改过的配置（都在 `/etc/config`，安装器升级会保留）

| 文件 | 改动 | 原因 |
|---|---|---|
| `firewall` | `wan` 区 `network` 必须含 `wan`、`wan_6`、`wan_cell`、`wan_wifi`；`masq=1` | fw4 只有 zone 匹配到实际上行接口才有 NAT/转发；缺 `wan_cell`/`wan_wifi` 时 WiFi 客户端「连上但没网」 |
| `dhcp` | 运行 OpenClash 时为 `noresolv=1`、`server=127.0.0.1#7874` | 这是 OpenClash 正常行为；**OpenClash 不在时这两项会导致全设备 DNS 超时**，见 §3.4 |
| `e5-plugin-phone` | `settings.ring_sound=0`、`ring_tone=call` | 关掉设备本体来电铃声，只让 iPhone 响 |
| `e5-notify` | `sms.sound=0`（`vibrate=1` 保留） | 关掉设备本体短信提示音 |
| `openclash` | `enable=1`、`config_path=/etc/openclash/config/kitty.yaml`、`smart_enable=1` 等 | OpenClash 运行时配置（含订阅与密钥，**不入库**） |
| `network` | `wan_cell`（modemmanager，`device=unisoc-sipc`，metric 10）、`wan_wifi`（dhcp，metric 20） | 插卡/中继双上行；**保留 `wan_cell`/`wan_wifi` 命名**，兼容既有脚本 |

### 1.2 设备上的持久备份（`/etc/e5` 在安装器保留清单内）

| 文件 | 大小 | 内容 |
|---|---|---|
| `/etc/e5/simgate-backup.tar.gz` | 4,380,011 B（2026-01-02 升级 --backup 刷新；含 0.9.8 二进制；`/etc/simgate` 已清理掉早期手工部署的 `simgated.bak.old` / `simgated.bak.prev`） | `etc/config/` 全部、`etc/simgate/`（`state.json` + `tls/` CA 与证书）、`etc/sysupgrade.conf`、`etc/init.d/simgated`、`etc/rc.d/S95simgated`、`etc/rc.d/K10simgated`、`usr/bin/simgated` |
| `/etc/e5/openclash-backup.tar.gz` | 22.7 MB | `etc/openclash/`（内核 `core/clash_meta`、`config/kitty.yaml`、自定义规则等）、`etc/config/openclash`、`etc/init.d/openclash` |
| `/etc/e5/ufi-backup.tar.gz` | 124.5 KB | UFI-TOOLS 插件的 `etc/config/ufi_tools`、`etc/ufi-tools/`、`etc/init.d/ufi-tools`、rc.d 链接、**补丁版** `main.js`/`index.html`、`socket.so`（详见 [`DEVICE-FLASH-RESTORE.md`](DEVICE-FLASH-RESTORE.md)） |
| `/etc/e5/ufi-tools-1.3.3-r15.apk` / `ufi-patch-1.3.3.py` | 3.2 MB / — | UFI-TOOLS 1.3.3-r15 离线安装包（同 Release `vendor-ufi-tools-1.3.3-r15`）与其前端 QCI 补丁脚本（幂等） |

> 注意：OpenClash 的 `/etc/openclash/clash` 软链是备份之后才补的，**不在 tar 里**；rootfs 侧的
> `/usr/share/openclash`、`/usr/lib/lua/luci/controller/openclash.lua`、`/www/luci-static/resources/openclash`
> 也不在 tar 里（来自 `openclash.ipk` 的 `data.tar.gz`），升级后需重装。
>
> 这两个 tar 含隐私（订阅、代理密码、SIMGate 客户端令牌/私钥），**不要提交到公开仓库**；建议另存一份到本机离线。

### 1.3 SIMGate 运行信息

- 二进制：`/usr/bin/simgated`（linux/arm64，Go 交叉编译 `CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags="-s -w" -o /tmp/simgated.new ./cmd/simgated`；当前版本 0.9.8（2026-01-02 安装，md5 `0f2121cec85f6b81ab6b6fc08243ccfc`，旧 0.9.7 备份 `/root/simgated.prev-7c5623481c3df1da20105b23681a37c4`，旧 0.9.6 备份 `/root/simgated.prev-8583751d5188b3905522f3e5220389d3`），`simgated version` 可核对；`/etc/simgate/webpush/` 存 VAPID 密钥与订阅）
- 安装/升级/回滚：`deploy/install-e5.sh`（设备上 `sh /tmp/install-e5.sh /tmp/simgated.new --backup`；`--rollback` 回滚到 `/root/simgated.prev-<md5>`），上传与验收步骤见 [`DEVICE-DEPLOY.md`](DEVICE-DEPLOY.md)
- 音频配置 `/etc/config/e5-audio`：`enabled='1'`、`volume='5'`、`call_volume='15'`（通话最大音量；`volume` 为媒体/铃声档），安装脚本会写；升级后 `uci show e5-audio` 核对
- 启动脚本：`/etc/init.d/simgated`（procd，`START=95`，开机自启 `S95simgated`），实际命令：
  ```
  /usr/bin/simgated -modem e5 -listen 0.0.0.0:8080 -state /etc/simgate -name "Changxing-60" -mdns=false
  ```
- 同进程同时监听 HTTPS `:8443`（本地 CA 在 `/etc/simgate/tls/`：`ca.crt`、`ca.key`、`server.crt`、`server.key`；SAN 变化或 30 天内过期会自动签服务器证书，CA 不变）
- 状态/配对客户端：`/etc/simgate/state.json`（恢复它旧配对继续有效，iOS 无需重新信任 CA）
- 引导页：`http://192.168.9.1:8080/setup`；API：`:8080`；HTTPS：`:8443`
- 生成配对码：`/usr/bin/simgated pair -ttl 3600`（默认 120 秒）；已配对后可免命令行——打开 8443 后台「设备 → 已配对客户端 → 生成配对码」，或 App 内「设置 → 设备后台 → SIMGate 设备页」点同一按钮（`POST /api/v1/pair/code`，v0.9.8+）
- 日志：`logread -e simgated`
- 诊断：`GET /api/v1/diag`（需 token）

### 1.4 OpenClash 运行信息

- 手动部署：apk 数据库**没有** `luci-app-openclash` 记录，`apk upgrade` 不会更新它，重刷必丢 rootfs 文件。
- 依赖：`ruby ruby-yaml unzip luci-compat luci-lua-runtime`（实际解析约 402 个包）
- 内核：`/etc/openclash/core/clash_meta`（Mihomo Meta `alpha-smart-gdaf3ad0`）；必须存在软链
  `/etc/openclash/clash -> /etc/openclash/core/clash_meta`
- 配置：`/etc/openclash/config/kitty.yaml`（订阅）与启用配置 `/etc/openclash/kitty.yaml`
- 开机自启：`S99openclash`；Dashboard `:9090`；代理 `:7890`；透明代理/DNS 劫持 `:7874` / `:7892`
- 每次启动会把 `dhcp` 的 `noresolv/server` 与 `firewall.openclash` include 写回，属正常现象。

### 1.5 iOS App

- 源码 `ios/`，CI `.github/workflows/ios.yml`（`macos-15-intel`）打未签名 IPA，版本 `MARKETING_VERSION` 在 pbxproj，构建号 = Actions run 序号。
- 当前发布：**v0.9.17 build 69（修复上一通打开扬声器后下一通有时默认仍是扬声器：仅活动通话内采用系统路由；此前 v0.9.16 CallKit 系统通话界面的「拨号键盘」「扬声器」修复：supportsDTMF=true + CXPlayDTMFCallAction 转发 DTMF；routeChange 同步系统扬声器路由；此前 v0.9.15 多设备配对记忆与切换、v0.9.14 配对页不再显示热点口令、v0.9.13 拨号/通话页设备电量、短信卡1/卡2 选择，v0.9.12 设备后台内嵌，v0.9.11 配对带实例 ID；设备端二进制 0.9.8（电量 / 双卡短信接口 / LYM-10K 音频支持 / 后台一键出码接口）已装到畅行60（2026-01-02），另装有 UFI-TOOLS 1.3.3-r15 插件）** — https://github.com/k0ngl0ng/simgate/releases/tag/v0.9.17
- 本地 IPA 存档：`SIMGate-unsigned-ipa/SIMGate-0.9.17-build69.ipa`（1,596,570 B，md5 `76aa46ed0e96a4bbc00d0d98f313e949`；已被 `.gitignore` 忽略，只通过 Release 分发）
- Sideloadly 安装时 **Bundle ID 必须保持 `com.simgate.app`**（分享扩展是 `com.simgate.app.share`，改主 ID 扩展装不上）；免费 Apple ID 签名 7 天需重装。

---

## 2. 升级 / 重刷前（先做这 3 步）

```sh
# 1) 确认持久备份存在（没有就先做出来）
ls -lh /etc/e5/*.tar.gz

# 2) 记下当前关键配置哈希，升级后对比是否保留
sha256sum /etc/config/firewall /etc/config/dhcp /etc/config/e5-plugin-phone \
          /etc/config/e5-notify /etc/config/openclash > /tmp/before.sha256

# 3) 把备份拷到本机留底（pscp 若报 sftp-server 不存在，用 plink 重定向）
#    plink -pw root root@192.168.9.1 "cat /etc/e5/simgate-backup.tar.gz"   > simgate-backup.tar.gz
#    plink -pw root root@192.168.9.1 "cat /etc/e5/openclash-backup.tar.gz" > openclash-backup.tar.gz
```

若备份不存在，重做：

```sh
# SIMGate（含全部 /etc/config 快照）
tar -czf /etc/e5/simgate-backup.tar.gz \
    etc/config etc/simgate etc/sysupgrade.conf \
    etc/init.d/simgated etc/rc.d/S95simgated etc/rc.d/K10simgated usr/bin/simgated

# OpenClash（配置 + 内核 + 启停脚本；不含 rootfs 侧文件）
tar -czf /etc/e5/openclash-backup.tar.gz \
    etc/openclash etc/config/openclash etc/init.d/openclash
```

### 升级固件（桌面安装器）

- 工具：workspace `cx60/OpenWrt-Installer.py`（或 `OpenWrt-Installer.exe`、手机端 `OpenWrt-Tools.apk` 同入口）。
- 本机 Python 依赖：`pip install --user paramiko`；运行建议 `PYTHONIOENCODING=utf-8`、`E5_TELNET_PASS=root`。
- 命令：`python OpenWrt-Installer.py --update -y --no-pause`（选择固件 zip，如 `changxing60-openwrt-25.12.5-r20261224.165618-...zip`）。
- `/sbin/sysupgrade` 是作者改写的 wrapper，拒绝刷写，不要直接 `sysupgrade`。
- 安装器 `--update` 的保留清单是**写死在 `files/device-stage-part-update.sh` / `device-install-image.sh` 里的**：
  `etc/config etc/shadow etc/passwd etc/group etc/dropbear etc/e5 etc/e5linux etc/uhttpd.crt/key etc/vnstat etc/e5-infoscreen etc/e5-sms etc/unisoc-modem etc/e5-sounds etc/e5-cpu-voltage.json etc/bluetooth`
  —— **不读 `/etc/sysupgrade.conf`**。
- 因此升级必然丢失：`/etc/simgate`、`/usr/bin/simgated`、`/etc/init.d/simgated`、`/etc/rc.d/S95simgated`、`/etc/sysupgrade.conf`，以及 OpenClash 的 rootfs 文件与 `/etc/init.d/openclash`；`/etc/config/*` 和 `/etc/e5/*.tar.gz` 保留。UFI-TOOLS 同理：`/usr/bin/ufi-vroot`、`/usr/libexec/ufi-tools/`、`/usr/share/ufi_tools`、`/usr/share/ufi-tools/`、`/etc/ufi-tools/`、`/etc/init.d/ufi-tools`、`/opt/ufi-tools/`、`ucode-mod-socket` 都会丢（`/etc/config/ufi_tools` 保留）。恢复见 [`DEVICE-FLASH-RESTORE.md`](DEVICE-FLASH-RESTORE.md) §3。

---

## 3. 升级后恢复清单（按顺序执行）

### 3.1 检查固件与保留项

```sh
uname -a; grep -E "DISTRIB_(RELEASE|REVISION)" /etc/openwrt_release
ls -lh /etc/e5/*.tar.gz
sha256sum -c /tmp/before.sha256   # 若有保存，应全部 OK（dhcp 若 OpenClash 已启动可能不同）
uci show firewall | grep -A3 "zone\[1\]"   # 确认 wan zone 仍含 wan_cell wan_wifi
cat /etc/config/e5-plugin-phone; uci show e5-notify | grep -E "sound|vibrate"
```

### 3.2 恢复 SIMGate（从 `/etc/e5/simgate-backup.tar.gz` 选择性解包）

```sh
tar -xzf /etc/e5/simgate-backup.tar.gz -C / \
    etc/simgate etc/sysupgrade.conf \
    etc/init.d/simgated etc/rc.d/S95simgated etc/rc.d/K10simgated usr/bin/simgated
chmod +x /usr/bin/simgated /etc/init.d/simgated
/etc/init.d/simgated enable
/etc/init.d/simgated start
sleep 1; logread -e simgated | tail -20
```

> **不要整包 `tar -xzf ... -C /`**：包里有 `etc/config/` 快照，整包解压会把之后的配置（如新的 OpenClash 配置）覆盖回备份时状态。

验证：

```sh
ps w | grep simgated
curl -s http://127.0.0.1:8080/api/v1/info
curl -s -o /dev/null -w '%{http_code}\n' https://127.0.0.1:8443/setup
# 旧客户端令牌有效（把 TOKEN 换成手机/PC 的）
curl -s -H "Authorization: Bearer $TOKEN" http://192.168.9.1:8080/api/v1/status
```

旧 CA 和 `state.json` 都恢复了 → iPhone 无需重新装证书，直接打开 App 可用。

> 这里只解 `etc/simgate`（状态 + CA）；**二进制与启动脚本别用 tar 里的旧版**：按 [`DEVICE-DEPLOY.md`](DEVICE-DEPLOY.md) §1–§3 编译/上传并用 `deploy/install-e5.sh` 安装当前版本（会补回 `/etc/init.d/simgated`、`e5-audio` 配置、`/etc/sysupgrade.conf` 并刷新 tar）。tar 里同时有 `etc/config` 快照，解包时不要带上它（会覆盖升级后的配置）。

### 3.3 恢复 OpenClash

`/etc/config/openclash` 已在（升级保留），但 rootfs 文件没了，需要按下面顺序重建：

```sh
# a) 依赖（提示已安装就跳过）
apk update && apk add ruby ruby-yaml unzip luci-compat luci-lua-runtime

# b) 从 openclash.ipk 解出 data.tar.gz 并铺到根（workspace: cx60/oc/openclash.ipk，用 plink cat 上传到 /tmp）
cd /tmp && rm -rf ocpkg && mkdir ocpkg && cd ocpkg
tar -xzf /tmp/openclash.ipk 2>/dev/null || tar -xzf /tmp/openclash.ipk ./data.tar.gz
# 若 data.tar.gz 内含 etc/config/openclash，先备份现有配置再铺
cp /etc/config/openclash /tmp/openclash.config.keep 2>/dev/null
tar -xzf data.tar.gz -C /
cp /tmp/openclash.config.keep /etc/config/openclash 2>/dev/null

# c) 从备份恢复配置、内核、规则（覆盖 /etc/openclash 与 init.d）
tar -xzf /etc/e5/openclash-backup.tar.gz -C / etc/openclash etc/config/openclash etc/init.d/openclash

# d) 补软链（备份里没有）
ln -sf /etc/openclash/core/clash_meta /etc/openclash/clash

# e) 启停
chmod +x /etc/init.d/openclash /etc/openclash/core/clash_meta
/etc/init.d/openclash enable
/etc/init.d/openclash start
sleep 3; ps w | grep -E "clash|openclash"
```

验证：

```sh
netstat -lntp 2>/dev/null | grep -E ":(7890|7892|7874|9090)\b"
# 代理实际可用（账号密码见 /etc/config/openclash 的 authentication；此处不写明文）
curl -s -o /dev/null -w '%{http_code}\n' -x http://Clash:<密码>@127.0.0.1:7890 https://www.google.com
nft list ruleset | grep -c openclash       # 透明代理规则存在（>0）
# LuCI 能看到 OpenClash 菜单（登录后）；若菜单 404：
rm -f /tmp/luci-indexcache* /tmp/luci-modulecache/* 2>/dev/null
/etc/init.d/rpcd restart; /etc/init.d/uhttpd restart
```

### 3.4 防火墙 / DNS（升级后最容易踩的两个坑）

```sh
# 防火墙 wan 区必须匹配实际接口
uci show firewall | grep -A4 "zone\[1\]"
# 期望 network='wan' 'wan_6' 'wan_cell' 'wan_wifi'，masq='1'；不对就补：
#   uci add_list firewall.@zone[1].network='wan_cell'
#   uci add_list firewall.@zone[1].network='wan_wifi'
#   uci set firewall.@zone[1].masq='1'; uci commit firewall; /etc/init.d/firewall restart
fw4 check
```

**DNS 死端口陷阱**：如果 OpenClash 没启动/已被移除，而 `dhcp` 里仍有 `noresolv=1` + `server=127.0.0.1#7874`，dnsmasq 会把所有查询转给无人监听的 7874，表现为「WiFi 连上但全部超时」：

```sh
# 方案 A：启动 OpenClash（运行时会自己接管 DNS）
# 方案 B：暂时不用 OpenClash，清掉劫持
uci -q delete dhcp.@dnsmasq[0].noresolv
uci -q delete dhcp.@dnsmasq[0].server
uci set dhcp.@dnsmasq[0].resolvfile='/tmp/resolv.conf.d/resolv.conf.auto'
uci commit dhcp; /etc/init.d/dnsmasq restart
# 同时清理 OpenClash 的防火墙 include 残留（若 OpenClash 没在跑）
uci -q delete firewall.openclash; uci commit firewall; /etc/init.d/firewall restart
```

自检：`nslookup baidu.com 192.168.9.1`、`ping -c1 223.5.5.5`、从手机浏览器打开网页。

### 3.5 端到端验收

```sh
# 设备侧
/usr/bin/simgated version
curl -s http://127.0.0.1:8080/api/v1/info
mmcli -m 0 --signal-get 2>/dev/null | head -3       # 有卡时应有信号
# 通话流程（把 TOKEN 换成有效的）
curl -s -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
     -d '{"to":"10010"}' http://192.168.9.1:8080/api/v1/call
# 接通后查 status 拿 call id，发 DTMF 1，再挂断
curl -s -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
     -d '{"id":"<call-id>","digit":"1"}' http://192.168.9.1:8080/api/v1/call/dtmf
curl -s -X POST -H "Authorization: Bearer $TOKEN" \
     "http://192.168.9.1:8080/api/v1/call/hangup?id=<call-id>"
```

iPhone 侧：连热点 → 打开 SIMGate → 「设置 → 关于」应为 `0.9.17 / 69`（设备端 `simgated version` 为 0.9.8） → 拨 10010 测双向语音（加密帧，应正常出声）、静音、免提、DTMF 键盘 → 来电测锁屏/后台全屏（CallKit，设置可开关）→ 发一条短信 / 收一条短信 → 联系人页授权读通讯录 → 系统通讯录「共享联系人 → SIMGate」。

---

## 4. 给另一台畅行60从零部署

> 从 root（BROM + Magisk）、刷 OpenWrt、部署 simgated/UFI 到 iPhone 配对的完整逐条命令、全部文件与下载链接见 [`FROM-ROOT-TO-SIMGATE.md`](FROM-ROOT-TO-SIMGATE.md)；本节只是要点索引。

1. **刷 OpenWrt**：用 `OpenWrt-Installer.py`（桌面/手机安装器）选固件 zip 走 `--reinstall-part` / `--part`；槽位由安装器按 `ro.boot.slot_suffix` 动态判定；BROM 解锁、清 userdata 后需重新开 USB 调试并授权 Magisk（详见 `cx60/START-HERE.md`）。
2. **基础**：确认热点/LAN `192.168.9.1`、SSH root、`wan_cell`/`wan_wifi` 命名；补防火墙 wan 区（§3.4）。
3. **OpenClash**：按 §3.3 从 `cx60/oc/openclash.ipk` + 自己的订阅（`kitty.yaml` 不入库，需自行导出/导入）部署；补依赖与软链；导入后确认 `enable=1`、`smart_enable=1`。
4. **e5 本机静音**：写 `/etc/config/e5-plugin-phone`（`ring_sound=0`、`ring_tone=call`）与 `/etc/config/e5-notify`（`sms.sound=0`、`vibrate=1`）。
5. **SIMGate**：按 [`DEVICE-DEPLOY.md`](DEVICE-DEPLOY.md) §1–§3 编译（`CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -o /tmp/simgated.new ./cmd/simgated`）、上传二进制 + `deploy/install-e5.sh` + `deploy/simgated-e5.init`；设备上 `sh /tmp/install-e5.sh /tmp/simgated.new --backup`（自动装到 `/usr/bin/simgated`、写 `/etc/init.d/simgated`（按需改 `-name`）、设 `e5-audio`/`e5-plugin-phone`/`e5-notify`、补 `/etc/sysupgrade.conf`、启动并验证）。然后 `simgated pair -ttl 3600` 生成配对码。
6. **持久备份**：按 §2 生成 `/etc/e5/simgate-backup.tar.gz` 与 `/etc/e5/openclash-backup.tar.gz`（新设备的 CA/令牌不同，不要直接套用旧设备的备份，除非就是想克隆旧设备 —— 克隆后旧 iPhone 的 App 直接可用）。
7. **iPhone**：装 Release 页的 `SIMGate-<ver>-build<N>.ipa`（Sideloadly，Bundle ID `com.simgate.app`；当前 `SIMGate-0.9.17-build69.ipa`）→ 连新设备热点 → 打开 App 引导/配对。**新设备是新 CA**：需按 App 提示重新信任（旧的 `SIMGate Local CA` 描述文件删掉再装新的），并重新配对。

---

## 5. 易遗漏点速查

- [ ] 安装器升级**不读** `/etc/sysupgrade.conf`；真正兜底的是 `/etc/e5/*.tar.gz`（因为 `/etc/e5` 在保留清单里）。
- [ ] 升级后 `/etc/simgate`、`/usr/bin/simgated`、`/etc/init.d/simgated` 一定没了 → 从 tar 选择性恢复并 `enable`。
- [ ] OpenClash 配置在，但 **rootfs 文件 + init.d + clash 软链**不在 → 需重装 ipk 文件层 + `ln -sf` + `apk add` 依赖。
- [ ] 防火墙 `wan` 区缺 `wan_cell`/`wan_wifi` → 有信号但客户端没网（NAT 不生效）。
- [ ] OpenClash 未运行时 `dhcp` 的 `noresolv=1` / `127.0.0.1#7874` 会让全设备 DNS 超时。
- [ ] OpenClash 手动安装不在 apk 库，升级不会跟随；每次固件升级后重装。
- [ ] 不要手动停 `e5-voice-audio` 或乱开 `hw:0,9/18/5`，DSP 卡死只能重启。
- [ ] Sideloadly 的 Bundle ID 保持 `com.simgate.app`；免费签名 7 天过期需重装（配对状态保留）。
- [ ] 旧设备换新设备（非克隆）：新 CA 要重新信任并重新配对；SIMGate token/配对码从新设备 `simgated pair` 取。
- [ ] `/etc/e5/*.tar.gz`、`kitty.yaml`、OpenClash 密码、SIMGate `state.json`/`ca.key` 均含敏感信息，**不要进公开仓库**。
- [ ] 升级后核对 `/etc/config/e5-audio`（`call_volume='15'`、`volume='5'`）；不对就重跑 `deploy/install-e5.sh` 或 `uci set`。
- [ ] 升级/恢复后 `simgated version` 应为 `0.9.6`、`GET /api/v1/info` `version` 一致且 `features.audio_enc=true`、`features.idempotency=true`；二进制别用 tar 里的旧备份。
- [ ] 本机工作区资料：`cx60/oc/openclash.ipk`、`cx60/OpenWrt-Installer.py`、`cx60/files/`（安装器脚本与保留清单）、`cx60/START-HERE.md`、`bk-first/bk-first.tar.gz`（旧设备备份）、`simgate/SIMGate-unsigned-ipa/`（IPA 存档）。
