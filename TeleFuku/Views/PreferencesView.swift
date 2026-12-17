import SwiftUI

public struct PreferencesView: View {
    @Bindable public var trustedCertStore: TrustedCertificateStore

    public init(trustedCertStore: TrustedCertificateStore) {
        self.trustedCertStore = trustedCertStore
    }

    public var body: some View {
        TabView {
            generalSettingsTab
                .tabItem {
                    Label("一般與引擎", systemImage: "gearshape")
                }

            trustedCertificatesTab
                .tabItem {
                    Label("已信任憑證", systemImage: "checkmark.shield")
                }
        }
        .frame(width: 560, height: 380)
    }

    private var generalSettingsTab: some View {
        Form {
            Section("核心協定引擎") {
                LabeledContent("RDP 協定引擎", value: "libfreerdp \(TeleFukuClientBridge.freeRDPVersionString())")
                LabeledContent("影像渲染管線", value: "Metal (CAMetalLayer) + VideoToolbox H.264/AVC")
                LabeledContent("授權協議", value: "Apache License 2.0")
            }

            Section("安全與隱私防護") {
                Label("所有連線密碼皆透過 macOS Keychain 加密儲存，以 Profile UUID 作為索引鍵。", systemImage: "key.fill")
                Label("斷線後自動使用 memset_s 立即執行記憶體密碼緩衝區零值覆寫。", systemImage: "memorychip")
                Label("本機資料夾重新導向採用 macOS App Sandbox Security-Scoped Bookmarks 授權機制。", systemImage: "folder.badge.person.crop")
                Label("自動重連預設間隔 5 秒，最多重試 5 次，且單一工作階段斷線不影響其他連線。", systemImage: "arrow.triangle.2.circlepath")
            }
            .font(.callout)
        }
        .formStyle(.grouped)
        .padding()
    }

    private var trustedCertificatesTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("已永久信任的 TLS 自簽憑證指紋")
                    .font(.headline)
                Spacer()
                if !trustedCertStore.records.isEmpty {
                    Button("全部清除", role: .destructive) {
                        trustedCertStore.removeAll()
                    }
                    .controlSize(.small)
                }
            }

            if trustedCertStore.records.isEmpty {
                ContentUnavailableView(
                    "尚無已信任憑證",
                    systemImage: "checkmark.shield",
                    description: Text("當您連線至使用自簽 TLS 憑證的 Windows 主機並選擇「永久信任」時，憑證指紋會顯示於此。")
                )
            } else {
                List(trustedCertStore.records) { record in
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(record.hostKey)
                                .font(.headline.monospaced())
                            Text("CN: \(record.commonName) · 簽發者: \(record.issuer)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(record.fingerprint)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        Button("撤銷", role: .destructive) {
                            trustedCertStore.remove(record)
                        }
                        .controlSize(.small)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .padding()
    }
}
