# 从零开始：root → 刷 OpenWrt → 部署 SIMGate（家用电脑完整流程）

> 适用：一台**家用 Windows 电脑** + 一台**未 root 的 ZTE 7552N 畅行60**（UMS9620 / Android 13 / A/B 双槽 / UFS）
> 走完本文：Android 上拿到 root → 内置分区装 OpenWrt 25.12.5（e5root 16 GiB，Android 保留）→ 设备端 `simgated` 0.9.8 →（可选）UFI-TOOLS 2333 → iPhone 装 SIMGate 0.9.17 并配对。
> 基线快照：2027-01-01。相关：[`DEVICE-FLASH-RESTORE.md`](DEVICE-FLASH-RESTORE.md)（升级/重刷后恢复）、[`DEVICE-DEPLOY.md`](DEVICE-DEPLOY.md)（simgated 细节）、[`CHANGXING60-RUNBOOK.md`](CHANGXING60-RUNBOOK.md)（系统/OpenClash/排错）、[`../ios/README.md`](../ios/README.md)（App 说明）。

## 0. 流程总览

| 阶段 | 做什么 | 用到的工具 | 结果 / 核对点 |
|---|---|---|---|
| A | BROM 关 AVB + Magisk 补 boot | `spd_dump.exe`、Magisk APK | `adb shell su -c id` → `uid=0(root)` |
| B | 刷 OpenWrt 到内置分区 | `OpenWrt-Installer.py/.exe` + r20261224 安装包 | 热点 `Changxing60-OpenWrt`，`http://192.168.9.1` 可开 |
| C | 部署 `simgated` 0.9.8 | Go（或预编译二进制）、`install-e5.sh` | `simgated version` → 0.9.8，8080/8443 在听 |
| D | （可选）UFI-TOOLS 插件 + QCI 补丁 | apk + `patch_ufi_133.py` | `:2333` 页面「QCI：9 ⬇️ 500Mbps ⬆️ 100Mbps」 |
| E | iPhone 装 App 并配对 | Sideloadly + IPA | 「设置 → 关于」为 0.9.17 / 69，可拨可收短信 |
| F | 留底备份 | tar + plink | `/etc/e5/*.tar.gz` 与 PC 副本齐全 |

**时间**：A 约 30–60 分钟（BROM 重试看运气）；B 首次 10–20 分钟（含 Android 重置时更久），重装约 4 分钟；C/D/E 各 5–10 分钟。

**风险提示**：A/B 都要写分区，**期间保持供电、不要拔线**；`--part --format-userdata` 会**清空 Android 用户数据**（照片/应用/账号先自己备份）；BROM 工具包里点错分区可能变砖，按本文命令逐字核对分区名。

---

## 1. 准备

### 1.1 物料

- ZTE 7552N 畅行60（能开机、有电）
- **能传数据**的 USB 线（不是纯充电线），直插电脑后置 USB 口
- 稳定供电（长时间刷写建议插着充电器）
- 一张已激活的 SIM 卡（到最后验证通话/短信/流量时才需要）
- 电脑磁盘空闲 ≥ 10 GB（安装包 408 MB + 备份/事务目录约 1–2 GB）

### 1.2 本文使用的路径变量

后面的命令默认工作区就在当前电脑的这个位置（**如果换电脑/换目录，只改下面这几个变量；`cx60/ufi` 里的 4 个 `.sh` 还写死了 `BASE=`，见 §A.3 说明**）：

```sh
WS=C:/Users/kl/WorkBuddy/spaces/2026_11_17_15-45-16
SG=$WS/simgate
CX=$WS/cx60
PKG=$WS/_cx60new/pkg1224      # r20261224 完整安装包（已解压）
ADB="$PKG/tools/adb.exe"
```

PowerShell 里把 `C:/` 写成 `C:\`、把 `$VAR` 写成 `$env:VAR` 或直接写完整路径即可。命令里 `cd` 到 Git Bash 用正斜杠路径。

### 1.3 电脑上要装的软件

| 软件 | 用途 | 下载地址 / 本机位置 |
|---|---|---|
| Git for Windows（自带 Git Bash / base64 / gzip / md5sum） | 跑本文所有 shell 命令 | https://git-scm.com/download/win |
| PuTTY（`plink.exe`） | 向设备传二进制、执行安装脚本（设备 dropbear **没有 sftp-server**，scp 会失败） | https://www.chiark.greenend.org.uk/~sgtatham/putty/latest.html |
| Go 1.22+（可选，有预编译二进制可跳过） | 编译 `simgated` | https://go.dev/dl/ ；本机免装：`$WS/_gotool/go`（`go/bin/go.exe`） |
| Python 3.8+（可选） | 命令行版安装器 / 补丁脚本 | https://www.python.org/downloads/ ；用 `--update` 时 `pip install --user paramiko` |
| ADB | 连手机 | 安装包自带：`$PKG/tools/adb.exe`；也可下 https://developer.android.com/tools/releases/platform-tools |
| SPD 刷机驱动 | 让电脑识别 BROM 口 | `$CX/ufi/onekey/刷机驱动_SPD_Driver_R4.20.4201/Win10`（Win7/8 同目录另有子目录） |
| Sideloadly | Windows 侧载 IPA 到 iPhone | https://sideloadly.io/ （另装 Microsoft Store 的 **Apple Devices** 或 iTunes 驱动） |

### 1.4 仓库与发布物（网上下载）

| 内容 | 地址 |
|---|---|
| SIMGate 源码仓库（含 `deploy/`、`docs/`、`ios/`） | https://github.com/k0ngl0ng/simgate （`git clone https://github.com/k0ngl0ng/simgate.git`） |
| iOS 最新 Release 页 | https://github.com/k0ngl0ng/simgate/releases/tag/v0.9.17 |
| iOS IPA 直链（0.9.17 build 69，1,596,570 B，md5 `76aa46ed0e96a4bbc00d0d98f313e949`） | https://github.com/k0ngl0ng/simgate/releases/download/v0.9.17/SIMGate-0.9.17-build69.ipa |
| UFI-TOOLS 1.3.3-r15 apk 直链（3,384,213 B） | https://github.com/k0ngl0ng/simgate/releases/download/vendor-ufi-tools-1.3.3-r15/ufi-tools-1.3.3-r15.apk |
| 上述 apk 的 Release 页 | https://github.com/k0ngl0ng/simgate/releases/tag/vendor-ufi-tools-1.3.3-r15 |
| `install-e5.sh` 原始文件 | https://raw.githubusercontent.com/k0ngl0ng/simgate/main/deploy/install-e5.sh |
| `simgated-e5.init` 原始文件 | https://raw.githubusercontent.com/k0ngl0ng/simgate/main/deploy/simgated-e5.init |
| `patch_ufi_133.py` 原始文件 | https://raw.githubusercontent.com/k0ngl0ng/simgate/main/deploy/ufi/patch_ufi_133.py |
| 上游 E5 OpenWrt 安装包（公共 release，较旧：2026-10-18 `e5-openwrt-flash-25.12.5-mainline-20261018-175023-5ac9d50.zip`） | https://github.com/sprd-linux-devs/release/releases |
| 上游 e5-linux 仓库 | https://github.com/sprd-linux-devs/e5-linux |
| UFI-TOOLS 插件源码 | https://github.com/kanoqwq/ufi_tools_openwrt_plugin |
| OpenWrt 25.12.5 软件源（`apk add ucode-mod-socket` 用，设备内已配好） | https://downloads.openwrt.org/releases/25.12.5/ |

