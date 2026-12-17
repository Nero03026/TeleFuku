import AVFoundation
import AppKit
import Foundation
import Observation

/// Thread-safe holder for transient password bytes that always wipes memory with `memset_s` on clear/deinit.
private final class SecurePasswordBox: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [UInt8] = []

    func set(_ password: String) {
        lock.lock()
        defer { lock.unlock() }
        KeychainService.wipe(&bytes)
        bytes = Array(password.utf8)
    }

    func stringValue() -> String {
        lock.lock()
        defer { lock.unlock() }
        return String(bytes: bytes, encoding: .utf8) ?? ""
    }

    func wipe() {
        lock.lock()
        defer { lock.unlock() }
        KeychainService.wipe(&bytes)
        bytes.removeAll(keepingCapacity: false)
    }

    deinit {
        wipe()
    }
}

/// Manages a single isolated RDP session lifecycle, Metal renderer, input forwarding,
/// security-scoped folder bookmarks, TLS trust prompts, and auto-reconnect countdown.
@MainActor
@Observable
public final class RDPSession: NSObject, Identifiable, @preconcurrency RDPCanvasInputHandler {
    public let id = UUID()
    public var profile: ConnectionProfile
    public var phase: SessionConnectionPhase = .idle
    public var metrics = SessionMetrics()

    // Runtime quick-toggles exposed in the floating Action Toolbar
    public var smartKeyMappingEnabled: Bool
    public var captureSystemShortcutsEnabled: Bool
    public var dynamicResolutionEnabled: Bool
    public var retinaOptimizationEnabled: Bool
    public var lowLatencyModeEnabled: Bool {
        didSet {
            renderer.lowLatencyMode = lowLatencyModeEnabled
        }
    }
    public var showHUDStats: Bool = false

    // Direct weak reference to Metal canvas view so cursor updates bypass SwiftUI completely (0 re-renders!)
    @ObservationIgnored public weak var canvasView: InteractiveRDPMetalView?

    // Bidirectional File Drag-In & Pull-Out state
    public var isDraggingFilesOver: Bool = false
    public var draggingFileCount: Int = 0
    public var fileTransferState: FileTransferSnapshot?
    public var receivedFileURLs: [URL] = []
    public var showReceivedFileTray: Bool = false
    public var fileTransferToastMessage: String?

    // Interactive prompts
    public var pendingCertificatePrompt: CertificateInfo?
    public var isPromptingForCredentials: Bool = false
    public var credentialPromptUsername: String = ""
    public var credentialPromptPassword: String = ""

    public let renderer: MetalFrameRenderer
    private let bridge: TeleFukuClientBridge
    private let certStore: TrustedCertificateStore
    private let keychain: KeychainService

    private var activeBookmarks: [BookmarkManager.ResolvedFolder] = []
    private var certificateContinuation: ((TeleFukuCertificateDecision) -> Void)?
    private var credentialContinuation: ((Bool, String?, String?, String?) -> Void)?
    private var reconnectTask: Task<Void, Never>?
    private var userInitiatedDisconnect: Bool = false
    private let sessionPassword = SecurePasswordBox()

    public static let maxReconnectAttempts = 5
    public static let reconnectIntervalSeconds = 5

