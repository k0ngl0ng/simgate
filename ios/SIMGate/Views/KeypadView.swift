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
            VStack(spacing: 0) {
                if let modem = model.status?.modem {
                    ServiceBadge(modem: modem, color: Color(uiColor: .secondaryLabel))
                        .padding(.top, 4)
                }
                Spacer(minLength: 8)

                ZStack(alignment: .trailing) {
                    Text(number.isEmpty ? " " : number)
                        .font(.system(size: 38, weight: .regular))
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
                .frame(height: 56)
                .contextMenu {
                    Button {
                        pasteNumber()
                    } label: {
                        Label("粘贴号码", systemImage: "doc.on.clipboard")
                    }
                }

                VStack(spacing: 14) {
                    ForEach(keys.indices, id: \.self) { row in
                        HStack(spacing: 24) {
                            ForEach(keys[row].indices, id: \.self) { col in
                                keyButton(keys[row][col].0, keys[row][col].1)
                            }
                        }
                    }
                }
                .padding(.top, 10)

                Button(action: call) {
                    Image(systemName: "phone.fill")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 74, height: 74)
                        .background(Circle().fill(Color.green.opacity(number.isEmpty ? 0.45 : 1)))
                }
                .disabled(number.isEmpty)
                .padding(.top, 20)
                .padding(.bottom, 12)
                .accessibilityLabel("拨打")
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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

    private func keyButton(_ digit: String, _ letters: String) -> some View {
        Button {
            if number.count < 32 { number += digit }
        } label: {
            VStack(spacing: 1) {
                Text(digit)
                    .font(.system(size: 32, weight: .regular))
                    .foregroundColor(.primary)
                if !letters.isEmpty {
                    Text(letters)
                        .font(.system(size: 10, weight: .semibold))
                        .kerning(1.5)
                        .foregroundColor(.secondary)
                }
            }
            .frame(width: 72, height: 72)
            .background(Circle().fill(Color(uiColor: .secondarySystemFill)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(letters.isEmpty ? digit : "\(digit), \(letters)"))
    }

    private func call() {
        let num = number.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !num.isEmpty else { return }
        number = ""
        model.dial(num)
    }
}
