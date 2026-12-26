import SwiftUI

struct CallScreen: View {
    @EnvironmentObject var model: AppModel
    @State private var pulse = false

    var body: some View {
        ZStack {
            background
            if let call = model.focusCall {
                content(for: call)
            }
        }
        .interactiveDismissDisabled(true)
        .preferredColorScheme(.dark)
        .onAppear { pulse = true }
    }

    private var background: some View {
        LinearGradient(colors: [Color(red: 0.06, green: 0.13, blue: 0.22),
                                Color(red: 0.02, green: 0.03, blue: 0.06)],
                       startPoint: .top, endPoint: .bottom)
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

    // MARK: - Incoming call

    private func incomingView(_ call: Call) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: 40)
            Text("来电")
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(.white.opacity(0.7))
            Text(call.number)
                .font(.system(size: 36, weight: .semibold))
                .foregroundColor(.white)
                .minimumScaleFactor(0.5)
                .lineLimit(1)
                .padding(.top, 8)
                .padding(.horizontal, 24)
            Text(subtitle)
                .font(.system(size: 15))
                .foregroundColor(.white.opacity(0.6))
                .padding(.top, 6)
            Spacer()
            HStack(spacing: 92) {
                Button {
                    model.decline(call.id)
                } label: {
                    VStack(spacing: 8) {
                        circle(symbol: "phone.down.fill", color: Color.red)
                        Text("拒绝")
                            .font(.system(size: 13))
                            .foregroundColor(.white.opacity(0.7))
                    }
                }
                .buttonStyle(.plain)

                Button {
                    model.answer(call.id)
                } label: {
                    VStack(spacing: 8) {
                        circle(symbol: "phone.fill", color: Color.green)
                        Text("接听")
                            .font(.system(size: 13))
                            .foregroundColor(.white.opacity(0.7))
                    }
                }
                .buttonStyle(.plain)
                .scaleEffect(pulse ? 1.05 : 1.0)
                .animation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: pulse)
            }
            .padding(.bottom, 56)
        }
    }

    // MARK: - Active / dialing call

    private func activeView(_ call: Call) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: 40)
            Text(call.number)
                .font(.system(size: 36, weight: .semibold))
                .foregroundColor(.white)
                .minimumScaleFactor(0.5)
                .lineLimit(1)
                .padding(.horizontal, 24)

            TimelineView(.periodic(from: .now, by: 1)) { context in
                VStack(spacing: 6) {
                    Text(stateTitle(call))
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(.white.opacity(0.8))
                    if call.state == "active" {
                        Text(timerText(call, now: context.date))
                            .font(.system(size: 15, weight: .medium, design: .monospaced))
                            .foregroundColor(.white.opacity(0.7))
                    }
                }
                .padding(.top, 10)
            }

            if let issue = audioIssueText(call) {
                Text(issue)
                    .font(.system(size: 13))
                    .foregroundColor(Color(red: 1.0, green: 0.82, blue: 0.35))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                    .padding(.top, 14)
            }

            Spacer()

            HStack(spacing: 48) {
                controlButton(icon: model.callAudio.isMuted ? "mic.slash.fill" : "mic.fill",
                              title: "静音",
                              active: model.callAudio.isMuted) {
                    model.toggleMute()
                }
                controlButton(icon: model.callAudio.speakerOn ? "speaker.wave.2.fill" : "speaker.wave.2",
                              title: "扬声器",
                              active: model.callAudio.speakerOn) {
                    model.toggleSpeaker()
                }
            }

            Button {
                model.hangup(call.id)
            } label: {
                circle(symbol: "phone.down.fill", color: Color.red, size: 72)
            }
            .buttonStyle(.plain)
            .padding(.top, 30)
            .padding(.bottom, 46)
            .accessibilityLabel("挂断")
        }
        .padding(.horizontal, 24)
    }

    // MARK: - Pieces

    private var subtitle: String {
        if let name = model.info?.name, !name.isEmpty {
            return "SIMGate · \(name)"
        }
        return "SIMGate"
    }

    private func circle(symbol: String, color: Color, size: CGFloat = 78) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 30, weight: .semibold))
            .foregroundColor(.white)
            .frame(width: size, height: size)
            .background(Circle().fill(color))
    }

    private func controlButton(icon: String, title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundColor(active ? Color.black : Color.white)
                    .frame(width: 68, height: 68)
                    .background(Circle().fill(active ? Color.white : Color.white.opacity(0.16)))
                Text(title)
                    .font(.system(size: 13))
                    .foregroundColor(.white.opacity(0.8))
            }
        }
        .buttonStyle(.plain)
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
        if let err = model.callAudio.errorText, !err.isEmpty {
            return err
        }
        if let notice = model.audioNotice {
            return notice
        }
        if call.state == "active" && !model.callAudio.isStreaming {
            return "正在建立通话音频…"
        }
        return nil
    }
}
