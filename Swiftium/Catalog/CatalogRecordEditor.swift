import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditorLibrary
import SwiftiumEditor
import SwiftiumDerived

extension ModalLayout {
    /// The record editor: the rail and the sheet side by side from 760 pt, stacked below (and at compact width).
    static let recordEditor = ModalLayout(minSize: CGSize(width: 360, height: 480), maxWidth: 1040, stackedBelow: 760)
}

/// The record editor (new, duplicate; the edit mode is not reached since the component page edits): the component page's views (`ComponentContent`) over
/// the draft-backed `CatalogViewModel.draftDetail`, every edit buffered in the draft. Create commits one `CatalogEdit` through `CatalogDraft.command()`; Cancel commits nothing.
struct CatalogRecordEditor: View {
    @Bindable var draft: CatalogDraft
    let model: CatalogViewModel
    /// S2 table banner (U5): the table the picked part looks like it belongs in, nil: no banner. Never switches alone.
    @State private var otherTable: String?
    /// S6 Describe it (U5): the typed text and its proposals (rules, then the on-device model); a chip writes only when ticked.
    @State private var described = ""
    @State private var proposals: (list: [ComponentAssist.Proposal], byModel: Bool) = ([], false)

    /// Reads the width `modalSizing` granted (it is nil in the struct that applies it).
    private struct Content: View {
        let model: CatalogViewModel
        let detail: ComponentDetail
        @Environment(\.modalWidth) private var width
        var body: some View { ComponentContent(model: model, detail: detail, stacked: (width ?? .infinity) < ModalLayout.recordEditor.stackedBelow) }
    }

