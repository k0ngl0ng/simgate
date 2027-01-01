# 畅行60 设备服务清单与刷写 / 更新恢复（simgated + UFI-TOOLS）

> 快照：2026-12-31。给「另一台畅行60」部署，或本机固件更新 / 整机重刷之后对照恢复用。
> **新机从 root、刷 OpenWrt 到部署 SIMGate 的完整步骤见 [`FROM-ROOT-TO-SIMGATE.md`](FROM-ROOT-TO-SIMGATE.md)（含全部路径与链接）**。
> 相关：[`DEVICE-DEPLOY.md`](DEVICE-DEPLOY.md)（simgated 编译 / 上传 / 安装 / 回滚）、[`CHANGXING60-RUNBOOK.md`](CHANGXING60-RUNBOOK.md)（刷机、OpenClash、网络、防火墙）、[`CHANGES-2026-12-31.md`](CHANGES-2026-12-31.md)（当日变更）、[`../ios/README.md`](../ios/README.md)（iOS App）。

## 0. 先回答：更新会把服务覆盖掉吗？

**会**，分两种操作：

| 操作 | 保留 | 丢失（要按本文恢复） |
|---|---|---|
| 桌面安装器 `--update`（`OpenWrt-Installer.py`，日常固件更新） | 写死在安装器里的白名单：`/etc/config/*`、`/etc/e5/*`、`/etc/dropbear`、`/etc/shadow` 等（**不读 `/etc/sysupgrade.conf`**） | `/usr/bin/simgated`、`/etc/init.d/simgated`、`/etc/rc.d/S95simgated`、`/etc/simgate/`（配对令牌 + 本地 CA + Web Push 密钥/订阅）；UFI 的 `/usr/bin/ufi-vroot`、`/usr/libexec/ufi-tools/`、`/usr/share/ucode/ufi_tools/`、`/usr/share/ufi-tools/`（含前端补丁）、`/usr/share/luci/menu.d/luci-app-ufi-tools.json`、`/usr/share/rpcd/acl.d/luci-app-ufi-tools.json`、`/etc/init.d/ufi-tools`、`/etc/rc.d/S92ufi-tools`、`/etc/rc.d/K15ufi-tools`、`/etc/ufi-tools/`（登录态/任务/上传）、`/opt/ufi-tools/`（可重建）、`/usr/lib/ucode/socket.so`（`ucode-mod-socket`） |
| 整机重刷 / 全盘镜像（不保留数据） | 无 | **全部**，包括 `/etc/e5`；只能从 PC 留底 + 仓库重新部署（§4），手机端要重新信任 CA + 重新配对 |

**好消息**：重装所需的东西已经提前放进 `/etc/e5/`（`/etc/e5` 属于安装器保留目录，`--update` 后仍在）：

| 文件（`/etc/e5/`） | 大小（2026-12-31 生成） | 内容 |
|---|---|---|
| `simgate-backup.tar.gz` | 4,378,842 B（2026-01-02 刷新） | `etc/config/` 全量快照、`etc/simgate/`（state + tls + webpush）、`etc/init.d/simgated`、`etc/rc.d/*simgated`、`usr/bin/simgated`(0.9.7)、`etc/sysupgrade.conf` |
| `ufi-backup.tar.gz` | 124.5 KB | `etc/config/ufi_tools`、`etc/ufi-tools/`（state.json、uploads）、`etc/init.d/ufi-tools`、`etc/rc.d/S92ufi-tools`、`etc/rc.d/K15ufi-tools`、**补丁后**的 `usr/share/ufi-tools/www/script/main.js` 与 `index.html`、`usr/lib/ucode/socket.so`、`lib/apk/packages/ucode-mod-socket.list` |
| `ufi-tools-1.3.3-r15.apk` | 3,384,213 B（sha256 `ffd260f3…aa3df2`，同 GitHub Release `vendor-ufi-tools-1.3.3-r15`） | 第三方插件安装包（aarch64_generic） |
| `ufi-patch-1.3.3.py` | — | 幂等补丁脚本（`deploy/ufi/patch_ufi_133.py` 的设备副本），重装/升级插件后重打 QCI 适配补丁 |
| `openclash-backup.tar.gz` | 23,777,818 B | OpenClash（见 RUNBOOK §1.4，不在本文范围） |

> 备份 `ufi-backup.tar.gz` 只对 **1.3.3-r15** 这个版本的前端补丁有效；插件换了版本要重跑补丁脚本，不要直接套旧 main.js。

