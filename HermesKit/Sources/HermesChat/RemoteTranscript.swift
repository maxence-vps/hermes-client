import Foundation
import HermesAPI

#if !os(Linux)
    import Observation
#endif

/// One message of a transcript: a user or assistant message, ready to show.
public struct TranscriptLine: Identifiable, Equatable, Sendable {
    public let id: String
    public let role: String
    public let text: String
    public let date: Date?
    /// The images of the message: the ones just sent from here, or the ones a stored message names, which
    /// `StoredImageLoader` gets back through the sidecar.
    public let images: [MessageImage]
    /// Set when the instance wrote the line itself, such as the results of a background task handed to the
    /// agent: a short label to show instead of a user message. `text` keeps the full content.
    public let notice: String?
    /// The tools the agent ran and its reasoning, in order. Stored messages put them on lines of their own,
    /// with no text; a reply being streamed carries its steps above its text.
    public var steps: [ActivityStep]
    /// `true` while the message is waiting in queue for earlier turns to finish.
    public var isQueued: Bool
    /// `true` for the notice of a Run delivered into the conversation (see `ScheduledTask.deliveredRun`): the
    /// agent's reply right below gives its result, so the notice has no details to show.
    public let isDeliveredRun: Bool
    /// The Approvals of this reply: commands Hermes holds until the user answers. They show after the steps,
    /// where the tool is blocked. Empty for any message that had none.
    public var approvals: [ApprovalEntry]

    public init(
        id: String,
        role: String,
        text: String,
        date: Date?,
        images: [MessageImage] = [],
        notice: String? = nil,
        steps: [ActivityStep] = [],
        isQueued: Bool = false,
        isDeliveredRun: Bool = false,
        approvals: [ApprovalEntry] = []
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.date = date
        self.images = images
        self.notice = notice
        self.steps = steps
        self.isQueued = isQueued
        self.isDeliveredRun = isDeliveredRun
        self.approvals = approvals
    }

    /// `true` for a line that only shows what the agent did, with no message text.
    public var isActivity: Bool { !steps.isEmpty && text.isEmpty && images.isEmpty }
}

/// A conversation: the messages of a session stored on the Hermes instance, and a way to continue it.
///
/// User and assistant messages with text or images are kept. The tools an assistant row calls, the results
/// of the `tool` rows that answer them and the model's reasoning become activity lines, see `ActivityStep`.
/// System and compaction rows, and rows the instance marks as hidden, are dropped. The first page holds the newest messages; each further
/// page holds older ones and is put above the lines already shown. Pages are requested with an offset
/// counted in received messages, not in displayed lines.
///
/// `send(_:images:)` posts a message to the session and shows the reply as it streams. Its lines live only
/// in this object until the transcript is loaded again.
///
/// The instance refuses API messages in a session created elsewhere (web dashboard, TUI). For such a
/// session the first `send(_:images:)` forks it into an API session, which holds the same messages, and
/// the transcript continues in the fork: `activeSessionID` changes, `sessionID` does not.
///
/// With a sidecar, messages go through it (`POST {sidecar}/sessions/{id}/chat/stream`), which runs the turn in
/// the background, and `load()` attaches to a turn still running so that its reply shows live. A reply whose
/// connection drops (on iOS, the app suspended in the background) is not an error: the transcript asks the
/// sidecar whether the turn still runs, attaches to it again if so, and otherwise reads the reply back from the
/// stored messages. See `follow(_:replyID:userLineID:knownTurn:)`.
///
/// `@Observable` is applied on Apple platforms, see `RemoteSessionList` for why it is left out on Linux.
@MainActor
#if !os(Linux)
    @Observable
#endif
public final class RemoteTranscript: Identifiable {
    public enum State: Equatable, Sendable {
        case idle
        case loading
        case loaded
        case failed(HermesAPIError)
    }

    /// Page size requested from the instance.
    public static let pageSize = 200
    /// Most images one message can carry.
    public static let maxImagesPerMessage = 4

    /// The session this transcript was opened on. Stays the same after a fork.
    public nonisolated let sessionID: String
    /// The title of the session. It changes when the instance names a new session or the user renames it.
    public private(set) var title: String?
    /// The session that messages are read from and sent to: `sessionID`, or its fork once one was made.
    public private(set) var activeSessionID: String
    /// `false` while the active session refuses API messages: the next `send(_:images:)` forks it first.
    public private(set) var acceptsMessages: Bool
    /// A text to put in the composer when this conversation first shows, for the user to complete and send:
    /// nothing is sent on its own. The view takes it once (`takeSuggestedDraft()`).
    public private(set) var suggestedDraft: String?
    /// Called on the main actor with the new session after a fork.
    var onFork: (@MainActor (RemoteSession) -> Void)?
    /// Called on the main actor when a reply stops streaming, whatever the outcome. The instance may have
    /// named the session meanwhile.
    var onReplyEnded: (@MainActor () -> Void)?
    /// Called on the main actor when the streaming state changes.
    var onStreamingChanged: (@MainActor (Bool) -> Void)?
    public private(set) var lines: [TranscriptLine] = []
    public private(set) var state: State = .idle
    public private(set) var hasMore = false
    /// `true` once a message was sent from this transcript.
    public private(set) var hasSent = false
    /// Why the last message got no reply, or `nil`.
    public private(set) var sendError: String?

