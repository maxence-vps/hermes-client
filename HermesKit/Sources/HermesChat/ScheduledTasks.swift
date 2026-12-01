import Foundation
import HermesAPI

/// Scheduled Tasks (the instance's cron jobs, such as a reminder or a daily report) and their Runs, as the app
/// sees them. See `GLOSSARY.md`.
///
/// Each Run is its own session (`source` `cron`). Its first message, stored with the role `user`, is the
/// prompt the instance gives the agent, not something the user wrote. Answering a Run forks it (the Run is
/// over), and the fork copies that prompt too. The app hides the prompt and shows one row per Run. The Run of a
/// one-off task asked for in a conversation is delivered into that conversation by the sidecar instead.
public enum ScheduledTask {
    /// How the instance's cron prompt starts. Matched on this prefix only: the rest of the text changes between
    /// versions of the instance.
    public static let cronPromptPrefix = "[IMPORTANT: You are running as a scheduled cron job"

    /// How the message starts that the sidecar sends in a conversation when the Run of a task asked for there
    /// ends (`hermes-sidecar`, `scheduled_tasks::DELIVERY_PREFIX`): `[SCHEDULED TASK: <name>]`, a note for the
    /// agent, a blank line, then the Run's result. Stored as a user message, but the user did not write it.
    public static let deliveryPrefix = "[SCHEDULED TASK"

    /// The marker of sidecars before the vocabulary changed: still in conversations stored then.
    static let legacyDeliveryPrefix = "[SCHEDULED REMINDER"

    /// What the composer holds when the user asks for a new recurring task from the Scheduled Tasks: the start
    /// of the request, for them to complete. The agent creates the task from the message; the app has no form.
    public static let newTaskDraft = "Schedule a recurring task: "

    /// What a task without a name is called.
    public static let placeholderName = "Scheduled task"