    public init(
        profile: ConnectionProfile,
        keychain: KeychainService = .shared,
        certStore: TrustedCertificateStore = .shared
    ) {
        self.profile = profile
        self.keychain = keychain
        self.certStore = certStore
        self.smartKeyMappingEnabled = profile.keyboard.mapCommandToCtrl
        self.captureSystemShortcutsEnabled = profile.keyboard.captureSystemShortcuts
        self.dynamicResolutionEnabled = profile.display.dynamicResolution
        self.retinaOptimizationEnabled = profile.display.retinaOptimization
        self.lowLatencyModeEnabled = profile.experience.lowLatencyMode
        self.renderer = MetalFrameRenderer() ?? {
            fatalError("Metal device unavailable on this Mac.")
        }()
        self.renderer.lowLatencyMode = profile.experience.lowLatencyMode
        self.bridge = TeleFukuClientBridge(delegate: nil)
        super.init()

        self.bridge.delegate = self
        self.renderer.onMetricsUpdate = { [weak self] fps, latencyMs, width, height in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.metrics.fps = fps
                self.metrics.renderLatencyMs = latencyMs
                self.metrics.width = width
                self.metrics.height = height
            }
        }
    }

    deinit {
        sessionPassword.wipe()
    }

    // MARK: - Connection Control

    public func start(explicitPassword: String? = nil) {
        reconnectTask?.cancel()
        reconnectTask = nil
        userInitiatedDisconnect = false

        guard !profile.connection.hostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            phase = .failed(message: "未指定遠端主機位址。")
            return
        }

        if let explicitPassword {
            storeTransientPassword(explicitPassword)
        } else if profile.connection.promptForCredentials {
            credentialPromptUsername = profile.connection.username
            credentialPromptPassword = ""
            isPromptingForCredentials = true
            phase = .authenticating
            return
        } else if let saved = try? keychain.loadPassword(for: profile.id) {
            storeTransientPassword(saved)
        } else {
            sessionPassword.wipe()
        }

        Task {
            await connectInternal(attempt: 0)
        }
    }

    public func submitPromptedCredentials(username: String, password: String) {
        profile.connection.username = username
        storeTransientPassword(password)
        credentialPromptPassword = ""
        isPromptingForCredentials = false

        if let cont = credentialContinuation {
            credentialContinuation = nil
            let parsed = HostAddressParser.parseCredentials(username)
            cont(true, parsed.username, password, parsed.domain)
        } else {
            Task {
                await connectInternal(attempt: 0)
            }
        }
    }

    public func cancelCredentialPrompt() {
        credentialPromptPassword = ""
        isPromptingForCredentials = false
        if let cont = credentialContinuation {
            credentialContinuation = nil
            cont(false, nil, nil, nil)
        }
        phase = .disconnected(reason: "已取消登入驗證")
    }

    public func disconnect() {
        userInitiatedDisconnect = true
        reconnectTask?.cancel()
        reconnectTask = nil
        resolvePendingCertificate(.reject)
        if let cont = credentialContinuation {
            credentialContinuation = nil
            cont(false, nil, nil, nil)
        }
        bridge.disconnect()
        releaseActiveBookmarks()
        sessionPassword.wipe()
        phase = .disconnected(reason: nil)
    }

    public func reconnectNow() {
        reconnectTask?.cancel()
        reconnectTask = nil
        userInitiatedDisconnect = false
        Task {
            await connectInternal(attempt: 0)
        }
    }

    public func resolvePendingCertificate(_ decision: CertificateTrustDecision) {
        if decision == .acceptPermanently, let cert = pendingCertificatePrompt {
            certStore.trust(cert)
        }
        let objcDecision: TeleFukuCertificateDecision
        switch decision {
        case .reject: objcDecision = .reject
        case .acceptPermanently: objcDecision = .acceptPermanently
        case .acceptTemporarily: objcDecision = .acceptTemporarily
        }
        let cb = certificateContinuation
        certificateContinuation = nil
        pendingCertificatePrompt = nil
        cb?(objcDecision)
    }

    // MARK: - Internal Connect & Reconnect

    private func connectInternal(attempt: Int) async {
        // Request macOS microphone permission if microphone redirection is enabled (SPEC 3.5)
        var micAllowed = false
        if profile.audio.enableMicrophone {
            micAllowed = await requestMicrophonePermissionIfNeeded()
        }

        phase = .connecting
        releaseActiveBookmarks()
        activeBookmarks = BookmarkManager.startAccessingFolders(profile.resources.sharedFolders)

        let config = buildBridgeConfig(microphoneAllowed: micAllowed)
        metrics.colorDepth = profile.display.colorDepth.rawValue
        metrics.isHardwareAccelerated = profile.experience.enableHardwareDecoding
        bridge.connect(with: config)
        _ = attempt
    }

    private func requestMicrophonePermissionIfNeeded() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    private func buildBridgeConfig(microphoneAllowed: Bool) -> TeleFukuConnectionConfig {
        let config = TeleFukuConnectionConfig()
        config.hostname = profile.connection.hostname
        config.port = UInt16(clamping: profile.connection.port)

        let parsedCreds = HostAddressParser.parseCredentials(profile.connection.username)
        config.domain = parsedCreds.domain
        config.username = parsedCreds.username
        config.password = transientPasswordString()
        config.enableNLA = profile.connection.enableNLA
        config.verifyCertificate = profile.connection.verifyCertificate

        // Display & Retina scaling
        let mainScale = NSScreen.main?.backingScaleFactor ?? 1.0
        let scalePercent = profile.display.retinaOptimization
            ? UInt32(min(200, max(100, Int(round(mainScale * 100)))))
            : 100
        config.width = UInt32(max(640, profile.display.width))
        config.height = UInt32(max(480, profile.display.height))
        config.colorDepth = UInt32(profile.display.colorDepth.rawValue)
        config.dynamicResolution = profile.display.dynamicResolution
        config.retinaOptimization = profile.display.retinaOptimization
        config.desktopScaleFactor = scalePercent

        if profile.display.mode == .allMonitors {
            let screens = NSScreen.screens
            config.useAllMonitors = screens.count > 1
            config.monitors = screens.enumerated().map { idx, screen in
                let m = TeleFukuMonitorConfig()
                let s = profile.display.retinaOptimization ? screen.backingScaleFactor : 1.0
                m.x = Int32(round(screen.frame.origin.x * s))
                m.y = Int32(round(screen.frame.origin.y * s))
                m.width = UInt32(max(640, Int(round(screen.frame.width * s))))
                m.height = UInt32(max(480, Int(round(screen.frame.height * s))))
                m.isPrimary = (idx == 0)
                m.scaleFactor = UInt32(min(200, max(100, Int(round(screen.backingScaleFactor * 100)))))
                return m
            }
        }

        // Audio
        switch profile.audio.outputMode {
        case .local: config.audioOutputMode = .local
        case .remote: config.audioOutputMode = .remote
        case .none: config.audioOutputMode = .none
        }
        config.enableMicrophone = profile.audio.enableMicrophone && microphoneAllowed

        // Resources
        config.enableClipboard = profile.resources.enableClipboard
        config.sharedFolders = activeBookmarks.map { folder in
            let item = TeleFukuSharedFolderConfig()
            item.alias = folder.alias
            item.path = folder.url.path
            item.readOnly = folder.readOnly
            return item
        }

        // Experience & Performance
        switch profile.experience.preset {
        case .auto: config.connectionPreset = .auto
        case .lan: config.connectionPreset = .LAN
        case .broadband: config.connectionPreset = .broadband
        case .wan: config.connectionPreset = .WAN
        case .lowBandwidth: config.connectionPreset = .lowBandwidth
        }
        config.autoDetect = profile.experience.autoDetect
        config.enableHardwareDecoding = profile.experience.enableHardwareDecoding
        switch profile.experience.graphicsCodecMode {
        case .avc420: config.graphicsCodecMode = .AVC420
        case .avc444: config.graphicsCodecMode = .AVC444
        case .progressive: config.graphicsCodecMode = .progressive
        }
        config.preferAVC444 = (profile.experience.graphicsCodecMode == .avc444)
        config.showWallpaper = profile.experience.showWallpaper
        config.fontSmoothing = profile.experience.fontSmoothing
        config.fullWindowDrag = profile.experience.fullWindowDrag
        config.menuAnimations = profile.experience.menuAnimations
        config.persistentBitmapCache = profile.experience.persistentBitmapCache

        return config
    }

    private func scheduleReconnect(afterError reason: String, nextAttempt: Int) {
        guard nextAttempt <= Self.maxReconnectAttempts else {
            sessionPassword.wipe()
            phase = .failed(message: "\(reason)（已達自動重連上限 \(Self.maxReconnectAttempts) 次）")
            return
        }

        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            guard let self else { return }
            for remaining in stride(from: Self.reconnectIntervalSeconds, through: 1, by: -1) {
                if Task.isCancelled { return }
                self.phase = .reconnecting(
                    attempt: nextAttempt,
                    maxAttempts: Self.maxReconnectAttempts,
                    secondsRemaining: remaining,
                    reason: reason
                )
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            if Task.isCancelled { return }
            await self.connectInternal(attempt: nextAttempt)
        }
    }

    // MARK: - Special Shortcuts & RDPCanvasInputHandler

    public func sendSpecialAction(_ action: SpecialShortcutAction) {
        let events = KeyboardMapper.scancodes(for: action)
        sendKeyEvents(events)
    }

    public func resetStuckModifiers() {
        canvasView?.releaseAllHeldModifiers()
        sendKeyEvents(KeyboardMapper.releaseAllModifiersEvents())
        showTransientFileToast("已重設所有遠端修飾鍵（Ctrl / Alt / Shift / Win）")
    }

    public func sendKeyEvents(_ events: [RDPKeyEvent]) {
        for ev in events {
            bridge.sendKeyboardScancode(ev.scancode, extended: ev.isExtended, keyDown: ev.isKeyDown)
        }
    }

    public func sendMouseMove(x: UInt16, y: UInt16) {
        bridge.sendMouseMoveX(x, y: y)
    }

    public func sendMouseButton(_ button: RDPMouseButton, isDown: Bool, x: UInt16, y: UInt16) {
        bridge.sendMouseButtonFlags(button.rawValue, isDown: isDown, x: x, y: y)
    }

    public func sendMouseWheel(deltaX: Int16, deltaY: Int16, x: UInt16, y: UInt16) {
        bridge.sendMouseWheelDeltaX(deltaX, deltaY: deltaY, x: x, y: y)
    }

    public func requestDynamicResize(width: Int, height: Int, scaleFactor: Int) {
        guard phase == .connected else { return }
        bridge.requestDynamicResizeWidth(
            UInt32(max(640, width)),
            height: UInt32(max(480, height)),
            scaleFactor: UInt32(min(200, max(100, scaleFactor)))
        )
    }

    // MARK: - Bidirectional File Drag-In & Pull-Out

    public func setFileDragHovering(_ isHovering: Bool, fileCount: Int) {
        isDraggingFilesOver = isHovering
        draggingFileCount = fileCount
    }

    public func handleDroppedFiles(_ urls: [URL], atRemoteX x: UInt16, y: UInt16) {
        guard phase == .connected, !urls.isEmpty else { return }
        guard profile.resources.enableClipboard else {
            showTransientFileToast("請先在連線設定檔中開啟「雙向剪貼簿同步」以使用拖曳傳檔。")
            return
        }

        guard bridge.stageOutgoingFileURLs(urls) else {
            showTransientFileToast("無法讀取拖曳的檔案。")
            return
        }

        // Focus the drop location on the remote Windows desktop/Explorer, then send Ctrl+V automatically!
        sendMouseMove(x: x, y: y)
        sendMouseButton(.left, isDown: true, x: x, y: y)
        sendMouseButton(.left, isDown: false, x: x, y: y)

        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard let self, self.phase == .connected else { return }
            self.sendRemotePasteShortcut()
            self.showTransientFileToast("已送出 \(urls.count) 個項目至遠端（若未自動貼上可按 ⌘V / Ctrl+V）")
        }
    }

    public func pickAndSendFilesToRemote() {
        guard phase == .connected else { return }
        let panel = NSOpenPanel()
        panel.title = "選擇要傳送至遠端 Windows 的檔案或資料夾"
        panel.prompt = "傳送至遠端"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true

        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let urls = panel.urls
        guard bridge.stageOutgoingFileURLs(urls) else { return }

        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard let self, self.phase == .connected else { return }
            self.sendRemotePasteShortcut()
            self.showTransientFileToast("已將 \(urls.count) 個項目放入遠端剪貼簿並觸發貼上")
        }
    }

    public func saveReceivedFilesToFolder() {
        guard !receivedFileURLs.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.title = "選擇要儲存遠端檔案的 macOS 資料夾"
        panel.prompt = "儲存至此資料夾"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false

        guard panel.runModal() == .OK, let destDir = panel.url else { return }
        let fm = FileManager.default
        var savedCount = 0
        for src in receivedFileURLs {
            var target = destDir.appendingPathComponent(src.lastPathComponent)
            var suffix = 1
            while fm.fileExists(atPath: target.path) {
                let stem = src.deletingPathExtension().lastPathComponent
                let ext = src.pathExtension
                let newName = ext.isEmpty ? "\(stem) (\(suffix))" : "\(stem) (\(suffix)).\(ext)"
                target = destDir.appendingPathComponent(newName)
                suffix += 1
            }
            if (try? fm.copyItem(at: src, to: target)) != nil {
                savedCount += 1
            }
        }
        if savedCount > 0 {
            showTransientFileToast("已儲存 \(savedCount) 個項目至 \(destDir.lastPathComponent)")
        }
    }

    public func revealReceivedFilesInFinder() {
        guard !receivedFileURLs.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(receivedFileURLs)
    }

    public func dismissReceivedFileTray() {
        showReceivedFileTray = false
    }

    private func sendRemotePasteShortcut() {
        // Windows Left Ctrl (0x1D) + V (0x2F)
        sendKeyEvents([
            RDPKeyEvent(scancode: KeyboardMapper.leftCtrl.code, isExtended: false, isKeyDown: true),
            RDPKeyEvent(scancode: 0x2F, isExtended: false, isKeyDown: true),
            RDPKeyEvent(scancode: 0x2F, isExtended: false, isKeyDown: false),
            RDPKeyEvent(scancode: KeyboardMapper.leftCtrl.code, isExtended: false, isKeyDown: false)
        ])
    }

    private func showTransientFileToast(_ message: String) {
        fileTransferToastMessage = message
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if self?.fileTransferToastMessage == message {
                self?.fileTransferToastMessage = nil
            }
        }
    }

    // MARK: - Helpers

    private func releaseActiveBookmarks() {
        BookmarkManager.stopAccessing(activeBookmarks)
        activeBookmarks.removeAll()
    }

    private func storeTransientPassword(_ pwd: String) {
        sessionPassword.set(pwd)
    }

    private func transientPasswordString() -> String {
        sessionPassword.stringValue()
    }
}

