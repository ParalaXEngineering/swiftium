# Swiftium AI documentation

Scope: the index of the AI reference files. Read for a new feature: [AGENTS](../../AGENTS.md) → this index →
[architecture](architecture.md) → the relevant feature below → [pitfalls](tracking/pitfalls.md). Open a format spec
only when working on its records/fields; do not preload the tree. Further notes (tests, corpus, validation, format bytes) are kept in a private part of the tree that the public repository leaves out.

Implementation, own-reader round trips and native Altium/hardware acceptance are separate claims. Never read `.refs/`
or copyleft implementation; keep licence obligations.

## Start here

| File | Owns |
|---|---|
| [workflow.md](workflow.md) | Swiftium additions to the kit workflow: lanes, tests, merges, perf, batch end. |
| [architecture.md](architecture.md) | Module dependencies, data/edit/PCB pipelines, where to add a feature. |
| [editor-ux.md](editor-ux.md) | Interaction, command placement, Properties and tool contracts. |
| [gui-handoff.md](gui-handoff.md) | App/Session wiring, lifecycle, debug launch hooks, iPad capture commands. |

## Plans

[plans/README.md](plans/README.md): the open-work index ([Windows port](plans/windows-port-plan.md); its evidence in
`plans/windows-port/`).

## Tracking

| File | Owns |
|---|---|
| [known-bugs](tracking/known-bugs.md) | Open B/D defects, next free IDs. |
| [limitations](tracking/limitations.md) | Owner-approved limitations in plain English (not bugs, not raised again), and the one "Out of scope (owner decisions)" list. |
| [deferred](tracking/deferred.md) | Open technical debt, work waiting on a reference run and owner checks (DF IDs). |
| [owner-queue](tracking/owner-queue.md) | Steps only the owner can do, with time and what each unblocks. |
| [pitfalls](tracking/pitfalls.md) | Concrete traps and the checks that prevent recurrence. |

## Features

Each feature owns its supported behavior, APIs/UI, checks, limits, deferrals,
validation IDs and spec pointers.

| File | Feature |
|---|---|
| [bom](features/bom.md) | BOM and ActiveBOM inspection. |
| [eco-sync](features/eco-sync.md) | Project-to-board compare, ECO apply as one undo step, the ECO writer. |
| [eco-placement](features/eco-placement.md) | How an ECO and `pcb place` put a library footprint on a board. |
| [catalog](features/catalog.md) | Catalogs and Place Part queries. |
| [catalog-backends](features/catalog-backends.md) | `CatalogBackend`: SQLite and SQL Server backends, in-memory table snapshots. |
| [catalog-records](features/catalog-records.md) | Catalog tab: browser pages, role bindings, record table, record commands, record editor, Integrated Library. |
| [catalog-naming](features/catalog-naming.md) | Column header grammar, quantity parser, convention detection, naming migration. |
| [editor-targets](features/editor-targets.md) | The `SwiftiumEditor*` targets: UI session state, commands and key router, shell regions, app adapters. |
| [file-io-and-formats](features/file-io-and-formats.md) | File access, preservation and format boundaries. |
| [library-editor](features/library-editor.md) | Symbol and footprint creation/editing. |
| [library-suppliers](features/library-suppliers.md) | Supplier clients, Import from Supplier, Add Component sheet, component and batch pages. |
| [library-settings-and-db](features/library-settings-and-db.md) | Library registration, settings and database sources. |
| [shared-ui](features/shared-ui.md) | The `ParalaXSwiftUI` package in the app (modals, clusters, theme) and the restyle. |
| [outjob-and-outputs](features/outjob-and-outputs.md) | Output-job authoring, generation and export refusals. |
| [pcb-constraints](features/pcb-constraints.md) | Supported constraints, layer stack and impedance. |
| [pcb-drc](features/pcb-drc.md) | Supported PCB rule checks and draft Test. |
| [pcb-drc-kinds](features/pcb-drc-kinds.md) | Unary and binary rule kinds beyond Clearance and Width. |
| [pcb-drc-kinds2](features/pcb-drc-kinds2.md) | Net-length, plane, connection, creepage, SMD, acute-angle, layer and room kinds. |
| [pcb-drc-live](features/pcb-drc-live.md) | DRC per board version, advanced per edit; markers, status, drag preview, ratsnest. |
| [pcb-drc-gpu](features/pcb-drc-gpu.md) | Opt-in GPU path of the full DRC pass, precision rule, fallback. |
| [pcb-drc-view](features/pcb-drc-view.md) | Rule Violations sidebar, violation strip, status bar capsule and clue toggle. |
| [pcb-editing](features/pcb-editing.md) | PCB primitive property edits (existing primitives). |
| [pcb-editing-shapes](features/pcb-editing-shapes.md) | Properties edits of polygons, board texts, regions and dimensions; record resizing. |
| [pcb-edit-controller](features/pcb-edit-controller.md) | Canvas editing: select, move, snap, drag, Delete/Rotate/Copy/Paste, polygon editing. |
| [pcb-placement-tools](features/pcb-placement-tools.md) | Placement tools, CLI `pcb place`, route head, connected drag, board status bar. |
| [pcb-structural-writer](features/pcb-structural-writer.md) | Added/removed rows on save, `PcbEdit.delta`, CLI `pcb add|delete|move`, commit check, save rebase. |
| [pcb-pour](features/pcb-pour.md) | Copper pour engine: Clipper2 polygon ops (R1), repour steps. |
| [pcb-pour-session](features/pcb-pour-session.md) | When pours repour and how: per-delta trigger, undo join, Repour Selected/All, CLI `pcb repour`. |
| [pcb-scene](features/pcb-scene.md) | PCB scene reload after edits, changed object IDs, net highlight and writer preflight cost. |
| [pcb-rule-editor](features/pcb-rule-editor.md) | Query language, rule fields and editor. |
| [pcb-viewing](features/pcb-viewing.md) | PCB scenes, layers, text, 3D and STEP. |
| [project-and-workspace](features/project-and-workspace.md) | Projects, variants, compile and workspace. |
| [project-erc](features/project-erc.md) | Compile ERC: levels, TypeN keys, connection matrix, No ERC markers. |
| [project-creation](features/project-creation.md) | Creating a project from a `.PrjTpl`: Session API, CLI, Create Project dialog. |
| [project-templates](features/project-templates.md) | Project templates (`.PrjTpl`): checks, CLI and the template tab (navigator, pages, toolbar, New Project). |
| [template-sheet-content](features/template-sheet-content.md) | Default-page content, `.SchDot` title block generator, sheet templates. |
| [template-boards](features/template-boards.md) | `.stackup` files, template stackup list, board generator. |
| [template-app](features/template-app.md) | A `.PrjTpl` open as a workspace tab: navigator, pages, bottom bar. |
| [schematic-editing](features/schematic-editing.md) | Sheet edits, tools and preserving writes. |
| [schematic-viewing](features/schematic-viewing.md) | Sheet rendering, text, images and PDF. |
| [session-and-control](features/session-and-control.md) | Canonical sessions, history, authority, close, recovery and the script API. |

## References (on demand)

| Location | Use |
|---|---|
| [references/sql-client.md](references/sql-client.md) | MS-TDS protocol (reads, typed prior-image-checked writes), trust, refusals. |
