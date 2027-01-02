# SIMGate for iOS（原生 SwiftUI App）

仿 iPhone 自带「电话 / 信息」的原生 App，局域网直连 `simgated` 设备：

- **电话**：最近通话（本地记录）、iOS 风格拨号键盘、全屏来电/通话界面（接听、拒绝、挂断、静音、免提、通话中拨号键盘 DTMF、通话计时；界面顶部显示当前运营商与 5 格信号）
- **信息**：会话列表、气泡对话、发送短信、新短信/未接来电本地通知；App 图标与「信息」标签显示未读短信 + 未查看未接来电的角标
- **联系人**：读取 iPhone 系统通讯录（只读，需授权），「联系人」标签页可按姓名/号码搜索，点进联系人后对其任一号码直接「呼叫」或「发信息」；通话记录、短信会话、来电全屏页、CallKit 来电与本地通知都会显示联系人姓名
- **系统通讯录联动**：在系统「通讯录」打开联系人 → 共享联系人 → 选择 **SIMGate**，可选号码直接「呼叫 / 发信息」（通过 `simgate://` 链接唤起 App）；也支持快捷指令 / 其他 App 直接打开 `simgate://call?number=…`、`simgate://sms?to=…&body=…`
- **双向语音**：`AVAudioEngine` + `.voiceChat` 模式（回声消除），8 kHz PCM 经 `/api/v1/audio/out` 与 `/api/v1/audio/in` 实时收发。外呼在 `dialing` 阶段先预热音频引擎，设备报告 `alerting`（响铃）后才拉流，响铃阶段能听到运营商回铃音、彩铃或忙音提示；来电在接通后才建立音频
- **免装描述文件**：App 会通过 `http://<设备>:8080/ca.crt` 下载设备的本地 CA，并在 `URLSession` 中固定（pinning），不需要在 iPhone「设置」里安装信任证书（Safari / PWA 仍需要）
- **后台保活**：开启 `UIBackgroundModes: audio`，用静音循环让 App 在锁屏后仍保持 SSE 连接，来电时响铃（仅自签/侧载使用，非 App Store 审核方案）
- **铃声/振动**：代码生成双音铃声（`AVAudioPlayer` + `AudioServicesPlaySystemSound` 振动）；遵循系统静音模式（静音时只振动不响铃）

## 工程结构

```
ios/
  SIMGate.xcodeproj          可直接用 Xcode 打开（也可 xcodegen 重新生成）
  SIMGate/
    SIMGateApp.swift         @main + AppDelegate（通知）
    Models.swift             API 模型与日期格式化
    Utilities.swift          Keychain、本地通知
    APIClient.swift          HTTP API、SSE、本地 CA 下载与证书 pinning
    AppModel.swift           全局状态：配对、轮询/SSE、来电、历史、音频协调、系统联系人、深链
    CallAudio.swift          AVAudioEngine 双向 8k PCM 通道
    ContactsStore.swift      读取系统通讯录（CNContactStore）与号码归一化匹配
    Ringer.swift             铃声/振动 + 后台静音保活 + WAV 生成
    Views/                   PairView、CallScreen、RecentsView、KeypadView、ContactsView、MessagesView、SettingsView
    Info.plist               麦克风/通讯录/本地网络权限、URL scheme（simgate://）、ATS、后台音频 + voip、文件共享（录音文件）
    Assets.xcassets          App 图标（脚本生成）
  SIMGateShare/              系统通讯录「共享联系人」分享扩展（解析 vCard，呼叫/发信息）
  .gitignore
```

## 在 Mac 上安装（推荐）

1. 安装 Xcode（App Store 免费），打开 `ios/SIMGate.xcodeproj`。
2. Xcode → Settings → Accounts 登录你的 Apple ID（免费个人账号即可）。
3. 选中 **SIMGate** target → Signing & Capabilities：
   - Team 选你的 Personal Team；
   - 把 Bundle Identifier 改成一个唯一的（例如 `com.yourname.simgate`）。
4. iPhone 用数据线连 Mac，信任电脑；iPhone 上首次安装后需在 **设置 → 通用 → VPN与设备管理 → 开发者 App** 里信任你的证书；iOS 16+ 还要在 **设置 → 隐私与安全性 → 开发者模式** 打开并重启。
5. Xcode 选择你的 iPhone，点 Run（▶）。
   - 免费 Apple ID 的签名 **7 天过期**，过期后重新 Run 一次即可；付费开发者账号（$99/年）为 1 年。
   - 美版有锁机只锁运营商，不影响 WiFi、蓝牙和侧载 App；不需要插 SIM 卡。

