import Foundation
import Testing

@testable import HermesAPI
@testable import HermesChat

private final class FakeSessionListing: SessionListing, @unchecked Sendable {
    var listedMessages: [String] = []

    func listSessions(limit: Int, offset: Int) async throws -> SessionPage {
        SessionPage(sessions: [], hasMore: false)
    }

    func listSessionMessages(
        sessionID: String, limit: Int, offset: Int
    ) async throws -> SessionMessagesPage {
        listedMessages.append(sessionID)
        return SessionMessagesPage(sessionID: sessionID, messages: [], hasMore: false)
    }

    func streamSessionChat(
        sessionID: String, message: String, images: [ImageAttachment]
    ) -> AsyncThrowingStream<SessionChatEvent, any Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func forkSession(sessionID: String) async throws -> RemoteSession {
        RemoteSession(id: "f")
    }

    func createSession(model: String?, provider: String?) async throws -> RemoteSession {
        RemoteSession(id: "c")
    }

    func renameSession(sessionID: String, title: String) async throws -> RemoteSession {
        RemoteSession(id: "r")
    }

    func deleteSession(sessionID: String) async throws {}

    func getSession(sessionID: String) async throws -> RemoteSession {
        RemoteSession(id: "g")
    }
}

@Suite("SidecarSessionSource")
struct SidecarSessionSourceTests {
    @Test("message listing falls back to the instance client")
    func messagesListOnFallback() async throws {
        let fallback = FakeSessionListing()
        let sidecar = SidecarClient(
            configuration: HermesClientConfiguration(
                baseURL: URL(string: "http://127.0.0.1:8080")!,
                apiKey: "k"
            )
        )
        let source = SidecarSessionSource(sidecar: sidecar, fallback: fallback)

        _ = try await source.listSessionMessages(sessionID: "s1", limit: 20, offset: 0)
        #expect(fallback.listedMessages == ["s1"])
    }
}
