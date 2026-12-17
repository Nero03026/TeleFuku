import SwiftUI

@main
struct TeleFukuApp: App {
    @State private var appState = AppState()

    var body: some Scene {
        WindowGroup("TeleFuku 連線管理員", id: "main") {
            MainWindowView(appState: appState)
        }
        .defaultSize(width: 980, height: 640)
        .commands {
            CommandMenu("工作階段") {
                let connected = appState.sessionManager.activeSession?.phase == .connected
                ForEach(SpecialShortcutAction.allCases) { action in
                    Button(action.menuTitle) {
                        appState.sessionManager.activeSession?.sendSpecialAction(action)
                    }
                    .disabled(!connected)
                }

                Divider()

                Button("中斷所有連線") {
                    appState.sessionManager.closeAllSessions()
                }
                .disabled(appState.sessionManager.sessions.isEmpty)
            }
        }

        // Single-instance Multi-Tab Remote Desktop Workspace Window (prevents duplicate canvas collisions)
        Window("遠端桌面工作區", id: "workspace") {
            SessionWorkspaceView(sessionManager: appState.sessionManager)
        }
        .defaultSize(width: 1280, height: 800)

        // Independent Dedicated Session Window (Multi-Window Support)
        WindowGroup("遠端桌面", id: "session", for: UUID.self) { $sessionID in
            DedicatedSessionWindowHost(sessionID: sessionID, sessionManager: appState.sessionManager)
        }
        .defaultSize(width: 1280, height: 800)

        Settings {
            PreferencesView(trustedCertStore: appState.trustedCertStore)
        }
    }
}

private struct DedicatedSessionWindowHost: View {
    let sessionID: UUID?
    let sessionManager: SessionManager
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        if let id = sessionID, let session = sessionManager.session(id: id) {
            RemoteSessionView(session: session) {
                sessionManager.closeSession(session)
                dismissWindow(id: "session", value: id)
            }
            .navigationTitle("\(session.profile.name) — \(session.profile.displayAddress)")
            .onDisappear {
                // Ensure closing via red traffic-light / ⌘W cleans up FreeRDP threads, bookmarks, and RAM password
                if sessionManager.session(id: id) != nil {
                    sessionManager.closeSession(session)
                }
            }
        } else {
            ContentUnavailableView(
                "工作階段已結束",
                systemImage: "bolt.slash",
                description: Text("此遠端桌面工作階段已關閉。")
            )
        }
    }
}
