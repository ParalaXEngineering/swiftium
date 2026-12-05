import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import SwiftiumEditorSchematic
import SwiftiumModel
import SwiftiumSession

/// One command of the table that the menu bar, the toolbar and the canvas letter popup read: its data (`CommandInfo`, the
/// catalog's for table commands) and what it does. Closures get the focused window's context, nil when none is key.
public struct EditorCommand: Identifiable, CommandInfoProviding {
    public typealias Section = CommandInfo.Section
    public typealias Predicate = @MainActor (CommandContext?) -> Bool
    public let info: CommandInfo
    public var isAvailable: Predicate = { _ in true }
    public var isEnabled: Predicate = { _ in true }
    /// A checkmark item when set.
    public var isOn: Predicate?
    /// Why it is disabled, for the cluster's help (the Layer Stack's Solve and Rules).
    public var reason: (@MainActor (CommandContext?) -> String?)?
    /// A cluster menu's items (Align, a pin's Type, a pad's Shape); nil for a command.
    public var items: [EditorCommand]?
    public let run: @MainActor (CommandContext?) -> Void

    public init(_ info: CommandInfo, isAvailable: @escaping Predicate = { _ in true }, isEnabled: @escaping Predicate = { _ in true }, isOn: Predicate? = nil,
         reason: (@MainActor (CommandContext?) -> String?)? = nil, items: [EditorCommand]? = nil, run: @escaping @MainActor (CommandContext?) -> Void) {
        self.info = info; self.isAvailable = isAvailable; self.isEnabled = isEnabled; self.isOn = isOn; self.reason = reason; self.items = items; self.run = run
    }
    /// A table command: its data is the catalog's entry `id`.
    public init(_ id: String, isAvailable: @escaping Predicate = { _ in true }, isEnabled: @escaping Predicate = { _ in true }, isOn: Predicate? = nil,
         reason: (@MainActor (CommandContext?) -> String?)? = nil, run: @escaping @MainActor (CommandContext?) -> Void) {
        guard let info = CommandCatalog[id] else { preconditionFailure("No catalog entry \(id)") }
        self.init(info, isAvailable: isAvailable, isEnabled: isEnabled, isOn: isOn, reason: reason, run: run)
    }
    /// A command the app builds (cluster menus and their items, the selection bar's More).
    public init(id: String, title: String, icon: String? = nil, section: Section, sequence: String? = nil, submenu: String? = nil, isAvailable: @escaping Predicate = { _ in true },
         isEnabled: @escaping Predicate = { _ in true }, isOn: Predicate? = nil, reason: (@MainActor (CommandContext?) -> String?)? = nil, items: [EditorCommand]? = nil,
         run: @escaping @MainActor (CommandContext?) -> Void) {
        self.init(CommandInfo(id: id, title: title, icon: icon, section: section, sequence: sequence, submenu: submenu), isAvailable: isAvailable, isEnabled: isEnabled,
                  isOn: isOn, reason: reason, items: items, run: run)
    }

    public var id: String { info.id }
    public var title: String { info.title }
    public var icon: String? { info.icon }
    public var section: Section { info.section }
    public var sequence: String? { info.sequence }
    public var submenu: String? { info.submenu }
    public var accelerator: Character? { info.accelerator }
    public var popup: String { info.popup }
    public var submenuLetter: Character? { info.submenuLetter }

    /// Computed: the Snap Grid steps follow the presets (`GridPresets`).
    /// Cached; rebuilt when the recent list (or its availability) or the grid presets change.
    @MainActor public static var all: [EditorCommand] { Perf.event("commands.all"); return tables.all }
    /// The table without Open Recent: what the cluster and capsule look up on every redraw.
    @MainActor private static var editing: [EditorCommand] { tables.editing }
    #if DEBUG
    @MainActor public static var tableBuilds = 0
    #endif
    /// The menu's per-section lookup, not counted as `commands.all` (DF-255): the iPad menu rebuilds asynchronously.
    @MainActor public static func commands(in section: Section) -> [EditorCommand] { tables.sections[section] ?? [] }
    @MainActor private static var tableCache: (key: [Double], all: [EditorCommand], editing: [EditorCommand], sections: [Section: [EditorCommand]])?
    @MainActor private static var tables: (all: [EditorCommand], editing: [EditorCommand], sections: [Section: [EditorCommand]]) {
        _ = RecentDocuments.entries; _ = RecentDocuments.Changes.shared.count
        let key = [Double(RecentDocuments.generation)] + LengthUnit.allCases.flatMap { GridPresets.shared[$0] + [.nan] }
        if let tableCache, tableCache.key.count == key.count, zip(tableCache.key, key).allSatisfy({ $0 == $1 || $0.isNaN && $1.isNaN }) { return (tableCache.all, tableCache.editing, tableCache.sections) }
        #if DEBUG
        tableBuilds += 1
        #endif
        let grid = grid
        let built = (all: file + recent + edit + align + report + view + grid + place + tools + touch, editing: file + edit + align + report + view + grid + place + tools + touch)
        let sections = Dictionary(grouping: built.all, by: \.section)
        tableCache = (key, built.all, built.editing, sections)
        return (built.all, built.editing, sections)
    }
    /// What a File command asked for while no editor window existed (Mac, last one closed); the new window's `startSession` takes it once.
    public enum LaunchIntent: Equatable { case open, recent(RecentDocuments.Entry), newLibrary(EditableLibrary.Kind), newProject, newSheet }
    /// One mailbox: the last intent set wins.
    @MainActor public static var pendingLaunch: LaunchIntent?
    /// Editing commands exist on library and editable sheet tabs; elsewhere (a board tab too) they are hidden.
    private static let isEditor: Predicate = { $0?.drawingEditor != nil }
    /// Grid, Snap and their steps: a drawing editor's, or an editable board's (DF-810).
    private static let hasGrid: Predicate = { $0?.editor != nil }
    /// drc-view: a board tab in 2D, and one with a focused rule violation (the strip's cluster).
    private static let board2D: Predicate = { $0?.pcb != nil && $0?.view3D != true }
    private static let focused: Predicate = { board2D($0) && $0?.pcb?.focusedViolation != nil }
    /// Layer commands exist on the layer rail's tabs (PCB, footprint library).
    private static let hasLayers: Predicate = { $0?.layerRail != nil }

    @MainActor private static let file: [EditorCommand] = [
        .init("new-sheet", isEnabled: { $0.map { !$0.model.isLoading } ?? true }) { $0?.newSheet() },
        .init("new-outjob", isEnabled: { $0.map { !$0.model.isLoading && $0.model.outputJobCreationTarget != nil && $0.model.acceptsDocumentActions } == true }) { context in
            if let context, let target = context.model.outputJobCreationTarget { context.newOutputJob(target) }
        },
        .init("new-schlib", isEnabled: { $0.map { !$0.model.isLoading } ?? true }) { $0?.newLibrary(.schematic) },
        .init("new-pcblib", isEnabled: { $0.map { !$0.model.isLoading } ?? true }) { $0?.newLibrary(.pcb) },
        .init("new-project", isEnabled: { $0.map { !$0.model.isLoading } ?? true }) { $0?.newProject() },
        // A project template tab's commands (start-page S1b, its window toolbar group). Check shows the issues on Home.
        .init("template.check", isAvailable: { $0?.template != nil },
              isEnabled: { $0?.template?.busy == false }) { context in
            if let template = context?.template { template.page = .home; Task { await template.load() } }
        },
        .init("template.duplicate", isAvailable: { $0?.template != nil },
              isEnabled: { $0?.template.map { $0.template != nil && !$0.busy } == true }) { $0?.duplicateTemplate() },
        // Create Project (S2): the creation dialog over the tab's loaded template.
        .init("template.create-project", isAvailable: { $0?.template != nil },
              isEnabled: { $0.map { !$0.model.isLoading && $0.template?.template != nil } == true }) { $0?.model.beginProjectCreation() },
        // An IntLib tab's Extract Sources: the parent folder pick, then `BoardViewModel.extractSources(_:into:)`.
        .init("catalog.extractSources", isAvailable: { $0?.catalog?.isIntegrated == true },
              isEnabled: { $0?.catalog.map { !$0.extracting && !$0.isLoading && $0.listing != nil } == true }) { $0?.extractSources() },
        // A LibPkg project's Compile Integrated Library (Altium's Project menu): `BoardViewModel.compileIntegratedLibrary`.
        .init("project.compileIntLib", isAvailable: { $0?.model.activeProject?.isLibraryPackage == true },
              isEnabled: { $0.map { !$0.model.isLoading && $0.model.acceptsDocumentActions } == true }) { context in
            if let model = context?.model, let project = model.activeProject { Task { await model.compileIntegratedLibrary(project.url) } }
        },
        .init("open", isEnabled: { $0.map { !$0.model.isLoading } ?? true }) { $0?.open() },
        .init("closeTab") {
            if let model = $0?.model, let tab = model.selectedTab { model.closeTab(tab) } else { closeWindow($0) }
        },
        .init("closeWindow") { closeWindow($0) },
        .init("closeProject", isEnabled: { $0.map { $0.model.projectToClose != nil && $0.model.acceptsDocumentActions && !$0.model.preparingClose && !$0.model.isLoading } == true }) { context in
            if let model = context?.model, let url = model.projectToClose { Task { await model.closeProject(url) } }
        },
        .init("save", isEnabled: { $0?.editor?.canSave == true || $0?.outputs?.dirty == true || $0?.pcbConstraints?.dirty == true || $0.flatMap { c in c.model.variantProject.map { c.model.variantHistory[$0]?.dirty == true } } == true }) { context in
            if let outputs = context?.outputs { Task { await outputs.save() } }
            else if let board = context?.pcbConstraints { context?.model.saveNeedingAccess { Task { await board.save() } } }
            else if let model = context?.model, let project = model.variantProject { Task { await model.saveVariants(project) } }
            else if let editor = context?.editor { context?.model.saveNeedingAccess { Task { _ = await editor.save(to: nil) } } }
        },
        .init("saveCopy", isAvailable: isEditor, isEnabled: { $0?.editor?.canSaveCopy == true }) { $0?.editor?.beginSaveCopy() },
        .init("exportPDF",
              isAvailable: { $0?.model.canOutputSchematic == true }) { $0?.model.beginSchematicOutput(printing: false) },
        .init("exportFabrication",
              isAvailable: { $0?.model.canOutputFabrication == true }) { $0?.model.beginFabricationOutput() },
        .init("exportView",
              isAvailable: { $0?.model.canExportView == true }) { $0?.model.beginViewExport() },
        .init("print",
              isAvailable: { $0?.model.canOutputSchematic == true }) { $0?.model.beginSchematicOutput(printing: true) },
        .init("grantSaveFolder", isAvailable: isEditor,
              isEnabled: { $0?.editor?.canSaveCopy == true }) { $0?.editor?.beginGrantSaveFolder() },
    ]

