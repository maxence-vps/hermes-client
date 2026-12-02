import HermesAPI
import HermesChat
import SwiftUI

/// The recurring Scheduled Tasks of the instance: the "Scheduled" tab on iPhone, a content of the sidebar on
/// iPad and Mac. One row per task; a task opens its screen (`ScheduledTaskView`).
///
/// The sidebar may be unable to serve them (too old, or without push notifications): the screen then says why.
/// It reloads when it shows and when pulled down; a reload that fails keeps the last list, with a Retry row.
struct ScheduledTasksView: View {
    let browser: ConversationBrowser
    /// Opens a conversation whose composer holds the start of a request for a new task: tasks are created by
    /// the agent, the app has no form for it.
    let startTask: () -> Void
    /// When provided (Mac sidebar), tapping a task calls it instead of pushing a navigation link.
    var onOpenTask: ((String) -> Void)? = nil

    var body: some View {
        List {
            if let list = browser.scheduledTasks, list.availability != .sidecarTooOld,
               list.availability != .pushNotConfigured
            {
                if list.hasLoaded, case .failed(let error) = list.state {
                    RefreshFailedRow(reason: error.errorDescription, retry: reload)
                        .listRowSeparator(.hidden)
                }
                ForEach(list.tasks) { task in
                    row(task)
                }
            }
        }
        .sobreListStyle()
        .overlay { status }
        .refreshable { await browser.reloadScheduledTasks() }
        .navigationTitle("Scheduled Tasks")
        .toolbar {
            // Not while the sidecar cannot serve the tasks: a new one would not show here.
            if browser.scheduledTasks?.availability == .available {
                ToolbarItem(placement: .primaryAction) {
                    Button("New Task", systemImage: "plus", action: startTask)
                        .disabled(browser.isCreating)
                }
            }
        }
        // Each time the screen shows, not once per browser: tasks are created and run while it is away.
        .task { await browser.reloadScheduledTasks() }
    }

