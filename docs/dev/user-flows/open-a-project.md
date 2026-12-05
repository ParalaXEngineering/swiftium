# Open an Altium project

**Goal:** open a `.PrjPcb` (or a `.LibPkg`, a lone document, a catalog or a template) and browse its sheets, boards and
libraries in the navigator.

**Permission:** read access to the project folder. Saving later needs write access to it; the app asks for the folder
when it cannot write there yet.

User help: [workspace and commands](../../user/workspace-and-commands.md), [projects and templates](../../user/projects-and-templates.md).

```mermaid
sequenceDiagram
    actor User
    participant Shell as Workspace (BoardViewModel)
    participant Store as DocumentStore
    participant Project as ProjectSession
    participant Derived as Derived builds
    User->>Shell: File > Open, Open Recent or drop a file
    Shell->>Store: open by canonical path
    Store-->>Shell: shared session (new or existing)
    Shell->>Project: read project and members off the main actor
    Project-->>Shell: navigator rows, project summary
    Project->>Derived: compile, sheet and PCB scenes
    Derived-->>Shell: published versions, drawn in tabs
```

The workspace asks the `DocumentStore` for the file by its canonical (symlink-resolved) path, so a document opened in
two projects or two windows shares one session, history and content; selection, tools and drafts stay per window. The
project is read off the main actor, and the compile and scenes are published when ready, while the shell shows a
loading strip at the bottom of the detail column.

| Step | Page or command | Module or service | What is written | Kind |
|---|---|---|---|---|
| Open a file | File > Open, Open Recent, drag and drop | `BoardViewModel.openFile` (`SwiftiumEditorWorkspace`) | Recent documents (ten entries), except in a launch with file arguments | manual |
| Check for an interrupted save | Automatic on every open of a file Swiftium can save | `SafeWrite.withChecked`, `InterruptedSave` | Nothing; a pending decision opens the Interrupted Save sheet ([save and recover](save-and-recover.md)) | automatic |
| Find or create the shared session | Automatic | `DocumentStore` (canonical path plus held grants) | Nothing | deterministic |
| Read the project, its members and parameters | Automatic, off the main actor | `ProjectSession.open` | Nothing | deterministic |
| Build the navigator rows | Automatic | `BoardViewModel.navigatorRows` (`NavigatorRows.swift`) | Nothing | deterministic |
| Compile the project | Automatic, debounced 300 ms, held during gestures | `ProjectSession`, `CompiledProject` | Nothing; a failed compile keeps the last good result marked stale | automatic |
| Open a sheet, board or library tab | Click a navigator row | `SheetViewer`, `PcbViewer`, `LibraryViewer` | Nothing | manual |
| Build the scene for the tab | Automatic, off the main actor | `SheetScene` / `PCBSceneBuilder` (Derived) | Nothing | deterministic |
| Grant the project's save folder | Row menu > Grant Project Save Folder, or the save prompt | `BoardViewModel.grantSaveAccess`, `SecurityScopes` | A writable folder bookmark | manual |

A `.LibPkg` opens as a navigator project too: its tree lists only its SchLib and PcbLib members, and PrjPcb-only
features (variants, project parameters, output jobs, ECO) stay off. A launch never reopens the previous documents; the
first window only offers crash recovery.

Read more: [projects and workspace](../../ai-reference/features/project-and-workspace.md),
[GUI wiring](../../ai-reference/gui-handoff.md#publication-and-gestures).
