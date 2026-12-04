import Foundation
import Testing

@testable import HermesAPI

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A scripted reply for `ApprovalURLProtocol`.
struct ApprovalReply: Sendable {
    var status = 200
    var body = Data(#"{"status":"resolved"}"#.utf8)
    var contentType = "application/json"
    /// The final URL of the response, when it differs from the request URL (for example after a redirect).
    var responseURL: URL?
}

/// Intercepts the requests of the approvals suite only, with its own state, so that it does not race with
/// the other suites' URL protocols.
final class ApprovalURLProtocol: URLProtocol {
    nonisolated(unsafe) static var responder: (@Sendable (URLRequest) -> ApprovalReply)?
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var bodies: [Data] = []

    static func reset() {
        responder = nil
        requests = []
        bodies = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requests.append(request)
        Self.bodies.append(Self.readBody(request))
        let reply = Self.responder?(request) ?? ApprovalReply(status: 500)
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: reply.responseURL ?? url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": reply.contentType]
              )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// On Darwin, URLSession hands the body to a URLProtocol as a stream, not as `httpBody`.
    private static func readBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

@Suite("Approvals", .serialized)
struct SidecarApprovalTests {
    private static let sessionID = "20261120_093000_a1b2c3"

    init() {
        ApprovalURLProtocol.reset()
    }

    private func makeSidecar() -> SidecarClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ApprovalURLProtocol.self]
        let base = URL(string: "https://hermes.example.test/sidecar") ?? URL(filePath: "/")
        return SidecarClient(
            configuration: HermesClientConfiguration(baseURL: base, apiKey: "test-key-123"),
            session: URLSession(configuration: config)
        )
    }

