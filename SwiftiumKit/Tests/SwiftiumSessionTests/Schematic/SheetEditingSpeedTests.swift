import Foundation
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing
import Synchronization

/// Editor-ux I1 on the OpenRex DDR3 sheet (9785 records; skipped without the corpus): a drag prepares its graph once, then
/// each pointer step moves geometry only; a commit is one writer pass. Ordinary runs check scenes, not hardware budgets.
@Test func openRexSheetEditingStaysInteractive() async throws { try await checkOpenRexSheetEditing() }

private func checkOpenRexSheetEditing(benchmark: Bool = false) async throws {
    let folder = Corpus.root.appending(path: "openrex-v1i1/design")
    guard FileManager.default.fileExists(atPath: folder.path) else { try Test.cancel("OpenRex sample missing") }
    let project = try await ProjectSession.open(folder.appending(path: "OpenRex_V1I1.PrjPcb"), store: DocumentStore())
    let path = folder.appending(path: "[03] - CPU - DDR3, DDR3 MEM.SchDoc").path
    let editor = try await project.sheetEditor(at: path), sheet = await editor.current.document.schematic
    let clock = ContinuousClock()
    func ms(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }
    func time<T>(_ label: String, _ work: () async throws -> T) async rethrows -> (T, Double) {
        let start = clock.now, value = try await work(), elapsed = ms(clock.now - start)
        print("I1 \(label): \(String(format: "%.1f", elapsed)) ms"); return (value, elapsed)
    }
    // The part with the most records (the i.MX6 DDR3 bank) and the first wire.
    let children = Dictionary(grouping: sheet.drawingOrder.compactMap { sheet.nodes[$0]?.parent }, by: { $0 }).mapValues(\.count)
    let part = try #require(SchematicObjects(sheet).components.max { children[$0.id, default: 0] < children[$1.id, default: 0] })
    let wire = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .wire })
    let preview = SheetPreview(sheet)
    for (label, ids) in [("part", [part.id]), ("wire", [wire])] {
        let (drag, prepare) = try await time("\(label) drag prepare") { try SheetDrag(sheet, ids).preparingCommit() }
        // A preview step as the sheet tab builds it (`SheetViewer.preview`): the drag, then the scene of what it touched (its
        // drawing order cut to them, the grab's owners); the first step, then a warm one (a 120 Hz frame is 8.3 ms).
        for (step, dx) in [("", Int64(200_000)), (" (warm)", 300_000)] {
            let (shown, elapsed) = try await time("\(label) drag step and its scene\(step)") {
                try preview.build([.drag(ids, dx: dx, dy: 100_000)], drag: drag, theme: .swiftium)
            }
            // B1815: 21 ms first / 11 ms warm for the part in Release on a loaded M-series Mac (was 112 ms; the bound was 750).
            if benchmark { #expect(prepare < 1_500 && elapsed < 60, "\(label)") }
            var isolated = sheet; isolated.nodes = sheet.nodes.forked()
            let (moved, touched) = try drag.apply(to: isolated, by: .init(x: dx, y: 100_000))
            let expected = SchematicSceneBuilder.build(moved, theme: .swiftium).objects.filter { $0.identity.schematic.map(touched.contains) == true }
            let matches = "\(shown.objects)" == "\(expected)"
            expectJunctionOrder(moved, from: sheet)
            #expect(matches, "The overlay keeps the full scene's object order and geometry")
        }
    }
    let base = await editor.current.token
    let (_, commit) = try await time("part drag commit") { try await editor.apply([.drag([part.id], dx: 200_000, dy: 100_000)], base: base, label: "Drag") }
    if benchmark { #expect(commit < 4_000) }
    _ = try await editor.undo()
    let clean = await editor.current.document.schematic
    let (ready, _) = try await time("part exact commit preparation") { try SheetDrag(clean, [part.id]).preparingCommit() }
    let (_, preparedCommit) = try await time("part prepared UI drag commit") {
        try await editor.apply([.preparedDrag(ready, dx: 200_000, dy: 100_000)], base: await editor.current.token, label: "Drag")
    }
    if benchmark { #expect(preparedCommit <= 150) }
    _ = try await time("compile after the commit") { try await project.snapshot() }
    await project.close()
}

/// Editor-ux I1: a compile request whose build a canvas gesture cancels compiles again only once the gesture ends.
@Test func aCompileRequestWaitsForTheGestureThatCancelledIt() async throws {
    let folder = Corpus.root.appending(path: "openrex-v1i1/design")
    guard FileManager.default.fileExists(atPath: folder.path) else { try Test.cancel("OpenRex sample missing") }
    let project = try await ProjectSession.open(folder.appending(path: "OpenRex_V1I1.PrjPcb"), store: DocumentStore()), compiling = AsyncStream.makeStream(of: Void.self)
    await project.onCheckpoint { if $0 == "compile" { compiling.continuation.yield() } }
    let request = Task { try await project.snapshot() }, done = Mutex(false)
    let watch = Task { _ = try? await request.value; done.withLock { $0 = true } }
    for await _ in compiling.stream { break }
    // The project's compile takes over a second in Debug: the hold lands while it builds.
    try await Task.sleep(for: .milliseconds(50))
    await project.holdCompiles(true)
    try await Task.sleep(for: .milliseconds(500))
    #expect(!done.withLock { $0 })
    await project.holdCompiles(false)
    _ = try await request.value; await watch.value
    await project.close()
}

/// B1815: a drag step finds where its new junctions go once and drops the junctions that go in one pass, whatever their count
/// (one drawing order scan per junction once cost 112 ms per step on OpenRex), in the order one scan per junction gave.
@Test func aDragStepScansTheDrawingOrderOncePerJunctionStep() throws {
    let n = 40
    // One part of n pins (hot spots at X `x`), a wire at X 20, the junctions given; a blanket (an Additional record) and a net
    // label after it: new junctions go before the blanket, the label stays after it.
    func sheet(pinsAt x: Int, junctions: Bool) throws -> SchematicDocument {
        let pins = (0..<n).map { "|RECORD=2|OWNERINDEX=1|LOCATION.X=\(x - 10)|LOCATION.Y=\(10 * $0)|PINLENGTH=10|DESIGNATOR=\($0 + 1)" }
        let dots = junctions ? (0..<n).map { "|RECORD=29|LOCATION.X=20|LOCATION.Y=\(10 * $0)" } : []
        return try SchematicDocument(data: schematicFixture(["|RECORD=31", "|RECORD=1|PARTCOUNT=2|CURRENTPARTID=1"] + pins + [
            "|RECORD=27|LOCATIONCOUNT=2|X1=20|Y1=-10|X2=20|Y2=\(10 * n)"] + dots + [
            "|RECORD=225|LOCATIONCOUNT=4|X1=-100|Y1=-100|X2=-50|Y2=-100|X3=-50|Y3=-50|X4=-100|Y4=-50",
            "|RECORD=25|TEXT=N|LOCATION.X=500|LOCATION.Y=500"
        ]))
    }
    func scans<T>(_ document: DocumentID, _ work: () throws -> T) rethrows -> (T, Int) {
        #if DEBUG
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        return (try work(), WorkCount.count(.junctionOrderScans, document))
        #else
        return (try work(), 1)
        #endif
    }
    // A drag step lands the pins partway on the wire: n new junctions.
    let off = try sheet(pinsAt: 10, junctions: false).schematic
    let (on, placed) = try scans(off.document) { try SheetDrag(off, [off.drawingOrder[1]]).apply(to: off, by: .init(x: 1_000_000, y: 0)).sheet }
    #expect(expectJunctionOrder(on, from: off) == (n, 0) && placed == 1)
    // Deleting the wire drops the n junctions it needed.
    let wired = try sheet(pinsAt: 20, junctions: true), wire = try #require(wired.schematic.drawingOrder.first { wired.schematic.nodes[$0]?.record == .wire })
    let (bare, dropped) = try scans(wired.schematic.document) { try SchematicEdit.delete([wire]).apply(to: wired).schematic }
    #expect(expectJunctionOrder(bare, from: wired.schematic) == (0, n + 1) && dropped == 1)
}

/// `after`'s drawing order is `before`'s without the junctions that went, with the new junctions (by joint, X then Y) right
/// before the first Additional record: what one `end(for:)` scan per junction gave (B1815). Returns (added, removed).
@discardableResult
private func expectJunctionOrder(_ after: Schematic, from before: Schematic) -> (Int, Int) {
    let old = Set(before.drawingOrder)
    let added = after.drawingOrder.filter { !old.contains($0) && after.nodes[$0]?.record == .junction }, new = Set(added)
    let rest = after.drawingOrder.filter { !new.contains($0) }
    let boundary = rest.firstIndex { after.nodes[$0].map { SchematicDocument.additionalKinds.contains($0.recordKind) } == true } ?? rest.count
    let joints = added.sorted { a, b in (after.nodes[a]!.location.x, after.nodes[a]!.location.y) < (after.nodes[b]!.location.x, after.nodes[b]!.location.y) }
    #expect(after.drawingOrder == Array(rest[..<boundary]) + joints + rest[boundary...])
    let kept = Set(after.drawingOrder), removed = before.drawingOrder.filter { !kept.contains($0) }
    #expect(rest.filter(old.contains) == before.drawingOrder.filter(kept.contains))
    #expect(removed.allSatisfy { [.junction, .wire].contains(before.nodes[$0]?.record) })
    return (added.count, removed.count)
}

@Test func openRexPlacementAndPropertyPreviewSpeed() throws { try checkOpenRexPreviews() }

private func checkOpenRexPreviews(benchmark: Bool = false) throws {
    let url = Corpus.root.appending(path: "openrex-v1i1/design/[03] - CPU - DDR3, DDR3 MEM.SchDoc")
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("OpenRex sample missing") }
    let document = try SchematicDocument(contentsOf: url), sheet = document.schematic
    let id = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .netLabel })
    var label = try #require(sheet.nodes[id]); label.content = .text("J5 preview")
    let clock = ContinuousClock(), preview = SheetPreview(sheet)
    for (name, edits) in [("placement", [SchematicEdit.add(label)]), ("property", [.replace(id, label)])] {
        for step in 0..<3 {
            let start = clock.now
            let shown = try preview.build(edits, theme: .swiftium)
            let duration = clock.now - start
            let elapsed = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
            print("J5 \(name) preview \(step): \(String(format: "%.3f", elapsed)) ms")
            #expect(!shown.objects.isEmpty)
            if benchmark { #expect(elapsed <= 8.3) }
        }
    }
    let children = Dictionary(grouping: sheet.drawingOrder.compactMap { sheet.nodes[$0]?.parent }, by: { $0 }).mapValues(\.count)
    let component = try #require(SchematicObjects(sheet).components.max { children[$0.id, default: 0] < children[$1.id, default: 0] })
    let copied = try SchematicSelection(document: document, ids: [component.id])
    guard case let .insert(symbol, fonts) = try copied.placing(at: .init()) else { Issue.record("Missing symbol"); return }
    let item = EditableLibraryItem(name: "Benchmark part", storage: "", schematic: symbol, fonts: fonts)
    let choice = PlacingPart(item: item, part: component.currentPart, library: "Benchmark")
    let prepared = try choice.prepared()
    for step in 0..<3 {
        let point = SchematicPoint(x: Int64(step + 1) * 100_000, y: 100_000)
        let start = clock.now
        let edit = try prepared.translatedPlacement(to: point)
        let generated = clock.now
        let shown = try preview.build([edit], theme: .swiftium)
        let generation = generated - start
        let generationMS = Double(generation.components.seconds) * 1000 + Double(generation.components.attoseconds) / 1e15
        let d = clock.now - start
        let elapsed = Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
        let fresh = try choice.edit(at: point)
        if case let .insert(cached, fonts) = edit, case let .insert(full, fullFonts) = fresh {
            #expect(fonts == fullFonts)
            #expect(cached.drawingOrder.map { cached.nodes[$0]!.location } == full.drawingOrder.map { full.nodes[$0]!.location })
            #expect(cached.drawingOrder.map { cached.nodes[$0]!.content } == full.drawingOrder.map { full.nodes[$0]!.content })
        } else { Issue.record("Expected placement fragments") }
        print("J5 large part \(symbol.nodes.count) records generation and placement preview \(step): \(String(format: "%.3f", elapsed)) ms (generation \(String(format: "%.3f", generationMS)), overlay \(String(format: "%.3f", elapsed - generationMS)))")
        #expect(!shown.objects.isEmpty)
        if benchmark { #expect(elapsed <= 8.3) }
    }

}

/// Opt in with SWIFTIUM_SHEET_BENCHMARK=1 and --filter SheetEditingBenchmarks --no-parallel in Release.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["SWIFTIUM_SHEET_BENCHMARK"] == "1"))
struct SheetEditingBenchmarks {
    @Test func dragBudgets() async throws {
        #if DEBUG
        Issue.record("Sheet benchmarks require a Release build")
        #else
        try await checkOpenRexSheetEditing(benchmark: true)
        #endif
    }
    @Test func previewBudgets() throws {
        #if DEBUG
        Issue.record("Sheet benchmarks require a Release build")
        #else
        try checkOpenRexPreviews(benchmark: true)
        #endif
    }
}
