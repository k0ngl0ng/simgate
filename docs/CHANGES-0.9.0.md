# SIMGate 0.9.0（P0 安全加固）变更说明

- 提交：`673c51f`（分支 `main`），构建：GitHub Actions run 32（build 32）
- 版本号：`0.9.0`（`cmd/simgated/main.go` 与 `ios/SIMGate.xcodeproj` 的 `MARKETING_VERSION` 同步）
- 范围：AeroSIM 差距清单中的 P0（安全）三项 + P1-5 音频帧计数诊断；不改中继代理语义、不改配对码格式（仍 6 位数字）
- 兼容性：旧客户端（build ≤ 30 / 旧 Web 缓存）不带 `?enc=v2`，仍走裸 PCM 与旧配对流程；旧 `simgated` 没有 `features.audio_enc`，新 App 自动回退明文

## 1. 语音音频端到端加密（P0-2，audio v2）

- 新包 `internal/audioframe`：帧格式 `type(1) | seq(4) | ts(4) | len(2) | prefix(4) | ciphertext(len) | tag(16)`（大端），AES-256-GCM，AAD=前 15 字节头，nonce=`prefix(4)||0||seq(4)`；`prefix` 每流随机，重连后 seq 从 1 重新计数不会复用 nonce；接收端强制 `seq` 严格递增。
- 密钥：`HKDF-SHA256(ikm = ASCII(hex(sha256(token))), salt = "simgate-audio/v2/"+deviceID, info = "out"|"in")`。设备端只用已保存的 `token_hash` 推导，不新增持久化密钥；客户端（Web/iOS）从 bearer token 本地推导。上下行分方向密钥。
- `GET /api/v1/audio/out?call=…&enc=v2` 返回加密帧流（响应头 `X-SIMGate-Audio: v2`）；`POST /api/v1/audio/in?call=…&enc=v2` 接收 1+ 个完整帧。认证失败/截断/乱序/重放：上行 `400` 并计入 `dropped`，下行客户端断开重连。
- `/api/v1/info` 的 `features` 增加 `"audio_enc": true`。
- Web 控制台：新增 `internal/webui/static/audio_v2.js`（WebCrypto HKDF/AES-GCM），`app.js` 的 `startAudio/uplinkTick/downlinkLoop` 接入；WebCrypto 不可用或功能缺失时自动退回旧路径。
- iOS：新增 `ios/SIMGate/AudioFrame.swift`（CryptoKit HMAC/HKDF + AES.GCM），`CallAudio` 上行逐 POST 封帧、下行按帧重组解密后进入原 PCM 处理；`APIClient.audioKey(direction:)` 派生密钥，`audioOutRequest/audioInRequest` 带 `enc=v2`；`DeviceFeatures.audioEnc` 解析 `audio_enc`。无 token/deviceID 或旧设备时自动退回明文。
- 测试向量（Go / JS / Swift 共用）：key=`DeriveKey("0123…cdef","58db19c4","out")`、seq=1、ts=1000、prefix=`11223344`、payload=`1000f0ff` → `0100000001000003e8000411223344fe244383e91385d80e689327c5dd5cca8262d307`。
  - `go test ./internal/audioframe` 校验 KAT/往返/重放/篡改；
  - `node _dev/audio_v2_test.mjs` 校验 JS 与 Go KAT 及 Node 独立 HKDF/AES-GCM 互通；
  - `go test ./internal/server -run TestAudioV2` 用 mock modem 走完整 HTTP 上下行加解密 + 错误帧拒绝 + `/diag.audio` 计数。

## 2. relay 控制隧道 TLS + 证书指纹固定（P0-1）

- `internal/relay/tlspin.go`：`EnsureCert(dir)` 生成/加载 ECDSA P-256 自签证书（`relay-cert.pem`/`relay-key.pem`，10 年）并返回 DER SHA-256 指纹；`PinTLSConfig(pin)` 只接受指纹完全匹配的证书（TLS ≥ 1.2）。
- `simgaterelay`：默认在 `-tls-dir`（默认 `relay-tls`）启用 TLS，启动日志打印指纹与设备端配置示例；`SIMGATE/1` 握手与 Yamux（含 SSE、音频）全部在 TLS 内。`-no-tls` 仅兼容旧设备。
- `simgated`：新增 `-relay-fp <hex指纹>`；设置后在连接 relay 时做 TLS 握手并固定证书。未设置时仍为旧明文（兼容）。
- 测试：`internal/relay` 的代理/拒绝错误 secret 用例改为 TLS+pin；新增指纹不匹配与明文客户端被拒、旧明文兼容模式用例全部通过。

## 3. 配对防爆破（P0-3）

- 配对码文件 `/tmp/simgate-pair.json` 只写 `{"code_hash":"<sha256(\"simgate-pair/v1:\"+code)>","expires":…}`，不再落盘明文码；`simgated pair` 仍在终端打印一次明文。
- `POST /api/v1/pair` 限速：每 IP 5 次/分钟、全局 20 次/分钟；同一 IP 连续 10 次错码锁定 5 分钟，全局累计 30 次错码全局锁 5 分钟；成功清零失败计数。每次请求（含窗口未开）都消耗配额。超限返回 `429` + `Retry-After`（秒）。来源 IP 经 relay 时取 `X-Forwarded-For`（仅当 TCP 对端为回环地址才信任）。
- 命中/拒绝写入 `/diag` 日志（`pair rejected: rate limited …`、`pair failed ip=…: wrong code`、`paired client … ip=…`）。
- 测试：`TestPairFileStoresOnlyHash`、`TestPairRateLimitPerIP`、`TestPairLockAfterTenFailures`、`TestPairXFForOnlyFromLoopback`。

## 4. 诊断增强（P1-5）

- `/api/v1/diag` 新增 `audio` 数组：`[{"call","enc","started_at","out_frames","out_bytes","in_frames","in_bytes","dropped"}]`，保留最近 32 个通话。
- `audio/out`、`audio/in` 的日志行补充 `enc=`。

## 5. 版本号与构建产物

- 设备端：`bin/simgated-linux-arm64`（md5 `13826d046e262faec49c0dc39ff611ba`）、`bin/simgated.exe`、`bin/simgaterelay-linux-arm64`（md5 `736dbc926135cf1261f17b69f94bb866`）、`bin/simgaterelay.exe` 均已重编。
- iOS：`MARKETING_VERSION=0.9.0`，CI build 号 = run number（本次 32），产物 `SIMGate-0.9.0-build32.ipa`。

## 6. 部署记录

- 旧机（有卡 60，`58db19c4`，当前 192.168.9.1 / SSH 指纹 `SHA256:JMXIY/wlQbyh8qhOnPNyl6ZqY9k/BlXKQqaMcyHuWfw`）：已运行 `install-e5.sh /tmp/simgated.v090 --backup` → `simgated 0.9.0`，`features:{audio_enc:true,hold:true,region:true,sms_delete:true}`，备份刷新为 4,146,149 字节，旧二进制备份 `/root/simgated.prev-b21d9c958cf2fe39f7cda0ae8fe46852`。
- 新机（无卡 60）：待其重新接入（当时 192.168.9.1 被旧机占用）；同法上传 `bin/simgated-linux-arm64` 运行 `install-e5.sh --backup`。

## 7. 验证清单

- [x] `go vet ./...`、`go test ./...`（含 audioframe / relay / server 新用例）通过
- [x] `node _dev/audio_v2_test.mjs` 通过（Go KAT + JS/Node 互通）
- [x] GitHub Actions run 32 构建成功（iOS 编译通过）
- [x] 旧机升级 0.9.0，`/api/v1/info` 出现 `audio_enc:true`
- [x] 旧机实测（2026-12-28，iPhone 17e + build 32）：双向通话正常（加密音频）
- [x] 旧机 `/api/v1/diag`（call 142，iPhone17e）：`enc=true`、`out_frames=756 / out_bytes=507276`、`in_frames=240 / in_bytes=307200`、`dropped=0`；日志 `audio/out … enc=v2`、`audio/in … first POST enc="v2"`
- [ ] Web 控制台通话（audio_v2.js）未单独实测（KAT 与 `node _dev/audio_v2_test.mjs` 互通已通过）
- [ ] 回滚：`sh /tmp/install-e5.sh --rollback`（或 `/root/simgated.prev-b21d9c95…`）

## 8. build 34（iOS 仅）

- 提交 `a5a3d1b`；设备端二进制不变（仍为 0.9.0 `13826d04…`）。
- 短信会话列表：改为 `List` + 左滑「删除」→ 确认后删除整个会话（对端所有短信，逐条调用 `DELETE /api/v1/sms/{id}`，部分失败保留剩余并刷新提示）。
- 会话内：气泡行改为 `List` 行，左滑（可满滑）直接删除单条；原长按菜单删除（带确认）保留。
- 最近通话：每行左滑（可满滑）删除本地历史记录（`AppModel.deleteHistory`，同步清理未接角标）。
- 未修：主动拨号后偶发不进入通话界面（`fullScreenCover` 状态失步，重启 App 恢复），用户要求暂缓；设备日志证实通话与音频流在设备侧正常，仅界面未呈现。

## 9. v0.9.1（build 35）：发送/拨号幂等

- 设备端：
  - 新增 `internal/server/idempotency.go`：`ops.json`（`<StateDir>/ops.json`，0600，原子写）按「客户端 + request_id」记录 `pending → done | uncertain`，`done` 保留 24h、`uncertain` 7 天、上限 512 条；进程重启时残留 `pending` 提升为 `uncertain`，绝不自动重发。
  - `POST /api/v1/sms`、`POST /api/v1/call/dial` 接受可选 `request_id`（8–128 位 `[A-Za-z0-9_.:-]`）：完成后重放原响应（`200` + `X-SIMGate-Replay: 1`）、处理中 `202 pending`、不确定 `504 unconfirmed`、同 ID 异内容 `409 request_id_conflict`、明确失败清除记录可复用。
  - 带 `request_id` 的命令用 `context.WithoutCancel` + 45s 超时执行，客户端断线不影响基带命令完成与结果落盘。
  - `/api/v1/info` 的 `features` 新增 `idempotency: true`；`/diag` 记录 replay/pending/conflict/uncertain。
  - 测试：`internal/server/idempotency_test.go` 7 组（重放、冲突与校验、拨号重放、超时不重发、并发 202、重启 pending→uncertain、无 ID 旧行为）。
- iOS：
  - `APIClient.sendSMS/dial` 透传 `request_id`，识别 `202 pending`；`AppModel` 为每个发送意图/拨号意图生成 UUID，失败后在 TTL（短信 5 分钟、拨号 2 分钟）内重试沿用同 ID，成功清除；旧设备忽略该字段不受影响。
- 版本：设备端与 iOS 升至 `0.9.1`；设备端二进制需重装（`install-e5.sh`）。

## 10. v0.9.2（build 37，仅 iOS）：iPhone Duo 适配