> 注：r20261224 这个具体固件包（`changxing60-openwrt-25.12.5-r20261224.165618-gd5664e78-s70133a4f-k6.18.54.zip`）原 zip 已被清理，**完整解压目录**保留在本机 `$PKG`（408 MB，可直接当安装包用，见 §3.1）。新机建议就用这个版本（与当前在用设备一致）。

### 1.5 本机已有的文件（无需下载）

| 文件 | 大小 / 校验 | 用途 |
|---|---|---|
| `$PKG/` | 408 MB；`files/RELEASE.json` = `r20261224.165618-gd5664e78-s70133a4f`，OpenWrt 25.12.5 / 内核 `6.18.54-changxing60-bringup4` | 刷机安装包（`OpenWrt-Installer.exe`、`OpenWrt-Installer.py`、`files/openwrt.ext4.gz`、`files/SHA256SUMS`、`tools/adb.exe`） |
| `$CX/` | `r20261118` 安装包（含 `OpenWrt-Installer.py`、`files/`） | 备用旧包 |
| `$WS/cx60-1122/` | `r20261122` 安装包 | 备用旧包 |
| `$CX/ufi/onekey/bin/spd_dump.exe` | 14,673,408 B | BROM 读写分区工具 |
| `$CX/ufi/onekey/bin/fdl1-dl.bin` / `fdl2-dl.bin` | 62,024 B / 1,035,432 B | BROM 下载器 |
| `$CX/ufi/trustos-ZTE_7552N-noavb.bin` | 5,188,344 B | 关 AVB 的 trustos（写 `trustos_a`、`trustos_b`） |
| `$CX/ufi/onekey.7z` | 21,343,336 B | 上述一键工具的原始压缩包（含 `onekey/`、驱动、短接教程） |
| `$CX/apk/Magisk-v31.1.apk` / `Magisk-v30.6.apk` | 10,679,283 B / 12,919,431 B | root 管理器（二选一，首选 v31.1） |
| `$CX/ufi/run_read.sh` / `run_flash.sh` / `run_flash2.sh` / `run_boot.sh` | — | BROM 读取/关 AVB/第二台全量备份/写 boot 的现成脚本 |
| `$CX/ufi/backup/`、`backup2/` | 原厂分区镜像 | 已刷过的两台机器的备份（**含设备身份信息，勿公开**） |
| `$CX/ufi/patched.img` | 67,108,864 B | 第一台 `boot_b` 的 Magisk 修补镜像（**只对第一台有效，新机勿直接套用**） |
| `$SG/bin/simgated-linux-arm64` | 9,765,024 B，md5 `0f2121cec85f6b81ab6b6fc08243ccfc` | 设备端 0.9.8 预编译二进制（**不入库**，其他电脑按 §4.2 自编译或从本机拷） |
| `$SG/deploy/install-e5.sh`、`simgated-e5.init` | — | 设备端安装脚本 / procd 启动脚本 |
| `$SG/deploy/ufi/patch_ufi_133.py` | — | UFI QCI 补丁（幂等，`--revert` 可还原） |
| `$SG/SIMGate-unsigned-ipa/SIMGate-0.9.17-build69.ipa` | 1,596,570 B，md5 `76aa46ed0e96a4bbc00d0d98f313e949` | iOS 安装包（已被 `.gitignore` 忽略，Release 同款） |
| `$WS/backup-changxing60-20261226/` | simgate-backup 3.2 MB + openclash-backup 23.8 MB | 旧机备份（含令牌/私钥/订阅，**新机不要套用**） |

---

## 2. 阶段 A：拿到 root（BROM 关 AVB + Magisk）

先判断这台机器是否**已经 root**（有的二手机/已处理过的机器不用重做）：

```sh
"$ADB" devices
# 手机屏上点「允许 USB 调试」；列表应出现一串序列号 + device
"$ADB" shell su -c id
# 已 root → uid=0(root) gid=0(root) ...，直接跳到「阶段 B」，但 §2.2 的 BROM 备份仍建议做一次
"$ADB" shell getprop ro.boot.slot_suffix    # 记下 _a 或 _b（后面补 boot 用）
"$ADB" shell getprop ro.product.model       # 期望 ZTE 7552N
```

未 root（`su: not found` 或没有授权）按下面做：

### 2.1 手机侧设置

1. 设置 → 关于手机 → 连点「版本号」7 次开开发者选项。
2. 设置 → 系统 → 开发者选项 → 打开 **USB 调试**。
3. 数据线连电脑 → 手机弹「允许 USB 调试吗？」→ 勾选「一律允许」→ 允许；必要时把 USB 模式切到「传输文件」再切回。

### 2.2 进 BROM 并备份 / 关闭 AVB

**为什么走 BROM**：展锐 fastboot 裁掉了 `oem device-info` / `get_unlock_ability`，常规 `fastboot flashing unlock` 走不通；ZTE 7552N 的 BL 锁 `flash.locked=1`，必须从 SPRD BROM 口写 `trustos`（`noavb` 版本）关掉 AVB，后续 Magisk 补丁的 boot 才能启动。

**进 BROM（直插模式）**：

1. 手机**完全关机**。
2. 电脑装好 SPD 驱动：`$CX/ufi/onekey/刷机驱动_SPD_Driver_R4.20.4201/Win10/` 里的安装程序。
3. **只按住音量下键（不要按电源键）**，插入 USB 线；保持按住 1–2 秒。
4. 设备管理器出现 `SPD U2S Diag`（`VID_1782&PID_4D00`）即成功。

> 如果脚本报 `kick reboot timeout`：关掉脚本，改用**短接模式**——关机状态下短接调试点再插 USB（保持插线不拔），让 BROM 口出现，然后重跑脚本（`--wait 20` 会重新等端口）；具体短接点与一键批处理见 `$CX/ufi/onekey/使用教程.txt` 和 `[短接模式]*.bat`。

**执行（Git Bash，按第一台机器的路径）：**

```sh
cd "$CX/ufi"
sh run_read.sh        # 只读：把 init_boot_b、boot_b 读到 backup/；看 read.log 是否出现 Read Part Done: boot_b
sh run_flash.sh       # 读备份 + 写 trustos_a / trustos_b（noavb）；看 flash.log 是否出现 Write Part Done: trustos_b
```

- 新机**第一次**建议跑 `run_flash2.sh`（同样只备份 + 写 noavb，但备份更全：`trustos_a/b`、`uboot_a/b`、`splloader`、`misc`、`boot_a/b`、`init_boot_a/b` → `backup2/`，日志 `flash2.log`）。
- 两个脚本都会循环最多 60 次 `--wait 20` 等 BROM 口；写到一半失败就重新关机进 BROM 再跑，脚本会重试。
- 备份目录 `cx60/ufi/backup/`（第一台）、`cx60/ufi/backup2/`（第二台）**务必保留**；含每台设备唯一的 `uboot`/`splloader`/`trustos`/`misc`，不要混用。
- 成功标志：`flash.log` / `flash2.log` 末尾 `FLASH_OK` 或 `Write Part Done: trustos_b`。