    /// The banner for a Run delivered into a conversation: the task's name and the Run's result, or `nil` when
    /// `content` is not such a message.
    public static func deliveredRun(in content: String?) -> (name: String, text: String)? {
        guard let content,
              let prefix = [deliveryPrefix, legacyDeliveryPrefix].first(where: content.hasPrefix)
        else { return nil }
        let firstLine = content.prefix { $0 != "\n" }
        var name = firstLine.dropFirst(prefix.count)
        if name.hasPrefix(":") { name = name.dropFirst() }
        if name.hasSuffix("]") { name = name.dropLast() }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let text = content.range(of: "\n\n").map { String(content[$0.upperBound...]) } ?? ""
        return (trimmed.isEmpty ? placeholderName : trimmed, text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// What the row of a Run says before its text is loaded.
    public static let placeholderPreview = placeholderName

    /// Whether `text` is the instance's cron prompt.
    public static func isCronPrompt(_ text: String?) -> Bool {
        guard let text else { return false }
        return text.drop(while: \.isWhitespace).hasPrefix(cronPromptPrefix)
    }

    /// `sessions` with each Run collapsed to its most recent session (by `last_active`, else start). The
    /// cron session and older forks of a Run are left out; other sessions, user forks of normal
    /// conversations included, are kept as they are. A fork whose parent is not in `sessions` is looked at
    /// alone: nothing more is fetched.
    public static func collapsing(_ sessions: [RemoteSession]) -> [RemoteSession] {
        let chains = Chains(sessions)
        var latest: [String: RemoteSession] = [:]
        for session in sessions {
            guard let key = chains.runKey(of: session) else { continue }
            if let kept = latest[key], !isMoreRecent(session, than: kept) { continue }
            latest[key] = session
        }
        let kept = Set(latest.values.map(\.id))
        return sessions.filter { chains.runKey(of: $0) == nil || kept.contains($0.id) }
    }

    /// The most recent session of the Run that `sessionID` belongs to, among `sessions`: the latest fork
    /// of a cron session once it was answered. `nil` when `sessions` holds no session of that Run other
    /// than, possibly, `sessionID` itself.
    public static func latestSession(of sessionID: String, in sessions: [RemoteSession]) -> RemoteSession? {
        let chains = Chains(sessions)
        // The run itself may be missing from `sessions`: its forks still name it as their ancestor.
        let key = sessions.first { $0.id == sessionID }.flatMap { chains.runKey(of: $0) } ?? sessionID
        return sessions
            .filter { chains.runKey(of: $0) == key }
            .max { isMoreRecent($1, than: $0) }
    }

    /// Whether `session` is a Run: a cron session, a fork whose chain goes back to one in `sessions`, or a
    /// fork whose preview is the cron prompt (its parent not loaded).
    public static func isRun(_ session: RemoteSession, in sessions: [RemoteSession]) -> Bool {
        Chains(sessions).runKey(of: session) != nil
    }

    /// The id that names the Run `session` belongs to: the cron session's, for the session itself and for its
    /// forks (a fork whose parent is not in `sessions` names that parent). `nil` when it is not a Run.
    public static func runID(of session: RemoteSession, in sessions: [RemoteSession]) -> String? {
        Chains(sessions).runKey(of: session)
    }

    /// The ids of the sessions, among `sessions`, that belong to one of these Runs: the Runs themselves and
    /// their forks. The fork chains are walked once for the whole list.
    public static func sessionIDs(ofRuns runIDs: Set<String>, in sessions: [RemoteSession]) -> Set<String> {
        guard !runIDs.isEmpty else { return [] }
        let chains = Chains(sessions)
        return Set(
            sessions.lazy
                .filter { runIDs.contains($0.id) || chains.runKey(of: $0).map(runIDs.contains) == true }
                .map(\.id)
        )
    }

    /// `true` when `lhs` was active after `rhs`. Sessions without a date count as the oldest; ties go to the
    /// greater id, so the choice is stable.
    static func isMoreRecent(_ lhs: RemoteSession, than rhs: RemoteSession) -> Bool {
        switch (lhs.lastActive ?? lhs.startedAt, rhs.lastActive ?? rhs.startedAt) {
        case let (left?, right?) where left != right:
            left > right
        case (_?, nil):
            true
        case (nil, _?):
            false
        default:
            lhs.id > rhs.id
        }
    }

    /// The fork chains of a set of sessions, by id.
    private struct Chains {
        let byID: [String: RemoteSession]

        init(_ sessions: [RemoteSession]) {
            byID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        }

        /// The id shared by every session of the Run `session` belongs to, or `nil` when it is not a
        /// Run: the oldest ancestor in the set, or the id of its parent when that parent is not loaded
        /// (so that sibling forks of a run not loaded still collapse).
        func runKey(of session: RemoteSession) -> String? {
            var chain = [session]
            var visited: Set<String> = [session.id]
            while let parentID = chain.last?.parentSessionID, let parent = byID[parentID],
                  visited.insert(parentID).inserted {
                chain.append(parent)
            }
            guard chain.contains(where: \.isRunOnItsOwn) else { return nil }
            let oldest = chain[chain.count - 1]
            return oldest.parentSessionID.flatMap { byID[$0] == nil ? $0 : nil } ?? oldest.id
        }
    }
}

extension RemoteSession {
    /// Whether this session alone shows it is a Run: a cron session, or a fork whose first message is the
    /// cron prompt (a fork copies the messages of the run).
    public var isRunOnItsOwn: Bool {
        source == Self.cronSource || (parentSessionID != nil && ScheduledTask.isCronPrompt(preview))
    }

    /// The preview to show for this session: `ScheduledTask.placeholderPreview` instead of the cron prompt, since
    /// the Run's text (the first reply) is not in the list.
    public var displayPreview: String? {
        ScheduledTask.isCronPrompt(preview) ? ScheduledTask.placeholderPreview : preview
    }
}

extension RemoteSession {
    /// This fork, with what it shares with `original` filled in when the instance's answer left it out: the parent
    /// id and the preview (a fork copies the messages, cron prompt included). Lets a Run's first fork show
    /// as the Run before the list is reloaded.
    func filling(forkOf original: RemoteSession) -> RemoteSession {
        guard original.isRunOnItsOwn, parentSessionID == nil || preview == nil else { return self }
        return RemoteSession(
            id: id, title: title, startedAt: startedAt, lastActive: lastActive, pinned: pinned, source: source,
            parentSessionID: parentSessionID ?? original.id, preview: preview ?? original.preview
        )
    }
}

extension String {
    /// The title without the ` #<n>` the instance appends to a fork's title.
    var withoutForkNumber: String {
        guard let hash = range(of: " #", options: .backwards) else { return self }
        let number = self[hash.upperBound...]
        guard !number.isEmpty, number.allSatisfy(\.isASCII), number.allSatisfy(\.isNumber) else { return self }
        return String(self[..<hash.lowerBound])
    }
}
