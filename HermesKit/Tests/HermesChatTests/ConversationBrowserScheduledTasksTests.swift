import Foundation
import HermesAPI
import Testing

@testable import HermesChat

@MainActor
@Suite("ConversationBrowser scheduled tasks")
struct ConversationBrowserScheduledTasksTests {
    private static let cronPrompt = "[IMPORTANT: You are running as a scheduled cron job. DELIVERY: …]\n\nSummarise"

    private static func at(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSince1970: seconds)
    }

    /// A normal conversation, two Runs of the recurring task (the first one replied to, so forked), a Run made
    /// before the sidecar grouped anything, and the Run of a one-off task created outside the app.
    private static let sessions = [
        RemoteSession(id: "chat", title: "Alpha", lastActive: at(900), source: "api_server"),
        RemoteSession(id: "run2", title: "Morning mail · Dec 02", lastActive: at(800), source: "cron", preview: cronPrompt),
        RemoteSession(
            id: "fork1", title: "Morning mail · Dec 01 #2", lastActive: at(700), source: "api_server",
            parentSessionID: "run1", preview: cronPrompt
        ),
        RemoteSession(id: "run1", title: "Morning mail · Dec 01", lastActive: at(600), source: "cron", preview: cronPrompt),
        RemoteSession(id: "old", title: "Morning mail · Nov 20", lastActive: at(500), source: "cron", preview: cronPrompt),
        RemoteSession(id: "once", title: "Reminder · Dec 01", lastActive: at(400), source: "cron", preview: cronPrompt),
    ]

    private static let mail = RecurringTask(
        id: "mail", name: "Morning mail",
        runs: [TaskRun(conversationID: "run2"), TaskRun(conversationID: "run1")]
    )

    private func makeBrowser(
        store: FakeScheduledTaskStore? = FakeScheduledTaskStore(tasks: [mail]),
        cache: FakeRunGroupingCache = FakeRunGroupingCache(),
        projects: FakeProjectStore? = nil
    ) -> ConversationBrowser {
        ConversationBrowser(
            remoteSessions: RemoteSessionList(source: FakeInstance(sessions: Self.sessions)),
            projects: projects.map { ProjectList(store: $0) },
            scheduledTasks: store.map { ScheduledTaskList(store: $0, cache: cache) }
        )
    }

    @Test("the Runs of a recurring task leave Recents, replied ones included; other Runs stay")
    func recents() async {
        let browser = makeBrowser()

        await browser.reloadSessions()

        #expect(browser.scheduledTasks?.state == .loaded)
        #expect(browser.recentSessions.map(\.id) == ["chat", "old", "once"])
        // Each Run as its most recent session: the fork that holds the reply.
        #expect(browser.groupedRunSessions.map(\.id) == ["run2", "fork1"])
    }

    @Test("each Run shows as its most recent session: the fork that holds the reply, once replied to")
    func runSessions() async throws {
        let browser = makeBrowser()
        await browser.reloadSessions()
        let task = try #require(browser.scheduledTasks?.task(id: "mail"))

        #expect(task.runs.map { browser.session(for: $0)?.id } == ["run2", "fork1"])
    }

    @Test("a grouped Run and the reply to it cannot go in a project; other conversations can")
    func groupedRun() async throws {
        let browser = makeBrowser()
        await browser.reloadSessions()
        let byID = Dictionary(uniqueKeysWithValues: Self.sessions.map { ($0.id, $0) })

        #expect(browser.isGroupedRun(try #require(byID["run2"])))
        #expect(browser.isGroupedRun(try #require(byID["fork1"])))
        #expect(!browser.isGroupedRun(try #require(byID["old"])))
        #expect(!browser.isGroupedRun(try #require(byID["chat"])))
    }

    @Test("without a sidecar nothing changes: every conversation is in Recents, each Run once")
    func noSidecar() async {
        let browser = makeBrowser(store: nil)
        await browser.reloadSessions()

        #expect(browser.scheduledTasks == nil)
        #expect(browser.recentSessions.map(\.id) == ["chat", "run2", "fork1", "old", "once"])
        #expect(browser.groupedRunSessions.isEmpty)
    }

    @Test("a sidecar that cannot serve the tasks leaves every Run in Recents")
    func unavailable() async {
        let store = FakeScheduledTaskStore(tasks: [Self.mail])
        await store.fail("list", with: .sidecarTooOld)
        let browser = makeBrowser(store: store, cache: FakeRunGroupingCache(["run2", "run1"]))

        await browser.reloadSessions()

        #expect(browser.recentSessions.map(\.id) == ["chat", "run2", "fork1", "old", "once"])
    }

    @Test("at launch, the Runs grouped last time are already out of Recents before the tasks are loaded")
    func rememberedGrouping() async {
        let store = FakeScheduledTaskStore(tasks: [Self.mail])
        await store.fail("list", with: .api(.network))
        let browser = makeBrowser(store: store, cache: FakeRunGroupingCache(["run2", "run1"]))

        await browser.reloadSessions()

        #expect(browser.scheduledTasks?.hasLoaded == false)
        #expect(browser.recentSessions.map(\.id) == ["chat", "old", "once"])
    }

    @Test("Recents leaves out both the conversations in a project and the grouped Runs")
    func withProjects() async {
        let projects = FakeProjectStore(projects: [Project(id: "p1", name: "Hermes", conversationIDs: ["chat"])])
        let browser = makeBrowser(projects: projects)

        await browser.reloadSessions()

        #expect(browser.recentSessions.map(\.id) == ["old", "once"])
    }
}

