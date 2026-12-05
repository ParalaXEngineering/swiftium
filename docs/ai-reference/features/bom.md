# BOM and ActiveBOM

Scope: compiled project BOMs, BomDoc (ActiveBOM) inspection and the BOM tab, component-type BOM inclusion, OutJob BOM
grouping, sorting and BomDoc-sourced runs, and BomDoc authoring (two header keys and manual / default solutions). CSV and
XLSX / XLTX templates are in [outputs](outjob-and-outputs.md).

<a id="status"></a>
<a id="what-exists"></a>
## What it does

- Compiled BOM CSV / XLSX and stored / live BomDoc inspection and probing.
- BomDoc authoring writes `CURRENCY` and `PRODUCTIONQUANTITY` in place and adds, removes and pins solutions
  ([authoring](#native-authoring)). Everything else in a BomDoc stays read-only.

## Tables and identity

- Compiled project BOMs use physical fitted / included components and variants.
- BomDoc displays every available stored column, variant quantities and read-only live lines for placed parts absent from the
  stored BomDoc, with exact catalog identity joins, reserved stored line numbers and explicit derived IDs. Incomplete or
  duplicate keys keep placement refusals; no-BOM components do not inflate quantities or unmatched counts. Selection clears
  when a derived ID changes meaning. Native table rows / columns are guarded against stale variant state; `BomNativeSelection`
  re-applies the bound selection to the native table after row / column reloads (macOS).
- Stored / live lines link to Design Probe, Go to Design and Variant Manager. A component probe's BomDoc card opens the BOM
  tab with the filter cleared and the line selected and centred (`BoardViewModel.pendingBomReveal`: applied when the tab's
  lines are joined with the card's compile and the line still has the card's catalog ID, then the one-shot
  `BomViewState.reveal`).
- PCB-only joins use native library / item / managed identities, excluding unrelated repeated labels. PCB labels are
  physical designators (owned designator text, `SOURCEDESIGNATOR` fallback), so pasted fiducials list as PCB-only in
  `compile --check`.
- The Library Reference / `LibRef` column (BOM tab, `bom --csv`, OutJob BOMs) is the part's Design Item ID (an alternate
  part's own), empty when the part has none (a part that stores only `LIBREFERENCE` prints empty); lines group on it.
- A column header click sorts naturally (R2 before R10; `BomViewState.order`, `rows(_:)`, key path `Line[cell:]`); no sort
  keeps the BomDoc line order. `BomEditor` re-sorts in `.onChange`, never in `body`; the editor body does not read the
  selection.
- Filtering: an inline "Filter lines" field above the table (`InlineFilterBar`, `bom-filter`); the toolbar keeps Columns (and
  the iPad's Select Rows), no filter button.
- Standalone BomDoc shows stored records without invented project totals or probes. Logical multiline records and later
  continuation fields are preserved in parsing. BOM fields expose stored supplier / pricing values, not a live refresh /
  formula engine. Bottom-bar details keep Show all.
- Parsing reads raw logical records (continuations joined); a key stored twice reads the first one; `USERCOMMENTS` is the line's
  component Comment; a changed `CURRENCY` converts no price.
- `Supplier Subtotal <k>` (tab cell, `BomTable.subtotal`): solution k's stored `BESTUNITPRICE` times the line's quantity, in
  the price's own text (symbol or currency text kept, its decimals, 2 when it has none); only a plain dot-decimal price is
  multiplied, anything else (comma, second dot, leading or trailing dot, no number, empty) prints empty; no quantity price
  breaks.

## BOM inclusion by component type

- `PcbComponentKind.includedInBOM`: Standard, Mechanical, Net Tie (In BOM) and Jumper are in the BOM; Graphical, Net Tie (No
  BOM) and Standard (No BOM) are not.
- The schematic kind alone decides: `CompiledProject.components` (`includedInBOM`) sets it from the part's kind, matched PCB
  component or not; the BOM export, the ActiveBOM lines and the compile's BOM queries read it.
- The schematic Type is set in the placed part's (and the SchLib component's) Properties Type picker (`LibraryProperties`
  `componentKind`): seven types written as schematic tokens (`PcbComponentKind.tokens`, shared with the PCB writer: Standard
  (No BOM) as `COMPONENTKINDVERSION2=5` alone, Jumper `COMPONENTKINDVERSION3=6`, a missing `COMPONENTKIND` staying missing
  while it reads 0); an unmapped stored combination is shown as stored, read-only. Update PCB carries it to the footprint
  ([eco-sync](eco-sync.md)).
- The PCB Type stays editable in PCB Properties ([pcb-editing](pcb-editing.md#component-type)) but is not read by the BOM.
  Pick Place is a PCB output and follows the PCB Type (`PickPlace.table`: Mechanical, Graphical, Net Tie (No BOM) never placed;
  Standard (No BOM) per `IncludeStandardNoBOM`).

## OutJob BOMs

- Output jobs generate `[Project]` BOMs from the whole compiled project.
- A run writes the output's `VisibleOrder` columns in order; with `ColumnNameFormat=CaptionAsName` the CSV header uses the
  caption names (`Designator`, `LibRef`; Comment is `Name` for a BomDoc source, `Comment` for a `[Project]` source); the xlsx
  keeps Swiftium's names for its template columns.
- Not Fitted units the output variant marks are left out unless the output's `General` says `NotFitted=True` (then on their
  own not-fitted line, quantity 0, `Fitted` column `Not Fitted`); the output's `NotFitted` decides, not the BomDoc's
  `GeneralOptions.NOTFITTED`.

<a id="group-and-sort-order"></a>
### Group and sort order

- Every OutJob BOM (both sources) groups and sorts as its output's `GroupOrder` and `SortOrder` items say
  (`OutputJobPlan.configuration` keeps both raw; `ProjectBOM(_:groupOrder:sortOrder:)`, parsing `ProjectBOM.orderItems`).
- Lines group on the `Column=True` columns, always split on fitted (also when the grouping lacks `Fitted`); an empty
  `GroupOrder` lists one line per unit.
- `SortOrder` (`Column=Up|Column=Down`, in order) sorts naturally on each column in turn, then on the first designator;
  `Fitted=Up` sorts Fitted before Not Fitted (text order).
- A column is `LibRef`, `Comment`, `Footprint`, `Designator`, `Quantity`, `Fitted` or `Description` (the component
  description, `COMPONENTDESCRIPTION`, unless a part parameter has that name), else a part parameter by name (empty when
  absent). LibRef, Comment, Footprint or Description values that differ inside one line print distinct, natural, `, ` joined.
- The items `LibRef=True|Comment=True|Footprint=True` and `Designator=Up|Comment=Up|Footprint=Up` (every Swiftium-added
  output) give the fixed grouping and first-designator order; an output without the items keeps them. The BOM tab and `bom
  --csv` use the fixed ones. Swiftium never edits the two items: the OutJob writer keeps them byte for byte.

### BomDoc-sourced runs

An OutJob BOM whose source is a BomDoc (`[ActiveBOM Document]` or its path):

- `ProjectBOM(_:bomDoc:includeNotFitted:)` through `ProjectSession.billOfMaterials(variant:bomDoc:)` is the `[Project]` BOM of
  the output variant's compile (the output's `VisibleOrder` columns, `GroupOrder` and `SortOrder`; comments from the
  schematic, `22R` not the stored `22r`; parameter variations applied and a swapped unit on its alternate part) plus the
  BomDoc's manual lines first: LibRef = `DESIGNITEMID`, Comment = `USERCOMMENTS`, empty footprint, the 1.00 `Item` placements'
  designators in natural order and their `QUANTITY` sum, sorted by designator (empty first). The manual lines lead whatever the
  `SortOrder`.
- No stored cell, stale or live item of the BomDoc is read. A `VisibleOrder` column naming a BomDoc-only field (supplier,
  price) is skipped as for a `[Project]` source. A stored `FILTER` with criteria refuses the run (its stored criteria are not
  decoded; empty, inactive or zero criteria pass).
- The BOM tab keeps the BomDoc's layout, stored cells and manual lines (after the placed lines).

<a id="native-authoring"></a>
## BomDoc authoring

### Header keys

- Two keys on `RECORD=BOM`: `CURRENCY` (three upper-case letters, ISO 4217) and `PRODUCTIONQUANTITY` (positive integer).
  Changing `CURRENCY` converts and refreshes no price.
- `BomDocText.replacing` (AltiumFormats) splices the new Windows-1252 value over the old one in the raw bytes: every other
  byte (line ends, continuation lines, duplicate keys, key order, FILENAME / DATE / TIME, unedited records) stays as read; it
  never re-serializes `ActiveBom` / `BomTable`.
- Refused: a value with `|`, `¦`, CR, LF or NUL or outside Windows-1252; a missing key (no key is added); the edited key repeated in
  the target record (first-wins reading, ambiguous); no or several BOM headers; any other key (CatalogItem `LINENUMBER` and
  `NOTE` included); any result whose `ActiveBom` reopen differs from the original anywhere but the edited value (a lower-case
  key, a non-ASCII value in a UTF-8 file).
- Swiftium writes no CatalogItem key. The BomDoc table shows the stored `LINENUMBER` read-only and sortable; `ActiveBom` reads
  `NOTE`.

### Solutions

On a catalog item's `PartChoice` records:

- `.addManualSolution` appends a `PARTCHOICETYPE=MANUAL` record after the item's last ManufacturerLink / PartChoice record,
  keys: manufacturer, MPN, supplier, supplier part number, description, stock, price breaks `P/Q/L<i>`, `BESTUNITPRICE` = the
  lowest break, `CURRENCY` / `ORIGINALCURRENCY` = the BOM currency, `RANK=3`; with the file's own line end.
- `.setDefaultSolution` writes `|PINNED=True|PRIORITY=1` before the choice's `LASTUPDATEDAT` (else `LASTUPDATED`, else
  `PRICECOUNT`) and removes `PINNED` / `PRIORITY` from the item's other choices (nil unpins all).
- `.removeManualSolution` deletes a MANUAL record.
- The pinned choice is the line's default: `ActiveBom.Item.choice` reads it first, so the table's manufacturer / supplier
  columns show it.
- Refused besides the header rules: an unknown catalog item or part choice, an empty manufacturer or MPN, no
  price break, quantities not increasing, a negative price or stock, a header without one `CURRENCY`, removing a non-MANUAL
  choice, a choice with two `PARTCHOICETYPE` keys, a pin on a choice with no anchor key.
- Session queries: `BomTable.solutions(item:)` (`BomSolution`: manual or automatic, default) and `customParameters(item:)`
  (read-only).

### Session, CLI and UI

- `BomDocEditingSession` (Session) applies these as one transaction with undo and the canonical save.
- CLI `bom set <BomDoc> [--currency ISO] [--production-quantity N] [--project PrjPcb] [--line N|DESIGNATOR
  [--add-manual-solution manufacturer=..,mpn=..,supplier=..,sku=..,description=..,stock=N,price=P] [--default-solution
  INDEX|none] [--remove-solution INDEX]] [--json]`: takes the control lease, applies, saves and prints the reopened
  `ActiveBom` with `--json` (`--line` is the BOM line number, or a designator with `--project`; one price break at quantity
  1); `--note`, `--line-number` and `--custom` are refused.
- BOM tab authoring bar (`BomEditBar`, `BomDocEditModel`): Currency and Quantity; Apply saves the changed values as one
  transaction through the tab's pooled `BomDocEditingSession` (`DocumentStore.bomDocEditor`, released when the tab closes;
  crash recovery on; a clean editor whose file changed elsewhere is reopened) and the tab re-reads the file.
