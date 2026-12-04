import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// What the sidecar reports at `GET /status`.
public struct SidecarStatus: Sendable, Equatable {
    /// Sidecar version, for example `0.1.0`.
    public let version: String
}

/// What the sidecar reports at `GET /sessions/{id}/stream/status`: whether a turn of the session runs.
public struct SidecarStreamStatus: Sendable, Equatable, Decodable {
    /// `true` while a turn runs: `attachStream(sessionID:)` then follows it.
    public let isActive: Bool
    /// The id of the message the running turn answers, or `nil`.
    public let messageID: String?
    /// When the running turn started, as the sidecar wrote it, or `nil`.
    public let startedAt: String?
    /// The Approval the running turn waits on, or `nil`: none pending, or a sidecar older than approvals.
    public let pendingApproval: Approval?

    public init(
        isActive: Bool, messageID: String? = nil, startedAt: String? = nil, pendingApproval: Approval? = nil
    ) {
        self.isActive = isActive
        self.messageID = messageID
        self.startedAt = startedAt
        self.pendingApproval = pendingApproval
    }

    enum CodingKeys: String, CodingKey {
        case isActive = "is_active"
        case messageID = "message_id"
        case startedAt = "started_at"
        case pendingApproval = "pending_approval"
    }

    /// `pending_approval` is optional and tolerant: one the app cannot read leaves the status without it
    /// rather than failing the whole check.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isActive = try container.decode(Bool.self, forKey: .isActive)
        messageID = try container.decodeIfPresent(String.self, forKey: .messageID)
        startedAt = try container.decodeIfPresent(String.self, forKey: .startedAt)
        pendingApproval = (try? container.decodeIfPresent(Approval.self, forKey: .pendingApproval)) ?? nil
    }
}

/// Client for the optional hermes-sidecar, which adds endpoints Hermes lacks. It takes the same API key as
/// the instance; `configuration.baseURL` is the sidecar base URL (prefix included, for example `…/sidecar`).
public struct SidecarClient: Sendable {
    private let client: HermesClient

    public init(configuration: HermesClientConfiguration, session: URLSession = .shared) {
        client = HermesClient(configuration: configuration, session: session)
    }

    public var configuration: HermesClientConfiguration { client.configuration }

    /// Checks the key and that the sidecar reaches Hermes, from `GET {sidecar}/status`.
    ///
    /// Succeeds only for a 2xx response that was not redirected, whose body reports `sidecar.status` `ok`.
    /// A `502` means the sidecar answered but cannot reach Hermes. Throws `HermesAPIError`; cancellation
    /// throws `CancellationError`.
    public func status() async throws -> SidecarStatus {
        do {
            let request = client.makeRequest(method: "GET", path: SidecarPaths.status, accept: "application/json")
            let (data, response) = try await client.sessionForSidecar.data(for: request)
            try HermesClient.validate(response, requestURL: request.url)
            let body = try JSONDecoder().decode(StatusBody.self, from: data)
            guard body.sidecar.status == "ok" else {
                throw HermesAPIError.invalidResponse
            }
            return SidecarStatus(version: body.sidecar.version ?? "")
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw HermesAPIError.from(error)
        }
    }

    /// The image a client attached to a message, from `GET {sidecar}/media/{sha256}`.
    ///
    /// `sha256` is the folder name in the message's `[Image attached at: …]` path; the sidecar checks that the
    /// bytes still hash to it. Returns `nil` when the image is gone (`404`), when the sidecar has no media
    /// folder configured (`503`) or for a digest it refuses (`400`). Other failures throw `HermesAPIError`;
    /// cancellation throws `CancellationError`.
    public func media(sha256: String) async throws -> ImageAttachment? {
        let digest = sha256.lowercased()
        guard digest.count == 64, digest.allSatisfy(\.isHexDigit) else { return nil }
        do {
            let request = client.makeRequest(method: "GET", path: SidecarPaths.media(sha256: digest), accept: "image/*")
            let (data, response) = try await client.sessionForSidecar.data(for: request)
            guard let http = response as? HTTPURLResponse, http.url == request.url else {
                throw HermesAPIError.invalidResponse
            }
            if [400, 404, 503].contains(http.statusCode) {
                return nil
            }
            try HermesClient.validate(response, requestURL: request.url)
            let mimeType = http.value(forHTTPHeaderField: "Content-Type")?
                .split(separator: ";").first?.trimmingCharacters(in: .whitespaces) ?? ""
            guard let image = ImageAttachment(mimeType: mimeType, data: data) else {
                throw HermesAPIError.invalidResponse
            }
            return image
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw HermesAPIError.from(error)
        }
    }

