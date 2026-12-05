#if os(macOS)
import AppKit
import SwiftUI
import SwiftiumEditor
import SwiftiumEditorLibrary

/// What one grid cell draws, in plain AppKit (no hosting view): one line of text, a leading icon, a link (the text in the link colour,
/// a click opens it), a trailing secondary "+n", the key column's broken-link mark (its help) or a lifecycle capsule.
@MainActor struct CatalogGridCell {
    /// Also the reuse identifier: a cell view keeps its font and drawing for one style.
    enum Style: String { case plain, monospaced, capsule, attributed, icons }
    /// One entry of an `.icons` cell: its image, tooltip and click target (nil: no action; `document`: opened through `openDocument`).
    struct Icon: Equatable { var image: NSImage?; var help: String; var url: URL?; var document = false }
    var text: String
    var help: String
    var style = Style.plain
    var icon: NSImage?
    var url: URL?
    var more: String?
    var mark: String?
    /// Replaces `text` (the Symbol / Footprint tags with their icons and red statuses).
    var attributed: NSAttributedString?
    var accessibilityLabel: String?
    /// A capsule after the text in `color` on `fill` (Place Part's "Just added"), with its accessibility identifier.
    var badge: (text: String, id: String, color: NSColor, fill: NSColor)?
    /// The `.icons` style: one icon per folded entry, in order.
    var icons: [Icon] = []
    /// Opens a document icon's link (`CatalogViewModel.openDocument`: file links through the granted folders).
    var openDocument: ((String) -> Void)?

    /// A display-table cell (`CatalogDisplayCell`) as `CatalogCellContent` / `CatalogFoldedLine` draw it, on one line. A folded cell
    /// with `openDocument` (Records) is a row of icons: a supplier's logo, a document's kind, a text entry a generic icon without action.
    init(_ cell: CatalogDisplayCell, folded: Bool, title: String, openDocument: ((String) -> Void)? = nil) {
        if folded, let openDocument {
            text = cell.text; help = ""; style = .icons; self.openDocument = openDocument
            icons = cell.entries.map { entry in
                switch entry {
                case let .supplier(name, part):
                    Icon(image: Self.image(SupplierIcon.asset(for: name) ?? "sw.supplier"), help: name, url: SupplierIcon.productURL(supplier: name, part: part))
                case let .link(label, url), let .image(label, url):
                    Icon(image: Self.image(CatalogTableColumn.DocumentKind.of(label: label, url: url).systemImage), help: label, url: url, document: true)
                case let .text(shown): Icon(image: Self.image("text.alignleft"), help: shown)
                }
            }
            accessibilityLabel = title + ": " + cell.help.replacingOccurrences(of: "\n", with: ", ")
            return
        }
        let folds = cell.more > 0
        more = folds ? "+\(cell.more)" : nil
        switch cell.content {
        case let .text(shown): text = shown; help = folds ? cell.help : shown
        // ponytail: a picture shows as its link (one-line rows have no room for the 40 pt thumbnail); a thumbnail cell if the owner wants it back.
        case let .link(label, url), let .image(label, url):
            text = label; self.url = url; help = folds ? cell.help : url.absoluteString
            if folded { icon = Self.image(CatalogTableColumn.DocumentKind.of(label: label, url: url).systemImage) }
        case let .supplier(name, part):
            // A known logo stands for the name; an unknown supplier keeps its name beside the generic icon.
            let known = SupplierIcon.asset(for: name) != nil, full = part.isEmpty ? name : name + " " + part
            text = known ? (part.isEmpty ? name : part) : part.isEmpty ? name : name + " · " + part
            icon = Self.image(SupplierIcon.asset(for: name) ?? "sw.supplier")
            url = SupplierIcon.productURL(supplier: name, part: part)
            help = folds ? cell.help : url?.absoluteString ?? full
            accessibilityLabel = full
        }
        if folded { accessibilityLabel = title + ": " + cell.help.replacingOccurrences(of: "\n", with: ", ") }
    }
    init(text: String, help: String, style: Style = .plain, mark: String? = nil) { self.text = text; self.help = help; self.style = style; self.mark = mark }
    init(attributed: NSAttributedString, help: String, accessibilityLabel: String) {
        text = attributed.string; self.attributed = attributed; self.help = help; self.accessibilityLabel = accessibilityLabel; style = .attributed
    }
    /// The app's `sw.` template images, else a system symbol (`SwiftiumIcon`'s rule).
    /// Kept per name: a system symbol image is made anew on each call, and cells are refilled on every keystroke.
    @MainActor static func image(_ name: String) -> NSImage? {
        if let image = images[name] { return image }
        let image = name.hasPrefix("sw.") ? NSImage(named: name) : NSImage(systemSymbolName: name, accessibilityDescription: nil)
        images[name] = image
        return image
    }
    @MainActor private static var images: [String: NSImage?] = [:]
}

