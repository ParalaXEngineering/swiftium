# PCB constraints, layer stack and impedance (PE-L)

Scope: the Constraint Manager (By Object / By Rule), the Layer Stack editor (layers, symmetry, drills), impedance profiles and estimates, and their writers. Rule fields and the clearance matrix: [pcb-rule-editor](pcb-rule-editor.md).

<a id="status"></a>
<a id="what-exists"></a>
<a id="constraint-views-and-saved-metadata"></a>
## What it does

- Constraint By Object / By Rule pages, picked by the toolbar's icon-only picker, By Rule (Altium's layout) by default; the commands are in the menu and palette, not the selection bar (the page is a general view).
- They show saved classes and pairs, winning rules and profile links; a class cell shows the common member value and an amber mixed count. Illustrations are display-only. Missing values are nil / "—". Saved Altium solves are shown apart from Swiftium estimates.
- Filter: an inline field above both pages (`InlineFilterBar`, `constraints-search`; nets, classes, pairs) that also carries the focus chip. No toolbar filter button.
- By Rule lists every kind a user can create (`PcbNewRule.defaults`) under its category even with no rule (empty list); a kind no category names sits in its `PcbRules.Category` group (Electrical, Routing, High Speed, Plane · SMT · Fabrication, Testpoint, Placement), else Other.
- Add Rule (`constraint-add-rule`; a menu of kinds when the category has several): `PcbConstraintsModel.create` writes the kind's default record (NETSCOPE and scope 1 as the default rule, scope 2 All, enabled, empty comment, fresh UNIQUEID) through `.ruleImport` plus a `.rulePriority` to the lowest priority of its kind, one undo step; named `Creepage`, then `Creepage_1`...; selects it and opens its editor. A kind with no known default record (`PcbNewRule.defaults`; SilkToBoardRegionClearance has none) copies the category's first rule (disabled without a rule or editor, or when the writer refuses the duplicate).
- The project template's rule view shares the page read-only: empty kinds listed, Add disabled.
- Supported edits share the canonical board editor, undo, recovery and verified save.

## Entry points

