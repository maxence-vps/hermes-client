import HermesAPI
import HermesChat
import SwiftUI

/// Main screen: adaptive navigation, driven by what the browser has open.
///
/// - Compact width (iPhone, narrow iPad window): a tab bar with two tabs, each its own `NavigationStack`.
///   "Conversations": the list, then a project screen, then a chat. "Scheduled" (only with a sidecar): the
///   recurring Scheduled Tasks, then a task's screen, then one of its Runs. The tab bar hides in a chat.
/// - Regular width (iPad, Mac): a two-column `NavigationSplitView`, without a tab bar. The sidebar holds the
///   list and, pushed in it, a project screen, the Scheduled Tasks or one task; the detail column shows the
///   open conversation.
///
/// The browser (`section`, `openedProjectID`, `openedTaskID`, the open transcript) is the single source of
/// truth. Each layout keeps paths of `SidebarItem`s: a change of path opens or closes things in the browser, and a change in the browser (a new
/// conversation, a new or deleted project, a fork) rebuilds the paths. Both directions converge, so they do not
/// loop.
struct ConversationsView: View {
    let browser: ConversationBrowser
    /// Edited by the settings sheet.
    let appState: AppState

    @State private var isShowingSettings = false
    /// Why the last action on a conversation failed, shown in an alert.
    @State private var failure: String?

    /// Compact layout, Conversations tab: an optional project then an optional conversation.
    @State private var stackPath: [SidebarItem] = []
    /// Compact layout, Scheduled tab: an optional task then an optional Run.
    @State private var tasksPath: [SidebarItem] = []
    /// Regular layout: the sidebar stack, the open project at most, or the Scheduled Tasks and the open task
    /// at most. The conversation shows in the detail column.
    @State private var sidebarPath: [SidebarItem] = []

    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(AppLinkRouter.self) private var router
    #if os(macOS)
        /// `true` for the key window, the one that opens links.
        @Environment(\.appearsActive) private var appearsActive
    #else
        @Environment(\.scenePhase) private var scenePhase
    #endif

    private var isCompact: Bool {
        #if os(iOS)
            UIDevice.current.userInterfaceIdiom == .phone || sizeClass == .compact
        #else
            false
        #endif
    }