/// Plan B: the Mac catalog table over NSTableView. SwiftUI `Table` on macOS sizes every row automatically and evaluates every visible
/// cell again on each change; this grid has fixed one-line rows and reused AppKit cells. Rows are an id array, columns descriptors,
/// cells come from `cell` (Records and the Mac Place Part results). An update reloads by `CatalogGridReload`:
/// other rows, columns or `content` reload once, another `links` reloads the link columns of the visible rows, the rest nothing.
/// Selection is two-way (the grid's own programmatic changes are not written back) and the header sort goes through `setSort`.
struct CatalogGrid<ID: Hashable>: NSViewRepresentable {
    struct Column: Equatable {
        let id: String
        let title: String
        var minWidth: CGFloat = 80, idealWidth: CGFloat = 130
        /// The header's sort (an inner nil is the identity order); nil: the header does not sort.
        var sort: String??
        /// Its cells read the link check: reloaded alone when only `links` changes.
        var links = false
    }
    let rows: [ID]
    let columns: [Column]
    /// Changes when the cells of the same rows change (Records: the display table).
    let content: AnyHashable
    /// Changes when the link check's results change.
    let links: Int
    @Binding var selection: Set<ID>
    let sortColumn: String?
    let descending: Bool
    let accessibilityID: String
    let cell: (Int, Column) -> CatalogGridCell
    let setSort: (String?, Bool) -> Void
    /// nil: no context menu.
    let menu: ((Set<ID>) -> [CatalogMenuItem])?
    let open: (Set<ID>) -> Void
    let delete: () -> Void
    // Place Part (a tree of group lines and part rows) sets these; Records keeps the defaults.
    var multiple = true
    /// The rows the table may select (nil: all); a click on any row reaches `click`.
    var selectable: ((Int) -> Bool)?
    var click: ((Int) -> Void)?
    /// Replaces the Return / Delete keys: true when it handled the key.
    var keyDown: ((NSEvent) -> Bool)?
    /// A row's background over the table's own (group lines, the keyboard cursor); read on every update.
    var rowFill: ((Int) -> NSColor?)?
    /// A column's saved width, read when the columns are made; `resized` gets the widths a header drag changed.
    var width: ((String) -> CGFloat?)?
    var resized: (([String: CGFloat]) -> Void)?
    /// Scrolled into view when it changes.
    var visible: ID?
    /// Whether a header drag reorders the columns (Place Part: no).
    var reorderable = true
    /// The cells' text size (Place Part draws 12 pt).
    var fontSize: CGFloat = 13

