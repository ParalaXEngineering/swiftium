# Project templates

Scope: the `.PrjTpl` template model (folder, `template.json` schema, checks, edits, built-ins, catalog, chooser) and its
CLI. Other template files:

| File | Owns |
|---|---|
| [project-creation](project-creation.md) | Creating a project from a template (Session, CLI, Create Project dialog), sheet file names, the default output job |
| [template-sheet-content](template-sheet-content.md) | Generated page content, the title block generator, sheet templates and the title block helper |
| [template-boards](template-boards.md) | Stackup files, generated boards, fab profiles, rule files, via templates |
| [template-app](template-app.md) | The template document in the app: pages, views, bottom bar, identifiers, debug hooks |

<a id="status"></a>
<a id="what-exists"></a>
## What it does

- A versioned template model, its checks and CLI. A template is a workspace document: a `.PrjTpl` opens like a project or
  DbLib in the standard workspace (navigator, tab, window toolbar), never as a modal with its own sidebar.
- Project creation from a template is one all-or-nothing Session action with a CLI verb and the app's Create Project dialog.
  Created projects keep no template information.
- Boards are generated through the Session, CLI and "+ Board".

## Template folder and schema

A `<Name>.PrjTpl` folder holds `template.json` and the native files it references. Schema (version 2; `decode` accepts 1
and 2; v1 files load unchanged: every v2 key is optional and absent keys are not written back):

```json
{"format":"swiftium-project-template","version":2,"name":"Starter","revision":1,"description":"",
 "schematic":{"sheetTemplate":null,"sheetSize":"A4","sheets":[{"name":"Top","role":"root","template":null}]},
 "library":{"links":[{"path":"Library/Parts.DbLib"}],"createLocalLibrary":true},
 "stackups":[{"path":"Stackups/4-layer.stackup","include":true,"default":true}],
 "boards":[{"path":"Boards/80x60.PcbDoc","include":true,"default":true}],
 "vias":null,
 "rules":[{"path":"Rules/Base.RUL","include":true}],
 "outputs":[{"path":"Outputs/Fabrication.OutJob","include":true}]}
```

- `sheetSize` takes `SchematicSheetSize` raw values. Sheet roles: `root`, `power`, `function`, `interfaces`, `mechanical`. A
  sheet's `template` overrides `schematic.sheetTemplate`. A role has no effect in code beyond the root-first rule.
