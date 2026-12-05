import Foundation
import Testing
import AltiumContainer
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived
import SwiftiumTestSupport
import Synchronization
@testable import SwiftiumSession

private func sheetFolder(_ files: [String: Data]) throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for (name, data) in files { try data.write(to: folder.appending(path: name)) }
    return folder
}
/// `document` with its sheet record marked: the smallest real edit (a command returning unchanged content publishes nothing).
func touched(_ document: SchematicDocument) -> SchematicDocument {
    var result = document; let id = result.schematic.drawingOrder[0]; var node = result.schematic.nodes[id]!
    node.properties["TOUCHED"] = "T"; try? result.schematic.nodes.update(id, to: node)
    return result
}
private func label(_ editor: SheetEditingSession) async -> (SchematicNodeID, SchematicNode) {
    let sheet = await editor.current.document.schematic, id = sheet.nodes.ids.first { sheet.nodes[$0]!.record == .netLabel }!
    return (id, sheet.nodes[id]!)
}

/// H2: a lone sheet's edit is a transaction with its ChangeSet, undo returns to clean, and the saved file reopens with the
/// edit and every other stream kept; viewers read the same versions.
@Test func sheetEditsUndoToCleanAndSaveThroughTheWriter() async throws {
    let folder = try sheetFolder(["S.SchDoc": schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=A|LOCATION.X=10|LOCATION.Y=0"])])
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "S.SchDoc"), project = try await ProjectSession.open(document: url, store: DocumentStore())
    let editor = try await project.sheetEditor(at: url.path)
    let viewed = try await project.schematic(at: url.path); #expect(viewed === editor.session)
    var (id, node) = await label(editor); node.content = .text("B")
    let result = try await editor.apply([.replace(id, node)], base: await editor.current.token)
    #expect(result.changes.changed.map(\.slot) == [id.slot])
    #expect(await editor.state().dirty)
    _ = try await editor.undo(); #expect(await !editor.state().dirty)
    _ = try await editor.redo(); #expect(await editor.state().dirty)
    try await editor.save(); #expect(await !editor.state().dirty)
    let reopened = try SchematicDocument(contentsOf: url)
    #expect(reopened.schematic.all(SchematicNetLabel.init).map(\.text) == ["B"] && reopened.streams.first { $0.path == "Mystery" }?.data == Data([1, 4, 9, 16]))
    // A record kind change is refused by the writer before publication.
    var kind = node; kind.recordKind = 4
    await #expect(throws: CommandError.self) { try await editor.apply([.replace(id, kind)], base: await editor.current.token) }
    await #expect(throws: CommandError.self) { try await viewed.apply(Transaction("kind", base: await viewed.current.token, commands: [SchematicEdit.replace(id, kind)])) }
    await project.close()
}

/// H2: a commit on a project sheet publishes its version and the project recompiles with the edit.
@Test func aSheetCommitRecompilesTheProject() async throws {
    func sheet(_ uid: String, _ designator: String) -> Data {
        schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=\(uid)", "|RECORD=34|OWNERINDEX=1|TEXT=\(designator)",
                          "|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1", "|RECORD=25|TEXT=N|LOCATION.X=10|LOCATION.Y=0"])
    }
    let folder = try sheetFolder(["A.SchDoc": sheet("AAAAAAAA", "R1"), "B.SchDoc": sheet("BBBBBBBB", "R2"),
                                  "P.PrjPcb": Data("[Design]\nHierarchyMode=3\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n".utf8)])
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore())
    var publications = await project.publications().makeAsyncIterator()
    await project.select(variant: nil)
    guard case let .compiled(first, _, _)? = await publications.next() else { Issue.record("no compiled project"); return }
    #expect(first.compiled.net(ofPin: "R2.1")?.name == "N")
    let editor = try await project.sheetEditor(at: try #require(project.sheets.last).path)
    var (id, node) = await label(editor); node.content = .text("M")
    let edit = try await editor.apply([.replace(id, node)], base: await editor.current.token)
    guard case let .version(_, token)? = await publications.next(), token == edit.version else { Issue.record("no version"); return }
    guard case let .compiled(second, _, _)? = await publications.next() else { Issue.record("no recompile"); return }
    #expect(second.compiled.net(ofPin: "R2.1")?.name == "M" && second.compiled.timing.rebuiltSheets == 1)
    await project.close()
}

/// H2: an ASCII sheet stays read only: edits and saves are refused, nothing is published.
@Test func asciiSheetEditsAndSavesAreRefused() async throws {
    let text = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n|RECORD=25|TEXT=A|LOCATION.X=10|LOCATION.Y=0\n"
    let folder = try sheetFolder(["S.SchDoc": Data(text.utf8)]); defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "S.SchDoc"), project = try await ProjectSession.open(document: url, store: DocumentStore())
    let editor = try await project.sheetEditor(at: url.path), before = await editor.current.token
    var (id, node) = await label(editor); node.content = .text("B")
    await #expect(throws: CommandError.self) { try await editor.apply([.replace(id, node)], base: before) }
    await #expect(throws: (any Error).self) { try await editor.save(to: folder.appending(path: "copy.SchDoc")) }
    // Also through the session readers hold (`schematic(at:)`) and a client's lease.
    let raw = try await project.schematic(at: url.path), transaction = Transaction("x", base: before, commands: [SchematicEdit.replace(id, node)])
    await #expect(throws: CommandError.self) { try await raw.apply(transaction) }
    let lease = try await raw.acquireControl(client: "test")
    await #expect(throws: CommandError.self) { try await raw.apply(transaction, as: lease) }
    try await raw.releaseControl(lease)
    let after = await editor.state()
    let bytes = try Data(contentsOf: url)
    #expect(after.version == before && !after.dirty && bytes == Data(text.utf8))
    await project.close()
}

/// H2 review: an edit the record cannot store (a closed wire, a negative sheet-symbol size) is refused before publication,
/// never published and then lost or refused on save.
@Test func editsARecordCannotStoreAreRefused() async throws {
    let folder = try sheetFolder(["S.SchDoc": schematicFixture(["|RECORD=31", "|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=0|X2=10|Y2=0",
                                                                 "|RECORD=15|LOCATION.X=0|LOCATION.Y=100|XSIZE=50|YSIZE=20"])])
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "S.SchDoc"), project = try await ProjectSession.open(document: url, store: DocumentStore())
    let editor = try await project.sheetEditor(at: url.path), sheet = await editor.current.document.schematic
    let (wireID, symbolID) = (sheet.drawingOrder[1], sheet.drawingOrder[2])
    var wire = sheet.nodes[wireID]!, symbol = sheet.nodes[symbolID]!
    guard case let .path(points, false) = wire.content else { Issue.record("no wire"); return }
    wire.content = .path(points, closed: true); symbol.content = .rectangle(.init(x: -1_000_000, y: 20_000_000))
    for (id, node) in [(wireID, wire), (symbolID, symbol)] {
        await #expect(throws: CommandError.self) { try await editor.apply([.replace(id, node)], base: await editor.current.token) }
    }
    #expect(await editor.state().undoCount == 0)
    await project.close()
}

/// H2 review: a linked image read again once access changed survives an edit and its discard (the saved version is
/// refreshed too).
@Test func aDiscardKeepsALinkedImageReadAgain() async throws {
    let folder = try sheetFolder(["S.SchDoc": schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=A|LOCATION.X=10|LOCATION.Y=0",
                                                                 "|RECORD=30|LOCATION.X=100|LOCATION.Y=100|CORNER.X=300|CORNER.Y=300|FILENAME=Logo.png"])])
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "S.SchDoc"), project = try await ProjectSession.open(document: url, store: DocumentStore())
    let editor = try await project.sheetEditor(at: url.path)
    #expect(await editor.current.document.schematic.imageProblems["Logo.png"] != nil)
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: folder.appending(path: "Logo.png"))
    await project.retryLinkedResources()
    var (id, node) = await label(editor); node.content = .text("B")
    _ = try await editor.apply([.replace(id, node)], base: await editor.current.token)
    _ = try await editor.discard()
    let after = await editor.current.document.schematic
    #expect(after.imageAssets["Logo.png"] != nil && after.imageProblems.isEmpty && after.all(SchematicNetLabel.init).map(\.text) == ["A"])
    await project.close()
}

/// H2 review: a refresh that would change an undo step's or the saved version's content is refused whole: the sheet stays
/// dirty with its history, and Discard still returns to the saved content.
@Test func aRefreshChangingHistoryIsRefused() async throws {
    let folder = try sheetFolder(["S.SchDoc": schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=A|LOCATION.X=10|LOCATION.Y=0"])])
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "S.SchDoc"), project = try await ProjectSession.open(document: url, store: DocumentStore())
    let editor = try await project.sheetEditor(at: url.path)
    var (id, node) = await label(editor); node.content = .text("B")
    _ = try await editor.apply([.replace(id, node)], base: await editor.current.token)
    let edited = await editor.current.document
    #expect(await !editor.session.refresh { _ in edited })
    let state = await editor.state(); #expect(state.dirty && state.undoCount == 1)
    _ = try await editor.discard()
    #expect(await editor.current.document.schematic.all(SchematicNetLabel.init).map(\.text) == ["A"])
    await project.close()
}

/// I1: the project compiles in the background once edits pause (a burst compiles once), and not while a canvas gesture holds
/// it; the edit held back compiles after the release.
@Test func compilesWaitForAPauseAndForTheGesture() async throws {
    let folder = try sheetFolder(["S.SchDoc": schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=A|LOCATION.X=10|LOCATION.Y=0"])])
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "S.SchDoc"), project = try await ProjectSession.open(document: url, store: DocumentStore())
    let editor = try await project.sheetEditor(at: url.path), publications = await project.publications(), compiles = Mutex(0)
    // The scheduled recompile's pause passes once the test lets it (`passed`), not after a wall-clock window: `entered` counts
    // the pauses begun, `waiting` those still running (an edit cancels the pause it supersedes).
    let passed = Mutex(false), entered = Mutex(0), waiting = Mutex(0)
    await project.onRecompilePause { _ in
        entered.withLock { $0 += 1 }; waiting.withLock { $0 += 1 }; defer { waiting.withLock { $0 -= 1 } }
        for _ in 0..<6_000 where !passed.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
    }
    let follow = Task { for await p in publications { if case .compiled = p { compiles.withLock { $0 += 1 } } } }
    var (id, node) = await label(editor)
    func edit(_ text: String) async throws { node.content = .text(text); _ = try await editor.apply([.replace(id, node)], base: await editor.current.token) }
    // No wall-clock deadline: the recompile tasks run at utility priority and starve for minutes under load (the pause may not even
    // have begun yet); a state that never comes ends with the run's timeout.
    func until(_ ready: () -> Bool) async throws -> Bool {
        while !ready() { try await Task.sleep(for: .milliseconds(10)) }
        return true
    }
    func count(after ms: Int) async throws -> Int { try await Task.sleep(for: .milliseconds(ms)); return compiles.withLock { $0 } }
    func count(reaching n: Int) async throws -> Int { _ = try await until { compiles.withLock { $0 } >= n }; return try await count(after: 300) }
    for text in ["B", "C", "D"] { try await edit(text) }
    // Each edit restarted the pause: only the last edit's still runs, and nothing compiled before it passes.
    #expect(try await until { entered.withLock { $0 } == 3 && waiting.withLock { $0 } == 1 })
    #expect(compiles.withLock { $0 } == 0)
    passed.withLock { $0 = true }
    #expect(try await count(reaching: 1) == 1)
    await project.holdCompiles(true)
    try await edit("E")
    #expect(try await count(after: 1_000) == 1)
    await project.holdCompiles(false)
    #expect(try await count(reaching: 2) == 2)
    await project.close(); await follow.value
}

/// I1: a compile request builds only after the pause following the last edit and never while a gesture holds compiles, a hold
/// that began while it read its inputs included.
@Test func compileRequestsWaitForThePauseAndTheGesture() async throws {
    let folder = try sheetFolder(["S.SchDoc": schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=A|LOCATION.X=10|LOCATION.Y=0"])])
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "S.SchDoc"), project = try await ProjectSession.open(document: url, store: DocumentStore())
    let editor = try await project.sheetEditor(at: url.path), publications = await project.publications(), holds = Mutex(0)
    let follow = Task { for await _ in publications {} }
    var (id, node) = await label(editor)
    func edit(_ text: String) async throws { node.content = .text(text); _ = try await editor.apply([.replace(id, node)], base: await editor.current.token) }
    func done(_ request: Task<CompiledSnapshot, any Error>, within ms: Int) async -> Bool {
        let finished = Mutex(false), watch = Task { _ = try? await request.value; finished.withLock { $0 = true } }
        for _ in 0..<(ms / 25) where !finished.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(25)) }
        watch.cancel(); return finished.withLock { $0 }
    }
    try await edit("B")
    let start = ContinuousClock.now
    _ = try await project.snapshot()
    #expect(ContinuousClock.now - start >= .milliseconds(250))
    // The gesture starts while the request reads its inputs.
    await project.onCheckpoint { if $0 == "compile", holds.withLock({ $0 += 1; return $0 == 1 }) { await project.holdCompiles(true) } }
    try await edit("C")
    let request = Task { try await project.snapshot() }
    #expect(await !done(request, within: 800))
    await project.holdCompiles(false)
    // Released, it compiles; however long that takes under load, it ends within the deadline.
    #expect(await done(request, within: 60_000))
    await project.close(); follow.cancel()
}

/// I1: a gesture cancels a compile already running, its detached build too (cancelling the waiting task alone does not).
@Test func aGestureCancelsARunningCompile() async throws {
    let folder = try sheetFolder(["S.SchDoc": schematicFixture(["|RECORD=31"])])
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(document: folder.appending(path: "S.SchDoc"), store: DocumentStore()), started = Mutex(false)
    let build = Task { try await project.derived(DerivedKey<Int>("compiled|"), ["running"]) { started.withLock { $0 = true }; try await Task.sleep(for: .seconds(60)); return 1 } }
    while !started.withLock({ $0 }) { await Task.yield() }
    await project.holdCompiles(true)
    await #expect(throws: CancellationError.self) { try await build.value }
    await project.close()
}

/// I1: switching variants cancels the previous variant's running compile (not the new one's).
@Test func aVariantSwitchCancelsThePreviousVariantsCompile() async throws {
    let folder = try sheetFolder(["S.SchDoc": schematicFixture(["|RECORD=31"])])
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(document: folder.appending(path: "S.SchDoc"), store: DocumentStore()), started = Mutex(false)
    await project.select(variant: "V")
    let build = Task { try await project.derived(DerivedKey<Int>("compiled|V"), ["running"]) { started.withLock { $0 = true }; try await Task.sleep(for: .seconds(60)); return 1 } }
    while !started.withLock({ $0 }) { await Task.yield() }
    await project.select(variant: nil)
    await #expect(throws: CancellationError.self) { try await build.value }
    await project.close()
}

// MARK: H3 commands

/// Ticks of a point given in 10 mil units.
private func at(_ x: Int64, _ y: Int64) -> SchematicPoint { .init(x: x * 100_000, y: y * 100_000) }
/// A binary sheet with parts R1..Rn, each one pin pointing right with its hot spot at the given point (10 mil units).
private func partsSheet(_ pins: [(Int, Int)], _ extra: [String] = []) throws -> SchematicDocument {
    var records = ["|RECORD=31"]
    for (n, (x, y)) in pins.enumerated() {
        let owner = records.count
        records += ["|RECORD=1|UNIQUEID=\(String(repeating: String(UnicodeScalar(UInt8(65 + n))), count: 8))", "|RECORD=34|OWNERINDEX=\(owner)|TEXT=R\(n + 1)",
                    "|RECORD=2|OWNERINDEX=\(owner)|LOCATION.X=\(x - 10)|LOCATION.Y=\(y)|PINLENGTH=10|DESIGNATOR=1"]
    }
    return try SchematicDocument(data: schematicFixture(records + extra))
}
private func wire(_ points: SchematicPoint...) -> SchematicNode { var node = SchematicNode.altiumDefault(.wire); node.content = .path(points, closed: false); return node }
private func records(_ document: SchematicDocument, _ record: SchematicRecord) -> [(SchematicNodeID, SchematicNode)] {
    document.schematic.drawingOrder.compactMap { id in document.schematic.nodes[id].flatMap { $0.record == record ? (id, $0) : nil } }
}
private func paths(_ document: SchematicDocument) -> Set<[SchematicPoint]> {
    Set(records(document, .wire).compactMap { if case let .path(p, _) = $0.1.content { p } else { nil } })
}
private func compiled(_ document: SchematicDocument) -> CompiledProject {
    CompiledProject(sheets: [("S.SchDoc", SheetConnectivity(document.schematic))], options: .init())
}
/// The sheet saved by the writer and read again (every scripted edit must be storable).
private func reopened(_ document: SchematicDocument) throws -> SchematicDocument { try SchematicDocument(data: document.preservingData(document.schematic)) }

/// H3: a wire ending partway on another splits it there with a junction (the T), a net label names the joined net; deleting the
/// branch merges the halves back and removes the junction. The compiled netlist follows, and the writer stores each step.
@Test func wiresSplitAndMergeAtJointsWithAutomaticJunctions() throws {
    var sheet = try partsSheet([(100, 100), (300, 100), (200, 200)])
    sheet = try SchematicEdit.add(wire(at(100, 100), at(300, 100))).apply(to: sheet)
    sheet = try SchematicEdit.add(wire(at(200, 100), at(200, 200))).apply(to: sheet)
    var label = SchematicNode.altiumDefault(.netLabel); label.content = .text("SIG"); label.location = at(150, 100)
    sheet = try SchematicEdit.add(label).apply(to: sheet)
    #expect(paths(sheet) == [[at(100, 100), at(200, 100)], [at(200, 100), at(300, 100)], [at(200, 100), at(200, 200)]])
    #expect(records(sheet, .junction).map(\.1.location) == [at(200, 100)])
    let tee = compiled(try reopened(sheet))
    #expect(["R1.1", "R2.1", "R3.1"].map { tee.net(ofPin: $0)?.name } == ["SIG", "SIG", "SIG"])
    let branch = try #require(records(sheet, .wire).first { $0.1.content == .path([at(200, 100), at(200, 200)], closed: false) })
    sheet = try SchematicEdit.delete([branch.0]).apply(to: sheet)
    #expect(paths(sheet) == [[at(100, 100), at(300, 100)]] && records(sheet, .junction).isEmpty)
    let line = compiled(try reopened(sheet))
    #expect(line.net(ofPin: "R2.1")?.name == "SIG" && line.net(ofPin: "R3.1")?.name != "SIG")
}

/// H3: a pin landing partway on a wire gets a junction, a junction placed by hand stays (locked) where no joint needs it, and
/// a collinear wire continuing another merges into it.
@Test func pinsOnWiresGetJunctionsAndHandPlacedOnesStay() throws {
    var sheet = try partsSheet([(200, 100)])
    sheet = try SchematicEdit.add(wire(at(100, 100), at(300, 100))).apply(to: sheet)
    #expect(records(sheet, .junction).map(\.1.location) == [at(200, 100)])
    var dot = SchematicNode.altiumDefault(.junction); dot.location = at(100, 50)
    sheet = try SchematicEdit.add(dot).apply(to: sheet)
    sheet = try SchematicEdit.add(wire(at(300, 100), at(400, 100))).apply(to: sheet)
    #expect(paths(sheet) == [[at(100, 100), at(400, 100)]])
    #expect(Set(records(sheet, .junction).map(\.1.location)) == [at(200, 100), at(100, 50)])
    _ = try reopened(sheet)
}

/// H3: dragging a part keeps its wires connected (the wire end follows at 90 degrees, a connecting segment from the fixed end);
/// the ⌥-drag move breaks the connection; dragging a wire stretches the wire joined to it.
@Test func dragKeepsWiresConnectedAndMoveBreaksThem() throws {
    var sheet = try partsSheet([(100, 100), (300, 100)])
    sheet = try SchematicEdit.add(wire(at(100, 100), at(300, 100))).apply(to: sheet)
    let r2 = records(sheet, .component)[1].0
    let dragged = try SchematicEdit.drag([r2], dx: 0, dy: 50 * 100_000).apply(to: sheet)
    #expect(paths(dragged) == [[at(100, 100), at(100, 150), at(300, 150)]])
    let kept = compiled(try reopened(dragged))
    #expect(kept.netByPin["R1.1"] != nil && kept.netByPin["R1.1"] == kept.netByPin["R2.1"])
    let moved = try SchematicEdit.move([r2], dx: 0, dy: 50 * 100_000).apply(to: sheet)
    #expect(paths(moved) == [[at(100, 100), at(300, 100)]])
    let broken = compiled(moved)
    #expect(broken.netByPin["R1.1"] != broken.netByPin["R2.1"])
    // An L of two wires from R1: dragging the free vertical one right stretches the horizontal one.
    var l = try partsSheet([(100, 100)])
    l = try SchematicEdit.add(wire(at(100, 100), at(200, 100))).apply(to: l)
    l = try SchematicEdit.add(wire(at(200, 100), at(200, 200))).apply(to: l)
    let vertical = try #require(records(l, .wire).first { $0.1.content == .path([at(200, 100), at(200, 200)], closed: false) })
    l = try SchematicEdit.drag([vertical.0], dx: 50 * 100_000, dy: 0).apply(to: l)
    #expect(paths(l) == [[at(100, 100), at(250, 100)], [at(250, 100), at(250, 200)]])
}

/// I1: a drag prepared once per gesture (`SheetDrag`) applies at each pointer step the wiring rules the whole sheet gives,
/// reading only the records it touched; the records it names as touched are all those that changed.
@Test func aPreparedDragMatchesTheWholeSheetWiringRulesAtEachStep() throws {
    var sheet = try partsSheet([(100, 100), (300, 100), (200, 200)])
    sheet = try SchematicEdit.add(wire(at(100, 100), at(300, 100))).apply(to: sheet)
    sheet = try SchematicEdit.add(wire(at(200, 100), at(200, 200))).apply(to: sheet)
    let before = sheet.schematic, r2 = records(sheet, .component)[1].0, prepared = try SheetDrag(before, [r2])
    for (dx, dy) in [(0, 50), (30, -20), (-60, 10), (-100, 0)] {
        let step = try prepared.apply(to: before, by: at(Int64(dx), Int64(dy)))
        var whole = before, used: Set<String>?
        _ = try prepared.move(&whole, by: at(Int64(dx), Int64(dy)), used: &used); try whole.normalizeWiring(comparedTo: before)
        // New records (connecting wires) get random unique IDs.
        func rows(_ s: Schematic) -> [SchematicNode] { s.drawingOrder.map { var n = s.nodes[$0]!; n.properties["UNIQUEID"] = nil; return n } }
        #expect(rows(step.sheet) == rows(whole), "\(dx), \(dy)")
        let changes = before.changes(to: step.sheet)
        #expect(Set((changes.added + changes.changed + changes.removed).map(\.slot)).isSubset(of: step.touched.map(\.slot)), "\(dx), \(dy)")
    }
}

/// H3: rotate and mirror a part with its pin (pin direction, part `ORIENTATION` and `ISMIRRORED`), a power port, a port and an
/// elliptical arc.
@Test func rotateAndMirrorTurnPartsPortsAndPowerPorts() throws {
    var sheet = try partsSheet([(100, 100)], ["|RECORD=3|OWNERINDEX=1|LOCATION.X=95|LOCATION.Y=100|SYMBOL=1|SCALEFACTOR=10|ORIENTATION=1"])
    let part = records(sheet, .component)[0].0
    var power = SchematicNode.altiumDefault(.powerPort); power.location = at(0, 0)
    var port = SchematicNode.altiumDefault(.port); port.location = at(0, 0); port.content = .port(name: "P", width: 5_000_000, height: 1_000_000, style: 1)
    sheet = try SchematicEdit.add(power).apply(to: sheet); sheet = try SchematicEdit.add(port).apply(to: sheet)
    let (powerID, portID) = (records(sheet, .powerPort)[0].0, records(sheet, .port)[0].0)
    let turned = try SchematicEdit.rotate([part, powerID, portID], quarterTurns: 1, pivot: at(0, 0)).apply(to: sheet)
    let pin = try #require(turned.schematic.all(SchematicPin.init).first)
    #expect(pin.orientation == 1 && pin.hotspot == at(-100, 100) && turned.schematic.nodes[part]!.orientation == 1)
    #expect(turned.schematic.nodes[powerID]!.orientation == 2)
    // The port's left (arrow) end at the origin turns to its bottom end: a vertical port from its top at (0, 50), arrow at the bottom.
    #expect(turned.schematic.nodes[portID]!.location == at(0, 50) && turned.schematic.nodes[portID]!.content == .port(name: "P", width: 5_000_000, height: 1_000_000, style: 6))
    let mirrored = try SchematicEdit.mirror([part, portID], axis: 0).apply(to: sheet)
    let flipped = try #require(mirrored.schematic.all(SchematicPin.init).first)
    #expect(flipped.orientation == 2 && flipped.hotspot == at(-100, 100) && mirrored.schematic.nodes[part]!.mirrored)
    let glyph = try #require(records(try reopened(mirrored), .ieeeSymbol).first?.1)
    #expect(glyph.mirrored && glyph.orientation == 3 && glyph.location == at(-95, 100))
    #expect(mirrored.schematic.nodes[portID]!.location == at(-50, 0) && mirrored.schematic.nodes[portID]!.content == .port(name: "P", width: 5_000_000, height: 1_000_000, style: 2))
    _ = try reopened(turned); _ = try reopened(mirrored)
    // An elliptical arc turned a quarter swaps its radii.
    var arc = SchematicNode.altiumDefault(.ellipticalArc); arc.content = .arc(radiusX: 200, radiusY: 100, start: 0, end: 90)
    sheet = try SchematicEdit.add(arc).apply(to: sheet)
    let arcID = records(sheet, .ellipticalArc)[0].0
    #expect(try SchematicEdit.rotate([arcID], quarterTurns: 1, pivot: .init()).apply(to: sheet).schematic.nodes[arcID]!.content == .arc(radiusX: 100, radiusY: 200, start: 90, end: 180))
}

/// H3: every command is one transaction that undoes to the version before and redoes to the one after.
@Test func everySheetCommandUndoesAndRedoes() async throws {
    let folder = try sheetFolder(["S.SchDoc": schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=AAAAAAAA", "|RECORD=34|OWNERINDEX=1|TEXT=R1",
        "|RECORD=2|OWNERINDEX=1|LOCATION.X=90|LOCATION.Y=100|PINLENGTH=10|DESIGNATOR=1", "|RECORD=25|TEXT=A|LOCATION.X=10|LOCATION.Y=0"])])
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "S.SchDoc"), project = try await ProjectSession.open(document: url, store: DocumentStore())
    let editor = try await project.sheetEditor(at: url.path), sheet = await editor.current.document
    let (part, labelID) = (records(sheet, .component)[0].0, records(sheet, .netLabel)[0].0)
    var renamed = sheet.schematic.nodes[labelID]!; renamed.content = .text("B")
    let commands: [SchematicEdit] = [.add(wire(at(100, 100), at(200, 100))), .replace(labelID, renamed), .move([labelID], dx: 100_000, dy: 0),
        .rotate([part], quarterTurns: 1, pivot: at(100, 100)), .mirror([part], axis: 0), .drag([part], dx: 0, dy: 100_000), .delete([part])]
    for command in commands {
        let before = await editor.current.document.schematic
        _ = try await editor.apply([command], base: await editor.current.token)
        let after = await editor.current.document.schematic
        #expect(!after.hasSameContent(as: before))
        _ = try await editor.undo(); #expect(await editor.current.document.schematic.hasSameContent(as: before))
        _ = try await editor.redo(); #expect(await editor.current.document.schematic.hasSameContent(as: after))
    }
    try await editor.save()
    #expect(records(try SchematicDocument(contentsOf: url), .component).isEmpty)
    await project.close()
}