- 背景：此前 CI 用 `macos-15-intel`（Xcode 16.4 / iOS 18.5 SDK），按 Apple 文档 iOS 26 及更早 SDK 构建的 App 在 Duo 内屏只会按手机比例居中显示、四周留白，合上外屏内容也会偏在状态栏/相机一侧。
- 构建：`.github/workflows/ios.yml` 改用 `runs-on: xcode-27`（macOS 27 arm64），按顺序探测 `/Applications/Xcode_27.1.app` 并写入 `GITHUB_ENV.DEVELOPER_DIR`；构建后校验 `DTSDKName` 必须为 `iphoneos27*`，否则失败。本次 run 37 日志校验通过，产物 `DTSDKName=iphoneos27.1`、`DTPlatformVersion=27.1`。
- `Info.plist`：支持 `Portrait` + `LandscapeLeft/Right`。
- 布局自适应：
  - 新增 `View.readableColumn(_:)`（`Utilities.swift`）：宽窗口居中限宽、紧凑屏不生效。
  - 最近通话/会话列表/联系人 640 pt；会话详情 680 pt（输入栏同宽）；设置 700 pt；声音选择/通话音频 680 pt；配对页 480 pt；通话页 520 pt。
  - `KeypadView` 重写为 `GeometryReader` 驱动：竖屏按可用高度算键径（44–72 pt），横屏两栏（左侧键盘 + 右侧拨打键），服务徽标/号码显示/拨打键随高度收缩。
  - `CallScreen`：可用高度 < 520 pt 时内容放进 `ScrollView`，避免合上外屏横放时挂断键被裁切。
  - `MainTabView`：iOS 18+ `.tabViewStyle(.sidebarAdaptable)`，宽屏自动变侧边栏。
- 版本：iOS `MARKETING_VERSION` 0.9.2（设备端仍 0.9.1，无改动）；产物 `SIMGate-0.9.2-build37.ipa`（1,448,160 B，md5 `e049214c642720e5125faff62430d255`）。
- 验证：Actions run 37 构建 success（xcode-27）；IPA Info.plist 校验 `CFBundleShortVersionString=0.9.2`、`CFBundleVersion=37`、`DTSDKName=iphoneos27.1`、方向数组含横屏。
- 待实机：Duo 内屏全屏/侧边栏、合上外屏与横放（拨号键盘、通话页）、分屏/帐篷姿态；普通 iPhone 回归（外屏布局不应变化）。

## 11. v0.9.3（build 39，仅 iOS）：来电接听后无音频修复 + 音频日志增强

- 现象（2026-12-28 15:03，call 155，iPhone 17e 接听，两台手机均为 build 37）：来电接通后无音频；设备 `/diag` `audio: []`，整个通话期间没有任何 `/audio/out`、`/audio/in` 请求；手机端音频日志在 15:04:12–15:04:22 每 0.5 s 循环 `engine stopped before streaming` / `recover engine` / `speaker off [recover]`，`streaming=0`，未经过下行 GET。
- 根因（按代码路径推断，待 build 39 日志确认）：来电时 App 在后台 → 上报 CallKit；随后 App 到前台，用户点应用内「接听」。这张 CallKit 通话仍是 pending（系统界面从未接听），不会触发 `didActivate`；`CallAudio.start` 等 2.5 s 超时后自行 `setActive(true)`，被系统以 OSStatus 560557684 `!int` 拒绝 → 还没走到 `startDownlink` 就失败，AppModel 12 s 内反复重试；`sessionWanted` 期间恢复定时器不停重建引擎，`stopEngine` 又 `setActive(false)` 与 CallKit 争抢会话，形成日志中的循环。
- 修复：
  - `CallKitBridge`：新增 `systemAnsweredUUIDs`（仅在 `CXAnswerCallAction` 记入）、`isSystemAnswered(callID:)`、`managesAnyCall`、`endPendingCallForInAppAnswer(callID:)`（结束挂起上报并返回是否结束）。
  - `AppModel.answer`：应用内接听前调用 `endPendingCallForInAppAnswer`，结束悬挂的 CallKit 上报；`ensureAudio` 增加 `ensureAudio call=…`、`start returned: streaming/http/err` 诊断行。
  - `CallAudio.start`：仅当 `isManaging && isSystemAnswered` 才等待 CallKit 激活；若 CallKit 仍管理但非系统接听，结束上报并由 App 激活会话；`stopEngine()` 在 CallKit 仍管理任何通话时不再 `setActive(false)`。
  - 诊断：日志保留 200 条；设置 → 通话音频显示全部日志并加「复制全部日志」按钮。
- 版本：iOS `MARKETING_VERSION=0.9.3`（设备端仍 0.9.1 无改动）；提交 `266cd6d`，Actions run 39 首次因 `xcode-27` 排队 15 分钟未分配到运行器被取消（`job was not acquired`），rerun 后 15:26 构建 success；产物 `SIMGate-0.9.3-build39.ipa`（1,450,640 B，md5 `fc1fdd7e56e43c921da5b109e15921d9`，`DTSDKName=iphoneos27.1`、`0.9.3/39`）。
- 待验证：两台手机覆盖安装 build 39 后重复「后台来电 → 打开 App → 应用内接听」与「锁屏 CallKit 接听」两条路径，确认 `/diag` 出现 `audio/out enc=v2`、`audio/in first POST` 且通话音正常；若仍失败，设置 → 通话音频 → 复制全部日志发回（含 `ensureAudio call=`、`callkit managing/answered`、`FAILED` 行）。
- 备注：`xcode-27` 是 arm64 运行器，高峰期会排队甚至 15 分钟拿不到机器导致失败，重跑（rerun）通常立即成功。

## 12. v0.9.4（build 41，仅 iOS）：锁屏 CallKit 接听后上行无声修复 + 麦克风看门狗

- 现象（2026-12-28 15:29，call 159，build 39，锁屏 CallKit 接听，App 后台，蓝牙 OPPO Enco Free4 HFP）：这次音频流确实建立了——`start returned: streaming=1 http=200`，下行每 2 s 约 25 块 640 B（8 kHz 实时），上行 `ul ok=26/52/78/101 fail=0`；但每次上报 `micPeak=0`（持续 8 s 以上），对端听不到本机声音，约 10 s 后对方挂断（`downlink finished err=eof`）。
- 日志时间线：`recover engine` 15:29:58.240 → `engine started` 58.491 → `callkit audio active=1` 58.631 —— 看门狗在 CallKit `didActivate` 之前约 110 ms 就建好了引擎；`didActivate` 里无条件 `setCategory(.playAndRecord, .voiceChat, [.allowBluetooth])` 对已在运行的引擎重置 IO，随后 58.630/58.637/58.638 连续三次路由变化；引擎仍 `running=1`、下行缓冲被正常消费（`pending=320f` 稳定），但输入 tap 不再回调 → 上行全是补的静音。
- 根因：`CallAudio.start()` 在等待 CallKit 激活之前就设了 `sessionWanted = true`，0.5 s 看门狗提前 `recoverEngine` 自建引擎；`CallKitBridge.didActivate` 无条件重设 session 类别，把引擎输入打死而引擎不报错。
- 修复：
  - `CallAudio.start`：`sessionWanted` 改为 CallKit 激活完成（`callKitOwned` 赋值）后才置真，等待期间看门狗不建引擎；若引擎存在且 `engineActivationSeq < CallKitBridge.activationCount`（早于最新一次 `didActivate`），先拆掉重建。
  - `CallKitBridge.didActivate`：仅当 `category/mode/options` 与目标不一致时才 `setCategory`；新增 `activationSeq`/`activationCount`。
  - 麦克风看门狗 `recoveryTick`：`isStreaming` 且未静音时，输入 tap 超过 1.5 s 无回调（`lastTapAt ?? engineStartedAt`）即 `recoverEngine(reason: "mic tap stalled")`，每次 call 最多 2 次；在录的 `config change` 之外多一层保护。
  - 诊断：上行统计改为 `ul ok=.. fail=.. micPeak=.. tap=回调/帧数f convErr=.. muted=..`，`engine started` 行增加 `ckAct=`；`tap=0` 表示引擎输入 dead，`tap>0 且 micPeak=0` 表示路由麦克风（如耳机）本身静音。
- 版本：iOS `MARKETING_VERSION=0.9.4`（设备端仍 0.9.1 无改动）；提交 `ed8781b`，Actions run 41 success（15:41，排队约 5 分钟后分配）；产物 `SIMGate-0.9.4-build41.ipa`（1,453,994 B，md5 `410476a9dda6d4c5ad55cee9838dc4bd`，`DTSDKName=iphoneos27.1`、`0.9.4/41`）。
- 待验证：两台覆盖安装 build 41 复测「锁屏/后台来电 → CallKit 接听」（蓝牙 HFP 与听筒各一次）与「后台来电 → 打开 App → 应用内接听」；确认 `ul … micPeak>0`（或 `tap>0`）、对端能听到；若仍无声，复制全部音频日志（看 `tap=` 判断是引擎输入死还是麦克风静音）。

## 13. v0.9.5（build 43，仅 iOS）：上行无声根因修复（AVAudioConverter 锁死 EOF）

- 现象（2026-12-28 15:44，call 160，build 41，锁屏 CallKit 接听，听筒、非蓝牙）：下行完全正常（`dl ... peak` 非零、1060 块 678 KB 持续到对方挂断），上行 `ul ok` 持续增长但 `micPeak=0`，对端听不到本机。日志 `ul ok=13 fail=0 micPeak=65 tap=28/134400f convErr=27` 之后每条都是 `convErr == tap`、`micPeak=0`——tap 正常按 100 ms/4800 帧回调，但转换几乎全部失败。
- 根因：`handleInput` 共用一个 `AVAudioConverter`（48 kHz Float32 → 8 kHz Int16），每个缓冲在输入块里返回一次 `.haveData` 后立即 `.endOfStream`；转换器一旦收到流结束，之后所有 `convert` 都返回 0 帧（首包约 1 次成功，micPeak=65 即那一次），于是上行 `takeUplinkChunk` 拿不到样本只能补零静音。v0.9.4 的 `convErr/tap` 计数把它暴露出来（此前只看到 `micPeak=0`，误判为引擎输入死/麦克风静音）。
- 修复（`CallAudio.swift`）：
  - 去掉 `AVAudioConverter`/`pcmFormat`/`inputConverter`，新增 `monoFloatSamples(from:)`（Float32/Int16、交错/非交错统一取第 0 声道转 Float）与状态化盒式降采样：`rsTail` + `rsPos` 跨缓冲保留输入尾部与子采样相位，每输出点对 `[pos, pos+step)` 面积平均（48k→8k 为 6 点均值，带抗混叠），输出 8 kHz S16；引擎重建/拆毁时清零状态。
  - 保留录制混音、静音丢弃、2 s 队列上限逻辑；`convErr` 仅在格式无法读取时累加。
  - 首包新增日志 `tap #1: sr=… ch=… frames=… float=… int16=… interleaved=…`。
  - 算法已用 Python 按同逻辑验证：48k/44.1k/16k/8k 输入、4800/1024/… 分块、1 s 440 Hz 正弦均输出 8000 样本、峰值约 26085（理论 26213）、频率 439–440 Hz，分块无断点。
- 版本：iOS `MARKETING_VERSION=0.9.5`（设备端仍 0.9.1 无改动）；提交 `671daa7`，Actions run 43 success（`xcode-27` 排队约 8 分钟）；产物 `SIMGate-0.9.5-build43.ipa`（1,455,572 B，md5 `751c4fa50b6cabc37b6307bce880b1b1`，`DTSDKName=iphoneos27.1`、`0.9.5/43`），Release `v0.9.5` 已上传。
- 待验证：覆盖安装 build 43 后复测锁屏 CallKit 接听与后台来电应用内接听，看 `ul … micPeak` 为正常语音量级（数千~上万）、`convErr=0`、`tap #1` 格式行，对端能听到。

