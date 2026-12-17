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

    // MARK: - Unified File Operations

    public static func importProfiles(from url: URL) throws -> [ConnectionProfile] {
        let ext = url.pathExtension.lowercased()
        let data = try Data(contentsOf: url)
        switch ext {
        case "json":
            return try decodeJSON(data)
        case "rdp":
            guard let text = decodeRDPText(from: data) else {
                throw CodecError.invalidFileContent
            }
            let fallbackName = url.deletingPathExtension().lastPathComponent
            let profile = try parseRDPString(text, defaultName: fallbackName)
            return [profile]
        default:
            throw CodecError.unsupportedFormat(ext)
        }
    }

    public static func exportProfile(_ profile: ConnectionProfile, to url: URL) throws {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "json":
            let data = try encodeJSON(profile)
            try data.write(to: url, options: .atomic)
        case "rdp":
            let rdpText = formatRDPString(profile)
            guard let data = rdpText.data(using: .utf8) else {
                throw CodecError.invalidFileContent
            }
            try data.write(to: url, options: .atomic)
        default:
            throw CodecError.unsupportedFormat(ext)
        }
    }

    // MARK: - JSON Codec (No Password)

    public static func encodeJSON(_ profile: ConnectionProfile) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(profile)
    }

    public static func decodeJSON(_ data: Data) throws -> [ConnectionProfile] {
        let decoder = JSONDecoder()
        if let single = try? decoder.decode(ConnectionProfile.self, from: data) {
            return [single]
        }
        if let list = try? decoder.decode([ConnectionProfile].self, from: data) {
            return list
        }
        throw CodecError.invalidFileContent
    }

    // MARK: - Microsoft .rdp Text Codec (No Password)

    public static func formatRDPString(_ profile: ConnectionProfile) -> String {
        let fullAddress = HostAddressParser.format(
            hostname: profile.connection.hostname,
            port: UInt16(clamping: profile.connection.port)
        )
        let screenModeId: Int = (profile.display.mode == .windowed) ? 1 : 2
        let useMultimon: Int = (profile.display.mode == .allMonitors) ? 1 : 0
        let audioMode: Int = {
            switch profile.audio.outputMode {
            case .local: return 0
            case .remote: return 1
            case .none: return 2
            }
        }()

        var lines: [String] = [
            "full address:s:\(fullAddress)",
            "username:s:\(profile.connection.username)",
            "prompt for credentials:i:\(profile.connection.promptForCredentials ? 1 : 0)",
            "enablecredsspsupport:i:\(profile.connection.enableNLA ? 1 : 0)",
            "screen mode id:i:\(screenModeId)",
            "use multimon:i:\(useMultimon)",
            "desktopwidth:i:\(profile.display.width)",
            "desktopheight:i:\(profile.display.height)",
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
            let drives = profile.resources.sharedFolders.map { $0.path }.joined(separator: ";")
            lines.append("drivestoredirect:s:\(drives)")
        }

        // Explicitly never write password / password 51 fields.
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    public static func parseRDPString(_ text: String, defaultName: String = "匯入的連線") throws -> ConnectionProfile {
        var profile = ConnectionProfile(name: defaultName.isEmpty ? "匯入的連線" : defaultName, group: "已匯入")

        let lines = text.components(separatedBy: .newlines)
        var parsedFields = 0
        var parsedUsername: String?
        var parsedDomain: String?
        var parsedScreenModeId: Int?
        var parsedUseMultimon: Bool?
        var parsedServerPort: Int?
        var fullAddressHadExplicitPort = false

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            // Format: key:type:value (e.g. full address:s:192.168.1.50:3390)
            guard let firstColon = line.firstIndex(of: ":") else { continue }
            let afterFirst = line.index(after: firstColon)
            guard afterFirst < line.endIndex,
                  let secondColon = line[afterFirst...].firstIndex(of: ":") else {
                continue
            }

            let key = String(line[..<firstColon]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: secondColon)...])
            parsedFields += 1

            switch key {
            case "full address":
                if let parsed = HostAddressParser.parse(value) {
                    profile.connection.hostname = parsed.hostname
                    profile.connection.port = Int(parsed.port)
                    let trimmedVal = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    fullAddressHadExplicitPort = (trimmedVal.contains("]:") || (trimmedVal.filter { $0 == ":" }.count == 1))
                    if profile.name == "匯入的連線" || profile.name.isEmpty {
                        profile.name = parsed.hostname
                    }
                }
            case "server port":
                if let port = Int(value), port > 0, port <= 65535 {
                    parsedServerPort = port
                }
            case "username":
                parsedUsername = value
            case "domain":
                parsedDomain = value
            case "prompt for credentials":
                profile.connection.promptForCredentials = (Int(value) ?? 0) != 0
            case "enablecredsspsupport":
                profile.connection.enableNLA = (Int(value) ?? 1) != 0
            case "desktopwidth":
                if let w = Int(value), w >= 640 { profile.display.width = w }
            case "desktopheight":
                if let h = Int(value), h >= 480 { profile.display.height = h }
            case "screen mode id":
                parsedScreenModeId = Int(value)
            case "use multimon":
                parsedUseMultimon = (Int(value) ?? 0) != 0
            case "dynamic resolution":
                profile.display.dynamicResolution = (Int(value) ?? 1) != 0
            case "session bpp":
                if let bpp = Int(value), let depth = ColorDepth(rawValue: bpp) {
                    profile.display.colorDepth = depth
                }
            case "audiomode":
                switch Int(value) {
                case 0: profile.audio.outputMode = .local
                case 1: profile.audio.outputMode = .remote
                case 2: profile.audio.outputMode = .none
                default: break
                }
            case "audiocapturemode":
                profile.audio.enableMicrophone = (Int(value) ?? 0) != 0
            case "redirectclipboard":
                profile.resources.enableClipboard = (Int(value) ?? 1) != 0
            case "networkautodetect":
                profile.experience.autoDetect = (Int(value) ?? 1) != 0
            case "disable wallpaper":
                profile.experience.showWallpaper = (Int(value) ?? 0) == 0
            case "allow font smoothing":
                profile.experience.fontSmoothing = (Int(value) ?? 1) != 0
            case "disable full window drag":
                profile.experience.fullWindowDrag = (Int(value) ?? 0) == 0
            case "disable menu anims":
                profile.experience.menuAnimations = (Int(value) ?? 0) == 0
            case "bitmapcachepersistenable":
                profile.experience.persistentBitmapCache = (Int(value) ?? 1) != 0
            default:
                // Deliberately ignore password / password 51 fields
                break
            }
        }

        guard parsedFields > 0 else {
            throw CodecError.invalidFileContent
        }

        if !fullAddressHadExplicitPort, let serverPort = parsedServerPort {
            profile.connection.port = serverPort
        }

        // Order-independent resolution for coupled RDP fields (domain+username, use multimon+screen mode id)
        if let username = parsedUsername {
            if let domain = parsedDomain, !domain.isEmpty,
               !username.contains("\\"), !username.contains("@") {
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
            if screenModeId == 2 {
                profile.display.mode = .fullScreen
            } else if screenModeId == 1 {
                profile.display.mode = .windowed
            }
        }

        return profile
    }

    private static func decodeRDPText(from data: Data) -> String? {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if let utf16 = String(data: data, encoding: .utf16) {
            return utf16
        }
        if let utf16LE = String(data: data, encoding: .utf16LittleEndian) {
            return utf16LE
        }
        return nil
    }
}
