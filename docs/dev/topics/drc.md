# Rule checking

Swiftium checks a board's design rules in two ways that share one engine: a live check that advances with every edit,
and a full pass on demand (Tools > Design Rule Check, the CLI `drc`). Both are `PcbDrc` values in
`SwiftiumDerived/PCB/PcbDrc.swift`, built from the PCB scene and the board's rules.

## The check as a value per version

```mermaid
stateDiagram-v2
    [*] --> Full: board opened
    Full --> Advanced: edit, undo or redo
    Advanced --> Advanced: next edit
    Advanced --> Full: Tools > Design Rule Check
    Advanced --> Preview: drag in progress
    Preview --> Advanced: drag committed
    Full --> Preview: drag in progress
```

A full pass checks every enabled rule over the whole board. After an edit the session does not start again: it
advances the previous value to the new board version, dropping the violations that name a removed or changed row and
checking only the changed and added rows against their neighbours. During a drag, a pure preview checks the dragged
geometry against the committed board without changing the state; committing gives the same entries the advance adds.

| Phase | Input | Cost |
|---|---|---|
| Full pass | The whole board and scene | Every land, every rule |
| `advanced(to:)` | The new version's changed and added rows | Lands of those rows only, no full scene |
| `preview(_:)` | One board delta on a fork | The dragged rows against committed neighbours |

## The copper graph

Short-Circuit and Un-Routed Net come from a copper graph (`PcbConnectivity`) fed by the same neighbour pass: nodes are
copper lands, barrels (a via's or through-hole pad's lands joined as one pin), plane layers and split-plane regions;
islands come from union-find. A short is an island with two or more nets; an un-routed net is a net split across two
or more of its own islands, which also gives the ratsnest. An advance recomputes only the nets whose islands the edit
can change.

## What is reported

- Only rule kinds in the board's Rules To Check lists are reported: the batch list for the full pass, the online list
  for the live check. A rule asked for explicitly (the rule editor's Test, `drc --rule`) is always checked.
- When several rules of one kind match an object, the higher priority wins, for every kind.
- Results keep the full count and the worst 500 details per rule; `drc --all` keeps every detail.
- Waived violations are kept and marked, never dropped; the canvas never marks a waived one.
- Geometry or scope the check cannot read exactly makes the result partial with a reason, never a clean zero.

## Where results show

The board's status bar shows the live check's spinner and count. View > Rule Violations opens a sidebar of violations
grouped by rule, with filters, Run DRC, and a strip for the focused violation (Zoom to It, Waive or Unwaive, Copy
Report). The rule editor's Test checks an unsaved rule draft against the competing enabled rules of its kind at one
board version.

## The GPU path

An opt-in setting (Settings > Editor, GPU) runs the full pass's Clearance narrow phase and the copper graph's touch
test on Metal when a pass has more than 4,096 pending pairs. The GPU certifies clear pairs (and, for the touch test,
certainly touching same-net or no-net pairs); the CPU decides every other pair, so the results equal the CPU path. The live advance and preview always run on the CPU. The CLI flag is
`drc --gpu`.

Read more: [rule checking](../../ai-reference/features/pcb-drc.md), [live check](../../ai-reference/features/pcb-drc-live.md),
[rule kinds](../../ai-reference/features/pcb-drc-kinds.md), [more rule kinds](../../ai-reference/features/pcb-drc-kinds2.md),
[GPU path](../../ai-reference/features/pcb-drc-gpu.md), [violations view](../../ai-reference/features/pcb-drc-view.md).
