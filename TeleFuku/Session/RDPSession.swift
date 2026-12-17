import AVFoundation
import AppKit
import Foundation
import Observation

/// Pure, provably terminating reconnect state transition engine extracted from `RDPSession`.
public enum ReconnectPolicy {
    public enum Action: Equatable, Sendable {
        case disconnected(reason: String?, wipePassword: Bool)
        case failed(message: String, wipePassword: Bool)
        case retry(nextAttempt: Int, reason: String)
    }

    /// All FreeRDP authentication / credential / user-cancelled error codes that MUST NOT auto-retry.
    public static let nonRetryableAuthErrorCodes: Set<UInt32> = [
        0x00020009, // FREERDP_ERROR_AUTHENTICATION_FAILED
        0x0002000B, // FREERDP_ERROR_CONNECT_CANCELLED
        0x00020014, // FREERDP_ERROR_CONNECT_LOGON_FAILURE
        0x00020015, // FREERDP_ERROR_CONNECT_WRONG_PASSWORD
        0x00020016, // FREERDP_ERROR_CONNECT_ACCESS_DENIED
        0x0002001A  // FREERDP_ERROR_CONNECT_NO_OR_MISSING_CREDENTIALS
    ]

    public static func nextAction(
        errorCode: UInt32,
        errorMessage: String?,
        userInitiated: Bool,
        currentAttempt: Int,
        maxAttempts: Int
    ) -> Action {
        if userInitiated {
            return .disconnected(reason: nil, wipePassword: true)
        }
        let reason = errorMessage ?? "遠端連線已中斷"
        if nonRetryableAuthErrorCodes.contains(errorCode) {
            return .failed(message: reason, wipePassword: true)
        }
        if errorCode == 0 && errorMessage == nil {
            return .disconnected(reason: "遠端工作階段已登出", wipePassword: true)
        }
        let nextAttempt = max(0, currentAttempt) + 1
        if nextAttempt > maxAttempts {
            return .failed(message: "\(reason)（已達自動重連上限 \(maxAttempts) 次）", wipePassword: true)
        }
        return .retry(nextAttempt: nextAttempt, reason: reason)
    }
}

/// Thread-safe holder for transient password bytes that always wipes memory with `memset_s` on clear/deinit.
private final class SecurePasswordBox: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [UInt8] = []

    var isEmpty: Bool {
        lock.lock(); defer { lock.unlock() }
        return bytes.isEmpty
    }

    func set(_ password: String) {
        lock.lock(); defer { lock.unlock() }
        KeychainService.wipe(&bytes)
        bytes = Array(password.utf8)
    }

    func stringValue() -> String {
        lock.lock(); defer { lock.unlock() }
        return String(bytes: bytes, encoding: .utf8) ?? ""
    }

    func wipe() {
        lock.lock(); defer { lock.unlock() }
        KeychainService.wipe(&bytes)
        bytes.removeAll(keepingCapacity: false)
    }

    deinit { wipe() }
}

