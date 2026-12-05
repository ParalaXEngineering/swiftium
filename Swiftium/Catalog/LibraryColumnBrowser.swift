import SwiftUI
import SwiftiumEditorLibrary

/// A Finder-like column browser over a flat list of library paths relative to a root (`tree`, in tree order, as `ComponentLibraryBrowser` lists
/// them; owner 2026-11-23): one pane per folder from the root down to the selected `folder` (its subfolders, then its libraries;
/// `ComponentLibraryBrowser.panes`), then the caller's `trailing` pane (the picker's items) once a library is selected. Selecting in a pane
/// rebuilds the panes to its right; they scroll sideways when they do not fit, the last one brought into view.
/// Keys: up/down move in a pane (the list selection), Right enters the next pane (its selected row, else its first; from a selected library the
/// trailing pane, `enterTrailing`), Left goes back one pane (the parent stays selected). Return is the sheet's default action.
/// `compact` shows one pane at a time with a Back button (iPad split). Users: the Change symbol / footprint picker, Duplicate's target library.
struct LibraryColumnBrowser<Trailing: View>: View {
    let tree: [String]
    /// The selected folder, relative ("" or nil = the root).
    @Binding var folder: String?
    /// The selected library (a path of `tree`, or `newRow`'s tag).
    @Binding var file: String?
    /// The root's name: the first pane's header.
    let rootName: String
    /// An extra row at the top of the deepest pane's libraries ("New library…"); choosing it puts its tag in `file`.
    let newRow: (title: String, tag: String)?
    let compact: Bool
    /// Row identifiers: `<idPrefix>-folder-<path>`, `-file-<path>`, `-new`, `-back`.
    let idPrefix: String
    /// Right arrow into the trailing pane: the caller selects its first row when it has none.
    let enterTrailing: () -> Void
    let trailing: () -> Trailing

    init(tree: [String], folder: Binding<String?>, file: Binding<String?>, rootName: String = "", newRow: (title: String, tag: String)? = nil,
         compact: Bool = false, idPrefix: String = "library-browser", enterTrailing: @escaping () -> Void = {}, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.tree = tree; _folder = folder; _file = file; self.rootName = rootName; self.newRow = newRow; self.compact = compact
        self.idPrefix = idPrefix; self.enterTrailing = enterTrailing; self.trailing = trailing
    }

    @FocusState private var focus: Int?
    private static var paneWidth: CGFloat { 200 }
    private static var trailingMinWidth: CGFloat { 300 }
    private var hasTrailing: Bool { Trailing.self != EmptyView.self }

