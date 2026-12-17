import Darwin
import Foundation

/// Parses host/port inputs (IPv4, RFC-4291 IPv6, FQDN with optional `:port`) and Windows credentials
/// (`DOMAIN\User` and `user@domain.com`).
public struct ParsedHostAddress: Equatable, Sendable {
    public let hostname: String
    public let port: UInt16

    public init(hostname: String, port: UInt16) {
        self.hostname = hostname
        self.port = port
    }
}

public struct ParsedCredentials: Equatable, Sendable {
    public let domain: String
    public let username: String

    public init(domain: String, username: String) {
        self.domain = domain
        self.username = username
    }
}

public enum HostAddressParser {
    public static let defaultRDPPort: UInt16 = 3389

    /// Parses user input such as `192.168.1.50`, `192.168.1.50:3390`, `host.local:3391`,
    /// `[2001:db8::1]:3390`, `[2001:db8::1]`, or `2001:db8::1` (with optional `rdp://` prefix).
    public static func parse(
        _ rawInput: String,
        fallbackPort: UInt16 = defaultRDPPort
    ) -> ParsedHostAddress? {
        guard fallbackPort > 0 else { return nil }
        var trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Strip optional rdp:// scheme and trailing slashes
        if trimmed.lowercased().hasPrefix("rdp://") {
            trimmed = String(trimmed.dropFirst(6))
            while trimmed.hasSuffix("/") { trimmed.removeLast() }
        }
        guard !trimmed.isEmpty else { return nil }

        // Case 1: Bracketed IPv6 e.g. [::1]:3390 or [fe80::1%en0]
        if trimmed.hasPrefix("[") {
            guard let closeBracket = trimmed.firstIndex(of: "]") else { return nil }
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeBracket])
                .trimmingCharacters(in: .whitespaces)
            guard isValidIPv6Literal(host) else { return nil }

            let remainder = String(trimmed[trimmed.index(after: closeBracket)...])
            if remainder.isEmpty {
                return ParsedHostAddress(hostname: host, port: fallbackPort)
            }
            guard remainder.hasPrefix(":"),
                  let port = UInt16(remainder.dropFirst().trimmingCharacters(in: .whitespaces)),
                  port > 0 else {
                return nil
            }
            return ParsedHostAddress(hostname: host, port: port)
        }

        // Case 2: Unbracketed IPv6 (contains more than one colon) — strict RFC-4291 check via inet_pton
        let colonCount = trimmed.reduce(into: 0) { if $1 == ":" { $0 += 1 } }
        if colonCount > 1 {
            guard isValidIPv6Literal(trimmed) else { return nil }
            return ParsedHostAddress(hostname: trimmed, port: fallbackPort)
        }

        // Case 3: IPv4 or FQDN with optional :port
        if colonCount == 1, let colonIndex = trimmed.lastIndex(of: ":") {
            let host = String(trimmed[..<colonIndex]).trimmingCharacters(in: .whitespaces)
            let portPart = String(trimmed[trimmed.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
            guard isValidHostToken(host), let port = UInt16(portPart), port > 0 else { return nil }
            return ParsedHostAddress(hostname: host, port: port)
        }

        guard isValidHostToken(trimmed) else { return nil }
        return ParsedHostAddress(hostname: trimmed, port: fallbackPort)
    }

    /// Returns true if `rawInput` specifies an explicit `:port` suffix (ignoring `rdp://` scheme and bare IPv6 colons).
    public static func hasExplicitPort(_ rawInput: String) -> Bool {
        var trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("rdp://") {
            trimmed = String(trimmed.dropFirst(6))
            while trimmed.hasSuffix("/") { trimmed.removeLast() }
        }
        if trimmed.hasPrefix("[") {
            return trimmed.contains("]:")
        }
        return trimmed.reduce(into: 0) { if $1 == ":" { $0 += 1 } } == 1
    }

    /// Strict RFC-4291 IPv6 validation (with optional RFC-6874 `%zoneID`) using POSIX `inet_pton`.
    public static func isValidIPv6Literal(_ host: String) -> Bool {
        let addressPart: String
        if let pct = host.firstIndex(of: "%") {
            let zone = host[host.index(after: pct)...]
            guard !zone.isEmpty,
                  zone.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value < 0x7F && $0 != "/" && $0 != "%" }) else {
                return false
            }
            addressPart = String(host[..<pct])
        } else {
            addressPart = host
        }
        guard !addressPart.isEmpty else { return false }
        var addr = in6_addr()
        return addressPart.withCString { inet_pton(AF_INET6, $0, &addr) == 1 }
    }

    private static func isValidHostToken(_ host: String) -> Bool {
        guard !host.isEmpty else { return false }
        return host.unicodeScalars.allSatisfy { scalar in
            scalar.value > 0x20 && scalar.value != 0x7F
                && scalar != "/" && scalar != "\\" && scalar != ":" && scalar != "[" && scalar != "]"
        }
    }

    /// Formats hostname and port back into a compact display string.
    public static func format(hostname: String, port: UInt16) -> String {
        let isIPv6 = hostname.contains(":")
        if port == defaultRDPPort { return hostname }
        return isIPv6 ? "[\(hostname)]:\(port)" : "\(hostname):\(port)"
    }

    /// Splits Windows usernames in either `DOMAIN\User` or `user@domain.com` (UPN) format.
    public static func parseCredentials(_ rawUsername: String) -> ParsedCredentials {
        let trimmed = rawUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        if let slashIndex = trimmed.firstIndex(of: "\\") {
            return ParsedCredentials(
                domain: String(trimmed[..<slashIndex]),
                username: String(trimmed[trimmed.index(after: slashIndex)...])
            )
        }
        return ParsedCredentials(domain: "", username: trimmed)
    }
}
