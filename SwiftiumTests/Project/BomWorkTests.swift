import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumApp

#if DEBUG
/// D02/DF-08 measurement: a generated project with a 1 109-part sheet and a 163-line BomDoc (one variant, the size of
/// `hostedBomSurvivesPartsLoadingAndVariantColumnChanges`) through the full shell. `bom-open` is the BOM tab's first display
/// (read, parts join, table rows, selection-bar snapshot), `bom-select` one row selected until the bar shows its details.
/// Each prints its `PERF-PHASE bom-<action>.<phase>` lines (Debug `PerfPhase`) after the `PERF`/`PERF-COUNTS` lines.
@MainActor @Test(.isolatedSettings) func bomOpenAndSelectWork() async throws {
    let lineCount = 163
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: folder) }
    var records = ["|RECORD=31"]
    for n in 1...1_109 {
        let owner = records.count
        records += ["|RECORD=1|UNIQUEID=PART\(String(format: "%04d", n))|SOURCELIBRARYNAME=Lib.SchLib|DESIGNITEMID=R\(n % lineCount)",
                    "|RECORD=34|OWNERINDEX=\(owner)|TEXT=R\(n)"]
    }
    try schematicFixture(records).write(to: folder.appending(path: "A.SchDoc"))
    try Data(("|RECORD=BOM|VERSION=2\n" + (0..<lineCount).map { "|RECORD=CatalogItem|UNIQUEID=Lib.SchLib\\R\($0)\n" }.joined()).utf8)
        .write(to: folder.appending(path: "P.BomDoc"))
    let projectURL = folder.appending(path: "P.PrjPcb")
    try Data(("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=P.BomDoc\n"
        + "[ProjectVariant1]\nDescription=Lite\nVariationCount=1\nVariation1=Designator=R1|UniqueId=\\PART0001|Kind=1\n").utf8).write(to: projectURL)
    EditorSettings.store.set("NO", forKey: "accessPrompt")
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
    let host = try ShellWorkHost(model); defer { host.close() }
    await model.openProject(projectURL)
    // Setup, not measured: the project's compile and variant matrix.
    #expect(try await timingWait { model.projects.first?.variantMatrix != nil })
    let project = try #require(model.projects.first)
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.kind == .bom })
    // The Mac table shows every row; an iPad collection view only its visible cells (9 once the selection bar is up).
    let shown = { host.tableRows() >= 5 }
    func report(_ name: String, _ kind: PerfBaseline.Class, _ elapsed: Duration) {
        PerfBaseline.check(name, kind, elapsed, Perf.counts())
        for (phase, d) in PerfPhase.durations().sorted(by: { $0.key < $1.key }) { print(PerfBaseline.line("\(name).\(phase)", kind, d).replacingOccurrences(of: "PERF ", with: "PERF-PHASE ")) }
    }

    BomSelectionBar.debugPreparedQuantity = nil; BomSelectionBar.debugDetailed = []
    PerfPhase.reset()
    let open = try await host.measure { model.open(tab) }
        until: { model.boms[tab].flatMap { try? $0?.get() }?.totalQuantity == 1_109 && BomSelectionBar.debugPreparedQuantity == 1_109 && shown() }
    report("bom-open", .loading, open)
    // One expectation per done-condition conjunct, so a failure names the one that did not hold.
    #expect(model.boms[tab].flatMap { try? $0?.get() }?.totalQuantity == 1_109)
    #expect(BomSelectionBar.debugPreparedQuantity == 1_109)
    #expect(shown())
    if !shown() { for t in host.tables() { print("PERF-TABLE \(t.name) width=\(t.width) rows=\(t.rows) onScreen=\(t.onScreen) hidden=\(t.hidden)") } }
    let table = try #require(model.boms[tab].flatMap { try? $0?.get() })
    let line = try #require(table.lines.first)

    PerfPhase.reset()
    let select = try await host.measure { model.bomSelection.ids = [line.id] } until: { BomSelectionBar.debugDetailed == [line.id] }
    report("bom-select", .interactive, select)
    #expect(model.bomSelection.ids == [line.id])
    #expect(await model.closeAll())
}
#endif
