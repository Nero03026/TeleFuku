import SwiftUI

/// Pure, testable validator/normalizer for `ProfileEditorView` commit semantics.
public enum ProfileEditorValidator {
    public static func commit(
        draft: ConnectionProfile,
        hostInput: String,
        portWasEditedSeparately: Bool = false
    ) -> ConnectionProfile? {
        let safeFallback: UInt16 = (draft.connection.port > 0 && draft.connection.port <= 65535)
            ? UInt16(draft.connection.port)
            : HostAddressParser.defaultRDPPort
        guard let parsed = HostAddressParser.parse(hostInput, fallbackPort: safeFallback) else {
            return nil
        }
        var result = draft
        result.connection.hostname = parsed.hostname
        if HostAddressParser.hasExplicitPort(hostInput) && !portWasEditedSeparately {
            result.connection.port = Int(parsed.port)
        } else {
            result.connection.port = Int(safeFallback)
        }
        return result.normalized()
    }
}

/// Comprehensive 6-tab editor covering all core connection configuration sections.
public struct ProfileEditorView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var draft: ConnectionProfile
    @State private var hostInput: String
    @State private var password: String
    @State private var portEditedSeparately = false
    @State private var selectedTab: EditorTab = .general
    @State private var validationMessage: String?

    private let isNew: Bool
    private let existingGroups: [String]
    private let onSave: (ConnectionProfile, String) -> Void

    public enum EditorTab: String, CaseIterable, Identifiable {
        case general = "一般連線", display = "顯示器", audio = "音訊", keyboard = "鍵盤", resources = "本機資源", experience = "效能體驗"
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
        _hostInput = State(initialValue: profile.connection.hostname.isEmpty ? "" : profile.displayAddress)
        _password = State(initialValue: initialPassword)
        self.isNew = isNew
        self.existingGroups = existingGroups
        self.onSave = onSave
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(isNew ? "新增遠端連線設定檔" : "編輯連線設定檔").font(.title3.weight(.semibold))
                Spacer()
                if let validationMessage { Text(validationMessage).font(.caption).foregroundStyle(.red) }
            }
            .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 10)

            Picker("", selection: $selectedTab) {
                ForEach(EditorTab.allCases) { tab in Label(tab.rawValue, systemImage: tab.icon).tag(tab) }
            }
            .pickerStyle(.segmented).padding(.horizontal, 20).padding(.bottom, 12)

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
                .formStyle(.grouped)
                .padding(20)
            }

            Divider()

            HStack {
                Label("密碼僅加密存放於 macOS Keychain，絕不寫入明文檔案", systemImage: "lock.shield")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "建立設定檔" : "儲存變更", action: commitAndSave)
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
        }
        .frame(width: 660, height: 560)
    }

    private var generalTab: some View {
        Form {
            Section("書籤資訊") {
                TextField("顯示名稱", text: $draft.name, prompt: Text("例如：公司研發工作站"))
                HStack {
                    TextField("群組分類", text: $draft.group, prompt: Text("例如：辦公環境"))
                    if !existingGroups.isEmpty {
                        Menu("選擇群組") {
                            ForEach(existingGroups, id: \.self) { g in Button(g) { draft.group = g } }
                        }.fixedSize()
                    }
                }
            }

            Section("主機位址與連接埠") {
                TextField("電腦名稱 / IP", text: $hostInput, prompt: Text("192.168.1.50、192.168.1.50:3390、[::1]:3390 或 host.corp.local"))
                    .onChange(of: hostInput) { _, newValue in
                        validationMessage = nil
                        portEditedSeparately = false
                        let fallback: UInt16 = (draft.connection.port > 0 && draft.connection.port <= 65535) ? UInt16(draft.connection.port) : 3389
                        if let parsed = HostAddressParser.parse(newValue, fallbackPort: fallback) {
                            draft.connection.hostname = parsed.hostname
                            if HostAddressParser.hasExplicitPort(newValue) { draft.connection.port = Int(parsed.port) }
                        }
                    }

                HStack {
                    TextField("連接埠", value: $draft.connection.port, format: .number.grouping(.never))
                        .frame(width: 100)
                        .onChange(of: draft.connection.port) { _, _ in portEditedSeparately = true }
                    Text("預設 3389（支援直接於主機欄位輸入 主機:連接埠 自動解析）").font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("身分驗證") {
                TextField("使用者名稱", text: $draft.connection.username, prompt: Text("支援 DOMAIN\\User 或 user@domain.com"))
                Toggle("連線時再詢問密碼", isOn: $draft.connection.promptForCredentials)
                if !draft.connection.promptForCredentials {
                    RevealablePasswordField(title: "密碼", text: $password, prompt: "輸入密碼（將加密存入 Keychain）")
                }
            }

            Section("安全驗證機制") {
                Toggle("啟用 NLA（網路層級驗證，建議開啟）", isOn: $draft.connection.enableNLA)
                Toggle("啟用 TLS 憑證指紋檢查（遇自簽憑證時彈出確認對話框）", isOn: $draft.connection.verifyCertificate)
            }
        }
    }

    private var displayTab: some View {
        Form {
            Section("顯示模式") {
                Picker("視窗模式", selection: $draft.display.mode) {
                    ForEach(DisplayMode.allCases) { Text($0.localizedTitle).tag($0) }
                }.pickerStyle(.radioGroup)
            }
            Section("解析度與縮放") {
                HStack {
                    Menu("標準解析度預設") {
                        ForEach(ResolutionPreset.presets) { preset in
                            Button(preset.label) { draft.display.width = preset.width; draft.display.height = preset.height }
                        }
                    }
                    Spacer()
                    TextField("寬度", value: $draft.display.width, format: .number.grouping(.never)).frame(width: 80)
                    Text("×")
                    TextField("高度", value: $draft.display.height, format: .number.grouping(.never)).frame(width: 80)
                    Text("px").foregroundStyle(.secondary)
                }
                Toggle("動態解析度調整（啟用 DISP 虛擬通道，拖曳視窗即時調整遠端桌面）", isOn: $draft.display.dynamicResolution)
                Toggle("針對 Retina 螢幕最佳化（自動偵測 backingScaleFactor 並傳遞 DesktopScaleFactor 100%～200%）", isOn: $draft.display.retinaOptimization)
            }
            Section("色彩深度 (Color Depth)") {
                Picker("色彩位元深度", selection: $draft.display.colorDepth) {
                    ForEach(ColorDepth.allCases) { Text($0.localizedTitle).tag($0) }
                }
                Text(draft.display.colorDepth.localizedDescription).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var audioTab: some View {
        Form {
            Section("遠端音訊輸出 (Playback)") {
                Picker("音訊播放位置", selection: $draft.audio.outputMode) {
                    ForEach(AudioOutputMode.allCases) { Text($0.localizedTitle).tag($0) }
                }.pickerStyle(.radioGroup)
            }
            Section("遠端音訊輸入 (Recording / Microphone)") {
                Toggle("錄製自此電腦（透過 audin 虛擬通道將 macOS 麥克風重新導向至遠端 Windows）", isOn: $draft.audio.enableMicrophone)
                Text("首次啟用麥克風重新導向時，系統將向 macOS 請求麥克風存取權限（NSMicrophoneUsageDescription），支援遠端 Teams / Zoom 等視訊會議軟體。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var keyboardTab: some View {
        Form {
            Section("按鍵對應模式 (Key Mapping)") {
                Picker("對應模式", selection: $draft.keyboard.mapCommandToCtrl) {
                    Text("Mac 智慧對應模式（自動將 ⌘ + C/V/X/Z/A/F/S 轉換為 Ctrl + ...）").tag(true)
                    Text("原始掃描碼直通模式（Scancode Passthrough，⌘ 對應 Win 鍵）").tag(false)
                }.pickerStyle(.radioGroup)
            }
            Section("系統功能鍵處理") {
                Toggle("視窗聚焦時攔截系統組合鍵（將 Alt+Tab、Win+D、Win+E 直接傳送至遠端 Windows）", isOn: $draft.keyboard.captureSystemShortcuts)
                Text("您也可以隨時從連線視窗頂端的浮動工具列，一鍵傳送 Ctrl+Alt+Del、Win、Alt+F4 與 PrtScn。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var resourcesTab: some View {
        Form {
            Section("剪貼簿同步") {
                Toggle("啟用雙向剪貼簿同步（cliprdr：支援純文字、RTF、HTML 與截圖影像）", isOn: $draft.resources.enableClipboard)
            }
            Section("本機資料夾重新導向 (Folder Redirection)") {
                if draft.resources.sharedFolders.isEmpty {
                    Text("尚未新增本機共享資料夾。新增後將於遠端 Windows 檔案總管掛載為網路磁碟機（rdpdr drive）。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach($draft.resources.sharedFolders) { $folder in
                        HStack(spacing: 10) {
                            Image(systemName: "folder.fill").foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("網路磁碟名稱：").font(.caption).foregroundStyle(.secondary)
                                    TextField("別名", text: $folder.alias).textFieldStyle(.roundedBorder).frame(width: 150)
                                }
                                Text(folder.path).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Toggle("唯讀", isOn: $folder.readOnly).toggleStyle(.checkbox)
                                .help("唯讀模式可防止遠端程式誤刪或竄改 macOS 本機檔案")
                            Button(role: .destructive) {
                                draft.resources.sharedFolders.removeAll { $0.id == folder.id }
                            } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                        }.padding(.vertical, 4)
                    }
                }
                Button("新增本機資料夾...", systemImage: "folder.badge.plus") {
                    if let selected = BookmarkManager.selectFolderForRedirection(),
                       !draft.resources.sharedFolders.contains(where: { $0.path == selected.path }) {
                        draft.resources.sharedFolders.append(selected)
                    }
                }
            }
        }
    }

    private var experienceTab: some View {
        Form {
            Section("連線品質預設檔 (Connection Speed Presets)") {
                Picker("連線品質模式", selection: Binding(get: { draft.experience.preset }, set: { draft.experience.applyPreset($0) })) {
                    ForEach(ConnectionSpeedPreset.allCases) { Text($0.localizedTitle).tag($0) }
                }
                HStack {
                    Button("一鍵套用 VPN / 遠距極速設定", systemImage: "bolt.shield.fill") {
                        draft.experience.applyPreset(.wan)
                        draft.experience.autoDetect = true
                        draft.display.retinaOptimization = false
                    }
                    .buttonStyle(.borderedProminent).controlSize(.small)
                    Text("啟用 H.264 4:2:0 單串流（頻寬減少近一半，避免 TCP VPN 壅塞）、關閉視窗動畫與 Retina 2x")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("視訊管線與視覺特效微調") {
                Toggle("極速零延遲模式（Metal 統一記憶體直接輸出 + 停用 VSync 等待）", isOn: $draft.experience.lowLatencyMode)
                Toggle("自動偵測連線品質（AutoDetect：動態調整壓縮率與畫面更新率）", isOn: $draft.experience.autoDetect)
                Toggle("H.264 / GFX 硬體加速（RDP 10.x 圖形管線 + QoE 影格確認）", isOn: $draft.experience.enableHardwareDecoding)
                if draft.experience.enableHardwareDecoding {
                    Picker("視訊串流編碼模式", selection: $draft.experience.graphicsCodecMode) {
                        ForEach(GraphicsCodecMode.allCases) { Text($0.localizedTitle).tag($0) }
                    }
                }
                Toggle("顯示 Windows 桌面背景（桌布）", isOn: $draft.experience.showWallpaper)
                Toggle("字型平滑（ClearType 次像素渲染）", isOn: $draft.experience.fontSmoothing)
                Toggle("拖曳視窗時顯示視窗內容", isOn: $draft.experience.fullWindowDrag)
                Toggle("選單與視窗動畫", isOn: $draft.experience.menuAnimations)
                Toggle("持續性點陣圖快取（BitmapCachePersistEnabled）", isOn: $draft.experience.persistentBitmapCache)
            }
        }
    }

    private func commitAndSave() {
        guard let validated = ProfileEditorValidator.commit(
            draft: draft,
            hostInput: hostInput,
            portWasEditedSeparately: portEditedSeparately
        ) else {
            validationMessage = "請輸入有效的主機位址（IPv4、IPv6 或網域名稱）"
            selectedTab = .general
            return
        }
        onSave(validated, validated.connection.promptForCredentials ? "" : password)
        dismiss()
    }
}
