import ParalaXSwiftUI
import SwiftiumModel
import SwiftiumEditorLibrary
import SwiftiumSession
import SwiftUI
import SwiftiumEditor

/// Home / Records switch (compact width only), Test Connection, Refresh Tables and Verify Links of a DbLib: one toolbar group (the window toolbar of a DbLib tab).
struct DbLibHomeActions: View {
    let model: CatalogViewModel
    let grantFolder: () -> Void
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        let busy = model.isLoading || model.closeInProgress
        // DF-720: compact width has no header picker; the Home / Records switch rides here (the sidebar's selection state is `browserPage`).
        if sizeClass == .compact, model.browserPages.contains(.records), model.browserPages.contains(.home) {
            Picker("Page", selection: Binding(get: { model.visiblePage }, set: { model.showingPreview = false; model.browserPage = $0 })) {
                Text("Home").tag(CatalogBrowserPage.home)
                Text("Records").tag(CatalogBrowserPage.records)
            }
            .pickerStyle(.segmented).fixedSize().accessibilityIdentifier("dblib-page-switch")
        }
        ControlGroup {
            Button { Task { await model.testDbLibConnection() } } label: { Label("Test Connection", systemImage: "waveform.path.ecg") }
                .disabled(busy).help("Test Connection").accessibilityIdentifier("dblib-test-connection")
            Button { Task { await model.refreshDbLibHome() } } label: { Label("Refresh Tables", systemImage: "arrow.clockwise") }
                .disabled(busy).help("Refresh Tables").accessibilityIdentifier("dblib-refresh")
            Button { if model.libraryRoot == nil { grantFolder() } else { Task { await model.verifyLinks() } } } label: { Label("Verify Symbol and Footprint Links", systemImage: "checkmark.shield") }
                .disabled(busy || model.page == nil)
                .help(model.page == nil ? "Verify links needs a bound Local SQLite with a loaded page" : model.libraryRoot == nil ? "Choose the library folder, then check the links" : "Verify Symbol and Footprint Links")
                .accessibilityIdentifier("dblib-verify-links")
        }
    }
}

