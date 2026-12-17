import SwiftUI

public struct ProfileCardView: View {
    public let profile: ConnectionProfile
    public let onConnect: () -> Void
    public let onConnectInNewWindow: () -> Void
    public let onEdit: () -> Void
    public let onDuplicate: () -> Void
    public let onExportRDP: () -> Void
    public let onExportJSON: () -> Void
    public let onDelete: () -> Void

    @State private var isHovering = false

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Preview header banner
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.accentColor.opacity(0.22), Color.blue.opacity(0.08)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(height: 82)
                    .overlay {
                        VStack(spacing: 4) {
                            Image(systemName: iconName)
                                .font(.system(size: 28, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                            Text("\(profile.display.width)×\(profile.display.height) · \(profile.display.colorDepth.rawValue)-bit")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                if !profile.group.isEmpty {
                    Text(profile.group)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(6)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(profile.name)
                    .font(.headline)
                    .lineLimit(1)
                Text(profile.displayAddress.isEmpty ? "未設定主機" : profile.displayAddress)
                    .font(.subheadline.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !profile.connection.username.isEmpty {
                    Label(profile.connection.username, systemImage: "person")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            HStack(spacing: 6) {
                if profile.experience.enableHardwareDecoding {
                    FeatureBadge(icon: "cpu", tip: "H.264 硬體加速")
                }
                if profile.audio.outputMode == .local {
                    FeatureBadge(icon: "speaker.wave.2", tip: "本機播放音訊")
                }
                if profile.audio.enableMicrophone {
                    FeatureBadge(icon: "mic", tip: "麥克風重新導向")
                }
                if profile.resources.enableClipboard {
                    FeatureBadge(icon: "doc.on.clipboard", tip: "剪貼簿雙向同步")
                }
                if !profile.resources.sharedFolders.isEmpty {
                    FeatureBadge(icon: "folder", tip: "共享 \(profile.resources.sharedFolders.count) 個資料夾")
                }
                Spacer()
                Button("連線") {
                    onConnect()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isHovering ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.08), lineWidth: 1)
        )
        .shadow(color: .black.opacity(isHovering ? 0.12 : 0.04), radius: isHovering ? 8 : 3, y: 2)
        .onHover { isHovering = $0 }
        .onTapGesture(count: 2) { onConnect() }
        .contextMenu { contextMenuItems }
    }

    private var iconName: String {
        switch profile.display.mode {
        case .allMonitors: return "display.2"
        case .fullScreen: return "macwindow.on.rectangle"
        case .windowed: return "desktopcomputer"
        }
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        Button("連線（分頁工作區）", systemImage: "play.fill", action: onConnect)
        Button("在獨立視窗中連線", systemImage: "macwindow.badge.plus", action: onConnectInNewWindow)
        Divider()
        Button("編輯設定檔...", systemImage: "pencil", action: onEdit)
        Button("複製設定檔", systemImage: "plus.square.on.square", action: onDuplicate)
        Divider()
        Menu("匯出設定檔（不含密碼）") {
            Button("匯出為 .rdp 檔...", action: onExportRDP)
            Button("匯出為 .json 檔...", action: onExportJSON)
        }
        Divider()
        Button("刪除", systemImage: "trash", role: .destructive, action: onDelete)
    }
}

public struct ProfileRowView: View {
    public let profile: ConnectionProfile
    public let onConnect: () -> Void
    public let onConnectInNewWindow: () -> Void
    public let onEdit: () -> Void
    public let onDuplicate: () -> Void
    public let onExportRDP: () -> Void
    public let onExportJSON: () -> Void
    public let onDelete: () -> Void

    public var body: some View {
        HStack(spacing: 12) {
            Image(systemName: profile.display.mode == .allMonitors ? "display.2" : "desktopcomputer")
                .font(.title2)
                .foregroundStyle(Color.accentColor)
                .frame(width: 34)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(profile.name)
                        .font(.headline)
                    if !profile.group.isEmpty {
                        Text(profile.group)
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                    }
                }
                HStack(spacing: 10) {
                    Text(profile.displayAddress)
                        .font(.subheadline.monospaced())
                        .foregroundStyle(.secondary)
                    if !profile.connection.username.isEmpty {
                        Text("· \(profile.connection.username)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Text("· \(profile.display.width)×\(profile.display.height) (\(profile.display.colorDepth.rawValue)-bit)")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer()

            HStack(spacing: 6) {
                Button("編輯") { onEdit() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("連線") { onConnect() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onConnect() }
        .contextMenu {
            Button("連線（分頁工作區）", systemImage: "play.fill", action: onConnect)
            Button("在獨立視窗中連線", systemImage: "macwindow.badge.plus", action: onConnectInNewWindow)
            Divider()
            Button("編輯設定檔...", systemImage: "pencil", action: onEdit)
            Button("複製設定檔", systemImage: "plus.square.on.square", action: onDuplicate)
            Divider()
            Menu("匯出設定檔（不含密碼）") {
                Button("匯出為 .rdp 檔...", action: onExportRDP)
                Button("匯出為 .json 檔...", action: onExportJSON)
            }
            Divider()
            Button("刪除", systemImage: "trash", role: .destructive, action: onDelete)
        }
    }
}

private struct FeatureBadge: View {
    let icon: String
    let tip: String

    var body: some View {
        Image(systemName: icon)
            .font(.caption)
            .foregroundStyle(.secondary)
            .help(tip)
    }
}
