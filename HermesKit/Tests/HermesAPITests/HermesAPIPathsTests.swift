import Testing

@testable import HermesAPI

@Suite("HermesAPIPaths")
struct HermesAPIPathsTests {
    @Test("sessions path is /api/sessions (read from the gateway source)")
    func sessionsPath() {
        #expect(HermesAPIPaths.sessions == "/api/sessions")
    }

    @Test("fork path is /api/sessions/{id}/fork (read from the gateway source)")
    func sessionForkPath() {
        #expect(HermesAPIPaths.sessionFork("abc") == "/api/sessions/abc/fork")
    }

    @Test("one session is /api/sessions/{id}, its chat stream /api/sessions/{id}/chat/stream")
    func sessionPaths() {
        #expect(HermesAPIPaths.session("abc") == "/api/sessions/abc")
        #expect(HermesAPIPaths.sessionChatStream("abc") == "/api/sessions/abc/chat/stream")
    }
}
