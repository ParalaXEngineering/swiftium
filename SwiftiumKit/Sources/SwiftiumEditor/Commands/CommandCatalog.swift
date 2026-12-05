import Foundation
import SwiftiumSession

/// The command table's data (ids, titles, icons, shortcuts, canvas letters, submenus) in table order; `EditorCommand` adds
/// availability, enablement and the action, finding its data by id.
public enum CommandCatalog {
    /// Every static entry (not the recent documents or the grid steps, which follow the app's lists), in table order.
    public static let all: [CommandInfo] = file + [recentClear] + edit + SelectionArrangement.allCases.map(arrange) + report + view + [gridEditor]
        + place.map(\.info) + design + tools + touch
    private static let byID = Dictionary(all.map { ($0.id, $0) }) { first, _ in first }
    /// A static entry by id.
    public static subscript(id: String) -> CommandInfo? { byID[id] }

    /// File: New, Open, Close, Save, Export, Print (and the project template tab's commands).
    public static let file: [CommandInfo] = [
        .init(id: "new-sheet", title: "New Schematic Sheet…", icon: "doc.badge.plus", section: .open),
        .init(id: "new-outjob", title: "New Output Job…", icon: "doc.badge.plus", section: .open),
        .init(id: "new-schlib", title: "New Schematic Library…", icon: "doc.badge.plus", section: .open),
        .init(id: "new-pcblib", title: "New PCB Library…", icon: "doc.badge.plus", section: .open),
        .init(id: "new-project", title: "New Project…", icon: "folder.badge.plus", section: .open),
        .init(id: "template.check", title: "Check Template", icon: "checkmark.shield", section: .file),
        .init(id: "template.duplicate", title: "Duplicate Template…", icon: "plus.square.on.square", section: .file),
        .init(id: "template.create-project", title: "Create Project…", icon: "folder.badge.plus", section: .file),
        // An IntLib tab's Extract Sources (Altium's Library > Extract Sources).
        .init(id: "catalog.extractSources", title: "Extract Sources…", icon: "shippingbox.and.arrow.backward", section: .file),
        // A LibPkg project's Compile Integrated Library (Altium's Project menu).
        .init(id: "project.compileIntLib", title: "Compile Integrated Library", icon: "shippingbox", section: .file),
        .init(id: "open", title: "Open…", icon: "folder", section: .open, shortcut: .init("o")),
        .init(id: "closeTab", title: "Close Tab", icon: "xmark", section: .file, shortcut: .init("w")),
        .init(id: "closeWindow", title: "Close Window", icon: "macwindow", section: .file, shortcut: .init("w", modifiers: [.command, .shift])),
        .init(id: "closeProject", title: "Close Project", icon: "xmark", section: .file),
        .init(id: "save", title: "Save", icon: "square.and.arrow.down", section: .file, shortcut: .init("s")),
        .init(id: "saveCopy", title: "Save a Copy As…", icon: "doc.on.doc", section: .file),
        .init(id: "exportPDF", title: "Export PDF…", icon: "square.and.arrow.up", section: .file),
        .init(id: "exportFabrication", title: "Fabrication outputs…", icon: "sw.fabrication-outputs", section: .file, submenu: "Export"),
        .init(id: "exportView", title: "Export View as PDF/SVG…", icon: "sw.export", section: .file, submenu: "Export"),
        .init(id: "print", title: "Print…", icon: "printer", section: .file, shortcut: .init("p")),
        .init(id: "grantSaveFolder", title: "Grant Save Folder…", icon: "folder.badge.plus", section: .file),
    ]
    /// Edit: history, Find, Duplicate, the canvas keys and the cluster's part, sheet, library and variant actions.
    public static let edit: [CommandInfo] = [
        .init(id: "undo", title: "Undo", icon: "arrow.uturn.backward", section: .history, shortcut: .init("z")),
        .init(id: "redo", title: "Redo", icon: "arrow.uturn.forward", section: .history, shortcut: .init("z", modifiers: [.command, .shift])),
        .init(id: "find-similar", title: "Find…", icon: "magnifyingglass", section: .edit, shortcut: .init("f")),
        .init(id: "project-find", title: "Find in Project…", icon: "text.magnifyingglass", section: .edit, shortcut: .init("f", modifiers: [.command, .option])),
        .init(id: "project-replace", title: "Replace…", icon: "text.magnifyingglass", section: .edit, shortcut: .init("f", modifiers: [.command, .shift])),
        .init(id: "show-in-design", title: "Show in Design…", icon: "rectangle.3.group", section: .edit),
        .init(id: "duplicate", title: "Duplicate", icon: "doc.on.doc", section: .edit, shortcut: .init("d")),
        .init(id: "pasteSpecial", title: "Paste Special…", icon: "doc.on.clipboard", section: .edit, shortcut: .init("v", modifiers: [.command, .option])),
        .init(id: "delete", title: "Delete", icon: "trash", section: .system, sequence: "\u{7F}"),
        .init(id: "rotate", title: "Rotate Selection", icon: "rotate.left", section: .edit, sequence: " "),
        .init(id: "pcbPropertiesReturn", title: "Properties…", icon: "slider.horizontal.3", section: .system, sequence: "⏎"),
        .init(id: "connectedCopper", title: "Select Connected Copper", icon: "point.3.connected.trianglepath.dotted", section: .edit, sequence: "\t"),
        .init(id: "connectedCopperBack", title: "Previous Connected Copper", icon: "point.3.connected.trianglepath.dotted", section: .edit, sequence: "⇧\t"),
        .init(id: "clearFilter", title: "Clear", icon: "xmark.circle", section: .edit, sequence: "⇧C"),
        .init(id: "properties", title: "Properties…", icon: "slider.horizontal.3", section: .edit, sequence: "\t"),
        .init(id: "info", title: "More Info…", icon: "info.circle", section: .edit, shortcut: .init("i")),
        .init(id: "partPins", title: "Pins…", icon: "sw.pin", section: .edit, submenu: "Part Properties"),
        .init(id: "partParameters", title: "Parameters…", icon: "sw.parameters", section: .edit, submenu: "Part Properties"),
        .init(id: "partVariants", title: "Variants…", icon: "sw.variant", section: .edit, submenu: "Part Properties"),
        .init(id: "projectProperties", title: "Project Properties…", icon: "sw.project", section: .file),
        .init(id: "variantManager", title: "Variant Manager", icon: "sw.variant", section: .file),
        .init(id: "openSheet", title: "Open Sheet", icon: "arrow.up.forward.square", section: .edit),
        .init(id: "sheetProperties", title: "Sheet Properties…", icon: "doc.badge.gearshape", section: .edit),
        .init(id: "componentProperties", title: "Component Properties…", icon: "sw.symbol", section: .edit),
        .init(id: "footprintProperties", title: "Footprint Properties…", icon: "sw.footprint", section: .edit),
        .init(id: "variant.fit", title: "Fitted", icon: "checkmark.square", section: .edit, submenu: "Variant"),
        .init(id: "variant.unfit", title: "Not Fitted", icon: "square.slash", section: .edit, submenu: "Variant"),
        .init(id: "variant.alternate", title: "Alternate Part…", icon: "arrow.triangle.swap", section: .edit, submenu: "Variant"),
        .init(id: "variant.parameters", title: "Parameter Variations…", icon: "sw.parameters", section: .edit, submenu: "Variant"),
        .init(id: "variant.new", title: "New Variant…", icon: "plus", section: .edit, submenu: "Variant"),
        .init(id: "variant.rename", title: "Rename Variant…", icon: "pencil", section: .edit, submenu: "Variant"),
        .init(id: "variant.duplicate", title: "Duplicate Variant…", icon: "doc.on.doc", section: .edit, submenu: "Variant"),
        .init(id: "variant.delete", title: "Delete Variant", icon: "trash", section: .edit, submenu: "Variant"),
    ]
    /// Reports.
    public static let report: [CommandInfo] = [
        .init(id: "measure", title: "Measure", icon: "ruler", section: .report, shortcut: .init("m", modifiers: .control), sequence: "RM"),
    ]
    /// View: zoom, grid and snap, units, layers, 2D/3D, and a catalog tab's record commands.
    public static let view: [CommandInfo] = [
        .init(id: "zoomIn", title: "Zoom In", icon: "plus.magnifyingglass", section: .view, shortcut: .init("=")),
        .init(id: "zoomOut", title: "Zoom Out", icon: "minus.magnifyingglass", section: .view, shortcut: .init("-")),
        .init(id: "fit", title: "Fit", icon: "arrow.up.left.and.down.right.magnifyingglass", section: .view, shortcut: .init("0"), sequence: "VF"),
        .init(id: "zoomSelection", title: "Zoom to Selection", icon: "viewfinder", section: .view, shortcut: .init("0", modifiers: [.command, .shift])),
        // drc-view: the Rule Violations sidebar and its strip's cluster (board 2D tab).
        .init(id: "ruleViolations", title: "Rule Violations", icon: "exclamationmark.triangle", section: .view),
        .init(id: "drc.previous", title: "Previous Violation", icon: "chevron.left", section: .view, shortcut: .init("'", modifiers: [.command, .shift])),
        .init(id: "drc.next", title: "Next Violation", icon: "chevron.right", section: .view, shortcut: .init("'", modifiers: .command)),
        .init(id: "drc.zoom", title: "Zoom to It", icon: "viewfinder", section: .view),
        .init(id: "drc.waive", title: "Waive", icon: "checkmark.shield", section: .view),
        .init(id: "drc.unwaive", title: "Unwaive", icon: "shield.slash", section: .view),
        .init(id: "drc.copy", title: "Copy Report", icon: "doc.on.doc", section: .view),
        .init(id: "drc.close", title: "Close Violation", icon: "xmark", section: .view),
        .init(id: "drc.exit", title: "Exit Rule Violations", icon: "xmark.circle", section: .view, shortcut: .init("e", modifiers: [.command, .shift])),
        .init(id: "grid", title: "Show Grid", icon: "sw.grid", section: .view),
        .init(id: "snap", title: "Snap to Grid", icon: "sw.snap", section: .view),
        .init(id: "units", title: "Toggle Units", icon: "sw.units", section: .view, sequence: "Q"),
        .init(id: "nextLayer", title: "Next Layer", icon: "arrow.up.square", section: .view, sequence: "+"),
        .init(id: "previousLayer", title: "Previous Layer", icon: "arrow.down.square", section: .view, sequence: "-"),
        .init(id: "routeCorner", title: "Next Corner Mode", icon: "arrow.turn.up.right", section: .system, sequence: "⇧ "),
        .init(id: "snapScope", title: "Cycle Objects for Snapping", icon: "scope", section: .system, sequence: "⇧E"),
        .init(id: "routeUndoVertex", title: "Undo Route Vertex", icon: "arrow.uturn.backward", section: .system, sequence: "\u{7F}"),
        .init(id: "routeArcLarger", title: "Larger Arc Corners", icon: "arrow.turn.up.right", section: .system, sequence: "."),
        .init(id: "routeArcSmaller", title: "Smaller Arc Corners", icon: "arrow.turn.up.right", section: .system, sequence: ","),
        .init(id: "singleLayer", title: "Single Layer Mode", icon: "sw.single-layer", section: .view, sequence: "⇧S"),
        .init(id: "view2D", title: "2D Layout Mode", icon: "square", section: .view, sequence: "2"),
        .init(id: "view3D", title: "3D Layout Mode", icon: "sw.3d-view", section: .view, sequence: "3"),
        .init(id: "flip", title: "Flip Board", icon: "sw.flip", section: .view, sequence: "VB"),
        .init(id: "ortho3D", title: "Orthographic Top View", icon: "sw.3d-view", section: .view),
        .init(id: "catalog.provenance", title: "Source and Provenance…", icon: "info.circle", section: .view),
        .init(id: "catalog.add", title: "Add Record", icon: "plus", section: .edit, shortcut: .init("n")),
        .init(id: "catalog.importSupplier", title: "Import from Supplier", icon: "shippingbox", section: .edit),
        .init(id: "catalog.syncSuppliers", title: "Sync with Suppliers", icon: "arrow.triangle.2.circlepath", section: .edit),
        .init(id: "catalog.edit", title: "Edit Record", icon: "pencil", section: .edit, shortcut: .init("\r", modifiers: .command)),
        .init(id: "catalog.open", title: "Edit Records", icon: "pencil", section: .edit),
        .init(id: "catalog.duplicate", title: "Duplicate Record", icon: "doc.on.doc", section: .edit, shortcut: .init("d")),
        .init(id: "catalog.delete", title: "Delete Record", icon: "trash", section: .edit),
        // An IntLib tab's record: its embedded symbol or first footprint in the library editor (Save recompiles the IntLib).
        .init(id: "catalog.editSymbol", title: "Edit Symbol", icon: "sw.library-symbol", section: .edit),
        .init(id: "catalog.editFootprint", title: "Edit Footprint", icon: "sw.library-footprint", section: .edit),
        // The component page (6a): Back (also on 6b) and the bottom bar's cluster.
        .init(id: "component.back", title: "Back to Records", icon: "chevron.backward", section: .edit, shortcut: .init("[")),
        .init(id: "component.apply", title: "Apply Supplier Values", icon: "checkmark.circle", section: .edit, shortcut: .init("\r", modifiers: .command)),
        .init(id: "component.discard", title: "Discard Supplier Values", icon: "xmark.circle", section: .edit),
        .init(id: "component.addSeries", title: "Add Series…", icon: "square.stack.3d.down.right", section: .edit),
        .init(id: "component.suggestMapping", title: "Enhance", icon: "wand.and.stars", section: .edit),
        .init(id: "component.stop", title: "Stop Asking Suppliers", icon: "stop.circle", section: .edit),
        // The several-components page (6b): the bottom bar's cluster (Add Supplier Link is a menu the cluster builds).
        .init(id: "batch.apply", title: "Update Records", icon: "checkmark.circle", section: .edit, shortcut: .init("\r", modifiers: .command)),
        .init(id: "batch.suggestMapping", title: "Enhance", icon: "wand.and.stars", section: .edit),
        .init(id: "batch.setSymbol", title: "Set Symbol…", icon: "sw.library-symbol", section: .edit),
        .init(id: "batch.setFootprint", title: "Set Footprint…", icon: "sw.library-footprint", section: .edit),
        .init(id: "batch.addDocument", title: "Add Document…", icon: "doc.badge.plus", section: .edit),
        .init(id: "catalog.addLifecycleColumns", title: "Add Lifecycle Columns…", icon: "tablecells.badge.ellipsis", section: .edit),
    ]
    /// Design: Altium's schematic Update PCB Document (D U) and PCB Import Changes From (D I), the ECO popup's entries;
    /// `EditorCommand.design` builds them per tab, titled with the board's file or the project's name (eco-sync).
    public static let design: [CommandInfo] = [
        .init(id: "eco.update", title: "Update PCB Document", icon: "sw.pcb-document", section: .design, sequence: "DU"),
        .init(id: "eco.import", title: "Import Changes From", icon: "sw.schematic-sheet", section: .design, sequence: "DI"),
        .init(id: "syncSheetEntries", title: "Synchronize Sheet Entries and Ports…", icon: "arrow.left.arrow.right.square", section: .design),
        .init(id: "updateAllFromLibraries", title: "Update All From Libraries…", icon: "arrow.triangle.2.circlepath", section: .design),
        .init(id: "boardShapeFromSelection", title: "Define Board Shape from Selected Objects", icon: "square.dashed", section: .design, submenu: "Board Shape"),
    ]
    /// Tools: annotation, cross-probing, BOM, Layer Stack, Constraint Manager and Outputs.
    public static let tools: [CommandInfo] = [
        .init(id: "annotate", title: "Annotate", icon: "sw.annotate", section: .tools, sequence: "TA"),
        .init(id: "annotateAll", title: "Reset Annotation", icon: "sw.annotate", section: .tools),
        .init(id: "probeNet", title: "Probe Net", icon: "scope", section: .tools),
        .init(id: "showInPCB", title: "Show in PCB", icon: "sw.pcb-document", section: .tools),
        .init(id: "showInSchematic", title: "Show in Schematic", icon: "sw.schematic-sheet", section: .tools),
        .init(id: "showInLibrary", title: "Show in Library", icon: "books.vertical", section: .tools),
        // Pour R2d: Altium's Tools > Polygon Pours (letters chosen from the names).
        .init(id: "repourSelected", title: "Repour Selected", icon: "arrow.clockwise", section: .tools, sequence: "TGR", submenu: "Polygon Pours"),
        .init(id: "repourAll", title: "Repour All", icon: "arrow.clockwise", section: .tools, sequence: "TGA", submenu: "Polygon Pours"),
        .init(id: "designRuleCheck", title: "Design Rule Check", icon: "sw.design-rule", section: .tools, sequence: "TD"),
        .init(id: "bom.go", title: "Go to Design", icon: "arrow.right.circle", section: .tools),
        .init(id: "bom.variants", title: "Show in Variant Manager", icon: "sw.variant", section: .tools),
        .init(id: "profile.constraints", title: "Show in Constraint Manager", icon: "sw.design-rule", section: .tools),
        .init(id: "stack.addAbove", title: "Add Layer Above", icon: "arrow.up.square", section: .tools),
        .init(id: "stack.addBelow", title: "Add Layer Below", icon: "arrow.down.square", section: .tools),
        .init(id: "stack.deleteLayer", title: "Delete Layer", icon: "trash", section: .tools),
        .init(id: "stack.moveUp", title: "Move Layer Up", icon: "arrow.up", section: .tools),
        .init(id: "stack.moveDown", title: "Move Layer Down", icon: "arrow.down", section: .tools),
        .init(id: "stack.symmetry", title: "Symmetry", icon: "arrow.up.and.down", section: .tools),
        .init(id: "stack.solveWidth", title: "Solve Width", icon: "arrow.left.and.right", section: .tools),
        .init(id: "stack.solveGap", title: "Solve Gap", icon: "pause", section: .tools),
        .init(id: "stack.nextLayer", title: "Next Layer", icon: "arrow.down", section: .tools),
        .init(id: "stack.showVias", title: "Show Vias on Board", icon: "scope", section: .tools),
        .init(id: "stack.addProfile", title: "Add Profile", icon: "plus.square", section: .tools),
        .init(id: "stack.removeProfile", title: "Remove Profile", icon: "minus.square", section: .tools),
        .init(id: "constraint.profile", title: "Open Impedance Profile", icon: "sw.impedance-profile", section: .tools),
        .init(id: "constraint.byRule", title: "Show Winning Rule", icon: "sw.rules-by-type", section: .tools),
        .init(id: "constraint.byObject", title: "Show Rule's Object", icon: "list.bullet.indent", section: .tools),
        .init(id: "rule.duplicate", title: "Duplicate Rule", icon: "plus.square.on.square", section: .tools),
        .init(id: "rule.delete", title: "Delete Rule", icon: "trash", section: .tools),
        .init(id: "rule.up", title: "Move Rule Up", icon: "arrow.up", section: .tools),
        .init(id: "rule.down", title: "Move Rule Down", icon: "arrow.down", section: .tools),
        .init(id: "constraint.pcb", title: "Show on PCB", icon: "sw.pcb-document", section: .tools),
        .init(id: "outputs-structure", title: "Output Job Structure…", icon: "slider.horizontal.3", section: .tools),
        .init(id: "outputs-inspect", title: "Inspect Native Output Job…", icon: "info.circle", section: .tools),
        .init(id: "outputs-generate-all", title: "Generate All Outputs", icon: "sw.run-output-job", section: .tools, shortcut: .init("r")),
        .init(id: "outputs-generate", title: "Generate Output", icon: "play.fill", section: .tools),
        .init(id: "outputs-stop", title: "Stop Generating", icon: "stop.fill", section: .tools),
        .init(id: "outputs-checklist", title: "Check Before Generating", icon: "sw.validate", section: .tools),
        .init(id: "outputs-preview", title: "Preview Output", icon: "arrow.up.left.and.arrow.down.right", section: .tools),
        .init(id: "outputs-settings", title: "Output Settings…", icon: "slider.horizontal.3", section: .tools),
        .init(id: "outputs-choose-folder", title: "Choose Output Folder…", icon: "sw.folder", section: .tools),
        .init(id: "outputs-reveal", title: revealTitle, icon: "sw.folder", section: .tools),
    ]
    /// The iPad capsule's own controls.
    public static let touch: [CommandInfo] = [
        .init(id: "placeMenu", title: "Place", icon: "sw.place", section: .touch),
        .init(id: "endObject", title: "Done", icon: "checkmark", section: .touch),
        .init(id: "stopPlacing", title: "Stop Placing", icon: "sw.select", section: .touch),
        .init(id: "flipX", title: "Flip X", icon: "sw.flip", section: .touch, sequence: "X"),
        .init(id: "flipY", title: "Flip Y", icon: "sw.flip", section: .touch, sequence: "Y"),
        .init(id: "multiSelect", title: "Multi-select", icon: "checklist", section: .touch),
        .init(id: "layers", title: "Layers", icon: "sw.layer-rail", section: .touch),
    ]

