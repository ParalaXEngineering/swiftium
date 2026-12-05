# Project ERC and compile rules

Scope: the project compile's electrical rules check (levels, TypeN keys, the connection matrix, No ERC markers, each check's
rule) and the compile's net-forming rules for buses, channels, labels and hidden pins. Project workflows are in
[project-and-workspace](project-and-workspace.md).

## Levels and storage

- ERC supports scoped hierarchy, buses / harnesses, markers, twenty TypeN levels and the 17x17 pin matrix (shown as a half
  matrix: a cell is the pair in both directions, `ProjectERCOptions.connectionLevel` reads the worse of the two, an edit writes
  both, an asymmetric file stays byte-identical until a cell is edited).
- Writing levels (`replacingERCOptions`): values are patched in place when the project has an `[Electrical Rules Check]`
  section; when it has none, the section is created as the full default block (`ProjectDocument.nativeERCLevelBlock`, `AltiumFormats/Project/ProjectERCWriting.swift`) with the
  requested keys overridden (never a sparse section; details: project-erc). Verification
  checks the requested keys and the matrix, not the whole level set.
- The block says `Type59=1`: "Nets with only one pin" defaults to Warning when the key is absent or the section missing; a key
  present in the file keeps its stored value, so a save never changes a level.
- `swiftium compile <PrjPcb> --erc` prints the findings (severity, message, sheet).
- A `HierarchyMode=2` project with more than one root sheet reports one `Multiple top-level documents` error; other scopes stay
  unchecked, and its native TypeN level override is not read.

## Where ERC shows and is edited

- Findings: the Problems popover of a sheet tab lists the project's compile findings grouped Fatal, Error, Warning; a click
  reveals the object on its sheet (`Swiftium/Workspace/EditorShell.swift`, `problemsList`). The OutJob editor shows "ERC: N
  errors" (`Swiftium/Project/OutJobEditor.swift`). The CLI prints them with `compile --erc`.
- Levels and the connection matrix: Project Properties (navigator context menu "Project Properties…"), pages Error Reporting
  (a level per check) and Connection Matrix (`Swiftium/Project/ProjectProperties.swift`, `ProjectERCOptionsView`); Done
  saves once. CLI: `project erc list|set|matrix`.

## Check names

