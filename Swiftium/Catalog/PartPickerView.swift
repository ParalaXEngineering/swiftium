import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditorWorkspace
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The board "Modal — Placer un composant" (design canvas, Schéma page) without suppliers or company stock.
private enum Board {
    static let accent = ParalaXTheme.accent
    static let chip = Color(red: 10 / 255, green: 79 / 255, blue: 168 / 255)
    static let callout = Color(red: 10 / 255, green: 63 / 255, blue: 133 / 255)
    static let warning = Color(red: 138 / 255, green: 75 / 255, blue: 0)
    static let warningFill = Color(red: 196 / 255, green: 120 / 255, blue: 0).opacity(0.14)
    static let cells = Color.primary.opacity(0.78)
    static let tertiary = Color.primary.opacity(0.48)
    static let separator = Color.primary.opacity(0.07)
    static func fill(_ opacity: Double) -> Color { Color.primary.opacity(opacity) }
    static let field = adaptive(light: (1, 1, 1, 1), dark: (0.17, 0.17, 0.19, 1))
    static let sidebar = adaptive(light: (1, 1, 1, 0.35), dark: (1, 1, 1, 0.03))
    static let detail = adaptive(light: (1, 1, 1, 0.45), dark: (1, 1, 1, 0.05))
    static func adaptive(light: (Double, Double, Double, Double), dark: (Double, Double, Double, Double)) -> Color {
        #if os(macOS)
        Color(nsColor: NSColor(name: nil) { appearance in
            let c = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: c.3)
        })
        #else
        Color(uiColor: UIColor { traits in
            let c = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.0, green: c.1, blue: c.2, alpha: c.3)
        })
        #endif
    }
    static let mono = Font.system(size: 12, weight: .semibold, design: .monospaced)
}

struct PartPickerView: View {
    @Bindable var picker: PartPicker
    let model: BoardViewModel
    private enum Focus { case search, tree }
    @FocusState private var focus: Focus?
    @State private var addingFilter = false
    /// The last decoded column layout: the saved JSON is decoded once per change, not on every body pass.
    @State private var layoutCache = LayoutCache()
    @State private var editingGroups = false
    var body: some View {
        Sized(view: self).modalSizing(.placePart)
        #if os(iOS)
        .presentationCornerRadius(24)
        #endif
        .presentationBackground(.regularMaterial)
        .task { focus = .search; await picker.load(model: model) }
        .onChange(of: model.projects.first { $0.url == picker.tab.project }?.snapshot?.id) { picker.updateProjectKeys(from: model) }
        .onDisappear { model.cancelPartPicker(picker) }
    }
    /// Reads the width `modalSizing` granted.
    private struct Sized: View {
        let view: PartPickerView
        @Environment(\.modalWidth) private var width
        var body: some View { view.columns(width: width ?? 1300) }
    }
    private func columns(width: CGFloat) -> some View {
        ModalShell(icon: "sw.place", subtitle: picker.categoryName.isEmpty ? "Parts" : picker.categoryName) {
            Text(picker.choose == nil ? "Place Part" : "Choose Part")
        } trailing: {} content: {
            VStack(spacing: 0) {
                header(narrow: PartPickerLayout.columns(for: width) == .tableMenu)
                separator
                content(width: width)
                if !picker.issues.isEmpty || picker.searchError != nil || picker.liveIssue != nil { problems }
            }
        } footer: {
            footer(narrow: width < 760)
        }
        .background(shortcuts)
    }
    private var separator: some View { Board.separator.frame(height: 1) }

    // MARK: Header