    /// `visible` after the trailing closures.
    func scrolled(to id: ID?) -> Self { var copy = self; copy.visible = id; return copy }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let table = CatalogGridTableView(), coordinator = context.coordinator
        table.rowHeight = 24; table.usesAutomaticRowHeights = false; table.style = .inset
        table.allowsMultipleSelection = multiple; table.allowsColumnReordering = reorderable; table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource = coordinator; table.delegate = coordinator
        table.target = coordinator; table.doubleAction = #selector(Coordinator.doubleClick(_:))
        if click != nil { table.action = #selector(Coordinator.click(_:)) }
        table.onKey = { [weak coordinator] in coordinator?.key($0) ?? false }
        if menu != nil { let menu = NSMenu(); menu.autoenablesItems = false; menu.delegate = coordinator; table.menu = menu }
        if resized != nil {
            let header = CatalogGridHeaderView(frame: table.headerView?.frame ?? .zero)
            header.tracking = { [weak coordinator] in coordinator?.trackHeader() }
            table.headerView = header
        }
        table.setAccessibilityIdentifier(accessibilityID)
        let scroll = NSScrollView()
        scroll.documentView = table; scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true; scroll.autohidesScrollers = true
        coordinator.table = table
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) { context.coordinator.update(self) }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        private var grid: CatalogGrid
        weak var table: NSTableView?
        private var shown: (rows: [ID], columns: [Column], content: AnyHashable?, links: Int) = ([], [], nil, 0)
        private var shownVisible: ID?
        private var columnIndex: [String: Int] = [:]
        /// True while `update` changes the table: its delegate callbacks are not the user's.
        private var applying = false
        init(_ grid: CatalogGrid) { self.grid = grid }

        func update(_ grid: CatalogGrid) {
            self.grid = grid
            guard let table else { return }
            applying = true; defer { applying = false }
            let columnsChanged = grid.columns != shown.columns
            if columnsChanged {
                for column in table.tableColumns { table.removeTableColumn(column) }
                for column in grid.columns {
                    let item = NSTableColumn(identifier: .init(column.id))
                    item.title = column.title; item.minWidth = column.minWidth; item.width = grid.width?(column.id) ?? column.idealWidth
                    if column.sort != nil { item.sortDescriptorPrototype = NSSortDescriptor(key: column.id, ascending: true) }
                    table.addTableColumn(item)
                }
                columnIndex = Dictionary(grid.columns.enumerated().map { ($1.id, $0) }) { first, _ in first }
            }
            switch CatalogGridReload(old: shown.rows, new: grid.rows, content: columnsChanged || grid.content != shown.content, links: grid.links != shown.links) {
            case .all:
                Perf.event("catalog.grid.reload")
                // `reloadData` throws every cell view away and makes new ones (probe: 851 views, 1.5 s); the realized views are
                // refilled in place instead. New columns need their views: a real reload.
                if columnsChanged { table.reloadData() } else { table.noteNumberOfRowsChanged(); refill(table) }
            case .links:
                Perf.event("catalog.grid.links")
                refill(table, only: Set(grid.columns.filter(\.links).map(\.id)))
            case .none: break
            }
            shown = (grid.rows, grid.columns, grid.content, grid.links)
            if let fill = grid.rowFill { table.enumerateAvailableRowViews { view, row in (view as? CatalogGridRowView)?.fill = fill(row) } }
            let wanted = grid.selection.isEmpty ? IndexSet() : IndexSet(grid.rows.indices.filter { grid.selection.contains(grid.rows[$0]) })
            if table.selectedRowIndexes != wanted { table.selectRowIndexes(wanted, byExtendingSelection: false) }
            // B1830: the scroll is used up only once the row is there (a first update with no rows yet keeps it for the next).
            if grid.visible != shownVisible {
                if let id = grid.visible { if let row = grid.rows.firstIndex(of: id) { shownVisible = id; table.scrollRowToVisible(row) } else if !grid.rows.isEmpty { shownVisible = id } } else { shownVisible = nil }
            }
            let sorted = grid.columns.first { $0.sort == .some(grid.sortColumn) }
            let descriptors = sorted.map { [NSSortDescriptor(key: $0.id, ascending: !grid.descending)] } ?? []
            if table.sortDescriptors != descriptors { table.sortDescriptors = descriptors }
        }
        /// A header press: the widths before it, compared when the press ends (a column resize runs inside the header's mouse-down).
        func trackHeader() -> (() -> Void)? {
            let before = widths()
            return { [weak self] in
                guard let self else { return }
                let changed = self.widths().filter { before[$0.key] != $0.value }
                if !changed.isEmpty { self.grid.resized?(changed) }
            }
        }
        private func widths() -> [String: CGFloat] {
            Dictionary((table?.tableColumns ?? []).map { ($0.identifier.rawValue, $0.width) }) { first, _ in first }
        }
        /// Shows the current cells in every realized cell view (all columns, or `only` these ids); rows made later ask `viewFor`.
        // ponytail: refills every realized column (42-55 ms per changing keystroke on 851 cells, DF-1662); one view drawing a row if it matters.
        private func refill(_ table: NSTableView, only: Set<String>? = nil) {
            let ids = table.tableColumns.map(\.identifier.rawValue)
            table.enumerateAvailableRowViews { rowView, row in
                guard self.grid.rows.indices.contains(row) else { return }
                for (column, id) in ids.enumerated() where only?.contains(id) ?? true {
                    guard let index = self.columnIndex[id], let view = rowView.view(atColumn: column) as? CatalogGridCellView else { continue }
                    let cell = self.grid.cell(row, self.grid.columns[index])
                    if view.identifier?.rawValue == cell.style.rawValue { view.show(cell) } else { table.reloadData(forRowIndexes: [row], columnIndexes: [column]) }
                }
            }
        }
        private func selectedIDs() -> Set<ID> {
            Set((table?.selectedRowIndexes ?? []).compactMap { grid.rows.indices.contains($0) ? grid.rows[$0] : nil })
        }