- Check names follow the 74 Error Reporting rows. "Floating No ERC" is kind "Floating Directive Object" (a marker
  listing that name does not suppress its own finding); "Duplicate sheet symbol names" is "Sheet Names Clash" (`Type100`,
  default Error); "Unconnected Harness Entry" is `Type152`, default Warning. Legacy names ("Floating No ERC", "Duplicate sheet
  symbol names", "Global Power Object Scope Changes") still select in Properties through `SchematicNoERC.legacyNames`; the
  sheet-name alias also suppresses its finding, the floating alias does not.
- Four checks have no native row ("Bus range exceeds supported width", "Conflicting sheet references", "Duplicate parameter
  names", "Net label scope mismatch"): Swiftium-only, always Warning, never in Error Reporting or TypeN keys (levels are keyed
  by TypeN and unknown names default to Warning), listed last in the No ERC suppress list as group "Swiftium check".
- The No ERC list shows all 74 names in their groups with the table's spelling; "Signals with No Load" (never reported) is not
  listed. A test checks every listed name against the 74.

## No ERC connection-pair codes

- `ProjectERCOptions.connectionPairCodes` is the one table (code -> matrix indices, either order): `PNB_PNR` (IO Pin, Passive
  Pin), `PNO_PTB` (Output Pin, Bidirectional Port), `SEO_UNC` (Output Sheet Entry, Unconnected), `SEU_UNC` (Unspecified Sheet
  Entry, Unconnected).
- A marker with `SuppressAll=F` that lists a pair's code (`SchematicNoERC.suppressesPair`) suppresses that pair's matrix
  finding at its object, by the attachment rules (point within tolerance or the same wire group); a code outside the table is
  kept in the file and suppresses nothing. The Properties choice list reads the same table.
- A generic No ERC silences every message at its location: `SuppressAll=T`, or `SuppressAll=F` with no violation and no pair
  listed (`SchematicNoERC.silencesAll`, used by every pass; the stored flag and the Properties "Suppress" choice are unchanged).
  A non-empty list of unknown codes still suppresses nothing.

## Checks

- Harness ports and entries: their I/O type is ignored: never a "mismatched I/O type" link finding, and unspecified in the
  connection matrix.
- Driving sources and models: "Nets containing floating input pins" (`Type11`, default Error), "Nets with no driving source"
  (`Type10`, default Warning) and "Missing Component Models" (`Type43`, default Warning) are `ProjectERCOptions.violations`
  entries (Project Properties lists them, the 165-key block keeps digits 1/2/1, the No ERC list marks them checked).
  - A driver is a pin of type IO, Output, Open Collector, HiZ, Open Emitter or Power, or a power port, port or sheet entry on
    the compiled net (a port's I/O type is not read, so an Output-only port counts as a source); Passive, untyped and Input
    pins do not drive; net labels and off-sheet connectors only join.
  - A net with at least one Input pin and no driver gives one finding at its first listed input pin: "Net N contains floating
    input pins (U1-3, U2-5)" when every pin is Input, else "Net N has no driving source (U1-3)"; never both for one net. A pin
    mapped to several pads is one endpoint; Input pins under a No ERC marker that suppresses all or names the kind (at the pin
    or attached to its wire) leave the list; with none left there is no finding. A lone unconnected Input pin also keeps its
    "Unconnected objects in net" finding.
  - "Missing Component Models" is the missing-footprint finding ("Part X footprint Y is missing from project and installed PCB
    libraries", only when `footprintNames` is given) with that kind and the `Type43` level (0 none); a No ERC marker on one of
    the part's pin ends that suppresses all or names the kind hides it (a marker elsewhere does not). Footprint models only.
- "Nets with multiple names": every namer kind except harness members, case-folded.
- "Floating power objects": a power port touching no wire or pin.
- "Object not completely within sheet boundaries" (level `Type2`, default Warning): per sheet (first instance), a top-level
  visible object (component, wire, label, port, sheet symbol, text, ...) whose location, path vertex or rectangle / image
  corner lies outside the sheet node's width x height from 0,0 gives one finding (a component once, named by its designator).
  Parameters, hidden objects and part graphics are not checked; ports use their outline (far end), components their visible
  electrical pin ends (placed part and display mode; hidden pins skipped); a port finding names the port. Body graphics, text
  extents and arc / ellipse radii are unmeasured, so a part whose body alone crosses the edge is missed.
- "Unconnected objects in net" is a connection-matrix finding against the Unconnected column: the "Unconnected pin X" and
  "Unconnected port/sheet entry X" findings carry that kind (messages unchanged), so a No ERC marker naming it suppresses them;
  their level is the matrix cell (the worse of the pair), not a TypeN key. Active No ERC markers hide findings.
- "Nets containing multiple similar objects": two or more objects of the same type (pin, port, sheet entry) and the same
  electrical I/O type in one net; the diagonal (same-type) matrix cell; one finding per net and type, message `Net <N>
  contains multiple <Type>s (A, B, C)` with every unsuppressed member; level = the diagonal cell (no TypeN key read or
  written). A No ERC marker that suppresses all or names the kind drops its member; under two members left, no finding.
  Different-type pairs keep their message and no kind.
- Per-finding marker scans run in `emit()` as in every other check.

## Net-forming rules

- Bus join: on a bus whose ranges all have one width, they join by rank, lowest index to lowest index, whatever the numbers or
  the written direction (entry `A[0..1]` on a bus labelled `B[2..3]`: A0 is B2). A bus mixing widths joins by plain index and
  "Mismatched bus widths" reports it. A bus's line name is its first range net label in natural order, else its first range
  name, ties by plain string compare. A port touching both a wire and a bus forms a wire-layer group that expands no members.
- Channel letter: net names letter the copies of a sheet (numbered across all parents) by the natural order of their symbol
  names from the root down (the chain of symbol names, ties by placement), automatic names included (`NetR1B_2` for part R1A
  when R1A's copy sorts second); designators keep placement order (`Instance.channel` against `netChannel`, computed once at
  graph build; `Component.netReference`). Repeat copies keep their index order and are skipped.
- Label priority: only a naming net label counts (not a cross-sheet connector or an empty label); a net label on a sheet
  below the root and outside channels beats labels inside channels whatever their order; a label on the root sheet alone does
  not (natural order decides).
- Matrix: a port or sheet entry on a bus or harness carries a line, so it is no endpoint of a member's net.
- Single pin: a net on a bus or harness member is not a "Nets with only one pin" finding; only a net with a namer expanded to
  a member (its name differs from its source object's) is exempt, so a lone pin behind a plain port or sheet entry is still
  reported.
- Hidden pins: a group of hidden pins with no wire, namer or harness entry forms no net (a hidden power pin joins its net
  through its namer); a shown bare pin keeps its one-pin net.
- Limits (unobserved): the rank base (lowest index, not the first written); a mixed-width bus gives up rank joins for all its
  ranges; nested letters sort across all parents of a sheet.
