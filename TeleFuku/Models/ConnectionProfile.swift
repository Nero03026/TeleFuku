import Foundation

// MARK: - ConnectionProfile

/// Persisted RDP connection profile JSON schema.
/// Passwords are NEVER stored in this structure; they are isolated in macOS Keychain keyed by `id`.
public struct ConnectionProfile: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var group: String
    public var connection: ConnectionSettings
    public var display: DisplaySettings
    public var audio: AudioSettings
    public var keyboard: KeyboardSettings
    public var resources: ResourcesSettings
    public var experience: ExperienceSettings

    public init(
        id: UUID = UUID(),
        name: String = "新增遠端連線",
        group: String = "預設群組",
        connection: ConnectionSettings = ConnectionSettings(),
        display: DisplaySettings = DisplaySettings(),
        audio: AudioSettings = AudioSettings(),
        keyboard: KeyboardSettings = KeyboardSettings(),
        resources: ResourcesSettings = ResourcesSettings(),
        experience: ExperienceSettings = ExperienceSettings()
    ) {
        self.id = id
        self.name = name
        self.group = group
        self.connection = connection
        self.display = display
        self.audio = audio
        self.keyboard = keyboard
        self.resources = resources
        self.experience = experience
    }

    public var displayAddress: String {
        HostAddressParser.format(hostname: connection.hostname, port: UInt16(clamping: connection.port))
    }

    public func duplicated() -> ConnectionProfile {
        var copy = self
        copy.id = UUID()
        copy.name = "\(name) 副本"
        return copy
    }
}

// MARK: - 3.1 Connection Settings

public struct ConnectionSettings: Codable, Hashable, Sendable {
    public var hostname: String
    public var port: Int
    public var username: String
    public var promptForCredentials: Bool
    public var enableNLA: Bool
    public var verifyCertificate: Bool

    public init(
        hostname: String = "",
        port: Int = 3389,
        username: String = "",
        promptForCredentials: Bool = false,
        enableNLA: Bool = true,
        verifyCertificate: Bool = true
    ) {
        self.hostname = hostname
        self.port = port
        self.username = username
        self.promptForCredentials = promptForCredentials
        self.enableNLA = enableNLA
        self.verifyCertificate = verifyCertificate
    }

    enum CodingKeys: String, CodingKey {
        case hostname, port, username, promptForCredentials, enableNLA, verifyCertificate
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hostname = try c.decodeIfPresent(String.self, forKey: .hostname) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 3389
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        promptForCredentials = try c.decodeIfPresent(Bool.self, forKey: .promptForCredentials) ?? false
        enableNLA = try c.decodeIfPresent(Bool.self, forKey: .enableNLA) ?? true
        verifyCertificate = try c.decodeIfPresent(Bool.self, forKey: .verifyCertificate) ?? true
    }
}

// MARK: - 3.3 & 3.4 Display Settings

public enum DisplayMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case windowed
    case fullScreen = "fullscreen"
    case allMonitors = "allMonitors"

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .windowed: return "視窗模式 (Windowed)"
        case .fullScreen: return "全螢幕模式 (Full Screen)"
        case .allMonitors: return "多顯示器延伸模式 (Use All Monitors)"
        }
    }
}

public enum ColorDepth: Int, Codable, CaseIterable, Identifiable, Sendable {
    case trueColor32 = 32
    case highColor24 = 24
    case reducedColor16 = 16

    public var id: Int { rawValue }

    public var localizedTitle: String {
        switch self {
        case .trueColor32: return "真彩 32-bit (True Color)"
        case .highColor24: return "全彩 24-bit (High Color)"
        case .reducedColor16: return "高彩 16-bit (Reduced Color)"
        }
    }

    public var localizedDescription: String {
        switch self {
        case .trueColor32: return "完整 24-bit RGB + 8-bit Alpha，支援 ClearType 與硬體加速（預設）"
        case .highColor24: return "1,677 萬色，不傳輸 Alpha 通道以降低封包負載"
        case .reducedColor16: return "65,536 色，顯著減少色彩頻寬，適合低頻寬行動網路"
        }
    }
}

public struct ResolutionPreset: Identifiable, Hashable, Sendable {
    public let width: Int
    public let height: Int
    public let label: String

    public var id: String { "\(width)x\(height)" }

    public static let presets: [ResolutionPreset] = [
        ResolutionPreset(width: 1280, height: 720, label: "1280 × 720 (HD)"),
        ResolutionPreset(width: 1920, height: 1080, label: "1920 × 1080 (Full HD)"),
        ResolutionPreset(width: 2560, height: 1440, label: "2560 × 1440 (QHD)"),
        ResolutionPreset(width: 3840, height: 2160, label: "3840 × 2160 (4K UHD)")
    ]
}

public struct DisplaySettings: Codable, Hashable, Sendable {
    public var mode: DisplayMode
    public var width: Int
    public var height: Int
    public var dynamicResolution: Bool
    public var retinaOptimization: Bool
    public var colorDepth: ColorDepth