        func numberOfRows(in tableView: NSTableView) -> Int { grid.rows.count }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let id = tableColumn?.identifier.rawValue, let index = columnIndex[id], grid.rows.indices.contains(row) else { return nil }
            let content = grid.cell(row, grid.columns[index])
            let identifier = NSUserInterfaceItemIdentifier(content.style.rawValue)
            let view = tableView.makeView(withIdentifier: identifier, owner: nil) as? CatalogGridCellView ?? CatalogGridCellView(identifier: identifier, style: content.style, fontSize: grid.fontSize)
            view.show(content)
            return view
        }
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            guard let fill = grid.rowFill else { return nil }
            let view = tableView.makeView(withIdentifier: CatalogGridRowView.reuse, owner: nil) as? CatalogGridRowView ?? CatalogGridRowView()
            view.fill = fill(row)
            return view
        }
        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { grid.selectable?(row) ?? true }
        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !applying else { return }
            let keys = selectedIDs()
            if keys != grid.selection { grid.selection = keys }
        }
        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !applying, let first = tableView.sortDescriptors.first, let key = first.key, let index = columnIndex[key], let sort = grid.columns[index].sort else { return }
            grid.setSort(sort, !first.ascending)
        }
        @objc func doubleClick(_ sender: NSTableView) { if sender.clickedRow >= 0 { grid.open(selectedIDs()) } }
        @objc func click(_ sender: NSTableView) { if grid.rows.indices.contains(sender.clickedRow) { grid.click?(sender.clickedRow) } }
        /// Return opens, Delete asks to delete; plain keys only (the arrows stay the table's own and reach `selection`).
        func key(_ event: NSEvent) -> Bool {
            if let keyDown = grid.keyDown { return keyDown(event) }
            guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else { return false }
            switch event.keyCode {
            case 36, 76: let keys = selectedIDs(); if keys.isEmpty { return false }; grid.open(keys); return true
            case 51, 117: grid.delete(); return true
            default: return false
            }
        }
        /// The commands act on the selection, so a right-clicked row outside it is selected first (as in Finder).
        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table else { return }
            let row = table.clickedRow
            if row >= 0, !table.selectedRowIndexes.contains(row) { table.selectRowIndexes([row], byExtendingSelection: false) }
            for item in grid.menu?(row < 0 ? [] : selectedIDs()) ?? [] {
                let entry = NSMenuItem(title: item.title, action: #selector(run(_:)), keyEquivalent: "")
                entry.target = self; entry.isEnabled = item.enabled; entry.representedObject = MenuAction(item.action)
                entry.image = NSImage(systemSymbolName: item.image, accessibilityDescription: nil)
                entry.setAccessibilityIdentifier(item.id)
                menu.addItem(entry)
            }
        }
        @objc private func run(_ sender: NSMenuItem) { (sender.representedObject as? MenuAction)?.run() }
    }
}

