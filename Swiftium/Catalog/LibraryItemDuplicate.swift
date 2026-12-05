import ParalaXSwiftUI
import SwiftUI
import SwiftiumEditorLibrary
import SwiftiumModel
import SwiftiumSession
import UniformTypeIdentifiers

/// The shell's Duplicate: entry, name, description, target library, access, reveal (the library tab comes forward on the copy); returns the
/// copy's final name (" Copy" added on a clash).
typealias DuplicateLibraryItemAction = @MainActor (CatalogLibraryEntry, String, String, URL, URL, Bool) async throws -> String

/// Plain keys: `@Entry` warns that a stored closure is never equal, which these handlers accept (the shell sets them once).
private struct DuplicateLibraryItemKey: EnvironmentKey {
    static let defaultValue: DuplicateLibraryItemAction? = nil
}
private struct EditLibraryItemKey: EnvironmentKey {
    static let defaultValue: (@MainActor (CatalogLibraryEntry) -> Void)? = nil
}

extension EnvironmentValues {
    /// Duplicate (POC 2026-11-22): the shell's `BoardViewModel.duplicateLibraryItem(entry, named:, description:, into:, access:, reveal:)`; nil hides the button.
    var duplicateLibraryItem: DuplicateLibraryItemAction? {
        get { self[DuplicateLibraryItemKey.self] } set { self[DuplicateLibraryItemKey.self] = newValue }
    }
    /// Edit (POC 2026-11-22): the shell's `BoardViewModel.editOriginalLibrary`; nil hides the button.
    var editLibraryItem: (@MainActor (CatalogLibraryEntry) -> Void)? {
        get { self[EditLibraryItemKey.self] } set { self[EditLibraryItemKey.self] = newValue }
    }
}

/// Edit: the library tab opens on the item (an IntLib's embedded item: its embedded library; an item with an issue cannot be edited). `done` runs first (the picker closes).
struct EditLibraryItemButton: View {
    let entry: CatalogLibraryEntry?
    var done: () -> Void = {}
    /// The cards: a pencil, the text kept as tooltip and accessibility label.
    var iconOnly = false
    @Environment(\.editLibraryItem) private var edit

    var body: some View {
        if let edit {
            Button { if let entry { done(); edit(entry) } } label: { Label("Edit", systemImage: "pencil").iconOnly(iconOnly) }
                .disabled(entry == nil || entry?.issue != nil)
                .help("Open this item in its library").accessibilityIdentifier("library-item-edit")
        }
    }
}

/// Duplicate… for a catalog symbol or footprint: the sheet shows the item, asks the new name and description and the library inside the library
/// folder (an existing one or a new one; no `resolver`: the sheet asks for the folder). `reveal`: the library tab opens on the copy; else
/// `done(file, item)` gets the library (relative to the library folder) and the copy's final name (the picker lists and selects it).
struct DuplicateLibraryItemButton: View {
    let entry: CatalogLibraryEntry?
    let resolver: CatalogReferenceResolver?
    var reveal = true
    var done: @MainActor (String, String) async -> Void = { _, _ in }
    var iconOnly = false
    @Environment(\.duplicateLibraryItem) private var duplicate
    @State private var showing = false

    var body: some View {
        if let duplicate {
            Button { showing = true } label: { Label("Duplicate…", systemImage: "plus.square.on.square").iconOnly(iconOnly) }.disabled(entry == nil)
                .help("Copy this item into a library and edit the copy").accessibilityIdentifier("library-item-duplicate")
                .sheet(isPresented: $showing) {
                    if let entry { DuplicateLibraryItemSheet(entry: entry, resolver: resolver, reveal: reveal, duplicate: duplicate, done: done) }
                }
        }
    }
}

struct DuplicateLibraryItemSheet: View {
    let entry: CatalogLibraryEntry
    let resolver: CatalogReferenceResolver?
    let reveal: Bool
    let duplicate: DuplicateLibraryItemAction
    let done: @MainActor (String, String) async -> Void
    /// The library row that makes a new library.
    private static let newLibrary = "\u{0}new"
    @Environment(\.dismiss) private var dismiss
    @State private var preview = CatalogPreviewViewer()
    @State private var name = ""
    @State private var description = ""
    @State private var fileName = ""
    @State private var root: URL?
    /// The libraries of the kind under the library folder, relative to it (`ComponentLibraryBrowser`, IntLibs left out).
    @State private var tree: [String] = []
    @State private var folder: String?
    @State private var file: String?
    @State private var busy = false
    @State private var error: String?
    /// No `resolver` (no library folder granted): the folder the owner picks here, held while the sheet shows.
    @State private var choosingFolder = false
    @State private var scoped: URL?

    private var isSymbol: Bool { entry.kind == .symbol }
    private var ext: String { isSymbol ? "SchLib" : "PcbLib" }
    /// The chosen library relative to the library folder, and whether it is new; nil until a library (or a new library's name) is given.
    private var target: (file: String, new: Bool)? {
        guard let folder, let file else { return nil }
        guard file == Self.newLibrary else { return (file, false) }
        guard let leaf = LibraryFile.newLibraryLeaf(fileName, ext: ext) else { return nil }
        return (folder.isEmpty ? leaf : folder + "/" + leaf, true)
    }
    private var exists: Bool {
        guard let root, let target, target.new else { return false }
        let path = root.appending(path: target.file).standardizedFileURL.path
        return tree.contains { root.appending(path: $0).standardizedFileURL.path.caseInsensitiveCompare(path) == .orderedSame }
    }

