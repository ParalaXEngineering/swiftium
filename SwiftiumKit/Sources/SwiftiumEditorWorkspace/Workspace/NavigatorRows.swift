import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumModel
import SwiftiumSession

/// One sidebar row, derived from the model by `BoardViewModel.navigatorRows(_:)`. The view draws every row with one template on
/// one line (no multi-line style exists), so a row can never spill over its neighbours (1b88c33c). The List tag is `selection`;
/// a row whose tag another row already carries has `opens` instead (a click sets it). Actions and menus go by `id`; net rows
/// carry their `probe`. Expensive sources are read only for open groups (R1): the view's `.task` hooks start the loads a row
/// names in `load` (`CatalogViewModel.navigatorGroup`, `requestUses`), never the builder.
public struct NavigatorRow: Identifiable, Hashable, Sendable {
    public enum Style: Hashable, Sendable { case row, group, heading, notice, progress, more, divider }
    public enum Tone: Hashable, Sendable { case normal, secondary, positive, warning, error, accent }
    /// A trailing status mark: reference status, library item issue, missing sheet, highlighted net.
    public struct Badge: Hashable, Sendable {
        public var symbol: String, tone: Tone, label: String, help: String
    }
    /// Which `NavigatorState` set the row's chevron toggles.
    public enum Disclosure: Hashable, Sendable {
        /// Open unless its key is in `collapsed` (projects, groups, documents, catalogs).
        case expanded(String)
        /// Open while its key is in `collapsed` (closed by default: a DbLib table's records).
        case collapsedByDefault(String)
        /// `openChannels`: a channel sheet's copies, closed by default.
        case channels(String)
        /// `expandedMemberships`: saved net classes and pairs, closed by default.
        case membership(String)
    }
    public enum ID: Hashable, Sendable {
        case project(URL), divider(URL), access(URL), freeDocument(URL)
        /// A group header by its expansion key.
        case group(String)
        /// A document's own row: catalog, template, PCB design view, Variant Manager, sheet copy.
        case document(DocumentTab)
        /// A project's reference row (`ProjectReference.rowID`).
        case reference(URL, String)
        /// A sheet tree node (`SchematicSheetNode.id`).
        case sheet(URL, String)
        /// A child row of a document: table, record, smart view, library item or part, template page.
        case child(BoardViewModel.NavigatorSelection)
        /// A record of `catalog` using the shown item of `library` (one SchLib open twice, as a project's and a free document, lists both).
        case usedBy(library: DocumentTab, catalog: DocumentTab, CatalogReferenceUse.Record)
        /// The library tab whose shown item's "used by" scan failed.
        case retryUses(DocumentTab)
        /// A net row by its project and navigator key (`ShellPresentation.netNavigatorKey` including the entry).
        case net(URL, String)
        /// A variant row (nil: Base design).
        case variant(URL, String?)
        case notice(String), more(String)
    }
    /// What a net row does when clicked (and its Probe Net menu).
    public enum Probe: Hashable, Sendable {
        case net(String, in: URL), group(String, in: URL), nets([String], named: String, in: URL), highlight([String], onPCB: DocumentTab)
    }
    /// The load the view starts for the row (R1: the builder only reads): a DbLib's listing or a table's records through
    /// `CatalogViewModel.navigatorGroup` while the row's group is open; `requestUsers` on these open catalogs from the scanning
    /// row's `.task` or the Retry row's click.
    public enum Load: Hashable, Sendable {
        case catalog(DocumentTab), table(DocumentTab, CatalogTable), uses([DocumentTab], item: String, kind: CatalogLibraryReference.Kind, file: String)
    }
    public let id: ID
    public var style = Style.row
    /// Tree depth: project 0, groups 1, documents 2, their children 3+ (editor-ux Q2).
    public var depth = 0
    public var title = ""
    /// An SF Symbol or an `sw.` icon.
    public var icon: String?
    /// Trailing text: a count or a variant's Not Fitted summary.
    public var detail: String?
    /// Tooltip: the full text of a truncated notice, a reference's issue, a probe's description.
    public var help: String?
    public var badge: Badge?
    /// A net colour override's swatch.
    public var swatch: SceneColor?
    public var tone = Tone.normal
    public var bold = false
    public var monospaced = false
    public var enabled = true
    /// A variant row's check (nil: no check slot).
    public var checked: Bool?
    public var selection: BoardViewModel.NavigatorSelection?
    public var opens: BoardViewModel.NavigatorSelection?
    public var disclosure: Disclosure?
    public var load: Load?
    public var probe: Probe?
    public var accessibilityID: String?
}

