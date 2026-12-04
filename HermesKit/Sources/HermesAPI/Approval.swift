import Foundation

/// What the user can answer to an Approval: the strings Hermes accepts at its approval route, which the
/// sidecar forwards without checking them.
public enum ApprovalChoice: String, Sendable, Equatable, Codable, CaseIterable {
    /// Allow this command, this once.
    case once
    /// Allow it for the rest of the session (kept in memory by Hermes).
    case session
    /// Allow it permanently: Hermes writes it to its `command_allowlist`, and only editing `config.yaml` undoes it.
    case always
    /// Refuse the command.
    case deny
}

/// How an Approval ended, as the sidecar reports it in `approval.resolved`.
public enum ApprovalResolution: Sendable, Equatable {
    /// Allowed, with the choice when the sidecar knows it (`once`, `session` or `always`).
    case allowed(ApprovalChoice?)
    /// Denied.
    case denied
    /// Nobody answered in time (Hermes blocks the command after its timeout).
    case expired
    /// Resolved from another device or the dashboard, or in a way the sidecar could not read.
    case elsewhere
    /// The user sent a message while the Approval was pending: the turn was stopped (`interrupted`).
    case interrupted
}

/// A command the agent wants to run that Hermes holds until the user answers: Hermes's `approval.request`
/// event, or the `pending_approval` of `GET /sessions/{id}/stream/status`.
///
/// `command` is free text, redacted by Hermes: not always a shell command (a protected file write, an MCP
/// consent prompt or an editor diff arrive the same way). Decoding is tolerant: only `request_id` is
/// required, unknown choices are dropped, and an `edit` object is not read, only noticed.
public struct Approval: Sendable, Equatable, Decodable {
    /// Identifies the request: answering, and the `approval.resolved` event, name it. Replays carry the same one.
    public let requestID: String
    /// What the agent wants to run, as Hermes redacted it. Can be long.
    public let command: String
    /// Why Hermes holds it (for example "recursive delete"), when it says.
    public let description: String?
    /// The choices to offer, in the order Hermes lists them. A card shows exactly these.
    public let choices: [ApprovalChoice]
    /// The seconds Hermes waits for an answer, when it says. Not a countdown to show: the card turns expired
    /// when `approval.resolved` says so.
    public let timeoutSeconds: Double?
    /// `true` when the request carries an `edit` object (an editor diff). The card then falls back on `command`.
    public let hasEdit: Bool

    /// The choices offered when an event names none the app knows: every Approval can be allowed once or denied.
    public static let fallbackChoices: [ApprovalChoice] = [.once, .deny]

    public init(
        requestID: String, command: String, description: String? = nil,
        choices: [ApprovalChoice] = ApprovalChoice.allCases, timeoutSeconds: Double? = nil, hasEdit: Bool = false
    ) {
        self.requestID = requestID
        self.command = command
        self.description = description
        self.choices = choices
        self.timeoutSeconds = timeoutSeconds
        self.hasEdit = hasEdit
    }

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case command
        case description
        case choices
        case timeoutSeconds = "timeout_s"
        case edit
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let requestID = try container.decode(String.self, forKey: .requestID)
        guard !requestID.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .requestID, in: container, debugDescription: "empty request_id")
        }
        self.requestID = requestID
        command = (try? container.decodeIfPresent(String.self, forKey: .command)) ?? ""
        let description = (try? container.decodeIfPresent(String.self, forKey: .description)) ?? nil
        self.description = description?.isEmpty == false ? description : nil
        let names = (try? container.decodeIfPresent([String].self, forKey: .choices)) ?? nil
        var known: [ApprovalChoice] = []
        for choice in (names ?? []).compactMap(ApprovalChoice.init(rawValue:)) where !known.contains(choice) {
            known.append(choice)
        }
        choices = known.isEmpty ? Self.fallbackChoices : known
        timeoutSeconds = (try? container.decodeIfPresent(Double.self, forKey: .timeoutSeconds)) ?? nil
        hasEdit = ((try? container.decodeNil(forKey: .edit)) ?? true) == false
    }
}

/// The sidecar's `approval.resolved` event, before it becomes a `SessionChatEvent`.
struct ApprovalResolvedBody: Decodable {
    let requestID: String
    let resolution: String?
    let choice: String?

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case resolution
        case choice
    }

    /// An unknown or missing resolution reads as `elsewhere`: the request is over, the app just cannot say how.
    var parsed: ApprovalResolution {
        switch resolution {
        case "allowed": .allowed(choice.flatMap(ApprovalChoice.init(rawValue:)))
        case "denied": .denied
        case "expired": .expired
        case "interrupted": .interrupted
        default: .elsewhere
        }
    }
}

