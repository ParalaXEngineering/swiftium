import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditorLibrary
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession

/// Change symbol / footprint (plan "Symbol, footprint, documents and supplier links"; owner 2026-11-23 column browser): a Finder-like column
/// browser of the granted library folder (one pane per folder depth, the libraries, the items with the check line of each against the record),
/// the preview, facts and Use on the right. Use commits the selected item and closes; Cancel closes. Logic in `ComponentPicker` (the model).
struct ComponentPickerSheet: View {
    @Bindable var picker: ComponentPicker
    /// The slot's current item (marked "current"), nil when the slot is gone.
    let current: ComponentDetail.Slot?
    /// The slot's item when there is no `current` (a draft's field).
    var now: String?
    let close: () -> Void
    @State private var selection: ComponentPicker.Candidate.ID?

    var body: some View {
        let isSymbol = picker.kind == .symbol
        let chosen = picker.candidate(selection)
        let subtitle = (current?.item ?? now).map { item in "Now: " + item + (current?.library.map { " · " + $0 } ?? "") } ?? "Nothing linked"
        ModalShell(icon: isSymbol ? "sw.library-symbol" : "sw.library-footprint", subtitle: subtitle) {
            Text(isSymbol ? "Change Symbol" : picker.slot <= 1 ? "Change Footprint" : "Change Footprint \(picker.slot)")
        } trailing: {
            HStack(spacing: 8) {
                if picker.isListing || picker.isChecking { ProgressView().controlSize(.small).accessibilityLabel(picker.isListing ? "Listing libraries" : "Checking candidates") }
                ComponentPickerSearch(picker: picker).frame(minWidth: 140, idealWidth: 260, maxWidth: 260)
            }
        } content: {
            ComponentExplorer(picker: picker, current: current, selection: $selection, close: close) {
                Button { if let chosen { Task { await picker.pick(chosen) } } } label: {
                    Text(chosen.map { "Use " + $0.item } ?? "Use").lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity)
                }
                .buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction).disabled(chosen == nil || chosen?.issue != nil).accessibilityIdentifier("component-picker-use")
            }
        } footer: {
            // The picker stays open on the copy: its library is listed again, the copy selected and drawn.
            DuplicateLibraryItemButton(entry: picker.entry(selection), resolver: picker.libraryResolver, reveal: false) { file, item in
                if let id = await picker.reveal(file: file, item: item) { selection = id }
            }.buttonStyle(ModalButtonStyle(prominent: false))
            Text("↑↓ move · ←→ columns · ↩ use · esc cancel").font(.caption).foregroundStyle(.tertiary).lineLimit(1).layoutPriority(-1)
            Spacer(minLength: 8)
            Button("Cancel", action: close).buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction).accessibilityIdentifier("component-picker-cancel")
        }
        .modalSizing(ModalLayout(minSize: CGSize(width: 760, height: 520), maxWidth: 1280))
        .accessibilityIdentifier("component-picker")
    }
}

/// The picker's search over the selected library's items (name or description); the sheets put it in their header.
struct ComponentPickerSearch: View {
    @Bindable var picker: ComponentPicker
    var body: some View {
        TextField("Search by name or description", text: $picker.query).textFieldStyle(.roundedBorder).accessibilityIdentifier("component-picker-search")
    }
}

/// The picker's body: the column browser (`LibraryColumnBrowser`: folder panes, libraries, then the items pane) with the walk's issue under it,
/// and on the right the selected item's preview (with Edit), facts and the host's `action` (the sheet's Use). Under 760 pt wide the browser
/// shows one pane at a time and the preview goes under it. Selection is the system list selection: arrows move, Return runs the sheet's Use.
struct ComponentExplorer<Action: View>: View {
    let picker: ComponentPicker
    let current: ComponentDetail.Slot?
    @Binding var selection: ComponentPicker.Candidate.ID?
    /// Closes the sheet before the preview's Edit opens the library.
    let close: () -> Void
    let action: Action

    init(picker: ComponentPicker, current: ComponentDetail.Slot?, selection: Binding<ComponentPicker.Candidate.ID?>, close: @escaping () -> Void = {},
         @ViewBuilder action: () -> Action) {
        self.picker = picker; self.current = current; _selection = selection; self.close = close; self.action = action()
    }

