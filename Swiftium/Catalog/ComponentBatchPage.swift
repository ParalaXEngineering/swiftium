import ParalaXSwiftUI
import SwiftUI
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditorLibrary

/// A header's sort on the batch table: the column id (`ComponentBatch.sorted`). The page sorts the rows itself, so `compare` does nothing.
private struct BatchSort: SortComparator {
    var column: String
    var order: SortOrder = .forward
    func compare(_ lhs: ComponentBatch.Row, _ rhs: ComponentBatch.Row) -> ComparisonResult { .orderedSame }
}

/// The several-components page (component detail plan 6b, D3): one row per record, one column per writable supplier field, the batch bar over the
/// selection and Update n records. Logic in `ComponentBatch` and `SupplierSync`.
struct ComponentBatchPage: View {
    let model: CatalogViewModel
    @Bindable var batch: ComponentBatch
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var sort = [BatchSort(column: "record")]
    /// The mapping step over the page; Save starts the sync over with the new mapping.
    @State private var mapping: SupplierFieldStep?
    @State private var documentText = ""
    @State private var documentKind = DocumentKind.datasheet
    @State private var documentURL = ""
    @FocusState private var searchFocused: Bool
    @FocusState private var otherFocus: Int?
    #if os(iOS)
    /// Touch multi-selection of the table needs edit mode (as in CatalogBrowser).
    @State private var editMode = EditMode.inactive
    #endif
    private var typing: Bool { searchFocused || otherFocus != nil }

