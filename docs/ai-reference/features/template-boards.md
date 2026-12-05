# Template boards, stackups, rules and vias

Scope: standalone `.stackup` files, a template's stackup list, the board generator (outline, Templates layer, stock rules),
fab profiles, `.RUL` rule files and merge, and via templates (`.PvLib`), with their CLI. The template pages that show them: [template-app](template-app.md).

## Standalone stackup files

- `StackupFile` (Session) reads a `.stackup` byte-preserving, writes through a staged write (an existing file only if it is
  the one read and unchanged, rechecked at publication), extracts a PcbDoc's stack, and provides generated 2-, 4- (S50, D90)
  and 6-layer 1.6 mm starters with reproducible bytes.
- The 4-layer starter's profile lines carry a solved build-up (coated microstrip widths, error and results), so it loads
  solved; any other stack with profiles (edited build-ups, extracted stacks) is written geometry only.
- Extraction refuses rigid-flex boards (several substacks), blind, buried or back-drill spans (Board6 keys, or the embedded
  stack XML through `PcbDocument.stackXMLRefusal`) and layers missing a thickness, material or dielectric constant, instead
  of writing a lossy file or inventing values.
- `PcbLayerStack` decodes thicknesses given in mm or um (as `.stackup` files write them) and Board6 mil values.
- `StackupFile.drillPairs` gives the file's via and back-drill spans as `LAYERPAIR` tokens (`TOP - MID1`); an end that is no
  copper layer of the stack keeps its saved name. Ends match by layer name (first copper layer with that name), not by the
  saved layer GUID, so two copper layers of the same name can show a span on the wrong layer.
