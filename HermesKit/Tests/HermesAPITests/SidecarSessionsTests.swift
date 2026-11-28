import Foundation
import Testing

@testable import HermesAPI

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A scripted reply for `SidecarSessionsURLProtocol`.
struct SidecarSessionsReply: Sendable {
    var status = 200
    var body = Data()
    var contentType = "application/json"
}

/// Intercepts the requests of the sidecar sessions suite only.
final class SidecarSessionsURLProtocol: URLProtocol {
    nonisolated(unsafe) static var responder: (@Sendable (URLRequest) -> SidecarSessionsReply)?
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
        let reply = Self.responder?(request) ?? SidecarSessionsReply(status: 500)
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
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

@Suite("SidecarClient sessions", .serialized)
struct SidecarSessionsTests {
    private let sidecar: SidecarClient

    init() {
        SidecarSessionsURLProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SidecarSessionsURLProtocol.self]
        let session = URLSession(configuration: configuration)
        sidecar = SidecarClient(
            configuration: HermesClientConfiguration(
                baseURL: URL(string: "http://127.0.0.1:8080")!,
                apiKey: "secret-key"
            ),
            session: session
        )
    }

    @Test("paths match sidecar session route definitions")
    func pathsMatchDefinitions() {
        #expect(SidecarPaths.sessions == "/sessions")
        #expect(SidecarPaths.session("s1") == "/sessions/s1")
        #expect(SidecarPaths.sessionFork("s1") == "/sessions/s1/fork")
    }

    @Test("session id with slash is rejected before network request")
    func rejectsSlashInSessionID() async {
        await #expect(throws: HermesAPIError.invalidResponse) {
            _ = try await sidecar.getSession(sessionID: "s/1")
        }
        await #expect(throws: HermesAPIError.invalidResponse) {
            _ = try await sidecar.renameSession(sessionID: "s/1", title: "New")
        }
        await #expect(throws: HermesAPIError.invalidResponse) {
            try await sidecar.deleteSession(sessionID: "s/1")
        }
        await #expect(throws: HermesAPIError.invalidResponse) {
            _ = try await sidecar.forkSession(sessionID: "s/1")
        }
        #expect(SidecarSessionsURLProtocol.requests.isEmpty)
    }

    @Test("listing is a GET to {sidecar}/sessions with limit and offset query")
    func listSessionsRequest() async throws {
        SidecarSessionsURLProtocol.responder = { request in
            SidecarSessionsReply(
                status: 200,
                body: Data(#"{"object":"list","data":[{"id":"s1","title":"Hello"}],"has_more":false}"#.utf8)
            )
        }
        let page = try await sidecar.listSessions(limit: 20, offset: 0)
        #expect(page.sessions.map(\.id) == ["s1"])
        let request = try #require(SidecarSessionsURLProtocol.requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.path == "/sessions")
        #expect(request.url?.query?.contains("limit=20") == true)
        #expect(request.url?.query?.contains("offset=0") == true)
    }

    @Test("creation is a POST to {sidecar}/sessions with model and provider")
    func createSessionRequest() async throws {
        SidecarSessionsURLProtocol.responder = { request in
            SidecarSessionsReply(
                status: 200,
                body: Data(#"{"object":"hermes.session","session":{"id":"new-session","title":null}}"#.utf8)
            )
        }
        let session = try await sidecar.createSession(model: "hermes-agent", provider: "anthropic")
        #expect(session.id == "new-session")
        let request = try #require(SidecarSessionsURLProtocol.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path == "/sessions")
        let body = try #require(SidecarSessionsURLProtocol.bodies.first)
        let bodyString = String(decoding: body, as: UTF8.self)
        #expect(bodyString.contains("hermes-agent"))
    }

    @Test("deletion is a DELETE to {sidecar}/sessions/{id}")
    func deleteSessionRequest() async throws {
        SidecarSessionsURLProtocol.responder = { _ in
            SidecarSessionsReply(status: 204, body: Data())
        }
        try await sidecar.deleteSession(sessionID: "del-id")
        let request = try #require(SidecarSessionsURLProtocol.requests.first)
        #expect(request.httpMethod == "DELETE")
        #expect(request.url?.path == "/sessions/del-id")
    }

    @Test("fork is a POST to {sidecar}/sessions/{id}/fork")
    func forkSessionRequest() async throws {
        SidecarSessionsURLProtocol.responder = { _ in
            SidecarSessionsReply(
                status: 200,
                body: Data(#"{"object":"hermes.session","session":{"id":"fork-id","title":"Fork"}}"#.utf8)
            )
        }
        let forked = try await sidecar.forkSession(sessionID: "orig-id")
        #expect(forked.id == "fork-id")
        let request = try #require(SidecarSessionsURLProtocol.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path == "/sessions/orig-id/fork")
    }
}
