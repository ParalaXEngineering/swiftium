import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import Testing
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import SwiftiumEditorWorkspace

@MainActor private func until(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(predicate())
}

@MainActor private func openLibraries() async throws -> (model: BoardViewModel, folder: URL, pcbTab: DocumentTab, pcb: LibraryViewer, schTab: DocumentTab, sch: LibraryViewer) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let pcbURL = folder.appendingPathComponent("Generated.PcbLib"), schURL = folder.appendingPathComponent("Generated.SchLib")
    try LibraryFixture.pcb().write(to: pcbURL); try LibraryFixture.schematic().write(to: schURL)
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appendingPathComponent("libraries.json")))
    await model.openFile(pcbURL)
    let pcbTab = try #require(model.selectedTab), pcb = try #require(model.libraryViewers[pcbTab])
    await model.openFile(schURL)
    let schTab = try #require(model.selectedTab), sch = try #require(model.libraryViewers[schTab])
    for viewer in [pcb, sch] { await viewer.waitUntilLoaded() }
    try await until { pcb.scene != nil && sch.scene != nil && !pcb.isSceneLoading && !sch.isSceneLoading }
    return (model, folder, pcbTab, pcb, schTab, sch)
}

/// The navigator's item rows: a row brings its tab forward showing that item, a part row that symbol part; Add, Rename and
/// Delete act on the row's item; the filter narrows the rows.
@MainActor @Test(.isolatedSettings) func navigatorItemRowsDriveTheLibraryViewer() async throws {
    let (model, folder, pcbTab, pcb, schTab, sch) = try await openLibraries()
    defer { try? FileManager.default.removeItem(at: folder) }
    let original = try #require(sch.selectedItem)
    #expect(model.selectedTab == schTab && sch.partCount == 2 && sch.modeCount == 2)
    #expect(LibraryViewer.partName(1) == "Part A" && LibraryViewer.partName(2) == "Part B" && LibraryViewer.modeName(0) == "Normal" && LibraryViewer.modeName(1) == "Alternate 1")

    // Add (the + of the filter row) selects the new item; the filter narrows the rows, case-insensitively.
    await sch.addItem(named: "Added")
    let added = try #require(sch.selectedItem)
    #expect(added != original && sch.items.count == 2 && sch.items(matching: "add").map(\.id) == [added] && sch.items(matching: "").count == 2)

    // A part row of another tab's item: that tab comes forward with the item and part shown.
    model.selectedTab = pcbTab
    model.show(original, part: 2, of: schTab)
    #expect(model.selectedTab == schTab && sch.selectedItem == original && sch.part == 2)
    try await until { !sch.isSceneLoading && sch.scene != nil }
    // An item row shows that item from its first part.
    model.show(added, of: schTab)
    #expect(sch.selectedItem == added && sch.part == 1 && pcb.selectedItem != nil)

    // Rename… and Delete… of a row's context menu act on that row's item.
    model.show(original, of: schTab)
    await sch.renameItem("Renamed")
    #expect(sch.editState?.library.items[original]?.name == "Renamed" && sch.editState?.library.items[added]?.name == "Added")
    model.show(added, of: schTab)
    await sch.deleteItem()
    #expect(sch.editState?.library.items[added] == nil && sch.selectedItem == original)
    while sch.canUndo { await sch.undo() }
    #expect(sch.editState?.dirty == false)
    #expect(await model.closeAll())
}

