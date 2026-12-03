import Foundation
import HermesAPI
import Testing

@testable import HermesChat

/// A sidecar whose attached turn is driven by the test: events are emitted when the test says, so that a
/// resolution can come before, after or during an answer. Records the answers it receives.
actor ApprovalFakeSidecar: TurnStreaming {
    struct Answer: Equatable, Sendable {
        let sessionID: String
        let requestID: String
        let choice: ApprovalChoice
    }

    private let status: SidecarStreamStatus
    private var results: [Result<Void, ApprovalError>]
    private var beforeAnswerReturns: (@Sendable () async -> Void)?
    private var continuation: AsyncThrowingStream<SessionChatEvent, any Error>.Continuation?
    private(set) var answers: [Answer] = []
    private(set) var attached = 0

    init(status: SidecarStreamStatus, results: [Result<Void, ApprovalError>] = []) {
        self.status = status
        self.results = results
    }

    func setBeforeAnswerReturns(_ hook: @escaping @Sendable () async -> Void) {
        beforeAnswerReturns = hook
    }

    func activeStreamStatus(sessionID: String) async throws -> SidecarStreamStatus {
        status
    }

    func streamChat(
        sessionID: String, message: String, images: [ImageAttachment]
    ) -> AsyncThrowingStream<SessionChatEvent, any Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func attachStream(sessionID: String) -> AsyncThrowingStream<SessionChatEvent, any Error> {
        attached += 1
        let (stream, continuation) = AsyncThrowingStream<SessionChatEvent, any Error>.makeStream()
        self.continuation = continuation
        return stream
    }

    func answerApproval(sessionID: String, requestID: String, choice: ApprovalChoice) async throws {
        answers.append(Answer(sessionID: sessionID, requestID: requestID, choice: choice))
        if let beforeAnswerReturns {
            await beforeAnswerReturns()
        }
        if !results.isEmpty {
            try results.removeFirst().get()
        }
    }

    func emit(_ events: SessionChatEvent...) {
        for event in events {
            continuation?.yield(event)
        }
    }

    func finish() {
        continuation?.finish()
        continuation = nil
    }
}

@MainActor
@Suite("RemoteTranscript approvals")
struct RemoteTranscriptApprovalTests {
    private static let running = SidecarStreamStatus(isActive: true, messageID: "msg_1")

    private static func approval(
        _ id: String, command: String = "rm -rf build", choices: [ApprovalChoice] = ApprovalChoice.allCases
    ) -> Approval {
        Approval(requestID: id, command: command, description: "recursive delete", choices: choices)
    }

    private func open(_ sidecar: ApprovalFakeSidecar) async -> RemoteTranscript {
        let transcript = RemoteTranscript(sessionID: "s1", title: nil, source: RunningTurnSource(), sidecar: sidecar)
        await transcript.load()
        await waitUntil { await sidecar.attached == 1 }
        return transcript
    }

    private func entries(_ transcript: RemoteTranscript) -> [ApprovalEntry] {
        transcript.lines.flatMap(\.approvals)
    }

    private func state(_ id: String, in transcript: RemoteTranscript) -> ApprovalState? {
        entries(transcript).first { $0.id == id }?.state
    }

    private func close(_ transcript: RemoteTranscript, _ sidecar: ApprovalFakeSidecar) async {
        await sidecar.finish()
        await waitUntilAttachEnds(transcript)
    }

    @Test("a request shows as a pending entry on the reply, after its steps; answering it, then the resolution, settles it")
    func requestThenResolution() async {
        let sidecar = ApprovalFakeSidecar(status: Self.running)
        let transcript = await open(sidecar)

        await sidecar.emit(
            .toolStarted(name: "terminal", preview: "rm -rf build", arguments: nil), .approvalRequested(Self.approval("a"))
        )
        await waitUntil { entries(transcript).count == 1 }

        #expect(state("a", in: transcript) == .pending)
        let reply = transcript.lines.last
        #expect(reply?.role == "assistant")
        #expect(reply?.steps.map(\.name) == ["terminal"])
        #expect(reply?.approvals.map(\.id) == ["a"])

        await transcript.answerApproval("a", choice: .once)
        #expect(await sidecar.answers == [.init(sessionID: "s1", requestID: "a", choice: .once)])
        #expect(state("a", in: transcript) == .sending(.once))

        await sidecar.emit(.approvalResolved(requestID: "a", resolution: .allowed(.once)))
        await waitUntil { state("a", in: transcript) == .resolved(.allowed(.once)) }
        await sidecar.emit(.toolFinished(name: "terminal", preview: "done", failed: false), .completed("Removed."))
        await close(transcript, sidecar)

        #expect(state("a", in: transcript) == .resolved(.allowed(.once)))
        #expect(transcript.lines.last?.text == "Removed.")
        #expect(!transcript.isSending)
    }