@MainActor private final class MenuAction: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
}

private final class CatalogGridTableView: NSTableView {
    var onKey: ((NSEvent) -> Bool)?
    override func keyDown(with event: NSEvent) { if onKey?(event) != true { super.keyDown(with: event) } }
}

/// AppKit runs a column resize inside the header's mouse-down: `tracking` is asked at the press, its answer called at the release.
private final class CatalogGridHeaderView: NSTableHeaderView {
    var tracking: (() -> (() -> Void)?)?
    override func mouseDown(with event: NSEvent) { let done = tracking?(); super.mouseDown(with: event); done?() }
}

/// A row with `fill` drawn over the table's background (under the selection).
private final class CatalogGridRowView: NSTableRowView {
    static let reuse = NSUserInterfaceItemIdentifier("catalog-grid-row")
    var fill: NSColor? { didSet { if fill != oldValue { needsDisplay = true } } }
    convenience init() { self.init(frame: .zero); identifier = Self.reuse }
    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        if let fill { fill.setFill(); dirtyRect.fill(using: .sourceOver) }
    }
}

/// One grid cell view, made per style and refilled in place: [broken-link mark][icon][text | link][+n] on one line, truncated at
/// the tail; the help is its tooltip.
private final class CatalogGridCellView: NSTableCellView {
    private let label: NSTextField, lineHeight: CGFloat, fontSize: CGFloat
    /// Made on first use: most cells are one label (probe: a cell view with all five subviews cost about 1 ms to make).
    private var mark: NSImageView?, icon: NSImageView?, link: NSButton?, more: NSTextField?, badge: CapsuleField?
    /// The `.icons` style's only visible subview (made with the view: the style is the reuse identifier).
    private var icons: CatalogGridIconsView?
    private var url: URL?
    init(identifier: NSUserInterfaceItemIdentifier, style: CatalogGridCell.Style, fontSize: CGFloat) {
        self.fontSize = fontSize
        label = style == .capsule ? CapsuleField(labelWithString: "") : NSTextField(labelWithString: "")
        switch style {
        case .plain, .icons: label.font = .systemFont(ofSize: fontSize)
        case .attributed: break
        case .monospaced: label.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
        case .capsule: label.font = .preferredFont(forTextStyle: .caption1); label.alignment = .center
        }
        label.lineBreakMode = .byTruncatingTail; label.usesSingleLineMode = true
        lineHeight = ceil(NSLayoutManager().defaultLineHeight(for: label.font ?? .systemFont(ofSize: NSFont.systemFontSize)))
        super.init(frame: .zero)
        self.identifier = identifier
        addSubview(label)
        textField = label
        if style == .icons { label.isHidden = true; icons = made(CatalogGridIconsView()) { _ in } }
    }
    required init?(coder: NSCoder) { nil }
    /// A selected row turns the drawn template icons white.
    override var backgroundStyle: NSView.BackgroundStyle { didSet { icons?.needsDisplay = true } }

