import Foundation
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumEditorLibrary
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumApp
import SwiftiumEditorWorkspace

#if DEBUG
/// Stage 2 work index: one canvas click that selects a via of an open board (the click's pick handler, as `-pcbClicks`), through
/// the full shell, checked against `pcb-click` in `tools/perf-baseline.json` (`Perf.counts()` plus the board's `WorkCount` as
/// `work.<kind>`; a click builds no scene, index or parse).
@MainActor @Test func pcbClickWork() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString); defer { try? FileManager.default.removeItem(at: folder) }
    let url = try PcbPrimitiveFixture.write(in: folder)
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
    let host = try ShellWorkHost(model); defer { host.close() }
    await model.openFile(url)
    let viewer = try #require(model.selectedTab.flatMap { model.pcbViewers[$0] })
    #expect(try await timingWait { viewer.board != nil && !viewer.isLoading })
    await viewer.liveChecked() // the live check's first pass (batch D) runs before the click is measured
    let board = try #require(viewer.board?.model), via = try #require(board.vias.ids.first { _ in true }.flatMap { board.vias[$0] })
    WorkCount.track(board.document); defer { WorkCount.untrack(board.document) }

    let elapsed = try await host.measure(work: board.document) {
        _ = viewer.controls.onPick?(ScenePoint(x: Double(via.x), y: Double(via.y)), 1_000, false)
    } until: { !viewer.selection.isEmpty }
    PerfBaseline.check("pcb-click", .interactive, elapsed, Perf.counts().merging(PerfBaseline.work(board.document)) { a, _ in a })
    #expect(await model.closeAll())
}
#endif
