# PCB

Swiftium views binary and ASCII boards, and edits supported parts of binary boards. It is not a complete layout editor.

![Board in 2D with the layer rail](img/pcb-1.png)
<!-- capture: a board in 2D with net names, layer controls and the status bar -->

## View

- 2D with pad stacks, saved pours, masks, paste, dimensions and special strings. Net names show sparsely on current-layer copper.
- 3D: orbit, zoom, pan, explode, layer visibility, embedded STEP bodies loaded progressively. Paste is not drawn in 3D.
- Layer sets, current layer, single-layer mode, palettes and board flip are view state: they never reach the file.
- Nets, Constraint Manager (By Object or By Rule), layer stack and impedance views.

## Edit

Edits save through Swiftium's checked writer.

- Select, move, rotate, copy, cut, paste and delete components and primitives; place tracks, vias, pads, fills, regions and texts; edit polygons; define the board shape from selected tracks and arcs.
- Edit primitive properties, layer stack properties, impedance-profile inputs and design rules (fields, scope, priority, enable, duplicate, delete).
- On copper, Tab steps through connected copper (Shift-Tab back). It does not cross internal planes.
- A component on a board with custom-shape pads cannot be moved, flipped or rotated.
- A multi-selection's Properties is read-only unless it is free tracks, arcs, vias or fills of one kind.
- ASCII boards save unchanged only.

## Rules

Rules are edited in the rule editor: query text with autocomplete, name finders and a Function menu, live match counts, Show on PCB, and a test of the draft rule. The higher-priority rule always decides.

Apostrophes in names that a rule query must match are refused.

## Design rule check

- Checks run live while you edit. **Tools > Design Rule Check** (`T D`) runs a full pass and reports in the status bar.
- Swiftium checks 29 rule kinds. Any other kind shows "Not checked". A check that could not be complete is marked Partial.
- The Rule Violations sidebar (View > Rule Violations, or the violation count in the status bar) lists violations by rule with search and filters. Previous and Next (Cmd-' and Shift-Cmd-') step through them; the strip shows the rule, scope and measured value.
- Waive and Unwaive a violation from the strip or the row menu. Exit with Shift-Cmd-E.
- Bubbles on the canvas cluster nearby violations; click one to focus it, or a group to zoom. The eye button in the status bar hides them.

![Rule Violations sidebar and strip](img/pcb-2.png)
<!-- capture: board with the Rule Violations sidebar open and one violation focused in the bottom strip -->

## Polygon pours

**Tools > Polygon Pours > Repour Selected** (`T G R`) and **Repour All** (`T G A`). Swiftium's rebuild of the pour always replaces the stored copper. Pours also repour when an edit changes them, as one undo step with the edit. After an outline change, repour.

## Schematic to board

The ECO popup compares the schematic with the board: net changes, new parts, footprint changes, component classes and removals. Applying it is one undo step. Components without a unique ID get a Relink, or are listed as PCB-only.