> **分区敏感提醒**：`spd_dump` 的 `w <分区名> <文件>` 写错分区不可逆。脚本里的 `trustos_a` / `trustos_b` 是**两个槽都写**（这样无论 Android 在 `_a` 还是 `_b`，关 AVB 都生效），不要改动这两个分区名去"对齐槽位"。

### 2.3 Magisk：修补 boot 并写回

关键事实（ZTE 7552N，实测）：

- `init_boot_a` / `init_boot_b`（8 MB）是**全零空分区**，真正的 ramdisk 在 `boot_a` / `boot_b`（header v4，约 64 MB）→ **Magisk 必须补 `boot_<槽位>`，不是 `init_boot`**。
- ZTE 拦截 `adb install` / `pm install`（返回 `reject adb install`）→ 只能把 APK 推到 `/sdcard/Download`，在手机上点安装。
- Magisk v31.x 删掉了「超级用户访问」总开关 → 要让 `adb shell` 的 `su` 可用，必须在 Magisk 里单独给 **Shell (com.android.shell)** 授权。

步骤：

```sh
# 1) 推出 Magisk APK
"$ADB" push "$CX/apk/Magisk-v31.1.apk" /sdcard/Download/
"$ADB" shell am start -n com.android.documentsui/.files.FilesActivity
#    在手机「文件/下载」里点 Magisk-v31.1.apk 安装（允许安装未知来源应用）

# 2) 把本机 boot 镜像推到手机，给 Magisk 修补
"$ADB" push "$CX/ufi/backup/boot_b.bin" /sdcard/Download/boot_b.img
#    注意：如果本机 Android 槽位是 _a（adb shell getprop ro.boot.slot_suffix = _a），
#    这里要用 boot_a 的镜像（run_flash2.sh 备份的 backup2/boot_a.bin），文件名改成 boot_a.img
```

手机打开 **Magisk** → 「安装 (Install)」→「**选择并修补一个文件** (Select and Patch a File)」→ 选 `Download/boot_b.img`（或 `boot_a.img`）→ 让它跑完：

```sh
# 3) 取回修补后的镜像（文件名形如 magisk_patched-31100_xxxxx.img）
"$ADB" shell ls -t /sdcard/Download/magisk_patched-*.img | head -1
"$ADB" pull /sdcard/Download/magisk_patched-XXXXX.img /tmp/patched.img
cp /tmp/patched.img "$CX/ufi/patched.img"     # 覆盖成本机专用副本（原 patched.img 只对第一台 boot_b 有效）
```

写回 boot（**先确认槽位**）：

```sh
# 关机 → 音量下 + 插线 进 BROM（见 §2.2）
# 若 Android 在 _b：
cd "$CX/ufi" && sh run_boot.sh
# run_boot.sh 做：w boot_b ../patched.img → r boot_b 回读校验到 verify/boot_b.bin → reset
# 日志 boot.log 出现 Write Part Done: boot_b + BOOT_FLASH_OK 即成功
```

若槽位是 `_a`，**不要直接跑 `run_boot.sh`**（它会写到 `boot_b`）。按下面方式（把分区名换成 `boot_a`）：

```sh
cd "$CX/ufi/onekey"
./bin/spd_dump.exe --wait 20 exec_addr 0x65012f48 \
  fdl bin/fdl1-dl.bin 0x65000800 fdl bin/fdl2-dl.bin 0xb4fffe00 exec \
  path ../verify w boot_a ../patched.img r boot_a reset
# 看输出 Write Part Done: boot_a
```

重启后（脚本已 `reset`；没自动开机就手动开机）验证 root：

```sh
"$ADB" devices
"$ADB" shell su -c id
# 期望：uid=0(root) gid=0(root) context=u:r:magisk:s0
```

如果提示 `su: request rejected (2000)`（uid 2000 就是 `com.android.shell`）：手机打开 Magisk →「超级用户」→ 右下角「+」→ 勾选 **Shell (com.android.shell)**（v30.6 可在设置里把「超级用户权限」设为「应用和 ADB」）→ 重新执行 `adb shell su -c id`。

**阶段 A 验收**：`adb shell su -c id` 返回 `uid=0`；`adb shell su -c "getprop ro.boot.slot_suffix"` 已记下；`cx60/ufi/backup*/`、`flash*.log`、`boot.log` 已留存。

---

## 3. 阶段 B：刷 OpenWrt（内置分区，保留 Android）

### 3.1 安装包

用本机 `$PKG`（r20261224，与在用设备一致）：

```sh
cat "$PKG/files/RELEASE.json" | head -10
# private_version: r20261224.165618-gd5664e78-s70133a4f
# package_name: changxing60-openwrt-25.12.5-r20261224.165618-gd5664e78-s70133a4f-k6.18.54
# source_commit: d5664e78a7cb54a0c17583c288a5a51f688d7fe4
```

- 安装包必须**整个文件夹**保留（`OpenWrt-Installer.exe/.py` 要跟 `files/`、`tools/`、`scripts/`、`docs/` 在一起）；校验在 `files/SHA256SUMS`。
- 其他来源：`https://github.com/sprd-linux-devs/release/releases`（公共 release 较旧）；本机 `$CX`、`$WS/cx60-1122` 是旧版。
- **不要**自己拆包、不要用 `/sbin/sysupgrade`（畅行60 固件里它是作者改写的 wrapper，直接拒绝刷写，提示去用安装器）。**不要**刷通用 arm64 OpenWrt 镜像。

### 3.2 刷前检查（不写盘）

手机正常开机在 Android，USB 调试开启、已授权、root 可用：

```sh
"$ADB" devices                           # 应看到 device
"$ADB" shell su -c id                    # 应看到 uid=0
python "$PKG/OpenWrt-Installer.py" --check --serial <你的序列号>
# 或直接双击 "$PKG/OpenWrt-Installer.exe" → 首页 → 新手引导后可做同样的检查
# --check 只做校验和空间检查，不写任何东西
```

### 3.3 首次安装（内置分区）

```sh
PYTHONIOENCODING=utf-8 python "$PKG/OpenWrt-Installer.py" --part --format-userdata \
  --part-size 16 --ssid Changxing60-OpenWrt --wifi-key 12345678 -y --no-pause
```

等价图形操作：双击 `$PKG/OpenWrt-Installer.exe` →「安装 OpenWrt」→ 选设备 → 选「**内置分区**」→ 容量填 16 GiB → 热点名/密码照上面填 → 核对计划 → 确认。

