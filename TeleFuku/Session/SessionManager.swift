import Foundation
import Observation

/// Coordinates multiple simultaneous isolated RDP sessions across tabs and dedicated windows.
/// Enforces the single-canvas ownership invariant: a session is EITHER in the workspace tab bar
/// OR detached in a dedicated window, never mounted in both simultaneously.
@MainActor
@Observable
public final class SessionManager {
    public private(set) var sessions: [RDPSession] = []
    public private(set) var detachedSessionIDs: Set<UUID> = []
    public var activeSessionID: UUID?

    public init() {}

    /// Sessions currently hosted in the tabbed workspace window.
    public var workspaceSessions: [RDPSession] {
        sessions.filter { !detachedSessionIDs.contains($0.id) }
    }

    public var activeSession: RDPSession? {
        if let id = activeSessionID, let found = sessions.first(where: { $0.id == id }) {
            return found
        }
        return sessions.first
    }

    public var activeWorkspaceSession: RDPSession? {
        let hosted = workspaceSessions
        if let id = activeSessionID, let found = hosted.first(where: { $0.id == id }) {
            return found
        }
        return hosted.first
    }

    public func session(id: UUID) -> RDPSession? {
        sessions.first { $0.id == id }
    }

    @discardableResult
    public func openSession(
        for profile: ConnectionProfile,
        explicitPassword: String? = nil,
        detached: Bool = false
    ) -> RDPSession {
        let session = RDPSession(profile: profile)
        sessions.append(session)
        if detached {
            detachedSessionIDs.insert(session.id)
        } else {
            activeSessionID = session.id
        }
        session.start(explicitPassword: explicitPassword)
        return session
    }

    public func detachSession(_ session: RDPSession) {
        detachedSessionIDs.insert(session.id)
        if activeSessionID == session.id {
            activeSessionID = workspaceSessions.last?.id
        }
    }

    public func closeSession(_ session: RDPSession) {
        session.disconnect()
        sessions.removeAll { $0.id == session.id }
        detachedSessionIDs.remove(session.id)
        if activeSessionID == session.id {
            activeSessionID = workspaceSessions.last?.id ?? sessions.last?.id
        }
    }

    public func closeAllSessions() {
        for session in sessions { session.disconnect() }
        sessions.removeAll()
        detachedSessionIDs.removeAll()
        activeSessionID = nil
    }
}