@MainActor
@Suite("ConversationBrowser scheduled task navigation")
struct ConversationBrowserTaskNavigationTests {
    private static let cronPrompt = "[IMPORTANT: You are running as a scheduled cron job. DELIVERY: …]\n\nSummarise"

    private static let sessions = [
        RemoteSession(id: "chat", title: "Alpha", lastActive: Date(timeIntervalSince1970: 900), source: "api_server"),
        RemoteSession(
            id: "fork1", title: "Morning mail #2", lastActive: Date(timeIntervalSince1970: 700), source: "api_server",
            parentSessionID: "run1", preview: cronPrompt
        ),
        RemoteSession(id: "run1", title: "Morning mail", lastActive: Date(timeIntervalSince1970: 600), source: "cron", preview: cronPrompt),
    ]

    private static let mail = RecurringTask(id: "mail", name: "Morning mail", runs: [TaskRun(conversationID: "run1")])

    private func makeBrowser(
        store: FakeScheduledTaskStore = FakeScheduledTaskStore(tasks: [mail])
    ) -> ConversationBrowser {
        ConversationBrowser(
            remoteSessions: RemoteSessionList(source: FakeInstance(sessions: Self.sessions)),
            projects: ProjectList(store: FakeProjectStore(projects: [Project(id: "p1", name: "Hermes")])),
            scheduledTasks: ScheduledTaskList(store: store, cache: FakeRunGroupingCache())
        )
    }

    @Test("the conversations are in front at first; showing the Scheduled Tasks brings them in front")
    func sections() async {
        let browser = makeBrowser()
        await browser.reloadSessions()
        #expect(browser.section == .conversations)

        browser.showScheduledTasks()
        #expect(browser.section == .scheduledTasks)
        browser.showConversations()
        #expect(browser.section == .conversations)
    }

    @Test("without a sidecar there are no Scheduled Tasks to show")
    func noSidecar() {
        let browser = ConversationBrowser(remoteSessions: RemoteSessionList(source: FakeInstance(sessions: [])))
        browser.showScheduledTasks()
        browser.select(.scheduledTask("mail"))
        #expect(browser.section == .conversations)
        #expect(browser.openedTaskID == nil)
    }

    @Test("opening a task shows its screen in the Scheduled Tasks and closes the open conversation")
    func openTask() async {
        let browser = makeBrowser()
        await browser.reloadSessions()
        browser.select(.session("chat"))

        browser.openTask("mail")

        #expect(browser.section == .scheduledTasks)
        #expect(browser.openedTaskID == "mail")
        #expect(browser.openedTask?.name == "Morning mail")
        #expect(browser.openedRemote == nil)

        browser.openTask("unknown")
        #expect(browser.openedTaskID == "mail")
        browser.closeTask()
        #expect(browser.openedTaskID == nil)
        #expect(browser.section == .scheduledTasks)
    }

    @Test("a Run opened from its task shows over the task, as its most recent session")
    func openRun() async throws {
        let browser = makeBrowser()
        await browser.reloadSessions()
        let task = try #require(browser.scheduledTasks?.task(id: "mail"))
        let run = try #require(task.runs.first)
        let session = try #require(browser.session(for: run))
        #expect(session.id == "fork1")

        browser.openTask("mail")
        browser.openRemote(session, inTask: "mail")

        #expect(browser.section == .scheduledTasks)
        #expect(browser.openedTaskID == "mail")
        #expect(browser.selectedSessionID == "fork1")

        // Back to the task's Runs.
        browser.closeConversation()
        #expect(browser.openedTaskID == "mail")
        #expect(browser.openedRemote == nil)
    }

    @Test("opening an ordinary conversation brings the conversations back in front and keeps the open project")
    func openConversation() async {
        let browser = makeBrowser()
        await browser.reloadSessions()
        browser.openTask("mail")

        #expect(browser.openSession("chat", inProject: "p1"))

        #expect(browser.section == .conversations)
        #expect(browser.openedProjectID == "p1")
        // The task stays open behind, for when the Scheduled Tasks come back in front.
        #expect(browser.openedTaskID == "mail")
    }

    @Test("the notification of a Run opens it inside its task, as the fork that holds the reply")
    func linkedRun() async {
        let browser = makeBrowser()

        #expect(await browser.openLinkedSession("run1"))

        #expect(browser.section == .scheduledTasks)
        #expect(browser.openedTaskID == "mail")
        #expect(browser.selectedSessionID == "fork1")
    }