    /// What covers the list when it has no task to show: why the tasks are not available, the first load, its
    /// failure, or that there is no task yet.
    @ViewBuilder
    private var status: some View {
        if let list = browser.scheduledTasks {
            switch list.availability {
            case .sidecarTooOld:
                ContentUnavailableView {
                    Label("Not available yet", systemImage: "arrow.down.circle")
                } description: {
                    Text("Scheduled Tasks need a newer sidecar. Update the sidecar of this instance.")
                }
            case .pushNotConfigured:
                ContentUnavailableView {
                    Label("Notifications are not set up", systemImage: "bell.slash")
                } description: {
                    Text("Scheduled Tasks need push notifications configured on the sidecar of this instance.")
                }
            case .unknown, .available:
                if !list.hasLoaded {
                    if case .failed(let error) = list.state {
                        ContentUnavailableView {
                            Label("The scheduled tasks could not be loaded", systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(error.errorDescription ?? "The request failed.")
                        } actions: {
                            Button("Retry", action: reload)
                        }
                    } else {
                        ProgressView()
                    }
                } else if list.tasks.isEmpty {
                    ContentUnavailableView {
                        Label("No Scheduled Tasks", systemImage: "clock")
                    } description: {
                        Text("Ask the agent in a conversation, for example “Send me a summary of my mail every morning at 8”.")
                    } actions: {
                        Button("New Task", action: startTask)
                            .buttonStyle(.borderedProminent)
                            .disabled(browser.isCreating)
                    }
                }
            }
        }
    }

    private func row(_ task: RecurringTask) -> some View {
        Group {
            if let onOpenTask {
                Button {
                    onOpenTask(task.id)
                } label: {
                    ScheduledTaskRow(task: task)
                        .modifier(SelectableRow(isSelectable: true, isSelected: false))
                }
                .buttonStyle(.plain)
            } else {
                NavigationLink(value: SidebarItem.scheduledTask(task.id)) {
                    ScheduledTaskRow(task: task)
                }
            }
        }
    }

    private func reload() {
        Task { await browser.reloadScheduledTasks() }
    }
}

/// One task of the list: its name, its schedule in words, and its next run or that it is paused.
struct ScheduledTaskRow: View {
    let task: RecurringTask

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(task.name.isEmpty ? ScheduledTask.placeholderName : task.name)
                    .font(.headline)
                    .lineLimit(1)
                if task.paused {
                    PausedBadge()
                }
            }
            Text(task.scheduleWords)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if !task.paused, let next = task.nextRunAt {
                Text("Next: \(next.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

struct PausedBadge: View {
    var body: some View {
        Text("Paused")
            .font(.caption2.bold())
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.orange.opacity(0.2), in: .capsule)
            .foregroundStyle(.orange)
    }
}

/// Shown above a list that could not be refreshed: the list on screen is the last one loaded.
struct RefreshFailedRow: View {
    let reason: String?
    let retry: () -> Void

    var body: some View {
        HStack {
            Label {
                Text("Could not refresh. \(reason ?? "")")
                    .font(.footnote)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
            .foregroundStyle(.secondary)
            Spacer()
            Button("Retry", action: retry)
                .buttonStyle(.borderless)
                .font(.footnote)
        }
    }
}

/// The screen of one recurring Scheduled Task: when it runs, then its Runs, most recent first. A Run opens its
/// conversation: pushed on iPhone, in the detail column on iPad and Mac.
struct ScheduledTaskView: View {
    let browser: ConversationBrowser
    let taskID: String
    /// When provided (Mac / iPad split view), tapping a Run selects it instead of pushing.
    var onSelectSession: ((RemoteSession) -> Void)? = nil

    @State private var isEditing = false
    @State private var isConfirmingDelete = false
    /// The Run waiting for the delete confirmation.
    @State private var deletingRun: TaskRun?
    /// What the switch shows while the instance is asked to pause or resume.
    @State private var pendingPause: Bool?
    /// Why the last action failed, or what it left behind, shown in an alert.
    @State private var notice: String?
    /// The task was deleted elsewhere: said once, then the screen closes.
    @State private var isGone = false

    private var task: RecurringTask? {
        browser.scheduledTasks?.task(id: taskID)
    }

    var body: some View {
        Group {
            if let task {
                List {
                    Group {
                        scheduleSection(task)
                        runsSection(task)
                    }
                    .listRowBackground(Theme.surface)
                }
                .refreshable { await browser.reloadScheduledTasks() }
                .navigationTitle(task.name.isEmpty ? ScheduledTask.placeholderName : task.name)
                .inlineNavigationTitle()
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Menu("More", systemImage: "ellipsis") {
                            Button("Modify", systemImage: "pencil") { isEditing = true }
                            Button("Delete", systemImage: "trash", role: .destructive) { isConfirmingDelete = true }
                        }
                    }
                }
                // Again when a Run arrives: its session may not be in the loaded pages.
                .task(id: task.runs.map(\.conversationID)) {
                    await browser.loadRuns(of: task)
                }
                .sheet(isPresented: $isEditing) {
                    TaskEditView(task: task, list: browser.scheduledTasks) { isGone = true }
                        .themedSheet()
                }
                .confirmationDialog(
                    "Delete “\(task.name)”?", isPresented: $isConfirmingDelete, titleVisibility: .visible
                ) {
                    Button(Self.deleteLabel(task), role: .destructive) { delete(task) }
                } message: {
                    Text("This is final: the task and its Runs cannot be recovered.")
                }
                .confirmationDialog(
                    "Delete this Run?",
                    isPresented: Binding(get: { deletingRun != nil }, set: { if !$0 { deletingRun = nil } }),
                    titleVisibility: .visible,
                    presenting: deletingRun
                ) { run in
                    Button("Delete", role: .destructive) { delete(run) }
                } message: { _ in
                    Text("It is deleted from your Hermes instance, with the replies made to it. The task stays.")
                }
            } else {
                ContentUnavailableView("This task no longer exists", systemImage: "clock.badge.xmark")
            }
        }
        .alert(
            "Something went wrong",
            isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } }),
            presenting: notice
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .alert("This task no longer exists", isPresented: $isGone) {
            Button("OK", role: .cancel) { leaveGoneTask() }
        } message: {
            Text("It was deleted from somewhere else.")
        }
    }

    private static func deleteLabel(_ task: RecurringTask) -> String {
        switch task.runs.count {
        case 0: "Delete the task"
        case 1: "Delete the task and its Run"
        default: "Delete the task and its \(task.runs.count) Runs"
        }
    }

    /// The switch shows what was asked while the instance answers, then what the task is: a refusal puts it
    /// back.
    private func pauseBinding(_ task: RecurringTask) -> Binding<Bool> {
        Binding(
            get: { pendingPause ?? task.paused },
            set: { paused in
                guard pendingPause == nil, paused != task.paused else { return }
                pendingPause = paused
                Task {
                    defer { pendingPause = nil }
                    do {
                        try await browser.scheduledTasks?.setPaused(paused, for: task.id)
                    } catch ScheduledTaskError.taskNotFound {
                        isGone = true
                    } catch {
                        let action = paused ? "paused" : "resumed"
                        notice = "The task could not be \(action). \(Self.reason(error))"
                    }
                }
            }
        )
    }

    private func delete(_ task: RecurringTask) {
        Task {
            do {
                // What it could not delete is said by the browser: this screen closes with the task.
                try await browser.deleteTask(task.id)
            } catch ScheduledTaskError.taskNotFound {
                isGone = true
            } catch {
                notice = "The task could not be deleted. \(Self.reason(error))"
            }
        }
    }

    private func delete(_ run: TaskRun) {
        Task {
            do {
                try await browser.deleteRun(run)
            } catch {
                notice = "The Run could not be deleted. \(HermesAPIError.from(error).errorDescription ?? "")"
            }
        }
    }

    /// Back to the list of tasks, reloaded: it no longer holds this one.
    private func leaveGoneTask() {
        browser.closeTask()
        Task { await browser.reloadScheduledTasks() }
    }

    private static func reason(_ error: any Error) -> String {
        ScheduledTaskError.from(error).errorDescription ?? "The request failed."
    }

    private func scheduleSection(_ task: RecurringTask) -> some View {
        Section {
            LabeledContent("Schedule", value: task.scheduleWords)
            if task.paused {
                LabeledContent("Next run") { PausedBadge() }
            } else {
                LabeledContent(
                    "Next run", value: task.nextRunAt?.formatted(date: .abbreviated, time: .shortened) ?? "Unknown"
                )
            }
            Toggle("Paused", isOn: pauseBinding(task))
                .disabled(pendingPause != nil)
        }
    }

    private func runsSection(_ task: RecurringTask) -> some View {
        Section("Runs") {
            if task.runs.isEmpty {
                Text("No Run yet. A Run shows here once it has ended.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            ForEach(task.runs) { run in
                runRow(run)
                    .contextMenu {
                        Button("Delete", systemImage: "trash", role: .destructive) { deletingRun = run }
                    }
                    .swipeActions(edge: .trailing) {
                        Button("Delete", systemImage: "trash", role: .destructive) { deletingRun = run }
                    }
            }
        }
    }

    /// A Run whose session is not loaded yet (or is gone from the instance) shows without a way to open it.
    @ViewBuilder
    private func runRow(_ run: TaskRun) -> some View {
        if let session = browser.session(for: run) {
            let content = TaskRunRow(
                run: run, isReplied: session.id != run.conversationID,
                preview: browser.remoteSessions.replyPreview(of: session.id)
            )
            .task(id: session.id) {
                if run.outcome == .replied {
                    await browser.remoteSessions.loadReplyPreview(of: session.id)
                }
            }
            if let onSelectSession {
                Button {
                    onSelectSession(session)
                } label: {
                    content.modifier(
                        SelectableRow(isSelectable: true, isSelected: browser.selectedSessionID == session.id)
                    )
                }
                .buttonStyle(.plain)
            } else {
                NavigationLink(value: SidebarItem.session(session.id)) {
                    content
                }
            }
        } else {
            TaskRunRow(run: run, isReplied: false, preview: nil)
                .foregroundStyle(.secondary)
        }
    }
}