/// The three sidebar sections, always present (a header shows only when its rows are non-empty), from one builder: every id is
/// unique across the sections and every `NavigatorSelection` tags at most one row.
public struct NavigatorRows: Hashable, Sendable {
    public var libraries: [NavigatorRow] = [], templates: [NavigatorRow] = [], projects: [NavigatorRow] = []
    public init() {}
    public var all: [NavigatorRow] { libraries + templates + projects }

    /// The row that carries `selection`'s tag, else its document's row.
    public func row(for selection: BoardViewModel.NavigatorSelection) -> NavigatorRow? {
        all.first { $0.selection == selection } ?? selection.tab.flatMap { tab in all.first { $0.selection == .document(tab) } }
    }

    /// The List's selection for the model's: `selection` when a row carries its tag, else its document row (a hidden child row:
    /// folded parent, filtered out by the search, beyond the cap), so a highlight remains.
    public func selected(_ selection: BoardViewModel.NavigatorSelection?) -> BoardViewModel.NavigatorSelection? {
        guard let selection else { return nil }
        if all.contains(where: { $0.selection == selection }) { return selection }
        return selection.tab.map { .document($0) } ?? selection
    }
}

extension ProjectReference {
    /// The navigator row's stable identity: the file's path (as a hierarchy root's id), never the positional `[DocumentN]` section.
    public var rowID: String { SchematicSheetNode.rootID(path: candidates.first ?? path) }
}

extension BoardViewModel {
    /// The sidebar's rows for `state`: Component Libraries (open catalogs), Project Templates and Projects (projects, then free
    /// documents; a hint when everything is empty), in the order the view showed them. Reads what the open groups show and
    /// nothing for a closed one.
    public func navigatorRows(_ state: NavigatorState) -> NavigatorRows {
        var builder = NavigatorBuilder(model: self, state: state), rows = NavigatorRows()
        builder.catalogs(); rows.libraries = builder.take()
        builder.templates(); rows.templates = builder.take()
        builder.projects(); rows.projects = builder.take()
        return rows
    }
}

/// The rows of one build. `add` is the only way in: the first row wins an id (a later duplicate is dropped: a file listed
/// twice, a bus named twice) and the first row wins a selection tag (a later row with the same tag gets `opens`: an open
/// catalog's reference rows, a sheet under several parents), so the List never shows two rows for one id or tag.
@MainActor private struct NavigatorBuilder {
    typealias Selection = BoardViewModel.NavigatorSelection
    typealias DocumentKind = ShellPresentation.DocumentKind
    /// Rows shown in a group before its Show All row.
    static let cap = 20
    let model: BoardViewModel, state: NavigatorState
    private var rows: [NavigatorRow] = []
    private var ids: Set<NavigatorRow.ID> = [], tags: Set<Selection> = []

    init(model: BoardViewModel, state: NavigatorState) { self.model = model; self.state = state }

    mutating func add(_ row: NavigatorRow) {
        guard ids.insert(row.id).inserted else { return }
        var row = row
        // One line per row: a compile failure, table error or net name can carry newlines (help keeps the full text).
        row.title = Self.flat(row.title); row.detail = row.detail.map(Self.flat)
        if let tag = row.selection, !tags.insert(tag).inserted { row.selection = nil; row.opens = tag }
        rows.append(row)
    }

    mutating func take() -> [NavigatorRow] { let taken = rows; rows = []; return taken }

    func isOpen(_ disclosure: NavigatorRow.Disclosure) -> Bool { state.isOpen(disclosure) }

    func contains(_ text: String) -> Bool { state.query.isEmpty || text.localizedCaseInsensitiveContains(state.query) }

    /// The sidebar search keeps a document row when its file name, or an item of its open library, matches.
    func matches(_ name: String, _ tab: DocumentTab?) -> Bool {
        contains(name) || tab.flatMap { model.libraryViewers[$0] }?.items(matching: state.query).isEmpty == false
    }

    func matches(_ document: BoardViewModel.OpenProject) -> Bool {
        matches(document.name, document.references.first.flatMap { DocumentTab(project: document.url, reference: $0) }) || model.navigatorNetsMatch(state.query, in: document)
    }

    mutating func hint(_ text: String, id: String, depth: Int) {
        add(.init(id: .notice(id), style: .notice, depth: depth, title: text, help: text, tone: .secondary))
    }

    /// The first `cap` rows, then a row that expands the group in place.
    mutating func capped<T>(_ items: [T], key: String, depth: Int, _ row: (inout NavigatorBuilder, T) -> Void) {
        let all = items.count <= Self.cap || state.showingAll.contains(key)
        for item in all ? items[...] : items.prefix(Self.cap) { row(&self, item) }
        if items.count > Self.cap {
            add(.init(id: .more(key), style: .more, depth: depth, title: all ? "Show Less" : "Show All (\(items.count))", icon: all ? "chevron.up" : "ellipsis", tone: .secondary))
        }
    }

