import XCTest
@testable import TeleFuku

final class RDPFileCodecTests: XCTestCase {
    func testRDPRoundTripExcludesPassword() throws {
        let original = ConnectionProfile(
            name: "DevBox",
            group: "Engineering",
            connection: ConnectionSettings(
                hostname: "10.0.2.15",
                port: 3390,
                username: "CORP\\dev",
                promptForCredentials: false,
                enableNLA: true,
                verifyCertificate: true
            ),
            display: DisplaySettings(
                mode: .fullScreen,
                width: 2560,
                height: 1440,
                dynamicResolution: true,
                retinaOptimization: true,
                colorDepth: .highColor24
            ),
            audio: AudioSettings(outputMode: .remote, enableMicrophone: true),
            resources: ResourcesSettings(enableClipboard: true, sharedFolders: []),
            experience: ExperienceSettings(
                preset: .wan,
                autoDetect: false,
                enableHardwareDecoding: true,
                showWallpaper: false,
                fontSmoothing: true,
                fullWindowDrag: false,
                menuAnimations: false,
                persistentBitmapCache: true
            )
        )

        let rdpText = RDPFileCodec.formatRDPString(original)
        XCTAssertFalse(rdpText.lowercased().contains("password"))
        XCTAssertTrue(rdpText.contains("full address:s:10.0.2.15:3390"))
        XCTAssertTrue(rdpText.contains("session bpp:i:24"))
        XCTAssertTrue(rdpText.contains("audiomode:i:1"))
        XCTAssertTrue(rdpText.contains("audiocapturemode:i:1"))

        let parsed = try RDPFileCodec.parseRDPString(rdpText, defaultName: "DevBox")
        XCTAssertEqual(parsed.connection.hostname, "10.0.2.15")
        XCTAssertEqual(parsed.connection.port, 3390)
        XCTAssertEqual(parsed.connection.username, "CORP\\dev")
        XCTAssertEqual(parsed.display.mode, .fullScreen)
        XCTAssertEqual(parsed.display.width, 2560)
        XCTAssertEqual(parsed.display.height, 1440)
        XCTAssertEqual(parsed.display.colorDepth, .highColor24)
        XCTAssertEqual(parsed.audio.outputMode, .remote)
        XCTAssertTrue(parsed.audio.enableMicrophone)
        XCTAssertFalse(parsed.experience.showWallpaper)
    }

    func testJSONExportContainsNoPasswordField() throws {
        let profile = ConnectionProfile(name: "Prod", connection: ConnectionSettings(hostname: "prod.local"))
        let data = try RDPFileCodec.encodeJSON(profile)
        let jsonString = String(data: data, encoding: .utf8) ?? ""
        XCTAssertFalse(jsonString.lowercased().contains("\"password\""))
    }
}
