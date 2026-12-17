import XCTest
@testable import TeleFuku

final class ConnectionProfileTests: XCTestCase {
    /// Verifies full compatibility with the persisted ConnectionProfile JSON schema.
    func testDecodeSpecSection4JSONSchema() throws {
        let specJSON = """
        {
          "id": "550e8400-e29b-41d4-a716-446655440000",
          "name": "公司研發工作站",
          "group": "辦公環境",
          "connection": {
            "hostname": "192.168.10.25",
            "port": 3389,
            "username": "CORP\\\\alex.lin",
            "promptForCredentials": false
          },
          "display": {
            "mode": "windowed",
            "width": 2560,
            "height": 1440,
            "dynamicResolution": true,
            "retinaOptimization": true,
            "colorDepth": 32
          },
          "audio": {
            "outputMode": "local",
            "enableMicrophone": false
          },
          "keyboard": {
            "mapCommandToCtrl": true,
            "captureSystemShortcuts": true
          },
          "resources": {
            "enableClipboard": true,
            "sharedFolders": [
              {
                "alias": "MacDownloads",
                "path": "/Users/alex/Downloads",
                "readOnly": false,
                "bookmarkDataBase64": "Ym9va21hcms="
              }
            ]
          },
          "experience": {
            "preset": "lan",
            "enableHardwareDecoding": true,
            "showWallpaper": true,
            "fontSmoothing": true,
            "fullWindowDrag": true,
            "menuAnimations": false,
            "persistentBitmapCache": true
          }
        }
        """.data(using: .utf8)!

        let profile = try JSONDecoder().decode(ConnectionProfile.self, from: specJSON)
        XCTAssertEqual(profile.id.uuidString.lowercased(), "550e8400-e29b-41d4-a716-446655440000")
        XCTAssertEqual(profile.name, "公司研發工作站")
        XCTAssertEqual(profile.group, "辦公環境")
        XCTAssertEqual(profile.connection.hostname, "192.168.10.25")
        XCTAssertEqual(profile.connection.port, 3389)
        XCTAssertEqual(profile.connection.username, "CORP\\alex.lin")
        XCTAssertEqual(profile.display.mode, .windowed)
        XCTAssertEqual(profile.display.width, 2560)
        XCTAssertEqual(profile.display.height, 1440)
        XCTAssertEqual(profile.display.colorDepth, .trueColor32)
        XCTAssertEqual(profile.audio.outputMode, .local)
        XCTAssertEqual(profile.resources.sharedFolders.count, 1)
        XCTAssertEqual(profile.resources.sharedFolders.first?.alias, "MacDownloads")
        XCTAssertEqual(profile.experience.preset, .lan)
        XCTAssertTrue(profile.experience.enableHardwareDecoding)
        XCTAssertFalse(profile.experience.menuAnimations)
    }

    func testKeychainBufferWipeZerosMemory() {
        var secretBytes = Array("SuperSecretPassword123!".utf8)
        KeychainService.wipe(&secretBytes)
        XCTAssertTrue(secretBytes.allSatisfy { $0 == 0 })
    }

    func testGraphicsCodecModePresetsAndLegacyMigration() throws {
        var exp = ExperienceSettings()
        XCTAssertEqual(exp.graphicsCodecMode, .avc420, "Default codec mode should prefer low-bandwidth H.264 4:2:0")

        exp.applyPreset(.lan)
        XCTAssertEqual(exp.graphicsCodecMode, .avc444)
        XCTAssertTrue(exp.preferAVC444)

        exp.applyPreset(.wan)
        XCTAssertEqual(exp.graphicsCodecMode, .avc420)
        XCTAssertFalse(exp.preferAVC444)

        // Round-trip encode/decode with explicit graphicsCodecMode
        let encoded = try JSONEncoder().encode(exp)
        let decoded = try JSONDecoder().decode(ExperienceSettings.self, from: encoded)
        XCTAssertEqual(decoded.graphicsCodecMode, .avc420)

        // Legacy JSON containing only preferAVC444=true should migrate to .avc444
        let legacyTrueJSON = """
        {"preset":"wan","enableHardwareDecoding":true,"preferAVC444":true}
        """.data(using: .utf8)!
        let legacyTrue = try JSONDecoder().decode(ExperienceSettings.self, from: legacyTrueJSON)
        XCTAssertEqual(legacyTrue.graphicsCodecMode, .avc444)

        // Legacy JSON containing only preferAVC444=false should migrate to .progressive
        let legacyFalseJSON = """
        {"preset":"wan","enableHardwareDecoding":true,"preferAVC444":false}
        """.data(using: .utf8)!
        let legacyFalse = try JSONDecoder().decode(ExperienceSettings.self, from: legacyFalseJSON)
        XCTAssertEqual(legacyFalse.graphicsCodecMode, .progressive)
    }
}
