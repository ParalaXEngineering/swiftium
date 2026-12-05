import Foundation
import SwiftiumEditorLibrary
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditor
import SwiftiumEditorWorkspace

/// The command table never resolves bookmarks while it is built or evaluated (perf-review F1).
@MainActor @Suite struct RecentDocumentsCacheTests {
    private func files(_ count: Int) throws -> (URL, [URL]) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "rc-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let urls = try (0..<count).map { index -> URL in
            let url = folder.appending(path: "File\(index).SchDoc")
            try Data("x".utf8).write(to: url)
            return url
        }
        return (folder, urls)
    }
    private var recentIDs: [String] { EditorCommand.all.filter { $0.submenu == "Open Recent" }.map(\.id) }

    #if DEBUG  // reads RecentDocuments.resolutions, which exists only in Debug
    @Test(.isolatedSettings) func evaluatingTheTableResolvesEachBookmarkAtMostOncePerRefresh() throws {
        let (folder, urls) = try files(3)
        defer { try? FileManager.default.removeItem(at: folder) }
        for url in urls { RecentDocuments.remember(url, name: url.lastPathComponent, kind: .document) }
        RecentDocuments.resolutions = 0
        let start = ContinuousClock.now
        var count = 0
        for _ in 0..<100 { count = EditorCommand.all.count }
        #expect(RecentDocuments.resolutions <= 3 && count > 3)
        RecentDocuments.resolutions = 0
        let timed = ContinuousClock.now
        for _ in 0..<1000 { _ = EditorCommand.all }
        print("commands.all x1000 with 3 recent entries: \(ContinuousClock.now - timed) (first 100: \(timed - start))")
        #expect(RecentDocuments.resolutions == 0)
        RecentDocuments.clear()
    }
    #endif

    @Test(.isolatedSettings) func activationRefreshFlipsAVanishedFileAndRememberRemoveChangeTheTable() throws {
        let (folder, urls) = try files(3)
        defer { try? FileManager.default.removeItem(at: folder) }
        for url in urls { RecentDocuments.remember(url, name: url.lastPathComponent, kind: .document) }
        let gone = try #require(RecentDocuments.entries.first { $0.name == "File1.SchDoc" })
        #expect(gone.title == "File1.SchDoc" && !recentIDs.contains("recent-remove:" + gone.id))
        try FileManager.default.removeItem(at: urls[1])
        #expect(gone.title == "File1.SchDoc")
        RecentDocuments.refresh()
        #expect(gone.title == "File1.SchDoc (not found)" && recentIDs.contains("recent-remove:" + gone.id))
        RecentDocuments.remove(gone)
        #expect(!recentIDs.contains("recent-open:" + gone.id) && recentIDs.filter { $0.hasPrefix("recent-open:") }.count == 2)
        try Data("x".utf8).write(to: urls[1])  // a bookmark needs an existing file
        RecentDocuments.remember(urls[1], name: "Back", kind: .document)
        #expect(recentIDs.filter { $0.hasPrefix("recent-open:") }.count == 3)
        RecentDocuments.clear()
        #expect(recentIDs == ["recent-clear"])
    }

    #if DEBUG  // reads EditorCommand.tableBuilds, which exists only in Debug
    @Test(.isolatedSettings) func tableIsReusedAndRebuiltOnlyWhenItsInputsChange() throws {
        let (folder, urls) = try files(2)
        defer { try? FileManager.default.removeItem(at: folder) }
        RecentDocuments.remember(urls[0], name: "A", kind: .document)
        _ = EditorCommand.all
        let base = EditorCommand.tableBuilds
        for _ in 0..<10 { _ = EditorCommand.all; _ = EditorCommand.command("undo") }
        #expect(EditorCommand.tableBuilds == base)
        RecentDocuments.remember(urls[1], name: "B", kind: .document); _ = EditorCommand.all
        #expect(EditorCommand.tableBuilds == base + 1)
        RecentDocuments.refresh(); _ = EditorCommand.all
        #expect(EditorCommand.tableBuilds == base + 2)
        let unit = LengthUnit.mil, original = GridPresets.shared[unit]
        #expect(GridPresets.shared.set(3.5, unit)); _ = EditorCommand.all
        #expect(EditorCommand.tableBuilds == base + 3)
        GridPresets.shared.remove(at: original.count, unit)
        RecentDocuments.clear()
    }
    #endif

    @Test(.isolatedSettings) func refreshOnAnEmptyStoreDropsStaleEntries() throws {
        let (folder, urls) = try files(1)
        defer { try? FileManager.default.removeItem(at: folder) }
        RecentDocuments.remember(urls[0], name: "A", kind: .document)
        #expect(RecentDocuments.entries.count == 1)
        EditorSettings.store.removeObject(forKey: RecentDocuments.key)
        RecentDocuments.refresh()
        #expect(RecentDocuments.entries.isEmpty)
    }

    @Test(.isolatedSettings) func cachedTableKeepsTheConcatenationOrder() throws {
        let (folder, urls) = try files(2)
        defer { try? FileManager.default.removeItem(at: folder) }
        for url in urls { RecentDocuments.remember(url, name: url.lastPathComponent, kind: .document) }
        let ids = EditorCommand.all.map(\.id)
        #expect(ids == EditorCommand.all.map(\.id))
        #expect(ids.first == "new-sheet")
        let open = ids.firstIndex { $0.hasPrefix("recent-open:") }!, clear = ids.firstIndex(of: "recent-clear")!
        #expect(open < clear && ids.firstIndex(of: "grantSaveFolder")! < open && ids.firstIndex(of: "undo")! > clear)
        #expect(ids.firstIndex(of: "arrange.alignLeft") ?? clear + 1 > clear && ids.firstIndex(of: "gridEditor")! > clear)
        RecentDocuments.clear()
    }

    @Test(.isolatedSettings) func aLaunchWithFileArgumentsNeverWritesRecents() async throws {
        let (folder, urls) = try files(1)
        defer { try? FileManager.default.removeItem(at: folder) }
        BoardViewModel.$launchOpensFilesOverride.withValue(true) {
            RecentDocuments.remember(urls[0], name: "File0.SchDoc", kind: .document)
        }
        #expect(EditorSettings.store.data(forKey: RecentDocuments.key) == nil)
    }
}