## 14. v0.9.6（build 45，仅 iOS）：tap 格式日志去重

- build 43 实测（call 161，锁屏 CallKit 接听，听筒）：上行已恢复——`tap #1: sr=48000 ch=1 frames=4800 float=1 int16=0 interleaved=0`、`ul ok=26 fail=0 micPeak=1103 tap=23/110400f convErr=0`，后续 `micPeak` 1103~32768 连续变化、`convErr=0`；下行同步正常（758 块 485 KB）。`micPeak=32768` 是语音峰值打满 16 位满幅（语音处理 AGC 推高），非异常。
- 唯一问题：`tap #1` 行约每 2 秒重复一次——`takeMicStats()` 每 2 s 清零 `tapCallbacks`，`firstTap` 判断 `tapCallbacks == 1` 会反复成立，刷掉 200 条日志配额。改用独立标志 `tapFormatLogged`（`startEngine` 重置），每引擎只打一次。
- 版本：iOS `MARKETING_VERSION=0.9.6`（设备端仍 0.9.1 无改动）；提交 `eb0e827`，Actions run 45 success；产物 `SIMGate-0.9.6-build45.ipa`（1,455,295 B，md5 `c567dee60a05ef0633811282ad82a546`，`DTSDKName=iphoneos27.1`、`0.9.6/45`），Release `v0.9.6` 已上传。
- 备注：16:02:40.542 `recover engine: engine stopped while streaming (out=[Speaker] in=[])` 紧接 41.307 `downlink finished err=eof`、41.358 `stop`——是通话结束（对方挂断或设备侧结束）时 iOS 拆掉音频，`eof` 由设备关流触发，不是音频故障。

## 15. v0.9.7（build 47，仅 iOS）：接听闪现/音频重启修复 + 下行抖动缓冲 + 上抗混叠 FIR

- 现象（2026-12-28 16:08，call 162，build 43/45，前台来电应用内接听）：① 接通瞬间来电画面闪一下；日志 `ensureAudio 44.025 → start gen=1 44.112 → engine started 44.778 → stop 45.049 → ensureAudio 46.298 → start gen=3 46.329`：音频启动后约 0.9 s 被停掉，1.2 s 后重启。② 16:10 call 163 录音 `通话录音-20261228-161101.wav`（17 s）第 10–15 s 出现一系列“咔/咯哒”脉冲（主频 2–4 kHz、衰减 ~8 ms），而该时段设备下行原始 PCM `peak` 仅 35–228（远端几乎静音），即脉冲来自本机麦克风/听筒侧；脉冲时间对齐 40 ms 网格（下行分片节奏），间隔约 200 ms。③ 对端也反馈有杂音（用户上传录音自听确认）。
- 根因：① 应用内 `answer()` 本地把通话置 active 并启动音频，但紧接着的 `/status` 轮询或 SSE `call.update` 快照仍带旧的 `ringing`，`applyCalls` 把焦点翻回来电态：`ringingCallID` 重新置位、来电界面重显、`stopAudio()` 拆掉 gen=1。② 下行每个 40 ms 分片一到达就 `scheduleBuffer`，`pending` 长期只有 320–640 帧（40–80 ms），设备/Wi-Fi 抖动即播放器断粮，听筒爆音（也经声学泄漏被麦克风录进“本机”轨）。③ 上行盒式 6 点平均阻带太浅，48 kHz 下 4–8 kHz 话音分量折叠回基带。
- 修复：
  - `AppModel`：新增 `answeredAt: [String: Date]`；`answer()` 记录时间，`applyCalls()` 在 12 s 宽限内把该通话的 `ringing` 视为 `active`（设备报 active 后自然清除；通话结束/拒接/失败/未配对时清理）。
  - `CallAudio` 下行：新增 `dlReady` 队列、`dlPrebuffering`、`dlFirstInAt`、`dlJitterFrames=1600`（200 ms）；首播前攒够 200 ms 或等待 0.45 s 后成批 schedule，此后按 `pending < 1600` 补发，保持 ~200–245 ms 在播缓冲；`dl` 日志加 `q=`，新增 `downlink prebuffer done: …`。
  - `CallAudio` 上行：`lowpassTaps(rate:)` 设计 Hamming 窗 sinc FIR（159 抽头 @48 kHz，通带至 ~3 kHz 平坦、3.5 kHz -3.4 dB、4 kHz -50 dB，≤9.6 kHz 输入直通）+ 分数线性插值到 8 kHz；状态 `firHist/firTaps/firRate/rsTail/rsPos` 跨缓冲保留并随引擎重建清零。Python 仿真：48k/44.1k/16k 输入 1 s 正弦均输出 8000 点左右，440 Hz 无断点，5 kHz 输入经滤波器衰减至 ~-50 dB。
- 版本：iOS `MARKETING_VERSION=0.9.7`（设备端仍 0.9.1 无改动）；提交 `efaa890`，Actions run 47 首次排队约 10 分钟无机器，取消后 rerun（attempt 2）成功；产物 `SIMGate-0.9.7-build47.ipa`（1,460,143 B，md5 `133753b67b0b9adf749db84955234f7e`，`DTSDKName=iphoneos27.1`、`0.9.7/47`），Release `v0.9.7` 已上传。
- 待验证：安装 build 47 后复测：① 应用内接听不再闪回来电画面、日志只出现一次 `start`（无中途 `stop`）；② 通话中听筒/对端是否仍有“咔哒”声；录制一段包含安静期的录音，观察 10–15 s 类脉冲是否消失；③ 若仍有杂音，请说明是“自己听筒听到”还是“对方听到”，以及大致像什么声音。

## 16. v0.9.8（build 49，仅 iOS）：下行积压平滑回落 + 音频日志导出

- 验证（build 47，2026-12-28 16:37）：call 164 锁屏 CallKit 接听，抖动缓冲生效（`downlink prebuffer done: 1600f buffered after 148ms`，`pending=960f`），但 16:37:21.9→23.9 设备突发补发 76 个分片（2 s 内 76 块），`q=7360f` 之后 20 秒一直不降（积压 ~0.92 s 永久滞留，通话滞后约 1 s）——旧释放逻辑只在 `pending<1600` 时补发，播放是实时的，`q` 永远不会自行排空。call 165（前台应用内接听，录音）无积压：`pending=960 q=320` 稳定。
- 录音分析（`通话录音-20261228-163756.wav`，16 s）：安静段本底 rms≈10（-70 dB），已无 build 43 那种对齐 40 ms 网格的周期性脉冲；剩余 6 个突发在 6.93/7.59/9.92/11.22/12.40/13.59 s，均为 12–20 ms、主频 2.7–2.8 kHz、峰值 10k–17k 的短脉冲，与上行 `micPeak` 尖峰（22715/15061/22032）逐一对齐，且同刻下行 `dl peak` 为 0–214 → 来源是敲击/碰触手机麦克风的物理声，不是播放链路故障；语音段为远端下行（`dl peak` 5769/4145），ASR 正常识别。
- 修复（`CallAudio.swift`）：
  - 下行队列由 `[AVAudioPCMBuffer]` 改为 `dlQueue: [Float]`（Float 样本 FIFO），释放时按 ≤320 帧切片生成 buffer；
  - 积压控制：`pending+q > 2400f`（300 ms）时每次分片至多从队首丢 80 帧（10 ms），平滑收敛回 ~200–240 ms；`>12000f` 仍整队丢弃；新增 `dlDropped` 并在 `dl` 日志输出 `drop=`；
  - `teardownEngineOnly()` 清空 `dlQueue`/`pendingDownFrames`/`dlFirstInAt` 并重置 `dlPrebuffering`，恢复后按新缓冲同步。
  - 新增 `logText()` / `writeShareLog()` / `saveLogToDocuments()`；`SettingsView` 通话音频页新增「导出日志」（ShareLink 临时 `.txt`，含版本/构建/机型/iOS 头）与「保存日志到「文件」App」（`Documents/Logs/simgate-audio-<ts>.txt`），复制按钮改用同一文本。
- 版本：iOS `MARKETING_VERSION=0.9.8`（设备端仍 0.9.1 无改动）；提交 `fb47e17`，Actions run 49（attempt 1~2 在 `xcode-27` 排队过长取消后 rerun，attempt 3 成功）；产物 `SIMGate-0.9.8-build49.ipa`（1,466,498 B，md5 `b6c914d9bffb8e291565b8886f17ba84`，`DTSDKName=iphoneos27.1`、`0.9.8/49`），Release `v0.9.8` 已上传。
- 备注：「敲击音变成杂音」结论为手机被敲击时麦克风拾取的近满幅 2.7–3.5 kHz 短脉冲，属于物理声学事件，在窄带 8 kHz 链路中听感就是短促的“嚓/哒”。若要压低，可后续给上行加软限幅（阈值 ~0.3 FS），但不会改变音色。

## 17. 设备端 v0.9.3（仅设备端，版本独立于 iOS）：通话期间设备本体静音

- 现象（2026-12-28，iPhone build 49）：接通后畅行60 本体仍在收音和发声；0.9.2 的静音方案实测无效（用户反馈设备直接外放），要求“只有一段”——通话音频只走 iPhone。
- 根因（逐项实测）：
  - 0.9.2 把 `VBC DAC1 DG Set`=0,0、`VBC DAC1 DSP MDG Set`=0,0、`VBC ADC2 DG Set`=0,0 当静音：前两项不是静音——MDG 第一字段才是 mute 位（`1,1024` 才是厂商的静音值，`0,0` 反而清掉 mute 位），`VBC DAC1 DG Set` 只是增益索引（厂商 HAL 备注 “DG readback changed while the call stayed loud”）。所以 call 190 里驱动确实被写成了 0/0，听筒却照样响。
  - 厂商真正的下行静音（`VBC DAC1 DSP MDG Set`="1,1024" + `VBC_DL_MUTE`="1"）不能用：call 191 实测二者都在 AP 采集抽头 `hw:0,9` 上游，设上之后 `hw:0,9` 输出全零（14 s 146 KB 全 0），iPhone 侧下行会断。
  - 板级 `Speaker Mute`/`Earpiece Mute` 仍不可用：会卡死 DSP 采集（EIO）。
  - 功放 `aw87xxx_profile_switch_0`（听筒/外放共用 AOL 功放）置 Off(3) 能静音且不碰 VBC 链路，但**只能在语音场景就绪（start）之后**关：call 192/193 在拨号期（prepare）就关，厂商路由建立失败，`audio path not ready after 6000ms`。
- 修复（`internal/modem/e5_audio.go`，`cmd/simgated/main.go` 版本 `0.9.3`）：
  - `e5MuteControls` = `VBC ADC2 DG Set`=0,0（厂商的麦克风静音值）+ `aw87xxx_profile_switch_0`=3（Off，厂商通话结束本就会置的值）。
  - `prepare()` 只压麦克风静音；`start()` 在 `S_VOICE_CAP_C`/`S_VOICE_PCM_P` 置 on 后 `paArmed=true` 再 `setMutesLocked()`（含功放 Off）；`activeMutesLocked()` 在未 `paArmed` 前跳过功放，guard 同步跳过。
  - `restoreLocked()`：通话仍在（`status.json` active 且有 calls）恢复厂商原功放 profile，通话已结束则保持 Off；`VBC ADC2 DG Set` 按保存值恢复。
  - 删除 `VBC DAC1 DG Set`/`VBC DAC1 DSP MDG Set`/`VBC_DL_MUTE` 的静音项与保存项（不再触碰）；`go vet ./...`、`go test ./...` 通过；产物 `bin/simgated-linux-arm64`（9,240,736 B，md5 `75875a72674c7e38a8dabcc536320c0a`）。
