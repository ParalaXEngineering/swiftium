import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumApp
import SwiftiumEditorWorkspace

#if DEBUG
/// Stage 2 work index: Tab on a selected footprint pad (the Properties command: edit mode, editor-ux F2) and Esc (back to the
/// canvas), through the full shell, checked against `footprint-tab` and `footprint-esc` in `tools/perf-baseline.json`
/// (`Perf.counts()` plus the footprint's `WorkCount` as `work.<kind>`).
@MainActor @Test func footprintTabAndEscWork() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "Generated.PcbLib"); try LibraryFixture.pcb(stackPads: true).write(to: url)
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
    let host = try ShellWorkHost(model); defer { host.close() }
    await model.openFile(url)
    let viewer = try #require(model.selectedTab.flatMap { model.libraryViewers[$0] })
    await viewer.waitUntilLoaded()
    #expect(try await timingWait { viewer.scene != nil && !viewer.isSceneLoading })
    let board = try #require(viewer.item?.board), pad = try #require(board.pads.ids.first { _ in true })
    viewer.select(.pad(pad))
    let context = CommandContext(model: model), properties = try #require(EditorCommand.all.first { $0.id == "properties" })
    WorkCount.track(board.document); defer { WorkCount.untrack(board.document) }

    // Debug `PerfPhase` marks along both paths, plus the shell's accumulated layout time (this round measures, a later one fixes).
    func phases(_ name: String) {
        var all = PerfPhase.durations(); all["layout"] = host.layoutTime; all["mainBusy"] = host.mainBusy; all["mainLongest"] = host.mainLongest
        for (phase, d) in all.sorted(by: { $0.key < $1.key }) {
            print(PerfBaseline.line("\(name).\(phase)", .interactive, d).replacingOccurrences(of: "PERF ", with: "PERF-PHASE "))
        }
    }
    let tab = try await host.measure(work: board.document) { PerfPhase.reset(); properties.run(context) } until: { viewer.draft != nil }
    phases("footprint-tab")
    PerfBaseline.check("footprint-tab", .interactive, tab, Perf.counts().merging(PerfBaseline.work(board.document)) { a, _ in a })
    let esc = try await host.measure(work: board.document) { PerfPhase.reset(); viewer.escape() } until: { viewer.draft == nil }
    phases("footprint-esc")
    PerfBaseline.check("footprint-esc", .interactive, esc, Perf.counts().merging(PerfBaseline.work(board.document)) { a, _ in a })
    #expect(viewer.selection == [.pad(pad)] && viewer.editState?.undoCount == 0)
    #expect(await model.closeAll())
}
#endif
