import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import SwiftiumEditorSchematic
import SwiftiumModel
import SwiftiumSession

/// What commands act on: the window's view model (its selected tab) and the shell's own presentations.
@MainActor public struct CommandContext {
    public let model: BoardViewModel
    public var open: () -> Void = {}
    public var newSheet: () -> Void = {}
    /// New Project: Choose a template (`BoardViewModel.beginNewProject`).
    public var newProject: () -> Void = {}
    /// A template tab's Duplicate folder pick.
    public var duplicateTemplate: () -> Void = {}
    /// An IntLib tab's Extract Sources parent folder pick.
    public var extractSources: () -> Void = {}
    public var newOutputJob: (OutputJobCreationTarget) -> Void = { _ in }
    public var newLibrary: (EditableLibrary.Kind) -> Void = { _ in }
    public var image: () -> Void = {}
    public var settings: () -> Void = {}
    /// iPad: the About sheet (the Mac shows the standard About panel).
    public var about: () -> Void = {}
    /// The Place popup (toolbar, iPad capsule); a second press closes it (touch has no Esc).
    public var place: () -> Void = {}
    /// A PCB tab's component Properties sheet (the cluster's Properties on a viewer tab).
    public var pcbProperties: () -> Void = {}
    /// The BOM tab's selected lines (`BomTable.Line` IDs), read only by the commands that run on them (the shell never reads
    /// them, so a row selection does not redraw it).
    public var bomSelection: Set<Int> { model.selectedTab?.kind == .bom ? model.bomSelection.ids : [] }
    /// The shell's own view state (Layer Stack page, Constraint Manager view, canvas keys); nil for a context built without a shell.
    public var shell: ShellState?
    /// The Layer Stack tab's selected layer (its Impedances row): its board's constraints editor keeps it by saved identity, across
    /// versions, tab switches and other windows' edits (Next Layer moves it). Not gated on `shell`: every reader also needs `shell.stackPage`.
    public var stackSelection: PcbLayerStack.Layer.ID? {
        get { stackEditor?.selectedLayer }
        nonmutating set { stackEditor?.selectLayer(newValue) }
    }
    private var stackEditor: PcbConstraintsModel? { model.selectedTab.flatMap { $0.kind == .stackup ? model.pcbConstraints(for: $0) : nil } }
    /// Destroy only this scene, after its document close decisions succeed (iPad).
    public var closeWindow: (() -> Void)?
    public init(model: BoardViewModel, open: @escaping () -> Void = {}, newSheet: @escaping () -> Void = {}, newProject: @escaping () -> Void = {},
                duplicateTemplate: @escaping () -> Void = {}, newOutputJob: @escaping (OutputJobCreationTarget) -> Void = { _ in },
                newLibrary: @escaping (EditableLibrary.Kind) -> Void = { _ in }, image: @escaping () -> Void = {}, settings: @escaping () -> Void = {},
                about: @escaping () -> Void = {}, place: @escaping () -> Void = {}, pcbProperties: @escaping () -> Void = {}, shell: ShellState? = nil,
                closeWindow: (() -> Void)? = nil) {
        self.model = model; self.open = open; self.newSheet = newSheet; self.newProject = newProject; self.duplicateTemplate = duplicateTemplate
        self.newOutputJob = newOutputJob; self.newLibrary = newLibrary; self.image = image; self.settings = settings; self.about = about
        self.place = place; self.pcbProperties = pcbProperties; self.shell = shell; self.closeWindow = closeWindow
    }
    public var library: LibraryViewer? { model.selectedTab.flatMap { model.libraryViewers[$0] } }
    public var catalog: CatalogViewModel? { model.selectedTab.flatMap { model.catalogs[$0] } }
    public var template: ProjectTemplateViewModel? { model.selectedTab.flatMap { model.templates[$0] } }
    public var sheet: SheetViewer? { model.selectedTab.flatMap { model.viewers[$0] } }
    /// What the editor shell drives (editor-ux H6): a library tab, a sheet tab of a binary SchDoc (ASCII sheets stay read only),
    /// or the 2D view of a binary board with its editing session (`BoardEditController`; ASCII boards stay read only).
    public var editor: (any CanvasEditor)? {
        drawingEditor ?? pcb.flatMap { $0.showing3D || $0.editor.constraints == nil ? nil : $0.editor }
    }
    /// A library or editable sheet tab: the editor with placement, grid, snap and the selection commands (a board's has none in batch B).
    public var drawingEditor: (any CanvasEditor)? { library ?? sheet.flatMap { $0.isEditable ? $0 : nil } }
    /// A board's editor with a placement tool active (or its Tab draft open): Tab edits the tool's next object (editor-ux F2).
    public var placingBoard: (any CanvasEditor)? { (editor as? BoardEditController).flatMap { $0.canToggleEditing ? $0 : nil } }
    /// 2D canvas controls of the active tab (none while a PCB or footprint shows 3D, which has its own camera buttons; a template
    /// tab's while its page shows its canvas).
    public var controls: CanvasControls? {
        guard let tab = model.selectedTab else { return nil }
        return model.viewers[tab]?.controls ?? model.libraryViewers[tab].flatMap { $0.showing3D ? nil : $0.controls }
            ?? model.pcbViewers[tab].flatMap { $0.showing3D ? nil : $0.controls } ?? model.templates[tab]?.shownCanvasControls
    }
    public var pcb: PcbViewer? { model.selectedTab.flatMap { model.pcbViewers[$0] } }
    /// An OutJob's Outputs tab (Q8-ui).
    public var outputs: OutputsModel? { model.selectedTab.flatMap { model.outputs[$0] } }
    /// A BOM tab's BomDoc authoring model (Undo and Redo of its Applies).
    public var bomEdit: BomDocEditModel? { model.selectedTab.flatMap { model.bomEdits[$0] } }
    /// The board constraints editor of a binary PCB, Layer Stack or Constraint Manager tab (Save, Undo, Redo, rule edits).
    public var pcbConstraints: PcbConstraintsModel? { model.selectedTab.flatMap(model.pcbConstraints(for:)) }
    /// Repour Selected / Repour All's subject (pour R2d): a binary PCB tab's board editor, its shown board and the canvas selection.
    public var repourBoard: (editor: PcbConstraintsModel, board: Board, selection: Set<ObjectRef>)? {
        guard let pcb, let editor = pcbConstraints, let board = editor.board, !editor.closing else { return nil }
        return (editor, board, pcb.selection)
    }
    /// The Constraint Manager's selected rule (By Rule) on an editable board.
    public var ruleEdit: (board: PcbConstraintsModel, rule: PcbRules.Rule)? {
        guard let state = shell?.constraints, state.page == .byRule, let id = state.rule, model.selectedTab?.kind == .rules,
              let board = pcbConstraints, case .success(let content)? = board.constraints, let rule = content.index.entries[id]?.rule else { return nil }
        return (board, rule)
    }
    /// The 2D/3D switch (editor-ux F13): a PCB with 3D data, or a footprint library showing a footprint.
    public var view3D: Bool? {
        if let pcb { return pcb.board?.has3D == true ? pcb.showing3D : nil }
        return library.flatMap { $0.has3D ? $0.showing3D : nil }
    }
    /// The shown 3D view's camera and scene (`view3D == true`).
    public var board3D: Board3DBuild? { view3D == true ? pcb.map(\.board3D) ?? library?.board3D : nil }
    public func setView3D(_ on: Bool) {
        if let pcb { pcb.showing3D = on } else { library?.showing3D = on }
    }
    /// The layer rail's tab, a PCB (2D or 3D) or a footprint library: its layers in rail order and its canvas controls.
    public var layerRail: (layers: [PcbLayer], controls: CanvasControls)? {
        if let pcb { return (pcb.panelLayers, pcb.controls) }
        return library.flatMap { $0.isSchematic ? nil : ($0.railLayers, $0.controls) }
    }
    /// The one selected part of an editable sheet (the cluster's part tabs), with whether it has pins (a Pins tab).
    public var part: (sheet: SheetViewer, pins: Bool)? {
        guard let sheet = editor as? SheetViewer, sheet.selection.count == 1, let id = sheet.selection.first, let document = sheet.document,
              document.nodes[id]?.record == .component else { return nil }
        return (sheet, !LibraryProperties.children(id, in: document).isEmpty)
    }
    /// The tab a sheet's one selected sheet symbol opens: the channel copy it places, else its child sheet; nil when unresolved.
    public var childSheetTab: DocumentTab? {
        guard let sheet, let tab = model.selectedTab, sheet.selection.count == 1, let id = sheet.selection.first,
              let file = sheet.selectionInfo?.childSheet else { return nil }
        return model.childTab(ofSymbol: id, in: tab, file: file) ?? model.sheetTab(named: file, in: tab.project)
    }
    /// The net of a sheet's or PCB's one selected net object (not a part or component): Probe Net's subject.
    public var probeNet: String? {
        let info = sheet.flatMap { $0.selection.count == 1 ? $0.selectionInfo : nil } ?? pcb.flatMap { $0.selection.count == 1 ? $0.selectionInfo : nil }
        guard let info, !["Part", "Component"].contains(info.kind) else { return nil }
        // A named bus or signal harness probes its member nets (its bar shows its name, no Net row).
        if sheet != nil, ["Bus", "Signal Harness", "Signal harness"].contains(info.kind), info.subtitle != nil { return info.title }
        guard let net = info.properties.first(where: { $0.name == "Net" })?.value, !net.isEmpty, net != "No net" else { return nil }
        return net
    }
    /// A PCB tab's one selected component, for its Properties sheet.
    public var pcbComponent: ObjectInfo? { pcb?.selectionInfo.flatMap { $0.kind == "Component" ? $0 : nil } }
    /// The PCB Properties sheet's subject: the one selected object, or several objects' common properties and parameters.
    public var pcbPropertiesInfo: ObjectInfo? { pcb?.selectionInfo }
    /// Whether the PCB Properties sheet has a subject: kept O(1) for command availability (the info is built when it opens).
    public var hasPcbSelection: Bool { pcb.map { $0.model != nil && !$0.selection.isEmpty } == true }
    public var pcbPropertiesRequest: PcbPropertiesRequest? { pcbPropertiesInfo.map { PcbPropertiesRequest(info: $0, preview: pcb?.propertiesPreview(), draft: pcb.flatMap { PcbPropertiesDraft($0.selection, editor: pcbConstraints, unit: $0.controls.measurementUnit, render: $0.draftPreview(), renderDimensions: $0.dimensionPreview(), renderPour: $0.pourPreview()) }) } }
    /// The Variant Manager's selected row under the selected variant card (Base has no fitting to change).
    public var variantRow: (project: URL, variant: String, index: Int, component: VariantMatrix.Component)? {
        guard let tab = model.selectedTab, tab.kind == .variants, let project = model.projects.first(where: { $0.url == tab.project }),
              let variant = project.selectedVariant, let matrix = project.variantMatrix, let index = matrix.variants.firstIndex(where: { $0.name == variant }),
              let row = matrix.components.first(where: { $0.id == model.variantViewStates[tab.project]?.selection }) else { return nil }
        return (tab.project, variant, index, row)
    }
    /// The selected Variant Manager tab's project: the toolbar's variant commands act on it.
    public var variantsProject: BoardViewModel.OpenProject? {
        guard let tab = model.selectedTab, tab.kind == .variants else { return nil }
        return model.projects.first { $0.url == tab.project }
    }
    /// Opens the Variant Manager's name prompt `title` with `name` prefilled.
    func openVariantPrompt(_ title: String, name: String, project: BoardViewModel.OpenProject) {
        model.variantViewStates[project.url, default: .init()].variantName = name
        model.variantViewStates[project.url, default: .init()].nameAction = title
    }
    /// The Layer Stack tab and its loaded content on `page`.
    private func stack(on page: StackupPage) -> (tab: DocumentTab, content: StackupContent)? {
        guard let tab = model.selectedTab, tab.kind == .stackup, shell?.stackPage == page, case .success(let content)?? = model.stackups[tab] else { return nil }
        return (tab, content)
    }
    /// The Layers page's selected row, its stack facts and the board's constraints editor (nil: read-only).
    public var layerEdit: (facts: StackupLayerFacts, layer: PcbLayerStack.Layer, editor: PcbConstraintsModel?)? {
        guard let found = stack(on: .layers), let layer = found.content.stack.layers.first(where: { $0.id == stackSelection }) else { return nil }
        return (StackupLayerFacts(stack: found.content.stack), layer, model.pcbConstraints(for: found.tab))
    }
    /// The editor's reason the stack or this row cannot be edited, if any.
    private func readOnly(_ edit: (facts: StackupLayerFacts, layer: PcbLayerStack.Layer, editor: PcbConstraintsModel?)) -> String? {
        guard let editor = edit.editor else { return "The board is not open for editing." }
        return editor.stackRefusal ?? edit.layer.guid.flatMap { editor.layerRefusals[$0] }
    }
    /// The Layers page's stack and the board's constraints editor (nil: read-only), a row selected or not.
    public var stackEdit: (facts: StackupLayerFacts, editor: PcbConstraintsModel?)? {
        stack(on: .layers).map { (StackupLayerFacts(stack: $0.content.stack), model.pcbConstraints(for: $0.tab)) }
    }
    public var symmetryRefusal: String? {
        stackEdit.flatMap { edit in edit.facts.symmetryRefusal(readOnly: edit.editor.map { $0.stackRefusal } ?? "The board is not open for editing.") }
    }
    public func addLayerRefusal(below: Bool) -> String? { layerEdit.flatMap { $0.facts.addRefusal($0.layer, below: below, readOnly: readOnly($0)) } }
    public var deleteLayerRefusal: String? { layerEdit.flatMap { $0.facts.deleteRefusal($0.layer, readOnly: readOnly($0)) } }
    public func moveLayerRefusal(up: Bool) -> String? { layerEdit.flatMap { $0.facts.moveRefusal($0.layer, up: up, readOnly: readOnly($0)) } }
    /// Opens the Add Layer sheet for the selected copper layer (a kind whose ids are all used is not offered).
    public func requestAddLayer(below: Bool) {
        guard addLayerRefusal(below: below) == nil, let edit = layerEdit else { return }
        edit.editor?.addRequest = .init(layer: edit.layer, below: below, title: "Add Layer \(below ? "Below" : "Above") \(edit.facts.label(edit.layer))",
                                        signal: edit.facts.canAdd(plane: false), plane: edit.facts.canAdd(plane: true))
    }