    @MainActor public static func recentCommand(_ entry: RecentDocuments.Entry) -> EditorCommand {
        .init(CommandCatalog.recentOpen(entry.id, title: entry.title, project: entry.kind == .project),
              isEnabled: { entry.isAvailable && ($0.map { !$0.model.isLoading && $0.model.acceptsDocumentActions } ?? true) }) { context in
            if let model = context?.model { Task { await model.openRecent(entry) } }
            else { pendingLaunch = .recent(entry) }
        }
    }
    @MainActor private static var recent: [EditorCommand] {
        RecentDocuments.entries.flatMap { entry in
            [recentCommand(entry)] + (entry.isAvailable ? [] : [
                .init(CommandCatalog.recentRemove(entry.id, name: entry.name)) { _ in RecentDocuments.remove(entry) }
            ])
        } + [.init("recent-clear", isEnabled: { _ in !RecentDocuments.entries.isEmpty }) { _ in RecentDocuments.clear() }]
    }

    /// Design for `context`'s tab, built per call, not cached with the table (the titles name its project's boards; `ecoBoards`
    /// reads each board's header, so the shell adds these only to the Design menu, its popup and the keys that reach it).
    @MainActor public static func design(_ context: CommandContext?) -> [EditorCommand] {
        guard let model = context?.model else { return design(boards: [], importing: nil, project: nil) }
        let importing = model.ecoImportBoard
        return design(boards: importing == nil ? model.ecoBoards : [], importing: importing, project: model.ecoProjectName)
    }
    /// On a board tab of the project, Import Changes From <project> (D I); elsewhere Update PCB Document <file> per board, D U when
    /// there is one (several: the popup lists them without a letter, a click picks); no board, one disabled Update PCB Document.
    @MainActor public static func design(boards: [DocumentTab], importing: DocumentTab?, project: String?) -> [EditorCommand] {
        func entry(_ id: String, _ name: String, _ board: DocumentTab, lettered: Bool) -> EditorCommand {
            guard let info = CommandCatalog[id] else { preconditionFailure("No catalog entry \(id)") }
            return .init(CommandInfo(id: id + ":" + board.path, title: info.title + " " + name, icon: info.icon, section: .design, sequence: lettered ? info.sequence : nil),
                         isEnabled: { $0?.model.canUpdatePCB == true }) { $0?.model.beginEco(board) }
        }
        if let board = importing { return [entry("eco.import", project ?? "Project", board, lettered: true)] }
        if boards.isEmpty { return [.init("eco.update", isEnabled: { _ in false }) { _ in }] }
        return boards.map { entry("eco.update", $0.file, $0, lettered: boards.count == 1) }
    }

    @MainActor private static let edit: [EditorCommand] = [
        // A focused text field (filter, search, name, property field) keeps its own undo; otherwise the library or sheet history.
        // Always enabled: focus moving into a text field does not refresh the menu, so the target is chosen when run.
        .init("undo") { context in
            if let text = textUndo() { text.undo() } else if let catalog = context?.catalog { Task { await catalog.undoEdit() } } else if let outputs = context?.outputs { Task { await outputs.undo() } } else if let bom = context?.bomEdit { Task { await bom.undo() } } else if let board = context?.pcbConstraints { Task { await board.undo() } } else if let model = context?.model, let project = model.variantProject { Task { await model.editVariant(nil, project: project, history: false) } } else if let editor = context?.editor { Task { await editor.undo() } }
        },
        .init("redo") { context in
            if let text = textUndo() { text.redo() } else if let catalog = context?.catalog { Task { await catalog.redoEdit() } } else if let outputs = context?.outputs { Task { await outputs.redo() } } else if let bom = context?.bomEdit { Task { await bom.redo() } } else if let board = context?.pcbConstraints { Task { await board.redo() } } else if let model = context?.model, let project = model.variantProject { Task { await model.editVariant(nil, project: project, history: true) } } else if let editor = context?.editor { Task { await editor.redo() } }
        },
        // Native Cut/Copy/Paste follow the first responder; text fields keep their clipboard.
        .init("find-similar",
              isEnabled: { $0 != nil }) { $0?.model.find() },
        .init("project-find",
              isAvailable: { $0?.model.textProject?.sheets.isEmpty == false }, isEnabled: { $0?.model.canProjectText == true }) { $0?.model.findInProject(replacing: false) },
        .init("project-replace",
              isAvailable: { $0?.model.textProject?.sheets.isEmpty == false }, isEnabled: { $0?.model.canProjectText == true }) { $0?.model.findInProject(replacing: true) },
        // Q6-ui: the Design Probe of the selected BOM lines, sheet parts or PCB component (the action cluster runs this id).
        .init("show-in-design",
              isAvailable: { context in context?.model.selectedTab.map { [.bom, .schematic, .pcb].contains($0.kind) && ($0.kind != .bom || $0.project.pathExtension.lowercased() == "prjpcb") } == true }, isEnabled: { $0?.model.canShowSelectionInDesign == true },
              reason: { $0?.model.showInDesignRefusal }) { $0?.model.showSelectionInDesign() },
        .init("duplicate",
              isAvailable: isEditor, isEnabled: { ($0?.sheet?.canCopy == true || $0?.library?.canCopy == true) && textUndo() == nil }) { context in
            if let sheet = context?.sheet { Task { await sheet.copySelection(duplicate: true) } }
            else if let library = context?.library { library.duplicateSelection() }
        },
        // DF-1500: a board's Paste with options (keep net names, duplicate designators, paste on the current layer; the pasted components join their source's component classes).
        .init("pasteSpecial", isAvailable: { $0?.pcb != nil }, isEnabled: { $0?.pcb?.editor.canPaste == true && textUndo() == nil }) { $0?.pcb?.editor.beginPasteSpecial() },
        // Backspace while routing removes the last vertex; before `delete` so the key finds it first (`delete` is available always).
        .init("routeUndoVertex", isAvailable: { $0?.pcb?.editor.canUndoVertex == true }) { $0?.pcb?.editor.undoVertex() },
        // ⌫ and ⌦ on the canvas, not as menu equivalents, so text fields keep them.
        .init("delete", isEnabled: { $0?.editor?.canDelete == true }) { context in
            if let editor = context?.editor { Task { await editor.deleteSelection() } }
        },
        // While placing (editor-ux D1), Space turns the floating pin, pad or text instead; on a board with the Track tool it puts
        // the route head's other leg first (3d), and during a board move it turns the moving selection (DF-1113); a board at rest
        // rotates its selection (`canRotate`).
        .init("rotate", isAvailable: { $0?.drawingEditor != nil || $0?.editor.map { $0.canTurnPlacement || $0.canRotate } == true },
              isEnabled: { $0?.editor.map { $0.canTurnPlacement || $0.tool == .select && $0.canRotate } == true }) { context in
            guard let editor = context?.editor else { return }
            if editor.canTurnPlacement { editor.turnPlacement(quarterTurns: 1, flip: false) } else { Task { await editor.rotateSelection() } }
        },
        // Return on a PCB canvas: Properties of the selection, mixed or not, as double-click and the bar's Properties (Tab may be
        // cycling copper). System: no menu item; sheets and libraries have no "⏎" command, so Return goes on there.
        .init("pcbPropertiesReturn",
              isAvailable: { $0?.hasPcbSelection == true }) { $0?.pcbProperties() },
        // Tab on a PCB's selected copper (editor-ux B7): Altium's Tab Tab, the connected track run, then all copper touching it,
        // then the selection's copper again; Shift-Tab steps back. Listed before Properties, which keeps Tab for any other selection.
        .init("connectedCopper",
              isAvailable: { $0?.pcb?.tabCyclesCopper == true }) { $0?.pcb?.cycleCopper(by: 1) },
        // Shift+C (Altium's Clear): the selection, every net highlight of this board, the Show on Board dim and markers and the
        // focused violation (drc-view).
        .init("clearFilter", isAvailable: { $0?.pcb != nil }, isEnabled: { $0?.pcb?.editor.canClearFilter == true }) { context in
            guard let context, let pcb = context.pcb, let tab = context.model.selectedTab else { return }
            pcb.select(nil); pcb.controls.onClearHighlight?(); context.model.clearRuleMatches(on: tab); pcb.focusViolation(nil)
        },
        .init("connectedCopperBack",
              isAvailable: { $0?.pcb?.tabCyclesCopper == true }) { $0?.pcb?.cycleCopper(by: -1) },
        // Tab (editor-ux F2): the selection bar's edit mode for the selected object or, while placing, the object being placed;
        // Tab again applies. Not consumed elsewhere, so Tab goes on to the key view loop (viewer tabs stay read-only).
        // A PCB viewer tab: its selected component's read-only Properties sheet, or several objects' common properties; with a
        // placement tool active the tool's next object, as while placing in a library (the copper cycle is off then).
        .init("properties", isAvailable: { isEditor($0) || $0?.hasPcbSelection == true || $0?.placingBoard != nil },
              isEnabled: { $0?.drawingEditor.map { $0.canToggleEditing } ?? ($0?.hasPcbSelection == true || $0?.placingBoard != nil) }) { context in
            let phase = PerfPhase.begin("properties.command"); defer { phase.end() }
            if let editor = context?.drawingEditor ?? context?.placingBoard { editor.toggleEditing() } else { context?.pcbProperties() }
        },
        // The cluster's part actions (Q13): the part Properties modal on one of its tabs.
        .init("info", isAvailable: { $0?.part != nil }, isEnabled: canInspectPart) {
            $0?.part?.sheet.beginProperties(tab: "General")
        },
        .init("partPins", isAvailable: { $0?.part?.pins == true }, isEnabled: canInspectPart) {
            $0?.part?.sheet.beginProperties(tab: "Pins")
        },
        .init("partParameters", isAvailable: { $0?.part != nil }, isEnabled: canInspectPart) {
            $0?.part?.sheet.beginProperties(tab: "Parameters")
        },
        // A read-only (ASCII) sheet has no Properties modal: its part opens in the Variant Manager (variant edits are project edits).
        .init("partVariants",
              isAvailable: { $0?.model.partVariants() != nil && ($0?.part != nil || $0?.sheet.map { $0.document != nil && !$0.isEditable } == true) },
              isEnabled: { $0?.part == nil || canInspectPart($0) }) { context in
            if let part = context?.part { part.sheet.beginProperties(tab: "Variants") }
            else if let model = context?.model, let variants = model.partVariants() {
                model.variantViewStates[variants.project, default: .init()].selection = variants.component.id
                model.open(DocumentTab(variantsOf: variants.project))
            }
        },
        // The project summary's own actions (the cluster with no tab selected).
        .init("projectProperties",
              isAvailable: { $0?.model.activeProject?.isBoardProject == true }) { context in
            if let model = context?.model, let project = model.activeProject { model.showProjectProperties(project.url) }
        },
        .init("variantManager",
              isAvailable: { $0?.model.activeProject?.isBoardProject == true }) { context in
            if let model = context?.model, let project = model.activeProject { model.open(DocumentTab(variantsOf: project.url)) }
        },
        .init("openSheet", isAvailable: { $0?.childSheetTab != nil }) { context in
            if let context, let tab = context.childSheetTab { context.model.open(tab) }
        },
        // The document's own properties (the cluster with nothing selected).
        .init("sheetProperties", isAvailable: { $0?.editor is SheetViewer },
              isEnabled: { ($0?.editor as? SheetViewer).map { $0.canEdit && $0.draft == nil } == true }) { ($0?.editor as? SheetViewer)?.editingSheet = true },
        .init("componentProperties", isAvailable: { $0?.library?.isSchematic == true },
              isEnabled: { $0?.library.map { $0.canEdit && $0.draft == nil && $0.componentDraft == nil && $0.footprintDraft == nil } == true }) { $0?.library?.beginComponentProperties() },
        .init("footprintProperties", isAvailable: { $0?.library.map { !$0.isSchematic } == true },
              isEnabled: { $0?.library.map { $0.canEdit && $0.draft == nil && $0.componentDraft == nil && $0.footprintDraft == nil } == true }) { $0?.library?.beginFootprintProperties() },
        // The Variant Manager's selected row in the selected variant (VariantPartActions, the row's context menu).
        .init("variant.fit", isAvailable: { $0?.variantRow != nil },
              isEnabled: { $0?.model.isLoading == false }, isOn: { $0?.variantRow.map { $0.component.fitting[$0.index] == .fitted } == true }) { context in
            if let context, let row = context.variantRow { Task { await context.model.editVariant(.fit(row.variant, designator: row.component.reference, path: row.component.uniqueID), project: row.project) } }
        },
        .init("variant.unfit", isAvailable: { $0?.variantRow != nil },
              isEnabled: { $0?.model.isLoading == false }, isOn: { $0?.variantRow.map { $0.component.fitting[$0.index] == .notFitted } == true }) { context in
            if let context, let row = context.variantRow { Task { await context.model.editVariant(.unfit(row.variant, designator: row.component.reference, path: row.component.uniqueID), project: row.project) } }
        },
        .init("variant.alternate", isAvailable: { $0?.variantRow != nil },
              isEnabled: { $0?.model.isLoading == false }) { context in
            if let context, let row = context.variantRow { context.model.chooseAlternate(project: row.project, variant: row.variant, component: row.component) }
        },
        .init("variant.parameters", isAvailable: { $0?.variantRow != nil },
              isEnabled: { $0?.model.isLoading == false }) { context in
            if let context, let row = context.variantRow { context.model.variantParameters = .init(project: row.project, variant: row.variant, component: row.component) }
        },
        // The Variant Manager's toolbar group: the variant itself (the name prompt lives in VariantViewState).
        .init("variant.new", isAvailable: { $0?.variantsProject != nil }, isEnabled: { $0?.model.isLoading == false }) { context in
            if let context, let project = context.variantsProject { context.openVariantPrompt("New Variant", name: "", project: project) }
        },
        .init("variant.rename", isAvailable: { $0?.variantsProject != nil },
              isEnabled: { $0.map { !$0.model.isLoading && $0.variantsProject?.selectedVariant != nil } == true }) { context in
            if let context, let project = context.variantsProject, let selected = project.selectedVariant { context.openVariantPrompt("Rename Variant", name: selected, project: project) }
        },
        .init("variant.duplicate", isAvailable: { $0?.variantsProject != nil },
              isEnabled: { $0.map { !$0.model.isLoading && $0.variantsProject?.selectedVariant != nil } == true }) { context in
            if let context, let project = context.variantsProject, let selected = project.selectedVariant { context.openVariantPrompt("Duplicate Variant", name: selected + " Copy", project: project) }
        },
        .init("variant.delete", isAvailable: { $0?.variantsProject != nil },
              isEnabled: { $0.map { !$0.model.isLoading && $0.variantsProject?.selectedVariant != nil } == true }) { context in
            if let context, let project = context.variantsProject, let selected = project.selectedVariant { Task { await context.model.editVariant(.delete(selected), project: project.url) } }
        },
    ]
    /// The part Properties modal opens from the selection (not while placing or editing).
    private static let canInspectPart: Predicate = { $0?.part.map { $0.sheet.tool == .select && $0.sheet.canChangeSelection } == true }

