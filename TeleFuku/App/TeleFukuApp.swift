import SwiftUI

@main
struct TeleFukuApp: App {
    @State private var appState = AppState()

    var body: some Scene {
        // Primary Connection Manager Window
        WindowGroup("TeleFuku 連線管理員", id: "main") {
            MainWindowView(appState: appState)
        }
        .defaultSize(width: 980, height: 640)
        .commands {
            CommandMenu("工作階段") {
                Button("發送 Ctrl + Alt + Del") {
                    appState.sessionManager.activeSession?.sendSpecialAction(.ctrlAltDel)
                }
                .disabled(appState.sessionManager.activeSession == nil)

                Button("發送 Win 開始鍵") {
                    appState.sessionManager.activeSession?.sendSpecialAction(.winKey)
                }
                .disabled(appState.sessionManager.activeSession == nil)

                Button("發送 Alt + F4") {
                    appState.sessionManager.activeSession?.sendSpecialAction(.altF4)
                }
                .disabled(appState.sessionManager.activeSession == nil)

                Button("發送 PrtScn 截圖鍵") {
                    appState.sessionManager.activeSession?.sendSpecialAction(.printScreen)
                }
                .disabled(appState.sessionManager.activeSession == nil)

                Divider()

                Button("中斷所有連線") {
                    appState.sessionManager.closeAllSessions()
                }
                .disabled(appState.sessionManager.sessions.isEmpty)
            }
        }

        // Multi-Tab Remote Desktop Workspace Window
        WindowGroup("遠端桌面工作區", id: "workspace") {
            SessionWorkspaceView(sessionManager: appState.sessionManager)
        }
        .defaultSize(width: 1280, height: 800)

        // Independent Dedicated Session Window (Multi-Window Support)
        WindowGroup("遠端桌面", id: "session", for: UUID.self) { $sessionID in
            if let id = sessionID, let session = appState.sessionManager.session(id: id) {
                RemoteSessionView(session: session) {
                    appState.sessionManager.closeSession(session)
                }
                .navigationTitle("\(session.profile.name) — \(session.profile.displayAddress)")
            } else {
                ContentUnavailableView(
                    "工作階段已結束",
                    systemImage: "bolt.slash",
                    description: Text("此遠端桌面工作階段已關閉。")
                )
            }
        }
        .defaultSize(width: 1280, height: 800)

        // macOS Preferences Window (⌘,)
        Settings {
            PreferencesView(trustedCertStore: appState.trustedCertStore)
        }
    }
}
