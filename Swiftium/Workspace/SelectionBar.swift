import Foundation
import SwiftiumEditor
import SwiftiumSession
import SwiftiumEditorWorkspace
import ParalaXSwiftUI
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Bottom selection bar, replacing an inspector panel. Its height is fixed whatever is selected, so the canvas never jumps.
/// Columns share the width; each shows the rows that fit whole and a "Show all" popover for the rest, so no text is cut. The
/// body is information only; the view's frequent actions are the cluster at its right end (`actions`, Q13).
struct SelectionBar: View {
    /// The boards' bar heights (`SelectionBarLayout.height`).
    nonisolated static let height = SelectionBarLayout.height
    let info: ObjectInfo?
    /// Text the screen already shows elsewhere (the tab's file name): rows with that value are left out.
    var onScreen: Set<String> = []
    /// The bottom-right cluster (`EditorCommand.cluster`), run on `context`.
    var actions: [EditorCommand] = []
    var context: CommandContext?
    /// Bound construction in the fixed-height BOM bar; every field remains in Show all.
    var rowLimit = Int.max
    /// Native selectable text controls are reserved for Show all in the frequently updated BOM rows.
    var selectableValues = true
    /// BOM snapshots prepare filtering and field icons before a row is selected.
    var prepared: Display?
    /// The BOM updates its small header before replacing the detailed fields.
    var preparedHeader: ObjectInfo?
    /// Keep stale BOM fields out of layout and display on the selection path.
    var summaryOnly = false
    var emptySelection = false
    /// A running operation of the shown object (a LibPkg's Compile Integrated Library): a determinate bar and its step, in place
    /// of the information columns.
    var progress: (fraction: Double, step: String)?
    /// The column whose "Show all" popover is open.
    @State private var expanded: String?
    /// The bar's width: a narrow bar (a side-by-side navigator, Split View) narrows the identity and the cluster first, so the
    /// information keeps `infoWidth` (editor-ux A: information at a glance wins over actions).
    @State private var width: CGFloat = 1000
    /// A narrow bar's one information column (the others fold behind its header menu); nil: the first one with rows.
    @State private var folded: String?
    // The layout math and the facts shown are view-free (`SelectionBarLayout`, `SelectionBarFacts`); these forward to them.
    static func isNarrow(_ width: CGFloat) -> Bool { SelectionBarLayout.isNarrow(width) }
    static func infoWidth(_ width: CGFloat) -> CGFloat { SelectionBarLayout.infoWidth(width) }
    static func identityWidth(_ width: CGFloat) -> CGFloat { SelectionBarLayout.identityWidth(width) }
    static func clusterPadding(_ width: CGFloat) -> CGFloat { SelectionBarLayout.clusterPadding(width) }
    /// Three cluster columns when they fit beside the identity and the information, else two, else one (each ending in More).
    static func clusterColumns(_ width: CGFloat, identity: CGFloat? = nil) -> Int {
        let left = width - (identity ?? identityWidth(width)) - 24 - infoWidth(width) - 2
        return [3, 2].first { CommandCluster.width(columns: $0, narrow: isNarrow(width)) + 2 * clusterPadding(width) <= left } ?? 1
    }
    private static func identityTextWidth(_ text: String) -> CGFloat {
        #if os(macOS)
        let font = NSFont.preferredFont(forTextStyle: .headline)
        #else
        let font = UIFont.preferredFont(forTextStyle: .headline)
        #endif
        return (text as NSString).size(withAttributes: [.font: font]).width
    }
    /// The identity column for a title on one headline line: up to two lines, at most 280 pt.
    static func identityWidth(_ width: CGFloat, title: String, actions: Int) -> CGFloat {
        let cluster = actions == 0 ? 0 : CommandCluster.width(columns: 1, narrow: isNarrow(width)) + 2 * clusterPadding(width) + 1
        let available = max(identityWidth(width), width - infoWidth(width) - cluster - 25)
        return max(identityWidth(width), min(280, min(available, (identityTextWidth(title) / 2).rounded(.up) + 12)))
    }

    typealias Display = SelectionBarFacts.Display