    /// Loads the images stored messages name, or `nil` without a sidecar: they then show as not available.
    public nonisolated let storedImages: StoredImageLoader?
    private let source: any SessionListing
    /// The sidecar's stream endpoints, or `nil` without a sidecar: messages then go to the instance directly,
    /// and a turn already running cannot be followed.
    private let sidecar: (any TurnStreaming)?
    /// Messages received so far, displayed or not: the offset of the next page.
    private var received = 0
    /// Leaves out the instance's cron prompt (see `ScheduledTask`): set for a Run and its forks.
    private let hidesCronPrompt: Bool
    private var activeStreamCount = 0
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    /// The page request in flight, shared by every caller of `load()` and `loadMore()`.
    private var loadTask: Task<Void, Never>?
    /// Follows a turn attached to by `load()`, until its reply ended and was cleaned up.
    private(set) var attachTask: Task<Void, Never>?
    /// After a dropped reply stream, the status check is tried once, then once more after each of these delays,
    /// so that a network not back yet right after the app returns to the foreground gets time.
    private let statusRetryDelays: [Duration]
    /// The longest a message waits for the turn it stopped to end, so that a stuck stop never blocks the send.
    private let stopTimeout: Duration
    /// How often the wait for a stopped turn looks at the turn's status.
    private let stopPollInterval: Duration
    /// Most times one reply attaches again after its stream dropped, so that a connection that keeps dropping
    /// does not loop.
    static let maxReattachments = 5
    /// Set when a dropped reply could not be settled: the sidecar could not be reached, the stored page could
    /// not be read, or another reply was already following the turn. The transcript then loads again once no
    /// reply streams, or, after a "Cannot connect", when the app returns to the foreground.
    private(set) var needsRefresh = false
    /// The reply following the turn again after its stream dropped, if any: other replies that drop leave the
    /// turn to it.
    private var recoveringReplyID: String?

    /// Whether a message is currently streaming.
    public var isSending: Bool {
        activeStreamCount > 0
    }

    /// Whether there are messages waiting in queue on the server.
    public var hasQueuedMessages: Bool {
        lines.contains { $0.isQueued }
    }

    /// With a `sidecar`, messages are sent through it, and `load()` attaches to a turn already running.
    public init(
        sessionID: String,
        title: String?,
        source: any SessionListing,
        acceptsMessages: Bool = true,
        hidesCronPrompt: Bool = false,
        storedImages: StoredImageLoader? = nil,
        sidecar: (any TurnStreaming)? = nil,
        statusRetryDelays: [Duration] = [.seconds(1), .seconds(3)],
        stopTimeout: Duration = .seconds(10),
        stopPollInterval: Duration = .milliseconds(250)
    ) {
        self.stopTimeout = stopTimeout
        self.stopPollInterval = stopPollInterval
        self.storedImages = storedImages
        self.statusRetryDelays = statusRetryDelays
        self.sessionID = sessionID
        self.title = hidesCronPrompt ? title?.withoutForkNumber : title
        self.source = source
        self.sidecar = sidecar
        self.activeSessionID = sessionID
        self.acceptsMessages = acceptsMessages
        self.hidesCronPrompt = hidesCronPrompt
    }

    public nonisolated var id: String { sessionID }

    /// Takes the title of `session` when it is the active session and has one.
    public func update(from session: RemoteSession) {
        guard session.id == activeSessionID, let newTitle = session.title, !newTitle.isEmpty else { return }
        title = hidesCronPrompt ? newTitle.withoutForkNumber : newTitle
    }

    /// Sets the text the composer starts with.
    public func suggestDraft(_ text: String) {
        suggestedDraft = text
    }

    /// The suggested draft, which is then forgotten: the composer takes it once.
    public func takeSuggestedDraft() -> String? {
        defer { suggestedDraft = nil }
        return suggestedDraft
    }

    /// Marks a session just created in the app: there is nothing to load.
    func markEmpty() {
        state = .loaded
    }

    /// Keeps the lines a reader should see, in the order the instance returned them. The image markers the
    /// instance writes into a message are taken out of its text and become `.stored` images. Rows the instance wrote itself in the user's place become notices, see `notice(for:)`.
    ///
    /// With `hidingCronPrompt`, a user row holding the instance's cron prompt is left out: a Run starts
    /// with its text.
    public static func lines(from messages: [SessionMessage], hidingCronPrompt: Bool = false) -> [TranscriptLine] {
        var lines: [TranscriptLine] = []
        /// Index in `lines` of the activity line still taking steps, if any.
        var openActivity: Int?
        /// Where each tool call sits, to put its result in place: line index, step index.
        var callPositions: [String: (line: Int, step: Int)] = [:]

        func append(_ step: ActivityStep, startingAt rowID: String) -> Int {
            if let index = openActivity {
                lines[index].steps.append(step)
                return index
            }
            lines.append(TranscriptLine(id: "activity-\(rowID)", role: "assistant", text: "", date: nil, steps: [step]))
            openActivity = lines.count - 1
            return lines.count - 1
        }

        for message in messages where message.displayKind != "hidden" {
            switch message.role {
            case "tool":
                guard let callID = message.toolCallID, let position = callPositions[callID] else { continue }
                var step = lines[position.line].steps[position.step]
                step.result = message.content
                step.status = ActivityStep.status(forResult: message.content, arguments: step.argumentObject)
                lines[position.line].steps[position.step] = step
            case "assistant":
                if let reasoning = message.reasoning {
                    _ = append(.thinking(id: "thinking-\(message.id)", text: reasoning), startingAt: message.id)
                }
                if let line = messageLine(message) {
                    openActivity = nil
                    lines.append(line)
                }
                for call in message.toolCalls {
                    let step = ActivityStep(id: call.id, name: call.name, arguments: call.arguments)
                    let index = append(step, startingAt: message.id)
                    callPositions[call.id] = (index, lines[index].steps.count - 1)
                }
            case "user":
                openActivity = nil
                if hidingCronPrompt, ScheduledTask.isCronPrompt(message.content) {
                    continue
                }
                if let run = ScheduledTask.deliveredRun(in: message.content) {
                    lines.append(
                        TranscriptLine(
                            id: message.id, role: message.role, text: run.text, date: message.timestamp,
                            notice: run.name, isDeliveredRun: true
                        )
                    )
                } else if let notice = notice(for: message) {
                    lines.append(
                        TranscriptLine(
                            id: message.id, role: message.role, text: message.content ?? "", date: message.timestamp,
                            notice: notice
                        )
                    )
                } else if let line = messageLine(message) {
                    lines.append(line)
                }
            default:
                continue
            }
        }
        return lines
    }