    /// Frames, not Auto Layout or a stack view (cell views are made while scrolling and refilled on every keystroke): mark, icon,
    /// then the text (at its own width when "+n" follows it, else to the cell's end), everything cut at the cell's end.
    override func layout() {
        super.layout()
        if let icons { icons.frame = bounds.insetBy(dx: 2, dy: 0); return }
        var x: CGFloat = 2
        let end = bounds.width - 2, middle = bounds.midY
        func place(_ view: NSView, _ width: CGFloat, _ height: CGFloat) {
            view.frame = NSRect(x: x, y: (middle - height / 2).rounded(), width: max(0, min(width, end - x)), height: height)
            x += width + 4
        }
        if let mark, !mark.isHidden { place(mark, 14, 14) }
        if let icon, !icon.isHidden { place(icon, 16, 16) }
        let text: NSView = link.map { $0.isHidden ? label : $0 } ?? label
        let trailing = [more, badge as NSTextField?].compactMap { $0?.isHidden == false ? $0 : nil }
        if trailing.isEmpty {
            place(text, end - x, lineHeight)
        } else {
            let sizes = trailing.map(\.intrinsicContentSize)
            place(text, min(text.intrinsicContentSize.width, end - x - sizes.reduce(0) { $0 + $1.width + 4 }), lineHeight)
            for (view, size) in zip(trailing, sizes) { place(view, size.width, view === more ? lineHeight : size.height) }
        }
    }

    func show(_ cell: CatalogGridCell) {
        if let icons {
            icons.show(cell.icons, openDocument: cell.openDocument)
            setAccessibilityLabel(cell.accessibilityLabel)
            return
        }
        needsLayout = true
        if cell.mark != nil || mark != nil {
            let mark = mark ?? made(NSImageView()) {
                $0.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Broken link"); $0.contentTintColor = .systemRed
                $0.setAccessibilityLabel("Broken link"); $0.setAccessibilityIdentifier("catalog-broken-link")
            }
            self.mark = mark; mark.isHidden = cell.mark == nil; mark.toolTip = cell.mark
        }
        if cell.icon != nil || icon != nil {
            let icon = icon ?? made(NSImageView()) { _ in }
            self.icon = icon; icon.isHidden = cell.icon == nil; icon.image = cell.icon
        }
        url = cell.url
        label.isHidden = cell.url != nil
        if cell.url != nil {
            let link = link ?? made(NSButton()) { $0.isBordered = false; $0.target = self; $0.action = #selector(openLink); $0.lineBreakMode = .byTruncatingTail }
            self.link = link; link.isHidden = false
            link.attributedTitle = NSAttributedString(string: cell.text, attributes: [.foregroundColor: NSColor.linkColor, .font: NSFont.systemFont(ofSize: fontSize)])
        } else {
            link?.isHidden = true
            if let attributed = cell.attributed { label.attributedStringValue = attributed } else { label.stringValue = cell.text }
        }
        if cell.more != nil || more != nil {
            let more = more ?? made(NSTextField(labelWithString: "")) { $0.textColor = .secondaryLabelColor; $0.lineBreakMode = .byTruncatingTail; $0.usesSingleLineMode = true }
            self.more = more; more.isHidden = cell.more == nil; more.stringValue = cell.more ?? ""
        }
        if cell.badge != nil || badge != nil {
            let badge = badge ?? made(CapsuleField(labelWithString: "")) { $0.font = .systemFont(ofSize: 10, weight: .semibold); $0.alignment = .center }
            self.badge = badge; badge.isHidden = cell.badge == nil
            if let shown = cell.badge {
                badge.stringValue = shown.text; badge.textColor = shown.color; badge.fill = shown.fill
                badge.setAccessibilityIdentifier(shown.id)
            }
        }
        toolTip = cell.help
        setAccessibilityLabel(cell.accessibilityLabel)
    }
    private func made<View: NSView>(_ view: View, _ setUp: (View) -> Void) -> View { setUp(view); addSubview(view); return view }
    @objc private func openLink() { if let url { NSWorkspace.shared.open(url) } }
}

/// An `.icons` cell's row: 16 pt icons 4 pt apart, drawn in this one view (no subview per icon, nothing made while scrolling), one
/// tooltip rect per icon, reset only when the icons change. The window sends a mouse-down to the view `hitTest` returns: this view
/// claims only an icon with a target (it opens it and never becomes first responder, so no `validateProposedFirstResponder`); anywhere
/// else the cell view is hit and the click reaches the table as before (selection, double-click, menu).
// ponytail: icons past the cell's end are clipped, no "+n" (widen the column; about 6 icons at the ideal width).
private final class CatalogGridIconsView: NSView, NSViewToolTipOwner {
    private var icons: [CatalogGridCell.Icon] = []
    private var openDocument: ((String) -> Void)?
    private static let size: CGFloat = 16, step: CGFloat = 20