    var body: some View {
        let _ = Perf.body("body.selectionBar")
        let display = prepared ?? info.map { Display($0, onScreen: onScreen) }
        let narrow = Self.isNarrow(width)
        let hasIdentity = !emptySelection && display.map { !$0.info.properties.contains { $0.group != nil } } == true
        let identity = hasIdentity ? Self.identityWidth(width, title: (preparedHeader ?? display?.info)?.title ?? "", actions: actions.count) : 0
        let columns = min(max(actions.count, 1), Self.clusterColumns(width, identity: identity))
        HStack(alignment: .top, spacing: 0) {
            if let display, !emptySelection {
                let info = display.info
                HStack(alignment: .top, spacing: 0) {
                    // Library objects (grouped rows) have no header column: their kind and name lead General (editor-ux F3).
                    let hasHeader = !info.properties.contains(where: { $0.group != nil })
                    if hasHeader {
                        header(preparedHeader ?? info, notes: info.notes).frame(width: identity, alignment: .topLeading)
                            .padding(.horizontal, 12).padding(.vertical, 10)
                        Divider()
                    }
                    let slots = slots(display)
                    if let progress {
                        ProgressView(value: progress.fraction) { Text(progress.step).lineLimit(2) }
                            .padding(.horizontal, 12).padding(.vertical, 10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .accessibilityIdentifier("selection-bar-progress")
                    } else if summaryOnly || slots.isEmpty {
                        Spacer(minLength: 0)
                    } else {
                        // One column as wide as the room left, its rows truncating whole; the others behind its header.
                        // The chosen column, else the first with rows, else one with its own empty text (a part's parameters).
                        let preferred = Self.prefersParameters(info) ? slots.first { $0.title == "Parameters" } : nil
                        let shown = slots.first { $0.title == folded } ?? preferred ?? slots.first { $0.count > 0 } ?? slots.first { $0.empty != nil } ?? slots[0]
                        let one = column(shown, info: info, choices: slots, width: narrowInfoWidth(identity: identity, columns: columns))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if narrow {
                            one.layoutPriority(1)
                        } else {
                            // Every column as wide as its one-line rows when they all fit whole; else the narrow presentation (no column unreachable).
                            ViewThatFits(in: .horizontal) { infoColumns(slots, info: info); one }
                                .frame(minWidth: Self.infoWidth(width), maxWidth: .infinity, alignment: .leading).layoutPriority(1)
                        }
                    }
                }
            } else {
                // One message, no empty header (editor-ux Rules).
                noSelection
            }
            if !actions.isEmpty {
                Divider()
                // Top-aligned with the column headers (one rule for every block of the bar).
                CommandCluster(commands: actions, context: context, columns: columns, narrow: narrow).fixedSize()
                    .padding(.top, 10).frame(maxHeight: .infinity, alignment: .top).padding(.horizontal, Self.clusterPadding(width))
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .frame(height: Self.height)
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("selection-bar")
    }

    /// The information columns side by side.
    private func infoColumns(_ slots: [Slot], info: ObjectInfo) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(slots.enumerated()), id: \.element.title) { i, slot in
                if i > 0 { Divider() }
                column(slot, info: info).frame(width: slot.isLinks ? 220 : nil)
            }
        }
    }

    /// The narrow bar's information width: what the identity and the cluster leave.
    private func narrowInfoWidth(identity header: CGFloat, columns: Int) -> CGFloat {
        let identity = header > 0 ? header + 25 : 0
        let cluster = actions.isEmpty ? 0 : CommandCluster.width(columns: columns, narrow: Self.isNarrow(width)) + 2 * Self.clusterPadding(width) + 1
        return max(width - identity - cluster, 80)
    }

    /// One information column: a group of library rows, Properties, Parameters (or Record, Fitting), Links.
    private struct Slot {
        let title: String, symbol: String, count: Int
        var rows: [Display.Cell] = []
        /// Show all's rows.
        var all: [ObjectInfo.Field] = []
        var nameWidth: CGFloat = 140
        /// The text of an empty column.
        var empty: String?
        var isLinks = false
    }

    private func slots(_ display: Display) -> [Slot] {
        let info = display.info
        // A library object's properties come in their groups (General, Size and Shape, ...), one column each.
        var slots = display.groups.map { group in
            let rows = display.properties.filter { $0.field.group == group }
            return Slot(title: group, symbol: Self.groupSymbol(group), count: rows.count, rows: rows, all: rows.map(\.field))
        }
        if slots.isEmpty, !info.properties.isEmpty { slots = [Slot(title: "Properties", symbol: "sw.info", count: info.properties.count, rows: display.properties, all: info.properties)] }
        // An empty record (PCB primitives) leaves its width to the properties; parts always show their parameters.
        if !info.parameters.isEmpty || ["Part", "Component", "BOM line"].contains(info.kind) {
            let second = Self.secondTitle(info.kind)
            slots.append(Slot(title: second.title, symbol: second.symbol, count: info.parameters.count, rows: display.parameters, all: info.parameters,
                              nameWidth: 180, empty: "No parameters"))
        }
        if !info.links.isEmpty { slots.append(Slot(title: "Links", symbol: "link", count: info.links.count, isLinks: true)) }
        return slots
    }