    private func error(_ status: Int, _ code: String?) -> ApprovalReply {
        let body = code.map { #"{"error":{"code":"\#($0)","message":"?"}}"# } ?? "not found"
        return ApprovalReply(status: status, body: Data(body.utf8))
    }

    private func fixtureFrames() throws -> [SessionEventFrame] {
        let url = try #require(Bundle.module.url(forResource: "session_approval", withExtension: "sse"))
        var parser = SessionEventParser()
        return parser.feed(try Data(contentsOf: url)) + parser.finish()
    }

    // MARK: Events

    @Test("approval.request carries every field; an unknown choice is dropped and an edit object is tolerated")
    func requestEvents() throws {
        let events = try fixtureFrames().compactMap(SessionChatEvent.init)

        #expect(
            events == [
                .toolStarted(name: "terminal", preview: "rm -rf build", arguments: #"{"command":"rm -rf build"}"#),
                .approvalRequested(
                    Approval(
                        requestID: "appr_1", command: "rm -rf build", description: "recursive delete",
                        choices: [.once, .session, .always, .deny], timeoutSeconds: 300
                    )),
                .approvalRequested(
                    Approval(
                        requestID: "appr_2", command: "Edit /Users/me/notes.md", description: "editor diff",
                        choices: [.once, .deny], hasEdit: true
                    )),
                .approvalResolved(requestID: "appr_1", resolution: .allowed(.session)),
                .approvalResolved(requestID: "appr_2", resolution: .expired),
                .finished,
            ])
    }

    @Test("approval.request with only a request_id still decodes, with once and deny")
    func minimalRequest() {
        let frame = SessionEventFrame(name: "approval.request", data: #"{"request_id":"a"}"#)
        #expect(SessionChatEvent(frame) == .approvalRequested(Approval(requestID: "a", command: "", choices: [.once, .deny])))
        let noID = SessionEventFrame(name: "approval.request", data: #"{"command":"ls"}"#)
        #expect(SessionChatEvent(noID) == nil)
        let notJSON = SessionEventFrame(name: "approval.request", data: "oops")
        #expect(SessionChatEvent(notJSON) == nil)
    }

    @Test("approval.resolved maps each resolution; an unknown one reads as elsewhere")
    func resolvedEvents() {
        func resolved(_ json: String) -> SessionChatEvent? {
            SessionChatEvent(SessionEventFrame(name: "approval.resolved", data: json))
        }
        #expect(resolved(#"{"request_id":"a","resolution":"allowed","choice":"always"}"#) == .approvalResolved(requestID: "a", resolution: .allowed(.always)))
        #expect(resolved(#"{"request_id":"a","resolution":"allowed"}"#) == .approvalResolved(requestID: "a", resolution: .allowed(nil)))
        #expect(resolved(#"{"request_id":"a","resolution":"allowed","choice":"warp"}"#) == .approvalResolved(requestID: "a", resolution: .allowed(nil)))
        #expect(resolved(#"{"request_id":"a","resolution":"denied","choice":"deny"}"#) == .approvalResolved(requestID: "a", resolution: .denied))
        #expect(resolved(#"{"request_id":"a","resolution":"elsewhere"}"#) == .approvalResolved(requestID: "a", resolution: .elsewhere))
        #expect(resolved(#"{"request_id":"a","resolution":"interrupted"}"#) == .approvalResolved(requestID: "a", resolution: .interrupted))
        #expect(resolved(#"{"request_id":"a","resolution":"mystery"}"#) == .approvalResolved(requestID: "a", resolution: .elsewhere))
        #expect(resolved(#"{"resolution":"denied"}"#) == nil)
    }

    @Test("the events come through an attached stream, replayed as sent")
    func attachedStream() async throws {
        let url = try #require(Bundle.module.url(forResource: "session_approval", withExtension: "sse"))
        let data = try Data(contentsOf: url)
        ApprovalURLProtocol.responder = { _ in ApprovalReply(body: data, contentType: "text/event-stream") }

        var events: [SessionChatEvent] = []
        for try await event in makeSidecar().attachStream(sessionID: Self.sessionID) {
            events.append(event)
        }

        #expect(events.count == 5)
        #expect(events[1] == .approvalRequested(Approval(requestID: "appr_1", command: "rm -rf build", description: "recursive delete", choices: ApprovalChoice.allCases, timeoutSeconds: 300)))
    }

    @Test("a stream without approvals parses as before")
    func unchangedWithoutApprovals() {
        let frames = [
            SessionEventFrame(name: "assistant.delta", data: #"{"delta":"Hi"}"#),
            SessionEventFrame(name: "done", data: "{}"),
        ]
        #expect(frames.compactMap(SessionChatEvent.init) == [.delta("Hi"), .finished])
    }

    // MARK: Status

    @Test("the status decodes a pending approval")
    func statusWithApproval() async throws {
        ApprovalURLProtocol.responder = { _ in
            ApprovalReply(
                body: Data(
                    #"""
                    {"is_active":true,"message_id":"msg_1","started_at":"2026-11-20T09:30:00Z",
                     "pending_approval":{"request_id":"appr_1","command":"rm -rf build","description":"recursive delete","choices":["once","deny","other"]}}
                    """#.utf8))
        }

        let status = try await makeSidecar().activeStreamStatus(sessionID: Self.sessionID)

        #expect(
            status.pendingApproval
                == Approval(requestID: "appr_1", command: "rm -rf build", description: "recursive delete", choices: [.once, .deny]))
        #expect(status.isActive)
    }

    @Test("the status decodes without a pending approval: null, absent (older sidecar) or unreadable")
    func statusWithoutApproval() async throws {
        for body in [
            #"{"is_active":true,"message_id":"m","started_at":null,"pending_approval":null}"#,
            #"{"is_active":true,"message_id":"m","started_at":null}"#,
            #"{"is_active":true,"message_id":"m","started_at":null,"pending_approval":{"command":"ls"}}"#,
            #"{"is_active":true,"message_id":"m","started_at":null,"pending_approval":"soon"}"#,
        ] {
            ApprovalURLProtocol.responder = { _ in ApprovalReply(body: Data(body.utf8)) }
            let status = try await makeSidecar().activeStreamStatus(sessionID: Self.sessionID)
            #expect(status == SidecarStreamStatus(isActive: true, messageID: "m"))
        }
    }

    // MARK: Answer

    @Test("the path is /sessions/{id}/approval")
    func path() {
        #expect(SidecarPaths.sessionApproval("abc") == "/sessions/abc/approval")
    }

    @Test("answering is an authenticated POST of {request_id, choice} to {sidecar}/sessions/{id}/approval")
    func answerRequest() async throws {
        ApprovalURLProtocol.responder = { _ in ApprovalReply() }

        try await makeSidecar().answerApproval(sessionID: Self.sessionID, requestID: "appr_1", choice: .session)

        #expect(ApprovalURLProtocol.requests.count == 1)
        let request = try #require(ApprovalURLProtocol.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://hermes.example.test/sidecar/sessions/20261120_093000_a1b2c3/approval")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key-123")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let body = try #require(
            try JSONSerialization.jsonObject(with: ApprovalURLProtocol.bodies.first ?? Data()) as? [String: String]
        )
        #expect(body == ["request_id": "appr_1", "choice": "session"])
    }

    @Test("every choice is sent as its raw value")
    func answerChoices() async throws {
        ApprovalURLProtocol.responder = { _ in ApprovalReply() }
        for choice in ApprovalChoice.allCases {
            try await makeSidecar().answerApproval(sessionID: Self.sessionID, requestID: "r", choice: choice)
        }
        let sent = try ApprovalURLProtocol.bodies.map {
            try #require(try JSONSerialization.jsonObject(with: $0) as? [String: String])["choice"]
        }
        #expect(sent == ["once", "session", "always", "deny"])
    }

    @Test("each sidecar error code maps to its ApprovalError")
    func answerErrors() async throws {
        let cases: [(ApprovalReply, ApprovalError)] = [
            (error(409, "approval_not_pending"), .alreadyResolved),
            (error(409, "stale_generation"), .alreadyResolved),
            (error(404, "stream_not_active"), .notActive),
            (error(404, "run_not_found"), .notActive),
            (error(502, "hermes_unavailable"), .hermesUnavailable),
            (error(503, "hermes_unavailable"), .hermesUnavailable),
            (error(404, nil), .sidecarTooOld),
            (error(405, nil), .sidecarTooOld),
            (error(401, nil), .api(.unauthorized)),
            (error(500, "boom"), .api(.http(status: 500))),
            (error(409, "something_else"), .api(.http(status: 409))),
        ]
        for (reply, expected) in cases {
            ApprovalURLProtocol.responder = { _ in reply }
            await #expect(throws: expected) {
                try await makeSidecar().answerApproval(sessionID: Self.sessionID, requestID: "r", choice: .once)
            }
        }
    }

    @Test("a redirected answer is not a success, and an id with a slash is never sent")
    func answerGuards() async throws {
        ApprovalURLProtocol.responder = { _ in
            ApprovalReply(responseURL: URL(string: "https://elsewhere.example.test/"))
        }
        await #expect(throws: ApprovalError.api(.invalidResponse)) {
            try await makeSidecar().answerApproval(sessionID: Self.sessionID, requestID: "r", choice: .once)
        }

        ApprovalURLProtocol.reset()
        await #expect(throws: ApprovalError.api(.invalidResponse)) {
            try await makeSidecar().answerApproval(sessionID: "a/b", requestID: "r", choice: .once)
        }
        #expect(ApprovalURLProtocol.requests.isEmpty)
    }

    @Test("an answer is never retried after a failure")
    func answerNotRetried() async throws {
        ApprovalURLProtocol.responder = { _ in ApprovalReply(status: 503, body: Data()) }
        await #expect(throws: ApprovalError.api(.http(status: 503))) {
            try await makeSidecar().answerApproval(sessionID: Self.sessionID, requestID: "r", choice: .once)
        }
        #expect(ApprovalURLProtocol.requests.count == 1)
    }

    // MARK: Stop

    @Test("the stop path is /sessions/{id}/stop")
    func stopPath() {
        #expect(SidecarPaths.sessionStop("abc") == "/sessions/abc/stop")
    }

    @Test("stopping is an authenticated POST without a body to {sidecar}/sessions/{id}/stop")
    func stopRequest() async throws {
        ApprovalURLProtocol.responder = { _ in ApprovalReply(body: Data(#"{"status":"stopping"}"#.utf8)) }

        try await makeSidecar().stopTurn(sessionID: Self.sessionID)

        #expect(ApprovalURLProtocol.requests.count == 1)
        let request = try #require(ApprovalURLProtocol.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://hermes.example.test/sidecar/sessions/20261120_093000_a1b2c3/stop")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key-123")
        #expect(ApprovalURLProtocol.bodies.allSatisfy { $0.isEmpty })
    }

    @Test("each sidecar error of the stop route maps to its StopTurnError; stream_not_active is its own case")
    func stopErrors() async throws {
        let cases: [(ApprovalReply, StopTurnError)] = [
            (error(404, "stream_not_active"), .noActiveTurn),
            (error(404, "run_not_found"), .runNotFound),
            (error(502, "hermes_unavailable"), .hermesUnavailable),
            (error(503, "hermes_unavailable"), .hermesUnavailable),
            (error(404, nil), .sidecarTooOld),
            (error(405, nil), .sidecarTooOld),
            (error(401, nil), .api(.unauthorized)),
            (error(500, "boom"), .api(.http(status: 500))),
        ]
        for (reply, expected) in cases {
            ApprovalURLProtocol.responder = { _ in reply }
            await #expect(throws: expected) {
                try await makeSidecar().stopTurn(sessionID: Self.sessionID)
            }
        }
    }

    @Test("a redirected stop is not a success, an id with a slash is never sent, and a stop is never retried")
    func stopGuards() async throws {
        ApprovalURLProtocol.responder = { _ in
            ApprovalReply(responseURL: URL(string: "https://elsewhere.example.test/"))
        }
        await #expect(throws: StopTurnError.api(.invalidResponse)) {
            try await makeSidecar().stopTurn(sessionID: Self.sessionID)
        }

        ApprovalURLProtocol.reset()
        await #expect(throws: StopTurnError.api(.invalidResponse)) {
            try await makeSidecar().stopTurn(sessionID: "a/b")
        }
        #expect(ApprovalURLProtocol.requests.isEmpty)

        ApprovalURLProtocol.responder = { _ in ApprovalReply(status: 503, body: Data()) }
        await #expect(throws: StopTurnError.api(.http(status: 503))) {
            try await makeSidecar().stopTurn(sessionID: Self.sessionID)
        }
        #expect(ApprovalURLProtocol.requests.count == 1)
    }
}
