# Schematic viewing

Scope: drawing binary and ASCII SchDocs (shared scenes, text resolution, pin text, harness colours), picking, probes,
colour overrides and variant appearance. Editing is in [schematic-editing](schematic-editing.md).

<a id="status"></a>
<a id="what-exists"></a>
## What it does

Binary and ASCII viewing with shared rendering. An ASCII SchDoc opens read-only. Broader fidelity is qualified separately
(no complete format / render equivalence claim).

## Drawing and text

- Shared scenes render supported graphic and electrical records, sheet borders and standard / ANSI title blocks, folded
  notes, images, active-low overbars and pin glyphs. Darken fills preserve source colours.
- `TextResolver` resolves case-insensitive component / sheet / project / system parameters and bounded `=A+' '+B`
  expressions; sheet precedence and variant / instance values follow the compiled snapshot. A value with a leading dot not
  followed by a letter or `_` (`.1uF`) displays literally.
- A pin's parameter (RECORD=41 owned by a pin) draws like any parameter at its own absolute location unless the parameter
  (`ISHIDDEN`) or its pin is hidden; only implementation parameters and a directive's `Rule` parameter are never drawn.
- Fonts preserve native identity where supported, with disclosed stroke substitution.
- Standard pin numbers and names: the number's near end 8 units out from the body edge whatever the pin length, its cell
  bottom on the pin line (left of vertical pins); the name 7 units into the body, centred on the line; both in the pin's
  font. Custom-position pin text is unmeasured.
- Harness colours: a port touching a signal harness line at either end takes that line's colour for fill and border
  (lowest-index line wins) and is drawn bidirectional whatever its I/O type; a port or sheet entry with a `HARNESSTYPE` is
  drawn bidirectional too, in the touching line's colour, else the default signal harness colour 15187117. Harness lines draw
  at 2x `LINEWIDTH`, buses 4x. During a live drag preview a stationary port keeps its colour until the edit commits; with two
  differently coloured lines on one port the preview may pick the other line.
- Display approximations (ellipse segments, estimated power and cross-sheet glyphs, image quarter turns, font metrics) are
  accepted and not listed as scene issues.

## Navigation and probes

- A click selects by `SchematicPicker.spot` (every owner in reach, smallest then topmost; the one whose inked part under the
  point is painted front-most at once; the chooser only for a near miss on several; a double-click on several lists them;
  [editor-ux](../editor-ux.md) click rule). `candidates` keeps the exact-first list (front-most inked first) for presses, the
  CLI `pick` and drags.
- Directional rectangle picking, zoom / fit / selection, hierarchy, Net Probe, cross-selection and project-qualified Design
  Probe share scenes and identities. Find Similar uses effective per-instance values; text Find / Replace is a separate
  workflow.
- A bus or harness probe lists its member nets as buttons; one swaps the open probe for that net by its key, so same-named
  nets stay distinct, as does a probed net's colour override (keyed by `ProbeState.id`; the sheet closure sets `.id` so the view
  rebuilds). A member that is not a net shows its error in the header (no back button to the bus).
- Colour override (a net, or a bus or harness by name in `BoardViewModel.OpenProject.groupColors`, schematic viewers only; both survive a
  replaced project session) paints a halo under the wires, buses, harnesses, junctions and the bus entries touching them
  (`SheetConnectivity.coloured`), never pins, labels or ports; a bus colour does not colour its member nets. A bus named
  differently on another sheet is a different group.
- The probe header's Color override shows for every net probe, also a probe over several copies' nets (the file tab of a
  channel sheet, `memberKeys`), and sets or clears every member net; it reads on when any member is coloured, its swatch the
  first coloured member's colour.

## Variants and themes

- Not Fitted is grey with a red cross; alternates green. The 2D PCB is unchanged by variants; 3D hides bodies while
  retaining copper.
- Themes, layers and colours are view state; a theme replaces only stored native defaults, preserving custom colours.

## Outputs

Schematic print and vector PDF use the same scenes; see [outputs](outjob-and-outputs.md).

## Entry points

| Layer | Where |
|---|---|
| Session | `ProjectSession` scene / query APIs, `SchematicVariantAppearance`, `TextResolver`, `SchematicPicker` |
| Editor / app | `SheetViewer` (`SwiftiumKit/Sources/SwiftiumEditorSchematic/Schematic/SheetViewer.swift`), `PrintController` (`Swiftium/Schematic/SchematicOutputDialog.swift`), `SwiftiumKit/Sources/SwiftiumEditorWorkspace/Workspace/{DesignProbeWorkspace,BoardViewModel}.swift` |
| CLI | `render`, `probe`, `find-similar --probe`, project text queries; `--variant` requires `--project` |
| Debug | `-openProject`, `-openDocument`, `-selectVariant`, `-probeNet`, `-highlightNet`, `-select`, `-properties` ([syntax](../gui-handoff.md#debug-launch-arguments)) |

<a id="limits-and-known-bugs"></a>
## Contracts and limits

- Sheet scene patch: `SchematicSceneBuilder.build(_:objects:patching:)` copies the objects and issues of records that cannot have changed (`changedRecords(from:to:)`) and rebuilds the changed records, the subtree of each one's top-level owner and every port (unless only a parameter or designator changed); the whole sheet rebuilds when the sheet record, a sheet parameter, an image record or its assets changed, when a rebuilt subtree holds an image, or when a variant applies. `ProjectSession` keeps each superseded build (`sceneBases`, one per key).
- Sheet clock: `CURRENTDATE` / `CURRENTTIME` (minute resolution) is the last element of the scene `inputs`; a request in a new minute patches the prior scene with the clock records (`clockRecords(in:)`); the whole sheet rebuilds when the last clock text was deleted, a project or variant parameter value contains the clock name, or the sheet record holds a clock text.
- Writer check: `SchematicDocument.prepareWriterChecks` builds the writer's facts (`writerFacts`) in the background at open; a drag commit compares connectivity only around the change (`SheetDrag.local`), the whole sheet when a bus, harness, port, sheet symbol, harness connector or bus entry is involved.
Exact typography and metrics, embedded fonts, clipping / text-frame overflow, estimated glyphs and some source records stay
limited.

<a id="deferred"></a>
<a id="altium-validation"></a>
<a id="specs"></a>
## Open items and specs

- Deferred: [planned work](../tracking/deferred.md#planned-work-and-qualification),
  [source shortcuts](../tracking/deferred.md#source-shortcuts).
- Editor contracts B / C / D / I: [editor UX](../editor-ux.md).