    public init(
        mode: DisplayMode = .windowed,
        width: Int = 1920,
        height: Int = 1080,
        dynamicResolution: Bool = true,
        retinaOptimization: Bool = true,
        colorDepth: ColorDepth = .trueColor32
    ) {
        self.mode = mode
        self.width = width
        self.height = height
        self.dynamicResolution = dynamicResolution
        self.retinaOptimization = retinaOptimization
        self.colorDepth = colorDepth
    }
}

// MARK: - 3.5 Audio Settings

public enum AudioOutputMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case local
    case remote
    case none

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .local: return "在此電腦播放 (Bring to this computer)"
        case .remote: return "在遠端電腦播放 (Leave at remote computer)"
        case .none: return "不播放 (Do not play)"
        }
    }
}

public struct AudioSettings: Codable, Hashable, Sendable {
    public var outputMode: AudioOutputMode
    public var enableMicrophone: Bool

    public init(
        outputMode: AudioOutputMode = .local,
        enableMicrophone: Bool = false
    ) {
        self.outputMode = outputMode
        self.enableMicrophone = enableMicrophone
    }
}

// MARK: - 3.6 Keyboard Settings

public struct KeyboardSettings: Codable, Hashable, Sendable {
    public var mapCommandToCtrl: Bool
    public var captureSystemShortcuts: Bool

    public init(
        mapCommandToCtrl: Bool = true,
        captureSystemShortcuts: Bool = true
    ) {
        self.mapCommandToCtrl = mapCommandToCtrl
        self.captureSystemShortcuts = captureSystemShortcuts
    }
}

// MARK: - 3.7 Local Devices & Resources Settings

public struct SharedFolder: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var alias: String
    public var path: String
    public var readOnly: Bool
    public var bookmarkDataBase64: String?

    public init(
        id: UUID = UUID(),
        alias: String,
        path: String,
        readOnly: Bool = false,
        bookmarkDataBase64: String? = nil
    ) {
        self.id = id
        self.alias = alias
        self.path = path
        self.readOnly = readOnly
        self.bookmarkDataBase64 = bookmarkDataBase64
    }

    enum CodingKeys: String, CodingKey {
        case id, alias, path, readOnly, bookmarkDataBase64
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        alias = try c.decode(String.self, forKey: .alias)
        path = try c.decode(String.self, forKey: .path)
        readOnly = try c.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
        bookmarkDataBase64 = try c.decodeIfPresent(String.self, forKey: .bookmarkDataBase64)
    }
}

public struct ResourcesSettings: Codable, Hashable, Sendable {
    public var enableClipboard: Bool
    public var sharedFolders: [SharedFolder]

    public init(
        enableClipboard: Bool = true,
        sharedFolders: [SharedFolder] = []
    ) {
        self.enableClipboard = enableClipboard
        self.sharedFolders = sharedFolders
    }
}

// MARK: - 3.8 Experience & Performance Settings

public enum ConnectionSpeedPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto
    case lan
    case broadband
    case wan
    case lowBandwidth

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .auto: return "自動偵測連線品質 (Auto Detect)"
        case .lan: return "區域網路 LAN (10 Mbps 以上)"
        case .broadband: return "高速寬頻 (2 - 10 Mbps)"
        case .wan: return "廣域網路 WAN (512 Kbps - 2 Mbps)"
        case .lowBandwidth: return "低頻寬行動網路 (< 512 Kbps)"
        }
    }
}

public enum GraphicsCodecMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case avc420
    case avc444
    case progressive

    public var id: String { rawValue }

    public var localizedTitle: String {
        switch self {
        case .avc420: return "H.264 4:2:0 單串流（推薦 TCP VPN，最低頻寬且無方格）"
        case .avc444: return "AVC444 雙串流（文字最銳利，適合區網／高頻寬）"
        case .progressive: return "RFX Progressive（漸進方塊切塊，舊主機相容）"
        }
    }
}

public struct ExperienceSettings: Codable, Hashable, Sendable {
    public var preset: ConnectionSpeedPreset
    public var autoDetect: Bool
    public var enableHardwareDecoding: Bool
    public var graphicsCodecMode: GraphicsCodecMode
    public var lowLatencyMode: Bool
    public var showWallpaper: Bool
    public var fontSmoothing: Bool
    public var fullWindowDrag: Bool
    public var menuAnimations: Bool
    public var persistentBitmapCache: Bool

    public var preferAVC444: Bool {
        get { graphicsCodecMode == .avc444 }
        set { graphicsCodecMode = newValue ? .avc444 : .avc420 }
    }

