import SwiftiumEditorPCB
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditorWorkspace
import SwiftiumEditor
import SwiftiumEditorLibrary

/// PCB Properties of any PCB object, from the same session facts as the selection bar and CLI: one object's grouped properties,
/// or several objects' common ones (`ObjectInfo.summary`). Tracks, arcs, vias, fills, pads, texts and components of one kind are editable (`draft`):
/// Done and Return commit once (Tab moves between fields); Cancel and Esc discard. Everything else stays read-only.
struct PcbObjectProperties: View {
    let info: ObjectInfo
    var preview: (@Sendable () async -> CGImage?)?
    var draft: PcbPropertiesDraft? = nil
    @State private var image: CGImage?
    /// Repour's run, from the click to the sheet closing: a second click starts nothing.
    @State private var repouring = false
    @FocusState private var focused: String?
    @Environment(\.dismiss) private var dismiss
    private var isComponent: Bool { info.kind == "Component" }
    /// The listed draft: the editable sections replace the facts.
    private var editing: PcbPropertiesDraft? { draft.flatMap { $0.properties.isEmpty ? nil : $0 } }
    /// Fields in first-appearance group order; ungrouped ones (a component's) sit under the object's title.
    private func groups(_ shown: [ObjectInfo.Field]) -> [(name: String, fields: [ObjectInfo.Field])] {
        var order: [String] = []
        for field in shown where !order.contains(field.group ?? "") { order.append(field.group ?? "") }
        return order.map { name in (name.isEmpty ? info.title : name, shown.filter { ($0.group ?? "") == name }) }
    }
    private func fact(_ name: String) -> String? { info.properties.first { $0.name == name }?.value }
    private var isRegion: Bool { editing?.board == "Region" }
    /// The opened Outline field parsed (nil when absent or not an outline text).
    private var openedOutline: PcbOutlineText? {
        guard let editing, let value = editing.properties.first(where: { $0.key == "Outline" })?.value else { return nil }
        return PcbOutlineText(value, unit: editing.unit)
    }
    /// "GND · Top Layer · 5 vertices · 1 hole" for a region (the opened facts), else the title and subtitle.
    private var subtitle: String {
        // A dimension's title is its kind, so the subtitle keeps only "<layer> · <value> · <direction>".
        if info.kind == "Dimension" { return info.subtitle ?? "" }
        guard isRegion else { return [info.title, info.subtitle].compactMap { $0 }.joined(separator: " · ") }
        let holes = fact("Holes").flatMap(Int.init) ?? 0
        return [fact("Net"), info.title, (openedOutline.map { String($0.vertices.count) } ?? fact("Vertices")).map { "\($0) vertices" }, "\(holes) hole\(holes == 1 ? "" : "s")"].compactMap { $0 }.joined(separator: " · ")
    }
    var body: some View {
        ModalShell(icon: SelectionBar.kindSymbol(info.kind), subtitle: subtitle) {
            Text(info.kind == "Selection" ? "Selection Properties" : "\(info.kind == "Dimension" ? info.title : info.kind) Properties")
        } trailing: {
            if let editing { lock(editing) }
        } content: {
            ScrollView {
                if preview != nil { previewWell }
                if let editing { sections(editing) } else { facts }
            }
            .background(Inspector.panel)
        } footer: {
            if editing != nil { ModalKeyHint("↩", "Done"); ModalKeyHint("esc", "Cancel") }
            Spacer(minLength: 8)
            if let editing, editing.board == "PCB Polygon" {
                Button("Repour", action: repour).buttonStyle(ModalButtonStyle(prominent: false)).disabled(committing || repouring)
                    .help("Apply the changes, then repour the polygon").accessibilityIdentifier("pcb-properties-repour")
            }
            if editing != nil {
                Button("Cancel", role: .cancel, action: cancel).buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction).disabled(committing)
            }
            Button("Done", action: done).buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction).disabled(repouring).accessibilityIdentifier("pcb-properties-done")
        }
        .modalSizing(.form)
        // A commit in flight still applies: Cancel, Esc and a swipe wait for its answer.
        .interactiveDismissDisabled(committing)
        #if os(macOS)
        .onExitCommand(perform: cancel)
        #else
        .onKeyPress(.escape) { cancel(); return .handled }
        #endif
        .task {
            await draft?.load()
            #if DEBUG
            // Screenshots (-properties YES): no keyboard over the modal.
            if EditorSettings.store.bool(forKey: "properties") {
                // -propertiesSet '("Diameter=60mil")': type those values, then Done (a refusal keeps the modal open with its error);
                // with -propertiesDone NO the modal stays open on the edited draft and its preview (no Done).
                if let sets = EditorSettings.store.stringArray(forKey: "propertiesSet"), editing != nil {
                    for set in sets { if let eq = set.firstIndex(of: "=") { draft?.edit(String(set[..<eq]), String(set[set.index(after: eq)...])) } }
                    if EditorSettings.store.object(forKey: "propertiesDone") == nil || EditorSettings.store.bool(forKey: "propertiesDone") { done() }
                }
                return
            }
            #endif
            if let editing { focused = LibraryEditBar<LibraryViewer>.typed(editing.properties).first }
        }
        // One id per modal: the component's keeps its old name; any other object (or a selection) is `pcb-object-properties`.
        .task(id: draft?.changes) { await draft?.refreshPreview() }
        .accessibilityIdentifier(isComponent ? "pcb-component-properties" : "pcb-object-properties")
    }
    /// A commit or the explicit Repour in flight: the fields, Cancel, Done, Esc and Tab wait.
    private var committing: Bool { draft?.committing == true || repouring }
    private func cancel() { if !committing { dismiss() } }
    /// Done and Return: one commit, then the sheet closes; a refusal keeps it open on the draft with the reason.
    private func done() {
        guard !repouring else { return }
        guard let draft = editing else { dismiss(); return }
        let answer = draft.submit()
        Task { if await answer.value { dismiss() } }
    }

    /// Repour (polygon drafts): Done, then the repour (`PcbPropertiesDraft.repour`); a refusal keeps the sheet open with the reason.
    private func repour() {
        guard let draft = editing, !repouring else { return }
        repouring = true
        Task { if await draft.repour() { dismiss() } else { repouring = false } }
    }

    /// Like the schematic modal's well: the object lit on the board, cropped to its bounds. A draft that draws shows only its own
    /// render from open to Done (empty while none, or for a value it cannot draw), never the selection as opened. A polygon's is its
    /// stored copper, then each draft repoured, keeping the last image until the next is drawn (pour-fields P4a).
    private var previewWell: some View {
        let shown = draft == nil || draft?.showsOpenedSelection == true ? image : draft?.drawsPreview == true ? draft?.previewImage : nil
        return HStack(spacing: 0) {
            ZStack {
                if let image = shown { Image(decorative: image, scale: 2).resizable().scaledToFit().clipShape(RoundedRectangle(cornerRadius: 8)) }
            }
            .frame(maxWidth: .infinity)
            // A polygon draft's repour runs 1 s or more: the last image stays, a spinner says it is being replaced.
            .overlay(alignment: .topTrailing) {
                if draft?.repouring == true { ProgressView().controlSize(.small).padding(8).accessibilityIdentifier("pcb-properties-repouring") }
            }
            // A via also shows its cross-section through the layer stack (blind and buried spans, per-layer pads).
            if let draft, let section = draft.viaSection {
                Divider().padding(.vertical, 8)
                PcbViaSectionView(section: section, palette: DisplaySettings.palette, unit: draft.unit).frame(maxWidth: .infinity)
            }
        }
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary))
        .frame(maxWidth: .infinity).frame(height: PropertyScenePreview.height)
        .padding(.horizontal, 12).padding(.top, 12)
        .task(id: draft?.drawsPreview == true) { if draft?.drawsPreview != true { image = await preview?() } }
        .accessibilityElement(children: .contain).accessibilityLabel("\(info.title) preview")
        .accessibilityIdentifier("pcb-properties-preview")
    }

    // MARK: Read-only facts

    @ViewBuilder private var facts: some View {
        let shown = ParameterPresentation.applying(to: info)
        if shown.properties.isEmpty {
            InspectorSection(title: info.title, note: info.subtitle) {
                Text("No property is the same on every selected object").foregroundStyle(.secondary)
            }
        }
        ForEach(groups(shown.properties), id: \.name) { group in
            InspectorSection(title: group.name, note: group.name == info.title ? info.subtitle : nil) { fields(group.fields) }
        }
        if isComponent || info.kind == "Selection" || !info.parameters.isEmpty {
            InspectorSection(title: "Parameters", note: "\(info.parameters.count)") {
                if shown.parameters.isEmpty && shown.links.isEmpty {
                    Text(info.kind == "Selection" ? "No parameter is the same on every selected object" : "No parameters in this document").foregroundStyle(.secondary)
                }
                ParameterFields(presentation: .init(shown.parameters, links: shown.links))
            }
        }
    }
    private func fields(_ fields: [ObjectInfo.Field]) -> some View {
        InspectorTable(columns: [("Name", 160), ("Value", nil)]) {
            ForEach(Array(fields.enumerated()), id: \.offset) { index, field in
                InspectorTableRow(index: index) {
                    Text(field.name).frame(width: 160, alignment: .leading)
                    Text(field.value).frame(maxWidth: .infinity, alignment: .leading)
                }.textSelection(.enabled).padding(.horizontal, 8)
            }
        }
    }

    // MARK: Editable fields (the footprint editor's boards and controls, `LibraryEditBar`)

    /// The header's lock toggle (the Locked field).
    @ViewBuilder private func lock(_ draft: PcbPropertiesDraft) -> some View {
        if let p = draft.properties.first(where: { $0.key == "Locked" }) {
            let on = draft.fields["Locked"] == "Yes", mixed = p.mixed && draft.fields["Locked"] == ""
            InspectorIconToggle(title: "Locked", isOn: Binding(get: { on }, set: { value in Task { await draft.setLocked(value) } }), mixed: mixed) {
                Image(systemName: on || mixed ? "lock.fill" : "lock.open")
            }
            .disabled(!p.editable || draft.committing || repouring).help(p.reason ?? (on ? "Locked: unlock to edit" : "Unlocked"))
            .accessibilityIdentifier("pcb-field-Locked")
        }
    }
    @ViewBuilder private func sections(_ draft: PcbPropertiesDraft) -> some View {
        let shown = draft.properties, blocks = Self.blocks(draft.board, shown), record = Self.recordReason(shown)
        VStack(alignment: .leading, spacing: 0) {
            if let record { Text(record).font(.system(size: 10.5)).foregroundStyle(Inspector.label).padding(12).accessibilityIdentifier("pcb-properties-reason") }
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                InspectorSection(title: block.title, note: block.rows.contains { $0.keys.contains { key in shown.first { $0.key == key }?.kind == .length } } ? draft.unit.rawValue : nil) {
                    ForEach(Array(block.rows.enumerated()), id: \.offset) { _, row in self.row(row, shown, draft, reasons: record == nil) }
                    if draft.board == "Region", block.title == "Properties" { regionFacts(draft) }
                }
            }
            if let error = draft.error ?? draft.preflight {
                Text(error).font(.system(size: 11)).foregroundStyle(.red).textSelection(.enabled).padding(12).accessibilityIdentifier("pcb-properties-error")
            }
        }
        .font(.system(size: 12)).disabled(draft.committing || repouring)
        .accessibilityElement(children: .contain).accessibilityIdentifier("pcb-properties-fields")
    }
    /// A region's Net, Area and Keepout from the opened facts, read-only. The area is of the opened outline: not shown while it is edited.
    @ViewBuilder private func regionFacts(_ draft: PcbPropertiesDraft) -> some View {
        let edited = draft.changes["Outline"] != nil
        factRow("Net", fact("Net"))
        if edited { factRow("Area", "—", note: "Shown again after Done") } else if let area = fact("Outline area"), openedOutline.map({ $0.vertices.allSatisfy { $0.centre == nil } }) ?? true { factRow("Area", area) } else { factRow("Area", "—", note: "Not computed for a curved outline") }
        if fact("Holes") == nil { factRow("Holes", "No cut-out inside the outline") }
        factRow("Keepout", fact("Keepout"))
    }
    @ViewBuilder private func factRow(_ label: String, _ value: String?, note: String? = nil) -> some View {
        if let value {
            VStack(alignment: .leading, spacing: 2) {
                InspectorLabeled(label: label) { Text(value).foregroundStyle(Inspector.text).lineLimit(1).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                if let note { Text(note).font(.system(size: 10.5)).foregroundStyle(Inspector.label).padding(.leading, Inspector.labelWidth + 8) }
            }
        }
    }
    static func recordReason(_ properties: [LibraryProperty]) -> String? { PcbPropertiesDraft.recordReason(properties) }
    static func blocks(_ board: String, _ properties: [LibraryProperty]) -> [InspectorBlock] { PcbPropertiesDraft.blocks(board, properties) }
    @ViewBuilder private func row(_ r: InspectorRow, _ shown: [LibraryProperty], _ draft: PcbPropertiesDraft, reasons: Bool) -> some View {
        // Locked is the header's toggle; captions keep their row positions.
        let keyed = r.keys.indices.filter { r.keys[$0] != "Locked" }.compactMap { i in shown.first { $0.key == r.keys[i] }.map { (caption: r.caption(i), property: $0) } }
        let props = keyed.map(\.property)
        if !props.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                if r.label.isEmpty, props.count == 1, props[0].kind == .points { control(props[0], caption: nil, draft) } else {
                InspectorLabeled(label: r.label) {
                    ForEach(Array(keyed.enumerated()), id: \.offset) { i, k in
                        control(k.property, caption: k.caption ?? (props.count == 2 && props.allSatisfy { $0.kind == .length } ? ["X", "Y"][i] : nil), draft)
                    }
                }
                }
                // Read-only reasons (one per row when shared) and tick rounding, under the controls.
                let notes = props.compactMap { $0.editable ? draft.rounding($0.key) : reasons ? $0.reason : nil }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                ForEach(notes, id: \.self) { note in
                    Text(note).font(.system(size: 10.5)).foregroundStyle(Inspector.label).fixedSize(horizontal: false, vertical: true).padding(.leading, Inspector.labelWidth + 8)
                }
            }
            .accessibilityElement(children: .contain).accessibilityIdentifier("pcb-row-" + props[0].key)
        }
    }
    @ViewBuilder private func control(_ p: LibraryProperty, caption: String?, _ draft: PcbPropertiesDraft) -> some View {
        let id = "pcb-field-" + p.key
        if p.key == "Kind", draft.board == "Dimension" {
            kindGallery(p).help(p.reason ?? "").accessibilityElement(children: .combine).accessibilityIdentifier(id)
        } else if p.kind == .points, p.key == "Outline" {
            PcbOutlineTable(text: Binding(get: { draft.fields[p.key] ?? p.value }, set: { draft.edit(p.key, $0) }), unit: draft.unit, locale: draft.locale, editable: p.editable)
                .help(p.reason ?? "")
        } else if p.key == "Holes", !p.editable {
            let count = p.value.split(whereSeparator: \.isNewline).count
            Text("\(count) cut-out\(count == 1 ? "" : "s") inside the outline").foregroundStyle(Inspector.text)
                .frame(minHeight: Inspector.control).frame(maxWidth: .infinity, alignment: .leading)
                .help(p.reason ?? "").accessibilityElement(children: .combine).accessibilityIdentifier(id)
        } else if !p.editable {
            HStack(spacing: 4) {
                if let caption { Text(caption).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Inspector.label) }
                Text(p.mixed ? "Mixed" : p.value.isEmpty ? "—" : p.value).foregroundStyle(p.mixed ? Inspector.label : Inspector.text).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            }
            .frame(minHeight: Inspector.control).frame(maxWidth: .infinity, alignment: .leading)
            .help(p.reason ?? "This value is calculated.").accessibilityElement(children: .combine).accessibilityIdentifier(id)
        } else {
            switch p.kind {
            case .flag:
                Toggle(caption ?? p.key, isOn: Binding(get: { draft.fields[p.key] == "Yes" }, set: { draft.edit(p.key, $0 ? "Yes" : "No") }))
                    .toggleStyle(InspectorCheckboxStyle(mixed: p.mixed && draft.fields[p.key] == "")).accessibilityIdentifier(id)
            case let .choice(options):
                let selection = Binding(get: { draft.fields[p.key].flatMap { $0.isEmpty ? nil : $0 } ?? (p.mixed ? "—" : "") },
                                        set: { if $0 != "—" { draft.edit(p.key, $0) } })
                // Layers and nets are pop-ups, small choices segments (the footprint modal's rule).
                if draft.board == "PCB Polygon", p.key == "Fill" || p.key == "Pour over" {
                    // A polygon's fill style and same-net rule: one tile row each (6 and 3 tiles), drawn from `sw.pour-*`.
                    InspectorTiles(title: p.key, options: options, selection: selection, columns: options.count).accessibilityIdentifier(id)
                } else if !p.key.hasSuffix("ayer"), p.key != "Net", LibraryEditBar<LibraryViewer>.segmented(options) {
                    InspectorSegmented(title: p.key, options: options, selection: selection).accessibilityIdentifier(id)
                } else {
                    InspectorPopup(title: p.key, options: (p.mixed ? ["—"] : []) + options, selection: selection).accessibilityIdentifier(id)
                }
            default:
                let suffix = p.kind == .length ? draft.unit.rawValue : p.kind == .angle ? "°" : p.kind == .percent ? "%" : nil
                let box = InspectorBox(prefix: caption, suffix: suffix) {
                    TextField(p.mixed ? "Mixed" : p.key, text: Self.numeric(p, draft)).labelsHidden().textFieldStyle(.plain).autocorrectionDisabled().numericKeyboard(p.kind != .text)
                        .focused($focused, equals: p.key).onSubmit(done).accessibilityIdentifier(id)
                }
                // A free rotation has the quarter turns beside it.
                if p.kind == .angle, p.key == "Rotation" {
                    box.frame(width: 84)
                    InspectorSegmented(title: "Quarter turns", options: ["0", "90", "180", "270"], selection: Self.numeric(p, draft))
                        .accessibilityIdentifier(id + "-turns")
                } else { box }
            }
        }
    }
    /// The dimension kinds, read-only (a dimension keeps its kind): the record's kind highlighted. Mixed kinds highlight none.
    private static let dimensionKinds = [("Linear", "Linear Dimension"), ("Angular", "Angular Dimension"), ("Radial", "Radial Dimension"), ("Leader", "Leader Dimension"),
        ("Datum", "Datum Dimension"), ("Baseline", "Baseline Dimension"), ("Center", "Center Dimension"), ("Lin. diameter", "Linear Diameter Dimension"),
        ("Rad. diameter", "Radial Diameter Dimension"), ("Ordinate", "Ordinate Dimension")]
    private func kindGallery(_ p: LibraryProperty) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 4)], alignment: .leading, spacing: 4) {
            ForEach(Self.dimensionKinds, id: \.0) { label, name in
                let on = !p.mixed && p.value == name
                Text(label).font(.system(size: 11, weight: on ? .semibold : .regular)).lineLimit(1)
                    .foregroundStyle(on ? Color.white : Inspector.label).frame(maxWidth: .infinity, minHeight: Inspector.control)
                    .background(RoundedRectangle(cornerRadius: 6).fill(on ? Color.accentColor : Color.clear))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(on ? Color.clear : Inspector.label.opacity(0.4)))
                    .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }
    static func numeric(_ p: LibraryProperty, _ draft: PcbPropertiesDraft) -> Binding<String> {
        Binding(get: { draft.numericText(p) }, set: { draft.setNumericText(p, $0) })
    }
}