    /// The Impedances page's stack, selected profile (nil without profiles) and the board's constraints editor: Add Profile and
    /// Remove Profile.
    public var profileEdit: (stack: PcbLayerStack, profile: Int?, editor: PcbConstraintsModel?)? {
        stack(on: .impedances).map { found in
            (found.content.stack, found.content.stack.impedanceProfiles.isEmpty ? nil : model.stackupProfileIndex(found.tab), model.pcbConstraints(for: found.tab))
        }
    }
    public var addProfileRefusal: String? {
        profileEdit.flatMap { edit in edit.editor.map { $0.addProfileRefusal(edit.stack) } ?? "The board is not open for editing." }
    }
    public var removeProfileRefusal: String? {
        profileEdit.flatMap { edit in edit.editor.map { $0.removeProfileRefusal(edit.stack, profile: edit.profile) } ?? "The board is not open for editing." }
    }

    /// The Impedances page's selected routable row, its table and the board's constraints editor.
    public var impedanceRow: (table: ImpedanceTable, row: ImpedanceTable.Row, editor: PcbConstraintsModel?)? {
        guard let found = stack(on: .impedances), let index = model.stackupProfileIndex(found.tab) else { return nil }
        let table = ImpedanceTable(stack: found.content.stack, profile: index), tab = found.tab
        guard let row = table.row(stackSelection), row.routable else { return nil }
        return (table, row, model.pcbConstraints(for: tab))
    }
    /// The Drills page's selected via type (the editor's choice, else the first) and its table.
    public var viaRow: (table: DrillTable, row: DrillTable.Row, tab: DocumentTab)? {
        guard let found = stack(on: .drills), let editor = model.pcbConstraints(for: found.tab) else { return nil }
        let table = DrillTable(stack: found.content.stack, groups: editor.viaGroups ?? [], rules: found.content.drillRules, unit: EditorSettings.unit()), tab = found.tab
        return (table.row(editor.selectedVia) ?? table.rows.first).map { (table, $0, tab) }
    }
    /// The selection bar on a Layer Stack page: the selected layer (Layers), profile row, else the profile (Impedances), or via
    /// type (Drills).
    public var stackInfo: ObjectInfo? {
        let unit = EditorSettings.unit()
        if let found = stack(on: .layers), let layer = found.content.stack.layers.first(where: { $0.id == stackSelection }) {
            return StackupLayerFacts(stack: found.content.stack).info(layer, unit: unit, tracks: model.pcbConstraints(for: found.tab)?.trackCounts)
        }
        if let found = impedanceRow {
            let (table, row, editor) = found
            let name = table.stack.layers.first { $0.id == row.id }?.name
            let changed = editor?.estimates.first { $0.profileID == table.profile.id && $0.layer == name }?.inputsChanged == true
            let profile = stack(on: .impedances).map { ImpedanceFacts(stack: $0.content.stack, rules: $0.content.profileRules).info(table.profile) }
            return table.info(row, pairs: editor?.pairRouting, tracks: editor?.trackCounts, changed: changed,
                              profile: profile ?? ObjectInfo(kind: "Impedance profile", title: table.title))
        }
        if let found = stack(on: .impedances), let index = model.stackupProfileIndex(found.tab) {
            return ImpedanceFacts(stack: found.content.stack, rules: found.content.profileRules).info(found.content.stack.impedanceProfiles[index])
        }
        return viaRow.map { $0.table.info($0.row) }
    }
    /// The Impedances view's profile: the rules it drives (its Rules jump; a menu of them when several), on the Layer Stack tab.
    public var profileRules: (tab: DocumentTab, rules: [PcbRules.Rule])? {
        guard let tab = model.selectedTab, tab.kind == .stackup, shell?.stackPage == .impedances, case .success(let content)?? = model.stackups[tab],
              let index = model.stackupProfileIndex(tab) else { return nil }
        let rules = ImpedanceFacts(stack: content.stack, rules: content.profileRules).rules(using: content.stack.impedanceProfiles[index])
        return rules.isEmpty ? nil : (tab, rules)
    }
    /// The first of them.
    public var profileRule: (tab: DocumentTab, rule: Int)? { profileRules.map { ($0.tab, $0.rules[0].id) } }
    /// Where the Constraint Manager's selected cell (By Object) or rule (By Rule) leads: the impedance profile the cell names,
    /// the rule winning it, the cell the rule is scoped to, and the nets to show on the PCB.
    public struct ConstraintTargets {
        public var tab: DocumentTab
        public var profile: Int?, rule: Int?
        public var object: (domain: PcbConstraintView.Domain, cell: ConstraintsState.CellRef)?
        public var nets: [String]
    }
    public var constraintTargets: ConstraintTargets? {
        guard let state = shell?.constraints, let tab = model.selectedTab, tab.kind == .rules, case .success(let content)?? = model.rules[tab] else { return nil }
        let facts = ConstraintFacts(content: content, unit: EditorSettings.unit())
        switch state.page {
        case .byObject:
            guard let ref = state.cell, let row = facts.row(ref.row), facts.info(ref) != nil else { return nil }
            let rule = PcbConstraintView.Domain.allCases.lazy.flatMap(facts.columns).first { $0.id == ref.column }.flatMap { facts.cell(row, $0).rule }
            return .init(tab: tab, profile: facts.profileIndex(ref, profiles: content.profiles), rule: rule, nets: facts.nets(row))
        case .byRule:
            guard let id = state.rule, facts.entries[id] != nil, let target = facts.objectCell(forRule: id) else { return nil }
            return .init(tab: tab, object: (target.domain, target.cell), nets: facts.nets(target.row))
        }
    }
}
