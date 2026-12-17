import AppKit
import SwiftUI

/// Renders a single active RDP session with its Metal canvas, isolated auto-hiding floating Action Toolbar,
/// reconnect countdown overlay, TLS certificate trust prompt, and credential prompt.
public struct RemoteSessionView: View {
    @Bindable public var session: RDPSession
    public let onClose: () -> Void

    private enum PromptSheet: Identifiable {
        case certificate(CertificateInfo)
        case credentials
        var id: String {
            switch self {
            case let .certificate(c): return "cert-\(c.id)"
            case .credentials: return "credentials"
            }
        }
    }

    public init(session: RDPSession, onClose: @escaping () -> Void) {
        self.session = session
        self.onClose = onClose
    }

    private var activePromptSheet: Binding<PromptSheet?> {
        Binding(
            get: {
                if let cert = session.pendingCertificatePrompt { return .certificate(cert) }
                if session.isPromptingForCredentials { return .credentials }
                return nil
            },
            set: { newValue in
                if newValue == nil {
                    if session.pendingCertificatePrompt != nil { session.resolvePendingCertificate(.reject) }
                    if session.isPromptingForCredentials { session.cancelCredentialPrompt() }
                }
            }
        )
    }

    public var body: some View {
        ZStack(alignment: .top) {
            RDPCanvasView(
                renderer: session.renderer,
                inputHandler: session,
                onAttachView: { view in
                    if session.canvasView !== view { session.canvasView = view }
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black)

            // Isolated toolbar child view: hover transitions never redraw RDPCanvasView
            FloatingSessionToolbarOverlay(session: session, onClose: onClose)

            if session.isDraggingFilesOver && session.phase == .connected {
                FileDropZoneOverlay(fileCount: session.draggingFileCount)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }

            if session.phase != .connected {
                connectionStatusOverlay
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if session.showHUDStats && session.phase == .connected {
                SessionPerformanceHUDView(session: session).padding(14).allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomLeading) {
            if session.phase == .connected && (session.showReceivedFileTray || session.fileTransferToastMessage != nil) {
                RemoteFileTransferTrayView(session: session)
                    .padding(14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .sheet(item: activePromptSheet) { sheet in
            Group {
                switch sheet {
                case let .certificate(cert):
                    CertificateTrustSheet(cert: cert) { session.resolvePendingCertificate($0) }
                case .credentials:
                    CredentialPromptSheet(
                        host: session.profile.displayAddress,
                        username: $session.credentialPromptUsername,
                        password: $session.credentialPromptPassword,
                        onSubmit: { session.submitPromptedCredentials(username: session.credentialPromptUsername, password: session.credentialPromptPassword) },
                        onCancel: { session.cancelCredentialPrompt() }
                    )
                }
            }
            .interactiveDismissDisabled(true)
        }
    }

    private var connectionStatusOverlay: some View {
        ZStack {
            Color.black.opacity(0.62).ignoresSafeArea()

            VStack(spacing: 16) {
                switch session.phase {
                case .idle, .authenticating, .connecting:
                    ProgressView().controlSize(.large)
                    Text("正在連線至 \(session.profile.name)").font(.title3.weight(.semibold))
                    Text(session.profile.displayAddress).font(.subheadline.monospaced()).foregroundStyle(.secondary)
                    Button("取消連線", action: onClose).buttonStyle(.bordered)

                case let .reconnecting(attempt, maxAttempts, seconds, reason):
                    Image(systemName: "wifi.exclamationmark").font(.system(size: 38)).foregroundStyle(.orange)
                    Text("連線已中斷，正在嘗試自動重連").font(.title3.weight(.semibold))
                    Text(reason).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Text("將於 \(seconds) 秒後重試（第 \(attempt) / \(maxAttempts) 次）")
                        .font(.headline.monospacedDigit()).foregroundStyle(.orange)
                    HStack(spacing: 12) {
                        Button("立即重連") { session.reconnectNow() }.buttonStyle(.borderedProminent)
                        LocalNetworkSettingsButton(reason: reason)
                        Button("停止並關閉", action: onClose).buttonStyle(.bordered)
                    }

                case let .disconnected(reason):
                    Image(systemName: "bolt.slash.circle").font(.system(size: 38)).foregroundStyle(.secondary)
                    Text("遠端桌面已斷線").font(.title3.weight(.semibold))
                    if let reason { Text(reason).font(.callout).foregroundStyle(.secondary) }
                    HStack(spacing: 12) {
                        Button("重新連線") { session.reconnectNow() }.buttonStyle(.borderedProminent)
                        Button("關閉分頁", action: onClose).buttonStyle(.bordered)
                    }

                case let .failed(message):
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 38)).foregroundStyle(.red)
                    Text("無法建立遠端連線").font(.title3.weight(.semibold))
                    Text(message).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
                    HStack(spacing: 12) {
                        Button("重試連線") { session.reconnectNow() }.buttonStyle(.borderedProminent)
                        LocalNetworkSettingsButton(reason: message)
                        Button("關閉", action: onClose).buttonStyle(.bordered)
                    }

                case .connected:
                    EmptyView()
                }
            }
            .padding(28)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(radius: 20)
        }
    }
}

// MARK: - Isolated Floating Toolbar (hovering never re-evaluates RemoteSessionView / RDPCanvasView)

private struct FloatingSessionToolbarOverlay: View {
    @Bindable var session: RDPSession
    let onClose: () -> Void

    @State private var isToolbarHovered = false
    @State private var isToolbarPinned = false
    @State private var isTopEdgeHovered = false
    @State private var showFileTransferPopover = false

    private var shouldShowToolbar: Bool {
        isToolbarPinned || isToolbarHovered || isTopEdgeHovered || showFileTransferPopover || session.phase != .connected
    }

    var body: some View {
        ZStack(alignment: .top) {
            // Narrow 6pt top sensor so maximized Windows tab bars remain clickable
            Color.clear
                .frame(height: 6)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .onHover { hovering in withAnimation(.easeInOut(duration: 0.2)) { isTopEdgeHovered = hovering } }

            if shouldShowToolbar {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Circle().fill(session.phase.statusColor).frame(width: 8, height: 8)
                        Text(session.profile.name).font(.caption.weight(.semibold)).lineLimit(1)
                    }
                    .padding(.trailing, 4)

                    Divider().frame(height: 16)

                    ForEach(SpecialShortcutAction.allCases) { action in
                        Button { session.sendSpecialAction(action) } label: {
                            Label(action.rawValue, systemImage: action.systemImage).font(.caption.weight(.medium))
                        }
                        .buttonStyle(.bordered).controlSize(.small)
                        .disabled(session.phase != .connected)
                        .help("傳送 \(action.rawValue) 組合鍵至遠端 Windows")
                    }

                    Divider().frame(height: 16)

                    Toggle(isOn: $session.smartKeyMappingEnabled) { Text("⌘→Ctrl").font(.caption.monospaced()) }
                        .toggleStyle(.button).controlSize(.small)
                        .help("切換 Mac 智慧對應模式 (⌘+C/V/X/Z/A/F/S → Ctrl)")

                    Toggle(isOn: $session.lowLatencyModeEnabled) { Label("極速", systemImage: "bolt.fill").font(.caption.weight(.medium)) }
                        .toggleStyle(.button).controlSize(.small)
                        .help("極速零延遲渲染模式：停用 VSync 等待並直接透過 CAMetalLayer 即時呈現")

                    Button { session.resetStuckModifiers() } label: { Image(systemName: "keyboard.badge.ellipsis") }
                        .buttonStyle(.borderless).disabled(session.phase != .connected)
                        .help("重設遠端修飾鍵狀態（若感覺 Ctrl / Alt / Shift / Win 卡鍵可一鍵解除）")

                    Button { showFileTransferPopover.toggle() } label: {
                        Label(session.receivedFileURLs.isEmpty ? "傳檔" : "傳檔 (\(session.receivedFileURLs.count))", systemImage: "arrow.up.arrow.down.circle")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(session.phase != .connected)
                    .help("雙向檔案傳輸：拖曳放進遠端 Windows，或將遠端複製的檔案拖出至 macOS")
                    .popover(isPresented: $showFileTransferPopover, arrowEdge: .bottom) {
                        FileTransferPopoverView(session: session, onDismiss: { showFileTransferPopover = false })
                    }

                    Button { session.showHUDStats.toggle() } label: { Image(systemName: "speedometer") }
                        .buttonStyle(.borderless).help("顯示/隱藏即時效能 HUD")

                    Button { (session.canvasView?.window ?? NSApp.keyWindow)?.toggleFullScreen(nil) } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                    }
                    .buttonStyle(.borderless).help("切換全螢幕模式")

                    Button { isToolbarPinned.toggle() } label: {
                        Image(systemName: isToolbarPinned ? "pin.fill" : "pin")
                            .foregroundStyle(isToolbarPinned ? Color.accentColor : .secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(isToolbarPinned ? "取消固定工具列（啟用自動隱藏）" : "固定工具列")

                    Divider().frame(height: 16)

                    Button(role: .destructive, action: onClose) {
                        Label("中斷", systemImage: "xmark.circle.fill").font(.caption.weight(.medium))
                    }
                    .buttonStyle(.borderedProminent).tint(.red).controlSize(.small)
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
                .shadow(color: .black.opacity(0.28), radius: 12, y: 4)
                .padding(.top, 10)
                .transition(.move(edge: .top).combined(with: .opacity))
                .onHover { hovering in withAnimation(.easeInOut(duration: 0.2)) { isToolbarHovered = hovering } }
            }
        }
    }
}

private struct LocalNetworkSettingsButton: View {
    let reason: String
    var body: some View {
        if reason.contains("區域網路") || reason.contains("CONNECT_FAILED") {
            Button("開啟區域網路設定") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork") {
                    NSWorkspace.shared.open(url)
                }
            }
            .buttonStyle(.bordered)
        }
    }
}

private struct ReceivedFilesActionButtons: View {
    let session: RDPSession
    let prominentSave: Bool
    var body: some View {
        HStack(spacing: 8) {
            if prominentSave {
                Button("儲存至資料夾...", systemImage: "folder.badge.plus") { session.saveReceivedFilesToFolder() }
                    .buttonStyle(.borderedProminent).controlSize(.small)
            } else {
                Button("儲存至資料夾...") { session.saveReceivedFilesToFolder() }
                    .buttonStyle(.bordered).controlSize(.small)
            }
            Button("在 Finder 顯示", systemImage: "magnifyingglass") { session.revealReceivedFilesInFinder() }
                .buttonStyle(.bordered).controlSize(.small)
        }
    }
}

// MARK: - Performance HUD & File Transfer Views

private struct SessionPerformanceHUDView: View {
    let session: RDPSession
    var body: some View {
        HStack(spacing: 12) {
            Text(String(format: "%.0f FPS", session.metrics.fps))
            Text(String(format: "渲染 %.2f ms", session.metrics.renderLatencyMs))
            Text("\(session.metrics.width)×\(session.metrics.height)")
            Text("\(session.metrics.colorDepth)-bit")
            Text(session.metrics.pipelineName)
            Text(session.lowLatencyModeEnabled ? "Metal 極速輸出" : "Metal VSync")
        }
        .font(.caption.monospaced()).foregroundStyle(.white)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Color.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct FileDropZoneOverlay: View {
    let fileCount: Int
    var body: some View {
        ZStack {
            Color.accentColor.opacity(0.16).ignoresSafeArea()
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(style: StrokeStyle(lineWidth: 3, dash: [10, 6]))
                .foregroundStyle(Color.accentColor).padding(20)
            VStack(spacing: 10) {
                Image(systemName: "arrow.down.doc.fill").font(.system(size: 42)).foregroundStyle(Color.accentColor)
                Text("放開以傳送 \(fileCount) 個項目至遠端 Windows").font(.title3.weight(.semibold))
                Text("系統將自動聚焦落點並觸發貼上（亦支援 ⌘C → ⌘V 雙向複製檔案）").font(.caption).foregroundStyle(.secondary)
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(radius: 14)
        }
    }
}

private struct RemoteFileTransferTrayView: View {
    let session: RDPSession
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let toast = session.fileTransferToastMessage {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "arrow.up.arrow.down.circle.fill").foregroundStyle(Color.accentColor)
                    Text(toast).font(.caption.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .frame(maxWidth: 460, alignment: .leading)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.opacity(0.22), radius: 8, y: 2)
            }

            if session.showReceivedFileTray {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        if let state = session.fileTransferState, state.isActive {
                            ProgressView().controlSize(.small)
                            Text(state.direction == .upload ? "正在傳送至遠端 Windows..." : "正在從遠端取回檔案...")
                                .font(.caption.weight(.semibold))
                        } else {
                            Image(systemName: "tray.and.arrow.up.fill").foregroundStyle(Color.accentColor)
                            Text("已從遠端取得檔案（可直接拖出至 Mac 桌面／Finder）").font(.caption.weight(.semibold))
                        }
                        Spacer()
                        Button { session.dismissReceivedFileTray() } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }.buttonStyle(.borderless)
                    }

                    if let state = session.fileTransferState, state.isActive {
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(value: state.progress).progressViewStyle(.linear)
                            HStack {
                                Text(state.currentFileName).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Text("\(state.formattedBytes) (\(state.completedFiles)/\(max(1, state.totalFiles)))")
                            }
                            .font(.caption2.monospaced()).foregroundStyle(.secondary)
                        }
                    }

                    if !session.receivedFileURLs.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(session.receivedFileURLs, id: \.self) { DraggableRemoteFileChip(url: $0) }
                            }
                        }
                        HStack(spacing: 8) {
                            ReceivedFilesActionButtons(session: session, prominentSave: true)
                            Text("或直接按 ⌘V 貼上至 Finder").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(12).frame(maxWidth: 460)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.18), lineWidth: 1))
                .shadow(color: .black.opacity(0.28), radius: 12, y: 4)
            }
        }
    }
}

