# Script Swiftium from the command line

**Goal:** inspect, render, export and edit Altium files from scripts with the `swiftium` CLI, getting the same results
and the same refusals as the app.

**Permission:** read access to the files; write access to the output path or, for an in-place save, to the file's
folder. A live DbLib needs its SQL Server login, as in the app; the CLI has no installed library registry for ECO
footprint lookups (`eco`, `eco-scratch`).

User help: none; the commands are listed in [API](../api.md#cli).

```mermaid
sequenceDiagram
    actor Dev as Developer
    participant CLI as swiftium
    participant Session as Session
    participant Disk as SafeWrite
    Dev->>CLI: swiftium <verb> <file> [--json]
    CLI->>Session: open the document (checked read)
    alt inspection or export
        Session-->>CLI: facts, scene, generated files
    else editing script
        CLI->>Session: acquire a control lease
        CLI->>Session: steps, grouped into one transaction
        Session-->>CLI: results, refusals
        CLI->>Disk: explicit save in place, or --output copy
    end
    CLI-->>Dev: text or JSON, exit code
```

The CLI is a client of the same Session actions as the app, so there is no second parser or writer. Inspection and
export verbs read and print. An editing verb or script takes a control lease on the document before it changes
anything, groups consecutive compatible steps into one undo transaction and saves only when told to.

| Step | Page or command | Module or service | What is written | Kind |
|---|---|---|---|---|
| Build the CLI | `swift build -c release --show-bin-path` in `SwiftiumKit/` | SwiftPM | The `swiftium` binary | manual |
| Run an inspection verb | For example `swiftium drc <PcbDoc> --json`, `swiftium eco <PrjPcb>` | `SwiftiumKit/Sources/swiftium/`, Session | Nothing | manual |
| Open and check the file | Automatic | Session checked read; an interrupted save refuses with the `recover-save` command to run | Nothing | deterministic |
| Acquire a lease | Automatic for editing verbs | `ControlAuthority`, `ControlLease` | Nothing | automatic |
| Run the steps | `sheet-script`, `library-script`, `catalog-script`, `pcb set`, `pcb place`, `rules set` and others | Session placement, interaction and property APIs | New versions in memory | manual |
| Group into one transaction | Automatic for consecutive compatible nonempty steps | Session command arrays | One undo entry | deterministic |
| Save | An explicit save step, or `--output <new file>` | Preserving writer, verification, `SafeWrite` (no in-place fallback in the CLI) | The file, or a new file | manual |
| Read the result | Text, or JSON with `--json` | CLI adapters | Nothing | manual |

Coordinates are exact ticks (10,000 per mil); without a snap or grid the input is kept as given, and an explicit snap
defaults to 100 mil. A save whose folder cannot be written refuses (`SafeWrite.InPlaceDisabled`) instead of overwriting
in place. The rule verbs exit 64 on an argument error and 1 on a refusal.

Read more: [script API parity](../../ai-reference/features/session-and-control.md#script-api-parity).