- 参数含义：`--part` 装在**独立内置分区**（不插 TF 卡）；`--format-userdata` 允许清空加密的 Android 用户数据（**Android 应用/账号/照片内存储全部清空**，`--part` 本身不需要清空但要缩容加密 userdata 时必须）；`--part-size 16` 给 OpenWrt 16 GiB（实测 userdata 111→95 GiB）；`--ssid/--wifi-key` 热点名与 WPA2 密码（8–63 位）。
- 程序会自动判断槽位：Android 在 `_b` 就把 OpenWrt 写到 `_a`，反之亦然（不用手动指定）。`boot` 槽的启动由 `misc` 启动控制块接管；`--part` 不需要预分配 e5root，它会在重启时由引导镜像完成缩容和建分区。
- **加密 userdata 是两阶段**（`ro.crypto.type=file` 即 FBE）：
  1. 第一段完成后设备重启进入原厂 recovery 做恢复出厂；**保持供电、等它自己重启多次**，不要重新发起安装任务。
  2. 回到 Android 完成初始化 → 开发者选项 → USB 调试 → 电脑上授权 → 用 §2.3 的方式装回/恢复 Magisk 并给 Shell 授权 root。
  3. 电脑上继续（`transaction.json` 路径由安装器/`backups/` 目录给出）：
     ```sh
     python "$PKG/OpenWrt-Installer.py" --resume-part "<transaction.json>"
     ```
  4. 安装继续完成，按提示手动重启进入 OpenWrt。
- 首次启动做离线分区准备，可能需要数分钟，**会自动重启一次**；黑屏/连不上不要拔电、不要重复发起安装。
- 安装器记录/备份（`backups/part-日期-标识/transaction.json` 等）保留，别删；`备份`目录含设备镜像与热点设置，**不要公开上传**。

**已经装过 OpenWrt 的机器**：

```sh
# 覆盖重装（Android 数据与分区表不动；旧 OpenWrt 设置全没）— 约 210–280 s
python "$PKG/OpenWrt-Installer.py" --reinstall-part -y --no-pause

# 同内核、同 OpenWrt 版本的小版本更新（保留设置；其他只能重装）
PYTHONIOENCODING=utf-8 python "$PKG/OpenWrt-Installer.py" --update -y --no-pause
# 命令行版 --update 需要 pip install --user paramiko；也需 PC 连设备的 USB 网卡或热点
```

> 不要直接 `/sbin/sysupgrade`；升级后的组件恢复见 [`DEVICE-FLASH-RESTORE.md`](DEVICE-FLASH-RESTORE.md) §3。

### 3.4 进入 OpenWrt 与基础核对

重启后设备是 OpenWrt：

- 电脑/手机连热点 **`Changxing60-OpenWrt`**，密码 **`12345678`**（上面自己设的值）；或 USB 线连电脑（NCM 网卡，电脑自动拿到 `192.168.9.2/24`）。
- LuCI：`http://192.168.9.1`，SSH：`ssh root@192.168.9.1`，**默认 `root` / `root`**（登录后建议改密码；本文其余命令仍按 `root` 写，改了自行替换 `PW`）。
- ttyd 网页终端：`http://192.168.9.1:7681`（固件自带；如未装则跳过）。

```sh
MSYS_NO_PATHCONV=1 plink -pw root root@192.168.9.1 "uname -a; grep -E 'DISTRIB_(RELEASE|REVISION)' /etc/openwrt_release"
# 期望：6.18.54-changxing60-bringup4；DISTRIB_RELEASE='25.12.5'
```

### 3.5 网络基线（让热点/蜂窝能上网）

```sh
# 看蜂窝与内核状态
mmcli -K -m any --timeout=4 | grep -iE "state|operator|signal|sim" | head -20
ip -4 addr show | grep -E "br-lan|sip|ap0|wlan"

# 防火墙 wan 区必须包含真实的蜂窝/WiFi 上行接口，且开 masq
uci show firewall | grep -A5 "zone\[1\]"
# 期望 network 列表含实际接口：常见的名字是 wan / wan_6 / wan_cell / wan_wifi
# 缺哪个补哪个（例：补 wan_cell、wan_wifi）：
uci add_list firewall.@zone[1].network='wan_cell'
uci add_list firewall.@zone[1].network='wan_wifi'
uci set firewall.@zone[1].masq='1'
uci commit firewall
/etc/init.d/firewall restart
fw4 check
```

- 先确认实际接口名：`uci show network | grep -E "proto='(modemmanager|dhcp)'"`，新固件可能默认叫 `wan`（而不是 `wan_cell`）——把**实际存在的上行接口**加进 wan zone 即可；重命名不是必须的。
- 常见坑（来自 RUNBOOK §3.4）：`dhcp` 里若有 `noresolv='1'` + `server='127.0.0.1#7874'`（OpenClash 遗留下来的），而本机没装 OpenClash → 全设备 DNS 超时、客户端「连上热点但没网」。清掉：
  ```sh
  uci -q delete dhcp.@dnsmasq[0].noresolv
  uci -q delete dhcp.@dnsmasq[0].server
  uci set dhcp.@dnsmasq[0].resolvfile='/tmp/resolv.conf.d/resolv.conf.auto'
  uci commit dhcp; /etc/init.d/dnsmasq restart
  ```
- 自检：设备 `ping -c1 223.5.5.5`、`nslookup baidu.com 127.0.0.1`；手机连热点开网页。
- OpenClash **不是 SIMGate 的必需组件**；本文不装它。需要的话见 [`CHANGXING60-RUNBOOK.md`](CHANGXING60-RUNBOOK.md) §1.4/§3.3，以及 `$CX/oc/` 下的 ipk/依赖。

**阶段 B 验收**：LuCI 能开；`/etc/openwrt_release` 版本对；手机连热点能上网。

---

## 4. 阶段 C：部署设备端 `simgated` 0.9.8

### 4.1 自检 e5 固件部件（缺一个都别往下走）

```sh
MSYS_NO_PATHCONV=1 plink -batch -pw root root@192.168.9.1 '
for f in /etc/init.d/e5-voice-audio /usr/libexec/e5-voice-native /usr/share/e5/voice-routes.json \
         /usr/bin/arecord /usr/bin/aplay /usr/bin/amixer /usr/bin/mmcli /usr/sbin/e5-modemd \
         /usr/libexec/e5-sms /etc/e5; do
  [ -e "$f" ] && echo "ok   $f" || echo "MISS $f"
done
cat /run/e5-voice-audio/status.json 2>/dev/null
arecord -l | grep -E "hw:0,(9|18)" || echo "没有 e5 语音设备，这不是 e5 固件？"
'
```

期望全部 `ok`，`status.json` 里无通话时 `active:false`，`arecord -l` 能看到 `hw:0,9` 与 `hw:0,18`。

> 设备固件自带的 `e5-sms`、`e5-voice-native`、`mmcli`、`arecord/aplay/amixer` 是 `-modem e5` 的依赖，**不要停 `e5-voice-audio`**，也不要在非通话时手动打开 `hw:0,9/18/5`（DSP 卡死只能重启）。

### 4.2 二进制（本机已编好；需要重编再看）

本机预编译：`$SG/bin/simgated-linux-arm64`（0.9.8，9,765,024 B，md5 `0f2121cec85f6b81ab6b6fc08243ccfc`）。换电脑/改代码后按下面重编：

```sh
W="$WS/_gotool"
export GOROOT="$(cd "$W/go" && pwd -W)" GOPATH="$(cd "$W/gopath" && pwd -W)" \
       GOCACHE="$(cd "$W/gocache" && pwd -W)" GOTOOLCHAIN=local
export PATH="$GOROOT/bin:$PATH"
cd "$SG"
go test ./...        # 可选
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags="-s -w" \
  -o /tmp/simgated.new ./cmd/simgated
md5sum /tmp/simgated.new && ls -l /tmp/simgated.new
```