    // MARK: Component Libraries

    mutating func catalogs() {
        for tab in model.tabs {
            guard let catalog = model.catalogs[tab] else { continue }
            let open = NavigatorRow.Disclosure.expanded("catalog." + tab.path)
            add(.init(id: .document(tab), title: catalog.name, icon: tab.kind.symbol, selection: .document(tab), disclosure: open, load: catalog.isDbLib ? .catalog(tab) : nil))
            guard isOpen(open) else { continue }
            guard let summary = catalog.tableListing else { continue }
            if catalog.isDbLib { add(.init(id: .notice("catalog.tables " + tab.path), style: .heading, depth: 1, title: "Tables")) }
            for (index, table) in summary.tables.enumerated() {
                let key = "catalog.table." + tab.path + "/" + table.schema + "." + table.name
                let records = catalog.isDbLib ? NavigatorRow.Disclosure.collapsedByDefault(key) : nil
                let count = summary.counts.indices.contains(index) ? String(summary.counts[index]) : "—"
                add(.init(id: .child(.catalogTable(tab, index)), depth: 1, title: table.name, detail: count, selection: .catalogTable(tab, index), disclosure: records,
                          load: records == nil ? nil : .table(tab, table), accessibilityID: "dblib-nav-table-\(table.name)"))
                if let records, isOpen(records) { tableRecords(tab, catalog, table, key: key) }
            }
            // The smart views (broken links show in the records list instead).
            // ponytail: "No 3D model" is omitted: no listing or preview field says whether a footprint has a 3D body.
            if catalog.isDbLib, catalog.hasLifecycle {
                add(.init(id: .notice("catalog.smart " + tab.path), style: .heading, depth: 1, title: "Smart Views · Loaded Page"))
                let view = CatalogSmartView.endOfLife
                add(.init(id: .child(.smartView(tab, view)), depth: 1, title: view.rawValue, icon: "clock.badge.exclamationmark", detail: catalog.smartRows(view).map { String($0.count) } ?? "—",
                          selection: .smartView(tab, view), accessibilityID: "dblib-smart-eol"))
            }
        }
    }

    /// An open table group: the table's first page of records (loaded on opening), each revealing its record.
    mutating func tableRecords(_ tab: DocumentTab, _ catalog: CatalogViewModel, _ table: CatalogTable, key: String) {
        switch catalog.tableRecords[table.schema + "." + table.name] {
        case .success(let page)?:
            capped(page.rows, key: key, depth: 2) { builder, row in
                // The key text `reveal` searches, as `CatalogReferenceUse.Record.key` (empty without a single non-NULL key).
                let keys = row.mapped.filter(\.isKey), text = keys.count == 1 && keys[0].value != .null ? keys[0].value.display : ""
                builder.add(.init(id: .child(.catalogRecord(tab, row.record.key, key: text)), depth: 2, title: text.isEmpty ? "(no key)" : text, monospaced: true,
                                  selection: .catalogRecord(tab, row.record.key, key: text), accessibilityID: "dblib-nav-record-\(text)"))
            }
            if page.total > page.shown { hint("\(page.shown) of \(page.total); the table row opens all in Records.", id: "catalog.more " + key, depth: 2) }
        case .failure(let error)?:
            let text = String(describing: error)
            add(.init(id: .notice("catalog.error " + key), style: .notice, depth: 2, title: text, help: text, tone: .warning))
        case nil: add(.init(id: .notice("catalog.loading " + key), style: .progress, depth: 2, title: "Loading records…"))
        }
    }

    // MARK: Project Templates

    /// The template pages in navigator order, under their group row (none: at the template's level).
    static let templateGroups: [(group: String, pages: [ProjectTemplateViewModel.Page])] = [
        ("", [.home]), ("Schematic", [.sheetTemplate, .sheets]), ("", [.library]), ("Board", [.boards, .stackups, .vias]), ("", [.rules, .outputs]),
    ]

    /// An open template's row and, expanded, its pages with counts. A page row opens the tab on that page.
    mutating func templates() {
        for tab in model.tabs {
            guard let template = model.templates[tab] else { continue }
            let open = NavigatorRow.Disclosure.expanded("template." + tab.path)
            add(.init(id: .document(tab), title: template.name, icon: tab.kind.symbol, selection: .document(tab), disclosure: open))
            guard isOpen(open) else { continue }
            for (group, pages) in Self.templateGroups {
                let key = "template.\(group)." + tab.path, shown = group.isEmpty ? nil : NavigatorRow.Disclosure.expanded(key)
                if let shown { add(.init(id: .group(key), style: .group, depth: 1, title: group, icon: "folder", disclosure: shown)) }
                guard shown.map(isOpen) ?? true else { continue }
                for page in pages {
                    add(.init(id: .child(.templatePage(tab, page)), depth: group.isEmpty ? 1 : 2, title: page.title, icon: page.icon, detail: page == .home ? nil : String(template.count(page)),
                              selection: .templatePage(tab, page), accessibilityID: "template-nav-\(page.rawValue)"))
                }
            }
        }
    }

