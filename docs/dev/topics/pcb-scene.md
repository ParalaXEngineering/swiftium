# PCB scene

A board is drawn, picked, checked and exported from one value: the `PCBScene` that `PCBSceneBuilder` builds from the
Model `Board`. Keeping that value cheap to update after an edit is what keeps a large board interactive.

## From file to scene

```mermaid
flowchart LR
    File[PcbDoc] --> Import[Formats PcbImport]
    Import --> Board[Model Board]
    Context[Session text context and mask defaults] --> Builder[PCBSceneBuilder]
    Board --> Builder
    Builder --> Scene[PCBScene: objects, layers, bounds, issues]
    Scene --> Viewer[PcbViewer and Metal canvas]
    Scene --> Check[Rule check]
    Scene --> Fab[Fabrication outputs]
```

Formats imports the file into a Model `Board`, keeping source ranges and diagnostics. The builder interprets every
primitive into scene objects per layer, resolving text with the shared `TextResolver` and masks with
`PCBMaskResolver`. The viewer, the rule check and the fabrication outputs read the same builder with different options,
so what is shown, checked and exported agree. A problem the scene cannot draw exactly becomes a `SceneIssue`: a warning
for outputs, a reason for the rule check.

- Saved copper is authoritative for viewing: the stored pour pieces are drawn as stored until Swiftium repours them.
- A missing text parameter drops only the affected line, with a warning; a malformed or cyclic expression blocks.
- Unknown query or rule semantics are reported as partial or not checked, never as zero violations.

## Patching instead of rebuilding

After an edit, undo or redo, the tab does not rebuild the scene. The edit's board delta says which rows changed, were
added or were removed, and `PCBSceneBuilder.patch` rebuilds only those objects and splices them into the previous scene
by identity and layer, in one pass.

| Change | What happens |
|---|---|
| Pads, vias, tracks, arcs, fills, texts changed, added, removed or moved to another layer | Rebuilt alone and spliced in; a new layer run is inserted where a full build would put it. |
| A pad's own stack changed | Rebuilt with the pad, when no unchanged pad uses that stack. |
| Regions and their shape twins, polygon pieces after a repour | Patched as a pair. |
| A polygon deleted, undone or redone | Its run goes or comes; the polygon's slot stays reserved, so nothing renumbers. |
| A text reads a count of the kind that changed, a pad with a zero-size land or custom mask, a masked primitive | Full build (the safe fallback). |

The picker (`PCBPicker`), the spatial index and the Metal renderer patch the same way, so picking and drawing follow
the new version without a full rebuild. The renderer places a new run and drops an empty one by lineage.

## Picking and Tab

Picking is a spatial-index query over the scene, filtered by the layers shown; a click with several hits opens a chooser.
Tab walks connected copper in levels (`PCBCopperConnectivity`), separately from the rule check's copper graph.

Read more: [PCB scene reload](../../ai-reference/features/pcb-scene.md), [PCB viewing](../../ai-reference/features/pcb-viewing.md),
[architecture: PCB scene pipeline](../../ai-reference/architecture.md#pcb-scene-pipeline).
