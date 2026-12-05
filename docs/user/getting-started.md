# Getting started

## Install

Swiftium for Mac is distributed outside the Mac App Store (Developer ID): download it from the Swiftium releases page on GitHub.

## Launch

Swiftium does not reopen the previous workspace at launch. With nothing open, the window shows "No Document Open" with **Open...** and the recent items list. There is no other start page.

![Empty window right after launch](img/getting-started-1.png)
<!-- capture: the empty window right after launch, showing No Document Open and Open...; the recent items list is empty in this shot -->

## Open a project or a file

- **File > Open**, drag and drop, or a recent item.
- Open a whole project (`.PrjPcb`) or a single file: `.SchDoc`, `.PcbDoc`, `.SchLib`, `.PcbLib`, `.IntLib`, `.BomDoc`, `.OutJob`, `.DbLib`. A `.LibPkg` opens as a project of libraries.
- Open Recent and the empty window share ten recent items. A missing item is shown by name, greyed out and can be removed from the list.

What Swiftium can write depends on the file type:

| File | Opens | Saves |
|---|---|---|
| Binary `.SchDoc`, `.SchLib`, `.PcbLib`, `.PrjPcb` | yes | yes |
| ASCII `.SchDoc` | read-only | no |
| Binary `.PcbDoc` | yes | yes, for the supported edits: see [PCB](pcb.md) |
| ASCII `.PcbDoc` | supported subset | unchanged save only |
| `.OutJob` | yes | yes |
| `.IntLib` | yes | edited in place through its embedded libraries, or compiled anew from sources |
| `.BomDoc` | yes | edits to currency, production quantity and solutions are saved; Swiftium never creates one |
| `.DbLib` | yes | edits to field mappings, connection and table settings are saved, or saved as a new copy; Swiftium never creates one |

Fields that Swiftium shows read-only keep what the file stores.

## File access

- macOS asks once for each protected location (Documents, Desktop, Downloads, network volumes). Project folders are then writable.
- A library whose folder access is stale says "Library folder access needs relinking": pick the folder again.
- Supplier credentials are kept in the macOS Keychain, never in a file, and are never shown back.

## Settings

Open **Swiftium > Settings** (Cmd-comma).

- **Libraries**: register, enable, open, relink or disconnect libraries and catalogs (see [Libraries and catalogs](libraries-and-catalogs.md)).
- **Display**: PCB palette, PCB net names on or off, schematic theme. A theme never changes the file. A stored colour is kept; a theme replaces only Altium's default colour.
- **Editor**: units and snap grids for new tabs, default sheet template and size, default mask expansions, repour after modification, rotation step, GPU options.
- **Projects**: the project templates folder and the default project parameters (applied to new projects only).
- **Suppliers**: DigiKey and Mouser access for catalog records (see [Libraries and catalogs](libraries-and-catalogs.md)).

See also [Keyboard](keyboard.md).