- 实测（设备 0.9.3，call 196，外呼 10086，PC 经 LAN 拉流）：`mutes asserted saved=map[… VBC ADC2 DG Set:24,24 aw87xxx_profile_switch_0:2]` → `path ready dir=outgoing state=ringing-out (+3992ms)` → `opened (+4069ms)` → `first downlink PCM 1280B`；内核日志 17:39:43 `aw87xxx_profile_switch_put: set profile [Off]`、`VBC_DG_ADC2 l:00`，此后到 17:39:56 挂断前无 `Receiver` 重设、无 `guard: re-applied`；下行 PCM RMS 3–6k、peak 11–16k 持续正常（功放 Off 不影响 `hw:0,9` 采集）。挂断后 `VBC ADC2 DG Set` 恢复 24,24、`aw87xxx_profile_switch_0=3`（Off）、`VBC_DL_MUTE=0`、`DSP MDG=0,1024`，空闲稳定。
- 说明：中途 0.9.3 的一次中间构建曾用 `VBC_DL_MUTE`/MDG 静音（call 191）导致下行全零并留下 `VBC_DL_MUTE=1`，已手工复位 `VBC_DL_MUTE=0` 后重装最终版；设备端备份：`/root/simgated.prev-…` 保留 0.9.2/0.9.3 中间版，安装器已刷新 `/etc/e5/simgate-backup.tar.gz`。
- 待验证：iPhone（build 49）实机外呼/来电接听复测：畅行60 本体彻底无声、不拾音（功放已 Off + 麦克风 ADC2=0,0），对端只听到 iPhone 麦克风，iPhone 侧双向语音正常；若仍有杂音请区分来源（听筒/对端/录音）并用「设置 → 通话音频 → 导出日志」的 `.txt`。

## 18. v0.9.9（build 51，仅 iOS）：免提（扬声器）响度提升

- 现象（2026-12-30，用户反馈）：开免提（扬声器）后声音不够大，和媒体音量差距太大，一时分不清免提有没有打开——切换前后变化太小。
- 根因：通话会话一直是 `playAndRecord + .voiceChat`（为了 AEC 回声消除），`overrideOutputAudioPort(.speaker)` 只换路由、不换音量通道：`.voiceChat` 下系统按「通话音量」而不是「媒体音量」定输出上限，而通话音量的最大值明显低于媒体音量；同时下行自适应增益是按听筒调校的（目标 RMS≈0.16 FS、上限 6×，日志里常已到 `gain=5.5/6.0`），到了扬声器也仍是这一档响度。路由本身没问题（`route=Speaker`、有声音），是系统+数字两层音量都按听筒档位走。
- 修复（`ios/SIMGate/CallAudio.swift`，`MARKETING_VERSION=0.9.9`）：
  - 新增 `dlSpeakerBoost`（downLock 保护，镜像 `speakerOn`），`setSpeaker`/`applySpeakerRoute` 同步，`stop`/`prewarm` 复位。
  - 下行自适应增益：扬声器下目标 RMS 0.16→0.32、增益上限 6×→14×（约 +6 dB，tanh 软限幅保留）；听筒维持原值。会话仍是 `.voiceChat`，AEC 与路由校验逻辑未动。
  - `dl` 诊断行新增 `spk=0/1`，便于对照 `gain` 验证。
  - 提交 `028dccf`，Actions run 51 成功；产物 `SIMGate-unsigned-ipa/SIMGate-0.9.9-build51.ipa`（1,467,595 B，md5 `3f24c487d82ec7839125dbb9888d4a15`，`DTSDKName=iphoneos27.1`、`0.9.9/51`）。
- 说明：免提的最大响度仍受 iOS「通话音量」上限约束（通话中按音量键调的是通话音量，不是媒体音量）；数字增益抬约 6 dB 后应明显比听筒大。若仍不够，下一步可试免提时切 `.default` mode 走媒体音量通道（需实机验证 AEC 回声）。
- 待验证：iPhone 装 build 51 外呼/接听，对比听筒↔免提响度、确认无回声/破音；日志 `dl` 行在 `spk=1` 时 `gain` 应明显抬高（可达 6–14）。

## 19. 设备端 v0.9.4（仅设备端，版本独立于 iOS）：来电 Web Push（PWA 主屏通知）

- 背景：没有付费 Apple Developer 账号（免费签名 profile 无 `aps-environment`，原生 APNs 不可用），也没有公网服务器；改用 iOS 16.4+ 主屏 Web App 的 Web Push（VAPID），设备直连浏览器推送服务，零账号、零服务器。
- 设备端（`internal/webpush/`、`internal/server/push.go`、`server.go`、`cmd/simgated/main.go` 版本 `0.9.4`）：
  - 新增 `internal/webpush`：纯标准库实现 RFC 8030 发送、RFC 8292 VAPID（ES256 P-256 JWT + `Authorization: vapid t=…, k=…`）、RFC 8291 aes128gcm 负载加密（ECDH P-256 临时密钥、HKDF-SHA256、AES-128-GCM、`0x02` 末记录分隔符、4096 记录大小）；`LoadOrCreateKey` 生成/读取 PKCS#8 VAPID 密钥（0600）。`internal/webpush/webpush_test.go` 覆盖加密往返（按 UA 方式解密校验）与 VAPID 头。
  - `Server` 新增 `push *pushStore`（`<StateDir>/webpush/vapid.key`、`subscriptions.json`）；路由 `GET /api/v1/push/key`（返回 applicationServerKey 与订阅数）、`POST /api/v1/push/subscribe`、`POST /api/v1/push/unsubscribe`、`POST /api/v1/push/test`（同步发测试通知并回报错误）。
  - `fanout()` 钩子：`call.update` 且 `state=ringing && dir=in` → `pushIncomingCall`：按 call id 60 s 去重、异步 20 s 超时发送，payload `{type:"call",title:"来电 · <号码>",body:"<设备名> · 点开接听",tag:"call-<id>",url:"./?call=<id>",call:"<id>"}`；发送结果写 diag（`push call … sent=…`）；HTTP 404/410 自动删除失效订阅。
  - 设备实测：`/api/v1/push/key` 返回 65 字节 P-256 公钥（base64url），`/etc/simgate/webpush/vapid.key` 已生成；`POST /api/v1/push/test` 无订阅时 `{ok:true,sent:0}`；`go vet ./...`、`go test ./...` 通过；产物 `bin/simgated-linux-arm64`（9,765,024 B，md5 `3f5d81ef4bfe1d5b7dc6739df4fc2379`），已安装到设备（`/api/v1/info` version 0.9.4）。
- WebUI（`internal/webui/static/sw.js` 新增，`index.html`、`app.js`）：
  - `sw.js`：`push` → `showNotification(title,{body,tag,renotify,data:{url,call},requireInteraction:type==="call"})`；`notificationclick` → 聚焦已有窗口并 `postMessage({type:"push-click"})`，否则 `openWindow(target)`。
  - 「设备」页新增「来电推送（Web Push）」卡片：状态行 + 「开启通知 / 发送测试 / 关闭通知」；`enablePush` 校验 HTTPS/standalone → 申请通知权限 → 注册 `sw.js` → 取 `GET /api/v1/push/key` → `pushManager.subscribe({userVisibleOnly:true, applicationServerKey})` → 上报 `POST /api/v1/push/subscribe`；`refreshPushState` 提示「先添加到主屏幕」；页面带 `?call=<id>` 打开或收到 `push-click` 消息时自动 `switchTab('call')`。
- 待用户验证：iPhone 用 Safari 打开 `https://192.168.9.1:8443`（已信任 SIMGate Local CA）→ 添加到主屏幕 → 从主屏图标打开 → 「设备」页「开启通知」→「发送测试」应弹通知；再用另一手机拨打畅行60 的号码，页面未打开时应弹「来电 · 号码」，点开进电话页接听。

## 20. v0.9.10（build 53，仅 iOS）：挂断/按键响应修复

- 现象（2026-12-30，用户反馈）：按键反应不灵敏、有迟滞感；典型是点「挂断」后以为没挂上，再按一下结果又拨出去一个号码。
- 根因：设备 `POST /api/v1/call/hangup` 实测耗时约 2.3 s（内部 `mmcli --out … --hangup`），旧版 `AppModel.hangup` 要等请求成功才 `clearLocalCall`，期间通话页没有任何状态变化、按钮也不禁用；用户第二次按下时 fullScreenCover 已关闭，露出的拨号键盘绿色呼叫键正好在同一位置（底部居中），于是重拨。另外 `.buttonStyle(.plain)` 按下时没有任何视觉反馈，所有按键都显得“迟滞”。
- 修复（`ios/SIMGate/AppModel.swift`、`Views/CallScreen.swift`、`Views/KeypadView.swift`，`MARKETING_VERSION=0.9.10`）：
  - `hangingUpIDs` 改为 `@Published private(set) var`；`hangup(_:linger:)` 入口先插入（同一通话重复点击直接忽略），挂断按钮在请求在途时变为「正在挂断…」+ 转圈并 `.disabled`；按下时 `UIImpactFeedbackGenerator(style: .medium)`。
  - 新增 `endingCall`（`@Published`）+ `scheduleEndingDismiss`：设备确认后不清屏，先在通话页显示「通话已结束」约 0.8 s 再关闭（`applyCalls` 中 `newFocus == nil && endingCall != nil` 时保持 `callScreenPresented`；新通话到来自动取消过渡）；`decline` 路径 `linger: false`，不出过渡。
  - `lastCallScreenClosedAt`（`callScreenPresented` didSet 记录）：通话页关闭后 1 s 内拨号键盘 `call()` 忽略且呼叫键禁用（`coolingDown`），作为同位置误触重触的二道保险。
  - 新增 `PressableButtonStyle`（按下缩小到 0.92 + 0.72 透明度），替换 CallScreen / KeypadView 全部 `.buttonStyle(.plain)`。
  - `go vet`/`go test` 不受影响；提交 `bee44f9`；Actions run 53 第一次因 xcode-27 runner 排队 15 分钟被取消，重跑成功；产物 `SIMGate-unsigned-ipa/SIMGate-0.9.10-build53.ipa`（1,485,374 B，md5 `9275bb85bd64cf70ec7a4c264a6ac81a`，SDK iphoneos27.1，`0.9.10/53`）；Release `v0.9.10` 已上传 IPA。
- 待用户验证：装 build 53；拨一通电话后点挂断应立即看到「正在挂断…」→「通话已结束」→ 回到拨号页；连点挂断/挂断后立刻点底部同一位置不应再拨出新号码；数字键/功能键按下有即时缩放反馈。

## 21. 设备端 v0.9.5（仅设备端）：8443 收到明文 HTTP 自动 302 到 HTTPS