/// H3: refused commands publish nothing: an empty selection, the sheet record, a pin or designator without its part, a rotated
/// sheet symbol, a part added without its symbol, a one-point wire, more than three quarter turns, a part's footprint link.
@Test func refusedSheetCommandsPublishNothing() async throws {
    let folder = try sheetFolder(["S.SchDoc": schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=AAAAAAAA", "|RECORD=34|OWNERINDEX=1|TEXT=R1",
        "|RECORD=2|OWNERINDEX=1|LOCATION.X=90|LOCATION.Y=100|PINLENGTH=10|DESIGNATOR=1", "|RECORD=15|LOCATION.X=0|LOCATION.Y=100|XSIZE=50|YSIZE=20",
        "|RECORD=44|OWNERINDEX=1", "|RECORD=45|OWNERINDEX=5|MODELNAME=R0603|MODELTYPE=PCBLIB"])])
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "S.SchDoc"), project = try await ProjectSession.open(document: url, store: DocumentStore())
    let editor = try await project.sheetEditor(at: url.path), sheet = await editor.current.document
    let order = sheet.schematic.drawingOrder
    let refused: [SchematicEdit] = [.move([], dx: 1, dy: 0), .move([order[0]], dx: 1, dy: 0), .move([order[3]], dx: 1, dy: 0), .delete([order[2]]),
        .rotate([order[4]], quarterTurns: 1, pivot: .init()), .mirror([order[4]], axis: 0), .add(SchematicNode.altiumDefault(.component)),
        .add(wire(at(0, 0))), .rotate([order[1]], quarterTurns: 4, pivot: .init()), .delete([order[6]]),
        .remove([]), .remove([order[0]]), .remove([order[2]]), .remove([order[3]]), .remove([order[6]])]
    for command in refused {
        await #expect(throws: CommandError.self) { try await editor.apply([command], base: await editor.current.token) }
    }
    #expect(await editor.state().undoCount == 0)
    await project.close()
}

/// H3 DoD on a corpus sheet (skipped without the corpus): dragging its most connected part off the grid keeps every compiled
/// net's members; the ⌥-drag move leaves its pins on no other part's net. Edits are made on a copy (in memory, then saved
/// through the writer and read again).
@Test func draggingACorpusPartKeepsItsNetlist() throws {
    let url = Corpus.root.appending(path: "openrex-v1i1/design/[26] - PWR PMIC.SchDoc")
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Corpus sheet missing: \(url.path)") }
    let sheet = try SchematicDocument(contentsOf: url)
    func partition(_ project: CompiledProject) -> Set<Set<String>> {
        Set(project.nets.map { Set($0.members.map { "\($0.designator).\($0.pin)" }) }.filter { $0.count > 1 })
    }
    let before = compiled(sheet), components = SchematicObjects(sheet.schematic).components
    func pins(_ c: SchematicComponent) -> Int { before.netByPin.keys.filter { $0.hasPrefix(c.reference + ".") }.count }
    let part = try #require(components.max { pins($0) < pins($1) })
    // Off the 10 mil grid, so no moved wire lands on another object.
    let dragged = try reopened(try SchematicEdit.drag([part.id], dx: 330_000, dy: 270_000).apply(to: sheet))
    #expect(pins(part) > 10); #expect(paths(dragged) != paths(sheet)); #expect(partition(compiled(dragged)) == partition(before))
    let moved = compiled(try SchematicEdit.move([part.id], dx: 330_000, dy: 270_000).apply(to: sheet))
    let ids = Set(sheet.schematic.all(SchematicPin.init).filter { $0.owner == part.id && !$0.hidden }.map(\.id))
    let nets = moved.nets.filter { $0.members.contains { ids.contains($0.id) } }
    #expect(!nets.isEmpty && nets.allSatisfy { $0.members.count == 1 })
}

/// H3 review: a port away from the origin moves, turns and mirrors once (both ends from its stored end), and a wire on its far
/// end follows a drag.
@Test func portsAwayFromTheOriginTransformOnce() throws {
    var sheet = try partsSheet([])
    var port = SchematicNode.altiumDefault(.port); port.location = at(100, 100)
    sheet = try SchematicEdit.add(port).apply(to: sheet); sheet = try SchematicEdit.add(wire(at(150, 100), at(250, 100))).apply(to: sheet)
    let id = records(sheet, .port)[0].0
    #expect(try SchematicEdit.move([id], dx: 10 * 100_000, dy: 0).apply(to: sheet).schematic.nodes[id]!.location == at(110, 100))
    let turned = try SchematicEdit.rotate([id], quarterTurns: 1, pivot: .init()).apply(to: sheet).schematic.nodes[id]!
    #expect(turned.location == at(-100, 150) && turned.content == .port(name: "Port", width: 5_000_000, height: 1_000_000, style: 7))
    #expect(try SchematicEdit.mirror([id], axis: 0).apply(to: sheet).schematic.nodes[id]!.location == at(-150, 100))
    let dragged = try SchematicEdit.drag([id], dx: 0, dy: 50 * 100_000).apply(to: sheet)
    #expect(dragged.schematic.nodes[id]!.location == at(100, 150) && paths(dragged).contains { $0.first == at(150, 150) || $0.last == at(150, 150) })
}

/// H3 review: a pin partway along a wire stays on its net when its part is dragged (through save and reopen).
@Test func draggingAPinPartwayAlongAWireKeepsItConnected() throws {
    var sheet = try partsSheet([(100, 100), (300, 100), (200, 100)])
    sheet = try SchematicEdit.add(wire(at(100, 100), at(300, 100))).apply(to: sheet)
    let r3 = records(sheet, .component)[2].0
    let nets = compiled(try reopened(try SchematicEdit.drag([r3], dx: 0, dy: 50 * 100_000).apply(to: sheet)))
    #expect(nets.netByPin["R1.1"] != nil && ["R2.1", "R3.1"].allSatisfy { nets.netByPin[$0] == nets.netByPin["R1.1"] })
}

/// H3 review: collinear wires whose other fields differ stay two (a merge would lose the gone record's fields).
@Test func unlikeWiresDoNotMerge() throws {
    var sheet = try partsSheet([])
    var odd = wire(at(100, 100), at(200, 100)); odd.properties["FOO"] = "1"
    sheet = try SchematicEdit.add(odd).apply(to: sheet); sheet = try SchematicEdit.add(wire(at(200, 100), at(300, 100))).apply(to: sheet)
    #expect(paths(sheet).count == 2)
}

private func harness(_ points: SchematicPoint...) -> SchematicNode { var node = SchematicNode.altiumDefault(.signalHarness); node.content = .path(points, closed: false); return node }
private func harnesses(_ document: SchematicDocument) -> Set<[SchematicPoint]> {
    Set(records(document, .signalHarness).compactMap { if case let .path(p, _) = $0.1.content { p } else { nil } })
}

/// DF-155: a signal harness ending partway on another splits it there, with no junction (Altium's harness T joints have none);
/// deleting the branch merges the halves back, as does a collinear harness continuing it. A wire ending partway on a harness
/// splits neither (another kind). The writer stores each step.
@Test func signalHarnessesSplitAndMergeAtJointsWithoutJunctions() throws {
    var sheet = try partsSheet([])
    sheet = try SchematicEdit.add(harness(at(100, 100), at(300, 100))).apply(to: sheet)
    sheet = try reopened(try SchematicEdit.add(harness(at(200, 100), at(200, 200))).apply(to: sheet))
    #expect(harnesses(sheet) == [[at(100, 100), at(200, 100)], [at(200, 100), at(300, 100)], [at(200, 100), at(200, 200)]])
    #expect(records(sheet, .junction).isEmpty)
    let branch = try #require(records(sheet, .signalHarness).first { $0.1.content == .path([at(200, 100), at(200, 200)], closed: false) })
    sheet = try reopened(try SchematicEdit.delete([branch.0]).apply(to: sheet))
    #expect(harnesses(sheet) == [[at(100, 100), at(300, 100)]])
    sheet = try SchematicEdit.add(wire(at(150, 100), at(150, 200))).apply(to: sheet)
    #expect(harnesses(sheet) == [[at(100, 100), at(300, 100)]] && paths(sheet) == [[at(150, 100), at(150, 200)]] && records(sheet, .junction).isEmpty)
    sheet = try reopened(try SchematicEdit.add(harness(at(300, 100), at(400, 100))).apply(to: sheet))
    #expect(harnesses(sheet) == [[at(100, 100), at(400, 100)]])
}

/// DF-155: an unlocked junction lying only on harnesses (the compile joins them through it) stays when a harness edit touches it.
@Test func aJunctionOnlyOnHarnessesStaysWhenAHarnessEditTouchesIt() throws {
    var sheet = try partsSheet([])
    sheet = try SchematicEdit.add(harness(at(100, 100), at(300, 100))).apply(to: sheet)
    sheet = try SchematicEdit.add(harness(at(200, 50), at(200, 150))).apply(to: sheet)
    var junction = SchematicNode.altiumDefault(.junction); junction.location = at(200, 100)
    sheet = try reopened(try SchematicEdit.add(junction).apply(to: sheet))
    #expect(records(sheet, .junction).count == 1)
    sheet = try reopened(try SchematicEdit.add(harness(at(200, 100), at(250, 100))).apply(to: sheet))
    #expect(records(sheet, .junction).count == 1)
}

/// DF-155: a harness split is one transaction: undo gives the unsplit harness back, redo the split, and the save stores it.
@Test func aSignalHarnessSplitUndoesAndSaves() async throws {
    let folder = try sheetFolder(["S.SchDoc": schematicFixture(["|RECORD=31", "|RECORD=218|LOCATIONCOUNT=2|X1=100|Y1=100|X2=300|Y2=100"])])
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "S.SchDoc"), project = try await ProjectSession.open(document: url, store: DocumentStore())
    let editor = try await project.sheetEditor(at: url.path), before = await editor.current.document.schematic
    _ = try await editor.apply([.add(harness(at(200, 100), at(200, 200)))], base: await editor.current.token)
    let split = await editor.current.document
    #expect(harnesses(split) == [[at(100, 100), at(200, 100)], [at(200, 100), at(300, 100)], [at(200, 100), at(200, 200)]])
    _ = try await editor.undo(); #expect(await editor.current.document.schematic.hasSameContent(as: before))
    _ = try await editor.redo(); #expect(await editor.current.document.schematic.hasSameContent(as: split.schematic))
    try await editor.save()
    #expect(harnesses(try SchematicDocument(contentsOf: url)) == harnesses(split))
    await project.close()
}

/// H3 review: an image turns and mirrors its picture in its unturned box, whose centre follows.
@Test func imagesTurnAndMirrorTheirPicture() throws {
    var sheet = try partsSheet([])
    var image = SchematicNode(recordKind: SchematicRecord.image.rawValue, content: .image(corner: at(40, 20))); image.properties["FILENAME"] = "a.png"
    sheet = try SchematicEdit.add(image).apply(to: sheet)
    let id = records(sheet, .image)[0].0
    let turned = try #require(records(try reopened(try SchematicEdit.rotate([id], quarterTurns: 1, pivot: .init()).apply(to: sheet)), .image).first?.1)
    #expect(turned.location == at(-30, 10) && turned.content == .image(corner: at(10, 30)) && turned.orientation == 1 && !turned.mirrored)
    let flipped = try #require(records(try reopened(try SchematicEdit.mirror([id], axis: 0).apply(to: sheet)), .image).first?.1)
    #expect(flipped.location == at(-40, 0) && flipped.content == .image(corner: at(0, 20)) && flipped.orientation == 0 && flipped.mirrored)
}

/// H3 review: arcs, elliptical arcs and ellipses placed through points (`sheet-script place`, the SchLib tools) keep their
/// radii and angles once saved; an added copy gets a new unique ID.
@Test func placedCurvesKeepTheirGeometryAndCopiesGetNewIDs() throws {
    var sheet = try partsSheet([])
    for (record, points) in [(SchematicRecord.arc, [at(0, 0), at(30, 0), at(0, 30)]), (.ellipticalArc, [at(0, 0), at(30, 0), at(0, 20), at(0, 20), at(-30, 0)]),
                             (.ellipse, [at(0, 0), at(30, 0), at(0, 20)])] {
        var node = SchematicNode.altiumDefault(record); try node.place(through: points); sheet = try SchematicEdit.add(node).apply(to: sheet)
    }
    let saved = try reopened(sheet)
    #expect(records(saved, .arc)[0].1.content == .arc(radiusX: 3_000_000, radiusY: 3_000_000, start: 0, end: 90))
    #expect(records(saved, .ellipticalArc)[0].1.content == .arc(radiusX: 3_000_000, radiusY: 2_000_000, start: 90, end: 180))
    #expect(records(saved, .ellipse)[0].1.content == .ellipse(radiusX: 3_000_000, radiusY: 2_000_000))
    let arc = records(sheet, .arc)[0].1
    let copied = try SchematicEdit.add(arc).apply(to: sheet)
    #expect(Set(records(copied, .arc).map(\.1.uniqueID)).count == 2)
}

/// H3 review 2: a net label on a wire the drag reshapes goes along, so the pins keep its net (through save and reopen).
@Test func dragTakesNetLabelsAlongTheirWire() throws {
    var sheet = try partsSheet([(100, 100), (300, 100)])
    sheet = try SchematicEdit.add(wire(at(100, 100), at(300, 100))).apply(to: sheet)
    var label = SchematicNode.altiumDefault(.netLabel); label.content = .text("SIG"); label.location = at(200, 100)
    sheet = try SchematicEdit.add(label).apply(to: sheet)
    let dragged = try reopened(try SchematicEdit.drag([records(sheet, .component)[1].0], dx: 0, dy: 50 * 100_000).apply(to: sheet))
    #expect(records(dragged, .netLabel).map(\.1.location) == [at(200, 150)])
    let nets = compiled(dragged)
    #expect(nets.net(ofPin: "R1.1")?.name == "SIG" && nets.net(ofPin: "R2.1")?.name == "SIG")
    // Review 3: a Z of three wires, SIG on the vertical one, which the drag removes (R2 down to the lower horizontal's level).
    var z = try partsSheet([(100, 100), (300, 200)])
    for w in [wire(at(100, 100), at(200, 100)), wire(at(200, 100), at(200, 200)), wire(at(200, 200), at(300, 200))] { z = try SchematicEdit.add(w).apply(to: z) }
    label.location = at(200, 150); z = try SchematicEdit.add(label).apply(to: z)
    let collapsed = try reopened(try SchematicEdit.drag([records(z, .component)[1].0], dx: 0, dy: -100 * 100_000).apply(to: z))
    #expect(paths(collapsed) == [[at(100, 100), at(300, 100)]] && records(collapsed, .netLabel).map(\.1.location) == [at(200, 100)])
    let zNets = compiled(collapsed)
    #expect(zNets.net(ofPin: "R1.1")?.name == "SIG" && zNets.net(ofPin: "R2.1")?.name == "SIG")
}

/// B1822 (owner option a): a power port on a moved part's pin goes with it, as a net label does; a wire there still follows.
@Test func dragTakesAPowerPortOnAMovedPinAlong() throws {
    var sheet = try partsSheet([(100, 100), (300, 100)])
    sheet = try SchematicEdit.add(wire(at(100, 100), at(300, 100))).apply(to: sheet)
    var power = SchematicNode.altiumDefault(.powerPort); power.content = .power(name: "VCC", style: 0); power.location = at(300, 100)
    sheet = try SchematicEdit.add(power).apply(to: sheet)
    let dragged = try reopened(try SchematicEdit.drag([records(sheet, .component)[1].0], dx: 0, dy: 50 * 100_000).apply(to: sheet))
    #expect(records(dragged, .powerPort).map(\.1.location) == [at(300, 150)])
    #expect(paths(dragged).contains { $0.contains(at(300, 150)) })
    let nets = compiled(dragged)
    #expect(nets.net(ofPin: "R1.1")?.name == "VCC" && nets.net(ofPin: "R2.1")?.name == "VCC")
    // A power port on a pin that stays does not move.
    let other = try reopened(try SchematicEdit.drag([records(sheet, .component)[0].0], dx: 0, dy: 50 * 100_000).apply(to: sheet))
    #expect(records(other, .powerPort).map(\.1.location) == [at(300, 100)])
}

/// H3 review 3: dragging the branch of an imported T (no trunk vertex at the joint) keeps it on the trunk (save and reopen).
@Test func draggingTheBranchOfAnUnsplitTKeepsItConnected() throws {
    var sheet = try partsSheet([(100, 100), (300, 100)], ["|RECORD=27|LOCATIONCOUNT=2|X1=100|Y1=100|X2=300|Y2=100", "|RECORD=27|LOCATIONCOUNT=2|X1=200|Y1=100|X2=200|Y2=200",
                                                         "|RECORD=25|LOCATION.X=200|LOCATION.Y=200|TEXT=SIG"])
    let branch = try #require(records(sheet, .wire).first { $0.1.content == .path([at(200, 100), at(200, 200)], closed: false) })
    sheet = try reopened(try SchematicEdit.drag([branch.0], dx: 50 * 100_000, dy: 50 * 100_000).apply(to: sheet))
    let nets = compiled(sheet)
    #expect(nets.net(ofPin: "R1.1")?.name == "SIG" && nets.net(ofPin: "R2.1")?.name == "SIG")
}

/// H3 review 2: two pins sharing a wire end stay on its net whichever of them is dragged (both record orders).
@Test func draggingOneOfTwoPinsOnAWireEndKeepsBothConnected() throws {
    var sheet = try partsSheet([(100, 100), (100, 100), (300, 100)])
    sheet = try SchematicEdit.add(wire(at(100, 100), at(300, 100))).apply(to: sheet)
    for part in records(sheet, .component).prefix(2).map(\.0) {
        let dragged = try reopened(try SchematicEdit.drag([part], dx: 0, dy: 50 * 100_000).apply(to: sheet)), nets = compiled(dragged)
        #expect(nets.netByPin["R1.1"] != nil && ["R2.1", "R3.1"].allSatisfy { nets.netByPin[$0] == nets.netByPin["R1.1"] })
        // Review 2 (I5): one wire joins the two pins, not a stub over the engine's connecting segment.
        #expect(paths(dragged) == [[at(100, 100), at(300, 100)], [at(100, 100), at(100, 150)]] && records(dragged, .wire).count == 2)
    }
}

