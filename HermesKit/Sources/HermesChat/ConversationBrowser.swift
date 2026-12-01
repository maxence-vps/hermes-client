import Foundation
import HermesAPI

#if !os(Linux)
    import Observation
#endif

/// The title shown for a conversation the instance has not named yet.
public enum ConversationTitle {
    public static let placeholder = "New conversation"
}

/// What the navigation shows: a project, a conversation, the list of the recurring Scheduled Tasks, or one of
/// them.
public enum SidebarItem: Hashable, Sendable {
    case project(String)
    case session(String)
    case scheduledTasks
    case scheduledTask(String)
}

/// The conversation list, the projects, and what is open: a conversation or a project.
///
/// Every conversation is a session stored on the Hermes instance: a new one is created there, and the
/// instance keeps its messages and title. The app keeps no copy.
///
/// A session created here and left before any message is sent is deleted from the instance, so an
/// abandoned "New conversation" does not stay in the list.
///
/// With a sidecar, `projects` holds the Projects. A conversation in a project is left out of `recentSessions`
/// while the projects are loaded; if they cannot be loaded, every conversation shows in it.
///
/// With a sidecar, `scheduledTasks` holds the recurring Scheduled Tasks. The Runs grouped under one are left
/// out of `recentSessions` too, even once replied to; `groupedRunSessions` holds them.
///
/// `@Observable` is applied on Apple platforms, see `RemoteSessionList` for why it is left out on Linux.
@MainActor
#if !os(Linux)
    @Observable
#endif
public final class ConversationBrowser {
    /// The open session.
    public private(set) var openedRemote: RemoteTranscript?
    public let remoteSessions: RemoteSessionList
    /// The projects of the sidecar, or `nil` without a sidecar: the app then has no projects.
    public let projects: ProjectList?
    /// The recurring Scheduled Tasks of the sidecar, or `nil` without a sidecar.
    public let scheduledTasks: ScheduledTaskList?
    /// The open project, or `nil`.
    public private(set) var openedProjectID: String?
    /// The two parts of the app: the conversations (projects and Recents), and the recurring Scheduled Tasks.
    /// A tab each on iPhone, two contents of the sidebar elsewhere.
    public enum Section: Hashable, Sendable {
        case conversations
        case scheduledTasks
    }

    /// The part of the app in front. The open conversation belongs to it: a Run opened from its task shows
    /// over that task, any other conversation over the list or its project.
    public private(set) var section: Section = .conversations
    /// The recurring Scheduled Task whose screen is open, or `nil`.
    public private(set) var openedTaskID: String?
    /// `true` while a new session is being created on the instance.
    public private(set) var isCreating = false
    /// Why the last change of project membership failed, for an alert that does not block the chat. `nil` once
    /// dismissed (`dismissProjectNotice()`).
    public private(set) var projectNotice: String?
    /// What deleting a Scheduled Task left behind (Runs that could not be deleted), for an alert shown once the
    /// task's screen has closed. `nil` once dismissed (`dismissTaskNotice()`).
    public private(set) var taskNotice: String?

    private let sidecar: (any TurnStreaming)?
    /// Sessions created here in which no message was sent yet.
    private var unsentSessionIDs: Set<String> = []
    /// Sessions currently streaming a turn on the remote sidecar.
    public private(set) var streamingSessionIDs: Set<String> = []
    /// Sessions left while a reply was streaming. Without a sidecar the reply exists only in the transcript
    /// that sent the message: the instance offers no way to attach to a turn already running, so opening the
    /// session again shows that transcript instead of a page read from the instance. With a sidecar a new
    /// transcript could attach to the turn, but keeping this one keeps the reply without a round trip.
    private var liveTranscripts: [RemoteTranscript] = []

    /// `projects` is `nil` without a sidecar.
    public init(
        remoteSessions: RemoteSessionList,
        projects: ProjectList? = nil,
        scheduledTasks: ScheduledTaskList? = nil,
        sidecar: (any TurnStreaming)? = nil
    ) {
        self.remoteSessions = remoteSessions
        self.projects = projects
        self.scheduledTasks = scheduledTasks
        self.sidecar = sidecar
    }

    /// The conversations in no project, most recent activity first: the Recents of the sidebar.
    public var recentSessions: [RemoteSession] {
        let inProjects = projects?.conversationIDs ?? []
        let runs = scheduledTasks?.runConversationIDs ?? []
        let sessions = remoteSessions.recentFirst
        guard !inProjects.isEmpty || !runs.isEmpty else { return sessions }
        let grouped = ScheduledTask.sessionIDs(ofRuns: runs, in: remoteSessions.sessions)
        return sessions.filter { !inProjects.contains($0.id) && !grouped.contains($0.id) }
    }