    @MainActor private static let align: [EditorCommand] = SelectionArrangement.allCases.map { mode in
        .init(CommandCatalog.arrange(mode), isAvailable: isEditor, isEnabled: { $0?.editor?.canChangeSelection == true }) { context in
            if let editor = context?.editor { Task { await editor.arrangeSelection(mode) } }
        }
    }
    @MainActor private static let report: [EditorCommand] = [
        .init("measure",
              isAvailable: { $0?.controls != nil }, isOn: { $0?.controls?.measurement.active == true }) { context in
            guard let context, let controls = context.controls else { return }
            if controls.measurement.active { controls.measurement.cancel(); return }
            controls.cancelGesture()
            context.editor?.cancelEditing()
            context.editor?.tool = .select
            let anchors: [ScenePoint]
            if let item = context.library?.item {
                anchors = CanvasMeasurement.anchors(item, part: context.library?.part ?? 1, displayMode: context.library?.displayMode ?? 0)
            } else if let sheet = context.sheet?.document { anchors = CanvasMeasurement.anchors(sheet) }
            else { anchors = context.pcb?.model.map(CanvasMeasurement.anchors) ?? [] }
            controls.measurementAnchors = anchors
            controls.measurementUnit = context.sheet?.unit ?? context.editor?.unit ?? controls.measurementUnit
            controls.measurement.begin()
        },
    ]

