import Foundation
import HermesAPI

/// What the form to modify a recurring Scheduled Task holds: its name, its prompt and when it runs.
///
/// Only what the user changed is sent, so that saving a task without touching its schedule never rewrites
/// it, and a schedule the form cannot express (`.advanced`) goes back as it came.
public struct TaskDraft: Equatable, Sendable {
    public var name: String
    public var prompt: String
    public var schedule: ScheduleChoice

    /// The fields to send to change a task. A `nil` field is left as it is.
    public struct Changes: Equatable, Sendable {
        public var name: String?
        public var prompt: String?
        public var schedule: String?

        public var isEmpty: Bool {
            name == nil && prompt == nil && schedule == nil
        }
    }

    public init(_ task: RecurringTask) {
        name = task.name
        prompt = task.prompt
        schedule = ScheduleChoice(task.schedule)
    }

    /// Whether the form can be saved: a name, a prompt, and a schedule that is complete.
    public var isValid: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && schedule.isComplete
    }

    /// What differs from `task`.
    public func changes(from task: RecurringTask) -> Changes {
        let original = TaskDraft(task)
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return Changes(
            name: name == original.name ? nil : name,
            prompt: prompt == original.prompt.trimmingCharacters(in: .whitespacesAndNewlines) ? nil : prompt,
            schedule: schedule.hermesText == original.schedule.hermesText ? nil : schedule.hermesText
        )
    }
}