    // MARK: Projects

    mutating func projects() {
        if model.projects.isEmpty && model.catalogs.isEmpty && model.templates.isEmpty {
            hint("Open a project to browse its documents.", id: "projects.hint", depth: 0)
            return
        }
        let open = model.projects.filter { !$0.isDocument }
        for project in open {
            // A thin line between projects.
            if project.id != open.first?.id { add(.init(id: .divider(project.url), style: .divider)) }
            projectTree(project)
        }
        let free = model.projects.filter { $0.isDocument && matches($0) }
        if !free.isEmpty { freeDocuments(free) }
    }

    mutating func projectTree(_ project: BoardViewModel.OpenProject) {
        let url = project.url, key = url.path
        let shown = project.references.filter { matches(Self.fileName($0), DocumentTab(project: url, reference: $0)) }
        let open = NavigatorRow.Disclosure.expanded(key)
        add(.init(id: .project(url), title: project.name, icon: "sw.project", bold: true, selection: .project(url), disclosure: open, accessibilityID: "project-row-" + key))
        guard isOpen(open) else { return }
        if model.accessNeeded[url] != nil {
            add(.init(id: .access(url), depth: 1, title: "Grant Folder Access…", icon: "lock",
                      help: model.accessIssue ?? "Documents can't be opened until you allow access to the project folder.", tone: .warning))
        }
        // Variants first (per PrjPcb; a LibPkg has none), then documents by kind.
        let variants = NavigatorRow.Disclosure.expanded(key + "Variants")
        if project.isBoardProject { add(.init(id: .group(key + "Variants"), style: .group, depth: 1, title: "Variants", icon: ShellPresentation.groupSymbol("Variants"), disclosure: variants)) }
        if project.isBoardProject, isOpen(variants) {
            let manager = DocumentTab(variantsOf: url)
            add(.init(id: .document(manager), depth: 2, title: "Variant Manager", icon: DocumentTab.Kind.variants.symbol, selection: .document(manager)))
            variant(project, name: nil, detail: nil)
            for name in project.variants {
                // Not Fitted per sheet copy, as compiled; nothing until the compiled project is published.
                let column = project.variantMatrix?.variants.first { $0.name == name }
                variant(project, name: name, detail: column.map { $0.parsed ? "\($0.notFitted) NF" : "issue" })
            }
        }
        for kind in DocumentKind.allCases {
            // ponytail: a file listed twice in one .PrjPcb shows one row; removing it reveals the other reference.
            var seen = Set<String>()
            let rows = shown.filter { DocumentKind($0.kind) == kind && seen.insert($0.rowID).inserted }
            guard !rows.isEmpty else { continue }
            let group = NavigatorRow.Disclosure.expanded(key + kind.rawValue)
            add(.init(id: .group(key + kind.rawValue), style: .group, depth: 1, title: kind.rawValue, icon: ShellPresentation.groupSymbol(kind.rawValue), detail: String(rows.count), disclosure: group))
            guard isOpen(group) else { continue }
            if kind == .schematics, state.query.isEmpty, let tree = project.sheetTree {
                // Sheet hierarchy, then references that did not resolve to a single file.
                sheetRows(tree, project: project, key: key + "sheet", depth: 2, parent: nil)
                for reference in rows where reference.status != .found { referenceRow(reference, kind: kind, project: project) }
            } else {
                capped(rows, key: key + kind.rawValue, depth: 2) { $0.referenceRow($1, kind: kind, project: project) }
            }
        }
        projectNets(project, depth: 1)
        if !project.session.problems.isEmpty {
            add(.init(id: .notice("problems " + key), style: .notice, depth: 1, title: "\(project.session.problems.count) project file issues", icon: "exclamationmark.triangle", tone: .warning))
        }
    }

    mutating func variant(_ project: BoardViewModel.OpenProject, name: String?, detail: String?) {
        let selected = project.selectedVariant == name
        add(.init(id: .variant(project.url, name), depth: 2, title: name ?? "Base design", detail: detail, bold: selected, checked: selected))
    }

