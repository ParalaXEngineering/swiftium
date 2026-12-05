# Project creation from a template

Scope: creating a project folder from a `.PrjTpl` (Session API, CLI, the app's Create Project dialog), created sheet file
names and the built-in default output job. The template model is in [project-templates](project-templates.md).

<a id="create-project"></a>
## Session API

`SwiftiumSession/Project/ProjectCreation.swift` (Sendable values, no main actor):

| API | Behaviour |
|---|---|
| `CreateOptions(name:stackup:board:generate:gitInit:parameters:)` | `stackup` / `board` are manifest paths of included entries (nil: none); `parameters` default to `ProjectParameter.defaults`. `generate` (a `BoardGenerator.Options`, nil: none) puts a generated board in the project as `<name>.PcbDoc` (a project member) instead of a template board (both set: refused); `createProject` writes it with `BoardGenerator.write`, the chosen `stackup` as its stack (none: the generator default) and the template's unit; `plan` throws the generator's refusal of a bad size. Included rule files and via templates apply to it as to a copied board; an output job binds to its name. The template folder is not changed. |
| `defaultOptions(named:)` | The included stackup and board marked default; none when none is marked (never an arbitrary first entry). |
| `plan(_:)` | Pure, no disk access: the relative paths that will be created, in the order below (the dialog's "Will be created" list). Throws on an invalid project or sheet name, a stackup / board that is not an included entry of that category, a name collision, `gitInit` off macOS, or a template whose first sheet is not its only root sheet. |
| `createProject(from:in:options:)` | Writes `<parent>/<name>/` and returns `Created` (`project`: the `.PrjPcb`; `paths`: the relative paths written, from the manifest read by this call). |

## Contents

In plan order (PrjPcb membership follows the same order):

| Path | Source | In PrjPcb |
|---|---|---|
| `<name>.PrjPcb` | `ProjectDocument.newProject().replacingParameters` plus `addingDocument` (native unique IDs via `documentUniqueID`), written once | - |
| `[<prefix>] <sheet>.SchDoc` (`sheetFileNames`) | `SheetFile.create` with the sheet's size (else `schematic.sheetSize`) and `sheetTemplate(for:)`; a sheet with `content` is that file with the sheet template re-applied (`SheetFile.create(content:template:)`, fonts merged) | yes |
| `Templates/<file>.SchDot` | each distinct sheet template, copied first; sheets store the relative `Templates\<file>.SchDot` | no |
| `Libraries/<file>` | each copy-mode `library.links` file | yes |
| `Libraries/<name>.SchLib`, `.PcbLib` | `LibraryFile.create` when `createLocalLibrary` | yes |
| `<file>.PcbDoc` | the chosen board, or the generated `<name>.PcbDoc` (none chosen or listed: no board; never fabricated) | yes |
| `Stackups/<file>.stackup` | the chosen stackup | no |
| `Rules/<file>.RUL` | every included rule file, manifest order, bytes kept | no |
| `<file>.OutJob` | every included output job (bound, below) | yes |
| `<name>.PvLib` | the template's `vias` file, its own name | no |
| git repository | `git init --quiet` when `gitInit` | - |

- Rules into the board: with a board chosen, the staged rule copies are merged (`RuleMerge`, sources named by file name,
  first file wins) and imported in merge mode into the staged board (`importEdit(onto:replace: false)`, as `rules import`;
  missing classes are no failure) before the member IDs are read. An unreadable file, merge error, refused import or a board
  without binary Rules6 refuses the whole creation ("Importing the template rules into <board> failed: ..."). No board
  chosen: rule files are only copied.
- Via templates into the board: [template-boards](template-boards.md#created-board) (`ProjectTemplate.importRules`).
- Link-mode libraries: nothing is written; the project references the file with a path relative to the project folder
  (`..\..\Shared\Parts.SchLib`; the stage is the project's sibling, so it resolves after publication) and its
  `DocumentUniqueId` when the file is readable. `plan()` and `Created.paths` leave links out. A linked file missing at creation
  does not fail it.
- Sheet template images: beside each sheet template copied to `Templates/`, the linked (not embedded) images that resolve
  beside it are copied (by base name, once: two sheet templates in different folders linking one name with different bytes
  give the second one's sheets the first image; not listed in `plan` or `Created.paths`).
- DbLib database files: a copied `.DbLib`'s relative database file (`Data Source` / `DBQ` .mdb .accdb .xls .xlsx .db .sqlite,
  `\` or `/`) is copied beside it keeping its relative path (`Libraries/Data/parts.mdb`; `plan` lists it after the DbLib; once
  when two share it); one not found inside the template, or whose path leaves the new project folder, is skipped; absolute
  paths and SQL Server strings are linked, nothing copied.
- Copied files keep their bytes, except the chosen board (rules, via templates) and every `.OutJob` (sources bound, see Default output job).

## Sheet file names

`ProjectTemplate.sheetFileNames(_:)` (`ProjectCreation.swift`) is the one place a created sheet's file name comes from
(`plan`, `createProject`, the Workspace "Will be created" list, CLI `template create [--dry-run]`).

- Each sheet becomes `[<prefix>] <name>.SchDoc`: a fixed kind takes its letter from `ProjectTemplate.kindPrefixes` (top `0`,
  cover `A`, block `B`, harness `C`, mechanical `D`, revision `E`, classes `F`; the root is `top` when it has no kind); any
  other sheet a digit `1`, `2`... by its place among those sheets in list order.
- A name that already starts with `[...]` is kept as typed, never doubled; it still counts for the digits.
- Template-internal content paths stay `Sheets/<sheet name>.SchDoc` (no prefix).
- Swiftium Default gives `[0] TOP`, `[1] MAIN`, `[A] COVER`, `[B] BLOC`, `[C] HARNESS`, `[D] MECHANICAL`, `[E] REVISION`,
  `[F] CLASSES`.

## Guarantees

- Collisions: two outputs with the same path, or a file and a folder with the same name (case-insensitive), are refused in
  `plan` (never renamed).
- All-or-nothing: refuses a location inside the template folder, any `check(in:)` error for a file it copies (other errors,
  such as an unchosen missing board, do not block; escaping symlinks are such errors) and an existing destination. It fills a
  sibling stage `.swiftium-project-<UUID>` (0o755), re-resolving each file's symlinks right before the read (refusing a source
  that now resolves outside the template folder) and writing a fresh file with `SafeWrite.write`; it reopens the PrjPcb,
  requires every member to resolve and every planned path to exist, then publishes with `SafeWrite.publishDirectory`
  (exclusive rename). A refused existing destination is left untouched. Source containment is rechecked per path, not by
  descriptor: a folder swapped for a link between recheck and read can still redirect it (the final file opens with
  `O_NOFOLLOW | O_NONBLOCK`, so a swapped-in link or FIFO is refused, and must be regular). Any error after staging leaves no destination and
  removes the stage (if that removal fails, the error names the original failure and the retained stage).
- Git: macOS only; `git init --quiet <stage>` with only `PATH=/usr/bin:/bin`, `HOME` and `LANG` / `LC_ALL=C` (no inherited
  `GIT_*` variables); a launch failure or non-zero exit fails the creation with the first stderr line. The binary is the real
  git behind the xcode-select shim (`xcode_select_link` target, else CommandLineTools, else `/Applications/Xcode.app`), else
  `/usr/bin/git`: the shim runs `xcrun`, which refuses inside the App Sandbox. A Mac without Command Line Tools or Xcode has
  only the shim, so the option fails with its error in the dialog and creates nothing. `git init` blocks one task thread
  while it runs.

## CLI

`template create <template.PrjTpl> <parent-folder> --name <Name> [--stackup <manifest-path>|none] [--board
<manifest-path>|none] [--git] [--dry-run] [--json]`:

- Without `--stackup` / `--board` the template defaults apply (resolved from the CLI's own read of the manifest, so a
  manifest edited during the command can fail on a removed choice).
- Prints the relative paths written, or `{"created":[...],"project":"<absolute PrjPcb path>"}` (`--dry-run` prints the plan,
  writes nothing, `"project":null`).
- Malformed arguments (a missing positional or `--name`, an option without a value or with a value starting with `--`) exit
  64; template, plan and creation failures exit 1.

## Default output job

Swiftium Default carries one output job, `Outputs/Default.OutJob`: three media and seven outputs (five from the native
generators, two Altium-only records).

| Medium (index) | Type | Folder | Outputs (type, name) |
|---|---|---|---|
| Production (1, target) | GeneratedFiles | `Outputs\<date>_<project>_<revision>\Fabrication` | `Gerber X2` Gerber X2 Files, `NC Drill` NC Drill Files, `ODB` ODB++ Files (Altium-only) |
| Assembly (2) | GeneratedFiles | `...\Assembly` | `BOM_PartType` Bill of Materials, `Pick Place` Pick and Place |
| Documentation (3) | Publish | `...\Documentation` (file `Schematics`) | `Schematic Print` Schematic Prints, `PCB Print` Assembly Drawings (Altium-only) |

- Folder keys in `[PublishSettings]`: `OutputBasePath<m>=Outputs\`, `OutputPathMedia<m>` / `OutputPathMediaValue<m>` =
  `=CurrentDate+'_'+ProjectName+'_'+PRJ_Revision`, `OutputPathOutputer<m>=[Output Custom]` with
  `OutputPathOutputerValue<m>` Fabrication / Assembly / Documentation; `[GeneratedFilesSettings]`: OpenOutputs 1,
  AddToProject 1, others 0, no `RelativeOutputPath`.
- Where: `OutputJobText.defaultJob(named:)` (`OutputJobFile.swift`) builds it with `newJob` and the structural edits
  (`renameMedium`, `addGeneratedFilesMedium`, `addOutput`), renames the add-output path's `PDF` medium to Documentation,
  replaces the two settings sections, re-parses and refuses on any `authoringIssue`; the Publish medium has PDF keys
  (PublishMethod 1, bookmarks, nets info...); `stageBuiltIn` writes it (manifest path `ProjectTemplate.BuiltIn.defaultOutputJob`).
- Document references in the template: placeholders `[PCB Document 1]` (Gerber, drill, pick and place, ODB++, PCB print),
  `[Project]` (BOM), `[Project Physical Documents]` (schematic print, also in each configuration record's `DocumentPath`). A
  project must not keep `[PCB Document 1]`.
- Binding: project creation (`ProjectTemplate.fill`, `.copy` step of every `.OutJob` of any template) binds the copy with
  `OutputJobText.bindingTemplateSources(board:)`: every output on `[PCB Document 1]`, or with a configuration item on it, names
  the created board's file name (through `setSource`; both `OutputDocumentPath` and the configuration items); a BOM on
  `[Project Physical Documents]` moves to `[Project]`; schematic prints keep `[Project Physical Documents]`. No board chosen:
  PCB outputs stay unbound (empty `OutputDocumentPath` and `DocumentPath`; the runner then uses the project's PcbDoc once one
  is added). A job Swiftium cannot parse is copied as is.
- Limits:
  - ODB++ (`ODB`, Production position 3) and PCB Print ("Assembly Drawings", Documentation position 2) are Altium-only raw
    records (no generator, source bound to the board on creation); the runner skips them ("Altium-only output") and
    per-output edits (rename, move, delete) refuse them (`unsupportedGenerator`).
  - Left out: verification outputs (DRC, ERC, differences, footprint comparison), STEP, extra BOM variants, the printer
    medium. Gerber X2, not RS-274X `Gerber`; generator configurations are Swiftium's short records (`GerberUnit`,
    `NumberOfDecimals`, `Units`...).
  - Enabled follows the target medium: with Production the target, BOM and pick and place read as disabled and the
    schematic print keeps only its scalar enable. A run without an explicit output list writes the Production outputs and
    the schematic PDF; pick the Assembly outputs explicitly.
  - The folder expression uses `ProjectName` (a Swiftium-resolved special string) and `PRJ_Revision` (a default project
    parameter), empty in a new project (the folder ends `_`). Medium order is Production, Assembly, Documentation: only
    GeneratedFiles media move with the structural edits; a move leaves the keys out of line order.

## Create Project dialog

`Project/ProjectCreationDialog.swift`, a `ModalShell` sheet; draft `ProjectCreation` in `BoardViewModel.projectCreation`,
made by `beginProjectCreation(location:)` from the tab's loaded template.

- First row "Template <name> <folder or built in> Change…" (Change… = `endProjectCreation()` then `beginNewProject()` in one
  main-actor turn). Choose a template and this dialog share one `.sheet(item:)` in `EditorShell` (enum `ProjectModal`,
  constant id): switching swaps the content instead of racing a dismiss against a present.
- Name (default "Untitled"); Location (Choose…; defaults to `lastProjectParent`, none until picked); Stackup and Board
  template chip rows of the included entries plus None, the template's default preselected (`defaultOptions`); "This template
  has no board templates." when it lists none. The Board row has a "Generate" chip (before None): a Standard menu (Custom
  size, or a `BoardGenerator.Standard`) and, for Custom size, Width, Height and Corner radius in the template's unit
  (`BoardForm`, no holes, `ProjectCreation.generateForm`, `createOptions`); a bad size shows the generator's message in red and
  disables Create; the plan row of a generated board reads "generated W x H mm" or the standard's title.
- Options "Initialize a git repository" (macOS only) and "Open <root sheet name>" (on). "Will be created": `plan` of the draft
  on every change (`PlanGroup.groups`), its error in red instead. Project parameters are the Settings > Projects defaults.
- Create (default action) is disabled without a location, while the plan throws, while busy or while the window loads.
- `BoardViewModel.createProject(_:)` leases the picked parent (writable) and the template folder for the write (closing the
  template tab meanwhile cannot end the read), holds `isLoading` while `ProjectTemplate.createProject` runs detached (no other
  open starts), and on a refusal keeps the dialog open with the error. On success it saves the parent's folder bookmark for
  the PrjPcb and as `lastProjectParent`, opens it with `openProject` (recent entry), closes the dialog, selects the project in
  the navigator, closes the source template tab (kept open when `hasUnsavedWork`: a manifest edit in flight or an open via
  edit sheet) and, with the Open <root sheet name> option on, opens the root sheet; if it does not open, the dialog says "Created <path> but
  could not open it".
- The dialog cannot be dismissed while busy; closing its template tab (or Close All) dismisses it; a dialog or window gone
  when the write finishes leaves the complete project on disk unopened. Cancel and a swipe dismiss call
  `endProjectCreation()`, which closes a tab the chooser opened (unless it holds unsaved work). `createProject(in:named:)`
  remains for tests.
- New Project (`new-project`, also with no window via `pendingLaunch = .newProject`): `beginNewProject` shows Choose a
  template ([project-templates](project-templates.md#catalog-chooser-and-new-template)).
- Limits: the dialog's plan comes from the template loaded with the tab; the write re-reads the folder. When the created
  paths differ from the shown plan, the project still opens and the window's error line says the template changed
  meanwhile. A window closed while `openProject` is still suspended is not rechecked afterwards.
- Identifiers: `template-create-dialog`, `-name`, `-location`, `-change`, `-stackup-<index>` / `-none`, `-board-<index>` /
  `-none` (index among the included entries, 0-based; VoiceOver labels add "default" for the starred one),
  `-board-generate`, `-generate-standard`, `-generate-width`, `-generate-height`, `-generate-radius`, `-git` (macOS),
  `-open-sheet`, `-plan`, `-confirm` (each after `template-create`).