    var body: some View {
        Group {
            if isCompact {
                compactBody
            } else {
                splitBody
            }
        }
        // Once per browser (a new one comes with new connection settings), not each time the list reappears.
        .task(id: ObjectIdentifier(browser)) {
            await browser.reloadSessions()
        }
        .onAppear(perform: syncPathsFromBrowser)
        .onChange(of: isCompact) { syncPathsFromBrowser() }
        .onChange(of: browser.openedProjectID) { syncPathsFromBrowser() }
        .onChange(of: browser.selectedSessionID) { syncPathsFromBrowser() }
        .onChange(of: browser.openedTaskID) { syncPathsFromBrowser() }
        .onChange(of: browser.section) { syncPathsFromBrowser() }
        .onChange(of: stackPath) { _, path in
            if isCompact { apply(path) }
        }
        .onChange(of: tasksPath) { _, path in
            if isCompact { applyTasks(path) }
        }
        .onChange(of: sidebarPath) { _, path in
            if !isCompact { applySidebar(path) }
        }
        // Back in front, or a notification while in front (a Run just ended): the tasks may have changed.
        .onChange(of: opensLinks) { _, isActive in
            if isActive { Task { await browser.reloadScheduledTasks() } }
        }
        .onChange(of: router.notificationsReceived) {
            Task { await browser.reloadSessions() }
        }
        // ⌘N in the menu bar, see `NewConversationCommand`.
        .focusedSceneValue(\.newConversation, newConversationAction)
        // The widget's link (on a cold start it arrives once this view is on screen) goes through the router,
        // like a tapped notification's.
        .onOpenURL { url in
            if let link = AppLink(url: url) {
                router.open(link)
            }
        }
        .onChange(of: router.pendingLink, initial: true) { takeLink() }
        .onChange(of: opensLinks) { takeLink() }
        .sheet(isPresented: $isShowingSettings) {
            SettingsView(appState: appState, canCancel: true)
                .themedSheet()
        }
        .alert(
            "Something went wrong",
            isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } }),
            presenting: failure
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .alert(
            "Some Runs were not deleted",
            isPresented: Binding(
                get: { browser.taskNotice != nil },
                set: { if !$0 { browser.dismissTaskNotice() } }
            ),
            presenting: browser.taskNotice
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { notice in
            Text(notice)
        }
        .alert(
            "Not added to the project",
            isPresented: Binding(
                get: { browser.projectNotice != nil },
                set: { if !$0 { browser.dismissProjectNotice() } }
            ),
            presenting: browser.projectNotice
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { notice in
            Text(notice)
        }
    }

    // MARK: - Compact (iPhone)

    /// The tab bar is kept with its single tab when there is no sidecar, so the app looks the same either way.
    private var compactBody: some View {
        TabView(selection: sectionBinding) {
            Tab("Conversations", systemImage: "bubble.left.and.bubble.right", value: ConversationBrowser.Section.conversations) {
                conversationsStack
            }
            if browser.scheduledTasks != nil {
                Tab("Scheduled", systemImage: "clock", value: ConversationBrowser.Section.scheduledTasks) {
                    tasksStack
                }
            }
        }
    }

    private var sectionBinding: Binding<ConversationBrowser.Section> {
        Binding(
            get: { browser.section },
            set: { $0 == .scheduledTasks ? browser.showScheduledTasks() : browser.showConversations() }
        )
    }

    private var tasksStack: some View {
        NavigationStack(path: $tasksPath) {
            ScheduledTasksView(browser: browser, startTask: startTaskConversation)
                .navigationDestination(for: SidebarItem.self) { item in
                    switch item {
                    case .scheduledTask(let taskID):
                        ScheduledTaskView(browser: browser, taskID: taskID)
                    case .session(let sessionID):
                        OpenConversationView(browser: browser, sessionID: sessionID)
                    case .project, .scheduledTasks:
                        EmptyView()
                    }
                }
        }
    }

    private var conversationsStack: some View {
        NavigationStack(path: $stackPath) {
            ConversationListView(browser: browser, failure: $failure)
                .navigationTitle("Conversations")
                .sidebarToolbar(
                    isShowingSettings: $isShowingSettings,
                    isCreating: browser.isCreating,
                    startConversation: { startConversation(inProject: browser.openedProjectID) }
                )
                .navigationDestination(for: SidebarItem.self) { item in
                    switch item {
                    case .project(let projectID):
                        projectScreen(projectID, onSelectSession: nil)
                    case .session(let sessionID):
                        OpenConversationView(browser: browser, sessionID: sessionID)
                    case .scheduledTasks, .scheduledTask:
                        EmptyView()
                    }
                }
        }
    }

    // MARK: - Regular (iPad, Mac)

    private var splitBody: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 400)
        } detail: {
            if let transcript = browser.openedRemote {
                ChatView(transcript: transcript)
                    .id(transcript.sessionID)
            } else if browser.isCreating {
                ProgressView("Starting the conversation…")
            } else {
                ContentUnavailableView {
                    Label("No conversation open", systemImage: "bubble.left.and.bubble.right")
                } description: {
                    Text("Pick a conversation in the list, or start a new one.")
                } actions: {
                    Button("New conversation") {
                        startConversation(inProject: browser.openedProjectID)
                    }
                    .disabled(browser.isCreating)
                }
            }
        }
    }

    /// The conversation list, or the open project's screen. On iOS the project is pushed on a stack. On macOS
    /// a List pushed in a sidebar stack is never drawn, so the sidebar swaps its content instead, with a back
    /// row at its top (⌘[).
    @ViewBuilder
    private var sidebar: some View {
        #if os(macOS)
            if case .scheduledTask(let taskID)? = sidebarPath.last {
                taskScreen(taskID)
                    .sidebarBackRow("Scheduled Tasks") { sidebarPath = [.scheduledTasks] }
                    .id(taskID)
            } else if sidebarPath.last == .scheduledTasks {
                ScheduledTasksView(browser: browser, startTask: startTaskConversation, onOpenTask: { sidebarPath = [.scheduledTasks, .scheduledTask($0)] })
                    .sidebarBackRow("Conversations") { sidebarPath = [] }
            } else if let projectID = sidebarPath.last?.projectID {
                projectScreen(projectID) { browser.openRemote($0, inProject: projectID) }
                    .sidebarBackRow("Conversations") { sidebarPath = [] }
                    .id(projectID)
            } else {
                conversationList(
                    onOpenProject: { sidebarPath = [.project($0)] },
                    onOpenScheduledTasks: { sidebarPath = [.scheduledTasks] }
                )
            }
        #else
            NavigationStack(path: $sidebarPath) {
                conversationList(onOpenProject: nil, onOpenScheduledTasks: nil)
                    .navigationDestination(for: SidebarItem.self) { item in
                        switch item {
                        case .project(let projectID):
                            projectScreen(projectID) { browser.openRemote($0, inProject: projectID) }
                        case .scheduledTasks:
                            ScheduledTasksView(browser: browser, startTask: startTaskConversation)
                        case .scheduledTask(let taskID):
                            taskScreen(taskID)
                        case .session:
                            EmptyView()
                        }
                    }
            }
        #endif
    }

    /// A task's screen in the sidebar: a Run opens in the detail column, over its task.
    private func taskScreen(_ taskID: String) -> some View {
        ScheduledTaskView(browser: browser, taskID: taskID) { browser.openRemote($0, inTask: taskID) }
    }

    private func conversationList(
        onOpenProject: ((String) -> Void)?, onOpenScheduledTasks: (() -> Void)?
    ) -> some View {
        ConversationListView(
            browser: browser,
            failure: $failure,
            onSelectSession: { browser.openRemote($0) },
            onOpenProject: onOpenProject,
            showsScheduledTasks: browser.scheduledTasks != nil,
            onOpenScheduledTasks: onOpenScheduledTasks
        )
        .navigationTitle("Conversations")
        .sidebarToolbar(
            isShowingSettings: $isShowingSettings,
            isCreating: browser.isCreating,
            startConversation: { startConversation(inProject: browser.openedProjectID) }
        )
    }

    private func projectScreen(_ projectID: String, onSelectSession: ((RemoteSession) -> Void)?) -> some View {
        ProjectSidebarView(
            browser: browser,
            projectID: projectID,
            startConversation: { startConversation(inProject: projectID) },
            failure: $failure,
            onSelectSession: onSelectSession
        )
    }

    // MARK: - Navigation state

    /// Opens in the browser what a path shows: the last project in it, and in the compact stack the last
    /// conversation. Leaving a chat closes the conversation, leaving a project screen closes the project.
    private func apply(_ path: [SidebarItem]) {
        // The Conversations tab while the Scheduled tab is in front: the open conversation is not its own.
        if isCompact, browser.section != .conversations { return }
        let projectID = path.lazy.compactMap(\.projectID).last
        if let sessionID = path.lazy.compactMap(\.sessionID).last {
            browser.openSession(sessionID, inProject: projectID)
            return
        }
        // The compact stack shows the conversation itself: no chat in it means none open.
        if isCompact, browser.openedRemote != nil {
            browser.closeConversation()
        }
        if let projectID {
            browser.openProject(projectID)
        } else if browser.openedProjectID != nil {
            browser.closeProject()
        }
    }

    /// The Scheduled tab's stack: the last task in it, then the last Run. Leaving a Run closes the
    /// conversation, leaving a task's screen closes the task.
    private func applyTasks(_ path: [SidebarItem]) {
        guard browser.section == .scheduledTasks else { return }
        let taskID = path.lazy.compactMap(\.taskID).last
        if let sessionID = path.lazy.compactMap(\.sessionID).last {
            browser.openSession(sessionID, inTask: taskID)
            return
        }
        if browser.openedRemote != nil {
            browser.closeConversation()
        }
        if let taskID {
            browser.openTask(taskID)
        } else if browser.openedTaskID != nil {
            browser.closeTask()
        }
    }

    /// The sidebar of the split view: the Scheduled Tasks and the open task at most, or the open project at
    /// most. The conversation in the detail column is not in the path.
    private func applySidebar(_ path: [SidebarItem]) {
        if path.contains(.scheduledTasks) {
            if let taskID = path.lazy.compactMap(\.taskID).last {
                browser.openTask(taskID)
            } else {
                browser.showScheduledTasks()
                if browser.openedTaskID != nil {
                    browser.closeTask()
                }
            }
            return
        }
        if browser.section == .scheduledTasks {
            browser.showConversations()
            browser.closeTask()
        }
        apply(path)
    }

    /// Rebuilds the paths from what the browser has open. A chat already pushed for the open conversation is
    /// kept, even when a fork changed the id its row carries.
    private func syncPathsFromBrowser() {
        let project = browser.openedProjectID.map { [SidebarItem.project($0)] } ?? []
        let task = browser.openedTaskID.map { [SidebarItem.scheduledTask($0)] } ?? []
        let inTasks = browser.section == .scheduledTasks
        var stack = project
        var tasks = task
        if let selected = browser.selectedSessionID {
            let current = inTasks ? tasksPath : stackPath
            let item: SidebarItem
            if case .session(let pushed)? = current.last, browser.isOpen(pushed) {
                item = .session(pushed)
            } else {
                item = .session(selected)
            }
            if inTasks {
                tasks.append(item)
            } else {
                stack.append(item)
            }
        }
        if stackPath != stack {
            stackPath = stack
        }
        if tasksPath != tasks {
            tasksPath = tasks
        }
        let sidebar = inTasks ? [SidebarItem.scheduledTasks] + task : project
        if sidebarPath != sidebar {
            sidebarPath = sidebar
        }
    }

    private var newConversationAction: (@MainActor () -> Void)? {
        guard !browser.isCreating, !isShowingSettings else { return nil }
        let projectID = browser.openedProjectID
        return { startConversation(inProject: projectID) }
    }

    private func startConversation(inProject projectID: String?) {
        Task {
            do {
                try await browser.createConversation(inProject: projectID)
            } catch {
                failure = "The conversation could not be started. \(Self.reason(error))"
            }
        }
    }

    /// A new Scheduled Task is asked to the agent: a new conversation, among the conversations, whose composer
    /// holds the start of the request.
    private func startTaskConversation() {
        Task {
            do {
                try await browser.startScheduledTaskConversation()
            } catch {
                failure = "The conversation could not be started. \(Self.reason(error))"
            }
        }
    }

    /// Whether this window opens the links of the router: the key window on macOS, a window in front on iOS.
    private var opensLinks: Bool {
        #if os(macOS)
            appearsActive
        #else
            scenePhase == .active
        #endif
    }

    /// Opens the router's pending link, if this window is the one that opens links.
    private func takeLink() {
        guard opensLinks, let link = router.takePendingLink() else { return }
        switch link {
        case .newConversation:
            showNewConversation()
        case .conversation(let sessionID):
            openConversation(sessionID)
        }
    }

    /// The conversation of a tapped notification, over whatever was shown (the settings sheet included). After a
    /// cold start it may not be loaded yet: the browser fetches it first.
    private func openConversation(_ sessionID: String) {
        isShowingSettings = false
        Task {
            if await !browser.openLinkedSession(sessionID) {
                failure = "The conversation of this notification could not be opened."
            }
        }
    }

    /// An empty conversation in no project, over whatever was shown (the settings sheet included).
    private func showNewConversation() {
        isShowingSettings = false
        Task {
            do {
                try await browser.showNewConversation()
            } catch {
                failure = "The conversation could not be started. \(Self.reason(error))"
            }
        }
    }

    /// The user-facing reason of an error thrown by the browser.
    static func reason(_ error: any Error) -> String {
        HermesAPIError.from(error).errorDescription ?? "The request failed."
    }
}

