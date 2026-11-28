import Foundation
import Testing

@testable import HermesAPI

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A scripted reply for `SidecarModelsURLProtocol`.
struct SidecarModelsReply: Sendable {
    var status = 200
    var body = Data()
    var contentType = "application/json"
}

/// Intercepts requests for the sidecar models suite only.
final class SidecarModelsURLProtocol: URLProtocol {
    nonisolated(unsafe) static var responder: (@Sendable (URLRequest) -> SidecarModelsReply)?
    nonisolated(unsafe) static var requests: [URLRequest] = []

    static func reset() {
        responder = nil
        requests = []
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requests.append(request)
        let reply = Self.responder?(request) ?? SidecarModelsReply(status: 500)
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
}

@Suite("SidecarClient models", .serialized)
struct SidecarModelsTests {
    private let sidecar: SidecarClient

    init() {
        SidecarModelsURLProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SidecarModelsURLProtocol.self]
        let session = URLSession(configuration: configuration)
        sidecar = SidecarClient(
            configuration: HermesClientConfiguration(
                baseURL: URL(string: "http://127.0.0.1:8080")!,
                apiKey: "secret-key"
            ),
            session: session
        )
    }

    @Test("paths match sidecar model route definitions")
    func pathsMatchDefinitions() {
        #expect(SidecarPaths.models == "/models")
        #expect(SidecarPaths.modelOptions == "/models/options")
    }

    @Test("listModels makes GET /models and decodes model IDs")
    func listModelsRequest() async throws {
        SidecarModelsURLProtocol.responder = { _ in
            SidecarModelsReply(
                status: 200,
                body: Data(#"{"object":"list","data":[{"id":"hermes-agent","object":"model"}]}"#.utf8)
            )
        }
        let result = try await sidecar.listModels()
        switch result {
        case let .models(ids):
            #expect(ids == ["hermes-agent"])
        case .fallback:
            Issue.record("Expected .models, got .fallback")
        }

        let request = try #require(SidecarModelsURLProtocol.requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.path == "/models")
    }

    @Test("listModelOptions makes GET /models/options?include_unconfigured=false")
    func listModelOptionsRequest() async throws {
        SidecarModelsURLProtocol.responder = { _ in
            SidecarModelsReply(
                status: 200,
                body: Data(#"{"providers":[{"slug":"anthropic","name":"Anthropic","models":["claude-3-5"]}]}"#.utf8)
            )
        }
        let result = try await sidecar.listModelOptions()
        switch result {
        case let .options(options):
            #expect(options.providers.map(\.slug) == ["anthropic"])
        case .fallback:
            Issue.record("Expected .options, got .fallback")
        }

        let request = try #require(SidecarModelsURLProtocol.requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.url?.path == "/models/options")
        #expect(request.url?.query == "include_unconfigured=false")
    }

    @Test("listModels returns fallback on 502 or network error")
    func listModelsFallbackOnError() async throws {
        SidecarModelsURLProtocol.responder = { _ in
            SidecarModelsReply(status: 502, body: Data())
        }
        let result = try await sidecar.listModels()
        switch result {
        case .models:
            Issue.record("Expected .fallback")
        case .fallback:
            break
        }
    }
}