- File edits (`StackupFile.edit`, `StackupText.apply(PcbConstraintEdit)`): [template-app](template-app.md#stackups-page).
- CLI: `stackup read|extract|starter|edit`; `stackup read --json` prints `{stack, spans}` (the `PcbLayerStack` and the file's
  via spans); plain `stackup <PcbDoc> --json` prints the board's stack.

<a id="template-stackup-edits"></a>
## Template stackup list

`SwiftiumSession/Project/ProjectTemplateStackups.swift` (Sendable, no main actor), through `editManifest`:

| API | Behaviour |
|---|---|
| `setStackupIncluded(_:_:in:)` | The path must be a listed stackup; excluding the default entry also removes its `default` key. |
| `setDefaultStackup(_:in:)` | Nil clears every default; otherwise the entry must be listed and included and is the only one with `"default": true`. |
| `addStackup(_:named:to:)` | `StackupSource` `.pcbDoc(URL)` (`StackupFile.extract`), `.starter(name)` (`starterProfiles()`), `.copy(path)` (a listed stackup; its symlinks resolved and the resolved file inside the folder, opened with `O_NOFOLLOW` and regular; the copy keeps its bytes, ids included). The name passes the project-creation file-name check; `Stackups/<name>.stackup` must not be listed (case-insensitively) or exist. Writes it with `StackupFile.write` (exclusive, `Stackups/` created and required inside the folder), then appends `{"path", "include": true}` to the manifest bytes read when the add started (a manifest changed meanwhile is refused); a failed manifest edit removes the new file (only while it holds the bytes written). Returns the manifest path. |

- CLI: `template stackup <template.PrjTpl> include <path> | exclude <path> | default <path|none> | add (--pcbdoc <file> |
  --starter <2-layer|4-layer|6-layer> | --copy <path>) --name <Name> [--json]`; `add` prints the manifest path or
  `{"path":"<manifest path>"}`. Malformed arguments (no or several sources, a missing value or extra argument) exit 64,
  refusals 1.
- Limits: an added file is not removed when it changed between its write and a failed manifest edit; a copy shares the
  source's document and layer ids.

<a id="generated-boards"></a>
## Generated boards

`PcbDocument.newBoard` (`AltiumFormats/PCB/PcbCreation.swift`) writes a minimal binary PcbDoc with fixed ids (reproducible
bytes):

- Board record with the origin at the lower-left corner (1000 mil, 1000 mil), display unit mm or mils with `mils: true`
  (display only: stored coordinates and rule values do not change), the outline as a rectangle or 8 vertices with 4 corner
  arcs, the stack's rows (all three layer-table generations, dielectric loss tangent and copper orientation), the layer pair
  and the built-in layer sets. Key and row names: template-boards.
- Mechanical layers: `newBoardMechanicalKinds` = 2 Dimensions, 4 Board (`newBoardOutlineLayer = 4`, named `Board`), 13
  3DBodyTop, 15 AssemblyTop; Mechanical 1 is a plain disabled `Mechanical 1`.
- Rules6: Clearance 8 mil, Width 6/10/100 mil, HoleSize 1-250 mil and BoardOutlineClearance (the edge margin), then the
  seven stock rules (below), each with its rule-kind ordinal prefix; UNIQUEID `SWGENRAA`..`SWGENRAK`.
- Pads6: one non-plated round Multi-Layer pad per hole (pad size = hole).
- 14 built-in classes and empty Components6, Nets6 and PrimitiveParameters ([eco-placement](eco-placement.md#first-placement-on-an-empty-board)).
- Impedance profiles of the stack (the 4-layer starter's S50 and D90) are written as the board's profile and trace keys and
  as the Layer Stack Manager XML (`PcbDocument.stackXML`); only the `.stackup`'s lines are written (Top and Bottom for the
  starter), structure names and solver results survive extract -> `.stackup` -> generate, and the board reads them back from
  the XML. A line naming a layer that is not copper of the stack is refused. A stack without profiles writes no impedance
  key. No impedance width rule, no layer-kind mapping stream, no view keys.
- Refuses holes outside the rounded outline, a radius over half the short side, negative clearance and values beyond Int32
  ticks.

### Outline

- `PcbDocument.newBoard(outline: true)` traces the Board6 vertices on Mechanical 4: an arc vertex gives an Arcs6 record
  (centre, corner radius, 90-degree span), any other vertex a Tracks6 record to the next vertex, all 10 mil (100 000 ticks),
  codec minimal forms (`PcbRecordCodec.track` / `.arc`); outline tracks come first in Tracks6, the Templates guides after. A
  square board gets 4 tracks and no Arcs6.
- `outline` defaults to false so boards used as a "first storage" base keep no Tracks6; `BoardGenerator.data` always passes
  true.
- Limits: `USEDBYPRIMS` stays `FALSE` on Mechanical 4 and 7 (recomputed on a native save); arc angles are exact multiples
  of 90 degrees.

### Templates layer

- `PcbDocument.newBoard(templates:)` with a non-nil `[NewBoardGuide]` names **Mechanical 7** `Templates` (legacy layer 63,
  enabled, no mechanical kind), enables it in the V9 cache, V8 and legacy tables, and writes the
  guides as free primitives: `.line` as Tracks6 records (0.2 mm, after the outline tracks), `.label` as Texts6 stroke texts
  (1 mm high, 0.15 mm stroke, `Arial`, stroke font 1) each with its own WideStrings6 entry (index = text order), from
  `PcbRecordCodec.track` / `.text`. nil keeps Mechanical 7 disabled.
- `BoardGenerator.Options.templatesLayer` (default true; CLI `--no-templates-layer`) passes `templateGuides`:

| Board | Guides |
|---|---|
| `rpi-hat` | 2 x 20 header outline 50.8 x 5.08 centred at (32.5, 52.5), label "GPIO 40-pin header" (HAT spec: header centre 29 mm from the left holes, on the top holes' line) |
| `feather` | 16-pin strip outline (x 5.08-45.72, y 0-2.54) and 12-pin strip (x 15.24-45.72, y 20.32-22.86), labels (Feather spec: 16-pin centred 1.0 in from the left, 12-pin 1.2 in, strips 0.8 in apart) |
| `arduino-uno` | none (layer named, empty; A000066 gives no header positions) |
| custom size | two rectangles: at the edge margin and 10 mm inside it (a quarter of the free short side on small boards; none under 1 mm), "Connectors" in each band (left and right rotated 90) |

- A rules import keeps the guides (the preserving save copies the streams). Templates rows are written with
  `USEDBYPRIMS=FALSE`.

### Stock rules

`PcbDocument.altiumStockRules` (`PcbCreation.swift`): `(ordinal, kind, keys)` for ShortCircuit, UnRoutedNet, RoutingLayers,
PlaneConnect, PlaneClearance, SolderMaskExpansion, PasteMaskExpansion (ordinals 15, 16, 9, 6, 12, 13, 14), NETSCOPE AnyNet,
scope All, priority 1. A generated board and every fab profile's `.RUL` carry them. RoutingLayers writes 32 legacy `_V5`
layer keys (a board with more copper layers or V7 ids is not covered); PlaneConnect keeps the stock relief values for every
fab.

### BoardGenerator

`SwiftiumSession/Project/BoardGenerator.swift`:

- `Options`: width / height in mm or a `Standard`, `cornerRadius`, `holeDiameter`, `holeInset` (custom size only: four holes
  at that distance from both nearest edges), `edgeMargin` (default 0.25 mm), `stackup` (default the `4-layer` starter; only its
  layers are written, so the file's impedance profiles never reach Board6), `rules` (rule files merged in list order and
  imported in merge mode over the generated defaults), `unit` (default `.mm`, passed as `mils`), `templatesLayer`.
- `resolved(_:)` refuses bad sizes, a radius over half the short side, holes that overlap, leave the rounded outline or sit
  at an inset not above their radius, a standard combined with a size or an inset, boards too large for the file. `data(_:)`
  (`async`), `write(_:to:)` (staged, the destination must not exist, verified by reopening).
- `holePresets` (M2 2.2, M2.5 2.7, M3 3.2, M4 4.3) and `defaultInset(diameter:)` (diameter + 1).
- `Layer.lossTangent` falls back to `$LSM$LossTangent`, so a board generated from a `.stackup` writes `DIELLOSSTANGENT`.
- Standards (mm, origin lower-left):

| Standard | Board | Corner radius | Holes | Source |
|---|---|---|---|---|
| `rpi-hat` | 65 x 56.5 | 3 | 4 x 2.75 at (3.5, 3.5), (61.5, 3.5), (3.5, 52.5), (61.5, 52.5) | Raspberry Pi HAT mechanical specification (`hat-board-mechanical.pdf`, R3 corners, M2.5 holes drilled 2.75, spacing 58 x 49) |
| `arduino-uno` | 68.58 x 53.34 (2700 x 2100 mil) | 0 | 4 x 3.20 at (13.97, 2.54), (15.24, 50.8), (66.04, 7.62), (66.04, 35.56) | Arduino UNO R3 datasheet A000066, 5.4; hole x 13.97 and the rectangle outline (no chamfers) |
| `feather` | 50.8 x 22.86 (2.0 x 0.9 in) | 2.54 | 4 x 2.54 at 2.54 from both edges | Adafruit Feather Specification; 0.1 in inset and corner radius |

- CLI: `board generate <out.PcbDoc> [--width mm --height mm | --standard rpi-hat|arduino-uno|feather] [--radius mm] [--holes
  <diameter-mm> --hole-inset mm] [--margin mm] [--stackup <file.stackup>|--starter 2-layer|4-layer|6-layer] [--rules
  <file.RUL>]... [--no-templates-layer] [--json]`, or `--fab` (below). The CLI uses mm (no unit flag).
- Template boards: `ProjectTemplate.addBoard(_:named:fab:buildUp:to:)` writes `Boards/<name>.PcbDoc` (exclusive; stack = the
  default included readable stackup, else the 4-layer starter; unit = the template's), then appends an included manifest
  entry only if `template.json` is unchanged since the read (a refused append deletes the file). A refused size leaves
  an empty `Boards/` folder. `ProjectTemplate.readBoards` reads each board entry (bounding-box size, largest arc radius, pads
  with a hole, layer names, whether the outline is closed); `ProjectTemplate.board(at:in:)` opens one for the preview.

## Fab profiles

`FabProfile` (`SwiftiumSession/Project/FabProfile.swift`): code constants, values in mm.

- Profiles `eurocircuits-6C`, `-6D`, `-8D`, `-8E` and `jlcpcb-standard` (4 to 32 layers) with its 2-layer row
  `jlcpcb-standard-2L`.
- `rules`: track min / preferred, clearance, via drill / pad, min PTH / NPTH hole, annular outer / inner, hole-to-copper,
  hole-to-hole, copper-to-edge, mask sliver, silk width, silk to mask, max thickness, aspect ratio, `planeClearance`,
  `solderMaskExpansion`, `pasteMaskExpansion` (0.508 / 0.1016 / 0 unless set). `values` are labelled `sourced`, `assumed`
  or `altiumDefault`; `FabProfile.altiumDefaults` lists the field names that keep the stock value.
- Eurocircuits (all classes): plane clearance 0.2 mm (IPI = IAR 0.125 + 0.075), solder mask expansion 0.03 mm (MAR of the
  green DI mask), paste stock default. JLCPCB standard: plane clearance 0.3 mm ("Inner layer PTH pad hole to copper
  clearance"), solder mask expansion 0 ("1:1"), paste stock default; JLCPCB 2-layer: mask 0, plane clearance and paste stock
  defaults (no inner layers).
- `FabProfile.viaName` is the dynamic name of the fab via (tented both sides), e.g. `v60h25m0mx0` for 0.25/0.6 mm.
- `stackups` (build-ups per layer count and thickness, first listed = default): Eurocircuits 2/4/6L at 1.55 (default), 1.0 and
  2.4 mm, `derived` from the STANDARD pool (Dk 4.5, each total within +-10 % of its label; 1.0: 4L 1.026 = 2 x 2xPR7628 +
  core 200 um, 6L 1.022; 2.4: 4L 2.256, 6L 2.522 (cores 710 um); 2L = one core, label minus 0.07; to confirm in the
  Eurocircuits Buildup Editor). JLCPCB: the configurator's no-surcharge stackups, 465 build-ups for 4 to 32 layers, `sourced`,
  named by JLCPCB reference, with `copperWeight` ("1/0.5 oz"); the generic 2L 1.6.
- JLCPCB data: `SwiftiumSession/Project/FabProfile+JLCPCB.swift`, one line per stackup (reference, layers, nominal mm,
  outer/inner oz, pressed mm, then `c<mm>` copper, `p<mm>:<Dk>:<glass>` prepreg, `k<mm>:<Dk>` core, top to bottom; `?` =
  unknown Dk), parsed into `FabProfile.jlcpcbTable`; generated by `tools/gen_jlcpcb_stackups.py <xlsx>` (`tools/.venv/bin/python
  -I`) from the owner's workbook (sheets Stackups, Couches, Sources; not in the repo; the script checks copper + dielectrics =
  pressed thickness per row); rerun and update the counts in `FabProfileTests.jlcpcbTableMatchesTheConfigurator`.
- Dedupe: a reference offered twice with the same layers is kept once; with different layers both, the later named
  `<reference>-2`. Order: layers, thickness ascending, copper groups 1/0.5, 1/1, 1/2, 2/0.5, 2/1, 2/2 oz, "No requirement"
  first, then workbook order. The first build-up of a layers/thickness pair with every Dk known moves to the front and is the
  default (1/0.5 oz "No requirement", else the first 1/0.5 row, else the first group present: 4L 1.6 JLC04161H-7628, 6L 1.6
  JLC06161H-3313).
- Dk from JLCPCB's impedance page: prepreg 7628 4.4, 3313 4.1, 1080 3.91, 2116 4.16, core 4.6; 2313 and 106 are not
  published, so `Dielectric.dk` is nil. A gap holds one or more dielectrics (`Stackup.dielectrics: [[Dielectric]]`, top to
  bottom; `total` = copper + all of them).
- `FabProfile.layerCounts(_:)` (Eurocircuits 2/4/6, JLCPCB 2, 4..32), `thicknesses(layers:)` (default first: the offered one
  closest to 1.6 mm, then listed order: JLCPCB 4L 1.6, 0.4, 0.6, 0.8, 1.0, 1.2, 2.0; Eurocircuits 1.55, 1.0, 2.4),
  `stackups(layers:thickness:)`, `stackup(layers:thickness:buildUp:)` (nil thickness = the default, nil build-up = the first
  listed; an unknown one is refused listing the offered ones), `stackupTag` (`4L-1.55`; a non-default build-up: for `JLC` + 4
  digits the rest lowercased, `4L-1.6-1h-3313`, `4L-1.6-11-7628`, another name its last `-` part; unique per layers and
  thickness).
- `Stackup.file(fab:)` builds the `.stackup` through `StackupFile.starter` (each dielectric its own row named `Dielectric n`,
  consecutive ids); layer names Top Layer / Bottom Layer (2), Top Layer / GND / PWR / Bottom Layer (4), Top Layer / GND /
  Inner Signal 1 / Inner Signal 2 / PWR / Bottom Layer (6); from 8 layers Inner Layer L2 .. L<n-1>. It refuses the 103 JLCPCB build-ups with a 2313 or 106 prepreg ("JLCPCB publishes no Dk for PP 2313 in <name>; pick
  another build-up"; a `.stackup` row needs a Dk and `StackupText` invents none); 11 of them are a thickness's default (10L 1.0,
  12L 1.2, 16L 1.6, 18L 2.0, 20L 2.0 and 2.5, 22L 2.5, 26L 2.5, 30L 3.0, 32L 3.0 and 3.2), so those thicknesses cannot be added.
  Every `.stackup` of one fab and layer count shares the starter ids.
- `RuleFile.fab(_:)`: seventeen Rules6 record texts (ten fab rules, then the seven stock kinds with the profile's three
  numeric values), scope All, the default names (Clearance, Width, RoutingVias, HoleSize, HoleToHoleClearance,
  MinimumAnnularRing, BoardOutlineClearance, MinimumSolderMaskSliver, SilkToSolderMaskClearance, SilkToSilkClearance), so a
  merge-mode import replaces a generated board's defaults by name. Width max 2.54 mm; HoleSize min PTH .. 6.3 mm; RoutingVias
  the profile via as preferred and minimum, maximum hole 6.3 and diameter 6.3 + 2 x outer ring. Comment "<profile> (Swiftium
  fab profile)", or "<profile> (Swiftium fab profile, Altium default)" for a kind that keeps the stock value (ShortCircuit,
  UnRoutedNet, RoutingLayers, PlaneConnect, each numeric kind in `altiumDefaults`). The fab values are minimums of the fab's
  tables.
- `ProjectTemplate.fabProfilePlan(_:layers:thickness:buildUp:in:)` lists the three items without writing; `addFabProfile`
  writes the new ones and returns the same list (`FabItem`: kind `stackup` / `rules` / `via`, manifest path or via name, `new`
  / `exists`; an item exists when a listed entry has the same tags or path, or the via library has a via of that name or size
  (drill and pad within 1e-4 mm); a legacy "Via 0.25/0.60" or a described via is not added again):
  - `Stackups/<fab>-<layers>L-<thickness>.stackup` for the default build-up, `...-<thickness>-<build-up>.stackup` for
    another (`jlcpcb-4L-1.6-1h-3313.stackup`), included, tags `fab` / `profile` (`4L-1.55`, `4L-1.6-1h-3313`), default when
    the template has no default stackup;
  - `Rules/<fab>-<profile>.RUL`, included, tags `fab` / `profile` (`6C`), inserted first (highest priority);
  - the via (through, plated, tented both, remove unused off), the default via when there is none.
- An item that exists is never rewritten. A profile whose rule file exists but is not first is moved first (`moveRuleFile`,
  reported `exists, moved first`). Each item is its own manifest edit (`addStackupFile`,
  `addRuleFile(_:path:original:tags:first:to:)`); a failure leaves the earlier items.
- `addBoard(... fab: (profile, layers, thickness))` adds the profile first, then generates the board with its stackup, rule
  file and the profile's copper-to-edge as edge margin. The fab board reads tagged manifest paths without a root re-check (a
  hostile `../` path in a shared template could pull an outside file into the board).
- CLI: `template fab list [--json]` (profiles, labelled values, build-ups with totals); `template fab add <template.PrjTpl>
  <fab>-<profile> --layers n [--thickness mm] [--build-up name] [--dry-run] [--json]` (one `kind path new|exists` line per
  item); `board generate ... --fab <fab>-<profile> --layers n [--thickness mm] [--build-up name]` (in memory: build-up, rules
  and margin; refused with `--stackup`, `--starter`, `--rules` or `--margin`; `--layers`, `--thickness`, `--build-up` refused
  without `--fab`).

<a id="rule-files"></a>
## Rule files

Export Rules `.RUL` files (plain rules, no Design Rule Sets): one Rules6 record text per CRLF line without the leading `|`,
one Windows-1252 line each, no header.

| Layer | API | Behaviour |
|---|---|---|
| Formats | `PcbRuleFile` (`AltiumFormats/PCB/PcbRuleFile.swift`) | `init(data:)` reads CRLF or LF lines, with or without the leading `\|` (restored in `records`), skips empty ones, drops the per-line terminator byte and reads a one-space value as empty; refuses a Gerber `DRC Rules Export File` summary, a byte order mark, and a line with NUL, not `\|KEY=VALUE` text, without `RULEKIND` or `NAME`, or with a `RECORD` key. `data` writes the bytes read unchanged (LF, blank lines, no final line break kept); a file built from records, a document or a merge writes each text without its leading `\|`, plus CRLF. `init(document:)` takes every Rules6 record with unsaved rule edits and refuses a stream that does not cut cleanly or whose Header count differs from its records. `check` is the one per-line validator (the writer reuses it). Decoded with `PcbRules(texts:offset:)`. |
| Model | `PcbConstraintEdit.ruleImport(records:removing:)` | Removes `removing` (stale-checked; rooms refused), appends `records` with the kind's ordinal prefix, renumbers touched kinds dense (imported first in list order, then the board's remaining ones), Header count and violation indices follow. A `UNIQUEID` that is not 8 upper-case ASCII letters, or collides, is replaced; `DEFINEDBYLOGICALDOCUMENT=TRUE` becomes FALSE. Refusals below. |
| Session | `RuleFile` (`SwiftiumSession/Project/RuleFile.swift`) | `read`, `init(data:)`, `export(fromPcbDoc:)` (binary only, rooms included), `write(_:to:)` (staged; an existing file only if it is the one read and unchanged; `.RUL` extension any case). Exposes `rules`, `records`, `data`, no Formats types. `read` then `write` of an unchanged file writes the bytes read. |
| Session | `RuleMerge(_ sources:)` | Ordered sources (name, file, enabled). One row per rule with a status: used (merged priority), overridden by an earlier rule of the same name ignoring case (first wins by source order, then file order), skipped room, source disabled. `merged` holds the used rules ordered by source, then each source's priority, then file order, with `PRIORITY` dense per kind. A used rule with a missing, repeated or Unicode-twin `PRIORITY` is refused; an unreadable priority value is ordered last and replaced. `requiredClasses` (net, differential pair, component class names of `InNetClass`, `InDifferentialPairClass`, `InComponentClass` and aliases in the used scopes), `missingClasses(on:)`, `importEdit(onto:replace:)`: merge mode replaces the board's same-named rules, `replace` removes every non-room rule. |
| Session | `PcbEditingSession.importRules(_:replace:)` | Applies it as one transaction ("Import Rules", one undo step). |

`ruleImport` refuses, nothing applied:

- a record failing `PcbRuleFile.check`; a repeated or Unicode-twin `RULEKIND`, unknown kind; a missing, repeated or
  Unicode-twin `NAME`, `PRIORITY` or `UNIQUEID`; an empty `NAME`; an imported RoomDefinition; a name clash ignoring case
  involving an imported rule; a non-blank scope the query parser rejects;
- an impedance-driven rule whose profile the board lacks or whose `IMPEDANCEPROFILEVALUE`, if present, is not that profile's
  target; a rule with a `SUBSTACKn` key or any key containing `_{`; a repeated or Unicode-twin
  `SCOPE1EXPRESSION` / `SCOPE2EXPRESSION` / `IMPEDANCEPROFILEDRIVEN` / `IMPEDANCEPROFILEID` / `IMPEDANCEPROFILEVALUE`;
- via template keys (`PcbViaTemplates.resolvingTemplates`, the board's templates read once per `applying`, only when a text
  names one) that do not resolve: each `VIATEMPLATEGUID#n` must be the TEMPLATEID of a via template the board stores (local or
  cache), else the one stored via template whose name is its `VIATEMPLATENAME#n` (ignoring case; the GUID is then rewritten);
  a GUID without its NAME or the reverse, numbering not dense from 1, `USEVIATEMPLATES=TRUE` without a template list, template
  keys on a rule that is not RoutingVias;
- an import after a layer stack or impedance edit in the same `applying` call (import rules first; an import before a
  profile retarget is fine).

Template rule list (`SwiftiumSession/Project/ProjectTemplateRules.swift`; raw manifest kept, refused when template.json
changed on disk):

- `setRuleFileIncluded`, `moveRuleFile(_:to:)` (0 = first = highest priority), `addRuleFile(.file(<.RUL>) | .pcbDoc(<board>),
  named:)` (writes `Rules/<name>.RUL` exclusively, refused when that file exists, listed or not, or `Rules` resolves outside
  the folder; appends it included, last; on a manifest failure removes the file only if it still holds the bytes written; the
  cleanup compares bytes, not file identity).
- `readRules(_:issues:in:)` (`RuleReport`: per entry the rule count or error, the `RuleMerge` or its error, the class check
  against the default included board, read only when the merged rules name classes; `missingClasses` nil when nothing was
  checked: merge failed, no default board, board error; latest modification date). Re-reads every rule file on each tab load
  and edit reload.

CLI (`SwiftiumKit/Sources/swiftium/RulesCommands.swift`; argument errors exit 64, refusals 1):

- `rules <file.RUL> [--json]` lists like `rules <PcbDoc>`, without board classes or differential pairs.
- `rules export <PcbDoc> --output <new.RUL> [--json]`.
- `rules merge <a.RUL> [<b.RUL>...] [--board <PcbDoc>] [--output <new.RUL>] [--json]` (tab rows source, kind, name, status,
  then `required class` and with `--board` `missing class` lines).
- `rules import <PcbDoc> --rules <a.RUL> [--rules ...] [--replace] [--output <copy.PcbDoc>] [--json]` (under a lease; missing
  classes are warnings).
- `template rules <t.PrjTpl> list [--json] | include <path> | exclude <path> | move <path> <index, 0 = first> | add (--rul
  <file> | --pcbdoc <file>) --name <Name> [--json]`.

Limits: merge duplicates are by name only (a same-kind rule with another name and the same scope both stay); layer-specific
keys and layer names in scopes are kept as text, not checked; a wildcard class name is never reported missing.

<a id="via-templates"></a>
## Via templates

The via templates are a Pad Via Library (`.PvLib`), never a Swiftium `vias.json`. PvLib vias are through vias: no span, no
blind or buried vias, no `plated`. The manifest's `vias` names the `.PvLib`; Swiftium-only values live in `viaSettings`:

```json
"vias": "Vias/Vias.PvLib",
"viaSettings": {"maxAspectRatio": 10, "vias": {"v60h30m0mx0": {"id": "{TEMPLATEID}", "include": false, "default": true, "planeClearance": 0.8, "inPad": true}}}
```

- Entries are keyed by template name, because a native save replaces the TEMPLATEID of a Swiftium-made template; `id` is
  the TEMPLATEID at the save, tried first while it matches. An entry keyed by TEMPLATEID is still found by id and moves to the
  name at the next save. A save rewrites every entry under the via's current name. A via with only defaults (included, not
  default, no clearance, not in pad) has no entry. `maxAspectRatio` absent is 10 (assumed board-house mechanical drill limit).
