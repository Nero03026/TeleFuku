import Metal
import XCTest
@testable import TeleFuku

final class RuntimeIntegrationTests: XCTestCase {
    func testFreeRDPLibraryLinksAndReportsVersion() {
        let version = TeleFukuClientBridge.freeRDPVersionString()
        XCTAssertFalse(version.isEmpty, "libfreerdp3 should report a valid runtime version string")
        XCTAssertTrue(version.hasPrefix("3."), "Expected FreeRDP 3.x, got \(version)")
    }

    func testStaticOpenSSLBuiltInMD4WorksWithoutExternalLegacyModule() {
        XCTAssertTrue(
            TeleFukuClientBridge.verifyBuiltInMD4SelfTest(),
            "Static OpenSSL built-in legacy MD4 provider must succeed for NTLMv2 inside App Sandbox"
        )
    }

    func testMetalFrameRendererInitializesAndUploadsDirtyRect() {
        guard MTLCreateSystemDefaultDevice() != nil else {
            return
        }
        let renderer = MetalFrameRenderer()
        XCTAssertNotNil(renderer, "MetalFrameRenderer should compile Shaders.msl and create pipeline state")

        let width = 64
        let height = 64
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0xFF, count: bytesPerRow * height)
        buffer.withUnsafeBytes { raw in
            renderer?.updateFramebuffer(
                baseAddress: raw.baseAddress!,
                width: width,
                height: height,
                bytesPerRow: bytesPerRow,
                dirtyRect: CGRect(x: 8, y: 8, width: 16, height: 16)
            )
        }
        XCTAssertEqual(renderer?.currentFramebufferSize, CGSize(width: width, height: height))