    @MainActor private static let view: [EditorCommand] = [
        .init("zoomIn", isEnabled: { $0?.controls != nil }) { $0?.controls?.zoom *= 1.5 },
        .init("zoomOut", isEnabled: { $0?.controls != nil }) { $0?.controls?.zoom /= 1.5 },
        .init("fit", isEnabled: { $0?.controls != nil }) { context in
            guard let controls = context?.controls else { return }
            controls.fitAll = false; controls.fit += 1; controls.zoom = 1
        },
        .init("zoomSelection",
              isEnabled: { $0?.controls?.highlight != nil }) { $0?.controls?.focus += 1 },
        // drc-view: the Rule Violations sidebar and the strip's cluster, on the board's 2D view.
        .init("ruleViolations", isAvailable: board2D, isOn: { $0?.pcb?.showsViolations == true }) { $0?.pcb?.showsViolations.toggle() },
        .init("drc.previous", isAvailable: board2D, isEnabled: { $0?.pcb?.shownViolations.isEmpty == false }) { $0?.pcb?.stepViolation(-1) },
        .init("drc.next", isAvailable: board2D, isEnabled: { $0?.pcb?.shownViolations.isEmpty == false }) { $0?.pcb?.stepViolation(1) },
        .init("drc.zoom", isAvailable: focused) { $0?.pcb?.zoomToFocusedViolation() },
        // drc-final W2: Waive on an open violation, Unwaive on a waived one; disabled on a read-only board or before the check.
        .init("drc.waive", isAvailable: { focused($0) && $0?.pcb?.focusedRow?.violation.waived == false },
              isEnabled: { $0?.pcb?.waiverEdits() != nil }, reason: { _ in "Waive needs an editable board and a finished check." }) { $0?.pcb?.toggleWaiver() },
        .init("drc.unwaive", isAvailable: { focused($0) && $0?.pcb?.focusedRow?.violation.waived == true },
              isEnabled: { $0?.pcb?.waiverEdits() != nil }, reason: { _ in "Unwaive needs an editable board and a finished check." }) { $0?.pcb?.toggleWaiver() },
        .init("drc.copy", isAvailable: focused) { $0?.pcb?.copyViolationReport() },
        .init("drc.close", isAvailable: focused) { $0?.pcb?.focusViolation(nil) },
        .init("drc.exit", isAvailable: { board2D($0) && ($0?.pcb?.showsViolations == true || $0?.pcb?.focusedViolation != nil) }) { $0?.pcb?.leaveViolationMode() },
        .init("grid", isAvailable: hasGrid, isOn: { $0?.editor?.showGrid == true }) { $0?.editor?.showGrid.toggle() },
        .init("snap", isAvailable: hasGrid, isOn: { $0?.editor?.snap == true }) { if let editor = $0?.editor { editor.snap.toggle(); EditorSettings.setSnap(.grid, enabled: editor.snap, schematic: editor.isSchematic, store: editor.snapStore) } },
        .init("units", isAvailable: { $0?.controls != nil }) { context in
            if let sheet = context?.sheet { sheet.unit = sheet.unit == .mil ? .mm : .mil }
            else if let editor = context?.editor { editor.unit = editor.unit == .mil ? .mm : .mil }
            else if let controls = context?.controls { controls.measurementUnit = controls.measurementUnit == .mil ? .mm : .mil }
        },
        // The layer rail's tabs (editor-ux B5); Altium's numpad + and − are plain + and − here. A route head in progress takes
        // them first: the next signal layer with a via at the last click (3d, `BoardEditController.switchLayer`).
        .init("nextLayer", isAvailable: hasLayers, isEnabled: { $0?.controls != nil }) { context in
            if context?.pcb?.editor.switchLayer(by: 1) != true, let rail = context?.layerRail { rail.controls.cycleLayer(rail.layers, by: 1) }
        },
        .init("previousLayer", isAvailable: hasLayers, isEnabled: { $0?.controls != nil }) { context in
            if context?.pcb?.editor.switchLayer(by: -1) != true, let rail = context?.layerRail { rail.controls.cycleLayer(rail.layers, by: -1) }
        },
        // Shift+Space with the Track tool on a board: the route head's next corner mode (45, 45 with arc, 90, 90 with arc).
        // Shift+Space: the next corner mode with the Track tool; during a board move the other quarter turn (DF-1113); at rest in
        // Select the selection a quarter turn clockwise (`rotateSelection(quarterTurns: -1)`).
        // While placing on a sheet or in a library (a floating paste too, B1818) it turns the floating object clockwise.
        .init("routeCorner", isAvailable: { $0?.pcb.map { $0.editor.canTurnPlacement || $0.editor.canRotate } == true || $0?.pcb == nil && $0?.editor?.canTurnPlacement == true }) { context in
            guard let editor = context?.pcb?.editor else { context?.editor?.turnPlacement(quarterTurns: -1, flip: false); return }
            if editor.tool == .track { editor.cycleCornerMode() }
            else if editor.canTurnPlacement { editor.turnPlacement(quarterTurns: -1, flip: false) }
            else { Task { await editor.rotateSelection(quarterTurns: -1) } }
        },
        // Shift+E on a board: Objects for snapping cycles All Layers, Current Layer, Off (DF-1330).
        .init("snapScope", isAvailable: { $0?.pcb != nil }) { $0?.pcb?.editor.cycleSnapScope() },
        // `.` and `,` with the Track tool in an arc corner mode: the route head's arc radius one step larger or smaller.
        .init("routeArcLarger", isAvailable: { $0?.pcb?.editor.canSizeArc == true }) { $0?.pcb?.editor.sizeArc(by: 1) },
        .init("routeArcSmaller", isAvailable: { $0?.pcb?.editor.canSizeArc == true }) { $0?.pcb?.editor.sizeArc(by: -1) },
        // Cycles off, Hide Other Layers, Grey Other Layers, Monochrome Other Layers.
        .init("singleLayer", isAvailable: hasLayers, isEnabled: { $0?.controls != nil },
              isOn: { $0?.layerRail.map { $0.controls.singleLayer != .off } == true }) { context in
            if let controls = context?.layerRail?.controls { controls.singleLayer = controls.singleLayer.next }
        },
        // Altium's 2 and 3 (View > 2D Layout Mode, 3D Layout Mode) on PCB and footprint tabs (editor-ux F13).
        .init("view2D", isAvailable: { $0?.view3D != nil },
              isOn: { $0?.view3D == false }) { $0?.setView3D(false) },
        .init("view3D", isAvailable: { $0?.view3D != nil },
              isOn: { $0?.view3D == true }) { $0?.setView3D(true) },
        // One side per PCB tab: 2D mirrors, 3D turns its camera to match (Board3DCanvas); a footprint's 3D has no flip.
        .init("flip", isAvailable: hasLayers, isEnabled: { $0?.controls != nil || $0?.pcb != nil },
              isOn: { $0?.layerRail?.controls.flipped == true }) { $0?.layerRail?.controls.flipped.toggle() },
        // The shown 3D view straight from the side shown, parallel projection (off: perspective at the default angles).
        // Enabled once the canvas has set its camera (its first appearance resets it, which would drop the flag).
        .init("ortho3D", isAvailable: { $0?.view3D == true }, isEnabled: { $0?.board3D?.cameraInitialized == true }, isOn: { $0?.board3D?.view.orthographic == true }) { context in
            if let build = context?.board3D { build.view.setOrthographic(!build.view.orthographic) }
        },
        // A catalog's source facts (a popover of the catalog page, menu only since Q-L1).
        .init("catalog.provenance", isAvailable: { $0?.catalog != nil }) { $0?.catalog?.showingProvenance = true },
        // A catalog's record actions on every backend (the window toolbar group). Every menu shortcut carries Command (a bare Return would be
        // swallowed in text fields); Edit and Duplicate also stay off while a text field has focus (search, draft fields). Delete has no
        // menu key: plain Delete works only while the record table has focus (CatalogBrowser). Cmd-D is also Duplicate for editors; that one is available only with an editor,
        // this one only on a catalog tab, so the two never share a context. Undo and Redo are the shared commands; each edit commits at once (no Save).
        .init("catalog.add", isAvailable: catalogEditable,
              isEnabled: { $0?.catalog.map { $0.canEdit && !$0.recordCommandsBlocked } == true }) { $0?.catalog?.beginDraft(adding: true, source: AddComponent.lastSource) },
        // The Add Component sheet on "From a supplier" (add-component plan 2): a pick fills the new record's fields as suggestions.
        .init("catalog.importSupplier", isAvailable: catalogEditable,
              isEnabled: { $0?.catalog.map { $0.canEdit && !$0.recordCommandsBlocked } == true }) { $0?.catalog?.beginDraft(adding: true, source: .supplier) },
        // Lifecycle proposals for the selected record or the loaded page's records with an MPN, reviewed before one transaction (plan L7).
        .init("catalog.syncSuppliers", isAvailable: catalogEditable,
              isEnabled: { $0?.catalog.map { $0.canEdit && $0.page != nil && !$0.recordCommandsBlocked } == true }) { if let catalog = $0?.catalog { Task { await catalog.beginSupplierSync() } } },
        // Q4: Edit (Cmd-Return, and catalog.open, the toolbar's Edit) opens the component page for the selection, several records in its multi mode
        // (t21 E); Add and Duplicate keep the record editor.
        .init("catalog.edit", isAvailable: catalogEditable,
              isEnabled: { $0?.catalog.map { $0.canEdit && !$0.selectedKeys.isEmpty && !$0.recordCommandsBlocked } == true && textUndo() == nil }) { if textUndo() == nil { $0?.catalog?.openComponents() } },
        .init("catalog.open", isAvailable: catalogRecords,
              isEnabled: { $0?.catalog.map { !$0.selectedKeys.isEmpty && !$0.recordCommandsBlocked } == true && textUndo() == nil }) { if textUndo() == nil { $0?.catalog?.openComponents() } },
        .init("catalog.duplicate", isAvailable: catalogEditable,
              isEnabled: { $0?.catalog.map { $0.canEdit && $0.selected != nil && !$0.recordCommandsBlocked } == true && textUndo() == nil }) { if textUndo() == nil { $0?.catalog?.beginDraft(duplicate: true) } },
        .init("catalog.delete", isAvailable: catalogEditable,
              isEnabled: { $0?.catalog.map { $0.canEdit && $0.selected != nil && !$0.recordCommandsBlocked } == true }) { $0?.catalog?.confirmingDelete = true },
        // An IntLib tab's record (bottom bar): its embedded symbol or first footprint opens in the library editor, as the rail's Edit does.
        .init("catalog.editSymbol", isAvailable: integratedRecord, isEnabled: { $0?.catalog?.embeddedEntry(.symbol) != nil }) { context in
            if let model = context?.model, let entry = context?.catalog?.embeddedEntry(.symbol) { Task { await model.editOriginalLibrary(entry) } }
        },
        .init("catalog.editFootprint", isAvailable: integratedRecord, isEnabled: { $0?.catalog?.embeddedEntry(.footprint) != nil }) { context in
            if let model = context?.model, let entry = context?.catalog?.embeddedEntry(.footprint) { Task { await model.editOriginalLibrary(entry) } }
        },
        // Plan D2: the current table's missing Lifecycle / Lifecycle Checked columns. A connected tab (Local SQLite or live, Q17) adds them
        // at once (clearing undo history); a live DbLib without a session, or a login without ALTER permission, shows the ALTER TABLE
        // statement for the owner to run (Edit menu only).
        .init("catalog.addLifecycleColumns", isAvailable: { $0?.catalog.map { !$0.isIntegrated && ($0.summary != nil || $0.isLiveDbLib) } == true },
              isEnabled: { $0?.catalog?.canAddLifecycleColumns == true }) { context in
            if let catalog = context?.catalog { Task { await catalog.addLifecycleColumns() } }
        },
        // The component page (6a; Back also on 6b and on an IntLib's read-only page). Availability reads the page only; enablement reads
        // the detail's state.
        .init("component.back", isAvailable: { $0?.catalog?.visiblePage == .component }) { context in if let catalog = context?.catalog { Task { await catalog.back() } } },
        .init("component.apply", isAvailable: componentPage, isEnabled: { $0?.catalog?.component?.canApply == true }) { context in
            if let detail = context?.catalog?.component { Task { await detail.apply() } }
        },
        .init("component.discard", isAvailable: componentPage,
              isEnabled: { $0?.catalog?.component.map { $0.enrichment != nil || $0.isFetching } == true }) { $0?.catalog?.component?.cancelProposals() },
        // ponytail: the seed is the part Enhance found; no lookup from the bare MPN (run Enhance first).
        .init("component.addSeries", isAvailable: componentPage, isEnabled: { $0?.catalog?.seriesSeed != nil },
              reason: { _ in "Reviews the other parts of this part's series as new records. Run Enhance first: the series is read from the supplier's part." }) { context in
            if let seed = context?.catalog?.seriesSeed { context?.catalog?.openSeries(.part(seed)) }
        },
        .init("component.suggestMapping", isAvailable: componentPage,
              isEnabled: { $0?.catalog?.component.map { !$0.rows.isEmpty && !$0.isFetching && !$0.isSuggesting && !$0.isMutating } == true },
              reason: { _ in "Asks the suppliers, then maps their fields to the table's columns (name rules, and the on-device model where available). Mapped values show as suggestions, written only if you tick them." }) { context in
            context?.catalog?.component?.enhance()
        },
        .init("component.stop", isAvailable: componentPage, isEnabled: { $0?.catalog?.component?.isFetching == true }) { $0?.catalog?.component?.stop() },
        // The several-components page (6b). Availability reads the page only; enablement reads the batch's state.
        .init("batch.apply", isAvailable: batchPage, isEnabled: { $0?.catalog?.componentBatch?.canApply == true }) { context in
            if let batch = context?.catalog?.componentBatch { Task { await batch.apply() } }
        },
        .init("batch.suggestMapping", isAvailable: batchPage, isEnabled: { $0?.catalog?.componentBatch?.canEnhance == true },
              reason: { _ in "Asks the suppliers, then maps their fields to the table's columns (name rules, and the on-device model where available). Mapped values show as suggestions, written only if you tick them." }) { $0?.catalog?.componentBatch?.enhance() },
        .init("batch.setSymbol", isAvailable: batchPage, isEnabled: { $0?.catalog?.componentBatch?.canChangeSelection == true }) { $0?.catalog?.componentBatch?.openPicker(.symbol, slot: 0) },
        .init("batch.setFootprint", isAvailable: batchPage, isEnabled: { $0?.catalog?.componentBatch?.canChangeSelection == true }) { context in
            if let batch = context?.catalog?.componentBatch { batch.openPicker(.footprint, slot: batch.footprintSlot) }
        },
        .init("batch.addDocument", isAvailable: batchPage, isEnabled: { $0?.catalog?.componentBatch?.canChangeSelection == true }) { $0?.catalog?.componentBatch?.addingDocument = true },
    ]
    /// The several-components page (6b) is shown.
    private static let batchPage: Predicate = { $0?.catalog.map { $0.visiblePage == .component && $0.componentBatch != nil } == true }
    /// The component page (6a) is shown.
    private static let componentPage: Predicate = { $0?.catalog.map { !$0.isIntegrated && $0.visiblePage == .component && $0.component != nil } == true }
    /// Record commands exist on a connected catalog's Records page only (Local SQLite or live; not on a DbLib Home page).
    private static let catalogEditable: Predicate = { $0?.catalog.map { !$0.isIntegrated && $0.summary != nil && $0.visiblePage == .records } == true }
    /// Open: also on an IntLib's read-only records (intlib-catalog U1).
    private static let catalogRecords: Predicate = { $0?.catalog.map { $0.summary != nil && $0.visiblePage == .records } == true }
    /// An IntLib tab's one selected record (Records) or its component page: Edit Symbol and Edit Footprint.
    private static let integratedRecord: Predicate = { context in
        guard let catalog = context?.catalog, catalog.isIntegrated else { return false }
        return catalog.visiblePage == .component ? catalog.component != nil : catalog.visiblePage == .records && catalog.selectedKeys.count == 1
    }