    @Test("the notification of a Run that belongs to no task opens it among the conversations")
    func linkedOtherRun() async {
        let browser = makeBrowser(store: FakeScheduledTaskStore(tasks: []))

        #expect(await browser.openLinkedSession("run1"))

        #expect(browser.section == .conversations)
        #expect(browser.openedTaskID == nil)
        #expect(browser.selectedSessionID == "fork1")
    }

    @Test("the open task's screen closes once the sidecar no longer lists the task")
    func taskGone() async {
        let store = FakeScheduledTaskStore(tasks: [Self.mail])
        let browser = makeBrowser(store: store)
        await browser.reloadSessions()
        browser.openTask("mail")

        await store.set([])
        await browser.reloadScheduledTasks()

        #expect(browser.openedTaskID == nil)
    }

    @Test("a new conversation goes to the conversations")
    func newConversation() async throws {
        let browser = makeBrowser()
        await browser.reloadSessions()
        browser.showScheduledTasks()

        try await browser.createConversation()

        #expect(browser.section == .conversations)
    }
}

@MainActor
@Suite("ConversationBrowser managing scheduled tasks")
struct ConversationBrowserTaskManagingTests {
    private static let cronPrompt = "[IMPORTANT: You are running as a scheduled cron job. DELIVERY: …]\n\nSummarise"

    private static let sessions = [
        RemoteSession(id: "chat", title: "Alpha", lastActive: Date(timeIntervalSince1970: 900), source: "api_server"),
        RemoteSession(id: "run2", title: "Morning mail", lastActive: Date(timeIntervalSince1970: 800), source: "cron", preview: cronPrompt),
        RemoteSession(
            id: "fork1", title: "Morning mail #2", lastActive: Date(timeIntervalSince1970: 700), source: "api_server",
            parentSessionID: "run1", preview: cronPrompt
        ),
        RemoteSession(id: "run1", title: "Morning mail", lastActive: Date(timeIntervalSince1970: 600), source: "cron", preview: cronPrompt),
    ]

    private static let mail = RecurringTask(
        id: "mail", name: "Morning mail", runs: [TaskRun(conversationID: "run2"), TaskRun(conversationID: "run1")]
    )

    private func makeBrowser() -> (ConversationBrowser, FakeInstance, FakeScheduledTaskStore) {
        let instance = FakeInstance(sessions: Self.sessions)
        let store = FakeScheduledTaskStore(tasks: [Self.mail])
        let browser = ConversationBrowser(
            remoteSessions: RemoteSessionList(source: instance),
            scheduledTasks: ScheduledTaskList(store: store, cache: FakeRunGroupingCache())
        )
        return (browser, instance, store)
    }

    @Test("a new task starts as a conversation whose composer holds the start of the request")
    func newTask() async throws {
        let (browser, _, _) = makeBrowser()
        await browser.reloadSessions()
        browser.showScheduledTasks()

        try await browser.startScheduledTaskConversation()

        #expect(browser.section == .conversations)
        let transcript = try #require(browser.openedRemote)
        #expect(!transcript.hasSent)
        #expect(transcript.takeSuggestedDraft() == "Schedule a recurring task: ")
        // Taken once: coming back to the conversation does not put it in the composer again.
        #expect(transcript.takeSuggestedDraft() == nil)
    }

    @Test("deleting a single Run deletes its session and the replies to it; the task and its other Runs stay")
    func deleteRun() async throws {
        let (browser, instance, _) = makeBrowser()
        await browser.reloadSessions()
        let task = try #require(browser.scheduledTasks?.task(id: "mail"))
        let run = try #require(task.runs.last)

        try await browser.deleteRun(run)

        #expect(Set(await instance.deleted) == ["fork1", "run1"])
        #expect(browser.scheduledTasks?.task(id: "mail")?.runs.map(\.conversationID) == ["run2"])
        #expect(browser.recentSessions.map(\.id) == ["chat"])
    }

    @Test("deleting a task closes its screen and its Run, and removes it from the list")
    func deleteTask() async throws {
        let (browser, _, store) = makeBrowser()
        await browser.reloadSessions()
        browser.openTask("mail")
        #expect(browser.openSession("run2", inTask: "mail"))

        let deletion = try await browser.deleteTask("mail")

        #expect(deletion.runsDeleted == 2)
        #expect(browser.taskNotice == nil)
        #expect(await store.calls.last == .delete("mail"))
        #expect(browser.openedTaskID == nil)
        #expect(browser.openedRemote == nil)
        #expect(browser.scheduledTasks?.tasks.isEmpty == true)
    }

    @Test("a task that was already gone closes its screen too")
    func deleteGoneTask() async {
        let (browser, _, store) = makeBrowser()
        await browser.reloadSessions()
        browser.openTask("mail")
        await store.set([])

        await #expect(throws: ScheduledTaskError.taskNotFound) { try await browser.deleteTask("mail") }
        #expect(browser.openedTaskID == nil)
    }
}
