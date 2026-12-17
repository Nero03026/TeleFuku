import Foundation
import Observation

/// Coordinates multiple simultaneous isolated RDP sessions across tabs and windows
/// Multi-window and session lifecycle management.
@MainActor
@Observable
public final class SessionManager {
    public private(set) var sessions: [RDPSession] = []
    public var activeSessionID: UUID?

    public init() {}

    public var activeSession: RDPSession? {
        guard let id = activeSessionID else { return sessions.first }
        return sessions.first { $0.id == id }
    }

    public func session(id: UUID) -> RDPSession? {
        sessions.first { $0.id == id }
    }

    @discardableResult
    public func openSession(for profile: ConnectionProfile, explicitPassword: String? = nil) -> RDPSession {
        let session = RDPSession(profile: profile)
        sessions.append(session)
        activeSessionID = session.id
        session.start(explicitPassword: explicitPassword)
        return session
    }

    public func closeSession(_ session: RDPSession) {
        session.disconnect()
        sessions.removeAll { $0.id == session.id }
        if activeSessionID == session.id {
            activeSessionID = sessions.last?.id
        }
    }

    public func closeAllSessions() {
        for session in sessions {
            session.disconnect()
        }
        sessions.removeAll()
        activeSessionID = nil
    }
}
