import ParalaXSwiftUI
import SwiftUI
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import UniformTypeIdentifiers
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorSchematic
import SwiftiumEditorWorkspace

/// A library tab's canvas. Its items and symbol parts are rows of the navigator (`EditorShell`); the selection is in the shell's
/// bottom bar (`SelectionBar`), the cursor in the status bar (`CanvasStatusBar`); commands come from the menu bar, letter
/// keys, the bar's cluster and the iPad capsule (`EditorCommand`); properties open in a modal (`LibraryEditBar`) over their live
/// canvas preview.
struct LibraryView: View {
    @Bindable var viewer: LibraryViewer
    var body: some View {
        let _ = Perf.event("library.body")
        Group {
            if viewer.isSchematic { canvas }
            else if viewer.showing3D {
                Board3DPane(build:viewer.board3D,hiddenLayers:viewer.controls.hiddenLayers).task(id:viewer.revision) { await viewer.build3D() }
                    .layerRail(viewer.railLayers,name:LayerRail.standardName,controls:viewer.controls,opacity:false)
            } else { canvas.layerRail(viewer.railLayers,name:LayerRail.standardName,controls:viewer.controls) }
        }
        .modifier(EditorCanvasShell(viewer:viewer))
        .sheet(item:$viewer.footprintDraft) { draft in
            FootprintEditor(viewer:viewer,draft:draft).interactiveDismissDisabled()
        }
        .sheet(item:$viewer.componentDraft) { draft in
            SchLibComponentEditor(viewer:viewer,draft:draft).interactiveDismissDisabled()
        }
    }
    private var canvas: some View {
        DocumentCanvas(scene:viewer.scene,revision:viewer.revision,controls:viewer.controls,error:viewer.error,progress:nil,opensEmpty:true)
            .accessibilityIdentifier("library-canvas")
    }
}

/// Selection Filter (Q11): the toolbar's per-kind pick toggles in a popover; the accent colour and a count badge
/// show some kinds are off. Kinds persist per document (`EditorSettings.selectionFilterKey`).
struct SelectionFilterButton: View {
    let viewer: any CanvasEditor
    @State private var isPresented = false
    var body: some View {
        let off = viewer.selectionFilter.disabled.count
        Button { isPresented = true } label: {
            Image(systemName: "cursorarrow.and.square.on.square.dashed")
                .foregroundStyle(off > 0 ? Inspector.accent : .primary)
                .overlay(alignment: .topTrailing) {
                    if let badge = Self.badge(viewer) {
                        Text(badge).font(.system(size: 9, weight: .bold).monospacedDigit()).foregroundStyle(.white)
                            .padding(.horizontal, 3).frame(minWidth: 13, minHeight: 13).background(Inspector.accent, in: Capsule())
                            .offset(x: 7, y: -6)
                    }
                }
        }
        .help("Selection Filter").accessibilityLabel("Selection Filter").accessibilityValue(off > 0 ? "\(off) off" : "All on")
        .accessibilityIdentifier("selection-filter")
        #if DEBUG
        .task { if Self.debugOpen { try? await Task.sleep(for: .milliseconds(500)); isPresented = true } }
        #endif
        // A popover on both platforms (a few checkboxes); a compact width keeps the popover rather than a near-empty sheet.
        .popover(isPresented: $isPresented, arrowEdge: .bottom) { list.presentationCompactAdaptation(.popover) }
    }
    private var list: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Selection Filter").font(.system(size: 11, weight: .semibold)).foregroundStyle(Inspector.header)
                Spacer()
                Button("All") { viewer.selectionFilter.disabled = [] }.disabled(viewer.selectionFilter.disabled.isEmpty)
                Button("None") { viewer.selectionFilter.disabled = Set(viewer.selectionKinds) }
            }.font(.system(size: 12)).frame(minHeight: Inspector.control).padding(.bottom, 4)
            ForEach(viewer.selectionKinds, id: \.self) { kind in
                Toggle(kind, isOn: Self.binding(viewer, kind)).toggleStyle(InspectorCheckboxStyle()).accessibilityIdentifier("selection-filter-" + kind)
            }
        }
        .padding(12).frame(minWidth: 200, alignment: .leading).background(Inspector.panel)
    }
    static func binding(_ viewer: any CanvasEditor, _ kind: String) -> Binding<Bool> {
        Binding(get: { viewer.selectionFilter.allows(kind) }, set: { enabled in
            if enabled { viewer.selectionFilter.disabled.remove(kind) } else { viewer.selectionFilter.disabled.insert(kind) }
        })
    }
    #if DEBUG
    /// Screenshots: -selectionFilter YES opens it once the window is up.
    @MainActor static var debugOpen = EditorSettings.store.bool(forKey: "selectionFilter")
    #endif
    static func badge(_ viewer: any CanvasEditor) -> String? { viewer.selectionFilter.disabled.isEmpty ? nil : "\(viewer.selectionFilter.disabled.count)" }
}

/// Shared canvas dialogs: live property editing, sheet setup, and Grid and Snap.
struct EditorCanvasShell<Editor: CanvasEditor>: ViewModifier {
    @Bindable var viewer: Editor
    /// A project sheet's window model: the part Properties modal's Variants tab (Q10).
    var model: BoardViewModel? = nil
    func body(content: Content) -> some View {
        content
            .alert("Save a Copy As",isPresented:$viewer.exportNaming) {
                TextField("File name",text:$viewer.exportName)
                Button("Choose Folder…") { viewer.exporting = true; viewer.choosingFolder = true }
                Button("Cancel",role:.cancel) { }
            } message: { Text("Choose an unused file name, then the destination folder. The current file and its saved state stay selected.") }
            .fileImporter(isPresented:$viewer.choosingFolder,allowedContentTypes:[.folder]) { result in
                if case let .success(folder) = result { Task {
                    if viewer.exporting {
                        viewer.exporting = false
                        let exportName = viewer.exportName
                        guard !exportName.isEmpty,!exportName.contains(where: { "/\\:".contains($0) }),exportName != ".",exportName != ".." else { viewer.error = "Enter a plain file name."; return }
                        let started = folder.startAccessingSecurityScopedResource()
                        defer { if started { folder.stopAccessingSecurityScopedResource() } }
                        let ext = URL(filePath:viewer.tab.path).pathExtension
                        let name = exportName.lowercased().hasSuffix("."+ext.lowercased()) ? exportName : exportName+"."+ext
                        _ = await viewer.saveCopy(to:folder.appendingPathComponent(name))
                    } else if let library = viewer as? LibraryViewer { await library.grantSaveFolder(folder) }
                    else { (viewer as? SheetViewer)?.grantSaveFolder(folder) }
                } } else if case let .failure(error) = result { viewer.error = String(describing:error) }
            }
            .sheet(item: Binding(get: { viewer.draft }, set: { if $0 == nil { viewer.cancelEditing() } })) { draft in
                LibraryEditBar(viewer: viewer, draft: draft, model: model, tab: (viewer as? SheetViewer)?.propertiesTab ?? "General").id(draft.id)
                    .interactiveDismissDisabled()
            }
            .sheet(isPresented: Binding(get: { (viewer as? SheetViewer)?.editingSheet ?? false }, set: { (viewer as? SheetViewer)?.editingSheet = $0 })) {
                if let sheet = viewer as? SheetViewer { SheetSetupView(viewer: sheet) }
            }
            .sheet(isPresented:$viewer.editingGrid) { GridEditor(viewer:viewer) }
    }
}

