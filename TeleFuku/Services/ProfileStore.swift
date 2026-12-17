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

    public var allGroups: [String] {
        let set = Set(profiles.map { $0.group.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        return set.sorted()
    }

    public func filteredProfiles(group: String?, searchText: String) -> [ConnectionProfile] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return profiles.filter { profile in
            if let group, !group.isEmpty, profile.group != group {
                return false
            }
            if query.isEmpty {
                return true
            }
            return profile.name.lowercased().contains(query)
                || profile.connection.hostname.lowercased().contains(query)
                || profile.connection.username.lowercased().contains(query)
                || profile.group.lowercased().contains(query)
        }
    }

    public func load() {
        guard FileManager.default.fileExists(atPath: storageURL.path) else {
            profiles = []
            return
        }
        do {
            let data = try Data(contentsOf: storageURL)
            let decoder = JSONDecoder()
            profiles = try decoder.decode([ConnectionProfile].self, from: data)
        } catch {
            lastError = "讀取連線設定檔失敗：\(error.localizedDescription)"
            profiles = []
        }
    }

    public func save() {
        do {
            let dir = storageURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(profiles)
            try data.write(to: storageURL, options: .atomic)
        } catch {
            lastError = "儲存連線設定檔失敗：\(error.localizedDescription)"
        }
    }

    public func upsert(_ profile: ConnectionProfile, password: String? = nil) {
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[index] = profile
        } else {
            profiles.append(profile)
        }
        if let password {
            do {
                try keychain.savePassword(password, for: profile.id)
            } catch {
                lastError = error.localizedDescription
            }
        }
        save()
    }

    public func duplicate(_ profile: ConnectionProfile) -> ConnectionProfile {
        let copy = profile.duplicated()
        profiles.append(copy)
        // Intentionally also copy stored password inside Keychain (still encrypted in Keychain, never plaintext)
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
            var uniqueItem = item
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
