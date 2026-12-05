# Workspace and commands

## Navigator and tabs

- The navigator lists each open project with its sheets, boards, libraries, variants and nets. Library items live in the navigator too. Nets groups start folded.
- Every document opens in a tab. The same document in several tabs or windows shares one edit session, so an edit shows everywhere and Undo is shared.
- A project template (`.PrjTpl`) opens as a tab with its own navigator section, never as a dialog.

![Navigator, tabs and bottom bar](img/workspace-and-commands-1.png)
<!-- capture: window with navigator, two tabs, canvas, bottom-right command cluster and status bar (the shot has no labels) -->

## Where controls are

| Place | Holds |
|---|---|
| Mac menu bar | Every command. A command that cannot work is not shown. |
| Top bar | View and status settings: Place, Grid, Units, Display Mode, Selection Filter, 2D/3D, Problems |
| Bottom bar | Information about the selection (identity, properties, parameters, links) |
| Bottom-right cluster | Up to six frequent actions for the current view and selection |
| Status bar | Cursor X/Y, grid step and zoom, and the current message. The grid/zoom button opens Grid and Snap |

One command registry feeds menus, letter popups, toolbar and clusters, so they always agree.

## Keys

- Altium's Ctrl is Command, Alt is Option. Plain-letter sequences stay letters, and macOS shortcuts win on conflict.
- Pressing a plain letter on the canvas opens that menu's popup with the accelerator letter underlined. The next letter runs the item. Esc closes the popup.
- One Esc leaves a tool for Select. A right-click ends the current object and keeps the tool.
- Measure is `R M` or Control-M (Command-M stays Minimize).
- Tab opens Properties, also while placing. On PCB copper, Tab steps through connected copper instead; Return opens Properties.
- Cmd-G: Grid and Snap. Cmd-F with a selection: Find Similar.
- More shortcuts: [Keyboard](keyboard.md).

![Letter popup on the canvas](img/workspace-and-commands-2.png)
<!-- capture: canvas after pressing P, the Place popup with underlined accelerators -->

## Mouse

- A press on an unselected object selects and drags it.
- Empty drag draws a selection rectangle: left-to-right encloses, right-to-left crosses. Shift adds.
- Scroll wheel and right drag pan. Hold right, press left and drag vertically to zoom; zoom keeps the point under the pointer.
- Clicking on an object's drawn ink selects the top object at once. Elsewhere, a chooser under the click lists the overlapping candidates.
- Option-drag detaches supported schematic geometry from its connections. Space during a drag turns the dragged objects a quarter counterclockwise.