- "Solutions..." (`bom-solutions`, enabled for exactly one selected stored line, `BomDocEditModel.solutionsItem`) opens a
  popover (a sheet on a compact iPad) listing that line's solutions (manufacturer, MPN, supplier, SKU, unit price and
  currency, a "Manual" marker, the pin filled on the default) with "Set as Default" / "Clear Default"
  (`BomDocEditModel.actions(for:)`), "Remove" on a manual one only and "Add Manual Solution..." (`SolutionForm`: manufacturer
  and MPN required, price a plain number, one break at quantity 1). Each action is one transaction (`perform` /
  `addSolution`); a refusal shows as text under the list.
- Edit > Undo / Redo (`CommandContext.bomEdit`) step that history across Applies, each saving the file as the stepped state (a
  focused text field keeps its own undo; a second window on the same BomDoc loses the history when either tab closes).
- Identifiers: `bom-solutions`, `bom-solutions-list`, `bom-solution-<n>`, `bom-solution-default-<n>`,
  `bom-solution-set-default-<n>`, `bom-solution-clear-default-<n>`, `bom-solution-remove-<n>`, `bom-solution-add`,
  `bom-solution-form-manufacturer`, `-mpn`, `-supplier`, `-sku`, `-price`, `-cancel`, `-add` (after `bom-solution-form`).