## 没有 Mac（GitHub Actions 构建 + Windows 侧载）

仓库自带 GitHub Actions 工作流 `.github/workflows/ios.yml`，自动构建**未签名 IPA**（已实测：`macos-15-intel` 上约 2 分钟构建出 arm64 `SIMGate-unsigned.ipa`），并把当次运行编号写入 App 的构建号供安装后核对。

1. 仓库：<https://github.com/k0ngl0ng/simgate>（修改 `ios/` 后 push 会自动触发，也可在 **Actions → Build iOS unsigned IPA → Run workflow** 手动触发）。
2. 等构建变绿，进入该次运行页面底部 **Artifacts**，下载 `SIMGate-unsigned-ipa` 并解压得到 `SIMGate-unsigned.ipa`；或命令行：

   ```sh
   gh run download -R k0ngl0ng/simgate -n SIMGate-unsigned-ipa
   ```
3. Windows 上安装 [Sideloadly](https://sideloadly.io/)（另需安装 Apple Devices 或 iTunes 驱动），数据线连接 iPhone：
   - 把 `SIMGate-unsigned.ipa` 拖进 Sideloadly；
   - **Apple Account** 填你的 Apple ID（免费账号即可，建议用专门的小号）；
   - 可自定义 Bundle ID，点 **Start** 开始签名安装（Sideloadly 会提示输入 Apple ID 密码/验证码，仅用于本机签名）；
   - 首次运行前在 iPhone **设置 → 通用 → VPN与设备管理** 信任你的开发者证书，并在 **设置 → 隐私与安全性 → 开发者模式** 打开开发者模式（iOS 16+，需重启一次）。
4. 也可以用 AltStore / Ivy 等侧载工具，原理相同（用你的 Apple ID 对未签名 IPA 重签）。

> 免费账号签名 7 天到期，到期后用 Sideloadly 重新安装一次即可（App 内已保存的配对令牌不会丢，但设备端重新生成配对码更省事）。
>
> 注意：`runs-on` 用的是 `xcode-27`（macOS 27，Apple Silicon），镜像带 Xcode 27.1/27.2/27.3，工作流优先选 `Xcode_27.1.app` 并在构建后校验 `DTSDKName=iphoneos27*`（不满足直接失败）。只有 iOS 26 及更早 SDK 构建的 App 在 iPhone Duo 上会被居中留白，所以不能再用 Intel 的 `macos-15-intel`。

## 首次配对

1. 手机连接设备热点 `Changxing60-OpenWrt`（密码 `12345678`）。
2. 在设备上生成配对码（或手机浏览器开 `http://192.168.9.1:7681` 终端执行）：

   ```sh
   /usr/bin/simgated pair -ttl 3600
   ```

3. 打开 App，服务器地址默认 `https://192.168.9.1:8443`，输入 6 位配对码与设备名称，点「配对并连接」。
   - 首次联网时 iOS 会弹出「允许 SIMGate 查找并连接到本地网络上的设备」，请点 **允许**；
   - App 会自动从 `http://192.168.9.1:8080/ca.crt` 取设备本地 CA 并固定到 HTTPS 连接；
   - 若设备端 CA 被重置（`/etc/simgate/tls` 被清空），解除配对后重新配对即可；
   - HTTPS 不通时可临时把地址改成 `http://192.168.9.1:8080`（原生 App 不需要 HTTPS 也能用麦克风，但明文仅适合可信局域网）。

## 使用说明

- **拨号**：底部「拨号键盘」→ 输入号码 → 绿色呼叫键；通话页显示状态与计时。
- **来电**：App 在前台时弹出应用内全屏来电页（顶部同样显示运营商 + 信号）；在后台/锁屏时若开启「后台来电使用系统界面」则通过 **CallKit** 上报，显示系统级全屏来电界面（锁屏全屏、系统铃声，可点「接听/拒绝」）。国行 iPhone 等 CallKit 受限机型会自动改用应用内铃声 + 重复通知兜底（点击通知或回到 App 即显示全屏来电页）；可在「设置 → 来电」手动切换。接听后自动建立双向语音。
- **双向语音与通话控制**：接通（`active`）后自动建立音频（设备端最多等待 6 秒 voice 场景就绪，设备返回 501 表示「尚未就绪」，App 保留引擎每 0.4 s 重试，不会把 501 当故障或反复重启引擎），通话页会提示「正在建立通话音频…」。外呼拨号阶段先预热音频引擎，设备报告 `alerting` 后立即拉 `/api/v1/audio/out`（设备此时才打开语音 tap，回铃音/彩铃/忙音 0.2 s 内出声）；响铃阶段未出流时提示「正在接通回铃音…」。通话中设备本机听筒/喇叭静音、设备本机麦克风增益归零（设备端每 250 ms 重新置位，防厂商守护在接通时改回），声音只走手机。通话页提供 **静音**（手机上行改发 0 帧 + 设备本机麦克风归零，对端听不到）、**免提**（`overrideOutputAudioPort` 切换后 0.25 s / 0.9 s 双次校验路由，不符则用 `.defaultToSpeaker` 重建会话与引擎，最多重试 4 次）和 **键盘**（发送 DTMF 按键音，用于 10086/10010 等客服与 IVR 菜单，输入数字会显示在号码下方并可删除）。下行 8 kHz PCM 采用**自适应增益 + tanh 软限幅**（听筒目标 RMS≈0.16 满幅、增益 1×–6×；免提目标≈0.32、增益 1×–14×，免提切路由同时抬高响度），同时改善听筒音量偏小与运营商提示音过响削波的问题。以上四项（接通前回铃音、免提、静音、通话音量）已在 iPhone 17e / 17 Air 的 v0.8.1 build 27 上实测通过；build 30 新增的保持/恢复、归属地、短信删除、断线重连横幅与双向录音同批实机复测通过。v0.9.0（build 32）起语音上下行使用 **audio v2 加密帧**（`?enc=v2`，CryptoKit AES-256-GCM，密钥由配对 token 经 HKDF 派生，设备端不存明文 token/密钥）；老设备无 `audio_enc` 特性时自动回退明文。加密音频双向通话已在 iPhone 17e + 0.9.0 设备（2026-12-28）实测通过，`/api/v1/diag` 显示 `enc=true`、上下行帧数递增、`dropped=0`
- **重试安全（v0.9.1）**：发送短信与拨号带 `request_id`，超时/断网后重试沿用同一 ID，设备端回放原结果，不会重复发送或重复拨号。
- **删除**：短信会话列表左滑删除整个对话（二次确认，设备端逐条删除）；会话内气泡左滑直接删单条（也可长按 → 删除短信）；最近通话每行左滑删除本地记录（build 34）。
- **iPhone Duo 适配（v0.9.2，build 37）**：
  - 构建改用 `xcode-27` 运行器 + Xcode 27.1（iOS 27.1 SDK），App 在 Duo 内屏不再被系统按手机比例居中留白；`Info.plist` 放开横屏（`Portrait` + `LandscapeLeft/Right`），合上外屏横放/帐篷姿态可旋转。
  - 宽屏（展开内屏约 890 pt、横屏）时各页内容居中限宽——最近通话/联系人/会话列表 640 pt、会话详情 680 pt、设置与声音选择 700/680 pt、配对页 480 pt、通话页 520 pt、拨号键盘 380 pt；紧凑屏（普通 iPhone、Duo 合上外屏）保持原样。
  - 拨号键盘按可用高度计算键径（44–72 pt），横屏改为「键盘在左、拨打键在右」两栏，短屏不再挤压拨打键。
  - 通话页在高度 < 520 pt 时自动可滚动，避免合上外屏横放时挂断键被裁切；iOS 18+ 标签栏用 `sidebarAdaptable`，宽屏时变为侧边栏，普通 iPhone 外观不变。
- **来电接听后无音频修复（v0.9.3）**：来电时 App 在后台已上报 CallKit，随后用户打开 App 在应用内点「接听」时，那张**未被系统接听**的 CallKit 通话会一直占着音频会话，App 自己激活会话报 `!int`（OSStatus 560557684），`/audio/out` 根本没发出，表现为接通后一直恢复引擎、没有声音。现在应用内接听会先结束这张挂起的 CallKit 上报（`endPendingCallForInAppAnswer`），`CallAudio.start` 只有「CallKit 管着且确实由系统界面接听」时才等 CallKit 激活；有 CallKit 通话在管时不再 `setActive(false)` 去和系统抢会话。
- **音频诊断增强（v0.9.3）**：音频日志保留 200 条，设置 → 通话音频显示全部日志并新增「复制全部日志」按钮；日志补充 `ensureAudio call=…`、`callkit managing/answered`、`start returned: streaming/http/err` 等行，便于下次贴文本定位。
- **锁屏 CallKit 接听后上行无声修复（v0.9.4）**：日志显示引擎在 CallKit `didActivate` 之前 110 ms 就被看门狗建好，`didActivate` 又无条件 `setCategory` 重置 IO，路由连续变动三次后引擎仍 `isRunning=1` 但输入 tap 不再回调（整通 `micPeak=0`），对端听不到。现在 `start()` 在 CallKit 激活完成后才武装看门狗、引擎若早于最新 `didActivate` 则重建；`didActivate` 仅在类别/模式/选项确有差异时才 `setCategory`；新增麦克风看门狗（流式期间 tap 超过 1.5 s 无回调即重建引擎，最多 2 次）；上行统计行增加 `tap=回调/帧数` 与 `convErr=`，可区分“引擎输入死”（tap=0）和“路由麦克风本身静音”（tap>0 且 micPeak=0）。
- **上行无声根因修复（v0.9.5）**：build 41 实机日志显示 tap 正常回调（`tap=20/96000f`）但 `convErr` 与 `tap` 相等、`micPeak=0`——原先共用一个 `AVAudioConverter`，每个 tap 缓冲都喂 `endOfStream`，首次之后转换器进入结束态，后续全部返回 0 帧，上行只剩补零静音。现改为纯 Swift 盒式（面积平均）降采样：把 tap 原始格式（Float32/Int16、交错或否）按子采样相位连续地降到 8 kHz S16，48 kHz→8 kHz 每输出点平均 6 个输入点；首包记一条 `tap #1: sr/ch/frames/float/int16/interleaved` 日志。
- **日志修正（v0.9.6）**：v0.9.5 的 `tap #1` 格式行原本每 2 秒随上行统计清零重复打印，现改为每引擎只打一次（独立标志位 `tapFormatLogged`）；音频行为无改动。
- **杂音与来电画面闪现修复（v0.9.7）**：① 应用内接听后 `/status`/SSE 仍可能返回 `ringing`，旧逻辑会把焦点翻回来电画面并停掉刚启动的音频（日志里 gen=1 0.9 s 后 `stop`，1.2 s 后再 gen=3），现用 12 s 乐观 `active` 覆盖，不再闪回来电界面、音频一次启动；② 下行改为 200 ms 抖动缓冲（首播前预缓冲 200 ms，此后保持约 200 ms 在播队列），原来每收到 40 ms 分片立刻 schedule，只有 40–80 ms 余量，设备/Wi-Fi 抖动时播放器断粮，听筒会“啪/咯哒”；③ 上行降采样改为 159 抽头 Hamming 窗 sinc FIR（48 kHz 下 3 kHz 内平坦、4 kHz 处 -50 dB）加分数线性插值，替代 6 点盒式平均（阻带仅 ~10 dB，4–8 kHz 会折叠成噪声）；`dl` 日志新增 `q=队列帧数` 及预缓冲完成行。
- **积压回收与日志导出（v0.9.8）**：① 下行抖动缓冲改用 Float 样本队列；若设备因网络抖动突发补发导致积压（build 47 的 call 164 出现 `q=7360f` 一直不降、通话滞后约 1 s），现在每次收到分片时最多从队首丢弃 80 帧（10 ms），把 `pending+q` 平滑降回 2400 帧（300 ms）以内；引擎重建时清空待播队列与预缓冲，避免恢复后等旧缓冲。`dl` 日志新增 `drop=` 累计丢弃帧。② 设置 → 通话音频：新增「导出日志」分享 `.txt`（带版本/机型/iOS 头）与「保存日志到文件 App」（`Documents/Logs/simgate-audio-<时间>.txt`），复制按钮同样带文件头。\n- **通话录音**：通话中（`active`）点「录音」开始，文件为 8 kHz 单声道 WAV，**混合对方下行与本机麦克风（双方声音）**，保存到 `Documents/Recordings/通话录音-yyyyMMdd-HHmmss.wav`；停止后通话页出现「导出录音」，也可在**设置 → 通话音频 → 录音文件**查看全部录音、分享或左滑删除。build 30 起 App 开启文件共享，可直接在 iPhone **文件 App → 我的 iPhone → SIMGate → Recordings** 里找到录音文件（build 29 只能通过 App 内分享按钮导出）。双向混音与文件 App 可见性已在 iPhone 17e / 17 Air 的 v0.8.1 build 30 上实测通过（2026-12-28）。
- **免提音量提升（v0.9.9）**：免提（扬声器）一路仍是 `playAndRecord` + `.voiceChat`（保住 AEC 回声消除），系统按「通话音量」而不是媒体音量定上限，旧版切换只改路由、响度几乎不变。现在 `setSpeaker`/`applySpeakerRoute` 会把扬声器状态同步给下行增益逻辑（`dlSpeakerBoost`，downLock 保护）：免提时自适应目标 RMS 由 0.16 抬到 0.32、增益上限 6×→14×（约 +6 dB，tanh 软限幅照旧防削波），切回听筒即恢复；`dl` 诊断行新增 `spk=0/1` 以便核对。
- **挂断/按键响应（v0.9.10）**：设备执行挂断（`mmcli --hangup`）约需 2 s，旧版点挂断后界面毫无变化，再按一下常落到刚露出的拨号页呼叫键（与红色挂断键位置重合）上直接重拨。现在点挂断立刻把该通话标为挂断中（`hangingUpIDs` 变 `@Published`，按钮变「正在挂断…」并禁用、中触感 `UIImpactFeedbackGenerator`）；设备确认后由 `endingCall` 在通话页停留约 0.8 s 显示「通话已结束」再关闭；全部圆形按键/数字键换成 `PressableButtonStyle`（按下缩小+变暗）；通话页关闭后 1 s 内拨号呼叫键冷却（`lastCallScreenClosedAt`），不会第二下误触重拨。
- **配对去重（v0.9.11）**：原生 App 配对时也会带上设备安装级实例 ID（`APIClient.instanceID()`：首次生成小写 UUID 存 Keychain `instance`，解除配对不删）。设备端（`simgated` 0.9.6+）收到同 `instance` 的配对请求会先顶替该实例的旧客户端记录，旧 token 立即失效；iOS App 重装/重新配对后不会再在设备后台留下同名重复的 `iPhone` 记录。对旧设备端（无 `instance` 语义）无影响，只是被忽略。
- **设备后台（v0.9.12）**：设置 → 连接 → 「设备后台」在 App 内分段切换两个网页后台：**SIMGate 设备页**（`https://<设备>:8443`，`WKWebView` 用 Keychain 里已固定的本地 CA 校验自签证书，并在 documentStart 把 App 现有 Bearer token 注入 `localStorage['simgate.token']`，免重新配对）与 **UFI 工具台**（`http://<设备>:2333`，QCI/小区/AT 等；首次进入且本地无登录记录时注入初始口令 `admin` 的 SHA-256，改过口令后在页面登录一次即持久化）。站点数据用默认持久化存储；导航只允许设备 host，其他链接交系统浏览器打开，`target=_blank` 在当前 WebView 内打开。：「信息」页查看会话、发新短信；新短信到达会弹本地通知。
- **电量与短信双卡（v0.9.13）**：拨号页与通话页顶部的运营商徽标（`ServiceBadge`）在信号、运营商旁新增设备电量图标与百分比（来自 `/status` 的 `battery`，充电显示闪电，≤20% 变红；无电池的设备不显示）。设备端 0.9.7+ 的双卡机型在短信会话输入框上方显示「发送卡」分段选择（卡1/卡2，默认当前激活卡，记住上次选择），发送时 `POST /api/v1/sms` 带 `card`；已发气泡上方标出「卡1/卡2」。**拨号暂不支持按次选卡**：ModemManager 语音绑定在激活卡上，换卡要 `e5-sim 0|1` 重启 ModemManager 并切数据连接（见 CHANGES-0.9.0 §25）。
- **配对页不展示热点口令（v0.9.14）**：`PairView` 的「如何配对」不再写死热点名与 WiFi 密码（原来写的是本机部署时的 `Changxing60-OpenWrt` / `12345678`，换一台设备就不对，也不该明文显示），第 1 条改为「手机先连上设备的热点（热点名与密码以部署时设置的为准）」，第 2 条与脚注里的 `192.168.9.1` 改为 `<设备地址>` 占位；服务器地址输入框仍保留默认 `https://192.168.9.1:8443` 作为便捷填充。
- **多设备配对与切换（v0.9.15）**：本机可同时记住多台已配对设备（各自独立的地址、令牌与固定 CA，存 Keychain `devices`），在 **设置 → 设备顶部（当前设备行）→ 已配对设备** 里点选即切换，不需要重新配对。列表支持左滑改名（别名优先于设备自报名称/主机地址）与删除，「配对新的设备」在弹窗里复用配对页；旧版单设备配对首次启动自动迁移为第一台。切换会完整停掉上一台的 SSE/轮询/音频/来电并重置界面，通话记录与未读角标按设备分开保存；**正在通话中禁止切换、新增或解除当前设备**；401 只清理当前设备并自动回落到下一台。同一时间只连接一台设备，来电、短信与后台保活跟随当前设备。设置 →「解除当前设备配对」只删除当前设备，其余保留并自动切换。
- **CallKit 系统来电界面的键盘与扬声器（v0.9.16）**：来电从系统 CallKit 界面接听后，锁屏/灵动岛的通话界面里「拨号键盘」与「扬声器」此前无响应。「拨号键盘」是因为 `CXCallUpdate.supportsDTMF` 一直报 `false` 且 `CXPlayDTMFCallAction` 只 `fulfill()` 不转发——现在上报/接通时都声明 `supportsDTMF = true`，`CXPlayDTMFCallAction.digits` 经新增的 `CallKitBridge.onDTMF` → `AppModel.systemDTMFAction` 逐字符走与 App 内键盘相同的 `sendDTMF`（`POST /api/v1/call/dtmf`）。「扬声器」按钮由系统直接翻转 `AVAudioSession` 路由，没有 delegate 回调——现在 `CallAudio` 在 `routeChangeNotification` 里用 `syncSpeakerFromRoute` 采用系统实际路由（内置扬声器/听筒）同步 `speakerOn` 与下行免提增益，`configureSession` 在 CallKit 接管会话后不再用 `.none` 抢回听筒。日志新增 `callkit dtmf action …` 与 `speaker synced from system route: …`。
- **扬声器状态跨通话修复（v0.9.17）**：上一通在通话页按过扬声器后，下一通接通时偶尔仍默认扬声器。根因是 v0.9.16 的 `syncSpeakerFromRoute` 在任意 `routeChangeNotification` 都会把实际路由写回 `speakerOn`：`stop()` 虽已复位，但拆会话/下一通启动阶段残留的 `.speaker` 路由触发 routeChange，又把 `speakerOn` 同步回 `true`。现新增 `routeSyncArmed`，仅在 `applySpeakerRoute` / `reconfigureForSpeaker` 之后的活动通话内、且 `callKitOwned && sessionWanted && engine != nil && !recovering` 时采用系统路由；`stopInternal` / `prewarm` / `stop` 复位该标志；`configureSession` 恢复每次新通话强制 `overrideOutputAudioPort(speakerOn ? .speaker : .none)`；`start()` 在 `!sessionWanted` 时清空 `speakerOn` 与免提增益。
- **通话音频策略纯函数化 + CallKit 降级（v0.9.18）**：把 `CallAudio` 里的会话/路由判定抽到 `CallAudioPolicy.swift`（纯 Foundation，无 AVFoundation 依赖）：`startSessionPlan`（CallKit 语音会话保留 / 重新配置 / 仅重新激活 / 不动）、`adoptedSpeakerFromSystemRoute`（仅在本通 CallKit 通话活跃且 `routeArmed` 时采用系统扬声器路由）、`speakerVerifyDecision`（忽略/通过/修复/放弃）、`shouldDeactivateSession`、`shouldRebuildEngineAfterCallKitActivation`、`didActivateNeedsCategory` 及 CallKit 错误分类；`CallAudio` / `CallKitBridge` 改为调用这些函数，行为不变。新增 `ios/Package.swift` + `ios/Tests/SIMGatePolicyTests/CallAudioPolicyTests.swift`（表驱动用例，覆盖全部输入组合与跨通话扬声器泄漏守卫），CI 在打包前执行 `swift test`。CallKit 增强：`reportNewIncomingCall` 失败按 `com.apple.CallKit.error.incomingcall` 错误码分类，`unentitled`（code 1）按构建版本持久化降级（`simgate.callkit.unentitledStamp`），本构建内后续来电直接走本地铃声 + 重复通知，不再反复请求系统界面；设置页显示「系统来电界面已降级」并提供「重试系统来电界面」（清除降级标记并重新尝试），切换开关或升级 App 版本（版本/构建号变化）会自动重试。系统来电动作（接听/挂断/静音/键盘/保持）遇到已不认识的 UUID（如系统重建通话 UI）时不再写入已接听集合，而是计数并通过 `onStaleAction` 写入音频日志「callkit stale action ignored」，不影响当前通话。
- **CallKit 被拒改用 LiveCommunicationKit（v0.9.19，国行）**：CallKit 上报来电返回 `unentitled`（国行 iPhone 的常见限制）时，`CallKitBridge` 用同一 UUID 改走 `LiveCommunicationKit`（iOS 17.4+，`ConversationManager`；新增 `LiveCommKitBridge.swift`）重新上报，成功后持久化 `simgate.callui.callkitRestricted`，之后来电直接使用 LiveCommunicationKit；两者都不可用（或系统 < 17.4）才锁存本构建不可用并回退应用内铃声 + 重复通知。接听（`JoinConversationAction`）/挂断/静音/DTMF（`PlayToneAction`）转发到与 CallKit 相同的回调，上报异步 XPC 期间到达的挂断会被缓存后补发 `conversationEnded`；`didActivate` 音频会话处理（分类校正、扬声器覆盖、激活计数）两个后端共用。`CallAudioPolicy` 新增 `resolvedBackend` / `incomingFailureAction` / `shouldDefaultSystemCallUI`（国行在支持 LCK 的系统上默认开启系统来电界面）；重复 UUID 视为已受理，DND/黑名单等瞬时错误不再误锁存。设置 → 来电 显示当前「系统来电界面」后端，「重试系统来电界面」同时清除不可用锁存与 `callkitRestricted`。美版等不受限机型行为不变（仍走 CallKit）。
- **未读角标**：App 图标角标 = 未读短信数 + 未查看未接来电数（「信息」/「最近通话」标签也会显示各自数量）。打开某个会话会清除该会话的未读短信；打开「最近通话」标签会清除未接来电角标。未读状态保存在本机（设备 API 没有标记已读接口）：新版本首次启动会把当时已有短信视为已读，之后到达的新短信才计数；没有被 App 读取过的设备短信会按设备未读标记计入。
- **联系人**：底部「联系人」页首次打开时点「允许访问联系人」（或在「设置 → 联系人」授权）。授权后可搜索姓名/号码，进入联系人详情对任一号码点「呼叫」或「信息」；选「信息」会切到「信息」标签并直接打开该号码的会话、弹出键盘。设置里可查看已读取数量、重新读取，未授权时可跳到系统设置开启。联系人只在本机读取（`CNContactStore`，只读权限），不会上传给设备或网络。
- **在系统通讯录里用 SIMGate**：iOS 不允许第三方 App 取代系统「电话 / 信息」（国行更不支持改默认拨号/短信 App），所以系统联系人卡片上的电话/信息按钮仍然走系统。替代做法：系统「通讯录」→ 打开联系人 → **共享联系人** → 在分享面板里选 **SIMGate** → 选号码点「呼叫」或「发信息」，会自动切回 SIMGate 完成操作（拨打立即外呼；发信息直接进入会话并聚焦输入框）。分享面板里的 SIMGate 需要先安装 v0.7.0 及以上版本并至少启动过一次。
- **URL scheme**：`simgate://call?number=13800138000` 直接拨号；`simgate://sms?to=13800138000&body=你好` 打开该号码会话并预填内容（可配合「快捷指令」自动化，例如轻点背面触发）。
- **应用图标**：设置 → 外观 → 应用图标，可在 5 套图标中切换：信号（默认）、电话（iPhone 原生绿色听筒风格）、蓝底电话、信息（绿色气泡）、深色信号；使用系统原生 `setAlternateIconName` 接口，切换时系统会弹一次确认提示。
- **设置**：设备信息、**已配对设备（多设备切换 / 改名 / 删除 / 配对新设备）**、连接状态、后台保活开关、省电模式、**声音**（来电铃声 / 通知提示音选择与试听）、来电方式（含「静音模式」状态显示）、通话音频诊断（权限/引擎/传输/HTTP 状态）、解除当前设备配对；「关于」显示应用版本号与 GitHub Actions 构建号，用于核对 IPA 是否更新成功。
- **声音**：来电铃声默认「马林巴琴」，通知提示音默认「音符」（iOS 短信提示音）；除内置合成音色外，选择页还会读取 iPhone 系统内置的提示音与铃声（`/System/Library/Audio/UISounds` 等，如经典短信音、新邮件、语音留言、系统铃声），支持搜索、点击试听。内置音色为 App 实时合成，不打包音频文件；选中的系统通知音会复制到 `Library/Sounds` 供通知使用。注意：系统 CallKit 全屏来电的铃声由 iPhone「设置 → 声音与触感 → 电话铃声」决定，App 无法修改；App 内来电页和后台兜底响铃用这里选的来电铃声。

### 省电模式与版本号

- **省电模式**（「设置 → 连接 → 省电模式」，默认关闭）：关闭时固定每 2 秒轮询一次 `/status`，和之前行为一致；开启后由 SSE 事件流驱动即时更新，**空闲时每 15 秒、通话中每 1 秒**才查询设备（空闲时短信约每 45 秒、设备信息约每 90 秒刷新一次），可明显减少后台唤醒和耗电。代价是事件流若异常断开，最多晚约 15 秒才由轮询兜底恢复。
- **版本号与构建号**：`MARKETING_VERSION`（当前 `0.9.17`）在 Xcode 工程中维护；每次 GitHub Actions 构建会用运行序号覆盖 `CURRENT_PROJECT_VERSION`。安装新 IPA 后到「设置 → 关于」查看 `版本` 与 `构建号`：构建号变了就说明新包已覆盖安装成功；没变则是 Sideloadly 没有覆盖或装的还是旧包。

### 已知限制

- 没有 Push 服务器（无 APNs VoIP 推送），**彻底上滑杀掉 App 后**无法响铃或弹出系统来电；保持后台运行（静音保活 + 后台音频权限）时锁屏可收到 CallKit 全屏来电。
- `UIBackgroundModes` 必须同时有 `audio` 与 `voip`：iOS 26 起 `callservicesd` 会拒绝未声明 VoIP 后台模式的 CallKit Provider，表现为上报失败、只剩通知条幅。上报失败的具体错误会显示在「设置 → 来电」开关下方，便于真机排查。上报期间不启动应用内铃声（避免先响约 1 秒应用铃声再切到系统铃声的双铃声），改由静音保活循环 + 看门狗托底；只有系统受理后由系统铃声接管，失败、被拒或 2.5 秒内无回调都会自动回退为应用内铃声 + 重复通知。此外，上报 CallKit 的同时会预约一条 3 秒后的系统级备用通知（受理或回退时取消），即便 App 在回调前被系统挂起也能响；振铃期间静音保活循环（KeepAlive）不再暂停，CallKit 受理并停掉本地铃声后仍由它维持后台存活，避免 App 被挂起导致后续来电漏收。
- CallKit 只在 App 不在前台时用于来电；App 在前台时仍使用应用内全屏来电页。若系统拒绝 CallKit（如系统正在通话中），会自动回退到本地通知 + 应用内铃声。
- 美版 iPhone 支持 CallKit；国行 iPhone 因地区限制可能不显示系统级 VoIP 来电界面。App 默认在地区为中国大陆的机器上关闭 CallKit（改用应用内铃声 + 通知兜底），其他地区默认开启；可在「设置 → 来电 → 后台来电使用系统界面」随时切换。切换后无需重装。
- 无法成为系统默认电话/短信 App：系统「电话」「信息」以及联系人卡片上的电话/信息按钮无法替换为 SIMGate；从系统联系人发起请用「共享联系人 → SIMGate」，或在 SIMGate 的「联系人」标签页操作。
- 本地 `最近通话` 历史只记录这台手机上的拨打/来电，不同步多设备；设备端 API 没有历史接口。
- 通话音频是 8 kHz 单声道（与设备端 e5 语音通路一致），不是高清语音。
- 免费签名 7 天到期需重新侧载。

## 排查：来电不响铃

1. 确认 App 已在 **设置 → 通知 → SIMGate** 允许通知与声音；通知横幅之外，来电还会播放 `.playback` 铃声并振动。手机处于静音模式时与系统电话一致：只振动、不响铃（「设置 → 来电」会显示当前读取到的静音状态；读取不到时按响铃处理）。
2. 保持「后台保持连接」开启（默认开）。锁屏后 App 靠一个无声循环音频保持运行；如果之前被其它音频/来电打断，会在 5 秒内自动重启。彻底上滑杀掉 App 则无法响铃。
   后台/锁屏来电会走 CallKit 显示全屏来电界面；若没有全屏界面只看到横幅，先确认没有开启「勿扰模式/专注模式」，并确认 App 未被系统挂起（回到前台看连接状态是否在线）。国行机型如 CallKit 不显示，请到「设置 → 来电」关闭「后台来电使用系统界面」——之后来电会在后台响铃 + 重复通知，点击通知即打开全屏来电页；也可查看「设置 → 连接 → 通话音频」确认保活状态。
3. 用另一台手机打设备 SIM 卡号，复现后可在电脑上查看设备诊断日志，确认设备是否发出了 `ringing` 事件、App 当时有没有轮询/SSE：

   ```sh
   curl -H "Authorization: Bearer <token>" http://192.168.9.1:8080/api/v1/diag | head -c 2000
   ```

   - 有 `event call.update … dir=in state=ringing`：设备侧正常，问题在 App 是否存活/音频被系统挂起；
   - 完全没有该事件，且 `calls` 也没有：ModemManager 侧没有发现来电，需查设备 ModemManager；
   - 事件后没有任何 `status by iPhone` 或 `sse` 连接：App 被挂起或网络断开。

## 设备本机静音

设备自带屏幕/铃声默认会响。SIMGate 部署脚本/手动配置已关闭本机响铃：

```sh
uci set e5-plugin-phone.settings.ring_sound='0'   # 来电铃声
uci set e5-notify.sms.sound='0'                    # 短信提示音
uci commit
```

（`/etc/config/e5-plugin-phone` 不存在时先 `touch`；也可设置 `e5-audio.main.volume=0` 全局静音。）这样来电只有 iPhone 提醒，声音也只从 iPhone 播放。
