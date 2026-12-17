import SwiftUI

/// Shared password input with plaintext visibility toggle (eliminates 3x duplication across Views).
public struct RevealablePasswordField: View {
    let title: String
    @Binding var text: String
    var prompt: String? = nil
    @State private var showPlaintext = false

    public var body: some View {
        HStack {
            if showPlaintext {
                TextField(title, text: $text, prompt: prompt.map { Text($0) })
            } else {
                SecureField(title, text: $text, prompt: prompt.map { Text($0) })
            }
            Button { showPlaintext.toggle() } label: {
                Image(systemName: showPlaintext ? "eye.slash" : "eye")
            }
            .buttonStyle(.borderless)
            .help(showPlaintext ? "隱藏密碼" : "顯示明文密碼")
        }
    }
}

/// Consolidated action callbacks for profile cards and rows.
public struct ProfileActions {
    public let onConnect: () -> Void
    public let onConnectInNewWindow: () -> Void
    public let onEdit: () -> Void
    public let onDuplicate: () -> Void
    public let onExportRDP: () -> Void
    public let onExportJSON: () -> Void
    public let onDelete: () -> Void
}

private extension View {
    func profileContextMenu(_ actions: ProfileActions) -> some View {
        contextMenu {
            Button("連線（分頁工作區）", systemImage: "play.fill", action: actions.onConnect)
            Button("在獨立視窗中連線", systemImage: "macwindow.badge.plus", action: actions.onConnectInNewWindow)
            Divider()
            Button("編輯設定檔...", systemImage: "pencil", action: actions.onEdit)
            Button("複製設定檔", systemImage: "plus.square.on.square", action: actions.onDuplicate)
            Divider()
            Menu("匯出設定檔（不含密碼）") {
                Button("匯出為 .rdp 檔...", action: actions.onExportRDP)
                Button("匯出為 .json 檔...", action: actions.onExportJSON)
            }
            Divider()
            Button("刪除", systemImage: "trash", role: .destructive, action: actions.onDelete)
        }
    }
}

public struct ProfileCardView: View {
    public let profile: ConnectionProfile
    public let actions: ProfileActions
    @State private var isHovering = false

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(LinearGradient(colors: [Color.accentColor.opacity(0.22), Color.blue.opacity(0.08)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(height: 82)
                    .overlay {
                        VStack(spacing: 4) {
                            Image(systemName: profile.display.mode.systemImage)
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
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(6)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(profile.name).font(.headline).lineLimit(1)
                Text(profile.displayAddress.isEmpty ? "未設定主機" : profile.displayAddress)
                    .font(.subheadline.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                if !profile.connection.username.isEmpty {
                    Label(profile.connection.username, systemImage: "person")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }

            HStack(spacing: 6) {
                let badges: [(Bool, String, String)] = [
                    (profile.experience.enableHardwareDecoding, "cpu", "H.264 硬體加速"),
                    (profile.audio.outputMode == .local, "speaker.wave.2", "本機播放音訊"),
                    (profile.audio.enableMicrophone, "mic", "麥克風重新導向"),
                    (profile.resources.enableClipboard, "doc.on.clipboard", "剪貼簿雙向同步"),
                    (!profile.resources.sharedFolders.isEmpty, "folder", "共享 \(profile.resources.sharedFolders.count) 個資料夾")
                ]
                ForEach(badges.filter(\.0), id: \.1) { _, icon, tip in
                    Image(systemName: icon).font(.caption).foregroundStyle(.secondary).help(tip)
                }
                Spacer()
                Button("連線", action: actions.onConnect)
                    .buttonStyle(.borderedProminent).controlSize(.small)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(isHovering ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.08), lineWidth: 1))
        .shadow(color: .black.opacity(isHovering ? 0.12 : 0.04), radius: isHovering ? 8 : 3, y: 2)
        .onHover { isHovering = $0 }
        .onTapGesture(count: 2, perform: actions.onConnect)
        .profileContextMenu(actions)
    }
}

public struct ProfileRowView: View {
    public let profile: ConnectionProfile
    public let actions: ProfileActions

    public var body: some View {
        HStack(spacing: 12) {
            Image(systemName: profile.display.mode.systemImage)
                .font(.title2).foregroundStyle(Color.accentColor).frame(width: 34)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(profile.name).font(.headline)
                    if !profile.group.isEmpty {
                        Text(profile.group).font(.caption2)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                    }
                }
                HStack(spacing: 10) {
                    Text(profile.displayAddress.isEmpty ? "未設定主機" : profile.displayAddress)
                        .font(.subheadline.monospaced()).foregroundStyle(.secondary)
                    if !profile.connection.username.isEmpty {
                        Text("· \(profile.connection.username)").font(.subheadline).foregroundStyle(.secondary)
                    }
                    Text("· \(profile.display.width)×\(profile.display.height) (\(profile.display.colorDepth.rawValue)-bit)")
                        .font(.caption).foregroundStyle(.tertiary)
                }
            }

            Spacer()

            HStack(spacing: 6) {
                Button("編輯", action: actions.onEdit).buttonStyle(.bordered).controlSize(.small)
                Button("連線", action: actions.onConnect).buttonStyle(.borderedProminent).controlSize(.small)
            }
        }
        .padding(.vertical, 6).padding(.horizontal, 8)
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: actions.onConnect)
        .profileContextMenu(actions)
    }
}