    var body: some View {
        let sync = batch.sync
        VStack(spacing: 0) {
            toolbar(sync)
            Divider()
            table(sync)
            if let sync, let proposal = detailProposal(sync) {
                Divider()
                rowDetail(sync, proposal)
            }
        }
        .accessibilityIdentifier("component-batch")
        // Escape = Back and plain Return = Update, only while no field has focus (Back is `component.back`, Update `batch.apply`).
        .background {
            Group {
                Button("Back") { model.closeComponent() }.keyboardShortcut(typing ? nil : .cancelAction)
                Button("Update Records") { Task { await batch.apply() } }.keyboardShortcut(typing ? nil : .defaultAction).disabled(!batch.canApply)
            }.opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
        .sheet(isPresented: $batch.addingDocument) { addDocumentSheet }
        .sheet(isPresented: Binding(get: { mapping != nil }, set: { if !$0 { mapping = nil } })) {
            if let mapping {
                SupplierFieldStepView(step: mapping, error: model.supplierFieldError) { self.mapping = nil } confirm: { confirmed in
                    if await model.confirmSupplierFields(confirmed) { self.mapping = nil }
                }
            }
        }
        .sheet(isPresented: Binding(get: { batch.picker != nil }, set: { if !$0 { batch.closePicker() } })) {
            if let picker = batch.picker { BatchPickerSheet(batch: batch, picker: picker) }
        }
        .sheet(isPresented: Binding(get: { batch.linkSearch != nil }, set: { if !$0 { batch.cancelLinkSearch() } })) {
            if let search = batch.linkSearch { BatchLinkSearchSheet(batch: batch, search: search) }
        }
    }

    // MARK: Toolbar

    private func toolbar(_ sync: SupplierSync?) -> some View {
        HStack(spacing: 10) {
            if let sync {
                if sync.isRunning {
                    ProgressView(value: Double(sync.proposals.count), total: Double(max(sync.total, 1))) { Text("\(sync.proposals.count) of \(sync.total)") }
                        .frame(width: 140).accessibilityIdentifier("component-batch-progress")
                    Button("Stop") { sync.cancel() }.accessibilityIdentifier("component-batch-stop")
                }
                if sync.isSuggesting {
                    ProgressView().controlSize(.small).help("Asking the on-device model for mapping suggestions").accessibilityLabel("Suggesting field mappings")
                        .accessibilityIdentifier("supplier-model-suggesting")
                }
            }
            orderMenu
            Spacer(minLength: 8)
            TextField("Search", text: $batch.query).textFieldStyle(.roundedBorder).frame(maxWidth: 180).focused($searchFocused)
                .accessibilityLabel("Search records").accessibilityIdentifier("component-batch-search")
            if let sync { columnsMenu(sync); mapFields(sync) }
            #if os(iOS)
            if sizeClass != .compact { Button(editMode.isEditing ? "Done" : "Select") { editMode = editMode.isEditing ? .inactive : .active } }
            #endif
        }.padding(.horizontal, 12).padding(.vertical, 8)
    }
    /// Q6: "DigiKey, then Mouser"; each provider after the first can move up.
    private var orderMenu: some View {
        Menu("Suppliers: " + batch.order.map(\.title).joined(separator: ", then ")) {
            ForEach(Array(batch.order.enumerated()).dropFirst(), id: \.element) { index, provider in
                Button("Move \(provider.title) up") { var order = batch.order; order.swapAt(index, index - 1); batch.setOrder(order) }
                    .accessibilityAction(named: "Move \(provider.title) up") { var order = batch.order; order.swapAt(index, index - 1); batch.setOrder(order) }
            }
        }.fixedSize().accessibilityLabel("Supplier order").accessibilityIdentifier("component-batch-order")
    }
    private func columnsMenu(_ sync: SupplierSync) -> some View {
        Menu("Columns") {
            ForEach(sync.matrixColumns) { column in
                if column.tickable {
                    Toggle("Write \(column.title)", isOn: Binding(get: { sync.columnTick(column.id) == .on }, set: { sync.setColumn(column.id, $0) }))
                        .disabled(sync.columnTick(column.id) == .none)
                }
                if column.suggested { Button("Don't map \(column.column)") { sync.reject(column.id) } }
            }
        }.fixedSize().accessibilityLabel("Columns to write").accessibilityIdentifier("component-batch-columns")
    }
    private func mapFields(_ sync: SupplierSync) -> some View {
        Button("Map Fields…") {
            // A part the suppliers found, so the parameter rows list its names and values.
            mapping = model.supplierFieldStep(sample: sync.proposals.lazy.compactMap(\.part).first)
        }.disabled(sync.isRunning || model.isMutating || batch.isMutating).accessibilityIdentifier("component-batch-map-fields")
    }

    /// Add Document… over the selected records (a sheet: a bar button is no popover anchor).
    private var addDocumentSheet: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Add document to \(batch.selection.count) records").font(.headline)
            HStack {
                DocumentKindPicker(kind: $documentKind, id: "component-batch-add-document-kind")
                if documentKind == .other { TextField("Description", text: $documentText).textFieldStyle(.roundedBorder) }
            }
            TextField("URL", text: $documentURL).textFieldStyle(.roundedBorder).autocorrectionDisabled()
            HStack {
                Spacer()
                Button("Cancel") { batch.addingDocument = false }.keyboardShortcut(.cancelAction)
                Button("Add") {
                    batch.addingDocument = false
                    Task { await batch.addDocument(description: documentKind.description(other: documentText), url: documentURL) }
                }.keyboardShortcut(.defaultAction).disabled(documentURL.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }.padding(16).frame(minWidth: 340).accessibilityIdentifier("component-batch-add-document-sheet")
        .onAppear { documentKind = .datasheet; documentText = ""; documentURL = "" }
    }

    // MARK: Table

    private func table(_ sync: SupplierSync?) -> some View {
        let compact = sizeClass == .compact
        let rows = ComponentBatch.sorted(batch.tableRows, by: sort.first?.column ?? "record", descending: sort.first?.order == .reverse)
        return Table(rows, selection: $batch.selection, sortOrder: $sort) {
            TableColumn("Record", sortUsing: BatchSort(column: "record")) { row in
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.record).font(.body.monospaced()).lineLimit(1)
                    if let mpn = row.mpn { Text(mpn).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    if compact {
                        Text(row.status.isEmpty ? "" : row.status + (row.cells.contains { $0.accepted } ? " · \(row.cells.filter(\.accepted).count) to write" : ""))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }.width(min: 110, ideal: 160)
            TableColumn("Symbol", sortUsing: BatchSort(column: "symbol")) { row in Text(row.symbol ?? "").lineLimit(1) }.width(min: 80, ideal: 120)
            TableColumn("Footprint", sortUsing: BatchSort(column: "footprint")) { row in
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.footprint ?? "").lineLimit(1)
                    if let line = row.footprintLine {
                        Text(line).font(.caption).foregroundStyle(row.footprintStatus == .error ? Color.red : .secondary).lineLimit(2)
                    }
                }
            }.width(min: 100, ideal: 160)
            TableColumn("Suppliers", sortUsing: BatchSort(column: "suppliers")) { row in
                HStack(spacing: 4) {
                    ForEach(Array(row.suppliers.enumerated()), id: \.offset) { _, name in
                        SupplierNameLabel(name: name).labelStyle(.iconOnly).accessibilityLabel(name).help(name)
                    }
                }
            }.width(min: 60, ideal: 80)
            TableColumn("Status", sortUsing: BatchSort(column: "status")) { row in Text(row.status).foregroundStyle(.secondary).lineLimit(1) }.width(min: 70, ideal: 90)
            // The supplier name is written with the part number, and the Suppliers column shows the names.
            TableColumnForEach(sync?.matrixColumns.filter { $0.tickable || $0.id != "supplierName" } ?? []) { column in
                TableColumn(column.suggested ? "\(column.title) (suggested)" : column.title, sortUsing: BatchSort(column: column.id)) { row in
                    if let cell = row.cells.first(where: { $0.column == column.id }) {
                        BatchCellView(cell: cell, title: column.title, finding: batch.finding(row.key, column: column.id), tickable: column.tickable, enabled: !batch.isMutating) { batch.toggle(column: column.id, of: row.key) }
                    }
                }.width(min: 120, ideal: 180)
            }
        }
        #if os(iOS)
        .environment(\.editMode, $editMode)
        #endif
        .accessibilityIdentifier("component-batch-table")
    }

