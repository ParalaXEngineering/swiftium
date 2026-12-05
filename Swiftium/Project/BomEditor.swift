import Foundation
import Observation
import SwiftiumModel
import SwiftiumSession
import SwiftUI
import SwiftiumEditor
import SwiftiumEditorWorkspace

/// ActiveBOM joined with placed parts. Snapshot changes prepare rows; selection only updates the table and bar.
struct BomEditor: View {
    /// nil while loading.
    let state: Result<BomTable, Error>?
    /// False until the project's schematic parts are loaded (designators and quantities stay empty meanwhile).
    let partsLoaded: Bool
    var standalone = false
    /// Why the project's last compile failed: the joined designators and quantities are then stale.
    var compileFailure: String?
    @Binding var selection: Set<BomTable.Line.ID>
    var perform: ((Set<Int>, BomActions.Action) -> Void)?
    /// The window's filter and selection mode; nil: the view's own (hosted tests).
    var view: BomViewState?
    /// Shows the BomDoc authoring bar (currency, production quantity, the selected line's note and line number).
    var makeEditModel: (() -> BomDocEditModel)?
    @State private var own = BomViewState()
    private var shared: BomViewState { view ?? own }
    private var query: String { shared.query }
    @AppStorage private var columns: TableColumnCustomization<BomTable.Line>
    @State private var rows: [BomTable.Line] = []
    init(state: Result<BomTable, Error>?, partsLoaded: Bool, standalone: Bool = false, compileFailure: String? = nil,
         selection: Binding<Set<Int>>, document: URL? = nil, view: BomViewState? = nil,
         makeEditModel: (() -> BomDocEditModel)? = nil, perform: ((Set<Int>, BomActions.Action) -> Void)? = nil) {
        self.makeEditModel = makeEditModel
        self.state = state; self.partsLoaded = partsLoaded; self.compileFailure = compileFailure
        self.standalone = standalone; self.view = view
        _selection = selection; self.perform = perform
        _columns = AppStorage(wrappedValue: TableColumnCustomization<BomTable.Line>(), EditorSettings.bomColumnsKey(document), store: EditorSettings.store)
    }

    var body: some View {
        let _ = Perf.event("bom.editor.body")
        switch state {
        case nil: ProgressView("Reading BOM…")
        case .failure(let error)?:
            ContentUnavailableView { Label("BOM Unavailable", icon: DocumentTab.Kind.bom.symbol) } description: { Text(String(describing: error)) }
        case .success(let table)?:
            let shown = query.isEmpty && shared.order.isEmpty ? table.lines : rows
            VStack(spacing: 0) {
                InlineFilterBar(prompt: "Filter lines", text: Bindable(shared).query, identifier: "bom-filter")
                Divider()
                if let compileFailure, partsLoaded { CompileFailureNotice(failure: compileFailure); Divider() }
                notices(table)
                if let makeEditModel { BomEditBar(bom: table, selection: $selection, make: makeEditModel); Divider() }
                self.table(shown, columns: table.columns)
            }
            #if os(iOS)
            .environment(\.editMode, Binding<EditMode> { shared.editing ? .active : .inactive } set: { shared.editing = $0.isEditing })
            #endif
            .onChange(of: table, initial: true) { previous, value in
                // A derived index can name a different catalog item after a compile.
                if !selection.isEmpty {
                    let keys = Dictionary(uniqueKeysWithValues: previous.lines.map { ($0.id, $0.catalogID) })
                    selection = Set(value.lines.filter { selection.contains($0.id) && keys[$0.id] == $0.catalogID }.map(\.id))
                }
                rows = shared.rows(value)
            }
            .onChange(of: query) { rows = shared.rows(table) }
            .onChange(of: shared.order) { rows = shared.rows(table) }
            #if DEBUG
            // Designators arrive with the project's parts, so this runs again then.
            .task(id: table.totalQuantity) {
                // Screenshots: -bomFilter <text> and -select bom:<designator> (selects the line holding it).
                if let filter = EditorSettings.store.string(forKey: "bomFilter") { shared.query = filter }
                if let target = DebugSelect.target, target.kind == "bom" { selection = Set(table.lines.filter { $0.designators.contains(target.name) }.map(\.id)) }
            }
            #endif
        }
    }