    /// Altium's Free Documents: every file opened on its own, one row each (closing its tab removes it); no variants.
    mutating func freeDocuments(_ documents: [BoardViewModel.OpenProject]) {
        let open = NavigatorRow.Disclosure.expanded("free documents")
        add(.init(id: .group("free documents"), style: .group, title: "Free Documents", icon: "doc.on.doc", bold: true, disclosure: open))
        guard isOpen(open) else { return }
        for document in documents {
            let tab = document.references.first.flatMap { DocumentTab(project: document.url, reference: $0) }
            let library = tab.flatMap { model.libraryViewers[$0] }
            let items = tab.flatMap { $0.kind == .pcb ? NavigatorRow.Disclosure.expanded("free pcb " + $0.path) : library == nil ? nil : NavigatorRow.Disclosure.expanded("library." + $0.path) }
            add(.init(id: .freeDocument(document.url), depth: 1, title: document.name, icon: tab?.kind.symbol ?? "doc", selection: tab.map(Selection.document), disclosure: items))
            if let tab, let items, isOpen(items) { if let library { libraryItems(tab, library: library, depth: 2) } else { pcbDesignRows(tab, depth: 2) } }
            projectNets(document, depth: 2)
            if model.accessNeeded[document.url] != nil {
                add(.init(id: .access(document.url), depth: 1, title: "Allow Folder Access for Linked Images…", icon: "lock",
                          help: model.accessIssue ?? "Linked images need access to the document's folder.", tone: .warning))
            }
        }
    }

    /// A document row; PCB rows expand to their stack and Constraint Manager, library rows to their items.
    mutating func referenceRow(_ reference: ProjectReference, kind: DocumentKind, project: BoardViewModel.OpenProject) {
        let tab = DocumentTab(project: project.url, reference: reference), library = tab.flatMap { model.libraryViewers[$0] }
        let open: NavigatorRow.Disclosure? = tab.flatMap { $0.kind == .pcb ? .expanded(project.url.path + "pcb" + $0.path) : library != nil ? .expanded("library." + $0.path) : nil }
        add(.init(id: .reference(project.url, reference.rowID), depth: 2, title: Self.fileName(reference), icon: kind.symbol, badge: Self.status(reference),
                  selection: tab.map(Selection.document), disclosure: open))
        guard let tab, let open, isOpen(open) else { return }
        if let library { libraryItems(tab, library: library, depth: 3) } else { pcbDesignRows(tab, depth: 3) }
    }

    /// A PCB's design views: its Layer Stack and Constraint Manager.
    mutating func pcbDesignRows(_ pcb: DocumentTab, depth: Int) {
        for tab in [DocumentTab(stackupOf: pcb), DocumentTab(rulesOf: pcb)] {
            add(.init(id: .document(tab), depth: depth, title: tab.name, icon: tab.kind.symbol, selection: .document(tab)))
        }
    }

    /// An open library tab's rows under its navigator row (Altium's SCH/PCB Library panel): the items the sidebar search keeps,
    /// and under the shown symbol its parts and the open catalogs' records using it.
    mutating func libraryItems(_ tab: DocumentTab, library: LibraryViewer, depth: Int) {
        let locked = library.isLoading || library.reservedClose || library.isMutating
        let icon = library.isSchematic ? "sw.library-symbol" : "sw.library-footprint"
        for item in library.items(matching: state.query) {
            add(.init(id: .child(.libraryItem(tab, item.id)), depth: depth, title: item.value.name, icon: icon, help: item.value.description,
                      badge: item.value.issue.map { .init(symbol: "exclamationmark.triangle.fill", tone: .warning, label: $0, help: $0) }, enabled: !locked, selection: .libraryItem(tab, item.id)))
            guard library.selectedItem == item.id else { continue }
            if library.isSchematic, library.partCount > 1 {
                for part in 1...library.partCount {
                    add(.init(id: .child(.libraryPart(tab, item.id, part)), depth: depth + 1, title: LibraryViewer.partName(part), icon: "sw.symbol", selection: .libraryPart(tab, item.id, part)))
                }
            }
            usedBy(library, item: item.value.name, depth: depth + 1)
        }
    }