/// One Run: when it ended, a mark when the user replied to it, and the start of what it said.
struct TaskRunRow: View {
    let run: TaskRun
    let isReplied: Bool
    let preview: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(run.endedAt?.formatted(date: .abbreviated, time: .shortened) ?? "Run")
                    .font(.subheadline.weight(.medium))
                if isReplied {
                    Image(systemName: "arrowshape.turn.up.left.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Replied")
                }
            }
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .padding(.vertical, 2)
    }

    private var text: String {
        if run.outcome == .noReply { return "No message" }
        return preview ?? "…"
    }
}

/// The form to modify a recurring Scheduled Task: its name, its prompt and when it runs. Pausing is not here:
/// it is a switch on the task's screen.
///
/// Only what changed is sent. When the instance refuses a value, its message shows under the schedule and the
/// form stays as it is.
struct TaskEditView: View {
    let task: RecurringTask
    let list: ScheduledTaskList?
    /// The task was deleted elsewhere while the form was open.
    let onGone: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: TaskDraft
    @State private var kind: Kind
    /// Kept while the user moves between the choices, so that coming back to one finds what was typed.
    @State private var every: Int
    @State private var unit: ScheduleChoice.Unit
    @State private var time: Date
    @State private var weekdays: Set<Int>
    @State private var advanced: String
    @State private var refusal: String?
    @State private var isSaving = false

    enum Kind: String, CaseIterable, Identifiable {
        case interval = "Every N minutes or hours"
        case daily = "Every day at a time"
        case weekly = "Some days of the week"
        case advanced = "Advanced"
        var id: String { rawValue }
    }