    /// What the table cannot show (read only, loading parts, stored-line and catalog-key gaps, read issues); nothing when
    /// none. The columns are the window toolbar's; the filter is the bar above.
    @ViewBuilder private func notices(_ table: BomTable) -> some View {
        let derived = table.lines.count { $0.derived }
        if standalone || !partsLoaded || derived > 0 || !table.unmatched.isEmpty || !table.issues.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                if standalone {
                    Label("Read-only stored content. Open this BomDoc in a .PrjPcb project for designators, quantities and design probing.", systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if !partsLoaded {
                    Label("Loading schematic parts: designators and quantities follow.", systemImage: "hourglass").font(.footnote).foregroundStyle(.secondary)
                } else {
                    if derived > 0 {
                        Label("\(derived) lines are not yet stored in this BomDoc (they are added the next time the BomDoc is saved elsewhere)",
                              systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange)
                            .accessibilityIdentifier("bom-derived-lines")
                    }
                    if !table.unmatched.isEmpty {
                        Label("\(table.unmatched.count) placed parts have no catalog key: \(table.unmatched.prefix(8).joined(separator: ", "))\(table.unmatched.count > 8 ? "…" : "")",
                              systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange).lineLimit(1)
                            .accessibilityIdentifier("bom-unmatched-parts")
                    }
                }
                ForEach(table.issues, id: \.self) { Text($0).font(.footnote).foregroundStyle(.orange).lineLimit(1) }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal).padding(.vertical, 10)
            Divider()
        }
    }

    private func table(_ rows: [BomTable.Line], columns offered: [BomTable.Column]) -> some View {
        ScrollViewReader { proxy in
            lines(rows, columns: offered)
                .task(id: "\(String(describing: shared.reveal))|\(rows.count)|\(rows.reduce(0) { $0 + $1.quantity })") {
                    guard let id = shared.reveal, rows.contains(where: { $0.id == id }) else { return }
                    selection = [id]
                    // The Table lays its rows out after the tab opens; a cancelled task (newer rows, view gone) does nothing.
                    do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                    proxy.scrollTo(id, anchor: .center)
                    if shared.reveal == id { shared.reveal = nil }
                }
        }
    }

    private func lines(_ rows: [BomTable.Line], columns offered: [BomTable.Column]) -> some View {
        Table(rows, selection: $selection, sortOrder: Binding { shared.order } set: { shared.order = $0 }, columnCustomization: $columns) {
            TableColumnForEach(offered) { column in
                TableColumn(column.title, value: \.[cell: column.id], comparator: .localizedStandard) { (line: BomTable.Line) in
                    BomCell(text: line.cells[column.id] ?? "", derived: line.derived && column.id == offered.first?.id).equatable()
                }
                .width(min: 40, ideal: 130, max: 500)
                .customizationID(column.id)
                .defaultVisibility(column.visible ? .visible : .hidden)
            }
        }
        #if os(macOS)
        // Double-click and Return open the Design Probe (iPad taps keep selecting rows).
        .contextMenu(forSelectionType: Int.self) { ids in
            BomActions(selection: ids, perform: perform)
        } primaryAction: { ids in if !ids.isEmpty { perform?(ids, .probe) } }
        #else
        .contextMenu(forSelectionType: Int.self) { ids in
            BomActions(selection: ids, perform: perform)
        }
        #endif
        .font(.callout)
        #if os(macOS)
        .background(BomNativeSelection(ids: rows.map(\.id), selection: $selection, columns: offered.map(\.id)))
        #endif
    }
}

/// BomDoc authoring (DF-1145): drafts of the two writable keys, saved together by Apply; the tab re-reads after the save.
private struct BomEditBar: View {
    let bom: BomTable
    @Binding var selection: Set<Int>
    @State private var model: BomDocEditModel
    @State private var currency = ""
    @State private var quantity = ""
    @State private var solutionsShown = false
    init(bom: BomTable, selection: Binding<Set<Int>>, make: () -> BomDocEditModel) {
        self.bom = bom; _selection = selection; _model = State(initialValue: make())
    }
    private var solutionsItem: Int? { BomDocEditModel.solutionsItem(in: bom, selection: selection) }
    private var edits: [BomDocEdit] {
        BomDocEditModel.edits(for: bom, currency: currency, productionQuantity: quantity)
    }
    var body: some View {
        HStack(spacing: 10) {
            field("Currency", $currency, width: 60, id: "bom-edit-currency")
            field("Quantity", $quantity, width: 70, id: "bom-edit-quantity")
            Button("Apply") { Task { await model.commit(edits) } }
                .disabled(edits.isEmpty || model.busy).accessibilityIdentifier("bom-edit-apply")
            Button("Solutions…") { solutionsShown = true }
                .disabled(solutionsItem == nil).accessibilityIdentifier("bom-solutions")
                .popover(isPresented: $solutionsShown, arrowEdge: .bottom) {
                    if let item = solutionsItem { BomSolutionsView(bom: bom, item: item, model: model) }
                }
            if let error = model.error, !solutionsShown { Text(error).font(.footnote).foregroundStyle(.red).lineLimit(2) }
            Spacer(minLength: 0)
        }
        .padding(.horizontal).padding(.vertical, 8)
        .task(id: bom) { reset() }
    }
    private func field(_ title: String, _ text: Binding<String>, width: CGFloat, id: String) -> some View {
        HStack(spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextField(title, text: text).textFieldStyle(.roundedBorder).frame(width: width).accessibilityIdentifier(id)
        }
    }
    private func reset() {
        func header(_ key: String) -> String { bom.headerValue(key) }
        currency = header("CURRENCY"); quantity = header("PRODUCTIONQUANTITY")
    }
}