    /// Under a library's shown item: the open catalogs' records referencing it, each opening that record. Showing an item is
    /// what loads the open catalogs' uses (the view asks `requestUsers` once each); a failed scan shows a Retry row, no progress.
    mutating func usedBy(_ library: LibraryViewer, item: String, depth: Int) {
        let kind: CatalogLibraryReference.Kind = library.isSchematic ? .symbol : .footprint, what = kind == .symbol ? "symbol" : "footprint"
        // The notices are keyed by the library's tab (project and path), not its path: the same file open twice has two tabs.
        let file = URL(filePath: library.tab.path).lastPathComponent, path = library.tab.project.path + " " + library.tab.path
        let catalogs = model.tabs.compactMap { tab in model.catalogs[tab].map { (tab: tab, catalog: $0) } }
        let uses = catalogs.flatMap { tab, catalog in catalog.uses(of: item, kind: kind, file: file).map { (tab: tab, record: $0) } }
        let scanning = catalogs.filter { $0.catalog.session != nil && !$0.catalog.isClosed && !$0.catalog.usersLoaded(of: item, kind: kind, file: file) && !$0.catalog.usesFailed(of: item, kind: kind, file: file) }.map(\.tab)
        if !scanning.isEmpty {
            add(.init(id: .notice("used-by scanning " + path), style: .progress, depth: depth, title: "Finding components using this \(what)…", load: .uses(scanning, item: item, kind: kind, file: file)))
        }
        let failed = catalogs.filter { !$0.catalog.usersLoaded(of: item, kind: kind, file: file) && $0.catalog.usesFailed(of: item, kind: kind, file: file) }.map(\.tab)
        if !failed.isEmpty {
            let retry = "Could not find the components using this \(what). Retry"
            add(.init(id: .retryUses(library.tab), depth: depth, title: retry, help: retry, tone: .accent, load: .uses(failed, item: item, kind: kind, file: file), accessibilityID: "library-used-by-retry"))
        }
        guard !uses.isEmpty else { return }
        add(.init(id: .notice("used-by " + path), style: .heading, depth: depth, title: "Components using this \(what)", accessibilityID: "library-used-by"))
        if uses.count > 1 {
            let warning = "Shared by \(uses.count) components: edits change all of them"
            add(.init(id: .notice("used-by shared " + path), style: .notice, depth: depth, title: warning, icon: "exclamationmark.triangle.fill", help: warning, tone: .warning,
                      accessibilityID: "library-shared-warning"))
        }
        for use in uses {
            add(.init(id: .usedBy(library: library.tab, catalog: use.tab, use.record), depth: depth, title: use.record.key.isEmpty ? "(no key)" : use.record.key,
                      detail: use.record.mpn.flatMap { $0 == use.record.key ? nil : $0 }, monospaced: true))
        }
    }

    /// One level of the sheet tree, capped per level. A sheet placed several times (channels) is one row once compiled, with its
    /// copies in a drop-down (closed by default); each copy row opens that copy. A sheet under several parents is one row per
    /// parent, the first carrying the tag.
    mutating func sheetRows(_ nodes: [SchematicSheetNode], project: BoardViewModel.OpenProject, key: String, depth: Int, parent: String?) {
        capped(nodes, key: key, depth: depth) { builder, node in
            let reference = project.references.first { $0.candidates.first == node.path && node.path != nil }
            let tab = reference.flatMap { DocumentTab(project: project.url, reference: $0) }
            let copies = tab.map { builder.model.copyTabs(of: $0, placedBy: parent) } ?? []
            let open: NavigatorRow.Disclosure = copies.isEmpty ? .expanded(key + node.id) : .channels(key + node.id)
            var row = NavigatorRow(id: .sheet(project.url, node.id), depth: depth, title: node.name, icon: DocumentKind.schematics.symbol, selection: tab.map(Selection.document),
                                   disclosure: node.children.isEmpty && copies.isEmpty ? nil : open)
            if !copies.isEmpty { row.detail = String(copies.count); row.help = "\(copies.count) channel copies" }
            // The file is not a project document: a parent's sheet symbol still names it (the menu offers Add Existing to Project).
            row.badge = reference.map(Self.status) ?? .init(symbol: "questionmark.circle.fill", tone: .error, label: "Missing", help: "No project sheet named \(node.name)")
            builder.add(row)
            guard builder.isOpen(open) else { return }
            for copy in copies {
                builder.add(.init(id: .document(copy.tab), depth: depth + 1, title: "\(copy.tab.copy?.letter ?? "") · \(copy.symbol)", icon: "square.on.square", selection: .document(copy.tab)))
            }
            if !node.children.isEmpty { builder.sheetRows(node.children, project: project, key: key + node.id, depth: depth + 1, parent: node.name) }
        }
    }

    // MARK: Nets

