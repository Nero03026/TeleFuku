import Foundation

/// Imports and exports ConnectionProfiles in `.json` or standard Microsoft `.rdp` format.
/// Passwords are NEVER exported to either format.
public enum RDPFileCodec {
    public enum CodecError: LocalizedError {
        case unsupportedFormat(String)
        case invalidFileContent

        public var errorDescription: String? {
            switch self {
            case let .unsupportedFormat(ext):
                return "不支援的檔案格式：.\(ext)（請使用 .rdp 或 .json）"
            case .invalidFileContent:
                return "設定檔內容無效或無法解析。"
            }
        }
    }

    private static func makeEncoder() -> JSONEncoder {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return enc
    }

    // MARK: - Unified File Operations

    public static func importProfiles(from url: URL) throws -> [ConnectionProfile] {
        let ext = url.pathExtension.lowercased()
        let data = try Data(contentsOf: url)
        switch ext {
        case "json":
            return try decodeJSON(data)
        case "rdp":
            guard let text = decodeRDPText(from: data) else { throw CodecError.invalidFileContent }
            return [try parseRDPString(text, defaultName: url.deletingPathExtension().lastPathComponent)]
        default:
            throw CodecError.unsupportedFormat(ext)
        }
    }

    public static func exportProfile(_ profile: ConnectionProfile, to url: URL) throws {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "json":
            try encodeJSON(profile).write(to: url, options: .atomic)
        case "rdp":
            guard let data = formatRDPString(profile).data(using: .utf8) else {
                throw CodecError.invalidFileContent
            }
            try data.write(to: url, options: .atomic)
        default:
            throw CodecError.unsupportedFormat(ext)
        }
    }

    // MARK: - JSON Codec (No Password)

    public static func encodeJSON(_ profile: ConnectionProfile) throws -> Data {
        try makeEncoder().encode(profile)
    }

    public static func decodeJSON(_ data: Data) throws -> [ConnectionProfile] {
        let decoder = JSONDecoder()
        if let single = try? decoder.decode(ConnectionProfile.self, from: data) { return [single] }
        if let list = try? decoder.decode([ConnectionProfile].self, from: data) { return list }
        throw CodecError.invalidFileContent
    }

    // MARK: - Microsoft .rdp Text Codec (No Password)

    private static func sanitizeSingleLine(_ value: String) -> String {
        value.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
    }

    public static func formatRDPString(_ profile: ConnectionProfile) -> String {
        let safePort: UInt16 = (profile.connection.port > 0 && profile.connection.port <= 65535)
            ? UInt16(profile.connection.port)
            : HostAddressParser.defaultRDPPort
        let fullAddress = HostAddressParser.format(
            hostname: sanitizeSingleLine(profile.connection.hostname),
            port: safePort
        )
        let safeUser = sanitizeSingleLine(profile.connection.username)
        let screenModeId = (profile.display.mode == .windowed) ? 1 : 2
        let useMultimon = (profile.display.mode == .allMonitors) ? 1 : 0
        let audioMode: Int = switch profile.audio.outputMode {
        case .local: 0
        case .remote: 1
        case .none: 2
        }

        var lines: [String] = [
            "full address:s:\(fullAddress)",
            "username:s:\(safeUser)",
            "prompt for credentials:i:\(profile.connection.promptForCredentials ? 1 : 0)",
            "enablecredsspsupport:i:\(profile.connection.enableNLA ? 1 : 0)",
            "screen mode id:i:\(screenModeId)",
            "use multimon:i:\(useMultimon)",
            "desktopwidth:i:\(max(640, profile.display.width))",
            "desktopheight:i:\(max(480, profile.display.height))",
            "dynamic resolution:i:\(profile.display.dynamicResolution ? 1 : 0)",
            "session bpp:i:\(profile.display.colorDepth.rawValue)",
            "audiomode:i:\(audioMode)",
            "audiocapturemode:i:\(profile.audio.enableMicrophone ? 1 : 0)",
            "redirectclipboard:i:\(profile.resources.enableClipboard ? 1 : 0)",
            "networkautodetect:i:\(profile.experience.autoDetect ? 1 : 0)",
            "disable wallpaper:i:\(profile.experience.showWallpaper ? 0 : 1)",
            "allow font smoothing:i:\(profile.experience.fontSmoothing ? 1 : 0)",
            "disable full window drag:i:\(profile.experience.fullWindowDrag ? 0 : 1)",
            "disable menu anims:i:\(profile.experience.menuAnimations ? 0 : 1)",
            "bitmapcachepersistenable:i:\(profile.experience.persistentBitmapCache ? 1 : 0)"
        ]

        if !profile.resources.sharedFolders.isEmpty {
            let drives = profile.resources.sharedFolders.map { sanitizeSingleLine($0.path) }.joined(separator: ";")
            lines.append("drivestoredirect:s:\(drives)")
        }

        // Explicitly never write password / password 51 fields.
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    public static func parseRDPString(_ text: String, defaultName: String = "匯入的連線") throws -> ConnectionProfile {
        var profile = ConnectionProfile(name: defaultName.isEmpty ? "匯入的連線" : defaultName, group: "已匯入")

        // Strip UTF-8 / UTF-16 BOM (\u{FEFF}) so line 1 keys (e.g. `full address`) are never silently dropped.
        let cleanText = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text

        var parsedFields = 0
        var parsedUsername: String?
        var parsedDomain: String?
        var parsedScreenModeId: Int?
        var parsedUseMultimon: Bool?
        var parsedServerPort: Int?
        var fullAddressHadExplicitPort = false

        for rawLine in cleanText.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty,
                  let firstColon = line.firstIndex(of: ":"),
                  case let afterFirst = line.index(after: firstColon), afterFirst < line.endIndex,
                  let secondColon = line[afterFirst...].firstIndex(of: ":") else { continue }

            let key = line[..<firstColon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: secondColon)...])
            parsedFields += 1

            switch key {
            case "full address":
                if let parsed = HostAddressParser.parse(value) {
                    profile.connection.hostname = parsed.hostname
                    profile.connection.port = Int(parsed.port)
                    fullAddressHadExplicitPort = HostAddressParser.hasExplicitPort(value)
                    if profile.name == "匯入的連線" || profile.name.isEmpty {
                        profile.name = parsed.hostname
                    }
                }
            case "server port":
                if let port = Int(value), port > 0, port <= 65535 { parsedServerPort = port }
            case "username": parsedUsername = value
            case "domain": parsedDomain = value
            case "prompt for credentials": profile.connection.promptForCredentials = (Int(value) ?? 0) != 0
            case "enablecredsspsupport": profile.connection.enableNLA = (Int(value) ?? 1) != 0
            case "desktopwidth": if let w = Int(value), w >= 640 { profile.display.width = w }
            case "desktopheight": if let h = Int(value), h >= 480 { profile.display.height = h }
            case "screen mode id": parsedScreenModeId = Int(value)
            case "use multimon": parsedUseMultimon = (Int(value) ?? 0) != 0
            case "dynamic resolution": profile.display.dynamicResolution = (Int(value) ?? 1) != 0
            case "session bpp": if let bpp = Int(value), let depth = ColorDepth(rawValue: bpp) { profile.display.colorDepth = depth }
            case "audiomode":
                if let m = Int(value), let mode: AudioOutputMode = [0: .local, 1: .remote, 2: .none][m] {
                    profile.audio.outputMode = mode
                }
            case "audiocapturemode": profile.audio.enableMicrophone = (Int(value) ?? 0) != 0
            case "redirectclipboard": profile.resources.enableClipboard = (Int(value) ?? 1) != 0
            case "networkautodetect": profile.experience.autoDetect = (Int(value) ?? 1) != 0
            case "disable wallpaper": profile.experience.showWallpaper = (Int(value) ?? 0) == 0
            case "allow font smoothing": profile.experience.fontSmoothing = (Int(value) ?? 1) != 0
            case "disable full window drag": profile.experience.fullWindowDrag = (Int(value) ?? 0) == 0
            case "disable menu anims": profile.experience.menuAnimations = (Int(value) ?? 0) == 0
            case "bitmapcachepersistenable": profile.experience.persistentBitmapCache = (Int(value) ?? 1) != 0
            default: break // Deliberately ignore password / password 51 fields
            }
        }

        guard parsedFields > 0 else { throw CodecError.invalidFileContent }

        if !fullAddressHadExplicitPort, let serverPort = parsedServerPort {
            profile.connection.port = serverPort
        }

        if let username = parsedUsername {
            if let domain = parsedDomain, !domain.isEmpty, !username.contains("\\"), !username.contains("@") {
                profile.connection.username = "\(domain)\\\(username)"
            } else {
                profile.connection.username = username
            }
        } else if let domain = parsedDomain, !domain.isEmpty {
            profile.connection.username = "\(domain)\\"
        }

        if parsedUseMultimon == true {
            profile.display.mode = .allMonitors
        } else if let screenModeId = parsedScreenModeId {
            if screenModeId == 2 { profile.display.mode = .fullScreen }
            else if screenModeId == 1 { profile.display.mode = .windowed }
        }

        return profile
    }

    /// Correctly decodes UTF-16LE/BE (with or without BOM) and UTF-8 (with or without BOM).
    /// Prevents BOM-less UTF-16LE ASCII data (`f\0u\0l\0l\0`) from being mis-decoded as UTF-8 with embedded NULs!
    public static func decodeRDPText(from data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        // 1. Check explicit BOMs first
        if data.count >= 2 {
            let b0 = data[data.startIndex], b1 = data[data.startIndex + 1]
            if b0 == 0xFF && b1 == 0xFE { return String(data: data, encoding: .utf16LittleEndian) }
            if b0 == 0xFE && b1 == 0xFF { return String(data: data, encoding: .utf16BigEndian) }
        }
        if data.count >= 3,
           data[data.startIndex] == 0xEF, data[data.startIndex + 1] == 0xBB, data[data.startIndex + 2] == 0xBF {
            return String(data: data.dropFirst(3), encoding: .utf8)
        }
        // 2. Detect BOM-less UTF-16LE/BE via NUL byte parity on even-length payloads
        if data.count >= 4 && data.count % 2 == 0 {
            let samplePairs = min(data.count / 2, 64)
            var oddNuls = 0, evenNuls = 0
            for i in 0..<samplePairs {
                if data[data.startIndex + i * 2] == 0 { evenNuls += 1 }
                if data[data.startIndex + i * 2 + 1] == 0 { oddNuls += 1 }
            }
            if oddNuls >= samplePairs / 2 && evenNuls == 0 {
                return String(data: data, encoding: .utf16LittleEndian)
            }
            if evenNuls >= samplePairs / 2 && oddNuls == 0 {
                return String(data: data, encoding: .utf16BigEndian)
            }
        }
        return String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .utf16)
            ?? String(data: data, encoding: .utf16LittleEndian)
    }
}
