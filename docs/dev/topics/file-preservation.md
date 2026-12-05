# File preservation and SafeWrite

Swiftium edits the user's Altium files in place, so two guarantees matter more than any feature: what it does not
understand survives a save untouched, and a save either publishes verified bytes or leaves the old file unchanged.

## What each file type supports

| File type | Read | Write |
|---|---|---|
| SchDoc (binary) | full | generated creation; preserving supported edits |
| SchDoc (ASCII) | view only | never |
| SchLib, PcbLib (binary) | full | generated creation; preserving supported edits |
| PrjPcb | full | generated creation; preserving supported edits |
| PcbDoc (binary) | full | generated creation (a new board); preserving edits: primitives, components (add, remove, move, flip, parameters), nets, classes, polygons and pour, board shape, rules and stack, schematic ECO, footprint placement |
| PcbDoc (ASCII) | a read subset | unchanged save only |
| OutJob | full | generated single-group job; preserving output, group, medium, source and profile edits |
| IntLib | full | compiled anew from SchLib/PcbLib sources or a LibPkg; edited in place through its embedded libraries (recompiled) |
| LibPkg | as a project | adding and removing SchLib or PcbLib members |
| PvLib | through a project template's via templates | through via templates |
| BomDoc | full | preserving edits of currency, production quantity and the manual and default solution per line; never created |
| DbLib | full | preserving edits of the field mapping, connection and table settings (DbLib editor, `dblib-edit`); never created |
| PCBDwf | identity only | never |

## Layers

```mermaid
flowchart TD
    Session[Session: versions and saves] --> Formats[Formats: readers and preserving writers]
    Formats --> Container[Container: compound-file streams]
    Formats --> Model[Model: understood values]
    Session --> FileIO[FileIO: SafeWrite and FileAccess]
    Container --> FileIO
```

Formats owns the readers and writers; the container layer owns the compound-file structure; Model holds only the
values Swiftium understands. FileIO is the lowest layer: it owns the one `SafeWrite` and all security-scoped file
access, and Session re-exports it so its clients need no extra import. The app never imports Formats.

## How bytes survive

- Exact integer ticks and fractions, opaque bytes, key spelling and order, missing versus explicit fields, twin
  representations and dependent side tables either survive a save or make the edit refuse.
- A compound-file rebuild keeps every untouched stream; only changed bytes are rewritten.
- Generated files (new sheets, libraries, projects, OutJobs) are built from Swiftium's own records, with no shipped seed
  files.
- Before publication, the writer's output is reopened by Swiftium's own reader and compared with the intended
  content; a field the writer would drop fails that check, so the save refuses.

## A save, step by step

```mermaid
sequenceDiagram
    participant Session as EditingSession
    participant Writer as Preserving writer
    participant Safe as SafeWrite
    participant Disk as File system
    Session->>Session: reauthorize, check destination and disk conflicts
    Session->>Writer: saved bytes of the current version
    Writer-->>Session: bytes, verified by reopening
    Session->>Safe: commit (one coordinated write)
    Safe->>Disk: stage, synchronize, verify
    Safe->>Disk: atomic replace, or backup + journal + in-place overwrite
    Safe-->>Session: published, or refused with nothing changed
```

The session rechecks authority and looks for changes on disk after its last read of the file, then asks the preserving
writer for bytes and verifies them. `SafeWrite` runs the commit inside one coordinated write, so cooperating writers
(Finder, iCloud, other apps' file presenters) wait. It stages and synchronizes the new bytes, then replaces the file
atomically; when only a file-level grant is held (the iPad case), it keeps a synchronized private backup and a locked
journal and overwrites in place.

## Interrupted saves

A journal stays until the in-place write is decided. If the app dies in between, the next open of that file (from any
Session open path) refuses with `InterruptedSave` and the user chooses Restore Backup or Keep File; nothing is restored
silently. While the decision is pending every publication to that file also refuses, so a later save can never bury the
backup. The CLI never writes in place: its saves refuse when the folder cannot be written.

## Limits

Uncoordinated writers can still race the final rename. A volume without atomic exclusive or swap renames refuses the
save. There is no universal atomicity, compare-and-swap or power-loss promise, and reopening with Swiftium's own reader
is not proof that another tool accepts the file.

Read more: [file I/O and formats](../../ai-reference/features/file-io-and-formats.md),
[pitfalls: writers and formats](../../ai-reference/tracking/pitfalls.md#writers-and-formats).