    /// The Runs grouped under a recurring Scheduled Task, most recent activity first, each as its most recent
    /// session (the fork that holds the reply, once replied to). Left out of Recents, still found by search.
    public var groupedRunSessions: [RemoteSession] {
        guard let runs = scheduledTasks?.runConversationIDs, !runs.isEmpty else { return [] }
        let grouped = ScheduledTask.sessionIDs(ofRuns: runs, in: remoteSessions.sessions)
        return remoteSessions.recentFirst.filter { grouped.contains($0.id) }
    }

    /// Whether this conversation is a Run grouped under a recurring Scheduled Task, or a reply to one. Such a
    /// conversation has one place, under its task: it cannot be put in a project.
    public func isGroupedRun(_ session: RemoteSession) -> Bool {
        guard let runs = scheduledTasks?.runConversationIDs, !runs.isEmpty else { return false }
        return Self.isGrouped(session, runs: runs, among: remoteSessions.sessions)
    }

    /// Fetches by id the Runs of a task the loaded pages do not hold.
    public func loadRuns(of task: RecurringTask) async {
        await remoteSessions.fetchMissing(task.runs.map(\.conversationID))
    }

    private static func isGrouped(_ session: RemoteSession, runs: Set<String>, among all: [RemoteSession]) -> Bool {
        if runs.contains(session.id) { return true }
        guard let runID = ScheduledTask.runID(of: session, in: all) else { return false }
        return runs.contains(runID)
    }

    /// The open project, or `nil`.
    public var openedProject: Project? {
        openedProjectID.flatMap { projects?.project(id: $0) }
    }

    /// The open recurring Scheduled Task, or `nil`.
    public var openedTask: RecurringTask? {
        openedTaskID.flatMap { scheduledTasks?.task(id: $0) }
    }

    /// Brings the Scheduled Tasks in front. Without a sidecar there are none: ignored.
    public func showScheduledTasks() {
        guard scheduledTasks != nil else { return }
        section = .scheduledTasks
    }

    /// Brings the conversations in front. The open task, if any, stays open behind.
    public func showConversations() {
        section = .conversations
    }

    /// Opens the screen of a recurring Scheduled Task, closing the open conversation. An id missing from the
    /// tasks is ignored.
    public func openTask(_ taskID: String) {
        guard scheduledTasks?.task(id: taskID) != nil else { return }
        section = .scheduledTasks
        guard openedTaskID != taskID else { return }
        closeOpened()
        openedTaskID = taskID
    }

    /// Closes the open task's screen and keeps the rest: back from a task to the list of tasks.
    public func closeTask() {
        openedTaskID = nil
    }

    /// The session to show for a Run: its most recent one (the fork that holds the reply, once replied to).
    /// `nil` while the loaded pages do not hold it (see `loadRuns(of:)`), or once it is gone from the instance.
    public func session(for run: TaskRun) -> RemoteSession? {
        let known = remoteSessions.sessions(withIDs: [run.conversationID])
        let latestID = remoteSessions.latestSessionID(ofRun: run.conversationID)
        return remoteSessions.sessions(withIDs: [latestID]).first ?? known.first
    }

    /// Reloads the recurring Scheduled Tasks alone: when their screen shows, or the app comes back in front.
    public func reloadScheduledTasks() async {
        await scheduledTasks?.reload()
        syncOpenedTask()
    }

    /// Creates a session on the instance and opens it.
    ///
    /// With a `projectID`, the session is put in that project before it opens, and opens over the project
    /// screen. If that fails, it still opens, outside any project (it is in Recents), and `projectNotice` says
    /// why. Without one, it opens outside any project and the open project closes.
    ///
    /// With a `draft`, the composer starts with that text; nothing is sent until the user sends it.
    @discardableResult
    public func createConversation(
        inProject projectID: String? = nil, draft: String? = nil
    ) async throws -> RemoteSession {
        isCreating = true
        defer { isCreating = false }
        let session = try await remoteSessions.create()
        unsentSessionIDs.insert(session.id)
        var keptProjectID: String?
        if let projectID, let projects {
            do {
                try await projects.attach(session.id, to: projectID)
                keptProjectID = projectID
            } catch {
                projectNotice = "The conversation could not be added to the project. \(Self.reason(error))"
            }
        }
        closeOpened()
        openedProjectID = keptProjectID
        section = .conversations
        let transcript = remoteSessions.transcript(for: session)
        transcript.markEmpty()
        if let draft {
            transcript.suggestDraft(draft)
        }
        watch(transcript)
        openedRemote = transcript
        return session
    }

