# Copper pour

Swiftium rebuilds every copper pour (polygon) with its own engine, `PcbPour`, so what it shows and exports is coherent
with its own copper however far that is from the copper stored in the file. Solid, hatched (45 degree, 90 degree,
horizontal, vertical) and None-style pours are rebuilt.

## Polygon operations

The engine's boolean and offset operations come from Clipper2 2.0.1, vendored unmodified in
`SwiftiumKit/Sources/SwiftiumClipper/` behind a small C bridge working on flat arrays of integer ticks. Intersection,
union, difference and xor take even-odd or non-zero fill; offsets use round joins. Thermal relief spokes stay inside
their own pad's air gap and are made only when they reach pour copper.

## When a pour repours

```mermaid
sequenceDiagram
    participant Edit as Board edit
    participant Session as PcbEditingSession
    participant Engine as Pour engine (per version)
    participant History as Undo history
    Edit->>Session: commit a board delta
    Session->>Session: which live pours did this delta touch?
    Session->>Engine: repour those pours in the background
    Engine-->>Session: new pieces (delta B)
    Session->>Session: rebase check on the live version
    Session->>History: join delta B to the edit's undo step
    Session->>Engine: repour the pours delta B touched, until none
```

Each committed delta names the pours it made stale (a pour's own pieces never re-trigger it). The engine repours them
in the background and returns a second delta that replaces each pour's pieces. That delta lands in the same undo step
as the edit, so one Undo reverts both. If the board moved meanwhile, the repour lands only when the later edits touched
none of its pours; otherwise it is dropped and those pours repour on the live version. The loop repeats until no pour
is stale, finishing in pour order.

| Outcome | Meaning |
|---|---|
| landed | The new pieces are part of the edit's undo step. |
| stale | The board moved in a way that touches the pours; repour again on the live version. |
| undone | A redo stands; nothing lands. |
| unsaveable | The writer could not save the board with the new pieces; nothing lands. |

## One engine per version

The engine is a derived value of the board version, shared by the background repour, Repour Selected / Repour All
(Tools > Polygon Pours) and the polygon Properties preview. Like the rule check it advances: it rebuilds the lands of the
changed and added rows only, and falls back to a full build when rules, classes, nets, layers, keep-outs, cutouts, the
board outline or component placement change. Several windows asking for the same repour share one run.

## Saving pours

The writer saves repoured pieces by default, behind the polygon-edit gate. From the CLI, `swiftium pcb repour` runs the
same repour on a board file.

Read more: [pour engine](../../ai-reference/features/pcb-pour.md), [repour session](../../ai-reference/features/pcb-pour-session.md).
