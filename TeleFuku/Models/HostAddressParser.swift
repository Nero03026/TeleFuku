import Foundation

/// Parses host/port inputs (IPv4, IPv6, FQDN with optional `:port`) and Windows credentials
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

    /// Parses user input such as:
    /// - `192.168.1.50` -> host `192.168.1.50`, port `3389`
    /// - `192.168.1.50:3390` -> host `192.168.1.50`, port `3390`
    /// - `workstation.corp.local:3391` -> host `workstation.corp.local`, port `3391`
    /// - `[2001:db8::1]:3390` -> host `2001:db8::1`, port `3390`
    /// - `[2001:db8::1]` -> host `2001:db8::1`, port `3389`
    /// - `2001:db8::1` -> host `2001:db8::1`, port `3389`
    public static func parse(
        _ rawInput: String,
        fallbackPort: UInt16 = defaultRDPPort
    ) -> ParsedHostAddress? {
        guard fallbackPort > 0 else { return nil }
        var trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Strip optional rdp:// scheme if pasted by user
        if trimmed.lowercased().hasPrefix("rdp://") {
            trimmed = String(trimmed.dropFirst("rdp://".count))
            if trimmed.hasSuffix("/") {
                trimmed.removeLast()
            }
        }

        guard !trimmed.isEmpty else { return nil }

        // Case 1: Bracketed IPv6 e.g. [::1]:3390 or [fe80::1]
        if trimmed.hasPrefix("[") {
            guard let closeBracket = trimmed.firstIndex(of: "]") else {
                return nil
            }
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeBracket])
                .trimmingCharacters(in: .whitespaces)
            guard !host.isEmpty else { return nil }

            let remainder = String(trimmed[trimmed.index(after: closeBracket)...])
            if remainder.isEmpty {
                return ParsedHostAddress(hostname: host, port: fallbackPort)
            }
            guard remainder.hasPrefix(":"),
                  let port = UInt16(remainder.dropFirst()),
                  port > 0 else {
                return nil
            }
            return ParsedHostAddress(hostname: host, port: port)
        }

        // Case 2: Unbracketed IPv6 (contains more than one colon)
        let colonCount = trimmed.filter { $0 == ":" }.count
        if colonCount > 1 {
            guard isPlausibleIPv6Literal(trimmed) else { return nil }
            return ParsedHostAddress(hostname: trimmed, port: fallbackPort)
        }

        // Case 3: IPv4 or FQDN with optional :port
        if colonCount == 1, let colonIndex = trimmed.lastIndex(of: ":") {
            let host = String(trimmed[..<colonIndex]).trimmingCharacters(in: .whitespaces)
            let portPart = String(trimmed[trimmed.index(after: colonIndex)...])
                .trimmingCharacters(in: .whitespaces)
            guard !host.isEmpty else { return nil }
            guard let port = UInt16(portPart), port > 0 else {
                return nil
            }
            return ParsedHostAddress(hostname: host, port: port)
        }

        return ParsedHostAddress(hostname: trimmed, port: fallbackPort)
    }

    private static func isPlausibleIPv6Literal(_ host: String) -> Bool {
        // Optional zone identifier e.g. fe80::1%en0
        let addressPart: Substring
        if let pct = host.firstIndex(of: "%") {
            let zone = host[host.index(after: pct)...]
            guard !zone.isEmpty, !zone.contains(where: { $0.isWhitespace }) else { return false }
            addressPart = host[..<pct]
        } else {
            addressPart = host[...]
        }
        guard !addressPart.isEmpty else { return false }
        return addressPart.unicodeScalars.allSatisfy { scalar in
            (scalar >= "0" && scalar <= "9")
                || (scalar >= "a" && scalar <= "f")
                || (scalar >= "A" && scalar <= "F")
                || scalar == ":"
                || scalar == "."
        }
    }

    /// Formats hostname and port back into a compact display string.
    public static func format(hostname: String, port: UInt16) -> String {
        let isIPv6 = hostname.contains(":")
        if port == defaultRDPPort {
            return hostname
        }
        return isIPv6 ? "[\(hostname)]:\(port)" : "\(hostname):\(port)"
    }

    /// Splits Windows usernames in either `DOMAIN\User` or `user@domain.com` (UPN) format.
    /// For UPN (`user@domain.com`), FreeRDP expects empty domain and full UPN as username so
    /// NLA / Kerberos / NTLMv2 handles UPN properly.
    public static func parseCredentials(_ rawUsername: String) -> ParsedCredentials {
        let trimmed = rawUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        if let slashIndex = trimmed.firstIndex(of: "\\") {
            let domain = String(trimmed[..<slashIndex])
            let user = String(trimmed[trimmed.index(after: slashIndex)...])
            return ParsedCredentials(domain: domain, username: user)
        }
        return ParsedCredentials(domain: "", username: trimmed)
    }
}