    /// The Snap Grid steps of the tab's unit (`GridPresets`), then the grid editor.
    @MainActor private static var grid: [EditorCommand] {
        LengthUnit.allCases.flatMap { unit in
            GridPresets.shared[unit].map { value in
                let step = GridPresets.ticks(value, unit)
                return EditorCommand(CommandCatalog.gridStep(unit, value: value, title: PropertyFormat.length(measured: step, unit)),
                                     isAvailable: { $0?.editor?.unit == unit }, isOn: { $0?.editor?.grid == step }) { $0?.editor?.grid = step }
            }
        } + [.init("gridEditor", isAvailable: hasGrid) { $0?.editor?.editingGrid = true }]
    }

    /// The Place items (`CommandCatalog.place`); Image asks for its file first.
    @MainActor private static let place: [EditorCommand] = CommandCatalog.place.map { entry in
        entry.tool != .image ? tool(entry) : .init(entry.info, isAvailable: { $0?.editor?.tools.contains(.image) == true }, isEnabled: { $0?.editor?.canEdit == true },
                                                   isOn: { $0?.editor?.tool == .image }) { $0?.image() }
    }

    /// The iPad capsule's own controls: the Place popup, Stop Placing (no Esc), Multi-select (no Shift) and Layers (the layer rail
    /// shows full names, the Mac's hover).
    @MainActor private static let touch: [EditorCommand] = [
        .init("placeMenu", isAvailable: { context in EditorCommand.place.contains { $0.isAvailable(context) } }) { $0?.place() },
        // A multi-point object in progress (polyline, track chain, region) ends: touch has no Esc or right-click.
        .init("endObject", isAvailable: { $0?.editor.map { $0.placing.inProgress && $0.draft == nil } == true }) {
            $0?.editor?.finishObject(doubleClick: false)
        },
        .init("stopPlacing", isAvailable: { $0?.editor.map { $0.tool != .select } == true }) { $0?.editor?.tool = .select },
        // X and Y while placing flip the floating pin, pad or text left-right and up-down, and a board's floating paste (DF-1500);
        // during a move drag what moves (U5: a footprint's or symbol's selection, a board's selection moved in place); only the
        // canvas keys run them.
        .init("flipX", isAvailable: { $0?.editor.map { $0.tool != .select || $0.canTurnPlacement } == true || $0?.pcb?.editor.canFlipPlacement == true },
              isEnabled: { $0?.editor?.canTurnPlacement == true }) { $0?.editor?.turnPlacement(quarterTurns: 0, flip: true) },
        .init("flipY", isAvailable: { $0?.editor.map { $0.tool != .select || $0.canTurnPlacement } == true || $0?.pcb?.editor.canFlipPlacement == true },
              isEnabled: { $0?.editor?.canTurnPlacement == true }) { $0?.editor?.turnPlacement(quarterTurns: 2, flip: true) },
        .init("multiSelect", isAvailable: { $0?.editor != nil }, isOn: { $0?.editor?.extendSelection == true }) {
            $0?.editor?.extendSelection.toggle()
        },
        .init("layers", isAvailable: hasLayers, isOn: { $0?.layerRail?.controls.railExpanded == true }) {
            $0?.layerRail?.controls.railExpanded.toggle()
        },
    ]