- 现象（2026-12-31，用户 iPhone 打开页面时）：Safari 地址栏只输入 `192.168.9.1:8443`（或旧书签是 http）时请求按明文发到 8443，Go 的 HTTPS 服务回 `400 Client sent an HTTP request to an HTTPS server.`，看起来像服务坏了；而设备 `https://192.168.9.1:8443/` 本身 200 正常。
- 修复（`internal/server/plainredirect.go` 新增、`server.go` Start 改用 `net.Listen` + `ServeTLS`）：
  - `plainRedirectListener` 包在 HTTPS 监听器外层：`Accept` 先 `Peek(1)`（读超时 2 s，慢/死连接直接丢弃继续 Accept），首字节 `0x16`（TLS handshake record）则用 `peekedConn` 原样透传缓冲字节给 TLS server；否则起 goroutine 用 `http.ReadRequest` 读明文请求，回 `302 Found`，`Location: https://<host>[:port]<path>[?query]`。
  - Host 带端口时不再重复拼端口；Host 缺失/含非法字符时回退到本地监听地址；IPv6 加方括号；端口取实际绑定端口（避免 `:0` 等场景写错）。
  - 每次重定向写 diag：`https: plain HTTP on <local> → 302 <target>`。
- 测试（`internal/server/tls_redirect_test.go`）：明文 `GET /setup?from=safari`（Host 无端口）→ 302 + Location 正确；Host 已带端口不重复；TLS 请求仍 200。`go vet ./...`、`go test ./...` 通过。
- 产物：`bin/simgated-linux-arm64`（9,765,024 B，md5 `52f87aa322ee05927da0b5a643eaa079`），已装到设备（`simgated version` 0.9.5，`/etc/e5/simgate-backup.tar.gz` 已刷新，旧二进制备份 `/root/simgated.prev-3f5d81ef4bfe1d5b7dc6739df4fc2379`）。
- 实测：`curl http://192.168.9.1:8443/setup?from=safari` → `HTTP/1.1 302 Found`、`Location: https://192.168.9.1:8443/setup?from=safari`；`https://192.168.9.1:8443/` → 200；`http://192.168.9.1:8080/api/v1/info` → 200。Safari 直接输入 `192.168.9.1:8443` 现在会落到 HTTPS 地址。

## 22. 设备端 v0.9.6（仅设备端）：同一 PWA 重新配对自动顶替旧客户端

- 背景（2026-12-31）：每次配对成功都会 `append` 一条客户端记录，旧的不会删；今天网页端反复配对留下 4 条同名 `iPhone`（`26c09c7a`/`c7c34242`/`e5013156`/`a6e66253`），后台列表越叠越多。手动清理过一次（删旧 3 条，留当前 `a6e66253`）。
- 修复：
  - `Client` 新增 `instance`（`omitempty`，旧 state.json 兼容为空）；`POST /api/v1/pair` 接受可选 `instance`：8–64 位 `[A-Za-z0-9_-]`（`validInstance`，非法/空一律当未提供，按旧行为 append）。
  - `handlePair`：带 `instance` 时先剔除同 `instance` 的旧客户端再追加新记录，diag 记 `pair replaced N stale client(s) for instance …`（旧 token 立即 401）；`GET /api/v1/clients` 增加 `instance` 字段。
  - WebUI `app.js`：`pwaInstance()` 用 `crypto.randomUUID()` 生成并存 `localStorage['simgate.instance']`，`doPair` 请求体带 `instance`。Safari 标签页 / 主屏 PWA 各自一份 localStorage，互不干扰。
- 测试：`internal/server/pair_instance_test.go`（同实例再配旧 token 401 且只剩 1 条、不同实例并存、空实例按旧行为 append、非法 instance 不落库）；`go vet ./...`、`go test ./...` 通过。
- 产物：`bin/simgated-linux-arm64`（9,765,024 B，md5 `8583751d5188b3905522f3e5220389d3`），已装设备（`simgated version` 0.9.6；`/etc/e5/simgate-backup.tar.gz` 已刷新）；实测带 `instance=verify-inst-0001` 配对返回该字段，测试客户端已删。
- 说明：iOS 原生 App 尚未传 `instance`（仍按旧行为），如后续要同样去重可在 `APIClient.pair` 加 Keychain 持久 UUID（需随下次 App 构建生效）。

## 23. iOS v0.9.11（仅 iOS）：原生 App 配对带实例 ID，`instance` 去重覆盖 App 端

- 背景：设备端 0.9.6 已支持 `POST /api/v1/pair` 的可选 `instance` 字段（同实例旧记录顶替），WebUI 已传，但原生 App 仍只传 `code`/`name`，每次重配会在设备上多出一条同名的 `iPhone` 记录。
- `ios/SIMGate/APIClient.swift`：新增 `static func instanceID()`——首次调用生成小写 UUID 存入 Keychain（`instance`，`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`），之后复用；`pair(code:name:)` 请求体增加 `instance`。`MARKETING_VERSION` 0.9.10 → **0.9.11**。
- 兼容性：旧设备端（<0.9.6）忽略未知字段，行为不变；新设备端同实例再配时旧 token 立即 401，App 已用新 token 覆盖 Keychain，无需额外处理。解除配对（`unpair`）只删 `base`/`token`/`ca`，保留 `instance`。
- 产物：`SIMGate-unsigned-ipa/SIMGate-0.9.11-build55.ipa`（1,486,006 B，md5 `3f1009d148558b6010e623e13573916e`，Info.plist `0.9.11` / `CFBundleVersion` 55，SDK iphoneos27.1；二进制含 `instance` 字符串）；Release `v0.9.11` 已发布（Actions run 55 success）。
- 待用户验证：装 build 55 到 iPhone → 解除配对再重新配对一次（或直接重配）→ 手机上「设置 → 关于」应为 `0.9.11 / 55`；设备 `GET /api/v1/clients` 中该 iPhone 记录带 `instance` 且旧记录被顶替。历史无 `instance` 的 `a6e66253` 需手动删除。

## 24. iOS v0.9.12（仅 iOS）：设置 → 「设备后台」内嵌 SIMGate 设备页与 UFI-TOOLS 工具台

- 背景（2026-12-31）：设备上已有两个网页后台——SIMGate 自己的 PWA 设备页（`https://<设备>:8443`）和常驻畅行60 的 UFI-TOOLS 插件（`http://<设备>:2333`，QCI 等级/小区/AT 终端等）；用户在 App 里用手机看这些页面要另开浏览器。决定集成进原生 App。
- 实现（`ios/SIMGate/Views/DeviceAdminView.swift` 新增；`SettingsView.swift` 连接区新增 NavigationLink「设备后台」；`project.pbxproj` 加文件与版本号）：
  - 页内分段 `Picker` 在 **SIMGate 设备页** 与 **UFI 工具台** 间切换（`@AppStorage("simgate.adminPage")` 记住上次选择），`.id(page)` 重建 `WKWebView` 各自加载。
  - `URL`：从 App 当前 `baseURLText`（Keychain `base`）解析 host → `https://<host>:8443/` 与 `http://<host>:2333/`。
  - **SIMGate 设备页**：`WKNavigationDelegate.didReceive challenge` 用 Keychain `ca`（配对时固定）在 `serverTrust` 上做锚定 CA 校验（同 `PinnedSessionDelegate`），只放行 host 相同且校验通过；`WKUserScript` 在 `documentStart` 注入 `localStorage['simgate.token'] = <App 的 token>`，页面 `app.js` 直接进入主界面，**无需在 WebView 里重新配对**（App token 与 PWA token 同一套 Bearer 鉴权）。
  - **UFI 工具台**：页面自带移动端 viewport/rem 适配；首次进入且 `localStorage` 无 `kano_sms_token` 时注入初始口令 `admin` 的 SHA-256（`8c6976e5…a918`）；用户改过口令后以页面登录为准并保留。
  - `WKWebsiteDataStore.default()` 持久化登录态/站点数据；`WKNavigationDelegate` 仅允许设备 host（其他 scheme/host 交 `UIApplication.shared.open`）；`WKUIDelegate.createWebViewWith` 把 `target=_blank` 在当前 WebView 打开；ATS 既有 `NSAllowsArbitraryLoads`/`NSAllowsLocalNetworking` 与 `NSLocalNetworkUsageDescription` 已满足。
  - `MARKETING_VERSION` 0.9.11 → **0.9.12**。
- 产物：Actions run 57 success；`SIMGate-unsigned-ipa/SIMGate-0.9.12-build57.ipa`（1,505,887 B，md5 `2ddbbbe63cabe06bf89ebbd571d786dc`，Info.plist `0.9.12` / `CFBundleVersion` 57，SDK iphoneos27.1，二进制含 `simgate.adminPage` / `kano_sms_token` / 「设备后台」）；Release `v0.9.12` 已发布并上传资产。
- 待用户验证：安装 build 57 → 设置 → 连接 → 设备后台 → ① SIMGate 设备页应直接进（不要求配对码）；② UFI 工具台应自动登录（或输 `admin`），首页显示 QCI 9 500/100 Mbps。
- 已知边界：UFI-TOOLS 2333 为明文 HTTP（仅局域网）；relay/非局域网 base host 时 2333 不可达；UFI 是高权限工具台（重启/锁频/升级等），App 内与原网页权限一致。

---

## 25. 设备端 v0.9.7 + iOS v0.9.13：设备电量显示 / 短信双卡选择

- 需求（2026-12-31 晚）：① 拨号页「信号-运营商」旁显示畅行60 电量；② 拨号/短信支持卡一/卡二选择（拨号做不了可缓）；③ 到家/公司 WiFi 中继省流量（优先度低）。
- 设备端 0.9.7（提交 `f0907db` + 电量识别健壮性后续提交）：
  - `internal/modem/battery.go`（新增）：扫描 `/sys/class/power_supply`，识别 `battery`/`sc27xx-fgu`（`type=Battery` 或名字兜底，`capacity` 0–100），读 `status` 判充电（`Charging`/`Full`），`usb`/`ac` 的 `online=1` 判外接电源（`plugged`，兼容 80% 停充策略）；无电池返回 `present:false`。
  - `internal/server/server.go`：`GET /api/v1/status` 新增 `battery`；新增 `GET /api/v1/battery`；`GET /api/v1/info` 的 `features` 增 `battery`、`sms_card`（按后端是否实现 `CardSMSSender`）。
  - `internal/modem/modem.go`：`SMS` 增可选 `card`/`sim`；新增 `SIMSlot`/`SIMInfo`/`SIMInfoProvider`/`CardSMSSender`。
  - `internal/modem/e5.go`：`SIMInfo()` 跑 `e5-sms list` 取 `sim`/`dual_sim`/`slots`（解析抽成 `parseE5SIMInfo` 单测；无 `slots` 的旧固件回退为单卡）；`SendSMSOnCard()` 调 `e5-sms send <号码> <文件> <card>`（只指定该条发送卡，不切数据卡）；`e5ToSMS` 透传 `card`/`sim`。
  - `internal/modem/mock.go`：实现 `SIMInfo`（单槽）与 `SendSMSOnCard`，便于测试。
  - `internal/server/server.go`：新增 `GET /api/v1/sim`；`POST /api/v1/sms` 增可选 `card`（`0|1`；非法 400；后端不支持 400；幂等哈希含 `card`，同 `request_id` 换卡 409）；diag 带 `card=`。
  - 测试：`battery_test.go`（放电/充电/满电/停充/无电池/无 type 文件/非法容量）、`sim_test.go`（双卡/空槽/旧固件回退/`e5ToSMS` 带卡）、`sim_card_test.go`（`/sim`、`/battery`、`/status.battery`、`features`、带卡发送、非法卡、幂等换卡冲突）；`go vet ./...`、`go test ./...` 通过。
  - 二进制：`bin/simgated-linux-arm64`（9,765,024 B，md5 `e8f6088baa548509f04f08cc5cab2240`，`simgated version` 0.9.7）。**尚未安装到设备**：当时 PC 不在设备局域网（`192.168.9.1` ping/SSH 超时，PC 接的是 ImmortalWrt-5G `192.168.30.x`）。**2026-01-02 07:29 已装到畅行60**：含上游 `45098af` 重编，md5 `7c5623481c3df1da20105b23681a37c4`，旧 0.9.6 备份 `/root/simgated.prev-8583751d5188b3905522f3e5220389d3`，`/api/v1/battery` 实测 74% Charging（详见 `CHANGES-2027-01-02.md`）。