    init(task: RecurringTask, list: ScheduledTaskList?, onGone: @escaping () -> Void) {
        self.task = task
        self.list = list
        self.onGone = onGone
        let draft = TaskDraft(task)
        _draft = State(initialValue: draft)
        var kind = Kind.daily
        var every = 2
        var unit = ScheduleChoice.Unit.hours
        var clock = (hour: 8, minute: 0)
        var weekdays: Set<Int> = [1, 2, 3, 4, 5]
        var advanced = draft.schedule.hermesText
        switch draft.schedule {
        case .interval(let count, let intervalUnit):
            (kind, every, unit) = (.interval, count, intervalUnit)
        case .daily(let hour, let minute):
            (kind, clock) = (.daily, (hour, minute))
        case .weekly(let days, let hour, let minute):
            (kind, weekdays, clock) = (.weekly, days, (hour, minute))
        case .advanced(let text):
            (kind, advanced) = (.advanced, text)
        }
        _kind = State(initialValue: kind)
        _every = State(initialValue: every)
        _unit = State(initialValue: unit)
        _time = State(initialValue: Self.date(hour: clock.hour, minute: clock.minute))
        _weekdays = State(initialValue: weekdays)
        _advanced = State(initialValue: advanced)
    }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    Section("Name") {
                        TextField("Name", text: $draft.name)
                    }
                    Section("Prompt") {
                        TextEditor(text: $draft.prompt)
                            .frame(minHeight: 110)
                    }
                    Section {
                        Picker("Repeats", selection: $kind) {
                            ForEach(Kind.allCases) { Text($0.rawValue).tag($0) }
                        }
                        scheduleFields
                    } header: {
                        Text("Schedule")
                    } footer: {
                        if let refusal {
                            Label(refusal, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.red)
                        } else {
                            Text(choice.words)
                        }
                    }
                }
                .listRowBackground(Theme.surface)
            }
            .formStyle(.grouped)
            .navigationTitle("Modify Task")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(isSaving || !current.isValid)
                }
            }
        }
    }

    @ViewBuilder
    private var scheduleFields: some View {
        switch kind {
        case .interval:
            Stepper("Every \(every)", value: $every, in: 1...999)
            Picker("Unit", selection: $unit) {
                ForEach(ScheduleChoice.Unit.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
            }
            .pickerStyle(.segmented)
        case .daily:
            DatePicker("Time", selection: $time, displayedComponents: .hourAndMinute)
        case .weekly:
            HStack {
                // Monday first, Sunday last: cron's 1...6 then 0.
                ForEach([1, 2, 3, 4, 5, 6, 0], id: \.self) { day in
                    let isOn = weekdays.contains(day)
                    Button(String(ScheduleChoice.weekdayNames[day].prefix(1))) {
                        if isOn {
                            weekdays.remove(day)
                        } else {
                            weekdays.insert(day)
                        }
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.circle)
                    .tint(isOn ? .accentColor : .secondary)
                    .accessibilityLabel(ScheduleChoice.weekdayNames[day])
                    .accessibilityAddTraits(isOn ? .isSelected : [])
                }
            }
            DatePicker("Time", selection: $time, displayedComponents: .hourAndMinute)
        case .advanced:
            TextField("0 9 * * 1-5, every 2h", text: $advanced)
                .font(.body.monospaced())
                .autocorrectionDisabled()
                #if os(iOS)
                    .textInputAutocapitalization(.never)
                #endif
        }
    }

    /// The schedule the fields say.
    private var choice: ScheduleChoice {
        let clock = Calendar.current.dateComponents([.hour, .minute], from: time)
        let (hour, minute) = (clock.hour ?? 0, clock.minute ?? 0)
        switch kind {
        case .interval: return .interval(every: every, unit: unit)
        case .daily: return .daily(hour: hour, minute: minute)
        case .weekly: return .weekly(weekdays: weekdays, hour: hour, minute: minute)
        case .advanced: return .advanced(advanced)
        }
    }

    /// The draft with the schedule the fields say.
    private var current: TaskDraft {
        var current = draft
        current.schedule = choice
        return current
    }

    private func save() {
        let changes = current.changes(from: task)
        guard !changes.isEmpty else {
            dismiss()
            return
        }
        isSaving = true
        refusal = nil
        Task {
            defer { isSaving = false }
            do {
                try await list?.modify(task.id, name: changes.name, prompt: changes.prompt, schedule: changes.schedule)
                dismiss()
            } catch ScheduledTaskError.taskNotFound {
                dismiss()
                onGone()
            } catch {
                refusal = ScheduledTaskError.from(error).errorDescription ?? "The request failed."
            }
        }
    }

    private static func date(hour: Int, minute: Int) -> Date {
        Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: Date()) ?? Date()
    }
}
