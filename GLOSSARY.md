# Glossary

This glossary defines the canonical terminology for the Hermes Client domain model.

## Navigation Concepts

### Two-Column Split View
The layout on macOS and iPadOS (regular horizontal size class):
1. **Sidebar**: the Projects and the Recents. Opening a project shows its screen (repositories and conversations) inside the sidebar: pushed on iPhone and iPad, swapped in with a back row on macOS.
2. **Detail**: the open conversation's message thread and composer.

### Sidebar Folder
A group in the sidebar: the Recents or a Project.
- **Recents**: the conversations that belong to no project.
- **Project**: a sidecar-stored folder that groups related Git repositories and conversations.

### Single-Column Navigation Stack
The push-pop layout used on iPhone (compact size class), one stack per **Tab**: the list, then a project screen, then a chat; or the Scheduled Tasks, then a task's screen, then a Run.

### Tab
One of the two parts of the app on iPhone, at the bottom of the screen: **Conversations** (the Projects and the Recents) and **Scheduled** (the recurring Scheduled Tasks, only with a sidecar). On iPad and Mac the same two parts are contents of the sidebar, and there is no tab bar.

### Navigation Path
The list of `SidebarItem`s a layout shows (a project or a task, then a conversation). The browser's section, open project, open task and open conversation are the source of truth: a path change opens or closes them, and a browser change rebuilds the paths.

## Voice Concepts

### Dictation
Speaking a message instead of typing it. The speech is turned into text on the device, with Apple's speech models, and goes into the composer's draft; the user reads it and sends it. Nothing is sent automatically and no audio leaves the device.

### Voice Language
The one language setting of the voice features: either **Automatic** (the first language of the device's language list that dictation supports) or a language the user picked. It is independent of the system language, so a device in English can dictate in French.

### Speech Model
The on-device model a language needs for dictation. It is downloaded the first time the user dictates in that language, not when the language is picked.

## Scheduling Concepts

### Scheduled Task
Work the agent does on a schedule, owned by the Hermes instance, such as a reminder or a daily report. It is either one-off (it runs once) or recurring. A one-off Scheduled Task created in a conversation belongs to that conversation; a recurring one belongs to none, and shows in the Scheduled Tasks with its Runs. A recurring Scheduled Task can be paused: it keeps its Runs and makes no new one until it is resumed. Avoid: cron, job, and reminder for any Scheduled Task (a reminder is one kind).

### Run
One execution of a **Scheduled Task**, which may end with a message. The Run of a Scheduled Task that belongs to a conversation shows in that conversation. The Runs of a recurring Scheduled Task show under it, not in the Recents, also once replied to. Any other Run shows as a conversation of its own. Avoid: execution, cron session.

### Device
An iPhone, iPad or Mac on which notifications are turned on in the app. It is told when a reply ends or a **Run** ends with a message.

## Approval Concepts

### Approval
A command the agent wants to run that Hermes holds until the user allows or refuses it. It belongs to the running turn and shows as a card in the conversation, where the tool is blocked. Each Approval has its own request id: a replayed stream or a second device shows the same one, and several in one turn are answered one by one (no approve-all). It ends as allowed, denied, expired (nobody answered in time) or answered elsewhere (another device or the dashboard). The command is free text Hermes has redacted, not always a shell command. Avoid: permission, confirmation, prompt.

### Approval choice
What the user answers to an Approval: **once** (allow this command), **session** (allow it for the rest of the session), **always** (allow it permanently: Hermes keeps it in its allowlist, and only editing its `config.yaml` undoes it) or **deny**. An Approval offers the choices Hermes lists for it and the app shows no other. Avoid: option, action.
