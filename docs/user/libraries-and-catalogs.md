# Libraries and catalogs

## Library registration

Settings > Libraries lists the libraries Swiftium may use: DbLib, SchLib, PcbLib, IntLib and SQLite catalogs. Register, enable, open, relink or disconnect them there. Disconnecting does not delete files.

Enabled libraries and the current project's libraries feed Place Part.

## Catalogs

A catalog is a table of parts that points at symbols and footprints.

- **Local SQLite**: a file Swiftium can edit.
- **DbLib on SQL Server**: Swiftium connects live to the server with its own client.
- Swiftium reads a DbLib's tables and field mappings without running its provider.
- Each table is read once and kept in memory. It reloads when it changed, after your own edit, or on Refresh.

![Catalog tab with a record table](img/libraries-and-catalogs-1.png)
<!-- capture: a catalog tab, record table with the toolbar record group, sidebar showing tables -->

### Editing records

- On an editable catalog (Local SQLite or a live DbLib), the toolbar has Add (Cmd-N), Edit (Cmd-Return), Duplicate (Cmd-D), Delete and Import from Supplier.
- There is no Save. Each record edit is committed at once, in the file or on the server, and has Undo and Redo.
- A record opens as a component page: check the symbol and footprint, edit values, and take values from DigiKey and Mouser (set up in Settings > Suppliers) as proposals. A batch page updates several records at once.
- On a Mac with Apple Intelligence available, an on-device model suggests field mappings (Settings > Suppliers >
  On-device model).
- A naming convention per library (None, Swiftium or Automatic) governs units and prefixes in column names and values.
- A record with an empty symbol reference shows as broken. An empty footprint does not.
- The record table shows every database column, with the DbLib mapping in the header.

## Place Part

Place Part is a chooser over enabled libraries, project libraries, catalogs and DbLib tables, live or cached. It has filters, grouping and pages. The text, table and unit you choose stay for the window. A catalog part places its symbol with its parameters and footprint link in one undo step.

If a library root is missing or denied, Place Part reports it and still lists what it can read.

## Integrated libraries

An IntLib opens with read-only previews of its components and embedded libraries.

- **Extract Sources** writes the embedded libraries and a `.LibPkg` to a new folder.
- **Edit Original Library** edits an embedded library in place; the IntLib is recompiled.
- A `.LibPkg` project compiles to `<name>.IntLib` in `Project Outputs for <name>/` beside it (**Compile Integrated Library**).
- A compile refuses a parameter name outside Windows-1252. Rename the parameter in the source library.

## Symbol and footprint editors

SchLib and PcbLib files open in library editors: pins, units, metadata, parameters, footprint links and pin mappings for symbols; pads, vias, tracks, arcs, fills, regions, strings, 3D bodies for footprints. Copy and duplicate items within or across libraries. Properties show a live render of the draft.

A footprint pin map holding data Swiftium does not know cannot be edited, so nothing is lost. Edit it in Altium.
