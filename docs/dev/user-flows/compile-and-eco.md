# Compile and send changes to the PCB

**Goal:** compile the project (connectivity and the electrical rules check), compare it with a board, and apply the
differences to the board as one undo step.

**Permission:** a PrjPcb project with a binary PcbDoc; write access to the board's folder to save. A LibPkg project has
no ECO.

User help: [projects and templates](../../user/projects-and-templates.md), [PCB](../../user/pcb.md).

```mermaid
flowchart LR
    Sheets[Sheets] --> Compile[Compiled project and ERC]
    Libraries[Project and installed PcbLibs, catalogs] --> Compile
    Compile --> Compare[Compare with the board]
    Board[Board version] --> Compare
    Compare --> Plan[ECO plan: lines and one board delta]
    Plan --> Popup[Update PCB list]
    Popup -->|Apply N of M| Commit[One Update PCB transaction]
    Commit --> Save[Save: ECO writer and SafeWrite]
```

The compile reads the sheets and checks parts against the project's and installed footprint libraries; footprints
neither has are looked up in the installed catalogs. Comparing that compile with the current board version gives the
ECO lines (components, footprints, designators, parameters, nets, pin connections, classes, pairs) and one board delta
holding every applicable line. The popup shows the lines grouped, with blocked lines and their reasons; Apply commits
the delta as a single undo step named "Update PCB".

| Step | Page or command | Module or service | What is written | Kind |
|---|---|---|---|---|
| Compile | Automatic 300 ms after a sheet edit; `swiftium compile <PrjPcb> --erc` from the CLI | `ProjectSession`, `CompiledProject` (Derived) | Nothing | automatic |
| Electrical rules check | Part of the compile | Project ERC (levels, connection matrix, No ERC markers) | Nothing | deterministic |
| See the findings | Problems popover of a sheet tab (Fatal, Error, Warning; a click selects the object on its sheet); the OutJob editor shows an ERC error count | `EditorShell.problemsList`, `CompiledProject.violations` | Nothing | automatic |
| Change ERC levels or the matrix | Project Properties (navigator context menu), pages Error Reporting and Connection Matrix, Done; CLI `project erc list\|set\|matrix` | `ProjectERCOptionsView`, `replacingERCOptions` | The PrjPcb `[Electrical Rules Check]` section | manual |
| Open Update PCB | Design > Update PCB Document `<file>` (D U), or Design > Import Changes From `<project>` on a board tab (D I) | `EcoModel` (`SwiftiumEditorPCB`) | Nothing | manual |
| Evaluate the plan | Automatic when the popup opens, off the main actor | `ProjectSession.ecoEvaluate`, `EcoDiff.compare` | Nothing | deterministic |
| Look up missing footprints | Automatic | `ProjectSession.ecoCatalog` (installed catalogs) | Nothing | deterministic (live DbLib: external API) |
| Review lines, group by kind or component, show only blocked | Update PCB list | `EcoChangeList` | Nothing | manual |
| Apply | Apply N of M | `ProjectSession.ecoApply` through the full commit check | One "Update PCB" version and undo step | manual |
| Replan when the board moved or the check refused | Automatic | `ProjectSession.replan` | Nothing; the new list waits for another press | automatic |
| Save the board | File > Save | ECO writer, verification, `SafeWrite` | The PcbDoc | manual |

From the CLI, `swiftium eco <PrjPcb> [--pcb <PcbDoc>] [--json]` lists the plan and
`swiftium eco <PrjPcb> --apply --output <new PcbDoc>` applies it to a new file (never in place). Problem lines are not
errors: the command exits 0 and prints them.

Read more: [ECO sync](../../ai-reference/features/eco-sync.md), [ECO placement](../../ai-reference/features/eco-placement.md),
[project ERC](../../ai-reference/features/project-erc.md).