/// A stored line's solutions (Altium's ActiveBOM Solutions area): set or clear the default, remove a manual one, add a manual one.
private struct BomSolutionsView: View {
    let bom: BomTable
    let item: Int
    let model: BomDocEditModel
    @State private var form = BomDocEditModel.SolutionForm()
    @State private var adding = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            let solutions = bom.solutions(item: item)
            if solutions.isEmpty { Text("No solutions").foregroundStyle(.secondary) }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(solutions) { solution in row(solution) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            if adding { addForm } else {
                Button("Add Manual Solution…") { adding = true }.disabled(model.busy).accessibilityIdentifier("bom-solution-add")
            }
            if let error = model.error { Text(error).font(.footnote).foregroundStyle(.red).lineLimit(3) }
        }
        .padding().frame(width: 520, height: 360).accessibilityIdentifier("bom-solutions-list")
    }
    private func row(_ solution: BomSolution) -> some View {
        let n = solution.index
        let supplier = [solution.supplier, solution.supplierPartNumber].filter { !$0.isEmpty }.joined(separator: " ")
        let price = solution.unitPrice.isEmpty ? "" : "\(solution.unitPrice) \(solution.currency)"
        return HStack(spacing: 6) {
            Image(systemName: solution.isDefault ? "pin.fill" : "pin").foregroundStyle(solution.isDefault ? Color.accentColor : .secondary)
                .accessibilityIdentifier("bom-solution-default-\(n)")
            VStack(alignment: .leading, spacing: 1) {
                Text([solution.manufacturer, solution.partNumber].filter { !$0.isEmpty }.joined(separator: " ")).lineLimit(1)
                Text([supplier, price].filter { !$0.isEmpty }.joined(separator: "  ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if solution.manual { Text("Manual").font(.caption2).foregroundStyle(.secondary) }
            Spacer(minLength: 0)
            ForEach(BomDocEditModel.actions(for: solution), id: \.self) { action in
                switch action {
                case .setDefault: Button("Set as Default") { act(.setDefault, solution) }.accessibilityIdentifier("bom-solution-set-default-\(n)")
                case .clearDefault: Button("Clear Default") { act(.clearDefault, solution) }.accessibilityIdentifier("bom-solution-clear-default-\(n)")
                case .remove: Button("Remove", role: .destructive) { act(.remove, solution) }.accessibilityIdentifier("bom-solution-remove-\(n)")
                }
            }
        }
        .disabled(model.busy).accessibilityElement(children: .contain).accessibilityIdentifier("bom-solution-\(n)")
    }
    private func act(_ action: BomDocEditModel.SolutionAction, _ solution: BomSolution) {
        Task { await model.perform(action, item: item, solution: solution) }
    }
    private var addForm: some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField("Manufacturer", text: $form.manufacturer).accessibilityIdentifier("bom-solution-form-manufacturer")
            TextField("Manufacturer Part Number", text: $form.partNumber).accessibilityIdentifier("bom-solution-form-mpn")
            TextField("Supplier", text: $form.supplier).accessibilityIdentifier("bom-solution-form-supplier")
            TextField("Supplier Part Number", text: $form.supplierPartNumber).accessibilityIdentifier("bom-solution-form-sku")
            TextField("Unit price", text: $form.unitPrice).accessibilityIdentifier("bom-solution-form-price")
            HStack {
                Spacer()
                Button("Cancel") { adding = false; form = .init() }.accessibilityIdentifier("bom-solution-form-cancel")
                Button("Add") {
                    Task { if await model.addSolution(item: item, form: form) { adding = false; form = .init() } }
                }.disabled(model.busy).accessibilityIdentifier("bom-solution-form-add")
            }
        }.textFieldStyle(.roundedBorder)
    }
}