- 用官方 Go（https://go.dev/dl/ ）时把 `GOROOT/GOPATH/GOCACHE` 去掉即可；Go 1.22+。
- **版本以设备上 `simgated version` / `/api/v1/info` 的 `version` 为准**；md5 会随 Go 版本/构建环境变化，md5 不一致不代表功能不同。
- 新机不要用 `$CX/ufi` 或旧机 `/etc/e5/simgate-backup.tar.gz` 里的**旧二进制**。

### 4.3 上传到设备（Git Bash + plink）

```sh
D=192.168.9.1; PW=root
cd "$SG"
cp bin/simgated-linux-arm64 /tmp/simgated.new

# 1) 二进制：gzip → 单行 base64 → plink 重定向写入（设备没有 base64，用 openssl 解）
gzip -9 -c /tmp/simgated.new | base64 -w0 > /tmp/simgated.new.gz.b64
cat /tmp/simgated.new.gz.b64 | MSYS_NO_PATHCONV=1 plink -batch -pw $PW root@$D "cat > /tmp/new.gz.b64"
MSYS_NO_PATHCONV=1 plink -batch -pw $PW root@$D \
  "openssl enc -base64 -d -A -in /tmp/new.gz.b64 -out /tmp/new.gz && \
   gzip -d -c /tmp/new.gz > /tmp/simgated.new && chmod +x /tmp/simgated.new && /tmp/simgated.new version"

# 2) 安装脚本与启动脚本（纯文本，直接重定向）
MSYS_NO_PATHCONV=1 plink -batch -pw $PW root@$D "cat > /tmp/install-e5.sh"  < deploy/install-e5.sh
MSYS_NO_PATHCONV=1 plink -batch -pw $PW root@$D "cat > /tmp/simgated.init" < deploy/simgated-e5.init
```

- **`-A` 不能少**：单行 base64 不带 `-A` 会解出 0 字节还不报错。
- 若 `/tmp` 是 noexec 导致 `/tmp/simgated.new version` 报 Permission denied：跳过这条校验，靠下一步安装脚本的 `simgated version` 兜底。
- 首次用 plink 连新设备会提示 host key：去掉 `-batch` 交互跑一次 `plink -pw root root@$D exit`，输入 `y` 记住指纹（指纹会随设备重装/重置变化，变了就重新确认；本机原设备指纹 `SHA256:JMXIY/wlQbyh8qhOnPNyl6ZqY9k/BlXKQqaMcyHuWfw`）。`MSYS_NO_PATHCONV=1` 必须带，否则 Git Bash 会把 `/tmp/...` 改写成 Windows 路径。
- 没有 PuTTY 也可以用 Windows 自带 `ssh root@192.168.9.1 "cat > /tmp/install-e5.sh" < deploy/install-e5.sh`（每次要输密码）。

### 4.4 安装

```sh
MSYS_NO_PATHCONV=1 plink -batch -pw root root@192.168.9.1 "sh /tmp/install-e5.sh /tmp/simgated.new --backup"
```

`install-e5.sh` 按顺序做的事（都在设备上）：

1. 校验是 root、新二进制存在，打印新 md5。
2. 旧二进制备份到 `/root/simgated.prev-<旧md5>`。
3. 停旧服务（最多等 8 秒，超时 `kill -9`）。
4. 用 `/tmp/simgated.init` 覆盖 `/etc/init.d/simgated`，用新二进制覆盖 `/usr/bin/simgated`。
5. 执行 `simgated version`，不能执行就自动放回旧版。
6. 写 uci 配置：`e5-audio`（`enabled=1, volume=5, call_volume=15`，**通话最大音量**）、`e5-plugin-phone.settings`（`ring_sound=0, ring_tone=call`，关设备本体来电铃）、`e5-notify.sms`（`sound=0, vibrate=1`，关设备短信音）。
7. 往 `/etc/sysupgrade.conf` 补 5 行保留清单（畅行60 安装器不读它，仅备用）。
8. `enable` + `start`，轮询 `http://127.0.0.1:8080/api/v1/info` 最多 12 秒，打印 md5/pid/info。
9. `--backup`：刷新 `/etc/e5/simgate-backup.tar.gz`（含 `etc/config`、`etc/simgate`、`etc/sysupgrade.conf`、`etc/init.d/simgated`、`etc/rc.d/*simgated`、`usr/bin/simgated`）。

**不会动 `/etc/simgate`**（配对状态、本地 CA）——升级时旧手机免重配；**全新机器**首次启动会自动生成新的 CA、`state.json` 和空配对表。

改设备显示名（可选；`name` 只影响 `/api/v1/info` 与 App 显示，不影响配对）：

```sh
sed -i 's/-name "Changxing-60"/-name "新名字"/' /etc/init.d/simgated
/etc/init.d/simgated restart
```

### 4.5 验收

```sh
MSYS_NO_PATHCONV=1 plink -batch -pw root root@192.168.9.1 '
/usr/bin/simgated version              # simgated 0.9.8
pidof simgated
wget -qO- "http://127.0.0.1:8080/api/v1/info?nc=$RANDOM" | head -c 500
# 期望含 "version":"0.9.8","backend":"e5","audio":true,"https":"8443",features 里 battery/sms_card/pair_code/audio_enc/idempotency 为 true
logread -e simgated | tail -15
wget -qS -O /dev/null http://127.0.0.1:8443/ 2>&1 | head -3   # 明文 HTTP 列 8443 应 302 到 https
uci show e5-audio | grep -E "enabled|volume"
uci show e5-plugin-phone | grep ring
uci show e5-notify | grep -E "sound|vibrate"
ls -l /etc/e5/simgate-backup.tar.gz
'
```

端口说明：`8080` = HTTP API + 内置 PWA + 配对引导 `/setup`；`8443` = HTTPS（本地自签 CA 在 `/etc/simgate/tls/`，明文访问会自动 302 到 `https://`）。

### 4.6 生成配对码

```sh
MSYS_NO_PATHCONV=1 plink -batch -pw root root@192.168.9.1 "/usr/bin/simgated pair -ttl 3600"
# 打印 6 位配对码，同时写 /tmp/simgate-pair.json（默认 120 秒有效，-ttl 3600 延长到 1 小时）
```

配对码只落盘哈希、一次性使用；配对后设备给每个客户端发独立 Bearer token（只存 SHA-256）。**0.9.8+ 已配对后免命令行**：8443 后台「设备 → 已配对客户端 → 生成配对码」一键出码（`POST /api/v1/pair/code`，默认 600 秒、范围 60–3600；App 内「设置 → 设备后台 → SIMGate 设备页」同一按钮）。同一 PWA/App 重新配对带 `instance` 会**顶替**自己的旧记录（设备端 0.9.6+）。

---

## 5. 阶段 D（可选）：UFI-TOOLS 2333 + QCI 补丁

给 `http://<设备IP>:2333` 的第三方工具台（看 QCI/小区/AT 等；root 级权限，仅局域网用）。插件是 `kanoqwq/ufi_tools_openwrt_plugin` 的 CI 产物 `ufi-tools-1.3.3-r15`，apk 已存档在本仓库 Release：

