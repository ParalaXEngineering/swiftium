import AltiumContainer
import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// Pcb-properties P1 and P3: field specs, `PcbPrimitiveEdit` through the preserving writer, its refusals and the editing session.
@Suite struct PcbPropertiesTests {
    private let posix = Locale(identifier: "en_US_POSIX")
    private func folder() -> URL { Corpus.package.appending(path: ".build/pcb-properties-tests/" + UUID().uuidString) }
    private func open(_ data: Data = PcbPrimitiveFixture.data) async throws -> PcbDocument { try await PcbDocument(data: data) }
    private func ref(_ text: String, _ board: Board) throws -> ObjectRef { try #require(ObjectRef(text, document: board.document)) }
    private func fields(_ text: String, _ document: PcbDocument) throws -> [String: LibraryProperty] {
        guard case let .primitive(_, ref) = try ref(text, document.board), let fields = PcbProperties.fields(ref, in: document, unit: .mil, locale: posix) else {
            throw CommandError.invalidArgument(text)
        }
        return Dictionary(fields.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
    }
    private func edit(_ text: String, _ values: [String: String], _ document: PcbDocument) throws -> PcbDocument {
        try PcbPrimitiveEdit(try ref(text, document.board), values, unit: .mil, locale: posix).apply(to: document)
    }
    private func component(_ text: String, _ document: PcbDocument) throws -> [String: LibraryProperty] {
        let fields = try #require(PcbProperties.fields(try ref(text, document.board), in: document, unit: .mil, locale: posix))
        return Dictionary(fields.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
    }
    /// The saved bytes reopened, after the writer's stream check.
    private func reopen(_ edited: PcbDocument) async throws -> Board {
        let bytes = try edited.preservingData()
        try edited.verifyPreservedStreams(bytes)
        return try await PcbDocument(data: bytes, document: edited.board.document).board
    }
    /// The edit's refusal (its writer check included), as the session would refuse it.
    private func refusal(_ text: String, _ values: [String: String], _ document: PcbDocument) -> String {
        do { _ = try edit(text, values, document); return "applied" } catch { return String(describing: error) }
    }

    /// Edits `text`, saves through the preserving writer and checks that only the edited record's bytes changed; returns the
    /// edited and the reopened board.
    private func roundTrip(_ text: String, _ values: [String: String], stream path: String, also: Set<String> = []) async throws -> (Board, Board) {
        let document = try await open()
        #expect(try document.preservingData() == document.source.container.data)
        let edited = try edit(text, values, document)
        let bytes = try edited.preservingData()
        try edited.verifyPreservedStreams(bytes)
        let saved = try CompoundFile(data: bytes), source = document.source.container
        for stream in source.streams where stream.path != path && !also.contains(stream.path) {
            #expect(try saved.stream(stream.path).map { try saved.bytes(of: $0) } == source.bytes(of: stream), "\(stream.path)")
        }
        let before = source.bytes(of: try #require(source.stream(path))), after = try saved.bytes(of: try #require(saved.stream(path)))
        #expect(before.count == after.count && before != after)
        guard case let .primitive(_, primitive) = try ref(text, document.board) else { throw CommandError.invalidArgument(text) }
        let d = document.board.document, b = document.board
        let origin: SourceRecord? = switch primitive.kind {
        case .tracks: b.tracks.source(of: TrackID(d, primitive.slot)!)
        case .arcs: b.arcs.source(of: ArcID(d, primitive.slot)!)
        case .vias: b.vias.source(of: ViaID(d, primitive.slot)!)
        case .pads: b.pads.source(of: PadID(d, primitive.slot)!)
        case .texts: b.texts.source(of: TextID(d, primitive.slot)!)
        default: b.fills.source(of: FillID(d, primitive.slot)!)
        }
        let record = try #require(origin).range
        #expect(zip(before, after).enumerated().allSatisfy { $0.element.0 == $0.element.1 || record.contains($0.offset) })
        let reopened = try await PcbDocument(data: saved.data, document: document.board.document).board
        #expect(PcbDocument.samePrimitives(reopened, edited.board))
        return (edited.board, reopened)
    }

    @Test func fieldsListValuesEditabilityAndReasons() async throws {
        let board = try await open()
        let track = try fields("Track(0)", board)
        #expect(track["Net"]?.value == "GND" && track["Net"]?.editable == true && track["Width"]?.value == "10 mil")
        #expect(track["Length"]?.editable == false && track["Length"]?.reason == nil && track["Length"]?.value == "100 mil")
        #expect(try fields("Track(1)", board).values.allSatisfy { !$0.editable } && (try fields("Track(1)", board))["Net"]?.reason?.contains("polygon") == true)
        #expect(try fields("Track(2)", board)["Start X"]?.reason?.contains("component U1") == true)
        let locked = try fields("Track(3)", board)
        #expect(locked["Width"]?.reason?.contains("Locked") == true && locked["Locked"]?.editable == true)
        #expect(try fields("Track(4)", board)["Width"]?.reason?.contains("mask") == true)
        let arc = try fields("Arc(0)", board)
        #expect(arc["Net"]?.value == "VCC" && arc["Length"]?.value == "78.54 mil" && arc["Radius"]?.editable == true)
        let via = try fields("Via(0)", board)
        #expect(via["Diameter"]?.editable == true && via["Start layer"]?.value == "Top Layer" && via["Tented top"]?.editable == true)
        #expect(via["Keepout"]?.editable == false)
        #expect(try fields("Via(1)", board)["Diameter"]?.reason?.contains("Per-layer") == true)
        let fill = try fields("Fill(0)", board)
        #expect(fill["Center X"]?.value == "430 mil" && fill["Width"]?.value == "60 mil" && fill["Area"]?.value == "1800 mil²" && fill["X1"] == nil)
    }

    @Test func trackFieldsRoundTrip() async throws {
        let (edited, reopened) = try await roundTrip("Track(0)", ["Net": "VCC", "Layer": "Bottom Layer", "Start X": "1mil", "End Y": "2mm", "Width": "12", "Keepout": "Yes"], stream: "Tracks6/Data")
        let track = try #require(reopened.tracks[TrackID(reopened.document, 0)!])
        #expect(track.header.net?.slot == 1 && track.header.layer == PcbLayer(0x0100_FFFF) && track.header.flags & 0x0200 != 0)
        #expect(track.startX == 10_000 && track.endY == 787_402 && track.width == 120_000 && track == edited.tracks[TrackID(edited.document, 0)!])
    }

    @Test func arcFieldsRoundTrip() async throws {
        let (_, reopened) = try await roundTrip("Arc(0)", ["Net": "No net", "Layer": "Mid-Layer 1", "Center X": "210", "Radius": "60mil", "Start angle": "45",
                                                          "End angle": "180°", "Width": "9mil", "Locked": "Yes"], stream: "Arcs6/Data")
        let arc = try #require(reopened.arcs[ArcID(reopened.document, 0)!])
        #expect(arc.header.net == nil && arc.header.layer == PcbLayer(0x0100_0002) && arc.header.flags & 0x04 == 0)
        #expect(arc.centerX == 2_100_000 && arc.radius == 600_000 && arc.startAngle == 45 && arc.endAngle == 180 && arc.width == 90_000)
    }

    @Test func viaFieldsRoundTrip() async throws {
        let (_, reopened) = try await roundTrip("Via(0)", ["Net": "VCC", "X": "310mil", "Y": "-5mil", "Diameter": "60mil", "Hole size": "30mil", "End layer": "Mid-Layer 1"], stream: "Vias6/Data")
        let via = try #require(reopened.vias[ViaID(reopened.document, 0)!])
        #expect(via.header.net?.slot == 1 && via.x == 3_100_000 && via.y == -50_000 && via.diameter == 600_000 && via.holeSize == 300_000)
        #expect(via.startLayer == PcbLayer(0x0100_0001) && via.endLayer == PcbLayer(0x0100_0002))
    }

    /// Centre and size convert exactly in ticks: the size typed, the centre kept or set (half a tick off only for odd parity).
    @Test func fillCentreSizeRotationRoundTrip() async throws {
        let (_, reopened) = try await roundTrip("Fill(0)", ["Center X": "500mil", "Width": "80mil", "Height": "31mil", "Rotation": "30", "Layer": "Bottom Layer", "Net": "GND"], stream: "Fills6/Data")
        let fill = try #require(reopened.fills[FillID(reopened.document, 0)!])
        #expect(fill.x1 == 4_600_000 && fill.x2 == 5_400_000 && fill.y1 == -5_000 && fill.y2 == 305_000)
        #expect(fill.rotation == 30 && fill.header.layer == PcbLayer(0x0100_FFFF) && fill.header.net?.slot == 0)
    }

    @Test func refusalsNameTheirReason() async throws {
        let document = try await open()
        #expect(refusal("Track(3)", ["Width": "5mil"], document).contains("Locked: unlock it first"))
        #expect(refusal("Track(3)", ["Locked": "No", "Width": "5mil"], document) == "applied")
        #expect(refusal("Track(1)", ["Net": "VCC"], document).contains("polygon"))
        #expect(refusal("Track(2)", ["Start X": "1mil"], document).contains("component U1"))
        #expect(refusal("Track(4)", ["Width": "1mil"], document).contains("mask"))
        #expect(refusal("Via(0)", ["Start layer": "Mid-Layer 1", "End layer": "Bottom Layer"], document).contains("not a drill pair"))
        #expect(refusal("Via(0)", ["Start layer": "Bottom Layer"], document).contains("above the end layer"))
        #expect(refusal("Via(0)", ["Hole size": "60mil"], document).contains("must not exceed"))
        #expect(refusal("Via(1)", ["Diameter": "40mil"], document).contains("Per-layer"))
        #expect(refusal("Track(0)", ["Length": "1mil"], document).contains("read-only"))
        #expect(refusal("Track(0)", ["Colour": "red"], document).contains("not a property"))
        #expect(refusal("Track(0)", ["Width": "0"], document).contains("greater than zero"))
        #expect(refusal("Track(0)", ["Net": "NOPE"], document).contains("no net named"))
        // The writer's preflight: a coordinate outside the record's 32-bit range.
        #expect(refusal("Track(0)", ["Start X": "300000mil"], document).contains("cannot save"))
        #expect(refusal("Pad(0)", ["Width": "1mil"], document).contains("not a property"))
        #expect(refusal("Polygon(0)", ["Net": "VCC"], document).contains("read-only"))
        #expect(try edit("Track(0)", ["Width": "10mil"], document).sameEdits(as: document))
        // Ownership the loader cleared (a dangling polygon index), union members and an undecoded union table.
        #expect(refusal("Track(5)", ["Width": "5mil"], document).contains("names no record"))
        #expect(refusal("Track(6)", ["Width": "5mil"], document).contains("union"))
        #expect(refusal("Track(7)", ["Net": "No net"], document).contains("names no record"))
        // A via's union index is a uint16 @70 (LimeSDR: 72 vias in union 256, byte 70 = 0, byte 71 = 1).
        #expect(try fields("Via(1)", document)["Hole size"]?.reason?.contains("union") != true)
        let viaUnion = try await open(PcbPrimitiveFixture.board(viaUnion: 256))
        #expect(try fields("Via(1)", viaUnion)["Hole size"]?.reason?.contains("Part of a union") == true)
        // Keep-out needs stored restrictions (Track(0) saves all five, Arc(0) none); a zero-size fill is refused.
        #expect(refusal("Arc(0)", ["Keepout": "Yes"], document).contains("Keepout restrictions are not editable yet"))
        #expect(refusal("Fill(0)", ["Width": "0"], document).contains("positive length"))
        // Unions map to members by index: non-members stay editable; unions the index cannot map refuse every primitive.
        func props(_ text: String) -> [UInt8] { let bytes = Array(text.utf8) + [0]; return (0..<4).map { UInt8(truncatingIfNeeded: bytes.count >> (8 * $0)) } + bytes }
        let tuned = try await open(PcbPrimitiveFixture.board(streams: [("SmartUnions/Data", props("|UNIONINDEX=3|UNIONTYPE=4|LAYER=TOP"))]))
        #expect(refusal("Track(0)", ["Width": "5mil"], tuned) == "applied")
        #expect(refusal("Track(6)", ["Width": "5mil"], tuned).contains("union"))
        #expect(refusal("Fill(0)", ["Rotation": "10"], tuned).contains("union membership of fills is not recorded"))
        #expect(refusal("Fill(0)", ["Rotation": "10"], document) == "applied")
        let unindexed = try await open(PcbPrimitiveFixture.board(streams: [("SmartUnions/Data", props("|UNIONTYPE=4|LAYER=TOP"))]))
        #expect(refusal("Track(0)", ["Width": "5mil"], unindexed).contains("without a readable index"))
        let shared = try await open(PcbPrimitiveFixture.board(streams: [("SharedUnion/Data", props("|PRIMITIVESCOUNT=1|REF0INDEX=0|REF0OBJID=4"))]))
        #expect(refusal("Track(0)", ["Width": "5mil"], shared).contains("SharedUnion"))
        let named = try await open(PcbPrimitiveFixture.board(streams: [("UnionNames/Data", [1, 0, 0, 0])]))
        #expect(refusal("Fill(0)", ["Rotation": "10"], named).contains("union membership of fills is not recorded"))
        #expect(refusal("Track(0)", ["Width": "5mil"], named) == "applied")
        for stub in [[0], [0, 0], [0, 0, 0], [1], [0, 1, 0]] as [[UInt8]] {
            let truncated = try await open(PcbPrimitiveFixture.board(streams: [("UnionNames/Data", stub)]))
            #expect(refusal("Fill(0)", ["Rotation": "10"], truncated).contains("union membership of fills is not recorded"))
        }
        let noNames = try await open(PcbPrimitiveFixture.board(streams: [("UnionNames/Data", [0, 0, 0, 0])]))
        #expect(refusal("Fill(0)", ["Rotation": "10"], noNames) == "applied")
        let emptyShared = try await open(PcbPrimitiveFixture.board(streams: [("SharedUnion/Header", [0, 0, 0, 0]), ("SharedUnion/Data", [])]))
        #expect(refusal("Track(0)", ["Width": "5mil"], emptyShared) == "applied")
    }

    @Test func viaSpanNeedsReadableDrillPairs() async throws {
        let unreadable = try await open(PcbPrimitiveFixture.board(pairs: "|LAYERPAIR0LOW=BOGUS|LAYERPAIR0HIGH=BOTTOM"))
        #expect(refusal("Via(0)", ["End layer": "Mid-Layer 1"], unreadable).contains("cannot read"))
        let skipped = try await open(PcbPrimitiveFixture.board(pairs: "|LAYERPAIR0LOW=TOP|LAYERPAIR1LOW=TOP|LAYERPAIR1HIGH=BOTTOM"))
        #expect(refusal("Via(0)", ["End layer": "Bottom Layer"], skipped).contains("cannot read"))
        let none = try await open(PcbPrimitiveFixture.board(pairs: ""))
        #expect(refusal("Via(0)", ["End layer": "Mid-Layer 1"], none).contains("not a drill pair"))
        #expect(refusal("Via(0)", ["Start layer": "Top Layer", "End layer": "Bottom Layer", "X": "1mil"], none) == "applied")
    }

    /// Doubled intermediates may exceed the 32-bit range when the corners do not.
    @Test func fillSizeNearTheCoordinateLimit() async throws {
        let moved = try edit("Fill(0)", ["Center X": "210000mil"], try await open())
        let resized = try edit("Fill(0)", ["Width": "80mil"], moved)
        let fill = try #require(resized.board.fills[FillID(resized.board.document, 0)!])
        #expect(fill.x1 == 2_099_600_000 && fill.x2 == 2_100_400_000)
        #expect(refusal("Fill(0)", ["Width": "220000mil"], moved).contains("coordinate range"))
    }

    /// Repeated net names and a net named "No net" get unambiguous labels; a bare repeated name is refused.
    @Test func netChoicesAreUnambiguous() async throws {
        let document = try await open(PcbPrimitiveFixture.board(nets: ["GND", "GND", "No net"]))
        let net = try #require(try fields("Track(0)", document)["Net"])
        #expect(net.value == "GND (net 0)" && net.kind == .choice(["No net", "GND (net 0)", "GND (net 1)", "No net (net 2)"]))
        #expect(refusal("Track(0)", ["Net": "GND"], document).contains("names several nets"))
        let named = try edit("Track(0)", ["Net": "No net (net 2)"], document)
        #expect(named.board.tracks[TrackID(named.board.document, 0)!]?.header.net?.slot == 2)
        let cleared = try edit("Track(0)", ["Net": "No net"], named)
        #expect(cleared.board.tracks[TrackID(cleared.board.document, 0)!]?.header.net == nil)
        // A generated label never takes a real net's name.
        let colliding = try await open(PcbPrimitiveFixture.board(nets: ["GND", "GND", "GND (net 0)"]))
        #expect(try fields("Track(0)", colliding)["Net"]?.kind == .choice(["No net", "GND (net 0) (net 0)", "GND (net 1)", "GND (net 0)"]))
        let real = try edit("Track(0)", ["Net": "GND (net 0)"], colliding)
        #expect(real.board.tracks[TrackID(real.board.document, 0)!]?.header.net?.slot == 2)
    }

    /// Tracks, arcs and fills offer and accept stack signal layers, enabled mechanical and fixed non-copper layers only.
    @Test func layerChoicesAreValidTargets() async throws {
        let document = try await open()
        guard case let .choice(names)? = try fields("Track(0)", document)["Layer"]?.kind else { Issue.record("no layer choice"); return }
        #expect(names.contains("Bottom Layer") && names.contains("Mid-Layer 1") && names.contains("Top Overlay") && !names.contains("Multi-Layer"))
        #expect(refusal("Track(0)", ["Layer": "Multi-Layer"], document).contains("choose one of"))
        #expect(refusal("Fill(0)", ["Layer": "Multi-Layer"], document).contains("choose one of"))
    }

    /// The save check accepts only bytes inside edited records.
    @Test func streamVerificationRejectsBytesOutsideEditedRecords() async throws {
        let document = try await open(), edited = try edit("Track(0)", ["Width": "20mil"], document)
        let bytes = try edited.preservingData()
        try edited.verifyPreservedStreams(bytes)
        let saved = try CompoundFile(data: bytes)
        var tracks = try saved.bytes(of: try #require(saved.stream("Tracks6/Data")))
        tracks[tracks.startIndex + tracks.count - 3] ^= 0xFF  // In Track(7), not edited.
        #expect(throws: PcbWriteError.self) { try edited.verifyPreservedStreams(try saved.rebuilt(changing: ["Tracks6/Data": tracks])) }
        var arcs = try saved.bytes(of: try #require(saved.stream("Arcs6/Data")))
        arcs[arcs.startIndex + 20] ^= 0xFF
        #expect(throws: PcbWriteError.self) { try edited.verifyPreservedStreams(try saved.rebuilt(changing: ["Arcs6/Data": arcs])) }
    }

    /// A component-owned pad: net, position, rotation, sizes, hole, plating and offsets of its own stack (inner sizes follow the
    /// middle size); a free SMD pad: net, size and lock.
    @Test func padFieldsRoundTrip() async throws {
        let (_, reopened) = try await roundTrip("Pad(0)", ["Net": "VCC", "X": "110", "Y": "390mil", "Rotation": "45", "Shape": "Round", "Size X": "70mil", "Size Y": "65mil",
                                                          "Hole size": "35mil", "Plated": "No", "Offset X": "2mil", "Offset Y": "-1mil"], stream: "Pads6/Data")
        let pad = try #require(reopened.pads[PadID(reopened.document, 0)!]), stack = try #require(pad.stack.map { reopened.padStacks[Int($0)] })
        #expect(pad.header.net?.slot == 1 && pad.header.component?.slot == 0 && pad.x == 1_100_000 && pad.y == 3_900_000 && pad.rotation == 45 && !pad.plated)
        #expect([pad.top, pad.middle, pad.bottom].allSatisfy { $0 == PadShape(shape: 1, sizeX: 700_000, sizeY: 650_000) } && pad.holeSize == 350_000)
        #expect(stack.innerSizeX.allSatisfy { $0 == 700_000 } && stack.innerShape.allSatisfy { $0 == 1 } && stack.offsetX.allSatisfy { $0 == 20_000 } && stack.offsetY.allSatisfy { $0 == -10_000 })
        let (_, smd) = try await roundTrip("Pad(1)", ["Net": "GND", "Size X": "50", "Locked": "Yes"], stream: "Pads6/Data")
        let free = try #require(smd.pads[PadID(smd.document, 1)!])
        #expect(free.header.net?.slot == 0 && free.top.sizeX == 500_000 && free.top.sizeY == 400_000 && free.header.flags & 0x04 == 0)
    }

    /// A rounded rectangle needs the pad's stack; its corner radius is then listed and saved on every rounded slot.
    @Test func padCornerRadiusOnItsOwnStack() async throws {
        let document = try await open()
        #expect(try fields("Pad(0)", document)["Corner radius"] == nil && fields("Pad(1)", document)["Shape"]?.kind == .choice(["Round", "Rectangular", "Octagonal"]))
        let rounded = try edit("Pad(0)", ["Shape": "Rounded Rectangle"], document)
        #expect(try fields("Pad(0)", rounded)["Corner radius"]?.value == "50%")
        let edited = try edit("Pad(0)", ["Corner radius": "30%"], rounded)
        let reopened = try await reopen(edited)
        let stack = try #require(reopened.pads[PadID(reopened.document, 0)!]?.stack.map { reopened.padStacks[Int($0)] })
        #expect(stack.roundedRectangle && stack.alternativeShape.allSatisfy { $0 == 9 } && stack.cornerRadius.allSatisfy { $0 == 30 })
        #expect(PcbDocument.samePrimitives(reopened, edited.board))
    }

    /// Pad hole shape, slot and stack mode (pcb-editing `#pad-hole-stack`): an own stack's slot (and its hole-size check),
    /// Simple <-> Top-Middle-Bottom on a pad without a block, and their refusals.
    @Test func padHoleShapeSlotAndStackMode() async throws {
        let document = try await open(PcbPrimitiveFixture.board(plainHole: true)), d = document.board.document
        func stack(_ board: Board, _ slot: UInt32) -> PadStack? { board.pads[PadID(board.document, slot)!]?.stack.map { board.padStacks[Int($0)] } }
        let slot = try edit("Pad(0)", ["Hole shape": "Slot", "Slot length": "50mil", "Slot rotation": "90"], document)
        let slotted = try await reopen(slot)
        let slotStack = try #require(stack(slotted, 0))
        #expect(slotStack.holeShape == 2 && slotStack.slotLength == 500_000 && slotStack.slotRotation == 90 && PcbDocument.samePrimitives(slotted, slot.board))
        #expect(refusal("Pad(0)", ["Hole shape": "Slot"], document).contains("at least the hole size"))
        #expect(refusal("Pad(0)", ["Hole size": "60mil"], slot).contains("at least the hole size"))
        #expect(refusal("Pad(0)", ["Hole size": "40mil"], slot) == "applied")
        // A pad without a block lists a read-only Round hole with its reason and no block is generated.
        let plain = try fields("Pad(1)", document)
        #expect(plain["Hole shape"]?.editable == false && plain["Hole shape"]?.value == "Round" && plain["Hole shape"]?.reason?.contains("does not generate") == true)
        #expect(refusal("Pad(1)", ["Hole shape": "Square"], document).contains("read-only"))
        #expect(plain["Stack mode"]?.editable == true)
        // Simple -> Top-Middle-Bottom keeps the stored parts; back to Simple the top part wins.
        let tmb = try edit("Pad(1)", ["Stack mode": "Top-Middle-Bottom"], document)
        let three = try #require(tmb.board.pads[PadID(d, 1)!])
        #expect(three.stackMode == 1 && three.middle == three.top && three.bottom == three.top && tmb.board.padStacks == document.board.padStacks)
        let simple = try edit("Pad(1)", ["Stack mode": "Simple"], try edit("Pad(1)", ["Top size X": "45mil", "Bottom size Y": "30mil"], tmb))
        let one = try #require(simple.board.pads[PadID(d, 1)!])
        #expect(one.stackMode == 0 && one.top.sizeX == 450_000 && one.top.sizeY == 400_000 && one.middle == one.top && one.bottom == one.top)
        for edited in [tmb, simple] { let r = try await reopen(edited); #expect(PcbDocument.samePrimitives(r, edited.board)) }
        // Refusals: a shared stack, a pad with a block (stack mode), a full stack.
        #expect(refusal("Pad(3)", ["Hole shape": "Square"], document).contains("shared with other pads"))
        #expect(try fields("Pad(0)", document)["Stack mode"]?.reason?.contains("per-layer block") == true)
        #expect(refusal("Pad(0)", ["Stack mode": "Top-Middle-Bottom"], document).contains("read-only"))
        var full = document, row = try #require(full.board.pads[PadID(d, 0)!]); row.stackMode = 2
        try full.board.pads.update(PadID(d, 0)!, to: row)
        #expect(try fields("Pad(0)", full)["Stack mode"]?.reason?.contains("full stack") == true)
    }

    /// The same through an editing session: saved, reopened, undone to the opened bytes.
    @Test func padHoleShapeSavesAndUndoesToClean() async throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Hole.PcbDoc"), original = PcbPrimitiveFixture.board(clean: true, plainHole: true)
        try original.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let board = await editor.current.document.board
        for (text, values) in [("Pad(0)", ["Hole shape": "Slot", "Slot length": "50mil"]), ("Pad(1)", ["Stack mode": "Top-Middle-Bottom"])] {
            _ = try await editor.apply([.primitive(PcbPrimitiveEdit(try ref(text, board), values, locale: posix))], base: await editor.current.token)
        }
        let copy = folder.appending(path: "Edited.PcbDoc")
        try await editor.save(to: copy)
        let saved = try await PcbDocument(data: Data(contentsOf: copy)).board, d = saved.document
        #expect(saved.pads[PadID(d, 0)!]?.stack.map { saved.padStacks[Int($0)].slotLength } == 500_000)
        #expect(saved.pads[PadID(d, 1)!]?.stackMode == 1 && saved.pads[PadID(d, 1)!]?.stack == nil)
        for _ in 0..<2 { _ = try await editor.undo() }
        #expect(await !editor.state().dirty)
        let undone = folder.appending(path: "Undone.PcbDoc")
        try await editor.save(to: undone)
        #expect(try Data(contentsOf: undone) == original)
        await project.close()
    }

    /// Polygon name, pour order and ignore violations (pcb-editing `#polygon-fields`): listed with the read-only
    /// rest, an order another polygon holds swaps the two, an unused one in the board's range is taken, and the refusals.
    @Test func polygonFieldsEditSwapAndRefuse() async throws {
        let document = try await open(PcbPrimitiveFixture.board(polygons: PcbPrimitiveFixture.polygonRecords)), d = document.board.document
        func polygon(_ text: String, _ doc: PcbDocument = document) throws -> [String: LibraryProperty] {
            let fields = try #require(PcbProperties.fields(try ref(text, doc.board), in: doc, unit: .mil, locale: posix))
            return Dictionary(fields.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        }
        func row(_ doc: PcbDocument, _ slot: UInt32) throws -> Polygon { try #require(doc.board.polygons[PolygonID(doc.board.document, slot)!]) }
        let p0 = try polygon("Polygon(0)")
        #expect(p0["Name"]?.value == "P1" && p0["Name"]?.editable == true && p0["Pour order"]?.value == "9" && p0["Pour order"]?.editable == true)
        #expect(p0["Ignore violations"]?.value == "No" && p0["Ignore violations"]?.editable == true && p0["Locked"]?.value == "No")
        #expect(p0["Net"]?.value == "GND" && p0["Net"]?.editable == false && p0["Layer"]?.value == "Top Layer" && p0["Type"]?.value == "Polygon")
        #expect(try polygon("Polygon(2)")["Name"]?.reason == "Locked: unlock it first")
        let plane = try polygon("Polygon(3)")
        #expect(plane["Type"]?.value == "Split Plane" && ["Name", "Pour order", "Ignore violations"].allSatisfy { plane[$0]?.reason?.contains("split plane's record") == true })

        let renamed = try edit("Polygon(0)", ["Name": "Pour A", "Ignore violations": "Yes"], document)
        #expect(try row(renamed, 0).name == "Pour A" && row(renamed, 0).ignoreViolations == true && row(renamed, 1) == row(document, 1))
        let swapped = try edit("Polygon(0)", ["Pour order": "11"], document)
        #expect(try row(swapped, 0).pourIndex == 11 && row(swapped, 1).pourIndex == 9 && row(swapped, 2).pourIndex == 10)
        for edited in [renamed, swapped] {
            let reopened = try await reopen(edited)
            for slot in UInt32(0)..<4 { #expect(try reopened.polygons[PolygonID(d, slot)!] == row(edited, slot)) }
        }
        let gap = try await open(PcbPrimitiveFixture.board(polygons: PcbPrimitiveFixture.polygonRecords.map { $0.replacingOccurrences(of: "POURINDEX=11", with: "POURINDEX=13") }))
        let taken = try edit("Polygon(0)", ["Pour order": "12"], gap)
        #expect(try row(taken, 0).pourIndex == 12 && row(taken, 1).pourIndex == 13)

        #expect(refusal("Polygon(0)", ["Pour order": "10"], document).contains("is locked"))
        #expect(refusal("Polygon(0)", ["Pour order": "12"], document).contains("from 9 to 11"))
        #expect(refusal("Polygon(0)", ["Pour order": "x"], document).contains("whole number"))
        #expect(refusal("Polygon(2)", ["Name": "Z"], document).contains("Locked: unlock it first"))
        #expect(refusal("Polygon(3)", ["Pour order": "9"], document).contains("read-only"))
        #expect(refusal("Polygon(0)", ["Net": "VCC"], document).contains("read-only"))
        #expect(refusal("Polygon(0)", ["Hatch": "None"], document).contains("not a property"))
        #expect(refusal("Polygon(0)", ["Name": "a|b"], document).contains("Windows-1252"))
        #expect(refusal("Polygon(0)", ["Name": "\u{4E2D}"], document).contains("Windows-1252"))
        #expect(refusal("Polygon(0)", ["Name": String(repeating: "x", count: 256)], document).contains("255"))
        #expect(refusal("Polygon(0)", ["Name": "X"], document).contains("A one-character name cannot be stored in this polygon"))  // the apostrophe is escaped in the enum's description
        #expect(refusal("Polygon(0)", ["Ignore violations": "maybe"], document).contains("Yes or No"))
        let both = try PcbPrimitiveEdit([try ref("Polygon(0)", document.board), try ref("Polygon(1)", document.board)], ["Pour order": "10"], unit: .mil, locale: posix)
        #expect(throws: CommandError.invalidArgument("Pour order: set one polygon at a time")) { try both.apply(to: document) }
        let mixed = PcbPrimitiveEdit([try ref("Polygon(0)", document.board), try ref("Track(0)", document.board)], ["Name": "Z"], unit: .mil, locale: posix)
        #expect(throws: CommandError.invalidArgument("Edit polygons and other objects separately")) { try mixed.apply(to: document) }
    }

    /// Pour-fields P1: polygon 1's pour settings listed in their groups, a switch and the field it enables in one edit (Solid ->
    /// 45 Degree with a Grid size, Remove islands Yes with an Island area), the dependent refusals, a record without the key
    /// (polygon 0), a locked polygon and a split plane refuse; the edit saves and reopens.
    @Test func polygonPourSettingsEditAndRefuse() async throws {
        let document = try await open(PcbPrimitiveFixture.board(polygons: PcbPrimitiveFixture.polygonRecords)), d = document.board.document
        func polygon(_ text: String, _ doc: PcbDocument = document) throws -> [String: LibraryProperty] {
            let fields = try #require(PcbProperties.fields(try ref(text, doc.board), in: doc, unit: .mil, locale: posix))
            return Dictionary(fields.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        }
        func row(_ doc: PcbDocument) throws -> Polygon { try #require(doc.board.polygons[PolygonID(d, 1)!]) }
        let p1 = try polygon("Polygon(1)")
        #expect(p1["Fill"]?.value == "Solid" && p1["Fill"]?.group == "Fill" && p1["Fill"]?.editable == true && p1["Hatch style"] == nil)
        #expect(p1["Track width"]?.value == "8 mil" && p1["Track width"]?.reason == "Solid fill draws no tracks")
        #expect(p1["Grid size"]?.value == "20 mil" && p1["Grid size"]?.reason == "Only a hatched fill has a grid")
        #expect(p1["Pour over"]?.value == "Pour over all" && p1["Pour over"]?.group == "Same-net objects" && p1["Pour over"]?.editable == true)
        #expect(p1["Island area"]?.value == "2500 mil²" && p1["Island area"]?.editable == true && p1["Island area"]?.group == "Removals")
        #expect(p1["Neck width"]?.value == "5 mil" && p1["Neck width"]?.editable == true && p1["Remove dead copper"]?.value == "Yes")
        #expect(try polygon("Polygon(0)")["Grid size"]?.reason?.contains("polygon's record") == true)
        #expect(try polygon("Polygon(2)")["Fill"]?.reason == "Locked: unlock it first")
        #expect(try polygon("Polygon(3)")["Remove necks"]?.reason?.contains("split plane's record") == true)

        let hatched = try edit("Polygon(1)", ["Fill": "45 Degree", "Grid size": "25mil", "Track width": "10mil"], document)
        #expect(try row(hatched).hatchStyle == "45Degree" && row(hatched).pour.gridSize == 250_000 && row(hatched).trackWidth == 100_000)
        let edited = try edit("Polygon(1)", ["Pour over": "Polygons only", "Remove islands": "No", "Remove dead copper": "No", "Neck width": "6mil"], hatched)
        #expect(try row(edited).pour.pourOverStyle == 2 && row(edited).pour.pourOver == false && row(edited).pour.removeIslandsByArea == false)
        #expect(try row(edited).pour.removeDead == false && row(edited).pour.neckWidthThreshold == 60_000)
        let islands = try edit("Polygon(1)", ["Remove islands": "Yes", "Island area": "1 mm²"], edited)
        let mm = LengthUnit.mm.ticks
        #expect(try row(islands).pour.areaThreshold == (mm * mm).rounded() && polygon("Polygon(1)", islands)["Island area"]?.value == "1550 mil²")
        let reopened = try await reopen(islands)
        for slot in UInt32(0)..<4 { #expect(reopened.polygons[PolygonID(d, slot)!] == islands.board.polygons[PolygonID(d, slot)!]) }
        // A value as shown is no change, even on a field the settings leave unused.
        var copy = document.board
        #expect(try !PcbProperties.setPolygon(["Island area": "2500 mil²", "Grid size": "20 mil", "Fill": "Solid"], PolygonID(d, 1)!, document: document, in: &copy,
                                              PcbProperties.Lookup(document.board, unit: .mil, locale: posix)))

        #expect(refusal("Polygon(1)", ["Track width": "10mil"], document).contains("Solid fill draws no tracks"))
        #expect(refusal("Polygon(1)", ["Fill": "None", "Grid size": "25mil"], document).contains("Only a hatched fill has a grid"))
        #expect(refusal("Polygon(1)", ["Remove islands": "No", "Island area": "100"], document).contains("Remove islands is Yes"))
        #expect(refusal("Polygon(1)", ["Remove necks": "No", "Neck width": "6mil"], document).contains("Remove necks is Yes"))
        #expect(refusal("Polygon(1)", ["Fill": "Hatched"], document).contains("one of Solid"))
        #expect(refusal("Polygon(1)", ["Fill": "45 Degree", "Grid size": "0"], document).contains("positive length"))
        #expect(refusal("Polygon(1)", ["Island area": "-1"], document).contains("zero or more"))
        #expect(refusal("Polygon(0)", ["Remove dead copper": "Yes"], document).contains("read-only"))
        #expect(refusal("Polygon(2)", ["Pour over": "Don't pour over"], document).contains("Locked: unlock it first"))
        #expect(refusal("Polygon(3)", ["Fill": "Solid", "Remove necks": "Yes"], document).contains("read-only"))
    }

    /// The same through an editing session: a swap and a rename saved, reopened, undone to the opened bytes.
    @Test func polygonFieldsSaveAndUndoToClean() async throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Polygons.PcbDoc"), original = PcbPrimitiveFixture.board(clean: true, polygons: PcbPrimitiveFixture.polygonRecords)
        try original.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let board = await editor.current.document.board
        // Pour-fields P1: the modal's draft re-listing follows the switch (Grid size editable once the Fill is hatched).
        let draft = await editor.state().properties(of: try ref("Polygon(1)", board), setting: ["Fill": "90 Degree"], unit: .mil, locale: posix)
        #expect(draft?.first { $0.key == "Grid size" }?.editable == true && draft?.first { $0.key == "Fill" }?.value == "90 Degree")
        let edits = [("Polygon(0)", ["Pour order": "11"]), ("Polygon(1)", ["Name": "Ground plane", "Ignore violations": "Yes"]),
                     ("Polygon(1)", ["Fill": "90 Degree", "Grid size": "30mil", "Pour over": "Don't pour over", "Remove necks": "No"])]
        for (text, values) in edits {
            _ = try await editor.apply([.primitive(PcbPrimitiveEdit(try ref(text, board), values, locale: posix))], base: await editor.current.token)
        }
        let copy = folder.appending(path: "Edited.PcbDoc")
        try await editor.save(to: copy)
        let saved = try await PcbDocument(data: Data(contentsOf: copy)).board, d = saved.document
        #expect(saved.polygons[PolygonID(d, 0)!]?.pourIndex == 11 && saved.polygons[PolygonID(d, 1)!]?.pourIndex == 9)
        #expect(saved.polygons[PolygonID(d, 1)!]?.name == "Ground plane" && saved.polygons[PolygonID(d, 1)!]?.ignoreViolations == true)
        let pour = try #require(saved.polygons[PolygonID(d, 1)!])
        #expect(pour.hatchStyle == "90Degree" && pour.pour.gridSize == 300_000 && pour.pour.pourOverStyle == 0 && pour.pour.pourOver == false && pour.pour.removeNecks == false)
        for _ in 0..<edits.count { _ = try await editor.undo() }
        #expect(await !editor.state().dirty)
        let undone = folder.appending(path: "Undone.PcbDoc")
        try await editor.save(to: undone)
        #expect(try Data(contentsOf: undone) == original)
        await project.close()
    }

    @Test func padRefusalsNameTheirReason() async throws {
        let document = try await open()
        let pad = try fields("Pad(0)", document)
        #expect(pad["Net"]?.editable == true && pad["Size X"]?.value == "60 mil" && pad["Hole size"]?.editable == true)
        #expect(pad["Designator"]?.editable == true && pad["Stack mode"]?.editable == false && pad["Layer"]?.editable == false)
        #expect(try fields("Pad(1)", document)["Hole size"]?.reason?.contains("surface-mount") == true)
        #expect(refusal("Pad(0)", ["Designator": "9"], document) == "applied" && refusal("Pad(1)", ["Designator": "PAD-NAME-LONGER"], document) == "applied")
        #expect(refusal("Pad(1)", ["Designator": "\u{65E5}"], document).contains("Windows-1252 characters only"))
        #expect(refusal("Pad(1)", ["Designator": String(repeating: "A", count: 256)], document).contains("at most 255 Windows-1252 bytes"))
        #expect(refusal("Pad(2)", ["Designator": "9"], document).contains("union"))
        #expect(refusal("Pad(0)", ["Stack mode": "Top-Middle-Bottom"], document).contains("read-only"))
        #expect(refusal("Pad(0)", ["Size X": "0"], document).contains("greater than zero"))
        #expect(refusal("Pad(2)", ["X": "1mil"], document).contains("union"))
        // Pads 3 and 4 load one shared stack: a size edit would change both, a position edit keeps the stack.
        #expect(refusal("Pad(3)", ["Size X": "40mil"], document).contains("shared with other pads"))
        #expect(refusal("Pad(3)", ["X": "410mil", "Hole size": "20mil"], document) == "applied")
        let custom = try await open(PcbPrimitiveFixture.board(streams: [("CustomShapes/Data", [1, 0, 0, 0])]))
        #expect(refusal("Pad(1)", ["X": "1mil"], custom).contains("custom pad shapes"))
        #expect(refusal("Track(0)", ["Width": "5mil"], custom) == "applied")
    }

    /// Text content at its stored length (the wide copy too), position, rotation, height, stroke, mirror, layer and lock.
    @Test func textFieldsRoundTrip() async throws {
        let values = ["Text": "WORLD", "X": "510", "Y": "-10", "Rotation": "90", "Height": "70mil", "Stroke width": "12mil", "Mirrored": "Yes", "Layer": "Bottom Layer", "Locked": "Yes"]
        let (edited, reopened) = try await roundTrip("PcbText(2)", values, stream: "Texts6/Data", also: ["WideStrings6/Data"])
        let text = try #require(reopened.texts[TextID(reopened.document, 2)!])
        #expect(text.text == "WORLD" && text.x == 5_100_000 && text.y == -100_000 && text.rotation == 90 && text.height == 700_000 && text.strokeWidth == 120_000)
        #expect(text.mirrored && text.header.layer == PcbLayer(0x0100_FFFF) && text.header.flags & 0x04 == 0 && text == edited.texts[TextID(edited.document, 2)!])
        let fields = try fields("PcbText(2)", try await open())
        #expect(fields["Net"] == nil && fields["Text"]?.value == "HELLO" && fields["Font type"]?.editable == false && fields["Keepout"]?.editable == false)
    }

    /// Each enabled text field rewrites only its own bytes of the record (payload offsets) and reopens with its value.
    @Test func textFieldsChangeOnlyTheirOwnBytes() async throws {
        let document = try await open(), d = document.board.document
        let record = try #require(document.board.texts.source(of: TextID(d, 3)!)).range, source = document.source.container
        let before = try source.bytes(of: try #require(source.stream("Texts6/Data")))
        let cases: [(String, String, Set<Int>)] = [
            ("Text", "FER", [235, 236, 237]), ("X", "510", Set(13..<17)), ("Y", "-10", Set(17..<21)), ("Height", "70", Set(21..<25)), ("Rotation", "90", Set(27..<35)),
            ("Mirrored", "Yes", [35]), ("Stroke width", "12", Set(36..<40)), ("Locked", "Yes", [1, 2]), ("Layer", "Bottom Layer", Set([0] + Array(226..<230))),
        ]
        for (key, value, own) in cases {
            let edited = try edit("PcbText(3)", [key: value], document)
            let saved = try CompoundFile(data: edited.preservingData())
            let after = try saved.bytes(of: try #require(saved.stream("Texts6/Data")))
            let changed = Set(zip(before, after).enumerated().filter { $0.element.0 != $0.element.1 }.map { $0.offset - record.lowerBound - 5 })
            #expect(!changed.isEmpty && changed.isSubset(of: own), "\(key): \(changed.sorted())")
            #expect(try await PcbDocument(data: saved.data, document: d).board.texts[TextID(d, 3)!] == edited.board.texts[TextID(d, 3)!], "\(key)")
        }
    }

    @Test func textRefusalsNameTheirReason() async throws {
        let document = try await open()
        #expect(try fields("PcbText(0)", document).values.allSatisfy { !$0.editable })
        #expect(refusal("PcbText(0)", ["X": "1mil"], document).contains("designator of component U1: edit the component"))
        #expect(refusal("PcbText(1)", ["Text": "SOP8"], document).contains("comment of component U1"))
        #expect(refusal("PcbText(3)", ["Text": "RFE"], document) == "applied")
        #expect(refusal("PcbText(2)", ["Text": "HELLO!"], document) == "applied")
        #expect(refusal("PcbText(2)", ["Text": "\u{65E5}\u{672C}"], document).contains("cannot save") && refusal("PcbText(2)", ["Text": "\u{65E5}"], document).contains("Windows-1252 characters only"))
        #expect(refusal("PcbText(3)", ["Text": String(repeating: "A", count: 256)], document).contains("at most 255 Windows-1252 bytes"))
        #expect(refusal("PcbText(4)", ["X": "1mil"], document).contains("union"))
        #expect(refusal("PcbText(2)", ["Height": "0"], document).contains("greater than zero"))
    }

    /// Text box fields (pcb-editing `#text-frame`): listed where the record has the frame flag, size, justification and
    /// margin of a box saved, a new box only with its size, and the refusals (no flag, offset mode, an inverted text's box).
    @Test func textBoxFieldsEditAndRefuse() async throws {
        let d = DocumentID(), framed = PcbPrimitiveFixture.board(textLength: 252, hello: PcbPrimitiveFixture.helloFrame(valid: 1))
        func text(_ board: Board) throws -> PcbText { try #require(board.texts[TextID(board.document, 2)!]) }
        let short = try await open()
        #expect(try fields("PcbText(2)", short)["Text box"].map { ($0.value, $0.editable, $0.reason ?? "") } ?? ("", true, "") == ("No", false, "This text's record has no text box flag: kept as stored"))
        #expect(try fields("PcbText(2)", short)["Box width"] == nil)
        let document = try await PcbDocument(data: framed, document: d)
        let listed = try fields("PcbText(2)", document)
        #expect(listed["Text box"]?.value == "Yes" && listed["Justification"]?.value == "Center" && ["Box width", "Box height", "Justification", "Border margin"].allSatisfy { listed[$0]?.editable == true })
        let edited = try edit("PcbText(2)", ["Box width": "250", "Box height": "150", "Justification": "Top Right", "Border margin": "-1"], document)
        #expect(try text(try await reopen(edited)).frame == PcbText.Frame(width: 2_500_000, height: 1_500_000, justification: 7, margin: -10_000))
        #expect(try text(try await reopen(try edit("PcbText(2)", ["Text box": "No"], document))).frame == nil)
        #expect(refusal("PcbText(2)", ["Box width": "0"], document).contains("greater than zero"))
        // A new box needs a positive stored or edited size; justification and margin as stored (@132 5 with @240 0 reads left-bottom).
        let plain = try await PcbDocument(data: PcbPrimitiveFixture.board(textLength: 252, hello: [132: [5], 240: [0], 111: [0x50, 0xC3, 0, 0]]), document: d)
        let plainFields = try fields("PcbText(2)", plain)
        #expect(plainFields["Text box"]?.value == "No" && plainFields["Box width"]?.editable == true && plainFields["Box height"]?.editable == true && plainFields["Justification"] == nil)
        #expect(refusal("PcbText(2)", ["Text box": "Yes"], plain).contains("Text box: Yes needs a Box width and Box height greater than zero"))
        #expect(refusal("PcbText(2)", ["Text box": "Yes", "Box width": "200"], plain).contains("Box height greater than zero"))
        // A size edit alone, or with Text box = No, never turns a box on.
        #expect(refusal("PcbText(2)", ["Box width": "200", "Box height": "100"], plain).contains("set Text box to Yes in the same edit"))
        #expect(refusal("PcbText(2)", ["Text box": "No", "Box width": "200"], plain).contains("set Text box to Yes in the same edit"))
        let boxed = try edit("PcbText(2)", ["Text box": "Yes", "Box width": "200", "Box height": "100"], plain)
        #expect(try text(try await reopen(boxed)).frame == PcbText.Frame(width: 2_000_000, height: 1_000_000, justification: 3, margin: 50_000))
        // Stored positive sizes (@124/@128) make `Text box` = Yes alone enough.
        let sized = try await PcbDocument(data: PcbPrimitiveFixture.board(textLength: 252, hello: [124: [0x80, 0x84, 0x1E, 0], 128: [0x40, 0x42, 0x0F, 0], 132: [5], 240: [0]]), document: d)
        #expect(try fields("PcbText(2)", sized)["Box width"]?.value == "200 mil")
        #expect(try text(try await reopen(try edit("PcbText(2)", ["Text box": "Yes"], sized))).frame?.width == 2_000_000)
        // Offset mode keeps the margin; an inverted text keeps its box but its justification saves.
        let offset = try await PcbDocument(data: PcbPrimitiveFixture.board(textLength: 252, hello: PcbPrimitiveFixture.helloFrame(valid: 1, offset: true)), document: d)
        #expect(try fields("PcbText(2)", offset)["Border margin"].map { !$0.editable && ($0.reason ?? "").contains("offset mode") } == true)
        #expect(refusal("PcbText(2)", ["Justification": "Bottom Left"], offset) == "applied")
        let inverted = try await PcbDocument(data: PcbPrimitiveFixture.board(textLength: 252, hello: PcbPrimitiveFixture.helloFrame(valid: 1, inverted: true)), document: d)
        for key in ["Text box", "Box width", "Box height", "Border margin"] {
            #expect(try fields("PcbText(2)", inverted)[key].map { !$0.editable && $0.reason == "An inverted text keeps its stored box: not saved yet" } == true, "\(key)")
        }
        #expect(try text(try await reopen(try edit("PcbText(2)", ["Justification": "Top Left"], inverted))).frame?.justification == 1)
        // A 232-byte record (no @240) saves its justification in @132 alone; a locked text refuses.
        let old = try await PcbDocument(data: PcbPrimitiveFixture.board(textLength: 232, hello: PcbPrimitiveFixture.helloFrame()), document: d)
        #expect(try text(try await reopen(try edit("PcbText(2)", ["Justification": "Center Left"], old))).frame?.justification == 2)
        let locked = try edit("PcbText(2)", ["Locked": "Yes"], document)
        #expect(refusal("PcbText(2)", ["Justification": "Top Left"], locked).contains("Locked: unlock it first"))
    }

    /// A box edit moves the anchor so the justification point stays (pcb-editing `#text-frame`): Altium 26.1.1's re-saves of
    /// (PcbText(32)) and (611, 1461..1464), in ticks; through the edit path an X typed in the same edit wins.
    @Test func textFrameEditKeepsTheJustificationPoint() async throws {
        let document = try await PcbDocument(data: PcbPrimitiveFixture.board(textLength: 252, hello: PcbPrimitiveFixture.helloFrame(valid: 1)))
        func text(_ board: Board) throws -> PcbText { try #require(board.texts[TextID(board.document, 2)!]) }
        let base = try text(document.board)
        func anchor(_ x: Int64, _ y: Int64, _ rotation: Double, _ mirrored: Bool, _ old: PcbText.Frame, _ new: PcbText.Frame) -> [Int64] {
            var t = base; (t.x, t.y, t.rotation, t.mirrored, t.frame) = (x, y, rotation, mirrored, new)
            let a = PcbProperties.textFrameAnchor(t, from: old); return [a.0, a.1]
        }
        #expect(anchor(74_066_929, 76_335_787, 0, false, .init(width: 36_358_419, height: 11_459_488, justification: 1),
                       .init(width: 36_858_400, height: 11_459_488, justification: 5, margin: -50_000)) == [55_637_729, 82_065_531])
        #expect(anchor(46_119_611, 93_449_846, 360, false, .init(width: 5_045_050, height: 957_334, justification: 5),
                       .init(width: 5_545_000, height: 957_334, justification: 5)) == [45_869_636, 93_449_846])
        for (x, y, w, h, j, expected): (Int64, Int64, Int64, Int64, UInt8, [Int64]) in [
            (51_988_593, 74_440_324, 667_579, 283_507, 7, [52_656_172, 74_156_817]), (46_240_562, 81_763_159, 1_392_673, 287_116, 1, [46_240_562, 81_476_043]),
            (77_126_388, 74_105_678, 999_292, 286_200, 5, [77_626_034, 73_962_578]), (53_513_320, 73_315_544, 667_579, 282_600, 9, [54_180_899, 73_315_544])] {
            #expect(anchor(x, y, 360, true, .init(width: w, height: h, justification: 3), .init(width: w, height: h, justification: j)) == expected)
        }
        // Rotation turns the offset with the box (not natively checked at a non-zero offset).
        #expect(anchor(0, 0, 90, false, .init(width: 100, height: 40, justification: 3), .init(width: 100, height: 40, justification: 9)) == [0, -100])
        let moved = try text(try await reopen(try edit("PcbText(2)", ["Justification": "Bottom Left"], document)))
        #expect([moved.x, moved.y] == anchor(base.x, base.y, base.rotation, base.mirrored, try #require(base.frame), try #require(moved.frame)) && moved.x != base.x)
        #expect(try text(try await reopen(try edit("PcbText(2)", ["Justification": "Bottom Left", "X": "\(Double(base.x) / 10_000)"], document))).x == base.x)
    }

    /// A text box edit saves through the editing session and undoes to the opened bytes.
    @Test func textBoxSavesAndUndoesToClean() async throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Box.PcbDoc"), original = PcbPrimitiveFixture.board(textLength: 252, hello: PcbPrimitiveFixture.helloFrame(valid: 1))
        try original.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let board = await editor.current.document.board
        _ = try await editor.apply([.primitive(PcbPrimitiveEdit(try ref("PcbText(2)", board), ["Justification": "Bottom Right", "Box width": "300"], locale: posix))], base: await editor.current.token)
        let copy = folder.appending(path: "Edited.PcbDoc")
        try await editor.save(to: copy)
        let saved = try await PcbDocument(data: Data(contentsOf: copy)).board
        #expect(saved.texts[TextID(saved.document, 2)!]?.frame == PcbText.Frame(width: 3_000_000, height: 1_000_000, justification: 9, margin: 50_000))
        _ = try await editor.undo()
        #expect(await !editor.state().dirty)
        let undone = folder.appending(path: "Undone.PcbDoc")
        try await editor.save(to: undone)
        #expect(try Data(contentsOf: undone) == original)
        await project.close()
    }

    /// Text content of another length (P4) saves through the editing session (record and wide copy resized) and undoes to clean.
    @Test func textContentOfAnyLengthSavesAndUndoes() async throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbPrimitiveFixture.write(in: folder)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let opened = await editor.current, board = opened.document.board
        let longer = PcbEdit.primitive(PcbPrimitiveEdit(try ref("PcbText(2)", board), ["Text": "HELLO, A LONGER TEXT"], locale: posix))
        let shorter = PcbEdit.primitive(PcbPrimitiveEdit(try ref("PcbText(3)", board), ["Text": "R"], locale: posix))
        _ = try await editor.apply([longer, shorter], base: opened.token, label: "Text")
        let edited = await editor.current.document
        let saved = try await reopen(edited), d = saved.document
        #expect(saved.texts[TextID(d, 2)!]?.text == "HELLO, A LONGER TEXT" && saved.texts[TextID(d, 3)!]?.text == "R")
        #expect([0, 1, 4].allSatisfy { saved.texts[TextID(d, $0)!] == board.texts[TextID(board.document, $0)!] })
        #expect(await editor.state().dirty)
        _ = try await editor.undo()
        #expect(await !editor.state().dirty)
        await project.close()
    }

    /// A pad designator of another length (P4), on a component pad and a free pad, saves through the editing session and undoes to clean.
    @Test func padDesignatorOfAnyLengthSavesAndUndoes() async throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbPrimitiveFixture.write(in: folder)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let opened = await editor.current, board = opened.document.board
        let longer = PcbEdit.primitive(PcbPrimitiveEdit(try ref("Pad(0)", board), ["Designator": "A-LONGER-PAD"], locale: posix))
        let shorter = PcbEdit.primitive(PcbPrimitiveEdit(try ref("Pad(1)", board), ["Designator": ""], locale: posix))
        _ = try await editor.apply([longer, shorter], base: opened.token, label: "Designator")
        let saved = try await reopen(await editor.current.document), d = saved.document
        #expect(saved.pads[PadID(d, 0)!]?.designator == "A-LONGER-PAD" && saved.pads[PadID(d, 1)!]?.designator == "")
        #expect([2, 3, 4].allSatisfy { saved.pads[PadID(d, $0)!] == board.pads[PadID(board.document, $0)!] } && saved.padStacks == board.padStacks)
        _ = try await editor.undo()
        #expect(await !editor.state().dirty)
        await project.close()
    }

    /// A stack-only change is an edit even when both boards share one pad table.
    @Test func stackOnlyChangeIsNotSamePrimitives() async throws {
        let board = try await open().board
        var changed = board
        let index = try #require(board.pads[PadID(board.document, 0)!]?.stack.map(Int.init))
        changed.padStacks[index].roundedRectangle.toggle()
        #expect(board.pads.sharesContent(with: changed.pads) && !PcbDocument.samePrimitives(board, changed))
    }

    /// A component's X and Y move it with its children (`MoveComponent`); name and comment visibility save in its record.
    @Test func componentMoveAndVisibility() async throws {
        let clean = try await open(PcbPrimitiveFixture.board(clean: true))
        let listed = try component("Component(0)", clean)
        #expect(listed["X"]?.value == "1000 mil" && listed["X"]?.editable == true && listed["Designator"]?.value == "U1" && listed["Comment"]?.value == "SOIC")
        #expect(listed["Footprint"]?.value == "SOIC" && listed["Rotation"]?.editable == true && listed["Show name"]?.value == "Yes")
        let moved = try edit("Component(0)", ["X": "1010", "Y": "1990mil"], clean)
        let reopened = try await PcbDocument(data: try moved.preservingData(), document: clean.board.document).board, d = reopened.document
        #expect(reopened.components[ComponentID(d, 0)!]?.x == 10_100_000 && reopened.components[ComponentID(d, 0)!]?.y == 19_900_000)
        #expect(reopened.pads[PadID(d, 0)!]?.x == 1_100_000 && reopened.pads[PadID(d, 1)!]?.x == 2_000_000 && reopened.tracks[TrackID(d, 2)!]?.startY == 900_000)
        #expect([0, 1, 3].allSatisfy { reopened.texts[TextID(d, $0)!]?.x == 5_100_000 } && reopened.texts[TextID(d, 2)!]?.x == 5_000_000)
        #expect(PcbDocument.samePrimitives(reopened, moved.board))
        let shown = try edit("Component(0)", ["Show name": "No", "Show comment": "Yes"], try await open())
        let shownBoard = try await reopen(shown), visible = shownBoard.components[ComponentID(shownBoard.document, 0)!]
        #expect(visible?.nameVisible == false && visible?.commentVisible == true)
        // Refusals: a locked component, read-only fields, mixed selections; a SmartUnions board moves (its stream is kept as stored).
        #expect(refusal("Component(1)", ["X": "1010"], clean).contains("locked"))
        let lockedFields = try component("Component(1)", clean)
        #expect(lockedFields["Show name"]?.editable == false && lockedFields["Show name"]?.reason?.contains("Locked") == true)
        #expect(refusal("Component(1)", ["Show name": "No"], clean).contains("Locked"))
        let unions = try await open(PcbPrimitiveFixture.board(streams: [("SmartUnions/Data", [5, 0, 0, 0] + Array("|A=1".utf8) + [0])], clean: true))
        let unionsMoved = try await reopen(try edit("Component(0)", ["X": "1010"], unions))
        #expect(unionsMoved.components[ComponentID(unionsMoved.document, 0)!]?.x == 10_100_000)
        #expect(refusal("Component(0)", ["Designator": "U9"], clean).contains("read-only"))
        #expect(refusal("Component(0)", ["X": "300000mil"], clean).contains("coordinate range"))
        let mixed = try PcbPrimitiveEdit([try ref("Component(0)", clean.board), try ref("Track(0)", clean.board)], ["X": "1mil"], locale: posix)
        #expect(throws: CommandError.invalidArgument("Edit components and primitives separately")) { try mixed.apply(to: clean) }
    }

    /// Component locks: Locked and Lock primitives are editable flags; an unlock goes first and a lock last, so one
    /// edit unlocks and moves or moves and locks; a record without the key refuses; saved and undone to clean in a session.
    @Test func componentLocks() async throws {
        let clean = try await open(PcbPrimitiveFixture.board(clean: true)), d = clean.board.document
        let locked = try component("Component(1)", clean)
        #expect(locked["Locked"]?.value == "Yes" && locked["Locked"]?.editable == true && locked["Lock primitives"]?.value == "No" && locked["Lock primitives"]?.editable == true)
        #expect(refusal("Component(1)", ["X": "1010"], clean).contains("locked"))
        // Unlock and move in one edit.
        let unlocked = try edit("Component(1)", ["Locked": "No", "X": "1010", "Show name": "No", "Lock primitives": "Yes"], clean)
        let saved = try await reopen(unlocked), u2 = saved.components[ComponentID(saved.document, 1)!]
        #expect(u2?.locked == false && u2?.primitivesLocked == true && u2?.x == 10_100_000 && u2?.nameVisible == false)
        // Move and lock in one edit: the move runs unlocked, the lock is saved after it.
        let relocked = try edit("Component(1)", ["Locked": "Yes", "X": "1020"], unlocked)
        #expect(relocked.board.components[ComponentID(d, 1)!]?.locked == true && relocked.board.components[ComponentID(d, 1)!]?.x == 10_200_000)
        #expect(refusal("Component(1)", ["X": "1030"], relocked).contains("locked"))
        // U1 stores no LOCKED / PRIMITIVELOCK key: the writer refuses rather than inserting one.
        #expect(refusal("Component(0)", ["Locked": "Yes"], clean).contains("missing component lock property"))
        #expect(refusal("Component(0)", ["Lock primitives": "Yes"], clean).contains("missing component lock property"))
        #expect(refusal("Component(1)", ["Locked": "Maybe"], clean).contains("Yes or No"))

        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Locks.PcbDoc"), original = PcbPrimitiveFixture.board(clean: true)
        try original.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let board = await editor.current.document.board
        _ = try await editor.apply([.primitive(PcbPrimitiveEdit(try ref("Component(1)", board), ["Locked": "No", "Y": "1990"], locale: posix))], base: await editor.current.token)
        let copy = folder.appending(path: "Edited.PcbDoc")
        try await editor.save(to: copy)
        let reopened = try await PcbDocument(data: Data(contentsOf: copy)).board
        #expect(reopened.components[ComponentID(reopened.document, 1)!]?.locked == false && reopened.components[ComponentID(reopened.document, 1)!]?.y == 19_900_000)
        _ = try await editor.undo()
        #expect(await !editor.state().dirty)
        let undone = folder.appending(path: "Undone.PcbDoc")
        try await editor.save(to: undone)
        #expect(try Data(contentsOf: undone) == original)
        await project.close()
    }

    /// DF-79: the component Type is a choice of Altium's seven types (also on a locked component); one edit saves it, one undo
    /// returns to the opened bytes.
    @Test func componentTypeEditsInOneUndoStep() async throws {
        let clean = try await open(PcbPrimitiveFixture.board(clean: true))
        let listed = try component("Component(0)", clean)
        #expect(listed["Type"]?.value == "Standard" && listed["Type"]?.editable == true)
        #expect(try component("Component(1)", clean)["Type"]?.editable == true)
        #expect(refusal("Component(0)", ["Type": "Virtual"], clean).contains("one of"))
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Type.PcbDoc"), original = PcbPrimitiveFixture.board(clean: true)
        try original.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let board = await editor.current.document.board
        _ = try await editor.apply([.primitive(PcbPrimitiveEdit(try ref("Component(0)", board), ["Type": "Standard (No BOM)"], locale: posix))], base: await editor.current.token)
        let copy = folder.appending(path: "Edited.PcbDoc")
        try await editor.save(to: copy)
        let reopened = try await PcbDocument(data: Data(contentsOf: copy)).board
        #expect(reopened.components[ComponentID(reopened.document, 0)!]?.kind == .standardNoBOM)
        _ = try await editor.undo()
        #expect(await !editor.state().dirty)
        let undone = folder.appending(path: "Undone.PcbDoc")
        try await editor.save(to: undone)
        #expect(try Data(contentsOf: undone) == original)
        await project.close()
    }

    /// A component that locks its primitives refuses edits of its pads and texts, not of the component itself.
    @Test func lockedPrimitivesRefuseChildEdits() async throws {
        let clean = try await open(PcbPrimitiveFixture.board(clean: true, owned: true)), id = ComponentID(clean.board.document, 0)!
        #expect(refusal("Pad(0)", ["Net": "VCC"], clean) == "applied" && refusal("PcbText(3)", ["Height": "70mil"], clean) == "applied")
        // Locked in the opened board or by an earlier transaction: the pending row in the edit's document counts.
        var locked = clean, row = locked.board.components[id]!
        row.primitivesLocked = true
        try locked.board.components.update(id, to: row)
        for (child, values) in [("Pad(0)", ["Net": "VCC"]), ("PcbText(3)", ["Height": "70mil"])] {
            #expect(refusal(child, values, locked).contains("locks its primitives: unlock the component first (clear its Lock primitives)"))
        }
    }

    /// Component rotation: Rotation rotates the children about the moved origin, after X/Y; the shown text set
    /// back is no change; the preview draws what is saved; a session saves it and undoes to the opened bytes.
    @Test func componentRotation() async throws {
        let original = PcbPrimitiveFixture.board(clean: true, owned: true), clean = try await open(original)
        #expect(try edit("Component(0)", ["Rotation": "0°"], clean).board.components[ComponentID(clean.board.document, 0)!]?.rotation == 0)
        let rotated = try edit("Component(0)", ["Rotation": "90", "X": "1100"], clean)
        let saved = try await reopen(rotated), d = saved.document
        // About the moved origin (11M, 20M): Pad(0) (1M, 4M) moved to (2M, 4M), turned to (27M, 11M).
        #expect(saved.components[ComponentID(d, 0)!]?.rotation == 90 && saved.pads[PadID(d, 0)!].map { [$0.x, $0.y, Int64($0.rotation)] } == [27_000_000, 11_000_000, 90])
        #expect(try component("Component(0)", rotated)["Rotation"]?.value == PropertyFormat.angle(90, locale: posix))
        #expect(refusal("Component(0)", ["Rotation": "ninety"], clean).contains("angle in degrees"))
        #expect(refusal("Component(1)", ["Rotation": "90"], clean).contains("locked"))

        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Rotate.PcbDoc")
        try original.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let state = await editor.state()
        let u1 = try ref("Component(0)", state.board)
        let preview = try state.edited([u1], setting: ["Rotation": "90"], unit: .mil, locale: posix)
        _ = try await editor.apply([.primitive(PcbPrimitiveEdit(u1, ["Rotation": "90"], locale: posix))], base: await editor.current.token)
        let copy = folder.appending(path: "Edited.PcbDoc")
        try await editor.save(to: copy)
        let reopened = try await PcbDocument(data: Data(contentsOf: copy), document: state.board.document).board
        #expect(preview.count == 8 && preview.allSatisfy { PcbProperties.libraryObject($0.ref, in: reopened)?.primitive == $0.value })
        _ = try await editor.undo()
        #expect(await !editor.state().dirty)
        let undone = folder.appending(path: "Undone.PcbDoc")
        try await editor.save(to: undone)
        #expect(try Data(contentsOf: undone) == original)
        await project.close()
    }

    /// Component flip: Layer is a Top / Bottom Layer choice; a flip mirrors the children about the origin and
    /// negates ROTATION, a Rotation in the same edit is the final one; the preview draws what is saved; undo returns the opened bytes.
    @Test func componentFlip() async throws {
        let original = PcbPrimitiveFixture.board(clean: true, owned: true), clean = try await open(original), d0 = clean.board.document
        let field = try #require(try component("Component(0)", clean)["Layer"])
        #expect(field.editable && field.value == "Top Layer" && field.kind == .choice(["Top Layer", "Bottom Layer"]))
        let flipped = try edit("Component(0)", ["Layer": "Bottom Layer"], clean)
        let saved = try await reopen(flipped), d = saved.document
        // Pad(0) (1M, 4M) mirrored about x = 10M; Text(3) mirrored on Bottom Layer.
        #expect(saved.components[ComponentID(d, 0)!]?.layer == PcbLayer(0x0100_FFFF) && saved.pads[PadID(d, 0)!].map { [$0.x, $0.y] } == [19_000_000, 4_000_000])
        #expect(saved.texts[TextID(d, 3)!].map { $0.mirrored && $0.header.layer == PcbLayer(0x0100_FFFF) } == true)
        #expect(try edit("Component(0)", ["Layer": "Bottom Layer", "Rotation": "90"], clean).board.components[ComponentID(d0, 0)!]?.rotation == 90)
        // An explicit Rotation equal to the current one is still the final rotation; a flip alone negates it (30 -> 330).
        let turned = try edit("Component(0)", ["Rotation": "30"], clean)
        #expect(try edit("Component(0)", ["Layer": "Bottom Layer", "Rotation": "30"], turned).board.components[ComponentID(d0, 0)!]?.rotation == 30)
        #expect(try edit("Component(0)", ["Layer": "Bottom Layer"], turned).board.components[ComponentID(d0, 0)!]?.rotation == 330)
        #expect(try edit("Component(0)", ["Layer": "Top Layer"], clean).board.components[ComponentID(d0, 0)!]?.layer == PcbLayer(0x0100_0001))
        #expect(refusal("Component(0)", ["Layer": "Mid-Layer 1"], clean).contains("choose Top Layer or Bottom Layer"))
        #expect(refusal("Component(1)", ["Layer": "Bottom Layer"], clean).contains("Locked: unlock it first"))

        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Flip.PcbDoc")
        try original.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let state = await editor.state()
        let u1 = try ref("Component(0)", state.board)
        let preview = try state.edited([u1], setting: ["Layer": "Bottom Layer"], unit: .mil, locale: posix)
        _ = try await editor.apply([.primitive(PcbPrimitiveEdit(u1, ["Layer": "Bottom Layer"], locale: posix))], base: await editor.current.token)
        let copy = folder.appending(path: "Edited.PcbDoc")
        try await editor.save(to: copy)
        let reopened = try await PcbDocument(data: Data(contentsOf: copy), document: state.board.document).board
        #expect(preview.count == 8 && preview.allSatisfy { PcbProperties.libraryObject($0.ref, in: reopened)?.primitive == $0.value })
        _ = try await editor.undo()
        #expect(await !editor.state().dirty)
        let undone = folder.appending(path: "Undone.PcbDoc")
        try await editor.save(to: undone)
        #expect(try Data(contentsOf: undone) == original)
        await project.close()
    }

    /// Tenting, fabrication test points and masks (pcb-editing `#mask-tenting`): editable on free and component
    /// pads and vias (a component's via: these and its lock only), Rule <-> Manual, a via's per-side values; refusals; a component
    /// flip swaps them; a session saves and undoes to the opened bytes.
    @Test func tentTestPointAndMaskFields() async throws {
        let original = PcbPrimitiveFixture.board(clean: true, owned: true, masks: true), document = try await open(original), d = document.board.document
        let pad = try fields("Pad(1)", document)
        #expect(pad["Solder mask"]?.value == "Manual" && pad["Solder expansion"]?.value == "4 mil" && pad["Paste mask"]?.editable == true
                && pad["Solder from hole edge"]?.editable == true && pad["Fabrication test point top"]?.value == "No" && pad["Tented top"]?.editable == true)
        let child = try fields("Via(2)", document)
        #expect(child["Top expansion"]?.value == "3 mil" && child["Bottom expansion"]?.value == "1 mil" && child["Tented bottom"]?.value == "Yes"
                && child["Fabrication test point bottom"]?.editable == true && child["Locked"]?.editable == true && child["X"]?.reason?.contains("component U1") == true)
        // A record without the mask fields has no mode to edit; its flags still are.
        let short = try fields("Via(0)", try await open())
        #expect(short["Solder mask"] == nil && short["Top expansion"] == nil && short["Tented top"]?.editable == true)

        let manual = try edit("Pad(1)", ["Tented top": "Yes", "Fabrication test point bottom": "Yes", "Solder expansion": "5mil", "Paste mask": "Manual", "Solder from hole edge": "Yes"], document)
        let pasted = try edit("Pad(1)", ["Paste expansion": "-2mil", "Solder mask": "Rule"], manual)
        let row = try #require(try await reopen(pasted).pads[PadID(d, 1)!])
        #expect(row.header.flags & 0x1E0 == 0x120 && row.mask.map { [$0.solder, Int64($0.solderMode), $0.paste, Int64($0.pasteMode)] } == [50_000, 0, -20_000, 2] && row.mask?.fromHole == true)
        let via = try edit("Via(0)", ["Top expansion": "2.5mil", "Bottom expansion": "0.5mil", "Fabrication test point top": "Yes", "Solder from hole edge": "Yes"], document)
        let viaRow = try #require(try await reopen(via).vias[ViaID(d, 0)!])
        #expect(viaRow.mask.map { [$0.solder, $0.bottomSolder ?? 0] } == [25_000, 5_000] && viaRow.header.flags & 0x80 != 0 && viaRow.mask?.fromHole == true)
        #expect(try await reopen(try edit("Via(2)", ["Tented top": "Yes", "Top expansion": "4mil"], document)).vias[ViaID(d, 2)!]?.mask?.solder == 40_000)

        // Manual -> Rule writes mode 0 (cache invalid) and keeps the value; Rule(0) -> Manual -> Rule round trips; one edit sets mode and value.
        let rule = try edit("Pad(1)", ["Solder mask": "Rule"], document)
        let ruleRow = try #require(try await reopen(rule).pads[PadID(d, 1)!]?.mask)
        #expect(ruleRow.solderMode == 0 && ruleRow.solder == 40_000)
        let again = try edit("Pad(1)", ["Solder mask": "Manual", "Solder expansion": "6mil"], rule)
        #expect(try await reopen(again).pads[PadID(d, 1)!]?.mask.map { [Int64($0.solderMode), $0.solder] } == [2, 60_000])
        #expect(try await reopen(try edit("Pad(1)", ["Solder mask": "Rule"], again)).pads[PadID(d, 1)!]?.mask?.solderMode == 0)
        let viaRule = try edit("Via(2)", ["Solder mask": "Rule"], document)
        #expect(try await reopen(viaRule).vias[ViaID(d, 2)!]?.mask?.solderMode == 0)
        #expect(refusal("Pad(1)", ["Solder mask": "Rule", "Solder expansion": "6mil"], document).contains("read-only"))
        // Mode and value together when the Rule record lists no expansion key yet (via solder, through-hole pad paste); an unknown key still refuses.
        let viaBoth = try edit("Via(0)", ["Solder mask": "Manual", "Top expansion": "3mil"], try edit("Via(0)", ["Solder mask": "Rule"], document))
        #expect(try await reopen(viaBoth).vias[ViaID(d, 0)!]?.mask.map { [Int64($0.solderMode), $0.solder] } == [2, 30_000])
        let padPaste = try edit("Pad(1)", ["Paste mask": "Manual", "Paste expansion": "-3mil"], document)
        #expect(try await reopen(padPaste).pads[PadID(d, 1)!]?.mask.map { [Int64($0.pasteMode), $0.paste] } == [2, -30_000])
        #expect(refusal("Via(0)", ["Solder mask": "Manual", "Bogus": "1"], document).contains("not a property"))
        var viaMasked = document
        viaMasked.board.primitiveMasks["Via"] = [0: try #require(document.board.primitiveMasks["Track"]?[4])]
        #expect(refusal("Via(0)", ["Tented top": "Yes"], viaMasked).contains("saved solder or paste mask entry"))

        // Refusals: the custom-shape sentinel, a locked pad, a component's via geometry, a component locking its primitives.
        #expect(refusal("Pad(1)", ["Solder expansion": "-99999mil"], document).contains("custom mask shapes"))
        let locked = try edit("Pad(1)", ["Locked": "Yes"], document)
        #expect(refusal("Pad(1)", ["Tented top": "Yes"], locked).contains("Locked: unlock it first"))
        #expect(refusal("Via(2)", ["X": "310"], document).contains("component U1"))
        var held = document, u1 = try #require(held.board.components[ComponentID(d, 0)!])
        u1.primitivesLocked = true
        try held.board.components.update(ComponentID(d, 0)!, to: u1)
        #expect(refusal("Via(2)", ["Tented top": "Yes"], held).contains("unlock the component first"))

        // A flip swaps them: Pad(0) tent / test point top -> bottom, Via(2) top 3 mil / bottom 1 mil swapped.
        let flipped = try await reopen(try edit("Component(0)", ["Layer": "Bottom Layer"], document))
        #expect(flipped.pads[PadID(d, 0)!]?.header.flags == 0x14C && flipped.vias[ViaID(d, 2)!]?.mask?.solder == 10_000)

        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Mask.PcbDoc")
        try original.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let board = await editor.current.document.board
        _ = try await editor.apply([.primitive(PcbPrimitiveEdit(try ref("Via(0)", board), ["Tented bottom": "Yes", "Solder mask": "Rule"], locale: posix))], base: await editor.current.token)
        let copy = folder.appending(path: "Edited.PcbDoc")
        try await editor.save(to: copy)
        let saved = try await PcbDocument(data: Data(contentsOf: copy)).board
        #expect(saved.vias[ViaID(saved.document, 0)!].map { $0.header.flags & 0x40 != 0 && $0.mask?.solderMode != 2 } == true)
        _ = try await editor.undo()
        #expect(await !editor.state().dirty)
        let undone = folder.appending(path: "Undone.PcbDoc")
        try await editor.save(to: undone)
        #expect(try Data(contentsOf: undone) == original)
        await project.close()
    }

    /// Pad, text and component edits as transactions of one session: saved together, then undone to the opened bytes.
    @Test func padTextAndComponentEditsUndoToClean() async throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Clean.PcbDoc"), original = PcbPrimitiveFixture.board(clean: true)
        try original.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let board = await editor.current.document.board
        for (text, values) in [("Pad(1)", ["Size X": "45mil"]), ("PcbText(2)", ["Text": "WORLD"]), ("Component(0)", ["X": "1010", "Show name": "No"])] {
            _ = try await editor.apply([.primitive(PcbPrimitiveEdit(try ref(text, board), values, locale: posix))], base: await editor.current.token)
        }
        let copy = folder.appending(path: "Edited.PcbDoc")
        try await editor.save(to: copy)
        let saved = try await PcbDocument(data: Data(contentsOf: copy)).board, d = saved.document
        #expect(saved.pads[PadID(d, 1)!]?.top.sizeX == 450_000 && saved.texts[TextID(d, 2)!]?.text == "WORLD")
        #expect(saved.components[ComponentID(d, 0)!]?.x == 10_100_000 && saved.components[ComponentID(d, 0)!]?.nameVisible == false && saved.pads[PadID(d, 0)!]?.x == 1_100_000)
        for _ in 0..<3 { _ = try await editor.undo() }
        #expect(await !editor.state().dirty)
        let undone = folder.appending(path: "Undone.PcbDoc")
        try await editor.save(to: undone)
        #expect(try Data(contentsOf: undone) == original)
        await project.close()
    }

    /// A transaction straight on the public `ProjectSession.pcb(at:)` session (headless scripts) runs the commands' writer check:
    /// an edit the writer cannot save is refused, as `PcbEdit` and as a bare `PcbPrimitiveEdit`, and nothing is published.
    @Test func directSessionTransactionRefusesUnsaveableEdits() async throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbPrimitiveFixture.write(in: folder)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let session = try await project.pcb(at: file.path)
        let opened = await session.current, board = opened.document.board
        let outside = PcbPrimitiveEdit(try ref("Track(0)", board), ["Start X": "300000mil"], locale: posix)
        let text = PcbPrimitiveEdit(try ref("PcbText(2)", board), ["Text": "HELLO\u{2192}"], locale: posix)
        func refused(_ transaction: Transaction<PcbDocument>) async {
            do { _ = try await session.apply(transaction); Issue.record("applied \(transaction.label)") }
            catch { #expect(String(describing: error).hasPrefix(#"refused(reason: "The PCB writer cannot save this edit: "#), "\(error)") }
            let current = await session.current
            #expect(current.token == opened.token && current.document.sameEdits(as: opened.document) && !current.document.primitivesEdited)
        }
        await refused(Transaction("Edit", base: opened.token, commands: [PcbEdit.primitive(outside)]))
        await refused(Transaction("Edit", base: opened.token, commands: [outside]))
        await refused(Transaction("Edit", base: opened.token, commands: [text]))
        await project.close()
    }

    /// `PcbEdit.delta` (contracts C7, a canvas move): a moved free track applies, saves and reopens moved; an added row applies too
    /// (1f) and the change set names it.
    @Test func deltaMovesChangedRowsAndAddsRows() async throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Board.PcbDoc")
        try PcbPrimitiveFixture.board(headers: true).write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let opened = await editor.current, board = opened.document.board
        var track = try #require(board.tracks[TrackID(board.document, 0)!])
        track.startX += 10_000; track.endX += 10_000; track.startY += 20_000; track.endY += 20_000
        _ = try await editor.apply([PcbEdit.delta(BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(track)]))], base: opened.token, label: "Move")
        try await editor.save()
        let saved = try await PcbDocument(data: Data(contentsOf: file)).board
        #expect(saved.tracks[TrackID(saved.document, 0)!].map { [$0.startX, $0.startY, $0.endX, $0.endY] } == [track.startX, track.startY, track.endX, track.endY])
        let edited = await editor.current.token
        let added = try await editor.apply([PcbEdit.delta(BoardDelta(added: [.init(.track(track), like: PrimitiveRef(.tracks, 0))]))], base: edited, label: "Add")
        #expect(added.changes.added.map { "\($0.kind)(\($0.slot))" } == ["tracks(8)"] && added.changes.removed.isEmpty && added.changes.changed.isEmpty)
        #expect(await editor.current.token != edited)
        #expect(await editor.board().tracks.isLive(8))
        await project.close()
    }

    private func gap(_ board: Board) -> String? { board.rules.rules.first { $0.name == "Clearance" }?.native.first { $0.key == "GAP" }?.value }

    /// Undo to clean, base-version conflict, and rule plus primitive edits in one unsaved session (both orders), then saved in place
    /// and edited again: every save carries all edits.
    @Test func sessionUndoConflictAndCombinedSaves() async throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbPrimitiveFixture.write(in: folder), original = try Data(contentsOf: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let opened = await editor.current, board = opened.document.board
        func width(_ text: String) throws -> PcbEdit { .primitive(PcbPrimitiveEdit(try ref("Track(0)", board), ["Width": text], locale: posix)) }
        let clearance = PcbConstraintEdit.RuleRef(try #require(board.rules.rules.first { $0.name == "Clearance" }))
        func rule(_ text: String) -> PcbEdit { .constraints([.ruleValue(rule: clearance, key: "GAP", value: text)]) }
        func reopened(_ url: URL) async throws -> Board { try await PcbDocument(data: Data(contentsOf: url)).board }
        func trackWidth(_ b: Board) -> Int64? { b.tracks[TrackID(b.document, 0)!]?.width }
        _ = try await editor.apply([try width("20mil")], base: opened.token, label: "Width")
        #expect(await editor.state().dirty)
        await #expect(throws: CommandError.self) { try await editor.apply([try width("20mil")], base: opened.token) }
        // The writer's refusal holds in the publication check, with the Properties text; nothing is published.
        let outside = PcbEdit.primitive(PcbPrimitiveEdit(try ref("Track(0)", board), ["Start X": "300000mil"], locale: posix)), edited = await editor.current.token
        do { _ = try await editor.apply([outside], base: edited); Issue.record("applied") }
        catch { #expect(String(describing: error).hasPrefix(#"refused(reason: "The PCB writer cannot save this edit: "#), "\(error)") }
        #expect(await editor.current.token == edited)
        _ = try await editor.undo()
        #expect(await !editor.state().dirty)
        let undone = folder.appending(path: "Undone.PcbDoc")
        try await editor.save(to: undone)
        #expect(try Data(contentsOf: undone) == original)
        for (first, second, name) in [(try width("20mil"), rule("12mil"), "TrackRule"), (rule("12mil"), try width("20mil"), "RuleTrack")] {
            _ = try await editor.apply([first], base: await editor.current.token)
            _ = try await editor.apply([second], base: await editor.current.token)
            let copy = folder.appending(path: name + ".PcbDoc")
            try await editor.save(to: copy)
            let saved = try await reopened(copy)
            #expect(trackWidth(saved) == 200_000 && gap(saved) == "12mil", "\(name)")
            _ = try await editor.undo(); _ = try await editor.undo()
        }
        #expect(await !editor.state().dirty)
        _ = try await editor.apply([rule("13mil")], base: await editor.current.token)
        try await editor.save()
        _ = try await editor.apply([try width("25mil")], base: await editor.current.token)
        try await editor.save()
        let saved = try await reopened(file)
        #expect(trackWidth(saved) == 250_000 && gap(saved) == "13mil")
        await project.close()
    }
}

/// Pcb-properties P4: a free region's outline (`PcbPrimitiveEdit` key `Outline`), its refusals and the editing session.
extension PcbPropertiesTests {
    private var regionData: Data { PcbPrimitiveFixture.board(streams: PcbPrimitiveFixture.regions()) }

    @Test func regionOutlineFieldsAndRefusals() async throws {
        let document = try await open(regionData)
        let free = try fields("Region(0)", document)
        #expect(free["Outline"]?.editable == true && free["Outline"]?.value == "0, 0; 100, 0; 100, 100; 0, 100 mil")
        #expect(free["Layer"]?.editable == false && free["Holes"]?.editable == false)
        #expect(try fields("Region(1)", document)["Outline"]?.value == "200, 2000 arc 300, 2000 cw; 300, 2100; 300, 2000 mil")
        let reasons: [UInt32: String] = [2: "Part of a polygon pour", 3: "Part of component U1", 4: "Locked", 5: "board cutout", 6: "custom shape of a pad",
                                         7: "teardrop", 8: "saved as text differs", 9: "two saved outlines differ", 11: "Part of a union"]
        for (slot, reason) in reasons {
            let field = try fields("Region(\(slot))", document)["Outline"]
            #expect(field?.editable == false && field?.reason?.contains(reason) == true, "\(slot)")
            #expect(refusal("Region(\(slot))", ["Outline": "0, 0; 1, 0; 1, 1 mil"], document).contains(reason), "\(slot)")
        }
        let plainOnly = try await open(PcbPrimitiveFixture.board(streams: PcbPrimitiveFixture.regions(shape: false)))
        #expect(try fields("Region(10)", plainOnly)["Outline"]?.reason == "Its outline has fractional coordinates, kept as stored")
        #expect(refusal("Region(0)", ["Outline": "0, 0 arc 50, 0; 100, 0; 100, 100 mil"], plainOnly).contains("arcs cannot be saved"))
        for (text, message) in [("0, 0; 1, 0 mil", "at least 3"), ("0, 0; 0, 0; 1, 1 mil", "repeats"), ("0, 0 arc 0, 0; 1, 0; 1, 1 mil", "zero radius"),
                                ("0, 0 arc 1, 0; 5, 0; 1, 1 mil", "does not end on its circle"), ("0, 0; 300000, 0; 1, 1 mil", "coordinate range"), ("0, 0; 1; 1, 1", "use x, y")] {
            #expect(refusal("Region(0)", ["Outline": text], document).contains(message), "\(text)")
        }
        #expect(refusal("Region(0)", ["Holes": "0, 0; 1, 0; 1, 1 mil"], document).contains("read-only"))
        // The listed text sets nothing; mm reads back to the same ticks.
        #expect(try edit("Region(0)", ["Outline": free["Outline"]!.value], document).board.contours.count == document.board.contours.count)
        let mm = try #require(PcbProperties.fields(PrimitiveRef(.regions, 1), in: document, unit: .mm, locale: posix)?.first { $0.key == "Outline" }?.value)
        #expect(try PcbPrimitiveEdit(ref("Region(1)", document.board), ["Outline": mm], unit: .mm, locale: posix).apply(to: document).board.contours.count == document.board.contours.count)
    }

    /// An outline edit saves through the editing session; set back to the opened outline it is clean, and it undoes to the opened bytes.
    @Test func regionOutlineSavesAndUndoesToClean() async throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Regions.PcbDoc")
        try regionData.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let opened = await editor.current, region = try ref("Region(0)", opened.document.board)
        let original = try #require(try fields("Region(0)", opened.document)["Outline"]?.value)
        let edited = "0, 0; 100, 0 arc 100, 50 cw; 100, 100; 0, 100 mil"
        _ = try await editor.apply([.primitive(PcbPrimitiveEdit(region, ["Outline": edited], locale: posix))], base: opened.token, label: "Outline")
        let document = await editor.current.document
        #expect(try fields("Region(0)", document)["Outline"]?.value == edited)
        let saved = try await reopen(document)
        #expect(saved.regionOutline(0) == document.board.regionOutline(0))
        #expect(await editor.state().dirty)
        let token = await editor.current.token
        _ = try await editor.apply([.primitive(PcbPrimitiveEdit(region, ["Outline": original], locale: posix))], base: token, label: "Outline")
        #expect(await !editor.state().dirty)
        _ = try await editor.undo()
        #expect(await editor.state().dirty)
        _ = try await editor.undo()
        #expect(await !editor.state().dirty)
        let undone = folder.appending(path: "Undone.PcbDoc")
        try await editor.save(to: undone)
        #expect(try Data(contentsOf: undone) == regionData)
        await project.close()
    }

    /// A displayed arc whose end is more than a tick off its circle is a no-op when submitted unchanged (not rejected).
    @Test func regionOutlineUnchangedIsNoOpEvenWithOffCircleArc() async throws {
        func le(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
        var streams = PcbPrimitiveFixture.regions()
        let find = [1] .map { UInt8($0) } + le(2_000_000) + le(20_000_000) + le(3_000_000)
        let i = try #require(streams.firstIndex { $0.path == "ShapeBasedRegions6/Data" })
        // The vertex and its closing copy.
        for at in streams[i].bytes.indices where at + find.count <= streams[i].bytes.count && Array(streams[i].bytes[at..<at + find.count]) == find {
            streams[i].bytes.replaceSubrange(at + 9..<at + 13, with: le(3_000_100))
        }
        let document = try await open(PcbPrimitiveFixture.board(streams: streams))
        let shown = try #require(try fields("Region(1)", document)["Outline"]?.value)
        #expect(try edit("Region(1)", ["Outline": shown], document).board.contours.count == document.board.contours.count)
        #expect(refusal("Region(1)", ["Outline": "200, 2000 arc 300.01, 2000 cw; 300, 2100; 301, 2000 mil"], document).contains("does not end on its circle"))
        // Another edit first, then the opened (off-circle) outline set back: accepted, and the document is as opened.
        let moved = try edit("Region(1)", ["Outline": "200, 2000 arc 300, 2000 cw; 300, 2100; 290, 2000 mil"], document)
        let back = try edit("Region(1)", ["Outline": shown], moved)
        #expect(Board.sameOutline(try #require(back.board.regionOutline(1)), try #require(document.board.regionOutline(1))))
        #expect(PcbDocument.samePrimitives(back.board, document.board))
    }

    /// A displayed saved outline holding a coordinate beyond Int32 is a no-op when submitted unchanged; a radius beyond Int32 is refused.
    @Test func regionOutlineUnchangedOutOfRangeIsNoOp() async throws {
        func f64(_ v: Double) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: v.bitPattern >> (8 * UInt64($0))) } }
        var streams = PcbPrimitiveFixture.regions(shape: false)
        let i = try #require(streams.firstIndex { $0.path == "Regions6/Data" })
        let find = f64(0) + f64(1_000_000)
        let at = try #require(streams[i].bytes.indices.first { $0 + find.count <= streams[i].bytes.count && Array(streams[i].bytes[$0..<$0 + find.count]) == find })
        streams[i].bytes.replaceSubrange(at..<at + find.count, with: f64(0) + f64(3_000_000_000))
        let document = try await open(PcbPrimitiveFixture.board(streams: streams))
        let shown = try #require(try fields("Region(0)", document)["Outline"]?.value)
        #expect(shown.contains("300000"))
        #expect(try edit("Region(0)", ["Outline": shown], document).board.contours.count == document.board.contours.count)
        let clean = try await open(regionData)
        #expect(refusal("Region(0)", ["Outline": "200000, 200000 arc -200000, -200000; 200000, -200000; 0, 0 mil"], clean).contains("radius outside the PCB coordinate range"))
    }