    var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 760
            if compact {
                VStack(spacing: 0) {
                    browser(compact: true)
                    if selection != nil {
                        Divider()
                        ComponentPickerInspector(picker: picker, selection: selection, previewHeight: 120, close: close, action: action).frame(height: 260)
                    }
                }
            } else {
                HStack(spacing: 0) {
                    browser(compact: false)
                    Divider()
                    ComponentPickerInspector(picker: picker, selection: selection, previewHeight: 240, close: close, action: action).frame(width: 300)
                }
            }
        }
        .onChange(of: selection, initial: true) { _, id in picker.showPreview(id) }
        // Another folder or library lists other items: the old selection (preview, Duplicate) must not outlive it.
        .onChange(of: picker.file) { _, _ in selection = nil }
        // On open (and on a library change with nothing selected) the slot's current item is selected when the library lists it.
        .onChange(of: picker.isListing, initial: true) { _, listing in
            if !listing, selection == nil, let current, let found = picker.candidates.first(where: { ComponentPickerItems.isCurrent($0, current) }) { selection = found.id }
        }
    }

    @ViewBuilder private func browser(compact: Bool) -> some View {
        VStack(spacing: 0) {
            if picker.tree.isEmpty {
                if picker.isListing { ProgressView("Listing libraries…").frame(maxWidth: .infinity, maxHeight: .infinity) }
                else { ContentUnavailableView("No Libraries", systemImage: "folder", description: Text("Grant the library folder to browse its libraries.")) }
            } else {
                LibraryColumnBrowser(tree: picker.tree,
                                     folder: Binding(get: { picker.folder }, set: { if let folder = $0 { picker.select(folder: folder) } }),
                                     file: Binding(get: { picker.file }, set: { file in
                                         if let file { picker.select(file: file) } else if let folder = picker.folder { picker.select(folder: folder) }
                                     }),
                                     rootName: picker.rootName, compact: compact, idPrefix: "component-picker",
                                     enterTrailing: { if selection == nil { selection = picker.visible.first?.id } }) {
                    ComponentPickerItems(picker: picker, current: current, selection: $selection)
                }
            }
            // A walk or resolution bound reached (the folder is listed in part, the current item not found by name).
            if let issue = picker.issue {
                Divider()
                Label(issue, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(8).accessibilityIdentifier("component-picker-issue")
            }
        }
    }
}

extension ComponentExplorer where Action == EmptyView {
    /// The explorer without a host action (6b's sheet has its own Use).
    init(picker: ComponentPicker, current: ComponentDetail.Slot?, selection: Binding<ComponentPicker.Candidate.ID?>, close: @escaping () -> Void = {}) {
        self.init(picker: picker, current: current, selection: selection, close: close) { EmptyView() }
    }
}

/// The items pane: the selected library's items with their check marks and Show more; its own view so a check result redraws only this pane.
private struct ComponentPickerItems: View {
    let picker: ComponentPicker
    let current: ComponentDetail.Slot?
    @Binding var selection: ComponentPicker.Candidate.ID?

    var body: some View {
        let visible = picker.visible
        let empty = picker.isListing ? "Listing the library…"
            : picker.listError.map { "The library could not be read: \($0)" } ?? (!picker.query.isEmpty ? "Nothing matches the search." : "This library holds none.")
        if visible.isEmpty {
            if picker.isListing { ProgressView(empty).frame(maxWidth: .infinity, maxHeight: .infinity) }
            else { ContentUnavailableView("No Items", systemImage: "magnifyingglass", description: Text(empty)) }
        } else {
            List(selection: $selection) {
                Section {
                    ForEach(visible) { candidate in item(candidate) }
                    if picker.hasMore {
                        Button("Show \(min(ComponentPicker.pageSize, picker.matchingCount - visible.count)) more") { picker.showMore() }
                            .buttonStyle(.borderless).font(.callout).selectionDisabled().accessibilityIdentifier("component-picker-more")
                    }
                } header: {
                    HStack {
                        Text(picker.file.map { $0.split(separator: "/").last.map(String.init) ?? $0 } ?? "Library").lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(picker.hasMore || !picker.query.isEmpty ? "\(visible.count) of \(picker.matchingCount)" : visible.count == 1 ? "1 item" : "\(visible.count) items")
                            .font(.caption).monospacedDigit()
                    }.foregroundStyle(.secondary)
                }
            }.listStyle(.plain)
        }
    }