    /// Opens a new conversation, among the conversations, whose composer holds the start of a request for a
    /// recurring Scheduled Task. The agent creates the task from the message the user sends.
    @discardableResult
    public func startScheduledTaskConversation() async throws -> RemoteSession {
        try await createConversation(draft: ScheduledTask.newTaskDraft)
    }

    /// Deletes a recurring Scheduled Task and its Runs on the instance, closes its screen, and reloads the
    /// conversations (the Runs that could not be deleted are back in Recents). Throws `ScheduledTaskError`; a
    /// task already gone closes its screen too.
    @discardableResult
    public func deleteTask(_ taskID: String) async throws -> ScheduledTaskDeletion {
        guard let scheduledTasks else { throw ScheduledTaskError.taskNotFound }
        defer {
            if openedTaskID == taskID, scheduledTasks.task(id: taskID) == nil {
                openedTaskID = nil
            }
        }
        if let openedRemote, section == .scheduledTasks, openedTaskID == taskID {
            openedRemote.stop()
            self.openedRemote = nil
        }
        let deletion = try await scheduledTasks.delete(taskID)
        if deletion.runsNotDeleted > 0 {
            let runs = deletion.runsNotDeleted == 1 ? "1 Run" : "\(deletion.runsNotDeleted) Runs"
            taskNotice = "The task is deleted, but \(runs) could not be: they are back in Recents."
        }
        await remoteSessions.reload()
        return deletion
    }

    /// Clears `taskNotice` once the alert is dismissed.
    public func dismissTaskNotice() {
        taskNotice = nil
    }

    /// Deletes one Run of a recurring Scheduled Task: its session and the conversations made by replying to it
    /// (its forks), so that it does not come back as an older version of itself. The task and its other Runs
    /// stay.
    public func deleteRun(_ run: TaskRun) async throws {
        let all = remoteSessions.sessions
        let forks = all.filter {
            $0.id != run.conversationID && ScheduledTask.runID(of: $0, in: all) == run.conversationID
        }
        for fork in forks {
            try await deleteSession(fork.id)
        }
        do {
            try await deleteSession(run.conversationID)
        } catch let error as HermesAPIError where error == .notFound {
            // Already gone from the instance: only the task still named it.
        }
        scheduledTasks?.forgetRun(run.conversationID)
    }

    /// Shows an empty conversation in no project, for a link into the app (the widget). The open conversation
    /// is kept when it is one created here, still without a message and in no project, so that following the
    /// link again does not create another session. Does nothing while a conversation is being created.
    public func showNewConversation() async throws {
        guard !isCreating else { return }
        if openedProjectID == nil, let transcript = openedRemote, !transcript.hasSent,
           unsentSessionIDs.contains(transcript.activeSessionID) {
            return
        }
        _ = try await createConversation()
    }

    /// Opens a session. Selecting the open one again keeps its transcript, including a reply in progress.
    /// A session left while its reply was streaming opens on the same transcript, with the reply still arriving.
    ///
    /// With a `projectID`, the conversation opens over that project's screen, which stays selected in the
    /// sidebar. Without one, the open project closes. With a `taskID` (a Run opened from its task), it opens
    /// over that task's screen, in the Scheduled Tasks, and the open project is left as it is.
    public func openRemote(_ session: RemoteSession, inProject projectID: String? = nil, inTask taskID: String? = nil) {
        place(inProject: projectID, inTask: taskID)
        // After a fork the sidebar row carries the fork's id, which is the transcript's active session.
        if let openedRemote, openedRemote.sessionID == session.id || openedRemote.activeSessionID == session.id {
            return
        }
        closeOpened()
        if let index = liveTranscripts.firstIndex(where: {
            $0.sessionID == session.id || $0.activeSessionID == session.id
        }) {
            // Not loaded again: the page would replace the lines, the reply being streamed included.
            openedRemote = liveTranscripts.remove(at: index)
            return
        }
        let transcript = remoteSessions.transcript(for: session)
        watch(transcript)
        openedRemote = transcript
        // Loaded from here, not only from the view: on iOS 27 the detail view of a collapsed split view
        // can miss its `.task`, or have it cancelled at once, and the transcript would stay empty.
        Task { await transcript.load() }
    }

