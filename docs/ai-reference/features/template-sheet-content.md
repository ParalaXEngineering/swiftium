# Template sheet content and title blocks

Scope: generated default-page content, the `.SchDot` title block generator, a template's sheet templates (Session edits,
workspace model, Sheet Template page, title block helper) and their CLI. Template model: [project-templates](project-templates.md).

<a id="title-block-generator"></a>
## Generated page content

`SwiftiumSession/Schematic/SheetContentGenerator.swift`: `data(kind:pages:size:)` / `schematic(...)` build one plain SchDoc per
kind in `kinds`; unknown kinds throw.

- Every page has a hidden `Title` sheet parameter that the title block's `=Title` shows (Top, Cover, Block Diagram,
  Harnesses, Mechanical, Revision History, Net classes; the sheet template's own `Title` = "" is not applied over it).
- Every page but TOP has a header (`=ProjectName` left, heading centred, `=CurrentDate` and `=PRJ_Revision` right).
- Cover: table of contents (lettered pages, then numbered, padded to 8 rows with dotted lines), four notes (informational
  grey, cautionary yellow, critical red, layout blue), "Revision status" legend (Draft, Feature freeze, In production).
- Block: placeholder blocks joined by labelled lines and a colour legend.
- Harness (High speed / Standard / Custom), Mechanical (PCB holes / Fixation hardware / Other BOM), Classes (Power / Analog /
  High speed / Project): column tables. Revision: Date / Revision / Description with one row.
- TOP: one sheet symbol per other page naming its created file (`pages` = `sheetFileNames` output): numbered pages as large
  symbols in a 4-wide grid, fixed pages as a row of small symbols above the title block.
- Records are written with `Schematic.add` / `insert` and `preservingData`. The sheet template is applied over it at
  creation (`SheetFile.create(content:template:)`, fonts merged). The Default Sheets page previews it (`previewSheet`).
- Limits: content positions use one inset (60 x 10 mil) for every sheet size, not the per-style border margin. No harness
  connector, components or net class directives are placed: no part data, no `.Harness` file.

## Title block generator

`SwiftiumSession/Schematic/SheetTemplateGenerator.swift` writes a `.SchDot`:

