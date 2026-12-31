import SwiftUI
import UIKit

/// Immediate press feedback (slight shrink + dim) for the round call
/// controls. `.plain` shows nothing while a finger is down, which made taps
/// feel laggy on top of the device's own ~1-2 s command latency.
struct PressableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .opacity(configuration.isPressed ? 0.72 : 1)
            .animation(.easeOut(duration: 0.10), value: configuration.isPressed)
    }
}

// MARK: - Carrier / signal badge

/// Five-step cellular signal bars (0...5) used by the dialer and call screens.
struct SignalBars: View {
    var strength: Int
    var registered: Bool
    var color: Color = .primary

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<5, id: \.self) { index in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(color.opacity(lit(index) ? 1.0 : 0.28))
                    .frame(width: 3.5, height: CGFloat(5 + index * 3))
            }
        }
        .frame(height: 17, alignment: .bottom)
        .accessibilityHidden(true)
    }

    private func lit(_ index: Int) -> Bool {
        registered && index < max(0, min(5, strength))
    }
}

/// Carrier name + signal bars + device battery, e.g. "▂▄▆ 中国联通 82%".
struct ServiceBadge: View {
    var modem: ModemStatus?
    var battery: BatteryStatus? = nil
    var color: Color = .primary

    var body: some View {
        HStack(spacing: 6) {
            SignalBars(strength: modem?.signal ?? 0,
                       registered: modem?.registered ?? false,
                       color: color)
            Text(label)
                .font(.system(size: 13, weight: .medium))
                .foregroundColor(color.opacity(0.85))
                .lineLimit(1)
            if let pct = batteryPercent {
                HStack(spacing: 2) {
                    Image(systemName: batterySymbol(pct: pct))
                        .font(.system(size: 12, weight: .medium))
                    Text("\(pct)%")
                        .font(.system(size: 13, weight: .medium))
                        .monospacedDigit()
                }
                .foregroundColor(pct <= 20 ? Color.red : color.opacity(0.85))
                .accessibilityLabel("设备电量 \(pct)%\(battery?.charging == true ? "，充电中" : "")")
            }
        }
    }

    private var batteryPercent: Int? {
        guard let b = battery, b.present == true, let pct = b.percent else { return nil }
        return min(100, max(0, pct))
    }

    private func batterySymbol(pct: Int) -> String {
        if battery?.charging == true { return "battery.100.bolt" }
        switch pct {
        case 88...: return "battery.100"
        case 63...: return "battery.75"
        case 38...: return "battery.50"
        case 13...: return "battery.25"
        default: return "battery.0"
        }
    }

    private var label: String {
        guard let modem else { return "未连接设备" }
        if modem.present == false { return "未检测到设备" }
        if modem.registered != true { return "无服务" }
        if let op = modem.op, !op.isEmpty { return op }
        return "SIMGate"
    }
}

// MARK: - Call screen

struct CallScreen: View {
    @EnvironmentObject var model: AppModel
    @State private var pulse = false
    @State private var keypadVisible = false
    @State private var dtmfDigits = ""

    private let digits: [[(String, String)]] = [
        [("1", ""), ("2", "ABC"), ("3", "DEF")],
        [("4", "GHI"), ("5", "JKL"), ("6", "MNO")],
        [("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ")],
        [("*", ""), ("0", "+"), ("#", "")],
    ]