    mutating func projectNets(_ project: BoardViewModel.OpenProject, depth: Int) {
        // A PcbDoc listed twice in one .PrjPcb is one board (its nets load once too).
        var seen = Set<DocumentTab>()
        let boards = project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.filter { $0.kind == .pcb && seen.insert($0).inserted }
        guard project.showsNets || !boards.isEmpty else { return }
        let key = ShellPresentation.netNavigatorKey(project: project.url), open = NavigatorRow.Disclosure.expanded(key)
        add(.init(id: .group(key), style: .group, depth: depth, title: "Nets", icon: ShellPresentation.groupSymbol("Nets"), disclosure: open, accessibilityID: "navigator-nets-" + project.url.path))
        guard isOpen(open) else { return }
        if project.showsNets { nets(project, depth: depth + 1) }
        for board in boards {
            guard boards.count > 1 else { boardNets(board, depth: depth + 1); continue }
            let boardKey = ShellPresentation.netNavigatorKey(project: project.url, board: board), boardOpen = NavigatorRow.Disclosure.expanded(boardKey)
            add(.init(id: .group(boardKey), style: .group, depth: depth + 1, title: board.file, icon: board.kind.symbol, disclosure: boardOpen))
            if isOpen(boardOpen) { boardNets(board, depth: depth + 2) }
        }
    }

    mutating func boardNets(_ board: DocumentTab, depth: Int) {
        let boardKey = ShellPresentation.netNavigatorKey(project: board.project, board: board)
        switch model.navigatorBoardNets[board] {
        case nil: add(.init(id: .notice("nets loading " + boardKey), style: .progress, depth: depth, title: "Reading PCB nets…"))
        case .failure(let error)?:
            add(.init(id: .notice("nets failed " + boardKey), style: .notice, depth: depth, title: "PCB nets unavailable", icon: "exclamationmark.triangle", help: String(describing: error)))
        case .success(let data)?:
            let project = model.projects.first { $0.url == board.project }
            savedNetGroups("Net Classes", symbol: "sw.net-class", rows: data.classes.netClasses.filter { !$0.builtIn }.map { ($0.name, $0.members) }, board: board, project: project, depth: depth)
            savedNetGroups("Differential Pairs", symbol: "sw.diff-pair", rows: data.classes.differentialPairs.map { ($0.name, [$0.positiveNet, $0.negativeNet]) }, board: board, project: project, depth: depth)
            // Standalone and PCB-only projects have no compiled schematic net list.
            guard project?.session.sheets.isEmpty == true else { return }
            let names = data.names.filter(contains)
            guard !names.isEmpty else { return }
            let key = ShellPresentation.netNavigatorKey(project: board.project, board: board, parts: ["Named nets"]), open = NavigatorRow.Disclosure.expanded(key)
            add(.init(id: .group(key), style: .group, depth: depth, title: "Named nets", icon: ShellPresentation.groupSymbol("Named nets"), detail: String(names.count), disclosure: open))
            guard isOpen(open) else { return }
            capped(Array(names.enumerated()), key: key, depth: depth + 1) { builder, item in
                let id = ShellPresentation.netNavigatorKey(project: board.project, board: board, parts: ["Named nets", String(item.offset)])
                builder.add(.init(id: .net(board.project, id), depth: depth + 1, title: item.element, probe: .highlight([item.element], onPCB: board)))
            }
        }
    }

    /// Saved classes or pairs of a board: each row probes its members (the Net Probe, or a PCB highlight where no schematic is
    /// compiled), its drop-down lists them.
    mutating func savedNetGroups(_ title: String, symbol: String, rows: [(name: String, members: [String])], board: DocumentTab, project: BoardViewModel.OpenProject?, depth: Int) {
        let shown = Array(rows.enumerated()).filter { contains($0.element.name) || $0.element.members.contains(where: contains) }
        guard !shown.isEmpty else { return }
        let key = ShellPresentation.netNavigatorKey(project: board.project, board: board, parts: [title]), open = NavigatorRow.Disclosure.membership(key)
        add(.init(id: .group(key), style: .group, depth: depth, title: title, icon: ShellPresentation.groupSymbol(title), detail: String(shown.count), disclosure: open,
                  accessibilityID: title == "Net Classes" ? "navigator-net-classes" : "navigator-differential-pairs"))
        guard isOpen(open) else { return }
        let compiled = project?.compiled
        capped(shown, key: key, depth: depth + 1) { builder, item in
            let (index, row) = (item.offset, item.element)
            let rowKey = ShellPresentation.netNavigatorKey(project: board.project, board: board, parts: [title, String(index), row.name]), rowOpen = NavigatorRow.Disclosure.membership(rowKey)
            let probes = compiled.map { c in row.members.contains { c.hasNet(named: $0) } } ?? false
            builder.add(.init(id: .net(board.project, rowKey), depth: depth + 1, title: row.name, icon: symbol, disclosure: rowOpen,
                              probe: probes ? .nets(row.members, named: row.name, in: board.project) : .highlight(row.members, onPCB: board)))
            guard builder.isOpen(rowOpen) else { return }
            let membersKey = ShellPresentation.netNavigatorKey(project: board.project, board: board, parts: [title, String(index), row.name, "members"])
            builder.capped(Array(row.members.enumerated()), key: membersKey, depth: depth + 2) { builder, member in
                let id = ShellPresentation.netNavigatorKey(project: board.project, board: board, parts: [title, String(index), row.name, "members", String(member.offset)])
                builder.add(.init(id: .net(board.project, id), depth: depth + 2, title: member.element,
                                  probe: compiled?.hasNet(named: member.element) == true ? .net(member.element, in: board.project) : .highlight([member.element], onPCB: board)))
            }
        }
    }

