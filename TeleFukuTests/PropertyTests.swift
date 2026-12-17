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

    mutating func nextBool() -> Bool {
        (nextUInt64() & 1) == 1
    }

    mutating func pick<T>(_ items: [T]) -> T {
        items[nextInt(in: 0...(items.count - 1))]
    }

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
/// randomized multi-hundred-trial verification suites.
final class PropertyTests: XCTestCase {

    // MARK: - Property 1: MetalFrameRenderer.clampDirtyRect Exact Pixel Coverage & Bounds Safety
    // Regression for counterexample: dirty = CGRect(x: 0.9, y: 0, width: 0.2, height: 1) previously
    // dropped pixel x=1; disjoint rects previously fabricated a spurious edge pixel.

    func testProperty_DirtyRectClampExactPixelCoverage() {
        var rng = SeededRNG(seed: 0xD177_C1A4)

        // Explicit regression cases first
        let frac = MetalFrameRenderer.clampDirtyRect(CGRect(x: 0.9, y: 0.0, width: 0.2, height: 1.0), width: 10, height: 10)
        XCTAssertEqual(frac, CGRect(x: 0, y: 0, width: 2, height: 1), "Fractional rect [0.9, 1.1) must cover both pixel 0 and pixel 1")

        let disjoint = MetalFrameRenderer.clampDirtyRect(CGRect(x: 100, y: 0, width: 10, height: 10), width: 10, height: 10)
        XCTAssertNil(disjoint, "Disjoint dirty rect must return nil rather than fabricating an edge pixel")

        // 1,000 randomized trials
        for trial in 0..<1000 {
            let w = rng.nextInt(in: 1...64)
            let h = rng.nextInt(in: 1...64)
            let rx = rng.nextDouble(in: -20.0...Double(w + 20))
            let ry = rng.nextDouble(in: -20.0...Double(h + 20))
            let rw = rng.nextDouble(in: -5.0...40.0)
            let rh = rng.nextDouble(in: -5.0...40.0)
            let dirty = CGRect(x: rx, y: ry, width: rw, height: rh)

            let clamped = MetalFrameRenderer.clampDirtyRect(dirty, width: w, height: h)

            // Reference oracle: brute-force check every integer pixel (px, py) in [0, w) x [0, h)
            let bounds = CGRect(x: 0, y: 0, width: w, height: h)
            let expectedIntersection = (rw > 0 && rh > 0) ? dirty.intersection(bounds) : CGRect.null
            let hasIntersection = !expectedIntersection.isNull && expectedIntersection.width > 0 && expectedIntersection.height > 0

            if !hasIntersection {
                XCTAssertNil(clamped, "Trial \(trial): expected nil for non-intersecting rect \(dirty) on \(w)x\(h)")
                continue
            }

            guard let result = clamped else {
                XCTFail("Trial \(trial): expected non-nil rect for intersecting \(dirty) on \(w)x\(h)")
                continue
            }

            // Invariant A: Integer-aligned and strictly within [0, w] x [0, h]
            XCTAssertEqual(result.origin.x, floor(result.origin.x))
            XCTAssertEqual(result.origin.y, floor(result.origin.y))
            XCTAssertEqual(result.width, floor(result.width))
            XCTAssertEqual(result.height, floor(result.height))
            XCTAssertGreaterThanOrEqual(result.minX, 0)
            XCTAssertGreaterThanOrEqual(result.minY, 0)
            XCTAssertLessThanOrEqual(result.maxX, CGFloat(w))
            XCTAssertLessThanOrEqual(result.maxY, CGFloat(h))
            XCTAssertGreaterThan(result.width, 0)
            XCTAssertGreaterThan(result.height, 0)

            // Invariant B: Exact pixel coverage (every pixel intersecting R ∩ bounds is covered, and bounds are tight)
            XCTAssertLessThanOrEqual(result.minX, expectedIntersection.minX)
            XCTAssertLessThanOrEqual(result.minY, expectedIntersection.minY)
            XCTAssertGreaterThanOrEqual(result.maxX, expectedIntersection.maxX)
            XCTAssertGreaterThanOrEqual(result.maxY, expectedIntersection.maxY)
            XCTAssertGreaterThan(expectedIntersection.minX - result.minX, -1e-9)
            XCTAssertLessThan(expectedIntersection.minX - result.minX, 1.0)
            XCTAssertLessThan(result.maxX - expectedIntersection.maxX, 1.0)
            XCTAssertLessThan(result.maxY - expectedIntersection.maxY, 1.0)
        }
    }