/// K7: one compact grid and snap dialog, opened by the toolbar or Cmd-G.
struct GridEditor<Editor: CanvasEditor>: View {
    @Bindable var viewer: Editor
    /// The object snap toggles (pad and via centres, vertices, arcs).
    var objectSnap = true
    /// A board's Objects for snapping (DF-1330), which also shows the board-only targets; nil elsewhere.
    var scope: Binding<EditorSettings.SnapScope>?
    var gridBinding: Binding<Double> {
        Binding(get: { viewer.grid }, set: { viewer.grid = $0 })
    }
    var body: some View { GridSettings(unit: $viewer.unit, grid: gridBinding, snap: $viewer.snap, showGrid: $viewer.showGrid, schematic: viewer.isSchematic, store: viewer.snapStore, objectSnap: objectSnap, scope: scope) }
}

struct GridSettings: View {
    @Binding var unit: LengthUnit
    @Binding var grid: Double
    @Binding var snap: Bool
    @Binding var showGrid: Bool
    let schematic: Bool
    var store: UserDefaults = EditorSettings.store
    var presets: GridPresets = .shared
    var objectSnap = true
    var scope: Binding<EditorSettings.SnapScope>?
    @State private var step = ""
    @State private var presetIndex: Int?
    @State private var validation: String?
    @State private var revision = 0
    @Environment(\.dismiss) private var dismiss
    /// The approved mockup (S1 follow-up): three cards on a grey body, switches for the on/off rows and a tile per snap target, one
    /// page sized to its content (a scroll view only on iOS); every control and binding as before.
    var body: some View {
        ModalShell(icon: "sw.grid-snap", subtitle: schematic ? "Schematic" : "PCB") { Text("Grid and Snap") } trailing: {} content: {
            #if os(macOS)
            cards
            #else
            ScrollView { cards }
            #endif
        } footer: {
            ModalKeyHint("⌘G", "Changes apply at once")
            Spacer(minLength: 8)
            Button("Done") { dismiss() }.buttonStyle(ModalButtonStyle(prominent: true))
        }
        .font(.system(size: 12))
        #if os(macOS)
        .controlSize(.small)
        .frame(width: 380)
        #else
        .presentationDetents([.large])
        #endif
    }
    private var cards: some View {
        VStack(spacing: 12) {
            GridCard(icon: "sw.grid-snap", title: "Grid") {
                row("Units", icon: "ruler") {
                    InspectorSegmented(title: "Units", options: LengthUnit.allCases.map(\.rawValue),
                                       selection: Binding(get: { unit.rawValue }, set: { unit = LengthUnit(rawValue: $0) ?? unit }))
                }
                row("Step") {
                    HStack(spacing: 6) {
                        InspectorBox { TextField("Custom step", text: $step).labelsHidden().textFieldStyle(.plain).autocorrectionDisabled()
                            .accessibilityIdentifier("grid-custom-step").onSubmit { setStep(step) } }.frame(maxWidth: .infinity)
                        Text(unit.rawValue).foregroundStyle(Inspector.label)
                        Button("Apply") { setStep(step) }
                    }
                }
                // A chip sets the grid (the old Grid size menu) and selects the preset for Update and Remove (the old Edit Presets menu).
                row("Presets", top: true) {
                    VStack(alignment: .leading, spacing: 6) {
                        ChipFlow(spacing: 4) {
                            ForEach(Array(presets[unit].enumerated()), id: \.offset) { index, value in
                                let ticks = GridPresets.ticks(value, unit)
                                let on = abs(grid - ticks) < 0.5
                                Button {
                                    presetIndex = index; step = String(value); validation = nil; grid = ticks
                                } label: {
                                    Text(PropertyFormat.number(value, digits: 4, locale: Locale(identifier: "en_US_POSIX"))).font(.system(size: 11.5).monospacedDigit())
                                        .foregroundStyle(on ? Color.white : Inspector.text).padding(.horizontal, 7).padding(.vertical, 2)
                                        .background(on ? Inspector.accent : Inspector.track, in: RoundedRectangle(cornerRadius: 6))
                                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Inspector.accent, lineWidth: presetIndex == index ? 1.5 : 0))
                                }.buttonStyle(.plain).accessibilityLabel(PropertyFormat.length(measured: ticks, unit)).accessibilityAddTraits(on ? .isSelected : [])
                            }
                        }.accessibilityIdentifier("grid-size")
                        ChipFlow(spacing: 10) {
                            link("Add step as preset") { setPreset(step) }
                            link("Update", enabled: presetIndex != nil) { setPreset(step, at: presetIndex) }
                            link("Remove selected", enabled: presetIndex != nil) {
                                if let presetIndex { presets.remove(at: presetIndex, unit); self.presetIndex = nil }
                            }
                        }
                        if let validation { Text(validation).font(.system(size: 11.5)).foregroundStyle(.red) }
                    }
                }
                switchRow("eye", "Show Grid", $showGrid)
            }
            GridCard(icon: "sw.magnet", title: "Snap") {
                switchRow("sw.magnet", "Snap to Grid", Binding(get: { snap }, set: { snap = $0; EditorSettings.setSnap(.grid, enabled: $0, schematic: schematic, store: store) }))
            }
            if !schematic && objectSnap { objectCard }
        }
        .padding(12).frame(maxWidth: .infinity).background(Inspector.panel).fixedSize(horizontal: false, vertical: true)
        .onAppear { step = Self.stepText(grid, unit) }
        .onChange(of: grid) { step = Self.stepText(grid, unit) }
        .onChange(of: unit) { presetIndex = nil; step = Self.stepText(grid, unit); validation = nil }
    }
    private var targets: [EditorSettings.SnapTarget] { EditorSettings.SnapTarget.allCases.filter { $0 != .grid && (scope != nil || !$0.boardOnly) } }
    private func isOn(_ target: EditorSettings.SnapTarget) -> Bool { _ = revision; return EditorSettings.snap(target, schematic: false, store: store) }
    private func setAll(_ on: Bool) { for target in targets { EditorSettings.setSnap(target, enabled: on, schematic: false, store: store) }; revision += 1 }
    private var objectCard: some View {
        GridCard(icon: "sw.snap-pads", title: "Object Snap") {
            link("All") { setAll(true) }
            link("None") { setAll(false) }
        } content: {
            if let scope {
                let titles = ["All", "Current", "Off"]
                row("Objects for snapping") {
                    InspectorSegmented(title: "Objects for snapping", options: titles, selection: Binding(
                        get: { titles[EditorSettings.SnapScope.allCases.firstIndex(of: scope.wrappedValue) ?? 0] },
                        set: { title in if let i = titles.firstIndex(of: title) { scope.wrappedValue = EditorSettings.SnapScope.allCases[i] } }),
                                       icons: ["square.3.layers.3d", "square.fill", "nosign"], titled: true).accessibilityIdentifier("snap-scope")
                }
            }
            let off = scope?.wrappedValue == .off
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                ForEach(targets, id: \.self) { target in
                    let on = isOn(target)
                    Button { EditorSettings.setSnap(target, enabled: !on, schematic: false, store: store); revision += 1 } label: {
                        VStack(spacing: 4) {
                            SwiftiumIcon("sw.snap-" + target.rawValue).font(.system(size: 22))
                            Text(target.title).font(.system(size: 10.5, weight: on ? .semibold : .regular)).lineLimit(2).multilineTextAlignment(.center).minimumScaleFactor(0.85)
                        }
                        .foregroundStyle(on ? Inspector.accent : Inspector.label).padding(4).frame(maxWidth: .infinity).frame(height: 62)
                        .background(on ? Inspector.tint : Inspector.zebra, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(on ? Inspector.accent : Inspector.fieldBorder, lineWidth: on ? 1 : 0.5))
                        .overlay(alignment: .topTrailing) { if target.boardOnly { Text("B").font(.system(size: 8, weight: .bold)).foregroundStyle(Inspector.label).padding(.top, 3).padding(.trailing, 4) } }
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain).disabled(off).opacity(off ? 0.35 : 1)
                        .accessibilityLabel(target.title).accessibilityValue(on ? "On" : "Off").accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            Text(scope == nil ? "The footprint editor has no board outline, components or axis guides." : "⇧E cycles Objects for snapping on the canvas. Board-only targets are marked B.")
                .font(.system(size: 11)).foregroundStyle(Inspector.label.opacity(0.8))
        }
    }
    /// A 96 pt left-aligned label column (an optional icon) and its controls.
    private func row<C: View>(_ label: String, icon: String? = nil, top: Bool = false, @ViewBuilder _ content: () -> C) -> some View {
        HStack(alignment: top ? .top : .center, spacing: 8) {
            HStack(spacing: 5) { if let icon { SwiftiumIcon(icon).font(.system(size: 12)) }; Text(label) }
                .font(.system(size: 12)).foregroundStyle(Inspector.label).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                .frame(width: 96, alignment: .leading).padding(.top, top ? 3 : 0)
            content().frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    /// An accent-text button without a bezel.
    private func link(_ title: String, enabled: Bool = true, _ action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Inspector.accent).disabled(!enabled).opacity(enabled ? 1 : 0.4)
    }
    /// An accent icon, the title filling the row, a native switch.
    private func switchRow(_ icon: String, _ title: String, _ isOn: Binding<Bool>) -> some View {
        HStack(spacing: 8) {
            SwiftiumIcon(icon).font(.system(size: 16)).foregroundStyle(Inspector.accent)
            Text(title).font(.system(size: 13)).foregroundStyle(Inspector.text)
            Spacer(minLength: 8)
            Toggle(title, isOn: isOn).toggleStyle(.switch).labelsHidden().tint(Color(red: 0.204, green: 0.78, blue: 0.349))
        }
    }
    /// The custom step for reading (2.5399999999999996 shows 2.54); the stored grid stays exact ticks.
    static func stepText(_ grid: Double, _ unit: LengthUnit) -> String {
        PropertyFormat.number(grid / unit.ticks, digits: unit == .mm ? 4 : 3, locale: Locale(identifier: "en_US_POSIX"))
    }
    @discardableResult func setStep(_ text: String) -> Bool {
        if text == Self.stepText(grid, unit) { validation = nil; return true } // unedited: keep the exact grid, not its rounded text
        guard let ticks = GridPresets.ticks(text, unit) else { validation = "Enter a positive step up to 10 inches."; return false }
        grid = ticks; validation = nil; return true
    }
    @discardableResult func setPreset(_ text: String, at index: Int? = nil) -> Bool {
        guard presets.set(text, unit, at: index) else {
            validation = "Enter a positive, unique preset up to 10 inches."; return false
        }
        validation = nil; return true
    }
}

/// One Grid and Snap card: a 14 pt accent icon, the 11 pt uppercase title, optional trailing items, then the rows (white, radius 12, hairline).
private struct GridCard<Trailing: View, Content: View>: View {
    let icon: String
    let title: String
    let trailing: Trailing
    let content: Content
    init(icon: String, title: String, @ViewBuilder trailing: () -> Trailing, @ViewBuilder content: () -> Content) {
        self.icon = icon; self.title = title; self.trailing = trailing(); self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                SwiftiumIcon(icon).font(.system(size: 14)).foregroundStyle(Inspector.accent)
                Text(title.uppercased()).font(.system(size: 11, weight: .semibold)).foregroundStyle(Inspector.label).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                trailing
            }
            content
        }
        .padding(.vertical, 10).padding(.horizontal, 12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Inspector.field, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Inspector.separator, lineWidth: 0.5))
    }
}
extension GridCard where Trailing == EmptyView {
    init(icon: String, title: String, @ViewBuilder content: () -> Content) { self.init(icon: icon, title: title, trailing: { EmptyView() }, content: content) }
}