- `schematic(_ options) -> Schematic` (the helper's live preview) and `write(_ options, to: url, replacing: false) async`
  (staged, verified by a reopen; an existing destination is refused unless `replacing`; the name must end in `.SchDot` and
  pass `ProjectTemplate.checkName`).
- `Options` (Codable): `company`, `logo` (PNG, JPEG or BMP bytes; refused over 2 MB or 2000 px), `size`
  (`SchematicSheetSize`), `landscape` (default true), `fields` (`title, project, revision, author, checked, date, status,
  variant, sheet`; `sheet` always drawn), `font` (`system`: the sheet's system font, FontID 1; `timesNewRoman`, default: Times
  New Roman 10 / 10 bold labels / 15 bold title, appended to the font table).
- Records, from `SchematicDocument.newSheet(size:)`:
  - The sheet record (RECORD 31) with `SheetStyle`, `WorkspaceOrientation`, `BorderOn=T` (native border and zones: A4 gives
    1-4 / A-D), `TitleBlockOn=F`. Zones are the sheet's native ones, not records.
  - The block as lines (RECORD 13, black, width 1): 60 units high, 400 units of fields in three columns plus a 230-unit logo
    column, anchored bottom-right inside the border margin (the same absolute size on every sheet size).
  - Labels (RECORD 4): `=Title` (title font, left), `Project:` `=ProjectName`, `Author:` `=Author`, `Date:` `=CurrentDate`,
    `Revision:` `=PRJ_Revision`, `Status:` `=PRJ_Status`, `Variant:` `=VariantName`, `Checked:` `=CheckedBy`, `Sheet
    =SheetNumber of =SheetTotal` (labels bold middle-left, values middle-right; a field left out leaves its cell empty, the
    grid is fixed).
  - The logo as an embedded image (RECORD 30, `EmbedImage=T`, BMP pixels in `Storage` under `TitleBlockLogo.png|jpg|bmp`)
    aspect-fitted in the logo column; the company name is drawn there only when there is no logo (company "" and no logo leave
    the column empty: the Swiftium Default).
  - Hidden sheet parameters, written for each of title, author, checked that is in `fields`: `Title` = "" and `Author`, `CheckedBy` = `*` (unset, so `=Author` / `=CheckedBy`
    fall through to the project parameters, Settings > Projects defaults).
  - Record order: lines, labels, image, parameters. `SheetFile.create(template:)` carries the template anchor, fonts merged,
    image and parameters, and `TEMPLATEFILENAME`.
- Limits: standard sizes only; one block style; the logo column keeps its place without a logo; `system` is the sheet's
  FontID 1, not a platform font.

## Sheet templates in a template

Session `SwiftiumSession/Project/ProjectTemplateSheetTemplate.swift`.

- `ProjectTemplate.setSheetTemplate(_ source: SheetTemplateSource?, fileName: String?, in: folder) async throws -> String?`
  (the manifest path, nil when cleared) edits `schematic.sheetTemplate` and `schematic.titleBlock` of the raw manifest
  (unknown keys kept; version 2; a manifest changed since its read is refused; files this call created are removed when the
  manifest edit fails):
  - `.generate(SheetTemplateGenerator.Options)`: writes `Templates/<fileName>.SchDot` (default name `TitleBlock`; passes
    `checkName`) and sets `titleBlock` (`generator`, `version` 1, `company`, `fields` raw values, optional `size`,
    `landscape`, `font`: absent = the helper's defaults) and `schematic.sheetSize`. The logo is embedded and also copied to
    `Templates/<fileName>-logo.<png|jpg|bmp>` (`titleBlock.logo`); a generate without a logo leaves an earlier copy on disk;
    a logo it creates is rolled back on failure. Re-generating the file the manifest's `titleBlock` owns replaces it (and its
    logo copy); any other existing file of that name, or an existing logo copy not named by `titleBlock.logo`, is refused. Drops a further entry with the path it makes the default.
  - `.importFile(URL)`: a `.SchDot` (must parse) is copied to `Templates/<its name>` (`fileName` renames); a name held by
    different bytes is refused, the same bytes are accepted; `titleBlock` is cleared. Drops a further entry with the path it makes the default.
  - `nil`: clears both keys; the files stay. Per-sheet `template` entries are untouched.
- `readSheetTemplates(template, issues:, in:) -> [SheetTemplateReport]` (off the main actor): one report per
  `.sheetTemplate` entry, the default first: path, `generated` (the default while a `titleBlock` exists), `isDefault`,
  `kinds` / `include` (a further one's), the `Schematic` (`SchematicDocument(contentsOf:)`), `size` (from `SHEETSTYLE`), the
  `=Name` labels, `hasLogo`, `linkedImages` / `missingImages` (`linkedImages(of:beside:)`, resolved as
  `SchematicLinkedImages.resolve`: the relative path, else the base name), `fonts` (first use first, repeats left out),
  `usedBy` (default sheets `sheetTemplate(for:)` gives it), or `error`.
- Further sheet templates: `addSheetTemplate(importing:in:)` (copies like `.importFile`; refused when already the default or
  listed), `duplicateSheetTemplate(_:in:)` (any entry, to `Templates/<name> copy.SchDot`, then `copy 2`...; no kinds; removed
  if the manifest edit fails), `setSheetTemplateUse(_:usedBy:include:in:)` (nil keeps; a kind is free text without `|` or
  NUL), `removeSheetTemplate(_:in:)` (further ones only; the file stays).
- `locateLinkedImage(_ name:, for path:, from picked:, in:)`: copies the picked image beside the sheet template under the
  link's base name; the `.SchDot` is not rewritten. Refused when the image is not missing, over 16 MB (checked before the
  read) or not decodable.

## Workspace and app

- `ProjectTemplateViewModel`: `sheetTemplateReports`, `sheetTemplateSelection` (an edit selects the path it returns),
  `sheetTemplateReport` (the selected one, else the first; Overview and the helper read the default),
  `generateSheetTemplate(_:fileName:)`, `importSheetTemplate(_:replacing:)` (the default when there is none or `replacing`,
  else a further one), `duplicateSheetTemplate`, `setSheetTemplateUse`, `locateLinkedImage(_:picked:)` (starts the picked
  URL's access; the preview key holds the missing image names so the canvas redraws), `removeSheetTemplate()` (the default
  clears `sheetTemplate` and `titleBlock`; a further one leaves the list). One edit at a time (`stackupBusy`), the folder
  leased, a reload after; a refusal shows in `sheetTemplateError`.
- Bar (`ProjectTemplateBar.swift`): Size, Orientation, Fields, Logo (`embedded`, `linked`, `linked, missing`, `none`), Fonts,
  Made by, Company (generated default only), Kinds (further only), Used by, Default; `BarRequest.replaceSheetTemplate`,
  `BarRequest.locateImage(name)`.
- `ProjectTemplateSheetTemplatePage` draws the template in the real sheet canvas (`TemplateCanvas`,
  [template-app](template-app.md#page-views)); per missing linked image the band "Logo file missing: <name>. Sheets show an
  empty frame until it is found beside the sheet template." with Locate... (PNG, JPEG, BMP); "No sheet template. Sheets are
  created plain." when none.
- `TitleBlockHelperSheet` (`ModalShell`): company, logo (refused over the generator's limits with the reason), size,
  orientation, fields (Sheet N of M locked on), font, file name, live preview (debounced 200 ms); Save is disabled while
  another edit runs and the sheet closes only after a successful edit.
- Limits: the page shows orientation only for a generated file; the helper writes the default only (one `titleBlock`);
  Duplicate of a sheet template outside `Templates/` does not carry its linked images; Locate copies, it does not embed;
  regenerating replaces the file before the manifest edit, so a failed manifest edit leaves the new file; the helper's logo
  read follows a symlink inside `Templates`.

## CLI

- `sheet-template generate <new.SchDot> [--company <name>] [--logo <file>] [--size A4] [--portrait] [--fields
  title,project,...] [--font system|times] [--replace] [--json]` (`SwiftiumKit/Sources/swiftium/SheetTemplateCommands.swift`); unknown field or
  size exit 1, a bad font 64.
- `template sheet-template <folder> generate [--company s] [--logo file] [--size A4] [--portrait] [--fields a,b] [--font
  system|times] [--name file] | import <file.SchDot> [--name file] | remove [path] | add <file.SchDot> | duplicate <path> |
  use <path> <kind,kind|none> [--exclude] | locate <path> <image name> <file>`: `remove` without a path, `generate` and
  `import` call `setSheetTemplate`; `remove <path>` removes a further sheet template; `add`, `duplicate` print the new path;
  `use` sets the kinds, `--exclude` stores `include: false`; `locate` copies the image beside the sheet template; `--name` is
  the file name in `Templates/`, with or without `.SchDot`; prints the manifest path (except `remove <path>`); options parsed by the same
  `sheetTemplateOptions` as the top-level command.
- `sheet-new --template` creates a sheet from a `.SchDot`.
