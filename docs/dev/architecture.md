# Architecture

Swiftium is one Swift package (`SwiftiumKit`) plus a thin app. The package holds everything that understands files,
geometry, documents and edits; the app holds SwiftUI views and the few Apple-only adapters (Metal canvases, pickers).
The `swiftium` CLI is a second client of the same package, and calls the same Session actions.

## Modules

```mermaid
flowchart TD
    App[App - SwiftUI views and adapters]
    CLI[swiftium CLI]
    Editor[Editor targets - UI session state]
    Session[Session - documents, versions, edits]
    Formats[Formats and Container - Altium files]
    FileIO[FileIO - SafeWrite and file access]
    SQL[SQL - SQL Server client]
    Derived[Derived - scenes, connectivity, checks]
    Geometry[Geometry - exact tick kernel]
    Model[Model - document values]
    Render[Render - drawing]
    STEP[STEP - 3D models via OCCT]
    App --> Editor
    App --> Render
    CLI --> Session
    CLI --> Render
    CLI --> STEP
    Editor --> Session
    Session --> Formats
    Session --> FileIO
    Session --> SQL
    Session --> Derived
    Formats --> Model
    Derived --> Model
    Derived --> Geometry
    Render --> Derived
    STEP --> Derived
```

Read it top to bottom: an arrow means "depends on". The app reaches documents only through the editor targets and
Session; it never imports the Formats module. Model holds plain values, Derived computes from them (scenes,
connectivity, rule checks) without knowing any file format, and Render draws Derived scenes. Session is the one place
that orchestrates reads, versions, edits and writes; the CLI talks to it directly (and to Formats, Derived, Render and
STEP for inspection and export), with no app or editor code in between.

### What each module owns

| Module (target) | Owns |
|---|---|
| `SwiftiumModel` | Document values and IDs: boards, sheets, libraries, projects. |
| `AltiumContainer` | The compound-file (CFB) container: streams and storages. |
| `AltiumFormats` | Altium readers and preserving writers; keeps original streams and unread bytes. |
| `SwiftiumFileIO` | The one `SafeWrite` (stage, verify, publish) and `FileAccess` (security-scoped access and bookmarks). Session re-exports it. |
| `SwiftiumGeometry` | The exact integer-tick geometry kernel; a leaf with no imports and no knowledge of rules. |
| `SwiftiumDerived` | PCB and sheet scenes, connectivity, compiled projects, ECO comparison, rule checks, copper pour. |
| `SwiftiumRender` | Core Graphics and Metal drawing of scenes, images and PDF pages. |
| `SwiftiumSession` | `DocumentStore`, document and editing sessions, project sessions, catalogs, outputs, control leases, recovery. |
| `SwiftiumSQL` | An independent SQL Server client (TDS 7.4 over TLS), Foundation/Network/Security only. |
| `SwiftiumSTEP` | STEP reads as display meshes and the whole-board STEP export, through the OCCT binary. |
| `SwiftiumEditor`, `SwiftiumEditorLibrary`, `SwiftiumEditorSchematic`, `SwiftiumEditorPCB`, `SwiftiumEditorWorkspace` | UI session state without UI frameworks: drafts, presentation, commands and the key router, canvas controllers, the workspace model. |
| `swiftium` | The CLI: JSON and text adapters over Session actions. |
| `SwiftiumPreview` | Quick Look previews (Formats, Derived, Render). |

The editor targets layer as Library, Schematic and PCB on top of `SwiftiumEditor`, with Workspace on top of all four.
They never import SwiftUI, AppKit, UIKit, Metal, QuartzCore, Formats or Render, so their state is testable as plain
package code. Details: [editor targets](../ai-reference/features/editor-targets.md).

### Boundaries the tests enforce

| Rule | Enforced by |
|---|---|
| The app never imports `AltiumFormats`. | `SourceBoundaryTests` (imports and re-exports, recursively). |
| Derived never depends on Formats; Render depends only on Model and Derived. | Package manifest and the import ratchet. |
| The editor targets import no SwiftUI, AppKit, UIKit, Metal, QuartzCore, Formats or Render. The CLI imports no editor target. | `SourceBoundaryTests`. |
| No target gains an import without an approved edit. | `ImportRatchetTests` lists every source target's imports. |

Two known exceptions are frozen, never grown: Model converts images with CoreGraphics/ImageIO, and Session exposes some
Formats types.

## The read path

```mermaid
flowchart LR
    Bytes[File bytes] --> FileIO[FileIO read and grants]
    FileIO --> Container[Container streams]
    Container --> Formats[Formats decode, keep opaque bytes]
    Formats --> Model[Model values]
    Model --> Session[Session versions]
    Session --> Derived[Derived scenes and compile]
    Derived --> Render[Render]
    Render --> Out[Screen, image, PDF]
```

A file is read through FileIO, cut into streams by the container layer and decoded by Formats into Model values; the
decoder keeps the original streams and any bytes it does not understand. Session publishes each document as an
immutable version and builds the derived values (compiled project, PCB and sheet scenes) off the main actor. Render
turns scenes into pixels on screen, CLI images and PDF pages. Every write goes the other way and ends in `SafeWrite`:
see [file preservation](topics/file-preservation.md).

## The edit path

