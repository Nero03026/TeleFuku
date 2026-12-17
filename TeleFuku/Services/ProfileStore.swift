import Foundation
import Observation

/// Manages persistence and CRUD operations for ConnectionProfiles in
/// `~/Library/Application Support/TeleFuku/profiles.json`.
@MainActor
@Observable
public final class ProfileStore {
    public private(set) var profiles: [ConnectionProfile] = []
    public var lastError: String?

    private let storageURL: URL
    private let keychain: KeychainService

    public init(storageURL: URL? = nil, keychain: KeychainService = .shared) {
        self.keychain = keychain
        if let customURL = storageURL {
            self.storageURL = customURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let folder = appSupport.appendingPathComponent("TeleFuku", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            self.storageURL = folder.appendingPathComponent("profiles.json")
        }
        load()
    }

    /// Single-pass O(N) group frequency map (replaces repeated O(G×N) filtering in Sidebar).
    public func groupSummary() -> (groups: [String], counts: [String: Int]) {
        var counts: [String: Int] = [:]
        counts.reserveCapacity(8)
        for profile in profiles {
            let g = profile.normalizedGroup
            if !g.isEmpty { counts[g, default: 0] += 1 }
        }
        return (counts.keys.sorted(), counts)
    }

    public var allGroups: [String] {
        groupSummary().groups
    }

    public func filteredProfiles(group: String?, searchText: String) -> [ConnectionProfile] {
        let targetGroup = group?.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return profiles.filter { profile in
            if let targetGroup, !targetGroup.isEmpty, profile.normalizedGroup != targetGroup {
                return false
            }
            if query.isEmpty { return true }
            return profile.name.lowercased().contains(query)
                || profile.connection.hostname.lowercased().contains(query)
                || profile.connection.username.lowercased().contains(query)
                || profile.normalizedGroup.lowercased().contains(query)
        }
    }

    public func load() {
        guard FileManager.default.fileExists(atPath: storageURL.path) else {
            profiles = []
            return
        }
        do {
            let data = try Data(contentsOf: storageURL)
            profiles = try JSONDecoder().decode([ConnectionProfile].self, from: data)
        } catch {
            lastError = "讀取連線設定檔失敗：\(error.localizedDescription)"
            profiles = []
        }
    }

    public func save() {
        do {
            try FileManager.default.createDirectory(at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(profiles).write(to: storageURL, options: .atomic)
        } catch {
            lastError = "儲存連線設定檔失敗：\(error.localizedDescription)"
        }
    }

    public func upsert(_ profile: ConnectionProfile, password: String? = nil) {
        let clean = profile.normalized()
        if let index = profiles.firstIndex(where: { $0.id == clean.id }) {
            profiles[index] = clean
        } else {
            profiles.append(clean)
        }
        if let password {
            do {
                try keychain.savePassword(password, for: clean.id)
            } catch {
                lastError = error.localizedDescription
            }
        }
        save()
    }

    public func duplicate(_ profile: ConnectionProfile) -> ConnectionProfile {
        let copy = profile.duplicated()
        profiles.append(copy)
        if let existingPassword = try? keychain.loadPassword(for: profile.id), !existingPassword.isEmpty {
            try? keychain.savePassword(existingPassword, for: copy.id)
        }
        save()
        return copy
    }

    public func delete(_ profile: ConnectionProfile) {
        profiles.removeAll { $0.id == profile.id }
        try? keychain.deletePassword(for: profile.id)
        save()
    }

    public func password(for profile: ConnectionProfile) -> String {
        (try? keychain.loadPassword(for: profile.id)) ?? ""
    }

    public func importProfiles(from url: URL) throws -> [ConnectionProfile] {
        let imported = try RDPFileCodec.importProfiles(from: url)
        for item in imported {
            var uniqueItem = item.normalized()
            if profiles.contains(where: { $0.id == uniqueItem.id }) {
                uniqueItem.id = UUID()
            }
            profiles.append(uniqueItem)
        }
        save()
        return imported
    }

    public func exportProfile(_ profile: ConnectionProfile, to url: URL) throws {
        try RDPFileCodec.exportProfile(profile, to: url)
    }
}