    @Test("a resolution without a choice takes the choice just sent")
    func resolutionTakesSentChoice() async {
        let sidecar = ApprovalFakeSidecar(status: Self.running)
        let transcript = await open(sidecar)
        await sidecar.emit(.approvalRequested(Self.approval("a")))
        await waitUntil { entries(transcript).count == 1 }

        await transcript.answerApproval("a", choice: .session)
        await sidecar.emit(.approvalResolved(requestID: "a", resolution: .allowed(nil)))
        await waitUntil { state("a", in: transcript) == .resolved(.allowed(.session)) }

        #expect(state("a", in: transcript) == .resolved(.allowed(.session)))
        await close(transcript, sidecar)
    }

    @Test("replaying the whole stream adds no entry and does not undo a resolution or an answer on its way")
    func replayIsIdempotent() async {
        let sidecar = ApprovalFakeSidecar(status: Self.running)
        let transcript = await open(sidecar)

        await sidecar.emit(
            .approvalRequested(Self.approval("a")), .approvalRequested(Self.approval("a")),
            .approvalRequested(Self.approval("b"))
        )
        await waitUntil { entries(transcript).count == 2 }
        await transcript.answerApproval("b", choice: .deny)

        // The stream is replayed from its start: request, resolution, request again.
        await sidecar.emit(
            .approvalRequested(Self.approval("a")), .approvalResolved(requestID: "a", resolution: .denied),
            .approvalRequested(Self.approval("a")), .approvalRequested(Self.approval("b")),
            .approvalResolved(requestID: "a", resolution: .denied)
        )
        await waitUntil { state("a", in: transcript) == .resolved(.denied) }
        await Task.yield()

        #expect(entries(transcript).map(\.id) == ["a", "b"])
        #expect(state("a", in: transcript) == .resolved(.denied))
        #expect(state("b", in: transcript) == .sending(.deny))
        await close(transcript, sidecar)
    }

    @Test("two approvals in one turn are answered separately: no approve-all")
    func twoApprovals() async {
        let sidecar = ApprovalFakeSidecar(status: Self.running)
        let transcript = await open(sidecar)
        await sidecar.emit(
            .approvalRequested(Self.approval("a")), .approvalRequested(Self.approval("b", command: "git push --force"))
        )
        await waitUntil { entries(transcript).count == 2 }

        await transcript.answerApproval("a", choice: .deny)

        #expect(await sidecar.answers.map(\.requestID) == ["a"])
        #expect(state("a", in: transcript) == .sending(.deny))
        #expect(state("b", in: transcript) == .pending)

        await transcript.answerApproval("b", choice: .once)
        await sidecar.emit(
            .approvalResolved(requestID: "a", resolution: .denied),
            .approvalResolved(requestID: "b", resolution: .allowed(.once))
        )
        await waitUntil { entries(transcript).allSatisfy(\.isResolved) }

        #expect(state("a", in: transcript) == .resolved(.denied))
        #expect(state("b", in: transcript) == .resolved(.allowed(.once)))
        #expect(await sidecar.answers.map(\.choice) == [.deny, .once])
        await close(transcript, sidecar)
    }

    @Test("a failed answer goes to failed with its choices kept; trying again sends it once more")
    func failureThenRetry() async {
        let sidecar = ApprovalFakeSidecar(status: Self.running, results: [.failure(.api(.network)), .success(())])
        let transcript = await open(sidecar)
        await sidecar.emit(.approvalRequested(Self.approval("a")))
        await waitUntil { entries(transcript).count == 1 }

        await transcript.answerApproval("a", choice: .once)

        #expect(state("a", in: transcript) == .failed)
        #expect(entries(transcript).first?.approval.choices == ApprovalChoice.allCases)
        #expect(entries(transcript).first?.canAnswer == true)

        await transcript.answerApproval("a", choice: .once)

        #expect(state("a", in: transcript) == .sending(.once))
        #expect(await sidecar.answers.count == 2)
        await close(transcript, sidecar)
    }

    @Test("an answer that comes back already resolved, or for a turn no longer waiting, shows elsewhere, not an error")
    func lateAnswer() async {
        let sidecar = ApprovalFakeSidecar(
            status: Self.running, results: [.failure(.alreadyResolved), .failure(.notActive)]
        )
        let transcript = await open(sidecar)
        await sidecar.emit(.approvalRequested(Self.approval("a")), .approvalRequested(Self.approval("b")))
        await waitUntil { entries(transcript).count == 2 }

        await transcript.answerApproval("a", choice: .once)
        await transcript.answerApproval("b", choice: .once)

        #expect(state("a", in: transcript) == .resolved(.elsewhere))
        #expect(state("b", in: transcript) == .resolved(.elsewhere))
        #expect(transcript.sendError == nil)
        await close(transcript, sidecar)
    }

    @Test("a resolution that arrives while the answer is in flight wins over the answer's outcome")
    func answerRacingResolution() async {
        let sidecar = ApprovalFakeSidecar(status: Self.running)
        let transcript = await open(sidecar)
        await sidecar.setBeforeAnswerReturns { [sidecar] in
            await sidecar.emit(.approvalResolved(requestID: "a", resolution: .elsewhere))
            try? await Task.sleep(for: .milliseconds(100))
        }
        await sidecar.emit(.approvalRequested(Self.approval("a")))
        await waitUntil { entries(transcript).count == 1 }

        await transcript.answerApproval("a", choice: .once)

        #expect(state("a", in: transcript) == .resolved(.elsewhere))
        await close(transcript, sidecar)
    }

