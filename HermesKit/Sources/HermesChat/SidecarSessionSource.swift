import Foundation
import HermesAPI

/// A session source that delegates session CRUD and lifecycle operations to the sidecar,
/// while delegating message history to the fallback instance client until the sidecar
/// implements message proxying (Issue #19).
public final class SidecarSessionSource: SessionListing, Sendable {
    private let sidecar: SidecarClient
    private let fallback: any SessionListing

    public init(sidecar: SidecarClient, fallback: any SessionListing) {
        self.sidecar = sidecar
        self.fallback = fallback
    }

    public func listSessions(limit: Int, offset: Int) async throws -> SessionPage {
        try await sidecar.listSessions(limit: limit, offset: offset)
    }

    public func createSession(model: String?, provider: String?) async throws -> RemoteSession {
        try await sidecar.createSession(model: model, provider: provider)
    }

    public func getSession(sessionID: String) async throws -> RemoteSession {
        try await sidecar.getSession(sessionID: sessionID)
    }

    public func renameSession(sessionID: String, title: String) async throws -> RemoteSession {
        try await sidecar.renameSession(sessionID: sessionID, title: title)
    }

    public func deleteSession(sessionID: String) async throws {
        try await sidecar.deleteSession(sessionID: sessionID)
    }

    public func forkSession(sessionID: String) async throws -> RemoteSession {
        try await sidecar.forkSession(sessionID: sessionID)
    }

    public func listSessionMessages(
        sessionID: String, limit: Int, offset: Int
    ) async throws -> SessionMessagesPage {
        try await fallback.listSessionMessages(sessionID: sessionID, limit: limit, offset: offset)
    }

    public func streamSessionChat(
        sessionID: String, message: String, images: [ImageAttachment]
    ) -> AsyncThrowingStream<SessionChatEvent, any Error> {
        sidecar.streamChat(sessionID: sessionID, message: message, images: images)
    }
}