/// Manages a single isolated RDP session lifecycle, Metal renderer, input forwarding,
/// security-scoped folder bookmarks, TLS trust prompts, and bounded auto-reconnect countdown.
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
        didSet { renderer.lowLatencyMode = lowLatencyModeEnabled }
    }
    public var showHUDStats: Bool = false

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
    private var pendingSharedFolderWarning: String?
    private var pendingRemotePasteFallbackTask: Task<Void, Never>?
    private var pendingRemotePasteToast: String?
    private var certificateContinuation: ((TeleFukuCertificateDecision) -> Void)?
    private var credentialContinuation: ((Bool, String?, String?, String?) -> Void)?
    private var reconnectTask: Task<Void, Never>?
    private var currentReconnectAttempt: Int = 0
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
        self.renderer = MetalFrameRenderer() ?? { fatalError("Metal device unavailable on this Mac.") }()
        self.renderer.lowLatencyMode = profile.experience.lowLatencyMode
        self.bridge = TeleFukuClientBridge(delegate: nil)
        super.init()

        self.bridge.delegate = self
        self.renderer.onMetricsUpdate = { [weak self] fps, latencyMs, width, height in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Avoid 2Hz @Observable invalidations when HUD is hidden unless dimensions changed
                guard self.showHUDStats || self.metrics.width != width || self.metrics.height != height else { return }
                var next = self.metrics
                next.fps = fps
                next.renderLatencyMs = latencyMs
                next.width = width
                next.height = height
                self.metrics = next
            }
        }
    }

    deinit { sessionPassword.wipe() }

    // MARK: - Connection Control

    public func start(explicitPassword: String? = nil) {
        reconnectTask?.cancel()
        reconnectTask = nil
        currentReconnectAttempt = 0
        userInitiatedDisconnect = false

        guard !profile.connection.hostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            phase = .failed(message: "未指定遠端主機位址。")
            return
        }

        if let explicitPassword {
            sessionPassword.set(explicitPassword)
        } else if profile.connection.promptForCredentials {
            credentialPromptUsername = profile.connection.username
            credentialPromptPassword = ""
            isPromptingForCredentials = true
            phase = .authenticating
            return
        } else if let saved = try? keychain.loadPassword(for: profile.id) {
            sessionPassword.set(saved)
        } else {
            sessionPassword.wipe()
        }

        Task { await connectInternal(attempt: 0) }
    }

    public func submitPromptedCredentials(username: String, password: String) {
        profile.connection.username = username
        sessionPassword.set(password)
        credentialPromptPassword = ""
        isPromptingForCredentials = false

        if let cont = credentialContinuation {
            credentialContinuation = nil
            let parsed = HostAddressParser.parseCredentials(username)
            cont(true, parsed.username, password, parsed.domain)
        } else {
            Task { await connectInternal(attempt: 0) }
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
        cancelPendingRemotePaste()
        currentReconnectAttempt = 0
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
        // If credentials were wiped (e.g. after auth failure / cancel) or prompt is configured, go through `start()`
        if sessionPassword.isEmpty && (profile.connection.promptForCredentials || keychain.hasPassword(for: profile.id)) {
            start()
            return
        }
        reconnectTask?.cancel()
        reconnectTask = nil
        currentReconnectAttempt = 0
        userInitiatedDisconnect = false
        Task { await connectInternal(attempt: 0) }
    }

    public func resolvePendingCertificate(_ decision: CertificateTrustDecision) {
        if decision == .acceptPermanently, let cert = pendingCertificatePrompt {
            certStore.trust(cert)
        }
        let objcDecision: TeleFukuCertificateDecision = switch decision {
        case .reject: .reject
        case .acceptPermanently: .acceptPermanently
        case .acceptTemporarily: .acceptTemporarily
        }
        let cb = certificateContinuation
        certificateContinuation = nil
        pendingCertificatePrompt = nil
        cb?(objcDecision)
    }

    // MARK: - Internal Connect & Reconnect

    private func connectInternal(attempt: Int) async {
        currentReconnectAttempt = attempt
        let micAllowed = profile.audio.enableMicrophone ? await requestMicrophonePermissionIfNeeded() : false
        guard !userInitiatedDisconnect else { return }

        phase = .connecting
        releaseActiveBookmarks()
        let folderAccess = BookmarkManager.startAccessingFoldersDetailed(profile.resources.sharedFolders)
        activeBookmarks = folderAccess.resolved
        if !folderAccess.failedFolders.isEmpty {
            let names = folderAccess.failedFolders.map(\.alias).joined(separator: "、")
            pendingSharedFolderWarning = "共享資料夾「\(names)」的沙盒權限已失效，請到連線設定檔「本機資源」重新選取資料夾。"
        } else {
            pendingSharedFolderWarning = nil
        }

        let config = buildBridgeConfig(microphoneAllowed: micAllowed)
        var next = metrics
        next.colorDepth = profile.display.colorDepth.rawValue
        next.isHardwareAccelerated = profile.experience.enableHardwareDecoding
        metrics = next
        bridge.connect(with: config)
    }

    private func requestMicrophonePermissionIfNeeded() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted: return false
        @unknown default: return false
        }
    }

    private func buildBridgeConfig(microphoneAllowed: Bool) -> TeleFukuConnectionConfig {
        let config = TeleFukuConnectionConfig()
        config.hostname = profile.connection.hostname
        config.port = UInt16(clamping: max(1, min(65535, profile.connection.port)))

        let parsedCreds = HostAddressParser.parseCredentials(profile.connection.username)
        config.domain = parsedCreds.domain
        config.username = parsedCreds.username
        config.password = sessionPassword.stringValue()
        config.enableNLA = profile.connection.enableNLA
        config.verifyCertificate = profile.connection.verifyCertificate

        let mainScale = NSScreen.main?.backingScaleFactor ?? 1.0
        config.width = UInt32(max(640, profile.display.width))
        config.height = UInt32(max(480, profile.display.height))
        config.colorDepth = UInt32(profile.display.colorDepth.rawValue)
        config.dynamicResolution = profile.display.dynamicResolution
        config.retinaOptimization = profile.display.retinaOptimization
        config.desktopScaleFactor = profile.display.retinaOptimization
            ? UInt32(min(200, max(100, Int(round(mainScale * 100)))))
            : 100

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

        config.audioOutputMode = switch profile.audio.outputMode {
        case .local: .local
        case .remote: .remote
        case .none: .none
        }
        config.enableMicrophone = profile.audio.enableMicrophone && microphoneAllowed
        config.enableClipboard = profile.resources.enableClipboard
        config.sharedFolders = activeBookmarks.map { folder in
            let item = TeleFukuSharedFolderConfig()
            item.alias = folder.alias
            item.path = folder.url.path
            item.readOnly = folder.readOnly
            return item
        }

        config.connectionPreset = switch profile.experience.preset {
        case .auto: .auto
        case .lan: .LAN
        case .broadband: .broadband
        case .wan: .WAN
        case .lowBandwidth: .lowBandwidth
        }
        config.autoDetect = profile.experience.autoDetect
        config.enableHardwareDecoding = profile.experience.enableHardwareDecoding
        config.graphicsCodecMode = switch profile.experience.graphicsCodecMode {
        case .avc420: .AVC420
        case .avc444: .AVC444
        case .progressive: .progressive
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
        sendKeyEvents(KeyboardMapper.scancodes(for: action))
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

    public func sendMouseMove(x: UInt16, y: UInt16) { bridge.sendMouseMoveX(x, y: y) }
    public func sendMouseButton(_ button: RDPMouseButton, isDown: Bool, x: UInt16, y: UInt16) {
        bridge.sendMouseButtonFlags(button.rawValue, isDown: isDown, x: x, y: y)
    }
    public func sendMouseWheel(deltaX: Int16, deltaY: Int16, x: UInt16, y: UInt16) {
        bridge.sendMouseWheelDeltaX(deltaX, deltaY: deltaY, x: x, y: y)
    }

    public func requestDynamicResize(width: Int, height: Int, scaleFactor: Int) {
        guard phase == .connected else { return }
        bridge.requestDynamicResizeWidth(
            UInt32(max(640, min(8192, width))),
            height: UInt32(max(480, min(8192, height))),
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
            showTransientFileToast("請先在連線設定檔中開啟「雙向剪貼簿同步」以使用拖曳傳檔。", durationSeconds: 6)
            return
        }
        var stageError: NSString?
        guard bridge.stageOutgoingFileURLs(urls, error: &stageError) else {
            showTransientFileToast(stageError as String? ?? "無法讀取拖曳的檔案。", durationSeconds: 6)
            return
        }
        sendMouseMove(x: x, y: y)
        sendMouseButton(.left, isDown: true, x: x, y: y)
        sendMouseButton(.left, isDown: false, x: x, y: y)
        armRemotePasteAfterAck(toast: "已送出 \(urls.count) 個項目至遠端（若未自動貼上可按 ⌘V / Ctrl+V）")
    }

    public func pickAndSendFilesToRemote() {
        guard phase == .connected else { return }
        guard profile.resources.enableClipboard else {
            showTransientFileToast("請先在連線設定檔中開啟「雙向剪貼簿同步」以使用傳檔功能。", durationSeconds: 6)
            return
        }
        let panel = NSOpenPanel()
        panel.title = "選擇要傳送至遠端 Windows 的檔案或資料夾"
        panel.prompt = "傳送至遠端"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true

        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        if let canvas = canvasView {
            canvas.window?.makeKeyAndOrderFront(nil)
            canvas.window?.makeFirstResponder(canvas)
        }
        var stageError: NSString?
        guard bridge.stageOutgoingFileURLs(panel.urls, error: &stageError) else {
            showTransientFileToast(stageError as String? ?? "無法讀取選取的檔案。", durationSeconds: 6)
            return
        }
        armRemotePasteAfterAck(toast: "已將 \(panel.urls.count) 個項目放入遠端剪貼簿並觸發貼上（若未自動貼上可按 ⌘V / Ctrl+V）")
    }

    private func armRemotePasteAfterAck(toast: String) {
        cancelPendingRemotePaste()
        pendingRemotePasteToast = toast
        // Fallback timer in case a non-standard server delays or omits CB_FORMAT_LIST_RESPONSE
        pendingRemotePasteFallbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard let self, !Task.isCancelled else { return }
            self.executePendingRemotePaste()
        }
    }

    private func executePendingRemotePaste(settleDelayNs: UInt64 = 0) {
        guard let toast = pendingRemotePasteToast else { return }
        pendingRemotePasteToast = nil
        pendingRemotePasteFallbackTask?.cancel()
        pendingRemotePasteFallbackTask = nil

        Task { @MainActor [weak self] in
            if settleDelayNs > 0 {
                try? await Task.sleep(nanoseconds: settleDelayNs)
            }
            guard let self, self.phase == .connected else { return }
            self.sendKeyEvents([
                RDPKeyEvent(scancode: KeyboardMapper.leftCtrl.code, isKeyDown: true),
                RDPKeyEvent(scancode: 0x2F, isKeyDown: true),
                RDPKeyEvent(scancode: 0x2F, isKeyDown: false),
                RDPKeyEvent(scancode: KeyboardMapper.leftCtrl.code, isKeyDown: false)
            ])
            self.showTransientFileToast(toast)
        }
    }

    private func cancelPendingRemotePaste() {
        pendingRemotePasteFallbackTask?.cancel()
        pendingRemotePasteFallbackTask = nil
        pendingRemotePasteToast = nil
    }

    public func saveReceivedFilesToFolder() {
        guard !receivedFileURLs.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.title = "選擇要儲存遠端檔案的 macOS 資料夾"
        panel.prompt = "儲存至此資料夾"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let destDir = panel.url else { return }
        let fm = FileManager.default
        var savedCount = 0
        for src in receivedFileURLs {
            var target = destDir.appendingPathComponent(src.lastPathComponent)
            var suffix = 1
            while fm.fileExists(atPath: target.path) {
                let stem = src.deletingPathExtension().lastPathComponent
                let ext = src.pathExtension
                target = destDir.appendingPathComponent(ext.isEmpty ? "\(stem) (\(suffix))" : "\(stem) (\(suffix)).\(ext)")
                suffix += 1
            }
            if (try? fm.copyItem(at: src, to: target)) != nil { savedCount += 1 }
        }
        if savedCount > 0 { showTransientFileToast("已儲存 \(savedCount) 個項目至 \(destDir.lastPathComponent)") }
    }

    public func revealReceivedFilesInFinder() {
        guard !receivedFileURLs.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(receivedFileURLs)
    }

    public func dismissReceivedFileTray() { showReceivedFileTray = false }

    private func showTransientFileToast(_ message: String, durationSeconds: UInt64 = 4) {
        fileTransferToastMessage = message
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: durationSeconds * 1_000_000_000)
            if self?.fileTransferToastMessage == message { self?.fileTransferToastMessage = nil }
        }
    }

    private func releaseActiveBookmarks() {
        BookmarkManager.stopAccessing(activeBookmarks)
        activeBookmarks.removeAll()
    }
}

