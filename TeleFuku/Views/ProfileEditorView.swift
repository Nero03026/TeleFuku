import SwiftUI

/// Comprehensive 6-tab editor covering all 8 core connection configuration sections.
public struct ProfileEditorView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var draft: ConnectionProfile
    @State private var hostInput: String
    @State private var password: String
    @State private var showPasswordPlaintext: Bool = false
    @State private var selectedTab: EditorTab = .general
    @State private var validationMessage: String?

    private let isNew: Bool
    private let existingGroups: [String]
    private let onSave: (ConnectionProfile, String) -> Void

    public enum EditorTab: String, CaseIterable, Identifiable {
        case general = "一般連線"
        case display = "顯示器"
        case audio = "音訊"
        case keyboard = "鍵盤"
        case resources = "本機資源"
        case experience = "效能體驗"

        public var id: String { rawValue }
        public var icon: String {
            switch self {
            case .general: return "network"
            case .display: return "display"
            case .audio: return "speaker.wave.2"
            case .keyboard: return "keyboard"
            case .resources: return "externaldrive.connected.to.line.below"
            case .experience: return "gauge.with.dots.needle.67percent"
            }
        }
    }

    public init(
        profile: ConnectionProfile,
        initialPassword: String,
        isNew: Bool,
        existingGroups: [String],
        onSave: @escaping (ConnectionProfile, String) -> Void
    ) {
        _draft = State(initialValue: profile)
        let formattedHost = profile.connection.hostname.isEmpty
            ? ""
            : HostAddressParser.format(hostname: profile.connection.hostname, port: UInt16(clamping: profile.connection.port))
        _hostInput = State(initialValue: formattedHost)
        _password = State(initialValue: initialPassword)
        self.isNew = isNew
        self.existingGroups = existingGroups
        self.onSave = onSave
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text(isNew ? "新增遠端連線設定檔" : "編輯連線設定檔")
                    .font(.title3.weight(.semibold))
                Spacer()
                if let validationMessage {
                    Text(validationMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 10)

            // Tab selector
            Picker("", selection: $selectedTab) {
                ForEach(EditorTab.allCases) { tab in
                    Label(tab.rawValue, systemImage: tab.icon).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 20)
            .padding(.bottom, 12)

            Divider()

            ScrollView {
                Group {
                    switch selectedTab {
                    case .general: generalTab
                    case .display: displayTab
                    case .audio: audioTab
                    case .keyboard: keyboardTab
                    case .resources: resourcesTab
                    case .experience: experienceTab
                    }
                }
                .padding(20)
            }

            Divider()

            // Footer actions
            HStack {
                Label("密碼僅加密存放於 macOS Keychain，絕不寫入明文檔案", systemImage: "lock.shield")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "建立設定檔" : "儲存變更") {
                    commitAndSave()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 660, height: 560)
    }

    // MARK: - 3.1 General Tab

    private var generalTab: some View {
        Form {
            Section("書籤資訊") {
                TextField("顯示名稱", text: $draft.name, prompt: Text("例如：公司研發工作站"))
                HStack {
                    TextField("群組分類", text: $draft.group, prompt: Text("例如：辦公環境"))
                    if !existingGroups.isEmpty {
                        Menu("選擇群組") {
                            ForEach(existingGroups, id: \.self) { g in
                                Button(g) { draft.group = g }
                            }
                        }
                        .fixedSize()
                    }
                }
            }

            Section("主機位址與連接埠") {
                TextField(
                    "電腦名稱 / IP",
                    text: $hostInput,
                    prompt: Text("192.168.1.50、192.168.1.50:3390、[::1]:3390 或 host.corp.local")
                )
                .onChange(of: hostInput) { _, newValue in
                    if let parsed = HostAddressParser.parse(newValue, fallbackPort: UInt16(clamping: draft.connection.port)) {
                        draft.connection.hostname = parsed.hostname
                        if newValue.contains(":") && (!newValue.contains("::") || newValue.contains("]:")) {
                            draft.connection.port = Int(parsed.port)
                        }
                    }
                }

                HStack {
                    TextField("連接埠", value: $draft.connection.port, format: .number.grouping(.never))
                        .frame(width: 100)
                    Text("預設 3389（支援直接於主機欄位輸入 主機:連接埠 自動解析）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("身分驗證") {
                TextField(
                    "使用者名稱",
                    text: $draft.connection.username,
                    prompt: Text("支援 DOMAIN\\User 或 user@domain.com")
                )

                Toggle("連線時再詢問密碼", isOn: $draft.connection.promptForCredentials)

                if !draft.connection.promptForCredentials {
                    HStack {
                        if showPasswordPlaintext {
                            TextField("密碼", text: $password, prompt: Text("輸入密碼（將加密存入 Keychain）"))
                        } else {
                            SecureField("密碼", text: $password, prompt: Text("輸入密碼（將加密存入 Keychain）"))
                        }
                        Button {
                            showPasswordPlaintext.toggle()
                        } label: {
                            Image(systemName: showPasswordPlaintext ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.borderless)
                        .help(showPasswordPlaintext ? "隱藏密碼" : "顯示明文密碼")
                    }
                }
            }

            Section("安全驗證機制") {
                Toggle("啟用 NLA（網路層級驗證，建議開啟）", isOn: $draft.connection.enableNLA)
                Toggle("啟用 TLS 憑證指紋檢查（遇自簽憑證時彈出確認對話框）", isOn: $draft.connection.verifyCertificate)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - 3.3 & 3.4 Display Tab

    private var displayTab: some View {
        Form {
            Section("顯示模式") {
                Picker("視窗模式", selection: $draft.display.mode) {
                    ForEach(DisplayMode.allCases) { mode in
                        Text(mode.localizedTitle).tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)
            }

            Section("解析度與縮放") {
                HStack {
                    Menu("標準解析度預設") {
                        ForEach(ResolutionPreset.presets) { preset in
                            Button(preset.label) {
                                draft.display.width = preset.width
                                draft.display.height = preset.height
                            }
                        }
                    }
                    Spacer()
                    TextField("寬度", value: $draft.display.width, format: .number.grouping(.never))
                        .frame(width: 80)
                    Text("×")
                    TextField("高度", value: $draft.display.height, format: .number.grouping(.never))
                        .frame(width: 80)
                    Text("px")
                        .foregroundStyle(.secondary)
                }

                Toggle("動態解析度調整（啟用 DISP 虛擬通道，拖曳視窗即時調整遠端桌面）", isOn: $draft.display.dynamicResolution)
                Toggle("針對 Retina 螢幕最佳化（自動偵測 backingScaleFactor 並傳遞 DesktopScaleFactor 100%～200%）", isOn: $draft.display.retinaOptimization)
            }

            Section("色彩深度 (Color Depth)") {
                Picker("色彩位元深度", selection: $draft.display.colorDepth) {
                    ForEach(ColorDepth.allCases) { depth in
                        Text(depth.localizedTitle).tag(depth)
                    }
                }
                Text(draft.display.colorDepth.localizedDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - 3.5 Audio Tab

    private var audioTab: some View {
        Form {
            Section("遠端音訊輸出 (Playback)") {
                Picker("音訊播放位置", selection: $draft.audio.outputMode) {
                    ForEach(AudioOutputMode.allCases) { mode in
                        Text(mode.localizedTitle).tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)
            }

            Section("遠端音訊輸入 (Recording / Microphone)") {
                Toggle("錄製自此電腦（透過 audin 虛擬通道將 macOS 麥克風重新導向至遠端 Windows）", isOn: $draft.audio.enableMicrophone)
                Text("首次啟用麥克風重新導向時，系統將向 macOS 請求麥克風存取權限（NSMicrophoneUsageDescription），支援遠端 Teams / Zoom 等視訊會議軟體。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - 3.6 Keyboard Tab

    private var keyboardTab: some View {
        Form {
            Section("按鍵映射模式 (Key Mapping)") {
                Picker("映射模式", selection: $draft.keyboard.mapCommandToCtrl) {
                    Text("Mac 智慧映射模式（自動將 ⌘ + C/V/X/Z/A/F/S 轉換為 Ctrl + ...）").tag(true)
                    Text("原始掃描碼直通模式（Scancode Passthrough，⌘ 對應 Win 鍵）").tag(false)
                }
                .pickerStyle(.radioGroup)
            }

            Section("系統功能鍵處理") {
                Toggle("視窗聚焦時攔截系統組合鍵（將 Alt+Tab、Win+D、Win+E 直接傳送至遠端 Windows）", isOn: $draft.keyboard.captureSystemShortcuts)
                Text("您亦可隨時於連線視窗頂部的浮動快捷動作工具列中，一鍵發送 Ctrl+Alt+Del、Win、Alt+F4 與 PrtScn。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - 3.7 Resources Tab

    private var resourcesTab: some View {
        Form {
            Section("剪貼簿同步") {
                Toggle("啟用雙向剪貼簿同步（cliprdr：支援純文字、RTF、HTML 與截圖影像）", isOn: $draft.resources.enableClipboard)
            }

            Section {
                if draft.resources.sharedFolders.isEmpty {
                    Text("尚未新增本機共享資料夾。新增後將於遠端 Windows 檔案總管掛載為網路磁碟機（rdpdr drive）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach($draft.resources.sharedFolders) { $folder in
                        HStack(spacing: 10) {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("網路磁碟名稱：")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    TextField("別名", text: $folder.alias)
                                        .textFieldStyle(.roundedBorder)
                                        .frame(width: 150)
                                }
                                Text(folder.path)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            Toggle("唯讀", isOn: $folder.readOnly)
                                .toggleStyle(.checkbox)
                                .help("唯讀模式可防止遠端程式誤刪或竄改 macOS 本機檔案")
                            Button(role: .destructive) {
                                draft.resources.sharedFolders.removeAll { $0.id == folder.id }
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                        }
                        .padding(.vertical, 4)
                    }
                }

                Button("新增本機資料夾...", systemImage: "folder.badge.plus") {
                    if let selected = BookmarkManager.selectFolderForRedirection() {
                        draft.resources.sharedFolders.append(selected)
                    }
                }
            } header: {
                Text("本機資料夾重新導向 (Folder Redirection)")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - 3.8 Experience Tab

    private var experienceTab: some View {
        Form {
            Section("連線品質預設檔 (Connection Speed Presets)") {
                Picker("連線品質模式", selection: Binding(
                    get: { draft.experience.preset },
                    set: { draft.experience.applyPreset($0) }
                )) {
                    ForEach(ConnectionSpeedPreset.allCases) { preset in
                        Text(preset.localizedTitle).tag(preset)
                    }
                }

                HStack {
                    Button("一鍵套用 VPN / 遠距極速設定", systemImage: "bolt.shield.fill") {
                        draft.experience.applyPreset(.wan)
                        draft.experience.autoDetect = true
                        draft.experience.enableHardwareDecoding = true
                        draft.experience.graphicsCodecMode = .avc420
                        draft.experience.fullWindowDrag = false
                        draft.experience.menuAnimations = false
                        draft.experience.showWallpaper = false
                        draft.display.retinaOptimization = false
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Text("啟用 H.264 4:2:0 單串流（降近半頻寬防 TCP VPN 塞車）、關閉關窗動畫與 Retina 2x")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("視訊管線與視覺特效微調") {
                Toggle("極速零延遲模式（Metal 統一記憶體直出 + 停用 VSync 等待）", isOn: $draft.experience.lowLatencyMode)
                Toggle("自動偵測連線品質（AutoDetect：動態調整壓縮率與幀率）", isOn: $draft.experience.autoDetect)
                Toggle("H.264 / GFX 硬體加速（RDP 10.x 圖形管線 + QoE 幀確認）", isOn: $draft.experience.enableHardwareDecoding)
                if draft.experience.enableHardwareDecoding {
                    Picker("視訊串流編碼模式", selection: $draft.experience.graphicsCodecMode) {
                        ForEach(GraphicsCodecMode.allCases) { mode in
                            Text(mode.localizedTitle).tag(mode)
                        }
                    }
                }
                Toggle("顯示 Windows 桌面背景（桌布）", isOn: $draft.experience.showWallpaper)
                Toggle("字型平滑（ClearType 次像素渲染）", isOn: $draft.experience.fontSmoothing)
                Toggle("拖曳視窗時顯示視窗內容", isOn: $draft.experience.fullWindowDrag)
                Toggle("功能表與視窗過渡動畫", isOn: $draft.experience.menuAnimations)
                Toggle("持久點陣圖快取（BitmapCachePersistEnabled）", isOn: $draft.experience.persistentBitmapCache)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Validation & Save

    private func commitAndSave() {
        let trimmedHost = hostInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = HostAddressParser.parse(trimmedHost, fallbackPort: UInt16(clamping: draft.connection.port)) else {
            validationMessage = "請輸入有效的主機位址（IPv4、IPv6 或網域名稱）"
            selectedTab = .general
            return
        }

        draft.connection.hostname = parsed.hostname
        if trimmedHost.contains(":") && (!trimmedHost.contains("::") || trimmedHost.contains("]:")) {
            draft.connection.port = Int(parsed.port)
        }
        if draft.connection.port <= 0 || draft.connection.port > 65535 {
            draft.connection.port = 3389
        }
        if draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft.name = parsed.hostname
        }
        if draft.group.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft.group = "預設群組"
        }

        onSave(draft, draft.connection.promptForCredentials ? "" : password)
        dismiss()
    }
}
