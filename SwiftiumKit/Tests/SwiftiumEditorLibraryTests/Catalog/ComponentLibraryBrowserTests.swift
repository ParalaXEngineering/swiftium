import Foundation
import Testing
import SwiftiumModel
import SwiftiumSession
@testable import SwiftiumEditorLibrary

@Suite struct ComponentLibraryBrowserTests {
    /// Libraries of the kind come back relative and in tree order; History and other kinds are skipped; folders and stored paths follow.
    @Test func listsLibrariesOfTheKindAndTheirFolders() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "browser-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for path in ["a.SchLib", "b/c.SchLib", "b/d.PcbLib", "History/x.SchLib", "b/e.IntLib"] {
            let url = root.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
        let files = ComponentLibraryBrowser.files(under: root, kind: .symbol)
        #expect(files == ["a.SchLib", "b/c.SchLib", "b/e.IntLib"])
        #expect(ComponentLibraryBrowser.folders(files) == ["", "b"])
        #expect(ComponentLibraryBrowser.files(files, in: "b") == ["b/c.SchLib", "b/e.IntLib"])
        #expect(ComponentLibraryBrowser.storedPath("b/c.SchLib", like: "x\\y.SchLib") == "b\\c.SchLib")
        // The walk's bound is the resolver index's; reaching it is reported (the picker shows an issue).
        #expect(ComponentLibraryBrowser.walk(under: root, kind: .symbol, limit: 2).truncated && !ComponentLibraryBrowser.walk(under: root, kind: .symbol).truncated)
        #expect(CatalogReferenceResolver.Limits().indexedEntries == CatalogReferenceResolver.Limits.folderEntries)
    }

    /// The column browser's panes: one per folder from the root down to the selected one, each its subfolders then its libraries in tree order.
    @Test func columnPanesFollowTheSelectedFolder() {
        typealias Pane = ComponentLibraryBrowser.Pane
        let tree = ["root.SchLib", "A/a.SchLib", "A/B/C/deep.SchLib", "A/B/b.SchLib", "A/D/d.SchLib", "E/e.SchLib"]
        // Root files beside the root's subfolders; A has both subfolders and a library.
        #expect(ComponentLibraryBrowser.panes(tree, folder: "") == [Pane(folder: "", folders: ["A", "E"], files: ["root.SchLib"])])
        #expect(ComponentLibraryBrowser.panes(tree, folder: "A") == [Pane(folder: "", folders: ["A", "E"], files: ["root.SchLib"]),
                                                                     Pane(folder: "A", folders: ["A/B", "A/D"], files: ["A/a.SchLib"])])
        // Three deep: the leaf C adds a pane of libraries only; a sibling (D) replaces B's panes.
        let deep = ComponentLibraryBrowser.panes(tree, folder: "A/B/C")
        #expect(deep.map(\.folder) == ["", "A", "A/B", "A/B/C"])
        #expect(deep[2] == Pane(folder: "A/B", folders: ["A/B/C"], files: ["A/B/b.SchLib"]) && deep[3] == Pane(folder: "A/B/C", folders: [], files: ["A/B/C/deep.SchLib"]))
        #expect(ComponentLibraryBrowser.panes(tree, folder: "A/D").map(\.folder) == ["", "A", "A/D"])
        #expect(ComponentLibraryBrowser.panes(tree, folder: "E").last == Pane(folder: "E", folders: [], files: ["E/e.SchLib"]))
        // A folder name that prefixes another ("A" and "AB") does not mix them.
        #expect(ComponentLibraryBrowser.panes(["A/x.SchLib", "AB/y.SchLib"], folder: "A").last == Pane(folder: "A", folders: [], files: ["A/x.SchLib"]))
        #expect(ComponentLibraryBrowser.panes([], folder: "") == [Pane(folder: "", folders: [], files: [])])
    }

    /// A root holding one folder and no library is not shown as a pane (no blank first column); several folders or a library keep it.
    @Test func visiblePanesStartAtTheOnlyFolder() {
        func folders(_ tree: [String], _ folder: String) -> [String] {
            ComponentLibraryBrowser.visiblePanes(ComponentLibraryBrowser.panes(tree, folder: folder)).map(\.folder)
        }
        let only = ["Symbols/Connectors/c.SchLib", "Symbols/Passives/p.SchLib", "Symbols/s.SchLib"]
        #expect(folders(only, "") == [""])
        #expect(folders(only, "Symbols") == ["Symbols"])
        #expect(folders(only, "Symbols/Connectors") == ["Symbols", "Symbols/Connectors"])
        #expect(folders(["A/a.SchLib", "B/b.SchLib"], "A") == ["", "A"])
        #expect(folders(["root.SchLib", "A/a.SchLib"], "A") == ["", "A"])
        #expect(folders([], "") == [""])
    }
}