    // MARK: Streams

    /// Whether a turn of the session runs on the sidecar, from `GET {sidecar}/sessions/{id}/stream/status`.
    ///
    /// Throws `HermesAPIError`; cancellation throws `CancellationError`.
    public func activeStreamStatus(sessionID: String) async throws -> SidecarStreamStatus {
        do {
            try HermesClient.checkPathSegment(sessionID)
            let request = client.makeRequest(
                method: "GET", path: SidecarPaths.sessionStreamStatus(sessionID), accept: "application/json"
            )
            let (data, response) = try await client.sessionForSidecar.data(for: request)
            try HermesClient.validate(response, requestURL: request.url)
            let status = try JSONDecoder().decode(SidecarStreamStatus.self, from: data)
            StreamDiagnostics.log("stream/status \(sessionID): is_active=\(status.isActive)")
            return status
        } catch is CancellationError {
            StreamDiagnostics.log("stream/status \(sessionID): cancelled")
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            StreamDiagnostics.log("stream/status \(sessionID): URLError cancelled")
            throw CancellationError()
        } catch {
            StreamDiagnostics.log("stream/status \(sessionID): failed: \(StreamDiagnostics.describe(error))")
            throw HermesAPIError.from(error)
        }
    }

    /// Sends one message to a session through the sidecar and streams the reply events, in order, as
    /// `HermesClient.streamSessionChat(sessionID:message:images:)` does.
    ///
    /// `POST {sidecar}/sessions/{id}/chat/stream`, with the body Hermes takes. The sidecar runs the turn in the
    /// background: cancelling the consuming task, or leaving the loop, only stops listening, and
    /// `attachStream(sessionID:)` picks the turn up again. A connection dropped once the sidecar answered
    /// (the app suspended in the background, for one) finishes the stream with `ChatStreamError.interrupted`.
    /// The request is never retried automatically.
    public func streamChat(
        sessionID: String, message: String, images: [ImageAttachment] = []
    ) -> AsyncThrowingStream<SessionChatEvent, any Error> {
        let client = client
        return client.streamEvents {
            try HermesClient.checkPathSegment(sessionID)
            var request = client.makeRequest(
                method: "POST", path: SidecarPaths.sessionChatStream(sessionID), accept: "text/event-stream"
            )
            request.httpBody = try JSONEncoder().encode(
                SessionChatRequest(message: MessageContent(text: message, images: images))
            )
            return request
        }
    }

    /// Attaches to the turn running in a session, from `GET {sidecar}/sessions/{id}/stream`: the events the
    /// sidecar buffered since the turn started, then the live ones, until `done`.
    ///
    /// Cancelling the consuming task, or leaving the loop, stops listening; the turn goes on. When no turn runs
    /// (it ended meanwhile), the sidecar answers `404 stream_not_active`: the stream then finishes with
    /// `ChatStreamError.notActive`. A connection dropped once the replay started finishes it with
    /// `ChatStreamError.interrupted`. The events carry no id: attaching again replays the turn from its start.
    public func attachStream(sessionID: String) -> AsyncThrowingStream<SessionChatEvent, any Error> {
        let client = client
        return client.streamEvents(recognizesStreamNotActive: true) {
            try HermesClient.checkPathSegment(sessionID)
            return client.makeRequest(
                method: "GET", path: SidecarPaths.sessionStream(sessionID), accept: "text/event-stream"
            )
        }
    }

    // MARK: Approvals

