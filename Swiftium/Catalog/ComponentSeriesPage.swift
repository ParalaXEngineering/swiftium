import ParalaXSwiftUI
import SwiftUI
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditorLibrary

/// The series review page (add-component plan S3) and its settings panel (S4): the parts of one series or a pasted list as rows to tick, the key
/// pattern, the description template and Create n records. Logic in `ComponentSeries`; Create opens 6b on the new records (`createSeries`).
struct ComponentSeriesPage: View {
    let model: CatalogViewModel
    @Bindable var series: ComponentSeries
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var selection: Int?
    @State private var mapping: SupplierFieldStep?
    @State private var showingSettings = false
    @FocusState private var focused: String?

    /// A column the table shows: a varying parameter (by index in `series.varying`) or a table column (by index in the row's cells).
    private struct Column: Identifiable { let id: Int; let title: String }

    var body: some View {
        let rows = series.rows, ticked = series.tickedIDs.count
        let active = series.activeGroup?.members ?? [], library = active.filter { series.inLibrary[$0] != nil }.count
        VStack(spacing: 0) {
            toolbar
            Divider()
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    header
                    table(rows)
                    if let row = rows.first(where: { $0.id == selection }) { Divider(); detail(row) }
                }
                if sizeClass != .compact { Divider(); ScrollView { settings(rows).padding(12) }.frame(width: 290).accessibilityIdentifier("component-series-settings") }
            }
            Divider()
            bottomBar(ticked: ticked, library: library, total: active.count)
        }
        .accessibilityIdentifier("component-series")
        // Escape = Back and plain Return = Create, only while no field has focus.
        .background {
            Group {
                Button("Back") { model.closeComponent() }.keyboardShortcut(focused == nil ? .cancelAction : nil).disabled(series.isCreating)
                Button("Create") { Task { await model.createSeries() } }.keyboardShortcut(focused == nil ? .defaultAction : nil).disabled(!canCreate(ticked))
            }.opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
        .sheet(isPresented: $showingSettings) {
            ScrollView { settings(rows).padding(16) }.frame(minWidth: 320, minHeight: 360).accessibilityIdentifier("component-series-settings-sheet")
        }
        .sheet(isPresented: Binding(get: { series.picker != nil }, set: { if !$0 { model.closeSeriesPicker() } })) {
            if let picker = series.picker {
                let item = picker.kind == .symbol ? series.symbol : series.footprint
                ComponentPickerSheet(picker: picker, current: nil, now: item?.item, close: { model.closeSeriesPicker() })
            }
        }
        .sheet(isPresented: Binding(get: { mapping != nil }, set: { if !$0 { mapping = nil } })) {
            if let mapping {
                SupplierFieldStepView(step: mapping, error: model.supplierFieldError) { self.mapping = nil } confirm: { confirmed in
                    if await model.confirmSupplierFields(confirmed) { series.supplierFields = model.supplierFields; self.mapping = nil }
                }
            }
        }
    }

    private func canCreate(_ ticked: Int) -> Bool { ticked > 0 && !series.needsFootprint && !series.isRunning && !series.isChecking && !series.isCreating && !model.isMutating }

    // MARK: Toolbar and header

    private var toolbar: some View {
        HStack(spacing: 10) {
            Button { model.closeComponent() } label: { Label("Back", systemImage: "chevron.backward") }.disabled(series.isCreating).accessibilityIdentifier("component-series-back")
            if series.isRunning {
                ProgressView(value: Double(series.done), total: Double(max(series.planned, 1))) {
                    Text("\(series.done) of \(series.planned)" + (series.seedPart.map { " · \($0.provider.title)" } ?? ""))
                }.frame(width: 190).accessibilityIdentifier("component-series-progress")
                Button("Stop") { series.cancel() }.accessibilityIdentifier("component-series-stop")
            } else if series.isChecking {
                ProgressView().controlSize(.small).accessibilityLabel("Checking the library")
                Text("Checking the library").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if sizeClass == .compact { Button("Settings") { showingSettings = true }.accessibilityIdentifier("component-series-settings-button") }
        }.padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !series.sharedFacts.isEmpty {
                Text("All parts: " + series.sharedFacts.joined(separator: " · ")).fontWeight(.medium).accessibilityIdentifier("component-series-shared")
            }
            if !series.varying.isEmpty {
                HStack(spacing: 6) {
                    Text("Varying").font(.caption).foregroundStyle(.secondary)
                    ForEach(series.varying, id: \.self) { Text($0).font(.caption).padding(.horizontal, 7).padding(.vertical, 1).background(.quaternary, in: Capsule()) }
                }.accessibilityIdentifier("component-series-varying")
            }
            ForEach(series.otherGroups) { group in
                HStack {
                    Text("\(group.name.isEmpty ? "Other parameters" : group.name): \(group.count) more part\(group.count == 1 ? "" : "s"), different footprint")
                        .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 8)
                    if let part = series.members.first(where: { $0.id == group.members.first })?.part {
                        Button("Add this group next") { model.openSeries(.part(part)) }.buttonStyle(.borderless).accessibilityIdentifier("component-series-group-\(group.id)")
                    }
                }
            }
            if let message = series.message { Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled).accessibilityIdentifier("component-series-message") }
        }.padding(.horizontal, 12).padding(.vertical, 8).frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Table

    private func table(_ rows: [ComponentSeries.Row]) -> some View {
        let varying = series.varying.enumerated().map { Column(id: $0.offset, title: $0.element) }
        // The table's columns some row writes (a key, a description, the mapped values); empty ones stay out.
        let written = series.table.columns.indices.filter { index in rows.contains { $0.cells.indices.contains(index) && !Self.text($0.cells[index]).isEmpty } }
            .map { Column(id: $0, title: series.table.columns[$0].name) }
        return Table(rows, selection: $selection) {
            TableColumn("") { row in
                Toggle("Create \(row.title)", isOn: Binding(get: { row.ticked }, set: { series.tick(row.id, $0) })).labelsHidden()
                    .disabled(row.inLibrary != nil || row.part == nil).accessibilityIdentifier("component-series-tick-\(row.id)")
            }.width(28)
            TableColumn("MPN") { row in
                VStack(alignment: .leading, spacing: 1) {
                    Text(row.title).font(.body.monospaced()).lineLimit(1)
                    if let note = row.note, row.inLibrary == nil { Text(note).font(.caption).foregroundStyle(row.part == nil ? Color.red : .secondary).lineLimit(2) }
                }
            }.width(min: 120, ideal: 170)
            TableColumnForEach(varying) { column in
                TableColumn(column.title) { row in Text(row.values.indices.contains(column.id) ? row.values[column.id] : "").lineLimit(1) }.width(min: 70, ideal: 100)
            }
            TableColumn("Lifecycle") { row in if let part = row.part, part.lifecycle != .unknown { LifecyclePill(lifecycle: part.lifecycle).font(.caption) } }.width(min: 70, ideal: 90)
            TableColumn("In library") { row in
                if let match = row.inLibrary {
                    HStack(spacing: 4) {
                        Text(match.key).lineLimit(1)
                        Button("Open") { model.openComponent(match.record) }.buttonStyle(.borderless).accessibilityIdentifier("component-series-open-\(row.id)")
                    }
                }
            }.width(min: 70, ideal: 110)
            TableColumn("Key") { row in
                if row.part != nil, row.inLibrary == nil, row.ticked, !series.generatesKey {
                    TextField("Key", text: Binding(get: { row.key }, set: { series.keyEdits[row.id] = $0 })).textFieldStyle(.plain).font(.body.monospaced())
                        .focused($focused, equals: "key-\(row.id)").accessibilityIdentifier("component-series-key-\(row.id)")
                }
            }.width(min: 80, ideal: 110)
            TableColumn("Description") { row in Text(row.description).lineLimit(1) }.width(min: 160, ideal: 260)
            TableColumnForEach(written) { column in
                TableColumn(column.title) { row in
                    // New values show in the accent colour: nothing is stored yet.
                    Text(row.cells.indices.contains(column.id) ? Self.text(row.cells[column.id]) : "").foregroundStyle(Color.accentColor).lineLimit(1)
                }.width(min: 90, ideal: 140)
            }
        }.accessibilityIdentifier("component-series-table")
    }
    private static func text(_ cell: CatalogCell) -> String { if case .null = cell { "" } else { cell.display } }

    private func detail(_ row: ComponentSeries.Row) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(row.title).font(.body.monospaced()).fontWeight(.semibold)
            if let note = row.note { Text(note).font(.callout).foregroundStyle(.secondary) }
            if let part = row.part {
                if !part.variations.isEmpty {
                    Text(part.variations.map { [$0.digiKeyNumber, $0.packageType].compactMap { $0 }.joined(separator: " · ") }.joined(separator: "   ")).font(.caption.monospaced())
                        .foregroundStyle(.secondary).textSelection(.enabled)
                }
                if let sheet = part.datasheetURL, let url = URL(string: sheet) { Link("Datasheet", destination: url).font(.caption) }
            }
        }.padding(10).frame(maxWidth: .infinity, alignment: .leading).accessibilityIdentifier("component-series-detail")
    }

    // MARK: Settings (S4)

    private func settings(_ rows: [ComponentSeries.Row]) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Table").font(.caption).foregroundStyle(.secondary)
                // ponytail: no table switch here; the series goes into the table the page was opened on.
                Text("\(series.table.schema).\(series.table.name)").accessibilityIdentifier("component-series-table-name")
            }
            if !series.generatesKey && !series.keysAreMPNs, series.keyPattern != nil { keyPattern }
            template(rows)
            if series.model(.symbol) != nil { libraryRow(.symbol) }
            if series.model(.footprint) != nil { libraryRow(.footprint) }
            Button("Map Fields…") { mapping = model.supplierFieldStep(sample: series.seedPart) }
                .disabled(series.isRunning || series.isCreating || model.isMutating).accessibilityIdentifier("component-series-map-fields")
        }
    }

    /// S4 Symbol / Footprint: the shared item every record takes, picked in the explorer; a missing footprint is red and blocks Create.
    private func libraryRow(_ kind: CatalogLibraryReference.Kind) -> some View {
        let isSymbol = kind == .symbol, item = isSymbol ? series.symbol : series.footprint, missing = !isSymbol && item == nil
        let name = isSymbol ? "Symbol" : "Footprint"
        return VStack(alignment: .leading, spacing: 3) {
            Text(name).font(.caption).foregroundStyle(missing ? Color.red : .secondary)
            Button(item?.item ?? "Choose \(name.lowercased())…") { Task { await model.openSeriesPicker(kind) } }
                .disabled(series.isCreating).accessibilityIdentifier("component-series-\(name.lowercased())")
            if let line = series.pickChecks[kind], item != nil { Text(line).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("component-series-\(name.lowercased())-check") }
            else if missing { Text("Required before Create").font(.caption).foregroundStyle(.red) }
        }
    }

    private var keyPattern: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Key pattern").font(.caption).foregroundStyle(.secondary)
            HStack {
                TextField("Prefix", text: Binding(get: { series.keyPattern?.prefix ?? "" }, set: { series.keyPattern?.prefix = $0 })).textFieldStyle(.roundedBorder)
                    .focused($focused, equals: "prefix").accessibilityIdentifier("component-series-key-prefix")
                TextField("Start", value: Binding(get: { series.keyPattern?.start ?? 0 }, set: { series.keyPattern?.start = $0 }), format: .number.grouping(.never))
                    .textFieldStyle(.roundedBorder).frame(width: 80).focused($focused, equals: "start").accessibilityIdentifier("component-series-key-start")
            }
            let ids = series.tickedIDs, keys = series.keys
            if let first = ids.first.flatMap({ keys[$0] }), let last = ids.last.flatMap({ keys[$0] }) {
                Text("\(first) … \(last)").font(.caption.monospaced()).foregroundStyle(.secondary).accessibilityIdentifier("component-series-key-preview")
            }
        }
    }

    private func template(_ rows: [ComponentSeries.Row]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Description template").font(.caption).foregroundStyle(.secondary)
            TextField("", text: Binding(get: { series.template ?? "" }, set: { series.template = $0.isEmpty ? nil : $0 }),
                      prompt: Text(series.effectiveTemplate ?? "Each part keeps its own description"), axis: .vertical)
                .textFieldStyle(.roundedBorder).focused($focused, equals: "template").accessibilityLabel("Description template").accessibilityIdentifier("component-series-template")
            if let example = rows.first(where: \.ticked)?.description, !example.isEmpty {
                Text(example).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("component-series-example")
            }
            if !series.unknownPlaceholders.isEmpty {
                Text("No value for: " + series.unknownPlaceholders.map { "{\($0)}" }.joined(separator: ", ")).font(.caption).foregroundStyle(.red)
                    .accessibilityIdentifier("component-series-unknown")
            }
            Text(series.templateByModel ? "rules and the on-device model" : "rules only").font(.caption2).foregroundStyle(.secondary)
        }
    }

    // MARK: Bottom bar

    private func bottomBar(ticked: Int, library: Int, total: Int) -> some View {
        HStack(spacing: 10) {
            if total > 0, library == total, !series.isRunning, !series.isChecking {
                Text("All \(total) members are in the library").foregroundStyle(.secondary).accessibilityIdentifier("component-series-summary")
            } else {
                Text("\(ticked) to create · \(library) skipped (in the library) · \(max(0, total - ticked - library)) unticked").foregroundStyle(.secondary)
                    .accessibilityIdentifier("component-series-summary")
            }
            Spacer(minLength: 8)
            Button("Cancel") { model.closeComponent() }.disabled(series.isCreating).accessibilityIdentifier("component-series-cancel")
            Button("Create \(ticked) record\(ticked == 1 ? "" : "s")") { Task { await model.createSeries() } }
                .buttonStyle(.borderedProminent).disabled(!canCreate(ticked)).accessibilityIdentifier("component-series-create")
        }.padding(.horizontal, 12).padding(.vertical, 8)
    }
}
