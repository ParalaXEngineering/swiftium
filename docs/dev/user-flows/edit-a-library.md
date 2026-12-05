# Edit a library and build an integrated library

**Goal:** create and edit symbols in a SchLib and footprints in a PcbLib, then compile them into an IntLib from a
LibPkg, or edit an existing IntLib's embedded libraries in place.

**Permission:** write access to the library's folder to save; for a compile, write access beside the LibPkg (the
output goes to `Project Outputs for <name>/<name>.IntLib`).

User help: [libraries and catalogs](../../user/libraries-and-catalogs.md).

```mermaid
flowchart TD
    Lib[SchLib or PcbLib tab] -->|edits, save| Saved[Saved library files]
    Saved --> Pkg[LibPkg project]
    Pkg -->|Compile Integrated Library| Compiler[IntLib compiler]
    Compiler --> Verify[Read back and verify]
    Verify --> IntLib[IntLib in Project Outputs]
    IntLib -->|Edit on the IntLib tab| Embedded[Embedded library tab]
    Embedded -->|save| Recompile[Recompile in place]
    Recompile --> IntLib
    IntLib -->|Extract Sources| Folder[New folder with libraries and a LibPkg]
```

Library tabs edit ordinary SchLib and PcbLib files with the same preview, queue and undo model as sheets. The compiler
reads the saved member files of a LibPkg (it refuses while a member has unsaved edits), writes a new IntLib and reads it
back before publishing it. An existing IntLib's embedded library opens in its own tab; saving it recompiles the IntLib
in place, keeping every stream it does not rebuild. Extract Sources goes the other way, into a new folder.

| Step | Page or command | Module or service | What is written | Kind |
|---|---|---|---|---|
| Add, rename, duplicate or delete items | Navigator item rows, File menu | `LibraryEdit`, `LibraryEditingSession` | New version, one undo entry | manual |
| Place and edit primitives, pads, parameters, 3D bodies | Library canvas, Properties modal | `LibraryViewer` (`SwiftiumEditorLibrary`), `LibraryInteraction`, `LibraryProperties` | New version per gesture | manual |
| Check the edit is supported | Automatic | `LibraryEditingSession` capability and invariant checks | Nothing; unsupported dependencies refuse | deterministic |
| Save the library | File > Save | Formats preserving writer, reopen check, `SafeWrite` | The SchLib or PcbLib | manual |
| Add the libraries to a LibPkg | Add Existing to Project on the LibPkg row | `ProjectFile.add` | The LibPkg (SchLib and PcbLib members only) | manual |
| Compile the integrated library | Compile Integrated Library (File menu, the project bar's Compile) | `ProjectSession.compileIntegratedLibrary`, `LibraryCompilation.compile` | Nothing until verified; progress in the project bar | manual |
| Build the IntLib streams | Automatic, off the main actor | `IntegratedLibraryCompiler` (Formats) | Staged IntLib | deterministic |
| Verify and publish | Automatic | `IntegratedLibraryCompiler.verify`, `SafeWrite` (staged save) | `Project Outputs for <name>/<name>.IntLib`, replacing a previous build | deterministic |
| Edit an embedded library | Edit Symbol / Edit Footprint on an IntLib tab | `EmbeddedLibrary.materialize` | A private cache copy of that library | manual |
| Save the embedded library | File > Save on that tab | `EmbeddedLibrary.recompiled`, conflict check | The IntLib, recompiled in place and read back | manual |
| Extract the sources | Extract Sources on an IntLib tab | `LibraryExtraction.extract` | A new folder with the libraries and a minimal LibPkg, opened next as a project | manual |

The in-place IntLib save first checks that a baseline compile of the unedited libraries reproduces the IntLib exactly;
if it cannot, the save refuses and suggests Save As or Extract Sources. A change on disk after the last read refuses
with nothing written.

Read more: [library editor](../../ai-reference/features/library-editor.md),
[IntLib compiler and edit in place](../../ai-reference/features/file-io-and-formats.md#intlib-compiler).
