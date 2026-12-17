import AppKit
import Carbon.HIToolbox
import XCTest
@testable import TeleFuku

final class KeyboardMapperTests: XCTestCase {
    func testMacSmartMappingCommandCToCtrlC() {
        let downEvents = KeyboardMapper.mapKeyEvent(
            macKeyCode: UInt16(kVK_ANSI_C),
            modifiers: [.command],
            isKeyDown: true,
            smartMapping: true
        )

        // Should release Win, press Left Ctrl (0x1D), press C (0x2E)
        XCTAssertEqual(downEvents.count, 3)
        XCTAssertEqual(downEvents[1], RDPKeyEvent(scancode: 0x1D, isExtended: false, isKeyDown: true))
        XCTAssertEqual(downEvents[2], RDPKeyEvent(scancode: 0x2E, isExtended: false, isKeyDown: true))

        let upEvents = KeyboardMapper.mapKeyEvent(
            macKeyCode: UInt16(kVK_ANSI_C),
            modifiers: [.command],
            isKeyDown: false,
            smartMapping: true
        )
        XCTAssertEqual(upEvents.count, 2)
        XCTAssertEqual(upEvents[0], RDPKeyEvent(scancode: 0x2E, isExtended: false, isKeyDown: false))
        XCTAssertEqual(upEvents[1], RDPKeyEvent(scancode: 0x1D, isExtended: false, isKeyDown: false))
    }

    func testRawScancodePassthroughDoesNotRemapCommand() {
        let events = KeyboardMapper.mapKeyEvent(
            macKeyCode: UInt16(kVK_ANSI_C),
            modifiers: [.command],
            isKeyDown: true,
            smartMapping: false
        )
        XCTAssertEqual(events, [RDPKeyEvent(scancode: 0x2E, isExtended: false, isKeyDown: true)])
    }

    func testSpecialActionCtrlAltDelSequence() {
        let seq = KeyboardMapper.scancodes(for: .ctrlAltDel)
        XCTAssertEqual(seq.count, 6)
        XCTAssertEqual(seq[0], RDPKeyEvent(scancode: 0x1D, isExtended: false, isKeyDown: true))
        XCTAssertEqual(seq[1], RDPKeyEvent(scancode: 0x38, isExtended: false, isKeyDown: true))
        XCTAssertEqual(seq[2], RDPKeyEvent(scancode: 0x53, isExtended: true, isKeyDown: true))
        XCTAssertEqual(seq[5], RDPKeyEvent(scancode: 0x1D, isExtended: false, isKeyDown: false))
    }

    func testReleaseAllModifiersReleasesAllEightWindowsModifiers() {
        let releaseEvents = KeyboardMapper.releaseAllModifiersEvents()
        XCTAssertEqual(releaseEvents.count, 8)
        XCTAssertTrue(releaseEvents.allSatisfy { !$0.isKeyDown })
    }
}