    /// File > Open Recent: a recent document (`id` its recent entry's), its Remove item when missing, and Clear Menu.
    public static func recentOpen(_ id: String, title: String, project: Bool) -> CommandInfo {
        .init(id: "recent-open:" + id, title: title, icon: project ? "folder" : "doc", section: .open, submenu: "Open Recent")
    }
    public static func recentRemove(_ id: String, name: String) -> CommandInfo {
        .init(id: "recent-remove:" + id, title: "Remove " + name, icon: "xmark.circle", section: .open, submenu: "Open Recent")
    }
    public static let recentClear = CommandInfo(id: "recent-clear", title: "Clear Menu", icon: "trash", section: .open, submenu: "Open Recent")

    /// Altium's A menu.
    public static func arrange(_ mode: SelectionArrangement) -> CommandInfo {
        let index = SelectionArrangement.allCases.firstIndex(of: mode)!
        return .init(id: "arrange." + mode.rawValue, title: mode.title, icon: ["align.horizontal.left", "align.horizontal.right", "align.vertical.top", "align.vertical.bottom",
                     "align.horizontal.center", "align.vertical.center", "distribute.horizontal.center", "distribute.vertical.center", "square.grid.2x2"][index],
                     section: .align, sequence: "A" + ["L", "R", "T", "B", "C", "D", "H", "V", "G"][index])
    }