- Field mapping (`ViaTemplate`, mm): `name` TEMPLATENAME (empty or the size name: DYNAMICNAME TRUE, dynamic name `v60h30`,
  `v60h30m0mx0` tented both, regenerated on a size change; other text an own name, DYNAMICNAME FALSE), `description`
  TEMPLATEDESCRIPTION, `drill` VIA.HOLESIZE, `pad` / `middlePad` / `bottomPad` the stack rows (MODE 0 or 2), `tenting`
  ISTENTING_TOP/BOTTOM, `removeUnusedPads` REMOVEUNUSED, `ipc4761` the IPC-4761 block (`none`, `I-a` ... `VII`; I-b also sets
  the manual 0mil mask and tents both sides), `maskExpansion(Bottom)` read only (MANUALSOLDERMASK 1). Pad templates
  (`PadTemplate`: name, size, hole, plated, SMD) are kept byte for byte, not edited.

`SwiftiumSession/Project/ViaTemplates.swift` (Sendable values, sync, no main actor):

| API | Behaviour |
|---|---|
| `ViaTemplateFile.issues(path:)` | Errors naming the via: empty name, a name used by another via or a pad (case-insensitive, "Duplicate template name"), drill not above 0, a pad row not above drill, plane clearance not above pad, unknown IPC-4761 type, `maxAspectRatio` not above 0, more than one default, a default not included. |
| `ViaTemplate.compatibility(with:maxAspectRatio:)` | Against one `StackupFile`, first to last copper: `incompatible` below two copper layers or with depth / drill above the limit ("aspect ratio 12.5:1 above 10:1"); `warning` when a layer has no or a negative thickness, without depth or ratio; else `ok`. |
| `ProjectTemplate.readVias(_:issues:in:)` | `ViaReport`: path, read error, `maxAspectRatio`, issues, per via group (through, in pad) and compatibility per included stackup, `pads`, `conversionDrops` (while the template names a `vias.json`: "<name> (blind or buried)" or "<name> (not plated)"). |
| `addVia`, `updateVia(named:to:in:)`, `updateVia(named:in:_:)`, `duplicateVia(named:as:in:)`, `removeVia`, `setViaIncluded`, `setDefaultVia` | Each converts a `vias.json` first, re-reads manifest and library, writes only the changed record fields (an unchanged template keeps its bytes; an edited one gets HASH cleared; a new one appended with the specimens' keys, HASH empty), validates the reread bytes, replaces the `.PvLib` through `SafeWrite.Stage` only while it and `template.json` hold the bytes read, then sets `viaSettings` when changed. `addVia` without a library writes `Vias/Vias.PvLib` exclusively (DISPLAYUNITS from the template unit) and sets `vias`; a failed manifest edit removes the new file. `duplicateVia` copies the source record (every key, also unmodelled ones) with a new TEMPLATEID, HASH empty, the given own name, and its `viaSettings` except the default. |
| `convertVias(in:)` | Once: `vias.json` becomes `<same folder>/<same name>.PvLib` (exclusive write): plated through vias only (others returned as dropped), dynamic names with the old generated name's parenthesised text as description, any other old name whole (a second via of one size gets `_2`), `fill` plugged as III-b and capped as VII (a guess); manifest `vias` and `viaSettings` follow; the old file stays, not named or written. Every via edit runs it; opening the template tab writes nothing and shows the drops. |

- `check(in:)` checks a `vias.json` through its in-memory conversion. A created project gets a copy of the `.PvLib` under the
  file's own name.
- Board storages (`AltiumFormats/PCB/PcbViaTemplates.swift`): `read(_:)` returns a PcbDoc's `PadViaLibrary` (local) and
  `PadViaLibraryCache` libraries; `applying(_:from:to:)` appends chosen via templates of a `.PvLib` to the board's cache
  (records byte for byte, `TEMPLATE.LIBRARYID` rewritten to the cache's id, Header = count), creating the three storages
  (`PadViaLibrary`, `PadViaLibraryCache`, empty `PadViaLibraryLinks`) when absent; other streams keep their bytes. Refused,
  nothing written: a pad template, an unknown id, a template id or name the board holds with other bytes, a board with only
  some of the storages.

<a id="created-board"></a>
### Created board

`ProjectTemplate.importRules`, with a chosen board and a template naming a `.PvLib`:

- The included via templates (pads never) are appended to the board's cache in library order; then, after the rule import
  (also without rule files), `PcbViaTemplates.templateModeEdits` puts the board-wide RoutingVias rule (both scopes `All`; best
  priority if several; none: a new rule `RoutingVias`, `_2`... on a name clash, stock keys, lowest priority) in template mode:
  `USEVIATEMPLATES=TRUE`, then `VIATEMPLATEGUID#n` and `VIATEMPLATENAME#n` from 1 after MAXWIDTH (all GUIDs, then all names),
  default via first, then library order.
- Preferred WIDTH / HOLEWIDTH become the default via's (else the first included via's) top pad and drill; MIN/MAXWIDTH and
  MIN/MAXHOLEWIDTH widen to cover every included via's pads (top, middle, bottom) and drill, never narrowed (a new rule's
  limits are exactly the vias', so drc-run RoutingVias flags nothing).
- The rule is replaced through `.ruleImport` (keeps its UNIQUEID and other keys' bytes; `DEFINEDBYLOGICALDOCUMENT=TRUE`
  becomes FALSE) and moved back to its priority; one save through `PcbConstraintArchive.savedData` (reopen check; the cache
  survives it).
- No included via, or a template still on `vias.json`: nothing applied. A failure fails the creation, naming the board
  ("Applying the template via templates to B.PcbDoc failed: ...").

### CLI and limits

- `template vias <template.PrjTpl> list [--json]` (name, group, drill / pads, tenting, IPC-4761, include, default, status and
  ratio per included stackup, then pads) | `add [--name <Name>] --drill mm --pad mm [--middle-pad mm --bottom-pad mm]
  [--description <text>] [--tenting none|top|bottom|both] [--remove-unused] [--plane-clearance mm] [--in-pad] [--ipc
  none|I-a|...|VII]` | `set <name> [the add options] [--rename <Name>|dynamic] [--middle-pad none] [--keep-unused]
  [--not-in-pad] [--plane-clearance none]` | `remove` | `include` | `exclude` | `default <name|none>` | `convert`
  (`SwiftiumKit/Sources/swiftium/ViaTemplateCommands.swift`). Refusals exit 1, bad usage 64.
- Limits: library and `template.json` are two files, not one transaction (a manifest edit failing after the library replace
  keeps the new library with the old settings); an edited or new template's HASH is written empty (a native save writes its
  own); the dynamic name rule's gaps and the IPC-4761 numbers other than 2, 8, 10 and 12 are guesses; mask expansion is read,
  not edited; only a created project's board gets the via templates (an existing board does not follow a later library
  edit).
