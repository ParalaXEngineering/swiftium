# PCB query language and rule editor (PE-R)

Scope: the query parser, catalogue, evaluator and rule schema, the rule editor (token box, helpers, finders, matrix) and its writes. Rule checking: [pcb-drc](pcb-drc.md).

<a id="status"></a>
<a id="what-exists"></a>
## What it does

Parser, catalogue, evaluator and schema back versioned drafts, tokens, completion, finders, match counts and saved matrix edits. Query syntax support is not a claim of native semantics; the draft rule Test is in [pcb-drc](pcb-drc.md).

## Entry points

| Surface | Entry |
|---|---|
| Model | `PCB/{PcbQuery,PcbQueryCatalog,PcbRuleSchema,PcbRuleSchemaCatalog}.swift` |
| Derived/Session | `PCB/PcbQueryEvaluator.swift`; PCB `queryMatches` (detached index per version); Formats constraint writer |
| GUI | `Swiftium/PCB/{RuleEditor,RuleQueryEditor}.swift`, `RuleDraft`; function menu columns/snippets and the caret's draft range in `RuleQueryText` (`SwiftiumEditorPCB`). Editing needs an editor and the rule record, else the read-only, inspect-only RuleDialog |
| CLI | `rules query parse\|keywords\|eval FILE EXPR\|--rule NAME`, `rules schema`, `rules set --matrix A-B=V` |
| Generators | `PcbQueryCatalog.swift` and `PcbRuleSchemaCatalog.swift` are generated from the format reference tables kept outside this repository; edit the tables and regenerate, not the Swift files |
| Debug | `-editRule YES`, `-ruleMenu functions\|matrix\|netFinder`, `-ruleType`, `-select rule:*` (first by name after load); [hooks](../gui-handoff.md#debug-launch-arguments) |

<a id="limits-and-known-bugs"></a>
## Contracts and limits

<a id="parser-catalogue-evaluator-schema-and-modal"></a>
### Parser and catalogue

- Pascal precedence and reserved words, UTF-16 ranges. Native `And` binds like `*`: write `(A) And (B)` around comparisons. `Like` binds tighter than Not/And/Or/Xor.
- Error recovery: after a syntax error the parser resumes after the next And/Or at any depth (a closing parenthesis of a group open at the error ends the skipped segment; invalid tokens do not stop it) and collects further errors; the first diagnostic is unchanged. The query box lists every diagnostic on its own line (VoiceOver "Error i of n"; only the first underlined).
- Numbers must be finite with digits after a decimal dot. `terms()` splits top-level And/Or, replacing/literal (an apostrophe returns nil).
- Catalogue aliases and the MidLayerN family. Field confidence Confirmed/Likely/Unmapped is preserved; Unmapped is read-only. Schema: 70 kinds (3 storage-only), 233 fields (123 Confirmed / 34 Likely / 76 Unmapped), 119 editable, 15 ranges.
- A root comparison after an unparenthesized chain the Pascal reading rejects (`IsTrack And InNet('AMQ_A') And Width > AsMils('5mil')`) applies to the chain's last operand.
- A scope edit with parser diagnostics is refused by the writer.

### Evaluator

- The type/signature check covers the whole tree before three-valued evaluation of primitives, components, polygons and nets; group expansion counts Region/ShapeBasedRegion once. `*`/`?` wildcards for net, class, pair, component and footprint names.
- Never exact zero: incomplete classes/pairs (unknown, not empty), dimensional comparisons on a board without a readable `DISPLAYUNIT`, Multi-Layer in copper sets, rooms, xSignals, pad classes, package classifiers, arithmetic. Known type-invalid saved queries stay invalid.
- `OnLayer(L)` tests the saved layer; `ExistsOnLayer(L)` also matches a via on every copper layer of its span and a Multi-Layer pad on every copper layer (Likely: removed or hole-only lands still have their barrel or hole checked there); a layer name that resolves to no single layer, or a would-be via with neither slot nor row, is unknown. Imported boards scope per-layer Clearance rules this way (`ExistsOnLayer('Layer 1') Or ...`); unknown, every pair fell to the lowest All rule.
- Class completeness: the PcbClasses decoder sets typed `classesIncomplete` / `pairsIncomplete` (a skipped class or pair record, or a stream problem; uninterpreted KINDs set neither) and the evaluator reads them; older encoded data derives them from the issue texts.
- `AsMM(K)` / `AsMils(K)` evaluate for Length keywords with an exact board column: Width/W (tracks, arcs), TrackWidth, ArcRadius, Hole/HoleDiameter/HoleSize (pads, vias), ViaDiameter/ViaSize (vias without per-layer diameters), PadX/YSize_TopLayer/_BottomLayer. Other candidates and keywords (X1/Y1, AllLayers/MidLayerN/paste/solder stacks, tolerances, text, component, polygon, body lengths) stay unknown. They convert the exact integer (ticks / 10000, ticks · 254 / 1e8) rounded to 3 decimals, so `AsMils(Width) = 15.748` matches 157480 ticks.
- A constant `AsMM(n)` / `AsMils(n)` is the plain number n, not a length, so it compares with another number such as `AsMils(Width)`.
- A quoted length `AsMils('5mil')`, `AsMM('0.127 mm')` (a bare `'5'` in the function's unit) is a length literal: whole board units, exact against a Length keyword without a display unit, also in Between; its number is the 3-decimal conversion. The editor keeps it as typed. Other quoted text is invalid.
- A Length keyword with an exact column against a plain number (literal, signed, or such a constant) reads the number in the board's display unit (Board6 `DISPLAYUNIT` 0 mm / 1 mil, `Board.displayMetric`), compared in exact fractional ticks; no or another unit stays unknown; Between is not converted.
- Length suffixes are editor input only (`PcbQuery.normalizingLengthSuffixes`): a suffixed number compared with a Length keyword is saved as `AsMM(K)` / `AsMils(K)` with the bare number (every Between bound carries the one suffix; a bare or mixed bound is a diagnostic); any other suffix is a diagnostic, never saved.

### Schema and writes

- Per-layer saved keys (`<CU>` and `_V5` forms, `PcbRuleSchema.copperLayer(ofKey:)` / `shown`) list only the board's `copperLayers`, in stack order, in every field; other layers' keys stay in the record, unshown (no board: all keys).
- Schema-only `.ruleValue`: documented bounds checked only on changed values, documented choice spellings. Unmapped PE-L keys (VIASTYLE/FAVIMP/VIAGRID/SIDE), absent fields and generic header keys refuse. GAP/GENERICCLEARANCE write together; disagreement refuses. A global Width/DiffPairs edit refuses if a saved per-layer family exists; family keys `<CU>_MINWIDTH` / substack GUID forms set all existing keys, add none.
- Matrix parses/prints byte-exactly; `.ruleClearance` edits existing cells only (new cells refused, DF-32). It lists all documented types (Clearance 10 primitives, BoardOutlineClearance also five boundaries; unknown saved words follow, saved order kept); either pair order resolves. Unsaved pairs show the inherited GENERICCLEARANCE else GAP, dim and read-only, distinct from a saved zero.
- RuleDraft OK commits one "Edit Rule" transaction; other-window changes or a writer refusal keep the draft and error. Range edits are ordered so intermediate records stay valid. Fields bind decoded labels/schema twins, never equal numeric values; categories follow the spec/catalogue.

### Token editor

- `text` is authoritative; badge boundary and caret are local view state. The box holds chips/joiners plus a wrapping draft; the whole query stays read-only/selectable with the diagnostic below.
- Badges end at the last And/Or joiner whose prefix + next term parses with that term last at root, never beyond the typing caret (Pascal precedence can keep `Width > 10 and ` or `B and ` within `A or B and ` as text). A clean complete query badges on a single typed Return, trailing space, term-closing completion, blur, helper into an empty draft or load; a bare value keyword stays draft.
- Ending a term (Return, trailing space, blur after typing; `RuleQueryText.ended`) rewrites the draft only: length suffixes as above, a comparison after a badged joiner parenthesized (`IsVia and (Width > 1)`). An unedited (loaded) draft is never rewritten.
- Return on a draft with diagnostics badges it all: an unparsable rest is one red error chip (`Tone.error`, diagnostic as help/VoiceOver value, `rule-chip-error-A`); an unknown keyword is an ordinary chip the board check turns red. OK is disabled while an edited scope does not parse or a chip edit is open.
- Keyword-vs-literal comparisons read `Hole Diameter` `= 25 mm`. Only one typed caret newline is consumed; pasted/replaced/loaded newlines reach the parser as spaces. No clean prefix = all draft; the first key replaces a lone All; badge and draft are separated by a space that belongs to the badges (the draft is exactly what was typed).
- Chips are focusable ([editor-ux](../editor-ux.md#query-chips)): click selects; click on the selected chip (or Return) edits that clause in place (`rule-chip-edit-A`; `RuleQueryText.replacing` keeps the badges around it and refuses an edit that breaks later chips, which stays open with focus until applied or cancelled with Esc; the last chip may turn error; blur applies a valid edit). Backspace / Forward Delete delete the selected chip, ←/→ move the selection; empty-draft Backspace or ← at its start selects the last chip. Edit as Text unbadges it and later terms; Remove deletes chip/joiner and keeps the draft. iPad software Backspace on an empty draft is a no-op; tap a chip twice to edit.
- Helpers replace/wrap the selected chip, else insert at the last caret bound to its text (survives finder focus/blur), else append; never badge past the insertion caret or a shifted draft start. An unfinished And/Or/Xor/Not/`(`/`,` accepts an operand; NOT and parentheses add needed word spacing. Programmatic changes share apply and focus and request the caret after insertion; the request is dropped after typing or an explicit caret/range change except none/whole-draft focus selection. Completions work only within the draft.

### Completion, functions and hover

- Autocomplete: keyword (prefix / word start / contains, common and evaluable first, alias shown canonical), argument names / wildcards / layers, operators (comparison first after a value, a preceding comparison parenthesized), documented Property= values. Keys ↑/↓/Return/Tab/Esc/Ctrl-Space; modified keys pass through. The whole UTF-16 token / quote / `(` is replaced.
- Errors show on caret leave, blur, after ~1 s, OK or Test; an unparsed edited query refuses OK.
- Spelling index and parse-badge memo keep text/caret synchronous; the completion worker keys on text/caret/Ctrl-Space/names version; stale names hide. Only the displayed highlighted row re-offered for the current text/caret is accepted, never a replacement at an old index.
- Return order: open finder Insert (either pane) → completion → badge a complete term → OK on an empty completed draft; `InNet(` becomes an error chip, bare `Width` does nothing. The finder disables the OK shortcut.
- Functions insert immediately with an empty slot/argument (one variadic), caret first; a value is wrapped awaiting a comparison. Incomplete stays draft. Signature/meaning/count in hover, Show Details and VoiceOver. Membership picker; non-variadic multi-pick makes an Or chain, comparisons parenthesized. An apostrophe refuses panel-locally (no escaping guess). Groups: Membership / Object type / Properties / Geometry (spatial first).
- Mac hover on a keyword of the typed draft shows its signature/meaning/count after ~0.5 s (`RuleQueryEditor.swift` `hoverTip`, app side for AppKit/UIKit: TextKit hit test wrapping like the field, tooltip under the word above the details/list/query line; same words as its chip; operators show nothing; typing or leaving hides it; no focus/caret change).

### Match counts

- Tags evaluate alone off the main actor (never the draft); invalid tags are red with icon and accessibility issue; selection shows signature/meaning/count/partial reason. The verdict is cached for the editor's lifetime and may be stale after another window's edit.
- Catalogue notes are not the evaluator (StrToNumber Yes/unknown); the header is authoritative: "Match count may be incomplete", unsupported names / unknown count / "not DRC results", never unknown = zero.
- Debounced Show uses the exact text, disabled when stale, dims others; OK/Cancel clears. The finder room is a fixed 420 pt. Mac Return / hardware focus-key dispatch is unverified.

<a id="tests"></a>
<a id="deferred"></a>
<a id="altium-validation"></a>
<a id="specs"></a>
## Open items

[B33/34/41/78–80](../tracking/known-bugs.md#status-index), [DF-30–34/166/185](../tracking/deferred.md).