/// Why answering an Approval failed. The sidecar answers `{"error": {"code", "message"}}`; the codes the app
/// handles get their own case, every other failure is a `HermesAPIError`.
public enum ApprovalError: Error, Sendable, Equatable {
    /// `409 approval_not_pending` or `409 stale_generation`: someone answered first, or the request is gone.
    /// Not a failure for the user: the card reads "already resolved".
    case alreadyResolved
    /// `404 stream_not_active` or `404 run_not_found`: no turn runs in the session any more.
    case notActive
    /// `hermes_unavailable`: the sidecar cannot reach Hermes. Trying again later can work.
    case hermesUnavailable
    /// `404` or `405` without an error code: a sidecar older than the answer route.
    case sidecarTooOld
    /// Any other failure: network, key, server error, unexpected response.
    case api(HermesAPIError)

    /// Maps an error response of the sidecar: its code when the app knows it, else its status.
    static func from(status: Int, body: Data) -> ApprovalError {
        let code = SidecarErrorBody.code(in: body)
        switch (status, code) {
        case (409, "approval_not_pending"), (409, "stale_generation"):
            return .alreadyResolved
        case (404, "stream_not_active"), (404, "run_not_found"):
            return .notActive
        case (_, "hermes_unavailable"):
            return .hermesUnavailable
        case (404, nil), (405, nil):
            return .sidecarTooOld
        default:
            return .api(HermesAPIError.from(status: status) ?? .invalidResponse)
        }
    }

    /// Maps any error thrown by an answer: an `ApprovalError` stays as is, anything else becomes `.api`.
    public static func from(_ error: any Error) -> ApprovalError {
        if let error = error as? ApprovalError {
            return error
        }
        return .api(HermesAPIError.from(error))
    }
}

/// Why stopping a turn failed. Same error body as the other sidecar routes; the codes the app handles get their
/// own case, every other failure is a `HermesAPIError`.
public enum StopTurnError: Error, Sendable, Equatable {
    /// `404 stream_not_active`: no turn runs in the session. Nothing to stop, not a failure for the caller.
    case noActiveTurn
    /// `404 run_not_found`: the sidecar knows a turn, Hermes does not know its run.
    case runNotFound
    /// `hermes_unavailable`: the sidecar cannot reach Hermes.
    case hermesUnavailable
    /// `404` or `405` without an error code: a sidecar older than the stop route.
    case sidecarTooOld
    /// Any other failure: network, key, server error, unexpected response.
    case api(HermesAPIError)

    static func from(status: Int, body: Data) -> StopTurnError {
        let code = SidecarErrorBody.code(in: body)
        switch (status, code) {
        case (404, "stream_not_active"):
            return .noActiveTurn
        case (404, "run_not_found"):
            return .runNotFound
        case (_, "hermes_unavailable"):
            return .hermesUnavailable
        case (404, nil), (405, nil):
            return .sidecarTooOld
        default:
            return .api(HermesAPIError.from(status: status) ?? .invalidResponse)
        }
    }

    /// Maps any error thrown by a stop: a `StopTurnError` stays as is, anything else becomes `.api`.
    public static func from(_ error: any Error) -> StopTurnError {
        if let error = error as? StopTurnError {
            return error
        }
        return .api(HermesAPIError.from(error))
    }
}

extension StopTurnError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .noActiveTurn:
            "The agent has no running turn to stop."
        case .runNotFound:
            "Hermes no longer knows this turn."
        case .hermesUnavailable:
            "The sidecar cannot reach Hermes. Try again in a moment."
        case .sidecarTooOld:
            "Stopping a turn needs a newer sidecar. Update the sidecar of this instance."
        case .api(let error):
            error.errorDescription
        }
    }
}

extension ApprovalError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .alreadyResolved:
            "This approval was already resolved."
        case .notActive:
            "The agent is no longer waiting for this approval."
        case .hermesUnavailable:
            "The sidecar cannot reach Hermes. Try again in a moment."
        case .sidecarTooOld:
            "Answering approvals needs a newer sidecar. Update the sidecar of this instance."
        case .api(let error):
            error.errorDescription
        }
    }
}
