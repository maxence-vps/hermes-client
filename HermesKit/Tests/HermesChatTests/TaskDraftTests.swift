import Foundation
import HermesAPI
import Testing

@testable import HermesChat

@Suite("TaskDraft")
struct TaskDraftTests {
    private static let task = RecurringTask(
        id: "mail", name: "Morning mail", prompt: "Summarise my mail.",
        schedule: TaskSchedule(kind: "cron", expr: "0 8 * * *", display: "0 8 * * *")
    )

    @Test("the form starts with the task's name, prompt and schedule")
    func start() {
        let draft = TaskDraft(Self.task)
        #expect(draft.name == "Morning mail")
        #expect(draft.prompt == "Summarise my mail.")
        #expect(draft.schedule == .daily(hour: 8, minute: 0))
        #expect(draft.isValid)
        #expect(draft.changes(from: Self.task).isEmpty)
    }

    @Test("only what changed is sent")
    func changes() {
        var draft = TaskDraft(Self.task)
        draft.name = "  Mail digest "
        #expect(draft.changes(from: Self.task) == TaskDraft.Changes(name: "Mail digest"))

        draft = TaskDraft(Self.task)
        draft.schedule = .interval(every: 2, unit: .minutes)
        #expect(draft.changes(from: Self.task) == TaskDraft.Changes(schedule: "every 2m"))

        draft.prompt = "Summarise it in three points."
        #expect(
            draft.changes(from: Self.task)
                == TaskDraft.Changes(prompt: "Summarise it in three points.", schedule: "every 2m")
        )
    }

    @Test("a schedule the form cannot express opens as advanced and goes back untouched")
    func advanced() {
        let monthly = RecurringTask(
            id: "m", name: "Monthly", prompt: "Report.", schedule: TaskSchedule(kind: "cron", expr: "0 8 1 * *")
        )
        var draft = TaskDraft(monthly)
        #expect(draft.schedule == .advanced("0 8 1 * *"))
        draft.name = "Monthly report"
        #expect(draft.changes(from: monthly) == TaskDraft.Changes(name: "Monthly report"))
    }

    @Test("a blank name, a blank prompt or an incomplete schedule cannot be saved")
    func validity() {
        var draft = TaskDraft(Self.task)
        draft.name = "  "
        #expect(!draft.isValid)
        draft = TaskDraft(Self.task)
        draft.prompt = ""
        #expect(!draft.isValid)
        draft = TaskDraft(Self.task)
        draft.schedule = .weekly(weekdays: [], hour: 8, minute: 0)
        #expect(!draft.isValid)
        draft.schedule = .advanced("")
        #expect(!draft.isValid)
    }
}