    private func header(narrow: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            search(narrow: narrow)
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(picker.chips) { chip in
                            Button { picker.removeFilter(chip) } label: {
                                HStack(spacing: 6) { Text(chip.label); Image(systemName: "xmark").font(.system(size: 8, weight: .bold)) }
                                    .padding(.leading, 11).padding(.trailing, 8).frame(height: 26)
                                    .foregroundStyle(Board.chip).background(Capsule().fill(Board.accent.opacity(0.12)))
                            }.buttonStyle(.plain).accessibilityLabel("Remove filter " + chip.label)
                        }
                        Button { addingFilter = true } label: {
                            HStack(spacing: 5) { Image(systemName: "plus").font(.system(size: 9, weight: .bold)); Text("Filter") }
                                .padding(.horizontal, 11).frame(height: 26).foregroundStyle(Board.fill(0.8)).background(Capsule().fill(Board.fill(0.05)))
                        }
                        .buttonStyle(.plain).disabled(picker.columns.isEmpty).accessibilityIdentifier("part-add-filter")
                        .popover(isPresented: $addingFilter) { PartFilterPopover(picker: picker, shown: $addingFilter) }
                    }
                }
                if !narrow { Text("Group").foregroundStyle(.secondary) }
                Button { editingGroups = true } label: {
                    pill {
                        if picker.view.grouping.isEmpty { Text("None") }
                        ForEach(Array(picker.view.grouping.enumerated()), id: \.offset) { index, column in
                            if index > 0 { Text("›").foregroundStyle(Board.tertiary) }
                            Text(PartPickerView.title(column, in: picker.columns)).fontWeight(.semibold)
                        }
                    }
                }
                .buttonStyle(.plain).disabled(picker.columns.isEmpty).accessibilityIdentifier("part-group")
                .popover(isPresented: $editingGroups) { PartGroupPopover(picker: picker) }
                if !narrow { Text("Sort").foregroundStyle(.secondary) }
                sortMenu
                columnsMenu
            }
            .font(.system(size: 12))
        }
        .padding(.init(top: 18, leading: 20, bottom: 14, trailing: 20))
    }
    private func pill(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 6, content: content).lineLimit(1).padding(.horizontal, 10).frame(height: 26).background(Capsule().fill(Board.fill(0.05)))
    }
    private func search(narrow: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").font(.system(size: 16)).foregroundStyle(.secondary)
            if narrow { tableMenu } else if !picker.categoryName.isEmpty { token(picker.categoryName) }
            TextField("Reference, value, description…", text: $picker.query)
                .textFieldStyle(.plain).font(.system(size: 16)).focused($focus, equals: .search)
                .onKeyPress(keys: [.downArrow, .upArrow]) { press in
                    guard Self.isPlain(press.modifiers) else { return .ignored }
                    picker.move(press.key == .downArrow ? 1 : -1); return .handled
                }
                .accessibilityLabel("Search parts").accessibilityIdentifier("part-search")
            if let total = picker.result?.total, !picker.refreshingLive {
                Text(total == 1 ? "1 result" : "\(total.formatted()) results").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            if picker.busy || picker.refreshingLive { ProgressView().controlSize(.small) }
            if let status = picker.liveStatus {
                Button { picker.refreshLive() } label: { Image(systemName: "arrow.clockwise").font(.system(size: 13, weight: .medium)) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).disabled(picker.refreshingLive)
                    .help(status.text).accessibilityLabel("Refresh").accessibilityHint(status.text).accessibilityIdentifier("part-refresh")
            }
        }
        .padding(.horizontal, 14).frame(height: 42)
        .background(Capsule().fill(Board.field))
        .overlay(Capsule().strokeBorder(Board.fill(0.14), lineWidth: 0.5))
        .overlay(Capsule().stroke(Board.accent.opacity(focus == .search ? 0.28 : 0), lineWidth: 3.5).padding(-1.75))
    }
    private func token(_ name: String) -> some View {
        Text(name).font(.system(size: 12, weight: .semibold)).lineLimit(1).padding(.horizontal, 9).frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 7).fill(Board.fill(0.07)))
    }
    /// Very narrow: the sidebar's tables and view as the search token's menu.
    private var tableMenu: some View {
        Menu {
            ForEach(picker.categories) { category in
                Button { picker.select(category.id) } label: {
                    if category.id == picker.category { Label("\(category.name) (\(category.matching))", systemImage: "checkmark") }
                    else { Text("\(category.name) (\(category.matching))") }
                }
            }
            Divider()
            Toggle("Already in project (\(picker.inProjectCount))", isOn: $picker.onlyInProject)
        } label: {
            HStack(spacing: 4) { Text(picker.categoryName.isEmpty ? "Tables" : picker.categoryName); Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)) }
                .font(.system(size: 12, weight: .semibold)).padding(.horizontal, 9).frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 7).fill(Board.fill(0.07)))
        }
        .menuStyle(.button).buttonStyle(.plain).fixedSize().accessibilityIdentifier("part-table-menu")
    }
    private var sortMenu: some View {
        Menu {
            Picker("Sort by", selection: Binding(get: { picker.view.sort?.column ?? "" }, set: { column in
                picker.setSort(column.isEmpty ? nil : .init(column: column, direction: picker.view.sort?.direction ?? .ascending))
            })) {
                Text("Table order").tag("")
                let pairs = picker.pairFields
                ForEach(picker.columns.filter { !pairs.contains($0.name) }, id: \.name) { Text(PartPickerView.title($0.name, in: picker.columns)).tag($0.name) }
            }.pickerStyle(.inline)
            if let sort = picker.view.sort {
                Picker("Direction", selection: Binding(get: { sort.direction }, set: { picker.setSort(.init(column: sort.column, direction: $0)) })) {
                    Text("Ascending").tag(CatalogSort.Direction.ascending)
                    Text("Descending").tag(CatalogSort.Direction.descending)
                }.pickerStyle(.inline)
            }
        } label: {
            pill {
                Text(picker.view.sort.map { PartPickerView.title($0.column, in: picker.columns) } ?? "Table order")
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
            }
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().disabled(picker.columns.isEmpty).accessibilityIdentifier("part-sort")
    }
    private var columnsMenu: some View {
        Menu {
            let shown = Set(picker.shownColumns.map(\.id))
            ForEach(PartDisplayColumn.fold(picker.columns)) { column in
                Toggle(column.title, isOn: Binding(get: { shown.contains(column.id) }, set: { picker.setColumns(column.fields, visible: $0) }))
                    .disabled(column.kind == .key)
            }
        } label: { pill { Text("Columns"); Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold)) } }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().disabled(picker.columns.isEmpty).accessibilityIdentifier("part-columns")
    }
    /// A column as its parameter is named ("Tolerance" for `_Tolerance`, "Description" for `[Description]`).
    static func title(_ name: String, in columns: [PartColumn]) -> String {
        ValueDisplay.label((columns.first { $0.name == name }?.parameter ?? name).trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
    }

    // MARK: Body

    @ViewBuilder private func content(width: CGFloat) -> some View {
        if PartPickerLayout.columns(for: width) == .threeColumns {
            HStack(spacing: 0) {
                sidebar.frame(width: 214)
                Board.separator.frame(width: 1)
                results
                Board.separator.frame(width: 1)
                detail.frame(width: 330).background(Board.detail)
            }
        } else {
            HStack(spacing: 0) {
                if PartPickerLayout.columns(for: width) == .detailBelow { sidebar.frame(width: 214); Board.separator.frame(width: 1) }
                VStack(spacing: 0) {
                    results
                    // Half the pane with the results, up to 420 pt (about 40 % of a portrait iPad sheet; the board's 290 pt left
                    // the previews' next row cut in a tall sheet).
                    if picker.selectedRow != nil { separator; detail.frame(minHeight: 120, maxHeight: 420).background(Board.detail) }
                }
            }
        }
    }
    private func sectionHeader(_ title: String) -> some View {
        Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).lineLimit(1)
            .padding(.horizontal, 10).padding(.bottom, 2).frame(height: 22, alignment: .center).frame(maxWidth: .infinity, alignment: .leading)
    }
    private func navRow(_ title: String, count: Int?, selected: Bool, dimmed: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title).font(.system(size: 13, weight: selected ? .semibold : .regular)).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(dimmed ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                Spacer(minLength: 0)
                if let count { Text(count.formatted()).font(.system(size: 12)).foregroundStyle(Board.tertiary) }
            }
            .padding(.horizontal, 10).frame(height: 26).contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 7).fill(selected ? Board.fill(0.075) : .clear))
        }.buttonStyle(.plain)
    }
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    let libraries = picker.categories.reduce(into: [String]()) { if !$0.contains($1.library) { $0.append($1.library) } }
                    ForEach(libraries, id: \.self) { library in
                        sectionHeader("Tables · " + library)
                        ForEach(picker.categories.filter { $0.library == library }) { category in
                            navRow(category.name, count: category.matching, selected: category.id == picker.category, dimmed: category.matching == 0) {
                                picker.select(category.id)
                            }.accessibilityIdentifier("part-table-" + category.name)
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                sectionHeader("Group by")
                ForEach(Array(picker.view.grouping.enumerated()), id: \.element) { index, column in
                    HStack(spacing: 8) {
                        Text("\(index + 1)").font(.system(size: 10, weight: .bold)).foregroundStyle(.white).frame(width: 16, height: 16).background(Circle().fill(ParalaXTheme.accentFill))
                        Text(PartPickerView.title(column, in: picker.columns)).lineLimit(1)
                        Spacer(minLength: 0)
                        Grid(horizontalSpacing: 2, verticalSpacing: 2) { ForEach(0..<3, id: \.self) { _ in GridRow { Circle().frame(width: 2, height: 2); Circle().frame(width: 2, height: 2) } } }
                            .foregroundStyle(Board.tertiary)
                    }
                    .font(.system(size: 12)).padding(.horizontal, 8).frame(height: 28)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Board.field)).overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Board.fill(0.12), lineWidth: 0.5))
                    .padding(.horizontal, 2).padding(.bottom, 4)
                    .draggable(column)
                    .dropDestination(for: String.self) { dropped, _ in
                        guard let moved = dropped.first, moved != column else { return false }
                        picker.moveGroup(moved, before: column); return true
                    }
                    .contextMenu { Button("Remove Level", role: .destructive) { picker.setGrouping(picker.view.grouping.filter { $0 != column }) } }
                }
                if picker.view.grouping.count < 3 {
                    let pairs = picker.pairFields
                    let candidates = picker.visibleColumns.filter { !$0.isKey && !picker.view.grouping.contains($0.name) && !pairs.contains($0.name) }
                    Menu {
                        ForEach(candidates, id: \.name) { column in
                            Button(PartPickerView.title(column.name, in: picker.columns)) { picker.setGrouping(picker.view.grouping + [column.name]) }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Text("+").frame(width: 16).foregroundStyle(Board.tertiary)
                            Text(candidates.prefix(2).map { PartPickerView.title($0.name, in: picker.columns) }.joined(separator: ", ") + "…").lineLimit(1).foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: 12)).padding(.horizontal, 8).frame(height: 28).contentShape(Rectangle())
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Board.fill(0.22), style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
                        .padding(.horizontal, 2).padding(.bottom, 4)
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).disabled(candidates.isEmpty).accessibilityIdentifier("part-add-group")
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                sectionHeader("Views")
                navRow("Already in project", count: picker.inProjectCount, selected: picker.onlyInProject) { picker.onlyInProject.toggle() }
                    .accessibilityIdentifier("part-in-project")
            }
        }
        .padding(.vertical, 10).padding(.horizontal, 8).background(Board.sidebar)
    }

    // MARK: Results

    /// The native table, as the Records table: a header per column (click sorts), resizable columns whose widths are saved with the
    /// table's view, folded Supplier / Documents columns. Groups and "N more" lines are rows whose first cell draws the line.
    /// Minimum and ideal widths: Key and Description take what the fixed parameter columns leave.
    private func widths(_ column: PartDisplayColumn) -> (min: CGFloat, ideal: CGFloat) {
        switch column.kind {
        case .key: (130, 220)
        case .supplier: (120, 220)
        case .documents: (100, 180)
        case .plain: column.title.caseInsensitiveCompare("Description") == .orderedSame ? (120, 260)
            : (54, min(110, max(54, CGFloat(column.title.count) * 6.6 + 8)))
        }
    }
    #if os(macOS)
    /// The Mac results (plan B): `CatalogGrid` over `picker.items`. A group line draws in the first shown column and is never the
    /// table's selection (only a part row at the cursor is); a click on any line focuses it, on a group also folds it; the keys go
    /// to `navigate` (no native row navigation onto group lines). Widths are saved per table when a header drag ends.
    private func resultGrid(_ columns: [PartDisplayColumn]) -> some View {
        let picker = picker, items = picker.items, cursor = picker.cursor, selection = picker.selection, focused = focus == .tree
        let byID = Dictionary(columns.map { ($0.id, $0) }) { first, _ in first }, first = columns.first?.id
        let cursorFill = NSColor(Board.accent).withAlphaComponent(0.14), topFill = NSColor.labelColor.withAlphaComponent(0.035)
        func isRow(_ id: String) -> Bool { items.contains { if case let .row(row) = $0 { row.id == id } else { false } } }
        return CatalogGrid(
            rows: items.map(Self.gridID),
            columns: columns.map { .init(id: $0.id, title: $0.title, minWidth: widths($0).min, idealWidth: widths($0).ideal, sort: .some($0.fields.first)) },
            content: picker.displayTable.map(ObjectIdentifier.init), links: 0,
            selection: Binding { cursor == selection ? Set(selection.map { [$0] } ?? []) : [] } set: { ids in
                if let id = ids.first, let item = items.first(where: { $0.id == id }) { picker.focus(item); focus = .tree }
            },
            sortColumn: picker.view.sort?.column, descending: picker.view.sort?.direction == .descending, accessibilityID: "part-results-table",
            cell: { index, column in
                switch items[index] {
                case let .group(path, count, children, expanded):
                    guard column.id == first else { return CatalogGridCell(text: "", help: "") }
                    return Self.groupCell(path: path, count: count, expanded: expanded, help: picker.groupNote(path, children: children) ?? "")
                case let .row(row):
                    guard let shown = byID[column.id] else { return CatalogGridCell(text: "", help: "") }
                    if shown.kind == .key { return Self.keyCell(row, justAdded: row.id == picker.justAdded) }
                    // Computed once per table snapshot (`PartPicker.displayTable`), not per redraw.
                    return CatalogGridCell(picker.displayCell(row, shown), folded: shown.kind != .plain, title: shown.title)
                }
            },
            setSort: { column, descending in if let column { picker.setSort(.init(column: column, direction: descending ? .descending : .ascending)) } },
            menu: nil,
            // Double-click places the part (a group line folds on its click).
            open: { ids in if let id = ids.first, isRow(id) { place(id) } },
            delete: {},
            multiple: false,
            selectable: { if case .row = items[$0] { true } else { false } },
            click: { index in
                picker.focus(items[index]); focus = .tree
                if case let .group(path, _, _, _) = items[index] { picker.toggle(path) }
            },
            keyDown: { event in
                guard event.modifierFlags.intersection([.shift, .control, .option, .command]).isEmpty, let key = Self.gridKeys[event.keyCode] else { return false }
                if navigate(key) { return true }
                // Return on a part row is the sheet's Place (the table would swallow it).
                guard picker.canPlace else { return false }
                model.placePart(picker); return true
            },
            rowFill: { index in
                guard case let .group(path, _, _, _) = items[index] else { return nil }
                return focused && items[index].id == cursor ? cursorFill : path.count == 1 ? topFill : nil
            },
            width: { id in PartTableView.gridWidths(picker.view.columnLayout)[id].map { CGFloat($0) } },
            resized: { changed in
                let saved = PartTableView.gridWidths(picker.view.columnLayout).merging(changed.mapValues(Double.init)) { $1 }
                picker.setColumnLayout(PartTableView.gridLayout(saved))
            },
            visible: cursor.flatMap { id in items.first { $0.id == id } }.map(Self.gridID),
            reorderable: false, fontSize: 12)
    }
    /// A line's grid row: a group's carries its count and fold, so a group line that changes either is refilled.
    private static func gridID(_ item: PartTreeItem) -> String {
        switch item {
        case let .group(path, count, _, expanded): PartTreeItem.groupID(path) + "/\(count)" + (expanded ? "+" : "-")
        case let .row(row): row.id
        }
    }
    private static let gridKeys: [UInt16: KeyEquivalent] = [126: .upArrow, 125: .downArrow, 123: .leftArrow, 124: .rightArrow, 49: .space, 36: .return, 76: .return]
    private static let chevrons = ["chevron.down", "chevron.right"].map {
        NSImage(systemSymbolName: $0, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 9, weight: .bold).applying(.init(paletteColors: [.secondaryLabelColor])))
    }
    private static let warning = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Cannot be placed")?
        .withSymbolConfiguration(.init(pointSize: 10, weight: .regular).applying(.init(paletteColors: [NSColor(Board.warning)])))
    private static func attachment(_ image: NSImage?, _ line: NSMutableAttributedString, font: NSFont) {
        guard let image else { return }
        let icon = NSTextAttachment(); icon.image = image
        icon.bounds = CGRect(x: 0, y: ((font.capHeight - image.size.height) / 2).rounded(), width: image.size.width, height: image.size.height)
        line.append(NSAttributedString(attachment: icon)); line.append(NSAttributedString(string: " ", attributes: [.font: font]))
    }
    /// The group line: chevron, the last path component (top level semibold monospaced), the count, 18 pt per level.
    private static func groupCell(path: [String], count: Int, expanded: Bool, help: String) -> CatalogGridCell {
        let top = path.count == 1, font = NSFont.systemFont(ofSize: 12)
        let name = top ? NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold) : NSFont.systemFont(ofSize: 12, weight: .semibold)
        let style = NSMutableParagraphStyle(); style.firstLineHeadIndent = CGFloat(path.count - 1) * 18; style.lineBreakMode = .byTruncatingTail
        let line = NSMutableAttributedString()
        attachment(chevrons[expanded ? 0 : 1], line, font: font)
        line.append(NSAttributedString(string: (path.last ?? "") + "  ", attributes: [.font: name, .foregroundColor: NSColor.labelColor]))
        line.append(NSAttributedString(string: count.formatted(), attributes: [.font: font, .foregroundColor: NSColor.labelColor.withAlphaComponent(0.48)]))
        line.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: line.length))
        return CatalogGridCell(attributed: line, help: help, accessibilityLabel: "\(path.last ?? "") \(count) parts, \(expanded ? "expanded" : "collapsed")")
    }
    /// The key cell: a refused row's warning, the monospaced key and the "Just added" badge.
    private static func keyCell(_ row: PartQueryRow, justAdded: Bool) -> CatalogGridCell {
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold), line = NSMutableAttributedString()
        if row.refusal != nil { attachment(warning, line, font: font) }
        line.append(NSAttributedString(string: row.key, attributes: [.font: font]))
        var cell = CatalogGridCell(attributed: line, help: row.refusal ?? row.key, accessibilityLabel: row.key)
        if justAdded { cell.badge = ("Just added", "part-just-added", NSColor(Board.chip), NSColor(Board.accent).withAlphaComponent(0.12)) }
        return cell
    }
    #else
    private func resultTable(_ columns: [PartDisplayColumn]) -> some View {
        let sort = Binding<[PartHeaderSort]> {
            picker.view.sort.map { [PartHeaderSort(column: $0.column, order: $0.direction == .descending ? .reverse : .forward)] } ?? []
        } set: {
            if let first = $0.first, let column = first.column { picker.setSort(.init(column: column, direction: first.order == .reverse ? .descending : .ascending)) }
        }
        // Only a row is the table's selection; a group line is the keyboard cursor alone.
        let selection = Binding<String?> {
            picker.cursor == picker.selection ? picker.selection : nil
        } set: { id in
            if let id, let item = picker.items.first(where: { $0.id == id }) { picker.focus(item); focus = .tree }
        }
        // The saved widths of the current table's view; a write only when the customization changed.
        let layout = Binding<TableColumnCustomization<PartTreeItem>> {
            layoutCache.value(picker.view.columnLayout)
        } set: { new in
            picker.setColumnLayout(try? JSONEncoder().encode(new))
        }
        let table = Table(picker.items, selection: selection, sortOrder: sort, columnCustomization: layout) {
            TableColumnForEach(columns) { column in
                TableColumn(column.title, sortUsing: PartHeaderSort(column: column.fields.first)) { item in
                    cell(item, column, first: column.id == columns.first?.id)
                }
                .width(min: widths(column).min, ideal: widths(column).ideal)
                .customizationID(column.id)
                .disabledCustomizationBehavior([.visibility, .reorder])
            }
        }
        // The native row navigation would step onto group lines and desync the cursor: the picker's own keys run first.
        .onKeyPress(keys: Self.navigationKeys, action: handleKey)
        return ScrollViewReader { proxy in
            // An iPad table squeezes its columns instead of scrolling sideways: below the columns' minimum widths it keeps them in a
            // horizontal scroll view (as the Records table).
            GeometryReader { geometry in
                let minimum = columns.reduce(0) { $0 + widths($1).min } + 20
                if geometry.size.width < minimum { ScrollView(.horizontal) { table.frame(width: minimum, height: geometry.size.height) } } else { table }
            }
            .onChange(of: picker.cursor) { _, id in if let id { proxy.scrollTo(id) } }
        }
    }
    #endif
    private var results: some View {
        let columns = picker.shownColumns
        return VStack(spacing: 0) {
            if let refusal = picker.tableRefusal {
                Label(refusal, systemImage: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(Board.warning)
                    .padding(.vertical, 8).padding(.horizontal, 10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Board.warningFill)).padding(.horizontal, 10).padding(.top, 8)
                    .accessibilityIdentifier("part-table-refusal")
            }
            #if os(macOS)
            resultGrid(columns)
            #else
            resultTable(columns)
            #endif
        }
        .overlay {
            if picker.items.isEmpty && !picker.busy {
                if picker.error != nil && picker.result == nil {
                    ContentUnavailableView("Cannot show this table", systemImage: "exclamationmark.triangle", description: Text(picker.error ?? ""))
                } else {
                    ContentUnavailableView(picker.categories.isEmpty ? picker.emptyTitle : "No parts match", systemImage: "magnifyingglass",
                                           description: Text(picker.categories.isEmpty ? picker.emptyDescription
                                                             : picker.chips.isEmpty ? "Change the search, or choose another table." : "Remove a filter or change the search."))
                }
            } else if picker.busy && picker.result == nil {
                // A table's first read into memory: a determinate bar with its stage; tables in memory send no progress.
                if let load = picker.tableLoad { ProgressView(value: load.fraction) { Text(load.text) }.frame(width: 260) }
                else { ProgressView("Searching libraries…") }
            }
        }
        .focusable().focused($focus, equals: .tree).focusEffectDisabled()
        .onKeyPress(keys: Self.navigationKeys, action: handleKey)
        .accessibilityIdentifier("part-results")
    }
    private static let navigationKeys: Set<KeyEquivalent> = [.upArrow, .downArrow, .leftArrow, .rightArrow, .space, .return]
    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        Self.isPlain(press.modifiers) && navigate(press.key) ? .handled : .ignored
    }
    /// One of `navigationKeys`; false: Return on a part row, which stays the sheet's own Return (place).
    private func navigate(_ key: KeyEquivalent) -> Bool {
        switch key {
        case .upArrow: picker.move(-1)
        case .downArrow: picker.move(1)
        case .leftArrow: picker.fold(false)
        case .rightArrow: picker.fold(true)
        // Return folds a group line (DF-960).
        case .return: return activateCursor()
        default: _ = activateCursor()
        }
        return true
    }
    /// ⌘↑, ⇧↓ and the like keep their text and system meanings (arrow keys carry numeric-pad/function flags on Mac).
    nonisolated static func isPlain(_ modifiers: EventModifiers) -> Bool { modifiers.intersection([.shift, .control, .option, .command]).isEmpty }
    @discardableResult private func activateCursor() -> Bool {
        switch picker.items.first(where: { $0.id == picker.cursor }) {
        case let .group(path, _, _, _): picker.toggle(path); return true
        default: return false
        }
    }
    private func place(_ id: String) {
        Task { if await picker.preparedSelection(id) { model.placePart(picker) } }
    }
    /// A group line is a button in every cell, so a click anywhere on it acts; only its first cell draws anything.
    private func lineButton(_ item: PartTreeItem, tint: Color = .clear, action: @escaping () -> Void, @ViewBuilder label: () -> some View) -> some View {
        let focused = picker.cursor == item.id && focus == .tree
        return Button { picker.focus(item); focus = .tree; action() } label: {
            label().frame(maxWidth: .infinity, minHeight: 22, alignment: .leading).contentShape(Rectangle())
                .background(focused ? Board.accent.opacity(0.14) : tint)
        }.buttonStyle(.plain)
    }
    /// A group line draws in the first shown column (`first`: the Key column, unless the table has none).
    @ViewBuilder private func cell(_ item: PartTreeItem, _ column: PartDisplayColumn, first: Bool) -> some View {
        switch item {
        case let .group(path, count, children, expanded):
            lineButton(item, tint: path.count == 1 ? Board.fill(0.035) : .clear, action: { picker.toggle(path) }) {
                if first {
                    let top = path.count == 1
                    HStack(spacing: 8) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary).frame(width: 10)
                        Text(path.last ?? "").font(.system(size: top ? 13 : 12, weight: .semibold, design: top ? .monospaced : .default)).lineLimit(1)
                        Text(count.formatted()).font(.system(size: 12)).foregroundStyle(Board.tertiary)
                    }
                    .padding(.leading, CGFloat(path.count - 1) * 18)
                    .help(picker.groupNote(path, children: children) ?? "")
                    .accessibilityLabel("\(path.last ?? "") \(count) parts, \(expanded ? "expanded" : "collapsed")")
                } else { Color.clear }
            }
        case let .row(row):
            rowCell(row, column)
                #if os(iOS)
                .onTapGesture(count: 2) { place(row.id) }
                #endif
        }
    }
    @ViewBuilder private func rowCell(_ row: PartQueryRow, _ column: PartDisplayColumn) -> some View {
        switch column.kind {
        case .key:
            HStack(spacing: 4) {
                if row.refusal != nil { Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 10)).foregroundStyle(Board.warning) }
                Text(row.key).font(Board.mono).lineLimit(1).truncationMode(.tail)
                if row.id == picker.justAdded {
                    Text("Just added").font(.system(size: 10, weight: .semibold)).foregroundStyle(Board.chip).padding(.horizontal, 6)
                        .background(Capsule().fill(Board.accent.opacity(0.12))).accessibilityIdentifier("part-just-added")
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        // Computed once per table snapshot (`PartPicker.displayTable`), not per redraw.
        case .plain:
            let cell = picker.displayCell(row, column)
            Text(cell.text).font(.system(size: 12)).lineLimit(1).truncationMode(.tail).help(cell.help).frame(maxWidth: .infinity, alignment: .leading)
        case .supplier, .documents:
            CatalogFoldedLine(title: column.title, cell: picker.displayCell(row, column)).font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Detail

    private var detail: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let row = picker.selectedRow {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.key.isEmpty ? "(no key)" : row.key).font(.system(size: 15, weight: .semibold, design: .monospaced)).textSelection(.enabled)
                            Text(([row.description, picker.categoryName].filter { !$0.isEmpty }).joined(separator: " · ")).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Grid(horizontalSpacing: 10) { GridRow { symbolTile; footprintTile } }
                            .environment(\.editLibraryItem) { entry in Task { await model.editOriginalLibrary(entry) } }
                        if picker.partCount > 1 {
                            ChipFlow {
                                ForEach(1...picker.partCount, id: \.self) { part in
                                    let label = SchematicComponent.partLetter(part, of: picker.partCount) ?? String(part)
                                    Button { picker.part = part } label: {
                                        Text(label).font(.system(size: 12, weight: .medium)).padding(.horizontal, 10)
                                            #if os(iOS)
                                            .frame(minWidth: 44, minHeight: 44)
                                            #else
                                            .frame(minWidth: 30, minHeight: 28)
                                            #endif
                                            .background(picker.part == part ? Inspector.tint : Inspector.track, in: Capsule())
                                    }.buttonStyle(.plain).accessibilityLabel("Unit " + label)
                                        .accessibilityAddTraits(picker.part == part ? .isSelected : [])
                                        .accessibilityIdentifier("part-unit-\(part)")
                                }
                            }.accessibilityIdentifier("part-unit")
                        }
                        if let refusal = row.refusal {
                            Label(refusal, systemImage: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(Board.warning)
                                .padding(.vertical, 8).padding(.horizontal, 10).frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Board.warningFill)).textSelection(.enabled)
                                .accessibilityIdentifier("part-refusal")
                        } else if let error = picker.error {
                            Text(error).font(.system(size: 12)).foregroundStyle(.red).textSelection(.enabled)
                        }
                        ParameterFields(presentation: picker.parameterPresentation)
                        if row.record != nil {
                            ForEach(picker.foldedColumns, id: \.id) { column in
                                let contents = column.contents(row)
                                if !contents.isEmpty {
                                    LabeledContent(column.title) { CatalogFoldedCell(title: column.title, contents: contents) }.font(.system(size: 12))
                                }
                            }
                        }
                        LabeledContent("Footprints", value: picker.footprints.isEmpty ? "—" : picker.footprints.joined(separator: ", ")).font(.system(size: 12))
                        if let url = picker.datasheet, !picker.parameterPresentation.links.contains(where: { $0.url == url }) {
                            Link(destination: url) {
                                HStack(spacing: 8) {
                                    Image(systemName: "doc.text").foregroundStyle(Color(red: 0xC2 / 255, green: 0x41 / 255, blue: 0x0C / 255))
                                    Text(url.pathExtension.lowercased() == "pdf" ? "Datasheet (PDF)" : "Datasheet").foregroundStyle(.primary)
                                }
                                .font(.system(size: 12)).padding(.horizontal, 10).frame(height: 28)
                                .background(RoundedRectangle(cornerRadius: 8).fill(Board.field)).overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Board.fill(0.14), lineWidth: 0.5))
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                if picker.choose == nil, let designator = picker.designator {
                    HStack(spacing: 8) {
                        Image(systemName: "mappin.and.ellipse").font(.system(size: 14))
                        Text("Placed as **\(designator)** on sheet **\(URL(filePath: picker.tab.path).deletingPathExtension().lastPathComponent)**")
                    }
                    .font(.system(size: 12)).foregroundStyle(Board.callout).padding(.vertical, 10).padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, alignment: .leading).background(RoundedRectangle(cornerRadius: 12).fill(Board.accent.opacity(0.08)))
                }
            } else {
                Text("Choose a part").font(.system(size: 12)).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.vertical, 16).padding(.horizontal, 18)
    }
    private func figure(_ caption: String, @ViewBuilder _ tile: () -> some View) -> some View {
        VStack(spacing: 5) {
            tile().frame(height: 120).frame(maxWidth: .infinity)
            Text(caption).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
    }
    /// The shared catalog preview; Edit closes Place Part, then opens the item in its library.
    private func closeForEdit() { model.cancelPartPicker(picker) }
    private var symbolTile: some View {
        figure("Symbol · " + (picker.choice?.item.name ?? "—")) {
            LibraryItemPreview(scene: picker.scene, revision: picker.revision, controls: picker.controls,
                               progress: picker.scene == nil && picker.selectedRow?.refusal == nil && picker.error == nil ? "Loading preview…" : nil,
                               entry: picker.symbolEntry, placeholder: "", done: closeForEdit)
                .accessibilityLabel("Symbol preview")
        }
    }
    private var footprintTile: some View {
        figure("Footprint · " + (picker.footprintPreview.entry?.name ?? picker.footprints.first ?? "—")) {
            LibraryItemPreview(picker.footprintPreview, placeholder: picker.choice == nil ? "" : "No preview", done: closeForEdit)
                .accessibilityLabel("Footprint preview")
        }
    }

    // MARK: Footer and keyboard

    private var problems: some View {
        ScrollView {
            Text(([picker.liveIssue, picker.searchError].compactMap { $0 } + picker.issues).joined(separator: "\n")).font(.caption).foregroundStyle(.secondary)
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 54).padding(.horizontal, 20).padding(.vertical, 6).accessibilityIdentifier("part-issues")
    }
    @ViewBuilder private func footer(narrow: Bool) -> some View {
        if !narrow {
            ModalKeyHint("↑↓", "Browse").fixedSize(); ModalKeyHint("←→", "Fold / unfold").fixedSize()
            ModalKeyHint("⌘1…9", "Switch table").fixedSize(); ModalKeyHint("⌘G", "Group").fixedSize()
        }
        if picker.choose == nil {
            Button("Not in the library? Add…") { Task { await model.addComponent(from: picker) } }
                .buttonStyle(.plain).foregroundStyle(Board.accent).disabled(picker.category?.table == nil).accessibilityIdentifier("part-picker-add")
        }
        Spacer(minLength: 0)
        Button("Cancel") { model.cancelPartPicker(picker) }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction)
        Button((picker.choose == nil ? "Place" : "Choose") + " ⏎") { model.placePart(picker) }
            .buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction).disabled(!picker.canPlace)
            .accessibilityIdentifier("part-place")
    }
    /// ⌘1…9 and ⌘G, whichever pane is shown.
    private var shortcuts: some View {
        ZStack {
            ForEach(Array(picker.categories.prefix(9).enumerated()), id: \.offset) { index, category in
                Button("") { picker.select(category.id) }.keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
            }
            Button("") { editingGroups = true }.keyboardShortcut("g", modifiers: .command)
        }
        .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
    }
}