// MARK: - TeleFukuClientBridgeDelegate

extension RDPSession: TeleFukuClientBridgeDelegate {
    nonisolated public func rdpBridgeDidConnect(_ bridge: Any, width: Int32, height: Int32, colorDepth: Int32) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.metrics.width = Int(width)
            self.metrics.height = Int(height)
            self.metrics.colorDepth = Int(colorDepth)
            self.metrics.connectedAt = Date()
            self.phase = .connected
        }
    }

    nonisolated public func rdpBridgeDidDisconnect(_ bridge: Any, errorCode: UInt32, errorMessage: String?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.releaseActiveBookmarks()

            if self.userInitiatedDisconnect {
                self.sessionPassword.wipe()
                self.phase = .disconnected(reason: nil)
                return
            }

            let reason = errorMessage ?? "遠端連線已中斷"

            // Do not auto-retry authentication failures or explicit certificate rejection
            let isAuthFailure = (errorCode == 0x00020009 || errorCode == 0x00020014 || errorCode == 0x0002000B)
            if isAuthFailure {
                self.sessionPassword.wipe()
                self.phase = .failed(message: reason)
                return
            }

            // Compute next retry attempt
            let nextAttempt: Int
            if case let .reconnecting(attempt, _, _, _) = self.phase {
                nextAttempt = attempt + 1
            } else if errorCode != 0 || errorMessage != nil {
                nextAttempt = 1
            } else {
                // Clean remote logoff
                self.sessionPassword.wipe()
                self.phase = .disconnected(reason: "遠端工作階段已登出")
                return
            }

            self.scheduleReconnect(afterError: reason, nextAttempt: nextAttempt)
        }
    }

    nonisolated public func rdpBridgeDidUpdateFramebuffer(
        _ baseAddress: UnsafeRawPointer,
        width: Int32,
        height: Int32,
        bytesPerRow: Int32,
        dirtyRect: CGRect,
        commit: Bool
    ) {
        // Called directly on FreeRDP worker thread for minimal latency & zero main-thread blocking
        renderer.updateFramebuffer(
            baseAddress: baseAddress,
            width: Int(width),
            height: Int(height),
            bytesPerRow: Int(bytesPerRow),
            dirtyRect: dirtyRect,
            commit: commit
        )
    }

    nonisolated public func rdpBridgeCommitFramebuffer() {
        renderer.commitFrame()
    }

    nonisolated public func rdpBridgeDidUpdatePipelineName(_ pipelineName: String) {
        Task { @MainActor [weak self] in
            self?.metrics.pipelineName = pipelineName
        }
    }

    nonisolated public func rdpBridgeDidResizeDesktop(toWidth width: Int32, height: Int32) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.metrics.width = Int(width)
            self.metrics.height = Int(height)
        }
    }

    nonisolated public func rdpBridgeDidUpdate(_ cursor: NSCursor?, hidden: Bool) {
        final class CursorBox: @unchecked Sendable {
            let cursor: NSCursor?
            init(_ cursor: NSCursor?) { self.cursor = cursor }
        }
        let box = CursorBox(cursor)
        Task { @MainActor [weak self] in
            self?.canvasView?.applyRemoteCursor(box.cursor, hidden: hidden)
        }
    }

    nonisolated public func rdpBridgeVerifyCertificate(
        _ prompt: TeleFukuCertificatePrompt,
        completion: @escaping (TeleFukuCertificateDecision) -> Void
    ) {
        final class CompletionBox: @unchecked Sendable {
            let call: (TeleFukuCertificateDecision) -> Void
            init(_ call: @escaping (TeleFukuCertificateDecision) -> Void) { self.call = call }
        }
        let completionBox = CompletionBox(completion)

        let info = CertificateInfo(
            host: prompt.host,
            port: prompt.port,
            commonName: prompt.commonName,
            subject: prompt.subject,
            issuer: prompt.issuer,
            fingerprint: prompt.fingerprint,
            oldFingerprint: prompt.oldFingerprint,
            isChanged: prompt.isChanged
        )

        Task { @MainActor [weak self] in
            guard let self else {
                completionBox.call(.reject)
                return
            }
            if !info.isChanged && self.certStore.isTrusted(hostKey: info.hostKey, fingerprint: info.fingerprint) {
                completionBox.call(.acceptTemporarily)
                return
            }
            self.certificateContinuation = completionBox.call
            self.pendingCertificatePrompt = info
        }
    }

    nonisolated public func rdpBridgeRequestCredentials(
        forHost host: String,
        initialUsername username: String?,
        completion: @escaping (Bool, String?, String?, String?) -> Void
    ) {
        final class AuthBox: @unchecked Sendable {
            let call: (Bool, String?, String?, String?) -> Void
            init(_ call: @escaping (Bool, String?, String?, String?) -> Void) { self.call = call }
        }
        let box = AuthBox(completion)

        Task { @MainActor [weak self] in
            guard let self else {
                box.call(false, nil, nil, nil)
                return
            }
            self.credentialPromptUsername = (username?.isEmpty == false) ? username! : self.profile.connection.username
            self.credentialPromptPassword = ""
            self.credentialContinuation = box.call
            self.isPromptingForCredentials = true
            self.phase = .authenticating
        }
    }

    nonisolated public func rdpBridgeDidUpdateFileTransfer(_ state: TeleFukuFileTransferState) {
        let snapshot = FileTransferSnapshot(
            direction: state.direction == .upload ? .upload : .download,
            isActive: state.isActive,
            currentFileName: state.currentFileName,
            completedFiles: state.completedFiles,
            totalFiles: state.totalFiles,
            transferredBytes: state.transferredBytes,
            totalBytes: state.totalBytes,
            errorMessage: state.errorMessage
        )
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.fileTransferState = snapshot
            if snapshot.isActive {
                self.showReceivedFileTray = true
            } else if let err = snapshot.errorMessage, !err.isEmpty {
                self.showTransientFileToast("檔案傳輸失敗：\(err)")
            } else if snapshot.direction == .upload {
                self.showTransientFileToast("已傳送完成（\(snapshot.formattedBytes)）")
            }
        }
    }

    nonisolated public func rdpBridgeDidReceiveRemoteFiles(_ fileURLs: [URL]) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.receivedFileURLs = fileURLs
            self.showReceivedFileTray = true
            self.showTransientFileToast("已從遠端取得 \(fileURLs.count) 個項目：可直接拖曳至桌面或按 ⌘V 貼上")
        }
    }
}