- Limit: a blank line after a record counts as part of its last value, so editing that record's last key drops the blank line.

### Read-only

`USERCOMMENTS` (the component Comment parameter; schematic edits own it); automatic description / comment / library caches;
`CUSTOMPARAMETERS`; manual `Item` records (legacy 1.00 only, read for the manual lines); automatic supplier offers,
ManufacturerLink records and supplier ranks (they come from a live supplier search); filters and columns. No live
procurement integration and no supplier-search solution.

## Entry points

| Layer | Where |
|---|---|
| Session | `Project/{BomQueries,BomColumns,VariantQueries,BomDocEditingSession}.swift`, `BomTable`, compiled BOM and probe APIs |
| Writer | `AltiumFormats/Project/BomDocWriter.swift` (`SwiftiumModel/Project/BomDocText.swift`) |
| CLI | `bom --project`, `bom set` (`SwiftiumKit/Sources/swiftium/BomDocCommands.swift`), project BOM outputs, `probe --bom --line` |
| App | `Swiftium/Project/{BomEditor,BomSelectionBar,VariantEditor}.swift`, shared Design Probe |
| Debug | `-bomFilter`, `-select bom:<designator>`, `-selectVariant`, `-variantsDiff` ([hooks](../gui-handoff.md)) |

<a id="limits-and-known-bugs"></a>
## Contracts and limits

- `bom.*` `Perf.event` probes signpost in Release like the other body-count events.
- Native caches, custom parameters, supplier rank and `PRIORITY` semantics and currency conversion are not modelled.

<a id="deferred"></a>
<a id="altium-validation"></a>
<a id="specs"></a>
## Open items and specs

- Editor Q4 / Q9b: [editor UX](../editor-ux.md).