    /// The id of the open session's row. After a fork the row carries the fork's id, the transcript's
    /// active session.
    public var selectedSessionID: String? {
        openedRemote?.activeSessionID
    }

    /// What the sidebar shows selected: the open project, else the open conversation.
    public var selection: SidebarItem? {
        if let openedProjectID {
            return .project(openedProjectID)
        }
        return selectedSessionID.map { .session($0) }
    }

    /// Opens what the sidebar selected, or closes everything with `nil`.
    public func select(_ item: SidebarItem?) {
        switch item {
        case .project(let projectID):
            openProject(projectID)
        case .session(let sessionID):
            selectSession(sessionID)
        case .scheduledTasks:
            showScheduledTasks()
        case .scheduledTask(let taskID):
            openTask(taskID)
        case nil:
            openedProjectID = nil
            closeOpened()
        }
    }

    /// Opens a project, closing the open conversation. An id missing from the projects is ignored.
    public func openProject(_ projectID: String) {
        guard projects?.project(id: projectID) != nil else { return }
        guard openedProjectID != projectID else { return }
        closeOpened()
        openedProjectID = projectID
    }

    /// Closes the open conversation and keeps the open project: back from a chat to its project screen.
    public func closeConversation() {
        closeOpened()
    }

    /// Closes the open project and keeps the open conversation: back from a project screen to the list.
    public func closeProject() {
        openedProjectID = nil
    }

    /// `true` when the open conversation is the session with this id, or a fork of it.
    public func isOpen(_ sessionID: String) -> Bool {
        guard let openedRemote else { return false }
        return openedRemote.sessionID == sessionID || openedRemote.activeSessionID == sessionID
    }

    /// Opens the known session with this id (from the loaded pages, or fetched for a project), over the
    /// project with `projectID` if any. Returns `false`, and changes nothing, for an id not known yet.
    @discardableResult
    public func openSession(
        _ sessionID: String, inProject projectID: String? = nil, inTask taskID: String? = nil
    ) -> Bool {
        if isOpen(sessionID) {
            place(inProject: projectID, inTask: taskID)
            return true
        }
        guard let session = remoteSessions.sessions(withIDs: [sessionID]).first else { return false }
        openRemote(session, inProject: projectID, inTask: taskID)
        return true
    }

    /// Says over what the conversation being opened shows: a task's screen, a project's, or the list.
    private func place(inProject projectID: String?, inTask taskID: String?) {
        if let taskID, scheduledTasks?.task(id: taskID) != nil {
            openedTaskID = taskID
            section = .scheduledTasks
            return
        }
        section = .conversations
        openedProjectID = projectID.flatMap { projects?.project(id: $0) != nil ? $0 : nil }
    }

    /// Opens the session with this id for a link into the app (a tapped notification), over its project if it
    /// is in one. After a cold start the loaded pages may not hold it yet: it is then fetched first. Returns
    /// `false`, and changes nothing, when the instance does not have it or cannot be reached.
    @discardableResult
    ///
    /// A notification names the Run of a Scheduled Task: once the run was answered, its most recent fork, which holds
    /// the answer, opens instead (when the loaded pages hold it; after a cold start the first page is loaded
    /// first).
    ///
    /// The Run of a recurring Scheduled Task opens over its task's screen, so that going back leads to the
    /// task's other Runs. The tasks are loaded first when they are not, or do not hold this Run yet (it just
    /// ended).
    public func openLinkedSession(_ sessionID: String) async -> Bool {
        if remoteSessions.state == .idle {
            await remoteSessions.reload()
        }
        if let scheduledTasks, scheduledTasks.task(containingRun: sessionID) == nil,
           scheduledTasks.availability == .unknown || scheduledTasks.availability == .available {
            await scheduledTasks.reload()
        }
        let taskID = scheduledTasks?.task(containingRun: sessionID)?.id
        let sessionID = remoteSessions.latestSessionID(ofRun: sessionID)
        if !isOpen(sessionID), remoteSessions.sessions(withIDs: [sessionID]).isEmpty {
            await remoteSessions.fetchMissing([sessionID])
        }
        return openSession(
            sessionID, inProject: taskID == nil ? projects?.project(containing: sessionID)?.id : nil, inTask: taskID
        )
    }

    /// Clears `projectNotice` once the alert is dismissed.
    public func dismissProjectNotice() {
        projectNotice = nil
    }

