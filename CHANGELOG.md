# Changelog

All notable changes to Swiftium are listed here, newest first. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions are `0.1.N`, one number per release.

## [0.1.0] - 2026-12-05

First public release, for macOS 15 or later on Apple silicon. Swiftium reads and writes Altium Designer files directly, so a
project can move between Swiftium and Altium without conversion.

### Added

- Projects and schematics: open, create and edit projects and schematic sheets, with hierarchy, annotation, net and
  connectivity checks, and project templates.
- Libraries and catalogs: schematic, PCB and integrated libraries, and component catalogs backed by database tables or SQL
  Server, with search, placement and part management.
- PCB: open, view and edit boards, with layer stacks, footprints, tracks, vias, polygons, rooms and design rules, saved back
  to the Altium file format.
- Design rule checks: a rule engine covering the common electrical, routing, manufacturing and placement rules, with
  per-rule priorities and a violations panel.
- Polygon pours: pour and repour copper areas, with shelved pours read and kept.
- Engineering change orders: compare the schematic with the board, review the changes and apply them to the board.
- Outputs: Gerber and drill, pick and place, bill of materials, schematic and PCB PDF, netlist and output jobs, with
  manufacturer profiles for fabrication.
- 3D and STEP: a 3D board view and STEP import and export of component bodies and the board.
- A command-line tool, `swiftium`, to inspect projects, run checks and produce outputs without the app.