extension View {
    fileprivate func sidebarToolbar(
        isShowingSettings: Binding<Bool>,
        isCreating: Bool,
        startConversation: @escaping () -> Void
    ) -> some View {
        self.toolbar {
            ToolbarItem(placement: .leadingAction) {
                Button("Settings", systemImage: "gearshape") {
                    isShowingSettings.wrappedValue = true
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button("New conversation", systemImage: "square.and.pencil", action: startConversation)
                    .disabled(isCreating)
            }
        }
    }
}

extension SidebarItem {
    fileprivate var projectID: String? {
        if case .project(let id) = self { id } else { nil }
    }

    fileprivate var sessionID: String? {
        if case .session(let id) = self { id } else { nil }
    }

    fileprivate var taskID: String? {
        if case .scheduledTask(let id) = self { id } else { nil }
    }
}

#if os(macOS)
    extension View {
        /// The back row at the top of a screen that took the place of the sidebar's list (⌘[): on macOS a List
        /// pushed in a sidebar stack is never drawn.
        fileprivate func sidebarBackRow(_ title: String, action: @escaping () -> Void) -> some View {
            safeAreaInset(edge: .top, spacing: 0) {
                Button(action: action) {
                    Label(title, systemImage: "chevron.backward")
                        .font(.headline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut("[", modifiers: .command)
                .help("Back (⌘[)")
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
        }
    }
#endif

/// The chat pushed in the compact stack: the browser's open transcript, once it is this conversation. The
/// transcript comes from the browser, never built here, so it survives the view being rebuilt.
private struct OpenConversationView: View {
    let browser: ConversationBrowser
    let sessionID: String

    var body: some View {
        Group {
            if let transcript = browser.openedRemote, browser.isOpen(sessionID) {
                ChatView(transcript: transcript)
                    .id(transcript.sessionID)
            } else {
                ProgressView()
            }
        }
        // The composer takes the place of the tab bar.
        #if os(iOS)
            .toolbar(.hidden, for: .tabBar)
        #endif
    }
}