| Layer | Entry |
|---|---|
| Model/Formats | `PCB/PcbConstraintEdit.swift`; `PCB/{PcbConstraintWriter,PcbStackLayers}.swift` |
| Session | `Documents/{PcbEditing,PcbConstraints,PcbImpedanceDetail}.swift`; `pcbEditor(at:)`, `pcb(at:)`, `impedanceEstimates()`, `detail`, `solved` |
| Derived | `PCB/Impedance.swift` (estimate, solveWidth, sensitivity, delayPsPerMm); `PCB/PcbDrills.swift` (via types: span, hole, pad, back drill, aspect ratio, plane clearance); `PCB/PcbStackFacts.swift` (track counts, pair routing, mirror, asymmetry, copper/plane/dielectric neighbours, profiles using a layer) |
| GUI | Views `Swiftium/PCB/{ConstraintManager,StackupEditor,StackupCutaway,AddLayerSheet}.swift`; shared model per board `PcbConstraintsModel`; wording and interaction state in `SwiftiumEditorPCB/PCB/` (`ImpedanceTable`, `DrillTable`, `StackupLayerFacts` with the Layers table's `StackupField`, `ConstraintFacts`, `RuleDialogFacts`, `StackupCutawayGeometry`; [editor-targets](editor-targets.md)) |
| CLI | `constraints`, `rules set\|add\|delete\|priority`, `stackup set\|add-layer\|remove-layer\|move-layer\|drills\|layers`, `impedance FILE\|set\|add\|remove\|calc`; `impedance FILE` prints each profile's tolerance, Swiftium and Altium pass/fail and the rules it drives |
| Debug | `-stackupPage` (Drills / legacy Drill Pairs), `-stackupView 3D\|Section\|1:1`, `-stackupVia`, `-select layer:<name>\|profile:<name>\|rule:<name>`, `-constraintsPage`; [hooks](../gui-handoff.md) |

Locale: the facts types take `locale:` (default the user's). The Rules6 decoder text (`AltiumFormats/PCB/PcbRules.swift`, "10 mil (0.254 mm)") is en_US_POSIX, so CLI/JSON output is machine-independent; `ConstraintFacts` and `RuleDialogFacts` parse it point-decimal and show it in their locale (lengths, " %", "°", " V"; other text unchanged). The Length cell hides a zero minimum by its raw value.

<a id="limits-and-known-bugs"></a>
<a id="delivered-editing-and-estimates"></a>
## Contracts and limits

| Operation | Contract / refusal |
|---|---|
| Rules6 | Value, enabled, name, comment, verbatim scopes, duplicate, delete, priority; dense PRIORITY per kind, Header count, fresh UNIQUEID, case-insensitive names; a stale RuleRef (UNIQUEID included) refused. Refused: absent/unmapped/generic header keys, unseen enums, invalid min/preferred/max, unsigned negatives, the last rule of a kind, RoomDefinition rename/duplicate/delete, non-ASCII writes. Schema restrictions: [PE-R](pcb-rule-editor.md). |
| Stack/profile values | Patch every stack representation (legacy, V8, V9, cache, XML and UTF8 twins); a profile target updates the driven rules' IMPEDANCEPROFILEVALUE. Return-to-saved keeps the source text. Refused: multi-substack, missing V9 rows, library materials, shared legacy DIEL, non-ASCII names, scope-quoted layer rename, rule-driven traces, missing tolerance keys; copper oz only 0.5/1/2. |
| Add / remove layer | Adds a copper layer plus the dielectric directly below with the default foil and prepreg; lowest free Mid/Plane ID and dielectric ID; a signal is named the lowest free `Layer <n>`, the dielectric `Dielectric <n>`; new random GUIDs, the same in every representation. An add between an impedance line and its reference keeps the line's layer, references and width and drops its saved solve; the estimate and Solve Width then refuse it ("The reference skips the copper layer X") until its reference changes. The Layer Stack view then shows a dismissable notice (`PcbConstraintsModel.notice` from `PcbLayerStack.addLayerNotice`, one line per crossed line); `swiftium stackup add-layer` prints the same lines after `saved`. Remove leaves the native-style leftovers; same-session add then remove returns the source bytes. Refused: Top/Bottom deletion, beyond the stack ends, exhausted 30 Mid / 16 Plane IDs, unsupported stack, non-through spans, used layers, overlapping shared inner lands / plated barrels (bounding-box conservative), truncated primitive streams, any scope spelling resolving to the layer. A new plane has no net split: fabrication refuses "Unsupported negative artwork" until a plane net exists. No Duplicate Layer. |
| Move layer up/down | `stack.moveUp` / `stack.moveDown` (Layers cluster, `.moveLayer`, `PcbConstraintsModel.moveLayer`, CLI `stackup move-layer FILE --layer L --up\|--down`): an inner copper layer swaps with the next inner copper layer, dielectrics stay; every row keeps its GUID, name, LAYERID and keys. One transaction; the selection stays on the layer. Lines on, referenced to or across the two layers keep their layers and drop their saved solve. Refused: Top and Bottom, a dielectric, Add Layer's stack refusals. Up then down restores the source bytes. The new order shows at once: `StackupLayerFacts.moved` / `.pending` carry the moves still in flight (the writer takes about 1.5 s on a large board in Debug), so a fast double move never jumps back; a refused move drops out. |
| Symmetry | `PcbConstraintEdit.stackSymmetric(Bool)`, command `stack.symmetry` ("Symmetry", checked while `PcbLayerStack.symmetricLock`) in the Layers cluster of a board's Layer Stack tab and a template `.stackup`; one transaction; CLI `stackup set FILE.PcbDoc --symmetric on\|off`. On: refused while `PcbLayerStack.asymmetry()` finds a differing mirrored pair ("The stack is not symmetric: <a> and <b> differ in <x>."), and on a board without stack XML. An edit that breaks symmetry clears the lock in the same write; a lock saved on an already asymmetric stack is never touched by other edits; an explicit Off stays off. Edits are not mirrored to the mirror layer. |
| Profile enabled | `PcbConstraintEdit.profileEnabled(ProfileRef, layer: LayerRef?, Bool)` (layer nil = every line of the profile); the Impedances page's profile Enabled checkbox and per-line On column (planes none); one transaction each; CLI `impedance set FILE.PcbDoc --profile P [--layer L] --enabled on\|off`. Sets the V9 lines' enabled flag; with stack XML a disabled line's transmission line is removed and an enabled one added back in copper order (the opened file's own element when it had one, so disable then enable returns the source bytes; else built by `PcbDocument.transmissionLine`). Refused: a layer the profile has no line on, an unreadable enabled value, two XML lines of the profile on one layer. Driven rules are not changed. |
| Add / remove profile | `PcbConstraintEdit.addImpedanceProfile(differential:target:tolerance:lines:)`, `removeImpedanceProfile(ProfileRef)`. Impedances page cluster `stack.addProfile` (sheet `AddProfileSheet`: Single/Differential, target, tolerance, pair gap; every signal layer on with the copper directly above/below as references, changed later in the stack view; a layer Swiftium cannot estimate is left out, refused only when none is left) and `stack.removeProfile` (confirmation); one transaction, one undo step; the template Stackups page offers both (`stackupProfileCommands`). Widths: `PcbImpedanceDetail.newProfile` (estimate at the target from 5 mil; a pair at its gap, default 0.2 mm), off the main actor. Remove is refused while a rule takes its widths from the profile. New lines carry geometry and no solve. CLI `impedance add FILE --target OHM [--differential --gap G] [--tolerance PCT] --layer L[:TOP:BOTTOM]...`, `impedance remove FILE --profile P`, on a PcbDoc or a `.stackup`. Identifiers: `add-profile-add`, `add-profile-cancel`, `add-profile-progress`, `add-profile-refusal`, `add-profile-<field>-<row>`, `remove-profile-confirm`. |
| Estimate / solve | Hammerstad–Jensen microstrip with thickness correction; a coated line (solder mask, only when the line's use-solder-mask flag is true; a line Swiftium adds writes false) adds the mask rows' Dk to the air share of εeff by 1 − e^(−1.02·c/h); pairs `2·Z0·(1 − 0.353·e^(−0.414·s/h − 0.339·w/h))·(1 − 0.73·c/(s + c))`. Wheeler/Wadell symmetric stripline; asymmetric stripline by conductance average. Validity refusals; Solve W bisection; Solve S bracket doubling/halving then tick bisection (single-ended refuses). Delay `1000·√εeff/299.792458` ps/mm; sensitivity central difference ±0.01 mm. No field solver. `inputsChanged` holds for this session only; saved solves are never recomputed or written, no persistent stale marker. |

### Layers table and close

- Editable: Name, Material, Thickness, editor unit, Dk (1…20, step 0.05), Df, Weight, allowed dielectric Type; a menu choice or step = one transaction; an unavailable saved weight is disabled.
- Add Above / Below / Delete show cheap refusal reasons first, then the writer's authority check runs off the main actor. Add progress blocks cancel/dismiss; the writer's reason stays in the sheet or banner.
- Delete names the saved identity and confirms removing the dielectric below. Selection follows GUID, then layer ID/row; a published version keeps it, else the nearest surviving copper below, then above. A new layer is selected by GUID.
- Close follows [Session](session-and-control.md): queued edits land before the close prompt; an edit sent after a close began is refused ("The board is closing", never applied, the rule draft kept after Cancel). Concurrent closes refuse "A sheet or board is closing in another window". An edit made in a window that stays while another window's close counts its boards is kept and asked at its own close; closing a tab while another window shows the board asks nothing. Opening waits for the last owner's decision; a failed recovery capture stops the close.
- `PcbConstraintsModel.undo(ifCurrent:)` undoes only while the editor's current version is the given one (checked on the edit queue); used by the Debug `-pcbCommit` hook with `PcbPropertiesDraft.committedVersion`.

### Layer Stack pages

- Pages share the table, cut-away, one selection bar and 3D / Section / 1:1. Table beside the cut-away when its minimum + 380 pt fits, else stacked / sideways.
- Stylized thickness: copper 4 pt, auxiliary 2.5 pt, dielectric 8 pt + thickness; copper shrinks to ≥ 1 pt; 1:1 is physical with a sub-point note. Labels thinner than 20 pt keep only the selected/outer ones; taps, VoiceOver, no animation. 3D cut-away: two copper stripes per signal row inside the strip the rows above leave visible.
- Derived facts: neighbours, profiles, worker track count ("… pending"), exact type/ticks/trimmed-material symmetry, first outer mismatch; XML weight 28.34952 g = 1 oz; source unchanged.

### Impedances page

- Cards at ≥ 980 pt, else a menu; one row per copper layer with saved references, else the nearest; disabled / no-profile / plane rows explicit. W/S in mm only.
- The estimate mark is unknown without target + tolerance; saved Z / Z0 / odd / delay / TLTypeName shown apart; the overlay draws W/S/h1/h2/ref stylized except at 1:1.
- Routed pair count needs both nets tracked; missing or decode-incomplete pairs say partial, never zero; "No saved pairs" only for complete empty data.
- Actions Solve W / Solve S / Next Layer / Rules carry reasons; no driven rule disables Rules.

### Drills page (read-only)

- `ViaGroup.groups` (off the main actor, per version) groups tick-exact span/hole/pad with net counts and object refs. Through/Blind/Buried from the outer stack ends; Same layer omits the ratio and pair warning; an unknown end is "—". Process is always "—", never inferred.
- Display rounds mm to 3 / mil to 2 decimals; help and row text are exact (mm 8 / mil 4), so distinct groups may look alike.
- Saved TOP/MIDn/BOTTOM drill pairs match ends in either order, show unused/use counts and a missing-pair blind/buried warning. Back drill only from saved rules/spans, no inferred stub.
- Ratio = saved thickness from the start copper top to the end copper bottom / hole. Plane clearance only from the highest-priority enabled All-scope PlaneClearance crossing a plane.
- Show Vias switches 3D to 2D, dims others, restores net colours on Clear; refuses an undrawn type unless both ends are in `Board.copperLayers` and a pad size exists (`ViaGroup.drawn`).

<a id="tests"></a>
<a id="deferred"></a>
<a id="altium-validation"></a>
<a id="specs"></a>
## Open items

[DF-25–28/167–173](../tracking/deferred.md), [B39/B42](../tracking/known-bugs.md#status-index).
