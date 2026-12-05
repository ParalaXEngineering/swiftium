import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// eco-place E3 P2 (eco-sync-plan "P2"): a PcbLib footprint placed on bunny-brain as a new component, saved behind
/// `savesEcoPlacements` and reopened equal.
@Suite struct PcbFootprintPlaceTests {
    static let board = "bunny-brain/design/bunny_brain_D.PCBdoc", library = "bunny-brain/design/bunny_brain_D.PcbLib"

    static func url(_ path: String) throws -> URL {
        let url = Corpus.root.appending(path: path)
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("\(path) unavailable (SWIFTIUM_CORPUS)") }
        return url
    }
    /// The board read with the gate on (`savesEcoPlacementsAtOpen` keeps it for every version) or off.
    static func open(gate: Bool) async throws -> PcbDocument {
        let data = try Data(contentsOf: try url(board))
        return try await PcbDocument.$savesEcoPlacements.withValue(gate) { try await PcbDocument(data: data) }
    }
    static func footprint(_ name: String) async throws -> PcbLibraryFootprint {
        try await PcbLibrary(contentsOf: try url(library)).footprint(named: name)
    }
    /// eco-place E3 P4: the footprint's 3D bodies with their library models.
    static func bodies(_ f: PcbLibraryFootprint) throws -> [PlacedBody] { try PcbLibrary(contentsOf: try url(library)).placementBodies(f) }
    /// `footprint` placed as `designator` (at its EC2 slot without `at`) with its bodies (`bodies`, else the library's), committed
    /// (`PcbEdit.delta`: refusal, `applied`, the commit check).
    static func place(_ f: PcbLibraryFootprint, _ designator: String, at: SchematicPoint? = nil, rotation: Double = 0, bottom: Bool = false,
                      bodies: [PlacedBody]? = nil, in document: PcbDocument) throws -> (PcbDocument, BoardDelta.AddedComponent) {
        let origin = at ?? PcbFootprintPlacement.slots([(designator, f.board)], in: document)[0]
        let placed = try PcbFootprintPlacement.added(f.board, name: f.name, designator: designator, comment: f.name, at: origin, rotation: rotation, bottom: bottom,
                                                     bodies: try bodies ?? Self.bodies(f), in: document)
        var delta = BoardDelta()
        delta.addedComponents = [placed]
        return (try PcbEdit.delta(delta).apply(to: document), placed)
    }
    /// The record count of stream `path`.
    static func records(_ document: PcbDocument, _ path: String) -> Int { document.source.stream(path)?.records.count ?? 0 }
    /// A body's properties (record bytes with type and length).
    static func properties(_ record: Data) -> [String: String] {
        let length = record.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: 23, as: UInt32.self).littleEndian) }
        let text = String(decoding: record[27..<27 + length].filter { $0 != 0 }, as: UTF8.self)
        return Dictionary(text.split(separator: "|").compactMap { token in token.firstIndex(of: "=").map { (String(token[..<$0]), String(token[token.index(after: $0)...])) } },
                          uniquingKeysWith: { first, _ in first })
    }
    /// The live rows of one kind, in slot order.
    static func rows(_ kind: PrimitiveKind, _ board: Board) -> [LibraryPrimitive] {
        (0..<board.primitiveTables[Int(kind.rawValue)].table.slotCount).compactMap { BoardDelta.row(PrimitiveRef(kind, UInt32($0)), in: board) }
    }
    static func counts(_ board: Board) -> [Int] { [board.pads.count, board.tracks.count, board.texts.count, board.bodies.count, board.components.count] }
    /// B1440, B1446: `classes`' component classes with an added component `row`
    /// (the board's last) appended to its side's class and to `board` ("Inside" or "Outside": U99 and Y99 lie
    /// apart from the outline, Outside; L3 straddles its right edge, Inside); the other classes as they are.
    static func joined(_ classes: PcbClasses, _ row: Component, _ board: String) -> [PcbClasses.Class] {
        let side = row.layer == PcbLayer(0x0100_0001) ? "Top Side Components" : "Bottom Side Components"
        return classes.componentClasses.map { c in
            var c = c
            if [side, "\(board) Board Components"].contains(c.name) { c.members.append(row.designator) }
            return c
        }
    }

    /// P4: a body model the board lacks is copied once (Models/Data block, payload, Header), however many placements name it, and
    /// the 3D input reads it before the save. Bunny-brain stores every library model, so the body names a fresh model ID here.
    @Test func newModelIsCopiedOnce() async throws {
        let source = try await Self.open(gate: true)
        let f = try await Self.footprint("VFBGA184")
        var bodies = try Self.bodies(f)
        let old = try #require(bodies.first?.model?.id), fresh = "{00000000-0000-4000-8000-0000000000E3}"
        #expect(old.utf8.count == fresh.utf8.count)
        func renamed(_ d: Data) -> Data { var d = d; let r = d.range(of: Data(old.utf8))!; d.replaceSubrange(r, with: Data(fresh.utf8)); return d }
        bodies[0].record = renamed(bodies[0].record); bodies[0].model!.block = renamed(bodies[0].model!.block); bodies[0].model!.id = fresh
        let (one, _) = try Self.place(f, "U98", bodies: bodies, in: source)
        let (next, _) = try Self.place(f, "U99", at: SchematicPoint(x: 10_000_000, y: 10_000_000), bodies: bodies, in: one)
        #expect(try next.input3D.stepPayload.get()(fresh).starts(with: Data("ISO-10303-21;".utf8)))
        let saved = try await PcbConstraintArchive(document: next.board.document).savedData(next)
        let doc = try await PcbDocument(data: saved)
        let before = try EmbeddedPCBModels(container: source.source.container), after = try EmbeddedPCBModels(container: doc.source.container)
        #expect(after.models.count == before.models.count + 1 && after.models.filter { $0.id == fresh }.count == 1)
        #expect(try after.stepPayload(modelID: fresh) == before.stepPayload(modelID: old))
        #expect(Self.records(doc, "ComponentBodies6/Data") == Self.records(source, "ComponentBodies6/Data") + 2)
    }

    /// A discarded version (a capability check, a refused apply, place then undo) burns the next component slot: the placed
    /// component's record lands at ordinal n while it and its rows name slot n + 1; the save writes them at the ordinal.
    @Test func burnedSlotSavesTheRowsAtTheComponentOrdinal() async throws {
        let source = try await Self.open(gate: true), old = source.board
        let f = try await Self.footprint("VFBGA184")
        _ = try Self.place(f, "U98", in: source)
        let (next, _) = try Self.place(f, "U99", in: source)
        let b = next.board, n = UInt32(old.components.slotCount)
        let id = try #require(b.components.ids.first { b.components[$0]!.designator == "U99" })
        #expect(id.slot == n + 1)
        let reopened = try await PcbDocument(data: try await PcbConstraintArchive(document: b.document).savedData(next)).board
        let saved = ComponentID(reopened.document, n)!
        #expect(reopened.components[saved]?.designator == "U99")
        #expect(reopened.pads.ids.filter { reopened.pads[$0]!.header.component == saved }.count == 184)
        #expect(reopened.designatorTexts()[saved.slot] == "U99")
    }

    /// DF-1254: every gate is on by default, so a board opened plainly has its recovery snapshot (the save's bytes, which reopen
    /// with the placed component); only a test that opens it with a gate off reaches the clean capture.
    @Test func defaultGatesGiveAPlacedComponentItsRecoverySnapshot() async throws {
        let source = try await PcbDocument(data: try Data(contentsOf: try Self.url(Self.board)))
        let (next, _) = try Self.place(try await Self.footprint("VFBGA184"), "U99", in: source)
        let archive = PcbConstraintArchive(document: next.board.document)
        #expect(!archive.recoveryUnavailable(next))
        let reopened = try await PcbDocument(data: try await archive.savedData(next)).board
        #expect(reopened.components.ids.contains { reopened.components[$0]!.designator == "U99" })
    }

    @Test func gateOffRefusesTheSaveWithTheEcoPlacementSentence() async throws {
        let source = try await Self.open(gate: false)
        let (next, _) = try Self.place(try await Self.footprint("VFBGA184"), "U99", in: source)
        #expect(next.ecoPlacementBlocker == PcbDocument.ecoPlacementRefusal)
        #expect(PcbConstraintArchive(document: next.board.document).recoveryUnavailable(next))
        await #expect(throws: PcbWriteError.unsupported(PcbDocument.ecoPlacementRefusal)) {
            _ = try await PcbConstraintArchive(document: next.board.document).savedData(next)
        }
    }

    /// One undo, then the save writes the opened bytes (the session's own open reads the gate off: the undone version has nothing to block).
    @Test func undoThenSaveGivesTheOriginalBytes() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "eco-place-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Board.PcbDoc"), original = try Data(contentsOf: try Self.url(Self.board))
        try original.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let current = await editor.current
        let f = try await Self.footprint("VFBGA184")
        let origin = PcbFootprintPlacement.slots([("U99", f.board)], in: current.document)[0]
        var delta = BoardDelta()
        delta.addedComponents = [try PcbFootprintPlacement.added(f.board, name: f.name, designator: "U99", comment: f.name, at: origin, bodies: try Self.bodies(f), in: current.document)]
        _ = try await editor.apply([PcbEdit.delta(delta)], base: current.token, label: "Place")
        #expect(await editor.board().components.count == current.document.board.components.count + 1)
        _ = try await editor.undo()
        let out = folder.appending(path: "Saved.PcbDoc")
        try await editor.save(to: out)
        #expect(try Data(contentsOf: out) == original)
        await project.close()
    }

    /// eco-place-50 (eco-sync-plan Performance): 50 `C0402_HD` from one loaded footprint, EC2 slots, `applied` and one commit check.
    @Test func placesFiftyInOneCommit() async throws {
        let source = try await Self.open(gate: true)
        let library = try PcbLibrary(contentsOf: try Self.url(Self.library)), f = try await library.footprint(named: "C0402_HD")
        #expect(f.board.bodies.count > 0)
        #if DEBUG
        WorkCount.track(source.board.document)
        #endif
        let clock = ContinuousClock(), start = clock.now
        let designators = (1...50).map { "C\(900 + $0)" }
        let slots = PcbFootprintPlacement.slots(designators.map { ($0, f.board) }, in: source)
        var delta = BoardDelta()
        let rows = PcbFootprintPlacement.rows(f.board), bodies = try library.placementBodies(f)
        for (d, slot) in zip(designators, slots) {
            delta.addedComponents.append(try PcbFootprintPlacement.added(f.board, name: f.name, designator: d, comment: "100nF", at: slot, rows: rows, bodies: bodies, in: source))
        }
        let next = try PcbEdit.delta(delta).apply(to: source)
        let elapsed = start.duration(to: clock.now)
        #expect(next.board.components.count == source.board.components.count + 50)
        #expect(Set(slots.map { "\($0.x),\($0.y)" }).count == 50)
        #if DEBUG
        PerfBaseline.check("eco-place-50", .background, elapsed, PerfBaseline.work(source.board.document, prefix: "commit."))
        // Target 300 ms is a perf-report flag, not an in-test limit (timing never blocks; work counts gate).
        #endif
    }
}