/// K6, J5: the properties modal over the canvas's live, isolated draft, laid out as the object's design board
/// (`InspectorLayout`, the design canvas). Done and Return commit once (Tab moves between
/// fields); Cancel and Esc roll back.
struct LibraryEditBar<Editor: CanvasEditor>: View {
    let viewer: Editor
    @Bindable var draft: LibraryPrimitiveDraft
    var model: BoardViewModel? = nil
    @FocusState private var focused: String?
    /// The shown tab; a hosted check may open on another.
    @State var tab = "General"
    @State private var filter = ""
    @State private var choosingImage = false
    @State private var footprint: [PCBSceneObject]?

    /// The working object's (a kind toggle pick converts it).
    private var kind: String { LibraryProperties.kind(draft.working) }
    private var board: String { InspectorLayout.board(draft.working) }
    /// The header's icon: the kind's, else its board's; a selection of several kinds shows the selection's.
    private var icon: String {
        if draft.isMultiple, Set(draft.boards).count > 1 { return SelectionBar.kindSymbol("Selection") }
        let symbol = SelectionBar.kindSymbol(kind)
        return symbol.hasPrefix("questionmark") ? SelectionBar.kindSymbol(board) : symbol
    }
    /// The identity's kind: a board's own name, or for a multi-selection (I3b) the count with the kind ("3 Net Labels") or
    /// "5 objects" when kinds differ.
    private var title: String {
        func name(_ board: String) -> String { ["Text": "Text String", "Image": "Graphic", "PCB String": "String", "PCB Arc": "Arc"][board] ?? board }
        guard draft.isMultiple else { return name(board) }
        return Set(draft.boards).count == 1 ? Self.count(draft.objects.count, name(board)) : "\(draft.objects.count) objects"
    }
    /// "3 Net Labels", "2 Bus Entries", "4 Buses".
    static func count(_ n: Int, _ noun: String) -> String { LibraryPrimitiveDraft.count(n, noun) }
    private var blocks: [InspectorBlock] { InspectorLayout.resolve(board, draft.properties) }
    /// One placed part of a project with variants (Q10).
    private var variants: (project: URL, matrix: VariantMatrix, component: VariantMatrix.Component)? {
        guard !draft.isMultiple, board == "Part", viewer is SheetViewer else { return nil }
        return model?.partVariants()
    }
    /// Part and Sheet Symbol have tabs (their boards' 36 pt top bar).
    private var tabs: [(String, Int?)] {
        if draft.isMultiple { return [] }
        return switch board {
        case "Part": [("General", nil), ("Parameters", draft.parameterRows.count)] + (draft.children.isEmpty ? [] : [("Pins", draft.children.count)])
            + (variants.map { [("Variants", PartVariantsTab.differing($0.component))] } ?? [])
        case "Sheet Symbol" where draft.supportsParameters: [("General", nil), ("Parameters", draft.parameterRows.count)]
        default: []
        }
    }

