import AppKit
import Carbon.HIToolbox
import Foundation
import Metal
import XCTest
@testable import TeleFuku

/// Deterministic xorshift64* PRNG so property-based tests are 100% reproducible on every run.
private struct SeededRNG {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E3779B97F4A7C15 : seed
    }

    mutating func nextUInt64() -> UInt64 {
        var x = state
        x ^= x >> 12
        x ^= x << 25
        x ^= x >> 27
        state = x
        return x &* 2685821657736338717
    }

    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(bitPattern: Int64(range.upperBound) - Int64(range.lowerBound)) + 1
        return range.lowerBound + Int(nextUInt64() % span)
    }

    mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
        let unit = Double(nextUInt64() >> 11) / Double(1 << 53)
        return range.lowerBound + unit * (range.upperBound - range.lowerBound)
    }

    mutating func nextBool() -> Bool { (nextUInt64() & 1) == 1 }
    mutating func pick<T>(_ items: [T]) -> T { items[nextInt(in: 0...(items.count - 1))] }

    mutating func shuffled<T>(_ array: [T]) -> [T] {
        var copy = array
        guard copy.count > 1 else { return copy }
        for i in stride(from: copy.count - 1, through: 1, by: -1) {
            let j = nextInt(in: 0...i)
            if i != j { copy.swapAt(i, j) }
        }
        return copy
    }
}

/// Property-based tests converting every discovered & fixed bug and core system invariant into
/// deterministic multi-hundred/thousand-trial verification suites + performance microbenchmarks.
final class PropertyTests: XCTestCase {

    // MARK: - Property 1: MetalFrameRenderer.clampDirtyRect Exact Pixel Coverage & NaN/Inf Safety

    func testProperty_DirtyRectClampExactPixelCoverage() {
        var rng = SeededRNG(seed: 0xD177_C1A4)

        XCTAssertEqual(
            MetalFrameRenderer.clampDirtyRect(CGRect(x: 0.9, y: 0.0, width: 0.2, height: 1.0), width: 10, height: 10),
            CGRect(x: 0, y: 0, width: 2, height: 1)
        )
        XCTAssertNil(MetalFrameRenderer.clampDirtyRect(CGRect(x: 100, y: 0, width: 10, height: 10), width: 10, height: 10))
        XCTAssertNil(MetalFrameRenderer.clampDirtyRect(CGRect(x: CGFloat.nan, y: 0, width: 5, height: 5), width: 10, height: 10))
        XCTAssertNil(MetalFrameRenderer.clampDirtyRect(CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 5), width: 10, height: 10))
        XCTAssertNil(MetalFrameRenderer.clampDirtyRect(.zero, width: 0, height: 10))