private struct DraggableRemoteFileChip: View {
    let url: URL
    private let icon: NSImage

    init(url: URL) {
        self.url = url
        self.icon = NSWorkspace.shared.icon(forFile: url.path)
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(nsImage: icon).resizable().frame(width: 18, height: 18)
            Text(url.lastPathComponent).font(.caption.weight(.medium)).lineLimit(1).frame(maxWidth: 150)
            Image(systemName: "hand.draw").font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.accentColor.opacity(0.35), lineWidth: 1))
        .help("按住拖曳即可直接拖出至 Mac 桌面或 Finder 資料夾")
        .draggable(url)
    }
}

private struct FileTransferPopoverView: View {
    let session: RDPSession
    let onDismiss: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("雙向檔案傳輸").font(.headline)

            VStack(alignment: .leading, spacing: 6) {
                Label("放進遠端（Mac → Windows）", systemImage: "arrow.right.doc.on.clipboard").font(.subheadline.weight(.semibold))
                Text("直接把 Finder 檔案拖曳進遠端畫面放開，或點下方按鈕選擇檔案（沙盒模式下 Finder ⌘C 請改用拖曳或按鈕傳送）。")
                    .font(.caption).foregroundStyle(.secondary)
                Button("選擇本機檔案傳送至遠端...", systemImage: "arrow.up.doc") {
                    onDismiss()
                    session.pickAndSendFilesToRemote()
                }
                    .buttonStyle(.borderedProminent).controlSize(.small)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Label("取回本機（Windows → Mac）", systemImage: "tray.and.arrow.down").font(.subheadline.weight(.semibold))
                Text("在遠端 Windows 選取檔案或資料夾按 Ctrl+C（右鍵複製），檔案會自動同步至下方清單並放入 Mac 剪貼簿（可直接拖出或按 ⌘V 貼上）。")
                    .font(.caption).foregroundStyle(.secondary)

                if session.receivedFileURLs.isEmpty {
                    Text("尚未從遠端複製任何檔案。").font(.caption).foregroundStyle(.tertiary).padding(.vertical, 4)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(session.receivedFileURLs, id: \.self) { DraggableRemoteFileChip(url: $0) }
                    }
                    ReceivedFilesActionButtons(session: session, prominentSave: false).padding(.top, 2)
                }
            }

            if !session.profile.resources.sharedFolders.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Label("已掛載共享資料夾（\\\\tsclient\\）", systemImage: "externaldrive.connected.to.line.below").font(.subheadline.weight(.semibold))
                    ForEach(session.profile.resources.sharedFolders) { folder in
                        HStack {
                            Text(folder.alias).font(.caption.monospaced())
                            Spacer()
                            Button("開啟") { NSWorkspace.shared.open(URL(fileURLWithPath: folder.path)) }
                                .buttonStyle(.borderless).font(.caption)
                        }
                    }
                }
            }
        }
        .padding(14).frame(width: 340)
    }
}