- iOS 0.9.13（`MARKETING_VERSION` 0.9.12 → **0.9.13**）：
  - `Models.swift`：`BatteryStatus`、`SIMSlot`/`SIMInfo`/`SIMInfoResponse`；`StatusResponse.battery`；`SMS.card/sim`；`DeviceFeatures.battery/sms_card`。
  - `APIClient.swift`：`simInfo()`（GET `api/v1/sim`）；`sendSMS(..., card:)`（body 可选 `card`）。
  - `AppModel.swift`：`simInfo` 在 `refreshAll` 与每 12 s 轮询刷新；`smsCardChoiceAvailable`（`dual_sim && 可用槽 ≥2`）；`sendSMS(card:)` 幂等 key 含卡。
  - `CallScreen.swift` `ServiceBadge`：在信号条+运营商右侧加电池图标与百分比（`battery.100.bolt` 充电；按电量选 `battery.100/75/50/25/0`；≤20% 红色；无电池不显示）；拨号键盘（`KeypadView`）与通话页共用。
  - `MessagesView.swift`：双卡时 `ConversationView.inputBar` 顶部显示「发送卡」分段 `Picker`（卡1/卡2 + 激活卡运营商，`@AppStorage("simgate.smsSendCard")` 记住选择，默认激活卡），发送带 `card`；已发气泡上方小字标「卡1/卡2」。
- 双卡范围：**短信**可按条选卡（`e5-sms send ... CARD` 不切数据卡）；**拨号**暂不支持按次选卡——ModemManager 语音通道绑定当前激活卡（`sipc_wwan card=`），换卡需 `e5-sim 0|1` 重启 ModemManager 并切换数据连接，不适合每次拨号前做。
- WiFi 中继（未做，方案）：设备 `wireless` 已有 `sta`（radio0 AP+STA，预置 `ImmortalWrt-5G`，`disabled=1`，`network=wan_wifi`），`network` 已有 `wan_wifi`（dhcp，metric 20）。需设备端加 `/api/v1/wifi`（扫描/连接/断开，`iw`/`iwinfo`+`uci`），把 `wan_wifi` metric 调到 5（WiFi 在线优先、断开回落蜂窝），App 设置页加入口；`wifi reload` 对热点/并发的影响需设备在线验证。
- 产物：Actions run 61 success；`SIMGate-unsigned-ipa/SIMGate-0.9.13-build61.ipa`（1,533,126 B，md5 `3f586f6f3b1e28afd20df7f94830f42b`，Info.plist `0.9.13` / `CFBundleVersion` 61，SDK `iphoneos27.1`）；Release `v0.9.13` 已发布并上传资产；设备端二进制 `bin/simgated-linux-arm64`（md5 `e8f6088baa548509f04f08cc5cab2240`）待装。

## 26. iOS v0.9.14（仅 iOS，2027-01-01）：配对页不再硬编码热点名与 WiFi 密码

- 问题：`PairView`「如何配对」第 1 条写死了本机部署时的热点名与密码（`Changxing60-OpenWrt` / `12345678`），第 2 条与脚注也写死了 `192.168.9.1`。每台设备热点密码不同（安装器 `--wifi-key` 传入），明文展示也不合适。
- 改动（`ios/SIMGate/Views/PairView.swift`）：
  - 第 1 条 → 「手机先连上设备的热点（热点名与密码以部署时设置的为准）」
  - 第 2 条 → 「在设备终端生成配对码：`simgated pair -ttl 3600`；也可以用手机浏览器打开 `http://<设备地址>:7681` 在网页终端里执行」
  - 脚注 → `http://<设备地址>:8080`（原文 `192.168.9.1:8080`）
  - 服务器地址输入框的默认值/占位 `https://192.168.9.1:8443` 保留（只是便捷填充，不涉及口令）。
- 影响面：仅文案，无协议/设备端改动；不需要重新配对。
- 版本：`MARKETING_VERSION` 0.9.13 → **0.9.14**；提交 `3145a09`（rebase 到 `45098af` LYM-10K 提交之上）。
- 产物：Actions run 63（第 3 次尝试成功，前两次排队 15 分钟未分到 `xcode-27` runner 被取消）→ `SIMGate-unsigned-ipa/SIMGate-0.9.14-build63.ipa`（1,533,150 B，md5 `15626f7ec406ec64acb96ae30f63b509`，Info.plist `0.9.14` / `CFBundleVersion` 63，SDK `iphoneos27.1`）；二进制字符串校验：含「手机先连上设备的热点」，不含 `Changxing60-OpenWrt` 与 `12345678`；Release `v0.9.14` 已发布并上传资产。

## 27. iOS v0.9.15（仅 iOS，2027-01-02）：多设备配对记忆与切换

- 需求：两台设备（畅行60 / LYM-10K）希望各自保留配对，App 内切换，不必每次重新配对。
- 存储：Keychain 新增 `devices`（`[PairedDevice]` JSON：`id` / `base` / `token` / `ca` / `deviceName` / `alias`）与 `currentDevice`；旧的单设备 `base`/`token`/`ca` 首次启动自动迁移为 `legacy` 设备，沿用原未加后缀的 `simgate.history` / `simgate.ackedSMS` / `simgate.ackedMissed` 键；其余设备按 `simgate.history.<id>` 等分设备保存。`base`/`token`/`ca` 继续镜像当前设备，供「设备后台」WebView 使用。
- AppModel：`devices` / `currentDeviceID` / `currentDevice` / `hasActiveCall`；`switchDevice(to:)`（teardown → 切换 → 载入该设备历史/未读 → boot）；`removeDevice(_:)`、`renameDevice(_:to:)`（别名）；`pair()` 改为新增设备或按地址更新已有设备的 token；`unpair()` 只解除当前设备，还有设备时自动切到下一台；`teardownActiveSession()` 统一停 SSE/轮询/音频/CallKit/铃声并清空内存态；401（`handleUnauthorized(from:)`）只清理当前设备并回落下一台；`refreshInfo/Status/SMS/SIMInfo` 与事件流均按 `api === client` 校验，切换后旧客户端晚到的响应被丢弃。
- UI：设置 → 设备顶部新增当前设备行（显示设备名与已配对数量，进入 `DeviceListView`）；新增 `ios/SIMGate/Views/DeviceListView.swift`：列表勾选当前设备、点选切换（转圈）、左滑改名/删除、底部「配对新的设备」弹出 `PairView(onClose:)`；通话中禁止切换/新增/删除当前设备并提示；`PairView` 增加显式 init（`onClose`）与取消按钮，配对成功后自动关闭弹窗；设置页「解除当前设备配对」文案与确认说明更新。
- 设备名：`refreshInfo()` 成功后把 `/api/v1/info` 的 `name` 写入当前设备 `deviceName`（仅当响应仍属于当前 client）；显示名优先级：别名 → 设备自报名称 → 主机地址。
- 版本：`MARKETING_VERSION` 0.9.14 → **0.9.15**；提交 `9a30d36`；CI run 65（build 65）。
- 产物：`SIMGate-unsigned-ipa/SIMGate-0.9.15-build65.ipa`（1,594,141 B，md5 `bbda1570eb2ddc644788a59191d6e228`，Info.plist `0.9.15` / `65`，SDK `iphoneos27.1`）；二进制字符串校验含「已配对设备」「当前设备」「配对新的设备」「解除当前设备配对」「正在通话中，请先挂断再切换设备」；Release `v0.9.15` 已发布并上传 IPA。
- 不受影响：设备端协议与 simgated 无需改动；同一时间只连接一台设备，来电/短信/后台保活只跟随当前设备。

## 28. iOS v0.9.16（仅 iOS，2027-01-02）：CallKit 系统通话界面的拨号键盘与扬声器

- 问题（实机反馈）：来电从系统 CallKit 界面接听后，系统通话界面的「扬声器」「拨号键盘」无响应；「更多选项 → 跳转到 SIMGate」正常。设备端与协议无问题，属 iOS 端 CallKit 集成缺失。
- 拨号键盘（DTMF）：
  - 根因：`CallKitBridge.reportIncoming` / `markConnected` 的 `CXCallUpdate.supportsDTMF` 一直是 `false`（系统因此不提供键盘动作）；并且 `provider(_:perform: CXPlayDTMFCallAction)` 只 `action.fulfill()`，没有把数字发给设备。
  - 修复：两处 `supportsDTMF = true`；`CallKitBridge` 新增 `onDTMF: ((String, String) -> Void)?`（callID, digits），`CXPlayDTMFCallAction` 里 `fulfill()` 后 `DispatchQueue.main.async { onDTMF?(id, action.digits) }`；`AppModel.init` 挂接回调 → 新增 `systemDTMFAction(callID:digits:)`，逐字符调用既有 `sendDTMF`（`POST /api/v1/call/dtmf`，与 App 内键盘同一路径）；日志 `callkit dtmf action call=… digits=…`。
- 扬声器：
  - 根因：CallKit 系统通话界面的扬声器按钮由系统直接翻转共享 `AVAudioSession` 的输出路由（builtInSpeaker ↔ builtInReceiver），没有 `CXProviderDelegate` 回调；`CallAudio` 的 `speakerOn` 始终不知道系统改了路由，且 `routeChangeNotification` 触发 `recoveryTick()` → `configureSession()` 会用 `overrideOutputAudioPort(speakerOn ? .speaker : .none)`（`speakerOn` 仍是 false → `.none`）把系统选择的扬声器改回听筒，按钮看起来没反应；下行免提增益（`dlSpeakerBoost`）也未跟随。
  - 修复：`CallAudio` 在 route change 时调用新增的 `syncSpeakerFromRoute(_:)`：若输出全是内置听筒/扬声器，以实际路由为准更新 `speakerOn`、`setSpeakerBoost`、`speakerRequestGen`（放弃旧的 verify/repair 请求）并记日志 `speaker synced from system route: 0/1`；`configureSession()` 仅在 `speakerOn == true || !callKitOwned` 时才调用 `overrideOutputAudioPort`（CallKit 接管会话且目标为听筒时不再抢路由）。
  - 不涉及：非内置输出（耳机/蓝牙/AirPlay）仍由系统路由管理，`syncSpeakerFromRoute` 不接管。