    var body: some View {
        ModalShell(icon: icon, subtitle: summary) {
            Text(draft.isMultiple ? "Properties (\(title))" : kind + " Properties")
        } trailing: {} content: {
            VStack(spacing: 0) {
                if !tabs.isEmpty { InspectorTabs(tabs: tabs, selection: $tab) }
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if tab == "General" || tab == "Parameters" || recordReason != nil { header }
                        switch tab {
                        case "Parameters": parameterTable
                        case "Pins": childTable
                        case "Variants":
                            if let model, let variants {
                                PartVariantsTab(model: model, project: variants.project, matrix: variants.matrix, component: variants.component) {
                                    await viewer.applyDraft(); return viewer.draft == nil
                                }
                            }
                        default:
                            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in section(block) }
                            if !draft.children.isEmpty, board != "Part" { childTable }
                            if tabs.isEmpty, draft.supportsParameters || !draft.parameterRows.isEmpty { parameterTable }
                        }
                        if let error = draft.error {
                            Text(error).font(.system(size: 11)).foregroundStyle(.red).textSelection(.enabled).padding(12)
                        }
                    }
                }
                // On the scroll view, not the sheet root: a sheet's root container is not in the accessibility tree on macOS.
                .accessibilityElement(children: .contain).accessibilityIdentifier("library-properties-fields")
            }
            .background(Inspector.panel)
        } footer: {
            ModalKeyHint("↩", "Done"); ModalKeyHint("esc", "Cancel")
            Spacer(minLength: 8)
            // A sheet part's library source (`BoardViewModel.showInLibrary`): the edits apply first, as Done.
            if board == "Part", !draft.isMultiple, viewer is SheetViewer, let model {
                Button("Show in Library") { Task { await viewer.applyDraft(); if viewer.draft == nil { model.showInLibrary() } } }
                    .buttonStyle(ModalButtonStyle(prominent: false)).accessibilityIdentifier("library-show-in-library")
            }
            Button("Cancel", role: .cancel, action: viewer.cancelEditing).buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
            Button("Done", action: apply).buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction).accessibilityIdentifier("library-apply")
        }
        .font(.system(size: 12))
        // The content scrolls inside.
        .modalSizing(.properties)
        #if os(macOS)
        .controlSize(.small)
        .onExitCommand(perform: viewer.cancelEditing)
        #else
        .onKeyPress(.escape) { viewer.cancelEditing(); return .handled }
        #endif
        .fileImporter(isPresented: $choosingImage, allowedContentTypes: ImagePlacementPicker.types) { result in
            switch result {
            case let .success(url): if case let .node(id)? = draft.object { Task { await viewer.chooseImage(id, from: url) } }
            case let .failure(error): draft.error = String(describing: error)
            }
        }
        .task {
            // Screenshots (-properties YES): no keyboard over the modal; -propertiesTab Parameters opens that tab.
            if Self.screenshots { tab = EditorSettings.store.string(forKey: "propertiesTab") ?? tab; return }
            guard Self.autofocuses else { return }
            focused = LibraryPrimitiveDraft.firstFocus(kind: kind, Self.typed(blocks.flatMap(\.rows).flatMap(\.keys).compactMap { key in draft.properties.first { $0.key == key } }))
        }
        .onChange(of: focused) { _, key in draft.selectParameter(focused: key) }
    }
    /// The modal focuses its first typed field on open, except for screenshots and on the iPad: there the first focus brings up
    /// the keyboard over the modal and, the first time in a process, loads the keyboard frameworks on the presentation frame
    /// (about 600 ms of the iPad simulator's footprint Tab, perf-ipad B274). The user taps a field to type.
    static var autofocuses: Bool {
        #if os(iOS)
        false
        #else
        !screenshots
        #endif
    }
    static var screenshots: Bool {
        #if DEBUG
        EditorSettings.store.bool(forKey: "properties") || EditorSettings.store.bool(forKey: "libraryProperties")
        #else
        false
        #endif
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            if tab == "General" { preview }
            // The kind and summary are the modal header's.
            if let reason = recordReason { Text(reason).font(.system(size: 10.5)).foregroundStyle(Inspector.label) }
            if tab == "General", !draft.isMultiple, case let kinds = shapeKinds, kinds.count > 1 {
                InspectorSegmented(title: "Kind", options: kinds, selection: Binding(get: { draft.shapeKind }, set: pick),
                                   icons: kinds.map { ["Polygon": "sw.symbol-polygon", "Full Circle": "sw.full-circle"][$0] ?? SelectionBar.kindSymbol($0) }, titled: true)
                    .accessibilityIdentifier("library-kind")
            }
            if tab == "Parameters" {
                InspectorBox(prefix: nil) {
                    Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(Inspector.label)
                    TextField("Filter parameters", text: $filter).textFieldStyle(.plain).autocorrectionDisabled()
                }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading).overlay(alignment: .bottom) { Inspector.separator.frame(height: 1) }
    }
    /// QM-U3: the board's kinds a pick can reach (see `CanvasEditor.shapeKinds`).
    var shapeKinds: [String] { viewer.shapeKinds(draft) }
    func pick(_ kind: String) { viewer.pickKind(kind, draft: draft) }
    /// Only the draft's drawing as the canvas draws it (empty while it draws nothing, an invalid value); for an object the scene
    /// does not draw (`draftPreview(for:)` nil), one object's dimension diagram (it would misstate a set's values).
    @ViewBuilder private var preview: some View {
        let paper = viewer.isSchematic ? ((viewer as? SheetViewer)?.scene?.objects.first?.color ?? DisplaySettings.theme.paper) : nil
        // The sheet animates out after the draft ends (Esc/Done clear the overlay): the viewer keeps what it showed.
        let drawn = viewer.draftPreview(for: draft)
        Group {
            if let objects = drawn {
                HStack(spacing: 8) {
                    PropertyScenePreview(objects: objects, paper: paper, opacity: viewer.controls.opacity, label: title + " preview")
                    // A placed part: its footprint beside the symbol, as the project's PCB places it.
                    if let footprint { PropertyScenePreview(objects: footprint, paper: nil, opacity: 1, label: "Footprint preview") }
                }
            } else if !draft.isMultiple { PropertyDimensionDiagram(object: draft.previewObject, context: draft.context) }
        }
        .task(id: board == "Part" ? partDesignator : nil) {
            footprint = nil
            guard board == "Part", let designator = partDesignator, let model, let sheet = viewer as? SheetViewer else { return }
            // Typing in the Designator field restarts this; wait for a pause before reading the PCB scene.
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let found = await model.placedFootprint(designator, in: sheet.tab.project)
            if !Task.isCancelled { footprint = found }
        }
    }
    private var partDesignator: String? {
        guard !draft.isMultiple, let property = draft.properties.first(where: { $0.key == "Designator" }) else { return nil }
        return draft.fields["Designator"] ?? property.value
    }
    /// A record kept as stored, or a multi-selection's read-only rows: their one reason, shown once rather than under each field.
    private var recordReason: String? {
        let reasons = Set(draft.properties.filter { !draft.isMultiple || !$0.editable && !InspectorLayout.summaryKeys.contains($0.key) }.map(\.reason))
        return reasons.count == 1 ? reasons.first! : nil
    }
    /// The identity line: the object's name and read-only facts; for a multi-selection, the kinds when they differ, the values
    /// the objects share, and how many differ.
    private var summary: String {
        func value(_ key: String) -> String? { draft.properties.first { $0.key == key && !$0.mixed }.map { (draft.fields[key] ?? $0.value).components(separatedBy: "\n")[0] } }
        var parts = ["Designator", "Comment", "Name", "Text", "Net", "Layer", "Library reference", "Font type", "Sheet"].compactMap(value)
            .reduce(into: [String]()) { if !$1.isEmpty, !$0.contains($1) { $0.append($1) } }
        if let segments = value("Segments") { parts.append(segments + (segments == "1" ? " segment" : " segments")) }
        if let length = draft.properties.first(where: { $0.key == "Length" && !$0.editable && !$0.mixed }) { parts.append(length.value) }
        // The Image board's "logo.png · embedded": the file's own name (a linked path's last component) and its storage.
        if board == "Image", let file = value("File name"), let embedded = value("Embedded") {
            parts += [file.split(whereSeparator: { "/\\".contains($0) }).last.map(String.init) ?? file, embedded == "Yes" ? "embedded" : "linked"]
        }
        if draft.isMultiple {
            let boards = draft.boards.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            if boards.count > 1 { parts = boards.map { b in Self.count(draft.boards.filter { $0 == b }.count, b) } + parts }
            let mixed = draft.properties.filter(\.mixed).count
            if mixed > 0 { parts.append(Self.count(mixed, "mixed value")) }
        }
        return parts.prefix(4).joined(separator: " · ")
    }

    // MARK: Sections and rows

    private func section(_ block: InspectorBlock) -> some View {
        let points = block.rows.contains { $0.keys.contains { key in draft.properties.first { $0.key == key }?.kind == .points } }
        // Mixed kinds: the first kind's board orders the common keys; the rest (More) stays open.
        return InspectorSection(title: block.title, note: points ? draft.unit.rawValue : nil, collapsed: block.title == "More" && InspectorLayout.designed.contains(board) && Set(draft.boards).count == 1) {
            ForEach(block.rows.indices.filter { shows(block.rows[$0]) }, id: \.self) { i in row(block.rows[i]) }
        }
    }
    /// No ERC: the violation and pair lists and other stored suppressions only for specific violations, the latter when present.
    private func shows(_ r: InspectorRow) -> Bool {
        guard board == "No ERC", let key = r.keys.first else { return true }
        let specific = draft.fields["Suppress"] == "Specific violations"
        switch key {
        case "Suppressed violations", "Connection pairs": return specific
        case "Other stored suppressions": return specific && draft.properties.contains { $0.key == key && ($0.mixed || !$0.value.isEmpty) }
        default: return true
        }
    }
    @ViewBuilder private func row(_ r: InspectorRow) -> some View {
        let props = r.keys.compactMap { key in draft.properties.first { $0.key == key } }
        if let lead = props.first {
            VStack(alignment: .leading, spacing: 0) {
                if r.label.isEmpty, lead.kind == .lines || lead.kind == .points || lead.key == "Stack mode" { control(lead, caption: nil, row: r, multi: false) }
                // A checklist, full width, draws its own caption (beside the count of a short list).
                else if checklist(lead), lead.editable { control(lead, caption: r.label, row: r, multi: false) }
                else if tiles(lead), lead.editable {
                    // The boards' captioned tile grid, full width.
                    Text(r.label).font(.system(size: 11)).foregroundStyle(Inspector.label).padding(.leading, 2).padding(.bottom, 4)
                    control(lead, caption: nil, row: r, multi: false)
                }
                else { InspectorLabeled(label: r.label, top: props.count > 2 && lead.kind != .length || lead.kind == .lines || lead.key == "Justification") { controls(props, r) } }
            }
            .accessibilityElement(children: .contain).accessibilityLabel(r.label.isEmpty ? lead.key : r.label)
            .accessibilityIdentifier("library-row-" + lead.key)
        }
    }
    @ViewBuilder private func controls(_ props: [LibraryProperty], _ r: InspectorRow) -> some View {
        let flags = props.allSatisfy { $0.kind == .flag && $0.editable && !(r.caption(props.firstIndex(of: $0) ?? 0) ?? "").hasSuffix("eye") }
        if flags, r.label == "Options" || props.count > 2 {
            VStack(alignment: .leading, spacing: 4) { ForEach(props.indices, id: \.self) { i in control(props[i], caption: caption(i, props, r), row: r, multi: true) } }
        } else if props[0].key == "Justification" {
            control(props[0], caption: nil, row: r, multi: true)
            VStack(alignment: .leading, spacing: 4) { ForEach(props.indices.dropFirst(), id: \.self) { i in control(props[i], caption: caption(i, props, r), row: r, multi: true) } }
        } else if props[0].key == "Start angle", props.count == 2 {
            InspectorDial(start: numericText(props[0]), end: numericText(props[1]), locale: draft.context.locale).disabled(!props.allSatisfy(\.editable))
            VStack(spacing: 6) { ForEach(props.indices, id: \.self) { i in control(props[i], caption: caption(i, props, r), row: r, multi: false) } }
        } else {
            ForEach(props.indices, id: \.self) { i in control(props[i], caption: caption(i, props, r), row: r, multi: props.count > 1) }
            // The Image board's folder button beside File: one placed image of an editable document (not a floating paste's, B1887:
            // its record is not on the sheet yet).
            if board == "Image", props[0].key == "File name", viewer.canEdit, !draft.isMultiple, draft.object != nil, (viewer as? SheetViewer)?.pasted == nil {
                Button { choosingImage = true } label: {
                    Image(systemName: "folder").font(.system(size: 12)).foregroundStyle(Inspector.label)
                        .frame(width: Inspector.control, height: Inspector.control).contentShape(Rectangle())
                }.buttonStyle(.plain).help("Choose…").accessibilityLabel("Choose image file").accessibilityIdentifier("library-choose-image")
            }
        }
    }
    /// A row's caption for its `i`th key: the layout's, else X and Y for a pair of numbers.
    private func caption(_ i: Int, _ props: [LibraryProperty], _ r: InspectorRow) -> String? {
        if let caption = r.caption(i) { return caption }
        let numbers = props.filter { [.length, .angle, .integer, .percent].contains($0.kind) }
        return numbers.count == 2 && props.count == 2 ? ["X", "Y"][i] : nil
    }
    /// Power port styles and pad shapes are glyph tiles.
    private func tiles(_ p: LibraryProperty) -> Bool {
        board == "Power Port" && p.key == "Style" || board == "Pad" && p.key.hasSuffix("hape") && !p.key.hasPrefix("Hole") || board == "No ERC" && p.key == "Symbol"
    }
    private func checklist(_ p: LibraryProperty) -> Bool { if case .multiChoice = p.kind { true } else { false } }

    @ViewBuilder private func control(_ p: LibraryProperty, caption: String?, row: InspectorRow, multi: Bool) -> some View {
        let id = "library-field-" + p.key
        if !p.editable {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if let caption { Text(caption).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Inspector.label) }
                    Text(p.mixed ? "Mixed" : p.value.isEmpty ? "—" : p.value).foregroundStyle(p.mixed ? Inspector.label : Inspector.text).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }.frame(minHeight: Inspector.control)
                if let reason = p.reason, recordReason == nil { Text(reason).font(.system(size: 10.5)).foregroundStyle(Inspector.label).fixedSize(horizontal: false, vertical: true) }
            }.frame(maxWidth: .infinity, alignment: .leading).help(p.reason ?? "This value is calculated or kept unchanged.").accessibilityIdentifier(id)
        } else {
            switch p.kind {
            // Mixed (I3b): a choice's segments, tiles or anchor show none chosen (its text is empty), a pop-up shows "—".
            case .flag:
                if caption == "eye" || caption == "!eye" || caption == "link" {
                    let inverted = caption == "!eye"
                    InspectorIconToggle(title: p.key, isOn: Binding(get: { (draft.fields[p.key] == "Yes") != inverted }, set: { choice(p.key).wrappedValue = $0 != inverted ? "Yes" : "No" }), mixed: p.mixed) {
                        Image(systemName: caption == "link" ? "link" : p.mixed || (draft.fields[p.key] == "Yes") != inverted ? "eye" : "eye.slash")
                    }.accessibilityIdentifier(id)
                } else if let titles = caption?.components(separatedBy: "|"), titles.count == 2 {
                    // A flag as two segments (the Image board's Storage: Embedded or Linked); mixed shows none chosen.
                    InspectorSegmented(title: p.key, options: titles, selection: Binding(get: { p.mixed && (draft.fields[p.key] ?? "").isEmpty ? "" : titles[draft.fields[p.key] == "Yes" ? 0 : 1] },
                                                                                       set: { choice(p.key).wrappedValue = $0 == titles[0] ? "Yes" : "No" })).accessibilityIdentifier(id)
                } else {
                    Toggle(caption ?? p.key, isOn: Binding(get: { draft.fields[p.key] == "Yes" }, set: { choice(p.key).wrappedValue = $0 ? "Yes" : "No" }))
                        .toggleStyle(InspectorCheckboxStyle(mixed: p.mixed)).accessibilityIdentifier(id)
                }
            case let .choice(options) where p.key == "Justification" && options.count == 9:
                InspectorAnchor(options: options, selection: choice(p.key)).accessibilityIdentifier("library-justification")
            case let .choice(options):
                if tiles(p) {
                    InspectorTiles(title: p.key, options: options, selection: choice(p.key), columns: board == "Pad" || board == "No ERC" ? options.count : 4).accessibilityIdentifier(id)
                } else if p.key == "Alignment" {
                    let order = ["Left", "Center", "Right"].filter(options.contains)
                    InspectorSegmented(title: p.key, options: order, selection: choice(p.key), icons: order.map { "text.align" + $0.lowercased() }).accessibilityIdentifier(id)
                } else if p.key.hasSuffix("ine width") || p.key == "Line style" || row.label == "Border" && options.count == 4 {
                    InspectorSegmented(title: p.key, options: options, selection: choice(p.key), glyph: p.key == "Line style" ? .styles : .widths).accessibilityIdentifier(id)
                } else if !p.key.hasSuffix("ayer"), Self.segmented(options) || p.key == "Stack mode" || board == "No ERC" && p.key == "Suppress" {
                    // Layers are pop-ups on the boards; a mask mode is a 110 pt Rule / Manual beside its value.
                    InspectorSegmented(title: p.key, options: options, selection: choice(p.key)).frame(width: multi || p.key.hasSuffix(" mask") ? 110 : nil).accessibilityIdentifier(id)
                } else {
                    InspectorPopup(title: p.key, options: (p.mixed ? ["—"] : []) + options, selection: p.mixed ? mixedChoice(p.key) : choice(p.key)).accessibilityIdentifier(id)
                }
            case .multiChoice:
                // Mixed (I3b): per value, checked on every object, on none, or indeterminate; the first click starts from every
                // value any object has (an indeterminate one turns on for all), as the list then shows.
                let each = p.mixed ? draft.values(p.key).map { Set(InspectorChecklist.values($0)) } : [Set(InspectorChecklist.values(draft.fields[p.key] ?? ""))]
                let all = each.dropFirst().reduce(each.first ?? []) { $0.intersection($1) }, any = each.reduce(Set<String>()) { $0.union($1) }
                InspectorChecklist(title: p.key, caption: caption, options: p.options, selected: all, mixed: any.subtracting(all)) { value, on in
                    choice(p.key).wrappedValue = InspectorChecklist.toggled(any, value, on: on, options: p.options)
                }.accessibilityElement(children: .contain).accessibilityIdentifier(id)
            case .points where p.mixed:
                InspectorBox { TextField("Mixed", text: text(p.key)).textFieldStyle(.plain).onSubmit(apply).accessibilityIdentifier(id) }
            case .color:
                // Mixed until a colour is picked or typed.
                let mixed = p.mixed && (draft.fields[p.key] ?? "").isEmpty
                if row.label == "Note color" { InspectorPalette(hex: text(p.key), mixed: mixed).accessibilityIdentifier(id) }
                else if row.label == "Colors" {
                    VStack(spacing: 3) {
                        InspectorSwatch(title: p.key, hex: text(p.key), width: .infinity, mixed: mixed).accessibilityIdentifier(id)
                        Text(caption ?? p.key).font(.system(size: 10.5)).foregroundStyle(Inspector.label)
                    }
                } else {
                    InspectorSwatch(title: p.key, hex: text(p.key), mixed: mixed)
                    if !multi || row.keys.count == 2 && row.keys.last == p.key {
                        InspectorBox { TextField(p.mixed ? "Mixed" : "Hex color", text: text(p.key)).textFieldStyle(.plain).autocorrectionDisabled().onSubmit(apply).focused($focused, equals: p.key) }
                            .frame(width: 80).accessibilityIdentifier(id)
                    }
                }
            case let .font(families):
                InspectorFont(text: text(p.key), families: families, locale: draft.context.locale, values: draft.fontValues(p.key), edit: draft.isMultiple ? { component, text in draft.editFont(p.key, component: component, text: text) } : nil).accessibilityElement(children: .contain).accessibilityIdentifier(id)
            case .lines:
                // Multiline input keeps the platform's line insertion; submission confirms the modal.
                TextField(p.mixed ? "Mixed" : p.key, text: text(p.key), axis: .vertical).lineLimit(3...8).labelsHidden().textFieldStyle(.plain).autocorrectionDisabled()
                    .font(.system(size: 12)).padding(.horizontal, 6).padding(.vertical, 4).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Inspector.field, in: RoundedRectangle(cornerRadius: 5)).overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Inspector.fieldBorder))
                    .focused($focused, equals: p.key).onSubmit(apply).accessibilityIdentifier(id)
            case .points:
                // Polygon and region outlines close (3 points), a Bezier adds whole cubic segments (4, then 3 at a time).
                InspectorVertexTable(text: text(p.key), key: p.key, unit: draft.unit, locale: draft.context.locale, step: Int64(max(1, viewer.grid).rounded()),
                                     minimum: kind == "Bezier" ? 4 : ["Polygon", "Region", "Blanket"].contains(kind) ? 3 : 2, stride: kind == "Bezier" ? 3 : 1,
                                     autofocus: Self.autofocuses && Self.typed(draft.properties).first == p.key,
                                     labels: board == "Bus Entry" ? ["Start", "End"] : nil).onSubmit(apply)
                    .accessibilityElement(children: .contain).accessibilityIdentifier(id)
            default:
                let suffix = p.kind == .length ? draft.unit.rawValue : p.kind == .angle ? "°" : p.kind == .percent ? "%" : nil
                let box = InspectorBox(prefix: caption, suffix: suffix) {
                    TextField(p.mixed ? "Mixed" : p.key, text: numericText(p)).labelsHidden().textFieldStyle(.plain).autocorrectionDisabled().numericKeyboard()
                        .focused($focused, equals: p.key).onSubmit(apply).accessibilityIdentifier(id)
                }
                // A free rotation has the quarter turns beside it (the PCB boards).
                if let width = ["Text margin": 90, "Corner radius": 84][p.key] { box.frame(width: CGFloat(width)) }
                else if p.kind == .angle, p.key == "Rotation" {
                    box.frame(width: 84)
                    InspectorSegmented(title: "Quarter turns", options: ["0", "90", "180", "270"],
                                       selection: numericText(p))
                } else { box }
            }
        }
    }

    // MARK: Tables

    private var parameterTable: some View {
        let shown = draft.parameterRows.indices.filter { i in filter.isEmpty || [draft.parameterRows[i].name, draft.parameterRows[i].value].contains { $0.localizedCaseInsensitiveContains(filter) } }
        return InspectorSection(title: "Parameters", note: "\(draft.parameterRows.count)") {
            savedParameterTable(shown).font(.system(size: 12))
        }
    }
    private func savedParameterTable(_ shown: [Int]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            InspectorTable(columns: [("", 26), ("Name", 110), ("Value", nil)], add: {
                let row = LibraryPrimitiveDraft.ParameterRow(name: "Parameter", value: "", visible: false)
                draft.parameterRows.append(row); draft.selectedParameter = row.id
            }, remove: draft.removeSelectedParameter, canRemove: draft.selectedParameter != nil, addTitle: "Add Parameter", removeTitle: "Remove Parameter") {
                ForEach(Array(shown.enumerated()), id: \.element) { n, i in
                    let row = draft.parameterRows[i], selected = draft.selectedParameter == row.id
                    InspectorTableRow(index: n, selected: selected) {
                        Button { draft.selectedParameter = row.id; draft.parameterRows[i].visible.toggle() } label: {
                            Image(systemName: row.visible ? "eye" : "eye.slash").font(.system(size: 10)).frame(width: 26, height: Inspector.control).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityLabel("Visible").accessibilityValue(row.visible ? "Yes" : "No")
                        TextField("Name", text: $draft.parameterRows[i].name).textFieldStyle(.plain).padding(.horizontal, 8).frame(width: 110)
                            .focused($focused, equals: "parameter-name-\(row.id)").onSubmit(apply)
                        TextField("Value", text: $draft.parameterRows[i].value).textFieldStyle(.plain).padding(.horizontal, 8)
                            .focused($focused, equals: "parameter-value-\(row.id)").onSubmit(apply)
                    }.contentShape(Rectangle()).simultaneousGesture(TapGesture().onEnded { draft.selectedParameter = row.id })
                }
            }
            if let index = draft.parameterRows.firstIndex(where: { $0.id == draft.selectedParameter }) {
                InspectorSection(title: "Selected Parameter") {
                    InspectorLabeled(label: "Name") {
                        InspectorBox { TextField("Name", text: $draft.parameterRows[index].name).textFieldStyle(.plain).onSubmit(apply) }
                    }
                    InspectorLabeled(label: "Value") {
                        InspectorBox { TextField("Value", text: $draft.parameterRows[index].value).textFieldStyle(.plain).onSubmit(apply) }
                        InspectorIconToggle(title: "Visible", isOn: $draft.parameterRows[index].visible) { Image(systemName: draft.parameterRows[index].visible ? "eye" : "eye.slash") }
                    }
                }
            }
        }
    }
    /// A part's pins, a sheet symbol's or harness connector's entries, read from their own schema (read-only here).
    private var childTable: some View {
        let pins = board == "Part"
        let columns: [(String, CGFloat?)] = pins ? [("Pin", 44), ("Name", nil), ("Type", 94), ("", 24)] : board == "Sheet Symbol" ? [("Name", nil), ("I/O Type", 96)] : [("Name", nil)]
        return InspectorSection(title: pins ? "Pins" : board == "Sheet Symbol" ? "Sheet Entries" : "Entries", note: "\(draft.children.count)") {
            InspectorTable(columns: columns) {
                ForEach(draft.children.indices, id: \.self) { i in
                    let values = Dictionary(LibraryProperties.fields(.init(.node(draft.children[i])), draft.context).map { ($0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
                    InspectorTableRow(index: i) {
                        if pins {
                            Text(values["Designator"] ?? "").padding(.horizontal, 8).frame(width: 44, alignment: .leading)
                            Text(values["Name"] ?? "").padding(.horizontal, 8).frame(maxWidth: .infinity, alignment: .leading)
                            Text(values["Electrical type"] ?? "").foregroundStyle(Inspector.label).padding(.horizontal, 8).frame(width: 94, alignment: .leading)
                            Image(systemName: "eye.slash").font(.system(size: 10)).foregroundStyle(Inspector.label).opacity(values["Hidden"] == "Yes" ? 1 : 0).frame(width: 24)
                        } else {
                            Text(values["Name"] ?? "").padding(.horizontal, 8).frame(maxWidth: .infinity, alignment: .leading)
                            if board == "Sheet Symbol" { Text(values["IO type"] ?? "—").foregroundStyle(Inspector.label).padding(.horizontal, 8).frame(width: 96, alignment: .leading) }
                        }
                    }.lineLimit(1)
                }
            }
        }
    }

    // MARK: Values

    /// The fields the keyboard moves through: editable typed values (choices, flags, colours and fonts take a click).
    static func typed(_ properties: [LibraryProperty]) -> [String] { LibraryPrimitiveDraft.typed(properties) }
    static func segmented(_ options: [String]) -> Bool { LibraryPrimitiveDraft.segmented(options) }
    private func apply() { Task { await viewer.applyDraft() } }
    /// Setters skip an unchanged write: iOS writes a field's text back on focus, which would touch a mixed field (B210).
    private func text(_ key: String) -> Binding<String> {
        Binding(get: { draft.fields[key] ?? "" }, set: { if $0 != (draft.fields[key] ?? "") { draft.edit(key, $0) } })
    }
    /// A choice or a flag applies at once.
    private func mixedChoice(_ key: String) -> Binding<String> {
        Binding(get: { draft.fields[key].flatMap { $0.isEmpty ? nil : $0 } ?? "—" }, set: { if $0 != "—" { choice(key).wrappedValue = $0 } })
    }
    private func choice(_ key: String) -> Binding<String> { Binding(get: { draft.fields[key] ?? "" }, set: { draft.edit(key, $0); draft.refresh() }) }
    /// A number's text without its unit, which the field shows inside (a length's, typed with another unit, is kept).
    func numericText(_ p: LibraryProperty) -> Binding<String> {
        Binding(get: { draft.numericText(p) }, set: { if $0 != draft.numericText(p) { draft.setNumericText(p, $0) } })
    }
}
