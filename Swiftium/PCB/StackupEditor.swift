import SwiftiumDerived
import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import SwiftUI
import SwiftiumEditor

/// A PCB's Layer Stack tab (StackupZ board): Layers (layer table, cut-away and detail strip), Impedances (Altium's saved impedance
/// profiles and trace solutions beside Swiftium's closed-form estimate) and Drills (via types and saved drill pairs); "—" where the file stores no value.
/// With the board's editor (owner decision 2026-10-27) the fields the writer edits are text fields, each committed as one
/// transaction; a board whose stack the writer refuses is read-only with the reason. Add Layer (its sheet) and Delete Layer (its
/// confirmation) are the cluster's, for a board or a `.stackup` file alike.
struct StackupEditor: View {
    typealias Page = StackupPage

    /// nil while loading.
    let state: Result<StackupContent, Error>?
    @Binding var page: Page
    @Binding var selection: PcbLayerStack.Layer.ID?
    /// The selected impedance profile (an index in `impedanceProfiles`).
    @Binding var profile: Int?
    /// The board's constraints editor or a `.stackup` file's (`StackupFileEditor`); nil: read-only.
    var editor: (any StackupEditing)?
    /// The Drills page's chosen via type (`ViaGroup.id`) without an editor (tests); with one it is the editor's (the selection
    /// bar and its Show on Board read it).
    @State private var chosenVia: String?

    private var viaChoice: String? {
        get { editor?.selectedVia ?? chosenVia }
        nonmutating set { if let editor { editor.selectedVia = newValue } else { chosenVia = newValue } }
    }
    @AppStorage(EditorSettings.unitKey, store: EditorSettings.store) private var appUnit = LengthUnit.mil
    /// A fixed unit (the template Stackups page shows the template's); nil: the app's.
    var fixedUnit: LengthUnit?
    private var unit: LengthUnit { fixedUnit ?? appUnit }
    /// The cut-away's 3D / Section / 1:1 choice; nil: `launchCutaway`.
    @State private var chosenCutaway: StackupCutawayGeometry.Mode?
    /// The window toolbar's choice (`EditorShell.tabViews`); nil (tests): this view's own.
    var cutawayMode: Binding<StackupCutawayGeometry.Mode>?
    private var cutaway: Binding<StackupCutawayGeometry.Mode> { cutawayMode ?? Binding { chosenCutaway ?? launchCutaway } set: { chosenCutaway = $0 } }
    #if DEBUG
    /// Screenshots: -stackupView <3D|Section|1:1>. A stored property, read as the view is made: a test's isolated settings are
    /// its task's, which neither `.task` nor a lazily made `@State` value sees.
    static var launchCutaway: StackupCutawayGeometry.Mode { EditorSettings.store.string(forKey: "stackupView").flatMap(StackupCutawayGeometry.Mode.init) ?? .iso }
    private let launchCutaway = Self.launchCutaway
    /// Screenshots: -stackupVia <Through|Blind|Buried|span such as "L1 – L2">, the Drills page's first type of that kind or span.
    private let launchVia = EditorSettings.store.string(forKey: "stackupVia")
    #else
    static var launchCutaway: StackupCutawayGeometry.Mode { .iso }
    private let launchCutaway = Self.launchCutaway
    #endif
    /// Edits are offered: an editor whose writer accepts this board's stack.
    private var editing: Bool { editor != nil && editor?.stackRefusal == nil }