/// H3 review 2: dragging a bus stretches the bus joined to it, as wires do (a U of buses: the right side dragged right).
@Test func draggingABusStretchesTheBusJoinedToIt() throws {
    func bus(_ points: SchematicPoint...) -> SchematicNode { var node = SchematicNode.altiumDefault(.bus); node.content = .path(points, closed: false); return node }
    var sheet = try partsSheet([])
    for b in [bus(at(100, 200), at(100, 100)), bus(at(100, 100), at(200, 100)), bus(at(200, 100), at(200, 200))] { sheet = try SchematicEdit.add(b).apply(to: sheet) }
    sheet = try reopened(try SchematicEdit.drag([records(sheet, .bus)[2].0], dx: 50 * 100_000, dy: 0).apply(to: sheet))
    #expect(records(sheet, .bus).map(\.1.content) == [[at(100, 200), at(100, 100)], [at(100, 100), at(250, 100)], [at(250, 100), at(250, 200)]].map { .path($0, closed: false) })
}

/// I3: a pin 0.79 mil off a wire's end, or off its middle, is on its net (the compile's 1 mil): dragging its part keeps it
/// there with the offset (through save and reopen).
@Test func draggingAPinWithinAMilOfAWireKeepsItConnected() throws {
    let off: Int64 = 7_900
    func shifted(_ p: SchematicPoint, _ dx: Int64) -> SchematicPoint { .init(x: p.x + dx, y: p.y) }
    var sheet = try partsSheet([(100, 100), (300, 100), (200, 200)])
    sheet = try SchematicEdit.add(wire(at(100, 100), shifted(at(300, 100), -off))).apply(to: sheet)
    sheet = try SchematicEdit.add(wire(shifted(at(200, 150), off), shifted(at(200, 250), off))).apply(to: sheet)
    var label = SchematicNode.altiumDefault(.netLabel); label.content = .text("B"); label.location = shifted(at(200, 250), off)
    sheet = try SchematicEdit.add(label).apply(to: sheet)
    let before = compiled(sheet), parts = records(sheet, .component).map(\.0)
    #expect(before.netByPin["R1.1"] != nil && before.netByPin["R1.1"] == before.netByPin["R2.1"] && before.net(ofPin: "R3.1")?.name == "B")
    let down = try reopened(try SchematicEdit.drag([parts[1]], dx: 0, dy: -50 * 100_000).apply(to: sheet))
    #expect(paths(down).contains([at(100, 100), at(100, 50), shifted(at(300, 50), -off)]))
    let nets = compiled(down)
    #expect(nets.netByPin["R1.1"] != nil && nets.netByPin["R1.1"] == nets.netByPin["R2.1"])
    let right = try reopened(try SchematicEdit.drag([parts[2]], dx: 50 * 100_000, dy: 0).apply(to: sheet))
    #expect(compiled(right).net(ofPin: "R3.1")?.name == "B" && paths(right).contains([shifted(at(250, 150), off), shifted(at(250, 200), off), shifted(at(250, 250), off)]))
}

/// I3: two wires crossing at a junction (no vertex there) are one net: dragging one takes the other along, the junction with
/// the joint; a polyline's interior vertex partway along a wire is a joint too (save and reopen).
@Test func draggingAWireKeepsJunctionCrossingsAndInteriorVerticesConnected() throws {
    var sheet = try partsSheet([(100, 100), (200, 200)], ["|RECORD=27|LOCATIONCOUNT=2|X1=100|Y1=100|X2=300|Y2=100", "|RECORD=27|LOCATIONCOUNT=2|X1=200|Y1=0|X2=200|Y2=200",
                                                         "|RECORD=29|LOCATION.X=200|LOCATION.Y=100"])
    #expect(compiled(sheet).netByPin["R1.1"] == compiled(sheet).netByPin["R2.1"])
    sheet = try reopened(try SchematicEdit.drag([records(sheet, .wire)[0].0], dx: 0, dy: 50 * 100_000).apply(to: sheet))
    let nets = compiled(sheet)
    #expect(nets.netByPin["R1.1"] != nil && nets.netByPin["R1.1"] == nets.netByPin["R2.1"] && records(sheet, .junction).map(\.1.location) == [at(200, 150)])
    var poly = try partsSheet([(100, 100), (300, 100), (200, 200)], ["|RECORD=27|LOCATIONCOUNT=2|X1=100|Y1=100|X2=300|Y2=100",
                                                                     "|RECORD=27|LOCATIONCOUNT=3|X1=200|Y1=200|X2=200|Y2=100|X3=200|Y3=50"])
    poly = try reopened(try SchematicEdit.drag([records(poly, .wire)[0].0], dx: 0, dy: 30 * 100_000).apply(to: poly))
    let polyNets = compiled(poly)
    #expect(polyNets.netByPin["R1.1"] != nil && ["R2.1", "R3.1"].allSatisfy { polyNets.netByPin[$0] == polyNets.netByPin["R1.1"] })
    // Review 3: a junction 0.8 mil off the crossing joins both wires too; it goes along.
    var off = try partsSheet([(100, 100), (200, 200)], ["|RECORD=27|LOCATIONCOUNT=2|X1=100|Y1=100|X2=300|Y2=100", "|RECORD=27|LOCATIONCOUNT=2|X1=200|Y1=0|X2=200|Y2=200",
                                                       "|RECORD=29|LOCATION.X=200|LOCATION.Y=100|LOCATION.Y_FRAC=8000"])
    #expect(compiled(off).netByPin["R1.1"] == compiled(off).netByPin["R2.1"])
    off = try reopened(try SchematicEdit.drag([records(off, .wire)[0].0], dx: 0, dy: 50 * 100_000).apply(to: off))
    let offNets = compiled(off)
    #expect(offNets.netByPin["R1.1"] != nil && offNets.netByPin["R1.1"] == offNets.netByPin["R2.1"])
    #expect(records(off, .junction).map(\.1.location) == [at(200, 150)])   // the wiring rules put it on the joint
}

/// I3: a dragged harness connector keeps its entries' wires and its signal harness, so the pins keep `BUS.P0` and `BUS.P1`
/// (save and reopen).
@Test func draggingAHarnessConnectorKeepsItsWiresAndHarness() throws {
    var sheet = try partsSheet([(100, 100), (100, 80)])
    sheet = try SchematicEdit.insert(.placing(.harnessConnector, through: [at(200, 110), at(220, 70)], text: "HT")).apply(to: sheet)
    for (name, y) in [("P0", Int64(100)), ("P1", 80)] {
        sheet = try on(records(sheet, .harnessConnector)[0], .harnessEntry, at: at(200, y), name).apply(to: sheet)
        sheet = try SchematicEdit.add(wire(at(100, y), at(200, y))).apply(to: sheet)
    }
    sheet = try SchematicEdit.insert(.placing(.signalHarness, through: [at(220, 90), at(260, 90)])).apply(to: sheet)
    sheet = try SchematicEdit.insert(.placing(.netLabel, through: [at(260, 90)], text: "BUS")).apply(to: sheet)
    let before = records(sheet, .signalHarness).map(\.1.content)
    var joined = sheet
    sheet = try reopened(try SchematicEdit.drag([records(sheet, .harnessConnector)[0].0], dx: 30 * 100_000, dy: 10 * 100_000).apply(to: sheet))
    let project = compiled(sheet)
    #expect(records(sheet, .signalHarness).map(\.1.content) != before)
    #expect(project.net(ofPin: "R1.1")?.name == "BUS.P0" && project.net(ofPin: "R2.1")?.name == "BUS.P1")
    // Review 2: the two entries' wires joined by a wire whose end is 0.5 mil off P1's: dragging it leaves P1's wire, splitting
    // R1 from R2 though both stay on the harness (each member is its own).
    let gap = wire(at(150, 100), .init(x: at(150, 80).x, y: at(150, 80).y + 5_000))
    joined = try SchematicEdit.add(gap).apply(to: joined)
    #expect(compiled(joined).netByPin["R1.1"] == compiled(joined).netByPin["R2.1"])
    let link = try #require(records(joined, .wire).first { $0.1.content == gap.content }).0
    #expect(throws: CommandError.self) { try SchematicEdit.drag([link], dx: 0, dy: 50 * 100_000).apply(to: joined) }
}

/// DF-159: two wires of different groups under one bus entry's wire end (a crossing without a junction) do not refuse its slide.
@Test func aBusEntryOnTwoCrossingWiresRefusesASlideThatJoinsTheirNets() throws {
    let joins = CommandError.refused(reason: "This drag would join two nets at the bus entry")
    let sheet = try partsSheet([], ["|RECORD=26|LOCATIONCOUNT=2|X1=300|Y1=0|X2=300|Y2=200", "|RECORD=37|LOCATION.X=290|LOCATION.Y=110|CORNER.X=300|CORNER.Y=100",
                                    "|RECORD=27|LOCATIONCOUNT=2|X1=250|Y1=110|X2=330|Y2=110", "|RECORD=27|LOCATIONCOUNT=2|X1=290|Y1=60|X2=290|Y2=160"])
    #expect(throws: joins) { try SchematicEdit.drag([records(sheet, .busEntry)[0].0], dx: 0, dy: 20 * 100_000).apply(to: sheet) }
    // With pins R1/R2 on the two wires (two nets): the slide would short them at the entry; refused, sheet untouched.
    let pins = try partsSheet([(250, 110), (290, 60)], ["|RECORD=26|LOCATIONCOUNT=2|X1=300|Y1=0|X2=300|Y2=200", "|RECORD=37|LOCATION.X=290|LOCATION.Y=110|CORNER.X=300|CORNER.Y=100",
                                                       "|RECORD=27|LOCATIONCOUNT=2|X1=250|Y1=110|X2=330|Y2=110", "|RECORD=27|LOCATIONCOUNT=2|X1=290|Y1=60|X2=290|Y2=160"])
    let before = compiled(pins)
    #expect(before.netByPin["R1.1"] != nil && before.netByPin["R2.1"] != nil && before.netByPin["R1.1"] != before.netByPin["R2.1"])
    #expect(throws: joins) { try SchematicEdit.drag([records(pins, .busEntry)[0].0], dx: 0, dy: 20 * 100_000).apply(to: pins) }
    // Conflicting connections: the horizontal wire is two pieces 0.5 mil apart (one group) and the entry holds only the right
    // one, so sliding takes it off the left piece and R1 off the wire's group; refused.
    let split = try partsSheet([(250, 110), (290, 60)], ["|RECORD=26|LOCATIONCOUNT=2|X1=300|Y1=0|X2=300|Y2=200", "|RECORD=37|LOCATION.X=290|LOCATION.Y=110|CORNER.X=300|CORNER.Y=100",
                                                        "|RECORD=27|LOCATIONCOUNT=2|X1=250|Y1=110|X2=270|Y2=110", "|RECORD=27|LOCATIONCOUNT=2|X1=270|X1_FRAC=5000|Y1=110|X2=330|Y2=110",
                                                        "|RECORD=27|LOCATIONCOUNT=2|X1=290|Y1=60|X2=290|Y2=160"])
    #expect(compiled(split).netByPin["R1.1"] != nil)
    #expect(throws: CommandError.self) { try SchematicEdit.drag([records(split, .busEntry)[0].0], dx: 0, dy: 20 * 100_000).apply(to: split) }
}

/// DF-160: a diagonal's foot is a whole-tick point exactly on the line (45 degrees and not), the nearest such point.
@Test func aDiagonalFootLiesExactlyOnTheLine() {
    let a = SchematicPoint(x: 0, y: 0)
    let b45 = SchematicPoint(x: 1_000_000, y: 1_000_000), p45 = foot(.init(x: 700_003, y: 300_001), a, b45)
    #expect(p45 == .init(x: 500_002, y: 500_002) && strictlyInside(p45, a, b45))
    let b = SchematicPoint(x: 300_000, y: 100_000), p = foot(.init(x: 150_001, y: 49_999), a, b)
    #expect(strictlyInside(p, a, b) && abs(p.x - 150_000) <= 3 && abs(p.y - 50_000) <= 1)
    // No whole tick inside (step 3,1 with 3 ticks): the nearer end.
    #expect(foot(.init(x: 2, y: 1), a, .init(x: 3, y: 1)) == .init(x: 3, y: 1))
    // Beyond +-2^62 ticks (Int64.min included): the start, no cut, no trap.
    let far = SchematicPoint(x: .min, y: .max)
    #expect(foot(far, far, a) == far && foot(a, a, far) == a && !strictlyInside(a, far, far) && !strictlyInside(.init(x: 1, y: 1), a, far))
}

/// DF-159 (review 5): an entry on one net slid along its bus onto another net's wire would join the two nets; refused.
@Test func aBusEntrySlidOntoAnotherNetsWireIsRefused() throws {
    let sheet = try partsSheet([(250, 110), (250, 150)], ["|RECORD=26|LOCATIONCOUNT=2|X1=300|Y1=0|X2=300|Y2=200", "|RECORD=37|LOCATION.X=290|LOCATION.Y=110|CORNER.X=300|CORNER.Y=100",
                                                         "|RECORD=27|LOCATIONCOUNT=2|X1=250|Y1=110|X2=290|Y2=110", "|RECORD=27|LOCATIONCOUNT=2|X1=250|Y1=150|X2=290|Y2=150"])
    let nets = compiled(sheet)
    #expect(nets.netByPin["R1.1"] != nil && nets.netByPin["R1.1"] != nets.netByPin["R2.1"])
    let entry = records(sheet, .busEntry)[0].0
    #expect(throws: CommandError.refused(reason: "This drag would join two nets at the bus entry")) { try SchematicEdit.drag([entry], dx: 0, dy: 40 * 100_000).apply(to: sheet) }
    #expect(throws: Never.self) { try SchematicEdit.drag([entry], dx: 0, dy: 20 * 100_000).apply(to: sheet) }
}

/// DF-159 (review 6): a net label dragged with the entry joins its old net to the wire it lands on; refused. Two groups already
/// one net (the same label name) are still refused: equal namer text is not proof of one compiled net (documented limit).
@Test func aBusEntryDragJoiningTwoGroupsIsRefusedEvenWithTheSameNetLabel() throws {
    let joins = CommandError.refused(reason: "This drag would join two nets at the bus entry")
    let bus = ["|RECORD=26|LOCATIONCOUNT=2|X1=300|Y1=0|X2=300|Y2=200", "|RECORD=37|LOCATION.X=290|LOCATION.Y=110|CORNER.X=300|CORNER.Y=100"]
    // A label off any wire (its own net "A") carried onto the wire the entry lands on.
    let sheet = try partsSheet([(250, 150)], bus + ["|RECORD=27|LOCATIONCOUNT=2|X1=280|Y1=110|X2=290|Y2=110", "|RECORD=27|LOCATIONCOUNT=2|X1=250|Y1=150|X2=290|Y2=150",
                                                    "|RECORD=25|TEXT=A|LOCATION.X=270|LOCATION.Y=110"])
    let entry = records(sheet, .busEntry)[0].0, label = records(sheet, .netLabel)[0].0
    #expect(throws: joins) { try SchematicEdit.drag([entry, label], dx: 0, dy: 40 * 100_000).apply(to: sheet) }
    // Two wires carrying the same label name: still refused (no same-name exemption).
    let named = try partsSheet([(250, 110), (250, 150)], bus + ["|RECORD=27|LOCATIONCOUNT=2|X1=250|Y1=110|X2=290|Y2=110", "|RECORD=27|LOCATIONCOUNT=2|X1=250|Y1=150|X2=290|Y2=150",
                                                                 "|RECORD=25|TEXT=A|LOCATION.X=260|LOCATION.Y=110", "|RECORD=25|TEXT=A|LOCATION.X=260|LOCATION.Y=150"])
    #expect(compiled(named).netByPin["R1.1"] == compiled(named).netByPin["R2.1"])
    #expect(throws: joins) { try SchematicEdit.drag([records(named, .busEntry)[0].0], dx: 0, dy: 40 * 100_000).apply(to: named) }
}

/// DF-160: cuts past the midpoint of a near-limit diagonal still sort nearest the start first (no Int64 overflow in the distance).
@Test func cutsPastTheMidpointOfANearLimitDiagonalSortByDistance() {
    let k: Int64 = 1 << 20, lim: Int64 = 1 << 62
    let a = SchematicPoint(x: -lim + k, y: -lim + k), b = SchematicPoint(x: lim - k, y: lim - k)
    let ts: [Int64] = [3, 1 << 61, (1 << 62) + 5, lim - 4 * k, (lim - 3 * k) - 1, lim - 2 * k]
    let cuts = ts.map { SchematicPoint(x: -lim + k + $0, y: -lim + k + $0) }
    #expect(cuts.allSatisfy { strictlyInside($0, a, b) })
    #expect(cutOrder(Set(cuts), from: a) == cuts.sorted { $0.x < $1.x })
}

/// I3: a bus entry slid along its bus keeps its wire and its bus (save and reopen); a drag taking it off the bus, or the bus
/// off it, is refused, as is a drag leaving a wire end that was 0.5 mil from another wire (a joint the drag does not keep).
@Test func busEntriesStayOnTheirBusAndUnkeptConnectionsAreRefused() throws {
    let sheet = try partsSheet([(100, 110)], ["|RECORD=26|LOCATIONCOUNT=2|X1=300|Y1=0|X2=300|Y2=200", "|RECORD=37|LOCATION.X=290|LOCATION.Y=110|CORNER.X=300|CORNER.Y=100",
                                              "|RECORD=27|LOCATIONCOUNT=2|X1=100|Y1=110|X2=290|Y2=110"])
    let entry = records(sheet, .busEntry)[0].0
    let slid = try reopened(try SchematicEdit.drag([entry], dx: 0, dy: 20 * 100_000).apply(to: sheet))
    #expect(records(slid, .busEntry)[0].1.content == .path([at(290, 130), at(300, 120)], closed: false))
    #expect(paths(slid) == [[at(100, 110), at(100, 130), at(290, 130)]] && records(slid, .bus)[0].1.content == .path([at(300, 0), at(300, 200)], closed: false))
    #expect(throws: CommandError.self) { try SchematicEdit.drag([entry], dx: 20 * 100_000, dy: 0).apply(to: sheet) }
    #expect(throws: CommandError.self) { try SchematicEdit.drag([records(sheet, .bus)[0].0], dx: 20 * 100_000, dy: 0).apply(to: sheet) }
    // Review: not onto a second bus beside it.
    let twoBuses = try partsSheet([(100, 110)], ["|RECORD=26|LOCATIONCOUNT=2|X1=300|Y1=0|X2=300|Y2=200", "|RECORD=26|LOCATIONCOUNT=2|X1=320|Y1=0|X2=320|Y2=200",
                                                 "|RECORD=37|LOCATION.X=290|LOCATION.Y=110|CORNER.X=300|CORNER.Y=100", "|RECORD=27|LOCATIONCOUNT=2|X1=100|Y1=110|X2=290|Y2=110"])
    #expect(throws: CommandError.self) { try SchematicEdit.drag([records(twoBuses, .busEntry)[0].0], dx: 20 * 100_000, dy: 0).apply(to: twoBuses) }
    // Review 3, I5: a staying pin 0.8 mil past the wire end the entry holds 0.8 mil the other side keeps the wire, which
    // reaches the moved entry (within 1 mil of its wire end).
    let shared = try partsSheet([(100, 110)], ["|RECORD=26|LOCATIONCOUNT=2|X1=300|Y1=0|X2=300|Y2=200", "|RECORD=27|LOCATIONCOUNT=2|X1=50|Y1=110|Y1_FRAC=8000|X2=100|Y2=110|Y2_FRAC=8000",
                                               "|RECORD=37|LOCATION.X=100|LOCATION.Y=110|LOCATION.Y_FRAC=16000|CORNER.X=300|CORNER.Y=100"])
    let held = try reopened(try SchematicEdit.drag([records(shared, .busEntry)[0].0], dx: 0, dy: 20 * 100_000).apply(to: shared))
    #expect(paths(held) == [[.init(x: 5_000_000, y: 11_008_000), .init(x: 10_000_000, y: 11_008_000), .init(x: 10_000_000, y: 13_008_000)]])
    // Review 3: its wire end on a crossing bus does not hold it (only its bus end is on a bus).
    let crossing = try partsSheet([(100, 110)], ["|RECORD=26|LOCATIONCOUNT=2|X1=300|Y1=0|X2=300|Y2=200", "|RECORD=26|LOCATIONCOUNT=2|X1=280|Y1=110|X2=295|Y2=110",
                                                 "|RECORD=37|LOCATION.X=290|LOCATION.Y=110|CORNER.X=300|CORNER.Y=100", "|RECORD=27|LOCATIONCOUNT=2|X1=100|Y1=110|X2=290|Y2=110"])
    #expect(records(try reopened(try SchematicEdit.drag([records(crossing, .busEntry)[0].0], dx: 0, dy: 20 * 100_000).apply(to: crossing)), .busEntry)[0].1.content == .path([at(290, 130), at(300, 120)], closed: false))
    let gap = try partsSheet([(100, 100), (300, 100)], ["|RECORD=27|LOCATIONCOUNT=2|X1=100|Y1=100|X2=200|Y2=100",
                                                        "|RECORD=27|LOCATIONCOUNT=2|X1=200|X1_FRAC=5000|Y1=100|X2=300|Y2=100"])
    #expect(compiled(gap).netByPin["R1.1"] == compiled(gap).netByPin["R2.1"])
    #expect(throws: CommandError.self) { try SchematicEdit.drag([records(gap, .component)[0].0], dx: 0, dy: 50 * 100_000).apply(to: gap) }
    // Review: with one pin only, the wire left behind is a split too.
    let lone = try partsSheet([(100, 100)], ["|RECORD=27|LOCATIONCOUNT=2|X1=100|Y1=100|X2=200|Y2=100", "|RECORD=27|LOCATIONCOUNT=2|X1=200|X1_FRAC=5000|Y1=100|X2=300|Y2=100"])
    #expect(throws: CommandError.self) { try SchematicEdit.drag([records(lone, .component)[0].0], dx: 0, dy: 50 * 100_000).apply(to: lone) }
    // Review 2: and with no pin at all (wiring on no net).
    let bare = try partsSheet([], ["|RECORD=27|LOCATIONCOUNT=2|X1=100|Y1=100|X2=200|Y2=100", "|RECORD=27|LOCATIONCOUNT=2|X1=200|X1_FRAC=5000|Y1=100|X2=300|Y2=100"])
    #expect(throws: CommandError.self) { try SchematicEdit.drag([records(bare, .wire)[0].0], dx: 0, dy: 50 * 100_000).apply(to: bare) }
    // Review 2: the bus's free end handle stretches it along its entry, not off it.
    let bus = records(sheet, .bus)[0].0
    #expect(records(try SchematicEdit.dragVertex(bus, vertex: 1, dx: 0, dy: 50 * 100_000).apply(to: sheet), .bus)[0].1.content == .path([at(300, 0), at(300, 250)], closed: false))
    #expect(throws: CommandError.self) { try SchematicEdit.dragVertex(bus, vertex: 1, dx: 50 * 100_000, dy: 0).apply(to: sheet) }
}