// MARK: - TLS Certificate & Credential Sheets

private struct CertificateTrustSheet: View {
    let cert: CertificateInfo
    let onDecision: (CertificateTrustDecision) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: cert.isChanged ? "exclamationmark.shield.fill" : "lock.trianglebadge.exclamationmark")
                    .font(.system(size: 34)).foregroundStyle(cert.isChanged ? .red : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(cert.isChanged ? "警告：遠端伺服器憑證已變更" : "驗證遠端伺服器 TLS 憑證").font(.headline)
                    Text("主機：\(cert.hostKey)").font(.subheadline.monospaced()).foregroundStyle(.secondary)
                }
            }
            Text(cert.isChanged
                ? "此伺服器的憑證指紋與先前儲存的紀錄不同，可能代表主機重灌、憑證更新，或存在中間人攻擊風險。請務必核對指紋後再決定是否信任。"
                : "遠端 Windows 主機提供了自簽或未受系統信任的 TLS 憑證。請核對下列憑證指紋後決定是否繼續連線。")
                .font(.callout).foregroundStyle(.secondary)

            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent("通用名稱 (CN)", value: cert.commonName)
                    LabeledContent("主體 (Subject)", value: cert.subject)
                    LabeledContent("簽發者 (Issuer)", value: cert.issuer)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("憑證指紋 (Fingerprint)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Text(cert.fingerprint).font(.caption.monospaced()).textSelection(.enabled)
                    }
                    if let oldFp = cert.oldFingerprint, !oldFp.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("先前記錄的指紋").font(.caption.weight(.semibold)).foregroundStyle(.red)
                            Text(oldFp).font(.caption.monospaced()).foregroundStyle(.red)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(4)
            }

            HStack {
                Button("取消連線", role: .cancel) { onDecision(.reject) }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("僅此次信任") { onDecision(.acceptTemporarily) }.buttonStyle(.bordered)
                Button("永久信任此憑證") { onDecision(.acceptPermanently) }.buttonStyle(.borderedProminent)
            }
        }
        .padding(20).frame(width: 520)
    }
}

private struct CredentialPromptSheet: View {
    let host: String
    @Binding var username: String
    @Binding var password: String
    let onSubmit: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "person.badge.key.fill").font(.title).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading) {
                    Text("輸入遠端登入資訊").font(.headline)
                    Text(host).font(.subheadline.monospaced()).foregroundStyle(.secondary)
                }
            }
            Form {
                TextField("使用者名稱", text: $username, prompt: Text("DOMAIN\\User 或 user@domain.com"))
                RevealablePasswordField(title: "密碼", text: $password)
            }
            .formStyle(.grouped)

            HStack {
                Button("取消", role: .cancel, action: onCancel).keyboardShortcut(.cancelAction)
                Spacer()
                Button("連線", action: onSubmit).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20).frame(width: 420)
    }
}
