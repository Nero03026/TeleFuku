import SwiftUI

/// Multi-tabbed remote desktop workspace window supporting multiple simultaneous isolated sessions.
public struct SessionWorkspaceView: View {
    @Bindable public var sessionManager: SessionManager
    @Environment(\.openWindow) private var openWindow

    public init(sessionManager: SessionManager) {
        self.sessionManager = sessionManager
    }

    public var body: some View {
        VStack(spacing: 0) {
            if sessionManager.sessions.isEmpty {
                ContentUnavailableView(
                    "沒有進行中的遠端工作階段",
                    systemImage: "display",
                    description: Text("請從連線書籤管理員點選任意設定檔開始連線。")
                )
            } else {
                // Multi-session Tab Bar
                if sessionManager.sessions.count > 1 {
                    tabBar
                    Divider()
                }

                // Active Session Canvas
                if let active = sessionManager.activeSession {
                    RemoteSessionView(session: active) {
                        sessionManager.closeSession(active)
                    }
                    .id(active.id)
                }
            }
        }
        .frame(minWidth: 800, minHeight: 540)
        .navigationTitle(sessionManager.activeSession?.profile.name ?? "TeleFuku 工作區")
    }

    private var tabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(sessionManager.sessions) { session in
                    let isSelected = sessionManager.activeSession?.id == session.id
                    HStack(spacing: 6) {
                        Circle()
                            .fill(dotColor(for: session.phase))
                            .frame(width: 7, height: 7)
                        Text(session.profile.name)
                            .font(.caption.weight(isSelected ? .semibold : .regular))
                            .lineLimit(1)
                        Button {
                            openWindow(id: "session", value: session.id)
                        } label: {
                            Image(systemName: "arrow.up.right.square")
                                .font(.caption2)
                        }
                        .buttonStyle(.borderless)
                        .help("在獨立視窗開啟此連線")

                        Button {
                            sessionManager.closeSession(session)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2)
                        }
                        .buttonStyle(.borderless)
                        .help("關閉並中斷此連線")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isSelected ? Color.accentColor.opacity(0.18) : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(isSelected ? Color.accentColor.opacity(0.45) : Color.clear, lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        sessionManager.activeSessionID = session.id
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func dotColor(for phase: SessionConnectionPhase) -> Color {
        switch phase {
        case .connected: return .green
        case .connecting, .authenticating, .reconnecting: return .orange
        case .failed: return .red
        case .idle, .disconnected: return .gray
        }
    }
}
