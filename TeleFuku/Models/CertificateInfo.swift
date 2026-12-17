import Foundation

/// Represents an untrusted or changed TLS server certificate encountered during RDP handshake.
public struct CertificateInfo: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let host: String
    public let port: UInt16
    public let commonName: String
    public let subject: String
    public let issuer: String
    public let fingerprint: String
    public let oldFingerprint: String?
    public let isChanged: Bool

    public init(
        host: String,
        port: UInt16,
        commonName: String,
        subject: String,
        issuer: String,
        fingerprint: String,
        oldFingerprint: String? = nil,
        isChanged: Bool = false
    ) {
        self.host = host
        self.port = port
        self.commonName = commonName
        self.subject = subject
        self.issuer = issuer
        self.fingerprint = fingerprint
        self.oldFingerprint = oldFingerprint
        self.isChanged = isChanged
    }

    public var hostKey: String {
        "\(host.lowercased()):\(port)"
    }
}

public enum CertificateTrustDecision: Int, Sendable {
    case reject = 0
    case acceptTemporarily = 2
    case acceptPermanently = 1
}