- List order is meaningful; for `rules` it is priority. `default` is optional (absent = not default).
- `vias`: optional relative path to the via library, a `.PvLib` (an older `vias.json` is converted at its first edit);
  `viaSettings` holds its Swiftium-only values ([template-boards](template-boards.md#via-templates)).
- `unit`: `"mm"` or `"mil"` (`ProjectTemplate.unit: LengthUnit?`); absent reads as mm and is not written by `encoded()`; an
  unknown value is refused as a malformed template.json. `ProjectTemplate.setUnit(_:in:)` writes it through `editManifest`.
- `builtIn`: `{name, revision}` on built-in templates only (below).
- v2 sheet keys: `schematic.sheets[].kind` (`top, cover, block, harness, mechanical, revision, classes`; unknown values
  kept), `.size` (overrides `schematic.sheetSize` for an empty sheet; a content sheet keeps its own size), `.content` (a
  `.SchDoc` inside the template, checked by `check`, copied by creation as the sheet, then the sheet template is re-applied
  over it; sheet-content files have no `Category`).
- `schematic.titleBlock` (`generator` "swiftium-title-block", `version`, `company`, `logo` (a template path, checked by
  `decode`), `fields`, optional `size`, `landscape`, `font`; stored only).
- `schematic.sheetTemplates` (optional): further sheet templates `[{"path", "include", "usedBy": [kind]}]` beside the default
  `schematic.sheetTemplate`; absent until a second one is added and removed when the last goes. Further templates are
  `.sheetTemplate` entries (`decode` and `check` cover their paths).
- `library.links[].mode` (`link|copy`; nil = copy inside the template, link for an absolute path); `Resource.fab` /
  `.profile` (provenance tags).

## Session API

`SwiftiumSession/Project/ProjectTemplate.swift` (Sendable values, no main actor):

| API | Behaviour |
|---|---|
| `decode(_:)`, `load(from:)` | `load(from:)` refuses a manifest over 1 MiB; both refuse another `format`, a missing or newer `version` and any path that is absolute (except a link-mode library), has backslashes, NUL, or empty, `.` or `..` components. |
| `entries` | Referenced files by category (sheet template, library, stackups, boards, vias, rules, outputs) with include and default flags. |
| `check(folder:)`, `check(in:)` | Issues (error, warning, info): file missing, unreadable or not a regular file, resolving outside the folder after symlinks; more than one default per list or a default not included; empty, path-separator or case-insensitively duplicate sheet names; root not exactly the first sheet. Library links found are info. A `.DbLib` is parsed with `DatabaseLibrary.definition(at:)`; its connection is never attempted and is reported as not checked. Adds the via library's read and validation issues. |
| `contained(_:in:)` | Every via and board path: resolves symlinks on the nearest existing ancestor and appends the rest, so a not-yet-written file under a symlinked folder (`/tmp` vs `/private/tmp`) passes while `..` or an escaping symlink is refused. |
| `writeStarter(to:)` | Starter (name "Starter", one root sheet "Top", A4, local library, nothing else), staged in a sibling folder and published with `SafeWrite.publishDirectory` (exclusive rename). |
| `duplicate(from:to:)` | Copies the folder through the same staging (refusing a destination inside the source), sets only the copy's `name` (destination base name) and drops `builtIn`, keeping unknown keys (top-level or nested); re-serialized pretty-printed with sorted keys. |
| `sheetTemplate(for: sheet)` | A sheet's template: its own `template`, else the first included further template whose `usedBy` holds the sheet's kind (case-insensitive; the root counts as `top`), else the default. Used by creation, `previewSheet`, the Overview and Default sheets cards and the bottom bar. |

- Both writers refuse a destination that exists or does not end in `.PrjTpl` and remove the stage on failure.
- `checkName` applies the Windows file-name rules (leading or trailing dot, `< > : " / \ | ? *`, control characters, device
  names).

### Manifest edits

Every edit goes through `editManifest`: refuses a template that does not load or is built in, re-reads `template.json`, edits
its raw JSON object (unknown top-level, nested and per-entry keys kept), sets `version` 2, validates the result with
`decode`, serializes it like Duplicate and replaces the file through `SafeWrite.Stage` only while it still holds the bytes
read (checked before staging and at publication; else "template.json changed on disk"). The expected-bytes check is
in-process only (another process can still race the check and the rename).

### Sheets

`ProjectTemplateSheets.swift`: `addSheet(name:kind:size:template:content:at:in:)`, `removeSheet`, `moveSheet(from:to:in:)`,
`renameSheet`, `setSheetKind`, `setSheetSize`, `setSheetTemplate`, `setSheetContent`.

- The first sheet is the root (role root, kind top): it cannot be moved, removed or re-kinded. Names are unique
  case-insensitively. `mechanical` and `harness` kinds map to the roles `mechanical` and `interfaces`; any other new sheet is
  `function`.
- A kind is refused when empty or holding `|` or NUL; `top` is the root's alone; an edit on a manifest with an empty sheet
  list is refused ("no root sheet").
- Content lives at `Sheets/<stored sheet name>.SchDoc`: `setSheetContent` refuses a file another sheet uses and writes the
  content file before the manifest commit (a refused manifest edit leaves it); `renameSheet` moves the sheet's own
  default-path content to the new name (refused if that file exists; a case-only rename keeps the file name). Removing a
  sheet or clearing its content leaves the copied file in `Sheets/` (orphan).
- Every created sheet with a kind (the root counts as `top`) gets the hidden sheet parameter `SwiftiumSheetKind = <kind>`
  (`ProjectTemplate.sheetKindParameter`, written by `SheetFile.create(... parameters:)` through `SchematicEdit.parameters`).

### Library links

`ProjectTemplateLibrary.swift`:

- `addLibraryLink(url, mode:, in:)` (`.SchLib .PcbLib .IntLib .DbLib`): `copy` writes `Library/<file>` through
  `readRegularFile` and `SafeWrite`, keeping the source as the unmodelled manifest key `origin`; `link` stores the file's
  absolute path; a listed path or a missing file is refused.
- `removeLibraryLink(path:in:)` (a copied file stays, an orphan); `setLibraryLinkMode(path:mode:in:)` (link -> copy copies in
  and keeps the old location as `origin`; copy -> link needs `origin` to exist, else "The original location of <path> is unknown; remove it and add the file as a link");
  `setCreateLocalLibrary(_:in:)`.
- `template.libraryStatus(in:)`: one row per link: effective mode, found / missing, and for a copy-mode `.DbLib` whose
  relative database file creation cannot copy along a note (`database file not found`, `database path leaves the project
  folder`); the connection text is only read, never kept; `databaseCopies(of:in:)` is shared with the creation plan.
- A link-mode path is absolute and outside the folder: `decode` skips the relative-path rule for it and `check` looks at it
  where it is (no containment test, never read or copied). It is the only absolute path accepted (`isLinked`); every other
  path stays relative-only.

### Import from a project

`ProjectTemplateImport.swift`:

- `ProjectTemplate.importPlan(from: PrjPcb)` (pure read): `sheets` in PrjPcb document order (name = file name without
  `.SchDoc`, kept as typed, so `[A] COVER` stays; size and `TEMPLATEFILENAME` basename from the sheet record; the first is the
  root, kind `top`; kind guessed from the name after its `[x] ` prefix: cover, bloc / block, harness, mechanical, revision,
  classes; `content` default true for `[A]`..`[Z]` sheets, false for numbered and unprefixed ones), `sheetTemplate` (the
  `.SchDot` of that name in the project folder, a sheet's folder or `Templates/`; none = a note), `board` (first PcbDoc),
  `outJobs`, `libraries` (the project's `.SchLib .PcbLib .IntLib .DbLib` documents; `url` nil = not found, a note), `notes`. A
  sheet or library that does not resolve is a note, not an error.
- `importProject(plan, contentSheets:, name:, to:)` writes `<name>.PrjTpl` all or nothing (a sibling stage, `load` and
  `check` must pass, then `SafeWrite.publishDirectory`; an existing destination or a name in `contentSheets` that is not a
  sheet is refused): sheet template to `Templates/`, sizes differing from the root's kept per sheet, ticked sheets to
  `Sheets/<name>.SchDoc` as `content`, `Stackups/<board>.stackup` (default) and `Rules/<board>.RUL` from the PcbDoc
  (`StackupFile.extract`, `RuleFile.export`; the board itself is not copied), `Outputs/<job>.OutJob`, library links in link
  mode. A board whose stackup or rules cannot be read fails the import.
- Limits: a sheet's own `TEMPLATEFILENAME` differing from the first sheet's is not kept per sheet; a sheet-symbol structure
  is not placed; two references to the same library file give two `library.links` entries; an unreadable link target gets an
  empty `DocumentUniqueId`; a sheet without `TEMPLATEFILENAME` inherits the one sheet template.

## Built-ins

`SwiftiumSession/Project/ProjectTemplateBuiltIns.swift`: `ProjectTemplate.BuiltIn` `.swiftiumDefault` ("Swiftium Default")
and `.empty` ("Empty": one root sheet).

- Swiftium Default: sheets `TOP` (root, top), `MAIN` (function, no kind, no content: the first design page `[1]`; TOP's
  symbol targets it), `COVER`, `BLOC`, `HARNESS` (interfaces), `MECHANICAL` (mechanical), `REVISION`, `CLASSES`; every
  kinded sheet has `content` `Sheets/<NAME>.SchDoc` written by `stageBuiltIn` from the generator before the check
  ([template-sheet-content](template-sheet-content.md)); A4; generated sheet template `Templates/Swiftium Default.SchDot`
  (company "", no logo, `setSheetTemplate(.generate)`); `createLocalLibrary` true, no links; `Boards/80x60.PcbDoc` (4 x M3
  holes at 4 mm inset, 2 mm radius, marked default) added with the Eurocircuits 6C 4-layer 1.55 profile (default stackup,
  `Rules/eurocircuits-6C.RUL` first, the EC 6C via); `Vias/Vias.PvLib` (fab via `v60h25m0mx0`); `Outputs/Default.OutJob`
  ([project-creation](project-creation.md#default-output-job)).
- `writeBuiltIn(_:to:)` and `ensureBuiltIns(in:)` are `async`: content is built in a stage with the public template statics,
  `load` + `check` must show no error, then the `builtIn` key is written last and the stage is published (as
  `writeStarter`). The public `writeBuiltIn` makes a read-only folder, not for user templates. CLI `swiftium template builtin
  "Swiftium Default"|Empty <new.PrjTpl>`.
- Revision refresh: `ProjectTemplate.builtIn` `{name, revision}`; `BuiltIn.revision` is the app's (Swiftium Default 5, Empty 2; bump it when the
  content changes). `ensureBuiltIns` writes a missing built-in and replaces one whose mark is older (new one staged, old folder moved
  aside, new published, old deleted; put back when publishing fails). A same-revision folder is untouched. A folder of that
  name without the `builtIn` key is the user's: never replaced, skipped. A folder already gone at replacement counts as
  refreshed; a failed restore that finds the destination present drops the moved-aside copy.
- Read-only: a template with the `builtIn` key refuses every edit with "Built-in template: duplicate it to edit". The one
  guard is `checkWritable`, at the start of `editManifest` and of the via-file edit, and first (before any file write) in
  every Session static that writes a file into a template (`checkWritable(in:)`: stackup, rule, board, fab profile, library
  link, sheet, sheet template, via adds). `ProjectTemplate.isBuiltIn` is for the UI. `duplicate` drops the key (how "New
  Template" copies a built-in).
- Content limits: content is generated once, when the built-in is written: in a duplicate whose sheet list is edited, TOP's
  symbols and the cover's table of contents keep the old names.

## Catalog, chooser and New Template

- Catalog (`ProjectTemplateCatalog.swift`, pure listing, called detached): `builtIns(in:)` (one row per built-in, a missing one
  a row with its reason), `templates(in:)` (every `*.PrjTpl` folder directly inside, hidden files and other files ignored,
  sorted by displayed name; throws when the folder cannot be read), `row(_:)`. A row: URL, built-in case, decoded template or
  load error, manifest modified date, page count, included boards and the default board.
- Settings keys (`EditorSettings`): `projectTemplatesFolder` (`templatesFolderKey`) and `lastProjectParent`
  (`lastProjectParentKey`), writable folder bookmarks through `setFolder(_:forKey:)` / `folder(forKey:)` (quiet resolution:
  never mounts or asks; the existence check holds the folder's security scope, needed on the sandboxed iPad; throws when the
  folder is gone) / `folderPath(forKey:)` (the bookmarked path even when missing). `BoardViewModel.templateBookmarkKey` (`lastProjectTemplate`, a bookmark)
  preselects in the chooser. No templates folder until the first New Template save or Settings.
- Choose a template: `BoardViewModel.beginNewProject()` creates or refreshes `templateChooser` (`TemplateChooser`:
  `builtIns`, `mine` = the folder's templates plus the last-used template when it loads from elsewhere, `folder` none / found
  / missing(path), `lastUsed`, `selection`, `error`), leasing the folder and the last-used template while listing. Selection:
  the current one if it still loads, else the last used, else Swiftium Default. `createFromChooser()` opens the selection with
  `openTemplate` (folder leased so the tab shares it; the last-used row opens with its resolved bookmark URL), puts it on Home,
  closes the chooser and calls `beginProjectCreation()`; the dialog's `closesTemplate` marks a tab the chooser opened. A
  template that no longer loads stays in the sheet with its error and its new tab closes. `setTemplatesFolder(_:)` stores the
  folder and relists.
- App `Swiftium/Project/TemplateChooserSheet.swift`: Built in and My templates rows (Last used pill, load error in red), folder
  path with Change…, the empty band "No templates folder yet…" with Choose Folder…, the missing band with Locate…; footer New
  Template…, Open Template… (any `.PrjTpl`, opened as a tab on Home), Edit Template (`template-chooser-edit`, enabled when the
  selected row loads, built-ins included: read-only with the Duplicate banner), Cancel, Create Project (disabled for a row that
  does not load).
- New Template: `newTemplate(name:from:in:remember:)` refuses a bad or taken name (`templateNameIssue(_:in:)`: empty,
  `checkName`, `<name>.PrjTpl` exists there), leases the folder (writable), writes missing built-ins and `duplicate`s the
  chosen built-in to `<folder>/<name>.PrjTpl`, stores the folder as `projectTemplatesFolder` when `remember`, closes the chooser
  and opens the new template on Home. Sheet `NewTemplateSheet`: Name (inline error, Create disabled), Start from (Swiftium
  Default | Empty), Save in (defaults to the templates folder), "Remembered as the templates folder" (on), Will be created.
  "Import from a project…" is not offered in the app.
- Settings > Projects: Project Templates, Templates folder (path, "Not set: asked when you save your first template", red
  "(missing)" with Locate…, Choose…, Reveal in Finder on macOS). No "Default template" picker: the last-used template is
  always preselected.

## CLI

`SwiftiumKit/Sources/swiftium/TemplateCommands.swift` and siblings. Malformed arguments exit 64, refusals 1.

| Command | Does |
|---|---|
| `template list <folder> [--json]` | Name, revision, sheets, counts per category, resources |
| `template check <folder> [--json]` | Exit 1 on any error issue |
| `template starter <new.PrjTpl>`, `template duplicate <source> <new.PrjTpl>`, `template builtin <name> <new.PrjTpl>` | Writers above |
| `template create ...` | [project-creation](project-creation.md#cli) |
| `template sheets <t.PrjTpl> list [--json] \| add <name> [--kind k] [--size s] [--template p] [--content file.SchDoc] [--at n] \| remove <name> \| move <name> <index> \| rename <old> <new> \| kind <name> <kind\|none> \| size <name> <size\|none> \| content <name> <file\|none> \| template <name> <path\|none>` | Sheet edits |
| `template sheet-template <folder> ...` | [template-sheet-content](template-sheet-content.md#cli) |
| `template library <folder> list [--json] \| add <file> [--mode link\|copy] \| remove <path> \| mode <path> link\|copy \| local on\|off` | Library links (default mode copy; `add` and `mode` print the manifest path) |
| `template import-project <PrjPcb> <name> --to <parent> [--content <sheet>\|none]... [--dry-run] [--json]` | Import (no `--content`: the plan's ticks; `none`: no content; `--dry-run` prints sheet / sheet-template / board / outjob / library / note rows or the plan as JSON) |
| `template stackup`, `template rules`, `template vias`, `template fab` | [template-boards](template-boards.md) |

<a id="limits-and-known-bugs"></a>
## Contracts and limits

- Paths are a trust boundary: lexical refusal at decode, symlink containment at check. A copied folder keeps symlinks as
  links; check reports them if they escape.
- No DbLib connection test (no cheap Session API exists without network login).
- Libraries-settings links and Link to Copy of an absolute link read the path with no security scope (iPad / sandbox: shown
  Missing).
