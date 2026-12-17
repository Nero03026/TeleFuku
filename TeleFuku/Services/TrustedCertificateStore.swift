import Foundation
import Observation

/// Stores permanently trusted self-signed TLS server certificates keyed by `host:port`.
public struct TrustedCertificateRecord: Identifiable, Codable, Hashable, Sendable {
    public var id: String { hostKey }
    public let hostKey: String
    public let commonName: String
    public let issuer: String
    public let fingerprint: String
    public let trustedAt: Date

    public init(hostKey: String, commonName: String, issuer: String, fingerprint: String, trustedAt: Date = Date()) {
        self.hostKey = hostKey
        self.commonName = commonName
        self.issuer = issuer
        self.fingerprint = fingerprint
        self.trustedAt = trustedAt
    }
}

@MainActor
@Observable
public final class TrustedCertificateStore {
    public static let shared = TrustedCertificateStore()

    public private(set) var records: [TrustedCertificateRecord] = []

    private let storageURL: URL

    public init(storageURL: URL? = nil) {
        if let customURL = storageURL {
            self.storageURL = customURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let folder = appSupport.appendingPathComponent("TeleFuku", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            self.storageURL = folder.appendingPathComponent("trusted_certs.json")
        }
        load()
    }

    public func isTrusted(hostKey: String, fingerprint: String) -> Bool {
        records.contains { $0.hostKey == hostKey && $0.fingerprint == fingerprint }
    }

    public func existingFingerprint(for hostKey: String) -> String? {
        records.first { $0.hostKey == hostKey }?.fingerprint
    }

    public func trust(_ cert: CertificateInfo) {
        records.removeAll { $0.hostKey == cert.hostKey }
        records.append(TrustedCertificateRecord(
            hostKey: cert.hostKey,
            commonName: cert.commonName,
            issuer: cert.issuer,
            fingerprint: cert.fingerprint
        ))
        save()
    }

    public func remove(_ record: TrustedCertificateRecord) {
        records.removeAll { $0.hostKey == record.hostKey }
        save()
    }

    public func removeAll() {
        records.removeAll()
        save()
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: storageURL.path),
              let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode([TrustedCertificateRecord].self, from: data) else {
            records = []
            return
        }
        records = decoded
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(records) {
            try? data.write(to: storageURL, options: .atomic)
        }
    }
}