/// I3 review: a harness connector dragged off a port standing straight on it gets a signal harness back (not a wire), so the
/// port's harness still names its members `BUS.P0` and `BUS.P1` (save and reopen).
@Test func aHarnessConnectorLeavingAPortKeepsItOnTheHarness() throws {
    var sheet = try partsSheet([(100, 100), (100, 80)])
    sheet = try SchematicEdit.insert(.placing(.harnessConnector, through: [at(200, 110), at(220, 70)], text: "HT")).apply(to: sheet)
    for (name, y) in [("P0", Int64(100)), ("P1", 80)] {
        sheet = try on(records(sheet, .harnessConnector)[0], .harnessEntry, at: at(200, y), name).apply(to: sheet)
        sheet = try SchematicEdit.add(wire(at(100, y), at(200, y))).apply(to: sheet)
    }
    sheet = try SchematicEdit.insert(.placing(.port, through: [at(220, 90)], text: "BUS")).apply(to: sheet)
    var options = CompiledProject.Options(); options.allowPortNetNames = true
    func compiled(_ d: SchematicDocument) -> CompiledProject { CompiledProject(sheets: [("S.SchDoc", SheetConnectivity(d.schematic))], options: options) }
    #expect(compiled(sheet).net(ofPin: "R1.1")?.name == "BUS.P0")
    sheet = try reopened(try SchematicEdit.drag([records(sheet, .harnessConnector)[0].0], dx: 0, dy: 10 * 100_000).apply(to: sheet))
    let project = compiled(sheet)
    #expect(records(sheet, .signalHarness).count == 1 && project.net(ofPin: "R1.1")?.name == "BUS.P0" && project.net(ofPin: "R2.1")?.name == "BUS.P1")
}

// MARK: H3 part 2: parts, sheet symbols, directives, harnesses

/// The SchLib fixture's two-part symbol with its font (Arial 12), its unknown record left out (a symbol with one cannot be placed).
private func fixtureSymbol() throws -> EditableLibraryItem {
    let s = try SchematicLibrary(data: LibraryFixture.schematic(unknown: false)).symbol(named: "Symbol", preservingRoot: true)
    return .init(name: s.name, storage: s.name, schematic: s.schematic, fonts: s.fonts, problems: s.problems.map(\.message))
}
/// `stream`'s records as stored, its header first.
private func stored(_ document: SchematicDocument, _ stream: String) -> [Data] {
    document.streams.first { $0.path == stream }.map { s in s.records.map { Data(s.data[$0]) } } ?? []
}
/// The first record of `fragment` (`Schematic.placing`) put on `owner` at `p`: an entry, harness type or parameter.
private func on(_ owner: (SchematicNodeID, SchematicNode), _ record: SchematicRecord, at p: SchematicPoint, _ text: String? = nil) throws -> SchematicEdit {
    let fragment = try Schematic.placing(record, through: [p], text: text)
    var node = fragment.nodes[fragment.drawingOrder[0]]!
    if [.sheetEntry, .harnessEntry].contains(record) { try node.place(on: owner.1, at: p) }
    node.parent = owner.0
    return .add(node)
}

/// H3: a part placed from a SchLib shows the chosen part at its location with every record of its symbol (both parts' pins), a
/// designator ending in `?`, its library and new unique IDs; the compiled project sees its pin on a wire, and the saved file
/// keeps the untouched records' bytes. The component's stored location (unused in a SchLib) does not shift it.
@Test func aPlacedPartComesWholeFromItsSymbol() throws {
    var symbol = try fixtureSymbol(), root = symbol.schematic!.drawingOrder[0]
    var designator = SchematicNode.altiumDefault(.designator); designator.content = .text("U12"); designator.parent = root
    symbol.schematic!.drawingOrder.append(symbol.schematic!.nodes.append(designator))
    var component = symbol.schematic!.nodes[root]!; component.location = at(100, 100); try symbol.schematic!.nodes.update(root, to: component)
    let original = try partsSheet([(300, 102)])
    var sheet = try SchematicEdit.place(symbol, part: 2, at: at(100, 100), library: "Lib.SchLib").apply(to: original)
    sheet = try SchematicEdit.add(wire(at(115, 102), at(300, 102))).apply(to: sheet)
    #expect(SchematicObjects(sheet.schematic).components[1].designator == "U?B")   // the typed part, before the save writes it
    let (_, part) = records(sheet, .component)[1]
    #expect(part.content == .component(currentPart: 2, displayMode: 0, reference: "Symbol") && part.location == at(100, 100) && part.properties["SOURCELIBRARYNAME"] == "Lib.SchLib")
    #expect(records(sheet, .pin).count == 3 && records(sheet, .designator).map(\.1.content) == [.text("R1"), .text("U?")])
    let ids = sheet.schematic.nodes.ids.compactMap { sheet.schematic.nodes[$0]?.properties["UNIQUEID"] }
    #expect(Set(ids).count == ids.count && !part.uniqueID.isEmpty)
    let saved = try reopened(sheet), net = compiled(saved).net(ofPin: "U?.2")
    #expect(net?.members.map(\.key).sorted() == ["R1.1", "U?.2"])
    // The sheet record gains the symbol's font (Arial 12); the part records after it keep their bytes.
    let kept = stored(original, "FileHeader").dropFirst(2)
    #expect(kept.count == 3 && Array(stored(saved, "FileHeader").dropFirst(2).prefix(kept.count)) == Array(kept))
}

/// H3 review: a placed part's fonts join the sheet's table once (its font IDs follow) and a binary pin's swap data
/// (`1|&|2`) and name are saved escaped as Altium writes them.
@Test func aPlacedPartKeepsItsFontsAndSwapData() throws {
    var item = try fixtureSymbol(), symbol = item.schematic!
    let pin = try #require(symbol.drawingOrder.first { symbol.nodes[$0]?.record == .pin })
    var node = symbol.nodes[pin]!; node.properties["SWAPIDPART"] = "1|&|2"
    if case let .pin(length, c, _, number) = node.content { node.content = .pin(length: length, conglomerate: c, name: "A|B", designator: number) }
    try symbol.nodes.update(pin, to: node); item.schematic = symbol
    var sheet = try SchematicDocument(data: schematicFixture(["|RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Times New Roman"]))
    for x in [Int64(100), 300] { sheet = try SchematicEdit.place(item, at: at(x, 100), library: "Lib.SchLib").apply(to: sheet) }
    let saved = try reopened(sheet)
    let fonts: [SchematicFont] = [.init(), .init(name: "Arial", size: 12)], size: (Int64, Int64) = (1150 * 100_000, 760 * 100_000)
    #expect(saved.schematic.nodes[saved.schematic.drawingOrder[0]]?.content == .sheet(width: size.0, height: size.1, fonts: fonts))
    #expect(records(saved, .pin).allSatisfy { $0.1.font == 2 } && records(saved, .pin).map { $0.1.properties["SWAPIDPART"] }.contains("1¦&¦2"))
    #expect(records(saved, .pin).contains { if case .pin(_, _, "A¦B", _) = $0.1.content { true } else { false } })
    let escaped: Data = Data("%UTF8%SWAPIDPART=1¦&¦2|SWAPIDPART=1".utf8) + Data([0x8E, 0x26, 0x8E, 0x32])
    #expect(stored(saved, "FileHeader").contains { $0.range(of: escaped) != nil })
}

/// H3 review: a library font goes to the sheet with its underline, strikeout and rotation, and a sheet font differing only
/// by underline is not taken for it.
@Test func aPlacedPartsFontKeepsItsStyle() throws {
    var item = try fixtureSymbol(); item.fonts[0].strikeout = true; item.fonts[0].rotation = 90
    let sheet = try SchematicDocument(data: schematicFixture(["|RECORD=31|FONTIDCOUNT=1|SIZE1=12|FONTNAME1=Arial|UNDERLINE1=T|STRIKEOUT1=T|ROTATION1=90"]))
    let saved = try reopened(try SchematicEdit.place(item, at: .init(), library: "L").apply(to: sheet))
    let fonts: [SchematicFont] = [.init(name: "Arial", size: 12, underline: true, strikeout: true, rotation: 90), .init(name: "Arial", size: 12, strikeout: true, rotation: 90)]
    guard case let .sheet(_, _, table)? = saved.schematic.nodes[saved.schematic.drawingOrder[0]]?.content else { Issue.record("No sheet record"); return }
    #expect(table == fonts && records(saved, .pin).allSatisfy { $0.1.font == 2 })
}

/// Place Part: a new visible parameter from a row lands one text line under the lowest visible designator (several stack, same
/// justification and font), turning with the part; without a visible designator or Comment it goes right of the body's top.
@Test func newVisibleRowParametersStackUnderTheDesignator() async throws {
    let url = try CatalogFixture.make(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try CatalogFixture.execute(url, sql: "UPDATE Parts SET MPN='OTHER' WHERE __swiftium_id=11;")
    let catalog = try await CatalogSession.open(url)
    let row = try await catalog.inspect(.init(catalog: try #require(UUID(uuidString: CatalogFixture.catalogID)), schema: "dbo", table: "Parts", row: 7))
    var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(row)) as? [String: Any]), mapped = try #require(json["mapped"] as? [[String: Any]])
    for i in mapped.indices where mapped[i]["isKey"] as? Bool != true { mapped[i]["options"] = [["VisibleOnAdd", "True"]] }
    json["mapped"] = mapped
    let visible = try JSONDecoder().decode(CatalogInspection.self, from: JSONSerialization.data(withJSONObject: json))
    func placed(_ item: EditableLibraryItem, turns: Int = 0) throws -> (anchor: SchematicNode?, added: [SchematicNode]) {
        let sheet = try SchematicEdit.place(item, at: .init(), library: "L", database: visible, quarterTurns: turns).apply(to: partsSheet([])).schematic
        let nodes = sheet.drawingOrder.compactMap { sheet.nodes[$0] }
        return (nodes.first { $0.record == .designator }, nodes.filter { $0.record == .parameter && !$0.hidden && $0.parent.flatMap { sheet.nodes[$0]?.record } == .component })
    }
    var item = try fixtureSymbol(); var symbol = item.schematic!
    var d = SchematicNode.altiumDefault(.designator); d.content = .text("U?"); d.parent = symbol.drawingOrder[0]
    let designator = symbol.nodes.append(d); symbol.drawingOrder.append(designator)
    d.hidden = false; d.location = .init(x: 300_000, y: 500_000); d.justification = 2; try symbol.nodes.update(designator, to: d)
    item.schematic = symbol
    let flat = try placed(item), size = Int64(item.fonts[d.font - 1].size * 100_000)
    #expect(flat.added.count >= 2)
    for (n, p) in flat.added.enumerated() {
        #expect(p.location == .init(x: 300_000, y: 500_000 - Int64(n + 1) * size) && p.justification == 2 && p.font == d.font)
    }
    // A quarter turn about the origin: (x, y) becomes (-y, x), the text's orientation advancing with it.
    let turned = try placed(item, turns: 1)
    #expect(turned.added.map(\.location) == flat.added.map { .init(x: -$0.location.y, y: $0.location.x) })
    #expect(turned.added.allSatisfy { $0.orientation == (flat.added[0].orientation + 1) % 4 })
    // A designator authored turned a quarter (text reads upward): the stack follows its own down, to the right.
    d.orientation = 1; try symbol.nodes.update(designator, to: d); item.schematic = symbol
    let upright = try placed(item)
    for (n, p) in upright.added.enumerated() {
        #expect(p.location == .init(x: 300_000 + Int64(n + 1) * size, y: 500_000) && p.orientation == 1)
    }
    d.orientation = 0
    // No visible designator or Comment: right of the body, at its top, stacking down.
    d.hidden = true; try symbol.nodes.update(designator, to: d); item.schematic = symbol
    let bare = try placed(item)
    #expect(bare.added.count == flat.added.count && bare.added[0].location.x > 0)
    #expect(bare.added.dropFirst().enumerated().allSatisfy { $0.element.location == .init(x: bare.added[0].location.x, y: bare.added[0].location.y - Int64($0.offset + 1) * size) })
}

/// B1810: a database row's empty field adds no parameter (Altium adds none; SQL Server returns "" for an empty cell) and a symbol
/// Comment `*` or "" becomes the library reference, as Altium places a row; a SchLib placement keeps the symbol's Comment.
@Test func aDbLibRowAddsNoEmptyParameterAndNamesTheComment() async throws {
    let url = try CatalogFixture.make(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try CatalogFixture.execute(url, sql: "UPDATE Parts SET MPN='OTHER' WHERE __swiftium_id=11;")
    let row = try await CatalogSession.open(url).inspect(.init(catalog: try #require(UUID(uuidString: CatalogFixture.catalogID)), schema: "dbo", table: "Parts", row: 7))
    #expect(row.mapped.contains { $0.parameter == "Unmapped" && $0.value == .text("") })
    for text in ["*", ""] {
        var item = try fixtureSymbol(), comment = SchematicNode.altiumDefault(.parameter)
        comment.properties["NAME"] = "Comment"; comment.content = .text(text); comment.properties["TEXT"] = text; comment.parent = item.schematic!.drawingOrder[0]
        item.schematic!.drawingOrder.append(item.schematic!.nodes.append(comment))
        func placed(_ row: CatalogInspection?) throws -> SchematicComponent? {
            SchematicObjects(try SchematicEdit.place(item, at: .init(), library: row == nil ? "L.SchLib" : "SQL.DbLib", database: row).apply(to: partsSheet([])).schematic).components.first
        }
        let fromRow = try #require(try placed(row)), fromSchLib = try #require(try placed(nil))
        #expect(fromRow.parameters.first { $0.name == "Comment" }?.value == "Symbol" && !fromRow.parameters.contains { $0.name == "Unmapped" })
        #expect(fromSchLib.parameters.first { $0.name == "Comment" }?.value == text)
    }
}

/// B1813: Altium stores a part turned first, then mirrored (corpus: 177 of the 180 mirrored parts at orientation 1 or 3 read so, none the other way). Place
/// Part with X then a quarter turn writes `ORIENTATION` 3 mirrored; mirrored back, the part equals one placed turned 3; a quarter
/// turn of a mirrored part counts its orientation back.
@Test func aMirroredPartTurnsFirstThenMirrors() throws {
    let item = try fixtureSymbol(), sheet = try partsSheet([])
    func hotspots(_ d: SchematicDocument) -> [SchematicPoint] { d.schematic.all(SchematicPin.init).map(\.hotspot) }
    let flipped = try SchematicEdit.place(item, at: .init(), library: "L", quarterTurns: 1, mirrored: true).apply(to: sheet)
    let id = try #require(records(flipped, .component).first?.0)
    #expect(flipped.schematic.nodes[id]?.orientation == 3 && flipped.schematic.nodes[id]?.mirrored == true)
    let unflipped = try SchematicEdit.mirror([id], axis: 0).apply(to: flipped)
    let turned = try SchematicEdit.place(item, at: .init(), library: "L", quarterTurns: 3).apply(to: sheet)
    #expect(unflipped.schematic.nodes[id]?.orientation == 3 && unflipped.schematic.nodes[id]?.mirrored == false && hotspots(unflipped) == hotspots(turned))
    let back = try SchematicEdit.rotate([id], quarterTurns: 1, pivot: .init()).apply(to: flipped)
    #expect(back.schematic.nodes[id]?.orientation == 2 && back.schematic.nodes[id]?.mirrored == true)
}

/// H3: a part placed from a DbLib or catalog row takes its key as design item, its table, its fields as parameters (a symbol
/// parameter takes the row's value, staying hidden unless mapped `VisibleOnAdd`) and its footprints in place of the symbol's,
/// the first current.
@Test func aPartFromACatalogRowTakesItsFieldsAndFootprints() async throws {
    let url = try CatalogFixture.make(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try CatalogFixture.execute(url, sql: "UPDATE Parts SET MPN='OTHER' WHERE __swiftium_id=11;")
    let catalog = try await CatalogSession.open(url)
    let row = try await catalog.inspect(.init(catalog: try #require(UUID(uuidString: CatalogFixture.catalogID)), schema: "dbo", table: "Parts", row: 7))
    var item = try fixtureSymbol(), symbol = item.schematic!; let root = symbol.drawingOrder[0]
    var value = SchematicNode.altiumDefault(.parameter); value.properties["NAME"] = "Value"; value.content = .text("old"); value.hidden = true; value.parent = root
    var list = SchematicNode(recordKind: 44, content: .container); list.parent = root
    symbol.drawingOrder += [symbol.nodes.append(value), symbol.nodes.append(list)]
    var model = SchematicNode(recordKind: 45, content: .container, properties: ["MODELNAME": "OLD", "MODELTYPE": "PCBLIB"]); model.parent = symbol.drawingOrder.last
    symbol.drawingOrder.append(symbol.nodes.append(model)); item.schematic = symbol
    let sheet = try reopened(try SchematicEdit.place(item, at: at(100, 100), library: "SQL.DbLib", database: row).apply(to: try partsSheet([])))
    let part = try #require(SchematicObjects(sheet.schematic).components.first)
    #expect(part.designItemID == "DUP" && part.databaseTable == "Parts" && part.sourceLibrary == "SQL.DbLib")
    #expect(part.implementations.map(\.modelName) == ["FP", "ALT"] && part.footprint == "FP")
    for (index, implementation) in part.implementations.enumerated() {
        let properties = sheet.schematic.nodes[implementation.id]!.properties
        #expect(properties["DATAFILECOUNT"] == "1" && properties["MODELDATAFILEENTITY0"] == implementation.modelName)
        #expect(properties["MODELDATAFILEKIND0"] == "PCBLib")
        let association = row.references.filter { $0.kind == .footprint }[index]
        #expect(properties["MODELDATAFILE0"] == association.path.flatMap { $0.isEmpty ? nil : $0 })
        let flag: String? = properties["MODELDATAFILE0"] == nil ? "T" : nil
        #expect(properties["USECOMPONENTLIBRARY"] == flag && properties["DATALINKSLOCKED"] == flag && properties["DATABASEDATALINKSLOCKED"] == flag)
        #expect(implementation.isCurrent == (index == 0))
        #expect(properties["MODELDATAFILEENTITY1"] == nil)
    }
    let values = Dictionary(part.parameters.map { ($0.name, $0.value) }) { a, _ in a }
    #expect(values["Value"] == "Café" && values["MPN"] == "DUP" && part.parameters.count(where: { $0.name == "Value" }) == 1)
    var noPathJSON = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(row)) as? [String: Any])
    var noPathReferences = try #require(noPathJSON["references"] as? [[String: Any]])
    for index in noPathReferences.indices where noPathReferences[index]["kind"] as? String == "footprint" { noPathReferences[index]["path"] = nil }
    noPathJSON["references"] = noPathReferences
    let noPathRow = try JSONDecoder().decode(CatalogInspection.self, from: JSONSerialization.data(withJSONObject: noPathJSON))
    let noPath = try reopened(try SchematicEdit.place(item, at: .init(), library: "SQL.DbLib", database: noPathRow).apply(to: partsSheet([])))
    for implementation in try #require(SchematicObjects(noPath.schematic).components.first).implementations {
        let properties = noPath.schematic.nodes[implementation.id]!.properties
        #expect(properties["MODELDATAFILE0"] == nil && properties["USECOMPONENTLIBRARY"] == "T")
        #expect(properties["DATALINKSLOCKED"] == "T" && properties["DATABASEDATALINKSLOCKED"] == "T")
    }
    #expect(part.parameters.first { $0.name == "Value" }?.hidden == true)
    #expect(compiled(sheet).components.first?.footprint == "FP")
    // An integer key and a `[Description]` field (the fixture maps neither); a row without its key is refused.
    func edited(_ key: Any, value: String? = nil, visibleOnAdd: Bool = false) throws -> CatalogInspection {
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(row)) as? [String: Any]), mapped = try #require(json["mapped"] as? [[String: Any]])
        let k = try #require(mapped.firstIndex { $0["isKey"] as? Bool == true }); mapped[k]["value"] = key
        if let v = mapped.firstIndex(where: { $0["parameter"] as? String == "Value" }) {
            if let value { mapped[v]["value"] = ["text": ["_0": value]] }
            if visibleOnAdd { mapped[v]["options"] = [["VisibleOnAdd", "True"]] }
        }
        var description = mapped[k]; description["parameter"] = "[Description]"; description["isKey"] = false; description["value"] = ["text": ["_0": "From the row"]]
        json["mapped"] = mapped + [description]
        return try JSONDecoder().decode(CatalogInspection.self, from: JSONSerialization.data(withJSONObject: json))
    }
    let numbered = try SchematicEdit.place(item, at: .init(), library: "SQL.DbLib", database: edited(["integer": ["_0": 42]])).apply(to: try partsSheet([]))
    let placed = try #require(SchematicObjects(numbered.schematic).components.first)
    #expect(placed.designItemID == "42" && placed.description == "From the row")
    let shown = try SchematicEdit.place(item, at: .init(), library: "SQL.DbLib", database: edited(["integer": ["_0": 42]], visibleOnAdd: true)).apply(to: try partsSheet([]))
    #expect(SchematicObjects(shown.schematic).components.first?.parameters.first { $0.name == "Value" }?.hidden == false)
    #expect(throws: CommandError.self) { try SchematicEdit.place(item, at: .init(), library: "SQL.DbLib", database: edited(["null": [String: Any]()])) }
    // A piped row value: `=Value` resolves alike before and after the save, the pipe stored escaped. An empty one adds no
    // parameter (B1810, as Altium).
    var commented = try fixtureSymbol(), comment = SchematicNode.altiumDefault(.parameter)
    comment.properties["NAME"] = "Comment"; comment.content = .text("=Value"); comment.parent = commented.schematic!.drawingOrder[0]
    commented.schematic!.drawingOrder.append(commented.schematic!.nodes.append(comment))
    let live = try SchematicEdit.place(commented, at: .init(), library: "SQL.DbLib", database: edited(["text": ["_0": "K"]], value: "A|B")).apply(to: try partsSheet([]))
    #expect(try [live, reopened(live)].map { try #require(SchematicObjects($0.schematic).components.first).comment } == ["A¦B", "A¦B"])
    let empty = try SchematicEdit.place(commented, at: .init(), library: "SQL.DbLib", database: edited(["text": ["_0": "K"]], value: "")).apply(to: try partsSheet([]))
    #expect(SchematicObjects(empty.schematic).components.first?.parameters.contains { $0.name == "Value" } == false)
    // I4: an alternate footprint whose mapping is ambiguous refuses the row (never placed with only its primary); an empty one is none.
    func alternate(_ edit: (inout [String: Any]) -> Void) throws -> CatalogInspection {
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(row)) as? [String: Any]), refs = try #require(json["references"] as? [[String: Any]])
        let k = try #require(refs.lastIndex { $0["kind"] as? String == "footprint" }); edit(&refs[k]); json["references"] = refs
        return try JSONDecoder().decode(CatalogInspection.self, from: JSONSerialization.data(withJSONObject: json))
    }
    #expect(throws: CommandError.self) { try SchematicEdit.place(item, at: .init(), library: "SQL.DbLib", database: alternate { $0["item"] = nil; $0["diagnostics"] = ["Ambiguous item mapping"] }) }
    let primary = try SchematicEdit.place(item, at: .init(), library: "SQL.DbLib", database: alternate { $0["item"] = "" }).apply(to: try partsSheet([]))
    #expect(SchematicObjects(primary.schematic).components.first?.implementations.map(\.modelName) == ["FP"])
    // A row whose footprints are all empty (or NULL) has none: the symbol's own goes too.
    for empty in ["", nil] as [String?] {
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(row)) as? [String: Any]), refs = try #require(json["references"] as? [[String: Any]])
        for k in refs.indices where refs[k]["kind"] as? String == "footprint" { refs[k]["item"] = empty }
        json["references"] = refs
        let none = try SchematicEdit.place(item, at: .init(), library: "SQL.DbLib", database: JSONDecoder().decode(CatalogInspection.self, from: JSONSerialization.data(withJSONObject: json)))
        #expect(SchematicObjects(try reopened(none.apply(to: try partsSheet([]))).schematic).components.first?.implementations.isEmpty == true)
    }
    // A malformed alternate footprint mapping (both its fields), from a real inspection: refused, not placed with only the primary.
    let broken = try CatalogFixture.make(); defer { try? FileManager.default.removeItem(at: broken.deletingLastPathComponent()) }
    try CatalogFixture.execute(broken, sql: "UPDATE __swiftium_metadata SET value = replace(replace(value, 'FieldType=1|ParameterName=[Footprint Path 2]', 'FieldType=7|ParameterName=[Footprint Path 2]'), 'FieldType=1|ParameterName=[Footprint Ref 2]', 'FieldType=7|ParameterName=[Footprint Ref 2]') WHERE key='dblib';")
    let malformed = try await CatalogSession.open(broken).inspect(.init(catalog: try #require(UUID(uuidString: CatalogFixture.catalogID)), schema: "dbo", table: "Parts", row: 7))
    #expect(malformed.references.filter { $0.kind == .footprint }.count == 1)
    #expect(throws: CommandError.self) { try SchematicEdit.place(item, at: .init(), library: "SQL.DbLib", database: malformed) }
}

/// H3: a sheet symbol placed with its names and an entry on its edge joins the child sheet's port of that name.
@Test func aPlacedSheetSymbolsEntryJoinsTheChildsPort() throws {
    var top = try partsSheet([(100, 100)])
    top = try SchematicEdit.insert(.placing(.sheetSymbol, through: [at(300, 50), at(200, 150)], text: "U_Child", file: "C.SchDoc")).apply(to: top)
    top = try on(records(top, .sheetSymbol)[0], .sheetEntry, at: at(201, 100), "IN").apply(to: top)
    top = try reopened(try SchematicEdit.add(wire(at(100, 100), at(200, 100))).apply(to: top))
    let symbol = try #require(SchematicObjects(top.schematic).sheetSymbols.first)
    #expect(symbol.location == at(200, 150) && symbol.name == "U_Child" && symbol.fileName == "C.SchDoc")
    #expect(symbol.entries.map(\.location) == [at(200, 100)] && symbol.entries.first?.side == .left)
    let child = try SchematicDocument(data: schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=CCCCCCCC", "|RECORD=34|OWNERINDEX=1|TEXT=R9",
        "|RECORD=2|OWNERINDEX=1|LOCATION.X=90|LOCATION.Y=100|PINLENGTH=10|DESIGNATOR=1", "|RECORD=18|NAME=IN|LOCATION.X=100|LOCATION.Y=100|WIDTH=50|STYLE=3"]))
    let project = CompiledProject(sheets: [("T.SchDoc", SheetConnectivity(top.schematic)), ("C.SchDoc", SheetConnectivity(child.schematic))], options: .init())
    #expect(project.netByPin["R1.1"] != nil && project.netByPin["R1.1"] == project.netByPin["R9.1"])
}