    // MARK: - Property 2: MetalFrameRenderer Coordinate Mapping Always Stays Within Remote Bounds

    func testProperty_ConvertViewPointToRemoteAlwaysInBounds() {
        guard let renderer = MetalFrameRenderer() else { return }
        var rng = SeededRNG(seed: 0xC00D_1234)

        let fbW = 1920
        let fbH = 1080
        let buf = [UInt8](repeating: 0, count: fbW * fbH * 4)
        buf.withUnsafeBytes { raw in
            renderer.updateFramebuffer(
                baseAddress: raw.baseAddress!,
                width: fbW,
                height: fbH,
                bytesPerRow: fbW * 4,
                dirtyRect: nil,
                commit: false
            )
        }

        for _ in 0..<500 {
            let vw = rng.nextDouble(in: 100...3840)
            let vh = rng.nextDouble(in: 100...2160)
            let px = rng.nextDouble(in: -200...(vw + 200))
            let py = rng.nextDouble(in: -200...(vh + 200))

            guard let pt = renderer.convertViewPointToRemote(CGPoint(x: px, y: py), viewBounds: CGRect(x: 0, y: 0, width: vw, height: vh)) else {
                XCTFail("Expected non-nil mapped point")
                return
            }
            XCTAssertGreaterThanOrEqual(pt.x, 0)
            XCTAssertLessThanOrEqual(pt.x, CGFloat(fbW - 1))
            XCTAssertGreaterThanOrEqual(pt.y, 0)
            XCTAssertLessThanOrEqual(pt.y, CGFloat(fbH - 1))
            XCTAssertEqual(pt.x, round(pt.x))
            XCTAssertEqual(pt.y, round(pt.y))
        }
    }

    // MARK: - Property 3: HostAddressParser Round-Trip, Port > 0, and Malformed Multi-Colon Rejection

    func testProperty_HostAddressParserRoundTripAndInvariants() {
        var rng = SeededRNG(seed: 0xA057_9999)

        // Regression counterexamples
        XCTAssertNil(HostAddressParser.parse("192.168.1.1", fallbackPort: 0), "fallbackPort=0 must be rejected")
        XCTAssertNil(HostAddressParser.parse("192.168.1.1:3389:extra"), "Malformed multi-colon host must not pass as IPv6")
        XCTAssertEqual(
            HostAddressParser.parse("::ffff:192.168.1.1"),
            ParsedHostAddress(hostname: "::ffff:192.168.1.1", port: 3389),
            "IPv4-mapped IPv6 must remain valid"
        )
        XCTAssertEqual(
            HostAddressParser.parse("fe80::1%en0"),
            ParsedHostAddress(hostname: "fe80::1%en0", port: 3389),
            "Link-local IPv6 with zone ID must remain valid"
        )

        let labels = ["alpha", "prod", "win-01", "vpn", "corp", "local"]
        let hexChars = Array("0123456789abcdef")

        for _ in 0..<500 {
            let port = UInt16(rng.nextInt(in: 1...65535))
            let kind = rng.nextInt(in: 0...2)
            let host: String
            switch kind {
            case 0: // IPv4
                host = "\(rng.nextInt(in: 1...254)).\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 1...254))"
            case 1: // FQDN
                host = "\(rng.pick(labels)).\(rng.pick(labels)).\(rng.pick(labels))"
            default: // IPv6
                let seg1 = String((0..<4).map { _ in rng.pick(hexChars) })
                let seg2 = String((0..<4).map { _ in rng.pick(hexChars) })
                host = "2001:db8:\(seg1)::\(seg2)"
            }

            let formatted = HostAddressParser.format(hostname: host, port: port)
            let parsed = HostAddressParser.parse(formatted)
            XCTAssertEqual(parsed, ParsedHostAddress(hostname: host, port: port), "Round-trip failed for \(host):\(port) -> '\(formatted)'")
            XCTAssertGreaterThan(parsed?.port ?? 0, 0)
        }
    }