    var body: some View {
        ZStack {
            background
            if let call = model.focusCall {
                GeometryReader { geo in
                    if geo.size.height >= 520 {
                        content(for: call)
                            .frame(maxWidth: 520, maxHeight: .infinity)
                            .frame(maxWidth: .infinity)
                    } else {
                        // Short landscape / tent postures: let the screen scroll
                        // instead of clipping the hang-up button.
                        ScrollView {
                            content(for: call)
                                .frame(maxWidth: 520)
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
            } else if let ended = model.endingCall {
                endedView(ended)
            }
        }
        .interactiveDismissDisabled(true)
        .preferredColorScheme(.dark)
        .onAppear {
            pulse = true
            model.dtmfError = nil
        }
        .onChange(of: model.focusCall?.id) { _ in
            keypadVisible = false
            dtmfDigits = ""
            model.dtmfError = nil
        }
    }

    private var background: some View {
        LinearGradient(stops: [
            .init(color: Color(red: 0.10, green: 0.13, blue: 0.20), location: 0.0),
            .init(color: Color(red: 0.035, green: 0.04, blue: 0.07), location: 0.55),
            .init(color: Color(red: 0.015, green: 0.015, blue: 0.025), location: 1.0),
        ], startPoint: .top, endPoint: .bottom)
        .ignoresSafeArea()
    }

    @ViewBuilder
    private func content(for call: Call) -> some View {
        if call.state == "ringing" && call.dir == "in" {
            incomingView(call)
        } else {
            activeView(call)
        }
    }

    private var serviceBadge: some View {
        ServiceBadge(modem: model.status?.modem, battery: model.status?.battery, color: .white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.white.opacity(0.10)))
    }

    // MARK: - Incoming call

    private func incomingView(_ call: Call) -> some View {
        VStack(spacing: 0) {
            serviceBadge
                .padding(.top, 8)
            Spacer(minLength: 16)
            avatar(symbol: "person.fill")
            Text("来电")
                .font(.system(size: 14, weight: .medium))
                .foregroundColor(.white.opacity(0.65))
                .padding(.top, 18)
            Text(model.displayName(for: call.number))
                .font(.system(size: 34, weight: .semibold))
                .foregroundColor(.white)
                .minimumScaleFactor(0.5)
                .lineLimit(1)
                .padding(.top, 8)
                .padding(.horizontal, 24)
            Text(subtitle)
                .font(.system(size: 14))
                .foregroundColor(.white.opacity(0.6))
                .padding(.top, 8)
            Spacer()
            HStack(spacing: 92) {
                callActionButton(symbol: "phone.down.fill", title: "拒绝", color: Color.red) {
                    model.decline(call.id)
                }
                callActionButton(symbol: "phone.fill", title: "接听", color: Color.green, pulsing: true) {
                    model.answer(call.id)
                }
            }
            .padding(.bottom, 48)
        }
    }

    // MARK: - Active / dialing call

    private func activeView(_ call: Call) -> some View {
        VStack(spacing: 0) {
            serviceBadge
                .padding(.top, 8)

            Spacer(minLength: keypadVisible ? 8 : 14)

            if !keypadVisible {
                avatar(symbol: call.dir == "out" ? "phone.arrow.up.right.fill" : "person.fill")
                    .padding(.bottom, 14)
            }

            Text(model.displayName(for: call.number))
                .font(.system(size: 34, weight: .semibold))
                .foregroundColor(.white)
                .minimumScaleFactor(0.5)
                .lineLimit(1)
                .padding(.horizontal, 24)

            if !model.regionLabel(for: call.number).isEmpty {
                Text(model.regionLabel(for: call.number))
                    .font(.system(size: 13))
                    .foregroundColor(.white.opacity(0.55))
                    .padding(.top, 2)
            }

            TimelineView(.periodic(from: .now, by: 1)) { context in
                VStack(spacing: 5) {
                    Text(stateTitle(call))
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(.white.opacity(0.78))
                    if call.state == "active" {
                        Text(timerText(call, now: context.date))
                            .font(.system(size: 15, weight: .medium, design: .monospaced))
                            .foregroundColor(.white.opacity(0.68))
                    }
                    if model.callAudio.isRecording {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 8, height: 8)
                            Text("正在录音 \(DateFmt.clock(model.callAudio.recordingSeconds)) · 双方声音")
                                .font(.system(size: 12))
                                .foregroundColor(.white.opacity(0.75))
                        }
                        .padding(.top, 3)
                    }
                }
                .padding(.top, 8)
            }

            if keypadVisible {
                dtmfEntryRow
            }

            if !keypadVisible, let issue = audioIssueText(call) {
                Text(issue)
                    .font(.system(size: 13))
                    .foregroundColor(Color(red: 1.0, green: 0.82, blue: 0.35))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                    .padding(.top, 12)
            }

            Spacer(minLength: 10)

            if keypadVisible {
                dtmfPad(call)
                collapseKeypadButton
                    .padding(.top, 8)
            } else {
                controls(for: call)
            }

            Button {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                model.hangup(call.id)
            } label: {
                if model.hangingUpIDs.contains(call.id) {
                    VStack(spacing: 6) {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .tint(.white)
                            .frame(width: 72, height: 72)
                            .background(Circle().fill(Color.red.opacity(0.55)))
                        Text("正在挂断…")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(.white.opacity(0.85))
                    }
                } else {
                    circle(symbol: "phone.down.fill", color: Color.red, size: 72)
                }
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(model.hangingUpIDs.contains(call.id))
            .padding(.top, keypadVisible ? 10 : 28)
            .padding(.bottom, 40)
            .accessibilityLabel(model.hangingUpIDs.contains(call.id) ? "正在挂断" : "挂断")
        }
        .padding(.horizontal, 20)
    }

    /// Shown for a short beat after a call ended (see AppModel.endingCall):
    /// gives the hang-up tap an unmistakable result and shields the dialer
    /// underneath from a second, reflexive tap.
    private func endedView(_ call: Call) -> some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 46, weight: .semibold))
                .foregroundColor(.white.opacity(0.85))
            Text("通话已结束")
                .font(.system(size: 20, weight: .semibold))
                .foregroundColor(.white)
            Text(model.displayName(for: call.number))
                .font(.system(size: 15))
                .foregroundColor(.white.opacity(0.65))
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture {}
    }

    // MARK: - Controls

    private func controls(for call: Call) -> some View {
        let columns = [
            GridItem(.flexible(), spacing: 12),
            GridItem(.flexible(), spacing: 12),
            GridItem(.flexible(), spacing: 12),
        ]
        return VStack(spacing: 14) {
            LazyVGrid(columns: columns, spacing: 16) {
                controlButton(icon: model.callAudio.isMuted ? "mic.slash.fill" : "mic.fill",
                              title: "静音",
                              active: model.callAudio.isMuted) {
                    model.toggleMute()
                }
                controlButton(icon: "circle.grid.3x3.fill",
                              title: "键盘",
                              active: false,
                              enabled: call.state == "active") {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        keypadVisible = true
                        dtmfDigits = ""
                        model.dtmfError = nil
                    }
                }
                controlButton(icon: model.callAudio.speakerOn ? "speaker.wave.2.fill" : "speaker.wave.2",
                              title: "免提",
                              active: model.callAudio.speakerOn) {
                    model.toggleSpeaker()
                }
                if model.info?.features?.hold ?? true {
                    controlButton(icon: call.state == "held" ? "play.fill" : "pause.fill",
                                  title: call.state == "held" ? "恢复" : "保持",
                                  active: call.state == "held",
                                  enabled: call.state == "active" || call.state == "held") {
                        model.toggleHold(call.id)
                    }
                }
                controlButton(icon: model.callAudio.isRecording ? "stop.circle.fill" : "record.circle",
                              title: model.callAudio.isRecording ? "停止录音" : "录音",
                              active: model.callAudio.isRecording,
                              enabled: call.state == "active") {
                    model.toggleRecording()
                }
            }
            if !model.callAudio.isRecording, let url = model.callAudio.lastRecordingURL {
                ShareLink(item: url) {
                    Label("导出录音", systemImage: "square.and.arrow.up")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white.opacity(0.85))
                }
            }
            if let err = model.callAudio.recordingError, !err.isEmpty {
                Text(err)
                    .font(.system(size: 12))
                    .foregroundColor(Color(red: 1.0, green: 0.82, blue: 0.35))
                    .multilineTextAlignment(.center)
            }
        }
        .onAppear { model.loadRegion(for: call.number) }
    }

    private func controlButton(icon: String,
                               title: String,
                               active: Bool,
                               enabled: Bool = true,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 23, weight: .medium))
                    .foregroundColor(active ? Color.black : Color.white)
                    .frame(width: 68, height: 68)
                    .background(Circle().fill(active ? Color.white : Color.white.opacity(0.16)))
                Text(title)
                    .font(.system(size: 13))
                    .foregroundColor(.white.opacity(0.8))
            }
            .opacity(enabled ? 1 : 0.38)
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(!enabled)
        .accessibilityLabel(Text(title))
    }

    // MARK: - DTMF keypad

    private var dtmfEntryRow: some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                Text(dtmfDigits.isEmpty ? " " : dtmfDigits)
                    .font(.system(size: 26, weight: .medium, design: .monospaced))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                if !dtmfDigits.isEmpty {
                    Button {
                        if !dtmfDigits.isEmpty { dtmfDigits.removeLast() }
                    } label: {
                        Image(systemName: "delete.left.fill")
                            .font(.system(size: 18))
                            .foregroundColor(.white.opacity(0.7))
                            .frame(width: 34, height: 34)
                    }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityLabel("删除")
                }
            }
            .frame(height: 36)
            if let err = model.dtmfError, !err.isEmpty {
                Text(err)
                    .font(.system(size: 12))
                    .foregroundColor(Color(red: 1.0, green: 0.82, blue: 0.35))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.top, 8)
        .padding(.horizontal, 24)
    }

    private func dtmfPad(_ call: Call) -> some View {
        VStack(spacing: 10) {
            ForEach(digits.indices, id: \.self) { row in
                HStack(spacing: 20) {
                    ForEach(digits[row].indices, id: \.self) { col in
                        dtmfKey(digits[row][col].0, digits[row][col].1, call: call)
                    }
                }
            }
        }
        .padding(.top, 2)
    }

    private func dtmfKey(_ digit: String, _ letters: String, call: Call) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            if dtmfDigits.count < 40 { dtmfDigits += digit }
            model.sendDTMF(digit, callID: call.id)
        } label: {
            VStack(spacing: 0) {
                Text(digit)
                    .font(.system(size: 25, weight: .regular))
                    .foregroundColor(.white)
                Text(letters.isEmpty ? " " : letters)
                    .font(.system(size: 8, weight: .semibold))
                    .kerning(1.2)
                    .foregroundColor(.white.opacity(0.6))
            }
            .frame(width: 58, height: 58)
            .background(Circle().fill(Color.white.opacity(0.14)))
            .contentShape(Circle())
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(call.state != "active")
        .opacity(call.state == "active" ? 1 : 0.4)
        .accessibilityLabel(Text(letters.isEmpty ? digit : "\(digit), \(letters)"))
    }

    private var collapseKeypadButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                keypadVisible = false
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "keyboard.chevron.compact.down")
                Text("收起键盘")
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundColor(.white.opacity(0.75))
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(Capsule().fill(Color.white.opacity(0.12)))
        }
        .buttonStyle(PressableButtonStyle())
    }

    // MARK: - Pieces

    private var subtitle: String {
        if let name = model.info?.name, !name.isEmpty {
            return "SIMGate · \(name)"
        }
        return "SIMGate"
    }

    private func avatar(symbol: String) -> some View {
        ZStack {
            Circle()
                .fill(LinearGradient(colors: [Color.white.opacity(0.22), Color.white.opacity(0.08)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 92, height: 92)
            Image(systemName: symbol)
                .font(.system(size: 38, weight: .medium))
                .foregroundColor(.white.opacity(0.9))
        }
    }

    private func callActionButton(symbol: String,
                                  title: String,
                                  color: Color,
                                  pulsing: Bool = false,
                                  action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                circle(symbol: symbol, color: color)
                Text(title)
                    .font(.system(size: 13))
                    .foregroundColor(.white.opacity(0.72))
            }
        }
        .buttonStyle(PressableButtonStyle())
        .scaleEffect(pulsing ? (pulse ? 1.05 : 1.0) : 1.0)
        .animation(pulsing ? .easeInOut(duration: 0.9).repeatForever(autoreverses: true) : nil, value: pulse)
    }

    private func circle(symbol: String, color: Color, size: CGFloat = 78) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 30, weight: .semibold))
            .foregroundColor(.white)
            .frame(width: size, height: size)
            .background(Circle().fill(color))
    }

    private func stateTitle(_ call: Call) -> String {
        switch call.state {
        case "active": return "通话中"
        case "dialing": return "正在呼叫…"
        case "alerting": return "对方响铃中…"
        case "ringing": return call.dir == "in" ? "来电" : "正在呼叫…"
        case "held": return "保持中"
        case "ended": return "通话结束"
        default: return call.state
        }
    }

    private func timerText(_ call: Call, now: Date) -> String {
        guard let start = model.connectedDate(for: call.id) else { return "00:00" }
        return DateFmt.clock(Int(max(0, now.timeIntervalSince(start))))
    }

    private func audioIssueText(_ call: Call) -> String? {
        if model.info?.audio == false {
            return "设备没有可用的通话音频"
        }
        // Transient connection attempts while ringing (device answers 501
        // until the voice scene is tappable) are not user-facing errors.
        if call.state == "active", let err = model.callAudio.errorText, !err.isEmpty {
            return err
        }
        if let notice = model.audioNotice {
            return notice
        }
        if call.state == "active" && !model.callAudio.isStreaming {
            return "正在建立通话音频…"
        }
        if call.dir == "out", call.state == "alerting" && !model.callAudio.isStreaming {
            return "正在接通回铃音…"
        }
        return nil
    }
}