#if os(macOS)
/// Re-applies the bound selection to the native table after row or column reloads, which can drop the highlight (D01).
private struct BomNativeSelection: NSViewRepresentable {
    let ids: [Int]
    /// Read only in `updateNSView`, so a selection change does not re-evaluate the editor body (D02).
    let selection: Binding<Set<Int>>
    let columns: [String]
    /// The newest update's number: a callback of an older update does nothing.
    final class Generation { var value = 0 }
    func makeCoordinator() -> Generation { Generation() }
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        let generation = context.coordinator
        generation.value += 1
        let mine = generation.value
        // The reload lands after this update; reconcile on the next turns of the run loop from the then-current selection.
        for delay in [0.0, 0.1] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak view] in
                guard generation.value == mine, let table = view.flatMap(Self.table), table.numberOfRows == ids.count else { return }
                let chosen = selection.wrappedValue
                let wanted = IndexSet(ids.enumerated().filter { chosen.contains($0.element) }.map(\.offset))
                if table.selectedRowIndexes != wanted { table.selectRowIndexes(wanted, byExtendingSelection: false) }
            }
        }
    }
    /// The nearest enclosing view that holds the Table's NSTableView.
    private static func table(near view: NSView) -> NSTableView? {
        func find(_ root: NSView) -> NSTableView? {
            if let table = root as? NSTableView { return table }
            return root.subviews.lazy.compactMap(find).first
        }
        var ancestor = view.superview
        while let current = ancestor {
            if let table = find(current) { return table }
            ancestor = current.superview
        }
        return nil
    }
}
#endif

/// A BOM tab's column picker in the window toolbar (Q13), remembered per BomDoc.
struct BomColumnsButton: View {
    let offered: [BomTable.Column]
    @AppStorage private var columns: TableColumnCustomization<BomTable.Line>
    @State private var isPresented = false
    init(offered: [BomTable.Column], document: URL?) {
        self.offered = offered
        _columns = AppStorage(wrappedValue: TableColumnCustomization<BomTable.Line>(), EditorSettings.bomColumnsKey(document), store: EditorSettings.store)
    }

    var body: some View {
        Button("Columns", systemImage: "tablecells") { isPresented = true }
            .help("Show or Hide Columns").accessibilityIdentifier("bom-columns")
            .popover(isPresented: $isPresented, arrowEdge: .bottom) { BomColumnPicker(offered: offered, columns: $columns).presentationCompactAdaptation(.popover) }
    }
}

private struct BomCell: View, Equatable {
    let text: String
    /// A live line of a placed part the BomDoc does not store yet (Q4), badged in the first column.
    var derived = false
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.text == rhs.text && lhs.derived == rhs.derived }
    var body: some View {
        HStack(spacing: 6) {
            if derived {
                Text("Not in BomDoc").font(.caption2.weight(.semibold)).foregroundStyle(.orange).lineLimit(1).fixedSize()
                    .padding(.horizontal, 5).padding(.vertical, 1).background(.orange.opacity(0.14), in: Capsule())
                    .accessibilityIdentifier("bom-derived-badge")
            }
            Text(text).lineLimit(2)
        }
    }
}

/// Both native row context menus and the selection bar use these commands.
struct BomActions: View {
    typealias Action = BomAction
    static let shown: [Action] = Action.allCases
    let selection: Set<Int>
    var perform: ((Set<Int>, Action) -> Void)?
    var body: some View {
        if perform != nil {
            ForEach(Self.shown, id: \.self) { action in
                Button(action.rawValue) { perform?(selection, action) }
                    .disabled(selection.isEmpty)
                    .accessibilityIdentifier("bom-action-" + action.rawValue)
            }
        }
    }
}

struct BomColumnPicker: View {
    let offered: [BomTable.Column]
    @Binding var columns: TableColumnCustomization<BomTable.Line>
    @State private var search = ""
    var body: some View {
        VStack(alignment: .leading) {
            if offered.count > 15 { TextField("Search columns", text: $search).textFieldStyle(.roundedBorder) }
            ScrollView {
                VStack(alignment: .leading) {
                    ForEach(offered.filter { search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) }) { column in
                        Toggle(column.title, isOn: Binding {
                            columns[visibility: column.id] == .visible || (columns[visibility: column.id] == .automatic && column.visible)
                        } set: { columns[visibility: column.id] = $0 ? .visible : .hidden })
                        .accessibilityIdentifier("bom-column-" + column.id)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding().frame(width: 300, height: 400)
    }
}