    var body: some View {
        let panes = ComponentLibraryBrowser.visiblePanes(ComponentLibraryBrowser.panes(tree, folder: folder ?? ""))
        let showsTrailing = hasTrailing && file != nil
        if compact {
            VStack(alignment: .leading, spacing: 0) {
                // Back only to a pane that is shown: a dropped pane has no choice to make.
                if showsTrailing || panes.count > 1 {
                    Button { back(showsTrailing) } label: { Label(showsTrailing ? "Libraries" : "Back", systemImage: "chevron.left") }
                        .buttonStyle(.borderless).padding(8).accessibilityIdentifier("\(idPrefix)-back")
                    Divider()
                }
                if showsTrailing { trailing() } else { pane(panes.count - 1, panes) }
            }
        } else {
            GeometryReader { geometry in
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        HStack(spacing: 0) {
                            ForEach(panes.indices, id: \.self) { index in
                                pane(index, panes).frame(width: Self.paneWidth).id(index)
                                Divider()
                            }
                            if showsTrailing {
                                trailing()
                                    .focused($focus, equals: panes.count)
                                    .onKeyPress(.leftArrow) { focus = panes.count - 1; return .handled }
                                    .frame(width: max(Self.trailingMinWidth, geometry.size.width - CGFloat(panes.count) * (Self.paneWidth + 1)))
                                    .id(panes.count)
                            }
                        }.frame(height: geometry.size.height)
                    }
                    .onChange(of: panes.count + (showsTrailing ? 1 : 0), initial: true) { _, count in
                        withAnimation { proxy.scrollTo(count - 1, anchor: .trailing) }
                    }
                }
            }
        }
    }

    /// Pane `index`: the folder's subfolders (a chevron), the new row on the deepest pane, its libraries; the selected row is the next pane's
    /// folder, or on the deepest pane the selected library.
    private func pane(_ index: Int, _ panes: [ComponentLibraryBrowser.Pane]) -> some View {
        let pane = panes[index], deepest = index == panes.count - 1
        let selected = deepest ? file : panes[index + 1].folder
        let empty = pane.folders.isEmpty && pane.files.isEmpty && (newRow == nil || !deepest)
        return List(selection: Binding(get: { selected }, set: { choose($0, in: pane) })) {
            Section {
                ForEach(pane.folders, id: \.self) { sub in
                    HStack {
                        Label(Self.name(sub), systemImage: "folder").lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }.tag(sub).accessibilityIdentifier("\(idPrefix)-folder-\(sub)")
                }
                if deepest, let newRow {
                    Label(newRow.title, systemImage: "plus").tag(newRow.tag).accessibilityIdentifier("\(idPrefix)-new")
                }
                ForEach(pane.files, id: \.self) { path in
                    Label(Self.name(path), systemImage: "doc").lineLimit(1).truncationMode(.middle)
                        .tag(path).accessibilityIdentifier("\(idPrefix)-file-\(path)")
                }
            } header: {
                Text(pane.folder.isEmpty ? rootName : Self.name(pane.folder)).lineLimit(1).truncationMode(.middle)
            }
        }
        .listStyle(.plain)
        .overlay { if empty { Text("No libraries").font(.callout).foregroundStyle(.secondary) } }
        .focused($focus, equals: index)
        .onKeyPress(.rightArrow) { enter(index + 1, panes) }
        .onKeyPress(.leftArrow) {
            guard index > 0 else { return .ignored }
            focus = index - 1; return .handled
        }
    }

    /// A row of `pane` chosen: a subfolder opens its pane, a library (or the new row) selects it in the pane's folder.
    private func choose(_ value: String?, in pane: ComponentLibraryBrowser.Pane) {
        guard let value else { return }
        if pane.folders.contains(value) {
            folder = value
            if file != nil { file = nil }
        } else {
            if (folder ?? "") != pane.folder { folder = pane.folder }
            file = value
        }
    }
    /// Right arrow into pane `next`: its selected row, else its first; past the deepest pane the trailing one, once a library is selected.
    private func enter(_ next: Int, _ panes: [ComponentLibraryBrowser.Pane]) -> KeyPress.Result {
        guard next < panes.count else {
            guard hasTrailing, file != nil else { return .ignored }
            focus = next; enterTrailing(); return .handled
        }
        focus = next
        let pane = panes[next]
        if next == panes.count - 1, file == nil, let first = pane.folders.first ?? pane.files.first ?? newRow?.tag { choose(first, in: pane) }
        return .handled
    }
    /// Compact Back: from the trailing pane to the libraries, else to the parent folder.
    private func back(_ fromTrailing: Bool) {
        if fromTrailing { file = nil; return }
        folder = ComponentLibraryBrowser.parent(folder ?? ""); file = nil
    }
    private static func name(_ path: String) -> String { path.split(separator: "/").last.map(String.init) ?? path }
}

extension LibraryColumnBrowser where Trailing == EmptyView {
    /// The browser alone (Duplicate's target library): no trailing pane.
    init(tree: [String], folder: Binding<String?>, file: Binding<String?>, rootName: String = "", newRow: (title: String, tag: String)? = nil,
         compact: Bool = false, idPrefix: String = "library-browser") {
        self.init(tree: tree, folder: folder, file: file, rootName: rootName, newRow: newRow, compact: compact, idPrefix: idPrefix, trailing: { EmptyView() })
    }
}