    var body: some View {
        if let add = draft.addStep { AddComponentSheet(add: add, draft: draft, model: model) } else { editor }
    }
    /// The draft's form, once the view model opened it for this draft.
    private var detail: ComponentDetail? { model.draftDetail.flatMap { $0.draft === draft ? $0 : nil } }
    private var editor: some View {
        ModalShell(icon: "sw.table", subtitle: "\(draft.table.schema).\(draft.table.name) · one undo step on Save") { Text(title) } trailing: { EmptyView() } content: {
            VStack(spacing: 0) {
                header
                if let detail { Content(model: model, detail: detail) }
                Spacer(minLength: 0)
            }
            // While Create or Save is in flight the whole form is read-only: an edit made then would be lost.
            .disabled(model.isMutating)
        } footer: {
            ModalCommitHints(confirm: draft.isAdding ? "Create" : "Save")
            Spacer(minLength: 8)
            // While Save is in flight nothing else runs: Cancel never hides a committed edit.
            Button("Cancel") { model.cancelDraft() }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
                .disabled(model.isMutating).accessibilityIdentifier("record-editor-cancel")
            if case .edit = draft.mode {
                Button("Duplicate") { model.duplicateDraft() }.buttonStyle(ModalButtonStyle(prominent: false))
                    .disabled(model.isMutating).accessibilityIdentifier("record-editor-duplicate")
            }
            if draft.isAdding {
                Button("Create and continue") { Task { await model.applyDraft(continuing: true) } }.buttonStyle(ModalButtonStyle(prominent: false))
                    .keyboardShortcut(.return, modifiers: .option).disabled(!model.canEdit).accessibilityIdentifier("record-editor-create-continue")
            }
            // A footprint that fails its check never blocks: Create reads "Create anyway" with the reason beside it; a review note shows, ok is silent.
            let issue = detail?.footprintIssue, anyway = draft.isAdding && issue?.status == .error
            if let line = issue?.line { Text(line).font(.caption).foregroundStyle(.orange).lineLimit(1).accessibilityIdentifier("record-editor-check-note") }
            Button(draft.isAdding ? (anyway ? "Create anyway" : "Create") : "Save") { Task { await model.applyDraft() } }
                .buttonStyle(ModalButtonStyle(prominent: true)).tint(anyway ? .orange : nil).keyboardShortcut(.defaultAction)
                .disabled(!model.canEdit || exactDuplicate != nil).accessibilityIdentifier("record-editor-save")
        }
        .modalSizing(.recordEditor)
        .accessibilityIdentifier("record-editor")
        // U5: the table banner follows the draft and its picked part; Describe it the typed text (400 ms).
        .task(id: "\(draft.id)\(draft.part?.manufacturerPartNumber ?? "")") {
            otherTable = nil
            let suggestion = await model.suggestTable(for: draft)
            if !Task.isCancelled { otherTable = suggestion }
        }
        .task(id: "\(draft.id)\(described)") {
            guard draft.isAdding, draft.part == nil else { proposals = ([], false); return }
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            let result = await model.describe(described, in: draft)
            if !Task.isCancelled { proposals = (result.proposals, result.byModel) }
        }
        // Plan section 9: the whole-table duplicate check runs when the MPN and supplier numbers settle (300 ms); Create checks again.
        .task(id: [draft.duplicateQuery.mpn] + draft.duplicateQuery.numbers) {
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { await model.checkDuplicates(draft) }
        }
        // The rail's Change… opens the picker over the draft's row; a pick lands in the draft (`ComponentDetail.setAssociation`).
        .sheet(isPresented: Binding { detail?.picker != nil } set: { if !$0 { detail?.closePicker() } }) {
            if let detail, let picker = detail.picker {
                ComponentPickerSheet(picker: picker, current: detail.slots.first { $0.kind == picker.kind && $0.index == picker.slot }, close: { detail.closePicker() })
            }
        }
    }
    private var title: String {
        switch draft.mode {
        case .add: "New record"
        case .edit: "Edit record"
        case .duplicate: "Duplicate record"
        }
    }
    /// Above the form: the table banner, Describe it, the duplicates card and the errors (Create's, and a form step the draft refused).
    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let other = otherTable { tableBanner(other) }
            if draft.isAdding, draft.part == nil { describeIt }
            if let duplicates = draft.duplicates { duplicateCard(duplicates) }
            if let error = detail?.operationError { Text(error).foregroundStyle(.red).textSelection(.enabled).accessibilityIdentifier("record-editor-form-error") }
            if let error = draft.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
        }
        .padding([.horizontal, .top]).frame(maxWidth: .infinity, alignment: .leading)
    }
    /// S2 (U5): "Looks like <category>: this table is <T>. Add to <U> instead?" with Switch (the form reopens on U with the same part).
    private func tableBanner(_ other: String) -> some View {
        let kind = draft.part?.category?.components(separatedBy: ">").last?.trimmingCharacters(in: .whitespaces)
        return HStack {
            Text("\(kind.map { "Looks like \($0)" } ?? "This part may belong elsewhere"): this table is \(draft.table.name). Add to \(other) instead?")
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Switch") { model.switchDraft(toTable: other) }.disabled(model.isMutating).accessibilityIdentifier("record-editor-switch-table")
        }
        .font(.callout).padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain).accessibilityIdentifier("record-editor-table-banner")
    }
    /// S6 (U5): one line of free text; its proposals as chips (target column and value), unticked; a ticked chip fills the field as a suggestion.
    private var describeIt: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Describe it, e.g. 100nF 0402 X7R 16V 10%", text: $described).textFieldStyle(.roundedBorder).autocorrectionDisabled()
                .accessibilityIdentifier("record-editor-describe")
            if proposals.list.isEmpty {
                Text("Type a value, package or description").font(.caption).foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal) { HStack { ForEach(proposals.list) { describeChip($0) } } }
                Text(proposals.byModel ? "Proposed by rules and the on-device model" : "Proposed by rules").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
    private func describeChip(_ proposal: ComponentAssist.Proposal) -> some View {
        let index = draft.column(proposal.column)
        let on = index.map { draft.suggested.contains($0) && !draft.nulls[$0] && draft.text[$0] == proposal.value } ?? false
        return Button { draft.apply(proposal, !on) } label: {
            Label("\(index.map(draft.title) ?? proposal.column) · \(proposal.value)", systemImage: on ? "checkmark.square.fill" : "square").lineLimit(1)
        }
        .buttonStyle(.bordered).controlSize(.small).accessibilityIdentifier("record-editor-describe-chip")
    }
    /// An adding draft's exact duplicate: Create is disabled.
    private var exactDuplicate: CatalogDuplicates.Match? { draft.isAdding ? draft.duplicates?.exact.first : nil }
    /// "No other record with this MPN", or the exact and similar records with Open (the record's page; the draft is dropped).
    private func duplicateCard(_ duplicates: CatalogDuplicates) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if duplicates.isEmpty {
                Label(draft.duplicateQuery.mpn.isEmpty ? "No MPN to check" : "No other record with this MPN", systemImage: "checkmark.circle")
            }
            if let exact = exactDuplicate {
                Text("Already in the library as \(exact.key)").fontWeight(.medium).foregroundStyle(.red)
            }
            ForEach(Array((duplicates.exact.map { ($0, true) } + duplicates.similar.map { ($0, false) }).enumerated()), id: \.offset) { _, item in
                HStack {
                    Text(item.1 ? "Same · \(item.0.key)" : "Similar · \(item.0.key): \(item.0.mpn) and \(draft.duplicateQuery.mpn)").lineLimit(1)
                    Spacer()
                    Button("Open") { model.cancelDraft(); model.openComponent(item.0.record) }.disabled(model.isMutating)
                }
            }
        }
        .font(.callout).foregroundStyle(duplicates.isEmpty ? Color.secondary : .orange).padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background((duplicates.isEmpty ? Color.secondary : .orange).opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain).accessibilityIdentifier("record-editor-duplicate-warning")
    }
}