    public init(
        preset: ConnectionSpeedPreset = .auto,
        autoDetect: Bool = true,
        enableHardwareDecoding: Bool = true,
        graphicsCodecMode: GraphicsCodecMode = .avc420,
        lowLatencyMode: Bool = true,
        showWallpaper: Bool = true,
        fontSmoothing: Bool = true,
        fullWindowDrag: Bool = false,
        menuAnimations: Bool = false,
        persistentBitmapCache: Bool = true
    ) {
        self.preset = preset
        self.autoDetect = autoDetect
        self.enableHardwareDecoding = enableHardwareDecoding
        self.graphicsCodecMode = graphicsCodecMode
        self.lowLatencyMode = lowLatencyMode
        self.showWallpaper = showWallpaper
        self.fontSmoothing = fontSmoothing
        self.fullWindowDrag = fullWindowDrag
        self.menuAnimations = menuAnimations
        self.persistentBitmapCache = persistentBitmapCache
    }

    enum CodingKeys: String, CodingKey {
        case preset, autoDetect, enableHardwareDecoding, graphicsCodecMode, preferAVC444, lowLatencyMode, showWallpaper, fontSmoothing, fullWindowDrag, menuAnimations, persistentBitmapCache
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedPreset = try c.decodeIfPresent(ConnectionSpeedPreset.self, forKey: .preset) ?? .lan
        preset = decodedPreset
        autoDetect = try c.decodeIfPresent(Bool.self, forKey: .autoDetect) ?? (decodedPreset == .auto)
        enableHardwareDecoding = try c.decodeIfPresent(Bool.self, forKey: .enableHardwareDecoding) ?? true
        if let decodedMode = try c.decodeIfPresent(GraphicsCodecMode.self, forKey: .graphicsCodecMode) {
            graphicsCodecMode = decodedMode
        } else if let legacyAVC444 = try c.decodeIfPresent(Bool.self, forKey: .preferAVC444) {
            graphicsCodecMode = legacyAVC444 ? .avc444 : .progressive
        } else {
            graphicsCodecMode = (decodedPreset == .lan) ? .avc444 : .avc420
        }
        lowLatencyMode = try c.decodeIfPresent(Bool.self, forKey: .lowLatencyMode) ?? true
        showWallpaper = try c.decodeIfPresent(Bool.self, forKey: .showWallpaper) ?? true
        fontSmoothing = try c.decodeIfPresent(Bool.self, forKey: .fontSmoothing) ?? true
        fullWindowDrag = try c.decodeIfPresent(Bool.self, forKey: .fullWindowDrag) ?? true
        menuAnimations = try c.decodeIfPresent(Bool.self, forKey: .menuAnimations) ?? false
        persistentBitmapCache = try c.decodeIfPresent(Bool.self, forKey: .persistentBitmapCache) ?? true
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(preset, forKey: .preset)
        try c.encode(autoDetect, forKey: .autoDetect)
        try c.encode(enableHardwareDecoding, forKey: .enableHardwareDecoding)
        try c.encode(graphicsCodecMode, forKey: .graphicsCodecMode)
        try c.encode(graphicsCodecMode == .avc444, forKey: .preferAVC444)
        try c.encode(lowLatencyMode, forKey: .lowLatencyMode)
        try c.encode(showWallpaper, forKey: .showWallpaper)
        try c.encode(fontSmoothing, forKey: .fontSmoothing)
        try c.encode(fullWindowDrag, forKey: .fullWindowDrag)
        try c.encode(menuAnimations, forKey: .menuAnimations)
        try c.encode(persistentBitmapCache, forKey: .persistentBitmapCache)
    }

    public mutating func applyPreset(_ newPreset: ConnectionSpeedPreset) {
        preset = newPreset
        switch newPreset {
        case .auto:
            autoDetect = true
            enableHardwareDecoding = true
            graphicsCodecMode = .avc420
            lowLatencyMode = true
            showWallpaper = true
            fontSmoothing = true
            fullWindowDrag = false
            menuAnimations = false
            persistentBitmapCache = true
        case .lan:
            autoDetect = false
            enableHardwareDecoding = true
            graphicsCodecMode = .avc444
            lowLatencyMode = true
            showWallpaper = true
            fontSmoothing = true
            fullWindowDrag = true
            menuAnimations = false
            persistentBitmapCache = true
        case .broadband:
            autoDetect = false
            enableHardwareDecoding = true
            graphicsCodecMode = .avc420
            lowLatencyMode = true
            showWallpaper = true
            fontSmoothing = true
            fullWindowDrag = false
            menuAnimations = false
            persistentBitmapCache = true
        case .wan:
            autoDetect = false
            enableHardwareDecoding = true
            graphicsCodecMode = .avc420
            lowLatencyMode = true
            showWallpaper = false
            fontSmoothing = true
            fullWindowDrag = false
            menuAnimations = false
            persistentBitmapCache = true
        case .lowBandwidth:
            autoDetect = false
            enableHardwareDecoding = true
            graphicsCodecMode = .avc420
            lowLatencyMode = true
            showWallpaper = false
            fontSmoothing = false
            fullWindowDrag = false
            menuAnimations = false
            persistentBitmapCache = true
        }
    }
}
