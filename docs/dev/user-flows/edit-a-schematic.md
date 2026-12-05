# Edit a schematic

**Goal:** place parts and wiring on a binary SchDoc, change properties, update parts from their library and save the
sheet with every untouched byte kept.

**Permission:** write access to the sheet's folder to save; read access to the libraries and catalogs Place Part uses.
An ASCII SchDoc opens read-only.

User help: [schematic](../../user/schematic.md).

```mermaid
flowchart LR
    Gesture[Tool, drag or Properties] --> Preview[Private preview]
    Preview -->|cancel| Gone[Nothing changes]
    Preview -->|accept| Queue[Sheet edit queue]
    Queue --> Check[Commit check]
    Check -->|refused| Draft[Draft kept, reason shown]
    Check --> Version[New version and undo entry]
    Version --> Compile[Compile after 300 ms]
    Version --> Recovery[Recovery snapshot]
    Version --> Save[Save: preserving writer and SafeWrite]
```

Every gesture previews on a private copy that consumes no live IDs, so cancelling changes no history. An accepted
gesture goes through the sheet's edit queue in arrival order, passes the writer's commit check and becomes one new
version with one undo entry. The compile, the recovery snapshot and the next save all start from that version.

| Step | Page or command | Module or service | What is written | Kind |
|---|---|---|---|---|
| Pick a tool or a part | Place menu, letter popup, toolbar; Place Part | `SheetViewer` (`SwiftiumEditorSchematic`), `PartCatalog` | Nothing | manual |
| Query catalogs for Place Part | Place Part dialog filters and pages | `PartCatalog.load`, `CatalogSession` | Nothing | deterministic (a live DbLib: external API) |
| Draw the preview | Automatic during the gesture, off the main actor | `PreviewRunner`, `SheetPreview` | Nothing | deterministic |
| Accept the gesture or the Properties draft | Click, release, Done | `SheetInteraction`, `SheetEditing`, `SheetViewer.queue` | Nothing yet | manual |
| Check the edit can be written | Automatic | `SchematicDocument.checkWritable(_:editing:)`, called from `SheetEditing` | Nothing; a refusal keeps the draft with its reason | deterministic |
| Publish the new version | Automatic | `EditingSession` | In-memory version and one undo entry | deterministic |
| Recompile | Automatic, 300 ms after the last edit, held during gestures | `ProjectSession` | Nothing | automatic |
| Capture recovery | Automatic, debounced | `RecoveryStore` | Private recovery snapshot | automatic |
| Update parts from their library | Update from Library on the selection | `ProjectSession.updateFromLibrary` | New version, one undo step per sheet | manual |
| Annotate | Annotation dialog | `AnnotationDialog`, project annotation | One undo transaction per sheet; a refused sheet is reported, the others apply | manual |
| Save | File > Save | Formats preserving writer, verification, `SafeWrite` | The SchDoc | manual |

Canvas Delete hides a displayed component parameter; Properties, the Parameter Manager and the script `remove` action
remove supported records permanently, with exact undo. Generated geometry starts on the 100 mil grid; imported geometry
is never rescaled.

Read more: [schematic editing](../../ai-reference/features/schematic-editing.md),
[the edit pipeline](../topics/edit-pipeline.md).