/// DF-135: the sheet U_Child (top-left 200,150 to 300,50) with entry IN on its left side at 200,100, wired to R1, and its child
/// sheet whose port IN goes to R9.
private func entrySheets() throws -> (top: SchematicDocument, child: SchematicDocument, entry: SchematicNodeID) {
    var top = try partsSheet([(100, 100)])
    top = try SchematicEdit.insert(.placing(.sheetSymbol, through: [at(200, 150), at(300, 50)], text: "U_Child", file: "C.SchDoc")).apply(to: top)
    top = try on(records(top, .sheetSymbol)[0], .sheetEntry, at: at(200, 100), "IN").apply(to: top)
    top = try reopened(try SchematicEdit.add(wire(at(100, 100), at(200, 100))).apply(to: top))
    let child = try SchematicDocument(data: schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=CCCCCCCC", "|RECORD=34|OWNERINDEX=1|TEXT=R9",
        "|RECORD=2|OWNERINDEX=1|LOCATION.X=90|LOCATION.Y=100|PINLENGTH=10|DESIGNATOR=1", "|RECORD=18|NAME=IN|LOCATION.X=100|LOCATION.Y=100|WIDTH=50|STYLE=3"]))
    return (top, child, records(top, .sheetEntry)[0].0)
}
private func entryPoints(_ d: SchematicDocument) -> [SchematicPoint] { SchematicObjects(d.schematic).sheetSymbols.flatMap { $0.entries.map(\.location) } }
private func joined(_ top: SchematicDocument, _ child: SchematicDocument) -> Bool {
    let project = CompiledProject(sheets: [("T.SchDoc", SheetConnectivity(top.schematic)), ("C.SchDoc", SheetConnectivity(child.schematic))], options: .init())
    return project.netByPin["R1.1"] != nil && project.netByPin["R1.1"] == project.netByPin["R9.1"]
}

/// DF-135: an existing sheet entry alone moves onto its symbol's edge nearest its moved point, stored as Altium does (`SIDE`,
/// `DISTANCEFROMTOP` and `_FRAC1`): along its side, onto the right side past the nearer edge, clamped at the corner; rotating it
/// alone is refused. Dragged, its wire follows it (only the slide along the edge counts), so the compile still joins R1 to the
/// child's R9 after a save; deleted, the hierarchical connection goes. Copied, it pastes on the symbol at the paste point (with a
/// new unique ID), and is refused off any symbol.
@Test func aSheetEntryAloneMovesDragsDeletesAndPastes() throws {
    let (top, child, entry) = try entrySheets()
    #expect(joined(top, child))
    func moved(_ dx: Int64, _ dy: Int64) throws -> SchematicDocument { try reopened(SchematicEdit.move([entry], dx: at(dx, 0).x, dy: at(0, dy).y).apply(to: top)) }
    let down = try moved(3, -15), stored = try #require(records(down, .sheetEntry).first?.1)
    #expect(entryPoints(down) == [at(200, 85)] && stored.properties["SIDE"] == nil && stored.properties["DISTANCEFROMTOP"] == "6" && stored.properties["DISTANCEFROMTOP_FRAC1"] == "500000")
    let right = try moved(80, 0)
    #expect(entryPoints(right) == [at(300, 100)] && records(right, .sheetEntry).first?.1.properties["SIDE"] == "1")
    #expect(entryPoints(try moved(0, -80)) == [at(200, 50)])
    #expect(throws: CommandError.self) { try SchematicEdit.rotate([entry], quarterTurns: 1, pivot: .init()).apply(to: top) }
    // The ⌥ move leaves the wire; the drag takes it along.
    #expect(!joined(down, child))
    let dragged = try reopened(SchematicEdit.drag([entry], dx: at(3, 0).x, dy: at(0, -20).y).apply(to: top))
    #expect(entryPoints(dragged) == [at(200, 80)] && joined(dragged, child))
    #expect(!joined(try SchematicEdit.delete([entry]).apply(to: top), child))
    let copied = try SchematicSelection(document: top, ids: [entry])
    let pasted = try reopened(copied.placing(at: at(250, 150)).apply(to: top))
    let entries = records(pasted, .sheetEntry)
    #expect(entryPoints(pasted) == [at(200, 100), at(250, 150)] && entries.map { $0.1.properties["NAME"] } == ["IN", "IN"] && entries[1].1.properties["SIDE"] == "2")
    #expect(entries[0].1.properties["UNIQUEID"] != entries[1].1.properties["UNIQUEID"] && entries[1].1.parent == records(pasted, .sheetSymbol)[0].0)
    #expect(throws: CommandError.self) { try copied.placing(at: at(600, 600)).apply(to: top) }
    // B1833: the system pasteboard payload carries it (on a carrier box it drops), pasted as the in-process copy; with a wire
    // drawn after it, the entry stays the anchor.
    let carried = try SchematicSelection(pasteboardData: copied.pasteboardData())
    #expect(carried.fragment.nodes.count == 1 && carried.anchor == copied.anchor && carried.fragment.nodes[carried.fragment.drawingOrder[0]]?.parent == nil)
    #expect(entryPoints(try reopened(carried.placing(at: at(250, 150)).apply(to: top))) == [at(200, 100), at(250, 150)])
    let mixed = try SchematicSelection(document: top, ids: [entry, records(top, .wire)[0].0]), decoded = try SchematicSelection(pasteboardData: mixed.pasteboardData())
    #expect(decoded.fragment.nodes.count == 2 && decoded.anchor == mixed.anchor && decoded.fragment.drawingOrder.compactMap { decoded.fragment.nodes[$0]?.record } == [.sheetEntry, .wire])
}

/// DF-135: each entry command (move, drag, delete, paste) is one transaction; its undo restores the records, saved bytes equal.
@Test func sheetEntryCommandsUndoToTheSameRecords() async throws {
    let top = try entrySheets().top
    let folder = try sheetFolder(["T.SchDoc": top.preservingData(top.schematic)]); defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "T.SchDoc"), project = try await ProjectSession.open(document: url, store: DocumentStore())
    let editor = try await project.sheetEditor(at: url.path), opened = await editor.current.document
    let entry = try #require(records(opened, .sheetEntry).first?.0), copied = try SchematicSelection(document: opened, ids: [entry])
    for command in [SchematicEdit.move([entry], dx: 0, dy: at(0, -20).y), .drag([entry], dx: 0, dy: at(0, -20).y), .delete([entry]), try copied.placing(at: at(300, 120))] {
        let before = await editor.current.document
        _ = try await editor.apply([command], base: await editor.current.token)
        let changed = await editor.current.document.schematic
        #expect(!changed.hasSameContent(as: before.schematic))
        _ = try await editor.undo()
        let after = await editor.current.document, bytes = try after.preservingData(after.schematic), original = try before.preservingData(before.schematic)
        #expect(after.schematic.hasSameContent(as: before.schematic) && bytes == original)
    }
    await project.close()
}

/// DF-135: lone entries dragged together, or with other records, keep their wires (`Schematic.dragSteps`): IN (left side, wired
/// to R1) and OUT (top side at 250,150, wired to R2 at 250,200) dragged by 10,-10 each slide along their own edge, IN to 200,90
/// and OUT to 260,150, with their wires, and the compile still joins R1 to the child's R9; IN dragged with R2 slides while R2's
/// wire stretches from the staying OUT; IN with its own selected wire keeps it joined. Each is one undo step restoring equal bytes.
@Test func loneEntriesDraggedTogetherOrWithOthersKeepTheirWires() async throws {
    let child = try entrySheets().child
    var top = try partsSheet([(100, 100), (250, 200)])
    top = try SchematicEdit.insert(.placing(.sheetSymbol, through: [at(200, 150), at(300, 50)], text: "U_Child", file: "C.SchDoc")).apply(to: top)
    for (p, name) in [(at(200, 100), "IN"), (at(250, 150), "OUT")] { top = try on(records(top, .sheetSymbol)[0], .sheetEntry, at: p, name).apply(to: top) }
    top = try SchematicEdit.add(wire(at(100, 100), at(200, 100))).apply(to: top)
    top = try reopened(try SchematicEdit.add(wire(at(250, 200), at(250, 150))).apply(to: top))
    func ids(_ d: SchematicDocument) -> (entry: SchematicNodeID, out: SchematicNodeID, r2: SchematicNodeID) {
        let entries = records(d, .sheetEntry); return (entries[0].0, entries[1].0, records(d, .component)[1].0)
    }
    let (entry, out, r2) = ids(top)
    func wireEnds(_ d: SchematicDocument) -> Set<SchematicPoint> { Set(records(d, .wire).flatMap { node -> [SchematicPoint] in if case let .path(p, _) = node.1.content { return p } else { return [] } }) }
    #expect(entryPoints(top) == [at(200, 100), at(250, 150)] && joined(top, child))
    let both = try reopened(SchematicEdit.drag([entry, out], dx: at(10, 0).x, dy: at(0, -10).y).apply(to: top))
    #expect(entryPoints(both) == [at(200, 90), at(260, 150)] && joined(both, child))
    #expect(wireEnds(both).isSuperset(of: [at(200, 90), at(260, 150), at(100, 100), at(250, 200)]))
    let withPart = try reopened(SchematicEdit.drag([entry, r2], dx: at(10, 0).x, dy: at(0, -10).y).apply(to: top))
    #expect(entryPoints(withPart) == [at(200, 90), at(250, 150)] && joined(withPart, child))
    #expect(wireEnds(withPart).isSuperset(of: [at(200, 90), at(250, 150), at(260, 190)]))
    // Its own selected wire moves, held by connecting segments at R1's pin and at the entry's slid point.
    let withWire = try reopened(SchematicEdit.drag([entry, records(top, .wire)[0].0], dx: at(10, 0).x, dy: at(0, -10).y).apply(to: top))
    #expect(entryPoints(withWire) == [at(200, 90), at(250, 150)] && joined(withWire, child) && wireEnds(withWire).isSuperset(of: [at(100, 100), at(200, 90)]))
    let folder = try sheetFolder(["T.SchDoc": top.preservingData(top.schematic)]); defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "T.SchDoc"), project = try await ProjectSession.open(document: url, store: DocumentStore())
    let editor = try await project.sheetEditor(at: url.path), opened = ids(await editor.current.document)
    for ids in [[opened.entry, opened.out], [opened.entry, opened.r2]] {
        let before = await editor.current.document
        _ = try await editor.apply([.drag(ids, dx: at(10, 0).x, dy: at(0, -10).y)], base: await editor.current.token)
        #expect(entryPoints(await editor.current.document).contains(at(200, 90)))
        _ = try await editor.undo()
        let after = await editor.current.document, bytes = try after.preservingData(after.schematic), original = try before.preservingData(before.schematic)
        #expect(after.schematic.hasSameContent(as: before.schematic) && bytes == original)
    }
    await project.close()
}

/// DF-135: a harness entry alone (connector 200,110 to 220,70, entry P0 at 200,100 wired to R1) moves, drags with its wire,
/// deletes, and pastes like a sheet entry; each is one undo step restoring equal bytes; a paste off a connector is refused.
@Test func aHarnessEntryAloneMovesDragsDeletesAndPastes() async throws {
    var top = try partsSheet([(100, 100)])
    top = try SchematicEdit.insert(.placing(.harnessConnector, through: [at(200, 110), at(220, 70)], text: "HT")).apply(to: top)
    top = try on(records(top, .harnessConnector)[0], .harnessEntry, at: at(200, 100), "P0").apply(to: top)
    top = try reopened(try SchematicEdit.add(wire(at(100, 100), at(200, 100))).apply(to: top))
    let entry = try #require(records(top, .harnessEntry).first?.0)
    func points(_ d: SchematicDocument) -> [SchematicPoint] { SchematicObjects(d.schematic).harnessConnectors.flatMap { $0.entries.map(\.location) } }
    func wireEnds(_ d: SchematicDocument) -> [SchematicPoint] { records(d, .wire).flatMap { node -> [SchematicPoint] in if case let .path(p, _) = node.1.content { return p } else { return [] } } }
    let down = try reopened(SchematicEdit.move([entry], dx: at(3, 0).x, dy: at(0, -15).y).apply(to: top)), stored = try #require(records(down, .harnessEntry).first?.1)
    #expect(points(down) == [at(200, 85)] && stored.properties["SIDE"] == nil && stored.properties["DISTANCEFROMTOP"] == "2" && stored.properties["DISTANCEFROMTOP_FRAC1"] == "500000")
    let right = try reopened(SchematicEdit.move([entry], dx: at(15, 0).x, dy: 0).apply(to: top))
    #expect(points(right) == [at(220, 100)])
    #expect(throws: CommandError.self) { try SchematicEdit.rotate([entry], quarterTurns: 1, pivot: .init()).apply(to: top) }
    let dragged = try reopened(SchematicEdit.drag([entry], dx: at(3, 0).x, dy: at(0, -20).y).apply(to: top))
    #expect(points(dragged) == [at(200, 80)] && wireEnds(dragged).contains(at(200, 80)) && !wireEnds(down).contains(at(200, 85)))
    #expect(records(try SchematicEdit.delete([entry]).apply(to: top), .harnessEntry).isEmpty)
    let copied = try SchematicSelection(document: top, ids: [entry])
    let pasted = try reopened(copied.placing(at: at(210, 110)).apply(to: top))
    #expect(points(pasted) == [at(200, 100), at(210, 110)] && records(pasted, .harnessEntry)[1].1.properties["SIDE"] == "2")
    #expect(throws: CommandError.self) { try copied.placing(at: at(600, 600)).apply(to: top) }
    // B1833: through the system pasteboard payload too.
    let carried = try SchematicSelection(pasteboardData: copied.pasteboardData())
    let viaBoard = try reopened(carried.placing(at: at(210, 110)).apply(to: top))
    #expect(carried.anchor == copied.anchor && points(viaBoard) == [at(200, 100), at(210, 110)])
    let folder = try sheetFolder(["T.SchDoc": top.preservingData(top.schematic)]); defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "T.SchDoc"), project = try await ProjectSession.open(document: url, store: DocumentStore())
    let editor = try await project.sheetEditor(at: url.path), opened = await editor.current.document
    let id = try #require(records(opened, .harnessEntry).first?.0), lone = try SchematicSelection(document: opened, ids: [id])
    for command in [SchematicEdit.move([id], dx: 0, dy: at(0, -20).y), .drag([id], dx: 0, dy: at(0, -20).y), .delete([id]), try lone.placing(at: at(210, 80))] {
        let before = await editor.current.document
        _ = try await editor.apply([command], base: await editor.current.token)
        let changed = await editor.current.document.schematic
        #expect(!changed.hasSameContent(as: before.schematic))
        _ = try await editor.undo()
        let after = await editor.current.document
        let bytes = try after.preservingData(after.schematic), original = try before.preservingData(before.schematic)
        #expect(after.schematic.hasSameContent(as: before.schematic) && bytes == original)
    }
    await project.close()
}

/// H3: a net class directive on a wire, one on a pin joined to a power port with no wire, and one on a blanket's edge give
/// those nets their class; the blanket covers (I4, Altium's rules) the wire inside it and a pin on a power port with no wire,
/// not a wire only passing through it, one with only a dangling end under it nor one on its edge line outside it; one inside the blanket classes only the wire it
/// touches; a differential pair directive keeps its parameter; the blanket is stored in `Additional` with its bounds.
@Test func directivesGiveTheirNetsAClass() throws {
    var sheet = try partsSheet([(100, 100), (300, 100), (100, 50), (300, 50), (300, 70), (400, 70), (160, 40), (240, 40), (500, 100), (200, 60), (400, 35)],
                               ["|RECORD=17|TEXT=VCC|LOCATION.X=500|LOCATION.Y=100", "|RECORD=17|TEXT=P5V|LOCATION.X=200|LOCATION.Y=60"])
    sheet = try SchematicEdit.add(wire(at(400, 35), at(200, 35))).apply(to: sheet)   // only a dangling end under the blanket
    sheet = try SchematicEdit.add(wire(at(100, 100), at(300, 100))).apply(to: sheet)
    sheet = try SchematicEdit.add(wire(at(100, 50), at(300, 50))).apply(to: sheet)
    sheet = try SchematicEdit.add(wire(at(160, 40), at(240, 40))).apply(to: sheet)
    sheet = try SchematicEdit.add(wire(at(300, 70), at(400, 70))).apply(to: sheet)   // on the blanket's top edge line, outside it
    for fragment in [try Schematic.placing(.parameterSet, through: [at(200, 100)], parameters: [("ClassName", "PWR")]),
                     try .placing(.blanket, through: [at(150, 70), at(250, 30)]), try .placing(.parameterSet, through: [at(150, 60)], parameters: [("ClassName", "SIG")]),
                     try .placing(.parameterSet, through: [at(250, 100)], text: "DIFFPAIR", parameters: [("DifferentialPair", "True")]),
                     try .placing(.parameterSet, through: [at(200, 40)], parameters: [("ClassName", "IN")]), try .placing(.parameterSet, through: [at(500, 100)], parameters: [("ClassName", "VC")])] {
        sheet = try SchematicEdit.insert(fragment).apply(to: sheet)
    }
    let saved = try reopened(sheet), project = compiled(saved)
    let net = { (pin: String) in try #require(project.net(ofPin: pin)).name }
    #expect(project.netClasses.mapValues(Set.init) == ["PWR": [try net("R1.1")], "SIG": [try net("R7.1"), "P5V"], "IN": [try net("R7.1")], "VC": ["VCC"]])
    #expect(compiled(sheet).netClasses == project.netClasses)   // live, before the save writes the parameters' TEXT
    let blanket = try #require(records(saved, .blanket).first?.1)
    #expect(blanket.location == at(150, 30) && blanket[coordinate: "CORNER.X"] == at(250, 0).x && blanket[coordinate: "CORNER.Y"] == at(0, 70).y)
    #expect(stored(saved, "Additional").count == 2)
    let pair = SchematicObjects(saved.schematic).parameters(of: records(saved, .parameterSet)[2].0)
    #expect(pair.map(\.name) == ["DifferentialPair"] && pair.allSatisfy(\.hidden))
}

/// H3: a harness connector with its type and entries and a signal harness to a net label (all in `Additional`, owned through
/// `OWNERINDEXADDITIONALLIST`) carries each entry's wire as `Label.Entry`.
@Test func aPlacedHarnessCarriesItsEntriesNets() throws {
    var sheet = try partsSheet([(100, 100), (100, 80)])
    sheet = try SchematicEdit.insert(.placing(.harnessConnector, through: [at(200, 110), at(220, 70)], text: "HT")).apply(to: sheet)
    for (name, y) in [("P0", Int64(100)), ("P1", 80)] {
        sheet = try on(records(sheet, .harnessConnector)[0], .harnessEntry, at: at(200, y), name).apply(to: sheet)
        sheet = try SchematicEdit.add(wire(at(100, y), at(200, y))).apply(to: sheet)
    }
    sheet = try SchematicEdit.insert(.placing(.signalHarness, through: [at(220, 90), at(260, 90)])).apply(to: sheet)
    sheet = try SchematicEdit.insert(.placing(.netLabel, through: [at(260, 90)], text: "BUS")).apply(to: sheet)
    let saved = try reopened(sheet), project = compiled(saved)
    #expect(project.net(ofPin: "R1.1")?.name == "BUS.P0" && project.net(ofPin: "R2.1")?.name == "BUS.P1")
    let additional = stored(saved, "Additional").dropFirst().map { String(decoding: $0.dropFirst(4), as: UTF8.self) }
    #expect(additional.count == 5 && additional.filter { $0.contains("|OWNERINDEXADDITIONALLIST=T") }.count == 3)
}

/// H3: each placement is one undoable, redoable transaction, and the saved sheet holds them all.
@Test func everyPlacementUndoesAndRedoes() async throws {
    let folder = try sheetFolder(["S.SchDoc": schematicFixture(["|RECORD=31"])]); defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "S.SchDoc"), project = try await ProjectSession.open(document: url, store: DocumentStore())
    let editor = try await project.sheetEditor(at: url.path), symbol = try fixtureSymbol()
    func first(_ s: SchematicDocument, _ r: SchematicRecord) -> (SchematicNodeID, SchematicNode) { records(s, r)[0] }
    let commands: [(SchematicDocument) throws -> SchematicEdit] = [
        { _ in try .place(symbol, at: at(100, 100), library: "Lib.SchLib") },
        { _ in .insert(try .placing(.sheetSymbol, through: [at(200, 150), at(300, 50)])) },
        { try on(first($0, .sheetSymbol), .sheetEntry, at: at(200, 120), "IN") },
        { _ in .insert(try .placing(.parameterSet, through: [at(400, 100)], parameters: [("ClassName", "PWR")])) },
        { _ in .insert(try .placing(.blanket, through: [at(350, 150), at(450, 50)])) },
        { _ in .insert(try .placing(.harnessConnector, through: [at(200, 300), at(220, 200)], text: "HT")) },
        { try on(first($0, .harnessConnector), .harnessEntry, at: at(200, 250), "P0") },
        { _ in .insert(try .placing(.signalHarness, through: [at(220, 250), at(300, 250)])) }]
    for command in commands {
        let before = await editor.current.document
        _ = try await editor.apply([try command(before)], base: await editor.current.token)
        let after = await editor.current.document.schematic
        #expect(!after.hasSameContent(as: before.schematic))
        _ = try await editor.undo(); #expect(await editor.current.document.schematic.hasSameContent(as: before.schematic))
        _ = try await editor.redo(); #expect(await editor.current.document.schematic.hasSameContent(as: after))
    }
    try await editor.save()
    let saved = try SchematicDocument(contentsOf: url)
    #expect([SchematicRecord.component, .sheetSymbol, .sheetEntry, .parameterSet, .blanket, .harnessConnector, .harnessEntry, .harnessType, .signalHarness].map { records(saved, $0).count } == [1, 1, 1, 1, 1, 1, 1, 1, 1])
    await project.close()
}

