import AppKit
import QuartzCore
import SwiftUI

/// Mouse button flags matching FreeRDP PTR_FLAGS.
public enum RDPMouseButton: UInt16 {
    case left = 0x1000
    case right = 0x2000
    case middle = 0x4000
}

public protocol RDPCanvasInputHandler: AnyObject {
    var smartKeyMappingEnabled: Bool { get }
    var captureSystemShortcutsEnabled: Bool { get }
    var dynamicResolutionEnabled: Bool { get }
    var retinaOptimizationEnabled: Bool { get }

    func sendKeyEvents(_ events: [RDPKeyEvent])
    func sendMouseMove(x: UInt16, y: UInt16)
    func sendMouseButton(_ button: RDPMouseButton, isDown: Bool, x: UInt16, y: UInt16)
    func sendMouseWheel(deltaX: Int16, deltaY: Int16, x: UInt16, y: UInt16)
    func requestDynamicResize(width: Int, height: Int, scaleFactor: Int)
    func setFileDragHovering(_ isHovering: Bool, fileCount: Int)
    func handleDroppedFiles(_ urls: [URL], atRemoteX x: UInt16, y: UInt16)
}

/// Direct CAMetalLayer-backed NSView for zero-latency rendering, hardware NSCursor updates,
/// keyboard/mouse/trackpad input capture, and debounced dynamic resolution resizing.
public final class InteractiveRDPMetalView: NSView {
    public weak var renderer: MetalFrameRenderer?
    public weak var inputHandler: RDPCanvasInputHandler?

    private var trackingAreaRef: NSTrackingArea?
    private var localKeyMonitor: Any?
    private var resizeWorkItem: DispatchWorkItem?
    private var lastRequestedSize: CGSize = .zero
    private var currentCursor: NSCursor = .arrow
    private var isPointerInside: Bool = false