/// The default page of a `.dblib` tab: connection, tables, search paths, the field mapping and a summary.
/// Edits parameter names, the database field of a mapping, added and removed mappings, Visible on add, the key field and table Enabled
/// (L6b) through the model's session; a tab bound to its Local SQLite saves each one at once with the snapshot.
/// Text edits happen inline in the table (one at a time); each commit is one transaction on the version shown when the edit began.
struct DbLibHome: View {
    let model: CatalogViewModel
    let definition: DbLibDefinition
    let configureLibrary: () -> Void
    let grantFolder: () -> Void
    @Environment(\.horizontalSizeClass) private var sizeClass
    private enum InlineEdit: Equatable {
        /// `[FieldMap<j>]` section whose parameter is renamed / whose database field is typed (no list is known).
        case rename(mapping: String), remap(mapping: String)
        /// An implicit line gets a parameter (prefilled with the column).
        case map(table: String, column: String)
        /// A new mapping of `table`: `column` fixed by a list choice, else typed.
        case add(table: String, column: String?)
    }
    private enum Field: Hashable { case primary, field, parameter }
    /// The edit in progress and the version shown when it began (a change in another window meanwhile makes it stale, never overwritten).
    @State private var edit: (kind: InlineEdit, base: VersionToken)?
    @State private var text = ""
    @State private var initial = ""
    @State private var fieldText = ""
    @State private var parameterText = ""
    @State private var copyNote: String?
    @State private var editingConnection = false
    @FocusState private var focused: Field?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.dbLibIssue != nil || (model.summary == nil && model.operationError != nil) {
                VStack(alignment: .leading, spacing: 4) {
                    if let issue = model.dbLibIssue { Text(issue).foregroundStyle(.orange).textSelection(.enabled) }
                    // With a bound session the status line above already shows the operation error.
                    if model.summary == nil, let issue = model.operationError { Text(issue).foregroundStyle(.orange).textSelection(.enabled) }
                }.padding(12)
                Divider()
            }
            if sizeClass == .compact {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        leftColumn
                        mappingHeader
                        mappingTable
                        mappingFooter
                        summaryStrip
                    }.padding()
                }
            } else {
                HStack(alignment: .top, spacing: 0) {
                    ScrollView { leftColumn.padding(12) }
                        .frame(width: 330).background(Color.primary.opacity(0.04))
                    Divider()
                    VStack(alignment: .leading, spacing: 0) {
                        mappingHeader
                        Divider()
                        ScrollView {
                            VStack(alignment: .leading, spacing: 8) { mappingTable; mappingFooter.padding(.horizontal, 16) }.padding(.bottom, 12)
                        }
                    }.frame(maxWidth: .infinity)
                }
                Divider()
                summaryStrip.padding(.horizontal, 16).padding(.vertical, 10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityIdentifier("dblib-home")
        .sheet(isPresented: $editingConnection) { DbLibConnectionSheet(model: model) }
        .task(id: model.settings.supplierFieldsVersion) { model.reloadSupplierFields() }   // a Naming change in Settings reaches the Home item
        .onChange(of: focused) { _, now in if now == nil { commit(viaFocusLoss: true) } }
        .onChange(of: model.homeTableOffset) { cancel(); copyNote = nil }
        .task {
            #if DEBUG
            // Screenshots: -dbLibRename <fieldmap section, e.g. fieldmap2> opens the inline rename on Home.
            if let name = EditorSettings.store.string(forKey: "dbLibRename")?.lowercased(), let map = definition.mappings.first(where: { $0.name == name }) {
                // The editor state loads after the tab opens: wait for the version the edit captures.
                for _ in 0..<100 where model.dbLibState == nil { try? await Task.sleep(for: .milliseconds(100)) }
                begin(.rename(mapping: map.name), text: map.value("parametername") ?? "")
            }
            #endif
        }
    }

    // MARK: Inline edit

    private func begin(_ kind: InlineEdit, text start: String = "", column: String? = nil) {
        guard let base = model.dbLibState?.version else { return }
        text = start; initial = start; fieldText = ""; parameterText = column ?? ""
        edit = (kind, base)
    }
    private func cancel() { edit = nil }
    /// Return commits; focus loss commits a changed non-empty value. The state is cleared first so nothing commits twice.
    private func commit(viaFocusLoss: Bool = false) {
        guard let current = edit else { return }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let command: (DbLibEdit, String)
        switch current.kind {
        case let .add(table, column):
            // The two fields share the row: focus moving between them is not a commit, the Add button and Return are.
            let field = column ?? fieldText.trimmingCharacters(in: .whitespaces), parameter = parameterText.trimmingCharacters(in: .whitespaces)
            guard !viaFocusLoss, !field.isEmpty, !parameter.isEmpty else { return }
            command = (.addFieldMap(table: table, column: field, parameter: parameter), "Map Field")
        case let .rename(mapping):
            guard !trimmed.isEmpty, trimmed != initial else { edit = nil; return }
            command = (.renameParameter(mapping: mapping, to: trimmed), "Rename Parameter")
        case let .remap(mapping):
            guard !trimmed.isEmpty, trimmed != initial else { edit = nil; return }
            command = (.remapField(mapping: mapping, column: trimmed), "Change Database Field")
        case let .map(table, column):
            guard !trimmed.isEmpty, !(viaFocusLoss && trimmed == initial) else { edit = nil; return }
            command = (.addFieldMap(table: table, column: column, parameter: trimmed), "Map Field")
        }
        edit = nil
        Task { await model.editDbLib(command.0, label: command.1, base: current.base) }
    }
    private func isEditing(_ kind: InlineEdit) -> Bool { edit?.kind == kind }
    private func inlineField(_ prompt: String, id: String, text: Binding<String>, focus: Field = .primary, help: String = "") -> some View {
        TextField(prompt, text: text)
            .textFieldStyle(.roundedBorder).controlSize(.small).font(.callout)
            .focused($focused, equals: focus)
            .onSubmit { commit() }
            .onKeyPress(.escape) { cancel(); return .handled }
            .task { focused = focus }
            .help(help)
            .accessibilityIdentifier(id)
    }

    // MARK: Left pane

    private var currentTable: DbLibDefinition.Section? { model.homeTableOffset.map { definition.tables[$0] } }
    private var liveConnected: Bool { if case .connected? = model.dbLibLiveStatus { true } else { false } }
    private var connectionState: String {
        if localBound { return "Local SQLite bound" }
        switch model.dbLibLiveStatus {
        case .connected?: return model.prefetchStatus.map { "Connected · \($0)" } ?? "Connected"
        case let .failed(_, message)?: return "Connection failed: \(message)"
        case .needsCertificateTrust?: return "Certificate needs trust"
        case nil: return model.isLoading ? "Opening…" : "Not connected"
        }
    }
    private var connectionGood: Bool { localBound || liveConnected }
    /// A live tab holds a session too (Records browse the server); only a Local SQLite one is "bound".
    private var localBound: Bool { model.session != nil && !model.isLiveDbLib }

    private var leftColumn: some View {
        VStack(alignment: .leading, spacing: 12) {
            card("Connection", accessory: Button("Edit") { editingConnection = true }.buttonStyle(.borderless).font(.callout).accessibilityIdentifier("dblib-edit-connection")) {
                fact("Source", model.name)
                if let catalog = model.backingCatalogURL { fact("Local SQLite", catalog.lastPathComponent) }
                if case let .connected(host, database, _, _, _, _)? = model.dbLibLiveStatus {
                    fact("Server", host, mono: true)
                    fact("Database", database, mono: true)
                }
                fact("Access", model.canEditDbLib ? "Read and write" : "Read only")
                status("State", connectionState, good: connectionGood)
                if let check = model.dbLibConnectionCheck { status("Last test", check.message, good: check.ok, bad: !check.ok) }
                if localBound {
                    Text("The original database connection is not used; records come from the local SQLite catalog.").font(.caption).foregroundStyle(.secondary)
                } else if !liveConnected {
                    Text("Records are read from the SQL Server once it connects, or choose a local SQLite catalog in Libraries.").font(.caption).foregroundStyle(.secondary)
                }
                if !localBound {
                    Button("Configure Local SQLite…", action: configureLibrary).buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("dblib-configure")
                }
            }
            card("Tables", accessory: Text("\(definition.tables.filter { Self.enabled($0.value("enabled")) == "Enabled" }.count) / \(definition.tables.count)").font(.callout).foregroundStyle(.secondary)) {
                ForEach(Array(definition.tables.enumerated()), id: \.offset) { offset, table in tableRow(offset, table) }
            }
            card("Model search paths") {
                let paths = definition.defaults.filter { $0.count == 2 && $0[0] == "librarysearchpath" && !$0[1].isEmpty }.map { $0[1] }
                if paths.isEmpty { Text("None in the DbLib").foregroundStyle(.secondary) }
                ForEach(Array(paths.enumerated()), id: \.offset) { _, path in Text(path).font(.callout.monospaced()).textSelection(.enabled) }
                if let sub = definition.defaults.last(where: { $0.count == 2 && $0[0] == "searchsubdirectories" })?[1] {
                    Text(sub == "1" ? "Subfolders searched" : sub == "0" ? "Subfolders not searched" : "SearchSubDirectories=\(sub)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
    private func tableRow(_ offset: Int, _ table: DbLibDefinition.Section) -> some View {
        let name = Self.title(table), current = offset == model.homeTableOffset, enabled = Self.enabled(table.value("enabled"))
        return HStack(spacing: 8) {
            // An unknown raw value shows as text below; the toggle writes True or False.
            Toggle("\(name) enabled", isOn: Binding(get: { enabled == "Enabled" }, set: { on in
                Task { await model.editDbLib(.setTableEnabled(table: table.name, on), label: on ? "Enable Table" : "Disable Table") }
            }))
            .labelsHidden().checkboxOrSwitch().disabled(!model.canEditDbLib)
            .accessibilityIdentifier("dblib-table-enabled-\(table.name)")
            Button { model.selectHomeTable(offset) } label: {
                HStack(spacing: 8) {
                    Image(systemName: "tablecells").foregroundStyle(.secondary).accessibilityHidden(true)
                    Text(name).fontWeight(current ? .semibold : .regular)
                    if enabled != "Enabled" && enabled != "Disabled" { Text(enabled).font(.caption).foregroundStyle(.secondary) }
                    Spacer(minLength: 4)
                    if let count = model.recordCount(table: table) { Text(count, format: .number).monospacedDigit().font(.callout).foregroundStyle(.secondary) }
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(current ? .isSelected : [])
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(current ? AnyShapeStyle(Color.accentColor.opacity(0.1)) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 8))
        .opacity(enabled == "Disabled" ? 0.55 : 1)
    }

    // MARK: Mapping

    private var lines: [DbLibMappingLine] {
        // Without a matching DbLib table nothing is shown (nil would mean every table).
        let explicit = currentTable == nil ? [] : CatalogViewModel.mappingRows(definition, table: currentTable, snapshot: model.snapshotTable)
        return DbLibMappingLine.lines(explicit, columns: currentTable.flatMap(model.snapshotTable)?.columns)
    }

    private var mappingHeader: some View {
        let title = VStack(alignment: .leading, spacing: 2) {
            Text("Field mapping · \(currentTable.map(Self.title) ?? "No table")").font(.headline)
            Text("Database field → component parameter").font(.caption).foregroundStyle(.secondary)
        }
        let controls = HStack(spacing: 8) {
            copyMenu
        }
        return VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack { title; Spacer(minLength: 8); controls }
                VStack(alignment: .leading, spacing: 8) { title; controls }
            }
            if let copyNote { Text(copyNote).font(.caption).foregroundStyle(.secondary).textSelection(.enabled).accessibilityIdentifier("dblib-copy-result") }
        }.padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var copyMenu: some View {
        let others = definition.tables.filter { $0.name != currentTable?.name }
        return Menu("Copy to…") {
            ForEach(others, id: \.name) { target in Button(Self.title(target)) { copy(to: target) } }
        }
        .fixedSize().disabled(!model.canEditDbLib || currentTable == nil || others.isEmpty)
        .accessibilityIdentifier("dblib-copy-to")
    }
    private func copy(to target: DbLibDefinition.Section) {
        guard let source = currentTable, let base = model.dbLibState?.version else { return }
        let plan = CatalogViewModel.dbLibCopyPlan(definition, from: source, to: target, fields: model.dbLibFields(target))
        let name = Self.title(target)
        let skipped = plan.skipped.isEmpty ? "" : " Skipped: " + plan.skipped.map { "\($0.parameter) (\($0.reason))" }.joined(separator: ", ") + "."
        guard plan.copied > 0 else {
            copyNote = (plan.skipped.isEmpty ? "No mappings to copy to \(name)." : "Nothing to copy to \(name).") + skipped; return
        }
        let key = CatalogViewModel.mappingRows(definition, table: source).first { $0.role == .key }
        let keyNote = key.map { row in plan.skipped.contains { $0.parameter == row.parameter } ? "" : " The key is copied as a plain mapping; \(name) keeps its own key." } ?? ""
        copyNote = nil
        Task {
            // Only claim the copy when the one transaction was applied and saved.
            if await model.editDbLib(plan.edits, label: "Copy Mappings", base: base) {
                copyNote = "Copied \(plan.copied) mapping\(plan.copied == 1 ? "" : "s") to \(name)." + skipped + keyNote
            }
        }
    }

    private var mappingTable: some View {
        VStack(alignment: .leading, spacing: 0) {
            if currentTable == nil {
                Text("No DbLib table matches this SQLite table.").foregroundStyle(.secondary).padding(.horizontal, 16)
            } else if lines.isEmpty {
                Text("No field mappings for this table.").foregroundStyle(.secondary).padding(.horizontal, 16)
            } else {
                // Scrolls sideways instead of clipping long field or parameter names; fills the pane when it fits.
                ViewThatFits(in: .horizontal) { grid; ScrollView(.horizontal) { grid } }
            }
        }
        .accessibilityElement(children: .contain).accessibilityIdentifier("dblib-mappings")
    }
    @ScaledMetric(relativeTo: .caption) private var headerHeight: CGFloat = 28

    /// Only the Parameter column (`wide`) takes spare width; the others hug their content.
    private func cell<C: View>(_ alignment: Alignment = .leading, minWidth: CGFloat? = nil, wide: Bool = false, @ViewBuilder _ content: () -> C) -> some View {
        content().padding(.horizontal, 10).padding(.vertical, 6).frame(minWidth: minWidth, maxWidth: wide ? .infinity : nil, alignment: alignment)
    }
    private func head(_ title: String, _ alignment: Alignment = .leading, minWidth: CGFloat? = nil, wide: Bool = false) -> some View {
        cell(alignment, minWidth: minWidth, wide: wide) { Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
            .frame(height: headerHeight)
    }
    private var arrow: some View { cell { Image(systemName: "arrow.right").font(.caption).foregroundStyle(.tertiary).accessibilityHidden(true) } }

    private var grid: some View {
        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow { head("Database field"); head("Type"); head(""); head("Parameter", minWidth: 240, wide: true); head("Visible", .center).gridColumnAlignment(.center) }
            Divider().gridCellUnsizedAxes(.horizontal)
            ForEach(lines) { line in
                GridRow {
                    switch line {
                    case let .mapped(row):
                        cell {
                            if isEditing(.remap(mapping: row.section)) {
                                inlineField("Database field", id: "dblib-field-field", text: $text, help: "The column this parameter reads. Printable ASCII only.")
                            } else { Text(row.field).font(.callout.monospaced()).fixedSize(horizontal: true, vertical: false) }
                        }
                        let type = [row.type, row.role == .key ? "key" : nil, row.unknownFieldType.map { "FieldType \($0)" }].compactMap { $0 }.joined(separator: " · ")
                        cell { Text(type.isEmpty ? "—" : type).font(.caption).foregroundStyle(.secondary) }
                        arrow
                        cell(minWidth: 240, wide: true) {
                            if isEditing(.rename(mapping: row.section)) {
                                inlineField("Parameter name", id: "dblib-rename-field", text: $text, help: "Printable ASCII only. The database field keeps its name.")
                            } else { parameterControl(row) }
                        }
                        cell(.center) { if !isReference(row) || Self.visible(row.visibleOnAdd) != "No" { visibleControl(row) } }
                    case let .implicit(column):
                        cell { Text(column.name).font(.callout.monospaced()).foregroundStyle(.secondary).fixedSize(horizontal: true, vertical: false) }
                        cell { Text(column.type).font(.caption).foregroundStyle(.secondary) }
                        arrow
                        cell(minWidth: 240, wide: true) {
                            if let table = currentTable, isEditing(.map(table: table.name, column: column.name)) {
                                inlineField("Parameter name", id: "dblib-field-parameter", text: $text)
                            } else { implicitCell(column) }
                        }
                        cell(.center) { Color.clear.frame(width: 1, height: 1) }
                    }
                }
                Divider().gridCellUnsizedAxes(.horizontal)
            }
        }
        .background(alignment: .top) { Color.primary.opacity(0.05).frame(height: headerHeight) }
    }

    /// Symbol and footprint refs have no Visible control unless the raw value is not No.
    private func isReference(_ row: DbLibMappingRow) -> Bool {
        switch row.role { case .symbolRef, .footprintRef: true; default: false }
    }
    private func implicitCell(_ column: CatalogColumn) -> some View {
        HStack(spacing: 6) {
            Text("Not mapped · implicit: \(column.name)").font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("dblib-implicit-\(column.name)")
            Spacer(minLength: 4)
            if let table = currentTable {
                Button("Map…") { begin(.map(table: table.name, column: column.name), text: column.name) }
                    .controlSize(.small).disabled(!model.canEditDbLib)
                    .accessibilityLabel("Map \(column.name)")
                    .accessibilityIdentifier("dblib-map-\(column.name)")
            }
        }
    }

    /// Under the table: Add Mapping (or its inline row), then the refusal or the footnote.
    private var mappingFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let table = currentTable {
                if case let .add(name, column)? = edit?.kind, name == table.name { addRow(table, column) } else { addControl(table) }
            }
            if let refusal = model.dbLibEditRefusal {
                Text(refusal).font(.caption).foregroundStyle(.orange).accessibilityIdentifier("dblib-edit-refusal")
            } else {
                Text((localBound ? "Changes save at once to the DbLib and its Local SQLite; Undo restores them. " : "Changes save at once to the DbLib; Undo restores them. ") + "Add, Remove and Update modes are read-only until their file format is decoded.").font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.top, 4)
    }

    /// Fields without a mapping when the database's are known, else a typed name.
    @ViewBuilder private func addControl(_ table: DbLibDefinition.Section) -> some View {
        Group {
            if let fields = model.dbLibFieldChoices(table: table) {
                Menu("Add Mapping", systemImage: "plus") {
                    ForEach(fields, id: \.self) { field in Button(field) { addMapping(table, field) } }
                }.disabled(!model.canEditDbLib || fields.isEmpty)
            } else {
                Button("Add Mapping…", systemImage: "plus") { addMapping(table, nil) }.disabled(!model.canEditDbLib)
            }
        }.controlSize(.small).fixedSize().accessibilityIdentifier("dblib-add-mapping")
    }
    private func addMapping(_ table: DbLibDefinition.Section, _ field: String?) {
        // A field with an implicit line on screen is mapped in that line.
        if let field, lines.contains(where: { if case let .implicit(c) = $0 { c.name == field } else { false } }) {
            begin(.map(table: table.name, column: field), text: field)
        } else { begin(.add(table: table.name, column: field), column: field) }
    }
    private func addRow(_ table: DbLibDefinition.Section, _ column: String?) -> some View {
        let fieldInput = Group {
            if let column { Text(column).font(.callout.monospaced()) }
            else { inlineField("Database field", id: "dblib-field-field", text: $fieldText, focus: .field).frame(maxWidth: 200) }
        }
        let arrowIcon = Image(systemName: "arrow.right").font(.caption).foregroundStyle(.tertiary).accessibilityHidden(true)
        let parameterInput = inlineField("Parameter name", id: "dblib-field-parameter", text: $parameterText, focus: column == nil ? .parameter : .primary).frame(maxWidth: 240)
        let add = Button("Add") { commit() }.controlSize(.small)
            .disabled((column ?? fieldText).trimmingCharacters(in: .whitespaces).isEmpty || parameterText.trimmingCharacters(in: .whitespaces).isEmpty)
        let cancelButton = Button("Cancel") { cancel() }.controlSize(.small)
        return VStack(alignment: .leading, spacing: 6) {
            // Stacks at compact width instead of squeezing or clipping the two fields.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { fieldInput; arrowIcon; parameterInput; add; cancelButton }
                VStack(alignment: .leading, spacing: 8) { fieldInput; parameterInput; HStack(spacing: 8) { add; cancelButton } }
            }
            Text("A parameter name, or a reserved field such as [Library Ref], [Footprint Ref 1], [Description]. Printable ASCII only.").font(.caption).foregroundStyle(.secondary)
        }
    }

    /// Every mapping can read another field or go away (not the key: choose another first). Reserved bracketed parameters
    /// (`[Library Ref]`, `[Footprint Ref 1]`) keep their names and are never the key.
    private func parameterControl(_ row: DbLibMappingRow) -> some View {
        Menu {
            if !row.parameter.hasPrefix("[") {
                Button("Rename Parameter…") { begin(.rename(mapping: row.section), text: row.parameter) }
                if row.role != .key, let table = row.tableSection {
                    Button("Use as Key Field") { Task { await model.editDbLib(.setKeyField(table: table, mapping: row.section), label: "Use as Key Field") } }
                }
            }
            if let fields = model.dbLibFieldChoices(row) {
                Picker("Database Field", selection: Binding(get: { row.field }, set: { field in
                    guard field != row.field else { return }
                    Task { await model.editDbLib(.remapField(mapping: row.section, column: field), label: "Change Database Field") }
                })) {
                    ForEach(fields, id: \.self) { Text($0).tag($0) }
                }.pickerStyle(.menu)
            } else {
                Button("Change Database Field…") { begin(.remap(mapping: row.section), text: row.field) }
            }
            if row.role != .key {
                Divider()
                Button("Remove Mapping", role: .destructive) { Task { await model.editDbLib(.removeFieldMap(mapping: row.section), label: "Remove Mapping") } }
            }
        } label: {
            HStack(spacing: 6) {
                parameterChip(row)
                Spacer(minLength: 4)
                Image(systemName: "chevron.down").font(.caption2).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .padding(.horizontal, 9).frame(height: 26).frame(maxWidth: .infinity)
            .background(row.role == nil ? AnyShapeStyle(.clear) : AnyShapeStyle(Color.accentColor.opacity(0.1)), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(.separator, lineWidth: 0.5))
            .contentShape(RoundedRectangle(cornerRadius: 7))
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .disabled(!model.canEditDbLib)
        .accessibilityLabel("Parameter \(row.parameter)\(row.role.map { ", \($0.title)" } ?? "")")
        .accessibilityHint("Rename the parameter, change its database field, use its field as the key or remove the mapping")
        .accessibilityIdentifier("dblib-param-\(row.section)")
    }
    private func parameterChip(_ row: DbLibMappingRow) -> some View {
        HStack(spacing: 6) {
            switch row.role {
            case .key: Text("Record key · \(row.parameter)").foregroundStyle(Color.accentColor)
            case .symbolRef, .footprintRef:
                Text(row.parameter).font(.callout.monospaced()).foregroundStyle(Color.accentColor)
                if let role = row.role { Text(role.title).font(.caption).foregroundStyle(.secondary) }
            case nil: Text(row.parameter)
            }
        }.font(.callout).lineLimit(1).fixedSize(horizontal: true, vertical: false)
    }
    /// `VisibleOnAdd` as a toggle; an unknown raw value also shows as text (the toggle writes True or False).
    private func visibleControl(_ row: DbLibMappingRow) -> some View {
        let shown = Self.visible(row.visibleOnAdd)
        return HStack(spacing: 4) {
            Toggle("\(row.parameter) visible on add", isOn: Binding(get: { shown == "Yes" }, set: { on in
                Task { await model.editDbLib(.setVisibleOnAdd(mapping: row.section, on), label: "Visible on Add") }
            }))
            .labelsHidden().checkboxOrSwitch().disabled(!model.canEditDbLib)
            .accessibilityIdentifier("dblib-visible-\(row.section)")
            if shown != "Yes" && shown != "No" { Text(shown).font(.callout) }
        }
    }

    // MARK: Summary

    private var summaryStrip: some View {
        let broken = model.pageBrokenLinks.map { $0.symbols + $0.footprints > 0 } ?? false
        let items: [(String, String, Color?)] = [
            ("Tables", "\(definition.tables.filter { Self.enabled($0.value("enabled")) == "Enabled" }.count) used of \(definition.tables.count)", nil),
            ("Records", model.dbLibRecordCount?.formatted() ?? "Not loaded", nil),
            ("Mapped fields (\(currentTable.map(Self.title) ?? "no table"))", mappedCount, nil),
            ("Broken links", brokenLinks, broken ? .red : nil),
            ("Connection", connectionState, connectionGood ? .green : nil),
            ("Format", "DbLib · " + (model.canEditDbLib ? "read and write" : "read only"), nil),
            ("Symbols / footprints", model.pageReferenceCounts.map { "\($0.symbols) / \($0.footprints) distinct on the loaded page" } ?? "Not loaded", nil),
        ]
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 18, alignment: .topLeading)], alignment: .leading, spacing: 10) {
            ForEach(items, id: \.0) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.0).font(.caption).foregroundStyle(.secondary)
                    Text(item.1).font(.callout).foregroundStyle(item.2.map(AnyShapeStyle.init) ?? AnyShapeStyle(.primary)).textSelection(.enabled)
                }.frame(maxWidth: .infinity, alignment: .topLeading)
            }
            // Naming (plan 5.3): a click opens Settings > Libraries on this library.
            VStack(alignment: .leading, spacing: 2) {
                Text("Naming").font(.caption).foregroundStyle(.secondary)
                Button(action: configureLibrary) { Text(model.currentNamingDetection.text(setting: model.naming.convention)).font(.callout).multilineTextAlignment(.leading) }
                    .buttonStyle(.borderless).accessibilityIdentifier("dblib-summary-naming")
            }.frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("dblib-summary")
    }
    /// Mapped lines of the current table's lines whatever the scope; without a snapshot only the explicit rows are known.
    private var mappedCount: String {
        guard let table = currentTable else { return "—" }
        let explicit = CatalogViewModel.mappingRows(definition, table: table, snapshot: model.snapshotTable)
        guard let columns = model.snapshotTable(table)?.columns else { return "\(explicit.count) explicit" }
        let all = DbLibMappingLine.lines(explicit, columns: columns)
        return "\(all.filter { if case .mapped = $0 { true } else { false } }.count) of \(all.count)"
    }
    private var brokenLinks: String {
        guard let broken = model.pageBrokenLinks else { return model.libraryRoot == nil ? "Not checked (no library folder)" : "Not checked" }
        if broken.symbols + broken.footprints == 0 { return "None on the loaded page" }
        return "\(broken.symbols) symbol, \(broken.footprints) footprint on the loaded page; first record \(broken.firstKey ?? "")"
    }

    // MARK: Pieces

    private func card<Accessory: View, Content: View>(_ title: String, accessory: Accessory, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack { Text(title).font(.headline); Spacer(minLength: 4); accessory }
            content()
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.separator, lineWidth: 0.5))
    }
    private func card<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View { card(title, accessory: EmptyView(), content: content) }
    private func fact(_ label: String, _ value: String, mono: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).foregroundStyle(.secondary).frame(width: 84, alignment: .leading)
            Text(value).font(mono ? .callout.monospaced() : .callout).textSelection(.enabled)
            Spacer(minLength: 0)
        }.font(.callout)
    }
    private func status(_ label: String, _ value: String, good: Bool, bad: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).foregroundStyle(.secondary).frame(width: 84, alignment: .leading)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Circle().fill(bad ? Color.red : good ? Color.green : Color.secondary).frame(width: 7, height: 7).accessibilityHidden(true)
                Text(value).textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }.font(.callout)
    }
    /// Table name, schema-qualified when the DbLib names a schema (same-named tables stay distinct).
    static func title(_ table: DbLibDefinition.Section) -> String {
        let name = table.value("tablename") ?? "Unnamed table", schema = table.value("schemaname") ?? ""
        return schema.isEmpty ? name : "\(schema).\(name)"
    }
    /// `Enabled` is bool-T/F with default True; other values stay raw.
    static func enabled(_ value: String?) -> String {
        guard let value, value.lowercased() != "true" else { return "Enabled" }
        return value.lowercased() == "false" ? "Disabled" : "Enabled=\(value)"
    }
    /// `VisibleOnAdd` is bool-T/F with default False; other values stay raw.
    static func visible(_ value: String?) -> String {
        guard let value, value.lowercased() != "false" else { return "No" }
        return value.lowercased() == "true" ? "Yes" : value
    }
}