/// H3: refused placements: an entry on a part, a harness type with no connector, a part the symbol does not have, a symbol
/// with a record of unknown geometry, retained bytes or an image (embedded or linked), a copied linked image (I4), an entry inside a
/// directive; a parameter on a pin is placed.
@Test func misplacedRecordsAreRefused() throws {
    let sheet = try partsSheet([(100, 100)]), part = records(sheet, .component)[0]
    var entry = SchematicNode.altiumDefault(.sheetEntry); entry.parent = part.0
    #expect(throws: CommandError.self) { try SchematicEdit.add(entry).apply(to: sheet) }
    #expect(throws: CommandError.self) { try SchematicEdit.add(.altiumDefault(.harnessType)).apply(to: sheet) }
    #expect(throws: CommandError.self) { try SchematicEdit.place(fixtureSymbol(), part: 3, at: .init(), library: "L") }
    var unknown = try fixtureSymbol(); unknown.schematic = try SchematicLibrary(data: LibraryFixture.schematic()).symbol(named: "Symbol").schematic
    #expect(throws: CommandError.self) { try SchematicEdit.place(unknown, at: .init(), library: "L") }
    // Side data the decoder kept as bytes (an unsupported PinTextData entry) cannot go to a sheet.
    var retained = try fixtureSymbol(); retained.problems = ["Symbol/PinTextData:0 Pin side entry 1 not applied; original bytes retained"]
    #expect(throws: CommandError.self) { try SchematicEdit.place(retained, at: .init(), library: "L") }
    // Image copies require their payload, for embedded and linked records alike.
    for embedded in ["T", "F"] {
        var image = try fixtureSymbol(), picture = SchematicNode(recordKind: 30, content: .image(corner: at(10, 10)), properties: ["EMBEDIMAGE": embedded, "FILENAME": "logo.bmp"])
        picture.parent = image.schematic!.drawingOrder[0]; image.schematic!.drawingOrder.append(image.schematic!.nodes.append(picture))
        #expect(throws: CommandError.self) { try SchematicEdit.place(image, at: .init(), library: "L") }
    }
    // An insert without linked bytes must not accidentally read a different destination file.
    var copied = Schematic(); copied.drawingOrder = [copied.nodes.append(SchematicNode(recordKind: 30, content: .image(corner: at(10, 10)), properties: ["FILENAME": "logo.bmp"]))]
    #expect(throws: CommandError.self) { try SchematicEdit.insert(copied).apply(to: sheet) }
    // Every owner in a fragment is checked (an entry inside a directive); a parameter on a pin is allowed.
    var directive = try Schematic.placing(.parameterSet, through: [at(10, 10)])
    entry.parent = directive.drawingOrder[0]; directive.drawingOrder.append(directive.nodes.append(entry))
    #expect(throws: CommandError.self) { try SchematicEdit.insert(directive).apply(to: sheet) }
    var parameter = SchematicNode.altiumDefault(.parameter); parameter.properties["NAME"] = "PinNote"; parameter.parent = records(sheet, .pin)[0].0
    #expect(SchematicObjects(try SchematicEdit.add(parameter).apply(to: sheet).schematic).parameters(of: records(sheet, .pin)[0].0).map(\.name) == ["PinNote"])
}

/// An ASCII sheet of parts: designator, location (10 mil units) and extra component fields each.
private func annotationSheet(_ parts: [(String, Int, Int, String)]) -> String {
    "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0\n|RECORD=31\n" + parts.enumerated().map { i, p in
        "|RECORD=1|UNIQUEID=U\(i)|LOCATION.X=\(p.1)|LOCATION.Y=\(p.2)\(p.3)\n|RECORD=34|OWNERINDEX=\(2 * i + 1)|TEXT=\(p.0)\n"
    }.joined()
}
private func designators(_ sheet: Schematic) -> [String] {
    sheet.nodes.ids.compactMap { id in sheet.nodes[id].flatMap { node in node.record == .designator ? { if case let .text(t) = node.content { t } else { nil } }() : nil } }
}
private func annotated(_ sheets: [Schematic], reset: Bool = false) throws -> [[String]] {
    try zip(sheets, SchematicEdit.annotate(sheets, reset: reset)).map { sheet, edits in
        var sheet = sheet; for case let .replace(id, node, _) in edits { try sheet.nodes.update(id, to: node) }
        return designators(sheet)
    }
}

/// H4: `?` designators take the lowest free number of their prefix, top to bottom then left to right, sheet after sheet;
/// reset renumbers every one; a multi-part component's parts share a number until a part repeats.
@Test func annotateNumbersByPositionFillingGaps() throws {
    let a = try SchematicDocument(data: Data(annotationSheet([("R1", 500, 500, ""), ("R?", 100, 500, ""), ("R?", 300, 100, ""), ("R?", 100, 100, ""), ("C?", 200, 300, "")]).utf8)).schematic
    let b = try SchematicDocument(data: Data(annotationSheet([("R3", 0, 0, ""), ("R?", 100, 100, "")]).utf8)).schematic
    #expect(try annotated([a, b]) == [["R1", "R2", "R5", "R4", "C1"], ["R3", "R6"]])
    #expect(try annotated([a, b], reset: true) == [["R2", "R1", "R4", "R3", "C1"], ["R6", "R5"]])
    let pack = "|PARTCOUNT=3|LIBREFERENCE=Quad"
    let u = try SchematicDocument(data: Data(annotationSheet([("U?", 0, 300, pack + "|CURRENTPARTID=1"), ("U?", 0, 200, pack + "|CURRENTPARTID=2"),
                                                        ("U?", 0, 100, pack + "|CURRENTPARTID=1")]).utf8)).schematic
    #expect(try annotated([u]) == [["U1", "U1", "U2"]])
}

