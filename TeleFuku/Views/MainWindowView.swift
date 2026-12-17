import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Main Connection Bookmark Manager featuring Sidebar Groups, Grid/List toggle,
/// live search, Quick Connect, and .rdp/.json import & export.
public struct MainWindowView: View {
    @Bindable public var appState: AppState
    @Environment(\.openWindow) private var openWindow

    public enum ViewMode: String, CaseIterable {
        case grid = "網格"
        case list = "清單"
    }

    private enum SidebarSelection: Hashable {
        case all
        case group(String)
    }

    @State private var sidebarSelection: SidebarSelection? = .all
    @State private var viewMode: ViewMode = .grid
    @State private var searchText: String = ""

    @State private var editingProfile: ConnectionProfile?
    @State private var isCreatingNewProfile: Bool = false
    @State private var showingQuickConnect: Bool = false
    @State private var alertMessage: String?

    private var selectedGroup: String? {
        if case let .group(name) = sidebarSelection {
            return name
        }
        return nil
    }

    private var filteredProfiles: [ConnectionProfile] {
        appState.profileStore.filteredProfiles(group: selectedGroup, searchText: searchText)
    }

    public init(appState: AppState) {
        self.appState = appState
    }

    public var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detailContent
        }
        .searchable(text: $searchText, placement: .toolbar, prompt: "搜尋名稱、IP、帳號或群組...")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    showingQuickConnect = true
                } label: {
                    Label("快速連線", systemImage: "bolt.fill")
                }
                .keyboardShortcut("k", modifiers: .command)
                .help("快速連線至遠端 Windows 主機 (⌘K)")

                Button {
                    isCreatingNewProfile = true
                    editingProfile = ConnectionProfile()
                } label: {
                    Label("新增連線", systemImage: "plus")
                }
                .keyboardShortcut("n", modifiers: .command)
                .help("新增遠端連線設定檔 (⌘N)")

                Button {
                    importProfileFromDisk()
                } label: {
                    Label("匯入", systemImage: "square.and.arrow.down")
                }
                .help("匯入 .rdp 或 .json 設定檔")

                Picker("檢視模式", selection: $viewMode) {
                    Image(systemName: "square.grid.2x2").tag(ViewMode.grid)
                    Image(systemName: "list.bullet").tag(ViewMode.list)
                }
                .pickerStyle(.segmented)
                .help("切換網格 / 清單檢視模式")

                if !appState.sessionManager.sessions.isEmpty {
                    Button {
                        openWindow(id: "workspace")
                    } label: {
                        Label("工作區 (\(appState.sessionManager.sessions.count))", systemImage: "macwindow.on.rectangle")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .sheet(item: $editingProfile) { profile in
            ProfileEditorView(
                profile: profile,
                initialPassword: isCreatingNewProfile ? "" : appState.profileStore.password(for: profile),
                isNew: isCreatingNewProfile,
                existingGroups: appState.profileStore.allGroups
            ) { updated, password in
                appState.profileStore.upsert(updated, password: password)
            }
        }
        .sheet(isPresented: $showingQuickConnect) {
            QuickConnectSheet { profile, password, saveAsBookmark in
                if saveAsBookmark {
                    appState.profileStore.upsert(profile, password: password)
                }
                connect(
                    profile: profile,
                    explicitPassword: password.isEmpty ? nil : password,
                    inNewWindow: false
                )
            }
        }
        .alert("TeleFuku 提示", isPresented: Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )) {
            Button("確定", role: .cancel) { alertMessage = nil }
        } message: {
            Text(alertMessage ?? "")
        }
        .frame(minWidth: 820, minHeight: 520)
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        List(selection: $sidebarSelection) {
            Section("書籤總覽") {
                Label("全部連線", systemImage: "desktopcomputer")
                    .badge(appState.profileStore.profiles.count)
                    .tag(SidebarSelection.all)
            }

            if !appState.profileStore.allGroups.isEmpty {
                Section("群組分類") {
                    ForEach(appState.profileStore.allGroups, id: \.self) { group in
                        let count = appState.profileStore.profiles.filter { $0.group == group }.count
                        Label(group, systemImage: "folder")
                            .badge(count)
                            .tag(SidebarSelection.group(group))
                    }
                }
            }

            if !appState.sessionManager.sessions.isEmpty {
                Section("進行中工作階段") {
                    ForEach(appState.sessionManager.sessions) { session in
                        Button {
                            appState.sessionManager.activeSessionID = session.id
                            openWindow(id: "workspace")
                        } label: {
                            HStack {
                                Circle()
                                    .fill(session.phase == .connected ? Color.green : Color.orange)
                                    .frame(width: 7, height: 7)
                                Text(session.profile.name)
                                    .lineLimit(1)
                                Spacer()
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 280)
    }

    // MARK: - Detail Content

    @ViewBuilder
    private var detailContent: some View {
        if filteredProfiles.isEmpty {
            VStack(spacing: 14) {
                ContentUnavailableView(
                    searchText.isEmpty ? "尚無已儲存的遠端連線" : "找不到符合「\(searchText)」的連線",
                    systemImage: "desktopcomputer.and.arrow.down",
                    description: Text(
                        searchText.isEmpty
                            ? "點擊上方「新增連線」建立書籤，使用「快速連線 (⌘K)」立即連線，或匯入現有的 .rdp / .json 設定檔。"
                            : "請嘗試其他關鍵字或切換群組分類。"
                    )
                )
                if searchText.isEmpty {
                    HStack(spacing: 12) {
                        Button("新增連線設定檔", systemImage: "plus") {
                            isCreatingNewProfile = true
                            editingProfile = ConnectionProfile()
                        }
                        .buttonStyle(.borderedProminent)

                        Button("快速連線", systemImage: "bolt.fill") {
                            showingQuickConnect = true
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        } else {
            switch viewMode {
            case .grid:
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 255, maximum: 320), spacing: 16)],
                        spacing: 16
                    ) {
                        ForEach(filteredProfiles) { profile in
                            ProfileCardView(
                                profile: profile,
                                onConnect: { connect(profile: profile, inNewWindow: false) },
                                onConnectInNewWindow: { connect(profile: profile, inNewWindow: true) },
                                onEdit: { edit(profile) },
                                onDuplicate: { _ = appState.profileStore.duplicate(profile) },
                                onExportRDP: { exportProfile(profile, format: "rdp") },
                                onExportJSON: { exportProfile(profile, format: "json") },
                                onDelete: { appState.profileStore.delete(profile) }
                            )
                        }
                    }
                    .padding(20)
                }
            case .list:
                List {
                    ForEach(filteredProfiles) { profile in
                        ProfileRowView(
                            profile: profile,
                            onConnect: { connect(profile: profile, inNewWindow: false) },
                            onConnectInNewWindow: { connect(profile: profile, inNewWindow: true) },
                            onEdit: { edit(profile) },
                            onDuplicate: { _ = appState.profileStore.duplicate(profile) },
                            onExportRDP: { exportProfile(profile, format: "rdp") },
                            onExportJSON: { exportProfile(profile, format: "json") },
                            onDelete: { appState.profileStore.delete(profile) }
                        )
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    // MARK: - Actions

    private func connect(profile: ConnectionProfile, explicitPassword: String? = nil, inNewWindow: Bool) {
        let session = appState.sessionManager.openSession(for: profile, explicitPassword: explicitPassword)
        if inNewWindow {
            openWindow(id: "session", value: session.id)
        } else {
            openWindow(id: "workspace")
        }
    }

    private func edit(_ profile: ConnectionProfile) {
        isCreatingNewProfile = false
        editingProfile = profile
    }

    private func importProfileFromDisk() {
        let panel = NSOpenPanel()
        panel.title = "匯入遠端桌面設定檔（.rdp 或 .json）"
        panel.allowedContentTypes = [
            UTType(filenameExtension: "rdp") ?? .plainText,
            .json
        ]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }

        var totalImported = 0
        for url in panel.urls {
            do {
                let items = try appState.profileStore.importProfiles(from: url)
                totalImported += items.count
            } catch {
                alertMessage = "匯入 \(url.lastPathComponent) 失敗：\(error.localizedDescription)"
            }
        }
        if totalImported > 0 && alertMessage == nil {
            alertMessage = "已成功匯入 \(totalImported) 筆連線設定檔（基於安全規範，匯入不包含明文密碼）。"
        }
    }

    private func exportProfile(_ profile: ConnectionProfile, format: String) {
        let panel = NSSavePanel()
        panel.title = "匯出連線設定檔（不含密碼）"
        panel.nameFieldStringValue = "\(profile.name).\(format)"
        panel.allowedContentTypes = [
            format == "json" ? .json : (UTType(filenameExtension: "rdp") ?? .plainText)
        ]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try appState.profileStore.exportProfile(profile, to: url)
        } catch {
            alertMessage = "匯出失敗：\(error.localizedDescription)"
        }
    }
}

// MARK: - Quick Connect Sheet

private struct QuickConnectSheet: View {
    @Environment(\.dismiss) private var dismiss

    @State private var hostInput: String = ""
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var showPlaintext: Bool = false
    @State private var saveAsBookmark: Bool = false
    @State private var bookmarkName: String = ""
    @State private var errorText: String?

    let onConnect: (ConnectionProfile, String, Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "bolt.circle.fill")
                    .font(.largeTitle)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading) {
                    Text("快速遠端連線")
                        .font(.headline)
                    Text("支援 IPv4、IPv6、FQDN 與 主機:連接埠 格式")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Form {
                TextField("電腦位址", text: $hostInput, prompt: Text("192.168.1.50 或 192.168.1.50:3390"))
                TextField("使用者名稱", text: $username, prompt: Text("DOMAIN\\User 或 user@domain.com"))
                HStack {
                    if showPlaintext {
                        TextField("密碼", text: $password)
                    } else {
                        SecureField("密碼", text: $password)
                    }
                    Button {
                        showPlaintext.toggle()
                    } label: {
                        Image(systemName: showPlaintext ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                }
                Toggle("同時儲存至連線書籤（密碼加密存於 Keychain）", isOn: $saveAsBookmark)
                if saveAsBookmark {
                    TextField("書籤名稱", text: $bookmarkName, prompt: Text("留空則使用主機位址"))
                }
            }
            .formStyle(.grouped)

            if let errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("立即連線") {
                    guard let parsed = HostAddressParser.parse(hostInput) else {
                        errorText = "請輸入有效的主機位址。"
                        return
                    }
                    let name = bookmarkName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? parsed.hostname
                        : bookmarkName
                    let profile = ConnectionProfile(
                        name: name,
                        group: "快速連線",
                        connection: ConnectionSettings(
                            hostname: parsed.hostname,
                            port: Int(parsed.port),
                            username: username,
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