- 版本：`MARKETING_VERSION` 0.9.15 → **0.9.16**；提交 `398feae`；CI run 67（build 67）。
- 产物：CI run 67（第 5 次尝试成功，前 4 次排队 15 分钟未分到 `xcode-27` runner 被取消）→ `SIMGate-unsigned-ipa/SIMGate-0.9.16-build67.ipa`（1,596,847 B，md5 `cec3b032edd6bcea2e8758723e922ad8`，Info.plist `0.9.16` / `67`，SDK `iphoneos27.1`）；二进制字符串校验：含 `callkit dtmf action`、`speaker synced from system route`、`callkit mute action`；Release `v0.9.16` 已发布并上传 IPA（asset id 987671503）。
- 不受影响：设备端 0.9.7 与协议不变；多设备切换、来电/通话、短信功能不变。

## 29. iOS v0.9.17（仅 iOS，2027-01-02）：扬声器状态泄漏到下一次通话

- 现象（实机反馈）：上一通在通话页按过扬声器后，下一通接通时有时默认仍是扬声器（多次实验间歇出现）；同时锁屏 CallKit 系统界面的扬声器/键盘旧问题反馈仍存在。
- 根因：v0.9.16 新增的 `syncSpeakerFromRoute` 在任意 `routeChangeNotification` 都会把实际路由（含上一通残留的 `.speaker`）写回 `speakerOn`。`stop()` 已复位 `speakerOn=false`，但随后拆会话/下一通启动阶段路由变化再次触发同步，把 `speakerOn` 置回 `true`，新通话 `applySpeakerRoute(reason: "start")` 便沿用它，于是默认扬声器。
- 修复（`CallAudio.swift`）：
  - 新增 `routeSyncArmed`：仅在 `applySpeakerRoute` / `reconfigureForSpeaker` 之后为 true，`stopInternal` / `prewarm` / `stop` 复位；`syncSpeakerFromRoute` 要求 `routeSyncArmed && callKitOwned && sessionWanted && engine != nil && !recovering` 才采用系统路由，空闲/拆会话/启动阶段的 routeChange 不再影响 `speakerOn`。
  - `configureSession()` 恢复每次新通话无条件 `overrideOutputAudioPort(speakerOn ? .speaker : .none)`（撤掉 v0.9.16 的 `speakerOn || !callKitOwned` 条件）。
  - `start()` 在 `!sessionWanted`（全新通话）时清空 `speakerOn` 与 `setSpeakerBoost(false)`，不继承上一通状态。
- 版本：`MARKETING_VERSION` 0.9.16 → **0.9.17**；提交 `144da92`；CI run 69 一次成功（1m27s）。
- 产物：`SIMGate-unsigned-ipa/SIMGate-0.9.17-build69.ipa`（1,596,570 B，md5 `76aa46ed0e96a4bbc00d0d98f313e949`，Info.plist `0.9.17` / `69`，SDK `iphoneos27.1`）；二进制字符串校验含 `speaker synced from system route`、`callkit dtmf action`；Release `v0.9.17` 已发布并上传 IPA（asset id 987800866）。
- 待验证：① 反复「开扬声器→挂断→再接通」应默认听筒；② 锁屏 CallKit 系统界面接听后，扬声器/拨号键盘是否生效（如仍无效，抓通话音频日志看 `route change` / `speaker synced` / `callkit dtmf action` 行）。
- 不受影响：设备端 0.9.7 与协议不变。

## 30. 设备端 v0.9.8（2027-01-02）：后台一键生成配对码

- 需求：配对码此前只能 SSH 进设备跑 `simgated pair`，希望在 8443 后台页面点按钮出码。
- 设备端（`internal/server/server.go`）：新增 `POST /api/v1/pair/code`（`s.auth`，需已配对客户端 token），body 可选 `{"ttl_seconds":N}`（默认 600，钳制 60–3600），调用 `OpenPairWindow` 写同一个 `PairFile`（只存哈希、一次性、覆盖旧码），返回 `{code, expires_at, expires_in}`；诊断日志 `pair code issued by <name> (<id>) ttl=…s expires=…`；`/api/v1/info` 的 `features` 新增 `"pair_code": true`。`const version` 0.9.7 → **0.9.8**。
- 后台页面（`internal/webui/static/`）：`index.html` 已配对客户端卡片新增「生成配对码」按钮与 `<span id="pair-code-out">`；`app.js` 新增 `generatePairCode()`（`api('api/v1/pair/code', {method:'POST', body: JSON.stringify({ttl_seconds:600})})`，显示 6 位码 + 倒计时 10:00，到点显示「已过期」）；`style.css` 加 `.pair-code-row/.pair-code-out`。PWA 随 simgated 二进制内嵌，升级设备端即生效（8443 页面 & App「设备后台 → SIMGate 设备页」同一页面）。
- 测试：新增 `internal/server/pair_code_test.go`（未鉴权 401、签发格式/过期时间、用新码能成功配对、默认 TTL 与钳制 60/3600、新码顶掉旧码）；`go vet ./...`、`go test ./...` 全通过。
- 构建与部署：`bin/simgated-linux-arm64` 9,765,024 B，md5 `0f2121cec85f6b81ab6b6fc08243ccfc`；`install-e5.sh --backup` 装到畅行60（`simgated 0.9.8`，旧 0.9.7 备份 `/root/simgated.prev-7c5623481c3df1da20105b23681a37c4`，`/etc/e5/simgate-backup.tar.gz` 4,380,011 B）；实机端到端验证：临时配对 `tmp-test` → `POST /api/v1/pair/code` 返回 `{"code":"020525","expires_at":…,"expires_in":300}`，默认 TTL 返回 `expires_in:600`，未鉴权 401，随后删除临时客户端并清掉测试配对码。
- 限制：全新设备没有任何已配对客户端时，首次配对仍需命令行 `simgated pair`。
- 仅设备端 + 内嵌 PWA；iOS App 与协议其余部分不变，无需重新配对（现有 token 继续有效，刷新 8443 页面即可看到按钮）。


## 31. iOS v0.9.18（build 72，2027-01-02）：CallAudio 策略纯函数化 + CallKit 拒绝降级

- 需求：把 0.9.16/0.9.17 两轮扬声器修复中散落在 `CallAudio` 的判定抽成可单测纯函数并补单测；CallKit 权限被拒（`unentitled`）时优雅降级，系统回调中的未知 UUID 动作不再破坏状态。
- 新增 `ios/SIMGate/CallAudioPolicy.swift`（纯 Foundation，同时编入 App target 与 SwiftPM 库 `SIMGatePolicy`）：`startSessionPlan(engineRunning:callKitManaged:sessionIsVoice:)`（keepCallKitSession / configure / reactivate / leaveCallKit 全表）、`shouldResetPerCallState`、`overrideToSpeaker`、`shouldDeactivateSession`、`RoutePort`/`isBuiltInRoute`、`adoptedSpeakerFromSystemRoute`（仅 `routeArmed && callKitOwned && sessionWanted && enginePresent && !recovering` 且纯内置听筒/扬声器路由、值变化才采用）、`SpeakerVerifyDecision`（ignore/ok/repair/giveUp，`maxSpeakerRepairs = 4`）、`isCallKitManaged`、`shouldEndPendingReportForInAppAnswer`、`shouldRebuildEngineAfterCallKitActivation`、`didActivateNeedsCategory`、`CallKitIncomingError` + `classifyIncomingReportFailure`（`com.apple.CallKit.error.incomingcall`：1 unentitled / 2 duplicateUUID / 3 DND / 4 blocklist）、`shouldLatchCallKitUnavailable`（仅 unentitled）、`callKitUnavailableStamp(version:build:)`。
- `CallAudio.swift` / `CallKitBridge.swift`：`start()`、会话启动（按计划 keep/reactivate/configure/leave）、`configureSession`、`stopEngine`、`syncSpeakerFromRoute`、`scheduleSpeakerVerify`、`didActivate` 全部改为调用策略函数，行为与 0.9.17 等价；`reportIncoming` 在锁存降级时直接返回 false 不再请求系统界面，失败回调解析 `NSError` 分类并在 `unentitled` 时写 `UserDefaults["simgate.callkit.unentitledStamp"] = "<version>(<build>)"` 持久化（升级版本/构建号自动解除重试）；`unavailableReason` 给出说明；`resetUnavailable()` 手动清除；所有 delegate 动作（answer/end/hold/mute/group/dtmf/start）对未知 UUID 调 `onStaleAction` 并计数（修了 `CXAnswerCallAction` 无条件 `systemAnsweredUUIDs.insert` 的问题）。
- `AppModel.swift` / `Views/SettingsView.swift`：新增 `@Published callKitUnavailable`，`onStaleAction` 写入音频日志 `callkit stale action ignored: …`；`presentSystemIncoming` 在降级时置 `callKitUnavailable`/`callKitError` 并走本地铃声 + 重复通知；`systemIncomingFailed` 同步降级状态；`setSystemCallUI(true)` 与新增 `retrySystemCallUI()` 清除锁存；设置页降级时标题改「系统来电界面已降级」并显示「重试系统来电界面」按钮。
- 测试与 CI：新增 `ios/Package.swift`（swift-tools 5.9，library `SIMGatePolicy` 直接编译 `SIMGate/CallAudioPolicy.swift`，testTarget 显式 `dependencies: ["SIMGatePolicy"]`）与 `ios/Tests/SIMGatePolicyTests/CallAudioPolicyTests.swift`（XCTest 表驱动覆盖 startSessionPlan 8 组合、每通重置、覆盖输出、停会话、路由采用/忽略、校验 ignore/ok/repair/giveUp、CallKit 所有权、错误域/码分类、仅 unentitled 锁存、版本戳）；`project.pbxproj` 将 `CallAudioPolicy.swift` 加入 App target 并升 `MARKETING_VERSION` 0.9.18；`.github/workflows/ios.yml` 在 Build 前执行 `cd ios && swift test`，触发路径加 `ios/Package.swift`、`ios/Tests/**`。
- CI 记录：run 71（`67c2989`）`swift test` 失败 `unable to resolve module dependency: 'SIMGatePolicy'`（测试 target 未声明依赖）→ `9e2c453` 修复；run 72（`53298038908`）首次 job 在自托管 runner 排队 15 分钟被取消（`cancelled`，非代码失败），`rerun` 第 2 次尝试通过：**17 tests, 0 failures**，`Build SIMGate (unsigned)` / `Verify stamped version` / `Package unsigned IPA` 全部成功。
- 产物：`SIMGate-0.9.18-build72.ipa` 1,602,249 B，md5 `86e5cab37a97e73239b425f79b56f2ed`（App 二进制 4,476,016 B，md5 `904fa3dd5ec3da71262329be06fdc00d`）；Info.plist `CFBundleShortVersionString 0.9.18` / `CFBundleVersion 72`、`DTSDKName iphoneos27.1`、最低 iOS 16.0；二进制含 `simgate.callkit.unentitledStamp`、`callkit stale action ignored`、「系统来电界面已降级」「重试系统来电界面」符号。GitHub Release `v0.9.18`（`target_commitish 9e2c453c1e0421167046229dfc7081d13b1c123e`，资产 `SIMGate-0.9.18-build72.ipa`）已发布。
- 待实机验证：锁屏 CallKit 扬声器/键盘与跨通话扬声器状态回归；`unentitled` 降级提示与「重试系统来电界面」；未知 UUID 动作日志。
- 仅 iOS；设备端代码与协议不变，无需重新配对。

## 32. 设备端 v0.9.9（2027-01-02）：Ed25519 签名自更新

