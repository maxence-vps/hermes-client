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
The push-pop layout used on iPhone (compact size class): the list, then a project screen, then a chat.

### Navigation Path
The list of `SidebarItem`s a layout shows (a project, then a conversation). The browser's open project and open conversation are the source of truth: a path change opens or closes them, and a browser change rebuilds the paths.

## Voice Concepts

### Dictation
Speaking a message instead of typing it. The speech is turned into text on the device, with Apple's speech models, and goes into the composer's draft; the user reads it and sends it. Nothing is sent automatically and no audio leaves the device.

### Voice Language
The one language setting of the voice features: either **Automatic** (the first language of the device's language list that dictation supports) or a language the user picked. It is independent of the system language, so a device in English can dictate in French.

### Speech Model
The on-device model a language needs for dictation. It is downloaded the first time the user dictates in that language, not when the language is picked.