Every change, from any editor or script, follows one pattern: a draft previews on a private copy, acceptance publishes
one immutable version and one undo entry, and derived values rebuild behind the visible ones. Save runs the preserving
writer and its verification before `SafeWrite` publishes the file. The full sequence, history, recovery and control
leases are in [the edit pipeline](topics/edit-pipeline.md).

On a board, every tool (move, place, delete, paste, the ECO apply) produces one `BoardDelta` (changed, added and removed
rows), and the preview, the commit check, the scene patch, the live rule check and the copper pour all consume that
same delta: see [PCB scene](topics/pcb-scene.md), [rule checking](topics/drc.md) and [copper pour](topics/pour-engine.md).

## Where new code goes

| Adding | Goes in |
|---|---|
| Understanding of a new Altium record | `AltiumFormats` decoder and preserving writer; a Model value only for understood fields. |
| PCB primitive behaviour | `SwiftiumModel/PCB/`, then `SwiftiumDerived/PCB/PCBSceneBuilder.swift`. |
| An export | A Session query or runner in `SwiftiumSession/Project/`, a Derived serializer, an injected renderer; the app dialog and the CLI call the same entry. |
| A GUI panel | Views in `Swiftium/<area>/`, UI-free state in the matching `SwiftiumEditor*` target, commands in `SwiftiumEditorWorkspace/Commands/EditorCommand.swift`; the Session API first. |
| A CLI command | `SwiftiumKit/Sources/swiftium/main.swift` and a `*Commands.swift` file, calling the shared Session action. |
| A rule kind | Formats rule reader and constraint writer, Model rule schema, Derived evaluator and checker, the app's rule editor. |

Heavy parsing, scene building and edit preparation run off the main actor and publish immutable results. Model owns
values, Derived owns computations, Session owns orchestration, the app owns views and adapters. Full table:
[architecture (AI doc)](../ai-reference/architecture.md#where-to-add-x).

## Third-party code

| Dependency | Licence | Used for |
|---|---|---|
| System zlib and SQLite | system | Compressed library streams; Local SQLite catalogs. |
| Earcut | ISC | Derived geometry (a dependency of `SwiftiumDerived`). |
| Clipper2 2.0.1 (vendored, unmodified) | BSL-1.0 | Polygon boolean and offset operations for the copper pour. |
| OCCT 7.9.2 (binary) | LGPL with exception | STEP reads and the board STEP export. |
| `ParalaXSwiftUI` | public package | Shared SwiftUI modals, command clusters and theme tokens (app only). |

Every dependency is listed in `THIRD-PARTY-NOTICES.md` and the app's `Swiftium/Resources/ThirdPartyNotices.txt`. A new
dependency needs the maintainer's decision.

## Connections

Only Swiftium's ends are described here.

```mermaid
flowchart LR
    UI[ParalaXSwiftUI package] --> App[Swiftium app]
    App --> Kit[SwiftiumKit]
    CLI[swiftium CLI] --> Kit
    Kit <--> Files[Altium files on disk]
    Kit <--> SQLite[Local SQLite catalogs]
    Kit <--> SQLServer[SQL Server catalogs]
    Kit --> Suppliers[DigiKey and Mouser APIs]
    Kit --> OCCT[OCCT binary]
```

Swiftium requires one package from outside the repository (the shared UI package) and the OCCT binary (built locally, see [setup](setup.md)).
It reads and writes the user's Altium files and component catalogs, and it calls two supplier web APIs for part data.
Scripts reach the same capabilities through the CLI.

| End | Direction | Through | Notes |
|---|---|---|---|
| `ParalaXSwiftUI` (github.com/ParalaXEngineering/ParalaXSwiftUI) | Swiftium requires it | Swift package dependency of the app target | Modals (`ModalShell`), command clusters (`CommandCluster`, `FittingRows`), theme tokens (`ParalaXTheme`). Never copied into the app. |
| Altium Designer files | Reads and writes | `AltiumFormats` behind Session; `SafeWrite` | SchDoc, SchLib, PcbLib, PcbDoc, PrjPcb, OutJob, IntLib, LibPkg; read-only definitions for BomDoc and DbLib. Exact scope per type: [file types](topics/file-preservation.md#what-each-file-type-supports). |
| Project templates (`.PrjTpl` folders) | Reads and writes | Session template APIs | A folder with `template.json` and the files it references; Swiftium's own format. |
| Local SQLite catalogs | Reads and writes | `SQLiteCatalogBackend` | One catalog file per database; each edit commits at once. |
| SQL Server catalogs (live DbLib) | Reads; writes through typed statements | `SwiftiumSQL` and `SQLServerCatalogBackend` | SQL Server login from the DbLib's connection string; encryption required unless allowed, system trust or an explicit certificate pin; no free SQL ever runs. |
| DigiKey and Mouser | Calls out | `SwiftiumSession/Suppliers/` clients | Part search and details by keyword or manufacturer part number; keys from the Keychain; Mouser requests are paced process-wide. |
| `swiftium` CLI | Exposes | `SwiftiumKit/Sources/swiftium/` | Inspection, rendering, exports, editing scripts and JSON output: [API](api.md#cli). |
| Quick Look | Exposes | `SwiftiumPreview` extensions | File previews from Formats, Derived and Render. |

The files Swiftium writes are the same Altium file types; other tools that read those formats are their readers.
Swiftium checks every write by reopening it with its own reader, which is not a claim that other tools accept it.