    var body: some View {
        switch state {
        case nil: ProgressView("Reading layer stack…")
        case .failure(let error)?:
            ContentUnavailableView { Label("Layer Stack Unavailable", icon: DocumentTab.Kind.stackup.symbol) } description: { Text(String(describing: error)) }
        case .success(let content)?:
            let facts = ImpedanceFacts(stack: content.stack, rules: content.profileRules)
            // The page is the window toolbar's segmented control (`EditorShell.toolbar`).
            VStack(spacing: 0) {
                if let reason = editor?.stackRefusal, page != .drills {
                    Label("Read-only: \(reason)", systemImage: "lock").font(.system(size: 12)).foregroundStyle(Inspector.header)
                        .padding(.horizontal, 14).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading).background(Inspector.panel)
                        .accessibilityIdentifier("stack-read-only")
                    Divider()
                }
                if let notice = editor?.notice {
                    HStack(alignment: .top) {
                        Label(notice, systemImage: "info.circle").font(.system(size: 12)).foregroundStyle(Inspector.header).textSelection(.enabled)
                        Spacer()
                        Button("Dismiss") { editor?.notice = nil }.buttonStyle(.borderless)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 6).background(Inspector.panel).accessibilityIdentifier("stack-notice")
                    Divider()
                }
                switch page {
                case .layers: layers(content.stack)
                case .impedances: impedances(facts).modifier(ProfileRequests(editor: editor, stack: content.stack, profile: $profile))
                case .drills: drills(content)
                }
            }
            .background(Inspector.field)
            .sheet(item: Binding { editor?.addRequest } set: { editor?.addRequest = $0 }) { request in
                if let editor {
                    // The new layer selected, in the version that shows it (row ids move with the insertion).
                    AddLayerSheet(request: request, editor: editor) { selection = $0 }
                }
            }
            .confirmationDialog(editor?.deleteRequest?.message ?? "", isPresented: Binding { editor?.deleteRequest != nil } set: { if !$0 { editor?.deleteRequest = nil } },
                                titleVisibility: .visible) {
                Button("Delete Layer", role: .destructive) {
                    // The board's selection falls to the surviving neighbour; a refusal (what uses the layer) goes to the window's banner.
                    guard let editor, let request = editor.deleteRequest else { return }
                    Task { _ = await editor.confirmDelete(request) }
                }
                .accessibilityIdentifier("delete-layer-confirm")
                Button("Cancel", role: .cancel) {}
            }
            .overlay(alignment: .top) {
                if let work = editor?.layerWork, editor?.addRequest == nil {
                    ProgressView(work).font(.system(size: 12)).padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule()).padding(.top, 10).accessibilityIdentifier("layer-work")
                }
            }
            #if DEBUG
            .task {
                // Screenshots: -stackupPage <Layers|Impedances|Drills>, -select layer:<name> or profile:<name>.
                if let shown = EditorSettings.store.string(forKey: "stackupPage").flatMap(Page.init(launch:)) { page = shown }
                // -stackupVia: applied by the editor once the via types are grouped (the count runs off the main actor).
                if let launchVia { editor?.requestVia(launchVia) }
                if let target = DebugSelect.target, target.kind == "layer" { selection = content.stack.layers.first { $0.name == target.name }?.id }
                if let target = DebugSelect.target, target.kind == "profile" {
                    profile = content.stack.impedanceProfiles.firstIndex { facts.name($0) == target.name }
                }
            }
            #endif
        }
    }

    // MARK: Layers

    /// Each table column's minimum, room for its control: on iPad the Type menu and the Dk field with its stepper are wider.
    #if os(macOS)
    static let columnMinimums: [CGFloat] = [24, 150, 90, 70, 70, 100, 44, 70]
    #else
    static let columnMinimums: [CGFloat] = [24, 150, 130, 80, 80, 170, 50, 80]
    #endif
    /// The table's width with every column at its minimum (24 points of cell padding each).
    static let tableMinimum = columnMinimums.reduce(0, +) + CGFloat(columnMinimums.count) * 24
    /// The cut-away's narrowest width beside the table.
    static let cutawayMinimum: CGFloat = 380

    /// The table beside the cut-away (owner board StackupIso) when both fit at their minimums, else the cut-away above the
    /// table, which scrolls sideways below its minimum width (never squeezed); the selected row's detail strip below.
    private func layers(_ stack: PcbLayerStack) -> some View {
        GeometryReader { geometry in
            let width = geometry.size.width, wide = width >= Self.tableMinimum + Self.cutawayMinimum
            VStack(spacing: 0) {
                if wide {
                    HStack(spacing: 0) {
                        tablePane(stack, width: max(Self.tableMinimum, width * 0.56)).frame(width: max(Self.tableMinimum, width * 0.56))
                        Divider()
                        StackupCutaway(stack: stack, selection: $selection, mode: cutaway, unit: unit)
                    }
                } else {
                    StackupCutaway(stack: stack, selection: $selection, mode: cutaway, unit: unit).frame(height: min(320, geometry.size.height * 0.3))
                    Divider()
                    tablePane(stack, width: width)
                }
            }
        }
    }

    private func tablePane(_ stack: PcbLayerStack, width: CGFloat) -> some View {
        let facts = StackupLayerFacts(stack: stack)
        return VStack(spacing: 0) {
            if width < Self.tableMinimum {
                // The scroll view would size the table to its full height; the table keeps the height it is given.
                GeometryReader { g in ScrollView(.horizontal) { table(stack).frame(width: Self.tableMinimum, height: g.size.height) } }
            } else {
                table(stack)
            }
            Label { Text(facts.summary(unit)) } icon: { Circle().fill(facts.asymmetry == nil ? Palette.green : Palette.amber).frame(width: 8, height: 8) }
                .font(.system(size: 12)).foregroundStyle(facts.asymmetry == nil ? Palette.green : Palette.amber)
                .padding(.horizontal, 14).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("stack-symmetry")
            Divider()
            rawProperties(stack)
        }
    }

    private func table(_ stack: PcbLayerStack) -> some View {
        let position = Dictionary(uniqueKeysWithValues: stack.layers.enumerated().map { ($1.id, $0 + 1) })
        let w = Self.columnMinimums
        return Table(stack.layers, selection: $selection) {
            TableColumn("#") { Text("\(position[$0.id] ?? 0)").monospacedDigit().foregroundStyle(Inspector.label) }.width(min: w[0], ideal: 30, max: 40)
            TableColumn("Name") { layer in
                Label { cell(layer, .name, stack) } icon: { RoundedRectangle(cornerRadius: 2).fill(Self.color(layer))
                        .overlay { RoundedRectangle(cornerRadius: 2).strokeBorder(.secondary.opacity(0.5), lineWidth: 0.5) }.frame(width: 12, height: 12) }
            }
            .width(min: w[1], ideal: 180)
            TableColumn("Type") { cell($0, .type, stack) }.width(min: w[2], ideal: w[2] + 20)
            TableColumn("Material") { cell($0, .material, stack) }.width(min: w[3], ideal: 110)
            TableColumn("Thickness") { cell($0, .thickness, stack) }.width(min: w[4], ideal: w[4] + 20, max: 120)
            TableColumn("Dk") { cell($0, .dk, stack) }.width(min: w[5], ideal: w[5] + 10, max: w[5] + 50)
            TableColumn("Df") { cell($0, .df, stack) }.width(min: w[6], ideal: 60, max: 80)
            TableColumn("Weight") { cell($0, .weight, stack) }.width(min: w[7], ideal: 90, max: 110)
        }
        // The Per Layer and Constraint tables' size: 12 pt names, SF Mono values.
        .font(.system(size: 12))
        #if os(iOS)
        // A split view's compact width would collapse the table to its first column; it scrolls sideways instead.
        .environment(\.horizontalSizeClass, .regular)
        #endif
    }

    typealias Field = StackupField

    /// A layer field where the writer edits it on this row (a text field; a menu for a dielectric's type and copper weight, a
    /// stepper beside Dk), else its text. A menu or step commits one transaction and shows the live value once it lands.
    @ViewBuilder private func cell(_ layer: PcbLayerStack.Layer, _ field: Field, _ stack: PcbLayerStack) -> some View {
        let ref = editing ? PcbConstraintEdit.LayerRef(layer) : nil, refusal = ref.flatMap { editor?.layerRefusals[$0.guid] }
        let editable = ref != nil && refusal == nil && StackupField.edits(layer, field, stack)
        let value = StackupField.text(layer, field, stack, unit: unit), label = "\(layer.name) \(field.rawValue)"
        let commit = { (typed: String) async -> Bool in
            guard let ref, let edit = StackupField.edit(field, ref, typed, unit: unit) else {
                editor?.error = field == .thickness ? "Thickness needs a length, such as 1.4 mil or 0.035 mm." : "\(field.rawValue) needs a number."
                return false
            }
            return await editor?.apply([edit], label: "Layer \(field.rawValue)") ?? false
        }
        let pick = Binding { value } set: { picked in if picked != value { Task { _ = await commit(picked) } } }
        Group {
            switch field {
            case .type where editable:
                Picker(label, selection: pick) { ForEach(PcbConstraintEdit.dielectricKinds, id: \.self) { Text($0.rawValue).tag($0.rawValue) } }
            case .weight where editable:
                Picker(label, selection: pick) {
                    // A saved weight outside the writer's choices stays shown, not offered.
                    // The saved text (a gram weight) is the cell's help: in the label it would wrap the table row.
                    if !PcbConstraintEdit.copperWeights.contains(value) { Text(StackupLayerFacts.ounces(value)).tag(value).selectionDisabled() }
                    ForEach(PcbConstraintEdit.copperWeights, id: \.self) { Text(StackupLayerFacts.ounces($0)).tag($0) }
                }
            case .dk where editable:
                HStack(spacing: 4) {
                    ConstraintField(label: label, value: value, commit: commit)
                    Stepper(label, value: Binding { layer.dielectricConstant ?? 1 } set: { dk in
                        pick.wrappedValue = PropertyFormat.number(min(max(dk, 1), 20), digits: 3, locale: Locale(identifier: "en_US_POSIX"))
                    }, in: 1...20, step: 0.05).labelsHidden()
                }
            default:
                ConstraintField(label: label, value: value, editable: editable, numeric: ![.name, .type, .material].contains(field),
                                font: [.name, .type, .material].contains(field) ? .system(size: 12) : .system(size: 12, design: .monospaced), commit: commit)
            }
        }
        .pickerStyle(.menu).labelsHidden()
        .help(refusal.map { "Not editable: " + $0 } ?? (field == .material && stack.xmlLayer(layer)?.materialIsReference == true ? "A library material: not editable"
            : field == .weight && StackupLayerFacts.ounces(value) != value && !value.hasSuffix("oz") ? "Saved as \(value)" : ""))
    }

    private func rawProperties(_ stack: PcbLayerStack) -> some View {
        DisclosureGroup {
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(stack.issues, id: \.self) { Text($0).foregroundStyle(.orange) }
                    Text("Weight is the stack XML's, else derived from copper thickness (≈, 35 µm per oz); the selected layer's own keys are in the selection bar.")
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 2) {
                        ForEach(stack.raw, id: \.key) { property in
                            GridRow {
                                Text(property.key).foregroundStyle(Inspector.label)
                                Text(property.value).lineLimit(2)
                            }
                        }
                    }
                }
                .font(.footnote).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
            }
            .frame(maxHeight: 140)
        } label: {
            Label("Raw properties (\(stack.raw.count))", icon: "sw.info").font(.footnote)
        }
        .padding(.horizontal).padding(.vertical, 6)
    }

    // MARK: Impedances

    /// Per-layer table columns: Layer, Structure, Ref., W, S, Z (Swiftium estimate), pass mark, Altium's saved solve.
    static let impedanceColumns: [CGFloat] = [140, 140, 72, 66, 66, 60, 18, 56]
    /// The per-line Enabled checkbox column, before the layer name.
    static let enabledColumn: CGFloat = 22
    static let impedanceTableMinimum = impedanceColumns.reduce(0, +) + enabledColumn + CGFloat(impedanceColumns.count + 1) * 8 + 28

    /// Impedances (owner board StackupIso, `impedance`): the profile cards (from 980 points; a menu in the header below), the
    /// selected profile's per-layer table beside the cut-away, which draws the selected row, and that row's strip. The layer
    /// selection is the Layers page's.
    @ViewBuilder private func impedances(_ facts: ImpedanceFacts) -> some View {
        let profiles = facts.stack.impedanceProfiles
        if profiles.isEmpty {
            ContentUnavailableView {
                Label("No impedance profiles in this board", icon: "sw.impedance-profile")
            } description: {
                Text("Impedance profiles are saved with the layer stack; this board has none." + (editing ? " Add Profile adds one." : ""))
            }
            .accessibilityIdentifier("no-impedance-profiles")
        } else {
            let index = facts.shownProfile(profile) ?? 0, table = ImpedanceTable(stack: facts.stack, profile: index)
            let row = table.row(selection).flatMap { $0.routable ? $0 : nil }
            GeometryReader { geometry in
                let cards = geometry.size.width >= 980, width = geometry.size.width - (cards ? 241 : 0)
                let wide = width >= Self.impedanceTableMinimum + Self.cutawayMinimum, tableWidth = max(Self.impedanceTableMinimum, width * 0.56)
                let drawing = StackupCutaway(stack: facts.stack, selection: $selection, mode: cutaway, unit: unit, overlay: row.flatMap(table.overlay))
                HStack(spacing: 0) {
                    if cards {
                        profileList(facts, selected: index).frame(width: 240)
                        Divider()
                    }
                    VStack(spacing: 0) {
                        if wide {
                            HStack(spacing: 0) {
                                impedanceTable(table, facts, picker: !cards).frame(width: tableWidth)
                                Divider()
                                drawing
                            }
                        } else {
                            drawing.frame(height: min(320, geometry.size.height * 0.3))
                            Divider()
                            impedanceTable(table, facts, picker: !cards)
                        }
                    }
                }
            }
            .onAppear {
                if profile == nil { profile = 0 }
                if row == nil { selection = table.first?.id }
            }
            .onChange(of: index) { if table.row(selection)?.routable != true { selection = table.first?.id } }
        }
    }

    /// The profile's header (name or its menu, kind, target and tolerance), the per-layer rows and the note; it scrolls
    /// sideways below its minimum width.
    private func impedanceTable(_ table: ImpedanceTable, _ facts: ImpedanceFacts, picker: Bool) -> some View {
        GeometryReader { g in
            ScrollView([.vertical, .horizontal]) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        if picker {
                            Picker("Profile", selection: Binding { table.index } set: { profile = $0 }) {
                                ForEach(Array(facts.stack.impedanceProfiles.enumerated()), id: \.offset) { i, p in Text(facts.name(p)).tag(i) }
                            }
                            .labelsHidden().fixedSize().accessibilityIdentifier("impedance-profile-menu")
                        } else {
                            Text(table.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(Inspector.text)
                        }
                        Text(table.kind).font(.system(size: 12)).foregroundStyle(Inspector.label)
                        Spacer(minLength: 12)
                        if editing, let ref = PcbConstraintEdit.ProfileRef(table.profile) { profileFields(table.profile, ref).fixedSize() }
                        else { Text(table.target).font(.system(size: 12)).foregroundStyle(Inspector.header) }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    Divider()
                    impedanceRow(table, nil)
                    ForEach(table.rows) { impedanceRow(table, $0) }
                    Text(table.note).font(.system(size: 12)).foregroundStyle(Inspector.label).fixedSize(horizontal: false, vertical: true)
                        .padding(14).accessibilityIdentifier("impedance-note")
                }
                .frame(width: max(g.size.width, Self.impedanceTableMinimum), alignment: .leading)
            }
        }
    }

    /// A per-layer row (nil: the column titles): W and S are fields on an editable row (mm, or a typed mil); a plane, a layer the
    /// profile has no row on and a row not enabled read greyed across the values. Tapping it selects its layer.
    private func impedanceRow(_ table: ImpedanceTable, _ r: ImpedanceTable.Row?) -> some View {
        let c = Self.impedanceColumns, selected = r != nil && r?.id == selection
        let profileRef = editing ? PcbConstraintEdit.ProfileRef(table.profile) : nil
        let layerRef = r.flatMap { r in table.stack.layers.first { $0.id == r.id } }.flatMap(PcbConstraintEdit.LayerRef.init)
        func length(_ value: String, gap: Bool) -> some View {
            ConstraintField(label: "\(r?.name ?? "") \(gap ? "gap" : "width")", value: value,
                            editable: profileRef != nil && layerRef != nil && r?.solution != nil && (!gap || table.differential)) { typed in
                guard let profileRef, let layerRef, let mil = PcbConstraintsModel.length(typed, .mm) else {
                    editor?.error = "\(gap ? "The gap" : "The width") needs a length, such as 0.15 mm or 6 mil."; return false
                }
                return await editor?.apply([gap ? .traceGap(profileRef, layer: layerRef, mil) : .traceWidth(profileRef, layer: layerRef, mil)],
                                           label: gap ? "Trace Gap" : "Trace Width") ?? false
            }
            .multilineTextAlignment(.trailing)
        }
        let mark: (String, Color, String) = switch r?.pass {
        case .pass?: ("✓", Palette.green, "within tolerance")
        case .fail?: ("✗", Palette.amber, "outside tolerance")
        default: ("", Inspector.label, "not judged")
        }
        return HStack(spacing: 8) {
            if let r {
                // The line's Enabled (a plane has none): one transaction; a refusal (no line to enable) goes to the banner.
                if let profileRef, let layerRef, table.stack.layers.first(where: { $0.id == r.id })?.kind != .plane {
                    Toggle("Enabled on \(r.name)", isOn: Binding { r.solution != nil } set: { on in
                        Task { await editor?.apply([.profileEnabled(profileRef, layer: layerRef, on)], label: on ? "Enable Line" : "Disable Line") }
                    })
                    .toggleStyle(InspectorCheckboxStyle(labeled: false)).frame(width: Self.enabledColumn).accessibilityLabel("Enabled on \(r.name)").accessibilityIdentifier("impedance-enabled-\(r.id)")
                } else {
                    Color.clear.frame(width: Self.enabledColumn, height: 1)
                }
                Button { selection = r.id } label: { Text(r.name).lineLimit(1).frame(width: c[0], alignment: .leading) }.buttonStyle(.plain)
                if let note = r.note {
                    Text(note).foregroundStyle(Inspector.label).frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(r.structure).lineLimit(1).frame(width: c[1], alignment: .leading)
                    Text(r.references).lineLimit(1).frame(width: c[2], alignment: .leading)
                    Group {
                        length(r.w, gap: false).frame(width: c[3])
                        length(r.s, gap: true).frame(width: c[4])
                        Text(r.estimate).frame(width: c[5], alignment: .trailing)
                        Text(mark.0).foregroundStyle(mark.1).frame(width: c[6]).accessibilityLabel(mark.2)
                        Text(r.altium).foregroundStyle(Inspector.label).frame(width: c[7], alignment: .trailing)
                    }
                    .font(.system(size: 12, design: .monospaced))
                    Spacer(minLength: 0)
                }
            } else {
                Group {
                    Text("On").frame(width: Self.enabledColumn).help("The line is enabled in this profile")
                    Text("Layer").frame(width: c[0], alignment: .leading)
                    Text("Structure").frame(width: c[1], alignment: .leading)
                    Text("Ref.").frame(width: c[2], alignment: .leading)
                    Text("W mm").frame(width: c[3], alignment: .trailing)
                    Text("S mm").frame(width: c[4], alignment: .trailing)
                    Text(table.differential ? "Zd est." : "Z est.").frame(width: c[5], alignment: .trailing).help("Swiftium estimate (closed-form), ohms")
                    Text("").frame(width: c[6])
                    Text("Saved").frame(width: c[7], alignment: .trailing).help("The saved solve, ohms; Swiftium saves don't recompute it")
                }
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(Inspector.label)
                Spacer(minLength: 0)
            }
        }
        .font(.system(size: 12)).foregroundStyle(r?.routable == false ? Inspector.label : Inspector.text)
        .padding(.vertical, 7).padding(.horizontal, 14)
        .background(selected ? Inspector.accent.opacity(0.12) : .clear)
        .contentShape(Rectangle())
        .onTapGesture { if let r { selection = r.id } }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(r.map { "impedance-row-\($0.id)" } ?? "impedance-columns")
    }

    private func profileList(_ facts: ImpedanceFacts, selected: Int) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ConstraintsSectionTitle("Profiles").padding(.horizontal, 4)
                ForEach(Array(facts.stack.impedanceProfiles.enumerated()), id: \.offset) { i, p in
                    let card = facts.card(p), on = i == selected
                    Button { profile = i } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(card.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                                Spacer(minLength: 0)
                                Text(card.value).font(.system(size: 12)).monospacedDigit().foregroundStyle(on ? .white : Palette.fit(card.fit))
                            }
                            Text(card.detail).font(.system(size: 12)).lineLimit(1)
                                .foregroundStyle(on ? .white.opacity(0.9) : card.fit == .fail ? Palette.amber : Inspector.label)
                        }
                        .foregroundStyle(on ? .white : Inspector.text)
                        .padding(.vertical, 10).padding(.horizontal, 12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(on ? Inspector.accent : Inspector.field, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Inspector.fieldBorder, lineWidth: on ? 0 : 0.5))
                        .contentShape(RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(card.name), \(card.value), \(card.detail)")
                    .accessibilityAddTraits(on ? .isSelected : [])
                    .accessibilityIdentifier("impedance-profile-\(i)")
                }
            }
            .padding(14)
        }
        .background(Inspector.panel)
    }

    /// The profile's target, tolerance and Enabled toggle, each committed as one transaction (the writer renames an automatic
    /// `S50`/`D100` name).
    private func profileFields(_ p: PcbLayerStack.ImpedanceProfile, _ ref: PcbConstraintEdit.ProfileRef) -> some View {
        func number(_ value: Double?) -> String { value.map { PropertyFormat.number($0, digits: 2) } ?? ImpedanceFacts.none }
        return HStack(spacing: 8) {
            Text("Target").foregroundStyle(Inspector.label)
            ConstraintField(label: "Target impedance", value: number(p.targetOhms)) { typed in
                guard let value = PcbConstraintsModel.decimal(typed) else { editor?.error = "The target needs a whole number of ohms."; return false }
                return await editor?.apply([.profileTarget(ref, value)], label: "Profile Target") ?? false
            }
            .frame(width: 64).accessibilityIdentifier("profile-target")
            Text("Ω   Tolerance ±").foregroundStyle(Inspector.label)
            ConstraintField(label: "Tolerance", value: number(p.tolerancePercent)) { typed in
                guard let value = PcbConstraintsModel.decimal(typed) else { editor?.error = "The tolerance needs a percentage."; return false }
                return await editor?.apply([.profileTolerance(ref, value)], label: "Profile Tolerance") ?? false
            }
            .frame(width: 56).accessibilityIdentifier("profile-tolerance")
            Text("%").foregroundStyle(Inspector.label)
            // Altium's profile toggle: every line of the profile (a `.stackup` keeps only enabled lines).
            Toggle("Enabled", isOn: Binding { p.solutions.contains { $0.enabled != false } } set: { on in
                Task { await editor?.apply([.profileEnabled(ref, layer: nil, on)], label: on ? "Enable Profile" : "Disable Profile") }
            })
            .toggleStyle(InspectorCheckboxStyle()).padding(.leading, 8).accessibilityIdentifier("profile-enabled")
            Spacer(minLength: 0)
        }
        .font(.system(size: 12))
    }

    // MARK: Drills

    /// Via type table columns: Type, Span, Hole, Pad, Process, Vias, drill pair mark.
    static let drillColumns: [CGFloat] = [96, 80, 86, 86, 70, 56, 22]
    static let drillTableMinimum = drillColumns.reduce(0, +) + CGFloat(drillColumns.count) * 8 + 28

    /// Drills (owner board StackupIso, `vias`), read-only: the board's via types and its saved drill pairs beside the cut-away,
    /// which draws the selected type through its span, and that type's strip.
    @ViewBuilder private func drills(_ content: StackupContent) -> some View {
        let table = DrillTable(stack: content.stack, groups: editor?.viaGroups ?? [], rules: content.drillRules, unit: unit)
        let row = table.row(viaChoice) ?? table.rows.first
        GeometryReader { geometry in
            let width = geometry.size.width, wide = width >= Self.drillTableMinimum + Self.cutawayMinimum
            let drawing = StackupCutaway(stack: content.stack, selection: $selection, mode: cutaway, unit: unit, via: row.flatMap(table.overlay))
            VStack(spacing: 0) {
                if wide {
                    HStack(spacing: 0) {
                        drillTable(table, selected: row?.id, isStackupFile: content.isStackupFile).frame(width: max(Self.drillTableMinimum, width * 0.5))
                        Divider()
                        drawing
                    }
                } else {
                    drawing.frame(height: min(320, geometry.size.height * 0.3))
                    Divider()
                    drillTable(table, selected: row?.id, isStackupFile: content.isStackupFile)
                }
            }
        }
    }

    private func drillTable(_ table: DrillTable, selected: String?, isStackupFile: Bool) -> some View {
        let source = isStackupFile ? "file" : "board"
        let c = Self.drillColumns
        return GeometryReader { g in
            ScrollView([.vertical, .horizontal]) {
                VStack(alignment: .leading, spacing: 0) {
                    ConstraintsSectionTitle("Via types (\(table.rows.count))").padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 2)
                    HStack(spacing: 8) {
                        Group {
                            Text("Type").frame(width: c[0], alignment: .leading)
                            Text("Span").frame(width: c[1], alignment: .leading)
                            Text("Hole").frame(width: c[2], alignment: .trailing)
                            Text("Pad").frame(width: c[3], alignment: .trailing)
                            Text("Process").frame(width: c[4], alignment: .leading).padding(.leading, 8)
                            Text("Vias").frame(width: c[5], alignment: .trailing)
                            Text("").frame(width: c[6])
                        }
                        .font(.system(size: 11, weight: .semibold)).foregroundStyle(Inspector.label)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 7).padding(.horizontal, 14)
                    if editor != nil, editor?.viaGroups == nil {
                        Text("Counting vias…").font(.system(size: 12)).foregroundStyle(Inspector.label).padding(14)
                    } else if table.rows.isEmpty {
                        Text(editor == nil || isStackupFile ? "…" : "No vias on this board.").font(.system(size: 12)).foregroundStyle(Inspector.label).padding(14)
                    }
                    ForEach(table.rows) { r in
                        let on = r.id == selected
                        HStack(spacing: 8) {
                            Button { viaChoice = r.id } label: { Text(r.kind.rawValue).frame(width: c[0], alignment: .leading) }.buttonStyle(.plain)
                            Text(r.span).frame(width: c[1], alignment: .leading)
                            Group {
                                Text(r.hole).frame(width: c[2], alignment: .trailing).help(r.holeExact)
                                Text(r.pad).frame(width: c[3], alignment: .trailing).help(r.padExact)
                            }
                            .font(.system(size: 12, design: .monospaced))
                            Text(ImpedanceFacts.none).foregroundStyle(Inspector.label).frame(width: c[4], alignment: .leading).padding(.leading, 8)
                                .help("The \(source) saves no drill process (laser or mechanical)")
                            Text("\(r.group.count)").font(.system(size: 12, design: .monospaced)).frame(width: c[5], alignment: .trailing)
                            Text(r.uncovered ? "⚠︎" : "").foregroundStyle(Palette.amber).frame(width: c[6])
                                .help(r.uncovered ? "No saved drill pair spans \(r.span)" : "").accessibilityLabel(r.uncovered ? "no saved drill pair" : "")
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: 12)).foregroundStyle(Inspector.text)
                        .padding(.vertical, 7).padding(.horizontal, 14)
                        .background(on ? Inspector.accent.opacity(0.12) : .clear)
                        .contentShape(Rectangle()).onTapGesture { viaChoice = r.id }
                        .accessibilityElement(children: .combine).accessibilityAddTraits(on ? [.isSelected, .isButton] : .isButton)
                        .accessibilityAction { viaChoice = r.id }
                        .accessibilityIdentifier("via-type-\(r.kind.rawValue)-\(r.span)")
                    }
                    Divider().padding(.top, 6)
                    ConstraintsSectionTitle("Saved drill pairs (\(table.pairs.count))").padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 4)
                    if table.pairs.isEmpty {
                        Text("The \(source) saves no drill pairs.").font(.system(size: 12)).foregroundStyle(Inspector.label).padding(.horizontal, 14)
                    }
                    ForEach(table.pairs) { p in
                        HStack(spacing: 8) {
                            Text(p.span).frame(width: c[0] + c[1] + 8, alignment: .leading)
                            Text(p.saved).font(.system(size: 12, design: .monospaced)).foregroundStyle(Inspector.label).frame(width: c[2] + c[3] + 8, alignment: .leading)
                            Text(p.types == 0 ? "Unused" : "Used by \(p.types) via type\(p.types == 1 ? "" : "s")")
                                .foregroundStyle(p.types == 0 ? Inspector.label : Inspector.text)
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: 12)).padding(.vertical, 5).padding(.horizontal, 14)
                        .accessibilityElement(children: .combine).accessibilityIdentifier("drill-pair-\(p.id)")
                    }
                    if !table.backDrill.isEmpty {
                        ConstraintsSectionTitle("Saved back-drill data").padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 4)
                        Text(table.backDrill.joined(separator: ", ")).font(.system(size: 12)).foregroundStyle(Inspector.text).padding(.horizontal, 14)
                            .accessibilityIdentifier("back-drill")
                    }
                    Text(isStackupFile
                         ? "Drill pairs come from the file's via and back-drill spans. Via types need a board's vias, which the file has none of. The file saves no drill process."
                         : "Types come from the board's vias by span against the stack: Through runs between the outer copper layers, Blind has one outer end, Buried none. ⚠︎ marks a blind or buried type that no saved drill pair spans (a pair spans a type when its two layers are the type's ends). The board saves no drill process.")
                        .font(.system(size: 12)).foregroundStyle(Inspector.label).fixedSize(horizontal: false, vertical: true)
                        .padding(14).accessibilityIdentifier("drills-note")
                }
                .frame(width: max(g.size.width, Self.drillTableMinimum), alignment: .leading)
            }
        }
    }

    /// The cut-away's material colour of the row's kind (a table swatch), not the 2D canvas layer palette.
    static func color(_ layer: PcbLayerStack.Layer) -> Color { StackupCutaway.shade(StackupCutaway.material(layer.kind), 0) }
}

/// The StackupZ board's colours: within / outside tolerance.
private enum Palette {
    static let green = Inspector.dynamic(0x1D6B32, 0x5FD07A)
    static let amber = Inspector.dynamic(0x8A4B00, 0xFFB340)
    static func fit(_ fit: ImpedanceFacts.Fit) -> Color { fit == .pass ? green : fit == .fail ? amber : Inspector.text }
}