/// DF-140: a sheet that refuses at apply time is reported; the sheets before and after it stay applied.
@Test func projectAnnotateReportsRefusedSheetAndContinues() async throws {
    let folder = try sheetFolder(["A.SchDoc": binarySchematic(annotationSheet([("R?", 0, 0, "")])), "B.SchDoc": binarySchematic(annotationSheet([("R?", 0, 0, "")])),
                                  "C.SchDoc": binarySchematic(annotationSheet([("R?", 0, 0, "")])),
                                  "P.PrjPcb": Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n[Document3]\nDocumentPath=C.SchDoc\n".utf8)])
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore())
    let a = try await project.sheetEditor(at: folder.appending(path: "A.SchDoc").path), b = try await project.sheetEditor(at: folder.appending(path: "B.SchDoc").path)
    let calls = Mutex(0)
    let lease = try await project.acquireControl(client: "test")
    // While sheet B is being applied, a competing edit moves it past the version the annotation was based on.
    let result = try await project.annotate(as: lease, preparing: {
        guard calls.withLock({ $0 += 1; return $0 }) == 2 else { return }
        let sheet = await b.current.document.schematic
        guard let id = sheet.nodes.ids.first(where: { sheet.nodes[$0]?.record == .designator }), var node = sheet.nodes[id] else { return }
        node.content = .text("X")
        _ = try? await b.apply([.replace(id, node)], base: await b.current.token)
    })
    try await project.releaseControl(lease)
    #expect(result.map { URL(filePath: $0.path).lastPathComponent } == ["A.SchDoc", "C.SchDoc"])
    #expect(result.refused.map { URL(filePath: $0.path).lastPathComponent } == ["B.SchDoc"] && !result.summary.isEmpty)
    #expect(designators(await a.current.document.schematic) == ["R1"])
    await project.close()
}

/// Control lost after the first sheet applied: the error names how many sheets were already annotated.
@Test func projectAnnotateReportsPartialProgressWhenControlIsLost() async throws {
    let folder = try sheetFolder(["A.SchDoc": binarySchematic(annotationSheet([("R?", 0, 0, "")])), "B.SchDoc": binarySchematic(annotationSheet([("R?", 0, 0, "")])),
                                  "P.PrjPcb": Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n".utf8)])
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore())
    let calls = Mutex(0)
    let lease = try await project.acquireControl(client: "test")
    do {
        _ = try await project.annotate(as: lease, preparing: {
            if calls.withLock({ $0 += 1; return $0 }) == 2 { await project.revokeControl() }
        })
        Issue.record("Expected the annotation to stop")
    } catch let CommandError.refused(reason) {
        #expect(reason.contains("Annotation stopped") && reason.contains("1 sheet(s) were already annotated"))
    }
    await project.close()
}

/// H4: a project annotates as one undoable transaction per changed sheet, then saves; one with a missing sheet is refused.
@Test func projectAnnotateIsOneTransactionPerSheet() async throws {
    let folder = try sheetFolder(["A.SchDoc": binarySchematic(annotationSheet([("R?", 0, 100, ""), ("R1", 0, 0, "")])),
                                  "B.SchDoc": binarySchematic(annotationSheet([("R?", 0, 0, "")])), "C.SchDoc": binarySchematic(annotationSheet([("C1", 0, 0, "")])),
                                  "P.PrjPcb": Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n[Document3]\nDocumentPath=C.SchDoc\n".utf8)])
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore())
    let result = try await project.annotate()
    #expect(result.map { URL(filePath: $0.path).lastPathComponent } == ["A.SchDoc", "B.SchDoc"] && result.map(\.changes) == [["R? -> R2"], ["R? -> R3"]])
    let a = try await project.sheetEditor(at: folder.appending(path: "A.SchDoc").path), c = try await project.sheetEditor(at: folder.appending(path: "C.SchDoc").path)
    let (undo, dirty) = (await a.state().undoCount, await c.state().dirty)
    #expect(undo == 1 && !dirty)
    _ = try await a.undo()
    #expect(designators(await a.current.document.schematic) == ["R?", "R1"])
    _ = try await a.redo(); try await a.save()
    #expect(designators(try SchematicDocument(contentsOf: folder.appending(path: "A.SchDoc")).schematic) == ["R2", "R1"])
    await project.close()
    // A missing sheet may hold the numbers it would give out: nothing is annotated.
    try Data("[Design]\n[Document1]\nDocumentPath=B.SchDoc\n[Document2]\nDocumentPath=Lost.SchDoc\n".utf8).write(to: folder.appending(path: "Q.PrjPcb"))
    let lost = try await ProjectSession.open(folder.appending(path: "Q.PrjPcb"), store: DocumentStore())
    await #expect(throws: CommandError.self) { try await lost.annotate() }
    let b = try await lost.sheetEditor(at: folder.appending(path: "B.SchDoc").path)
    #expect(designators(await b.current.document.schematic) == ["R?"])
    await lost.close()
}

/// K3: all four processing orders use native y-up coordinates; default preserves the former descending-y order.
@Test func annotationProcessingOrders() throws {
    let sheet = try SchematicDocument(data: Data(annotationSheet([("R?", 0, 100, ""), ("R?", 100, 100, ""), ("R?", 0, 0, ""), ("R?", 100, 0, "")]).utf8)).schematic
    for (order, expected) in [(AnnotationOrder.upThenAcross, ["R2", "R4", "R1", "R3"]), (.downThenAcross, ["R1", "R3", "R2", "R4"]),
                              (.acrossThenUp, ["R3", "R4", "R1", "R2"]), (.acrossThenDown, ["R1", "R2", "R3", "R4"])] {
        var next = sheet
        for case let .replace(id, node, _) in try SchematicEdit.annotate([sheet], order: order)[0] { try next.nodes.update(id, to: node) }
        #expect(designators(next) == expected)
    }
}

/// K3: preview never edits; current-sheet scope reserves project numbers, Accept rejects stale input, reset and annotate undo.
@Test func annotationPreviewScopeResetAndStaleAcceptance() async throws {
    let folder = try sheetFolder(["A.SchDoc": binarySchematic(annotationSheet([("R?", 0, 100, ""), ("R4", 0, 0, "")])),
                                  "B.SchDoc": binarySchematic(annotationSheet([("R1", 0, 100, ""), ("R?", 0, 0, "")])),
                                  "P.PrjPcb": Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n".utf8)])
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore())
    let aPath = folder.appending(path: "A.SchDoc").path, bPath = folder.appending(path: "B.SchDoc").path
    let a = try await project.sheetEditor(at: aPath), b = try await project.sheetEditor(at: bPath)
    let plan = try await project.annotationPlan(sheet: aPath)
    #expect(plan.changes.map(\.proposed) == ["R2"] && plan.changes.map(\.current) == ["R?"])
    #expect(await a.state().undoCount == 0)
    #expect(await b.state().undoCount == 0)
    _ = try await project.annotate(sheet: aPath, accepting: plan)
    #expect(designators(await a.current.document.schematic) == ["R2", "R4"])
    #expect(designators(await b.current.document.schematic) == ["R1", "R?"])
    await #expect(throws: CommandError.self) { try await project.annotate(sheet: aPath, accepting: plan) }
    let reset = try await project.annotationPlan(resetOnly: true, sheet: aPath)
    #expect(reset.changes.map(\.proposed) == ["R?", "R?"])
    _ = try await project.annotate(resetOnly: true, sheet: aPath, accepting: reset)
    #expect(await a.state().undoCount == 2)
    _ = try await project.annotate(sheet: aPath)
    #expect(designators(await a.current.document.schematic) == ["R2", "R3"])
    _ = try await a.undo(); #expect(designators(await a.current.document.schematic) == ["R?", "R?"])
    _ = try await a.undo(); #expect(designators(await a.current.document.schematic) == ["R2", "R4"])
    _ = try await a.undo(); #expect(await !a.state().dirty)
    // A foreign controller remains a visible capability refusal, even in a dry run.
    let lease = try await a.session.acquireControl(client: "test")
    await #expect(throws: CommandError.self) { try await project.annotationPlan() }
    try await a.session.releaseControl(lease)
    await project.close()
}

@Test func standaloneAnnotationResetRefusesLostPackageIdentity() throws {
    let pack = "|PARTCOUNT=3|LIBREFERENCE=Dual"
    let interleaved = try SchematicDocument(data: Data(annotationSheet([("U10", 0, 400, pack + "|CURRENTPARTID=1"), ("U20", 0, 300, pack + "|CURRENTPARTID=2"),
        ("U10", 0, 200, pack + "|CURRENTPARTID=2"), ("U20", 0, 100, pack + "|CURRENTPARTID=1")]).utf8)).schematic
    #expect(throws: CommandError.self) { try SchematicEdit.resetAnnotation([interleaved]) }
    #expect(try annotated([interleaved], reset: true) == [["U1", "U2", "U1", "U2"]])
    let grouped = try SchematicDocument(data: Data(annotationSheet([("U10", 0, 400, pack + "|CURRENTPARTID=1"), ("U10", 0, 300, pack + "|CURRENTPARTID=2")]).utf8)).schematic
    #expect(try SchematicEdit.resetAnnotation([grouped])[0].count == 2)
}

/// A reset must remain safe when the next annotation uses a different offered order.
@Test func standaloneAnnotationResetChecksEveryFutureOrder() throws {
    let pack = "|PARTCOUNT=3|LIBREFERENCE=Dual"
    let sheet = try SchematicDocument(data: Data(annotationSheet([
        ("U10", 0, 400, pack + "|CURRENTPARTID=1"), ("U20", 100, 300, pack + "|CURRENTPARTID=2"),
        ("U10", 0, 200, pack + "|CURRENTPARTID=2"), ("U20", 100, 100, pack + "|CURRENTPARTID=1")]).utf8)).schematic
    for order in AnnotationOrder.allCases {
        #expect(throws: CommandError.self) { try SchematicEdit.resetAnnotation([sheet], order: order) }
    }
    #expect(designators(sheet) == ["U10", "U20", "U10", "U20"])
    let grouped = try SchematicDocument(data: Data(annotationSheet([
        ("U10", 0, 400, pack + "|CURRENTPARTID=1"), ("U10", 0, 300, pack + "|CURRENTPARTID=2")]).utf8)).schematic
    var cleared = grouped
    for case let .replace(id, node, _) in try SchematicEdit.resetAnnotation([grouped], order: .acrossThenDown)[0] {
        try cleared.nodes.update(id, to: node)
    }
    #expect(try annotated([cleared]) == [["U1", "U1"]])
}

/// Current-sheet annotation must not split an unnumbered package across successive sheet commands.
@Test func annotationCurrentSheetRefusesUnnumberedSplitPackage() async throws {
    let pack = "|PARTCOUNT=3|LIBREFERENCE=Dual"
    let folder = try sheetFolder([
        "A.SchDoc": binarySchematic(annotationSheet([("U?", 0, 100, pack + "|CURRENTPARTID=1")])),
        "B.SchDoc": binarySchematic(annotationSheet([("U?", 0, 100, pack + "|CURRENTPARTID=2")])),
        "P.PrjPcb": Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n".utf8)])
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore())
    let aPath = folder.appending(path: "A.SchDoc").path, bPath = folder.appending(path: "B.SchDoc").path
    let a = try await project.sheetEditor(at: aPath), b = try await project.sheetEditor(at: bPath)
    for path in [aPath, bPath] {
        await #expect(throws: CommandError.self) { try await project.annotationPlan(sheet: path) }
        await #expect(throws: CommandError.self) { try await project.annotate(sheet: path) }
    }
    #expect(designators(await a.current.document.schematic) == ["U?"])
    #expect(designators(await b.current.document.schematic) == ["U?"])
    #expect(await a.state().undoCount == 0)
    #expect(await b.state().undoCount == 0)
    _ = try await project.annotate()
    #expect(designators(await a.current.document.schematic) == ["U1"])
    #expect(designators(await b.current.document.schematic) == ["U1"])
    #expect(try await project.annotationPlan(sheet: aPath).changes.isEmpty)
    await project.close()

    // A repeated A starts another package: equal library/prefix alone must not refuse scope.
    let separate = try SchematicDocument(data: Data(annotationSheet([("U?", 0, 100, pack + "|CURRENTPARTID=1")]).utf8)).schematic
    #expect(try SchematicEdit.annotate([separate, separate], only: [0]).map(\.count) == [1, 0])
}

@Test func annotationResetRefusesSplitPackageScope() throws {
    let pack = "|PARTCOUNT=3|LIBREFERENCE=Dual"
    let a = try SchematicDocument(data: Data(annotationSheet([("U10", 0, 100, pack + "|CURRENTPARTID=1")]).utf8)).schematic
    let b = try SchematicDocument(data: Data(annotationSheet([("U10", 0, 100, pack + "|CURRENTPARTID=2")]).utf8)).schematic
    #expect(throws: CommandError.self) { try SchematicEdit.resetAnnotation([a, b], only: [0]) }
    #expect(throws: CommandError.self) { try SchematicEdit.annotate([a, b], reset: true, only: [0]) }
    #expect(try SchematicEdit.resetAnnotation([a, b]).map(\.count) == [1, 1])
}

@Test func annotationPreviewRefusesDuplicateReferencesAndReadOnlySheets() async throws {
    let text = annotationSheet([("R?", 0, 0, "")])
    let folder = try sheetFolder(["A.SchDoc": binarySchematic(text), "ASCII.SchDoc": Data(text.utf8),
        "P.PrjPcb": Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=A.SchDoc\n".utf8)])
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore())
    do { _ = try await project.annotationPlan(); Issue.record("Duplicate references accepted") }
    catch { #expect(String(describing: error).contains("referenced more than once")) }
    let editor = try await project.sheetEditor(at: folder.appending(path: "A.SchDoc").path)
    #expect(await editor.state().undoCount == 0)
    await project.close()
    let ascii = try await ProjectSession.open(document: folder.appending(path: "ASCII.SchDoc"), store: DocumentStore())
    await #expect(throws: CommandError.self) { try await ascii.annotationPlan() }
    await ascii.close()
}

/// K3: annotation only changes text tokens in native designator records; all other stream bytes survive own-reader reopen.
@Test func corpusAnnotationPreservesOtherRecordBytes() throws {
    let url = Corpus.root.appending(path: "openrex-v1i1/design/[26] - PWR PMIC.SchDoc")
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Corpus sheet missing: \(url.path)") }
    let source = try Data(contentsOf: url), document = try SchematicDocument(data: source)
    var next = document.schematic
    let edits = try SchematicEdit.annotate([next], reset: true)[0]
    #expect(!edits.isEmpty)
    for case let .replace(id, node, _) in edits { try next.nodes.update(id, to: node) }
    let bytes = try document.preservingData(next), reopened = try SchematicDocument(data: bytes)
    #expect(designators(reopened.schematic) == designators(next))
    var changed = 0
    for stream in document.streams {
        let saved = try #require(reopened.streams.first { $0.path == stream.path })
        #expect(stream.records.count == saved.records.count)
        if stream.records.isEmpty { #expect(stream.data == saved.data); continue }
        for (oldRange, newRange) in zip(stream.records, saved.records) {
            let old = Data(stream.data[oldRange]), new = Data(saved.data[newRange])
            if old == new { continue }
            changed += 1
            var oldBody = Data(old.dropFirst(4)), newBody = Data(new.dropFirst(4)), oldZeros = 0, newZeros = 0
            while oldBody.last == 0 { oldBody.removeLast(); oldZeros += 1 }
            while newBody.last == 0 { newBody.removeLast(); newZeros += 1 }
            #expect(oldZeros == newZeros)
            let oldTokens = oldBody.split(separator: 124, omittingEmptySubsequences: false)
            let newTokens = newBody.split(separator: 124, omittingEmptySubsequences: false)
            #expect(oldTokens.contains { $0 == Data("RECORD=34".utf8) })
            func isText(_ token: Data.SubSequence) -> Bool { token.starts(with: Data("TEXT=".utf8)) || token.starts(with: Data("%UTF8%TEXT=".utf8)) }
            #expect(oldTokens.filter { !isText($0) } == newTokens.filter { !isText($0) })
        }
        #expect(stream.data.suffix(from: stream.records.last!.upperBound) == saved.data.suffix(from: saved.records.last!.upperBound))
    }
    #expect(changed == edits.count)
    #expect(try Data(contentsOf: url) == source)
}

/// H6: a part turned while placing (Space, X) comes turned about its location; the sheet's power ports and ports edit their
/// name, style and size through the property schema, and the edits save.
@Test func aTurnedPartAndSheetRecordPropertiesComeThroughTheSheetCommands() throws {
    let symbol = try fixtureSymbol(), original = try partsSheet([])
    func pins(_ edit: SchematicEdit) throws -> [SchematicPoint] { records(try edit.apply(to: original), .pin).map(\.1.location) }
    let plain = try pins(.place(symbol, at: at(100, 100), library: "L")), turned = try pins(.place(symbol, at: at(100, 100), library: "L", quarterTurns: 1))
    #expect(!plain.isEmpty && turned == plain.map { .init(x: at(100, 100).x - ($0.y - at(100, 100).y), y: at(100, 100).y + ($0.x - at(100, 100).x)) })
    var sheet = original
    for record in [SchematicRecord.powerPort, .port] { sheet = try SchematicEdit.insert(Schematic.placing(record, through: [at(10, 10)])).apply(to: sheet) }
    let context = LibraryPropertyContext(unit: .mil, locale: Locale(identifier: "en_US_POSIX"))
    for (record, edits) in [(SchematicRecord.powerPort, ["Name": "GND", "Style": "Power Ground"]), (.port, ["Name": "CLK", "IO type": "Input", "Width": "300"])] {
        let (id, node) = records(sheet, record)[0]
        var object = LibraryObject(.node(node)); try LibraryProperties.set(edits, in: &object, context)
        guard case let .node(edited) = object.primitive else { Issue.record("not a node"); return }
        sheet = try SchematicEdit.replace(id, edited).apply(to: sheet)
    }
    let saved = try reopened(sheet)
    #expect(records(saved, .powerPort)[0].1.content == .power(name: "GND", style: 4))
    #expect(records(saved, .port)[0].1.content == .port(name: "CLK", width: 3_000_000, height: 1_000_000, style: 3) && records(saved, .port)[0].1.properties["IOTYPE"] == "2")
}

/// H6: a wire's corner handle keeps its angles (the horizontal run stretches from its pin, the vertical one goes along), a
/// free end moves alone; a blanket refits its bounds after a vertex edit; a parameter set's Net class field adds the
/// `ClassName` parameter that classes its net.
@Test func wireCornersBlanketBoundsAndNetClassesEditThroughTheSheetCommands() throws {
    var sheet = try partsSheet([(100, 100)])
    sheet = try SchematicEdit.add(wire(at(100, 100), at(200, 100), at(200, 200))).apply(to: sheet)
    let w = records(sheet, .wire)[0].0
    #expect(paths(try reopened(try SchematicEdit.dragVertex(w, vertex: 1, dx: 30 * 100_000, dy: 0).apply(to: sheet))) == [[at(100, 100), at(230, 100), at(230, 200)]])
    #expect(paths(try SchematicEdit.dragVertex(w, vertex: 2, dx: 10 * 100_000, dy: 10 * 100_000).apply(to: sheet)) == [[at(100, 100), at(200, 100), at(210, 210)]])
    sheet = try SchematicEdit.insert(Schematic.placing(.blanket, through: [at(300, 300), at(400, 250)])).apply(to: sheet)
    let b = records(sheet, .blanket)[0].0; var blanket = records(sheet, .blanket)[0].1
    blanket.content = .path([at(300, 300), at(450, 300), at(450, 240), at(300, 250)], closed: true)
    let fitted = try #require(records(try reopened(try SchematicEdit.replace(b, blanket).apply(to: sheet)), .blanket).first?.1)
    #expect(fitted.location == at(300, 240) && fitted[coordinate: "CORNER.X"] == at(450, 0).x && fitted[coordinate: "CORNER.Y"] == at(0, 300).y)
    sheet = try SchematicEdit.insert(Schematic.placing(.parameterSet, through: [at(150, 100)])).apply(to: sheet)
    let (set, node) = records(sheet, .parameterSet)[0]
    var object = LibraryObject(.node(node))
    try LibraryProperties.set(["Net class": "PWR"], in: &object, LibraryPropertyContext(unit: .mil, locale: Locale(identifier: "en_US_POSIX")))
    var p = try #require(object.parameters.first); p.parent = set
    let saved = try reopened(try SchematicEdit.add(p).apply(to: sheet))
    #expect(compiled(saved).netClasses.keys.sorted() == ["PWR"] && SchematicObjects(saved.schematic).parameters(of: records(saved, .parameterSet)[0].0).map(\.hidden) == [true])
}

// MARK: I4 writer, commands, annotate

/// I4: a wire drawn after a harness connector goes before the `Additional` records, as the saved file draws it back; a drawing
/// order putting a FileHeader record after an Additional one is refused by the writer.
@Test func newRecordsKeepTheSavedDrawingOrder() throws {
    var sheet = try SchematicEdit.insert(.placing(.harnessConnector, through: [at(200, 110), at(220, 70)], text: "HT")).apply(to: try partsSheet([]))
    sheet = try SchematicEdit.add(wire(at(150, 90), at(250, 90))).apply(to: sheet)
    let kinds = { (s: SchematicDocument) in s.schematic.drawingOrder.compactMap { s.schematic.nodes[$0]?.record } }
    #expect(kinds(sheet) == [.sheet, .wire, .harnessConnector, .harnessType])
    #expect(try kinds(reopened(sheet)) == kinds(sheet))
    var mixed = sheet; mixed.schematic.drawingOrder.append(mixed.schematic.drawingOrder.remove(at: 1))
    #expect(throws: LibraryError.self) { try reopened(mixed) }
}

/// I4: an edit giving a record an owner of a kind Altium does not store for it (a wire under a net label), or none (a pin
/// detached from its part, a new wire with no owner), is refused on save; a label under a template is stored.
@Test func aNewOwnerOfTheWrongKindIsRefused() throws {
    var sheet = try SchematicEdit.insert(.placing(.netLabel, through: [at(100, 100)], text: "A")).apply(to: try partsSheet([(50, 50)], ["|RECORD=39"]))
    sheet = try SchematicEdit.add(wire(at(100, 100), at(200, 100))).apply(to: sheet)
    var (w, node) = records(sheet, .wire)[0]; node.parent = records(sheet, .netLabel)[0].0
    let owned = try SchematicEdit.replace(w, node).apply(to: sheet)
    #expect(throws: LibraryError.self) { try reopened(owned) }
    var (p, pin) = records(sheet, .pin)[0]; pin.parent = nil
    #expect(throws: LibraryError.self) { try reopened(try SchematicEdit.replace(p, pin).apply(to: sheet)) }
    var ownerless = sheet; node.parent = nil; ownerless.schematic.drawingOrder.insert(ownerless.schematic.nodes.append(node), at: 2)
    #expect(throws: LibraryError.self) { try reopened(ownerless) }
    var label = SchematicNode.altiumDefault(.label); label.content = .text("T"); label.parent = records(sheet, .template)[0].0
    let templated = try reopened(try SchematicEdit.add(label).apply(to: sheet))
    #expect(records(templated, .label).map { templated.schematic.nodes[$0.1.parent!]?.record } == [.template])
    #expect(try records(reopened(sheet), .wire).count == 1)
}

/// I4: Reset and Annotate keeps each numbered multi-part package (U10A U20B U10B U20A top to bottom: U1A U2B U1B U2A, not
/// U1A U1B U2B U2A); a package holding a part twice is refused.
@Test func resetAnnotateKeepsPackages() throws {
    let pack = "|PARTCOUNT=3|LIBREFERENCE=Dual"
    let u = try SchematicDocument(data: Data(annotationSheet([("U10", 0, 400, pack + "|CURRENTPARTID=1"), ("U20", 0, 300, pack + "|CURRENTPARTID=2"),
                                                        ("U10", 0, 200, pack + "|CURRENTPARTID=2"), ("U20", 0, 100, pack + "|CURRENTPARTID=1")]).utf8)).schematic
    #expect(try annotated([u], reset: true) == [["U1", "U2", "U1", "U2"]])
    let twice = try SchematicDocument(data: Data(annotationSheet([("U10", 0, 200, pack + "|CURRENTPARTID=1"), ("U10", 0, 100, pack + "|CURRENTPARTID=1")]).utf8)).schematic
    #expect(throws: CommandError.self) { try SchematicEdit.annotate([twice], reset: true) }
    #expect(try annotated([twice]) == [["U10", "U10"]])
    let lockedTwice = try SchematicDocument(data: Data(annotationSheet([
        ("U10", 0, 200, pack + "|CURRENTPARTID=1|DESIGNATORLOCKED=T"),
        ("U10", 0, 100, pack + "|CURRENTPARTID=1")
    ]).utf8)).schematic
    #expect(throws: CommandError.self) { try SchematicEdit.annotate([lockedTwice], reset: true) }
    #expect(throws: CommandError.self) { try SchematicEdit.resetAnnotation([lockedTwice]) }
    #expect(try annotated([lockedTwice]) == [["U10", "U10"]])
    // The number as written: U01 and U1 are two packages.
    let zeros = try SchematicDocument(data: Data(annotationSheet([("U01", 0, 200, pack + "|CURRENTPARTID=1"), ("U1", 0, 100, pack + "|CURRENTPARTID=2")]).utf8)).schematic
    #expect(try annotated([zeros], reset: true) == [["U1", "U2"]])
}

/// I4: a U-shaped blanket covers a wire with a segment along its base, not one whose segment spans its gap between two
/// vertices under its arms.
@Test func aConcaveBlanketCoversWholeSegmentsOnly() throws {
    var sheet = try partsSheet([(50, 90), (350, 90), (50, 40), (350, 40)])
    for y in [Int64(90), 40] { sheet = try SchematicEdit.add(wire(at(50, y), at(120, y), at(280, y), at(350, y))).apply(to: sheet) }
    sheet = try SchematicEdit.insert(.placing(.blanket, through: [at(100, 100), at(300, 0)])).apply(to: sheet)
    var (b, blanket) = records(sheet, .blanket)[0]
    blanket.content = .path([at(100, 100), at(300, 100), at(300, 0), at(250, 0), at(250, 80), at(150, 80), at(150, 0), at(100, 0)], closed: true)
    sheet = try SchematicEdit.replace(b, blanket).apply(to: sheet)
    sheet = try SchematicEdit.insert(.placing(.parameterSet, through: [at(100, 50)], parameters: [("ClassName", "U")])).apply(to: sheet)
    let project = compiled(try reopened(sheet))
    #expect(project.netClasses.mapValues(Set.init) == ["U": [try #require(project.net(ofPin: "R1.1")).name]])
}

/// I4: a net class directive on a bus or a signal harness, or on a blanket over a bus's end, classes the member nets.
@Test func classDirectivesOnBusesAndHarnessesClassTheirMembers() throws {
    var sheet = try partsSheet([(100, 100), (100, 80)])
    for (name, y) in [("D0", Int64(100)), ("D1", 80)] {
        sheet = try SchematicEdit.add(wire(at(100, y), at(150, y))).apply(to: sheet)
        sheet = try SchematicEdit.insert(.placing(.netLabel, through: [at(120, y)], text: name)).apply(to: sheet)
    }
    for fragment in [try Schematic.placing(.bus, through: [at(200, 120), at(200, 60)]), try .placing(.netLabel, through: [at(200, 60)], text: "D[0..1]"),
                     try .placing(.parameterSet, through: [at(200, 70)], parameters: [("ClassName", "FAST")]),
                     try .placing(.blanket, through: [at(190, 65), at(210, 55)]), try .placing(.parameterSet, through: [at(190, 60)], parameters: [("ClassName", "BL")])] {
        sheet = try SchematicEdit.insert(fragment).apply(to: sheet)
    }
    #expect(compiled(try reopened(sheet)).netClasses == ["FAST": ["D0", "D1"], "BL": ["D0", "D1"]])
    var harness = try partsSheet([(100, 100), (100, 80)])
    harness = try SchematicEdit.insert(.placing(.harnessConnector, through: [at(200, 110), at(220, 70)], text: "HT")).apply(to: harness)
    for (name, y) in [("P0", Int64(100)), ("P1", 80)] {
        harness = try on(records(harness, .harnessConnector)[0], .harnessEntry, at: at(200, y), name).apply(to: harness)
        harness = try SchematicEdit.add(wire(at(100, y), at(200, y))).apply(to: harness)
    }
    for fragment in [try Schematic.placing(.signalHarness, through: [at(220, 90), at(260, 90)]), try .placing(.netLabel, through: [at(260, 90)], text: "BUS"),
                     try .placing(.parameterSet, through: [at(240, 90)], parameters: [("ClassName", "HS")])] {
        harness = try SchematicEdit.insert(fragment).apply(to: harness)
    }
    #expect(compiled(try reopened(harness)).netClasses == ["HS": ["BUS.P0", "BUS.P1"]])
}

/// J6: the current (second) footprint resolves by its entity, case-insensitively. A No ERC marker off the part's pins (here at its
/// origin) does not silence library issues.
@Test func footprintERCUsesCurrentModelAndProjectLibraryNames() throws {
    let document = try SchematicDocument(data: schematicFixture([
        "|RECORD=31", "|RECORD=1|LIBREFERENCE=Part|UNIQUEID=AAAAAAAA", "|RECORD=34|OWNERINDEX=1|TEXT=U1",
        "|RECORD=44|OWNERINDEX=1", "|RECORD=45|OWNERINDEX=3|MODELTYPE=PCBLIB|MODELNAME=Other",
        "|RECORD=45|OWNERINDEX=3|MODELTYPE=PCBLIB|MODELNAME=Display|MODELDATAFILEENTITY0=Footprint|ISCURRENT=T",
        "|RECORD=1|LIBREFERENCE=None|UNIQUEID=BBBBBBBB", "|RECORD=34|OWNERINDEX=6|TEXT=R1",
        "|RECORD=1|LIBREFERENCE=Drawing|UNIQUEID=CCCCCCCC|COMPONENTKIND=2", "|RECORD=34|OWNERINDEX=8|TEXT=G1",
        "|RECORD=22|LOCATION.X=0|LOCATION.Y=0|SUPPRESSALL=T",
        "|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=0|X2=100|Y2=0"]))
    func messages(_ names: Set<String>?) -> [String] {
        CompiledProject(sheets: [("S.SchDoc", SheetConnectivity(document.schematic))], options: .init(), footprintNames: names).violations.map(\.message)
    }
    // R1 has no footprint (a BOM-only part): Altium reports nothing.
    let missing = "Part U1 footprint Footprint is missing from project and installed PCB libraries"
    #expect(messages(["fOoTpRiNt"]).isEmpty)
    #expect(messages([]) == [missing])
    #expect(messages(nil).isEmpty)
    let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(CompiledProject(sheets: [("S", SheetConnectivity(document.schematic))], options: .init(), footprintNames: []))) as? [String: Any])
    let violations = try #require(encoded["violations"] as? [[String: Any]])
    #expect(violations.count == 1 && violations[0]["message"] as? String == missing && violations[0]["instance"] as? Int == 0)
    #expect(violations[0]["id"] != nil)
}

/// A PcbLib a tab opened lazily gives the project compile the same footprint issue as an eager open: a corrupt data stream.
@Test func projectCompileOfALazilyOpenedPcbLibReportsACorruptFootprintLikeAnEagerOpen() async throws {
    let sheet = schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=AAAAAAAA", "|RECORD=34|OWNERINDEX=1|TEXT=U1",
        "|RECORD=44|OWNERINDEX=1", "|RECORD=45|OWNERINDEX=3|MODELTYPE=PCBLIB|MODELNAME=Footprint|ISCURRENT=T"])
    let folder = try sheetFolder(["A.SchDoc": sheet, "P.PrjPcb": Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=L.PcbLib\n".utf8)])
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "L.PcbLib")
    try CompoundFile(data: LibraryFixture.pcb()).rebuilt(changing: ["Footprint/Data": Data([1, 2, 3, 4, 5, 6, 7, 8])]).write(to: url)
    func footprintIssues(lazily: Bool) async throws -> [String] {
        let store = DocumentStore()
        if lazily { _ = try await store.library(at: url, for: DocumentStore.Owner.make(), lazily: true) }
        let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: store)
        let issues = try await project.compiled().issues.filter { $0.hasPrefix("PCB library L.PcbLib footprint Footprint not checked:") }
        await project.close()
        return issues
    }
    let eager = try await footprintIssues(lazily: false), lazy = try await footprintIssues(lazily: true)
    #expect(eager.count == 1 && lazy == eager)
}

/// J6: the shared PcbLib facade's edits, undo and clean eviction/reopen invalidate the project compile.
@Test func projectFootprintWarningsFollowLibrariesAndUnreadableReferences() async throws {
    let sheet = schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=AAAAAAAA", "|RECORD=34|OWNERINDEX=1|TEXT=U1",
        "|RECORD=44|OWNERINDEX=1", "|RECORD=45|OWNERINDEX=3|MODELTYPE=PCBLIB|MODELNAME=Footprint|ISCURRENT=T"])
    let folder = try sheetFolder(["A.SchDoc": sheet, "L.PcbLib": LibraryFixture.pcb(), "P.PrjPcb": Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=L.PcbLib\n".utf8)])
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore())
    let initial = try await project.snapshot()
    #expect(initial.compiled.violations.isEmpty)
    let library = try await project.library(at: folder.appending(path: "L.PcbLib").path), version = await library.current
    _ = try await library.apply([.rename(version.document.order[0], "Other")], base: version.token)
    let changed = try await project.snapshot()
    #expect(changed.id != initial.id && changed.compiled.violations.count == 1)
    #expect(changed.compiled.violations[0].message == "Part U1 footprint Footprint is missing from project and installed PCB libraries")
    _ = try await library.undo()
    #expect(try await project.compiled().violations.isEmpty)
    await project.evict(keeping: [])
    let copy = folder.appending(path: "Copy.PcbLib")
    try LibraryFixture.pcb().write(to: copy)
    let renamed = try await LibraryEditingSession.open(data: LibraryFixture.pcb(), url: copy, backingURL: copy)
    let next = await renamed.current
    _ = try await renamed.apply([.rename(next.document.order[0], "Other")], base: next.token)
    try await renamed.save()
    try Data(contentsOf: folder.appending(path: "Copy.PcbLib")).write(to: folder.appending(path: "L.PcbLib"))
    #expect(try await project.compiled().violations.count == 1)
    await project.close()
    // The directory lists Footprint, but its backing storage is absent.
    let file = try CompoundFile(data: LibraryFixture.pcb())
    let removed = Dictionary(uniqueKeysWithValues: file.streams.filter { $0.path.hasPrefix("Footprint/") }.map { ($0.path, Optional<Data>.none) })
    try file.rebuilt(changing: removed).write(to: folder.appending(path: "L.PcbLib"))
    let unresolved = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore())
    let unresolvedResult = try await unresolved.compiled()
    #expect(unresolvedResult.violations.count == 1)
    #expect(unresolvedResult.issues.contains { $0.hasPrefix("PCB library L.PcbLib footprint Footprint not checked:") })
    await unresolved.close()
    // A declared but unreadable library is not the installed-library exception.
    try Data([1, 2, 3]).write(to: folder.appending(path: "L.PcbLib"))
    let broken = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore())
    let result = try await broken.compiled()
    #expect(result.violations.count == 1 && result.issues.contains { $0.hasPrefix("PCB library L.PcbLib not checked:") })
    await broken.close()
    try FileManager.default.removeItem(at: folder.appending(path: "L.PcbLib"))
    let missing = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore())
    #expect(try await missing.compiled().violations.count == 1)
    await missing.close()
    try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let installed = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore())
    #expect(try await installed.compiled().violations.isEmpty)
    await installed.close()
}

/// J6: native model tokens keep their order, encoding and opaque fields; only the new owner and unique ID may differ.
@Test func corpusPlacedFootprintLinksKeepTheirRawTokens() throws {
    let url = Corpus.root.appending(path: "einsy-rambo/design/libraries/murata-filter.SCHLIB")
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("J6 native SchLib corpus missing") }
    let bytes = try Data(contentsOf: url), library = try SchematicLibrary(data: bytes)
    let symbol = try library.symbol(named: "NFM3DC", preservingRoot: true)
    let item = EditableLibraryItem(name: symbol.name, storage: symbol.name, schematic: symbol.schematic, fonts: symbol.fonts, problems: symbol.problems.map(\.message))
    let placed = try SchematicEdit.place(item, at: .init(), library: url.lastPathComponent).apply(to: partsSheet([]))
    let saved = try reopened(placed)
    func tokens(_ raw: Data) -> [Data] {
        raw.dropFirst(4).dropLast().split(separator: 0x7c, omittingEmptySubsequences: false).map(Data.init).filter {
            !$0.starts(with: Data("OWNERINDEX=".utf8)) && !$0.starts(with: Data("UNIQUEID=".utf8))
        }
    }
    let original = symbol.schematic.drawingOrder.compactMap { symbol.schematic.copiedRecords[$0] }
    let actual = saved.schematic.drawingOrder.filter { saved.schematic.nodes[$0]?.record.map { (44...48).contains($0.rawValue) } == true }.map { id in
        let source = saved.schematic.nodes.source(of: id)!; return Data(saved.streams[Int(source.stream)].data[source.range])
    }
    #expect(!original.isEmpty && original.map(tokens) == actual.map(tokens))
    let before = try #require(SchematicObjects(symbol.schematic).components.first), after = try #require(SchematicObjects(saved.schematic).components.first)
    #expect(before.implementations.map(\.modelName) == after.implementations.map(\.modelName))
    #expect(before.footprint == after.footprint)
    #expect(try Data(contentsOf: url) == bytes)
}