    /// Altium's Tools > Annotation on sheet tabs (editor-ux H4): the project's sheets, one undoable transaction each.
    @MainActor private static let tools: [EditorCommand] = [
        .init("annotate", isAvailable: { $0?.model.selectedTab?.kind == .schematic }, isEnabled: { $0?.model.canAnnotate == true }) { $0?.model.annotate(reset: false) },
        .init("annotateAll", isAvailable: { $0?.model.selectedTab?.kind == .schematic }, isEnabled: { $0?.model.canAnnotate == true }) { $0?.model.annotate(reset: true) },
        // Cross-probing (Q13 cluster): a selected net object's Net Probe, a PCB component's parts on their sheet.
        .init("probeNet", isAvailable: { $0?.probeNet != nil }) { context in
            guard let context, let net = context.probeNet, let tab = context.model.selectedTab else { return }
            context.model.probe(object: context.sheet?.selection.first, net: net, on: tab)
        },
        .init("showInPCB",
              isAvailable: { $0?.model.hasPCBForSelectedPart == true }, isEnabled: { $0?.model.canShowInPCB == true }) { $0?.model.showSelectedPartInPCB() },
        .init("showInSchematic",
              isAvailable: { $0?.pcb?.selectedComponent != nil }, isEnabled: { $0?.model.canShowInSchematic == true }) { context in
            if let context, let tab = context.model.selectedTab { context.model.showInSchematic(from: tab) }
        },
        // Show in Library: the selected part's (a sheet part, a PCB component, a BOM line) library source, opened on it.
        .init("showInLibrary", isAvailable: { $0?.model.canShowInLibrary == true }) { $0?.model.showInLibrary() },
        // Design > Board Shape: the selected tracks and arcs, closed into one loop, become the board outline (`PcbEdit.boardShape`).
        .init("boardShapeFromSelection", isAvailable: { $0?.repourBoard != nil },
              isEnabled: { c in c?.repourBoard.map { $0.selection.contains { if case let .primitive(_, r) = $0 { [.tracks, .arcs].contains(r.kind) } else { false } } } ?? false }) { context in
            guard let target = context?.repourBoard else { return }
            let refs = target.selection.compactMap { if case let .primitive(_, r) = $0 { r } else { nil } }
            Task { await target.editor.defineBoardShape(from: refs) }
        },
        // Design > Synchronize Sheet Entries and Ports on the one selected sheet symbol whose child sheet resolves.
        .init("syncSheetEntries", isAvailable: { $0?.childSheetTab != nil }, isEnabled: { $0?.model.canAnnotate == true }) { context in
            guard let context, let child = context.childSheetTab, let id = context.sheet?.selection.first else { return }
            context.model.synchronizeSheet(symbol: id, child: child.path)
        },
        // Design > Update All From Libraries: the Update from Library review over every placed part of the active project.
        .init("updateAllFromLibraries", isAvailable: { $0?.model.textProject?.sheets.isEmpty == false },
              isEnabled: { $0?.model.canUpdateAllFromLibraries == true }) { $0?.model.updateAllFromLibraries() },
        // Pour R2d: the session's fixpoint on the selected pours (a selected piece counts as its pour) or on every live pour.
        .init("repourSelected", isAvailable: { $0?.repourBoard != nil },
              isEnabled: { c in c?.repourBoard.map { PcbConstraintsModel.pours($0.selection, in: $0.board).isEmpty == false } ?? false }) { context in
            guard let target = context?.repourBoard else { return }
            let pours = PcbConstraintsModel.pours(target.selection, in: target.board)
            Task { await target.editor.repour(pours: pours) }
        },
        .init("repourAll", isAvailable: { $0?.repourBoard != nil },
              isEnabled: { c in c?.repourBoard.map { !PcbConstraintsModel.allPours(in: $0.board).isEmpty } ?? false }) { context in
            guard let target = context?.repourBoard else { return }
            let pours = PcbConstraintsModel.allPours(in: target.board)
            Task { await target.editor.repour(pours: pours) }
        },
        // DF-1109: Tools > Design Rule Check, a full rule pass of the shown board (also with Online DRC off).
        .init("designRuleCheck", isAvailable: { $0?.repourBoard != nil }) { context in context?.pcb?.runDesignRuleCheck() },
        // The BOM tab's selected lines (BomActions, the table's context menu).
        bom("bom.go", .go),
        .init("bom.variants",
              isAvailable: { context in
                  guard let model = context?.model, let tab = model.selectedTab, tab.kind == .bom else { return false }
                  return model.projects.first { $0.url == tab.project }?.variantMatrix?.variants.isEmpty == false
              },
              isEnabled: { $0?.bomSelection.isEmpty == false }) { context in
            if let context, let tab = context.model.selectedTab { context.model.showVariants(bomLines: context.bomSelection, in: tab) }
        },
        // Layer Stack and Constraint Manager jumps (Q7S, Q7C): a profile's rules, a cell's profile and winning rule, a rule's
        // object, their nets on the PCB.
        .init("profile.constraints",
              isAvailable: { $0?.shell?.stackPage == .impedances && $0?.model.selectedTab?.kind == .stackup }, isEnabled: { $0?.profileRule != nil },
              reason: { $0?.profileRule == nil ? "No rule is driven by this profile." : nil }) { context in
            guard let context, let target = context.profileRule else { return }
            context.shell?.constraints.show(rule: target.rule)
            context.model.open(DocumentTab(rulesOf: target.tab))
        },
        // The Layers page (PE6): Add Layer Above / Below open the kind-and-name sheet, Delete Layer its confirmation; one
        // transaction each, the writer's slower checks (what uses the layer) when they run.
        .init("stack.addAbove", isAvailable: { $0?.layerEdit != nil },
              isEnabled: { $0?.addLayerRefusal(below: false) == nil }, reason: { $0?.addLayerRefusal(below: false) }) { context in
            context?.requestAddLayer(below: false)
        },
        .init("stack.addBelow", isAvailable: { $0?.layerEdit != nil },
              isEnabled: { $0?.addLayerRefusal(below: true) == nil }, reason: { $0?.addLayerRefusal(below: true) }) { context in
            context?.requestAddLayer(below: true)
        },
        .init("stack.deleteLayer", isAvailable: { $0?.layerEdit != nil },
              isEnabled: { $0?.deleteLayerRefusal == nil }, reason: { $0?.deleteLayerRefusal }) { context in
            guard let context, context.deleteLayerRefusal == nil, let edit = context.layerEdit else { return }
            let (facts, layer, editor) = edit
            let dielectric = facts.dielectricBelow(layer).map { " and \($0.name) below it" } ?? ""
            editor?.deleteRequest = .init(layer: StackupLayerFacts.Identity(layer), message: "Delete \(facts.label(layer))\(dielectric)? Undo restores them.")
        },
        // Move Layer Up / Down (DF-168): the copper layer swaps with the next inner copper layer; one transaction.
        .init("stack.moveUp", isAvailable: { $0?.layerEdit != nil },
              isEnabled: { $0?.moveLayerRefusal(up: true) == nil }, reason: { $0?.moveLayerRefusal(up: true) }) { context in
            guard let context, context.moveLayerRefusal(up: true) == nil, let edit = context.layerEdit, let editor = edit.editor else { return }
            Task { await editor.moveLayer(edit.layer, up: true) }
        },
        .init("stack.moveDown", isAvailable: { $0?.layerEdit != nil },
              isEnabled: { $0?.moveLayerRefusal(up: false) == nil }, reason: { $0?.moveLayerRefusal(up: false) }) { context in
            guard let context, context.moveLayerRefusal(up: false) == nil, let edit = context.layerEdit, let editor = edit.editor else { return }
            Task { await editor.moveLayer(edit.layer, up: false) }
        },
        // The stack's symmetry lock (DF-168): on is refused while the stack is not symmetric; one transaction.
        .init("stack.symmetry", isAvailable: { $0?.stackEdit != nil },
              isEnabled: { $0?.symmetryRefusal == nil }, isOn: { $0?.stackEdit?.facts.stack.symmetricLock == true }, reason: { $0?.symmetryRefusal }) { context in
            guard let context, context.symmetryRefusal == nil, let edit = context.stackEdit, let editor = edit.editor else { return }
            let on = !edit.facts.stack.symmetricLock
            Task { await editor.apply([.stackSymmetric(on)], label: "Symmetry") }
        },
        // The Impedances page: Add Profile opens its sheet, Remove Profile its confirmation; one transaction each.
        .init("stack.addProfile", isAvailable: { $0?.profileEdit != nil },
              isEnabled: { $0?.addProfileRefusal == nil }, reason: { $0?.addProfileRefusal }) { context in
            guard let context, context.addProfileRefusal == nil else { return }
            context.profileEdit?.editor?.profileRequest = .add(UUID())
        },
        .init("stack.removeProfile", isAvailable: { $0?.profileEdit != nil },
              isEnabled: { $0?.removeProfileRefusal == nil }, reason: { $0?.removeProfileRefusal }) { context in
            guard let context, context.removeProfileRefusal == nil, let edit = context.profileEdit, let profile = edit.profile else { return }
            edit.editor?.requestRemoveProfile(edit.stack, profile: profile, undo: true)
        },
        // The Layer Stack strip's actions (PE7, PE8): Solve Width / Gap (one transaction each), Next Layer, Show on Board.
        .init("stack.solveWidth", isAvailable: { $0?.impedanceRow != nil },
              isEnabled: { c in c?.impedanceRow.map { $0.table.solveRefusal($0.row, readOnly: $0.editor?.stackRefusal != nil || $0.editor == nil) == nil } ?? false },
              reason: { c in c?.impedanceRow.flatMap { $0.table.solveRefusal($0.row, readOnly: $0.editor?.stackRefusal != nil || $0.editor == nil) } }) { context in
            guard let found = context?.impedanceRow, let id = found.row.layerID, let editor = found.editor else { return }
            let table = found.table
            Task { await editor.solveWidth(profile: table.index, layer: id) }
        },
        .init("stack.solveGap", isAvailable: { $0?.impedanceRow != nil },
              isEnabled: { c in c?.impedanceRow.map { $0.table.gapRefusal($0.row, readOnly: $0.editor?.stackRefusal != nil || $0.editor == nil) == nil } ?? false },
              reason: { c in c?.impedanceRow.flatMap { $0.table.gapRefusal($0.row, readOnly: $0.editor?.stackRefusal != nil || $0.editor == nil) } }) { context in
            guard let found = context?.impedanceRow, let id = found.row.layerID, let editor = found.editor else { return }
            let table = found.table
            Task { await editor.solveGap(profile: table.index, layer: id) }
        },
        .init("stack.nextLayer", isAvailable: { $0?.impedanceRow != nil },
              isEnabled: { c in c?.impedanceRow.map { $0.table.next(after: $0.row.id) != nil } ?? false },
              reason: { c in c?.impedanceRow.flatMap { $0.table.next(after: $0.row.id) == nil ? "The profile has no other routable layer." : nil } }) { context in
            guard let found = context?.impedanceRow, let next = found.table.next(after: found.row.id) else { return }
            context?.stackSelection = next
        },
        .init("stack.showVias", isAvailable: { $0?.viaRow != nil },
              isEnabled: { $0?.viaRow.map { $0.row.showRefusal == nil } ?? false }, reason: { $0?.viaRow?.row.showRefusal }) { context in
            guard let context, let found = context.viaRow, found.row.showRefusal == nil else { return }
            let (row, tab) = (found.row, found.tab)
            let n = row.group.count
            // The 2D board: a PCB tab in 3D switches, and the bar says so.
            let switched = context.model.showVias(Set(row.group.vias), of: tab)
            context.model.pcbConstraints(for: tab)?.shownRule = .init(rule: "\(row.kind.rawValue) via · \(row.span)",
                                                                     pane: "\(n) via\(n == 1 ? "" : "s")" + (switched ? " · switched to 2D" : ""), stack: true)
        },
        .init("constraint.profile",
              isAvailable: { $0?.constraintTargets?.profile != nil }) { context in
            guard let context, let target = context.constraintTargets, let index = target.profile else { return }
            context.model.stackupProfiles[target.tab.path] = .index(index)
            context.shell?.stackPage = .impedances
            context.model.open(DocumentTab(stackupOf: target.tab))
        },
        .init("constraint.byRule", isAvailable: { $0?.constraintTargets?.rule != nil }) { context in
            if let rule = context?.constraintTargets?.rule { context?.shell?.constraints.show(rule: rule) }
        },
        .init("constraint.byObject", isAvailable: { $0?.constraintTargets?.object != nil }) { context in
            if let object = context?.constraintTargets?.object { context?.shell?.constraints.show(cell: object.cell, in: object.domain) }
        },
        // The selected rule's edits (owner decision 2026-10-27), one transaction each; the rule rows' context menu runs these too.
        // A row edit the writer refuses for the selected rule (probed per version) is disabled.
        .init("rule.duplicate", isAvailable: { $0?.ruleEdit != nil },
              isEnabled: { $0?.ruleEdit.map { !$0.board.refuses("rule.duplicate", $0.rule) } == true }) { context in
            guard let context, let target = context.ruleEdit else { return }
            Task { if let id = await target.board.duplicate(target.rule) { context.shell?.constraints.rule = id } }
        },
        .init("rule.delete", isAvailable: { $0?.ruleEdit != nil },
              isEnabled: { $0?.ruleEdit.map { !$0.board.refuses("rule.delete", $0.rule) } == true }) { context in
            guard let context, let target = context.ruleEdit else { return }
            // Later records move down one index: nothing stays selected.
            Task { if await target.board.delete(target.rule) { context.shell?.constraints.rule = nil } }
        },
        .init("rule.up", isAvailable: { $0?.ruleEdit != nil },
              isEnabled: { $0?.ruleEdit.map { $0.board.canMove($0.rule, by: -1) && !$0.board.refuses("rule.up", $0.rule) } == true }) { context in
            if let target = context?.ruleEdit { Task { await target.board.move(target.rule, by: -1) } }
        },
        .init("rule.down", isAvailable: { $0?.ruleEdit != nil },
              isEnabled: { $0?.ruleEdit.map { $0.board.canMove($0.rule, by: 1) && !$0.board.refuses("rule.down", $0.rule) } == true }) { context in
            if let target = context?.ruleEdit { Task { await target.board.move(target.rule, by: 1) } }
        },
        .init("constraint.pcb", isAvailable: { $0?.constraintTargets?.nets.isEmpty == false }) { context in
            guard let context, let target = context.constraintTargets else { return }
            let model = context.model, project = target.tab.project
            model.highlight(nets: target.nets, in: project)
            if let pcb = model.projects.first(where: { $0.url == project })?.references.lazy.compactMap({ DocumentTab(project: project, reference: $0) })
                .first(where: { $0.kind == .pcb && $0.path == target.tab.path }) { model.open(pcb) }
        },
        // Q8-ui: the Outputs tab's runs (the header capsule and the selection bar call the same model actions).
        .init("outputs-structure", isAvailable: { $0?.outputs != nil },
              isEnabled: { $0?.outputs.map { !$0.busy && $0.authoringIssue == nil } == true }) { $0?.outputs?.modal = .structure },
        .init("outputs-inspect", isAvailable: { $0?.outputs != nil },
              isEnabled: { $0?.outputs?.job != nil }) { $0?.outputs?.modal = .inspection },
        .init("outputs-generate-all",
              isAvailable: { $0?.outputs != nil }, isEnabled: { $0?.outputs.map { !$0.running && !$0.generatable.isEmpty } == true }) { context in
            context?.outputs?.generate()
        },
        .init("outputs-generate", isAvailable: { $0?.outputs != nil },
              isEnabled: { $0?.outputs.map { !$0.running && $0.selected.map(OutputsModel.isSupported) == true } == true }) { context in
            if let outputs = context?.outputs, let index = outputs.selection { outputs.generate([index]) }
        },
        .init("outputs-stop", isAvailable: { $0?.outputs != nil },
              isEnabled: { $0?.outputs?.running == true }) { $0?.outputs?.cancelRun() },
        .init("outputs-checklist", isAvailable: { $0?.outputs != nil },
              isOn: { $0?.outputs?.showingChecklist == true }) { $0?.outputs?.showingChecklist.toggle() },
        .init("outputs-preview", isAvailable: { $0?.outputs != nil },
              isEnabled: { $0?.outputs?.selected != nil }) { $0?.outputs?.modal = .preview },
        .init("outputs-settings", isAvailable: { $0?.outputs != nil },
              isEnabled: { $0?.outputs?.selected != nil }) { $0?.outputs?.modal = .settings },
        .init("outputs-choose-folder",
              isAvailable: { $0?.outputs?.selected.map(OutputsModel.needsFolder) == true }, isEnabled: { $0?.outputs?.running == false }) { context in
            guard let outputs = context?.outputs else { return }
            outputs.accessFolder = nil; outputs.askingFolder = true
        },
        .init("outputs-reveal", isAvailable: { $0?.outputs != nil },
              isEnabled: { $0?.outputs.map { o in o.selected.map(o.files)?.isEmpty == false } == true }) { context in
            guard let outputs = context?.outputs, let output = outputs.selected else { return }
            #if os(macOS)
            revealInFinder(outputs.files(output))
            #else
            outputs.modal = .share
            #endif
        },
    ]
    #if os(macOS)
    private static let revealLabel = "Finder"
    #else
    private static let revealLabel = "Files"
    #endif
    @MainActor private static func bom(_ id: String, _ action: BomAction) -> EditorCommand {
        .init(id, isAvailable: { context in context?.model.selectedTab.map { $0.kind == .bom && $0.project.pathExtension.lowercased() == "prjpcb" } == true },
              isEnabled: { $0?.bomSelection.isEmpty == false }) { context in
            if let context, let tab = context.model.selectedTab { context.model.revealBOM(context.bomSelection, in: tab, action: action) }
        }
    }