- apk：https://github.com/k0ngl0ng/simgate/releases/download/vendor-ufi-tools-1.3.3-r15/ufi-tools-1.3.3-r15.apk （sha256 `ffd260f3bb63df8fdc8ec1e16c524b00e51ed328c242025e3e6bd01996aa3df2`）
- 补丁：https://raw.githubusercontent.com/k0ngl0ng/simgate/main/deploy/ufi/patch_ufi_133.py （本机 `$SG/deploy/ufi/patch_ufi_133.py`）

**上传**（PC 下载 apk 后，同样用 gzip+base64 走 plink）：

```sh
D=192.168.9.1; PW=root
cd "$SG"
curl -L --noproxy '*' -o /tmp/ufi-tools-1.3.3-r15.apk \
  "https://github.com/k0ngl0ng/simgate/releases/download/vendor-ufi-tools-1.3.3-r15/ufi-tools-1.3.3-r15.apk"
gzip -9 -c /tmp/ufi-tools-1.3.3-r15.apk | base64 -w0 > /tmp/ufi.apk.b64
cat /tmp/ufi.apk.b64 | MSYS_NO_PATHCONV=1 plink -batch -pw $PW root@$D "cat > /tmp/ufi.apk.b64"
MSYS_NO_PATHCONV=1 plink -batch -pw $PW root@$D \
  "openssl enc -base64 -d -A -in /tmp/ufi.apk.b64 | gzip -d > /tmp/ufi-tools-1.3.3-r15.apk"
MSYS_NO_PATHCONV=1 plink -batch -pw $PW root@$D "cat > /tmp/ufi-patch-1.3.3.py" < deploy/ufi/patch_ufi_133.py
```

**安装（设备上，需已能出网）**：

```sh
apk update && apk add ucode-mod-socket          # 固件缺的依赖（OpenWrt 25.12.5 源）
apk add --allow-untrusted --no-network /tmp/ufi-tools-1.3.3-r15.apk
python3 /tmp/ufi-patch-1.3.3.py                # QCI 适配补丁（幂等；--revert 还原）
/etc/init.d/ufi-tools enable
/etc/init.d/ufi-tools restart
```

补丁说明：原版页面发 `AT+CGEQOSRDP=1`，UNISOC UMS9620 回 `Phone failure`，首页 QCI 为空；补丁把 `main.js` 4 处改为 `AT+CGEQOSRDP`、重写 `parseCGEQOSRDP()`（跳过 IMS 的 QCI 5，取数据承载 cid 2），并让 `index.html` 带 `?p1` 破缓存。**只适用于 1.3.3-r15 前端**；以后插件升级要重新评估，不要直接套旧 `main.js`。

**验收**：

```sh
/etc/init.d/ufi-tools status
wget -qO- http://127.0.0.1:2333/ | head -c 60
grep -c 'AT+CGEQOSRDP=1' /usr/share/ufi-tools/www/script/main.js   # 期望 0
```

浏览器开 `http://192.168.9.1:2333`，初始口令 **`admin`**（`/etc/ufi-tools/state.json` 存 `sha256("admin")`），登录后立即改口令；首页「QCI 等级」应显示 `QCI：9 ⬇️ 500Mbps ⬆️ 100Mbps`（以当地网络签约实际值为准）。

**留底（让以后 `--update` 后能恢复，详见 DEVICE-FLASH-RESTORE §3.2）**：

```sh
cp /tmp/ufi-tools-1.3.3-r15.apk /etc/e5/
cp /tmp/ufi-patch-1.3.3.py /etc/e5/
cd / && tar -czf /etc/e5/ufi-backup.tar.gz \
  etc/config/ufi_tools etc/ufi-tools etc/init.d/ufi-tools \
  etc/rc.d/S92ufi-tools etc/rc.d/K15ufi-tools \
  usr/share/ufi-tools/www/script/main.js usr/share/ufi-tools/www/index.html \
  usr/lib/ucode/socket.so lib/apk/packages/ucode-mod-socket.list
```

---

## 6. 阶段 E：iPhone 装 SIMGate 并配对

### 6.1 装包（Windows + Sideloadly）

1. 下载 IPA：https://github.com/k0ngl0ng/simgate/releases/download/v0.9.17/SIMGate-0.9.17-build69.ipa （或本机 `$SG/SIMGate-unsigned-ipa/SIMGate-0.9.17-build69.ipa`；md5 核对 `76aa46ed0e96a4bbc00d0d98f313e949`）。
2. 装 Sideloadly（https://sideloadly.io/）和 Microsoft Store 的 Apple Devices（或 iTunes 驱动）。
3. 数据线连 iPhone，IPA 拖进 Sideloadly：
   - **Bundle ID 必须保持 `com.simgate.app`**（分享扩展是 `com.simgate.app.share`，改了装不上）；
   - Apple Account 填 Apple ID（免费账号可用，建议专门小号）；
   - 点 Start，按提示输入密码/验证码（只在本机签名，不会上传）。
4. 首次运行前：iPhone **设置 → 通用 → VPN 与设备管理** 信任开发者证书；**设置 → 隐私与安全性 → 开发者模式** 打开（iOS 16+，需要重启一次）。
5. 免费 Apple ID 签名 **7 天过期**，到期重装即可（设备端配对记录/令牌保留）。

替代：AltStore/Ivy 等侧载工具同理；或在 Mac 上 Xcode 直接跑 `ios/SIMGate.xcodeproj`（见 `$SG/ios/README.md`）。

### 6.2 配对

1. iPhone 连设备热点 `Changxing60-OpenWrt`（密码 `12345678`），或同一 `192.168.9.x` 网段。
2. 设备上生成配对码（见 §4.6）：
   ```sh
   MSYS_NO_PATHCONV=1 plink -batch -pw root root@192.168.9.1 "/usr/bin/simgated pair -ttl 3600"
   ```
3. 打开 SIMGate App：服务器地址默认 **`https://192.168.9.1:8443`**（也可用 `http://192.168.9.1:8080`，功能相同但没有 HTTPS 加密麦克风流——原生 App 不依赖 HTTPS 给麦克风，但明文仅建议在可信局域网；默认保持 https）。
4. 服务器地址 + 6 位配对码 + 设备名称（随便起）→「配对并连接」。
   - 首次联网 iOS 弹「允许 SIMGate 查找并连接到本地网络上的设备」→ **允许**；
   - 原生 App 会自动从 `http://192.168.9.1:8080/ca.crt` 取设备本地 CA 并在 `URLSession` 中固定，**不需要**在系统里装描述文件（只有 Safari/PWA 才需要）；
   - 新设备 = 新 CA：如果你是从旧设备换过来，先在 设置 → 通用 → VPN 与设备管理 删掉旧的 `SIMGate Local CA`；App 里若之前配过旧设备，先「解除配对」。
5. 手机设置 → 通知 → SIMGate：允许通知与声音；后台保活默认开（锁屏靠静音循环音频保持连接）。

### 6.3 可选：浏览器 / 主屏 PWA

适合不装 App 的备用机，需要装 CA 描述文件（Safari 才给麦克风）：