    // MARK: Row detail

    /// The one selected row whose proposal has candidates to pick from or no part (not found, failed: Other reference).
    private func detailProposal(_ sync: SupplierSync) -> SupplierSync.Proposal? {
        guard batch.selection.count == 1, let key = batch.selection.first, let proposal = sync.proposals.first(where: { $0.record == key }) else { return nil }
        return !proposal.candidates.isEmpty || proposal.part == nil ? proposal : nil
    }
    private func rowDetail(_ sync: SupplierSync, _ proposal: SupplierSync.Proposal) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(proposal.key).fontWeight(.semibold)
                if case let .failed(reason) = proposal.status { Text(reason).font(.callout).foregroundStyle(.red) }
                BatchCandidateRadios(sync: sync, proposal: proposal, busy: batch.isMutating)
                if proposal.part == nil { BatchOtherReference(sync: sync, id: proposal.id, busy: batch.isMutating, focus: $otherFocus).id(proposal.id) }
            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
        }.frame(maxHeight: 220).accessibilityIdentifier("component-batch-detail")
    }
}

/// One matrix cell: the value the record will have. An open cell is a button that toggles the choice.
private struct BatchCellView: View {
    let cell: ComponentBatch.Row.Cell
    let title: String
    let finding: SupplierValueFinding?
    let tickable: Bool
    let enabled: Bool
    let toggle: () -> Void
    var body: some View {
        Group { if cell.open && tickable { Button(action: toggle) { content }.buttonStyle(.plain).disabled(!enabled) } else { content } }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine).accessibilityLabel(title).accessibilityValue(spoken)
    }
    private var content: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 4) {
                Text(cell.value ?? "").foregroundStyle(cell.accepted ? Color.accentColor : .primary).lineLimit(1)
                if let source = cell.source { Text(source).font(.caption2).padding(.horizontal, 4).background(.quaternary, in: Capsule()) }
            }
            if cell.accepted {
                Text(cell.current.map { $0.isEmpty ? "was empty" : "was \($0)" } ?? "was empty").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            } else if cell.open, let proposed = cell.proposed {
                Text("supplier: \(proposed)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if cell.disagrees { Label("Suppliers disagree", systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.purple) }
            if let finding { FindingCaption(finding: finding) }
        }
    }
    private var spoken: String {
        var text = "database \(cell.current ?? "empty")"
        if let proposed = cell.proposed { text += ", supplier \(proposed)" + (cell.source.map { " from \($0)" } ?? "") }
        if cell.open { text += cell.accepted ? ", will write" : ", keeps current" }
        if cell.disagrees { text += ", Suppliers disagree" }
        if let finding { text += ", " + FindingCaption.text(finding) }
        return text
    }
}