    // Stateful modifier tracker: prevents stuck Ctrl/Alt/Shift/Win on ⌘+C release order or focus loss.
    private var syntheticCtrlActive = false
    private var remoteCtrlDown = false
    private var remoteAltDown = false
    private var remoteShiftDown = false
    private var remoteWinDown = false
    private var windowObservers: [NSObjectProtocol] = []

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureView()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureView()
    }

    private func configureView() {
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        registerForDraggedTypes([.fileURL])
    }

    public override func makeBackingLayer() -> CALayer { CAMetalLayer() }
    public var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }
    public override var acceptsFirstResponder: Bool { true }
    public override var canBecomeKeyView: Bool { true }

    public func applyRemoteCursor(_ cursor: NSCursor?, hidden: Bool) {
        let target: NSCursor = hidden ? Self.transparentCursor : (cursor ?? .arrow)
        guard target !== currentCursor else { return }
        currentCursor = target
        if isPointerInside { currentCursor.set() }
    }

    public override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: currentCursor)
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            releaseAllHeldModifiers()
            removeWindowFocusObservers()
            removeSystemShortcutMonitor()
            resizeWorkItem?.cancel()
            resizeWorkItem = nil
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            window.makeFirstResponder(self)
            installWindowFocusObservers(for: window)
            installSystemShortcutMonitor()
            syncMetalLayer(attach: true)
        } else {
            removeWindowFocusObservers()
            removeSystemShortcutMonitor()
        }
    }

    private func installWindowFocusObservers(for window: NSWindow) {
        removeWindowFocusObservers()
        let nc = NotificationCenter.default
        let handler: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.releaseAllHeldModifiers() }
        }
        windowObservers = [
            nc.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main, using: handler),
            nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main, using: handler)
        ]
    }

    private func removeWindowFocusObservers() {
        let nc = NotificationCenter.default
        windowObservers.forEach { nc.removeObserver($0) }
        windowObservers.removeAll()
    }

    public func releaseAllHeldModifiers() {
        syntheticCtrlActive = false
        remoteCtrlDown = false
        remoteAltDown = false
        remoteShiftDown = false
        remoteWinDown = false
        inputHandler?.sendKeyEvents(KeyboardMapper.releaseAllModifiersEvents())
    }

    /// Reconciles tracked remote modifier state with ground-truth macOS `NSEvent.modifierFlags`.
    private func reconcileRemoteModifiers(with flags: NSEvent.ModifierFlags, allowSyntheticCtrl: Bool = false) {
        guard let handler = inputHandler else { return }
        var fixes: [RDPKeyEvent] = []

        if syntheticCtrlActive && (!flags.contains(.command) || !allowSyntheticCtrl) {
            syntheticCtrlActive = false
            if !flags.contains(.control) {
                fixes.append(RDPKeyEvent(scancode: KeyboardMapper.leftCtrl.code, isKeyDown: false))
                remoteCtrlDown = false
            }
        }
        if remoteCtrlDown && !flags.contains(.control) && !syntheticCtrlActive {
            remoteCtrlDown = false
            fixes.append(RDPKeyEvent(scancode: KeyboardMapper.leftCtrl.code, isKeyDown: false))
            fixes.append(RDPKeyEvent(scancode: KeyboardMapper.rightCtrl.code, isExtended: true, isKeyDown: false))
        }
        if remoteAltDown && !flags.contains(.option) {
            remoteAltDown = false
            fixes.append(RDPKeyEvent(scancode: KeyboardMapper.leftAlt.code, isKeyDown: false))
            fixes.append(RDPKeyEvent(scancode: KeyboardMapper.rightAlt.code, isExtended: true, isKeyDown: false))
        }
        if remoteShiftDown && !flags.contains(.shift) {
            remoteShiftDown = false
            fixes.append(RDPKeyEvent(scancode: KeyboardMapper.leftShift.code, isKeyDown: false))
            fixes.append(RDPKeyEvent(scancode: KeyboardMapper.rightShift.code, isKeyDown: false))
        }
        if remoteWinDown && !flags.contains(.command) {
            remoteWinDown = false
            fixes.append(RDPKeyEvent(scancode: KeyboardMapper.leftWin.code, isExtended: true, isKeyDown: false))
            fixes.append(RDPKeyEvent(scancode: KeyboardMapper.rightWin.code, isExtended: true, isKeyDown: false))
        }
        if !fixes.isEmpty { handler.sendKeyEvents(fixes) }
    }

    public override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); syncMetalLayer(attach: false) }
    public override func layout() { super.layout(); syncMetalLayer(attach: false) }
    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncMetalLayer(attach: false)
        scheduleDynamicResizeIfNeeded()
    }

    private func syncMetalLayer(attach: Bool) {
        guard let mLayer = metalLayer else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        if mLayer.contentsScale != scale { mLayer.contentsScale = scale }
        let pixelSize = CGSize(width: max(1, round(bounds.width * scale)), height: max(1, round(bounds.height * scale)))
        if attach {
            renderer?.attach(to: mLayer, drawableSize: pixelSize)
        } else {
            renderer?.updateDrawableSize(pixelSize)
        }
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .inVisibleRect],
            owner: self, userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    public override func mouseEntered(with event: NSEvent) { isPointerInside = true; currentCursor.set() }
    public override func mouseExited(with event: NSEvent) { isPointerInside = false; NSCursor.arrow.set() }
    public override func cursorUpdate(with event: NSEvent) { currentCursor.set() }

    private func scheduleDynamicResizeIfNeeded() {
        guard let handler = inputHandler, handler.dynamicResolutionEnabled,
              bounds.width >= 320, bounds.height >= 240 else { return }

        resizeWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let handler = self.inputHandler else { return }
            let scale = self.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1.0
            let effectiveScale = handler.retinaOptimizationEnabled ? scale : 1.0
            var targetWidth = Int(round(self.bounds.width * effectiveScale))
            targetWidth -= (targetWidth % 2)
            let targetHeight = Int(round(self.bounds.height * effectiveScale))
            let scalePercent = handler.retinaOptimizationEnabled ? min(200, max(100, Int(round(scale * 100)))) : 100

            let targetSize = CGSize(width: targetWidth, height: targetHeight)
            guard targetSize != self.lastRequestedSize, targetWidth >= 640, targetHeight >= 480 else { return }
            self.lastRequestedSize = targetSize
            handler.requestDynamicResize(width: targetWidth, height: targetHeight, scaleFactor: scalePercent)
        }
        resizeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30, execute: work)
    }

    // MARK: - System Shortcut Interception

    private func installSystemShortcutMonitor() {
        removeSystemShortcutMonitor()
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self, let window = self.window, window.isKeyWindow, window.firstResponder === self,
                  let handler = self.inputHandler, handler.captureSystemShortcutsEnabled,
                  KeyboardMapper.isSystemShortcut(macKeyCode: event.keyCode, modifiers: event.modifierFlags) else {
                return event
            }
            let isDown = (event.type == .keyDown)
            if event.modifierFlags.contains(.command) {
                if isDown, let spec = KeyboardMapper.lookupScancode(event.keyCode) {
                    handler.sendKeyEvents([
                        RDPKeyEvent(scancode: KeyboardMapper.leftWin.code, isExtended: true, isKeyDown: true),
                        RDPKeyEvent(scancode: spec.code, isExtended: spec.extended, isKeyDown: true),
                        RDPKeyEvent(scancode: spec.code, isExtended: spec.extended, isKeyDown: false),
                        RDPKeyEvent(scancode: KeyboardMapper.leftWin.code, isExtended: true, isKeyDown: false)
                    ])
                }
                return nil
            }
            let mapped = KeyboardMapper.mapKeyEvent(macKeyCode: event.keyCode, modifiers: event.modifierFlags, isKeyDown: isDown, smartMapping: false)
            if !mapped.isEmpty { handler.sendKeyEvents(mapped); return nil }
            return event
        }
    }

    private func removeSystemShortcutMonitor() {
        if let monitor = localKeyMonitor { NSEvent.removeMonitor(monitor); localKeyMonitor = nil }
    }

    // MARK: - Keyboard Events

    public override func keyDown(with event: NSEvent) {
        guard let handler = inputHandler else { return }
        let smart = handler.smartKeyMappingEnabled
        let isSmartCombo = smart && event.modifierFlags.contains(.command) && !event.modifierFlags.contains(.control)
            && KeyboardMapper.isSmartMappedKey(event.keyCode)

        reconcileRemoteModifiers(with: event.modifierFlags, allowSyntheticCtrl: isSmartCombo)
        let events = KeyboardMapper.mapKeyEvent(macKeyCode: event.keyCode, modifiers: event.modifierFlags, isKeyDown: true, smartMapping: smart)
        if isSmartCombo { syntheticCtrlActive = true; remoteCtrlDown = true }
        if !events.isEmpty { handler.sendKeyEvents(events) }
    }

    public override func keyUp(with event: NSEvent) {
        guard let handler = inputHandler else { return }
        let events = KeyboardMapper.mapKeyEvent(macKeyCode: event.keyCode, modifiers: event.modifierFlags, isKeyDown: false, smartMapping: handler.smartKeyMappingEnabled)
        if !events.isEmpty { handler.sendKeyEvents(events) }
        if syntheticCtrlActive && KeyboardMapper.isSmartMappedKey(event.keyCode) {
            syntheticCtrlActive = false
            if !event.modifierFlags.contains(.control) {
                remoteCtrlDown = false
                handler.sendKeyEvents([RDPKeyEvent(scancode: KeyboardMapper.leftCtrl.code, isKeyDown: false)])
            }
        }
    }

    public override func flagsChanged(with event: NSEvent) {
        guard let handler = inputHandler else { return }
        let flags = event.modifierFlags
        if syntheticCtrlActive && !flags.contains(.command) {
            syntheticCtrlActive = false
            if !flags.contains(.control) {
                remoteCtrlDown = false
                handler.sendKeyEvents([RDPKeyEvent(scancode: KeyboardMapper.leftCtrl.code, isKeyDown: false)])
            }
        }
        let events = KeyboardMapper.mapModifierEvent(macKeyCode: event.keyCode, modifiers: flags, smartMapping: handler.smartKeyMappingEnabled)
        for ev in events {
            switch ev.scancode {
            case KeyboardMapper.leftCtrl.code: remoteCtrlDown = ev.isKeyDown
            case KeyboardMapper.leftAlt.code: remoteAltDown = ev.isKeyDown
            case KeyboardMapper.leftShift.code, KeyboardMapper.rightShift.code: remoteShiftDown = ev.isKeyDown
            case KeyboardMapper.leftWin.code, KeyboardMapper.rightWin.code: remoteWinDown = ev.isKeyDown
            default: break
            }
        }
        if !events.isEmpty { handler.sendKeyEvents(events) }
    }

    // MARK: - Mouse Events

    private func remotePoint(for event: NSEvent) -> (UInt16, UInt16)? {
        guard let pt = renderer?.convertViewPointToRemote(convert(event.locationInWindow, from: nil), viewBounds: bounds) else {
            return nil
        }
        return (UInt16(clamping: Int(pt.x)), UInt16(clamping: Int(pt.y)))
    }

    private func forwardMove(_ event: NSEvent) {
        guard let (x, y) = remotePoint(for: event) else { return }
        inputHandler?.sendMouseMove(x: x, y: y)
    }

    private func forwardButton(_ button: RDPMouseButton, isDown: Bool, event: NSEvent) {
        if isDown {
            window?.makeFirstResponder(self)
            reconcileRemoteModifiers(with: event.modifierFlags)
        }
        guard let (x, y) = remotePoint(for: event) else { return }
        inputHandler?.sendMouseButton(button, isDown: isDown, x: x, y: y)
    }

    public override func mouseMoved(with event: NSEvent) { forwardMove(event) }
    public override func mouseDragged(with event: NSEvent) { forwardMove(event) }
    public override func rightMouseDragged(with event: NSEvent) { forwardMove(event) }
    public override func otherMouseDragged(with event: NSEvent) { forwardMove(event) }
    public override func mouseDown(with event: NSEvent) { forwardButton(.left, isDown: true, event: event) }
    public override func mouseUp(with event: NSEvent) { forwardButton(.left, isDown: false, event: event) }
    public override func rightMouseDown(with event: NSEvent) { forwardButton(.right, isDown: true, event: event) }
    public override func rightMouseUp(with event: NSEvent) { forwardButton(.right, isDown: false, event: event) }
    public override func otherMouseDown(with event: NSEvent) { if event.buttonNumber == 2 { forwardButton(.middle, isDown: true, event: event) } }
    public override func otherMouseUp(with event: NSEvent) { if event.buttonNumber == 2 { forwardButton(.middle, isDown: false, event: event) } }

    public override func scrollWheel(with event: NSEvent) {
        reconcileRemoteModifiers(with: event.modifierFlags)
        guard let (x, y) = remotePoint(for: event) else { return }
        let mult: CGFloat = event.hasPreciseScrollingDeltas ? 2.5 : 40.0
        let dy = Int16(clamping: Int(round(event.scrollingDeltaY * mult)))
        let dx = Int16(clamping: Int(round(event.scrollingDeltaX * mult)))
        if dx != 0 || dy != 0 { inputHandler?.sendMouseWheel(deltaX: dx, deltaY: dy, x: x, y: y) }
    }

    private static let transparentCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1)), hotSpot: .zero)

    // MARK: - NSDraggingDestination

    private func extractFileURLs(from sender: NSDraggingInfo) -> [URL] {
        (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.filter(\.isFileURL) ?? []
    }

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let urls = extractFileURLs(from: sender)
        guard !urls.isEmpty else { return [] }
        inputHandler?.setFileDragHovering(true, fileCount: urls.count)
        return .copy
    }

    public override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        extractFileURLs(from: sender).isEmpty ? [] : .copy
    }

    public override func draggingExited(_ sender: NSDraggingInfo?) { inputHandler?.setFileDragHovering(false, fileCount: 0) }
    public override func concludeDragOperation(_ sender: NSDraggingInfo?) { inputHandler?.setFileDragHovering(false, fileCount: 0) }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        inputHandler?.setFileDragHovering(false, fileCount: 0)
        let urls = extractFileURLs(from: sender)
        guard !urls.isEmpty else { return false }
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(self)
        let remotePt = renderer?.convertViewPointToRemote(convert(sender.draggingLocation, from: nil), viewBounds: bounds) ?? CGPoint(x: 100, y: 100)
        inputHandler?.handleDroppedFiles(urls, atRemoteX: UInt16(clamping: Int(remotePt.x)), y: UInt16(clamping: Int(remotePt.y)))
        return true
    }
}

public struct RDPCanvasView: NSViewRepresentable {
    public let renderer: MetalFrameRenderer
    public let inputHandler: RDPCanvasInputHandler
    public let onAttachView: ((InteractiveRDPMetalView) -> Void)?

    public init(renderer: MetalFrameRenderer, inputHandler: RDPCanvasInputHandler, onAttachView: ((InteractiveRDPMetalView) -> Void)? = nil) {
        self.renderer = renderer
        self.inputHandler = inputHandler
        self.onAttachView = onAttachView
    }

    public func makeNSView(context: Context) -> InteractiveRDPMetalView {
        let view = InteractiveRDPMetalView(frame: .zero)
        view.renderer = renderer
        view.inputHandler = inputHandler
        onAttachView?(view)
        return view
    }

    public func updateNSView(_ nsView: InteractiveRDPMetalView, context: Context) {
        nsView.renderer = renderer
        nsView.inputHandler = inputHandler
        onAttachView?(nsView)
    }
}