/// B1906: the DbLib's own SQL Server connection (`[DatabaseLinks] ConnectionString`): Server, Port, Database, User and a password left
/// empty to keep the saved one. Test probes the edited string unsaved; Save writes it as one DbLib edit and reconnects a live tab.
struct DbLibConnectionSheet: View {
    let model: CatalogViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var loaded: DbLibConnectionFields?
    @State private var server = ""
    @State private var port = ""
    @State private var database = ""
    @State private var user = ""
    @State private var password = ""
    @State private var result: (ok: Bool, message: String)?
    @State private var busy = false

    var body: some View {
        ModalShell(systemImage: "server.rack", subtitle: model.name) { Text("Edit Connection") } trailing: {} content: {
            VStack(alignment: .leading, spacing: 0) {
                InspectorSection(title: "SQL Server") {
                    row("Server", $server, id: "dblib-connection-server", prompt: "host or host\\instance")
                    row("Port", $port, id: "dblib-connection-port", prompt: "1433")
                    row("Database", $database, id: "dblib-connection-database")
                    row("User", $user, id: "dblib-connection-user")
                    InspectorLabeled(label: "Password") {
                        InspectorBox { SecureField("Password", text: $password, prompt: Text("Leave empty to keep")).labelsHidden().textFieldStyle(.plain).accessibilityIdentifier("dblib-connection-password") }
                    }
                    if let result {
                        Text(result.message).font(.system(size: 11)).foregroundStyle(result.ok ? Color.green : Color.red).textSelection(.enabled)
                            .accessibilityIdentifier("dblib-connection-result")
                    } else if let refusal = model.dbLibEditRefusal {
                        Text(refusal).font(.system(size: 11)).foregroundStyle(.orange)
                    }
                }
            }.frame(maxHeight: .infinity, alignment: .top)
        } footer: {
            Button("Cancel") { dismiss() }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
            Spacer(minLength: 8)
            Button("Test") { run { await model.testDbLibConnection($0) } }.buttonStyle(ModalButtonStyle(prominent: false))
                .disabled(busy || loaded == nil).accessibilityIdentifier("dblib-connection-test")
            Button("Save") {
                run { fields in
                    // Nothing changed: nothing to write (the writer refuses an unchanged connection).
                    guard fields != loaded else { dismiss(); return nil }
                    guard let failure = await model.saveDbLibConnection(fields) else { dismiss(); return nil }
                    return (false, failure)
                }
            }
            .buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
            .disabled(busy || loaded == nil || !model.canEditDbLib).accessibilityIdentifier("dblib-connection-save")
        }.font(.system(size: 12)).background(Inspector.panel).frame(minWidth: 440)
        .presentationSizing(.fitted)
        .interactiveDismissDisabled(busy)
        .task {
            do {
                let fields = try await model.dbLibConnectionFields()
                server = fields.server; port = fields.port.map(String.init) ?? ""; database = fields.database; user = fields.user
                loaded = fields
            } catch { result = (false, "The connection cannot be edited: \(error)") }
        }
    }
    private func row(_ label: String, _ text: Binding<String>, id: String, prompt: String = "") -> some View {
        InspectorLabeled(label: label) {
            InspectorBox { TextField(label, text: text, prompt: Text(prompt)).labelsHidden().textFieldStyle(.plain).autocorrectionDisabled().accessibilityIdentifier(id) }
        }
    }
    /// The typed fields (an empty password keeps the saved one); a port that is not a number is said, not sent.
    private func run(_ action: @escaping @MainActor (DbLibConnectionFields) async -> (ok: Bool, message: String)?) {
        let trimmedPort = port.trimmingCharacters(in: .whitespaces)
        guard trimmedPort.isEmpty || Int(trimmedPort) != nil else { result = (false, "The port must be a number"); return }
        let fields = DbLibConnectionFields(server: server.trimmingCharacters(in: .whitespaces), port: Int(trimmedPort), database: database.trimmingCharacters(in: .whitespaces),
                                           user: user.trimmingCharacters(in: .whitespaces), password: password.isEmpty ? nil : password)
        busy = true; result = nil
        Task { result = await action(fields); busy = false }
    }
}

private extension View {
    /// A checkbox on the Mac, a switch on iOS (`.checkbox` is macOS only).
    @ViewBuilder func checkboxOrSwitch() -> some View {
        #if os(macOS)
        toggleStyle(.checkbox)
        #else
        toggleStyle(.switch).controlSize(.small)
        #endif
    }
}