    /// `slot`'s column; `choices` (a narrow bar) make its header a menu of every column, `width` bounds its rows.
    @ViewBuilder private func column(_ slot: Slot, info: ObjectInfo, choices: [Slot] = [], width: CGFloat? = nil) -> some View {
        let title = Binding { slot.title } set: { folded = $0 }
        if slot.isLinks {
            column(slot.title, symbol: slot.symbol, count: slot.count, cells: 1, choices: choices, selection: title) { links(info) } all: { links(info, full: true) }
        } else {
            // The BOM's bounded columns, narrowed to a narrow bar's room (icon, name, value).
            let bounded: [CGFloat]? = rowLimit < Int.max && slot.count > 0
                ? width.map { let room = max($0 - 24 - 16 - 12, 60); return [16, min(130, room * 0.4), room - min(130, room * 0.4)] } ?? [16, 130, 220] : nil
            column(slot.title, symbol: slot.symbol, count: slot.count, fixedWidths: bounded, choices: choices, selection: title) {
                if slot.rows.isEmpty, let empty = slot.empty { none(empty) }
                ForEach(Array(slot.rows.prefix(rowLimit).enumerated()), id: \.offset) { cells($1, kind: info.kind) }
            } all: {
                ForEach(Array(slot.all.enumerated()), id: \.offset) { row($1, nameWidth: slot.nameWidth) }
            }
        }
    }

    private var noSelection: some View {
        Text("No Selection").font(.title3).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    nonisolated static func shown(_ info: ObjectInfo, onScreen: Set<String> = []) -> ObjectInfo { SelectionBarFacts.shown(info, onScreen: onScreen) }
    nonisolated static func compactParameterName(_ field: ObjectInfo.Field) -> String { SelectionBarFacts.compactParameterName(field) }
    nonisolated static func prioritizedParameters(_ fields: [ObjectInfo.Field], kind: String) -> [ObjectInfo.Field] {
        SelectionBarFacts.prioritizedParameters(fields, kind: kind)
    }
    nonisolated static func prefersParameters(_ info: ObjectInfo) -> Bool { SelectionBarFacts.prefersParameters(info) }
    nonisolated static let headerFacts = SelectionBarFacts.headerFacts

    private func header(_ info: ObjectInfo, notes: [String]) -> some View {
        ViewThatFits(in: .vertical) {
            identityHeader(info, notes: notes, bounded: false)
            identityHeader(info, notes: notes, bounded: true)
        }.frame(maxHeight: .infinity, alignment: .topLeading)
    }
    private func identityHeader(_ info: ObjectInfo, notes: [String], bounded: Bool) -> some View {
        VStack(alignment: .leading, spacing: bounded ? 2 : 3) {
            Label(info.kind, icon: Self.kindSymbol(info.kind))
                .font(.caption).foregroundStyle(.secondary).textCase(.uppercase).lineLimit(1)
            selectableText(info.title, selectable: selectableValues).font(bounded ? .headline : .title3).fontWeight(.semibold)
                .lineLimit(bounded ? 2 : nil).fixedSize(horizontal: false, vertical: true).help(info.title)
            if let subtitle = info.subtitle {
                selectableText(subtitle, selectable: selectableValues).lineLimit(bounded ? 1 : nil).fixedSize(horizontal: false, vertical: true).help(subtitle)
            }
            if !summaryOnly, !bounded {
                ForEach(notes, id: \.self) { selectableText($0, selectable: selectableValues).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            if bounded {
                Button("Full details", systemImage: "rectangle.expand.vertical") { expanded = "__identity" }
                    .buttonStyle(.borderless).font(.caption).frame(minHeight: 44)
                    .popover(isPresented: Binding { expanded == "__identity" } set: { if !$0 { expanded = nil } }) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(info.title).font(.title3)
                                if let subtitle = info.subtitle { Text(subtitle) }
                                ForEach(notes, id: \.self) { Text($0).foregroundStyle(.secondary) }
                            }.textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding()
                        }.frame(width: min(480, max(240, width - 24)), height: 220).presentationCompactAdaptation(.popover)
                    }
            }
        }
    }