1. Safari 开 `http://192.168.9.1:8080/setup`，按 4 步：下载证书 → 设置 → 通用 → VPN 与设备管理 → 安装 `SIMGate Local CA` → 设置 → 通用 → 关于本机 → 证书信任设置 → 打开 → 开 `https://192.168.9.1:8443/`。
2. 输入配对码进入；分享 → 添加到主屏幕。
3. 从主屏图标打开（standalone）→「设备」页 → 开启通知（iOS 16.4+ Web Push，需已信任 CA）→ 发送测试。主屏 PWA 与 Safari 标签页存储隔离，**需要重新配对**（配对带本地 `instance`，重复配对会顶替旧记录，不会堆垃圾客户端）。
4. 注意：`http://…:8443` 漏写 https 会被设备 302 到 https（0.9.5+）；不支持 Web Push 的浏览器页面会给提示。

### 6.4 验收清单

| 检查 | 期望 |
|---|---|
| App「设置 → 关于」 | 版本 `0.9.17`，构建 `69` |
| 拨号页顶部 | 信号格 + 运营商名 + 电量图标/百分比（需设备端 ≥ 0.9.7，充电闪电，≤20% 红） |
| 拨 `10010` / 打本机号码 | 听回铃音、通话双向有声、静音/免提/键盘 DTMF/挂断正常 |
| 发一条短信 / 收一条 | 会话正常，去电气泡；双卡设备输入框上方出现「发送卡：卡1/卡2」分段选择（卡在短信会话里选，拨号选卡暂不支持） |
| 设备后台 | 设置 → 连接 →「设备后台」：SIMGate 设备页（8443 免配对直进）/ UFI 工具台（2333 自动 admin 登录或登录一次持久化） |
| 设备上 | `simgated version` → 0.9.8；`wget -qO- http://127.0.0.1:8080/api/v1/sim` 返回槽位；`/api/v1/battery` 返回电量 |

---

## 7. 阶段 F：留底与升级/重刷

### 7.1 新机留底（已经由 `install-e5.sh --backup` 生成 simgate-backup）

```sh
# 设备上确认
ls -lh /etc/e5/
# simgate-backup.tar.gz（约 4.4 MB，含 etc/config 全量、etc/simgate = state.json + tls + webpush、init/rc.d、usr/bin/simgated、sysupgrade.conf）
# ufi-backup.tar.gz / ufi-tools-1.3.3-r15.apk / ufi-patch-1.3.3.py（若做了阶段 D）

# 拉回 PC 再留一份（设备无 sftp-server，plink cat 重定向）
D=192.168.9.1; PW=root
MSYS_NO_PATHCONV=1 plink -batch -pw $PW root@$D "cat /etc/e5/simgate-backup.tar.gz" > "$WS/backup-simgate-$(date +%Y%m%d).tar.gz"
MSYS_NO_PATHCONV=1 plink -batch -pw $PW root@$D "cat /etc/e5/ufi-backup.tar.gz"    > "$WS/backup-ufi-$(date +%Y%m%d).tar.gz"
```

- `/etc/e5` 在安装器 `--update` 的保留清单里，但**整机重刷/重装（`--part`/`--reinstall-part`）会全部清掉**，PC 留底是唯一保险。
- 这些 tar 含配对令牌哈希、CA 私钥、Web Push 私钥与订阅、全量 `/etc/config`——**不要提交到公开仓库**。
- **新机不要套用旧机的 `simgate-backup.tar.gz` / `ufi-backup.tar.gz`**（会克隆旧 CA 与旧配对）；只有"故意让旧手机直接连新机"才这么干。

### 7.2 回 Android / 回 OpenWrt

```sh
# OpenWrt 里回 Android（重启生效）
e5-next-boot android && reboot

# Android 里回已安装的 OpenWrt（USB 连电脑、root 可用）
python "$PKG/OpenWrt-Installer.py" --boot-openwrt
```

启动失败时设备两次尝试后会自动回 Android。

### 7.3 以后更新/重刷的差别

| 操作 | 保留 | 丢（需恢复） |
|---|---|---|
| 桌面前端 `--reinstall-part`（内含分区重装） | Android、userdata、分区表 | e5root 全部（含 `/etc/e5`）→ 只能按本文 §3–§6 从零重来 |
| `--update`（同内核同 25.12.5 小版本） | `/etc/config/*`、`/etc/e5/*`、`/etc/dropbear`、`/etc/shadow` 等硬编码白名单 | `/usr/bin/simgated`、`/etc/init.d/simgated`、`/etc/simgate`、UFI 的 `/usr/*`、`/etc/ufi-tools`、`ucode-mod-socket` 等 → 按 [`DEVICE-FLASH-RESTORE.md`](DEVICE-FLASH-RESTORE.md) §3 恢复 |
| 整机重刷/全盘镜像 | 无 | 全部，包括 `/etc/e5` → 按 [`DEVICE-FLASH-RESTORE.md`](DEVICE-FLASH-RESTORE.md) §4 |

simgated 单组件回滚：`sh /tmp/install-e5.sh --rollback`（恢复 `/root/simgated.prev-*` 最新一份并重启，只回滚二进制）。
想彻底重来（新 CA、重新配对）：删设备 `/etc/simgate` 再 `sh /tmp/install-e5.sh /tmp/simgated.new --backup`，手机端删旧 CA 描述文件/解除配对后重配。

---

## 8. 踩坑速查

- **BROM 端口不出现**：换 USB 口/线；先装 SPD 驱动；一定要**先关机、只按音量下、再插线**；直插超时就照 `onekey/使用教程.txt` 用短接模式。
- **`kick reboot timeout`**：关掉脚本 → 立刻按教程短接，不要拔线/关机，重跑脚本。
- **`adb install` 被拒**：ZTE 拦截，一律 `adb push` 到 `/sdcard/Download` 后在手机文件管理里点装。
- **`su: request rejected (2000)`**：Magisk v31 没有全局开关，去「超级用户」→ `+` → 勾 Shell。
- **补了 `init_boot_b` 没效果**：ZTE 7552N 的 `init_boot_a/b` 是全零空分区，ramdisk 在 `boot_a/b`，补 `boot_<槽位>`。
- **开机进不了 OpenWrt**：确认补的 boot 是**非 Android 槽**？不用怕——安装器会自动写非当前槽；实在起不来，设备两次失败自动回 Android，可进 Android 用 `--boot-openwrt` 或重刷。
- **`--part` 卡在等待 Android**：加密 userdata 必经流程，完成 Android 初始化、重开 USB 调试并授权、恢复 Magisk/Shell root，再 `--resume-part "<transaction.json>"`，**不要重新发起首次安装**。
- **`/sbin/sysupgrade` 报错**：正常，它是改写的 wrapper；升级只用安装器 `--update`。
- **热点连上没网**：检查 firewall wan zone 是否包含实际上行接口 + `masq=1`；检查 `dhcp` 里有没有遗留的 `noresolv=1` + `127.0.0.1#7874`（§3.5）。
- **上传后 0 字节**：`openssl enc -base64 -d` 少了 `-A`。
- **plink 路径被改写**：Git Bash 下每条 plink 命令前加 `MSYS_NO_PATHCONV=1`。
- **UFI 页面 QCI 空/报错**：前端补丁没打（`AT+CGEQOSRDP=1` → `Phone failure`），跑 `python3 /tmp/ufi-patch-1.3.3.py` 并清浏览器缓存（`index.html` 已带 `?p1`，手机端清站点数据）。
- **iOS 7 天后打不开**：免费签名过期，Sideloadly 重装；配对记录在设备端保留，或重生成配对码重配。
- **iOS 来电不响**：确认通知权限、后台保持连接开启、未开专注模式；国行机若 CallKit 不显示，去「设置 → 来电」关掉「后台来电使用系统界面」用通知兜底；彻底上滑杀 App 不会响（没有 APNs）。

