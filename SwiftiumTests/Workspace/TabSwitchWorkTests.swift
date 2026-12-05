import Foundation
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumEditorLibrary
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumApp
import SwiftiumEditorWorkspace

#if DEBUG
/// Stage 2 work index: one switch from an open board's tab to an open footprint library's tab, both shown once before (as
/// `-tabCycle`), through the full shell, checked against `tab-switch` in `tools/perf-baseline.json` (`Perf.counts()`).
@MainActor @Test func tabSwitchWork() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString); defer { try? FileManager.default.removeItem(at: folder) }
    let board = try PcbPrimitiveFixture.write(in: folder), library = folder.appending(path: "Generated.PcbLib")
    try LibraryFixture.pcb().write(to: library)
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
    let host = try ShellWorkHost(model); defer { host.close() }
    await model.openFile(board)
    let pcbTab = try #require(model.selectedTab), pcb = try #require(model.pcbViewers[pcbTab])
    await model.openFile(library)
    let libraryTab = try #require(model.selectedTab), viewer = try #require(model.libraryViewers[libraryTab])
    #expect(try await timingWait { pcb.board != nil && !pcb.isLoading && viewer.scene != nil && !viewer.isSceneLoading })
    model.selectedTab = pcbTab
    let elapsed = try await host.measure { model.selectedTab = libraryTab } until: { model.selectedTab == libraryTab }
    PerfBaseline.check("tab-switch", .interactive, elapsed, Perf.counts())
    #expect(await model.closeAll())
}
#endif