    /// Altium's G menu: the snap grid presets of the tab's unit (Altium lists steps without accelerator letters; `title` is the
    /// step as the tab shows it), then the grid editor (Cmd-G, editor-ux F5).
    public static func gridStep(_ unit: LengthUnit, value: Double, title: String) -> CommandInfo {
        .init(id: "grid.\(unit.rawValue).\(value)", title: title, icon: "sw.grid", section: .grid)
    }
    public static let gridEditor = CommandInfo(id: "gridEditor", title: "Grid and Snap…", icon: "sw.grid-snap", section: .grid, shortcut: .init("g"))


    /// Altium's Place accelerators for the tools the library editor has (TechDocs list no letters for Parameter, Elliptical
    /// Arc, Pie Chart and Round Rectangle), then the schematic editor's (editor-ux H6, Altium's SchDoc Place menu: TechDocs
    /// give P W, P R, P C, P V M, P V F, P V L; the other letters are the menu's own accelerators, Sheet Entry's A from its old
    /// title "Add Sheet Entry").
    public static let place: [PlaceCommand] = [
        tool(.pin, "Pin", "PP", icon: "sw.pin", sheet: false), tool(.pad, "Pad", "PP", icon: "sw.eda-pad"), tool(.via, "Via", "PV", icon: "sw.eda-via"),
        tool(.line, "Line", "PL", icon: "sw.line", sheet: false), tool(.track, "Track", "PT", icon: "sw.track"),
        tool(.polygon, "Polygon", "PY", icon: "sw.symbol-polygon", sheet: false), tool(.bezier, "Bezier", "PZ", icon: "sw.bezier", sheet: false),
        tool(.arc, "Arc", "PA", icon: "sw.arc-center", sheet: false), tool(.arcEdge, "Arc (Edge)", "PE", icon: "sw.arc-edge"), tool(.circle, "Full Circle", "PU", icon: "sw.full-circle"),
        tool(.ellipticalArc, "Elliptical Arc", nil, icon: "sw.elliptical-arc", sheet: false), tool(.ellipse, "Ellipse", "PE", icon: "sw.ellipse", sheet: false),
        tool(.pie, "Pie Chart", nil, icon: "sw.pie", sheet: false),
        tool(.rectangle, "Rectangle", "PR", icon: "sw.rectangle", sheet: false), tool(.roundRectangle, "Round Rectangle", nil, icon: "sw.round-rectangle", sheet: false),
        tool(.fill, "Fill", "PF", icon: "sw.fill"), tool(.region, "Solid Region", "PR", icon: "sw.solid-region"),
        tool(.bus, "Bus", "PB", icon: "sw.bus"), tool(.busEntry, "Bus Entry", "PU", icon: "sw.eda-bus-entry"), tool(.part, "Part", "PP", icon: "sw.symbol"),
        tool(.wire, "Wire", "PW", icon: "sw.wire"), tool(.netLabel, "Net Label", "PN", icon: "sw.net-label"), tool(.powerPort, "Power Port", "PO", icon: "sw.eda-power-port"),
        tool(.port, "Port", "PR", icon: "sw.eda-port"), tool(.offSheet, "Off Sheet Connector", "PC", icon: "sw.eda-off-sheet"),
        tool(.sheetSymbol, "Sheet Symbol", "PS", icon: "sw.schematic-sheet"), tool(.sheetEntry, "Sheet Entry", "PA", icon: "sw.eda-sheet-entry"),
        tool(.signalHarness, "Signal Harness", "PHH", icon: "sw.harness-wire", submenu: "Harness"),
        tool(.harnessConnector, "Harness Connector", "PHC", icon: "sw.eda-harness-connector", submenu: "Harness"),
        tool(.harnessEntry, "Harness Entry", "PHE", icon: "sw.harness", submenu: "Harness"),
        tool(.noERC, "Generic No ERC", "PVN", icon: "sw.eda-no-erc", submenu: "Directives"), tool(.differentialPair, "Differential Pair", "PVF", icon: "sw.eda-differential-pair", submenu: "Directives"),
        tool(.blanket, "Blanket", "PVL", icon: "sw.eda-blanket", submenu: "Directives"), tool(.parameterSet, "Parameter Set", "PVM", icon: "sw.eda-parameter-set", submenu: "Directives"),
        tool(.text, "Text String", "PT", icon: "sw.text", schematic: true), tool(.text, "String", "PS", icon: "sw.string", schematic: false),
        tool(.image, "Image…", nil, icon: "sw.image"),
        tool(.textFrame, "Text Frame", "PF", icon: "sw.text-frame"), tool(.note, "Note", nil, icon: "sw.review-comment"), tool(.parameter, "Parameter", nil, icon: "sw.parameters"),
        tool(.arc, "Arc", "PDA", icon: "sw.arc-center", sheet: true, submenu: "Drawing Tools"), tool(.ellipticalArc, "Elliptical Arc", "PDI", icon: "sw.elliptical-arc", sheet: true, submenu: "Drawing Tools"),
        tool(.ellipse, "Ellipse", "PDE", icon: "sw.ellipse", sheet: true, submenu: "Drawing Tools"), tool(.pie, "Pie Chart", nil, icon: "sw.pie", sheet: true, submenu: "Drawing Tools"),
        tool(.line, "Line", "PDL", icon: "sw.line", sheet: true, submenu: "Drawing Tools"), tool(.rectangle, "Rectangle", "PDR", icon: "sw.rectangle", sheet: true, submenu: "Drawing Tools"),
        tool(.roundRectangle, "Round Rectangle", "PDO", icon: "sw.round-rectangle", sheet: true, submenu: "Drawing Tools"), tool(.polygon, "Polygon", "PDY", icon: "sw.symbol-polygon", sheet: true, submenu: "Drawing Tools"),
        tool(.bezier, "Bezier", "PDB", icon: "sw.bezier", sheet: true, submenu: "Drawing Tools"),
    ]

    /// A Place item's data; `schematic` limits it to symbols and sheets or footprints, `sheet` to sheets or libraries (a tool
    /// both have under other letters, as Altium's Drawing Tools).
    private static func tool(_ tool: PlacementTool, _ title: String, _ sequence: String?, icon: String, schematic: Bool? = nil, sheet: Bool? = nil,
                             submenu: String? = nil) -> PlaceCommand {
        .init(tool: tool, schematic: schematic, sheet: sheet,
              info: .init(id: "place." + tool.rawValue + (schematic.map { $0 ? ".sch" : ".pcb" } ?? "") + (sheet == true ? ".sheet" : ""), title: title, icon: icon,
                          section: .place, sequence: sequence, submenu: submenu))
    }
    #if os(macOS)
    private static let revealTitle = "Show in Finder"
    #else
    private static let revealTitle = "Open in Files"
    #endif
}

/// A Place item: selecting the editor's `tool`, limited by `schematic` and `sheet` (see `CommandCatalog.place`).
public struct PlaceCommand: Sendable {
    public let tool: PlacementTool
    public let schematic: Bool?
    public let sheet: Bool?
    public let info: CommandInfo
}