/// A titled symbol or footprint preview (the record editor, the component page and the FootprintCheck panel share it).
struct CatalogPreviewPane: View {
    let model: CatalogViewModel
    let title: String
    let viewer: CatalogPreviewViewer
    var height: CGFloat = 200
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased()).font(.caption).fontWeight(.semibold).foregroundStyle(.secondary)
            // No Edit on the tile (owner 2026-11-29): Edit lives on the cards.
            LibraryItemPreview(viewer, placeholder: model.libraryRoot == nil ? "Grant Library Folder to preview" : "No resolved \(title.lowercased())", edits: false)
                .frame(height: height).frame(maxWidth: .infinity).accessibilityLabel("\(title) preview")
            if let entry = viewer.entry { Text(entry.name).font(.caption).lineLimit(1).truncationMode(.middle).help(entry.name) }
        }
    }
}

/// The one symbol or footprint drawing of the catalog UI (Records, component page, Change picker, Duplicate, Place Part, library browser): the
/// editor canvas framed on the item (`CatalogPreviewViewer.framed`, no layer-rail inset), on a rounded tile, with Edit (the item in its library).
struct LibraryItemPreview: View {
    let scene: PCBScene?
    let revision: Int
    let controls: CanvasControls
    var error: String?
    var progress: String?
    /// What Edit opens; nil (or embedded) disables it.
    var entry: CatalogLibraryEntry?
    var placeholder = "No preview"
    /// False where the caller shows its own Edit (the library browser's header).
    var edits = true
    /// Before Edit opens the library (a sheet closes).
    var done: () -> Void = {}
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08))
            // Inset rather than clipped: a clipped Metal canvas draws offset on iPad.
            DocumentCanvas(scene: scene, revision: revision, controls: controls, error: error, progress: progress)
                .environment(\.canvasTrailingInset, 0).padding(4)
            if scene == nil, error == nil, progress == nil { Text(placeholder).font(.caption).foregroundStyle(.secondary) }
        }
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.separator, lineWidth: 0.5))
        .overlay(alignment: .topTrailing) {
            // A failed preview keeps Edit: opening the library is how the item gets fixed.
            if edits, scene != nil || error != nil { EditLibraryItemButton(entry: entry, done: done).buttonStyle(.bordered).controlSize(.mini).padding(6) }
        }
    }
}

extension LibraryItemPreview {
    init(_ viewer: CatalogPreviewViewer, placeholder: String = "No preview", edits: Bool = true, done: @escaping () -> Void = {}) {
        self.init(scene: viewer.scene, revision: viewer.revision, controls: viewer.controls, error: viewer.error,
                  progress: viewer.isLoading ? "Loading preview…" : nil, entry: viewer.entry, placeholder: placeholder, edits: edits, done: done)
    }
}

