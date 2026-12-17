import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Main Connection Bookmark Manager featuring Sidebar Groups, Grid/List toggle,
/// live search, Quick Connect, and .rdp/.json import & export.
public struct MainWindowView: View {
    public let appState: AppState
    @Environment(\.openWindow) private var openWindow

    public enum ViewMode { case grid, list }
    private enum SidebarSelection: Hashable { case all, group(String) }
    private enum ActiveSheet: Identifiable {
        case edit(ConnectionProfile, isNew: Bool)
        case quickConnect
        var id: String {
            switch self {
            case let .edit(p, isNew): return "\(isNew ? "new" : "edit")-\(p.id)"
            case .quickConnect: return "quickConnect"
            }
        }
    }

    private static let rdpUTType = UTType(filenameExtension: "rdp") ?? .plainText

    @State private var sidebarSelection: SidebarSelection? = .all
    @State private var viewMode: ViewMode = .grid
    @State private var searchText: String = ""
    @State private var activeSheet: ActiveSheet?
    @State private var alertMessage: String?

    private var selectedGroup: String? {
        if case let .group(name) = sidebarSelection { return name }
        return nil
    }

    public init(appState: AppState) { self.appState = appState }

    public var body: some View {
        let summary = appState.profileStore.groupSummary()
        let profiles = appState.profileStore.filteredProfiles(group: selectedGroup, searchText: searchText)

        NavigationSplitView {
            sidebar(groups: summary.groups, counts: summary.counts)
        } detail: {
            detailContent(profiles: profiles)
        }
        .searchable(text: $searchText, placement: .toolbar, prompt: "搜尋名稱、IP、帳號或群組...")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { activeSheet = .quickConnect } label: { Label("快速連線", systemImage: "bolt.fill") }
                    .keyboardShortcut("k", modifiers: .command)
                    .help("快速連線至遠端 Windows 主機 (⌘K)")

                Button { activeSheet = .edit(ConnectionProfile(), isNew: true) } label: { Label("新增連線", systemImage: "plus") }
                    .keyboardShortcut("n", modifiers: .command)
                    .help("新增遠端連線設定檔 (⌘N)")

                Button(action: importProfileFromDisk) { Label("匯入", systemImage: "square.and.arrow.down") }
                    .help("匯入 .rdp 或 .json 設定檔")

                Picker("檢視模式", selection: $viewMode) {
                    Image(systemName: "square.grid.2x2").tag(ViewMode.grid)
                    Image(systemName: "list.bullet").tag(ViewMode.list)
                }
                .pickerStyle(.segmented)
                .help("切換網格 / 清單檢視模式")

                if !appState.sessionManager.workspaceSessions.isEmpty {
                    Button { openWindow(id: "workspace") } label: {
                        Label("工作區 (\(appState.sessionManager.workspaceSessions.count))", systemImage: "macwindow.on.rectangle")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case let .edit(profile, isNew):
                ProfileEditorView(
                    profile: profile,
                    initialPassword: isNew ? "" : appState.profileStore.password(for: profile),
                    isNew: isNew,
                    existingGroups: summary.groups
                ) { updated, password in
                    appState.profileStore.upsert(updated, password: password)
                }
            case .quickConnect:
                QuickConnectSheet { profile, password, saveAsBookmark in
                    if saveAsBookmark { appState.profileStore.upsert(profile, password: password) }
                    connect(profile: profile, explicitPassword: password.isEmpty ? nil : password, inNewWindow: false)
                }
            }
        }
        .onChange(of: summary.groups) { _, newGroups in
            if case let .group(g) = sidebarSelection, !newGroups.contains(g) {
                sidebarSelection = .all
            }
        }
        .onChange(of: appState.profileStore.lastError) { _, err in
            if let err {
                alertMessage = err
                appState.profileStore.lastError = nil
            }
        }
        .alert("TeleFuku 提示", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
            Button("確定", role: .cancel) { alertMessage = nil }
        } message: {
            Text(alertMessage ?? "")
        }
        .frame(minWidth: 820, minHeight: 520)
    }

    // MARK: - Sidebar

    private func sidebar(groups: [String], counts: [String: Int]) -> some View {
        List(selection: $sidebarSelection) {
            Section("書籤總覽") {
                Label("全部連線", systemImage: "desktopcomputer")
                    .badge(appState.profileStore.profiles.count)
                    .tag(SidebarSelection.all)
            }

            if !groups.isEmpty {
                Section("群組分類") {
                    ForEach(groups, id: \.self) { group in
                        Label(group, systemImage: "folder")
                            .badge(counts[group] ?? 0)
                            .tag(SidebarSelection.group(group))
                    }
                }
            }

            if !appState.sessionManager.sessions.isEmpty {
                Section("進行中工作階段") {
                    ForEach(appState.sessionManager.sessions) { session in
                        SidebarSessionRow(session: session) {
                            if appState.sessionManager.detachedSessionIDs.contains(session.id) {
                                openWindow(id: "session", value: session.id)
                            } else {
                                appState.sessionManager.activeSessionID = session.id
                                openWindow(id: "workspace")
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 280)
    }

    // MARK: - Detail Content

    @ViewBuilder
    private func detailContent(profiles: [ConnectionProfile]) -> some View {
        if profiles.isEmpty {
            VStack(spacing: 14) {
                ContentUnavailableView(
                    searchText.isEmpty ? "尚無已儲存的遠端連線" : "找不到符合「\(searchText)」的連線",
                    systemImage: "desktopcomputer.and.arrow.down",
                    description: Text(searchText.isEmpty
                        ? "點擊上方「新增連線」建立書籤，使用「快速連線 (⌘K)」立即連線，或匯入現有的 .rdp / .json 設定檔。"
                        : "請嘗試其他關鍵字或切換群組分類。")
                )
                if searchText.isEmpty {
                    HStack(spacing: 12) {
                        Button("新增連線設定檔", systemImage: "plus") { activeSheet = .edit(ConnectionProfile(), isNew: true) }
                            .buttonStyle(.borderedProminent)
                        Button("快速連線", systemImage: "bolt.fill") { activeSheet = .quickConnect }
                            .buttonStyle(.bordered)
                    }
                }
            }
        } else if viewMode == .grid {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 255, maximum: 320), spacing: 16)], spacing: 16) {
                    ForEach(profiles) { profile in
                        ProfileCardView(profile: profile, actions: actions(for: profile))
                    }
                }
                .padding(20)
            }
        } else {
            List(profiles) { profile in
                ProfileRowView(profile: profile, actions: actions(for: profile))
            }
            .listStyle(.inset)
        }
    }