    /// The text and images of a user or assistant row, or `nil` when it has neither.
    private static func messageLine(_ message: SessionMessage) -> TranscriptLine? {
        let content = message.displayContent ?? steerText(of: message) ?? message.content ?? ""
        let (text, references) = StoredImageMarkers.parse(content)
        guard !text.isEmpty || !references.isEmpty else { return nil }
        return TranscriptLine(
            id: message.id,
            role: message.role,
            text: text,
            date: message.timestamp,
            images: references.map { .stored(sha256: $0.sha256) },
            isQueued: message.displayKind == "queued"
        )
    }

    /// The user's words in a message sent while a reply was running (`display_kind` `steer`), or `nil`.
    ///
    /// The instance stores such a message wrapped in a notice for the model and does not send the plain text
    /// with it: the words sit between the end of the opening `[OUT-OF-BAND USER MESSAGE …]` line and the
    /// closing `[/OUT-OF-BAND USER MESSAGE]`, as the instance itself reads them back.
    static func steerText(of message: SessionMessage) -> String? {
        guard message.role == "user", message.displayKind == "steer", let content = message.content,
              let open = content.range(of: "[OUT-OF-BAND USER MESSAGE"),
              let lineEnd = content[open.upperBound...].firstIndex(of: "\n"),
              let close = content.range(of: "[/OUT-OF-BAND USER MESSAGE]", range: lineEnd..<content.endIndex)
        else { return nil }
        let text = content[content.index(after: lineEnd)..<close.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// The label of a user row the instance wrote itself, or `nil` for a message the user wrote.
    ///
    /// When a background task ends, the instance hands its results to the agent as a user message. The row
    /// is typed by its `display_kind`. Rows stored before the instance typed them are recognised by the
    /// header the instance puts at the start of their text.
    static func notice(for message: SessionMessage) -> String? {
        guard message.role == "user" else { return nil }
        let metadata = message.displayMetadata
        let content = message.content ?? ""
        switch message.displayKind {
        case "async_delegation_complete":
            return delegationNotice(content: content, metadata: metadata)
        case "process_complete":
            return metadata?.displayText ?? "Background process finished"
        case nil, "":
            if content.hasPrefix("[ASYNC DELEGATION ") {
                return delegationNotice(content: content, metadata: metadata)
            }
            if content.hasPrefix("[IMPORTANT: Background process ") {
                return "Background process finished"
            }
            return nil
        default:
            return nil
        }
    }

    private static func delegationNotice(content: String, metadata: DisplayMetadata?) -> String {
        if let text = metadata?.displayText {
            return text
        }
        if content.hasPrefix("[ASYNC DELEGATION TASK FAILED") {
            return "A background task failed"
        }
        // The messages endpoint does not return `display_metadata`: the header line says how many tasks ran,
        // as in "— 2 subagent(s) — has finished".
        let count = metadata?.taskCount ?? subagentCount(in: content) ?? 1
        var label = count == 1 ? "Background task finished" : "\(count) background tasks finished"
        if let failed = metadata?.failedCount, failed > 0 {
            label += ", \(failed) failed"
        } else if metadata?.failedCount == nil, content.contains("--- ERROR ---") || content.contains("status=failed") {
            label += " with errors"
        }
        return label
    }

    /// The number in "N subagent(s)" in the first lines of a delegation result, or `nil`.
    private static func subagentCount(in content: String) -> Int? {
        let head = content.split(separator: "\n", maxSplits: 3, omittingEmptySubsequences: false).prefix(3)
        for line in head {
            guard let range = line.range(of: " subagent(s)") else { continue }
            let digits = line[..<range.lowerBound].reversed().prefix { $0.isNumber }
            if let count = Int(String(digits.reversed())) {
                return count
            }
        }
        return nil
    }

    /// Loads the first page and replaces the transcript. A call made while a page is loading waits for it.
    ///
    /// The request runs in a task this object owns, so cancelling the caller does not cancel it. On iOS 27
    /// a collapsed split view can send the detail view `onDisappear` right after it appears, which cancels
    /// the view's `.task`: the request must outlive it, or the transcript stays empty.
    ///
    /// With a sidecar, a turn of the session still running (sent from another device, or before the app
    /// left) is then attached to: its reply shows as it streams, from the events the sidecar buffered, and
    /// `isSending` stays `true` until it ends. `load()` does not wait for it.
    public func load() async {
        await load(dropping: [])
    }

    /// Loads the first page, as `load()` does. The local lines in `dropping` are not kept below the page, even
    /// while a reply streams: the page holds their messages. When the page cannot be read, every line stays.
    private func load(dropping: Set<String>) async {
        StreamDiagnostics.log("transcript \(activeSessionID): load (state: \(state), sending: \(isSending))")
        await run { transcript in
            let page = try await transcript.source.listSessionMessages(
                sessionID: transcript.activeSessionID, limit: Self.pageSize, offset: 0
            )
            // A reply streaming meanwhile is not in the page yet: its lines stay below it.
            let live = transcript.isSending
                ? transcript.lines.filter { $0.id.hasPrefix("local-") && !dropping.contains($0.id) }
                : []
            transcript.lines = Self.lines(from: page.messages, hidingCronPrompt: transcript.hidesCronPrompt) + live
            transcript.received = page.messages.count
            transcript.hasMore = page.hasMore
            // The page shows at once, without waiting for the status check.
            transcript.state = .loaded
            await transcript.attachIfRunning()
        }
    }

    /// Attaches to the turn the sidecar runs in the active session, if any. A failed status check is not an
    /// error: the transcript then shows what the instance stored.
    private func attachIfRunning() async {
        guard let sidecar, !isSending else {
            StreamDiagnostics.log(
                "transcript \(activeSessionID): attach skipped (sidecar: \(sidecar != nil), sending: \(isSending))"
            )
            return
        }
        let sessionID = activeSessionID
        let status: SidecarStreamStatus?
        do {
            status = try await sidecar.activeStreamStatus(sessionID: sessionID)
        } catch {
            StreamDiagnostics.log(
                "transcript \(sessionID): status check failed, no retry: \(StreamDiagnostics.describe(error))"
            )
            status = nil
        }
        guard let status, status.isActive, !isSending, sessionID == activeSessionID else {
            StreamDiagnostics.log(
                "transcript \(sessionID): not attaching (active: \(status?.isActive.description ?? "unknown"))"
            )
            return
        }
        StreamDiagnostics.log("transcript \(sessionID): turn running, attaching")
        activeStreamCount += 1
        if activeStreamCount == 1 {
            onStreamingChanged?(true)
        }
        sendError = nil
        let replyID = "local-assistant-\(UUID().uuidString)"
        lines.append(TranscriptLine(id: replyID, role: "assistant", text: "", date: nil))
        // The pending Approval comes from the status even when the turn's `approval.request` was missed. The
        // replay then brings the same request again: it is the same entry.
        if let approval = status.pendingApproval {
            addApproval(approval, to: replyID)
        }
        let taskID = UUID()
        let stream = Task {
            await self.follow(
                await sidecar.attachStream(sessionID: sessionID), replyID: replyID, userLineID: nil, knownTurn: true
            )
        }
        activeTasks[taskID] = stream
        attachTask = Task {
            await stream.value
            self.activeTasks.removeValue(forKey: taskID)
            self.streamEnded()
            self.attachTask = nil
        }
    }

    /// Brings the transcript up to date when the app returns to the foreground. A reply still streaming is left
    /// alone: if iOS dropped its connection, the stream reports it and the reply picks the turn up again. After a
    /// "Cannot connect" from a dropped reply, the transcript loads again (attaching to the turn if it still
    /// runs); otherwise it attaches to a turn that started meanwhile, if any. Does nothing without a sidecar.
    public func resumeAfterForeground() async {
        guard sidecar != nil, !isSending else { return }
        if needsRefresh {
            StreamDiagnostics.log("transcript \(activeSessionID): foreground, loading again after a dropped reply")
            needsRefresh = false
            sendError = nil
            await load()
        } else if state == .loaded {
            await attachIfRunning()
        }
    }

    /// Prepends the next page of older messages, if the instance reported one. A call made while a page
    /// is loading waits for it.
    public func loadMore() async {
        guard hasMore || loadTask != nil else { return }
        await run { transcript in
            guard transcript.hasMore else { return }
            let page = try await transcript.source.listSessionMessages(
                sessionID: transcript.activeSessionID, limit: Self.pageSize, offset: transcript.received
            )
            transcript.lines = Self.lines(from: page.messages, hidingCronPrompt: transcript.hidesCronPrompt)
                + transcript.lines
            transcript.received += page.messages.count
            transcript.hasMore = page.hasMore
        }
    }

    /// Runs one page request in a task owned by this object, or waits for the one already running.
    private func run(_ request: @escaping @MainActor (RemoteTranscript) async throws -> Void) async {
        if let loadTask {
            await loadTask.value
            return
        }
        state = .loading
        let task = Task { @MainActor in
            do {
                try await request(self)
                self.state = .loaded
            } catch is CancellationError {
                self.state = self.lines.isEmpty ? .idle : .loaded
            } catch {
                self.state = .failed(HermesAPIError.from(error))
            }
            self.loadTask = nil
        }
        loadTask = task
        await task.value
    }

    /// Sends a message, with its images, to the session and shows the reply as it streams. The user line
    /// appears at once. If a reply is still streaming, the message is sent and marked as queued until
    /// the instance begins replying. A message with neither text nor images is ignored. Images past
    /// `maxImagesPerMessage` are dropped.
    ///
    /// While an Approval is waiting for an answer the turn cannot end, so a message queued behind it would be
    /// stuck: the message interrupts the turn first (see `interruptPendingApprovals()`), then is sent as usual.
    public func send(_ text: String, images: [ImageAttachment] = []) async {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let images = Array(images.prefix(Self.maxImagesPerMessage))
        guard !message.isEmpty || !images.isEmpty else { return }

        let interruption = await interruptPendingApprovals()
        if case .failed(let reason) = interruption {
            // Same as a send error: the message stays in the transcript, with the error, and goes nowhere.
            lines.append(
                TranscriptLine(
                    id: "local-user-\(UUID().uuidString)", role: "user", text: message, date: Date(),
                    images: images.map { .attached($0) }
                )
            )
            hasSent = true
            sendError = reason
            return
        }
        if case .cancelled = interruption { return }

        let userLineID = "local-user-\(UUID().uuidString)"
        let wasSending = isSending
        let userLine = TranscriptLine(
            id: userLineID, role: "user", text: message, date: Date(),
            images: images.map { .attached($0) },
            isQueued: wasSending
        )
        lines.append(userLine)

        let replyID = "local-assistant-\(UUID().uuidString)"
        lines.append(TranscriptLine(id: replyID, role: "assistant", text: "", date: nil))

        activeStreamCount += 1
        if activeStreamCount == 1 {
            onStreamingChanged?(true)
        }
        hasSent = true
        sendError = nil

        let taskID = UUID()
        let task = Task {
            await self.stream(message, images: images, replyID: replyID, userLineID: userLineID)
        }
        activeTasks[taskID] = task
        await task.value
        activeTasks.removeValue(forKey: taskID)
        streamEnded()
    }

    /// Counts a reply that stopped streaming. Once none streams, reports it, and loads again if a dropped reply
    /// left the transcript behind without an error to show.
    private func streamEnded() {
        activeStreamCount = max(0, activeStreamCount - 1)
        guard activeStreamCount == 0 else { return }
        onStreamingChanged?(false)
        onReplyEnded?()
        if needsRefresh, sendError == nil {
            needsRefresh = false
            Task { await self.load() }
        }
    }

    /// Stops any replies currently streaming. The text received so far stays in the transcript.
    /// Through a sidecar the turn goes on there: this only stops following it.
    public func stop() {
        for task in activeTasks.values {
            task.cancel()
        }
        activeTasks.removeAll()
    }

    /// Forks the active session so that it accepts API messages. Returns `false`, with `sendError` set,
    /// if the fork failed or was cancelled.
    private func forkIfNeeded() async -> Bool {
        guard !acceptsMessages else { return true }
        do {
            let fork = try await source.forkSession(sessionID: activeSessionID)
            activeSessionID = fork.id
            acceptsMessages = true
            onFork?(fork)
            return true
        } catch is CancellationError {
            return false
        } catch {
            let reason = HermesAPIError.from(error).errorDescription ?? "The request failed."
            sendError = "This conversation was started outside the app and could not be continued here. \(reason)"
            return false
        }
    }

    private func stream(
        _ message: String, images: [ImageAttachment], replyID: String, userLineID: String
    ) async {
        guard await forkIfNeeded() else {
            lines.removeAll { $0.id == replyID }
            return
        }
        // Through the sidecar the turn runs in the background there, and can be attached to again.
        let events: AsyncThrowingStream<SessionChatEvent, any Error>
        StreamDiagnostics.log(
            "transcript \(activeSessionID): sending reply \(replyID.suffix(8)) through \(sidecar != nil ? "sidecar" : "instance")"
        )
        if let sidecar {
            events = await sidecar.streamChat(sessionID: activeSessionID, message: message, images: images)
        } else {
            events = await source.streamSessionChat(sessionID: activeSessionID, message: message, images: images)
        }
        await follow(events, replyID: replyID, userLineID: userLineID, knownTurn: false)
    }

    /// How the stream of a reply ended.
    private enum StreamEnd {
        /// The stream ended normally, or with a `failed` event already shown.
        case finished
        /// The user stopped following the reply.
        case cancelled
        /// The connection dropped or timed out. `accepted` is `true` once the server had taken the request.
        case lost(HermesAPIError, accepted: Bool)
        /// The sidecar reports no turn to attach to: it ended.
        case notActive
        /// Any other failure, shown as is.
        case failed(HermesAPIError)
    }

    /// Follows a reply until it ends. Through a sidecar, a dropped connection is not shown as an error at once:
    /// the sidecar is asked whether the turn still runs (see `turnIsActive(_:)`). A running turn is attached to
    /// again, and its reply replayed from the start in place of the partial one (the stream carries no event ids
    /// to resume from). A turn that ended is read back from the stored messages, which replace this reply's local
    /// lines. "Cannot connect" shows only when the sidecar cannot be reached.
    ///
    /// `knownTurn` is `true` for a stream attached to a turn the sidecar reported. A message whose request failed
    /// before the sidecar answered may never have reached it: if no turn runs, its error shows, and its line stays.
    private func follow(
        _ events: AsyncThrowingStream<SessionChatEvent, any Error>,
        replyID: String,
        userLineID: String?,
        knownTurn: Bool
    ) async {
        var events = events
        var knownTurn = knownTurn
        var reattachments = 0
        let tag = "transcript \(activeSessionID): reply \(replyID.suffix(8))"
        defer {
            if recoveringReplyID == replyID {
                recoveringReplyID = nil
            }
        }
        while true {
            let end = await consume(events, replyID: replyID, userLineID: userLineID)
            switch end {
            case .finished:
                StreamDiagnostics.log("\(tag) stream ended")
                // A stream that ended because the user stopped following says nothing about the turn.
                if !Task.isCancelled {
                    settleApprovals(of: replyID)
                }
                tidy(replyID)
                return
            case .cancelled:
                StreamDiagnostics.log("\(tag) cancelled")
                tidy(replyID)
                return
            case .failed(let error):
                StreamDiagnostics.log("\(tag) failed, showing error: \(error)")
                sendError = error.errorDescription ?? "The message could not be sent."
                tidy(replyID)
                return
            case .notActive:
                StreamDiagnostics.log("\(tag) stream not active, reading the stored reply")
                await reloadAfterTurn(replyID: replyID, userLineID: userLineID)
                return
            case .lost(let error, let accepted):
                let turnExisted = knownTurn || accepted
                guard let sidecar, reattachments < Self.maxReattachments, !Task.isCancelled else {
                    StreamDiagnostics.log("\(tag) lost (\(error)), showing error")
                    sendError = error.errorDescription ?? "The message could not be sent."
                    tidy(replyID)
                    return
                }
                if let other = recoveringReplyID, other != replyID {
                    StreamDiagnostics.log("\(tag) lost, another reply follows the turn: refreshing later")
                    needsRefresh = true
                    tidy(replyID)
                    return
                }
                recoveringReplyID = replyID
                StreamDiagnostics.log("\(tag) lost (\(error), accepted: \(accepted)), checking the turn")
                switch await turnIsActive(sidecar) {
                case nil:
                    tidy(replyID)
                    return
                case .failure(let statusError)?:
                    StreamDiagnostics.log("\(tag) sidecar unreachable, showing error: \(statusError)")
                    sendError = statusError.errorDescription ?? "The message could not be sent."
                    needsRefresh = turnExisted
                    tidy(replyID)
                    return
                case .success(let status)? where status.isActive:
                    StreamDiagnostics.log("\(tag) turn still runs, attaching again")
                    reattachments += 1
                    knownTurn = true
                    resetReply(id: replyID)
                    if let approval = status.pendingApproval {
                        addApproval(approval, to: replyID)
                    }
                    events = await sidecar.attachStream(sessionID: activeSessionID)
                case .success?:
                    if turnExisted {
                        StreamDiagnostics.log("\(tag) turn ended, reading the stored reply")
                        await reloadAfterTurn(replyID: replyID, userLineID: userLineID)
                    } else {
                        StreamDiagnostics.log("\(tag) no turn and the message was not accepted, showing error")
                        sendError = error.errorDescription ?? "The message could not be sent."
                        tidy(replyID)
                    }
                    return
                }
            }
        }
    }

    /// Whether the turn of the active session still runs, from the sidecar: tried once, then once more after each
    /// of `statusRetryDelays`. `nil` when cancelled; the last error when every try failed.
    private func turnIsActive(_ sidecar: any TurnStreaming) async -> Result<SidecarStreamStatus, HermesAPIError>? {
        var lastError = HermesAPIError.network
        for delay in [Duration.zero] + statusRetryDelays {
            if delay > .zero {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return nil
                }
            }
            do {
                return .success(try await sidecar.activeStreamStatus(sessionID: activeSessionID))
            } catch is CancellationError {
                return nil
            } catch {
                lastError = HermesAPIError.from(error)
            }
        }
        return .failure(lastError)
    }

    /// The turn of a reply ended while its stream was down: the reply is read back from the stored messages, in
    /// place of the reply's local lines. If the page cannot be read, the lines stay and a refresh is due.
    private func reloadAfterTurn(replyID: String, userLineID: String?) async {
        let dropped = Set([replyID] + (userLineID.map { [$0] } ?? []))
        await load(dropping: dropped)
        if lines.contains(where: { dropped.contains($0.id) }) {
            needsRefresh = true
            tidy(replyID)
        }
    }

    /// Empties a reply before its turn is replayed from the start.
    private func resetReply(id: String) {
        guard let index = lines.firstIndex(where: { $0.id == id }) else { return }
        let line = lines[index]
        lines[index] = TranscriptLine(
            id: line.id, role: line.role, text: "", date: line.date,
            images: line.images, notice: line.notice, steps: [], isQueued: line.isQueued,
            approvals: line.approvals
        )
    }

    /// Settles a reply that stopped streaming: a tool still marked as running will not report back, and an
    /// empty reply is removed.
    private func tidy(_ replyID: String) {
        updateSteps(of: replyID) { steps in
            for index in steps.indices where steps[index].status == .running {
                steps[index].status = .done
            }
        }
        if let index = lines.firstIndex(where: { $0.id == replyID }), lines[index].text.isEmpty,
           lines[index].steps.isEmpty, lines[index].approvals.isEmpty
        {
            lines.remove(at: index)
        }
    }

    /// Shows the events of a reply on its line as they arrive, and says how the stream ended.
    private func consume(
        _ events: AsyncThrowingStream<SessionChatEvent, any Error>,
        replyID: String,
        userLineID: String?
    ) async -> StreamEnd {
        do {
            for try await event in events {
                switch event {
                case .queued:
                    if let userLineID, let index = lines.firstIndex(where: { $0.id == userLineID }) {
                        lines[index].isQueued = true
                    }
                case .delta(let delta):
                    if let userLineID, let index = lines.firstIndex(where: { $0.id == userLineID }) {
                        lines[index].isQueued = false
                    }
                    setReply(id: replyID) { $0 + delta }
                case .completed(let content):
                    if let userLineID, let index = lines.firstIndex(where: { $0.id == userLineID }) {
                        lines[index].isQueued = false
                    }
                    if !content.isEmpty {
                        setReply(id: replyID) { _ in content }
                    }
                case .failed(let reason):
                    StreamDiagnostics.log("transcript \(activeSessionID): reply \(replyID.suffix(8)) got a failed event")
                    sendError = reason
                case .toolStarted(let name, let preview, let arguments):
                    if let userLineID, let index = lines.firstIndex(where: { $0.id == userLineID }) {
                        lines[index].isQueued = false
                    }
                    addStep(
                        ActivityStep(
                            id: "local-step-\(UUID().uuidString)", name: name, arguments: arguments ?? "",
                            preview: preview, status: .running
                        ),
                        to: replyID
                    )
                case .toolFinished(let name, let preview, let failed):
                    finishStep(named: name, result: preview, failed: failed, in: replyID)
                case .thinking(let text):
                    if let userLineID, let index = lines.firstIndex(where: { $0.id == userLineID }) {
                        lines[index].isQueued = false
                    }
                    addThinking(text, to: replyID)
                case .approvalRequested(let approval):
                    if let userLineID, let index = lines.firstIndex(where: { $0.id == userLineID }) {
                        lines[index].isQueued = false
                    }
                    addApproval(approval, to: replyID)
                case .approvalResolved(let requestID, let resolution):
                    resolveApproval(requestID, as: resolution)
                case .finished:
                    break
                }
            }
        } catch is CancellationError {
            // Stopped by the user: keep what was received.
            return .cancelled
        } catch let error as ChatStreamError {
            switch error {
            case .notActive:
                return .notActive
            case .interrupted(let underlying):
                return .lost(underlying, accepted: true)
            }
        } catch {
            let apiError = HermesAPIError.from(error)
            return apiError == .network || apiError == .timeout ? .lost(apiError, accepted: false) : .failed(apiError)
        }
        return .finished
    }

    // The live steps of a reply are kept on its own line, above its text. Inserting a separate line while the
    // reply streams makes the lazy transcript lose its scroll position.

    /// Adds a step to the reply being streamed.
    private func addStep(_ step: ActivityStep, to replyID: String) {
        updateSteps(of: replyID) { $0.append(step) }
    }

    /// Reasoning arrives in pieces: they extend the last thinking step, or start a new one.
    private func addThinking(_ text: String, to replyID: String) {
        updateSteps(of: replyID) { steps in
            if let last = steps.indices.last, steps[last].kind == .thinking {
                steps[last].result = (steps[last].result ?? "") + text
            } else {
                steps.append(.thinking(id: "local-thinking-\(UUID().uuidString)", text: text))
            }
        }
    }

    /// Marks the oldest running step of the tool `name` as finished. Live events carry no call id: calls of one
    /// tool finish in the order they started.
    private func finishStep(named name: String, result: String?, failed: Bool, in replyID: String) {
        updateSteps(of: replyID) { steps in
            guard let index = steps.firstIndex(where: { $0.name == name && $0.status == .running }) else { return }
            steps[index].result = result
            steps[index].status = failed
                ? .failed
                : ActivityStep.status(forResult: result, arguments: steps[index].argumentObject)
        }
    }

    private func updateSteps(of lineID: String, _ update: (inout [ActivityStep]) -> Void) {
        guard let index = lines.firstIndex(where: { $0.id == lineID }) else { return }
        update(&lines[index].steps)
    }

    private func setReply(id: String, _ update: (String) -> String) {
        guard let index = lines.firstIndex(where: { $0.id == id }) else { return }
        let line = lines[index]
        lines[index] = TranscriptLine(
            id: line.id, role: line.role, text: update(line.text), date: line.date,
            images: line.images, notice: line.notice, steps: line.steps, isQueued: line.isQueued,
            approvals: line.approvals
        )
    }

    // MARK: Approvals

    /// Answers the Approval `requestID` with `choice`, through the sidecar. Does nothing for an unknown request,
    /// one already answered or over, or a choice the request did not offer.
    ///
    /// The entry shows `sending` at once. A `200` leaves it there until `approval.resolved` arrives, or settles
    /// it to the answer when no stream is following the turn. An answer that comes back already resolved (or
    /// for a turn no longer waiting) shows `elsewhere`, not an error. Any other failure moves it to `failed`,
    /// with its choices kept, so that the user can try again. An `approval.resolved` that arrives while the
    /// answer is in flight wins.
    public func answerApproval(_ requestID: String, choice: ApprovalChoice) async {
        guard let sidecar, let entry = approvalEntry(requestID), entry.canAnswer,
              entry.approval.choices.contains(choice)
        else { return }
        let previous = entry.state
        setApproval(requestID, to: .sending(choice))
        do {
            try await sidecar.answerApproval(sessionID: activeSessionID, requestID: requestID, choice: choice)
            if !isSending {
                finishApproval(requestID, from: .sending(choice), to: .resolved(ApprovalEntry.resolution(of: choice)))
            }
        } catch is CancellationError {
            finishApproval(requestID, from: .sending(choice), to: previous)
        } catch let error as ApprovalError where error == .alreadyResolved || error == .notActive {
            finishApproval(requestID, from: .sending(choice), to: .resolved(.elsewhere))
        } catch {
            StreamDiagnostics.log("transcript \(activeSessionID): approval answer failed: \(StreamDiagnostics.describe(error))")
            finishApproval(requestID, from: .sending(choice), to: .failed)
        }
    }

    private func approvalEntry(_ requestID: String) -> ApprovalEntry? {
        for line in lines {
            if let entry = line.approvals.first(where: { $0.id == requestID }) {
                return entry
            }
        }
        return nil
    }

    private func setApproval(_ requestID: String, to state: ApprovalState) {
        for index in lines.indices {
            if let position = lines[index].approvals.firstIndex(where: { $0.id == requestID }) {
                lines[index].approvals[position].state = state
                return
            }
        }
    }

    /// Moves the entry to `state` only if it is still in `expected`: an event or another answer that came
    /// meanwhile wins.
    private func finishApproval(_ requestID: String, from expected: ApprovalState, to state: ApprovalState) {
        guard approvalEntry(requestID)?.state == expected else { return }
        setApproval(requestID, to: state)
    }

    /// Adds the Approval to the reply, unless the transcript already has it: a replayed `approval.request`, or
    /// one that comes after the status check named it, is the same entry and keeps its state.
    private func addApproval(_ approval: Approval, to replyID: String) {
        guard approvalEntry(approval.requestID) == nil,
              let index = lines.firstIndex(where: { $0.id == replyID })
        else { return }
        lines[index].approvals.append(ApprovalEntry(approval: approval))
    }

    /// Takes an `approval.resolved` into the entry, whatever its state, unless it is over already. The sidecar
    /// does not always know the choice: the one just sent fills it in.
    private func resolveApproval(_ requestID: String, as resolution: ApprovalResolution) {
        guard let entry = approvalEntry(requestID), !entry.isResolved else { return }
        if case .allowed(nil) = resolution, case .sending(let choice) = entry.state {
            setApproval(requestID, to: .resolved(.allowed(choice)))
        } else {
            setApproval(requestID, to: .resolved(resolution))
        }
    }

    /// How `interruptPendingApprovals()` went.
    private enum Interruption {
        /// No Approval was waiting, or there is no sidecar to stop anything: nothing was done.
        case notNeeded
        /// The turn was stopped (or none ran) and the entries read interrupted.
        case interrupted
        /// The stop failed: the entries are back as they were. `reason` is the error to show.
        case failed(reason: String)
        /// The caller was cancelled: the entries are back as they were.
        case cancelled
    }

    /// When an Approval of the active turn still waits (pending, being sent, or failed), marks it interrupted,
    /// stops the turn through the sidecar and waits for the turn to end, for `stopTimeout` at most. A `404
    /// stream_not_active` means nothing runs: the entries stay interrupted and the message goes on. Any other
    /// failure puts the entries back to what they were.
    private func interruptPendingApprovals() async -> Interruption {
        guard let sidecar else { return .notNeeded }
        let waiting = lines.flatMap(\.approvals).filter { !$0.isResolved }
        guard !waiting.isEmpty else { return .notNeeded }
        for entry in waiting {
            setApproval(entry.id, to: .resolved(.interrupted))
        }
        func restore() {
            for entry in waiting {
                finishApproval(entry.id, from: .resolved(.interrupted), to: entry.state)
            }
        }
        do {
            try await sidecar.stopTurn(sessionID: activeSessionID)
        } catch is CancellationError {
            restore()
            return .cancelled
        } catch StopTurnError.noActiveTurn, StopTurnError.runNotFound {
            return .interrupted
        } catch {
            StreamDiagnostics.log("transcript \(activeSessionID): stop failed: \(StreamDiagnostics.describe(error))")
            restore()
            let reason = StopTurnError.from(error).errorDescription ?? "The agent's turn could not be stopped."
            return .failed(reason: reason)
        }
        await waitForTurnEnd(sidecar)
        return .interrupted
    }

    /// Waits until the followed turn finished, or the sidecar says no turn is active, or `stopTimeout` passed.
    private func waitForTurnEnd(_ sidecar: any TurnStreaming) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: stopTimeout)
        while clock.now < deadline {
            if !isSending, attachTask == nil { return }
            if let status = try? await sidecar.activeStreamStatus(sessionID: activeSessionID), !status.isActive {
                return
            }
            if !isSending, attachTask == nil { return }
            do {
                try await Task.sleep(for: min(stopPollInterval, clock.now.duration(to: deadline)))
            } catch {
                return
            }
        }
        StreamDiagnostics.log("transcript \(activeSessionID): the stopped turn did not end in time, sending anyway")
    }

    /// The turn ended: what the reply still waits on is over. An answer on its way counts as given; anything
    /// else was resolved without the app being told.
    private func settleApprovals(of replyID: String) {
        guard let index = lines.firstIndex(where: { $0.id == replyID }) else { return }
        for position in lines[index].approvals.indices {
            switch lines[index].approvals[position].state {
            case .sending(let choice):
                lines[index].approvals[position].state = .resolved(ApprovalEntry.resolution(of: choice))
            case .pending, .failed:
                lines[index].approvals[position].state = .resolved(.elsewhere)
            case .resolved:
                break
            }
        }
    }
}