// MARK: - TeleFukuClientBridgeDelegate

private final class UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

extension RDPSession: TeleFukuClientBridgeDelegate {
    nonisolated public func rdpBridgeDidConnect(_ bridge: Any, width: Int32, height: Int32, colorDepth: Int32) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.currentReconnectAttempt = 0
            var next = self.metrics
            next.width = Int(width)
            next.height = Int(height)
            next.colorDepth = Int(colorDepth)
            next.connectedAt = Date()
            self.metrics = next
            self.phase = .connected
            if let warning = self.pendingSharedFolderWarning {
                self.pendingSharedFolderWarning = nil
                self.showTransientFileToast(warning, durationSeconds: 8)
            }
        }
    }

    nonisolated public func rdpBridgeDidDisconnect(_ bridge: Any, errorCode: UInt32, errorMessage: String?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.cancelPendingRemotePaste()
            self.releaseActiveBookmarks()

            let action = ReconnectPolicy.nextAction(
                errorCode: errorCode,
                errorMessage: errorMessage,
                userInitiated: self.userInitiatedDisconnect,
                currentAttempt: self.currentReconnectAttempt,
                maxAttempts: Self.maxReconnectAttempts
            )
            switch action {
            case let .disconnected(reason, wipePassword):
                if wipePassword { self.sessionPassword.wipe() }
                self.currentReconnectAttempt = 0
                self.phase = .disconnected(reason: reason)
            case let .failed(message, wipePassword):
                if wipePassword { self.sessionPassword.wipe() }
                self.currentReconnectAttempt = 0
                self.phase = .failed(message: message)
            case let .retry(nextAttempt, reason):
                self.scheduleReconnect(afterError: reason, nextAttempt: nextAttempt)
            }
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
        renderer.updateFramebuffer(
            baseAddress: baseAddress,
            width: Int(width),
            height: Int(height),
            bytesPerRow: Int(bytesPerRow),
            dirtyRect: dirtyRect,
            commit: commit
        )
    }

    nonisolated public func rdpBridgeCommitFramebuffer() { renderer.commitFrame() }

    nonisolated public func rdpBridgeDidUpdatePipelineName(_ pipelineName: String) {
        Task { @MainActor [weak self] in self?.metrics.pipelineName = pipelineName }
    }

    nonisolated public func rdpBridgeDidResizeDesktop(toWidth width: Int32, height: Int32) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            var next = self.metrics
            next.width = Int(width)
            next.height = Int(height)
            self.metrics = next
        }
    }

    nonisolated public func rdpBridgeDidUpdate(_ cursor: NSCursor?, hidden: Bool) {
        let box = UncheckedBox(cursor)
        Task { @MainActor [weak self] in self?.canvasView?.applyRemoteCursor(box.value, hidden: hidden) }
    }

    nonisolated public func rdpBridgeVerifyCertificate(
        _ prompt: TeleFukuCertificatePrompt,
        completion: @escaping (TeleFukuCertificateDecision) -> Void
    ) {
        let box = UncheckedBox(completion)
        let info = CertificateInfo(
            host: prompt.host, port: prompt.port, commonName: prompt.commonName,
            subject: prompt.subject, issuer: prompt.issuer,
            fingerprint: prompt.fingerprint, oldFingerprint: prompt.oldFingerprint, isChanged: prompt.isChanged
        )
        Task { @MainActor [weak self] in
            guard let self else { box.value(.reject); return }
            if !info.isChanged && self.certStore.isTrusted(hostKey: info.hostKey, fingerprint: info.fingerprint) {
                box.value(.acceptTemporarily)
                return
            }
            self.certificateContinuation = box.value
            self.pendingCertificatePrompt = info
        }
    }

    nonisolated public func rdpBridgeRequestCredentials(
        forHost host: String,
        initialUsername username: String?,
        completion: @escaping (Bool, String?, String?, String?) -> Void
    ) {
        let box = UncheckedBox(completion)
        Task { @MainActor [weak self] in
            guard let self else { box.value(false, nil, nil, nil); return }
            self.credentialPromptUsername = (username?.isEmpty == false) ? username! : self.profile.connection.username
            self.credentialPromptPassword = ""
            self.credentialContinuation = box.value
            self.isPromptingForCredentials = true
            self.phase = .authenticating
        }
    }

    nonisolated public func rdpBridgeDidUpdateFileTransfer(_ state: TeleFukuFileTransferState) {
        let snapshot = FileTransferSnapshot(
            direction: state.direction == .upload ? .upload : .download,
            isActive: state.isActive, currentFileName: state.currentFileName,
            completedFiles: state.completedFiles, totalFiles: state.totalFiles,
            transferredBytes: state.transferredBytes, totalBytes: state.totalBytes,
            errorMessage: state.errorMessage
        )
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.fileTransferState = snapshot
            if snapshot.isActive {
                self.showReceivedFileTray = true
            } else {
                if self.receivedFileURLs.isEmpty {
                    self.showReceivedFileTray = false
                }
                if let err = snapshot.errorMessage, !err.isEmpty {
                    self.showTransientFileToast("檔案傳輸失敗：\(err)", durationSeconds: 6)
                } else if snapshot.direction == .upload {
                    self.showTransientFileToast("已傳送完成（\(snapshot.formattedBytes)）")
                }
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

    nonisolated public func rdpBridgeDidAcknowledgeOutgoingFileList(_ accepted: Bool, errorMessage: String?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if accepted {
                // Allow rdpclip.exe a brief settle window after CB_FORMAT_LIST_RESPONSE before sending Ctrl+V
                self.executePendingRemotePaste(settleDelayNs: 60_000_000)
            } else {
                self.cancelPendingRemotePaste()
                if let errorMessage, !errorMessage.isEmpty {
                    self.showTransientFileToast(errorMessage, durationSeconds: 6)
                }
            }
        }
    }

    nonisolated public func rdpBridgeDidReportClipboardNotice(_ message: String) {
        Task { @MainActor [weak self] in
            self?.showTransientFileToast(message, durationSeconds: 6)
        }
    }
}
