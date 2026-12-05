# Topics

Subjects that need more than a line in the architecture chapter: the engines and the invariants every change has to keep.

| Topic | What it explains |
|---|---|
| [The edit pipeline](edit-pipeline.md) | Versions, drafts and previews, one transaction per gesture, the edit queue, undo, recovery and control leases. |
| [File preservation and SafeWrite](file-preservation.md) | What each file type supports, how untouched bytes survive, how a save is staged, verified and published. |
| [PCB scene](pcb-scene.md) | How a board becomes a scene, and how an edit patches it instead of rebuilding it. |
| [Rule checking](drc.md) | The rule check as a value per board version, advanced per edit; the copper graph; full passes and the GPU path. |
| [Copper pour](pour-engine.md) | Swiftium's pour engine, when pours repour, how a repour joins the edit's undo step. |
| [Catalogs](catalogs.md) | Local SQLite and SQL Server backends, whole-table snapshots, edits committed at once, the Place Part path. |