/// The candidates of a record as radio cards; picking one writes it like an exact hit.
private struct BatchCandidateRadios: View {
    let sync: SupplierSync
    let proposal: SupplierSync.Proposal
    let busy: Bool
    var body: some View {
        ForEach(Array(proposal.candidates.enumerated()), id: \.offset) { n, part in
            let picked = part == proposal.part
            Button { sync.choose(part, for: proposal.id) } label: {
                HStack(spacing: 9) {
                    Image(systemName: picked ? "largecircle.fill.circle" : "circle").foregroundStyle(picked ? Color.accentColor : .secondary).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(part.manufacturerPartNumber).font(.system(size: 11.5, design: .monospaced)).fontWeight(.semibold).lineLimit(1)
                        Text(detail(part)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }
                .padding(9).background(.background, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(picked ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: picked ? 1.5 : 0.5))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(busy).accessibilityAddTraits(picked ? .isSelected : []).accessibilityIdentifier("component-batch-choice-\(n)")
        }
    }
    private func detail(_ part: SupplierPart) -> String {
        var parts = [SupplierCandidates.packageText(part), part.lifecycle.rawValue].compactMap { $0 }
        if !proposal.footprints.isEmpty, !SupplierCandidates.matches(part, footprints: proposal.footprints) { parts.append("other package") }
        return parts.joined(separator: " · ")
    }
}

/// "Other reference": searches another keyword for a record without a part; never picks.
private struct BatchOtherReference: View {
    let sync: SupplierSync
    let id: Int
    let busy: Bool
    let focus: FocusState<Int?>.Binding
    @State private var text = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("Other reference", text: $text).textFieldStyle(.roundedBorder).autocorrectionDisabled().focused(focus, equals: id).onSubmit(search)
                    .accessibilityIdentifier("component-batch-other-reference")
                Button("Search", action: search).disabled(text.trimmingCharacters(in: .whitespaces).isEmpty || sync.searching != nil)
                    .accessibilityIdentifier("component-batch-other-search")
            }
            if sync.searching == id { ProgressView().controlSize(.small) }
        }.disabled(sync.isRunning || busy)
    }
    private func search() { sync.searchOther(text, for: id) }
}

/// Set symbol / Set footprint over the selected records: the explorer (`ComponentExplorer`) with the check's line ("passes 3 of 3");
/// Use commits on every selected record.
private struct BatchPickerSheet: View {
    let batch: ComponentBatch
    @Bindable var picker: ComponentPicker
    @State private var selection: ComponentPicker.Candidate.ID?
    var body: some View {
        let chosen = picker.candidate(selection)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Set \(picker.kind == .symbol ? "symbol" : "footprint") for \(batch.selection.count) records").font(.headline)
                if picker.isListing || picker.isChecking { ProgressView().controlSize(.small) }
                Spacer()
                ComponentPickerSearch(picker: picker).frame(maxWidth: 260)
            }
            ComponentExplorer(picker: picker, current: nil, selection: $selection, close: { batch.closePicker() }).frame(minHeight: 280)
            if let error = batch.operationError { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { batch.closePicker() }.keyboardShortcut(.cancelAction)
                Button("Use") { if let chosen { Task { await batch.pick(chosen) } } }
                    .keyboardShortcut(.defaultAction).disabled(chosen == nil || batch.isMutating).accessibilityIdentifier("component-batch-use")
            }
        }.padding(16).modalSizing(ModalLayout(minSize: CGSize(width: 800, height: 520), maxWidth: 1280)).accessibilityIdentifier("component-batch-picker")
    }
}

/// Add supplier link...: what the search found per record, a toggle for the found ones, the reason for the others.
private struct BatchLinkSearchSheet: View {
    let batch: ComponentBatch
    let search: ComponentBatch.LinkSearch
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Add \(search.provider.title) link").font(.headline)
            List(Array(search.entries.enumerated()), id: \.element.id) { n, entry in
                HStack {
                    if entry.toggleable {
                        Toggle(entry.record, isOn: Binding(get: { entry.on }, set: { batch.setLinkToggle($0, for: entry.key) }))
                    } else {
                        Text(entry.record)
                    }
                    Spacer(minLength: 8)
                    Text(text(entry.state)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }.accessibilityIdentifier("component-batch-link-\(n)")
            }.frame(minHeight: 220)
            if let message = search.message { Text(message).font(.caption).foregroundStyle(.secondary) }
            if let error = batch.operationError { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                if search.isRunning {
                    ProgressView().controlSize(.small)
                    Text("\(search.entries.filter { $0.state != .waiting }.count) of \(search.entries.count)").font(.caption).foregroundStyle(.secondary)
                    Button("Stop") { batch.stopLinkSearch() }
                }
                Spacer()
                Button("Cancel") { batch.cancelLinkSearch() }.keyboardShortcut(.cancelAction)
                Button("Add \(search.count) links") { Task { await batch.commitLinks() } }
                    .keyboardShortcut(.defaultAction).disabled(search.count == 0 || search.isRunning || batch.isMutating)
                    .accessibilityIdentifier("component-batch-link-commit")
            }
        }.padding(16).frame(minWidth: 400, minHeight: 360).accessibilityIdentifier("component-batch-link-search")
    }
    private func text(_ state: ComponentBatch.LinkSearch.State) -> String {
        switch state {
        case .waiting: "waiting"
        case let .found(number): number
        case .notFound: "not found"
        case .noMPN: "no part number"
        case .linked: "already linked"
        case let .failed(reason): reason
        }
    }
}