    /// The iPad capsule, left to right: what the active tab has of Undo, Redo, Place, Done, Stop Placing, Multi-select, Measure
    /// and Layers (Undo and Redo, which menus always list, only on editable tabs): creation, history and modes. Align, Rotate,
    /// Delete and Properties are in the selection bar's cluster (Q13).
    @MainActor public static func capsule(_ context: CommandContext?) -> [EditorCommand] {
        let table = editing
        return ["undo", "redo", "placeMenu", "endObject", "stopPlacing", "multiSelect", "measure", "layers"].compactMap { id in table.first { $0.id == id } }
            .filter { $0.isAvailable(context) && ($0.section != .history || context?.editor != nil) }
    }

    /// The selection bar's bottom-right cluster (Q13, editor-ux A): at most six frequent actions of the active view for its
    /// selection, from this table, so the menus, the cluster and the capsule share availability and enablement. An entry with
    /// `items` is a menu (Align, a pin's Type, a pad's Shape, a record's Preview, a BOM selection's sheets).
    @MainActor public static func cluster(_ context: CommandContext?) -> [EditorCommand] {
        Perf.event("commands.cluster")
        guard let context else { return [] }
        // A template tab: its page's selected item (`ProjectTemplateViewModel.barCommands`); the cluster's More holds the overflow.
        if let template = context.template { return template.barCommands }
        let model = context.model, table = editing
        var menus: [String: EditorCommand] = [:]
        if context.editor?.canChangeSelection == true {
            menus["alignMenu"] = menu("alignMenu", "Align", icon: "align.horizontal.left", table.filter { $0.section == .align && $0.isAvailable(context) })
        }
        var ids: [String] = []
        if let editor = context.editor, editor.tool != .select {
            // Placing: the floating object's turn (Space) and its template's Properties (Tab), which touch has no key for.
            ids = ["rotate", "properties"]
        } else if let sheet = context.sheet {
            let kind = sheet.selection.count == 1 ? sheet.selectionInfo?.kind : nil
            switch sheet.selection.count {
            case 0: ids = ["sheetProperties", "annotate"]
            case 1 where kind == "Part": ids = ["find-similar", "info", "showInPCB", "partParameters", "partVariants", "show-in-design"]
            case 1 where kind == "Sheet symbol": ids = ["find-similar", "properties", "openSheet", "rotate", "delete"]
            case 1: ids = ["find-similar", "properties", "probeNet", "rotate", "delete"]
            default: ids = ["find-similar", "alignMenu", "rotate", "properties", "delete"]
            }
        } else if let library = context.library {
            if library.selection.isEmpty { ids = [library.isSchematic ? "componentProperties" : "footprintProperties"] }
            else if let type = choice(library, "Electrical type", title: "Type", icon: "arrow.left.arrow.right", only: ["Input", "Output", "I/O", "Passive", "Power"]) {
                menus[type.id] = type; ids = [type.id, "place.Pin", "find-similar", "properties", "delete"]
            } else if library.selection.allSatisfy({ if case .pad = $0 { true } else { false } }), let shape = choice(library, "Shape", title: "Shape", icon: "sw.eda-pad") {
                menus[shape.id] = shape; ids = [shape.id, "find-similar", "properties", "delete"]
            } else { ids = ["find-similar", "alignMenu", "properties", "delete"] }
        } else if context.pcb?.focusedViolation != nil, context.view3D != true {
            // drc-view: the focused violation's strip.
            ids = ["drc.previous", "drc.next", "drc.zoom", "drc.waive", "drc.unwaive", "drc.copy", "drc.close", "drc.exit"]
        } else if context.pcb != nil {
            // Several objects: their common Properties and Show in Design (enabled when all resolve, else its reason); copper also Connected, Tab for touch.
            ids = context.pcbComponent != nil ? ["properties", "show-in-design", "showInSchematic"]
                : ((context.pcb?.selection.count ?? 0) > 1 ? ["properties", "show-in-design"] : ["properties", "probeNet", "showInSchematic"]) + ["connectedCopper"]
        } else if model.selectedTab?.kind == .bom, !context.bomSelection.isEmpty {
            ids = ["show-in-design", "bom.go", "bom.variants"]
        } else if context.variantRow != nil {
            ids = ["variant.fit", "variant.unfit", "variant.alternate", "variant.parameters"]
        } else if let catalog = context.catalog {
            if catalog.componentBatch != nil, catalog.visiblePage == .component {
                // Add Supplier Link: a menu of the providers (as Align is one).
                menus["batch.addLink"] = EditorCommand(id: "batch.addLink", title: "Add Supplier Link", icon: "link.badge.plus", section: .edit,
                    items: SupplierProvider.allCases.map { provider in
                        EditorCommand(id: "batch.addLink.\(provider.rawValue)", title: provider.title, section: .edit, isEnabled: { $0?.catalog?.componentBatch?.canChangeSelection == true }) {
                            $0?.catalog?.componentBatch?.beginLinkSearch(provider)
                        }
                    }) { _ in }
                ids = ["batch.apply", "batch.suggestMapping", "batch.setSymbol", "batch.setFootprint", "batch.addLink", "batch.addDocument"]
            } else if catalog.isIntegrated {
                // An IntLib: read-only records, its actions on the embedded libraries (owner pick: in the bottom bar).
                ids = (catalog.visiblePage == .records ? ["catalog.open"] : []) + ["catalog.editSymbol", "catalog.editFootprint", "catalog.extractSources"]
            } else if catalog.component != nil && catalog.visiblePage == .component { ids = ["component.apply", "component.discard", "component.addSeries", "component.suggestMapping", "component.stop"] }
            else { ids = catalog.visiblePage == .records ? ["catalog.open", "catalog.add", "catalog.importSupplier", "catalog.delete"] : [] }
        } else if let outputs = context.outputs, let output = outputs.selected {
            // Q8-ui: an Altium-only output has no Generate.
            ids = (OutputsModel.isSupported(output) ? ["outputs-generate"] : []) + ["outputs-preview", "outputs-settings", "outputs-reveal"]
                + (OutputsModel.needsFolder(output) ? ["outputs-choose-folder"] : [])
        } else if model.selectedTab?.kind == .stackup {
            // Rules: a menu when the profile drives several rules.
            if let found = context.profileRules, found.rules.count > 1 {
                menus["profile.constraints"] = menu("profile.constraints", "Rules", icon: "sw.design-rule", found.rules.map { rule in
                    EditorCommand(id: "profile.rule.\(rule.id)", title: rule.name.isEmpty ? rule.kind : rule.name, icon: "sw.design-rule", section: .tools) { context in
                        context?.shell?.constraints.show(rule: rule.id)
                        context?.model.open(DocumentTab(rulesOf: found.tab))
                    }
                })
            }
            // Layers: Add Layer Above / Below, Delete Layer, Move Layer Up / Down and Symmetry (its value edits are the table's fields).
            ids = ["stack.addAbove", "stack.addBelow", "stack.deleteLayer", "stack.moveUp", "stack.moveDown", "stack.symmetry", "stack.solveWidth", "stack.solveGap", "stack.nextLayer", "profile.constraints", "stack.addProfile", "stack.removeProfile", "stack.showVias"]
        } else if model.selectedTab == nil, model.activeProject != nil {
            // While compiling, Compile reads "Compiling…" (disabled by `isLoading`).
            if model.isCompiling, let compile = table.first(where: { $0.id == "project.compileIntLib" }) {
                menus[compile.id] = EditorCommand(CommandInfo(id: compile.id, title: "Compiling…", icon: compile.icon, section: compile.section),
                                                  isAvailable: compile.isAvailable, isEnabled: { _ in false }, run: { _ in })
            }
            ids = ["projectProperties", "variantManager", "project.compileIntLib"]
        } else if model.selectedTab?.kind == .rules {
            // Open Profile and Show on PCB (each where it leads somewhere), then the selected rule's Duplicate, Delete, Move Up and
            // Move Down. By Rule / By Object are the page picker's and the menu's, not the selection's.
            ids = ["constraint.profile", "constraint.pcb"] + EditorCommand.ruleCommands
        }
        return Array(ids.compactMap { id in menus[id] ?? table.first { $0.id == id } }
            .filter { $0.items.map { !$0.isEmpty } ?? ($0.isAvailable(context) && ($0.id != "find-similar" || model.canFindSimilar)) }.prefix(6))
    }
    /// The Constraint Manager's rule edits (cluster and context menu).
    public static let ruleCommands = ["rule.duplicate", "rule.delete", "rule.up", "rule.down"]
    @MainActor public static func command(_ id: String) -> EditorCommand? { editing.first { $0.id == id } }
    /// The 2D board canvas's Repour control (pour-fields P4b): Repour Selected when the selection holds pours (a piece counts as its
    /// pour), else Repour All; nil off a binary PCB tab or while it shows 3D. The control runs and enables this very command.
    @MainActor public static func canvasRepour(_ context: CommandContext?) -> EditorCommand? {
        guard let target = context?.repourBoard, context?.pcb?.showing3D != true else { return nil }
        return command(PcbConstraintsModel.pours(target.selection, in: target.board).isEmpty ? "repourAll" : "repourSelected")
    }
    /// The cluster's short labels for table commands (their board captions); a cluster's own state title ("Compiling…") as is.
    public var label: String {
        if id == "project.compileIntLib", title != CommandCatalog[id]?.title { return title }
        return ["find-similar": "Similar", "info": "Info", "partPins": "Pins", "showInPCB": "Show in PCB", "partParameters": "Parameters", "partVariants": "Variants", "properties": "Properties",
         "rotate": "Rotate", "delete": "Delete", "connectedCopper": "Connected", "place.Pin": "Next Pin", "sheetProperties": "Sheet", "showInSchematic": "Schematic",
         "componentProperties": "Component", "footprintProperties": "Footprint", "bom.variants": "Variants", "show-in-design": "Show in Design", "variant.alternate": "Alternate",
         "variant.parameters": "Parameters", "catalog.syncSuppliers": "Sync", "catalog.duplicate": "Duplicate", "catalog.open": "Edit", "catalog.add": "Add", "catalog.importSupplier": "Import", "catalog.delete": "Delete",
         "component.apply": "Apply", "component.discard": "Discard", "component.addSeries": "Series", "component.suggestMapping": "Enhance", "component.stop": "Stop", "batch.apply": "Update", "batch.suggestMapping": "Enhance", "batch.setSymbol": "Symbol", "batch.setFootprint": "Footprint",
         "batch.addLink": "Link", "batch.addDocument": "Document", "profile.constraints": "Rules", "stack.solveWidth": "Solve W", "stack.solveGap": "Solve S",
         "stack.showVias": "Show on Board", "stack.addAbove": "Add Above", "stack.addBelow": "Add Below", "stack.deleteLayer": "Delete", "stack.moveUp": "Move Up", "stack.moveDown": "Move Down", "stack.symmetry": "Symmetry",
         "constraint.profile": "Open Profile","projectProperties": "Properties", "variantManager": "Variants", "project.compileIntLib": "Compile",
         "rule.duplicate": "Duplicate", "rule.delete": "Delete", "rule.up": "Move Up", "rule.down": "Move Down",
         "outputs-generate": "Generate", "outputs-preview": "Preview", "outputs-settings": "Settings", "outputs-reveal": Self.revealLabel, "outputs-choose-folder": "Folder"][id] ?? title.replacingOccurrences(of: "…", with: "")
    }
    private static func menu(_ id: String, _ title: String, icon: String, _ items: [EditorCommand]) -> EditorCommand {
        EditorCommand(id: id, title: title, icon: icon, section: .edit, items: items) { _ in }
    }
    /// A property choice every selected library object has editable (a pin's Electrical type, a pad's Shape) as a cluster menu,
    /// set through the shared property API as one transaction; `only` lists the choices shown, in order.
    @MainActor private static func choice(_ library: LibraryViewer, _ key: String, title: String, icon: String, only: [String]? = nil) -> EditorCommand? {
        guard let field = library.sharedProperty(key), field.editable, case let .choice(options) = field.kind else { return nil }
        return menu("choice." + key, title, icon: icon, (only?.filter(options.contains) ?? options).map { option in
            EditorCommand(id: "choice.\(key).\(option)", title: option, section: .edit, isEnabled: { _ in library.canChangeSelection && !library.isSceneLoading },
                          isOn: { _ in !field.mixed && field.value == option }) { _ in Task { await library.setProperty(key, option) } }
        })
    }
    /// The capsule redraws with its tab, so Undo and Redo show the history there (the menus keep them enabled for text fields).
    @MainActor public static func capsuleEnabled(_ command: EditorCommand, _ context: CommandContext?) -> Bool {
        switch command.id {
        case "undo": context?.editor?.canUndo == true
        case "redo": context?.editor?.canRedo == true
        default: command.isEnabled(context)
        }
    }