        // Verify coordinate conversion (macOS bottom-left -> RDP top-left)
        let topLeftViewPoint = CGPoint(x: 0, y: 100)
        let remotePt = renderer?.convertViewPointToRemote(topLeftViewPoint, viewBounds: CGRect(x: 0, y: 0, width: 100, height: 100))
        XCTAssertEqual(remotePt, CGPoint(x: 0, y: 0))
    }

    @MainActor
    func testProfileStorePersistenceAndDuplicateDelete() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("telefuku_test_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let store = ProfileStore(storageURL: tempURL)
        let profile = ConnectionProfile(
            name: "QA Server",
            group: "Staging",
            connection: ConnectionSettings(hostname: "10.1.2.3", port: 3390, username: "CORP\\qa")
        )
        store.upsert(profile)
        XCTAssertEqual(store.profiles.count, 1)

        let copy = store.duplicate(profile)
        XCTAssertEqual(store.profiles.count, 2)
        XCTAssertNotEqual(copy.id, profile.id)

        // Reload from disk and verify persistence
        let reloaded = ProfileStore(storageURL: tempURL)
        XCTAssertEqual(reloaded.profiles.count, 2)
        XCTAssertEqual(reloaded.filteredProfiles(group: "Staging", searchText: "10.1.2.3").count, 2)

        reloaded.delete(copy)
        XCTAssertEqual(reloaded.profiles.count, 1)
    }

    /// Regression test verifying `freerdp_register_addin_provider` is properly registered so
    /// PreConnect + virtual channel loading succeeds and reaches actual TCP connection.
    func testBridgePassesPreConnectAndAttemptsTCPConnection() {
        final class TestDelegate: NSObject, TeleFukuClientBridgeDelegate {
            let exp: XCTestExpectation
            var lastCode: UInt32 = 0
            var lastMessage: String?

            init(exp: XCTestExpectation) { self.exp = exp }

            func rdpBridgeDidConnect(_ bridge: Any, width: Int32, height: Int32, colorDepth: Int32) {}
            func rdpBridgeDidDisconnect(_ bridge: Any, errorCode: UInt32, errorMessage: String?) {
                lastCode = errorCode
                lastMessage = errorMessage
                exp.fulfill()
            }
            func rdpBridgeDidUpdateFramebuffer(_ baseAddress: UnsafeRawPointer, width: Int32, height: Int32, bytesPerRow: Int32, dirtyRect: CGRect, commit: Bool) {}
            func rdpBridgeCommitFramebuffer() {}
            func rdpBridgeDidUpdatePipelineName(_ pipelineName: String) {}
            func rdpBridgeDidResizeDesktop(toWidth width: Int32, height: Int32) {}
            func rdpBridgeDidUpdate(_ cursor: NSCursor?, hidden: Bool) {}
            func rdpBridgeVerifyCertificate(_ prompt: TeleFukuCertificatePrompt, completion: @escaping (TeleFukuCertificateDecision) -> Void) {
                completion(.reject)
            }
            func rdpBridgeRequestCredentials(forHost host: String, initialUsername username: String?, completion: @escaping (Bool, String?, String?, String?) -> Void) {
                completion(false, nil, nil, nil)
            }
            func rdpBridgeDidUpdateFileTransfer(_ state: TeleFukuFileTransferState) {}
            func rdpBridgeDidReceiveRemoteFiles(_ fileURLs: [URL]) {}
            func rdpBridgeDidAcknowledgeOutgoingFileList(_ accepted: Bool, errorMessage: String?) {}
            func rdpBridgeDidReportClipboardNotice(_ message: String) {}
        }

        let exp = expectation(description: "Bridge attempts TCP connect to closed local port")
        let delegate = TestDelegate(exp: exp)
        let bridge = TeleFukuClientBridge(delegate: delegate)

        let cfg = TeleFukuConnectionConfig()
        cfg.hostname = "127.0.0.1"
        cfg.port = 13389
        cfg.username = "testuser"
        cfg.password = "testpass"
        cfg.audioOutputMode = .local
        cfg.enableClipboard = true
        cfg.dynamicResolution = true
        cfg.enableHardwareDecoding = true

        bridge.connect(with: cfg)
        wait(for: [exp], timeout: 10.0)

        // 0x00020001 = ERRCONNECT_PRE_CONNECT_FAILED (must NOT happen!)
        // 0x00020006 = ERRCONNECT_CONNECT_FAILED (expected for closed local port 13389)
        XCTAssertNotEqual(delegate.lastCode, 0x00020001, "PreConnect failed: \(delegate.lastMessage ?? "")")
        XCTAssertEqual(delegate.lastCode, 0x00020006, "Expected TCP connect failure, got 0x\(String(delegate.lastCode, radix: 16)) (\(delegate.lastMessage ?? ""))")
    }

    func testClipboardWindowsPathSanitizationBlocksTraversal() {
        XCTAssertEqual(
            TeleFukuClipboardBridge.sanitizedRelativePath(fromWindowsPath: "Folder\\Sub\\report.pdf"),
            "Folder/Sub/report.pdf"
        )
        XCTAssertEqual(
            TeleFukuClipboardBridge.sanitizedRelativePath(fromWindowsPath: "C:\\Users\\Demo\\notes.txt"),
            "Users/Demo/notes.txt"
        )
        XCTAssertNil(TeleFukuClipboardBridge.sanitizedRelativePath(fromWindowsPath: "..\\..\\etc\\passwd"))
        XCTAssertNil(TeleFukuClipboardBridge.sanitizedRelativePath(fromWindowsPath: "ok\\..\\evil.exe"))
        XCTAssertNil(TeleFukuClipboardBridge.sanitizedRelativePath(fromWindowsPath: ""))
    }

    func testClipboardStageOutgoingReportsChannelNotReadyError() {
        let clipBridge = TeleFukuClipboardBridge()
        XCTAssertFalse(clipBridge.isChannelAttached)

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("telefuku_stage_\(UUID().uuidString).txt")
        try? "hello".write(to: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmp) }

        var errorMsg: NSString?
        let ok = clipBridge.stageOutgoingFileURLs([tmp], error: &errorMsg)
        XCTAssertFalse(ok)
        XCTAssertNotNil(errorMsg)
        XCTAssertTrue((errorMsg as String? ?? "").contains("cliprdr"), "Expected cliprdr diagnostic error, got: \(errorMsg ?? "")")
    }

    func testClientBridgeStageOutgoingWhenDisconnectedReportsError() {
        let clientBridge = TeleFukuClientBridge(delegate: nil)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("telefuku_disc_\(UUID().uuidString).txt")
        try? "hello".write(to: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmp) }

        var errorMsg: NSString?
        let ok = clientBridge.stageOutgoingFileURLs([tmp], error: &errorMsg)
        XCTAssertFalse(ok)
        XCTAssertNotNil(errorMsg)
        XCTAssertTrue((errorMsg as String? ?? "").contains("尚未連線"), "Expected disconnected error, got: \(errorMsg ?? "")")
    }

    func testBookmarkManagerDetailedReportsUnreadableFolders() {
        let bogusFolder = SharedFolder(
            alias: "MissingShare",
            path: "/nonexistent/telefuku/\(UUID().uuidString)",
            readOnly: false,
            bookmarkDataBase64: Data("not-a-valid-bookmark".utf8).base64EncodedString()
        )
        let existingDir = FileManager.default.temporaryDirectory
        let validFolder = SharedFolder(alias: "TempShare", path: existingDir.path, readOnly: false, bookmarkDataBase64: nil)

        let result = BookmarkManager.startAccessingFoldersDetailed([bogusFolder, validFolder])
        defer { BookmarkManager.stopAccessing(result.resolved) }

        XCTAssertEqual(result.resolved.count, 1)
        XCTAssertEqual(result.resolved.first?.alias, "TempShare")
        XCTAssertEqual(result.failedFolders.count, 1)
        XCTAssertEqual(result.failedFolders.first?.alias, "MissingShare")
    }
}
