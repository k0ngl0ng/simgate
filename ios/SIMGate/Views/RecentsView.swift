import SwiftUI

struct RecentsView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var visible = false

    var body: some View {
        NavigationStack {
            ZStack {
                if model.history.isEmpty {
                    VStack(spacing: 12) {
                        EmptyHint(icon: "phone",
                                  title: "暂无通话记录",
                                  subtitle: "在「拨号键盘」拨打号码，或等待来电")
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(model.history) { entry in
                            Button {
                                model.dial(entry.number)
                            } label: {
                                HistoryRow(entry: entry, contactName: model.contactName(for: entry.number))
                            }
                            .buttonStyle(.plain)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    model.deleteHistory(entry.id)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                    .readableColumn(640)
                }
            }
            .overlay(alignment: .top) {
                if model.connection != .online {
                    OfflineBanner(state: model.connection)
                        .padding(.top, 6)
                }
            }
            .navigationTitle("最近通话")
        }
        .onAppear {
            visible = true
            if scenePhase == .active, model.selectedTab == .recents, !model.callScreenPresented {
                model.markMissedCallsSeen()
            }
        }
        .onDisappear { visible = false }
        .onChange(of: scenePhase) { phase in
            if phase == .active, visible, model.selectedTab == .recents, !model.callScreenPresented {
                model.markMissedCallsSeen()
            }
        }
        .onChange(of: model.selectedTab) { tab in
            if tab == .recents, scenePhase == .active, !model.callScreenPresented {
                model.markMissedCallsSeen()
            }
        }
        // A missed call while Recents is actually on screen is seen already.
        .onChange(of: model.unseenMissedCount) { count in
            guard count > 0, visible, scenePhase == .active,
                  model.selectedTab == .recents, !model.callScreenPresented else { return }
            DispatchQueue.main.async {
                model.markMissedCallsSeen()
            }
        }
    }
}

struct HistoryRow: View {
    let entry: HistoryEntry
    var contactName: String? = nil

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: iconName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(iconColor)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text(titleText)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(entry.outcome == "missed" ? Color.red : Color.primary)
                    .lineLimit(1)
                Text(detail)
                    .font(.system(size: 14))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(Color(uiColor: .tertiaryLabel))
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private var iconName: String {
        switch entry.outcome {
        case "missed", "declined":
            return "phone.down.fill"
        default:
            return entry.dir == "out" ? "phone.arrow.up.right" : "phone.arrow.down.left"
        }
    }

    private var iconColor: Color {
        if entry.outcome == "missed" || entry.outcome == "declined" { return .red }
        return .secondary
    }

    private var titleText: String {
        if let name = contactName, !name.isEmpty { return name }
        return entry.number.isEmpty ? "未知号码" : entry.number
    }

    private var detail: String {
        var parts: [String] = []
        switch entry.outcome {
        case "missed":
            parts.append("未接来电")
        case "declined":
            parts.append("已拒接")
        case "in":
            parts.append(entry.duration > 0 ? "已接听 \(DateFmt.clock(entry.duration))" : "已接听")
        case "out":
            parts.append(entry.duration > 0 ? "已拨出 \(DateFmt.clock(entry.duration))" : "未接通")
        default:
            break
        }
        parts.append(DateFmt.timeRecents(entry.date))
        if contactName != nil, !entry.number.isEmpty {
            parts.append(entry.number)
        }
        return parts.joined(separator: " · ")
    }
}
