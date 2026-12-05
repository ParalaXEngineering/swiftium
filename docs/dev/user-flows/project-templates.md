# Create a project from a template

**Goal:** keep a reusable project template (sheets, sheet template, libraries, stackups, boards, vias, rules, output
jobs) and create new projects from it in one step.

**Permission:** read access to the templates folder; write access to the template to edit it (built-in templates are
read-only: duplicate one first) and to the parent folder of the new project.

User help: [projects and templates](../../user/projects-and-templates.md).

```mermaid
flowchart TD
    NewProject[File > New Project] --> Chooser[Choose a template]
    Chooser -->|Create Project| Tab[Template tab, opened on Home]
    Chooser -->|Edit Template| Tab
    Tab -->|edit pages| Template[PrjTpl folder]
    Chooser -->|Create Project| Dialog[Create Project dialog]
    Dialog --> Plan[Will be created list]
    Plan -->|Create| Create[Create the project folder, all or nothing]
    Create --> Project[New project folder, opened]
    Existing[Existing PrjPcb] -->|CLI template import-project| Template
```

A template is a `.PrjTpl` folder holding `template.json` and the files it references; it opens as an ordinary
workspace tab with its own pages, never as a modal. The Create Project dialog shows a pure plan of every file that will
be created, then writes the whole project folder or nothing. A created project keeps no link to its template. An
existing PrjPcb can be turned into a template by import (CLI and Session API only).

| Step | Page or command | Module or service | What is written | Kind |
|---|---|---|---|---|
| Choose a template | File > New Project, Choose a template | `ProjectTemplateCatalog` (built-ins and the templates folder set by `projectTemplatesFolder`) | Nothing | manual |
| Open the template tab | From the chooser, or File > Open on a `.PrjTpl` | `BoardViewModel.openTemplate`, `ProjectTemplate.load`, `check(in:)` | The last-used template bookmark | manual |
| Edit sheets, libraries, stackups, boards, vias, rules, outputs | Template pages and bottom bar | `ProjectTemplateViewModel`, template Session APIs | Files inside the `.PrjTpl` folder, one edit at a time | manual |
| Generate a board | Boards page, + Board | `BoardGenerator` | A PcbDoc in the template | manual |
| Open Create Project | Create Project in the chooser (the template opens on Home and the dialog follows at once), or the Create Project command on a template tab | `ProjectCreationDialog`, `ProjectCreation` draft | Nothing | manual |
| Pick name, location, stackup, board, options | Create Project dialog | `CreateOptions` | Nothing | manual |
| Show what will be created | Automatic | `plan(_:)` (pure, no disk access) | Nothing | deterministic |
| Create the project | Create | `createProject(from:in:options:)` | The project folder: PrjPcb, sheets, templates, libraries, board, stackup, default output job | deterministic |
| Open the new project | Automatic (the root sheet when the "Open <root sheet name>" option is on) | Workspace | Nothing | automatic |
| Import an existing project as a template | CLI `template import-project <PrjPcb> <name> --to <folder>` or the Session API; the app does not offer it | `ProjectTemplate.importPlan`, `importProject` | A new `.PrjTpl`, all or nothing | manual |

The same creation runs from the CLI (`swiftium template create ... [--dry-run]`). "Initialize a git repository" is
offered on macOS only. A successful Create closes the template tab unless it has unsaved work.

Read more: [project templates](../../ai-reference/features/project-templates.md),
[project creation](../../ai-reference/features/project-creation.md), [template tab](../../ai-reference/features/template-app.md),
[template boards](../../ai-reference/features/template-boards.md).