## 1. 设备当前自装组件清单（2026-12-31）

### 1.1 simgated（设备端 0.9.7；2026-01-02 升级）

| 项 | 路径 / 值 | `--update` 后 |
|---|---|---|
| 二进制 | `/usr/bin/simgated`（linux/arm64，Go `CGO_ENABLED=0` 交叉编译） | 丢 |
| 启动脚本 | `/etc/init.d/simgated`（procd，`START=95`）+ `/etc/rc.d/S95simgated`、`K10simgated` | 丢 |
| 实际命令 | `/usr/bin/simgated -modem e5 -listen 0.0.0.0:8080 -state /etc/simgate -name "Changxing-60" -mdns=false` | — |
| 状态 / 配对 | `/etc/simgate/state.json`（设备 ID、客户端 token 哈希，含 `instance` 字段） | 丢（从 simgate-backup 恢复） |
| 本地 CA + HTTPS | `/etc/simgate/tls/{ca.crt,ca.key,server.crt,server.key}`；`:8443`（明文 HTTP 进来会 302 到 https） | 丢（恢复后旧手机不用重新信任） |
| Web Push | `/etc/simgate/webpush/{vapid.key,subscriptions.json}`；`/api/v1/push/*` | 丢（恢复后订阅与 VAPID 不变，PWA 不用重订） |
| 备份 | 每次 `install-e5.sh --backup` 刷新 `/etc/e5/simgate-backup.tar.gz` | 保留 |
| 端口 | 8080（HTTP API + WebUI）、8443（HTTPS） | — |
| 重装 | 见 `DEVICE-DEPLOY.md` §1–§3（`sh /tmp/install-e5.sh /tmp/simgated.new --backup`） | — |

### 1.2 UFI-TOOLS（插件 1.3.3-r15，第三方 GPL-3.0-or-later）

来源：`kanoqwq/ufi_tools_openwrt_plugin` 的 CI 产物 `ufi-tools-1.3.3-r15-aarch64_generic`，已存档到 Release `vendor-ufi-tools-1.3.3-r15`。
架构：`aarch64_generic`，OpenWrt 25.12.5 的 `apk`；安装命令 `apk add --allow-untrusted --no-network <apk>`（离线）。
额外依赖：**`ucode-mod-socket`**（固件没自带，装时从 `downloads.openwrt.org` 25.12.5 源 `apk update && apk add ucode-mod-socket`，版本 `2026.07.09~b885dd0f-r5`，文件 `usr/lib/ucode/socket.so`）。

| 项 | 路径 / 值 |
|---|---|
| 页面 / API | `http://192.168.9.1:2333/`（插件自带的 uhttpd 实例，非系统 uhttpd），登录口令初始 `admin` |
| 开机自启 | `/etc/init.d/ufi-tools`（`START=92/STOP=15`）+ `/etc/rc.d/S92ufi-tools`、`K15ufi-tools`；LuCI「服务 → UFI-TOOLS」 |
| 配置 | `/etc/config/ufi_tools`（`enabled=1`、`port=2333`、`default_password=admin`、`token_enabled=1`、`vroot_dir=/opt/ufi-tools/vroot`） |
| 运行态 / 登录 | `/etc/ufi-tools/state.json`（`login_token` = `sha256(口令)`，当前为 admin 的哈希 `8c6976e5…a918`，`is_weak_token:true`）、`/etc/ufi-tools/uploads/`、`/opt/ufi-tools/vroot/`、`/run/ufi-tools/` |
| 程序文件 | `apk info -L ufi-tools` 可看全量。要点：`/usr/bin/ufi-vroot`、`/usr/libexec/ufi-tools/{daemon.uc,vroot-mgr,bin/{busybox,toybox},bionic/…,shims/…}`、`/usr/share/ucode/ufi_tools/*.uc`、`/usr/share/ufi-tools/{api.uc,www/…}`、`/usr/share/luci/menu.d/luci-app-ufi-tools.json`、`/usr/share/rpcd/acl.d/luci-app-ufi-tools.json`、`/etc/uci-defaults/95-ufi-tools` |
| 前端补丁（本机） | 原版发 `AT+CGEQOSRDP=1`，UNISOC UMS9620 回 `Phone failure`。已改 `main.js` 4 处为 `AT+CGEQOSRDP`；重写 `parseCGEQOSRDP()`：遍历所有 `+CGEQOSRDP` 行，跳过 QCI 5（IMS），取数据承载（cid 2）；`index.html` 的 main.js 加 `?p1` 破缓存；原文件备份在同目录 `*.ufi133-orig`。补丁后 sha256：`main.js e6e9275a…3acb`、`index.html 2cee636d…2cc` |
| 重打补丁 | `python3 /etc/e5/ufi-patch-1.3.3.py`（幂等；设备有 Python 3.13） |