/// A header's sort: the first source field of the column. The query sorts, so `compare` does nothing.
/// `PartPickerView`'s decoded column layout, kept with the JSON it came from (a reference: reading it never invalidates the view).
@MainActor private final class LayoutCache {
    private var data: Data?, decoded = TableColumnCustomization<PartTreeItem>()
    func value(_ json: Data?) -> TableColumnCustomization<PartTreeItem> {
        if json != data { data = json; decoded = json.flatMap { try? JSONDecoder().decode(TableColumnCustomization<PartTreeItem>.self, from: $0) } ?? .init() }
        return decoded
    }
}
private struct PartHeaderSort: SortComparator {
    var column: String?
    var order: SortOrder = .forward
    func compare(_ lhs: PartTreeItem, _ rhs: PartTreeItem) -> ComparisonResult { .orderedSame }
}

/// "+ Filter": a column, then its values with counts (`PartPicker.loadFacet`, on open) or ≥ / ≤ bounds in engineering notation.
struct PartFilterPopover: View {
    let picker: PartPicker
    @Binding var shown: Bool
    @State private var column: String?
    /// Literal identity: canonically equivalent spellings are distinct values (as `PartQuery` keeps them).
    @State private var ticked: Set<CatalogCell> = []
    @State private var atLeast = ""
    @State private var atMost = ""
    @State private var invalid = false
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let column {
                HStack {
                    Button { self.column = nil } label: { Image(systemName: "chevron.left") }.buttonStyle(.plain)
                    Text(PartPickerView.title(column, in: picker.columns)).font(.headline).lineLimit(1)
                }
                if let facet = picker.facet(column) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(facet.values.enumerated()), id: \.offset) { _, value in
                                let cell = CatalogCell.text(value.value), on = ticked.contains(cell)
                                Button {
                                    if on { ticked.remove(cell) } else { ticked.insert(cell) }
                                } label: {
                                    HStack {
                                        Image(systemName: on ? "checkmark.square.fill" : "square").foregroundStyle(on ? Color.accentColor : .secondary)
                                        Text(value.value).lineLimit(1)
                                        Spacer()
                                        Text(value.count.formatted()).foregroundStyle(.secondary)
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain).accessibilityIdentifier("part-filter-value-" + value.value)
                            }
                        }
                    }.frame(maxHeight: 240)
                    if facet.truncated { Text("First 200 values; search to narrow.").font(.caption).foregroundStyle(.secondary) }
                } else if picker.loadingFacet {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity).accessibilityIdentifier("part-filter-loading")
                }
                Divider()
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                    GridRow { Text("≥"); TextField("e.g. 16V", text: $atLeast).textFieldStyle(.roundedBorder).accessibilityIdentifier("part-filter-min") }
                    GridRow { Text("≤"); TextField("e.g. 100nF", text: $atMost).textFieldStyle(.roundedBorder).accessibilityIdentifier("part-filter-max") }
                }
                if invalid { Text("Enter a value such as 16V, 100nF or 4K7.").font(.caption).foregroundStyle(.red) }
                HStack { Spacer(); Button("Apply") { apply(column) }.keyboardShortcut(.defaultAction).accessibilityIdentifier("part-filter-apply") }
            } else {
                Text("Filter by").font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(picker.columns, id: \.name) { item in
                            Button {
                                column = item.name; ticked = Set(picker.values(item.name).map(CatalogCell.text)); atLeast = ""; atMost = ""; invalid = false
                            } label: {
                                HStack { Text(PartPickerView.title(item.name, in: picker.columns)).lineLimit(1); Spacer(); Image(systemName: "chevron.right").foregroundStyle(.tertiary) }
                                    .padding(.vertical, 3).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityIdentifier("part-filter-column-" + item.name)
                        }
                    }
                }.frame(maxHeight: 320)
            }
        }
        .font(.system(size: 13)).padding(14).frame(width: 300)
        // The column's values load when it opens (not with every query).
        .onChange(of: column, initial: true) { picker.loadFacet(column) }
        .onDisappear { picker.loadFacet(nil) }
    }
    private func apply(_ column: String) {
        let low = atLeast.isEmpty ? nil : picker.boundChip(column, atLeast: true, atLeast)
        let high = atMost.isEmpty ? nil : picker.boundChip(column, atLeast: false, atMost)
        guard (atLeast.isEmpty || low != nil), (atMost.isEmpty || high != nil) else { invalid = true; return }
        if let chip = picker.valuesChip(column, ticked) { picker.addFilter(chip) }
        else if let old = picker.chips.first(where: { if case .anyOf = $0.filter { $0.column.utf8.elementsEqual(column.utf8) } else { false } }) { picker.removeFilter(old) }
        for chip in [low, high].compactMap({ $0 }) { picker.addFilter(chip) }
        shown = false
    }
}