    func show(_ icons: [CatalogGridCell.Icon], openDocument: ((String) -> Void)?) {
        self.openDocument = openDocument
        guard icons != self.icons else { return }
        self.icons = icons
        needsDisplay = true
        tips()
    }
    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { tips() }
    }
    /// The tooltip rects, full height (`userData` carries the index + 1).
    private func tips() {
        removeAllToolTips()
        for index in icons.indices where CGFloat(index) * Self.step < bounds.width {
            addToolTip(NSRect(x: CGFloat(index) * Self.step, y: 0, width: Self.size, height: bounds.height), owner: self, userData: UnsafeMutableRawPointer(bitPattern: index + 1))
        }
    }
    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        let index = Int(bitPattern: data) - 1
        return icons.indices.contains(index) ? icons[index].help : ""
    }
    /// The icon with a target under `point` (this view's coordinates).
    private func target(at point: NSPoint) -> CatalogGridCell.Icon? {
        let index = Int(point.x / Self.step)
        guard point.x >= 0, point.x < bounds.width, point.x - CGFloat(index) * Self.step < Self.size, icons.indices.contains(index), icons[index].url != nil else { return nil }
        return icons[index]
    }
    override func hitTest(_ point: NSPoint) -> NSView? { target(at: convert(point, from: superview)) == nil ? nil : self }
    override func mouseDown(with event: NSEvent) {
        guard event.clickCount == 1, let icon = target(at: convert(event.locationInWindow, from: nil)), let url = icon.url else { return }
        if icon.document, let openDocument { openDocument(url.absoluteString) } else { NSWorkspace.shared.open(url) }
    }
    /// Logos in their colours; template images (symbols, the generic supplier) in the text colour, white on a selected row.
    override func draw(_ dirtyRect: NSRect) {
        let tint: NSColor = (superview as? NSTableCellView)?.backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .labelColor
        for (index, icon) in icons.enumerated() {
            let x = CGFloat(index) * Self.step
            guard x < bounds.width else { break }
            guard let image = icon.image, image.size.width > 0, image.size.height > 0 else { continue }
            // Scaled down to fit 16 pt, never up (NSImageView's default), centred in its slot.
            let scale = min(1, Self.size / image.size.width, Self.size / image.size.height)
            let width = image.size.width * scale, height = image.size.height * scale
            let rect = NSRect(x: x + (Self.size - width) / 2, y: (bounds.midY - height / 2).rounded(), width: width, height: height)
            if image.isTemplate, let context = NSGraphicsContext.current?.cgContext {
                context.beginTransparencyLayer(in: rect, auxiliaryInfo: nil)
                image.draw(in: rect); tint.setFill(); rect.fill(using: .sourceAtop)
                context.endTransparencyLayer()
            } else {
                image.draw(in: rect)
            }
        }
    }
}

/// The lifecycle capsule (and a cell's badge): the text on a rounded fill, quaternary unless set, 6 pt each side.
private final class CapsuleField: NSTextField {
    var fill = NSColor.quaternaryLabelColor
    override var intrinsicContentSize: NSSize { var size = super.intrinsicContentSize; size.width += 12; return size }
    override func draw(_ dirtyRect: NSRect) {
        if !stringValue.isEmpty {
            fill.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        }
        super.draw(dirtyRect)
    }
}
#endif