    /// P6: a dimension's fields by record slot, a locked record's all read-only (writable ones "Locked", the others with their
    /// reason); an undecoded kind lists Kind and Layer with its reason; the selection bar's info names kind, layer, value and direction.
    @Test func dimensionFieldsAndInfo() async throws {
        let fixture = StackFixture()
        let document = try await open(fixture.data(fixture.boardText, dimensions: StackFixture.dimensions))
        let board = document.board
        let linear = try #require(PcbProperties.fields(try ref("Dimension(1)", board), in: document, unit: .mil, locale: posix))
        #expect(linear.map(\.key) == ["Kind", "Locked", "Layer", "From X", "From Y", "To X", "To Y", "Rotation", "Measured", "Units", "Format", "Precision",
                                       "Prefix", "Suffix", "Font", "Text height", "Text width", "Text position", "Text gap", "Line width", "Arrow position",
                                       "Arrow size", "Arrow length", "Arrow line width", "Extension offset", "Extension line width", "Extension pick gap"])
        let f = Dictionary(linear.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        #expect(linear.allSatisfy { field in
            !field.editable && field.reason == (field.key == "Measured" ? nil : PcbProperties.dimensionReadOnly[field.key] ?? "Locked: Swiftium does not unlock dimensions yet")
        })
        #expect(f["Kind"]?.value == "Linear Dimension" && f["Locked"]?.value == "Yes" && f["Measured"]?.value == "25.41MM")
        #expect(f["To Y"]?.value == "1000.5 mil" && f["To Y"]?.comparison == "10005000" && f["Rotation"]?.value == "90°")
        #expect(f["Units"]?.value == "Millimeters" && f["Precision"]?.value == "2" && f["Suffix"]?.value == "MM" && f["Font"]?.value == "Stroke")
        #expect(f["Text height"]?.value == "60 mil" && f["Arrow position"]?.value == "Inside" && f["Extension pick gap"]?.value == "10 mil")
        let radial = try #require(PcbProperties.fields(try ref("Dimension(0)", board), in: document, unit: .mil, locale: posix))
        #expect(radial.map(\.key) == ["Kind", "Layer"] && radial.allSatisfy { $0.reason == "Swiftium does not decode this dimension kind" })
        #expect(PcbProperties.fields(try ref("Dimension(2)", board), in: document, unit: .mil, locale: posix) == nil)
        let info = try #require(ObjectInfo.pcb(try ref("Dimension(1)", board), in: board, locale: posix, layerName: Board.standardLayerName))
        #expect(info.title == "Linear Dimension" && info.subtitle == "Mechanical 2 · 25.41MM · vertical")
        #expect(ObjectInfo.pcb(try ref("Dimension(0)", board), in: board, locale: posix, layerName: Board.standardLayerName)?.title == "Radial Dimension")
    }

    /// P6: the selection info of an undecoded record with huge opposite-sign reference points does not overflow (Int64 subtraction).
    @Test func dimensionInfoSurvivesExtremeReferences() throws {
        var board = Board()
        var v = PCBDimensionRecord.Values()
        v.kind = 1; v.references = [.init(x: Int64.min, y: Int64.min), .init(x: Int64.max, y: Int64.max)]
        board.dimensionRecords = [.init(slot: 0, prefix: 1, properties: [], values: v)]
        let info = try #require(ObjectInfo.pcbDimension(0, in: board, locale: posix, layerName: Board.standardLayerName))
        #expect(info.title == "Linear Dimension" && info.subtitle?.hasSuffix("45°") == true)
    }

    /// The fixture's linear record unlocked, with a TEXTX/TEXTY pair, and the same without TEXTWIDTH.
    static let unlockedDimension = StackFixture.dimensions[1].replacingOccurrences(of: "|DIMENSIONLOCKED=TRUE", with: "|TEXTX=130mil|TEXTY=400mil")
    static let dimensionWithoutTextWidth = unlockedDimension.replacingOccurrences(of: "|TEXTWIDTH=6mil", with: "")

    /// P6 (pcb-editing `#dimensions`): `PcbPrimitiveEdit` sets a dimension's writable fields (several dimensions at once), redraws
    /// it and runs the writer check; read-only fields, locked records, undecoded kinds, absent keys and bad values refuse.
    @Test func dimensionEditsAndRefusals() async throws {
        let fixture = StackFixture()
        let document = try await open(fixture.data(fixture.boardText, dimensions: [StackFixture.dimensions[0], Self.unlockedDimension, Self.dimensionWithoutTextWidth]))
        let f = try #require(PcbProperties.fields(try ref("Dimension(1)", document.board), in: document, unit: .mil, locale: posix))
        #expect(Set(f.filter(\.editable).map(\.key)) == Set(PcbProperties.dimensionWritable.keys))
        #expect(f.first { $0.key == "To X" }?.reason == PcbProperties.dimensionSpan && f.first { $0.key == "Locked" }?.reason == PcbProperties.dimensionLikely)
        var edited = try edit("Dimension(1)", ["Units": "Mils", "Suffix": " mil", "Text height": "70", "Arrow position": "Outside"], document)
        var record = edited.board.dimensionRecords[1]
        #expect(record.values.unit == "Mils" && record.values.suffix == " mil" && record.values.textHeight == 700_000 && record.values.arrowPosition == "Outside")
        #expect(edited.board.dimension(slot: 1)?.text == "1000.50 mil" && edited.board.dimension(slot: 1)?.textHeight == 700_000)
        // The shown value set back is no change; a move shifts every coordinate key by the From X delta.
        let shown = try #require(f.first { $0.key == "Units" }?.value)
        #expect(try edit("Dimension(1)", ["Units": shown], document).board.dimensionRecords == document.board.dimensionRecords)
        edited = try PcbPrimitiveEdit([try ref("Dimension(1)", document.board), try ref("Dimension(2)", document.board)], ["From X": "10.5", "From Y": "-5"], unit: .mil, locale: posix).apply(to: document)
        for slot in [1, 2] {
            record = edited.board.dimensionRecords[slot]
            #expect(record.values.references == [.init(x: 105_000, y: -50_000), .init(x: 105_000, y: 9_955_000)])
            #expect(record.values.text == .init(x: 1_405_000, y: 3_950_000) && record.properties.first { $0.key == "TEXTX" }.map { $0.value } == Array("140.5mil".utf8))
        }
        #expect(edited.board.dimension(slot: 1)?.textPosition == .init(x: 1_405_000, y: 3_950_000))
        edited = try edit("Dimension(1)", ["Layer": "Top Overlay"], document)
        #expect(edited.board.dimension(slot: 1)?.layer == PcbLayer(0x0103_0006) && edited.board.dimensionRecords[1].properties.contains { $0.key == "DIMENSIONLAYER" && $0.value == Array("TOPOVERLAY".utf8) })
        // Refusals.
        #expect(refusal("Dimension(1)", ["To X": "5"], document).contains(PcbProperties.dimensionSpan))
        #expect(refusal("Dimension(1)", ["Locked": "No"], document).contains("read-only"))
        #expect(refusal("Dimension(1)", ["Precision": "9"], document).contains("0 to 8"))
        #expect(refusal("Dimension(1)", ["Text height": "0"], document).contains("positive length"))
        #expect(refusal("Dimension(1)", ["Arrow line width": "0"], document) == "applied")
        #expect(refusal("Dimension(1)", ["Units": "Feet"], document).contains("choose"))
        #expect(refusal("Dimension(1)", ["Prefix": "a|b"], document).contains("cannot save"))
        #expect(refusal("Dimension(1)", ["Nope": "1"], document).contains("not a property"))
        #expect(refusal("Dimension(2)", ["Text width": "5"], document).contains("stores no TEXTWIDTH"))
        #expect(refusal("Dimension(0)", ["Layer": "Top Overlay"], document).contains("does not decode"))
        #expect(throws: (any Error).self) { _ = try PcbPrimitiveEdit([try ref("Dimension(1)", document.board), .component(ComponentID(document.board.document, 0)!)], ["Units": "Mils"], locale: posix).apply(to: document) }
        let locked = try await open(fixture.data(fixture.boardText, dimensions: StackFixture.dimensions))
        #expect(refusal("Dimension(1)", ["Units": "Mils"], locked).contains("Locked"))
    }

    /// P6: a radial dimension's reference point is pinned to its arc's centre: From X/Y are read-only with the reason.
    @Test func radialDimensionCannotBeMoved() async throws {
        let fixture = StackFixture()
        var document = try await open(fixture.data(fixture.boardText, dimensions: [StackFixture.dimensions[0], Self.unlockedDimension]))
        document.board.dimensionRecords[1].values.kind = 10
        let f = try #require(PcbProperties.fields(try ref("Dimension(1)", document.board), in: document, unit: .mil, locale: posix))
        for key in ["From X", "From Y"] {
            let field = try #require(f.first { $0.key == key })
            #expect(!field.editable && field.reason?.contains("arc's centre") == true)
        }
        #expect(f.first { $0.key == "Units" }?.editable == true)
        #expect(refusal("Dimension(1)", ["From X": "5"], document).contains("pinned to its arc"))
    }

    /// P6: a dimension edit saves through the editing session (reopened with the edited record), undoes to clean and the opened
    /// bytes, and redoes.
    @Test func dimensionEditSavesUndoesAndRedoes() async throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fixture = StackFixture()
        let file = folder.appending(path: "Dimensions.PcbDoc"), original = fixture.data(fixture.boardText, dimensions: [StackFixture.dimensions[0], Self.unlockedDimension])
        try original.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let board = await editor.current.document.board
        _ = try await editor.apply([.primitive(PcbPrimitiveEdit(try ref("Dimension(1)", board), ["Units": "Mils", "From X": "20"], locale: posix))], base: await editor.current.token)
        #expect(await editor.state().dirty)
        let copy = folder.appending(path: "Edited.PcbDoc")
        try await editor.save(to: copy)
        let reopened = try await PcbDocument(data: Data(contentsOf: copy)).board
        #expect(reopened.dimensionRecords[1].values.unit == "Mils" && reopened.dimensionRecords[1].values.references.first == .init(x: 200_000, y: 0))
        #expect(reopened.dimension(slot: 1)?.text == "1000.50MM" && reopened.dimensionRecords[0] == board.dimensionRecords[0])
        _ = try await editor.undo()
        #expect(await !editor.state().dirty)
        let undone = folder.appending(path: "Undone.PcbDoc")
        try await editor.save(to: undone)
        #expect(try Data(contentsOf: undone) == original)
        _ = try await editor.redo()
        #expect(await editor.state().dirty)
        #expect(await editor.current.document.board.dimension(slot: 1)?.text == "1000.50MM")
        await project.close()
    }
}