    var body: some View {
        ModalShell(icon: isSymbol ? "sw.library-symbol" : "sw.library-footprint", subtitle: "From \(entry.name) · \(entry.source.lastPathComponent)") {
            Text(isSymbol ? "Duplicate Symbol" : "Duplicate Footprint")
        } trailing: {
            if busy { ProgressView().controlSize(.small).accessibilityLabel("Duplicating") }
        } content: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 12) {
                    // No Edit here: the sheet may sit over the Change picker, which would stay open over the library tab.
                    LibraryItemPreview(preview, edits: false)
                        .frame(width: 220, height: 150).accessibilityLabel("Preview").accessibilityIdentifier("library-duplicate-preview")
                    VStack(alignment: .leading, spacing: 8) {
                        TextField("Name", text: $name).textFieldStyle(.roundedBorder).accessibilityIdentifier("library-duplicate-name")
                        TextField("Description", text: $description).textFieldStyle(.roundedBorder).accessibilityIdentifier("library-duplicate-description")
                    }
                }
                HStack {
                    Text("Save in").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    if resolver == nil {
                        Spacer()
                        Text(root?.lastPathComponent ?? "No library folder").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Button("Choose Library Folder…") { choosingFolder = true }.controlSize(.small).accessibilityIdentifier("library-duplicate-choose")
                    }
                }
                LibraryColumnBrowser(tree: tree, folder: $folder, file: $file, rootName: root?.lastPathComponent ?? "Library folder",
                                     newRow: ("New library…", Self.newLibrary), idPrefix: "library-duplicate")
                .frame(height: 200)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator, lineWidth: 0.5))
                if file == Self.newLibrary {
                    TextField("New library name", text: $fileName).textFieldStyle(.roundedBorder).accessibilityIdentifier("library-duplicate-file")
                    if exists { Text("A library with this name is already in the folder: choose it in the list.").font(.caption).foregroundStyle(.orange) }
                    else if !fileName.isEmpty, LibraryFile.newLibraryLeaf(fileName, ext: ext) == nil { Text("Enter a plain file name.").font(.caption).foregroundStyle(.orange) }
                }
                if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            }.padding(14).disabled(busy)
        } footer: {
            Spacer(minLength: 8)
            Button("Cancel") { dismiss() }.buttonStyle(ModalButtonStyle(prominent: false)).keyboardShortcut(.cancelAction).disabled(busy)
            Button("Duplicate") { Task { await run() } }.buttonStyle(ModalButtonStyle(prominent: true)).keyboardShortcut(.defaultAction)
                .disabled(busy || root == nil || target == nil || exists || name.trimmingCharacters(in: .whitespaces).isEmpty).accessibilityIdentifier("library-duplicate-confirm")
        }
        // ModalLayout is never under 88 % of the window high, so no modalSizing: the height follows the content (ponytail: width fixed at 660: three 201 pt panes and the padding, Symbols / library folder / Connectors, without scrolling).
        .frame(minWidth: 560, idealWidth: 660)
        .interactiveDismissDisabled(busy)
        // The browser sets a chosen library together with its folder (kept); a folder choice clears the file: the new row.
        .onChange(of: folder) { if file == nil { file = Self.newLibrary } }
        .task {
            name = entry.name + " copy"; description = entry.description; fileName = entry.name + " copy"
            if let resolver { await load(resolver) }
        }
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            do {
                let url = try result.get()
                scoped?.stopAccessingSecurityScopedResource()
                scoped = url.startAccessingSecurityScopedResource() ? url : nil
                let resolver = try CatalogReferenceResolver(root: url)
                error = nil; Task { await load(resolver) }
            } catch { self.error = String(describing: error) }
        }
        .onDisappear { preview.cancel(); scoped?.stopAccessingSecurityScopedResource() }
    }

    /// The source's preview and the libraries of the kind under `resolver`'s folder.
    private func load(_ resolver: CatalogReferenceResolver) async {
        preview.load(entry, resolver: resolver)
        let root = await resolver.root, kind = entry.kind, ext = ext.lowercased()
        tree = await Task.detached { ComponentLibraryBrowser.files(under: root, kind: kind).filter { $0.lowercased().hasSuffix("." + ext) } }.value
        self.root = root
        // The source's own folder first, else the library folder itself.
        let parent = ComponentLibraryBrowser.parent(ComponentLibraryBrowser.relative(entry.source, to: root))
        folder = ComponentLibraryBrowser.folders(tree).contains(parent) ? parent : ""
        // A new library folder grant starts on "New library…": a library chosen under the old root must not stay selected.
        file = Self.newLibrary
    }

    private func run() async {
        guard let root, let target else { return }
        busy = true; defer { busy = false }
        let name = name.trimmingCharacters(in: .whitespaces)
        do {
            let copied = try await duplicate(entry, name, description, root.appending(path: target.file), root, reveal)
            dismiss(); await done(target.file, copied)
        } catch { self.error = String(describing: error) }
    }
}

private extension View {
    /// Icon only on the cards; everywhere else the button keeps its text.
    @ViewBuilder func iconOnly(_ on: Bool) -> some View {
        if on { labelStyle(.iconOnly) } else { labelStyle(.automatic) }
    }
}
