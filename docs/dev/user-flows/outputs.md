# Generate outputs from an output job

**Goal:** author an OutJob (which outputs, which media, which folders) and generate the complete output set: schematic
PDFs, BOM CSV/XLSX, wire lists, Gerber X2 and Excellon, placement files, board drawings, a whole-board STEP.

**Permission:** write access to every output folder the job names; a folder outside the project needs its own grant.

User help: [outputs](../../user/outputs.md).

```mermaid
sequenceDiagram
    actor User
    participant Editor as OutJob tab (OutputsModel)
    participant Run as OutputJobRun
    participant Gen as Generators
    participant Disk as SafeWrite
    User->>Editor: edit outputs and media, Apply
    User->>Editor: Run
    Editor->>Run: drain queued edits, plan exact versions
    Run->>Run: preflight sources, grants, folders
    Run->>Gen: scenes, BOM, netlist, fabrication, STEP
    Gen-->>Run: every file of the set
    Run->>Disk: stage the set with SHA-256, verify
    Disk-->>Editor: published, or rolled back
```

A draft applies in one transaction. A run first lets queued edits land, then binds the exact document versions it will
read, so unsaved edits are part of the output. Preflight checks sources, grants and folders before anything is
generated. The whole set is staged and verified, then published together; a failure or cancel publishes nothing.

| Step | Page or command | Module or service | What is written | Kind |
|---|---|---|---|---|
| Create an output job | New Output Job (PrjPcb projects only) | `OutputJobCreation` | A generated single-group OutJob added to the project | manual |
| Edit outputs, media, folders, profiles | OutJob tab | `OutputJobEditingSession`, `OutputJobEdit` | Draft only | manual |
| Apply the draft | Apply | `OutputJobEditingSession` | New OutJob version, one undo step | manual |
| Save the job | File > Save | OutJob preserving writer, `SafeWrite` | The OutJob | manual |
| Run, preview or check | Run / Preview / Check | `OutputJobRun` (Session) | Nothing yet | manual |
| Plan exact versions | Automatic | `OutputJobRun` | Nothing | deterministic |
| Preflight | Automatic | `OutputJobRun` | Nothing; a refusal names the first ten unrelated or obsolete files and deletes none | deterministic |
| Generate | Automatic | PDF renderer (injected), BOM and netlist writers, `PCBFabrication` and `GerberWriter`, STEP writer (injected) | Staged files | deterministic |
| Publish the set | Automatic | `SafeWrite` | Every output file, or none | deterministic |
| Show status | Automatic | Status of bytes and inputs | Nothing; a changed source marks the output stale | deterministic |

Fabrication refuses only what a file cannot hold (an import error, an invalid name or origin, a missing outline,
coordinates that cannot be encoded, a corrupt source); a scene issue becomes a warning. The same generators run from the
CLI (`outjob ... run`, `render --output`, `gerber`, `netlist`, `pickplace`, `pcb export-step`).

Read more: [output jobs and outputs](../../ai-reference/features/outjob-and-outputs.md), [BOM](../../ai-reference/features/bom.md).
