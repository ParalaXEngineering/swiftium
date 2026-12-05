# Schematic

Schematic editing covers binary `.SchDoc` and `.SchLib`. ASCII `.SchDoc` opens read-only.

![Schematic sheet with Properties open](img/schematic-1.png)
<!-- capture: a sheet with a component selected and the Properties modal open -->

## Placing

- **Place Part** (`P P`) opens a chooser over the enabled Settings libraries, project libraries and catalogs. See [Libraries and catalogs](libraries-and-catalogs.md).
- A multi-part symbol places its next part on each click (U1A, U1B, U2A). Properties switch a placed part to another part or display mode.
- Tools repeat until you leave them. One-point objects follow the pointer; boxes and images take two corners; ports take two clicks (end, then length).
- New objects save Altium's defaults. Generated geometry starts on the 100 mil grid.
- Images: PNG, JPEG or BMP, embedded or linked, up to 16 MiB and 8192 pixels on a side. Transparency is flattened onto white.

## Editing

- Properties open from Tab or double-click. Values accept units. An edit that Swiftium cannot write safely is refused with a reason, and read-only fields show why.
- Several objects edit together. Align, distribute, snap to grid and Measure are available. Measure never changes anything.
- A gesture is one undo step. Cancel changes nothing.
- Wire joints must lie exactly on the wire's line. Snap the wire to the grid first if an edit is refused.
- **Update from library** shows a preview of what changes, then updates every part with that library code on every project sheet.
- **Annotate** and reset numbering run through a preview and respect locks and multi-part packages.
- Find and replace works across sheets, and component parameters can be edited in bulk.
- Sheet symbol entries can be synchronised with the child sheet's ports.

## Compile, ERC and probes

- Compile builds hierarchical nets, buses, harnesses and channels. ERC uses the project's ERC settings (error levels, connection matrix, No ERC markers). A new Swiftium check starts at Warning; change the level in the project's ERC settings.
- Net Probe and Component Design Probe follow a net or a component across sheets and board. Where a destination is unavailable, the command is disabled with a reason.
- Variants change how sheets, BOM and 3D appear; pick one from its card or the picker.