/// The supplier field mapping step: one column or Don't map per field, labelled like the Form; a parameter row also picks its transform (Whole, Min, Max,
/// Number) and can be added again to split a range over two columns. Suggestions of the name rule are pre-filled and marked; Save confirms them. Logic in `SupplierFieldStep`.
struct SupplierFieldStepView: View {
    @State var step: SupplierFieldStep
    /// The save error to show, if the last confirm failed.
    let error: String?
    let cancel: () -> Void
    /// The caller closes the step only when the mapping was saved; the step stays open and disabled meanwhile.
    let confirm: @MainActor (SupplierFieldStep) async -> Void
    @State private var saving = false
    /// Q11: the on-device model is being asked (`supplier-model-suggesting`).
    @State private var suggesting = false
    /// `supplier-parameter-<name>` for the whole row (unchanged), `supplier-parameter-<transform>-<name>` under a transform.
    private func parameterID(_ row: SupplierFieldStep.ParameterRow) -> String { row.transform == .whole ? row.name : "\(row.transform.rawValue)-\(row.name)" }
    var body: some View {
        ModalShell(icon: "sw.table", subtitle: step.part == nil ? "Saved for this library" : "Choose the column each supplier field fills; saved for this library") { Text("Map Supplier Fields") } trailing: {
            if suggesting { ProgressView().controlSize(.small).help("Asking the on-device model for mapping suggestions").accessibilityIdentifier("supplier-model-suggesting") }
        } content: {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(step.rows) { row in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.field.title)
                                if let value = row.value { Text(value).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                            }
                            Spacer(minLength: 12)
                            if step.proposed.contains(row.field.rawValue) { SupplierStatePill(state: .new, suggested: true, help: "Suggested from the column name; Save confirms it.") }
                            Picker(row.field.title, selection: $step.selections[row.field]) {
                                Text("Don't map").tag(String?.none)
                                ForEach(step.targets) { Text($0.title).tag(String?.some($0.column)) }
                            }
                            .labelsHidden().fixedSize().accessibilityIdentifier("supplier-field-\(row.field.rawValue)")
                        }
                    }
                    if !step.parameterRows.isEmpty {
                        Divider()
                        Text("Parameters").font(.headline)
                        ForEach(step.parameterRows) { row in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(row.name)
                                    if let value = row.value { Text(value).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                                }
                                Spacer(minLength: 12)
                                if step.proposed.contains(row.key) { SupplierStatePill(state: .new, suggested: true, help: "Suggested from the column name; Save confirms it.") }
                                Picker("Transform", selection: Binding(get: { row.transform }, set: { step.setTransform($0, forRow: row.id) })) {
                                    ForEach(SupplierField.Transform.allCases, id: \.self) { Text($0.title).tag($0) }
                                }
                                .labelsHidden().fixedSize().help("Whole value, the min or max side of a range, or its first number.")
                                .accessibilityLabel("\(row.name) transform").accessibilityIdentifier("supplier-parameter-transform-\(parameterID(row))")
                                Picker(row.name, selection: $step.parameterSelections[row.key]) {
                                    Text("Don't map").tag(String?.none)
                                    ForEach(step.targets) { Text($0.title).tag(String?.some($0.column)) }
                                }
                                .labelsHidden().fixedSize().accessibilityIdentifier("supplier-parameter-\(parameterID(row))")
                                Button { step.addRow(for: row.name) } label: { Image(systemName: "plus.circle") }.buttonStyle(.plain).disabled(!step.canAddRow(for: row.name))
                                    .help("Add this parameter again, to split a range over two columns.").accessibilityLabel("Add \(row.name)").accessibilityIdentifier("supplier-parameter-add-\(parameterID(row))")
                            }
                        }
                    }
                    if !step.conflicts.isEmpty {
                        Text("Two fields or parameters use one column (\(step.conflicts.joined(separator: ", "))): choose different columns.")
                            .font(.callout).foregroundStyle(.red).accessibilityIdentifier("supplier-field-conflict")
                    }
                    if let error {
                        Text(error).font(.callout).foregroundStyle(.red).accessibilityIdentifier("supplier-field-error")
                    }
                }
                .padding()
            }
            .disabled(saving)
        } footer: {
            Spacer()
            Button("Cancel", action: cancel).buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
                .disabled(saving).accessibilityIdentifier("supplier-field-cancel")
            Button(step.part == nil ? "Save" : "Save and Fill") {
                saving = true
                Task { await confirm(step); saving = false }
            }.buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
                .disabled(!step.conflicts.isEmpty || saving).accessibilityIdentifier("supplier-field-confirm")
        }
        .accessibilityIdentifier("supplier-field-step")
        // Q11: the model's suggestions arrive after the name rule's pre-fill; cancelled with the step, and a Save in flight keeps what it showed.
        .task(id: step.id) {
            guard let suggester = CatalogViewModel.supplierSuggester, let input = step.suggestionInput else { return }
            suggesting = true; defer { suggesting = false }
            let answer = await suggester(input.fields, input.columns)
            if !Task.isCancelled, !saving, let answer { step.suggest(answer) }
        }
    }
}
