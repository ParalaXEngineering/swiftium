# Projects and templates

## New Project

**File > New Project** opens Choose a template. Pick a template and use **Create Project**. The dialog lists what will be created before you confirm.

A created project folder can contain the project, sheets, sheet templates, libraries, a board, a stackup, rule files, output jobs, a via library and, if you ask, a git repository.

![Create Project dialog](img/projects-and-templates-1.png)
<!-- capture: Create Project dialog with the Will be created list -->

Template details:

- A template (`.PrjTpl`) opens as a tab with its pages in the navigator.
- With a board chosen, the template's rule files are merged into it. A failed import refuses the whole creation.
- A stackup without impedance profiles does not carry its copper weight into a generated board.
- A template `.stackup` cannot re-enable an impedance line that was disabled: re-enable it in Altium's Layer Stack Manager.

## Sheets and project documents

- **File > New Schematic Sheet** adds a sheet to the project in front. Swiftium asks for a folder when none is open or the project folder is not writable yet.
- **Add Schematic...** on a project's Schematics group does the same.
- **Rename...** on a sheet row renames the file, the project entry and every sheet symbol that names it. It is one file operation with no undo; rename back to revert. Save pending edits first.
- Edit project parameters, sheet size, orientation and template from the project summary.

## Variants

The Variants tab creates, renames, duplicates and deletes variants, and edits fitting, alternate parts and parameter variations. Sort the table by any column except Base. A variant name containing `|` is refused: rename it.

## Library projects

A `.LibPkg` opens as a project of SchLib and PcbLib members. Project Properties, Variants, parameters, output jobs and ECO are not available for it.
