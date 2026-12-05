import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorSchematic
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import SwiftUI
import Testing
@testable import SwiftiumApp

#if DEBUG
/// t21-invalidation: which shell views re-run their body when a schematic part is clicked, then dragged by `steps` pointer
/// moves, through the real canvas of a hosted `EditorShell` (`Perf.body` counts merged with `Perf.counts()`, checked against
/// `sheet-click-bodies` and `sheet-drag-bodies` in `tools/perf-baseline.json`). Per drag step only the canvas leaf, the cursor
/// readout and the work of the preview may run; a click re-runs what the selection shows. The menu bar's sections are hosted
/// too (`ShellWorkHost(menus:)`): the owner's Mac trace showed `CommandItems` bodies during drags.
@MainActor @Test func sheetDragAndClickBodyRuns() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString); defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appending(path: "A.SchDoc")
    // One part (R1, a pin from 0 to 100 mil) and a wire from the pin's hot spot, as SheetEditingTests.
    try binarySchematic("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0\n|RECORD=31|SNAPGRIDSIZE=1|VISIBLEGRIDSIZE=1\n|RECORD=1|UNIQUEID=AAAAAAAA\n|RECORD=34|OWNERINDEX=1|TEXT=R1\n"
        + "|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1\n|RECORD=27|LOCATIONCOUNT=2|X1=10|Y1=0|X2=30|Y2=0\n").write(to: url)
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
    let host = try ShellWorkHost(model, menus: true); defer { host.close() }
    await model.openDocument(url)
    let viewer = try #require(model.selectedTab.flatMap { model.viewers[$0] })
    #expect(try await timingWait { viewer.document != nil && viewer.scene != nil })
    try await host.settle()
    let canvas = try #require(host.canvas())
    #expect(try await timingWait { viewer.isCurrent })
    // View points of a world point (the canvas maps linearly).
    let zero = canvas.world(.zero), one = canvas.world(.init(x: 1, y: 1))
    func view(_ x: Double, _ y: Double) -> CGPoint { .init(x: (x - zero.x) / (one.x - zero.x), y: (y - zero.y) / (one.y - zero.y)) }
    let pin = view(500_000, 0) // the middle of the part's pin

    let click = try await host.measure({ canvas.pointerDown(pin); canvas.pointerUp(pin) }, until: { !viewer.selection.isEmpty })
    PerfBaseline.check("sheet-click-bodies", .interactive, click, Perf.counts().merging(Perf.bodyCounts()) { a, _ in a })

    // The press and the first move begin the gesture (hide mask, edit overlay); the measured steps only move it.
    canvas.pointerDown(pin)
    var at = CGPoint(x: pin.x, y: pin.y + 12)
    canvas.pointerDragged(at, delta: .init(x: 0, y: 12)); await viewer.previewed()
    #expect(!viewer.hidden.isEmpty)
    let steps = 10
    let drag = try await host.measure({
        for _ in 0..<steps {
            at.y += 12; canvas.pointerDragged(at, delta: .init(x: 0, y: 12)); await viewer.previewed(); host.layout()
        }
    }, until: { true })
    PerfBaseline.check("sheet-drag-bodies", .interactive, drag, Perf.counts().merging(Perf.bodyCounts()) { a, _ in a })
    viewer.controls.cancelGesture() // Esc: nothing committed, so the close asks nothing
    #expect(viewer.hidden.isEmpty)
    #expect(await model.closeAll())
}
#endif