    @Test("an expired approval turns expired, and can no longer be answered")
    func expired() async {
        let sidecar = ApprovalFakeSidecar(status: Self.running)
        let transcript = await open(sidecar)
        await sidecar.emit(.approvalRequested(Self.approval("a")))
        await waitUntil { entries(transcript).count == 1 }

        await sidecar.emit(.approvalResolved(requestID: "a", resolution: .expired))
        await waitUntil { state("a", in: transcript) == .resolved(.expired) }
        await transcript.answerApproval("a", choice: .once)

        #expect(state("a", in: transcript) == .resolved(.expired))
        #expect(await sidecar.answers.isEmpty)
        await close(transcript, sidecar)
    }

    @Test("opening a conversation whose turn waits shows the pending approval of the status, even without the request event")
    func recoveryFromStatus() async {
        let pending = Self.approval("a", command: "rm -rf build")
        let sidecar = ApprovalFakeSidecar(
            status: SidecarStreamStatus(isActive: true, messageID: "msg_1", pendingApproval: pending)
        )
        let transcript = await open(sidecar)

        #expect(entries(transcript) == [ApprovalEntry(approval: pending)])
        #expect(transcript.lines.last?.role == "assistant")

        // The replay brings the request again: still one entry.
        await sidecar.emit(.approvalRequested(pending))
        await Task.yield()
        await transcript.answerApproval("a", choice: .once)

        #expect(entries(transcript).count == 1)
        #expect(state("a", in: transcript) == .sending(.once))
        await close(transcript, sidecar)
    }

    @Test("a turn that ended leaves no pending entry: nothing attaches, and a finished stream resolves what was left")
    func endedTurn() async {
        let ended = ApprovalFakeSidecar(
            status: SidecarStreamStatus(isActive: false, pendingApproval: Self.approval("old"))
        )
        let idle = RemoteTranscript(sessionID: "s1", title: nil, source: RunningTurnSource(), sidecar: ended)
        await idle.load()
        #expect(entries(idle).isEmpty)
        #expect(await ended.attached == 0)

        let sidecar = ApprovalFakeSidecar(status: Self.running)
        let transcript = await open(sidecar)
        await sidecar.emit(.approvalRequested(Self.approval("a")), .approvalRequested(Self.approval("b")))
        await waitUntil { entries(transcript).count == 2 }
        await transcript.answerApproval("b", choice: .deny)

        await close(transcript, sidecar)

        #expect(state("a", in: transcript) == .resolved(.elsewhere))
        #expect(state("b", in: transcript) == .resolved(.denied))
        #expect(entries(transcript).allSatisfy { !$0.canAnswer })
    }

    @Test("with no stream following the turn, an answer that went through settles to the answer")
    func answerWithoutStream() async {
        let sidecar = ApprovalFakeSidecar(status: Self.running)
        let transcript = await open(sidecar)
        await sidecar.emit(.approvalRequested(Self.approval("a")))
        await waitUntil { entries(transcript).count == 1 }
        transcript.stop()
        await waitUntilAttachEnds(transcript)
        #expect(!transcript.isSending)
        // The reply holds only the approval, and stays.
        #expect(state("a", in: transcript) == .pending)

        await transcript.answerApproval("a", choice: .session)

        #expect(state("a", in: transcript) == .resolved(.allowed(.session)))
    }

    @Test("an unknown request, a choice the request did not offer and a second answer are ignored")
    func ignoredAnswers() async {
        let sidecar = ApprovalFakeSidecar(status: Self.running)
        let transcript = await open(sidecar)
        await sidecar.emit(.approvalRequested(Self.approval("a", choices: [.once, .deny])))
        await waitUntil { entries(transcript).count == 1 }

        await transcript.answerApproval("zzz", choice: .once)
        await transcript.answerApproval("a", choice: .always)
        #expect(await sidecar.answers.isEmpty)
        #expect(state("a", in: transcript) == .pending)

        await transcript.answerApproval("a", choice: .once)
        await transcript.answerApproval("a", choice: .deny)
        #expect(await sidecar.answers.count == 1)
        await close(transcript, sidecar)
    }

    @Test("a turn without approvals leaves every line without entries")
    func noApprovals() async {
        let sidecar = ApprovalFakeSidecar(status: Self.running)
        let transcript = await open(sidecar)

        await sidecar.emit(
            .toolStarted(name: "terminal", preview: "ls", arguments: nil),
            .toolFinished(name: "terminal", preview: "ok", failed: false), .delta("Hi"), .completed("Hi")
        )
        await close(transcript, sidecar)

        #expect(entries(transcript).isEmpty)
        #expect(transcript.lines.map(\.text) == ["Run the tests", "Hi"])
        let line = TranscriptLine(id: "x", role: "user", text: "Hi", date: nil)
        #expect(line.approvals.isEmpty)
        #expect(line == TranscriptLine(id: "x", role: "user", text: "Hi", date: nil, approvals: []))
    }
}