/// J6: a placed model keeps its library path, managed keys, non-first default, maps and model parameters after save/reopen.
@Test func placedFootprintLinksKeepMapsParametersAndLibraryReferences() throws {
    let base = LibraryFixture.schematic(unknown: false), file = try CompoundFile(data: base)
    let stream = try #require(file.stream("Symbol/Data"))
    func block(_ text: String) -> Data {
        let payload = Data(text.utf8) + Data([0]), size = UInt32(payload.count)
        return Data((0..<4).map { UInt8(truncatingIfNeeded: size >> ($0 * 8)) }) + payload
    }
    let links = ["|RECORD=44|OWNERINDEX=0",
        "|RECORD=45|OWNERINDEX=5|MODELNAME=Other|MODELTYPE=PCBLIB|DATAFILECOUNT=1|MODELDATAFILEENTITY0=Other|MODELDATAFILEKIND0=PCBLib",
        "|RECORD=46|OWNERINDEX=6", "|RECORD=48|OWNERINDEX=6",
        "|RECORD=45|OWNERINDEX=5|MODELNAME=Display|MODELTYPE=PCBLIB|DATAFILECOUNT=1|MODELDATAFILEENTITY0=Footprint|MODELDATAFILEKIND0=PCBLib|MODELDATAFILE0=Parts\\Board.PcbLib|ISCURRENT=T|MODELITEMGUID=item|MODELREVISIONGUID=revision|MODELVAULTGUID=vault|OPAQUE_LINK=keep",
        "|RECORD=46|OWNERINDEX=9", "|RECORD=47|OWNERINDEX=10|DESINTF=1|DESIMPCOUNT=2|DESIMP0=A|DESIMP1=B",
        "|RECORD=48|OWNERINDEX=9", "|RECORD=41|OWNERINDEX=12|NAME=ModelParameter|TEXT=retained"]
    let bytes = try file.rebuilt(changing: ["Symbol/Data": Data(file.bytes(of: stream)) + links.reduce(Data()) { $0 + block($1) }])
    let symbol = try SchematicLibrary(data: bytes).symbol(named: "Symbol", preservingRoot: true)
    let item = EditableLibraryItem(name: symbol.name, storage: symbol.name, schematic: symbol.schematic, fonts: symbol.fonts, problems: symbol.problems.map(\.message))
    let placed = try SchematicEdit.place(item, at: at(100, 100), library: "Symbols.SchLib").apply(to: partsSheet([]))
    let saved = try reopened(placed)
    func tokens(_ raw: Data) -> [Data] {
        raw.dropFirst(4).dropLast().split(separator: 0x7c, omittingEmptySubsequences: false).map(Data.init).filter {
            !$0.starts(with: Data("OWNERINDEX=".utf8)) && !$0.starts(with: Data("UNIQUEID=".utf8))
        }
    }
    let expected = symbol.schematic.drawingOrder.compactMap { symbol.schematic.copiedRecords[$0] }.map(tokens)
    let actual = saved.schematic.drawingOrder.filter { id in
        var ancestor: SchematicNodeID? = id
        while let current = ancestor {
            if saved.schematic.nodes[current]?.record == .implementationList { return true }
            ancestor = saved.schematic.nodes[current]?.parent
        }
        return false
    }.map { id in
        let source = saved.schematic.nodes.source(of: id)!
        return tokens(Data(saved.streams[Int(source.stream)].data[source.range]))
    }
    #expect(expected == actual)
    for document in [placed, saved] {
        let part = try #require(SchematicObjects(document.schematic).components.first), model = try #require(part.footprintModel)
        #expect(part.footprint == "Display" && model.pinMap["1"] == ["A", "B"])
        let properties = document.schematic.nodes[model.id]!.properties
        #expect(properties["MODELDATAFILE0"] == "Parts\\Board.PcbLib" && properties["MODELDATAFILEENTITY0"] == "Footprint")
        #expect(properties["MODELITEMGUID"] == "item" && properties["MODELREVISIONGUID"] == "revision" && properties["MODELVAULTGUID"] == "vault")
        #expect(properties["OPAQUE_LINK"] == "keep")
        #expect(document.schematic.nodes.ids.contains { id in document.schematic.nodes[id]?.properties["NAME"] == "ModelParameter" && document.schematic.nodes[id]?.content == .text("retained") })
    }
}

/// J6: a catalog's explicit-path link follows the observed placed SchDoc schema, not an own-library lookup.
@Test func corpusPlacedModelSchemaMatchesCatalogFootprintLinks() async throws {
    let url = Corpus.root.appending(path: "einsy-rambo/design/Connectors.SchDoc")
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("J6 native placed SchDoc corpus missing") }
    let native = try SchematicDocument(contentsOf: url)
    let model = try #require(native.schematic.nodes.ids.compactMap { native.schematic.nodes[$0] }.first {
        $0.record == .implementation && $0.properties["MODELTYPE"] == "PCBLIB" && $0.properties["MODELDATAFILE0"] != nil
    })
    let catalogURL = try CatalogFixture.make(); defer { try? FileManager.default.removeItem(at: catalogURL.deletingLastPathComponent()) }
    try CatalogFixture.execute(catalogURL, sql: "UPDATE Parts SET MPN='OTHER' WHERE __swiftium_id=11;")
    let catalog = try await CatalogSession.open(catalogURL)
    let row = try await catalog.inspect(.init(catalog: try #require(UUID(uuidString: CatalogFixture.catalogID)), schema: "dbo", table: "Parts", row: 7))
    let saved = try reopened(try SchematicEdit.place(fixtureSymbol(), at: .init(), library: "SQL.DbLib", database: row).apply(to: partsSheet([])))
    let part = try #require(SchematicObjects(saved.schematic).components.first), placed = try #require(part.footprintModel)
    let generated = saved.schematic.nodes[placed.id]!.properties
    #expect(generated["MODELDATAFILE0"] != nil)
    for key in ["MODELTYPE", "DATAFILECOUNT", "MODELDATAFILEKIND0", "ISCURRENT", "USECOMPONENTLIBRARY", "DATALINKSLOCKED", "DATABASEDATALINKSLOCKED"] {
        #expect(generated[key] == model.properties[key])
    }
    #expect(generated["MODELDATAFILEENTITY0"] == placed.modelName && generated["MODELDATAFILEENTITY1"] == nil)
    let nativeID = try #require(native.schematic.drawingOrder.first { native.schematic.nodes[$0] == model })
    let nativeChildren = native.schematic.drawingOrder.filter { native.schematic.nodes[$0]?.parent == nativeID }.compactMap { native.schematic.nodes[$0]?.recordKind }
    #expect(nativeChildren == [46, 48])
    for implementation in part.implementations {
        let list = try #require(saved.schematic.nodes[implementation.id]?.parent)
        #expect(saved.schematic.nodes[list]?.record == .implementationList && saved.schematic.nodes[list]?.parent == part.id)
        let children = saved.schematic.drawingOrder.filter { saved.schematic.nodes[$0]?.parent == implementation.id }.compactMap { saved.schematic.nodes[$0]?.recordKind }
        #expect(children == nativeChildren)
        let positions = [part.id, list, implementation.id].compactMap { saved.schematic.drawingOrder.firstIndex(of: $0) }
        #expect(positions == positions.sorted())
    }
}

@Test func missingPartDesignatorKeepsNativeNameThroughRawSaveAndReopen() throws {
    let source = try SchematicDocument(data: schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=AAAAAAAA"]))
    var sheet = source.schematic
    let owner = try #require(sheet.nodes.ids.first { sheet.nodes[$0]?.record == .component })
    var object = LibraryObject(.node(try #require(sheet.nodes[owner])))
    object.designator = "U7"
    var designator = try #require(object.parameters.first)
    designator.parent = owner
    sheet.drawingOrder.append(sheet.nodes.append(designator))
    let data = try source.preservingData(sheet)
    let reopened = try SchematicDocument(data: data)
    let native = try #require(reopened.schematic.nodes.ids.compactMap { reopened.schematic.nodes[$0] }.first { $0.record == .designator })
    #expect(native.properties["NAME"] == "Designator" && native.content == .text("U7"))
    #expect(reopened.streams.contains { $0.data.range(of: Data("NAME=Designator".utf8)) != nil })
}

@Test func annotationCompletesExistingPackagesAndKeepsLockedDesignators() throws {
    let pack = "|PARTCOUNT=3|LIBREFERENCE=DUAL"
    let sheet = try SchematicDocument(data: Data(annotationSheet([
        ("U?", 0, 500, pack + "|CURRENTPARTID=2"),
        ("U09", 0, 400, pack + "|CURRENTPARTID=1|DESIGNATORLOCKED=T"),
        ("U?", 0, 300, pack + "|CURRENTPARTID=2"),
        ("U?", 0, 200, pack + "|CURRENTPARTID=1"),
        ("R7", 0, 100, "|DESIGNATORLOCKED=TRUE"), ("R?", 0, 0, "")
    ]).utf8)).schematic
    #expect(try annotated([sheet]) == [["U09", "U09", "U1", "U1", "R7", "R1"]])
    #expect(try annotated([sheet], reset: true) == [["U09", "U09", "U1", "U1", "R7", "R1"]])
    var reset = sheet
    for case let .replace(id, node, _) in try SchematicEdit.resetAnnotation([sheet])[0] { try reset.nodes.update(id, to: node) }
    #expect(designators(reset) == ["U?", "U09", "U?", "U?", "R7", "R?"])
    let lockedPackage = try SchematicDocument(data: Data(annotationSheet([
        ("U9", 0, 200, pack + "|CURRENTPARTID=1|DESIGNATORLOCKED=T"),
        ("U9", 0, 100, pack + "|CURRENTPARTID=2")
    ]).utf8)).schematic
    #expect(try SchematicEdit.annotate([lockedPackage], reset: true)[0].isEmpty)
    #expect(try SchematicEdit.resetAnnotation([lockedPackage])[0].isEmpty)
}

@Test func annotationCompletesCompatiblePackagesAcrossSheetsBeforeAllocating() throws {
    let pack = "|PARTCOUNT=3|LIBREFERENCE=DUAL"
    let a = try SchematicDocument(data: Data(annotationSheet([
        ("U7", 0, 300, pack + "|CURRENTPARTID=1"),
        ("U3", 0, 200, pack + "|CURRENTPARTID=2"),
        ("U?", 0, 100, pack + "|CURRENTPARTID=2"),
        ("U?", 0, 0, "|PARTCOUNT=3|LIBREFERENCE=OTHER|CURRENTPARTID=2")
    ]).utf8)).schematic
    let b = try SchematicDocument(data: Data(annotationSheet([
        ("U?", 0, 200, pack + "|CURRENTPARTID=1"),
        ("U?", 0, 100, pack + "|CURRENTPARTID=2")
    ]).utf8)).schematic
    #expect(try annotated([a, b]) == [["U7", "U3", "U7", "U1"], ["U3", "U2"]])
    // Current-sheet scope can complete an existing numbered package on a different sheet.
    #expect(try SchematicEdit.annotate([a, b], only: [1]).map(\.count) == [0, 2])
}

@Test func annotationLockedNativeTokensAndCompletedUnitSaveAndReopen() async throws {
    let records = ["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|PARTCOUNT=3|CURRENTPARTID=1|LIBREFERENCE=DUAL|DESIGNATORLOCKED=T",
                   "|RECORD=34|OWNERINDEX=1|TEXT=U09|FONTID=1", "|RECORD=1|UNIQUEID=PART0002|PARTCOUNT=3|CURRENTPARTID=2|LIBREFERENCE=DUAL",
                   "|RECORD=34|OWNERINDEX=3|TEXT=U?|FONTID=1"]
    let folder = Corpus.package.appending(path: ".build/b3-session/" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try schematicFixture(records).write(to: folder.appending(path: "A.SchDoc"))
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "A.SchDoc"), original = try Data(contentsOf: url)
    let project = try await ProjectSession.open(document: url, store: DocumentStore())
    let session = try await project.sheetEditor(at: url.path)
    let before = await session.current
    let edits = try SchematicEdit.annotate([before.document.schematic])[0]
    #expect(edits.count == 1)
    _ = try await session.apply(edits, base: before.token)
    try await session.save()
    let reopened = try SchematicDocument(contentsOf: url)
    #expect(designators(reopened.schematic) == ["U09", "U09"] && reopened.problems.isEmpty)
    // Generated records use native keys and framing; only the unlocked record's TEXT token changes.
    let expected = schematicFixture(Array(records.dropLast()) + ["|RECORD=34|OWNERINDEX=3|FONTID=1|TEXT=U09"])
    #expect(try SchematicDocument(data: expected).streams.first { $0.path == "FileHeader" }?.data == reopened.streams.first { $0.path == "FileHeader" }?.data)
    _ = try await session.undo()
    #expect(designators(await session.current.document.schematic) == ["U09", "U?"])
    #expect(original != (try Data(contentsOf: url)))
    await project.close()
}

@Test func annotationRenumbersCompletedPackagesAsOneAndSkipsLockedScope() throws {
    let pack = "|PARTCOUNT=3|LIBREFERENCE=DUAL"
    let sheet = try SchematicDocument(data: Data(annotationSheet([
        ("U?", 0, 300, pack + "|CURRENTPARTID=2"),
        ("U9", 0, 200, pack + "|CURRENTPARTID=1")
    ]).utf8)).schematic
    #expect(try annotated([sheet], reset: true) == [["U1", "U1"]])
    let ambiguous = try SchematicDocument(data: Data(annotationSheet([
        ("U1", 0, 300, pack + "|CURRENTPARTID=1"), ("U1", 0, 200, pack + "|CURRENTPARTID=1"),
        ("U?", 0, 100, pack + "|CURRENTPARTID=2")
    ]).utf8)).schematic
    #expect(try annotated([ambiguous]) == [["U1", "U1", "U2"]])
    let a = try SchematicDocument(data: Data(annotationSheet([("U9", 0, 100, pack + "|CURRENTPARTID=1|DESIGNATORLOCKED=T")]).utf8)).schematic
    let b = try SchematicDocument(data: Data(annotationSheet([("U9", 0, 100, pack + "|CURRENTPARTID=2")]).utf8)).schematic
    #expect(try SchematicEdit.annotate([a, b], reset: true, only: [0]).allSatisfy(\.isEmpty))
    #expect(try SchematicEdit.resetAnnotation([a, b], only: [0]).allSatisfy(\.isEmpty))
}

@Test func annotationRefusesConflictingNumberedPackageMetadataBeforePublication() async throws {
    let pack = "|PARTCOUNT=3|LIBREFERENCE=DUAL"
    var text = annotationSheet([("U10", 0, 200, pack + "|CURRENTPARTID=1"),
                                ("U10", 0, 100, pack + "|CURRENTPARTID=2")])
    text += "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=FIRST\n|RECORD=41|OWNERINDEX=3|NAME=Comment|TEXT=SECOND\n"
    let sheet = try SchematicDocument(data: Data(text.utf8)).schematic
    #expect(throws: CommandError.self) { try SchematicEdit.annotate([sheet], reset: true) }
    #expect(throws: CommandError.self) { try SchematicEdit.resetAnnotation([sheet]) }
    let folder = try sheetFolder(["A.SchDoc": binarySchematic(text), "P.PrjPcb": Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n".utf8)])
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore())
    let editor = try await project.sheetEditor(at: folder.appending(path: "A.SchDoc").path)
    let before = await editor.current
    await #expect(throws: CommandError.self) { try await project.annotate(reset: true) }
    #expect(await editor.current.token == before.token)
    await project.close()
}

@Test func annotationLockDoesNotFreezeUnrelatedSinglePartDuplicate() throws {
    let sheet = try SchematicDocument(data: Data(annotationSheet([
        ("R1", 0, 200, "|DESIGNATORLOCKED=T"), ("R1", 0, 100, "")
    ]).utf8)).schematic
    #expect(try annotated([sheet], reset: true) == [["R1", "R2"]])
    var cleared = sheet
    for case let .replace(id, node, _) in try SchematicEdit.resetAnnotation([sheet])[0] { try cleared.nodes.update(id, to: node) }
    #expect(designators(cleared) == ["R1", "R?"])
}

/// Editor-ux J5: a font combination the sheet's table lacks is appended to the sheet record's table in the same transaction;
/// the SchDoc saves and reopens with the label in that font and the old fonts unchanged.
@Test func aNewFontCombinationIsAppendedToTheSheetTableAndReopens() async throws {
    let folder = try sheetFolder(["S.SchDoc": schematicFixture(["|RECORD=31|FONTIDCOUNT=1|SIZE1=3.6000|FONTNAME1=Times New Roman", "|RECORD=25|TEXT=A|LOCATION.X=10|LOCATION.Y=0|FONTID=1"])])
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "S.SchDoc"), project = try await ProjectSession.open(document: url, store: DocumentStore())
    let editor = try await project.sheetEditor(at: url.path)
    let (id, node) = await label(editor), sheet = await editor.current.document.schematic, rootID = sheet.drawingOrder[0]
    guard let root = sheet.nodes[rootID], case let .sheet(_, _, fonts) = root.content else { Issue.record("sheet record expected"); return }
    let context = LibraryPropertyContext(unit: .mil, fonts: fonts)
    var object = LibraryObject(.node(node))
    try LibraryProperties.set("Font", "Arial 12 Bold", in: &object, context)
    guard case let .node(edited) = object.primitive else { Issue.record("node expected"); return }
    _ = try await editor.apply([.replace(id, edited, fonts: context.fonts + context.added.fonts)], base: await editor.current.token)
    _ = try await editor.undo()
    #expect(await editor.current.document.schematic.hasSameContent(as: sheet))
    _ = try await editor.apply([.replace(id, edited, fonts: context.fonts + context.added.fonts)], base: await editor.current.token)
    try await editor.save()
    let reopened = try SchematicDocument(contentsOf: url).schematic
    guard case let .sheet(_, _, table)? = reopened.nodes[reopened.drawingOrder[0]]?.content else { Issue.record("sheet record expected"); return }
    #expect(reopened.nodes[reopened.drawingOrder[0]]?.properties["SIZE1"] == "3.6000")
    let text = try #require(reopened.drawingOrder.compactMap { reopened.nodes[$0] }.first { $0.record == .netLabel })
    #expect(table.count == 2 && table[0] == fonts[0] && table[text.font - 1] == .init(name: "Arial", size: 12, bold: true))
    await project.close()
}

/// A prepared drag's commit checks the groups near what it changed (`SheetDrag.local`), with the whole sheet's outcome: a split
/// refused, a part move and a merge kept, a far net left out, and a bus near the change checked on the whole sheet.
@Test func aDragCommitChecksTheGroupsNearItsChangeAsTheWholeSheet() throws {
    let sheet = try SchematicDocument(data: schematicFixture([
        "|RECORD=31", "|RECORD=1|PARTCOUNT=2|CURRENTPARTID=1", "|RECORD=34|OWNERINDEX=1|TEXT=U1",
        "|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1",
        "|RECORD=27|LOCATIONCOUNT=2|X1=10|Y1=0|X2=20|Y2=0", "|RECORD=27|LOCATIONCOUNT=2|X1=20|Y1=0|X2=30|Y2=0",
        "|RECORD=25|TEXT=N|LOCATION.X=30|LOCATION.Y=0",
        "|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=100|X2=30|Y2=100", "|RECORD=25|TEXT=OTHER|LOCATION.X=30|LOCATION.Y=100",
        "|RECORD=27|LOCATIONCOUNT=2|X1=500|Y1=500|X2=600|Y2=500", "|RECORD=25|TEXT=FAR|LOCATION.X=600|LOCATION.Y=500",
        "|RECORD=26|LOCATIONCOUNT=2|X1=0|Y1=300|X2=30|Y2=300"
    ])).schematic
    let ids = sheet.drawingOrder, drag = try SheetDrag(sheet, [ids[1]]).preparingCommit(SheetDrag.commitMap(sheet))
    func outcome(_ after: Schematic) -> (local: Bool, full: Bool) {
        ((try? drag.kept(after, from: sheet)) != nil, (try? drag.kept(after, from: sheet, indexed: false)) != nil)
    }
    let step = try drag.apply(to: sheet, by: .init(x: 0, y: 1_000_000))
    let near = try #require(drag.local(step.sheet, from: sheet))
    #expect(!near.records.contains(ids[9]) && !near.records.contains(ids[10]) && near.checked.contains(ids[6]))
    #expect(outcome(step.sheet) == (true, true))
    // The bridge removed: the pin leaves its net.
    var split = sheet; try split.nodes.remove(ids[4]); split.drawingOrder.removeAll { $0 == ids[4] }
    #expect(drag.local(split, from: sheet) != nil)
    #expect(outcome(split) == (false, false))
    // Net OTHER's wire brought to net N's label: a merge.
    func moved(_ id: SchematicNodeID, to points: [SchematicPoint]) throws -> Schematic {
        var after = sheet, node = try #require(sheet.nodes[id])
        node.content = .path(points, closed: false); node.location = points[0]; try after.nodes.update(id, to: node); return after
    }
    let merge = try moved(ids[7], to: [.init(x: 3_000_000, y: 0), .init(x: 3_000_000, y: 10_000_000)])
    #expect(drag.local(merge, from: sheet) != nil)
    #expect(outcome(merge) == (true, true))
    // Near a bus: the whole sheet is checked.
    let bus = try moved(ids[7], to: [.init(x: 0, y: 30_000_000), .init(x: 3_000_000, y: 30_000_000)])
    #expect(drag.local(bus, from: sheet) == nil)
    #expect(outcome(bus).local == outcome(bus).full)
}

/// A pin's drawn parameter moves and turns with its part in one command; the Visible toggle is the node's `hidden`
/// (`ISHIDDEN`), which the scene reads.
@Test func aPinsParameterFollowsItsPinAndVisibleDrawsIt() throws {
    let sheet = try partsSheet([(100, 100)], ["|RECORD=41|OWNERINDEX=3|NAME=P|TEXT=PINPARAM|ISHIDDEN=T|LOCATION.X=120|LOCATION.Y=110"])
    let (pin, param) = (records(sheet, .component)[0].0, records(sheet, .parameter)[0])
    func drawn(_ s: SchematicDocument) -> Bool {
        SchematicSceneBuilder.build(s.schematic).objects.contains { if case let .text(t) = $0.geometry { t.text == "PINPARAM" } else { false } }
    }
    #expect(!drawn(sheet))
    var shown = param.1; shown.hidden = false
    let visible = try SchematicEdit.replace(param.0, shown).apply(to: sheet)
    #expect(drawn(visible))
    let moved = try SchematicEdit.move([pin], dx: 5 * 100_000, dy: 7 * 100_000).apply(to: visible)
    #expect(moved.schematic.nodes[param.0]!.location == .init(x: param.1.location.x + 5 * 100_000, y: param.1.location.y + 7 * 100_000))
    let turned = try SchematicEdit.rotate([pin], quarterTurns: 1, pivot: at(0, 0)).apply(to: visible)
    #expect(turned.schematic.nodes[param.0]!.location != param.1.location)
}
