import Foundation
import Observation

@MainActor
@Observable
public final class AppState {
    public let profileStore: ProfileStore
    public let sessionManager: SessionManager
    public let trustedCertStore: TrustedCertificateStore

    public init(
        profileStore: ProfileStore = ProfileStore(),
        sessionManager: SessionManager = SessionManager(),
        trustedCertStore: TrustedCertificateStore = .shared
    ) {
        self.profileStore = profileStore
        self.sessionManager = sessionManager
        self.trustedCertStore = trustedCertStore
    }
}