- 目标：设备不再只能靠 SSH 传二进制升级；后台页面/接口上传签名包即可自更新，且失败自动回滚、通话中不更新、配置与配对不受影响。
- 新包 `internal/selfupdate/`：
  - `format.go`：单文件 `SGUP1\n` 容器（4 字节大端清单长度 + 清单 JSON + 二进制）；清单含 `format/key_id/version/os/arch/size/sha256/created_at/signature`，未知字段拒绝；签名载荷 `simgate-update-v1\n<format>\n<key_id>\n<version>\n<os>\n<arch>\n<size>\n<sha256>\n<created_at>\n`；`Verify` 依次校验格式/字段格式/内嵌公钥/Ed25519 签名/平台/大小/SHA-256，任一步失败都返回带类别错误且不写文件。
  - `keys.go`：内嵌 `ProductionKeys{"simgate-2027": <32 字节 hex 公钥>}`；私钥只保存在操作机工作区 `.workbuddy/keys/simgate-update.key`（不入仓库、不放设备）。
  - `updater.go`：`Apply`（签名校验 → 同目录暂存 `.simgated.new-*`（0755）→ 执行暂存二进制 `version` 自检 → 备份当前二进制到 `<update>/prev` 并记 SHA-256 → 写 `pending.json`（attempts=0）→ 原子 `rename` 覆盖 `/usr/bin/simgated`）；`OnStartup`（无标记/版本不符清标记；同版本则 attempts+1，≤3 次返回试用，第 4 次启动用 `prev` 校验哈希后原子回滚并清标记）；`Commit`（健康检查通过后删标记）；`WaitHealthy` 轮询探针；`ScheduleRestart`；每次写文件 fsync + 目录 sync（尽力而为）。
- 服务端（`internal/server/update.go` + `server.go`）：新增 `POST /api/v1/system/update`（`s.auth`，原始 body 为 `.sgup`，上限 `MaxPackageSize`≈32 MiB）；`s.modem.ActiveCalls` 有活动通话或查询失败返回 `409`/`502`；校验失败 `400`（`ErrBusy`/`ErrSameVersion` → `409`）；成功后返回 `{ok,status:"restarting",version,prev_version,size,sha256}` 并 flush，500 ms 后 `Restart`；`/api/v1/info` features 新增 `system_update`（仅在启用更新器时为 true）；`SetUpdater(nil)` 时接口 `404`。
- `cmd/simgated/main.go`：`version` 改为 `var`（0.9.8 → **0.9.9**，支持 `-ldflags -X main.version=…` 打测试版）；新增 `-self-update`（默认 true，`-self-update=false` 禁用）与 `-update-target`（默认 `/usr/bin/simgated`）；启动时 `OnStartup`：`StartupRolledBack` 直接退出码 3 等 procd 拉起旧版；`StartupTentative` 启动 goroutine 用 20 s 内 `http://127.0.0.1:8080/api/v1/info` 版本检查决定 `Commit` 或退出码 3（每次失败退出即再计一次尝试，最终回滚）；`Restart` 为 `os.Exit(0)` 由 procd（respawn 5 s）拉起新版本。
- 签名工具 `cmd/simgate-release`：`keygen -out <file>`（32 字节 seed hex，0600，输出公钥 hex）；`sign -key -version -os -arch -in -out`（构造清单、签名、打包，并用内嵌公钥自检）；`verify -in`。
- 后台页面（`internal/webui/static/`）：设备页新增「系统更新」卡片，选择 `.sgup` 后 `POST api/v1/system/update`（ArrayBuffer body）显示「已接受 0.9.9（0.9.8 → 0.9.9），设备重启中…」。
- 部署脚本（`deploy/install-e5.sh`）：`--backup` 打包增加 `--exclude=etc/simgate/update`，避免把 `prev`（约 9.8 MB）与待确认标记纳入备份包。
- 测试：新增 `internal/selfupdate/selfupdate_test.go`（签名/解析/各类篡改与未知字段、篡改二进制 `ErrHashMismatch`、改清单字段 `ErrBadSignature`、未知 key、错平台、清单大小不符、未知格式、封包应用与暂存残留清理、同版本/错 arch/错 key 拒绝、暂存自检失败不替换、试用→提交、崩溃循环 3 次后第 4 次回滚且旧版可启动、回滚备份哈希不符拒绝覆盖、无备份安全失败、陈旧/损坏标记不阻塞启动、WaitHealthy、并发忙）与 `internal/server/update_test.go`（未鉴权 401、无更新器 404、features 开关、坏包 400、通话中 409、同版本 409、合法包 200 + 替换 + pending + 异步重启、设备端对账提交）；`go vet ./...`、`go test ./...` 全部通过。
- 产物：`bin/simgated-linux-arm64` 9,830,560 B，md5 `fbe5f3edb269ce641cdba717a75e9294`；签名包 `dist/simgated-0.9.9-linux-arm64.sgup` 9,830,882 B（sha256 `e160c182de5ffec3e505e4222b3497b8ae7aab3c2a6186a14364aef0542edf92`，key_id `simgate-2027`，`verify` 通过）。
- 待上机验证：三台设备（两台畅行60 + LYM-10K）当时未在线，尚未安装 0.9.9；计划先 SSH 安装 0.9.9 一次（或 0.9.9-rc1 测试版）再用后台/接口推送正式 0.9.9 签名包，确认 `version` 变更、`/etc/simgate/update/pending.json` 自动清除、通话中 409、断网/坏包不影响设备。
- 兼容性：仅设备端 + 内嵌 PWA；iOS App 与现有配对/token 不变；`/etc/config`、`/etc/init.d/simgated` 不被自更新改动。

## 33. iOS v0.9.19（build 77，2027-01-02）：CallKit 被拒自动改用 LiveCommunicationKit（国行）

- 需求：国行 CH/A iPhone 上 CallKit VoIP 上报会被拒（`unentitled`），0.9.18 只能降级为应用内铃声；改为自动回退到苹果给国行提供的 `LiveCommunicationKit`（iOS 17.4+）系统来电界面（锁屏横幅 / 灵动岛 / 系统最近通话）。美版有锁主目标仍走 CallKit、行为不变。
- 新增 `ios/SIMGate/LiveCommKitBridge.swift`（`@available(iOS 17.4, *)`，`ConversationManager` + `ConversationManagerDelegate`）：`report(uuid:number:displayName:completion:)` 调 `reportNewIncomingConversation`；上报为异步 XPC，期间到达的 `end` 记入 `pendingEnd`，上报成功后补发 `.conversationEnded(Date(), reason)`；`JoinConversationAction`→`fulfill(dateConnected:)`+接听回调，`EndConversationAction`/`MuteConversationAction`/`PauseConversationAction`/`PlayToneAction`→挂断/静音/DTMF 回调，`didActivate`/`didDeactivate` 音频会话、`conversationManagerDidReset` 与 CallKit 共用处理。
- `CallKitBridge.swift` 改为双后端门面（对外 API 不变）：新增 `backendByUUID`、`backendPreference`（`simgate.callui.preference`）、`callKitRestricted`（`simgate.callui.callkitRestricted`）、`onNote` 日志、`activeBackend`/`activeBackendLabel`/`backend(callID:)`、`supportsLiveCommunicationKit`；`reportIncoming` 先按 `CallAudioPolicy.resolvedBackend` 选后端；CallKit 回调 `unentitled` 且 `incomingFailureAction == .fallbackToLiveCommunicationKit` 时用同一 UUID 调 `liveReport` 重报，成功则持久化 restricted 并 `onReportAccepted`，LCK 也失败或系统不支持才写 `simgate.callkit.unentitledStamp` 锁存并 `onReportFailed`；`duplicateUUID` 视为已受理；`markConnected` 对 LCK 不重复 `reportCall`（`join.fulfill(dateConnected:)` 已标连接）；`endCall/endCalls/endPendingCallForInAppAnswer` 按后端分发（LCK：declined/unanswered→`.unanswered`，其余→`.remoteEnded`）；`resetUnavailable` 同时清锁存、restricted 与 preference。
- `CallAudioPolicy.swift`：新增 `CallUIPreference`（auto/callKit/liveCommunicationKit）、`SystemCallBackend`（label）、`resolvedBackend(preference:callKitRestricted:supportsLiveCommunicationKit:)`、`IncomingFailureAction`（fallbackToLiveCommunicationKit/latchUnavailable/giveUp）、`incomingFailureAction(kind:preference:supportsLiveCommunicationKit:)`、`shouldDefaultSystemCallUI(region:supportsLiveCommunicationKit:)`。
- `AppModel.swift`：`useSystemCallUI` 未设置时用 `shouldDefaultSystemCallUI`（CN 且支持 LCK → 默认开，否则沿用旧默认）；`CallKitBridge.onNote` 写音频日志；init 记录 `system call ui backend=… lckSupported=… region=…`；`systemIncomingAccepted` 记录接听后端；`systemIncomingFailed` 区分不可用锁存与单次失败；新增 `callUIBackendLabel`。`Views/SettingsView.swift`：来电区新增「系统来电界面」行，更新说明与「重试系统来电界面」语义。
- 工程：`project.pbxproj` 加入 `LiveCommKitBridge.swift`（`C0A7AC7000000000000000F3/F4`），`MARKETING_VERSION` 0.9.18 → **0.9.19**（构建号 CI `run_number` = 77）；`ios/Package.swift` 排除新文件；测试新增 4 个 XCTest（`testResolvedBackendHonoursPreferenceAndRestriction`、`testIncomingFailureActionFallsBackToLiveCommunicationKitOnlyWhenPossible`、`testSystemCallUIDefaultIsOnForMainlandOnlyWithLiveCommunicationKit`、`testBackendLabels`）。
- CI 记录：run 74（`a57006a`）`swift test` 失败：测试里函数值带参数标签调用（`extraneous argument labels`）；`ffbad14` 修正后 run 75 仍有一处 `resolvedBackend` 同问题；`8683cd0` 后 run 76 单测通过（21 tests）但 App 编译失败：`LiveCommKitBridge` 的 `.conversationEnded(Date(), reason:)` 多写了标签；`c8cea25` 改为无标签后 **run 77 通过**：21 tests, 0 failures，Build/Verify/Package/Upload 全部成功，job 用时约 2.5 分钟。
- 产物：`SIMGate-0.9.19-build77.ipa` 1,628,264 B，md5 `e162ca1f56ceb6e4eb1dc7c81c585cc7`（App 二进制 4,559,672 B，md5 `e9af3813b4bec9b65d71b91f74c61858`）；Info.plist 0.9.19 / 77、`DTSDKName iphoneos27.1`、最低 iOS 16.0、`UIBackgroundModes audio+voip`；二进制含 `simgate.callui.callkitRestricted`、`live communication kit accepted`、`system call ui backend=` 及 LiveCommunicationKit 符号。GitHub Release `v0.9.19`（target `c8cea25f906255f1bbc20db75e376b10730c507b`）已上传该 IPA；本地 `SIMGate-unsigned-ipa/SIMGate-0.9.19-build77.ipa` 同步。
- 待实机验证：美版有锁机回归（应仍走 CallKit，设置 → 来电 显示 CallKit）；国行机（若有）验证 unentitled 后 LCK 锁屏横幅/灵动岛、接听/挂断/静音/DTMF、LCK 音频会话下扬声器/听筒、设置页后端显示 LiveCommunicationKit 与「重试」。
- 仅 iOS；设备端与协议不变。