    /// The capsule's Undo and Redo act on the history it shows: a tap leaves a focused text field focused (the filter), whose
    /// own undo the menus and Cmd-Z keep first.
    @MainActor public static func capsuleRun(_ command: EditorCommand, _ context: CommandContext?) {
        switch command.id {
        case "undo": if let editor = context?.editor { Task { await editor.undo() } }
        case "redo": if let editor = context?.editor { Task { await editor.redo() } }
        default: command.run(context)
        }
    }

    /// A Place item: selects the editor's tool, whose clicks place it, where the item's limits allow.
    @MainActor private static func tool(_ entry: PlaceCommand) -> EditorCommand {
        let (tool, schematic, sheet) = (entry.tool, entry.schematic, entry.sheet)
        return .init(entry.info,
              isAvailable: { context in context?.editor.map { $0.tools.contains(tool) && (schematic == nil || schematic == $0.isSchematic) && (sheet == nil || sheet == ($0 is SheetViewer)) } == true },
              isEnabled: { tool == .part ? $0?.model.canChoosePart == true : $0?.editor?.canEdit == true }, isOn: { $0?.editor?.tool == tool }) {
                  if tool == .part { $0?.model.choosePart() } else { $0?.editor?.tool = tool }
              }
    }

    @MainActor private static func closeWindow(_ context: CommandContext?) {
        if let context, let close = context.closeWindow {
            Task { if await context.model.closeAll() { close() } }
            return
        }
        closeKeyWindow()
    }

    /// Platform hooks the app installs at launch (`installPlatform`): the Mac's key window close (no window scene to destroy),
    /// the Mac's Finder reveal of output files (iPad shares them instead).
    @MainActor public static var closeKeyWindow: @MainActor () -> Void = {}
    @MainActor public static var revealInFinder: @MainActor ([URL]) -> Void = { _ in }
    /// The focused text field's undo manager; nil while the canvas, a list or nothing has the keyboard. The app installs the
    /// responder lookup; tests replace it.
    @MainActor public static var textUndo: @MainActor () -> UndoManager? = { nil }

    /// The third-party notices the About panel shows.
    public static var licenceText: String {
        guard let url = Bundle.main.url(forResource: "ThirdPartyNotices", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return "Licence notices are unavailable in this build." }
        return text
    }
}