/// ⌘G: the ordered group levels (at most three): add, reorder, remove.
struct PartGroupPopover: View {
    let picker: PartPicker
    var body: some View {
        let levels = picker.view.grouping
        VStack(alignment: .leading, spacing: 8) {
            Text("Group by").font(.headline)
            if levels.isEmpty { Text("No grouping").foregroundStyle(.secondary) }
            ForEach(Array(levels.enumerated()), id: \.element) { index, column in
                HStack(spacing: 8) {
                    Text("\(index + 1)").font(.system(size: 10, weight: .bold)).foregroundStyle(.white).frame(width: 16, height: 16).background(Circle().fill(ParalaXTheme.accentFill))
                    Text(PartPickerView.title(column, in: picker.columns)).lineLimit(1)
                    Spacer()
                    Button { picker.moveGroup(column, before: levels[index - 1]) } label: { Image(systemName: "chevron.up") }.disabled(index == 0).accessibilityLabel("Move up")
                    Button { picker.moveGroup(levels[index + 1], before: column) } label: { Image(systemName: "chevron.down") }.disabled(index == levels.count - 1).accessibilityLabel("Move down")
                    Button { picker.setGrouping(levels.filter { $0 != column }) } label: { Image(systemName: "xmark") }.accessibilityLabel("Remove level")
                }.buttonStyle(.borderless)
            }
            if levels.count < 3 {
                Menu("Add Level") {
                    ForEach(picker.columns.filter { !$0.isKey && !levels.contains($0.name) }, id: \.name) { column in
                        Button(PartPickerView.title(column.name, in: picker.columns)) { picker.setGrouping(levels + [column.name]) }
                    }
                }.accessibilityIdentifier("part-group-add")
            }
        }
        .font(.system(size: 13)).padding(14).frame(width: 280)
    }
}