### 1.3 与它们相关的厂商配置（都在 `/etc/config`，更新保留）

- `e5-audio`：`enabled=1`、`volume=5`、`call_volume=15`（install-e5.sh 写入）
- `e5-plugin-phone`：`ring_sound=0`、`ring_tone=call`；`e5-notify`：`sms.sound=0`、`vibrate=1`
- `firewall` / `network` / `dhcp` / `openclash`：见 `CHANGXING60-RUNBOOK.md` §1.1

## 2. 升级 / 刷机前：把 `/etc/e5` 的备份拉回 PC 留底

设备 `/etc/e5` 在安装器保留目录里，但**整机重刷会全没**，所以每次升级/刷机前在 PC 上拉一份（设备没有 sftp-server 时用 plink `cat` 重定向）：

```sh
D=192.168.9.1
MSYS_NO_PATHCONV=1 plink -batch -pw root root@$D "cat /etc/e5/simgate-backup.tar.gz" > simgate-backup.tar.gz
MSYS_NO_PATHCONV=1 plink -batch -pw root root@$D "cat /etc/e5/ufi-backup.tar.gz"    > ufi-backup.tar.gz
MSYS_NO_PATHCONV=1 plink -batch -pw root root@$D "cat /etc/e5/ufi-tools-1.3.3-r15.apk" > ufi-tools-1.3.3-r15.apk
MSYS_NO_PATHCONV=1 plink -batch -pw root root@$D "cat /etc/e5/ufi-patch-1.3.3.py"  > ufi-patch-1.3.3.py
```

`ufi-backup.tar.gz` 丢了/需要重建时（设备上，root）：

```sh
cd / && tar -czf /etc/e5/ufi-backup.tar.gz \
  etc/config/ufi_tools etc/ufi-tools etc/init.d/ufi-tools \
  etc/rc.d/S92ufi-tools etc/rc.d/K15ufi-tools \
  usr/share/ufi-tools/www/script/main.js usr/share/ufi-tools/www/index.html \
  usr/lib/ucode/socket.so lib/apk/packages/ucode-mod-socket.list
```

- 这些 tar 含敏感信息（`state.json`、CA 私钥、Web Push 私钥/订阅、OpenClash 订阅），**不要提交到公开仓库**。
- `simgate-backup.tar.gz` 由 `install-e5.sh --backup` 自动刷新（每次装完 simgated 都跑一次）。

## 3. 固件更新（安装器 `--update`）之后恢复

前提：`/etc/e5` 保住了（§0 表）。注意**不要整包解 `/etc/e5/simgate-backup.tar.gz`**——里面有 `etc/config` 快照，整包解会把升级后新配置盖回去。

### 3.0 先看保住了什么

```sh
ls -lh /etc/e5
uci show e5-audio | grep -E 'enabled|volume|call_volume'   # 应仍为 1 / 5 / 15
cat /etc/config/ufi_tools | head -4                       # 应仍在（port 2333）
```

### 3.1 恢复 simgated

按 `DEVICE-DEPLOY.md` §5 或 `CHANGXING60-RUNBOOK.md` §3.2，要点：

```sh
# 1) 先把配对状态 + CA + Web Push 恢复（配对、CA、推送订阅全部原样回来）
tar -xzf /etc/e5/simgate-backup.tar.gz -C / etc/simgate
chmod 700 /etc/simgate/tls /etc/simgate/webpush

# 2) 部署当前版二进制 + 启动脚本（PC 上按 DEVICE-DEPLOY §1–§2 编译上传）
sh /tmp/install-e5.sh /tmp/simgated.new --backup

# 或者：只想先用备份里的版本把服务救活（之后仍应换成当前版）
tar -xzf /etc/e5/simgate-backup.tar.gz -C / usr/bin/simgated etc/init.d/simgated \
  etc/rc.d/S95simgated etc/rc.d/K10simgated
/etc/init.d/simgated enable && /etc/init.d/simgated start
```