    private func actions(for profile: ConnectionProfile) -> ProfileActions {
        ProfileActions(
            onConnect: { connect(profile: profile, inNewWindow: false) },
            onConnectInNewWindow: { connect(profile: profile, inNewWindow: true) },
            onEdit: { activeSheet = .edit(profile, isNew: false) },
            onDuplicate: { _ = appState.profileStore.duplicate(profile) },
            onExportRDP: { exportProfile(profile, format: "rdp") },
            onExportJSON: { exportProfile(profile, format: "json") },
            onDelete: { appState.profileStore.delete(profile) }
        )
    }

    private func connect(profile: ConnectionProfile, explicitPassword: String? = nil, inNewWindow: Bool) {
        let session = appState.sessionManager.openSession(for: profile, explicitPassword: explicitPassword, detached: inNewWindow)
        if inNewWindow {
            openWindow(id: "session", value: session.id)
        } else {
            openWindow(id: "workspace")
        }
    }

    private func importProfileFromDisk() {
        let panel = NSOpenPanel()
        panel.title = "匯入遠端桌面設定檔（.rdp 或 .json）"
        panel.allowedContentTypes = [Self.rdpUTType, .json]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }

        var totalImported = 0
        var errors: [String] = []
        for url in panel.urls {
            do {
                totalImported += try appState.profileStore.importProfiles(from: url).count
            } catch {
                errors.append("• \(url.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        if !errors.isEmpty {
            let prefix = totalImported > 0 ? "成功匯入 \(totalImported) 筆，部分檔案失敗：\n" : "匯入失敗：\n"
            alertMessage = prefix + errors.joined(separator: "\n")
        } else if totalImported > 0 {
            alertMessage = "已成功匯入 \(totalImported) 筆連線設定檔（基於安全規範，匯入不包含明文密碼）。"
        }
    }

    private func exportProfile(_ profile: ConnectionProfile, format: String) {
        let panel = NSSavePanel()
        panel.title = "匯出連線設定檔（不含密碼）"
        let safeName = profile.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "\(safeName).\(format)"
        panel.allowedContentTypes = [format == "json" ? .json : Self.rdpUTType]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try appState.profileStore.exportProfile(profile, to: url)
        } catch {
            alertMessage = "匯出失敗：\(error.localizedDescription)"
        }
    }
}

/// Isolated child view so 1Hz session reconnect ticks never trigger full MainWindowView redraws.
private struct SidebarSessionRow: View {
    let session: RDPSession
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack {
                Circle().fill(session.phase.statusColor).frame(width: 7, height: 7)
                Text(session.profile.name).lineLimit(1)
                Spacer()
            }
        }
        .buttonStyle(.plain)
    }
}

private struct QuickConnectSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var hostInput = ""
    @State private var username = ""
    @State private var password = ""
    @State private var saveAsBookmark = false
    @State private var bookmarkName = ""
    @State private var errorText: String?

    let onConnect: (ConnectionProfile, String, Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "bolt.circle.fill").font(.largeTitle).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading) {
                    Text("快速遠端連線").font(.headline)
                    Text("支援 IPv4、IPv6、FQDN 與 主機:連接埠 格式").font(.caption).foregroundStyle(.secondary)
                }
            }

            Form {
                TextField("電腦位址", text: $hostInput, prompt: Text("192.168.1.50 或 192.168.1.50:3390"))
                    .onChange(of: hostInput) { _, _ in errorText = nil }
                TextField("使用者名稱", text: $username, prompt: Text("DOMAIN\\User 或 user@domain.com"))
                RevealablePasswordField(title: "密碼", text: $password)
                Toggle("同時儲存至連線書籤（密碼加密存於 Keychain）", isOn: $saveAsBookmark)
                if saveAsBookmark {
                    TextField("書籤名稱", text: $bookmarkName, prompt: Text("留空則使用主機位址"))
                }
            }
            .formStyle(.grouped)

            if let errorText {
                Text(errorText).font(.caption).foregroundStyle(.red)
            }

            HStack {
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("立即連線") {
                    guard let parsed = HostAddressParser.parse(hostInput) else {
                        errorText = "請輸入有效的主機位址。"
                        return
                    }
                    let trimmedName = bookmarkName.trimmingCharacters(in: .whitespacesAndNewlines)
                    let profile = ConnectionProfile(
                        name: trimmedName.isEmpty ? parsed.hostname : trimmedName,
                        group: "快速連線",
                        connection: ConnectionSettings(
                            hostname: parsed.hostname,
                            port: Int(parsed.port),
                            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
                            promptForCredentials: password.isEmpty
                        )
                    )
                    onConnect(profile, password, saveAsBookmark)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}
