import SwiftUI
import UIKit

struct KeypadView: View {
    @EnvironmentObject var model: AppModel
    @State private var number = ""

    private let keys: [[(String, String)]] = [
        [("1", ""), ("2", "ABC"), ("3", "DEF")],
        [("4", "GHI"), ("5", "JKL"), ("6", "MNO")],
        [("7", "PQRS"), ("8", "TUV"), ("9", "WXYZ")],
        [("*", ""), ("0", "+"), ("#", "")],
    ]

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                if geo.size.width > geo.size.height {
                    landscapeLayout(geo.size)
                } else {
                    portraitLayout(geo.size)
                }
            }
            .navigationTitle("拨号键盘")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        pasteNumber()
                    } label: {
                        Label("粘贴", systemImage: "doc.on.clipboard")
                    }
                    .accessibilityLabel("粘贴剪贴板号码")
                }
            }
        }
    }

    // MARK: - Layouts

    /// Portrait (and unfolded-portrait): keys size themselves from the
    /// available height so the call button always stays on screen
    /// (iPhone Duo outer display ~466x678 pt is shorter than classic phones).
    private func portraitLayout(_ size: CGSize) -> some View {
        let compact = size.height < 560
        let spacing: CGFloat = compact ? 10 : 14
        let columnSpacing: CGFloat = compact ? 16 : 24
        let displayHeight: CGFloat = compact ? 46 : 56
        let callSize: CGFloat = compact ? 60 : 74
        let gapKeys: CGFloat = compact ? 6 : 10
        let gapCall: CGFloat = compact ? 12 : 20
        let fixed = 24 + displayHeight + gapKeys + gapCall + callSize + spacing * 3
        let byHeight = (size.height - fixed) / 4
        let byWidth = (min(size.width, 420) - 48 - columnSpacing * 2) / 3
        let keySize = max(44, min(72, min(byHeight, byWidth)))

        return VStack(spacing: 0) {
            badge
            Spacer(minLength: 4)
            numberDisplay(height: displayHeight)
            keypadGrid(spacing: spacing, columnSpacing: columnSpacing, keySize: keySize)
                .padding(.top, gapKeys)
            callButton(size: callSize)
                .padding(.top, gapCall)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 24)
        .frame(width: size.width, height: size.height)
    }

    /// Landscape / tent / unfolded-wide: keypad column on the left, call
    /// button beside it, so a short height never clips the bottom row.
    private func landscapeLayout(_ size: CGSize) -> some View {
        let spacing: CGFloat = 10
        let displayHeight: CGFloat = 44
        let byHeight = (size.height - 24 - displayHeight - spacing * 3 - 8) / 4
        let keySize = max(40, min(58, byHeight))
        let callSize: CGFloat = 64

        return HStack(alignment: .center, spacing: 28) {
            VStack(spacing: 0) {
                badge
                numberDisplay(height: displayHeight)
                keypadGrid(spacing: spacing, columnSpacing: 18, keySize: keySize)
                    .padding(.top, 6)
            }
            callButton(size: callSize)
        }
        .frame(width: size.width, height: size.height)
    }

    @ViewBuilder
    private var badge: some View {
        if let modem = model.status?.modem {
            ServiceBadge(modem: modem,
                         battery: model.status?.battery,
                         color: Color(uiColor: .secondaryLabel))
                .frame(height: 20)
                .padding(.top, 2)
        }
    }

    private func numberDisplay(height: CGFloat) -> some View {
        ZStack(alignment: .trailing) {
            Text(number.isEmpty ? " " : number)
                .font(.system(size: height < 50 ? 32 : 38, weight: .regular))
                .minimumScaleFactor(0.35)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 56)
            if !number.isEmpty {
                Button {
                    if !number.isEmpty { number.removeLast() }
                } label: {
                    Image(systemName: "delete.left.fill")
                        .font(.system(size: 22))
                        .foregroundColor(.secondary)
                        .frame(width: 44, height: 44)
                }
                .padding(.trailing, 14)
                .accessibilityLabel("删除")
            }
        }
        .frame(height: height)
        .contextMenu {
            Button {
                pasteNumber()
            } label: {
                Label("粘贴号码", systemImage: "doc.on.clipboard")
            }
        }
    }

    private func keypadGrid(spacing: CGFloat, columnSpacing: CGFloat, keySize: CGFloat) -> some View {
        VStack(spacing: spacing) {
            ForEach(keys.indices, id: \.self) { row in
                HStack(spacing: columnSpacing) {
                    ForEach(keys[row].indices, id: \.self) { col in
                        keyButton(keys[row][col].0, keys[row][col].1, size: keySize)
                    }
                }
            }
        }
    }

    private func callButton(size: CGFloat) -> some View {
        Button(action: call) {
            Image(systemName: "phone.fill")
                .font(.system(size: size * 0.4, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: size, height: size)
                .background(Circle().fill(Color.green.opacity(number.isEmpty ? 0.45 : 1)))
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(number.isEmpty || coolingDown)
        .accessibilityLabel("拨打")
    }

    /// Insert the clipboard text as dialable digits (also reachable by
    /// long-pressing the number display). Reading the pasteboard on an
    /// explicit user action keeps the iOS paste prompt a one-tap confirm.
    private func pasteNumber() {
        guard let raw = UIPasteboard.general.string, !raw.isEmpty else { return }
        let cleaned = AppModel.normalizedDialNumber(raw)
        guard !cleaned.isEmpty else { return }
        let combined = number.isEmpty ? cleaned : number + cleaned
        number = String(combined.prefix(32))
    }

    private func keyButton(_ digit: String, _ letters: String, size: CGFloat) -> some View {
        Button {
            if number.count < 32 { number += digit }
        } label: {
            VStack(spacing: 1) {
                Text(digit)
                    .font(.system(size: max(20, size * 0.44), weight: .regular))
                    .foregroundColor(.primary)
                if !letters.isEmpty {
                    Text(letters)
                        .font(.system(size: max(8, size * 0.14), weight: .semibold))
                        .kerning(1.5)
                        .foregroundColor(.secondary)
                }
            }
            .frame(width: size, height: size)
            .background(Circle().fill(Color(uiColor: .secondarySystemFill)))
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel(Text(letters.isEmpty ? digit : "\(digit), \(letters)"))
    }

    /// True right after the call screen closed: the call button sits where
    /// the red hang-up button was, so a second "did it hang up?" tap must
    /// not redial (see AppModel.lastCallScreenClosedAt).
    private var coolingDown: Bool {
        guard let t = model.lastCallScreenClosedAt else { return false }
        return Date().timeIntervalSince(t) < 1.0
    }

    private func call() {
        guard !coolingDown else { return }
        let num = number.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !num.isEmpty else { return }
        number = ""
        model.dial(num)
    }
}
