import SwiftUI

/// Multi-tabbed remote desktop workspace window supporting multiple simultaneous isolated sessions.
public struct SessionWorkspaceView: View {
    public let sessionManager: SessionManager
    @Environment(\.openWindow) private var openWindow

    public init(sessionManager: SessionManager) { self.sessionManager = sessionManager }

    public var body: some View {
        let hosted = sessionManager.workspaceSessions
        let active = sessionManager.activeWorkspaceSession

        VStack(spacing: 0) {
            if hosted.isEmpty {
                ContentUnavailableView(
                    "沒有進行中的遠端工作階段",
                    systemImage: "display",
                    description: Text("請從連線書籤管理員點選任意設定檔開始連線。")
                )
            } else {
                if hosted.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(hosted) { session in
                                SessionTabPillView(
                                    session: session,
                                    isSelected: active?.id == session.id,
                                    onSelect: { sessionManager.activeSessionID = session.id },
                                    onPopOut: {
                                        // Detach from workspace BEFORE opening dedicated window to prevent dual-canvas collision
                                        sessionManager.detachSession(session)
                                        openWindow(id: "session", value: session.id)
                                    },
                                    onClose: { sessionManager.closeSession(session) }
                                )
                            }
                        }
                        .padding(.horizontal, 8).padding(.vertical, 5)
                    }
                    .background(Color(nsColor: .windowBackgroundColor))
                    Divider()
                }

                if let active {
                    RemoteSessionView(session: active) {
                        sessionManager.closeSession(active)
                    }
                    .id(active.id)
                }
            }
        }
        .frame(minWidth: 800, minHeight: 540)
        .navigationTitle(active?.profile.name ?? "TeleFuku 工作區")
    }
}

/// Isolated tab pill so background `.reconnecting` countdown ticks never redraw the active RemoteSessionView.
private struct SessionTabPillView: View {
    let session: RDPSession
    let isSelected: Bool
    let onSelect: () -> Void
    let onPopOut: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(session.phase.statusColor).frame(width: 7, height: 7)
            Text(session.profile.name).font(.caption.weight(isSelected ? .semibold : .regular)).lineLimit(1)
            Button(action: onPopOut) { Image(systemName: "arrow.up.right.square").font(.caption2) }
                .buttonStyle(.borderless).help("在獨立視窗開啟此連線")
            Button(action: onClose) { Image(systemName: "xmark").font(.caption2) }
                .buttonStyle(.borderless).help("關閉並中斷此連線")
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(isSelected ? Color.accentColor.opacity(0.45) : Color.clear, lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
    }
}
