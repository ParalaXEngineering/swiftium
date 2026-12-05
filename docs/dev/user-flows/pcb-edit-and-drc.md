# View and edit a PCB, check rules, repour

**Goal:** inspect a board in 2D and 3D, move and place copper, edit properties and rules, see rule violations as the
board changes, keep copper pours up to date and save the board.

**Permission:** write access to the board's folder to save. An ASCII PcbDoc, or a board tab without an editing
session, offers viewing only.

User help: [PCB](../../user/pcb.md).

```mermaid
flowchart TD
    Tool[Select, move, place, Properties, paste] --> Delta[One board delta]
    Delta --> Preview[Private preview and drag check]
    Delta --> Check[Commit check from the writer's encoders]
    Check -->|refused| Reason[Reason in the error banner]
    Check --> Version[New board version, one undo step]
    Version --> Scene[Scene patch]
    Version --> DRC[Live rule check advances]
    Version --> Pour[Stale pours repour in the background]
    Pour -->|joined to the same undo step| Version
    Version --> Save[Save: full writer and verification]
```

Every board tool produces one board delta: the preview, the commit check, the scene patch, the live rule check and
the pour engine all read that same delta. The commit check is built from the writer's own record encoders, so an edit
that could not be saved is refused before it enters the history. A repour lands in the undo step of the edit that made
the pour stale, so one Undo reverts both. Save runs the full writer and its verification; a file is never written
unless both pass.

| Step | Page or command | Module or service | What is written | Kind |
|---|---|---|---|---|
| Open the board | Navigator row | `PcbViewer`, `BoardLoad` (`SwiftiumEditorPCB`), `PCBSceneBuilder` | Nothing | manual |
| Build the scene and canvas | Automatic, staged, off the main actor | `PCBSceneBuilder` (Derived), `MetalBoardCanvas` (app) | Nothing | deterministic |
| Show layers, 3D, flip, highlight nets | Layer rail, toolbar, 3D view | View state in `PcbViewer` | Nothing (view state never reaches the file) | manual |
| Select and move | Click, rectangle, drag | `BoardEditController` | Nothing yet | manual |
| Place track, arc, via, pad, fill, region, text | Place menu, letter popup, toolbar | `BoardEditController` tools, `BoardDelta.placing` / `routing` | Nothing yet | manual |
| Edit properties | Properties (Tab) | `PcbObjectProperties` (app), `PcbPrimitiveEdit`, `PcbProperties` | Nothing until Done | manual |
| Check and commit | Release, Done | `PcbEdit.delta`, commit check (`PcbConstraintArchive.checked`) | New board version and one undo entry | deterministic |
| Patch the scene | Automatic | `PCBSceneBuilder.patch`, `PCBPicker` | Nothing | deterministic |
| Advance the live rule check | Automatic at commit (optionally on a drag pause) | `PcbDrc.advanced` | Nothing; markers and the status bar update | automatic |
| Repour stale pours | Automatic in the background | `PcbRepour.touched`, `DocumentSession.repour`, `PcbPour` | Pour pieces, joined to the edit's undo step | automatic |
| Repour on demand | Tools > Polygon Pours > Repour Selected (T G R) / Repour All (T G A) | Pour session | New version with the poured copper | manual |
| Full rule check | Tools > Design Rule Check (T D) | `PcbConstraintsModel.fullCheck` | Nothing; the result in the status bar and the Rule Violations sidebar | manual |
| Edit rules, layer stack, impedance profiles | Design Rules tab, Layer Stack tab | `PcbConstraintsModel`, `PcbConstraintEdit` | New version per edit | manual |
| Save | File > Save | Preserving writer, structural writer, verification, `SafeWrite` | The PcbDoc | manual |

Locked objects, pour pieces and dimensions in a mixed selection refuse a move with a reason in the error banner.
Every pour is rebuilt by Swiftium's own engine, so what Swiftium shows and exports is coherent with its own copper.

Read more: [board edit controller](../../ai-reference/features/pcb-edit-controller.md),
[placement tools](../../ai-reference/features/pcb-placement-tools.md),
[PCB editing](../../ai-reference/features/pcb-editing.md), [constraints](../../ai-reference/features/pcb-constraints.md),
topics [PCB scene](../topics/pcb-scene.md), [rule checking](../topics/drc.md), [copper pour](../topics/pour-engine.md).