    mutating func nets(_ project: BoardViewModel.OpenProject, depth: Int) {
        let key = project.url.path
        if let failure = project.compileFailure {
            add(.init(id: .notice("compile failed " + key), style: .notice, depth: depth, title: "Compile failed: \(failure)", icon: "exclamationmark.triangle", help: failure, tone: .warning))
            if project.isStale { hint("Showing the last compiled nets (stale).", id: "stale " + key, depth: depth) }
        }
        if let nets = project.compiled?.netList {
            netGroup("Buses", symbol: "sw.bus", entries: nets.buses.map { .init(name: $0, key: $0) }, project: project, depth: depth, group: true)
            netGroup("Harnesses", symbol: "sw.harness", entries: nets.harnesses.map { .init(name: $0, key: $0) }, project: project, depth: depth, group: true)
            netGroup("Power ports", symbol: "sw.eda-power-port", entries: nets.power, project: project, depth: depth)
            netGroup("Named nets", symbol: "sw.net-label", entries: nets.named, project: project, depth: depth)
        } else if project.compileFailure == nil {
            hint("Loading schematic nets…", id: "nets loading " + key, depth: depth)
        }
    }

    /// A net group: a row (or its Probe Net menu) opens the Net Probe (`group`: a bus or harness row probes all its member
    /// nets). A group with no (matching) net has no row.
    mutating func netGroup(_ title: String, symbol: String, entries: [CompiledProject.NetList.Entry], project: BoardViewModel.OpenProject, depth: Int, group: Bool = false) {
        let shown = entries.filter { contains($0.name) }, key = ShellPresentation.netNavigatorKey(project: project.url, parts: [title])
        guard !shown.isEmpty else { return }
        let open = NavigatorRow.Disclosure.expanded(key)
        add(.init(id: .group(key), style: .group, depth: depth, title: title, icon: ShellPresentation.groupSymbol(title), detail: String(shown.count), disclosure: open))
        guard isOpen(open) else { return }
        capped(shown, key: key, depth: depth + 1) { builder, entry in
            var row = NavigatorRow(id: .net(project.url, ShellPresentation.netNavigatorKey(project: project.url, parts: [title, entry.name, entry.key])), depth: depth + 1, title: entry.name, icon: symbol,
                                   help: group ? "Probe \(entry.name): every member net, on every sheet and PCB layer" : "Probe \(entry.name): every sheet and PCB layer it is on",
                                   enabled: project.compiled != nil, probe: group ? .group(entry.key, in: project.url) : .net(entry.key, in: project.url))
            // The highlighted net's mark and a colour override's swatch (project view state).
            if !project.highlightedNets.isEmpty || !project.netColors.isEmpty, let net = project.compiled?.netName(entry.key) {
                if project.highlightedNets.contains(net) { row.badge = .init(symbol: "scope", tone: .positive, label: "Highlighted", help: "Highlighted") }
                row.swatch = project.netColors[net]
            }
            builder.add(row)
        }
    }

    // MARK: Helpers

    static func flat(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
    }

    static func fileName(_ reference: ProjectReference) -> String {
        reference.path.isEmpty ? reference.section : URL(filePath: reference.path.replacingOccurrences(of: "\\", with: "/")).lastPathComponent
    }

    static func status(_ reference: ProjectReference) -> NavigatorRow.Badge {
        let noPreview = reference.issue?.hasSuffix("unsupported for preview") == true
        let (symbol, tone, label): (String, NavigatorRow.Tone, String) = switch (reference.status, reference.issue) {
        case (.found, nil): ("checkmark.circle.fill", .positive, "Found")
        case (.found, _) where noPreview: ("eye.slash", .secondary, "No preview")
        case (.found, _): ("exclamationmark.circle.fill", .warning, "Issue")
        case (.missing, _): ("questionmark.circle.fill", .error, "Missing")
        case (.ambiguous, _): ("exclamationmark.triangle.fill", .warning, "Ambiguous")
        case (.unsupported, _): ("nosign", .secondary, "Unsupported")
        }
        return .init(symbol: symbol, tone: tone, label: label, help: reference.issue ?? label)
    }
}