    /// A column of rows: `cells` views per row (icon, name, value; Links: one).
    private func column<Rows: View, All: View>(_ title: String, symbol: String, count: Int, cells: Int = 3, fixedWidths: [CGFloat]? = nil,
                                               choices: [Slot] = [], selection: Binding<String>,
                                               @ViewBuilder rows: () -> Rows, @ViewBuilder all: @escaping () -> All) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            let header = Label("\(title) (\(count))", icon: symbol).font(.caption).foregroundStyle(.secondary).textCase(.uppercase).lineLimit(1)
            if choices.count > 1 {
                // The menu's chevrons take the icon's place, so "PARAMETERS (12)" fits a narrow column whole.
                Menu {
                    Picker("Column", selection: selection) { ForEach(choices, id: \.title) { Text("\($0.title) (\($0.count))").tag($0.title) } }
                        .pickerStyle(.inline).labelsHidden()
                } label: {
                    HStack(spacing: 4) {
                        Text("\(title) (\(count))").font(.caption).foregroundStyle(.secondary).textCase(.uppercase).lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .help("Show another column").accessibilityIdentifier("bar-column-menu")
            } else {
                header
            }
            FittingRows(cells: cells, totalRows: count, fixedWidths: fixedWidths) {
                rows()
                Button("Show all \(count)", systemImage: "rectangle.expand.vertical") { expanded = title }
                    .buttonStyle(.borderless).font(.footnote)
                    .popover(isPresented: Binding { expanded == title } set: { if !$0 { expanded = nil } }) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 6) { all() }.font(.callout).padding()
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(width: 480, height: 440)
                        .presentationCompactAdaptation(.popover)
                    }
            }
            .font(.footnote).clipped()
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    /// The popover's row: icon, name and value; values wrap. Full text is in the tooltip and selectable.
    private func row(_ field: ObjectInfo.Field, nameWidth: CGFloat) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            icon(field)
            Text(field.name).fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
                .frame(width: nameWidth, alignment: .leading).help(field.name)
            value(field).frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout)
    }

    /// The bar's row as three `FittingRows` cells (icon, name, value), each on one line; only a value wider than
    /// `FittingRows.maxCell` truncates (in the middle for a single token).
    @ViewBuilder private func cells(_ cell: Display.Cell, kind: String) -> some View {
        let field = cell.field
        let important = ["Part", "Component", "BOM line"].contains(kind) && SelectionBarFacts.parameterPriority(field) < 3
        icon(field, symbol: cell.symbol)
        Text(Self.compactParameterName(field)).lineLimit(1).foregroundStyle(.secondary).help(field.name).accessibilityLabel(field.name)
        value(field, selectable: selectableValues).lineLimit(important ? 2 : 1).fixedSize(horizontal: false, vertical: important).truncationMode(cell.wrapsWords ? .tail : .middle)
    }

    private func icon(_ field: ObjectInfo.Field) -> some View {
        icon(field, symbol: Self.fieldSymbol(field))
    }

    private func icon(_ field: ObjectInfo.Field, symbol: String?) -> some View {
        SwiftiumIcon(symbol ?? "circle").imageScale(.small).foregroundStyle(.secondary)
            .opacity(symbol == nil ? 0 : 1).frame(width: 16)
            .help(field.hidden ? "Hidden on the sheet" : "")
            .accessibilityLabel(field.hidden ? "Hidden" : "").accessibilityHidden(!field.hidden)
    }

    /// An empty value keeps its row height.
    private func value(_ field: ObjectInfo.Field, selectable: Bool = true) -> some View {
        selectableText(field.value.isEmpty ? "—" : field.value, selectable: selectable)
            .foregroundStyle(field.hidden ? .secondary : .primary).help(field.value)
    }

    @ViewBuilder private func selectableText(_ text: String, selectable: Bool) -> some View {
        if selectable { Text(text).textSelection(.enabled) } else { Text(text) }
    }

    @ViewBuilder private func links(_ info: ObjectInfo, full: Bool = false) -> some View {
        ForEach(Array(info.links.enumerated()), id: \.offset) { _, link in
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(link.name).foregroundStyle(.secondary).lineLimit(full ? nil : 1)
                ParameterLinkValue(link: link).lineLimit(full ? nil : 1).truncationMode(.middle)
            }.font(.footnote)
        }
    }

    private func none(_ text: String) -> some View { Text(text).font(.footnote).foregroundStyle(.secondary) }

    static func groupSymbol(_ group: String) -> String { SelectionBarFacts.groupSymbol(group) }
    static func secondTitle(_ kind: String) -> (title: String, symbol: String) { SelectionBarFacts.secondTitle(kind) }
    static func kindSymbol(_ kind: String) -> String { objectKindSymbol(kind) }
    nonisolated static func fieldSymbol(_ field: ObjectInfo.Field) -> String? { SelectionBarFacts.fieldSymbol(field) }
}

/// Q13: the selection bar's bottom-right actions (`EditorCommand.cluster`) in the package `CommandCluster` (ParalaXSwiftUI), built
/// per render from the commands and their context: state is read now, `run` captures the context.
extension ParalaXAction {
    @MainActor init(_ command: EditorCommand, _ context: CommandContext?) {
        self.init(id: command.id, title: command.title, label: command.label, icon: SwiftiumIcon(command.icon ?? "circle"),
                  isEnabled: command.isEnabled(context), isOn: command.isOn?(context), disabledReason: command.reason?(context),
                  subItems: command.items?.map { ParalaXAction($0, context) }, run: { command.run(context) })
    }
}

extension CommandCluster {
    @MainActor init(commands: [EditorCommand], context: CommandContext?, columns: Int = 3, narrow: Bool = false) {
        self.init(commands.map { ParalaXAction($0, context) }, columns: columns, narrow: narrow)
    }
}
