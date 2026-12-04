import Foundation
import HermesAPI

/// The stream endpoints of the sidecar: it runs a turn in the background, so that a client can leave and attach
/// to it again. `SidecarClient` conforms; tests provide a fake.
public protocol TurnStreaming: Sendable {
    /// Whether a turn of the session runs.
    func activeStreamStatus(sessionID: String) async throws -> SidecarStreamStatus
    /// Sends one message and streams the reply events, as `SessionListing.streamSessionChat` does.
    func streamChat(
        sessionID: String, message: String, images: [ImageAttachment]
    ) async -> AsyncThrowingStream<SessionChatEvent, any Error>
    /// The events of the running turn: the ones buffered since it started, then the live ones until `done`.
    func attachStream(sessionID: String) async -> AsyncThrowingStream<SessionChatEvent, any Error>
    /// Answers the Approval the running turn waits on. Throws `ApprovalError`.
    func answerApproval(sessionID: String, requestID: String, choice: ApprovalChoice) async throws
    /// Stops the running turn of the session. Throws `StopTurnError`; `noActiveTurn` means nothing runs.
    func stopTurn(sessionID: String) async throws
}

extension TurnStreaming {
    /// A conformer that cannot stop a turn reads as a sidecar older than the route.
    public func stopTurn(sessionID: String) async throws {
        throw StopTurnError.sidecarTooOld
    }

    /// A conformer that cannot answer approvals reads as a sidecar older than the route.
    public func answerApproval(sessionID: String, requestID: String, choice: ApprovalChoice) async throws {
        throw ApprovalError.sidecarTooOld
    }
}

extension SidecarClient: TurnStreaming {}
