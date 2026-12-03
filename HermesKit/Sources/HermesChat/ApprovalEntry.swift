import Foundation
import HermesAPI

/// Where an Approval stands in a transcript.
public enum ApprovalState: Equatable, Sendable {
    /// Waiting for the user's answer.
    case pending
    /// The user's answer is being sent, or was taken and `approval.resolved` has not come yet.
    case sending(ApprovalChoice)
    /// The answer could not be sent. The choices stay, so that the user can try again.
    case failed
    /// Over: allowed, denied, expired, or answered elsewhere.
    case resolved(ApprovalResolution)
}

/// One Approval in a transcript: the request and where it stands. A transcript holds one per `request_id`,
/// on the reply whose tool is blocked, shown after that reply's activity.
public struct ApprovalEntry: Identifiable, Equatable, Sendable {
    public let approval: Approval
    public internal(set) var state: ApprovalState

    public init(approval: Approval, state: ApprovalState = .pending) {
        self.approval = approval
        self.state = state
    }

    public var id: String { approval.requestID }

    /// `true` once the Approval is over: nothing can be answered any more.
    public var isResolved: Bool {
        if case .resolved = state { true } else { false }
    }

    /// `true` when the user can answer: still pending, or the last answer failed.
    public var canAnswer: Bool {
        switch state {
        case .pending, .failed: true
        case .sending, .resolved: false
        }
    }

    /// What the answer `choice` turns into once it went through: a deny is denied, any other choice allowed.
    static func resolution(of choice: ApprovalChoice) -> ApprovalResolution {
        choice == .deny ? .denied : .allowed(choice)
    }
}