    /// Answers the Approval a turn waits on, from `POST {sidecar}/sessions/{id}/approval` with
    /// `{"request_id", "choice"}`. The sidecar finds the run and forwards the choice to Hermes without
    /// checking it. Succeeds also when Hermes says the request was already resolved (`200`).
    ///
    /// Throws `ApprovalError`: `alreadyResolved` (`409`), `notActive` (`404`), `hermesUnavailable`,
    /// `sidecarTooOld` (a `404` without a code). Cancellation throws `CancellationError`. The request is never
    /// retried automatically.
    public func answerApproval(sessionID: String, requestID: String, choice: ApprovalChoice) async throws {
        do {
            try HermesClient.checkPathSegment(sessionID)
            var request = client.makeRequest(
                method: "POST", path: SidecarPaths.sessionApproval(sessionID), accept: "application/json"
            )
            request.httpBody = try JSONEncoder().encode(ApprovalAnswerBody(requestID: requestID, choice: choice))
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let (data, response) = try await client.sessionForSidecar.data(for: request)
            guard let http = response as? HTTPURLResponse, http.url == request.url else {
                throw ApprovalError.api(.invalidResponse)
            }
            guard (200..<300).contains(http.statusCode) else {
                throw ApprovalError.from(status: http.statusCode, body: data)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw ApprovalError.from(error)
        }
    }

    private struct ApprovalAnswerBody: Encodable {
        let requestID: String
        let choice: ApprovalChoice

        enum CodingKeys: String, CodingKey {
            case requestID = "request_id"
            case choice
        }
    }

    /// Stops the running turn of a session, from `POST {sidecar}/sessions/{id}/stop` (no body, `200`
    /// `{"status": "stopping"}`). The turn ends shortly after; a pending Approval of it then resolves as
    /// `interrupted`. Succeeds as soon as the sidecar accepted the stop, not when the turn has ended.
    ///
    /// Throws `StopTurnError`: `noActiveTurn` (`404 stream_not_active`: nothing to stop), `runNotFound`,
    /// `hermesUnavailable`, `sidecarTooOld`. Cancellation throws `CancellationError`. The request is never
    /// retried automatically.
    public func stopTurn(sessionID: String) async throws {
        do {
            try HermesClient.checkPathSegment(sessionID)
            let request = client.makeRequest(
                method: "POST", path: SidecarPaths.sessionStop(sessionID), accept: "application/json"
            )
            let (data, response) = try await client.sessionForSidecar.data(for: request)
            guard let http = response as? HTTPURLResponse, http.url == request.url else {
                throw StopTurnError.api(.invalidResponse)
            }
            guard (200..<300).contains(http.statusCode) else {
                throw StopTurnError.from(status: http.statusCode, body: data)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw StopTurnError.from(error)
        }
    }

    // MARK: Projects

    /// Every project, sorted by name ignoring case, from `GET {sidecar}/projects`.
    ///
    /// Throws `ProjectError`; cancellation throws `CancellationError`.
    public func listProjects() async throws -> [Project] {
        let data = try await projectRequest(method: "GET", path: SidecarPaths.projects)
        return try decode([Project].self, from: data)
    }

    /// Creates a project, from `POST {sidecar}/projects`, and returns it. The sidecar trims the name; a name
    /// another project has (ignoring case) throws `ProjectError.nameTaken`, a blank or too long one
    /// `ProjectError.invalidName`. The request is never retried automatically.
    public func createProject(name: String) async throws -> Project {
        let body = try JSONEncoder().encode(ProjectNameBody(name: name))
        let data = try await projectRequest(method: "POST", path: SidecarPaths.projects, body: body)
        return try decode(Project.self, from: data)
    }

    /// Renames a project, from `PATCH {sidecar}/projects/{id}`, and returns it. Fails as `createProject(name:)`
    /// does, and with `ProjectError.projectNotFound` for a project that is gone.
    public func renameProject(projectID: String, name: String) async throws -> Project {
        try Self.checkProjectID(projectID)
        let body = try JSONEncoder().encode(ProjectNameBody(name: name))
        let data = try await projectRequest(method: "PATCH", path: SidecarPaths.project(projectID), body: body)
        return try decode(Project.self, from: data)
    }

    /// Deletes a project, from `DELETE {sidecar}/projects/{id}`. Its conversations stay on Hermes, in no project.
    public func deleteProject(projectID: String) async throws {
        try Self.checkProjectID(projectID)
        _ = try await projectRequest(method: "DELETE", path: SidecarPaths.project(projectID))
    }

    /// Puts a conversation in a project, from `PUT {sidecar}/projects/{id}/conversations/{conversation_id}`.
    /// A conversation in another project moves to this one. The sidecar does not check that it exists on Hermes.
    public func attachConversation(conversationID: String, projectID: String) async throws {
        try Self.checkProjectID(projectID)
        try Self.checkConversationID(conversationID)
        _ = try await projectRequest(
            method: "PUT", path: SidecarPaths.projectConversation(projectID: projectID, conversationID: conversationID)
        )
    }

    /// Takes a conversation out of a project, from `DELETE {sidecar}/projects/{id}/conversations/{conversation_id}`.
    /// Succeeds also when it was not in this project.
    public func detachConversation(conversationID: String, projectID: String) async throws {
        try Self.checkProjectID(projectID)
        try Self.checkConversationID(conversationID)
        _ = try await projectRequest(
            method: "DELETE",
            path: SidecarPaths.projectConversation(projectID: projectID, conversationID: conversationID)
        )
    }

    /// Attaches a repository to a project, from `POST {sidecar}/projects/{id}/repositories`, and returns it.
    /// Throws `ProjectError`.
    public func attachRepository(url: String, projectID: String) async throws -> ProjectRepository {
        try Self.checkProjectID(projectID)
        let body = try JSONEncoder().encode(RepositoryURLBody(url: url))
        let data = try await projectRequest(method: "POST", path: SidecarPaths.projectRepositories(projectID: projectID), body: body)
        return try decode(ProjectRepository.self, from: data)
    }

    /// Detaches a repository from a project, from `DELETE {sidecar}/projects/{id}/repositories/{repository_id}`.
    /// Throws `ProjectError`.
    public func detachRepository(repositoryID: String, projectID: String) async throws {
        try Self.checkProjectID(projectID)
        try Self.checkRepositoryID(repositoryID)
        _ = try await projectRequest(method: "DELETE", path: SidecarPaths.projectRepository(projectID: projectID, repositoryID: repositoryID))
    }

    // MARK: Scheduled tasks

    /// The recurring Scheduled Tasks, each with its Runs, from `GET {sidecar}/scheduled-tasks`.
    ///
    /// Throws `ScheduledTaskError`: `pushNotConfigured` when the sidecar has no push configuration,
    /// `sidecarTooOld` when it does not know the route. Cancellation throws `CancellationError`.
    public func listScheduledTasks() async throws -> [RecurringTask] {
        let data = try await scheduledTaskRequest(method: "GET", path: SidecarPaths.scheduledTasks)
        return try decodeTask([RecurringTask].self, from: data)
    }

    /// Changes the name, the prompt or the schedule of a task (those given), from
    /// `PATCH {sidecar}/scheduled-tasks/{id}`, and returns it. `schedule` is a string in the instance's
    /// grammar (`0 9 * * 1-5`, `every 2h`). A value the instance refuses throws `ScheduledTaskError.rejected`
    /// with its message.
    public func modifyScheduledTask(
        taskID: String, name: String? = nil, prompt: String? = nil, schedule: String? = nil
    ) async throws -> RecurringTask {
        try Self.checkTaskID(taskID)
        let body = try JSONEncoder().encode(TaskChangeBody(name: name, prompt: prompt, schedule: schedule))
        let data = try await scheduledTaskRequest(
            method: "PATCH", path: SidecarPaths.scheduledTask(taskID), body: body
        )
        return try decodeTask(RecurringTask.self, from: data)
    }

    /// Pauses a task, from `POST {sidecar}/scheduled-tasks/{id}/pause`, and returns it. Never retried.
    public func pauseScheduledTask(taskID: String) async throws -> RecurringTask {
        try Self.checkTaskID(taskID)
        let data = try await scheduledTaskRequest(method: "POST", path: SidecarPaths.scheduledTaskPause(taskID))
        return try decodeTask(RecurringTask.self, from: data)
    }

    /// Resumes a paused task, from `POST {sidecar}/scheduled-tasks/{id}/resume`, and returns it. Never retried.
    public func resumeScheduledTask(taskID: String) async throws -> RecurringTask {
        try Self.checkTaskID(taskID)
        let data = try await scheduledTaskRequest(method: "POST", path: SidecarPaths.scheduledTaskResume(taskID))
        return try decodeTask(RecurringTask.self, from: data)
    }

    /// Deletes a task and its Runs, from `DELETE {sidecar}/scheduled-tasks/{id}`. This cannot be undone.
    public func deleteScheduledTask(taskID: String) async throws -> ScheduledTaskDeletion {
        try Self.checkTaskID(taskID)
        let data = try await scheduledTaskRequest(method: "DELETE", path: SidecarPaths.scheduledTask(taskID))
        return try decodeTask(ScheduledTaskDeletion.self, from: data)
    }

    /// Sends a scheduled task request and returns the body of a 2xx response that was not redirected. Error
    /// bodies map to `ScheduledTaskError`; cancellation throws `CancellationError`.
    private func scheduledTaskRequest(method: String, path: String, body: Data? = nil) async throws -> Data {
        do {
            var request = client.makeRequest(method: method, path: path, accept: "application/json")
            if let body {
                request.httpBody = body
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let (data, response) = try await client.sessionForSidecar.data(for: request)
            guard let http = response as? HTTPURLResponse, http.url == request.url else {
                throw ScheduledTaskError.api(.invalidResponse)
            }
            guard (200..<300).contains(http.statusCode) else {
                throw ScheduledTaskError.from(status: http.statusCode, body: data)
            }
            return data
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw ScheduledTaskError.from(error)
        }
    }

    private func decodeTask<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw ScheduledTaskError.api(.invalidResponse)
        }
    }

    /// A task id goes into the path: it must be a single, non-empty segment. Anything else cannot name one.
    private static func checkTaskID(_ taskID: String) throws {
        guard !taskID.isEmpty, !taskID.contains("/") else {
            throw ScheduledTaskError.taskNotFound
        }
    }

    /// Only the fields to change are sent.
    private struct TaskChangeBody: Encodable {
        let name: String?
        let prompt: String?
        let schedule: String?
    }

    // MARK: Devices

    /// Registers this device for push notifications, or updates its platform and environment, from
    /// `PUT {sidecar}/devices/{token}` with `{"platform", "environment"}`. `token` is the APNs device token in
    /// hex. Throws `DeviceError` (`pushNotConfigured` when the sidecar has no APNs configuration); cancellation
    /// throws `CancellationError`.
    public func registerDevice(token: String, platform: DevicePlatform, environment: PushEnvironment) async throws {
        try Self.checkDeviceToken(token)
        let body = try JSONEncoder().encode(DeviceRegistrationBody(platform: platform, environment: environment))
        try await deviceRequest(method: "PUT", path: SidecarPaths.device(token: token), body: body)
    }

    /// Unregisters this device, from `DELETE {sidecar}/devices/{token}`. Succeeds also for a token the sidecar
    /// does not know. Throws `DeviceError`; cancellation throws `CancellationError`.
    public func unregisterDevice(token: String) async throws {
        try Self.checkDeviceToken(token)
        try await deviceRequest(method: "DELETE", path: SidecarPaths.device(token: token))
    }

    /// Sends a device request; any 2xx that was not redirected succeeds. Error bodies map to `DeviceError`.
    private func deviceRequest(method: String, path: String, body: Data? = nil) async throws {
        do {
            var request = client.makeRequest(method: method, path: path, accept: "application/json")
            if let body {
                request.httpBody = body
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let (data, response) = try await client.sessionForSidecar.data(for: request)
            guard let http = response as? HTTPURLResponse, http.url == request.url else {
                throw DeviceError.api(.invalidResponse)
            }
            guard (200..<300).contains(http.statusCode) else {
                throw DeviceError.from(status: http.statusCode, body: data)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw DeviceError.from(error)
        }
    }

    /// A device token goes into the path: only ASCII hex digits can name one (`isHexDigit` alone also takes
    /// the fullwidth forms).
    private static func checkDeviceToken(_ token: String) throws {
        guard !token.isEmpty, token.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw DeviceError.invalidDeviceToken
        }
    }

    private struct DeviceRegistrationBody: Encodable {
        let platform: DevicePlatform
        let environment: PushEnvironment
    }

    // MARK: - Sessions

    /// Fetches one page of sessions through the sidecar, `GET {sidecar}/sessions?limit&offset`.
    public func listSessions(limit: Int = 50, offset: Int = 0) async throws -> SessionPage {
        do {
            let query = [
                URLQueryItem(name: "limit", value: String(min(max(limit, 1), 200))),
                URLQueryItem(name: "offset", value: String(max(offset, 0))),
            ]
            let request = client.makeRequest(
                method: "GET", path: SidecarPaths.sessions, accept: "application/json", query: query
            )
            let (data, response) = try await client.sessionForSidecar.data(for: request)
            try HermesClient.validate(response, requestURL: request.url)
            let body = try JSONDecoder().decode(SessionListBody.self, from: data)
            return SessionPage(sessions: body.data, hasMore: body.hasMore)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw HermesAPIError.from(error)
        }
    }

    /// Creates an empty session through the sidecar, from `POST {sidecar}/sessions`.
    public func createSession() async throws -> RemoteSession {
        try await sidecarSessionRequest(method: "POST", path: SidecarPaths.sessions, body: Data("{}".utf8))
    }

    /// Fetches one session through the sidecar, from `GET {sidecar}/sessions/{id}`.
    public func getSession(sessionID: String) async throws -> RemoteSession {
        do {
            try HermesClient.checkPathSegment(sessionID)
            let request = client.makeRequest(
                method: "GET", path: SidecarPaths.session(sessionID), accept: "application/json"
            )
            let (data, response) = try await client.sessionForSidecar.data(for: request)
            try HermesClient.validate(response, requestURL: request.url)
            if let body = try? JSONDecoder().decode(SessionBody.self, from: data) {
                return body.session
            }
            return try JSONDecoder().decode(RemoteSession.self, from: data)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw HermesAPIError.from(error)
        }
    }

    /// Renames a session through the sidecar, from `PATCH {sidecar}/sessions/{id}`.
    public func renameSession(sessionID: String, title: String) async throws -> RemoteSession {
        try HermesClient.checkPathSegment(sessionID)
        return try await sidecarSessionRequest(
            method: "PATCH",
            path: SidecarPaths.session(sessionID),
            body: JSONEncoder().encode(SessionRenameRequest(title: title))
        )
    }

    /// Deletes a session and takes it out of its project through the sidecar, from `DELETE {sidecar}/sessions/{id}`.
    public func deleteSession(sessionID: String) async throws {
        do {
            try HermesClient.checkPathSegment(sessionID)
            let request = client.makeRequest(
                method: "DELETE", path: SidecarPaths.session(sessionID), accept: "application/json"
            )
            let (_, response) = try await client.sessionForSidecar.data(for: request)
            try HermesClient.validate(response, requestURL: request.url)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw HermesAPIError.from(error)
        }
    }

    /// Forks a session through the sidecar, from `POST {sidecar}/sessions/{id}/fork`.
    public func forkSession(sessionID: String) async throws -> RemoteSession {
        do {
            try HermesClient.checkPathSegment(sessionID)
            var request = client.makeRequest(
                method: "POST", path: SidecarPaths.sessionFork(sessionID), accept: "application/json"
            )
            request.httpBody = Data("{}".utf8)
            let (data, response) = try await client.sessionForSidecar.data(for: request)
            try HermesClient.validate(response, requestURL: request.url)
            return try JSONDecoder().decode(SessionBody.self, from: data).session
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw HermesAPIError.from(error)
        }
    }

    private func sidecarSessionRequest(method: String, path: String, body: Data) async throws -> RemoteSession {
        do {
            var request = client.makeRequest(method: method, path: path, accept: "application/json")
            request.httpBody = body
            let (data, response) = try await client.sessionForSidecar.data(for: request)
            try HermesClient.validate(response, requestURL: request.url)
            return try JSONDecoder().decode(SessionBody.self, from: data).session
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw HermesAPIError.from(error)
        }
    }

    /// Sends a project request and returns the body of a 2xx response that was not redirected. Error bodies
    /// map to `ProjectError`; cancellation throws `CancellationError`.
    private func projectRequest(method: String, path: String, body: Data? = nil) async throws -> Data {
        do {
            var request = client.makeRequest(method: method, path: path, accept: "application/json")
            request.httpBody = body
            let (data, response) = try await client.sessionForSidecar.data(for: request)
            guard let http = response as? HTTPURLResponse, http.url == request.url else {
                throw ProjectError.api(.invalidResponse)
            }
            guard (200..<300).contains(http.statusCode) else {
                throw ProjectError.from(status: http.statusCode, body: data)
            }
            return data
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw ProjectError.from(error)
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw ProjectError.api(.invalidResponse)
        }
    }

    /// A project id goes into the path: it must be a single, non-empty segment. Anything else cannot name one.
    private static func checkProjectID(_ projectID: String) throws {
        guard !projectID.isEmpty, !projectID.contains("/") else {
            throw ProjectError.projectNotFound
        }
    }

    /// A conversation id goes into the path: it must be a single, non-empty segment.
    private static func checkConversationID(_ conversationID: String) throws {
        guard !conversationID.isEmpty, !conversationID.contains("/") else {
            throw ProjectError.invalidConversationID
        }
    }

    /// A repository id goes into the path: it must be a single, non-empty segment.
    private static func checkRepositoryID(_ repositoryID: String) throws {
        guard !repositoryID.isEmpty, !repositoryID.contains("/") else {
            throw ProjectError.repositoryNotFound
        }
    }

    private struct ProjectNameBody: Encodable {
        let name: String
    }

    private struct RepositoryURLBody: Encodable {
        let url: String
    }

    private struct StatusBody: Decodable {
        struct Sidecar: Decodable {
            let status: String
            let version: String?
        }

        let sidecar: Sidecar
    }
}

/// Paths of the hermes-sidecar API, relative to the sidecar base URL (the proxy strips its prefix).
public enum SidecarPaths {
    /// Checks the key and that Hermes is reachable: `200` with `{"sidecar": {"status": "ok", ...}}`,
    /// `401` for a rejected key, `502` when Hermes is down.
    public static let status = "/status"

    /// An image attached to a message, by the SHA-256 of its bytes (lowercase hex): `200` with the image,
    /// `404` when it is gone, `503` when the sidecar has no media folder.
    public static func media(sha256: String) -> String {
        "/media/\(sha256)"
    }

    /// Every session, `GET /sessions?limit&offset` (paginated list) or `POST /sessions` (create, with an empty object).
    public static let sessions = "/sessions"

    /// One session, `GET`, `PATCH` `{"title"}` or `DELETE /sessions/{id}`.
    public static func session(_ sessionID: String) -> String {
        "\(sessions)/\(sessionID)"
    }

    /// Fork of one session, `POST /sessions/{id}/fork`.
    public static func sessionFork(_ sessionID: String) -> String {
        "\(sessions)/\(sessionID)/fork"
    }

    /// Sends a message to a session, `POST` with the body of Hermes's chat stream: the sidecar runs the turn
    /// in the background and streams its events as SSE, the same events Hermes sends.
    public static func sessionChatStream(_ sessionID: String) -> String {
        "/sessions/\(sessionID)/chat/stream"
    }

    /// The turn running in a session, `GET`: an SSE stream replaying the buffered events of the turn, then
    /// the live ones until `done`.
    public static func sessionStream(_ sessionID: String) -> String {
        "/sessions/\(sessionID)/stream"
    }

    /// Whether a turn runs in a session, `GET`:
    /// `{"is_active": bool, "message_id": string | null, "started_at": string | null, "pending_approval":
    /// {"request_id", "command", "description", "choices"} | null}` (`pending_approval` is absent from a sidecar
    /// older than approvals).
    public static func sessionStreamStatus(_ sessionID: String) -> String {
        "\(sessionStream(sessionID))/status"
    }

    /// The answer to the Approval a turn waits on, `POST` `{"request_id", "choice"}` (`once`, `session`,
    /// `always` or `deny`): `200` also when Hermes had it resolved already. Errors are
    /// `{"error": {"code", "message"}}`: `404 stream_not_active`, `404 run_not_found`, `409 approval_not_pending`,
    /// `409 stale_generation`, `hermes_unavailable`; a sidecar older than the route answers `404` without a code.
    public static func sessionApproval(_ sessionID: String) -> String {
        "/sessions/\(sessionID)/approval"
    }

    /// Stops the running turn of a session: `POST`, no body. `200` `{"status": "stopping"}`. Errors are
    /// `{"error": {"code", "message"}}`: `404 stream_not_active` (no active turn), `404 run_not_found`,
    /// `hermes_unavailable`; a sidecar older than the route answers `404` without a code.
    public static func sessionStop(_ sessionID: String) -> String {
        "/sessions/\(sessionID)/stop"
    }

    /// One device registered for push notifications, by its APNs token in hex: `PUT`
    /// `{"platform": "ios" | "macos", "environment": "sandbox" | "production"}` registers or updates it, `DELETE`
    /// unregisters it (also for an unknown token). Both answer `204`, `503 push_not_configured` when the sidecar
    /// has no APNs configuration, or `422 invalid_device_token`; `PUT` also `422 invalid_body`.
    public static func device(token: String) -> String {
        "/devices/\(token)"
    }

    /// The recurring Scheduled Tasks, each with its Runs: `GET`. `503 push_not_configured` when the sidecar has
    /// no push configuration; a sidecar older than the route answers `404` without an error code.
    public static let scheduledTasks = "/scheduled-tasks"

    /// One recurring task: `PATCH` `{"name", "prompt", "schedule"}` (any subset; the task as it is now) or
    /// `DELETE` (`{"runs_deleted", "runs_not_deleted"}`). Errors: `404 scheduled_task_not_found`,
    /// `422 scheduled_task_rejected` with the instance's message.
    public static func scheduledTask(_ taskID: String) -> String {
        "\(scheduledTasks)/\(taskID)"
    }

    /// `POST` pauses the task and answers with it.
    public static func scheduledTaskPause(_ taskID: String) -> String {
        "\(scheduledTask(taskID))/pause"
    }

    /// `POST` resumes the task and answers with it.
    public static func scheduledTaskResume(_ taskID: String) -> String {
        "\(scheduledTask(taskID))/resume"
    }

    /// Every project, `GET` (sorted by name ignoring case) or `POST` `{"name"}` (`201` with the new project).
    public static let projects = "/projects"

    /// One project, `GET`, `PATCH` `{"name"}` (the renamed project) or `DELETE` (`204`). Errors are
    /// `{"error": {"code", "message"}}`: `404 project_not_found`, `409 project_name_taken`, `422 invalid_name`.
    public static func project(_ projectID: String) -> String {
        "\(projects)/\(projectID)"
    }

    /// One conversation of a project: `PUT` puts it in (moving it out of another project), `DELETE` takes it
    /// out. Both answer `204`, or `422 invalid_conversation_id`.
    public static func projectConversation(projectID: String, conversationID: String) -> String {
        "\(project(projectID))/conversations/\(conversationID)"
    }

    /// Repositories list of a project: `POST` attaches a new one from `{"url": "..."}`.
    public static func projectRepositories(projectID: String) -> String {
        "\(project(projectID))/repositories"
    }

    /// One repository of a project: `DELETE` detaches it.
    public static func projectRepository(projectID: String, repositoryID: String) -> String {
        "\(project(projectID))/repositories/\(repositoryID)"
    }
}