    /// The conversations of a project, most recent activity first. Those not fetched yet are missing until
    /// `loadConversations(in:)` ends; orphans (gone from the instance) are left out.
    public func conversations(in project: Project) -> [RemoteSession] {
        remoteSessions.sessions(withIDs: project.conversationIDs)
    }

    /// Fetches by id the conversations of a project the loaded pages do not hold.
    public func loadConversations(in project: Project) async {
        await remoteSessions.fetchMissing(project.conversationIDs)
    }

    /// Opens the session with this id from the list, or closes the open one with `nil`. An id missing
    /// from the list is ignored.
    public func selectSession(_ sessionID: String?) {
        guard let sessionID else {
            openedProjectID = nil
            closeOpened()
            return
        }
        if let session = remoteSessions.sessions.first(where: { $0.id == sessionID }) {
            openRemote(session)
        }
    }

    /// Reloads the session list and the projects, then gives the open conversation its new title, if the
    /// instance named it. A project that is gone from the sidecar closes. Checks which sessions have active streams.
    public func reloadSessions() async {
        async let projectsReloaded: Void = reloadProjects()
        async let tasksReloaded: Void = reloadScheduledTasks()
        await remoteSessions.reload()
        await projectsReloaded
        await tasksReloaded
        syncOpenedTitle()
        syncOpenedProject()
        syncOpenedTask()
        await checkActiveStreams()
    }

    /// Whether the conversation is currently streaming a turn (locally or on the remote sidecar).
    public func isStreaming(_ sessionID: String) -> Bool {
        if streamingSessionIDs.contains(sessionID) { return true }
        if let openedRemote,
           openedRemote.sessionID == sessionID || openedRemote.activeSessionID == sessionID,
           openedRemote.isSending
        {
            return true
        }
        return liveTranscripts.contains {
            ($0.sessionID == sessionID || $0.activeSessionID == sessionID) && $0.isSending
        }
    }

    /// Polls the active stream status for visible sessions from the sidecar.
    public func checkActiveStreams() async {
        guard let sidecar else { return }
        let ids = remoteSessions.sessions.map(\.id)
        for id in ids.prefix(25) {
            if let status = try? await sidecar.activeStreamStatus(sessionID: id), status.isActive {
                streamingSessionIDs.insert(id)
            } else {
                streamingSessionIDs.remove(id)
            }
        }
    }

    /// Creates a project on the sidecar and opens it. Throws `ProjectError`, for example `nameTaken` or
    /// `invalidName`. Without a sidecar there are no projects: throws `ProjectError.projectNotFound`.
    @discardableResult
    public func createProject(named name: String) async throws -> Project {
        guard let projects else { throw ProjectError.projectNotFound }
        let project = try await projects.create(name: name)
        openProject(project.id)
        return project
    }

    /// Renames a project on the sidecar.
    public func renameProject(_ projectID: String, to name: String) async throws {
        guard let projects else { throw ProjectError.projectNotFound }
        try await projects.rename(projectID, to: name)
    }

    /// Deletes a project on the sidecar, and closes it if it is open. Its conversations stay on the instance
    /// and show in Recents again.
    public func deleteProject(_ projectID: String) async throws {
        guard let projects else { throw ProjectError.projectNotFound }
        defer { syncOpenedProject() }
        try await projects.delete(projectID)
    }

    /// Attaches a repository to a project on the sidecar. Throws `ProjectError`.
    @discardableResult
    public func attachRepository(url: String, to projectID: String) async throws -> ProjectRepository {
        guard let projects else { throw ProjectError.projectNotFound }
        return try await projects.attachRepository(url: url, to: projectID)
    }

    /// Detaches a repository from a project on the sidecar. Throws `ProjectError`.
    public func detachRepository(_ repositoryID: String, from projectID: String) async throws {
        guard let projects else { throw ProjectError.projectNotFound }
        try await projects.detachRepository(repositoryID, from: projectID)
    }

    /// Renames a session on the instance. A blank title is ignored.
    public func renameSession(_ sessionID: String, to title: String) async throws {
        try await remoteSessions.rename(sessionID, to: title)
        syncOpenedTitle()
    }

    /// Deletes a session on the instance. The open one is stopped and closed first.
    public func deleteSession(_ sessionID: String) async throws {
        let isOpen = openedRemote.map { $0.sessionID == sessionID || $0.activeSessionID == sessionID } ?? false
        if isOpen {
            openedRemote?.stop()
        }
        if let index = liveTranscripts.firstIndex(where: {
            $0.sessionID == sessionID || $0.activeSessionID == sessionID
        }) {
            liveTranscripts.remove(at: index).stop()
        }
        try await remoteSessions.delete(sessionID)
        unsentSessionIDs.remove(sessionID)
        if isOpen {
            openedRemote = nil
        }
        scheduledTasks?.forgetRun(sessionID)
        await detachFromProject(sessionID)
    }

