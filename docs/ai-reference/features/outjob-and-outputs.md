# Output jobs and outputs

Scope: OutJob authoring, planning, generation and publication; per-output contracts (names, BOM, workbook templates, wire
list, placement, board drawings, ExportSTEP); fabrication geometry (Gerber X2, Excellon, masks, planes, profile) and shared
text rules. BOM content rules: [bom](bom.md). Template default job: [project-creation](project-creation.md#default-output-job).

<a id="status"></a>
<a id="what-exists"></a>
## What it does

- OutJob authoring / preview / check: schematic print / PDF, project BOM CSV / XLSX, wire list / JSON, Gerber X2 / Excellon /
  job, placement CSV, assembly and fabrication drawing PDFs, whole-board STEP (ExportSTEP). Standalone OutJobs: all-group
  inspection only.
- Run pipeline: a draft is applied in one Apply -> queued edits drain -> the plan binds exact versions -> preflight checks
  sources, grants, folders and aliases -> generation (scenes, BOM, netlist) -> the complete set is staged with SHA-256 ->
  verified, then published or rolled back -> status checks bytes and inputs.

## Entry points

| Surface | Entry |
|---|---|
| Session | `Project/{OutputJobFile,OutputJobEditingSession,OutputJobRun}.swift`, settings / status / destination policy, `ProjectSession.gerberLayerCatalogue`, `fabricationOutput(includeUnconnectedMidLayerPads:)`, `boardDrawing(at:kind:notes:variant:)` (`Project/BoardDrawingOutput.swift`, pages from `SwiftiumDerived/PCB/BoardDrawing.swift`) |
| GUI | `Swiftium/Project/{OutputJobCreation,OutJobEditor,OutputsModel,OutputSettingsView,GerberLayerSelectionView}.swift`; Schematic `PrintController` / `SchematicOutputDialog`; PCB `FabricationOutputDialog` (shows the export's warnings first; its button then reads Export Anyway); command `outputs-generate-all` "Generate All Outputs", Cmd-R (`SwiftiumEditor/Commands/CommandCatalog.swift`) |
| CLI | `outjob` inspection / generators / create / plan / set / layers; add / rename / delete / move-output; add / set / delete / move-medium; `move-in-medium`; set-group and run / status; `render --output`, `netlist`, `gerber`, placement (`pickplace`); `pcb export-step <PcbDoc> --output <new .step>`; `pcb assembly-pdf\|fab-pdf <PcbDoc> --output <new.pdf> [--project <PrjPcb>] [--notes <file>]` |
| Debug | [GUI hooks](../gui-handoff.md) |

<a id="limits-and-known-bugs"></a>
<a id="contracts-and-limits"></a>
<a id="creation-and-preserving-authoring"></a>
<a id="ui-and-previews"></a>
## Job editing and publication

- Version1.0 / strict Group1 structural authoring; a lone parsed Group2 executes separately, multiple groups refuse.
  Definition / link position order differs, gaps are preserved; affected unknown indexed dependencies refuse. Native settings
  are preserved; `SwiftiumSettingsN` base64 JSON is a local profile, not native execution.
- `OutputJob(data:)` reads each OutputGroup section through one key table folded like `caseInsensitiveCompare` (last
  duplicate wins, as `section.value`), so a parse is linear in outputs.
- One Apply transaction; stale / refusal keeps the draft. Reindex invalidates runtime indices, not the draft. Edits drain
  before close / generation; the run binds post-queue versions and indices. Inherit / base / named Base-None stay distinct.
  Structure keeps old files and explains new defaults; exclusive create reports a retained file if attachment fails.
- Publication (`OutputsModel.install`) awaits the job and its authoring issue first, then sets history flags, job, variant
  and outputs with no suspension between them, so a reader that waited on one sees the others.

### Data sources

- `OutputDocumentPath<n>` and each configuration item's `DocumentPath` (`setSource`). A new output's choices
  (`ProjectSession.outputJobSourceChoices`): the project's found PcbDocs for PCB outputs (never the `[PCB Document 1]`
  template placeholder); `[Project Physical Documents]` or a member SchDoc for schematic prints; `[Project Physical Documents]`,
  a member SchDoc or a found PcbDoc for the wire list; one whole-project scope for BOM (`[Project]`; other BOM scopes refuse).
  Output settings' BOM "Whole project" stores `[Project]`.
- A wire list reads only `OutputDocumentPath<n>` (an empty one with a stray record naming the PcbDoc is the project list).
- `OutputJobGenerator.defaultSource` is the template form (`[PCB Document 1]` for PCB outputs); project creation binds a
  template job to the board.
- Reading keeps every stored form: empty, `[Project Physical Documents]`, `[Project]`, `[PCB Document 1]` (first PcbDoc),
  `[ActiveBOM Document]`, a member path. A schematic print's record source `All SCH Documents` is the project's sheets.
- A stale source path (Windows-qualified, Unix or relative) whose file name matches exactly one project source
  (case-insensitive, either slash) offers **Use <member>** in Output settings (`output-settings-source-repair`,
  `OutputGenerationSettings.repairedSource`); it only sets the draft, Apply stores it.

### Variants

One rule (`OutputJob.Group.ownVariant` / `appliedVariant`) for the plan, so prints, BOM, Pick Place, drawings, STEP and wire
list alike, in the CLI and the Outputs tab:

- `VariantScope=1` (one variant for every output): every output runs with the group `VariantName`; a stored
  `OutputVariantName<n>` is stale then.
- `VariantScope=0`: the output's own name; empty means no variant.
- Absent: the own name, empty following `VariantName`. A job variant set on such a job whose outputs all follow it writes
  `VariantScope=1` (Group settings, `outjob set --variant`, a new job with a variant).
- Setting an own variant on an output under `VariantScope=1` or none writes `VariantScope=0` and every other output's applied
  variant (the job's, or its own name) into its `OutputVariantName<n>`; following the job writes nothing under 1 and the job's
  name under 0.

### Media and destinations

- `OutputJobEdit.moveInMedium(output:medium:to:)` (CLI `outjob move-in-medium FILE --output N --medium M --to RANK`, any
  medium type) moves one output to rank `to` among the outputs with a positive position in that medium and reassigns the
  medium's existing position values in the new order, so gaps stay and only the moved span's
  `OutputEnabled<n>_OutputMedium<m>` lines change; an output without a positive position there, a rank out of range or an
  unknown medium refuses; one undo step restores the bytes. `setMediumOutputs` replaces a GeneratedFiles medium's whole list
  and renumbers from 1. Re-enable keeps its free-slot rule (no old position in the file); reorder afterwards.
- Prints go only to Publish media (first, or PDF / next PDF n), never GeneratedFiles on add / enable / relink. PublishSettings
  owns the folder; Publish allows only rename / folder / order, `PublishMethod=0`, no native defaults. Folder tree:
  Files-only.
- Folders: single-pass literal `CurrentDate` / `PRJ_*`, project-contained; a project parameter with an empty value writes its
  own name (`PRJ_Revision` empty gives `..._PRJ_Revision`); `ProjectName` is the project file name even when a parameter of
  that name is empty; an undefined name still needs a folder. A foreign drive / UNC / unknown token requires explicit repair.
- Temporary-write every linked destination; retain grants over unrelated edits and report failures. Saved output-folder and
  grant bookmarks that resolve stale are renewed (writable) and stored back when started (`startSavedGrants` in
  `OutputsModel`). Protect project / member / source / template aliases; stage the full set, roll back on failure / cancel.
- Unrelated / obsolete files refuse, never cache-authorized deletion; old extras need a fresh destination. A rerun refused by
  extra or obsolete files names the first ten and says nothing was deleted.
- Status: regular files, generated-byte SHA-256, canonical destination fingerprint, exact source / version / settings /
  template. Legacy status is stale; a date stales daily. Grant / durability limits: [file I/O](file-io-and-formats.md).

<a id="default-file-names-and-bom-format"></a>
<a id="workbook-templates"></a>
## Per-output contracts

| Area | Contract |
|---|---|
| Empty profile filename | Native `OutputFileName` unsupported. BOM `<output>-<project>.csv`; wire list `<project>.NET`, or `<source stem>.NET` when its scope is one document (member sheet or PcbDoc); placement `Pick Place for <PCB>.csv`. PDF and Gerber / drill prefix: Output-index, unverified. An explicit profile keeps its explicit rule. Plain component only: no separators / `..` / colon / newline; planned same-folder collisions refuse, even with `--only`. |
| BOM | Whole compiled project for a `[Project]` source; a BomDoc source (`[ActiveBOM Document]` or its path; several BomDocs refuse) and grouping / sorting / Not Fitted: [bom](bom.md#group-and-sort-order). `BatchMode` 4 refuses XML; 0 / absent: profile CSV / XLSX; 1 / 2 / 3 / 5: profile with "BatchMode N meaning unverified; written as <format>"; other values refuse. A BOM output Swiftium adds writes a full configuration (`OutputJobStructure` `addOutput`): `ColumnNameFormat=CaptionAsName`, `General` (CSV, `BatchMode=0`, no template), `GroupOrder=LibRef=True\|Comment=True\|Footprint=True`, `SortOrder=Designator=Up\|Comment=Up\|Footprint=Up`, `VisibleOrder` and `VisibleOrder_Flat` `Quantity\|Designator\|LibRef\|Comment\|Footprint` (a `General`-only output generates nothing natively). The run follows `VisibleOrder` (else `VisibleOrder_Flat`): `Quantity`, `Designator`, `LibRef` (the Design Item ID, empty without one), `Comment`, `Footprint`, `Fitted`, a part parameter by name, else `Description` (the component description); others skipped. With `CaptionAsName` the CSV header prints those names (the xlsx keeps Swiftium's names, which a template's `Column=Designator` or `Column=LibRef` maps); without `VisibleOrder`, or with saved Swiftium column settings, the full Swiftium column set. |
| XLSX / XLTX | Stored / deflated bounded ZIP with header / CRC / method / member validation; archive and inflated totals 64 MB; XML DTD / entities refuse; no extraction. `Field=` / `Column=` rows, preserved styles / widths, numeric quantity, formula-like strings made safe. Supported formula / footer / merge / drawing / definedName shifting; an unknown field warns. A protected template is never overwritten; arbitrary Excel / Altium templates are unsupported. |
| Wire list | `WireList` in `SwiftiumDerived/Project/NetlistCheck.swift`. Nets numbered from 1 in name order over every net with a pin or a name, listed from the highest number down; single-pin nets take a number and are left out; a named net with no pin is listed with no node rows. Component value and pin type padded, never cut; a component with no (or an empty) Comment lists `*`; pin names cut at 15. Under a variant, Not Fitted parts stay in the component list and the nets; an alternate part lists its own comment and footprint (assumed). Hidden pins touching nothing form no net (`CompiledProject`). Member SchDoc source: compiles that sheet on its own (`netlistOutput(source:)`, `WireList(_:sheet: true)`): its parts and nodes only, a net reaching a port named from its pins and kept with one node, schematic pin numbers once per pin, nets listed from 1 up. PcbDoc source (`WireList(pcb:)`): the board's components and pad nets under PCB net names (`_` sorting before digits and letters), pads of one number as one node, pin names empty, every pin `PASSIVE`, from 1 up. |
| Placement | Board6 user origin; centre = pad-location bounding-box midpoint ignoring sizes, no-pad fallback reference point (unverified); Ref = Components6 reference. Physical designators. mm 4 / mil 3 decimals, C printf rounding, unit headers, rotation 360 kept, footprint spaces as `_`. mm / mil / Y flip / variant / BOM filters. Kind filter (`Component.pickPlaceExcluded`, decoded from Components6 `COMPONENTKIND` by `PcbImport.swift` and `AsciiPcbDocument.swift`; filter in `SwiftiumSession/Project/PickPlace.swift`): kinds 1 Mechanical, 2 Graphical and 4 Net Tie (No BOM) are never listed; Standard (No BOM) (`COMPONENTKINDVERSION2/3=5`) follows `IncludeStandardNoBOM`, and a PickPlaceView without the key lists it; kind 3 and Jumper (`COMPONENTKINDVERSION3=6`) are listed. With an explicit False a component whose schematic parts are all out of the BOM is also left out. CLI `pickplace` reads no OutJob and keeps False. No path / date / time preamble. Pad-X/Y, Height / other columns, damaged Components6 and unevidenced separators refuse. |

## Board drawings

Vector pages through the schematic PDF path (`CoreGraphicsPCBRenderer.pdf(pages:)`, the OutJob run's injected renderer):
board ticks are page ticks, so the board prints 1:1 with a 20 mm margin; text is PDF text (selectable), black on white. Board
outline and cutouts are `PCB3DScene.boardRings`; a board without a valid outline refuses. Title block: project file name,
PcbDoc name, project parameter `Revision` (else `PRJ_Revision`, else `-`), today's date.

| Drawing | Content |
|---|---|
| Assembly (OutJob `Assembly`) | One PDF per board, pages `Assembly Top` and `Assembly Bottom` (seen from below: X mirrored, text readable). Per component of the side: its 3D body contours (ComponentBodies), else the extent of its pads as a rectangle; the designator centred on them (60 % of the short side, 0.5-1.5 mm, turned 90 degrees on a tall outline). Every component kind is drawn; the output's variant omits its Not Fitted parts (`PickPlace.matchedParts`). A native PcbPrintOut with `IncludeTopLayerComponents=False` or `IncludeBottomLayerComponents=False` writes only the other page; other native print settings are not applied. |
| Fabrication (OutJob `Drill`) | One page: outline, overall width and height dimensioned in mm; the drill symbol (A, B, ...) at each hit; drill table from the NC drill tools (`PCBFabrication.drillTools`: one row per size and plating, slots apart, plated first, total row); layer stack table (`PCB3DParameters.stack` rows, thickness in mm, total); fab notes: Output settings' notes (`OutputGenerationSettings.fabNotes`, one per line, blank lines dropped), else `BoardDrawing.defaultNotes`. |

- `OutputJobGenerator.assembly` (`Assembly`) and `.drillDrawing` (`Drill`) are PCB outputs (default source `[PCB Document 1]`)
  and print types (Publish medium); they take their folder from a linked Publish medium like Schematic Print.
- An added one writes print records (`OutputJobGenerator.printTemplate`: PageOptions, PcbPrintView, Top and Bottom printouts
  for Assembly, the Bottom-Top printout for Drill; only the indices adapted). Duplicate copies the original output's records
  (`addOutput(recordsFrom:)`, every generator). The Drill template has the first printout only (layer-pair pages of a
  multilayer board are not generated). A native one's PcbPrintView / PcbPrintOut / PcbPrintLayer settings (layers, scale,
  paper) are kept but not applied.
- File names: `<stem>.pdf`, `<stem>-<n>.pdf` for several boards.

<a id="export-step"></a>
## ExportSTEP output

- `OutputJobGenerator.exportSTEP` (`ExportSTEP`, kind `.step`, category `Export`, display "Export STEP", PCB source
  `[PCB Document 1]`, GeneratedFiles medium) runs the whole-board STEP export ([pcb-viewing](pcb-viewing.md#step-export)) once
  per source board: `ProjectSession.stepExportInput(at:variant:)` (current 3D input, the variant's Not Fitted component slots,
  same match as Pick and Place), `PCB3DExportPlan.Options.exportSTEPView(configuration, board:)` maps the record, then the
  injected `OutputJobRun.STEPWriter` (`step:`; CLI and app always pass `STEPModelLoader.boardFile`,
  the app through `OutputsModel.stepWriter` set in `installRenderers`).
- No writer injected (tests only; the app and CLI always pass one): the plan blocks the output with "no STEP writer".
- File name `<PcbDoc name>.step`, `<filename>[-<n>].step` with a Settings filename (`OutputJobRun.stepNames`, also the folder
  tree). Notices: one line per unhonoured key, then `<board>: no 3D body for <designators>`. Outputs tab: format `STEP AP214 ·
  mm`; Settings and Preview show what the file holds; generated on run only.
- An added ExportSTEP output writes `Record=ExportSTEPView|DocumentPath=<source>|` plus a fixed field set; a native one's
  record is kept byte-exact (rename, source, enable edit only their own lines). Duplicate copies the original's record. A
  stored `DocumentPath=D:\...` is blocked as a foreign path until a source is chosen.

| ExportSTEPView key | Swiftium |
|---|---|
| `IncludeElectricalPadHoles`, `IncludeFreePadHoles` | Honoured: holes of component pads / of free pads cut or not; vias always cut (`ExportHolesOption=0`). Absent: True |
| `IncludeMechanicalPadHoles` | Honoured: holes of pads on mechanical layers (the NC drill files never drill them) cut or not. Absent: True |
| `SkipFreeBodies` | Honoured (3D bodies of no component left out); absent False |
| `ExportModelsOption` (2), `ExportComponentOptions` (0), `ExportHolesOption` (0), `ExportCopperOption` (0), `ComponentSuffixType` (0) | The values the export writes; any other value gives a notice ("<key>=<v> not applied: ...") and the file is still written. No copper or silk export |
| `ExportAsSinglePart=True` | Notice: the file is an assembly with one part per body |
| `ExportFoldedBoard` | A rigid-flex board (several `V9_SUBSTACK<n>_ID` / `LAYERSUBSTACK_V8_<n>ID` in the Board6 stack) with True or absent gives a notice: written flat |
| `CanSelectPrimitives`, `ExportFoldedBoardRate`, `ComponentSuffix`, `ExportCopperLayer`, `ExportPadAndViaBarrelsOnly`, `IgnoreBoardCopperLayerColors`, `IncludeCoverLayer` | Not used |

<a id="generation-and-safety"></a>
## Fabrication geometry

- The files hold what the shared artwork scene draws: a scene issue never refuses export. Scene issues (deduplicated,
  including the board's corrupt mask / plane side-table records) become export warnings, except viewer-only notes, cutout
  regions (kind 1) and the counted zero-width / kind-2 omissions.
- Refusals only where no file can be written: invalid name / origin, negative hole size, a missing (fewer than 3 vertices) or
  invalid Board6 outline, coordinates the writer cannot encode, unreadable primitive-stream records, and the source
  preflight's corrupt-record checks (`validateFabrication`: malformed text / region / BoardRegions record lengths, invalid saved
  outline vertices). The preflight warns for what nothing draws: `Embedded board array not drawn (N)`, `Board cutout not
  drawn: ShapeBasedRegions6(n) has no Regions6 contour`. Dimension issues and per-layer via approximations are viewer issues,
  warned, never refused.
- Metric 4:6; typed layer selection filters files and manifest. A required source failure blocks, unread-stream issues may
  warn; an unresolved source needs an explicit choice. Artwork excludes keep-outs (0x0200), shelved pours and contacts.
  Zero-width lines and kind-2 regions are omitted, counted as `N zero-width lines not drawn on <layers>`. Drill Drawing /
  legend omitted with a warning, NC drill separate; GKO is never Profile.

| Geometry | Support / refusal |
|---|---|
| Lands | Saved removed-inner maps shared with the scene; an outer-removal bit (Top / Bottom) is ignored (the land stays drawn, no warning); other unused lands kept by default (warning states it). CLI gerber / render `--exclude-unconnected-mid-layer-pads`, API false or native `IncludeUnconnectedMidLayerPads=False` drops inner lands without same-net contact; an uncertain contact keeps the land with a warning; outer / mask / paste / drill unchanged. [Via limits](pcb-viewing.md#contracts-and-limits). |
| Holes | Multi-Layer and other single-layer pad holes drilled through the whole stack, PTH / NPTH by the plated flag, in 3D alike (`PCBPadDrill`). Square or invalid hole shapes are drawn but not drilled (`Holes not drilled (square or invalid hole shape): <refs>`); a slot shorter than its width drills round. Coincident identical holes drill once, as 3D merges them (round: centre, diameter, span, plating; slot: diameter and endpoints). `PCBPadDrill.viaSpan` is the one via-span rule (export, plane artwork, 3D); a via whose span is outside the copper stack drills through the whole stack (the scene warns `Via span absent from decoded stack` and leaves its lands out); start = end drills one layer pair. Per-layer vias export their scalar land with its approximation warning. NPTH non-positive lands: hole only, no mask / paste unless the mask comes from the hole; plated negative warns. A 0 x 0 land opens land 0 + 2 x expansion (Rule or Manual, any stack), not the hole; a rounded-rectangle stack (alternative shape 9 everywhere) opens a pad-rotated square; a non-positive result opens nothing; from-hole openings use the hole + 2 x expansion. |
| Masks | `PCBMaskResolver`, shared by viewer and files. Pads / vias: Manual (mode 2) expansion, else the first enabled rule by priority whose scope, priority and parameters Swiftium parses (others skipped; the Settings default last); land + 2 x expansion, negative shrinks, a non-positive size opens nothing. Via bottom: the bottom expansion when the top one is set, else the top value. Custom mode replaces the expansion with the saved CustomMaskShapes entry (ROUND, RECTANGLE, OCTAGONAL, ROUNDEDRECTANGLE any %) on the sides the pad occupies, paste or solder, through-hole too; without an entry, or with a zero dimension, it opens nothing; dormant entries (Rule mode) and stack entries are ignored. Primitive Track / Arc / Fill / Region masks (Manual or the rule): width or rectangle + 2 x expansion; regions grow by round edge bands (holes shrink) or shrink by a band difference; zero-width sources draw nothing. Pad / Via primitive records are kept but the pad / via fields govern. Region masks use the drawn ShapeBasedRegions6 twin when it matches Regions6 (straight or quarter-tangent), else the Regions6 contour. Referenced bytes are frozen (Fill / Pad / Via records too); a malformed table freezes all primitives. |
| Mask warnings | Only `Solder opening not drawn: <refs>` / `Paste opening not drawn: <refs>` (first 20 refs) where no geometry exists: no parsed rule and no Settings default, a zero-width Track / Arc source, invalid rotation or hole shape, coordinates outside 2^50 ticks, a failed region boolean. Corrupt side-table records (unknown kinds / keys / shapes, negative sizes, missing sources) stay warnings and draw nothing for that record. The saved rule is drawn in viewer and files without a note. |
| Dimensions | Dimension lines between the arrows use `ARROWLINEWIDTH`. |
| Profile | Board6 non-zero union minus cutouts, the 3D board shape (`PCB3DScene.boardShape`), strict exact arcs; only a bounded fallback polygonises. Cutouts are `preview3DParameters().cutouts`: every Regions6 `ISBOARDCUTOUT` region (any layer / kind; `Board.boardCutoutRegions` / `boardCutoutShapeRegions` keep them out of the scene, so they are never copper artwork) and BoardRegions holes. A cutout flag on either of a paired Regions6 / ShapeBasedRegions6 record (same live slot) hides both. A ShapeBasedRegions6 cutout is drawn through a Regions6 cyclic / reversed twin within 1 tick, else warned not drawn. `PCB3DScene.cutoutRings` (3D and profile): board material inside a cutout and rings under 3 vertices are left out, with `Board material inside cutouts not drawn (N)` / `Board cutouts with fewer than 3 vertices not drawn (N)`. An outline `boardShape` rejects (crossing, split, empty, retraced / zero cutout edges) is written as saved (outline + cutout rings) with `Board outline rejected: <reason>.`; 3D fills the same saved outline non-zero when that union succeeds with area; otherwise, and when the outline cannot be decoded, 3D falls back to the artwork bounds. |
| Planes | `PCBPlaneArtwork` (shared with 3D) uses the 3D split boundaries; an unsplit plane belongs to its saved layer net (`PLANEnNETNAME`: same net connects, other net or `(No Net)` gets the anti-pad); every non-mechanical pad hole (also single-layer) is processed like a via hole (arcs as fine chords, `PCB3DStackBuilder.splitPlanes`). A hole belongs to the innermost strictly nested split, else the last saved split holding its centre (`PCB3DStackBuilder.splitNesting` / `splitOwner`, shared with the DRC's split-plane joins, [pcb-drc](pcb-drc.md)). A hole outside every split, on a layer without splits and another or no layer net, or in another net's split gets the Power Plane Clearance anti-pad (square hole: square with corners rounded to the clearance). Rules: highest-priority enabled rule whose scope Swiftium evaluates; unknown queries and second scopes skipped, then the defaults (20 mil clearance; relief, 4 entries, 20 mil expansion, 10 mil gap / width). An advanced PlaneConnect rule (`PAD.` / `VIA.` sets) is read as one row per saved set, scope `(<scope>) and IsPad` / `IsVia`. Missing relief values take the defaults; Direct draws nothing, NoConnect clears; 2 entries keep the 45/225-degree spokes (hole frame), counts other than 2 or 4 draw 4 (warning); a square hole gets a square gap ring with spokes through its corners; a thermal that cannot be drawn connects directly (warning). Connections and clearances are not clipped at split boundaries. Per-object plane settings in Pads6 / Vias6 are not decoded: warning, rules decide. A via whose span is outside the decoded stack reaches every plane. Pullback (absent: 0; negative: 0 with a warning) borders the board outline and the profile's cutout rings. A via with a top expansion set uses its bottom one; a differing back while clear warns. |

<a id="shared-text-and-owner-policies"></a>
## Shared text

- Shared text resolves per CR / LF line; a missing parameter, malformed expression or cycle plots that line's source literally
  with `Special string unresolved: <ID>: <reason>; plotting literal source line: <line>`. A whole quoted designator uses the
  owner without flag / visible name; other quoted-dot / missing owner plot literally with that warning; prose literal. Drill
  Drawing note / LEGEND: token only, no table; a filename special uses the supplied name; only evidenced counts / dimensions
  resolve, others warn and plot literally.
- Frames: native layout / hash / style / character / ratio / mirrored envelopes are matched exactly (face hashes; names are
  never enough). Other versions / combinations / tabs / interior blanks / offset @231 / justification 0 or outside 1-9 /
  overflow draw and export the shared layout without a warning; stroke overflow is measured only for DefaultID1 / measured
  characters.
- Inversion: dark rectangle, clear glyph, dark counter, then later apertures; display / pick clears earlier polygons. Other
  layers, glyph overflow, envelope crossing / overlap, other order / form / fixed-mirror / modern-auto / offset records and
  cross-text counters draw and export the same construction without a warning. Barcode text is not drawn (`Barcode text not
  drawn: <ID>`). An inverted text whose knock-out cannot be computed is not drawn (`Inverted text not drawn:`); a failed
  display boolean keeps the object whole in the viewer and the film draws it after the clear glyphs.
- Text and font differences are accepted only when viewer = export; wrong content or missing geometry is a bug. Warnings name
  design content only:
  - Stroke text plots the stroke-font centrelines as round-pen D01 draws ([stroke fonts](pcb-viewing.md#stroke-fonts));
    installed TrueType and embedded document-local faces (no registration) draw without a warning. `Font substitution:` names
    a requested font that is not installed, a missing embedded style, an embedded face that is ambiguous or cannot be decoded
    (installed / fallback face used), an unknown stroke font ID or characters without a stroke-font glyph. A substituted inverted
    text's rectangle comes from the substitute face.
  - Zero-height text is omitted in viewer and export without a warning.
  - Custom pad shapes (non-empty `CustomShapes` / `CornerRadiusChamfer` streams, `PADINDEX` regions) export what the scene
    draws: the saved land shape and the region records.

<a id="deferred"></a>
<a id="altium-validation"></a>
<a id="specs"></a>
## Open items and specs

- Deferred: [DF-06/11/16/21/37-40 and source shortcuts](../tracking/deferred.md); no native stale-bookmark check (DF-06).
