import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumModel
import SwiftiumSession
import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditorWorkspace
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct CatalogBrowser: View {
    @Bindable var model: CatalogViewModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    #if os(iOS)
    /// Touch multi-selection of the records table (Sync with Suppliers) needs edit mode; the compact Key-only list stays single.
    @State private var editMode = EditMode.inactive
    #endif
    let grantFolder: () -> Void
    let grantSaveFolder: () -> Void
    var configureLibrary: () -> Void = {}
    var editOriginalLibrary: (CatalogLibraryEntry) -> Void = { _ in }

    var body: some View {
        let _ = Perf.event("catalog.browser")
        VStack(spacing: 0) {
            statusLine
            Divider()
            // An IntLib shows the same records and component page, read-only (intlib-catalog U1).
            if model.visiblePage == .component, let series = model.componentSeries {
                ComponentSeriesPage(model: model, series: series)
            } else if model.visiblePage == .component, let batch = model.componentBatch {
                ComponentBatchPage(model: model, batch: batch)
            } else if model.visiblePage == .component, let detail = model.component {
                ComponentPage(model: model, detail: detail)
            } else if model.visiblePage == .home, let definition = model.dbLib {
                DbLibHome(model: model, definition: definition, configureLibrary: configureLibrary, grantFolder: grantFolder)
            } else if model.showingPreview {
                preview
            } else if model.summary != nil {
                records
            } else if model.isLoading {
                Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("Catalog Unavailable", systemImage: "exclamationmark.triangle", description: Text(model.error ?? "Cannot read this catalog."))
            }
            if let error = model.error, model.summary != nil || model.isIntegrated {
                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled).padding(8)
            }
        }
        .disabled(model.closeInProgress)
        .opacity(model.closeInProgress ? 0.55 : 1)
        .sheet(item: $model.draft) { draft in
            CatalogRecordEditor(draft: draft, model: model)
                .interactiveDismissDisabled()
        }
        .popover(isPresented: $model.showingProvenance) { provenance }
        .sheet(isPresented: $model.showingLifecycleSQL) { CatalogLifecycleSQLSheet(model: model) }
        .confirmationDialog("Delete selected record?", isPresented: $model.confirmingDelete) {
            Button("Delete Record", role: .destructive) { Task { await model.deleteSelected() } }
        }
    }
    /// Source and Provenance (View menu): the catalog's path, backing, ID and metadata.
    private var provenance: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(model.isIntegrated ? "Integrated library source" : model.isDbLib ? "DbLib · local SQLite override" : "Local SQLite copy").font(.headline)
                Text(model.url.path)
                if model.isDbLib, let backing = model.backingCatalogURL { Text("Local SQLite: \(backing.path)").font(.caption) }
                if let summary = model.summary {
                    Text("Catalog: \(summary.catalogID.uuidString)")
                    if let row = model.selected?.record.key { Text("Identity: \(row.schema).\(row.table) / \(row.row)") }
                    ForEach(["format", "catalog_id", "captured_utc", "database", "database_collation", "server_version", "consistency", "source_sha256", "library_root"].filter { summary.metadata[$0] != nil }, id: \.self) { key in
                        Text("\(key): \(summary.metadata[key] ?? "")").font(.caption)
                    }
                }
                if let listing = model.listing { Text("SHA-256: \(listing.sourceFingerprint)").font(.caption) }
            }.textSelection(.enabled).padding()
        }.frame(width: sizeClass == .compact ? 330 : 560, height: 400)
    }
    /// Q11: Open, Duplicate, Delete and Sync with Suppliers, as in the toolbar; the commands act on the selection, so a right-clicked row is selected first.
    @ViewBuilder private func recordMenu(_ keys: Set<CatalogRecordKey>) -> some View {
        ForEach(model.recordMenu(keys), id: \.id) { item in
            Button(item.title, systemImage: item.image, role: item.destructive ? .destructive : nil, action: item.action)
                .disabled(!item.enabled).accessibilityIdentifier(item.id)
        }
    }
    /// What the toolbar buttons cannot say: a commit in flight, trimmed history and the last failed operation.
    @ViewBuilder private var statusLine: some View {
        let trimmed = model.editState?.trimmedHistory ?? 0 > 0
        if saveStatus != nil || trimmed || model.operationError != nil || model.actionResult != nil {
            VStack(alignment: .leading, spacing: 4) {
                if let result = model.actionResult { Text(result).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                if let saveStatus { Text(saveStatus).font(.caption).foregroundStyle(.secondary) }
                if trimmed { Text("Undo history limited; older steps were removed.").font(.caption).foregroundStyle(.secondary) }
                if let error = model.operationError { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) }
            }.padding(8)
        }
    }
    private var saveStatus: String? { model.editState?.saving == true ? "Saving…" : nil }
    private var records: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                TextField("Search all source fields", text: $model.query).textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("catalog-search")
                if sizeClass == .compact {
                    HStack {
                        Menu("Search & Sort", systemImage: "arrow.up.arrow.down.circle") { queryOptions }
                            .fixedSize()
                        Spacer()
                        Text(model.sortColumn ?? "Record identity").lineLimit(1).foregroundStyle(.secondary)
                    }
                }
                if let view = model.smartView { smartViewLine(view) }
            }.font(.callout).padding(8)
            Divider()
            recordTable
            #if os(iOS)
                .environment(\.editMode, $editMode)
            #endif
                .overlay {
                // A table's first read into memory: a determinate bar with its stage; a table in memory sends no progress.
                if model.isSearching, let load = model.tableLoad {
                    ProgressView(value: load.fraction) { Text(load.text) }.frame(width: 260).padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                } else if model.isSearching, model.searchIsSlow || model.page == nil { ProgressView("Searching…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8)) }
                else if model.page?.shown == 0 {
                    ContentUnavailableView(model.tableCount == 0 ? "Empty Category" : "No Matching Records", systemImage: "tablecells", description: Text(model.tableCount == 0 ? "This source table contains no records." : "Change the search text or matching mode."))
                }
            }
            Divider()
            HStack {
                Text(pageDescription).foregroundStyle(.secondary)
                Spacer()
                #if os(iOS)
                if sizeClass != .compact { Button(editMode.isEditing ? "Done" : "Select") { editMode = editMode.isEditing ? .inactive : .active } }
                #endif
            }.font(.caption).padding(8)
        }
    }
    /// Key (titled by its mapped name), every other database column in table order (part number and Suppliers first) (`tableColumns`: mapped parameter names, else column names), then the
    /// library links. Cells come from the loaded page; a truncated value is whole in its help and accessibility label.
    /// The Mac draws it with `CatalogGrid` (plan B); the iPad keeps the SwiftUI `Table`.
    #if os(macOS)
    private var recordTable: some View { CatalogRecordsGrid(model: model) }
    #else
    private var recordTable: some View {
        let _ = Perf.event("catalog.table")
        let columns = model.tableColumns
        let display = model.displayTable(for: columns)
        let broken = model.brokenLinkRecords
        // The server has sorted the page: a header click only sets the model's sort, which shows in the compact Sort menu too.
        let sort = Binding<[CatalogHeaderSort]> {
            [CatalogHeaderSort(column: model.sortColumn, order: model.descending ? .reverse : .forward)]
        } set: { if let first = $0.first { model.setHeaderSort(column: first.column, reversed: first.order == .reverse) } }
        let table = Table(rows, selection: $model.selectedKeys, sortOrder: sort) {
            TableColumn(model.keyTitle, sortUsing: CatalogHeaderSort(column: model.sortName(of: nil))) { row in
                HStack(spacing: 4) {
                    if broken.contains(row.id) {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                            .help(model.brokenLinkHelp(for: row.inspection))
                            .accessibilityLabel("Broken link").accessibilityIdentifier("catalog-broken-link")
                    }
                    Text(CatalogViewModel.recordKey(row.inspection)).font(.body.monospaced()).lineLimit(1)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.width(min: 100, ideal: 150)
            TableColumnForEach(columns) { column in
                TableColumn(column.title, sortUsing: CatalogHeaderSort(column: model.sortName(of: column))) { row in
                    let text = CatalogViewModel.display(row.cell(column.id))
                    Group {
                        if column.isLifecycle {
                            Text(text).font(.caption).padding(.horizontal, 6).padding(.vertical, 2)
                                .background(.quaternary, in: Capsule()).lineLimit(1).help(text)
                        } else {
                            // Computed once per table snapshot (`displayTable`), not per redraw.
                            let cell = display?.cell(row.id, column.id) ?? column.displayCell(row.cell)
                            if column.merge != nil {
                                CatalogFoldedLine(title: column.title, cell: cell)
                            } else {
                                CatalogCellContent(content: cell.content)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.width(min: column.merge == .supplier ? 120 : column.merge == .link ? 100 : 80,
                        ideal: column.merge == .supplier ? 220 : column.merge == .link ? 180 : 130)
            }
            // ponytail: an unmapped column still shows a sortable header (the identity order, as an unmapped Key); the Mac grid has none.
            TableColumn("Symbol", sortUsing: CatalogHeaderSort(column: model.sortName(ofReference: .symbol))) { row in referenceCell(row, .symbol) }
                .width(min: 110, ideal: 170)
            TableColumn("Footprint", sortUsing: CatalogHeaderSort(column: model.sortName(ofReference: .footprint))) { row in referenceCell(row, .footprint) }
                .width(min: 110, ideal: 170)
        }
        .accessibilityIdentifier("catalog-table")
        // Plain Delete only while the table has focus (a menu key would be swallowed in text fields); same enablement as catalog.delete.
        .onKeyPress(.delete) {
            guard model.canEdit, model.selected != nil, !model.recordCommandsBlocked else { return .ignored }
            model.confirmingDelete = true
            return .handled
        }
        // Up / Down move the selection ourselves: the native Table's arrow navigation did not reach the model's selection.
        .onKeyPress(keys: [.upArrow, .downArrow]) { press in
            guard press.modifiers.isEmpty, !rows.isEmpty else { return .ignored }
            model.moveSelection(by: press.key == .downArrow ? 1 : -1)
            return .handled
        }
        // Return opens the component page (Q3); several selected rows are one open. iPad taps keep selecting rows.
        .onKeyPress(.return) {
            guard !model.selectedKeys.isEmpty, !model.recordCommandsBlocked else { return .ignored }
            model.openComponents()
            return .handled
        }
        .contextMenu(forSelectionType: CatalogRecordKey.self) { keys in recordMenu(keys) }
        // An iPad table squeezes its columns instead of scrolling sideways: below the columns' minimum widths it keeps them in a
        // horizontal scroll view (as the stack-up table). Compact width shows the Key column only.
        return GeometryReader { g in
            let minimum = 368 + 104 * CGFloat(columns.count)
            if sizeClass != .compact, g.size.width < minimum {
                ScrollView(.horizontal) { table.frame(width: minimum, height: g.size.height) }
            } else { table }
        }
    }
    private func referenceCell(_ row: CatalogTableRow, _ kind: CatalogLibraryReference.Kind) -> some View {
        let help = model.referenceHelp(for: row.inspection, kind: kind)
        return VStack(alignment: .leading, spacing: 2) {
            ForEach(model.referenceTags(for: row.inspection, kind: kind)) { CatalogReferenceTagLabel(tag: $0) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        // The raw library path/ref values folded into this column, link status and fallback path (iPad: All Fields).
        .help(help).accessibilityHint(help)
    }
    #endif
    /// The navigator's smart view filtering the table: what it keeps and how to clear it.
    private func smartViewLine(_ view: CatalogSmartView) -> some View {
        let detail: String = model.smartRows(view).map { "\($0.count) of \(model.page?.shown ?? 0) on the loaded page" } ?? "Lifecycle not bound"
        return HStack {
            Label("\(view.rawValue): \(detail)", systemImage: "line.3.horizontal.decrease.circle.fill")
            Spacer()
            Button("Show All Records") { model.smartView = nil }
        }.foregroundStyle(.secondary).accessibilityIdentifier("catalog-smart-view")
    }
    /// Compact width only (no column headers to sort by); the regular layout sorts by header click.
    @ViewBuilder private var queryOptions: some View {
        Picker("Sort", selection: $model.sortColumn) {
            Text("Record identity").tag(String?.none)
            ForEach(model.table?.columns ?? [], id: \.name) { Text($0.name).tag(Optional($0.name)) }
        }
        Toggle("Descending", isOn: $model.descending).disabled(model.sortColumn == nil).fixedSize()
    }
    private var rows: [CatalogTableRow] { model.tableRows }
    private var pageDescription: String {
        guard model.table != nil else { return "No table selected: pick one in the sidebar or on Home" }
        guard let page = model.page else { return "Loading records…" }
        return "\(page.total.formatted()) \(page.total == 1 ? "match" : "matches")"
    }
    private var preview: some View {
        VStack(spacing: 0) {
            HStack {
                Label(model.preview.entry?.name ?? "Preview", icon: model.preview.entry?.kind == .symbol ? "sw.library-symbol" : "sw.library-footprint")
                Text("Selected non-NULL parameters · NULL uses library defaults · original geometry").foregroundStyle(.secondary)
                Spacer()
                if let entry = model.preview.entry {
                    // An IntLib's embedded item opens its embedded library; Save there recompiles the IntLib (intlib-impl U4).
                    Button("Edit Original Library",systemImage:"pencil") { editOriginalLibrary(entry) }.accessibilityIdentifier("catalog-edit-library")
                }
                Button("Records", systemImage: "tablecells") { model.showingPreview = false }
                CatalogPreviewTools(viewer: model.preview)
            }.font(.caption).padding(8)
            // The header has Edit Original Library.
            LibraryItemPreview(model.preview, edits: false)
        }
    }
}

/// A header's sort: the database column (nil: record identity order). The server has sorted, so `compare` does nothing.
private struct CatalogHeaderSort: SortComparator {
    var column: String?
    var order: SortOrder = .forward
    func compare(_ lhs: CatalogTableRow, _ rhs: CatalogTableRow) -> ComparisonResult { .orderedSame }
}

/// A context-menu command of a catalog table (the iPad `Table`'s context menu and the Mac grid's NSMenu).
struct CatalogMenuItem {
    let title: String, image: String, id: String
    var enabled = true, destructive = false
    let action: () -> Void
}

extension CatalogViewModel {
    /// The records' context menu (Q11): Edit (one record or several, t21 E), Add, Duplicate, Delete and Sync with Suppliers on `keys`, enabled as in the toolbar.
    func recordMenu(_ keys: Set<CatalogRecordKey>) -> [CatalogMenuItem] {
        let blocked = keys.isEmpty || recordCommandsBlocked, editable = !blocked && canEdit
        let open = CatalogMenuItem(title: "Edit", image: "pencil", id: "catalog-open", enabled: !blocked) { self.openComponents(keys) }
        if isIntegrated { return [open] }  // an IntLib is read-only: no record actions
        return [
            open,
            // catalog.add's route: the Add Component sheet on its last used source.
            .init(title: "Add…", image: "plus", id: "catalog-add", enabled: !recordCommandsBlocked && canEdit) { self.beginDraft(adding: true, source: AddComponent.lastSource) },
            .init(title: "Duplicate", image: "doc.on.doc", id: "catalog-duplicate", enabled: editable && keys.count == 1) { self.selectedKeys = keys; self.beginDraft(duplicate: true) },
            .init(title: "Delete", image: "trash", id: "catalog-delete", enabled: editable && keys.count == 1, destructive: true) { self.selectedKeys = keys; self.confirmingDelete = true },
            .init(title: "Sync with Suppliers", image: "arrow.triangle.2.circlepath", id: "catalog-sync", enabled: editable && page != nil) {
                self.selectedKeys = keys; Task { await self.beginSupplierSync() }
            },
        ]
    }
}

#if os(macOS)
/// The Mac records table (plan B): `CatalogGrid` fed from the display table. Its body reads only the rows, the columns, the selection,
/// the sort and the link check, so a keystroke that leaves the rows as they were does not reach the grid; cells and commands read the
/// model when AppKit asks for them.
private struct CatalogRecordsGrid: View {
    @Bindable var model: CatalogViewModel
    var body: some View {
        let _ = Perf.event("catalog.table")
        let columns = model.tableColumns, rows = model.tableRows, display = model.displayTable(for: columns)
        let broken = model.brokenLinkRecords, model = model
        let byID = Dictionary(columns.map { (String($0.id), $0) }) { first, _ in first }
        let gridColumns = [CatalogGrid<CatalogRecordKey>.Column(id: "key", title: model.keyTitle, minWidth: 100, idealWidth: 150, sort: .some(model.sortName(of: nil)), links: true)]
            + columns.map { column in
                .init(id: String(column.id), title: column.title, minWidth: column.merge == .supplier ? 120 : column.merge == .link ? 100 : 80,
                      idealWidth: column.merge == .supplier ? 220 : column.merge == .link ? 180 : 130, sort: .some(model.sortName(of: column)))
            }
            // ponytail: a Library Ref column also shown as a plain column shares the sort name: the first match shows the indicator.
            // An unmapped column has no sort (nil): its header does not sort.
            + [("symbol", "Symbol", CatalogLibraryReference.Kind.symbol), ("footprint", "Footprint", .footprint)].map { id, title, kind in
                CatalogGrid<CatalogRecordKey>.Column(id: id, title: title, minWidth: 110, idealWidth: 170, sort: model.sortName(ofReference: kind).map { String?.some($0) }, links: true)
            }
        CatalogGrid(rows: rows.map(\.id), columns: gridColumns, content: display.map(ObjectIdentifier.init), links: model.linkRevision,
                    selection: $model.selectedKeys, sortColumn: model.sortColumn, descending: model.descending, accessibilityID: "catalog-table") { index, column in
            let row = rows[index]
            switch column.id {
            case "key":
                let key = CatalogViewModel.recordKey(row.inspection)
                return CatalogGridCell(text: key, help: key, style: .monospaced, mark: broken.contains(row.id) ? model.brokenLinkHelp(for: row.inspection) : nil)
            case "symbol", "footprint":
                // The raw library path/ref values folded into this column, link status and fallback path (iPad: All Fields).
                let kind: CatalogLibraryReference.Kind = column.id == "symbol" ? .symbol : .footprint
                let tags = model.referenceTags(for: row.inspection, kind: kind)
                return CatalogGridCell(attributed: Self.tags(tags), help: model.referenceHelp(for: row.inspection, kind: kind), accessibilityLabel: tags.map(\.accessibilityLabel).joined(separator: ", "))
            default:
                guard let source = byID[column.id] else { return CatalogGridCell(text: "", help: "") }
                if source.isLifecycle {
                    let text = CatalogViewModel.display(row.cell(source.id))
                    return CatalogGridCell(text: text, help: text, style: .capsule)
                }
                // Computed once per table snapshot (`displayTable`), not per redraw. Suppliers / Documents are icons here (Place Part keeps
                // the folded text; a `min ~ max` range column stays text).
                let icons = source.merge == .supplier || source.merge == .link
                return CatalogGridCell(display?.cell(row.id, source.id) ?? source.displayCell(row.cell), folded: source.merge != nil, title: source.title,
                                       openDocument: icons ? { link in model.openDocument(link) { _ = NSWorkspace.shared.open($0) } } : nil)
            }
        } setSort: { model.setHeaderSort(column: $0, reversed: $1) } menu: { model.recordMenu($0) } open: { keys in
            // Double-click and Return open the component page (Q3); several selected rows are one open.
            if !keys.isEmpty, !model.recordCommandsBlocked { model.openComponents(keys) }
        } delete: {
            // Same enablement as catalog.delete.
            if model.canEdit, model.selected != nil, !model.recordCommandsBlocked { model.confirmingDelete = true }
        }
        // B1830: Back selects the opened record(s); the table scrolls to the first one (a click on a row is already in view).
        .scrolled(to: model.returnedKey.flatMap { key in rows.first { $0.id == key }?.id })
    }
    /// The Symbol / Footprint tags on one line: each item's icon and name, a failed link's status in red (`CatalogReferenceTagLabel`).
    private static func tags(_ tags: [CatalogReferenceTag]) -> NSAttributedString {
        let line = NSMutableAttributedString(), font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        for tag in tags {
            if line.length > 0 { line.append(NSAttributedString(string: "   ", attributes: [.font: font])) }
            if let image = CatalogGridCell.image(tag.kind == .symbol ? "sw.library-symbol" : "sw.library-footprint") {
                let icon = NSTextAttachment(); icon.image = image; icon.bounds = CGRect(x: 0, y: -3, width: 14, height: 14)
                line.append(NSAttributedString(attachment: icon)); line.append(NSAttributedString(string: " ", attributes: [.font: font]))
            }
            line.append(NSAttributedString(string: tag.name, attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
            if tag.isIssue {
                line.append(NSAttributedString(string: " " + (tag.status?.rawValue ?? ""), attributes: [.font: NSFont.boldSystemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.systemRed]))
            }
        }
        return line
    }
}
#endif

/// Add Lifecycle Columns on a live DbLib (plan D2): the SQL Server statement the owner runs; Swiftium never writes to the server.
struct CatalogLifecycleSQLSheet: View {
    let model: CatalogViewModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        // The statement captured when the sheet opened: it stays what was shown even if the table changes behind the sheet.
        let sql = model.lifecycleStatement?.sql ?? ""
        ModalShell(icon: "sw.sql-database", subtitle: model.lifecycleStatement?.columns.joined(separator: ", ") ?? "") {
            Text("Add Lifecycle Columns")
        } trailing: {
            EmptyView()
        } content: {
            VStack(alignment: .leading, spacing: 12) {
                Text("Swiftium never writes to the SQL Server. Run this statement on the server yourself, then reconnect the library in Libraries to read the new columns. It lists the columns this DbLib does not map; skip any the table already has.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    Text(sql).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }
                .background(Inspector.field, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityIdentifier("lifecycle-sql-text")
            }.padding(20)
        } footer: {
            Spacer(minLength: 8)
            Button("Copy") {
                #if os(macOS)
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(sql, forType: .string)
                #else
                UIPasteboard.general.string = sql
                #endif
            }.buttonStyle(ModalButtonStyle(prominent: false)).disabled(sql.isEmpty).accessibilityIdentifier("lifecycle-sql-copy")
            Button("Done") { dismiss() }.buttonStyle(ModalButtonStyle(prominent: true))
                .keyboardShortcut(.defaultAction).accessibilityIdentifier("lifecycle-sql-done")
        }
        .modalSizing(ModalLayout(minSize: CGSize(width: 360, height: 300), maxWidth: 640))
        .accessibilityIdentifier("lifecycle-sql")
    }
}

/// An item name with its red status tag when the link failed (the record table and the record card).
struct CatalogReferenceTagLabel: View {
    let tag: CatalogReferenceTag
    var body: some View {
        HStack(spacing: 4) {
            Label(tag.name, icon: tag.kind == .symbol ? "sw.library-symbol" : "sw.library-footprint").lineLimit(1)
            if tag.isIssue {
                Text(tag.status?.rawValue ?? "").font(.caption2).foregroundStyle(.white)
                    .padding(.horizontal, 4).background(.red, in: Capsule())
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tag.accessibilityLabel)
    }
}

struct CatalogPreviewTools: View {
    let viewer: CatalogPreviewViewer
    var body: some View {
        HStack(spacing: 8) {
            Button("Zoom Out", systemImage: "minus.magnifyingglass") { viewer.controls.zoom /= 1.5 }
            Button("Fit", systemImage: "arrow.up.left.and.down.right.magnifyingglass") {
                viewer.controls.fitAll = true; viewer.controls.fit += 1; viewer.controls.zoom = 1
            }
            Button("Zoom In", systemImage: "plus.magnifyingglass") { viewer.controls.zoom *= 1.5 }
        }.labelStyle(.iconOnly).buttonStyle(.borderless).disabled(viewer.scene == nil)
    }
}

/// The catalog tab's bottom bar on the shared `SelectionBar` (like `OutputsSelectionBar`): the selected record (Records), the shown record and its
/// supplier state (component page 6a; an IntLib's records and page too); the cluster is `EditorCommand.cluster` for the page.
/// The several-components page (6b) shows its batch info; nothing on the DbLib Home page.
struct CatalogSelectionBar: View {
    let model: CatalogViewModel
    var context: CommandContext?
    var body: some View {
        if let info = info() {
            SelectionBar(info: info.value, actions: EditorCommand.cluster(context), context: context)
        }
    }

    /// `value` nil is "No Selection" (Records, nothing selected); the whole result nil: no bar.
    private func info() -> Box? {
        switch model.visiblePage {
        case .home: return nil
        case .component:
            if let batch = model.componentBatch { return Box(batchInfo(batch)) }
            guard let detail = model.component, let identity = detail.identity else { return nil }
            return Box(component(detail, identity))
        case .records:
            if model.selectedKeys.count > 1 { return Box(ObjectInfo(kind: "Component records", title: "\(model.selectedKeys.count) records selected")) }
            return Box(model.selected.map(record))
        }
    }
    private struct Box { let value: ObjectInfo?; init(_ value: ObjectInfo?) { self.value = value } }

    private func record(_ row: CatalogInspection) -> ObjectInfo {
        let identity = ComponentDetail.identity(row), bindings = CatalogRoles.bindings(row.mapped)
        func text(_ role: CatalogRole) -> String? { bindings.first { $0.role == role }?.value(in: row).flatMap { $0 == .null || $0 == .text("") ? nil : $0.display } }
        var properties: [ObjectInfo.Field] = [("Description", identity.description), ("Manufacturer", identity.manufacturer), ("Lifecycle", text(.lifecycle))]
            .compactMap { name, value in value.map { .init(name, $0) } }
        properties += model.referenceTags(for: row).map { tag in
            .init(tag.kind == .symbol ? "Symbol" : "Footprint \(tag.id)", tag.name + (tag.isIssue ? " · " + (tag.status.map(CatalogViewModel.status) ?? "") : ""))
        }
        let links = text(.datasheet).flatMap { $0.contains("://") || $0.lowercased().hasPrefix("www.") ? $0 : nil }.map { [ObjectInfo.Link(name: "Datasheet", target: $0, isPDF: $0.lowercased().hasSuffix(".pdf"))] } ?? []
        return ObjectInfo(kind: "Component record", title: identity.key, subtitle: identity.mpn, notes: model.problems, properties: properties, links: links)
    }

    /// 6b: the records, the selection, the sync's notes and what Update will write.
    private func batchInfo(_ batch: ComponentBatch) -> ObjectInfo {
        let totals = batch.footer, sync = batch.sync
        let notes = [sync?.summary, sync?.notice, sync?.message, batch.operationError].compactMap { $0 }.filter { !$0.isEmpty }
        return ObjectInfo(kind: "Component records", title: "\(batch.keys.count) records · \(model.table?.name ?? "")",
                          subtitle: batch.selection.isEmpty ? nil : "\(batch.selection.count) selected", notes: notes,
                          properties: [.init("To update", "\(totals.values) value\(totals.values == 1 ? "" : "s") in \(totals.records) record\(totals.records == 1 ? "" : "s")"),
                                       .init("Kept", "\(totals.kept) value\(totals.kept == 1 ? "" : "s")")])
    }

    private func component(_ detail: ComponentDetail, _ identity: ComponentDetail.Identity) -> ObjectInfo {
        let counts = detail.footer
        let notes = [detail.isFetching ? "Asking suppliers…" : nil, detail.end == .rateLimited ? "A supplier limited the requests; what arrived is shown." : nil,
                     detail.isSuggesting ? "Suggesting mapping…" : nil].compactMap { $0 }
        var properties: [ObjectInfo.Field] = [.init("To apply", counts.values > 0 ? "\(counts.values) value\(counts.values == 1 ? "" : "s")" : "none")]
        if counts.suggestions > 0 { properties.append(.init("To review", "\(counts.suggestions) suggested value\(counts.suggestions == 1 ? "" : "s")")) }
        properties.append(.init("Suppliers", "\(detail.answered) of \(detail.suppliers.count) answered"))
        if detail.isMulti { return ObjectInfo(kind: "Component records", title: identity.key, subtitle: model.table?.name, notes: [], properties: []) }
        return ObjectInfo(kind: "Component record", title: identity.key, subtitle: [model.table?.name, identity.mpn].compactMap { $0 }.joined(separator: " · "), notes: notes, properties: properties)
    }
}