---

## 附录 A：全部网址

| 名称 | URL |
|---|---|
| SIMGate 仓库 | https://github.com/k0ngl0ng/simgate |
| SIMGate Release v0.9.17（iOS 0.9.17 build 69） | https://github.com/k0ngl0ng/simgate/releases/tag/v0.9.17 |
| IPA 直链 | https://github.com/k0ngl0ng/simgate/releases/download/v0.9.17/SIMGate-0.9.17-build69.ipa |
| UFI-TOOLS apk 直链 | https://github.com/k0ngl0ng/simgate/releases/download/vendor-ufi-tools-1.3.3-r15/ufi-tools-1.3.3-r15.apk |
| UFI-TOOLS Release 页 | https://github.com/k0ngl0ng/simgate/releases/tag/vendor-ufi-tools-1.3.3-r15 |
| `install-e5.sh` | https://raw.githubusercontent.com/k0ngl0ng/simgate/main/deploy/install-e5.sh |
| `simgated-e5.init` | https://raw.githubusercontent.com/k0ngl0ng/simgate/main/deploy/simgated-e5.init |
| `patch_ufi_133.py` | https://raw.githubusercontent.com/k0ngl0ng/simgate/main/deploy/ufi/patch_ufi_133.py |
| 上游 E5 OpenWrt 安装包 release | https://github.com/sprd-linux-devs/release/releases |
| 上游 e5-linux | https://github.com/sprd-linux-devs/e5-linux |
| UFI-TOOLS 插件源码 | https://github.com/kanoqwq/ufi_tools_openwrt_plugin |
| OpenWrt 25.12.5 软件源 | https://downloads.openwrt.org/releases/25.12.5/ |
| Sideloadly | https://sideloadly.io/ |
| Git for Windows | https://git-scm.com/download/win |
| PuTTY / plink | https://www.chiark.greenend.org.uk/~sgtatham/putty/latest.html |
| Go 下载 | https://go.dev/dl/ |
| Python 下载 | https://www.python.org/downloads/ |
| Android platform-tools（adb） | https://developer.android.com/tools/releases/platform-tools |

## 附录 B：本机文件清单（`C:/Users/kl/WorkBuddy/spaces/2026_11_17_15-45-16`）

```
simgate/                                   SIMGate 仓库（k0ngl0ng/simgate）
  bin/simgated-linux-arm64                 设备端 0.9.8 预编译（9,765,024 B，md5 0f2121cec85f6b81ab6b6fc08243ccfc；不入库）
  deploy/install-e5.sh                     设备端安装/升级/回滚脚本
  deploy/simgated-e5.init                  设备端 procd 启动脚本（-name "Changxing-60" 在这里改）
  deploy/ufi/patch_ufi_133.py              UFI QCI 补丁（幂等）
  docs/FROM-ROOT-TO-SIMGATE.md             本文
  docs/DEVICE-FLASH-RESTORE.md             升级/重刷后恢复（/etc/e5 备份清单）
  docs/DEVICE-DEPLOY.md                    设备端部署/升级/回滚/验收
  docs/CHANGXING60-RUNBOOK.md              设备基线、OpenClash、DNS、排错
  docs/PROTOCOL.md                         设备 HTTP API 协议
  docs/CHANGES-0.9.0.md / CHANGES-2026-12-31.md   变更记录
  ios/                                     SwiftUI 工程 + ios/README.md
  SIMGate-unsigned-ipa/SIMGate-0.9.17-build69.ipa   1,596,570 B，md5 76aa46ed0e96a4bbc00d0d98f313e949
  SIMGate-unsigned-ipa/SIMGate-0.9.12-build57.ipa   上一版（备用）

_cx60new/pkg1224/                          r20261224 完整安装包（408 MB，解压目录，可直接运行）
  OpenWrt-Installer.exe / OpenWrt-Installer.py      刷机安装器
  OpenWrt-Tools.apk                                安卓版安装器（备用）
  START-HERE.md / docs/                           使用指南
  files/openwrt.ext4.gz, files/boot.img, files/SHA256SUMS, files/RELEASE.json ...
  tools/adb.exe, tools/AdbWinApi.dll, tools/AdbWinUsbApi.dll
cx60/                                      r20261118 安装包 + 刷机工具
  apk/Magisk-v31.1.apk, apk/Magisk-v30.6.apk
  ufi/onekey/bin/spd_dump.exe, fdl1-dl.bin, fdl2-dl.bin
  ufi/onekey/刷机驱动_SPD_Driver_R4.20.4201/{Win7,Win8,Win10}
  ufi/onekey/使用教程.txt, onekey.7z, [短接模式]/*.bat
  ufi/trustos-ZTE_7552N-noavb.bin          5,188,344 B（关 AVB 写 trustos_a/b）
  ufi/run_read.sh, run_flash.sh, run_flash2.sh, run_boot.sh
  ufi/backup/  ufi/backup2/                原厂分区备份（勿公开）
  ufi/patched.img                          第一台 boot_b 的 Magisk 补丁镜像（勿直接套新机）
  ufi/flash.log flash2.log boot.log read.log
  ufi/onekey.7z, guide.pdf                 一键工具原包与说明
  oc/                                      OpenClash ipk 与依赖（可选，不在本文范围）
cx60-1122/                                 r20261122 安装包（备用）
backup-changxing60-20261226/               旧机 /etc/e5 拉回的备份（含敏感信息）
```

## 附录 C：与其它文档的分工

| 文档 | 看什么 |
|---|---|
| 本文 `FROM-ROOT-TO-SIMGATE.md` | **新机/空白电脑从 root 到 App 的完整走一遍**（含所有路径、链接、命令） |
| [`DEVICE-FLASH-RESTORE.md`](DEVICE-FLASH-RESTORE.md) | 设备上装了哪些服务、`--update` 后保留/丢失对照、恢复步骤、`/etc/e5` 备件 |
| [`DEVICE-DEPLOY.md`](DEVICE-DEPLOY.md) | simgated 的 e5 部件依赖、`install-e5.sh` 细节与选项、回滚、旧机恢复 |
| [`CHANGXING60-RUNBOOK.md`](CHANGXING60-RUNBOOK.md) | 当前设备基线、OpenClash/防火墙/DNS 坑、刷机升级要点、易遗漏点 |
| [`../ios/README.md`](../ios/README.md) | iOS App 功能说明、构建（Xcode / GitHub Actions）、音频与 CallKit 细节 |
| [`PROTOCOL.md`](PROTOCOL.md) | `/api/v1/*` 接口、电量/双卡/加密音频帧字段 |
| [`../README.md`](../README.md) | 项目总览、快速开始（mock 演示）、API 表 |
