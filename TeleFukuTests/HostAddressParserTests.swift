import XCTest
@testable import TeleFuku

final class HostAddressParserTests: XCTestCase {
    func testIPv4DefaultPort() {
        let parsed = HostAddressParser.parse("192.168.1.50")
        XCTAssertEqual(parsed, ParsedHostAddress(hostname: "192.168.1.50", port: 3389))
    }

    func testIPv4CustomPort() {
        let parsed = HostAddressParser.parse("192.168.1.50:3390")
        XCTAssertEqual(parsed, ParsedHostAddress(hostname: "192.168.1.50", port: 3390))
    }

    func testFQDNWithCustomPortAndScheme() {
        let parsed = HostAddressParser.parse("rdp://workstation.corp.local:3395/")
        XCTAssertEqual(parsed, ParsedHostAddress(hostname: "workstation.corp.local", port: 3395))
    }

    func testIPv6BracketedWithPort() {
        let parsed = HostAddressParser.parse("[2001:db8::1]:3391")
        XCTAssertEqual(parsed, ParsedHostAddress(hostname: "2001:db8::1", port: 3391))
    }

    func testIPv6UnbracketedDefaultPort() {
        let parsed = HostAddressParser.parse("fe80::1")
        XCTAssertEqual(parsed, ParsedHostAddress(hostname: "fe80::1", port: 3389))
    }

    func testInvalidInputsReturnNil() {
        XCTAssertNil(HostAddressParser.parse(""))
        XCTAssertNil(HostAddressParser.parse("   "))
        XCTAssertNil(HostAddressParser.parse("192.168.1.50:99999"))
        XCTAssertNil(HostAddressParser.parse("192.168.1.50:0"))
        XCTAssertNil(HostAddressParser.parse("[2001:db8::1"))
    }

    func testCredentialParsingDomainBackslashUser() {
        let creds = HostAddressParser.parseCredentials("CORP\\alex.lin")
        XCTAssertEqual(creds, ParsedCredentials(domain: "CORP", username: "alex.lin"))
    }

    func testCredentialParsingUPN() {
        let creds = HostAddressParser.parseCredentials("alex.lin@corp.example.com")
        XCTAssertEqual(creds, ParsedCredentials(domain: "", username: "alex.lin@corp.example.com"))
    }
}
