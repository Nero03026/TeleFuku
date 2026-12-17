import Foundation
import Security

/// Isolates sensitive RDP passwords in macOS Keychain via Security.framework,
/// indexed by ConnectionProfile UUID (`kSecAttrAccount`).
/// Never writes passwords to plaintext files; clears temporary buffers via `memset_s`.
public final class KeychainService: @unchecked Sendable {
    public static let shared = KeychainService()

    private let serviceName: String

    public init(serviceName: String = "com.telefuku.client.credentials") {
        self.serviceName = serviceName
    }

    public enum KeychainError: LocalizedError {
        case unhandledError(OSStatus)
        case encodingFailed

        public var errorDescription: String? {
            switch self {
            case .encodingFailed:
                return "無法編碼密碼資料。"
            case let .unhandledError(status):
                if let message = SecCopyErrorMessageString(status, nil) as String? {
                    return "Keychain 存取失敗 (\(status))：\(message)"
                }
                return "Keychain 存取失敗 (OSStatus: \(status))"
            }
        }
    }

    /// Saves or updates the password for a given profile UUID.
    /// If `password` is empty, deletes any existing Keychain item for that profile.
    public func savePassword(_ password: String, for profileID: UUID) throws {
        if password.isEmpty {
            try deletePassword(for: profileID)
            return
        }

        var passwordBytes = Array(password.utf8)
        defer {
            Self.wipe(&passwordBytes)
        }
        let passwordData = Data(passwordBytes)

        let account = profileID.uuidString
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]

        let attributesToUpdate: [String: Any] = [
            kSecValueData as String: passwordData,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked
        ]

        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributesToUpdate as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }

        if updateStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = passwordData
            addQuery[kSecAttrLabel as String] = "TeleFuku Credential (\(account))"
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw KeychainError.unhandledError(addStatus)
            }
            return
        }

        throw KeychainError.unhandledError(updateStatus)
    }

    /// Retrieves the stored password for a profile UUID, or `nil` if none exists.
    public func loadPassword(for profileID: UUID) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: profileID.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.unhandledError(status)
        }
        guard let data = item as? Data else {
            return nil
        }
        var bytes = Array(data)
        defer {
            Self.wipe(&bytes)
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    public func hasPassword(for profileID: UUID) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: profileID.uuidString,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess
    }

    public func deletePassword(for profileID: UUID) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: profileID.uuidString
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unhandledError(status)
        }
    }

    /// Securely overwrites a byte array with zeros using `memset_s` (C11 Annex K / macOS).
    public static func wipe(_ bytes: inout [UInt8]) {
        guard !bytes.isEmpty else { return }
        let count = bytes.count
        bytes.withUnsafeMutableBytes { rawBuffer in
            if let base = rawBuffer.baseAddress {
                _ = memset_s(base, count, 0, count)
            }
        }
    }
}