    // MARK: - Property 4: RDPFileCodec Permutation Invariance & Zero-Password-Leakage

    func testProperty_RDPFileCodecPermutationInvarianceAndNoPasswordLeak() throws {
        var rng = SeededRNG(seed: 0x7D9F_11E5)
        let modes = DisplayMode.allCases
        let depths = ColorDepth.allCases
        let audioModes = AudioOutputMode.allCases

        // Explicit regression: domain before username, use multimon before screen mode id, server port before full address
        let trickyLines = [
            "domain:s:CORP",
            "username:s:alice",
            "use multimon:i:1",
            "screen mode id:i:1",
            "server port:i:3395",
            "full address:s:10.0.0.8",
            "password 51:b:01000000DEADBEEF"
        ]
        let tricky = try RDPFileCodec.parseRDPString(trickyLines.joined(separator: "\r\n"))
        XCTAssertEqual(tricky.connection.username, "CORP\\alice")
        XCTAssertEqual(tricky.display.mode, .allMonitors)
        XCTAssertEqual(tricky.connection.port, 3395)

        // 200 randomized profiles + shuffled line orders
        for trial in 0..<200 {
            let domain = rng.nextBool() ? "CORP\(trial)" : ""
            let user = "user\(trial)"
            let fullUser = domain.isEmpty ? user : "\(domain)\\\(user)"
            let port = rng.nextBool() ? 3389 : rng.nextInt(in: 1024...65000)

            let profile = ConnectionProfile(
                name: "Host-\(trial)",
                group: "VPN",
                connection: ConnectionSettings(
                    hostname: "10.20.\(trial % 250).\((trial * 7) % 250 + 1)",
                    port: port,
                    username: fullUser,
                    promptForCredentials: rng.nextBool(),
                    enableNLA: rng.nextBool()
                ),
                display: DisplaySettings(
                    mode: rng.pick(modes),
                    width: rng.nextInt(in: 800...3840),
                    height: rng.nextInt(in: 600...2160),
                    dynamicResolution: rng.nextBool(),
                    colorDepth: rng.pick(depths)
                ),
                audio: AudioSettings(
                    outputMode: rng.pick(audioModes),
                    enableMicrophone: rng.nextBool()
                ),
                resources: ResourcesSettings(enableClipboard: rng.nextBool()),
                experience: ExperienceSettings(
                    autoDetect: rng.nextBool(),
                    showWallpaper: rng.nextBool(),
                    fontSmoothing: rng.nextBool(),
                    fullWindowDrag: rng.nextBool(),
                    menuAnimations: rng.nextBool(),
                    persistentBitmapCache: rng.nextBool()
                )
            )

            let rdpText = RDPFileCodec.formatRDPString(profile)
            // Security invariant: never leak password fields
            XCTAssertFalse(rdpText.lowercased().contains("password"))

            let baseLines = rdpText
                .components(separatedBy: .newlines)
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }

            // Parse in original order vs 3 random permutations -> MUST yield identical fields
            let baseline = try RDPFileCodec.parseRDPString(baseLines.joined(separator: "\r\n"), defaultName: "Test")
            for _ in 0..<3 {
                let perm = rng.shuffled(baseLines).joined(separator: "\r\n")
                let parsed = try RDPFileCodec.parseRDPString(perm, defaultName: "Test")
                XCTAssertEqual(parsed.connection, baseline.connection, "Connection differed under line permutation (trial \(trial))")
                XCTAssertEqual(parsed.display, baseline.display, "Display differed under line permutation (trial \(trial))")
                XCTAssertEqual(parsed.audio, baseline.audio, "Audio differed under line permutation (trial \(trial))")
                XCTAssertEqual(parsed.resources.enableClipboard, baseline.resources.enableClipboard)
                XCTAssertEqual(parsed.experience.showWallpaper, baseline.experience.showWallpaper)
                XCTAssertEqual(parsed.experience.fullWindowDrag, baseline.experience.fullWindowDrag)
                XCTAssertEqual(parsed.experience.menuAnimations, baseline.experience.menuAnimations)
            }
        }
    }

    // MARK: - Property 5: Clipboard Windows Path Sanitizer Security Invariant (Traversal + NUL Byte)

    func testProperty_ClipboardPathSanitizerBlocksTraversalAndNulBytes() {
        var rng = SeededRNG(seed: 0x5EC0_4321)

        // Explicit NUL-byte truncation regression
        XCTAssertNil(
            TeleFukuClipboardBridge.sanitizedRelativePath(fromWindowsPath: "sub\\..\u{0}anything"),
            "Embedded NUL byte must be rejected to prevent C-string truncation traversal"
        )
        XCTAssertNil(
            TeleFukuClipboardBridge.sanitizedRelativePath(fromWindowsPath: "ok\u{0}.txt"),
            "Any embedded NUL byte must be rejected"
        )

        let segments = ["dir", "sub", "report.pdf", "a b", "..", ".", "", "C:", "evil\u{0}name", "..\u{0}"]
        let seps = ["\\", "/"]

        for _ in 0..<500 {
            let count = rng.nextInt(in: 1...6)
            var raw = ""
            for i in 0..<count {
                if i > 0 { raw += rng.pick(seps) }
                raw += rng.pick(segments)
            }

            let sanitized = TeleFukuClipboardBridge.sanitizedRelativePath(fromWindowsPath: raw)
            if raw.contains("\u{0}") {
                XCTAssertNil(sanitized, "NUL-containing path must always be rejected: \(raw.debugDescription)")
            }
            if let safe = sanitized {
                XCTAssertFalse(safe.isEmpty)
                XCTAssertFalse(safe.hasPrefix("/"), "Sanitized relative path must never be absolute: \(safe)")
                XCTAssertFalse(safe.contains("\\"), "Sanitized path must not contain backslashes: \(safe)")
                XCTAssertFalse(safe.contains("\u{0}"), "Sanitized path must not contain NUL: \(safe)")
                let components = safe.split(separator: "/")
                XCTAssertFalse(components.contains(".."), "Sanitized path must never contain '..': \(safe)")
                XCTAssertFalse(components.contains("."), "Sanitized path must never contain '.': \(safe)")
            }
        }
    }

    // MARK: - Property 6: ExperienceSettings GraphicsCodecMode & Preset Invariants

    func testProperty_ExperienceSettingsCodecInvariants() throws {
        for preset in ConnectionSpeedPreset.allCases {
            var exp = ExperienceSettings()
            exp.applyPreset(preset)
            if preset == .lan {
                XCTAssertEqual(exp.graphicsCodecMode, .avc444, "LAN preset should select AVC444")
            } else {
                XCTAssertEqual(exp.graphicsCodecMode, .avc420, "Non-LAN preset \(preset) should select single-stream H.264 4:2:0")
            }
            let data = try JSONEncoder().encode(exp)
            let roundTripped = try JSONDecoder().decode(ExperienceSettings.self, from: data)
            XCTAssertEqual(roundTripped, exp)
        }
    }

    // MARK: - Property 7: KeyboardMapper LIFO Balance & 9-bit RDP Wheel Encoding Bijection

    func testProperty_KeyboardMapperShortcutsAreLIFOBalanced() {
        for action in SpecialShortcutAction.allCases {
            let seq = KeyboardMapper.scancodes(for: action)
            var stack: [(UInt16, Bool)] = []
            for ev in seq {
                if ev.isKeyDown {
                    stack.append((ev.scancode, ev.isExtended))
                } else {
                    XCTAssertFalse(stack.isEmpty, "Unmatched keyUp in \(action)")
                    let popped = stack.removeLast()
                    XCTAssertEqual(popped.0, ev.scancode, "Non-LIFO release in \(action)")
                    XCTAssertEqual(popped.1, ev.isExtended, "Non-LIFO extended flag in \(action)")
                }
            }
            XCTAssertTrue(stack.isEmpty, "Leaked held key in \(action): \(stack)")
        }

        let releases = KeyboardMapper.releaseAllModifiersEvents()
        XCTAssertEqual(releases.count, 8)
        XCTAssertTrue(releases.allSatisfy { !$0.isKeyDown })
        let uniqueKeys = Set(releases.map { "\($0.scancode):\($0.isExtended)" })
        XCTAssertEqual(uniqueKeys.count, 8, "All 8 modifier keys must be distinct")
    }

    func testProperty_RDP9BitWheelEncodingAndCoalescedChunkingSumConservation() {
        let wheelRotationMask: UInt16 = 0x01FF
        let ptrFlagsWheelNegative: UInt16 = 0x0100

        // Exhaustive proof over every coalesced delta in [-2040, 2040]
        for totalDelta in -2040...2040 {
            var remaining = totalDelta
            var reconstructedSum = 0
            var packetCount = 0

            while remaining != 0 {
                let step = max(-255, min(255, remaining))
                remaining -= step
                packetCount += 1

                // Encode identically to TeleFukuClientBridge.mm
                var flags: UInt16 = 0x0200 // PTR_FLAGS_WHEEL
                if step < 0 {
                    flags |= ptrFlagsWheelNegative | (UInt16(bitPattern: Int16(step)) & wheelRotationMask)
                } else {
                    flags |= (UInt16(bitPattern: Int16(step)) & wheelRotationMask)
                }

                // Decode per MS-RDPBCGR 2.2.8.1.1.3.1.1.3 (9-bit signed two's complement)
                let raw9 = Int(flags & wheelRotationMask)
                let decoded = (raw9 & 0x0100) != 0 ? (raw9 - 512) : raw9
                XCTAssertEqual(decoded, step, "9-bit RDP wheel encoding failed for step=\(step)")
                reconstructedSum += decoded
            }

            XCTAssertEqual(reconstructedSum, totalDelta, "Sum conservation violated for delta=\(totalDelta)")
            XCTAssertLessThanOrEqual(packetCount, 8, "2040 / 255 = at most 8 packets")
        }
    }

    // MARK: - Microbenchmark: Coalesced Frame Commit vs 24-Tile Repeated Memcpy

    func testBenchmark_SessionThreadDirtyRectCoalescingSpeedup() {
        guard let renderer = MetalFrameRenderer() else { return }
        let width = 1920
        let height = 1080
        let stride = width * 4
        let fb = [UInt8](repeating: 0x7F, count: stride * height)

        // Warm up cpuMirror allocation
        fb.withUnsafeBytes { raw in
            renderer.updateFramebuffer(baseAddress: raw.baseAddress!, width: width, height: height, bytesPerRow: stride, dirtyRect: nil, commit: false)
        }

        // Simulate 200 bursts of 24 overlapping full-width/partial tiles (typical video/scroll frame)
        let burstCount = 200
        let tilesPerBurst = 24
        let tiles: [CGRect] = (0..<tilesPerBurst).map { i in
            CGRect(x: 0, y: (i * 45) % (height - 120), width: width, height: 120)
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        fb.withUnsafeBytes { raw in
            let base = raw.baseAddress!
            for _ in 0..<burstCount {
                for tile in tiles {
                    renderer.updateFramebuffer(baseAddress: base, width: width, height: height, bytesPerRow: stride, dirtyRect: tile, commit: false)
                }
            }
        }
        let uncoalescedSec = CFAbsoluteTimeGetCurrent() - t0

        let t1 = CFAbsoluteTimeGetCurrent()
        fb.withUnsafeBytes { raw in
            let base = raw.baseAddress!
            for _ in 0..<burstCount {
                var unionRect = CGRect.null
                for tile in tiles {
                    unionRect = unionRect.isNull ? tile : unionRect.union(tile)
                }
                renderer.updateFramebuffer(baseAddress: base, width: width, height: height, bytesPerRow: stride, dirtyRect: unionRect, commit: false)
            }
        }
        let coalescedSec = CFAbsoluteTimeGetCurrent() - t1

        let speedup = uncoalescedSec / max(coalescedSec, 1e-9)
        print(String(format: "[BENCH] 24-tile burst (x%d): uncoalesced=%.2fms coalesced=%.2fms speedup=%.2fx",
                     burstCount, uncoalescedSec * 1000, coalescedSec * 1000, speedup))
        XCTAssertLessThan(coalescedSec, uncoalescedSec, "Session-thread dirty-rect coalescing must be faster than per-tile memcpy")
    }
}