验证：`/usr/bin/simgated version`（0.9.7）、`wget -qO- http://127.0.0.1:8080/api/v1/info | head -c 300`；
手机 App、主屏 PWA 的旧 token 继续有效，**不用重新信任 CA 或重新配对**；`/api/v1/push/key` 里 `subs` 与升级前一致。

### 3.2 恢复 UFI-TOOLS

```sh
# 1) 装回依赖（在线：设备要能访问 downloads.openwrt.org；apk 源是 25.12.5）
apk update && apk add ucode-mod-socket
#   若设备此时出不了网：可先从 ufi-backup 解出依赖文件应急（有网后再 apk add 补登记）
#   tar -xzf /etc/e5/ufi-backup.tar.gz -C / usr/lib/ucode/socket.so lib/apk/packages/ucode-mod-socket.list

# 2) 离线安装插件（/etc/e5 里留着的 apk）
apk add --allow-untrusted --no-network /etc/e5/ufi-tools-1.3.3-r15.apk

# 3) 恢复配置 / 登录态 / 补丁版前端（先装包、后解包，覆盖包内的原版 main.js、index.html）
cd / && tar -xzf /etc/e5/ufi-backup.tar.gz -C / \
  etc/config/ufi_tools etc/ufi-tools etc/init.d/ufi-tools \
  etc/rc.d/S92ufi-tools etc/rc.d/K15ufi-tools \
  usr/share/ufi-tools/www/script/main.js usr/share/ufi-tools/www/index.html
chmod +x /etc/init.d/ufi-tools

# 4) 启动
/etc/init.d/ufi-tools enable
/etc/init.d/ufi-tools restart
```

- 若不想解旧 `etc/config/ufi_tools`（想让新固件默认值生效）：跳过它即可，默认也是 2333 端口、口令 admin。
- 若插件被换成了别的版本（不是 1.3.3-r15）：**不要**解旧 `main.js`/`index.html`，改为跑补丁脚本（先看它会打印什么，再强刷页面）：
  `python3 /etc/e5/ufi-patch-1.3.3.py`（幂等；`--revert` 可还原）。
- 页面浏览器缓存：改过 main.js 后手机/电脑强制刷新（`index.html` 里带 `?p1`，PC 上 Ctrl+F5，手机清该站数据）。

### 3.3 验收

```sh
# simgated
/usr/bin/simgated version                                   # simgated 0.9.7
pidof simgated
wget -qO- http://127.0.0.1:8080/api/v1/info | head -c 300
wget -qS -O /dev/null http://127.0.0.1:8443/ 2>&1 | head -3  # 旧书签/明文应 302 到 https

# UFI-TOOLS
/etc/init.d/ufi-tools status
ps w | grep -E 'ufi-vroot|daemon.uc|uhttpd' | grep -v grep
wget -qO- http://127.0.0.1:2333/ | head -c 60
grep -c 'AT+CGEQOSRDP=1' /usr/share/ufi-tools/www/script/main.js   # 期望 0
grep -o 'main.js?p1' /usr/share/ufi-tools/www/index.html          # 期望 1
netstat -lnt | grep -E ':(2333|8080|8443)\b'                      # 三个端口都在
```

浏览器打开 `http://192.168.9.1:2333` → 首页「QCI等级」应显示 `QCI：9 ⬇️ 500Mbps ⬆️ 100Mbps`；
手机 App「设置 → 连接 → 设备后台」两页（8443 设备页 + 2333 UFI 工具台）均可直接打开。

## 4. 另一台畅行60 从零部署 / 整机重刷后（`/etc/e5` 也没有了）

准备（PC 上）：本仓库、当前 iOS Release IPA（`v0.9.12+`）、§2 留底的 `ufi-tools-1.3.3-r15.apk` 与 `ufi-patch-1.3.3.py`（`ufi-backup.tar.gz` 可选用）。

1. **系统**：按 `CHANGXING60-RUNBOOK.md` §4 刷固件并配好 LAN/热点、`wan_cell`/`wan_wifi`、防火墙 `wan` 区（手机能上网的前提）。
2. **自检 e5 部件**：`DEVICE-DEPLOY.md` §0 的命令全部 `ok`，`hw:0,9`/`hw:0,18` 存在。
3. **部署 simgated**：`DEVICE-DEPLOY.md` §1–§3（编译 → 上传 → `sh /tmp/install-e5.sh /tmp/simgated.new --backup`）。
   - 新机**不要**套用旧机的 `/etc/simgate` 或旧 `simgate-backup.tar.gz` 里的 `etc/simgate`（会克隆旧 CA 与旧配对；只有"故意让旧手机直接连新机"才这么干）。
   - 改设备名（`DEVICE-DEPLOY.md` §3「改设备显示名」），生成配对码：`/usr/bin/simgated pair -ttl 3600`。