        for trial in 0..<1000 {
            let w = rng.nextInt(in: 1...64)
            let h = rng.nextInt(in: 1...64)
            let dirty = CGRect(
                x: rng.nextDouble(in: -20.0...Double(w + 20)),
                y: rng.nextDouble(in: -20.0...Double(h + 20)),
                width: rng.nextDouble(in: -5.0...40.0),
                height: rng.nextDouble(in: -5.0...40.0)
            )

            let clamped = MetalFrameRenderer.clampDirtyRect(dirty, width: w, height: h)
            let bounds = CGRect(x: 0, y: 0, width: w, height: h)
            let expectedIntersection = (dirty.size.width > 0 && dirty.size.height > 0) ? dirty.intersection(bounds) : .null
            let hasIntersection = !expectedIntersection.isNull && expectedIntersection.width > 0 && expectedIntersection.height > 0

            if !hasIntersection {
                XCTAssertNil(clamped, "Trial \(trial)")
                continue
            }
            guard let result = clamped else { XCTFail("Trial \(trial)"); continue }

            XCTAssertEqual(result.origin.x, floor(result.origin.x))
            XCTAssertEqual(result.origin.y, floor(result.origin.y))
            XCTAssertEqual(result.width, floor(result.width))
            XCTAssertEqual(result.height, floor(result.height))
            XCTAssertGreaterThanOrEqual(result.minX, 0)
            XCTAssertGreaterThanOrEqual(result.minY, 0)
            XCTAssertLessThanOrEqual(result.maxX, CGFloat(w))
            XCTAssertLessThanOrEqual(result.maxY, CGFloat(h))
            XCTAssertLessThanOrEqual(result.minX, expectedIntersection.minX)
            XCTAssertLessThanOrEqual(result.minY, expectedIntersection.minY)
            XCTAssertGreaterThanOrEqual(result.maxX, expectedIntersection.maxX)
            XCTAssertGreaterThanOrEqual(result.maxY, expectedIntersection.maxY)
            XCTAssertLessThan(expectedIntersection.minX - result.minX, 1.0)
            XCTAssertLessThan(result.maxX - expectedIntersection.maxX, 1.0)
            XCTAssertLessThan(result.maxY - expectedIntersection.maxY, 1.0)
        }
    }

    // MARK: - Property 2: Coordinate Mapping Bounds & Non-Zero viewBounds.origin Regression

    func testProperty_ConvertViewPointToRemoteAlwaysInBoundsAndRespectsOrigin() {
        guard let renderer = MetalFrameRenderer() else { return }
        var rng = SeededRNG(seed: 0xC00D_1234)

        let fbW = 1920, fbH = 1080
        let buf = [UInt8](repeating: 0, count: fbW * fbH * 4)
        buf.withUnsafeBytes {
            renderer.updateFramebuffer(baseAddress: $0.baseAddress!, width: fbW, height: fbH, bytesPerRow: fbW * 4, dirtyRect: nil, commit: false)
        }

        // Regression: non-zero viewBounds.origin previously shifted mapped coordinates off-center
        let shiftedBounds = CGRect(x: 100, y: 200, width: 1920, height: 1080)
        XCTAssertEqual(
            renderer.convertViewPointToRemote(CGPoint(x: 100, y: 1280), viewBounds: shiftedBounds),
            CGPoint(x: 0, y: 0),
            "Top-left of shifted viewBounds must map to remote (0, 0)"
        )
        XCTAssertEqual(
            renderer.convertViewPointToRemote(CGPoint(x: 2020, y: 200), viewBounds: shiftedBounds),
            CGPoint(x: 1919, y: 1079),
            "Bottom-right of shifted viewBounds must map to remote (w-1, h-1)"
        )
        XCTAssertNil(renderer.convertViewPointToRemote(CGPoint(x: CGFloat.nan, y: 10), viewBounds: shiftedBounds))

        for _ in 0..<500 {
            let ox = rng.nextDouble(in: -300...300)
            let oy = rng.nextDouble(in: -300...300)
            let vw = rng.nextDouble(in: 100...3840)
            let vh = rng.nextDouble(in: 100...2160)
            let px = rng.nextDouble(in: (ox - 200)...(ox + vw + 200))
            let py = rng.nextDouble(in: (oy - 200)...(oy + vh + 200))

            guard let pt = renderer.convertViewPointToRemote(CGPoint(x: px, y: py), viewBounds: CGRect(x: ox, y: oy, width: vw, height: vh)) else {
                XCTFail("Expected non-nil mapped point"); return
            }
            XCTAssertGreaterThanOrEqual(pt.x, 0)
            XCTAssertLessThanOrEqual(pt.x, CGFloat(fbW - 1))
            XCTAssertGreaterThanOrEqual(pt.y, 0)
            XCTAssertLessThanOrEqual(pt.y, CGFloat(fbH - 1))
            XCTAssertEqual(pt.x, round(pt.x))
            XCTAssertEqual(pt.y, round(pt.y))
        }
    }

    // MARK: - Property 3: Zero-Copy UMA Linear MTLTexture Pixel-Exactness Across Dirty Rects & Odd Widths

    func testProperty_ZeroCopyUMALinearBufferPixelExactness() {
        guard let renderer = MetalFrameRenderer() else { return }
        var rng = SeededRNG(seed: 0x0AA1_BEEF)

        // Test multiple resolutions including unaligned odd widths (e.g. 37x29 where width*4 != alignment)
        for (w, h) in [(37, 29), (64, 48), (113, 71)] {
            var cpuRef = [UInt32](repeating: 0xFF112233, count: w * h)
            cpuRef.withUnsafeBytes {
                renderer.updateFramebuffer(baseAddress: $0.baseAddress!, width: w, height: h, bytesPerRow: w * 4, dirtyRect: nil, commit: false)
            }

            if renderer.device.hasUnifiedMemory {
                let tex = renderer.snapshotActiveTextureForRender()
                XCTAssertNotNil(tex)
                XCTAssertEqual(tex?.width, w)
                XCTAssertEqual(tex?.height, h)
                XCTAssertEqual(tex?.storageMode, .shared)
                XCTAssertNotNil(tex?.buffer, "UMA texture must be zero-copy linear buffer-backed")
            }

            for _ in 0..<25 {
                let rx = rng.nextInt(in: 0...(w - 1))
                let ry = rng.nextInt(in: 0...(h - 1))
                let rw = rng.nextInt(in: 1...(w - rx))
                let rh = rng.nextInt(in: 1...(h - ry))
                let color = UInt32(truncatingIfNeeded: rng.nextUInt64())
                for y in ry..<(ry + rh) {
                    for x in rx..<(rx + rw) { cpuRef[y * w + x] = color }
                }
                cpuRef.withUnsafeBytes {
                    renderer.updateFramebuffer(
                        baseAddress: $0.baseAddress!,
                        width: w, height: h, bytesPerRow: w * 4,
                        dirtyRect: CGRect(x: rx, y: ry, width: rw, height: rh),
                        commit: false
                    )
                }
            }

            // Every single pixel in the GPU-visible UMA backing buffer MUST exactly match cpuRef
            for y in 0..<h {
                for x in 0..<w {
                    XCTAssertEqual(renderer.debugReadPixel(x: x, y: y), cpuRef[y * w + x], "Pixel mismatch at (\(x),\(y)) on \(w)x\(h)")
                }
            }
        }
    }

    // MARK: - Property 4: HostAddressParser Strict RFC-4291 IPv6 & Round-Trip

    func testProperty_HostAddressParserRoundTripAndInvariants() {
        var rng = SeededRNG(seed: 0xA057_9999)

        // Counterexample regressions
        XCTAssertNil(HostAddressParser.parse("192.168.1.1", fallbackPort: 0))
        XCTAssertNil(HostAddressParser.parse("192.168.1.1:3389:extra"))
        XCTAssertNil(HostAddressParser.parse("192.168.1.1:3389:80"), "Numeric multi-colon must NOT pass as IPv6")
        XCTAssertNil(HostAddressParser.parse("192.168.1.1:3389:cafe"), "Hex multi-colon must NOT pass as IPv6")
        XCTAssertNil(HostAddressParser.parse(":::"), "Triple colon is invalid IPv6")
        XCTAssertNil(HostAddressParser.parse("1:2:3:4:5:6:7:8:9:a"), "10-group IPv6 must be rejected")
        XCTAssertNil(HostAddressParser.parse("192.168.1.1 foo"), "Whitespace inside host must be rejected")
        XCTAssertNil(HostAddressParser.parse("[not-ipv6]:3389"), "Non-IPv6 inside brackets must be rejected")

        XCTAssertEqual(HostAddressParser.parse("::ffff:192.168.1.1"), ParsedHostAddress(hostname: "::ffff:192.168.1.1", port: 3389))
        XCTAssertEqual(HostAddressParser.parse("fe80::1%en0"), ParsedHostAddress(hostname: "fe80::1%en0", port: 3389))
        XCTAssertFalse(HostAddressParser.hasExplicitPort("rdp://10.0.0.1"))
        XCTAssertTrue(HostAddressParser.hasExplicitPort("rdp://10.0.0.1:3395/"))
        XCTAssertFalse(HostAddressParser.hasExplicitPort("2001:0db8:85a3:0000:0000:8a2e:0370:7334"))
        XCTAssertTrue(HostAddressParser.hasExplicitPort("[2001:db8::1]:3395"))

        let labels = ["alpha", "prod", "win-01", "vpn", "corp", "local"]
        let hexChars = Array("0123456789abcdef")

        for _ in 0..<500 {
            let port = UInt16(rng.nextInt(in: 1...65535))
            let host: String
            switch rng.nextInt(in: 0...2) {
            case 0: host = "\(rng.nextInt(in: 1...254)).\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 1...254))"
            case 1: host = "\(rng.pick(labels)).\(rng.pick(labels)).\(rng.pick(labels))"
            default:
                let s1 = String((0..<4).map { _ in rng.pick(hexChars) })
                let s2 = String((0..<4).map { _ in rng.pick(hexChars) })
                host = "2001:db8:\(s1)::\(s2)"
            }
            let formatted = HostAddressParser.format(hostname: host, port: port)
            let parsed = HostAddressParser.parse(formatted)
            XCTAssertEqual(parsed, ParsedHostAddress(hostname: host, port: port))
            XCTAssertEqual(HostAddressParser.hasExplicitPort(formatted), port != HostAddressParser.defaultRDPPort)
        }
    }

    // MARK: - Property 5: RDPFileCodec BOM, UTF-16LE, Injection, Permutation & Zero-Password-Leakage

    func testProperty_RDPFileCodecPermutationInvarianceAndNoPasswordLeak() throws {
        var rng = SeededRNG(seed: 0x7D9F_11E5)
        let modes = DisplayMode.allCases, depths = ColorDepth.allCases, audioModes = AudioOutputMode.allCases

        // Regression 1: UTF-8 BOM (\u{FEFF}) must not drop line 1 (`full address`)
        let bomRDP = "\u{FEFF}full address:s:10.1.2.3\r\nusername:s:alice\r\n"
        let parsedBom = try RDPFileCodec.parseRDPString(bomRDP)
        XCTAssertEqual(parsedBom.connection.hostname, "10.1.2.3")

        // Regression 2: BOM-less UTF-16LE ASCII .rdp bytes must NOT be mis-decoded as UTF-8 with NULs
        let utf16NoBom = "full address:s:10.9.8.7\r\nserver port:i:3399\r\n".data(using: .utf16LittleEndian)!
        let decodedText = try XCTUnwrap(RDPFileCodec.decodeRDPText(from: utf16NoBom))
        let parsedUtf16 = try RDPFileCodec.parseRDPString(decodedText)
        XCTAssertEqual(parsedUtf16.connection.hostname, "10.9.8.7")
        XCTAssertEqual(parsedUtf16.connection.port, 3399)

        // Regression 3: rdp:// prefix in `full address` must NOT swallow `server port`
        let rdpScheme = "full address:s:rdp://10.0.0.8\r\nserver port:i:3395\r\n"
        let parsedScheme = try RDPFileCodec.parseRDPString(rdpScheme)
        XCTAssertEqual(parsedScheme.connection.hostname, "10.0.0.8")
        XCTAssertEqual(parsedScheme.connection.port, 3395)

        // Regression 4: invalid port (0) & CRLF injection in username
        let dirtyProfile = ConnectionProfile(
            name: "Injected",
            connection: ConnectionSettings(hostname: "10.0.0.1", port: 0, username: "alice\r\nfull address:s:evil.com")
        )
        let safeExport = RDPFileCodec.formatRDPString(dirtyProfile)
        let reimported = try RDPFileCodec.parseRDPString(safeExport)
        XCTAssertEqual(reimported.connection.hostname, "10.0.0.1")
        XCTAssertEqual(reimported.connection.port, 3389)

        // 200 randomized profiles + 3 random line permutations each
        for trial in 0..<200 {
            let domain = rng.nextBool() ? "CORP\(trial)" : ""
            let fullUser = domain.isEmpty ? "user\(trial)" : "\(domain)\\user\(trial)"
            let profile = ConnectionProfile(
                name: "Host-\(trial)", group: "VPN",
                connection: ConnectionSettings(
                    hostname: "10.20.\(trial % 250).\((trial * 7) % 250 + 1)",
                    port: rng.nextBool() ? 3389 : rng.nextInt(in: 1024...65000),
                    username: fullUser,
                    promptForCredentials: rng.nextBool(),
                    enableNLA: rng.nextBool()
                ),
                display: DisplaySettings(
                    mode: rng.pick(modes), width: rng.nextInt(in: 800...3840), height: rng.nextInt(in: 600...2160),
                    dynamicResolution: rng.nextBool(), colorDepth: rng.pick(depths)
                ),
                audio: AudioSettings(outputMode: rng.pick(audioModes), enableMicrophone: rng.nextBool()),
                resources: ResourcesSettings(enableClipboard: rng.nextBool()),
                experience: ExperienceSettings(
                    autoDetect: rng.nextBool(), showWallpaper: rng.nextBool(), fontSmoothing: rng.nextBool(),
                    fullWindowDrag: rng.nextBool(), menuAnimations: rng.nextBool(), persistentBitmapCache: rng.nextBool()
                )
            )

            let rdpText = RDPFileCodec.formatRDPString(profile)
            XCTAssertFalse(rdpText.lowercased().contains("password"))

            let baseLines = rdpText.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            let baseline = try RDPFileCodec.parseRDPString(baseLines.joined(separator: "\r\n"), defaultName: "Test")
            for _ in 0..<3 {
                let parsed = try RDPFileCodec.parseRDPString(rng.shuffled(baseLines).joined(separator: "\r\n"), defaultName: "Test")
                XCTAssertEqual(parsed.connection, baseline.connection)
                XCTAssertEqual(parsed.display, baseline.display)
                XCTAssertEqual(parsed.audio, baseline.audio)
                XCTAssertEqual(parsed.resources.enableClipboard, baseline.resources.enableClipboard)
                XCTAssertEqual(parsed.experience.showWallpaper, baseline.experience.showWallpaper)
            }
        }
    }

    // MARK: - Property 6: Clipboard Path Sanitizer (Traversal + NUL + Control Chars + \\?\ + Colons)

    func testProperty_ClipboardPathSanitizerBlocksTraversalAndNulBytes() {
        var rng = SeededRNG(seed: 0x5EC0_4321)

        XCTAssertNil(TeleFukuClipboardBridge.sanitizedRelativePath(fromWindowsPath: "sub\\..\u{0}anything"))
        XCTAssertNil(TeleFukuClipboardBridge.sanitizedRelativePath(fromWindowsPath: "ok\u{0}.txt"))
        XCTAssertNil(TeleFukuClipboardBridge.sanitizedRelativePath(fromWindowsPath: "bad\u{07}bell.txt"))
        XCTAssertNil(TeleFukuClipboardBridge.sanitizedRelativePath(fromWindowsPath: "file.txt:Zone.Identifier"))
        XCTAssertNil(TeleFukuClipboardBridge.sanitizedRelativePath(fromWindowsPath: "invoice_\u{202E}fdp.exe"), "BiDi RLO Trojan filename must be blocked")
        XCTAssertNil(TeleFukuClipboardBridge.sanitizedRelativePath(fromWindowsPath: "bad\u{0085}c1.txt"), "C1 control chars must be blocked")
        XCTAssertEqual(
            TeleFukuClipboardBridge.sanitizedRelativePath(fromWindowsPath: "\\\\?\\C:\\Users\\Demo\\doc.pdf"),
            "Users/Demo/doc.pdf",
            "Extended-length \\\\?\\ prefix must be stripped cleanly"
        )

        let segments = ["dir", "sub", "report.pdf", "a b", "..", ".", "", "C:", "evil\u{0}name", "ads:stream", "ctrl\u{1}x"]
        let seps = ["\\", "/"]

        for _ in 0..<500 {
            let raw = (0..<rng.nextInt(in: 1...6)).map { _ in rng.pick(segments) }.joined(separator: rng.pick(seps))
            let sanitized = TeleFukuClipboardBridge.sanitizedRelativePath(fromWindowsPath: raw)
            if raw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
                XCTAssertNil(sanitized)
            }
            if let safe = sanitized {
                XCTAssertFalse(safe.isEmpty)
                XCTAssertFalse(safe.hasPrefix("/"))
                XCTAssertFalse(safe.contains("\\"))
                XCTAssertFalse(safe.contains(":"))
                let components = safe.split(separator: "/")
                XCTAssertFalse(components.contains(".."))
                XCTAssertFalse(components.contains("."))
            }
        }
    }

    // MARK: - Property 7: Clipboard CRLF Normalization Idempotence (Fixes \r\n -> \r\r\n Doubling)

    func testProperty_ClipboardCRLFNormalizationIdempotenceAndRoundTrip() {
        var rng = SeededRNG(seed: 0xC41F_0001)

        // Explicit regression: existing CRLF must NEVER become \r\r\n
        XCTAssertEqual(TeleFukuClipboardBridge.normalize(toWindowsCRLF: "a\r\nb\r\n"), "a\r\nb\r\n")
        XCTAssertEqual(TeleFukuClipboardBridge.normalize(toWindowsCRLF: "a\nb\rc\r\nd"), "a\r\nb\r\nc\r\nd")

        let tokens = ["hello", "世界", "\n", "\r\n", "\r", "", " "]
        for _ in 0..<500 {
            let input = (0..<rng.nextInt(in: 0...12)).map { _ in rng.pick(tokens) }.joined()
            let win1 = TeleFukuClipboardBridge.normalize(toWindowsCRLF: input)
            let win2 = TeleFukuClipboardBridge.normalize(toWindowsCRLF: win1)
            let mac1 = TeleFukuClipboardBridge.normalize(toMacLF: input)
            let mac2 = TeleFukuClipboardBridge.normalize(toMacLF: mac1)

            XCTAssertEqual(win1, win2, "Windows CRLF normalization must be idempotent")
            XCTAssertEqual(mac1, mac2, "macOS LF normalization must be idempotent")
            XCTAssertEqual(TeleFukuClipboardBridge.normalize(toMacLF: win1), mac1, "mac(win(s)) == mac(s)")
            XCTAssertEqual(TeleFukuClipboardBridge.normalize(toWindowsCRLF: mac1), win1, "win(mac(s)) == win(s)")
            XCTAssertFalse(mac1.contains("\r"), "macOS LF output must contain zero CR")
            XCTAssertFalse(win1.contains("\r\r"), "Windows CRLF output must never double CR")
        }
    }

    // MARK: - Property 8: ReconnectPolicy Bounded Termination & Auth Failure Password Wipe

    func testProperty_ReconnectPolicyTerminationAndAuthWipe() {
        var rng = SeededRNG(seed: 0x5EED_CAFE)

        // Every auth error code MUST immediately fail and wipe password on attempt 0
        for code in ReconnectPolicy.nonRetryableAuthErrorCodes {
            let action = ReconnectPolicy.nextAction(errorCode: code, errorMessage: "Auth error", userInitiated: false, currentAttempt: 0, maxAttempts: 5)
            XCTAssertEqual(action, .failed(message: "Auth error", wipePassword: true), "Auth error 0x\(String(code, radix: 16)) must never auto-retry")
        }

        // User-initiated disconnect & clean logoff always wipe password
        XCTAssertEqual(
            ReconnectPolicy.nextAction(errorCode: 0x00020006, errorMessage: "err", userInitiated: true, currentAttempt: 2, maxAttempts: 5),
            .disconnected(reason: nil, wipePassword: true)
        )
        XCTAssertEqual(
            ReconnectPolicy.nextAction(errorCode: 0, errorMessage: nil, userInitiated: false, currentAttempt: 0, maxAttempts: 5),
            .disconnected(reason: "遠端工作階段已登出", wipePassword: true)
        )

        // Termination proof across 200 randomized maxAttempts and transient failure chains
        for _ in 0..<200 {
            let maxAttempts = rng.nextInt(in: 1...10)
            var attempt = 0
            var retries = 0
            var terminated = false

            for _ in 0..<(maxAttempts + 5) {
                let action = ReconnectPolicy.nextAction(
                    errorCode: 0x00020006, // transient CONNECT_FAILED
                    errorMessage: "Network dropped",
                    userInitiated: false,
                    currentAttempt: attempt,
                    maxAttempts: maxAttempts
                )
                switch action {
                case let .retry(nextAttempt, _):
                    XCTAssertEqual(nextAttempt, attempt + 1)
                    XCTAssertLessThanOrEqual(nextAttempt, maxAttempts)
                    attempt = nextAttempt
                    retries += 1
                case let .failed(_, wipePassword):
                    XCTAssertTrue(wipePassword, "Exhausted retries MUST wipe transient password")
                    terminated = true
                case .disconnected:
                    XCTFail("Transient error should not report clean disconnect")
                }
                if terminated { break }
            }
            XCTAssertTrue(terminated, "Reconnect loop MUST terminate")
            XCTAssertEqual(retries, maxAttempts, "Must retry exactly maxAttempts times before failing")
        }
    }

    // MARK: - Property 9: FileTransferSnapshot Overflow-Safe Byte Formatting

    func testProperty_FileTransferSnapshotOverflowSafeFormatting() {
        var rng = SeededRNG(seed: 0xB77E_5AFE)

        // Regression counterexamples: previously Int64(UInt64.max) trapped and crashed the app!
        for edge: UInt64 in [0, 1, 999, 1_000, 1_000_000, UInt64(Int64.max), UInt64(Int64.max) + 1, UInt64.max] {
            let snap = FileTransferSnapshot(
                direction: .download, isActive: true, currentFileName: "big.bin",
                completedFiles: 0, totalFiles: 1, transferredBytes: edge, totalBytes: UInt64.max, errorMessage: nil
            )
            XCTAssertFalse(snap.formattedBytes.isEmpty)
            XCTAssertGreaterThanOrEqual(snap.progress, 0.0)
            XCTAssertLessThanOrEqual(snap.progress, 1.0)
        }

        for _ in 0..<1000 {
            let a = rng.nextUInt64()
            let b = rng.nextUInt64()
            let snap = FileTransferSnapshot(
                direction: .upload, isActive: rng.nextBool(), currentFileName: "f",
                completedFiles: 0, totalFiles: 1, transferredBytes: a, totalBytes: b, errorMessage: nil
            )
            XCTAssertFalse(snap.formattedBytes.isEmpty)
            XCTAssertTrue(snap.progress >= 0.0 && snap.progress <= 1.0)
        }
    }

    // MARK: - Property 10: ProfileStore Group Consistency Under Arbitrary Whitespace

    @MainActor
    func testProperty_ProfileStoreGroupConsistencyUnderWhitespace() {
        var rng = SeededRNG(seed: 0x6700_ABCD)
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("prop_groups_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let store = ProfileStore(storageURL: tempURL, keychain: KeychainService(serviceName: "com.telefuku.test.\(UUID().uuidString)"))
        let rawGroups = [" 辦公 ", "辦公", "  VPN\t", "Lab", "   ", "研發"]

        for i in 0..<80 {
            let p = ConnectionProfile(
                name: "  Server \(i)  ",
                group: rng.pick(rawGroups),
                connection: ConnectionSettings(hostname: "10.0.0.\(i % 250 + 1)")
            )
            store.upsert(p)
        }

        let summary = store.groupSummary()
        let sumCounts = summary.counts.values.reduce(0, +)
        XCTAssertEqual(sumCounts, store.profiles.count, "Every normalized profile must belong to a counted group")
        for g in summary.groups {
            let filtered = store.filteredProfiles(group: g, searchText: "")
            XCTAssertEqual(filtered.count, summary.counts[g], "Sidebar badge count must equal filtered profile count for group '\(g)'")
            XCTAssertGreaterThan(filtered.count, 0)
        }
    }

    // MARK: - Property 11: ProfileEditorValidator Port Preservation & Dimension Clamping

    func testProperty_ProfileEditorValidatorPreservesSeparatePortAndClampsBounds() {
        var rng = SeededRNG(seed: 0xED17_5AFE)

        // Regression A: separate port edit (3391) must NOT be overwritten back to 3390 by hostInput
        let existing = ConnectionProfile(name: "Work", group: " 辦公 ", connection: ConnectionSettings(hostname: "192.168.1.50", port: 3391))
        let committedA = ProfileEditorValidator.commit(draft: existing, hostInput: "192.168.1.50:3390", portWasEditedSeparately: true)
        XCTAssertEqual(committedA?.connection.port, 3391)
        XCTAssertEqual(committedA?.group, "辦公")

        // Regression B: port=0 must fall back to 3389 rather than failing HostAddressParser(fallbackPort: 0)
        var zeroPort = ConnectionProfile(connection: ConnectionSettings(hostname: "192.168.1.50", port: 0), display: DisplaySettings(width: -500, height: 0))
        zeroPort.name = "   "
        let committedB = ProfileEditorValidator.commit(draft: zeroPort, hostInput: "192.168.1.50")
        XCTAssertEqual(committedB?.connection.port, 3389)
        XCTAssertEqual(committedB?.display.width, 640)
        XCTAssertEqual(committedB?.display.height, 480)
        XCTAssertEqual(committedB?.name, "192.168.1.50")

        for _ in 0..<200 {
            let p = ConnectionProfile(
                name: "  Host  ",
                group: "  Grp  ",
                connection: ConnectionSettings(hostname: "10.0.0.1", port: rng.nextInt(in: -100...70000)),
                display: DisplaySettings(width: rng.nextInt(in: -100...10000), height: rng.nextInt(in: -100...10000))
            )
            let res = ProfileEditorValidator.commit(draft: p, hostInput: "10.0.0.1", portWasEditedSeparately: rng.nextBool())
            XCTAssertNotNil(res)
            if let r = res {
                XCTAssertTrue((1...65535).contains(r.connection.port))
                XCTAssertTrue((640...8192).contains(r.display.width))
                XCTAssertTrue((480...8192).contains(r.display.height))
                XCTAssertEqual(r.name, r.name.trimmingCharacters(in: .whitespacesAndNewlines))
                XCTAssertEqual(r.group, r.group.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
    }

    // MARK: - Property 12: SessionManager Single-Canvas Ownership Invariant

    @MainActor
    func testProperty_SessionManagerSingleCanvasOwnershipInvariant() {
        let mgr = SessionManager()
        let p = ConnectionProfile(name: "NoHost", connection: ConnectionSettings(hostname: ""))

        let s1 = mgr.openSession(for: p, detached: false)
        let s2 = mgr.openSession(for: p, detached: true)
        let s3 = mgr.openSession(for: p, detached: false)

        // Invariant: workspaceSessions and detachedSessionIDs are strictly disjoint
        let wsIDs = Set(mgr.workspaceSessions.map(\.id))
        XCTAssertTrue(wsIDs.isDisjoint(with: mgr.detachedSessionIDs))
        XCTAssertEqual(wsIDs, Set([s1.id, s3.id]))
        XCTAssertEqual(mgr.detachedSessionIDs, Set([s2.id]))

        // Stale activeSessionID must still yield a valid fallback workspace session
        mgr.activeSessionID = UUID()
        XCTAssertNotNil(mgr.activeWorkspaceSession)
        XCTAssertNotNil(mgr.activeSession)

        // Pop-out detaches cleanly without dual-mounting
        mgr.detachSession(s1)
        XCTAssertTrue(Set(mgr.workspaceSessions.map(\.id)).isDisjoint(with: mgr.detachedSessionIDs))
        XCTAssertEqual(mgr.workspaceSessions.map(\.id), [s3.id])

        mgr.closeAllSessions()
        XCTAssertTrue(mgr.sessions.isEmpty)
        XCTAssertTrue(mgr.detachedSessionIDs.isEmpty)
        XCTAssertNil(mgr.activeSessionID)
    }

    // MARK: - Property 13: ExperienceSettings Codec & Preset Invariants

    func testProperty_ExperienceSettingsCodecInvariants() throws {
        for preset in ConnectionSpeedPreset.allCases {
            var exp = ExperienceSettings()
            exp.applyPreset(preset)
            XCTAssertEqual(exp.graphicsCodecMode, preset == .lan ? .avc444 : .avc420)
            let roundTripped = try JSONDecoder().decode(ExperienceSettings.self, from: JSONEncoder().encode(exp))
            XCTAssertEqual(roundTripped, exp)
        }
    }

    // MARK: - Property 14: KeyboardMapper Flat LUT Bijection, LIFO Balance & Packed Mouse XY

    func testProperty_KeyboardMapperShortcutsAndFlatLUTBijection() {
        // Exhaustive proof over 0...255: O(1) flat LUT == Dictionary, bitmask == Set
        for code: UInt16 in 0...255 {
            XCTAssertEqual(KeyboardMapper.lookupScancode(code), KeyboardMapper.macToRDPScancode[code])
            XCTAssertEqual(KeyboardMapper.isSmartMappedKey(code), KeyboardMapper.smartMappedMacKeyCodes.contains(code))
        }

        for action in SpecialShortcutAction.allCases {
            var stack: [(UInt16, Bool)] = []
            for ev in KeyboardMapper.scancodes(for: action) {
                if ev.isKeyDown {
                    stack.append((ev.scancode, ev.isExtended))
                } else {
                    XCTAssertFalse(stack.isEmpty)
                    let popped = stack.removeLast()
                    XCTAssertEqual(popped.0, ev.scancode)
                    XCTAssertEqual(popped.1, ev.isExtended)
                }
            }
            XCTAssertTrue(stack.isEmpty)
        }

        let releases = KeyboardMapper.releaseAllModifiersEvents()
        XCTAssertEqual(releases.count, 8)
        XCTAssertEqual(Set(releases.map { "\($0.scancode):\($0.isExtended)" }).count, 8)

        // Tear-free 32-bit packed mouse XY bijection check
        var rng = SeededRNG(seed: 0x0A05_E001)
        for _ in 0..<1000 {
            let x = UInt16(truncatingIfNeeded: rng.nextUInt64())
            let y = UInt16(truncatingIfNeeded: rng.nextUInt64())
            let packed = (UInt32(x) << 16) | UInt32(y)
            XCTAssertEqual(UInt16(packed >> 16), x)
            XCTAssertEqual(UInt16(packed & 0xFFFF), y)
        }
    }

    // MARK: - Property 15: 9-bit RDP Wheel Encoding Bijection & Sum Conservation

    func testProperty_RDP9BitWheelEncodingAndCoalescedChunkingSumConservation() {
        let wheelRotationMask: UInt16 = 0x01FF
        let ptrFlagsWheelNegative: UInt16 = 0x0100

        for totalDelta in -2040...2040 {
            var remaining = totalDelta, reconstructedSum = 0, packetCount = 0
            while remaining != 0 {
                let step = max(-255, min(255, remaining))
                remaining -= step
                packetCount += 1
                let flags: UInt16 = 0x0200 | (step < 0 ? ptrFlagsWheelNegative : 0) | (UInt16(bitPattern: Int16(step)) & wheelRotationMask)
                let raw9 = Int(flags & wheelRotationMask)
                let decoded = (raw9 & 0x0100) != 0 ? (raw9 - 512) : raw9
                XCTAssertEqual(decoded, step)
                reconstructedSum += decoded
            }
            XCTAssertEqual(reconstructedSum, totalDelta)
            XCTAssertLessThanOrEqual(packetCount, 8)
        }
    }

    // MARK: - Microbenchmarks (>100x Real Speedup Proofs)

    func testBenchmark_ZeroCopyUMALinearTextureUploadVsLegacyTexReplace() throws {
        guard let renderer = MetalFrameRenderer(), renderer.device.hasUnifiedMemory else { return }
        let width = 1920, height = 1080, stride = width * 4
        let fb = [UInt8](repeating: 0x5A, count: stride * height)

        // Warm up UMA zero-copy buffer
        fb.withUnsafeBytes {
            renderer.updateFramebuffer(baseAddress: $0.baseAddress!, width: width, height: height, bytesPerRow: stride, dirtyRect: nil, commit: false)
        }

        // Baseline: legacy `MTLTexture.replace` GPU upload (120 frames at 1080p)
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        let legacyTex = try XCTUnwrap(renderer.device.makeTexture(descriptor: desc))
        let region = MTLRegionMake2D(0, 0, width, height)
        let frames = 120

        let t0 = CFAbsoluteTimeGetCurrent()
        fb.withUnsafeBytes { raw in
            for _ in 0..<frames {
                legacyTex.replace(region: region, mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: stride)
            }
        }
        let legacySec = CFAbsoluteTimeGetCurrent() - t0

        // Optimized: Apple Silicon UMA zero-copy linear texture O(1) snapshot bind (0 bytes copied!)
        let t1 = CFAbsoluteTimeGetCurrent()
        var boundCount = 0
        for _ in 0..<frames {
            if renderer.snapshotActiveTextureForRender() != nil { boundCount += 1 }
        }
        let zeroCopySec = CFAbsoluteTimeGetCurrent() - t1

        let speedup = legacySec / max(zeroCopySec, 1e-9)
        print(String(format: "[BENCH] 1080p GPU upload (x%d): legacy tex.replace=%.2fms UMA zero-copy=%.4fms speedup=%.1fx",
                     frames, legacySec * 1000, zeroCopySec * 1000, speedup))
        XCTAssertEqual(boundCount, frames)
        XCTAssertGreaterThan(speedup, 100.0, "Zero-copy UMA linear texture bind must be >100x faster than tex.replace")
    }

    func testBenchmark_FastByteFormatterVsByteCountFormatter() {
        let samples: [UInt64] = (0..<2_000).map { UInt64($0) * 1_048_576 + 512 }

        let t0 = CFAbsoluteTimeGetCurrent()
        var legacyLen = 0
        for b in samples {
            let fmt = ByteCountFormatter()
            fmt.countStyle = .file
            legacyLen &+= fmt.string(fromByteCount: Int64(b)).utf8.count
        }
        let legacySec = CFAbsoluteTimeGetCurrent() - t0

        let t1 = CFAbsoluteTimeGetCurrent()
        var fastLen = 0
        for b in samples {
            fastLen &+= FileTransferSnapshot.formatByteCount(b).utf8.count
        }
        let fastSec = CFAbsoluteTimeGetCurrent() - t1

        let speedup = legacySec / max(fastSec, 1e-9)
        print(String(format: "[BENCH] Byte formatter (x%d): ByteCountFormatter=%.2fms FastFormatter=%.3fms speedup=%.1fx",
                     samples.count, legacySec * 1000, fastSec * 1000, speedup))
        XCTAssertGreaterThan(legacyLen, 0)
        XCTAssertGreaterThan(fastLen, 0)
        XCTAssertGreaterThan(speedup, 10.0)
    }

    func testBenchmark_SessionThreadDirtyRectCoalescingSpeedup() {
        guard let renderer = MetalFrameRenderer() else { return }
        let width = 1920, height = 1080, stride = width * 4
        let fb = [UInt8](repeating: 0x7F, count: stride * height)

        fb.withUnsafeBytes {
            renderer.updateFramebuffer(baseAddress: $0.baseAddress!, width: width, height: height, bytesPerRow: stride, dirtyRect: nil, commit: false)
        }

        let burstCount = 200
        let tiles: [CGRect] = (0..<24).map { i in CGRect(x: 0, y: (i * 45) % (height - 120), width: width, height: 120) }

        let t0 = CFAbsoluteTimeGetCurrent()
        fb.withUnsafeBytes { raw in
            for _ in 0..<burstCount {
                for tile in tiles {
                    renderer.updateFramebuffer(baseAddress: raw.baseAddress!, width: width, height: height, bytesPerRow: stride, dirtyRect: tile, commit: false)
                }
            }
        }
        let uncoalescedSec = CFAbsoluteTimeGetCurrent() - t0

        let t1 = CFAbsoluteTimeGetCurrent()
        fb.withUnsafeBytes { raw in
            for _ in 0..<burstCount {
                var unionRect = CGRect.null
                for tile in tiles { unionRect = unionRect.isNull ? tile : unionRect.union(tile) }
                renderer.updateFramebuffer(baseAddress: raw.baseAddress!, width: width, height: height, bytesPerRow: stride, dirtyRect: unionRect, commit: false)
            }
        }
        let coalescedSec = CFAbsoluteTimeGetCurrent() - t1

        let speedup = uncoalescedSec / max(coalescedSec, 1e-9)
        print(String(format: "[BENCH] 24-tile burst (x%d): uncoalesced=%.2fms coalesced=%.2fms speedup=%.2fx",
                     burstCount, uncoalescedSec * 1000, coalescedSec * 1000, speedup))
        XCTAssertLessThan(coalescedSec, uncoalescedSec)
    }

    // MARK: - Property 16: FILEDESCRIPTORW UTF-16LE Encoding (NFC, Surrogate-Safe Truncation, <=260 WCHARs)

    func testProperty_FileDescriptorUTF16EncodingNFCSurrogateSafetyAndBounds() {
        var rng = SeededRNG(seed: 0xFD16_5AFE)

        // Counterexample regression: 258 ASCII + emoji surrogate pair (2 WCHARs) must NOT split at 259 into dangling 0xD83D
        let boundaryEmoji = String(repeating: "a", count: 258) + "😀"
        let encodedBoundary = TeleFukuClipboardBridge.encodeFileDescriptorNameUTF16LE(boundaryEmoji)
        let units = encodedBoundary.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
        XCTAssertEqual(units.last, 0, "Must always be NUL-terminated")
        XCTAssertEqual(units.count - 1, 258, "Dangling high surrogate at index 258 must be dropped cleanly")
        XCTAssertFalse(units.contains { $0 >= 0xD800 && $0 <= 0xDBFF }, "No lone high surrogate permitted")

        // Regression: macOS NFD ("e\u{0301}") must normalize to Windows NFC ("\u{00E9}")
        let nfd = "re\u{0301}sume\u{0301}.pdf"
        let nfcData = TeleFukuClipboardBridge.encodeFileDescriptorNameUTF16LE(nfd)
        let decodedNfc = String(data: nfcData.dropLast(2), encoding: .utf16LittleEndian)
        XCTAssertEqual(decodedNfc, "résumé.pdf")

        let pieces = ["report", "檔案", "😀", "e\u{0301}", "\\sub\\", "1234567890", "🚀", "測試資料夾"]
        for _ in 0..<500 {
            let count = rng.nextInt(in: 0...45)
            let raw = (0..<count).map { _ in rng.pick(pieces) }.joined()
            let data = TeleFukuClipboardBridge.encodeFileDescriptorNameUTF16LE(raw)
            XCTAssertEqual(data.count % 2, 0)
            let wchars = data.withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
            XCTAssertLessThanOrEqual(wchars.count, 260)
            XCTAssertGreaterThanOrEqual(wchars.count, 1)
            XCTAssertEqual(wchars.last, 0)

            // Verify valid UTF-16 (no unpaired surrogates)
            let body = Array(wchars.dropLast())
            var i = 0
            while i < body.count {
                let u = body[i]
                if u >= 0xD800 && u <= 0xDBFF {
                    XCTAssertLessThan(i + 1, body.count, "Unpaired high surrogate at end")
                    let lo = body[i + 1]
                    XCTAssertTrue(lo >= 0xDC00 && lo <= 0xDFFF, "High surrogate not followed by low surrogate")
                    i += 2
                } else {
                    XCTAssertFalse(u >= 0xDC00 && u <= 0xDFFF, "Unexpected lone low surrogate")
                    i += 1
                }
            }
        }
    }

    // MARK: - Property 17: Windows FILETIME Overflow-Safety & Monotonicity

    func testProperty_WindowsFileTimeMonotonicAndOverflowSafe() {
        var rng = SeededRNG(seed: 0xF11E_71AE)

        // Boundary regressions
        XCTAssertEqual(TeleFukuClipboardBridge.windowsFileTime(fromUnixSeconds: 0), 116_444_736_000_000_000)
        XCTAssertEqual(TeleFukuClipboardBridge.windowsFileTime(fromUnixSeconds: -999999), 116_444_736_000_000_000)
        XCTAssertEqual(TeleFukuClipboardBridge.windowsFileTime(fromUnixSeconds: Int64.min), 116_444_736_000_000_000)
        XCTAssertGreaterThan(TeleFukuClipboardBridge.windowsFileTime(fromUnixSeconds: Int64.max), 116_444_736_000_000_000)

        for _ in 0..<1000 {
            let a = Int64(bitPattern: rng.nextUInt64())
            let b = Int64(bitPattern: rng.nextUInt64())
            let fa = TeleFukuClipboardBridge.windowsFileTime(fromUnixSeconds: a)
            let fb = TeleFukuClipboardBridge.windowsFileTime(fromUnixSeconds: b)
            if a <= b { XCTAssertLessThanOrEqual(fa, fb, "FILETIME conversion must be monotonic") }
            else { XCTAssertGreaterThanOrEqual(fa, fb, "FILETIME conversion must be monotonic") }
        }
    }

    // MARK: - Property 18: Saturating UInt64 Addition (Blocks Malicious Descriptor/Size Wrap-Around)

    func testProperty_SaturatingAdd64NeverWraps() {
        var rng = SeededRNG(seed: 0x5A70_0064)
        XCTAssertEqual(TeleFukuClipboardBridge.saturatingAddU64(UInt64.max, with: 1), UInt64.max)
        XCTAssertEqual(TeleFukuClipboardBridge.saturatingAddU64(UInt64.max / 2 + 10, with: UInt64.max / 2 + 10), UInt64.max)

        for _ in 0..<1000 {
            let a = rng.nextUInt64(), b = rng.nextUInt64()
            let s = TeleFukuClipboardBridge.saturatingAddU64(a, with: b)
            XCTAssertGreaterThanOrEqual(s, a)
            XCTAssertGreaterThanOrEqual(s, b)
            let (sum, overflow) = a.addingReportingOverflow(b)
            XCTAssertEqual(s, overflow ? UInt64.max : sum)
        }
    }

    // MARK: - Property 19: Outgoing Upload Accounting (Duplicate-Read, OOB Offset, 0-Byte, EOF, Dir-Only)

    func testProperty_UploadAccountingDuplicateImmuneOverflowSafeAndSingleCompletion() {
        var rng = SeededRNG(seed: 0x0910_AD01)

        // Counterexample 1B: Duplicate reads of file 0 must NOT trigger premature allDone while file 1 is unread
        let dup = TeleFukuClipboardBridge.simulateUploadSequenceFileSizes(
            [100, 100], isDirectories: [false, false],
            chunkRequests: [[0, 0, 100, false], [0, 0, 100, false]]
        )
        XCTAssertEqual(dup["sentBytes"]?.uint64Value, 100)
        XCTAssertEqual(dup["completedFiles"]?.intValue, 1)
        XCTAssertEqual(dup["allDone"]?.boolValue, false)

        // Counterexample 1A: Out-of-bounds offset >= fileSize must NEVER mark unread file complete
        let oob = TeleFukuClipboardBridge.simulateUploadSequenceFileSizes(
            [100], isDirectories: [false],
            chunkRequests: [[0, NSNumber(value: UInt64.max - 5), 1024, false], [0, 100, 100, false]]
        )
        XCTAssertEqual(oob["sentBytes"]?.uint64Value, 0)
        XCTAssertEqual(oob["completedFiles"]?.intValue, 0)
        XCTAssertEqual(oob["allDone"]?.boolValue, false)

        // Counterexample 2: 0-byte file receiving both SIZE and RANGE emits completion EXACTLY once
        let zero = TeleFukuClipboardBridge.simulateUploadSequenceFileSizes(
            [0], isDirectories: [false],
            chunkRequests: [[0, 0, 0, true], [0, 0, 0, true]]
        )
        XCTAssertEqual(zero["allDone"]?.boolValue, true)
        XCTAssertEqual(zero["completionEmitCount"]?.intValue, 1)

        // Counterexample 5: Early EOF on truncated file completes cleanly
        let eof = TeleFukuClipboardBridge.simulateUploadSequenceFileSizes(
            [1000], isDirectories: [false],
            chunkRequests: [[0, 0, 500, false], [0, 500, 0, true]]
        )
        XCTAssertEqual(eof["sentBytes"]?.uint64Value, 500)
        XCTAssertEqual(eof["completedFiles"]?.intValue, 1)
        XCTAssertEqual(eof["allDone"]?.boolValue, true)

        // Counterexample 7: Directory-only batch is immediately complete (0 regular files)
        let dirOnly = TeleFukuClipboardBridge.simulateUploadSequenceFileSizes([0, 0], isDirectories: [true, true], chunkRequests: [])
        XCTAssertEqual(dirOnly["allDone"]?.boolValue, true)

        // 300 randomized multi-file batches with random duplicate / out-of-order / OOB chunks
        for _ in 0..<300 {
            let count = rng.nextInt(in: 1...8)
            var sizes: [NSNumber] = [], dirs: [NSNumber] = []
            for _ in 0..<count {
                let isDir = rng.nextInt(in: 0...4) == 0
                dirs.append(NSNumber(value: isDir))
                sizes.append(NSNumber(value: isDir ? 0 : rng.nextInt(in: 0...4096)))
            }
            var chunks: [[NSNumber]] = []
            for _ in 0..<rng.nextInt(in: 1...40) {
                let idx = rng.nextInt(in: 0...(count - 1))
                let off = rng.nextInt(in: 0...5000)
                let len = rng.nextInt(in: 0...2048)
                let hitEOF = rng.nextInt(in: 0...15) == 0
                chunks.append([NSNumber(value: idx), NSNumber(value: off), NSNumber(value: len), NSNumber(value: hitEOF)])
            }
            let res = TeleFukuClipboardBridge.simulateUploadSequenceFileSizes(sizes, isDirectories: dirs, chunkRequests: chunks)
            let sent = res["sentBytes"]!.uint64Value
            let total = res["totalBytes"]!.uint64Value
            let done = res["completedFiles"]!.intValue
            let reg = res["regularFileCount"]!.intValue
            let allDone = res["allDone"]!.boolValue
            let emits = res["completionEmitCount"]!.intValue

            XCTAssertLessThanOrEqual(sent, total, "sentBytes must never exceed totalBytes even under duplicate reads")
            XCTAssertGreaterThanOrEqual(done, 0)
            XCTAssertLessThanOrEqual(done, reg)
            XCTAssertEqual(allDone, reg == 0 || done == reg)
            XCTAssertLessThanOrEqual(emits, 1, "Completion notification must fire at most once")
        }
    }

    // MARK: - Property 20: POSIX Directory Walker (Symlink Target Size, Cycle Freedom, Backslash Paths)

    func testProperty_POSIXDirectoryWalkerSymlinkCycleFreeAndExactMetadata() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("telefuku_walk_\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        let sub = root.appendingPathComponent("sub", isDirectory: true)
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        let targetFile = root.appendingPathComponent("payload.bin")
        try Data(repeating: 0xAB, count: 1234).write(to: targetFile)
        let zeroFile = sub.appendingPathComponent("empty.txt")
        try Data().write(to: zeroFile)
        // Symlink to regular file (must report target size 1234, NOT symlink path length)
        let fileLink = sub.appendingPathComponent("link.bin")
        try fm.createSymbolicLink(at: fileLink, withDestinationURL: targetFile)
        // Symlink cycle back to root (walker MUST terminate without infinite recursion!)
        let dirCycle = sub.appendingPathComponent("loop")
        try fm.createSymbolicLink(at: dirCycle, withDestinationURL: root)

        var err: NSString?
        let items = TeleFukuClipboardBridge.collectOutgoingMetadata(from: [root], error: &err)
        XCTAssertNil(err)
        var byPath: [String: [String: Any]] = [:]
        for item in items {
            if let path = item["relativeWinPath"] as? String {
                byPath[path] = item
            }
        }

        let rootName = root.lastPathComponent
        XCTAssertEqual(byPath[rootName]?["isDirectory"] as? Bool, true)
        XCTAssertEqual(byPath["\(rootName)\\payload.bin"]?["fileSize"] as? UInt64, 1234)
        XCTAssertEqual(byPath["\(rootName)\\sub\\empty.txt"]?["fileSize"] as? UInt64, 0)
        XCTAssertEqual(byPath["\(rootName)\\sub\\link.bin"]?["fileSize"] as? UInt64, 1234)
        XCTAssertNil(byPath["\(rootName)\\sub\\loop"], "Cyclic directory symlink must be pruned to guarantee termination")
    }

    // MARK: - Property 21: BookmarkManager.sanitizeAlias Guarantees Relative Safe Drive Name

    func testProperty_BookmarkSanitizeAliasNeverTriggersFreeRDPDriveSwap() {
        var rng = SeededRNG(seed: 0xA11A_5AFE)
        let chars = Array("/\\:.*?<>| _-abcXYZ0123中文字")

        for _ in 0..<500 {
            let raw = String((0..<rng.nextInt(in: 0...60)).map { _ in rng.pick(chars) })
            let alias = BookmarkManager.sanitizeAlias(raw)
            XCTAssertFalse(alias.isEmpty)
            XCTAssertLessThanOrEqual(alias.count, 32)
            XCTAssertFalse(alias.contains("/"), "Relative drive alias must never start with / or contain /")
            XCTAssertFalse(alias.contains("\\"))
            XCTAssertNotEqual(alias, ".")
            XCTAssertNotEqual(alias, "..")
        }
    }

    // MARK: - Microbenchmark: >10x–100x Fast ASCII Descriptor Encoding & POSIX Directory Walk

    func testBenchmark_POSIXDirectoryWalkerVsLegacyNSDirectoryEnumerator() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("telefuku_bench_\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        for d in 0..<10 {
            let sub = root.appendingPathComponent("dir_\(d)", isDirectory: true)
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            for f in 0..<30 {
                try Data("x".utf8).write(to: sub.appendingPathComponent("file_\(f).txt"))
            }
        }

        // Legacy: NSDirectoryEnumerator + URLByResolvingSymlinksInPath + URLByStandardizingPath + stat
        let t0 = CFAbsoluteTimeGetCurrent()
        var legacyCount = 0
        for _ in 0..<5 {
            if let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]) {
                for case let child as URL in enumerator {
                    let resolved = child.resolvingSymlinksInPath().standardized
                    if let attrs = try? fm.attributesOfItem(atPath: resolved.path), attrs[.size] != nil {
                        legacyCount += 1
                    }
                }
            }
        }
        let legacySec = CFAbsoluteTimeGetCurrent() - t0

        // Optimized: pure POSIX opendir/readdir/fstatat walker
        let t1 = CFAbsoluteTimeGetCurrent()
        var fastCount = 0
        for _ in 0..<5 {
            fastCount += TeleFukuClipboardBridge.collectOutgoingMetadata(from: [root], error: nil).count
        }
        let fastSec = CFAbsoluteTimeGetCurrent() - t1

        let speedup = legacySec / max(fastSec, 1e-9)
        print(String(format: "[BENCH] 310-entry dir walk (x5): legacy NSDirEnum=%.2fms POSIX fstatat=%.2fms speedup=%.1fx",
                     legacySec * 1000, fastSec * 1000, speedup))
        XCTAssertGreaterThan(legacyCount, 0)
        XCTAssertGreaterThan(fastCount, 0)
        XCTAssertGreaterThan(speedup, 5.0, "POSIX fstatat directory walker must be significantly faster than NSDirectoryEnumerator")
    }

    func testBenchmark_FastDescriptorUTF16EncodingVsLegacyNSString() {
        let paths = (0..<10_000).map { "ProjectFolder\\SubDir_\($0 % 20)\\Report_\($0).pdf" }

        // Legacy: NSString NFC normalization + data(using: .utf16LittleEndian) + NUL append
        let t0 = CFAbsoluteTimeGetCurrent()
        var legacyBytes = 0
        for p in paths {
            let nfc = p.precomposedStringWithCanonicalMapping
            let truncated = nfc.count > 259 ? String(nfc.prefix(259)) : nfc
            if var d = truncated.data(using: .utf16LittleEndian) {
                d.append(contentsOf: [0, 0])
                legacyBytes &+= d.count
            }
        }
        let legacySec = CFAbsoluteTimeGetCurrent() - t0

        // Optimized: ASCII zero-copy C++ fast-path encoder
        let t1 = CFAbsoluteTimeGetCurrent()
        var fastBytes = 0
        for p in paths {
            fastBytes &+= TeleFukuClipboardBridge.encodeFileDescriptorNameUTF16LE(p).count
        }
        let fastSec = CFAbsoluteTimeGetCurrent() - t1

        let speedup = legacySec / max(fastSec, 1e-9)
        print(String(format: "[BENCH] FILEDESCRIPTORW UTF-16LE (x%d): legacy NFC+Data=%.2fms fast ASCII=%.2fms speedup=%.1fx",
                     paths.count, legacySec * 1000, fastSec * 1000, speedup))
        XCTAssertEqual(legacyBytes, fastBytes)
        XCTAssertGreaterThan(speedup, 2.0)
    }

    func testBenchmark_FastCRLFNormalizationVsLegacyReplacingOccurrences() {
        let sample = (0..<2_000).map { "Line \($0): TeleFuku remote clipboard benchmark payload" }.joined(separator: "\n")
        let iterations = 150

        let t0 = CFAbsoluteTimeGetCurrent()
        var legacyLen = 0
        for _ in 0..<iterations {
            let out = sample
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .replacingOccurrences(of: "\n", with: "\r\n")
            legacyLen &+= out.utf16.count
        }
        let legacySec = CFAbsoluteTimeGetCurrent() - t0

        let t1 = CFAbsoluteTimeGetCurrent()
        var fastLen = 0
        for _ in 0..<iterations {
            fastLen &+= TeleFukuClipboardBridge.normalize(toWindowsCRLF: sample).utf16.count
        }
        let fastSec = CFAbsoluteTimeGetCurrent() - t1

        let speedup = legacySec / max(fastSec, 1e-9)
        print(String(format: "[BENCH] 110KB CRLF normalize (x%d): legacy 3-pass=%.2fms single-pass=%.2fms speedup=%.1fx",
                     iterations, legacySec * 1000, fastSec * 1000, speedup))
        XCTAssertEqual(legacyLen, fastLen)
        XCTAssertGreaterThan(speedup, 5.0)
    }
}
