# AeroSIM 5G（4G模块电话）逆向分析 & SIMGate 改进清单

> 样本：`C:\Users\kl\WorkBuddy\local pc\ipa-extract\AeroSIM-5G-1.0.3-orig.ipa`
> 分析日期：2026-12-28
> 可读产物：`C:\Users\kl\WorkBuddy\local pc\ipa-extract\extracted\`（中英文案全文、Info.plist 摘要）

## 0. 结论摘要

- 拿到的是 **App Store 原包，FairPlay 加密**（`LC_ENCRYPTION_INFO_64.cryptid = 1`，`__TEXT` 2,211,840 字节加密）。`__cstring` / `__objc_methname` / Swift 类型元数据都在加密段内 → **协议字节、URL 路径、JSON 键名、帧头布局无法静态读取**，不存在“直接抄协议”的捷径。
- 但未加密部分（`Info.plist`、**274 条中文 / 300 条英文本地化文案**、`__LINKEDIT` 导入符号表、资源文件、Widget 扩展）信息量足够还原它的**架构、连接方式、加密方案和功能面**。
- 对照 SIMGate 当前实现（Go 守护进程 + HTTP/JSON/SSE + PWA + SwiftUI iOS App），共找出 **17 项差距**，按优先级给出 P0/P1/P2 改进路线（见 §3、§4）。

---

## 1. 样本与加密状态

| 项 | 值 |
|---|---|
| 文件名 | `AeroSIM-5G-1.0.3-orig.ipa` |
| 大小 | 7,407,984 bytes |
| SHA-256 | `e947b9f477708acf8e0d67c288d553ee2088f040aaf99df1938c3c34b1f2da6d` |
| Bundle ID | `com.xiketeck.aerosim`（显示名 AeroSIM，中文名“4G模块电话”，开发者 JIANGTAO ZHU） |
| 版本 | 1.0.3 (build 3)，`MinimumOSVersion 17.0` |
| 架构 | 单架构 arm64（thin Mach-O，2,692,752 bytes） |
| 主二进制加密 | `cryptoff=16384, cryptsize=2211840, cryptid=1`（`SC_Info/ModulePhone.sinf` 存在） |
| 扩展 | `PlugIns/ModuleLiveActivityExtension.appex`（WidgetKit Live Activity），同样 FairPlay 加密（cryptid=1） |
| 构建 | `DTXcode 2720`，`DTAppStoreToolsBuild 27C47` |
| 可读区 | 文件头 16 KB、`__oslogstring`（仅 1 条 SwiftUI 警告）、`__DATA_CONST`、`__DATA`、`__LINKEDIT` |
| 加密区 | `__text`、`__stubs`、`__objc_methname/classname`、`__swift5_*`、`__cstring`、`__const`、`__unwind_info` 等全部 `__TEXT` 节 |

### 可读的关键资源

| 资源 | 内容 |
|---|---|
| `zh-Hans.lproj/Localizable.strings` | 274 条文案（功能面最完整证据） |
| `en.lproj/Localizable.strings` | 300 条文案（比中文多 26 条，含“Home Mode / DJI Module Data / Device Admin Panel / Connect to Home Wi-Fi / Disconnect Home Wi-Fi”等） |
| `NumberRegions/zh86.txt`、`en86.txt` | 252,399 行 `86前缀\|归属地` 离线号码归属地库（libphonenumber + ls0f/phone HLR 数据集，2026-11-20 更新） |
| `IncomingCall.wav` | 来电铃声 |
| `Assets.car` | 图标（无分析价值） |

---

## 2. 还原出的 AeroSIM 架构（证据 → 推断）

### 2.1 连接与发现

| 证据 | 推断 |
|---|---|
| `Info.plist: NSBonjourServices = ["_modulephone._tcp"]`；导入 `NWBrowser(Descriptor.bonjour)` | 局域网用 **Bonjour/mDNS 服务 `_modulephone._tcp`** 自动发现模块 |
| 文案：“USB-C 直连时自动优先使用 USB，拔出后恢复 Wi-Fi。通话中保持当前连接。” | 双传输：**USB-C 以太网直连** 优先，Wi-Fi 兜底；通话中不切换 |
| 导入 `NWPathMonitor(requiredInterfaceType:)`、`NWInterface.InterfaceType.{wiredEthernet,wifi,cellular,loopback}`、`NWParameters.requiredInterface / prohibitedInterfaceTypes`、`getifaddrs` | 按接口类型选路；枚举网卡找 USB 网卡地址（对应文案“USB 网卡未取得模块地址，请重新插拔后等待 1–2 分钟”） |
| 文案：“连接家庭 Wi-Fi”“断开家庭 Wi-Fi”“正在断开家庭 Wi-Fi 并恢复热点”“未发现网络，请确认附近有 2.4GHz Wi-Fi”“首次先连接模块热点，搜索并保存 2.4GHz 家庭 Wi-Fi……之后手机和模块连接同一家庭网络即可自动发现” | **“回家模式”**：模块同时支持 AP 热点与 STA 加入家庭 Wi-Fi，App 通过模块 API 触发扫描/连接/断开（模块侧管理能力） |
| 文案：“冷启动可能需要 1–2 分钟”“重连倒计时 %@ · %d 秒后自动重连”“自动连接已暂停”“等待插入模块 · 插上后自动连接” | 连接状态机有 **长超时 + 自动重连倒计时 + 用户可暂停** |

### 2.2 传输与加密（基于导入符号 + 文案）

| 证据 | 推断 |
|---|---|
| 导入 `NWConnection(host:port:using:)`、`NWParameters(tls: tcp:)`、`NWProtocolTCP.Options.{noDelay, connectionTimeout}`、`NWProtocolTLSOptions.securityProtocolOptions` | 传输是 **TCP + TLS**（`securityProtocolOptions` 通常用于自签证书的验证回调 / pinning） |
| 导入 `NWConnection.receiveMessage`；文案“模块发回了无效的数据帧”“模块响应格式异常”“运行诊断包含连接状态、错误与音频帧计数” | 应用层是 **二进制帧协议**（消息边界 + 帧校验 + 帧计数），控制与音频走同一连接 |
| 导入 `CryptoKit`：`Curve25519.KeyAgreement`（X25519 公私钥/共享密钥）、`SharedSecret.hkdfDerivedSymmetricKey(using: SHA256)`、`AES.GCM.seal/open(authenticating:)`、`HMAC.authenticationCode/isValid`、`Curve25519.Signing.PublicKey.isValidSignature` | 在 TLS 之上还有一层 **X25519 ECDH → HKDF-SHA256 → AES-GCM（带 AAD）** 的会话加密 + Ed25519 签名校验；对应文案“在本机与模块之间**加密传输呼叫指令、短信和实时声音**” |
| 未导入 WebRTC / Opus / 第三方网络库（无 Alamofire / Starscream / Protobuf） | 全自研：**8 kHz 级 PCM 分帧加密传输**，音频也在加密帧内 |
| 导入 `AVAudioEngine`、`AVAudioConverter`、`AVAudioSessionModeVoiceChat`、`AVAudioPlayer/Node`、`AVAudioSessionPortBluetoothHFP/USBAudio` | 语音走系统 voiceChat 模式（回声消除），支持听筒/扬声器/蓝牙 HFP/USB 音频输出切换 |
| 导入 `URLSession/URLRequest`、`SFSafariViewController`；文案“设备管理后台”“官网”“隐私政策” | HTTP 只用于打开模块管理后台/支持页/评分，不承载业务 |

### 2.3 配对与信任模型

| 证据 | 推断 |
|---|---|
| 文案：“配对码应为模块生成的 **64 位十六进制字符**”“模块配对码”“旧版连接所用配对码如有保存，保存在本机 Keychain”“升级即插即用不会更改原配对码” | **旧版**：模块生成 32 字节（64 hex）持久配对码，一次配置长期有效，存 Keychain |
| 文案：“打开 App，插上已配置的兼容模块即可使用。换手机、iPad 或模块都无需输入配对码”“即插即用连接使用**临时加密密钥**，不登记模块机主”“模块尚未启用即插即用，请先更新模块服务” | **新版**：USB 直连/即插即用用**临时密钥协商**（ECDH）完成信任，不需要配对码、不绑定机主；对应“模块连接验证失败，请重新插拔；旧模块需更新配套服务” |
| 文案：“连接验证失败，请核对配对码后重新连接”“模块已接入，等待验证 · 冷启动可能需要 1–2 分钟” | 连接后先做一次 challenge 验证（HMAC/签名），失败则拒绝 |

### 2.4 模块侧管理能力（App 调模块 API）

- Wi-Fi：扫描 2.4GHz、连接家庭 Wi-Fi、断开并恢复热点（“回家模式”）
- 数据路由：**机内电话卡流量 / 大疆模块流量 / 上网流量（USB 模块）** 三选一，通话中禁止切换
- 设备管理后台（打开模块自带 Web 后台）
- 错误文案出现 `+CME ERROR: 10` → 模块服务对基带走 AT 指令

### 2.5 功能面（文案 + 符号证据）

| 功能 | 证据 |
|---|---|
| 通话：拨号/接听/拒接/挂断/静音/免提/**通话保持**/**呼叫等待**/DTMF 拨号键盘/音频输出选择 | 文案 + `CallKit`（CXProvider/CXCallController/CXCallUpdate） |
| 通话录音（手动开始/停止、仅本机、导出） | 文案“开始通话录音/停止录音/导出录音/录音由你手动开启，仅保存在本机” |
| Live Activity（灵动岛/锁屏通话状态） | `NSSupportsLiveActivities=true` + `ModuleLiveActivityExtension`（ActivityKit） |
| VoIP 推送预留 | 导入 `PKPushRegistry` + `PKPushTypeVoIP` |
| 来电/通话记录（最多 100 条）、未接、通话筛选 | 文案 |
| 短信：会话视图、未读、草稿、删除（本机 + 模块）、已提交/已读状态 | 文案“删除模块短信会删除模块内对应记录”“已提交给运营商，尚无送达回执” |
| 联系人：系统通讯录选择器导入（`CNContactPickerViewController`）、本机存储、来电姓名匹配 | 导入符号 + 文案 |
| 号码归属地（离线） | `NumberRegions/`（14 MB 前缀库） |
| 多语言 en / zh-Hans / zh-Hant | `CFBundleLocalizations` |
| 实验通话时限（接通后 N 秒自动结束） | 文案 |
| 后台：audio + voip 保活 | `UIBackgroundModes` |
| 无开发者服务器 | 隐私文案明确“没有接收用户通话、短信、通讯录或配对凭证的开发者服务器” |

> 未确认：`Info.plist` 有 `CloudRelayEnabled = true`，但可读区没有任何自定义域名，隐私文案也明确无开发者服务器 —— 可能是历史遗留开关或预留，**无法证实存在云端中继**。

---

## 3. 与 SIMGate 的差距矩阵

| # | 能力 | AeroSIM | SIMGate 现状 | 差距 |
|---|---|---|---|---|
| 1 | 局域网自动发现 | Bonjour `_modulephone._tcp`，App 内 `NWBrowser` | 设备广播 `_simgate._tcp`，但 iOS App **手填 IP**，无浏览 | P1 |
| 2 | USB-C 以太网直连 | 优先 wiredEthernet，拔出回 Wi-Fi，通话中不切 | 无（只 Wi-Fi/relay） | P1 |
| 3 | 家庭 Wi-Fi 模式 | 模块扫描/加入/断开 + 热点回退 | 模块侧无 Wi-Fi 管理 API | P2 |
| 4 | 数据路由切换 | 机内卡/模块卡/USB 三选一 | 无 | P2 |
| 5 | 传输加密 | TLS + X25519→HKDF→AES-GCM + Ed25519，**含音频** | API 走 HTTPS（自签 CA pinning）；**relay 控制连接是明文 TCP**；PCM 裸流仅靠外层 TLS | **P0** |
| 6 | 配对 | 64-hex 持久码 / 即插即用临时密钥；连接后 challenge 验证 | 6 位数字、120s 一次性 + bearer token；`/pair` 无速率限制 | **P0/P1** |
| 7 | 帧协议 | 二进制帧（单连接复用控制+音频，帧校验、帧计数） | HTTP JSON + SSE + 独立音频 HTTP 流（上行为 POST body 追加） | P1 |
| 8 | 通话保持 / 呼叫等待 | 有（`通话保持`、`呼叫等待`） | 无（单通话，只有 dial/answer/hangup/dtmf） | P1 |
| 9 | 通话录音 | 有（本机、可导出） | 无（README 列为未实现） | P2 |
| 10 | Live Activity | 有（WidgetKit 扩展） | 无 | P2 |
| 11 | CallKit 系统通话 UI | 有 | 已有 `CallKitBridge.swift` | 持平 |
| 12 | 号码归属地 | 离线 14 MB 前缀库 | 无 | P2 |
| 13 | 短信删除 / 会话 | 删除本机+模块记录、会话分组、草稿 | 只有 `GET/POST /sms`，**无 DELETE** | P1 |
| 14 | 实验通话时限 / 通话筛选 | 有 | 无 | P2 |
| 15 | 多语言 | en/zh-Hans/zh-Hant | 中文 | P2 |
| 16 | 冷启动长超时 / 重连倒计时 / 暂停自动连接 | 1–2 分钟、倒计时、可暂停 | relay 有指数退避；App 无倒计时/暂停 | P2 |
| 17 | 诊断 | 连接状态/错误/**音频帧计数** | `/diag` 有，无音频帧计数 | P2 |

---

## 4. 改进路线（落到 SIMGate 具体改动）

### P0（安全，先做）

**P0-1 relay 通道加密（设备 ↔ relay ↔ 客户端）**
- 现状：`internal/relay` 的 `SIMGATE/1 id secret` 握手与 Yamux 均为明文 TCP，公网必须靠外层 Caddy/Nginx 或 VPN。
- 改法：握手改为 X25519 ECDH（设备侧持久密钥 + 每次会话临时密钥）→ HKDF-SHA256 → 对 Yamux 每流加 AES-GCM 帧（或整条连接套一层 Noise/TLS，用 `crypto/tls` 自签 + relay 固定设备公钥）。复用 AeroSIM 同构：`X25519 + HKDF + AES-GCM(带 AAD)`。
- 落点：`internal/relay/`（新 `crypto.go`、握手与流包装）、`docs/PROTOCOL.md §5`、`cmd/simgaterelay`。

**P0-2 音频加密 + 帧化**
- 现状：`/api/v1/audio/out`、`/in` 为裸 PCM，只有外层 HTTPS；relay 路径下即明文。
- 改法：定义音频帧 `[type:1][seq:4][ts:4][len:2][payload][tag:16]`，AES-GCM 加密，会话密钥由配对阶段派生（HKDF(shared, "simgate-audio")）；`/diag` 增加 `audio.tx_frames/rx_frames/lost`。浏览器端用 WebCrypto AES-GCM；iOS 端用 CryptoKit AES.GCM（与现有 App 同栈）。
- 落点：`internal/server/audio*.go`、`internal/modem/audio_linux.go`、`internal/webui/static/app.js`、`ios/SIMGate/CallAudio.swift`。

**P0-3 配对防爆破**
- 现状：6 位数字、120 秒、无速率限制；局域网内可在线枚举（10^6 空间，HTTP 并发下可打穿）。
- 改法：`/pair` 按来源 IP 限速（如 5 次/分钟 + 全局 20 次/分钟 + 失败 10 次锁定 5 分钟）；码长改 8 位 alnum（或保留 6 位但加 SPAKE2/PAKE 避免码直接上线）；`pair.json` 只存码的 SHA-256；配对成功立即销毁并记录审计日志。
- 落点：`internal/server/pair.go`、`internal/server/state.go`、`docs/PROTOCOL.md §1`。

### P1（核心体验）

**P1-1 iOS 自动发现 + 自动重连**
- `ios/SIMGate/APIClient.swift`：`NWBrowser(for: .bonjour(type: "_simgate._tcp", domain: nil))` 列出设备（TXT 里已有 `id/version/backend`），点选即连；`NWPathMonitor` 监听接口变化自动重连；加“重连倒计时 / 暂停自动连接”状态。

**P1-2 USB-C 以太网直连**
- 设备侧：OpenWrt 启用 USB gadget NCM + DHCP（或链路本地 169.254.x），`simgated` 监听 `0.0.0.0`；mDNS 同时在 USB 接口广播。
- App 侧：`NWPathMonitor(requiredInterfaceType: .wiredEthernet)` 优先，失败回 Wi-Fi；`getifaddrs` 找 USB 网卡地址；通话中锁定当前接口。

**P1-3 通话保持 / 呼叫等待**
- `internal/modem` 增加 `Hold/Resume`（AT+CHLD=2 / AT+CHLD=1 / AT+CHLD=0；e5 后端用 `mmcli` 对应调用），`call.state` 增加 `held`；API `POST /api/v1/call/hold`、`/resume`；SSE 已能透传 `call.update`。

**P1-4 短信删除 + 会话**
- `DELETE /api/v1/sms/{id}` → `AT+CMGD=<idx>`；`/api/v1/sms` 增加按号码聚合的 `conversation` 视图；返回 `unread` 计数；删除后刷新并推 `sms.deleted`。

**P1-5 音频帧计数与抖动统计进 `/diag`**
- 采集 `frames_sent/frames_recv/seq_gap/bytes`，供“音频连接中断”排查（对应 AeroSIM 的“音频帧计数”诊断文案）。

### P2（功能补齐）

- **P2-1 通话录音**：App 端把下行 PCM 写 `AVAudioFile`（8k mono → m4a），通话结束导出；或设备端 `arecord` 落盘。
- **P2-2 Live Activity**：新增 `SIMGateLiveActivity` WidgetKit 扩展（`NSSupportsLiveActivities` + `ActivityKit`），通话状态 `dialing/ringing/active/ended` 同步。
- **P2-3 号码归属地**：移植 `zh86.txt` 格式（`prefix|归属地`）或压缩成前缀树放设备端，`GET /api/v1/region?number=`；App 本地缓存。
- **P2-4 模块 Wi-Fi 管理**：`/api/v1/net/wifi/scan|connect|disconnect`（OpenWrt `iwinfo`/`uci`），支持“回家模式”。
- **P2-5 数据路由切换**：`/api/v1/net/route {mode: phone|module|usb}`（uci 或 AT），通话中返回 409。
- **P2-6 多语言 / 实验通话时限 / 通话筛选**：WebUI 与 iOS 加 en；`/api/v1/call/dial` 支持 `max_duration`。

---

## 5. 未能确认的项 & 若要继续深挖

以下内容位于加密段，静态分析拿不到，只能靠动态手段：

1. 帧协议具体布局（魔数、长度字段宽度、类型枚举、seq/ts 位宽）
2. TLS 证书形态（是否自签 pinning、SAN、是否复用系统信任）
3. 配对码派生方式（64 hex 是随机密钥还是公钥；即插即用临时密钥的协商顺序）
4. 模块 API 的路径与端口（`_modulephone._tcp` 服务实际端口、管理后台地址）
5. `CloudRelayEnabled` 是否真的启用云端中继

可选下一步（需越狱设备或抓包环境）：
- **解密 IPA**：TrollStore（iOS 14–17）/ 越狱 + `frida-ios-dump` / `dumpdecrypted`，拿到明文 `__TEXT` 后可直接 `strings`/Hopper/Ghidra 还原全部协议；
- **抓包**：模块热点下用 `tcpdump` 抓手机↔模块流量，若 App 做了证书 pinning 则需 Frida 绕过 SSL pinning 后配合 mitmproxy；
- **黑盒探测**：直接对模块的 `_modulephone._tcp` 端口做握手探测（在你有模块的前提下）。

## 6. 产物路径

- IPA：`C:\Users\kl\WorkBuddy\local pc\ipa-extract\AeroSIM-5G-1.0.3-orig.ipa`
- 解包：`C:\Users\kl\WorkBuddy\local pc\ipa-extract\unpack\Payload\ModulePhone.app\`
- 中英文案全文：`C:\Users\kl\WorkBuddy\local pc\ipa-extract\extracted\Localizable-zh-Hans.txt` / `Localizable-en.txt`
- Info.plist 摘要：`C:\Users\kl\WorkBuddy\local pc\ipa-extract\extracted\Info-summary.json`
