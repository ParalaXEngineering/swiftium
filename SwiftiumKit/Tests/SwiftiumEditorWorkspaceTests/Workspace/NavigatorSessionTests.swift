import CoreGraphics
import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
import Testing
import SwiftiumSession
import SwiftiumTestSupport
import SwiftiumEditorWorkspace

// Editor-ux F1 (one search field), Open Recent and F9 (navigator rows after lone libraries and a project).

/// A project folder (P.PrjPcb with B.PcbDoc) holding a generated PcbLib and SchLib the project does not reference.
private func folderWithLibraries() throws -> (folder: URL, project: URL, pcbLib: URL, schLib: URL) {
    let (folder, _) = try pcbProject(oneTrackBoard())
    let pcbLib = folder.appending(path: "Generated.PcbLib"), schLib = folder.appending(path: "Generated.SchLib")
    try LibraryFixture.pcb().write(to: pcbLib); try LibraryFixture.schematic().write(to: schLib)
    return (folder, folder.appending(path: "P.PrjPcb"), pcbLib, schLib)
}

/// Closes the model's projects once its libraries finished loading (a loading library refuses to close).
@MainActor private func close(_ model: BoardViewModel) async -> Bool {
    for library in model.libraryViewers.values { await library.waitUntilLoaded() }
    return await model.closeAll()
}

@MainActor private func makeModel(_ folder: URL) -> BoardViewModel {
    BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")))
}

/// F1: the navigator's search field filters a library's item rows; a query naming the file keeps all of them.
@MainActor @Test(.isolatedSettings) func theSidebarSearchFiltersLibraryItems() async throws {
    let (folder, _, _, schLib) = try folderWithLibraries()
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = makeModel(folder)
    await model.openFile(schLib)
    let library = try #require(model.selectedTab.flatMap { model.libraryViewers[$0] })
    await library.waitUntilLoaded()
    await library.addItem(named: "Added")
    let added = try #require(library.selectedItem)
    #expect(library.items.count == 2)
    #expect(library.items(matching: "ADD").map(\.id) == [added])
    #expect(library.items(matching: "").count == 2 && library.items(matching: "generated.sch").count == 2)
    #expect(library.items(matching: "zzz").isEmpty)
    while library.canUndo { await library.undo() }
    #expect(await close(model))
}

/// One native selection path: the getter answers with the shown item's row, the setter shows an item.
@MainActor @Test(.isolatedSettings) func theNavigatorSelectionIsTheShownLibraryItemRow() async throws {
    let (folder, _, _, schLib) = try folderWithLibraries()
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = makeModel(folder)
    await model.openFile(schLib)
    let tab = try #require(model.selectedTab), library = try #require(model.libraryViewers[tab])
    await library.waitUntilLoaded()
    await library.addItem(named: "Added")
    let first = try #require(library.items.first { $0.id != library.selectedItem }).id, added = try #require(library.selectedItem)
    #expect(model.navigatorSelection == .libraryItem(tab, added))
    let keyboard = library.controls.keyboardRequest
    model.navigatorSelection = .libraryItem(tab, first)
    #expect(library.selectedItem == first && library.controls.keyboardRequest == keyboard + 1)
    #expect(model.navigatorSelection == (library.partCount > 1 ? .libraryPart(tab, first, 1) : .libraryItem(tab, first)))
    model.selectedTab = nil
    model.navigatorSelection = .libraryItem(tab, added)
    #expect(model.selectedTab == tab && library.selectedItem == added)
    while library.canUndo { await library.undo() }
    #expect(await close(model))
}

/// Open Recent: a project opened through its folder reopens that project, not the folder's first .PrjPcb added since.
@MainActor @Test(.isolatedSettings) func aFolderOpenedProjectReopensThatProject() async throws {
    let (folder, project, _, _) = try folderWithLibraries()
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = makeModel(folder)
    await model.openFile(URL(filePath: folder.path, directoryHint: .isDirectory))
    let entry = try #require(RecentDocuments.entries.first)
    #expect(entry.project == "P.PrjPcb")
    try FileManager.default.copyItem(at: project, to: folder.appending(path: "A.PrjPcb"))
    let restored = makeModel(folder)
    await restored.openRecent(entry)
    #expect(restored.projects.map(\.url.lastPathComponent) == ["P.PrjPcb"] && restored.error == nil)
    #expect(await close(restored))
    #expect(await close(model))
}

/// Open Recent: a catalog whose file still resolves but no longer loads is not left as a tab; it is named.
@MainActor @Test(.isolatedSettings) func aCatalogThatFailsToLoadIsNamedNotKept() async throws {
    let (folder, _, _, _) = try folderWithLibraries()
    defer { try? FileManager.default.removeItem(at: folder) }
    let catalog = folder.appending(path: "catalog.sqlite")
    try Data("broken".utf8).write(to: catalog)
    RecentDocuments.remember(catalog, name: "catalog.sqlite", kind: .catalog)
    let restored = makeModel(folder)
    await restored.openRecent(try #require(RecentDocuments.entries.first))
    #expect(restored.tabs.isEmpty && restored.catalogs.isEmpty && restored.error?.contains("catalog.sqlite") == true)
    #expect(await close(restored))
}
