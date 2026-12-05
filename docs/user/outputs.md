# Outputs

## Output jobs

An `.OutJob` defines outputs and where they go. Swiftium reads it, edits it (outputs, groups, media, sources, profiles) and runs it. A job with several groups is refused for authoring. A standalone OutJob opens for inspection only.

Supported outputs: schematic print and PDF, project BOM (CSV and XLSX), wire list and JSON netlist, Gerber X2, Excellon drills, Gerber job file, placement CSV, assembly and fabrication drawing PDFs, whole-board STEP.

![Output job editor](img/outputs-1.png)
<!-- capture: an OutJob tab with outputs list and a run result -->

A run applies your draft in one step, checks sources, folders and access, generates the complete set, verifies it, and publishes it or rolls back. An output run with a variant keeps the plain file name. Enabling a print output under a Files target may not survive an Altium save: set the job's target to the PDF or print medium first.

## Single outputs

- Schematic: print or export vector PDF; BOM as CSV; Wire List or JSON netlist.
- PCB: the fabrication dialog exports Gerber, drills and the job file, and shows warnings before **Export Anyway**.

## Fabrication export

Gerber and drill export follow the viewer: what you see is what is exported. Some content is not drawn and a warning names it, for example barcode text, square holes and split planes without a boundary. Check the films in a Gerber viewer before ordering a board that uses such content.

The STEP export writes the board body, its holes and its 3D bodies. It has no copper or silk.