    // MARK: Private

    /// Closes the open conversation. A session created here and left without a message is deleted. One
    /// left while a reply streams is kept; kept transcripts whose reply ended are dropped, the instance
    /// holds all of their messages.
    private func closeOpened() {
        defer { liveTranscripts.removeAll { !$0.isSending } }
        guard let transcript = openedRemote else { return }
        openedRemote = nil
        if transcript.isSending, !liveTranscripts.contains(where: { $0 === transcript }) {
            liveTranscripts.append(transcript)
        }
        let sessionID = transcript.activeSessionID
        guard unsentSessionIDs.remove(sessionID) != nil, !transcript.hasSent else { return }
        Task {
            guard (try? await remoteSessions.delete(sessionID)) != nil else { return }
            await detachFromProject(sessionID)
        }
    }

    /// Takes a session deleted on the instance out of its project, so the project no longer names it. Best
    /// effort and silent: a project that still names it shows nothing for it, the instance answers `404`.
    private func detachFromProject(_ sessionID: String) async {
        guard let projects, let project = projects.project(containing: sessionID) else { return }
        try? await projects.detach(sessionID, from: project.id)
    }

    /// The sidecar knows conversations by session id only. When a session created elsewhere is forked to take
    /// a message, the fork goes in the original's project and the original leaves it. The message is sent
    /// whatever happens; a failed attach only sets `projectNotice`, a failed detach is ignored.
    private func carryProjectMembership(from originalID: String, to forkID: String) {
        guard let projects, let project = projects.project(containing: originalID) else { return }
        Task {
            do {
                try await projects.attach(forkID, to: project.id)
            } catch {
                projectNotice = "The conversation continues outside “\(project.name)”: it could not be kept in the "
                    + "project. \(Self.reason(error))"
                return
            }
            try? await projects.detach(originalID, from: project.id)
        }
    }

    /// Follows a reply: once it ends, the session is no longer unsent, and the list is reloaded so that the
    /// row moves up and shows the title the instance may have given it.
    private func watch(_ transcript: RemoteTranscript) {
        let onFork = transcript.onFork
        let originalID = transcript.sessionID
        transcript.onFork = { [weak self] fork in
            onFork?(fork)
            self?.carryProjectMembership(from: originalID, to: fork.id)
        }
        transcript.onReplyEnded = { [weak self, weak transcript] in
            guard let self, let transcript else { return }
            unsentSessionIDs.remove(transcript.activeSessionID)
            streamingSessionIDs.remove(transcript.sessionID)
            streamingSessionIDs.remove(transcript.activeSessionID)
            Task { await self.reloadSessions() }
        }
        transcript.onStreamingChanged = { [weak self, weak transcript] isStreaming in
            guard let self, let transcript else { return }
            if isStreaming {
                streamingSessionIDs.insert(transcript.sessionID)
                streamingSessionIDs.insert(transcript.activeSessionID)
            } else {
                streamingSessionIDs.remove(transcript.sessionID)
                streamingSessionIDs.remove(transcript.activeSessionID)
            }
        }
    }

    private static func reason(_ error: any Error) -> String {
        ProjectError.from(error).errorDescription ?? "The request failed."
    }

    private func reloadProjects() async {
        await projects?.reload()
    }

    /// Closes the open project once the sidecar no longer lists it (deleted here or elsewhere). Kept while the
    /// projects cannot be loaded: it may come back.
    private func syncOpenedProject() {
        guard let openedProjectID, let projects, projects.state == .loaded,
              projects.project(id: openedProjectID) == nil
        else { return }
        self.openedProjectID = nil
    }

    /// Closes the open task's screen once the sidecar no longer lists the task (deleted here or elsewhere).
    /// Kept while the tasks cannot be loaded: it may come back.
    private func syncOpenedTask() {
        guard let openedTaskID, let scheduledTasks, scheduledTasks.state == .loaded,
              scheduledTasks.task(id: openedTaskID) == nil
        else { return }
        self.openedTaskID = nil
    }

    private func syncOpenedTitle() {
        guard let openedRemote,
              let session = remoteSessions.sessions.first(where: { $0.id == openedRemote.activeSessionID })
        else { return }
        openedRemote.update(from: session)
    }
}