4. **部署 UFI-TOOLS**（新机）：
   ```sh
   # 把 apk 与补丁脚本上传到 /tmp（从旧机 /etc/e5 拷，或 Release 下载）
   #   https://github.com/k0ngl0ng/simgate/releases/download/vendor-ufi-tools-1.3.3-r15/ufi-tools-1.3.3-r15.apk
   apk update && apk add ucode-mod-socket
   apk add --allow-untrusted --no-network /tmp/ufi-tools-1.3.3-r15.apk
   python3 /tmp/ufi-patch-1.3.3.py       # 打 QCI 适配补丁（幂等）
   /etc/init.d/ufi-tools enable
   /etc/init.d/ufi-tools restart
   ```
   新机默认口令 `admin`（`/etc/ufi-tools/state.json` 生成）；进 `http://<新机IP>:2333` 改成自己的口令。
5. **给新机也留底**（让以后 `--update` 能照 §3 恢复）：
   ```sh
   cp /tmp/ufi-tools-1.3.3-r15.apk /etc/e5/
   cp /tmp/ufi-patch-1.3.3.py /etc/e5/
   cd / && tar -czf /etc/e5/ufi-backup.tar.gz \
     etc/config/ufi_tools etc/ufi-tools etc/init.d/ufi-tools \
     etc/rc.d/S92ufi-tools etc/rc.d/K15ufi-tools \
     usr/share/ufi-tools/www/script/main.js usr/share/ufi-tools/www/index.html \
     usr/lib/ucode/socket.so lib/apk/packages/ucode-mod-socket.list
   ```
6. **iOS App**：Sideloadly 装当前 Release 的 `SIMGate-<ver>-build<N>.ipa`（Bundle ID `com.simgate.app`），配对（新机 = 新 CA，旧的 `SIMGate Local CA` 描述文件先删再装新的）；之后「设置 → 连接 → 设备后台」可直接用。
7. **验收**：§3.3 清单 + 手机拨一通电话（回铃音 / 免提 / 静音 / 挂断后混音器恢复，见 `DEVICE-DEPLOY.md` §6）。

## 5. 注意 / 常见问题

- **固件更新后 `drwx` 权限**：`/etc/simgate`、`/etc/simgate/tls`、`/etc/simgate/webpush` 解包后应为 `700`（`chmod 700 /etc/simgate/tls /etc/simgate/webpush`）。
- **`/etc/ufi-tools/state.json` 丢了怎么办**：重装后回到初始口令 `admin`；在 UFI 页面重新改口令即可。`/etc/ufi-tools` 不在安装器保留目录，所以每次 `--update` 后都会回默认（§3.2 第 3 步解 `etc/ufi-tools` 可以恢复旧口令状态）。
- **UFI 前端补丁为什么必须**：`AT+CGEQOSRDP=1` 在这颗 UNISOC UMS9620 上报 `Phone failure`，不补丁 QCI 栏就是空的；`AT+CGEQOSRDP`（不带 `=1`）才可用。
- **不要用 `/sbin/sysupgrade`**：畅行60 固件里是作者改写的 wrapper，拒绝刷写；升级走桌面安装器（`OpenWrt-Installer.py --update`）。
- **UFI-TOOLS 是 root 级第三方工具台**（重启、锁频、写 AT、切卡等都会直接生效）；进 App 的「设备后台」与浏览器权限一致，无额外隔离。
- **OpenClash 恢复**不在本文：见 `CHANGXING60-RUNBOOK.md` §1.4 / §3（升级同样丢 `/usr/share/openclash` 等 rootfs 文件，需重装）。
- **`simgate-backup.tar.gz` 的 `etc/config` 快照**：只用于救急；恢复时按 §3.1 只解 `etc/simgate`，不要解 `etc/config`。
- **磁盘**：`/etc/e5` 现有 4 个备份共约 31 MB（含 OpenClash 23.8 MB），根分区剩 14 GB，无压力；提出来的 `ufi` 三件套合计约 3.6 MB。