    /// The slot's current item: same item, and the same stored library path or file name.
    static func isCurrent(_ candidate: ComponentPicker.Candidate, _ slot: ComponentDetail.Slot) -> Bool {
        slot.item?.lowercased() == candidate.item.lowercased() && (slot.library?.lowercased() == candidate.path.lowercased()
            || slot.entry?.source.lastPathComponent.lowercased() == candidate.path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last?.lowercased())
    }

    private func item(_ candidate: ComponentPicker.Candidate) -> some View {
        let isCurrent = current.map { Self.isCurrent(candidate, $0) } ?? false
        let result = picker.results[candidate.id]
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    (Text(candidate.item).fontWeight(.medium) + Text(candidate.description.isEmpty ? "" : "  " + candidate.description).foregroundStyle(.secondary))
                        .lineLimit(1).truncationMode(.tail)
                    if isCurrent {
                        Text("current").font(.caption2.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
                    }
                }
                if let issue = candidate.issue { Label(issue, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange).lineLimit(1) }
            }
            Spacer(minLength: 4)
            if let result { CheckMark(passes: result.passes, of: result.of) } else if picker.isChecking { Text("…").font(.caption).foregroundStyle(.tertiary) }
        }
        .tag(candidate.id)
        .accessibilityElement(children: .combine)
        .accessibilityLabel([candidate.item, isCurrent ? "current" : nil, candidate.issue, result?.line].compactMap { $0 }.joined(separator: ", "))
        .accessibilityIdentifier("component-picker-row-" + candidate.item)
    }
}

/// The right column: the selected item's drawing (`component-picker-preview`, the shared preview with Edit), what it is, where it lives and how
/// it checks, then the host's action.
private struct ComponentPickerInspector<Action: View>: View {
    let picker: ComponentPicker
    let selection: ComponentPicker.Candidate.ID?
    let previewHeight: CGFloat
    let close: () -> Void
    let action: Action

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            LibraryItemPreview(picker.preview, placeholder: selection == nil ? "Select an item to preview it" : "No preview", done: close)
                .accessibilityLabel("Preview").accessibilityIdentifier("component-picker-preview").frame(height: previewHeight)
            if let candidate = picker.candidate(selection) {
                let result = picker.results[candidate.id]
                Text(candidate.item).font(.title3.weight(.semibold)).lineLimit(1)
                Text(candidate.path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).joined(separator: " › ")).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle)
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 3) {
                    if let issue = candidate.issue { fact("Issue", Text(issue).foregroundStyle(.orange)) }
                    if let result {
                        let passes = result.passes == result.of
                        fact("Check", Text(passes ? "\u{2713} passes \(result.passes) of \(result.of) record\(result.of == 1 ? "" : "s")" : "\u{2715} " + result.line).foregroundStyle(passes ? .green : .red))
                        // The single-record line names the pins ("8 pins fit the footprint"); several records only count passes.
                        if passes, !result.line.hasPrefix("passes") { fact(picker.kind == .symbol ? "Pins" : "Pads", Text(result.line)) }
                    } else if picker.isChecking { fact("Check", Text("Checking…").foregroundStyle(.secondary)) }
                    if !candidate.description.isEmpty { fact("Description", Text(candidate.description)) }
                }.font(.caption)
            } else {
                Text("Select an item to see where it lives and how it checks.").font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            action
        }.padding(12)
    }
    private func fact(_ key: String, _ value: Text) -> some View {
        GridRow { Text(key).foregroundStyle(.secondary).gridColumnAlignment(.leading); value.lineLimit(3) }
    }
}

/// A row's trailing check, "✓ 3/3" green or "✕ 1/3" red; plain on a selected row's highlight.
private struct CheckMark: View {
    let passes, of: Int
    @Environment(\.backgroundProminence) private var prominence
    var body: some View {
        Text((passes == of ? "✓ " : "✕ ") + "\(passes)/\(of)").font(.caption.monospacedDigit())
            .foregroundStyle(prominence == .increased ? AnyShapeStyle(.secondary) : AnyShapeStyle(passes == of ? Color.green : Color.red))
    }
}
