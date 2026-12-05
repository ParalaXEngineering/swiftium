import AltiumContainer
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import AltiumFormats

private func little(_ value: Int, _ count: Int = 4) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
private func prop(_ text: String) -> [UInt8] { little(text.utf8.count + 1) + Array(text.utf8) + [0] }
private func testDocument() async throws -> PcbDocument {
    let header = [UInt8(1)] + little(12,2) + little(65535,2) + little(65535,2) + little(0,2) + little(-1)
    let payload = header + [10,20,30,40,50].flatMap { little($0) } + [0xAB, 0xCD]
    return try await PcbDocument(data: Data(TestCFB([
        ("Tracks6/Data", [4] + little(payload.count) + payload),
        ("Components6/Data", prop("|X=100.0000mil|Y=200.0000mil|SOURCEDESIGNATOR=C1|MYSTERY=42")),
        ("Board6/Data", prop("|LAYER1NAME=Top")), ("Unknown/Data", [1,2,3,4,5]),
    ]).bytes))
}

@Test func planePullbackMetadataDecodesPreservesAndRefusesEdits() async throws {
    var document = try await PcbDocument(data: Data(TestCFB([("Board6/Data", prop("|LAYER1NAME=Top|LAYER1NEXT=39|LAYER39NAME=Plane|LAYER39NEXT=32|LAYER32NAME=Bottom|PLANE1PULLBACK=3.937mil|PLANE1PULLBACK.LAYER=PLANE1"))]).bytes))
    let original = document.source.container.data
    let id = try #require(document.board.layers.ids.first { document.board.layers[$0]?.layer == PcbLayer(0x01010001) })
    var row = document.board.layers[id]!
    #expect(row.planePullback == 39_370)
    #expect(try document.preservingData() == original)
    row.planePullback = 0; try document.board.layers.update(id, to: row)
    #expect(throws: PcbWriteError.self) { try document.preservingData() }
    #expect(document.source.container.data == original)
}

@Test func typedTrackMutationChangesOnlySpecBytes() async throws {
    var document = try await testDocument()
    let original = document.source.container.data
    #expect(try document.preservingData() == original)
    let id = document.board.tracks.ids.first(where: { _ in true })!
    var track = document.board.tracks[id]!
    track.startX = -123
    try document.board.tracks.update(id, to: track)
    let saved = try CompoundFile(data: document.preservingData())
    var expected = document.source.container.bytes(of: document.source.container.stream("Tracks6/Data")!).withUnsafeBytes { Data($0) }
    // five framing bytes, then start X at payload offset 13.
    expected.replaceSubrange(18..<22, with: little(-123))
    #expect(saved.bytes(of: saved.stream("Tracks6/Data")!) == expected)
    #expect(saved.bytes(of: saved.stream("Unknown/Data")!) == Data([1,2,3,4,5]))
    let reopened = try await PcbDocument(data: saved.data)
    #expect(reopened.board.tracks[reopened.board.tracks.ids.first(where: { _ in true })!]!.startX == -123)
}

/// DF-224: the writer encodes only the tables an edit changed; an untouched table keeps its source bytes. A fill whose stored
/// rotation is NaN refuses the encoder (the full exclusions pass throws): a track edit still saves and verifies with the fill
/// bytes as opened, and an edit of the fill itself still refuses.
@Test func untouchedTablesAreNotEncoded() async throws {
    let header = [UInt8(1)] + little(12,2) + little(65535,2) + little(65535,2) + little(65535,2) + little(-1)
    let track = header + [10,20,30,40,50].flatMap { little($0) }
    let fill = header + [10,20,30,40].flatMap { little($0) } + withUnsafeBytes(of: Double.nan.bitPattern.littleEndian, Array.init) + [UInt8](repeating: 0, count: 5)
    var document = try await PcbDocument(data: Data(TestCFB([
        ("Tracks6/Data", [4] + little(track.count) + track), ("Fills6/Data", [6] + little(fill.count) + fill),
        ("Board6/Data", prop("|LAYER1NAME=Top")),
    ]).bytes))
    let source = document.source.container
    #expect(throws: PcbWriteError.self) { try document.preservingEncodingExclusions() }
    #expect(try document.preservingData() == source.data)
    var edited = document
    let trackID = try #require(document.board.tracks.ids.first(where: { _ in true }))
    var row = document.board.tracks[trackID]!
    row.width = 60; try edited.board.tracks.update(trackID, to: row)
    let bytes = try edited.preservingData()
    try edited.verifyPreservedStreams(bytes)
    let saved = try CompoundFile(data: bytes)
    #expect(saved.bytes(of: saved.stream("Fills6/Data")!) == source.bytes(of: source.stream("Fills6/Data")!))
    #expect(saved.bytes(of: saved.stream("Tracks6/Data")!) != source.bytes(of: source.stream("Tracks6/Data")!))
    let fillID = try #require(document.board.fills.ids.first(where: { _ in true }))
    var fillRow = document.board.fills[fillID]!
    fillRow.x1 = 11; try document.board.fills.update(fillID, to: fillRow)
    #expect(throws: PcbWriteError.self) { try document.preservingData() }
}

/// DF-224, DF-1484: a component move encodes its changed rows only, as any edit: the untouched NaN fill no longer refuses the move
/// (at apply, which runs the save) and keeps its opened bytes.
@Test func componentMovesSkipUntouchedTables() async throws {
    let free = [UInt8(1)] + little(12,2) + little(65535,2) + little(65535,2) + little(65535,2) + little(-1)
    let owned = [UInt8(1)] + little(12,2) + little(65535,2) + little(65535,2) + little(0,2) + little(-1)
    let track = owned + [10,20,30,40,50].flatMap { little($0) }
    let fill = free + [10,20,30,40].flatMap { little($0) } + withUnsafeBytes(of: Double.nan.bitPattern.littleEndian, Array.init) + [UInt8](repeating: 0, count: 5)
    let document = try await PcbDocument(data: Data(TestCFB([
        ("Tracks6/Data", [4] + little(track.count) + track), ("Fills6/Data", [6] + little(fill.count) + fill),
        ("Components6/Data", prop("|X=100.0000mil|Y=200.0000mil|SOURCEDESIGNATOR=C1")), ("Board6/Data", prop("|LAYER1NAME=Top")),
    ]).bytes))
    let id = try #require(document.board.components.ids.first(where: { _ in true }))
    let moved = try MoveComponent(component: id, deltaX: 10, deltaY: -20).apply(to: document)
    let saved = try CompoundFile(data: moved.verifiedPreservingData()), source = document.source.container
    #expect(saved.bytes(of: saved.stream("Fills6/Data")!) == source.bytes(of: source.stream("Fills6/Data")!))
}

@Test func moveIsAtomicAndRetainsOriginal() async throws {
    let document = try await testDocument()
    let id = document.board.components.ids.first(where: { _ in true })!
    let moved = try MoveComponent(component: id, deltaX: 10, deltaY: -20).apply(to: document)
    #expect(moved.board.components[id]!.x == 1_000_010)
    #expect(moved.board.tracks[moved.board.tracks.ids.first(where: { _ in true })!]!.startX == 20)
    #expect(document.board.tracks[document.board.tracks.ids.first(where: { _ in true })!]!.startX == 10)
    #expect(try document.preservingData() == document.source.container.data)
    #expect(throws: CommandError.self) { try MoveComponent(component: id, deltaX: Int64.max, deltaY: 0).apply(to: document) }
    let reopened = try await PcbDocument(data: moved.preservingData())
    #expect(reopened.board.components[reopened.board.components.ids.first(where: { _ in true })!]!.x == 1_000_010)
}

/// C2 dirty state: a row added then deleted (a dead slot the opened board lacks), or added then undone (the older snapshot
/// published again), leaves the document clean; a row that stays added, or one removed from the opened board, is an edit.
@Test func addThenDeleteAndAddThenUndoAreClean() async throws {
    let opened = try await testDocument()
    var document = opened
    #expect(!document.primitivesEdited && document.sameEdits(as: opened))
    let first = try #require(document.board.tracks.ids.first(where: { _ in true })), row = try #require(document.board.tracks[first])
    let added = document.board.tracks.append(row)
    #expect(document.primitivesEdited && !document.sameEdits(as: opened), "an added row")
    try document.board.tracks.remove(added)
    #expect(!document.primitivesEdited && document.sameEdits(as: opened), "added then deleted")
    #expect(PcbDocument.samePrimitives(opened.board, document.board) && PcbDocument.samePrimitives(document.board, opened.board), "both directions")
    var undone = document
    undone.board = opened.board
    #expect(!undone.primitivesEdited, "added then undone")
    var deleted = opened
    try deleted.board.tracks.remove(first)
    #expect(deleted.primitivesEdited, "a removed row")
}

@Test func structuralAndUnsupportedEditsRefuse() async throws {
    var document = try await testDocument()
    let id = document.board.components.ids.first(where: { _ in true })!
    var component = document.board.components[id]!
    component.layer = PcbLayer(0x0100FFFF)
    try document.board.components.update(id, to: component)
    #expect(throws: PcbWriteError.self) { try document.preservingData() }
}

@Test func atomicSaveWritesVerifiedBytes() async throws {
    let document = try await testDocument()
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".PcbDoc")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data([0]).write(to: url)
    try await document.savePreserving(to: url)
    #expect(try Data(contentsOf: url) == document.source.container.data)
}

@Test func everyCorpusBinaryBoardReencodesExactly() async throws {
    let files = Corpus.files(under: Corpus.root.resolvingSymlinksInPath())
        .filter { $0.pathExtension.lowercased() == "pcbdoc" }
    var count = 0
    var excludedFields: [String: Int] = [:]
    for url in files {
        let data = try Data(contentsOf: url)
        guard ContainerKind(identifying: data.prefix(8)) == .cfb else { continue }
        let document = try await PcbDocument(data: data)
        var exclusions: [(path: String, range: Range<Int>)] = []
        #expect(try document.preservingData(exclusions: &exclusions) == data, "\(url.path)")
        for exclusion in exclusions {
            let stream = document.source.streams.first { $0.path == exclusion.path }!
            let field = stream.bytes.withUnsafeBytes { raw -> String in
                var keyStart = exclusion.range.lowerBound - 1
                while keyStart > 0, raw[keyStart - 1] != 124, raw[keyStart - 1] != 0 { keyStart -= 1 }
                return String(decoding: raw[keyStart..<exclusion.range.lowerBound - 1], as: UTF8.self)
            }.replacingOccurrences(of: "[0-9]+$", with: "", options: .regularExpression)
            excludedFields[exclusion.path + ":" + field, default: 0] += 1
        }
        count += 1
    }
    if count == 0 && !Corpus.qualifyingGates { try Test.cancel("G1b binary PCB corpus unavailable or empty") }
    #expect(count == 29) // Reduced corpus (2026-10-28): 28 board files plus a real board.
    print("G1b unchanged typed re-encode: \(count) binary PCB files byte-identical")
    print("G1b property tokens excluded from typed scope: \(excludedFields)")
}

@Test func corpusMovesPrepareThreeOwnerChecks() async throws {
    guard let destination = ProcessInfo.processInfo.environment["SWIFTIUM_G1B_OUTPUT"] else { return }
    let directory = URL(filePath: destination)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let files = Corpus.files(keys: [.fileSizeKey])
        .filter { $0.pathExtension.lowercased() == "pcbdoc" }
        .sorted { (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) ?? 0 < (try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) ?? 0 }
    var produced = 0
    for url in files where produced < 3 {
        guard (try? CompoundFile(contentsOf: url)) != nil else { continue }
        let document = try await PcbDocument(contentsOf: url)
        for id in document.board.components.ids {
            guard !document.board.components[id]!.designator.isEmpty,
                document.board.primitiveTables.contains(where: { (_, table) in
                    (0..<table.slotCount).contains(where: { table.isLive($0) && table.header.component[$0] == id.slot })
                }),
                let moved = try? MoveComponent(component: id, deltaX: 10_000, deltaY: 10_000).apply(to: document) else { continue }
            let output = directory.appendingPathComponent("\(produced + 1)-\(url.lastPathComponent)")
            try await moved.savePreserving(to: output)
            print("G1b owner check: source=\(url.path) component=\(document.board.components[id]!.designator) deltaTicks=10000,10000 output=\(output.path)")
            produced += 1
            break
        }
    }
    #expect(produced == 3)
}

private struct MutationCase: Sendable { let stream: String; let field: String; let offset: Int; let floating: Bool }
private let numericMutations: [MutationCase] = [
    MutationCase(stream: "Tracks6", field: "startX", offset: 13, floating: false),
    MutationCase(stream: "Tracks6", field: "startY", offset: 17, floating: false),
    MutationCase(stream: "Tracks6", field: "endX", offset: 21, floating: false),
    MutationCase(stream: "Tracks6", field: "endY", offset: 25, floating: false),
    MutationCase(stream: "Tracks6", field: "width", offset: 29, floating: false),
    MutationCase(stream: "Arcs6", field: "centerX", offset: 13, floating: false),
    MutationCase(stream: "Arcs6", field: "centerY", offset: 17, floating: false),
    MutationCase(stream: "Arcs6", field: "radius", offset: 21, floating: false),
    MutationCase(stream: "Arcs6", field: "width", offset: 41, floating: false),
    MutationCase(stream: "Arcs6", field: "startAngle", offset: 25, floating: true),
    MutationCase(stream: "Arcs6", field: "endAngle", offset: 33, floating: true),
    MutationCase(stream: "Vias6", field: "x", offset: 13, floating: false),
    MutationCase(stream: "Vias6", field: "y", offset: 17, floating: false),
    MutationCase(stream: "Vias6", field: "diameter", offset: 21, floating: false),
    MutationCase(stream: "Vias6", field: "holeSize", offset: 25, floating: false),
    MutationCase(stream: "Fills6", field: "x1", offset: 13, floating: false),
    MutationCase(stream: "Fills6", field: "y1", offset: 17, floating: false),
    MutationCase(stream: "Fills6", field: "x2", offset: 21, floating: false),
    MutationCase(stream: "Fills6", field: "y2", offset: 25, floating: false),
    MutationCase(stream: "Fills6", field: "rotation", offset: 29, floating: true),
    MutationCase(stream: "Texts6", field: "x", offset: 13, floating: false),
    MutationCase(stream: "Texts6", field: "y", offset: 17, floating: false),
    MutationCase(stream: "Texts6", field: "height", offset: 21, floating: false),
    MutationCase(stream: "Texts6", field: "strokeWidth", offset: 36, floating: false),
    MutationCase(stream: "Texts6", field: "rotation", offset: 27, floating: true),
    MutationCase(stream: "Pads6", field: "x", offset: 13, floating: false),
    MutationCase(stream: "Pads6", field: "y", offset: 17, floating: false),
    MutationCase(stream: "Pads6", field: "top.sizeX", offset: 21, floating: false),
    MutationCase(stream: "Pads6", field: "top.sizeY", offset: 25, floating: false),
    MutationCase(stream: "Pads6", field: "middle.sizeX", offset: 29, floating: false),
    MutationCase(stream: "Pads6", field: "middle.sizeY", offset: 33, floating: false),
    MutationCase(stream: "Pads6", field: "bottom.sizeX", offset: 37, floating: false),
    MutationCase(stream: "Pads6", field: "bottom.sizeY", offset: 41, floating: false),
    MutationCase(stream: "Pads6", field: "holeSize", offset: 45, floating: false),
    MutationCase(stream: "Pads6", field: "rotation", offset: 52, floating: true),
 ]

@Test(arguments: numericMutations)
private func eachSupportedScalarChangesOnlyExpectedBytes(_ test: MutationCase) async throws {
    var payload = [UInt8](repeating: 0, count: 128)
    payload.replaceSubrange(0..<13, with: [1] + little(12,2) + little(65535,2) + little(65535,2) + little(0,2) + little(-1))
    let type: UInt8
    switch test.stream { case "Tracks6": type=4; case "Arcs6": type=1; case "Vias6": type=3; case "Fills6": type=6; case "Pads6": type=2; default: type=5 }
    if type == 3 { payload[29]=1; payload[30]=32 }
    func block(_ bytes: [UInt8]) -> [UInt8] { little(bytes.count) + bytes }
    let record = type == 2 ? [type] + block([1,49]) + block([]) + block([]) + block([]) + block(payload) + block([])
        : [type] + block(payload) + (type == 5 ? block([0]) : [])
    var document = try await PcbDocument(data: Data(TestCFB([
        (test.stream + "/Data", record), ("Components6/Data", prop("|X=100.0000mil|Y=200.0000mil")),
        ("Board6/Data", prop("|LAYER1NAME=Top|LAYER32NAME=Bottom")),
    ]).bytes))
    switch test.stream {
    case "Tracks6":
        let id = document.board.tracks.ids.first(where: { _ in true })!
        var r = document.board.tracks[id]!
        switch test.field {
        case "startX": r.startX = 77
        case "startY": r.startY = 77
        case "endX": r.endX = 77
        case "endY": r.endY = 77
        case "width": r.width = 77
        default: Issue.record("unknown field")
        }
        try document.board.tracks.update(id, to: r)
    case "Arcs6":
        let id = document.board.arcs.ids.first(where: { _ in true })!
        var r = document.board.arcs[id]!
        switch test.field {
        case "centerX": r.centerX = 77
        case "centerY": r.centerY = 77
        case "radius": r.radius = 77
        case "width": r.width = 77
        case "startAngle": r.startAngle = 77
        case "endAngle": r.endAngle = 77
        default: Issue.record("unknown field")
        }
        try document.board.arcs.update(id, to: r)
    case "Vias6":
        let id = document.board.vias.ids.first(where: { _ in true })!
        var r = document.board.vias[id]!
        switch test.field {
        case "x": r.x = 77
        case "y": r.y = 77
        case "diameter": r.diameter = 77
        case "holeSize": r.holeSize = 77
        default: Issue.record("unknown field")
        }
        try document.board.vias.update(id, to: r)
    case "Fills6":
        let id = document.board.fills.ids.first(where: { _ in true })!
        var r = document.board.fills[id]!
        switch test.field {
        case "x1": r.x1 = 77
        case "y1": r.y1 = 77
        case "x2": r.x2 = 77
        case "y2": r.y2 = 77
        case "rotation": r.rotation = 77
        default: Issue.record("unknown field")
        }
        try document.board.fills.update(id, to: r)
    case "Texts6":
        let id = document.board.texts.ids.first(where: { _ in true })!
        var r = document.board.texts[id]!
        switch test.field {
        case "x": r.x = 77
        case "y": r.y = 77
        case "height": r.height = 77
        case "strokeWidth": r.strokeWidth = 77
        case "rotation": r.rotation = 77
        default: Issue.record("unknown field")
        }
        try document.board.texts.update(id, to: r)
    case "Pads6":
        let id = document.board.pads.ids.first(where: { _ in true })!
        var r = document.board.pads[id]!
        switch test.field {
        case "x": r.x = 77
        case "y": r.y = 77
        case "top.sizeX": r.top.sizeX = 77
        case "top.sizeY": r.top.sizeY = 77
        case "middle.sizeX": r.middle.sizeX = 77
        case "middle.sizeY": r.middle.sizeY = 77
        case "bottom.sizeX": r.bottom.sizeX = 77
        case "bottom.sizeY": r.bottom.sizeY = 77
        case "holeSize": r.holeSize = 77
        case "rotation": r.rotation = 77
        default: Issue.record("unknown field")
        }
        try document.board.pads.update(id, to: r)
    default: Issue.record("unknown table")
    }
    var expected = Data(record)
    let start = (type == 2 ? 23 : 5) + test.offset
    let bytes = test.floating ? little(Int(truncatingIfNeeded: Double(77).bitPattern),8) : little(77)
    expected.replaceSubrange(start..<start + bytes.count, with: bytes)
    let saved = try CompoundFile(data: document.preservingData())
    #expect(saved.bytes(of: saved.stream(test.stream + "/Data")!) == expected)
}

/// (Altium 26.1.1 2026-11-17): an opened via's diameter edit also writes its 32 per-layer lands (@75) where they held the
/// old diameter; Altium reads the lands, so a board with @21 alone changed reopened with the old 22 mil via.
@Test func viaDiameterEditWritesItsPerLayerLands() async throws {
    var payload = [UInt8](repeating: 0, count: 321)
    payload.replaceSubrange(0..<13, with: [1] + little(12,2) + little(65535,2) + little(65535,2) + little(0,2) + little(-1))
    payload.replaceSubrange(21..<29, with: little(220_000) + little(100_000))
    payload[29] = 1; payload[30] = 32
    for i in 0..<32 { payload.replaceSubrange(75 + 4 * i..<79 + 4 * i, with: little(220_000)) }
    var document = try await PcbDocument(data: Data(TestCFB([
        ("Vias6/Data", [3] + little(payload.count) + payload), ("Board6/Data", prop("|LAYER1NAME=Top|LAYER32NAME=Bottom")),
    ]).bytes))
    let id = document.board.vias.ids.first(where: { _ in true })!
    var via = document.board.vias[id]!
    via.diameter = 400_000
    try document.board.vias.update(id, to: via)
    let saved = try CompoundFile(data: document.preservingData())
    let bytes = [UInt8](saved.bytes(of: saved.stream("Vias6/Data")!))
    func int(_ at: Int) -> Int { Int(Int32(littleEndian: bytes[5 + at..<9 + at].withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })) }
    #expect(int(21) == 400_000 && (0..<32).allSatisfy { int(75 + 4 * $0) == 400_000 })
}

@Test func bodyTranslationUpdatesPlainShapeAndModelOrigins() async throws {
    let header = [UInt8(57)] + little(12,2) + little(65535,2) + little(65535,2) + little(0,2) + little(-1)
    let properties = prop("|MODEL.2D.X=100.0000mil|MODEL.2D.Y=200.0000mil|MODEL.SNAPCOUNT=0|MODEL.MODELTYPE=1")
    func double(_ value: Double) -> [UInt8] { little(Int(truncatingIfNeeded: value.bitPattern),8) }
    let prefix = header + [UInt8](repeating:0,count:5) + properties
    let points: [(Int,Int)] = [(1,2),(3,4),(5,6)]
    let plain = prefix + little(points.count) + points.flatMap { double(Double($0.0)) + double(Double($0.1)) }
    let shapedPoints = points + [points[0]]
    let shaped = prefix + little(points.count) + shapedPoints.flatMap { [UInt8(0)] + little($0.0) + little($0.1) + [UInt8](repeating:0,count:28) }
    let original = Data(TestCFB([
        ("Components6/Data", prop("|X=100.0000mil|Y=200.0000mil|SOURCEDESIGNATOR=U1")),
        ("ComponentBodies6/Data", [12] + little(plain.count) + plain),
        ("ShapeBasedComponentBodies6/Data", [12] + little(shaped.count) + shaped),
        ("Board6/Data", prop("|LAYER1NAME=Top|LAYER57NAME=Mechanical1")),
    ]).bytes)
    let document = try await PcbDocument(data: original)
    let id = document.board.components.ids.first(where: { _ in true })!
    let moved = try MoveComponent(component:id, deltaX:10_000, deltaY:20_000).apply(to:document)
    #expect(moved.preview3DParameters().bodies[0]?.placement?.xTicks == 1_010_000)
    #expect(moved.preview3DParameters().bodies[0]?.placement?.yTicks == 2_020_000)
    let file = try CompoundFile(data:moved.preservingData())
    let shapeBytes = file.bytes(of:file.stream("ShapeBasedComponentBodies6/Data")!).withUnsafeBytes { Data($0) }
    // framing 5, header/property prefix, count 4, vertex x at +1, y at +5.
    let at = 5 + prefix.count + 4
    #expect(shapeBytes.withUnsafeBytes { $0.le(at+1,Int32.self) } == 10_001)
    #expect(shapeBytes.withUnsafeBytes { $0.le(at+5,Int32.self) } == 20_002)
    let text = String(decoding:shapeBytes,as:UTF8.self)
    #expect(text.contains("MODEL.2D.X=     101mil") && text.contains("MODEL.2D.Y=     202mil"))
    let reopened = try await PcbDocument(data:file.data)
    let body = reopened.board.bodies[reopened.board.bodies.ids.first(where: { _ in true })!]!
    #expect(reopened.board.contours[body.contours.lowerBound].first == ContourPoint(x:10_001,y:20_002))
    #expect(try document.preservingData() == original)
    let second = try MoveComponent(component:id,deltaX:10_000,deltaY:20_000).apply(to:moved)
    #expect(second.preview3DParameters().bodies[0]?.placement?.xTicks == 1_020_000)
    #expect(second.preview3DParameters().bodies[0]?.placement?.yTicks == 2_040_000)
    let twice = try CompoundFile(data:second.preservingData())
    let twiceText = String(decoding:twice.bytes(of:twice.stream("ShapeBasedComponentBodies6/Data")!),as:UTF8.self)
    #expect(twiceText.contains("MODEL.2D.X=     102mil"))
}

@Test func lockedChildRefusesWithoutAnyMutation() async throws {
    var document = try await testDocument()
    let trackID = document.board.tracks.ids.first(where: { _ in true })!
    var track = document.board.tracks[trackID]!
    track.header.flags &= ~4
    try document.board.tracks.update(trackID,to:track)
    let before = try document.preservingData()
    let component = document.board.components.ids.first(where: { _ in true })!
    #expect(throws: CommandError.self) { try MoveComponent(component:component,deltaX:10000,deltaY:10000).apply(to:document) }
    #expect(try document.preservingData() == before)
}

@Test func saveRefusesOriginalSourcePath() async throws {
    let fixture = try await testDocument()
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".PcbDoc")
    defer { try? FileManager.default.removeItem(at:url) }
    try fixture.source.container.data.write(to:url)
    let document = try await PcbDocument(contentsOf:url)
    await #expect(throws:PcbWriteError.self) { try await document.savePreserving(to:url) }
    #expect(try Data(contentsOf:url) == fixture.source.container.data)
}

@Test(arguments: ["flags", "net", "polygon", "component"])
func primitiveHeaderMutationChangesExpectedIndexBytes(_ field: String) async throws {
    let header = [UInt8(1)] + little(12,2) + little(65535,2) + little(65535,2) + little(0,2) + little(-1)
    let payload = header + [10,20,30,40,50].flatMap { little($0) }
    let record = [UInt8(4)] + little(payload.count) + payload
    var document = try await PcbDocument(data: Data(TestCFB([
        ("Tracks6/Data",record), ("Components6/Data",prop("|X=100mil|Y=200mil") + prop("|X=300mil|Y=400mil")),
        ("Nets6/Data",prop("|NAME=GND")), ("Polygons6/Data",prop("|LAYER=TOP|NAME=P")),
        ("Board6/Data",prop("|LAYER1NAME=Top")),
    ]).bytes))
    let id = document.board.tracks.ids.first(where: { _ in true })!
    var r = document.board.tracks[id]!
    let offset, value: Int
    switch field {
    case "flags": r.header.flags = 0x1234; offset=1; value=0x1234
    case "net": r.header.net=ID(document.board.document,0); offset=3; value=0
    case "polygon": r.header.polygon=ID(document.board.document,0); offset=5; value=0
    default: r.header.component=ID(document.board.document,1); offset=7; value=1
    }
    try document.board.tracks.update(id,to:r)
    var expected=Data(record)
    expected.replaceSubrange(5+offset..<7+offset,with:little(value,2))
    let saved=try CompoundFile(data:document.preservingData())
    #expect(saved.bytes(of:saved.stream("Tracks6/Data")!) == expected)
}

@Test func malformedOutlineAndDanglingChangedReferencesThrow() async throws {
    var document = try await testDocument()
    let id = document.board.tracks.ids.first(where: { _ in true })!
    var track = document.board.tracks[id]!
    track.header.net=ID(document.board.document,99)
    try document.board.tracks.update(id,to:track)
    #expect(throws:PcbWriteError.self) { try document.preservingData() }
}

@Test func opaqueUndecodedOwnedChildRefusesMovement() async throws {
    let header=[UInt8(1)]+little(12,2)+little(65535,2)+little(65535,2)+little(0,2)+little(-1)
    let bytes=Data(TestCFB([
        ("Tracks6/Data",[4]+little(header.count)+header),
        ("Components6/Data",prop("|X=100.0000mil|Y=200.0000mil|SOURCEDESIGNATOR=C1")),
        ("Board6/Data",prop("|LAYER1NAME=Top")),
    ]).bytes)
    let document=try await PcbDocument(data:bytes)
    let id=document.board.components.ids.first(where:{ _ in true })!
    #expect(throws:CommandError.self) { try MoveComponent(component:id,deltaX:10000,deltaY:10000).apply(to:document) }
    #expect(try document.preservingData()==bytes)
}

@Test func invalidPoolReferencesRefuseWithoutTrapping() async throws {
    let h=[UInt8(1)]+little(12,2)+little(65535,2)+little(65535,2)+little(0,2)+little(-1)
    let prefix=h+[UInt8](repeating:0,count:5)+prop("|KIND=0")
    let plain=prefix+little(1)+[UInt8](repeating:0,count:16)
    let shape=prefix+little(0)+[UInt8](repeating:0,count:37)
    var document=try await PcbDocument(data:Data(TestCFB([
        ("Regions6/Data",[11]+little(plain.count)+plain),
        ("ShapeBasedRegions6/Data",[11]+little(shape.count)+shape),
        ("Components6/Data",prop("|X=100.0000mil|Y=200.0000mil")),
        ("Board6/Data",prop("|LAYER1NAME=Top")),
    ]).bytes))
    let original=document
    let id=document.board.regions.ids.first(where:{ _ in true })!
    var region=document.board.regions[id]!
    region.contours=0..<0
    try document.board.regions.update(id,to:region)
    #expect(throws:PcbWriteError.self) { try document.preservingData() }
    document=original
    region.contours=999..<1000
    try document.board.regions.update(id,to:region)
    #expect(throws:PcbWriteError.self) { try document.preservingData() }
    document=original
    let movedContour=document.board.contours.append([ContourPoint(x:1,y:2)])
    region.contours=movedContour..<movedContour+1
    try document.board.regions.update(id,to:region)
    #expect(throws:PcbWriteError.self) { try document.preservingData() }
    document=original
    let shapeID=document.board.shapeBasedRegions.ids.first(where:{ _ in true })!
    var shaped=document.board.shapeBasedRegions[shapeID]!
    shaped.outline=999
    try document.board.shapeBasedRegions.update(shapeID,to:shaped)
    #expect(throws:PcbWriteError.self) { try document.preservingData() }
}

// Expected offsets are from, independent of RecordEncoder.
@Test(arguments: Array(0..<17))
func decodedPadStackFieldsChangeOnlySpecBytes(_ field: Int) async throws {
    var stack = [UInt8](repeating: 0, count: 651)
    stack.replaceSubrange(628..<632, with: little(1)); stack.replaceSubrange(632..<636, with: little(15))
    stack[531] = 7; stack[596] = 9
    var main = [UInt8](repeating: 0, count: 118)
    main[0] = 1
    main.replaceSubrange(3..<9, with: little(65535,2) + little(65535,2) + little(65535,2))
    func block(_ b: [UInt8]) -> [UInt8] { little(b.count) + b }
    let record = [UInt8(2)] + block([1,49]) + block([]) + block([]) + block([]) + block(main) + block(stack)
    var document = try await PcbDocument(data: Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), ("Pads6/Data",record)]).bytes))
    #expect(try document.preservingData() == document.source.container.data)
    var expected = Data(record)
    let base = 23 + main.count + 4
    var offset = 0, size = 1, value = 77
    switch field {
    case 0: document.board.padStacks[0].innerSizeX[0] = 77; offset = 0; size = 4
    case 1: document.board.padStacks[0].innerSizeY[28] = 77; offset = 228; size = 4
    case 2: document.board.padStacks[0].innerShape[28] = 77; offset = 260
    case 3: document.board.padStacks[0].holeShape = 77; offset = 262
    case 4: document.board.padStacks[0].slotLength = 77; offset = 263; size = 4
    case 5: document.board.padStacks[0].slotRotation = 77; offset = 267; size = 8; value = Int(truncatingIfNeeded: Double(77).bitPattern)
    case 6: document.board.padStacks[0].offsetX[31] = 77; offset = 399; size = 4
    case 7: document.board.padStacks[0].offsetY[31] = 77; offset = 527; size = 4
    case 8: document.board.padStacks[0].roundedRectangle = false; offset = 531; value = 0
    case 9: document.board.padStacks[0].alternativeShape[31] = 77; offset = 563
    case 10: document.board.padStacks[0].cornerRadius[31] = 77; offset = 595
    case 11: document.board.padStacks[0].removed[0] = false; offset = 596; value = 0
    case 12: document.board.padStacks[0].entries[0].layer = PcbLayer(77); offset = 636; size = 4
    case 13: document.board.padStacks[0].entries[0].shape = 77; offset = 640
    case 14: document.board.padStacks[0].entries[0].sizeX = 77; offset = 641; size = 4
    case 15: document.board.padStacks[0].entries[0].sizeY = 77; offset = 645; size = 4
    default: document.board.padStacks[0].entries[0].cornerRadius = 77; offset = 649
    }
    expected.replaceSubrange(base + offset..<base + offset + size, with: little(value,size))
    let saved = try CompoundFile(data: document.preservingData())
    #expect(saved.bytes(of: saved.stream("Pads6/Data")!) == expected)
    let reopened = try await PcbDocument(data: saved.data)
    #expect(reopened.board.padStacks == document.board.padStacks)
}

@Test(arguments: Array(0..<19))
func additionalBinaryFieldsChangeOnlySpecBytes(_ field: Int) async throws {
    let pad = field <= 5 || field == 15, via = field == 6 || field == 7 || field == 16, track = field == 13 || field == 14
    let type: UInt8 = pad ? 2 : via ? 3 : track ? 4 : field == 17 ? 1 : field == 18 ? 6 : 5
    let name = pad ? "Pads6" : via ? "Vias6" : track ? "Tracks6" : field == 17 ? "Arcs6" : field == 18 ? "Fills6" : "Texts6"
    var payload = [UInt8](repeating: 0, count: track ? 45 : 252)
    payload[0] = 1; payload[29] = via ? 1 : 0; payload[30] = via ? 32 : 0
    payload.replaceSubrange(3..<9, with: little(65535,2) + little(65535,2) + little(65535,2))
    if type == 5 { payload.replaceSubrange(115..<119, with: little(-1)); payload[46] = 65; payload[50] = 0xAB }
    func block(_ b: [UInt8]) -> [UInt8] { little(b.count) + b }
    let record = pad ? [type] + block([1,49]) + block([]) + block([]) + block([]) + block(payload) + block([])
        : [type] + block(payload) + (type == 5 ? block([1,65]) : [])
    var d = try await PcbDocument(data: Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), (name + "/Data",record)]).bytes))
    var expected = Data(record)
    let start = pad ? 23 : 5
    if pad {
        let id = d.board.pads.ids.first(where: { _ in true })!; var r = d.board.pads[id]!
        switch field {
        case 0: r.top.shape = 2; expected[start + 49] = 2
        case 1: r.middle.shape = 3; expected[start + 50] = 3
        case 2: r.bottom.shape = 2; expected[start + 51] = 2
        case 3: r.plated = true; expected[start + 60] = 1
        case 4: r.stackMode = 2; expected[start + 62] = 2
        case 5: r.designator = "2"; expected[6] = 50
        default: r.header.layer = PcbLayer(legacy:32); expected[start] = 32; expected.replaceSubrange(start + 114..<start + 118,with:little(0x0100FFFF))
        }
        try d.board.pads.update(id,to:r)
    } else if via {
        let id = d.board.vias.ids.first(where: { _ in true })!; var r = d.board.vias[id]!
        if field == 6 { r.startLayer = PcbLayer(legacy: 2); expected[start + 29] = 2 }
        else if field == 7 { r.endLayer = PcbLayer(legacy: 31); expected[start + 30] = 31 }
        else { r.header.layer = PcbLayer(legacy:32); expected[start] = 32; expected.replaceSubrange(start + 203..<start + 207,with:little(0x0100FFFF)) }
        try d.board.vias.update(id,to:r)
    } else if track {
        let id = d.board.tracks.ids.first(where: { _ in true })!; var r = d.board.tracks[id]!
        r.header.layer = PcbLayer(legacy: 32); expected[start] = 32
        expected.replaceSubrange(start + 41..<start + 45,with: little(0x0100FFFF))
        // Mechanical 17+: byte 72 (Mechanical 16), the layer in the V7 field.
        if field == 14 { r.header.layer = PcbLayer(0x01020011); expected[start] = 72; expected.replaceSubrange(start + 41..<start + 45,with: little(0x01020011)) }
        try d.board.tracks.update(id,to:r)
    } else if field == 17 {
        let id = d.board.arcs.ids.first(where: { _ in true })!; var r = d.board.arcs[id]!
        r.header.layer = PcbLayer(legacy:32); expected[start] = 32; expected.replaceSubrange(start + 52..<start + 56,with:little(0x0100FFFF))
        try d.board.arcs.update(id,to:r)
    } else if field == 18 {
        let id = d.board.fills.ids.first(where: { _ in true })!; var r = d.board.fills[id]!
        r.header.layer = PcbLayer(legacy:32); expected[start] = 32; expected.replaceSubrange(start + 42..<start + 46,with:little(0x0100FFFF))
        try d.board.fills.update(id,to:r)
    } else {
        let id = d.board.texts.ids.first(where: { _ in true })!; var r = d.board.texts[id]!
        switch field {
        case 8: r.mirrored = true; expected[start + 35] = 1
        case 9: r.kind = 1; expected[start + 43] = 1; expected[start + 160] = 1
        case 10: r.font = "B"; expected[start + 46] = 66
        case 11: r.text = "B"; expected[start + payload.count + 5] = 66
        default: r.header.layer = PcbLayer(legacy: 32); expected[start] = 32; expected.replaceSubrange(start + 226..<start + 230,with:little(0x0100FFFF))
        }
        try d.board.texts.update(id,to:r)
    }
    let c = try CompoundFile(data: d.preservingData())
    #expect(c.bytes(of:c.stream(name + "/Data")!) == expected)
}

@Test func sameSizeStringPropertiesHonorUnicodePrecedenceAndRefuseDelimiters() async throws {
    let original = prop("|UNICODE=EXISTS|NAME=old|UNICODE__NAME=65,66|%UTF8%NAME=AB|NAME=last")
    var d = try await PcbDocument(data:Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), ("Nets6/Data",original)]).bytes))
    let id = d.board.nets.ids.first(where: { _ in true })!
    var net = d.board.nets[id]!; net.name = "CD"; try d.board.nets.update(id,to:net)
    let c = try CompoundFile(data:d.preservingData())
    #expect(c.bytes(of:c.stream("Nets6/Data")!) == Data(prop("|UNICODE=EXISTS|NAME=old|UNICODE__NAME=65,66|%UTF8%NAME=CD|NAME=last")))
    net.name = "C|"; try d.board.nets.update(id,to:net)
    #expect(throws:PcbWriteError.self) { try d.preservingData() }
}

@Test(arguments: Array(0..<5))
func componentPropertyMutationsHaveIndependentExpectedTokens(_ field: Int) async throws {
    let text = "|X=100.0000mil|Y=200.0000mil|ROTATION=90.0000|SOURCEDESIGNATOR=C1|PATTERN=AB|UNIQUEID=XY|SOURCEUNIQUEID=ZZ"
    let file = Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), ("Components6/Data",prop(text))]).bytes)
    // A changed PATTERN saves only behind the gate (eco-place, on by default), read at open.
    var d = try await PcbDocument(data: file)
    let id = d.board.components.ids.first(where: { _ in true })!; var r = d.board.components[id]!
    if field == 2 {
        var off = try await PcbDocument.$savesEcoPlacements.withValue(false) { try await PcbDocument(data: file) }
        let offID = off.board.components.ids.first(where: { _ in true })!; var changed = off.board.components[offID]!
        changed.pattern = "CD"; try off.board.components.update(offID, to: changed)
        #expect(throws: PcbWriteError.unsupported(PcbDocument.ecoPlacementRefusal)) { try off.preservingData() }
    }
    var expected = text
    switch field {
    case 0: r.rotation = 45; expected = text.replacingOccurrences(of:"ROTATION=90.0000",with:"ROTATION=   45.0")
    case 1: r.sourceDesignator = "C2"; r.designator = "C2"; expected = text.replacingOccurrences(of:"SOURCEDESIGNATOR=C1",with:"SOURCEDESIGNATOR=C2")
    case 2: r.pattern = "CD"; expected = text.replacingOccurrences(of:"PATTERN=AB",with:"PATTERN=CD")
    case 3: r.uniqueID = "YX"; expected = text.replacingOccurrences(of:"UNIQUEID=XY",with:"UNIQUEID=YX")
    default: r.sourceUniqueID = "WW"; expected = text.replacingOccurrences(of:"SOURCEUNIQUEID=ZZ",with:"SOURCEUNIQUEID=WW")
    }
    try d.board.components.update(id,to:r)
    let c = try CompoundFile(data:d.preservingData())
    #expect(c.bytes(of:c.stream("Components6/Data")!) == Data(prop(expected)))
}

@Test(arguments: Array(0..<3))
func outlinedPropertyMutationsHaveIndependentExpectedTokens(_ field: Int) async throws {
    let body = field != 0, path = body ? "ComponentBodies6/Data" : "Regions6/Data"
    let text = "|KIND=0|STANDOFFHEIGHT=10.0000mil|OVERALLHEIGHT=20.0000mil"
    let header = [UInt8(57)] + little(12,2) + little(65535,2) + little(65535,2) + little(65535,2) + little(-1)
    let prefix = header + [UInt8](repeating:0,count:5)
    let payload = prefix + prop(text) + little(1) + [UInt8](repeating:0,count:16)
    let type: UInt8 = body ? 12 : 11
    let record = [type] + little(payload.count) + payload
    var d = try await PcbDocument(data:Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), (path,record)]).bytes))
    var expected = text
    if body {
        let id = d.board.bodies.ids.first(where: { _ in true })!; var r = d.board.bodies[id]!
        if field == 1 { r.standoffHeight = 30_000; expected = text.replacingOccurrences(of:"STANDOFFHEIGHT=10.0000mil",with:"STANDOFFHEIGHT=      3mil") }
        else { r.overallHeight = 40_000; expected = text.replacingOccurrences(of:"OVERALLHEIGHT=20.0000mil",with:"OVERALLHEIGHT=      4mil") }
        try d.board.bodies.update(id,to:r)
    } else {
        let id = d.board.regions.ids.first(where: { _ in true })!; var r = d.board.regions[id]!
        r.kind = 1; try d.board.regions.update(id,to:r); expected = text.replacingOccurrences(of:"KIND=0",with:"KIND=1")
    }
    let expectedPayload = prefix + prop(expected) + little(1) + [UInt8](repeating:0,count:16)
    let c = try CompoundFile(data:d.preservingData())
    #expect(c.bytes(of:c.stream(path)!) == Data([type] + little(expectedPayload.count) + expectedPayload))
}

@Test func sharedWideTextConflictRefusesWithoutMutation() async throws {
    var payload = [UInt8](repeating:0,count:119)
    payload[0] = 1; payload[46] = 65
    payload.replaceSubrange(3..<9,with:little(65535,2) + little(65535,2) + little(65535,2))
    func block(_ b:[UInt8]) -> [UInt8] { little(b.count) + b }
    let record = [UInt8(5)] + block(payload) + block([1,65])
    let wide = little(0) + little(4) + [UInt8(65),0,0,0]
    var d = try await PcbDocument(data:Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), ("Texts6/Data",record + record),("WideStrings6/Data",wide)]).bytes))
    let ids = Array(d.board.texts.ids)
    var r = d.board.texts[ids[0]]!; r.text = "B"; try d.board.texts.update(ids[0],to:r)
    #expect(throws:PcbWriteError.self) { try d.preservingData() }
    r = d.board.texts[ids[1]]!; r.text = "B"; try d.board.texts.update(ids[1],to:r)
    let c = try CompoundFile(data:d.preservingData())
    #expect(c.bytes(of:c.stream("WideStrings6/Data")!) == Data(little(0) + little(4) + [UInt8(66),0,0,0]))
    var expected = record; expected[5 + payload.count + 5] = 66
    #expect(c.bytes(of:c.stream("Texts6/Data")!) == Data(expected + expected))
}

@Test func unplannedPolygonPoolAndUnusedPoolGrowthRefuse() async throws {
    var d = try await PcbDocument(data:Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), ("Polygons6/Data",prop("|LAYER=TOP|VX0=1mil|VY0=2mil"))]).bytes))
    var pool = ShapeOutlinePool()
    _ = pool.append([ShapeVertex(x:30_000,y:20_000)])
    d.board.shapeOutlines = pool
    #expect(throws:PcbWriteError.self) { try d.preservingData() }
    d = try await testDocument()
    _ = d.board.contours.append([ContourPoint(x:FractionalCoord(0),y:FractionalCoord(0))])
    #expect(throws:PcbWriteError.self) { try d.preservingData() }
}

@Test func componentIdentityWithOpaqueParametersRefuses() async throws {
    var d = try await PcbDocument(data:Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]),
        ("Components6/Data",prop("|UNIQUEID=ABCDEFGH")),
        ("PrimitiveParameters/Data",prop("|PRIMITIVEID=ABCDEFGH|NAME=opaque")),
    ]).bytes))
    let id = d.board.components.ids.first(where: { _ in true })!
    var r = d.board.components[id]!; r.uniqueID = "HGFEDCBA"; try d.board.components.update(id,to:r)
    #expect(throws:PcbWriteError.self) { try d.preservingData() }
}

@Test func moveComponentKeepsDecimalSubTickSourceResidue() async throws {
    let text = "|LAYER=tOp|X=+001.23456MIL|Y= -002.34564mil|SOURCEDESIGNATOR=C1"
    let d = try await PcbDocument(data: Data(TestCFB([("Components6/Data", prop(text)), ("Board6/Data", prop("|LAYER1NAME=Top"))]).bytes))
    #expect(try d.preservingData() == d.source.container.data)
    let id = d.board.components.ids.first(where: { _ in true })!
    let moved = try MoveComponent(component: id, deltaX: 10000, deltaY: -10000).apply(to: d)
    let expected = "|LAYER=tOp|X=+002.23456MIL|Y= -003.34564mil|SOURCEDESIGNATOR=C1"
    let saved = try CompoundFile(data: moved.preservingData())
    #expect(saved.bytes(of: saved.stream("Components6/Data")!) == Data(prop(expected)))
    let reopened = try await PcbDocument(data: saved.data, document: d.board.document)
    #expect(reopened.board.components[id]!.x == moved.board.components[id]!.x)
    #expect(reopened.board.components[id]!.y == moved.board.components[id]!.y)
    let twice = try MoveComponent(component: id, deltaX: 10000, deltaY: -10000).apply(to: moved)
    let c = try CompoundFile(data: twice.preservingData())
    #expect(c.bytes(of: c.stream("Components6/Data")!) == Data(prop("|LAYER=tOp|X=+003.23456MIL|Y= -004.34564mil|SOURCEDESIGNATOR=C1")))
}

/// Component locks: LOCKED / PRIMITIVELOCK rewrite only their tokens (TRUE/FALSE resize the record and its length
/// prefix, the next record follows unchanged), also with a move in the same version; a record without the key refuses.
@Test func componentLocksRewriteOnlyTheirTokens() async throws {
    let text = "|X=100mil|Y=200mil|SOURCEDESIGNATOR=C1|LOCKED=TRUE|PRIMITIVELOCK=FALSE|NAMEON=TRUE", next = "|X=0mil|Y=0mil|SOURCEDESIGNATOR=C2"
    let d = try await PcbDocument(data: Data(TestCFB([("Board6/Data", prop("|LAYER1NAME=Top")), ("Components6/Data", prop(text) + prop(next))]).bytes))
    let id = ComponentID(d.board.document, 0)!, opened = d.board.components[id]!
    #expect(opened.locked && !opened.primitivesLocked && !d.board.components[ComponentID(d.board.document, 1)!]!.locked)
    var unlocked = d, row = opened
    row.locked = false; row.primitivesLocked = true
    try unlocked.board.components.update(id, to: row)
    let expected = text.replacingOccurrences(of: "LOCKED=TRUE|PRIMITIVELOCK=FALSE", with: "LOCKED=FALSE|PRIMITIVELOCK=TRUE")
    let saved = try CompoundFile(data: unlocked.verifiedPreservingData())
    #expect(saved.bytes(of: saved.stream("Components6/Data")!) == Data(prop(expected) + prop(next)))
    let reopened = try await PcbDocument(data: saved.data, document: d.board.document).board
    #expect(reopened.components[id]!.locked == false && reopened.components[id]!.primitivesLocked == true && PcbDocument.samePrimitives(reopened, unlocked.board))
    // Unlocked in the version, the component moves; the resized record saves with the move.
    let moved = try MoveComponent(component: id, deltaX: 100_000, deltaY: 0).apply(to: unlocked)
    let both = try CompoundFile(data: moved.preservingData())
    #expect(both.bytes(of: both.stream("Components6/Data")!) == Data(prop(expected.replacingOccurrences(of: "X=100mil", with: "X=110mil")) + prop(next)))
    #expect(throws: CommandError.self) { try MoveComponent(component: id, deltaX: 100_000, deltaY: 0).apply(to: d) }
    // C2 stores neither key: locking it, or locking its primitives, is refused, never inserted.
    for path in [\Component.locked, \Component.primitivesLocked] {
        var missing = d, other = d.board.components[ComponentID(d.board.document, 1)!]!
        other[keyPath: path] = true
        try missing.board.components.update(ComponentID(d.board.document, 1)!, to: other)
        #expect(throws: PcbWriteError.unsupported("missing component lock property")) { try missing.preservingData() }
    }
    let odd = try await PcbDocument(data: Data(TestCFB([("Board6/Data", prop("|LAYER1NAME=Top")), ("Components6/Data", prop("|X=0mil|Y=0mil|LOCKED=1"))]).bytes))
    var oddEdit = odd, oddRow = odd.board.components[ComponentID(odd.board.document, 0)!]!
    oddRow.locked.toggle()
    try oddEdit.board.components.update(ComponentID(odd.board.document, 0)!, to: oddRow)
    #expect(throws: PcbWriteError.unsupported("noncanonical component lock property")) { try oddEdit.preservingData() }
}

/// Show name / Show comment resize like the locks (NAMEON=TRUE <-> FALSE), both ways, without touching the next record.
@Test func componentVisibilityResizesBothWays() async throws {
    let text = "|X=100mil|Y=200mil|SOURCEDESIGNATOR=C1|NAMEON=TRUE|COMMENTON=FALSE", next = "|X=0mil|Y=0mil|SOURCEDESIGNATOR=C2"
    let d = try await PcbDocument(data: Data(TestCFB([("Board6/Data", prop("|LAYER1NAME=Top")), ("Components6/Data", prop(text) + prop(next))]).bytes))
    let id = ComponentID(d.board.document, 0)!
    var flipped = d, row = d.board.components[id]!
    row.nameVisible = false; row.commentVisible = true
    try flipped.board.components.update(id, to: row)
    let saved = try CompoundFile(data: flipped.verifiedPreservingData())
    #expect(saved.bytes(of: saved.stream("Components6/Data")!) == Data(prop("|X=100mil|Y=200mil|SOURCEDESIGNATOR=C1|NAMEON=FALSE|COMMENTON=TRUE") + prop(next)))
    var back = try await PcbDocument(data: saved.data, document: d.board.document)
    row = back.board.components[id]!
    row.nameVisible = true; row.commentVisible = false
    try back.board.components.update(id, to: row)
    let again = try CompoundFile(data: back.verifiedPreservingData())
    #expect(again.bytes(of: again.stream("Components6/Data")!) == Data(prop(text) + prop(next)))
}

@Test(arguments: Array(0..<8))
func polygonRecipesRefuseEveryDecodedFieldEdit(_ field: Int) async throws {
    let text = "|LAYER=tOp|NET=65535|NAME=00065,066|POLYGONTYPE=Polygon|HATCHSTYLE=Solid|TRACKWIDTH=01.00004mil|SHELVED=fAlSe|VX0=1.00004mil|VY0=-2.00006mil|KIND0=1|CX0=1mil|CY0=2mil|R0=3mil|SA0=9.000E+01|EA0=180.000"
    // Case 7 is the arc gate's off path (`savesPolygonArcEdits` is on): the reshaped arc is refused.
    var d = try await PcbDocument.$savesPolygonArcEdits.withValue(false) { try await PcbDocument(data: Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), ("Polygons6/Data", prop(text)), ("Nets6/Data", prop("|NAME=GND"))]).bytes)) }
    #expect(try d.preservingData() == d.source.container.data)
    let id = d.board.polygons.ids.first(where: { _ in true })!; var r = d.board.polygons[id]!
    switch field {
    case 0: r.layer = PcbLayer(legacy: 32)
    case 1: r.net = d.board.nets.ids.first(where: { _ in true })!
    case 2:
        // The name is writable (pcb-editing `#polygon-fields`): its charlist is rewritten.
        r.name = "CD"; try d.board.polygons.update(id, to: r)
        let saved = try CompoundFile(data: d.verifiedPreservingData())
        #expect(String(decoding: saved.bytes(of: saved.stream("Polygons6/Data")!), as: UTF8.self).contains("|NAME=67,68|"))
        return
    case 3: r.isSplitPlane = true
    case 4: r.hatchStyle = "Other"
    case 5:
        // Pour-fields P1: the track width is writable, in its stored lexeme (leading zero and sub-tick remainder kept).
        r.trackWidth += 1; try d.board.polygons.update(id, to: r)
        let saved = try CompoundFile(data: d.verifiedPreservingData())
        #expect(String(decoding: saved.bytes(of: saved.stream("Polygons6/Data")!), as: UTF8.self).contains("|TRACKWIDTH=01.00014mil|"))
        return
    case 6: r.shelved = true
    default:
        // C2b writes an outline edit; an arc vertex turned into a plain one is refused by the verified save (DF-1255: no sentence).
        r.outline = d.board.shapeOutlines.append([ShapeVertex(x: 1, y: 2)])
        try d.board.polygons.update(id, to: r)
        let edited = d
        await #expect(throws: (any Error).self) { try await edited.verifySaved(try edited.verifiedPreservingData()) }
        return
    }
    try d.board.polygons.update(id, to: r)
    #expect(throws: PcbWriteError.self) { try d.preservingData() }
}

@Test(arguments: Array(0..<4))
func layerEditsRefuseRatherThanLeaveDuplicateCachesStale(_ field: Int) async throws {
    let text = "|LAYER1NAME=Old|LAYER1NEXT=032|LAYER1PREV=0|LAYER32NAME=Bottom|LAYER32PREV=001|LAYER32NEXT=0|LAYER1MECHENABLED=fAlSe|V9_CACHE_LAYER0_LAYERID=16777217|%UTF8%V9_CACHE_LAYER0_NAME=Top|LAYERV7_0LAYERID=16908305|LAYERV7_0NAME=Mechanical17|LAYERV7_0MECHENABLED=T"
    var d = try await PcbDocument(data: Data(TestCFB([("Board6/Data", prop(text))]).bytes))
    #expect(try d.preservingData() == d.source.container.data)
    let id = d.board.layers.ids.first(where: { _ in true })!; var r = d.board.layers[id]!
    switch field {
    case 0: r.layer = PcbLayer(legacy: 32)
    case 1: r.name = "New"
    case 2: r.stackPosition = 1
    default: r.mechanicalEnabled = true
    }
    try d.board.layers.update(id, to: r)
    #expect(throws: PcbWriteError.self) { try d.preservingData() }
}

@Test func shapeRegionKindMutationHasIndependentPropertyBytes() async throws {
    let text = "|KIND=00|V7_LAYER=MECHANICAL17"
    let h = [UInt8(57)] + little(12,2) + little(65535,2) + little(65535,2) + little(65535,2) + little(-1)
    let prefix = h + [UInt8](repeating: 0, count: 5)
    let payload = prefix + prop(text) + little(0) + [UInt8](repeating: 0, count: 37)
    var d = try await PcbDocument(data: Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), ("ShapeBasedRegions6/Data", [11] + little(payload.count) + payload)]).bytes))
    #expect(try d.preservingData() == d.source.container.data)
    let id = d.board.shapeBasedRegions.ids.first(where: { _ in true })!; var r = d.board.shapeBasedRegions[id]!
    r.kind = 1; try d.board.shapeBasedRegions.update(id, to: r)
    let expectedPayload = prefix + prop("|KIND= 1|V7_LAYER=MECHANICAL17") + little(0) + [UInt8](repeating: 0, count: 37)
    let saved = try CompoundFile(data: d.preservingData())
    #expect(saved.bytes(of: saved.stream("ShapeBasedRegions6/Data")!) == Data([11] + little(expectedPayload.count) + expectedPayload))
}

@Test func unrecoverableDecimalFloatIsAnExplicitOpaqueException() async throws {
    let text = "|ROTATION=4.00000000000000E-0317"
    var d = try await PcbDocument(data: Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), ("Components6/Data", prop(text))]).bytes))
    #expect(try d.preservingData() == d.source.container.data)
    let exclusions = try d.preservingEncodingExclusions()
    #expect(exclusions.count == 1)
    #expect(exclusions[0].path == "Components6/Data")
    let bytes = d.source.streams.first { $0.path == "Components6/Data" }!.bytes
    #expect(bytes.withUnsafeBytes { String(decoding: $0[exclusions[0].range], as: UTF8.self) } == "4.00000000000000E-0317")
    let id = d.board.components.ids.first(where: { _ in true })!; var r = d.board.components[id]!
    r.rotation = 45; try d.board.components.update(id, to: r)
    #expect(throws: PcbWriteError.self) { try d.preservingData() }
}

@Test func minimumIntegerExponentRemainsOpaqueWithoutOverflow() async throws {
    let text = "|ROTATION=0e-9223372036854775808"
    var d = try await PcbDocument(data: Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), ("Components6/Data", prop(text))]).bytes))
    #expect(try d.preservingData() == d.source.container.data)
    #expect(try d.preservingEncodingExclusions().count == 1)
    let id = d.board.components.ids.first(where: { _ in true })!
    var r = d.board.components[id]!
    r.rotation = 45
    try d.board.components.update(id, to: r)
    #expect(throws: PcbWriteError.self) { try d.preservingData() }
}

@Test func nonfiniteComponentRotationNeverBecomesPropertyText() async throws {
    let original = try await PcbDocument(data: Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), ("Components6/Data", prop("|ROTATION=90.0000"))]).bytes))
    let id = original.board.components.ids.first(where: { _ in true })!
    for value in [Double.infinity, Double.nan] {
        var d = original; var r = d.board.components[id]!; r.rotation = value
        try d.board.components.update(id, to: r)
        #expect(throws: PcbWriteError.self) { try d.preservingData() }
    }
}

@Test func coordinateResidueCannotChangeTypedRoundingAcrossZero() throws {
    let token = "1.00005mil"
    let lexeme = try #require(PropertyLexeme(token, coordinate: true))
    #expect(lexeme.coordinate(10001, originalTicks: 10001) == token)
    #expect(lexeme.coordinate(0, originalTicks: 10001) == nil)
}

@Test func outlinePropertySearchStaysWithinDeclaredBlock() throws {
    // The bytes after the property block belong to the outline; they cannot supply absent properties.
    let properties = Array("|OTHER=1".utf8)
    var bytes = Data(repeating: 0, count: 5 + 22)
    bytes[5] = 1
    bytes.replaceSubrange(5 + 18..<5 + 22, with: little(properties.count))
    bytes.append(contentsOf: properties + Array("|KIND=7|V7_LAYER=TOP".utf8))
    var e = RecordEncoder(bytes: bytes)
    try e.outlineKind(0, original: 0)
    try e.outlineLayer(PcbLayer(legacy: 32), byte: 1)
    #expect(e.bytes == bytes)
}

@Test func numericPropertySignedZeroEncodingKeepsTheAllocatedSize() throws {
    var e = RecordEncoder(bytes: Data(prop("|ROTATION=-0.0000")), payload: 4)
    try e.numericProperty("ROTATION", value: 0.0, original: -0.0)
    #expect(e.bytes == Data(prop("|ROTATION=    0.0")))
}

@Test(arguments: [0, 1])
func numericPropertyMutationChangesOnlyTheWinningEncodedToken(_ field: Int) async throws {
    let text = "|X=999.0000mil|%UTF8%X=100.0000mil|ROTATION=999.0000|%UTF8%ROTATION=90.0000"
    var d = try await PcbDocument(data: Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), ("Components6/Data", prop(text))]).bytes))
    let id = d.board.components.ids.first(where: { _ in true })!; var r = d.board.components[id]!
    let expected: String
    if field == 0 {
        r.x = 2_000_000
        expected = text.replacingOccurrences(of: "%UTF8%X=100.0000mil", with: "%UTF8%X=     200mil")
    } else {
        r.rotation = 45
        expected = text.replacingOccurrences(of: "%UTF8%ROTATION=90.0000", with: "%UTF8%ROTATION=   45.0")
    }
    try d.board.components.update(id, to: r)
    let c = try CompoundFile(data: d.preservingData())
    #expect(c.bytes(of: c.stream("Components6/Data")!) == Data(prop(expected)))
}

@Test func modelOriginResidueAndShapeArcCentersMoveByExactTypedDelta() async throws {
    func double(_ value: Double) -> [UInt8] { little(Int(truncatingIfNeeded: value.bitPattern), 8) }
    let h = [UInt8(57)] + little(12, 2) + little(65535, 2) + little(65535, 2) + little(0, 2) + little(-1) + [UInt8](repeating: 0, count: 5)
    let text = "|MODEL.2D.X=+001.23456MIL|MODEL.2D.Y=-002.34564mil|MODEL.MODELTYPE=1|MODEL.SNAPCOUNT=0"
    let movedText = "|MODEL.2D.X=+002.23456MIL|MODEL.2D.Y=-003.34564mil|MODEL.MODELTYPE=1|MODEL.SNAPCOUNT=0"
    let plain = h + prop(text) + little(1) + double(1) + double(2)
    let shape = h + prop(text) + little(0) + [UInt8(1)] + little(1) + little(2) + little(3) + little(4) + little(5) + double(6) + double(7)
    let d = try await PcbDocument(data: Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]),
        ("Components6/Data", prop("|X=100.0000mil|Y=200.0000mil")),
        ("ComponentBodies6/Data", [12] + little(plain.count) + plain),
        ("ShapeBasedComponentBodies6/Data", [12] + little(shape.count) + shape),
    ]).bytes))
    let id = d.board.components.ids.first(where: { _ in true })!
    let moved = try MoveComponent(component: id, deltaX: 10000, deltaY: -10000).apply(to: d)
    let expectedPlain = h + prop(movedText) + little(1) + double(10001) + double(-9998)
    let expectedShape = h + prop(movedText) + little(0) + [UInt8(1)] + little(10001) + little(-9998) + little(10003) + little(-9996) + little(5) + double(6) + double(7)
    let c = try CompoundFile(data: moved.preservingData())
    #expect(c.bytes(of: c.stream("ComponentBodies6/Data")!) == Data([12] + little(expectedPlain.count) + expectedPlain))
    #expect(c.bytes(of: c.stream("ShapeBasedComponentBodies6/Data")!) == Data([12] + little(expectedShape.count) + expectedShape))
}

@Test(arguments: [false, true])
func outlineKindMutationChangesOnlyTheWinningEncodedToken(_ shaped: Bool) async throws {
    let h = [UInt8(57)] + little(12,2) + little(65535,2) + little(65535,2) + little(65535,2) + little(-1) + [UInt8](repeating:0,count:5)
    let text = "|%UTF8%KIND=00|KIND=17"
    let tail = shaped ? little(0) + [UInt8](repeating:0,count:37) : little(1) + [UInt8](repeating:0,count:16)
    let payload = h + prop(text) + tail
    let path = shaped ? "ShapeBasedRegions6/Data" : "Regions6/Data"
    var d = try await PcbDocument(data:Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), (path,[11] + little(payload.count) + payload)]).bytes))
    if shaped {
        let id = d.board.shapeBasedRegions.ids.first(where:{ _ in true })!; var r = d.board.shapeBasedRegions[id]!
        r.kind = 1; try d.board.shapeBasedRegions.update(id,to:r)
    } else {
        let id = d.board.regions.ids.first(where:{ _ in true })!; var r = d.board.regions[id]!
        r.kind = 1; try d.board.regions.update(id,to:r)
    }
    let expected = h + prop("|%UTF8%KIND= 1|KIND=17") + tail
    let c = try CompoundFile(data:d.preservingData())
    #expect(c.bytes(of:c.stream(path)!) == Data([11] + little(expected.count) + expected))
}

@Test func recordEditsUpdateHeaderCountAndRebuild() throws {
    let records = (1...3).map { prop("|NAME=N\($0)") }
    let file = try CompoundFile(data: Data(TestCFB([
        ("Nets6/Header", little(3)), ("Nets6/Data", records.flatMap { $0 }), ("Unknown/Data", [1, 2, 3]),
    ]).bytes))
    let nets = try #require(PcbRecordCut(file).stream("Nets6/Data"))
    let added = prop("|NAME=A_LONGER_NET_NAME")
    let edited = try CompoundFile(data: file.patching(streams: nets.editingRecords(removing: [1], appending: [Data(added)])))
    #expect(Array(edited.bytes(of: try #require(edited.stream("Nets6/Data")))) == records[0] + records[2] + added)
    #expect(Array(edited.bytes(of: try #require(edited.stream("Nets6/Header")))) == little(3))
    #expect(Array(edited.bytes(of: try #require(edited.stream("Unknown/Data")))) == [1, 2, 3])
    #expect(throws: PcbWriteError.self) { try nets.editingRecords(appending: [Data([1, 2])]) }  // not a propblock
    #expect(throws: PcbWriteError.self) { try nets.editingRecords(removing: [3]) }
    let stale = try CompoundFile(data: Data(TestCFB([("Nets6/Header", little(9)), ("Nets6/Data", records[0])]).bytes))
    #expect(throws: PcbWriteError.self) { try PcbRecordCut(stale).stream("Nets6/Data")!.editingRecords(appending: [Data(added)]) }
}

/// `PrimitiveParameters` counts groups, not records; such streams wait for their own writers.
@Test func recordEditsRefuseStreamsWithOtherCountRules() throws {
    let file = try CompoundFile(data: Data(TestCFB([
        ("PrimitiveParameters/Header", little(0)), ("PrimitiveParameters/Data", []),
        ("Board6/Header", little(1)), ("Board6/Data", prop("|LAYER1NAME=Top")),
    ]).bytes))
    let cut = PcbRecordCut(file)
    let group = prop("|PRIMITIVEID=1|COUNT=1") + prop("|NAME=X")
    #expect(throws: PcbWriteError.self) { try cut.stream("PrimitiveParameters/Data")!.editingRecords(appending: [Data(group)]) }
    #expect(throws: PcbWriteError.self) { try cut.stream("Board6/Data")!.editingRecords(appending: [Data(prop("|X=1"))]) }
    // The same bytes pass in a counted storage: the refusal above is the allow-list, not framing.
    let nets = try CompoundFile(data: Data(TestCFB([("Nets6/Header", little(0)), ("Nets6/Data", [])]).bytes))
    let edit = try #require(PcbRecordCut(nets).stream("Nets6/Data")).editingRecords(appending: [Data(prop("|PRIMITIVEID=1|COUNT=1")), Data(prop("|NAME=X"))])
    #expect(edit["Nets6/Header"] == Data(little(2)) && edit["Nets6/Data"] == Data(group))
}

/// B35: Vias6 @209 holds one removed-land byte per copper slot (LimeSDR: equal to the ASCII export's REMOVEDPADS in all 2,099
/// vias); a record too short for it saves no map. ASCII REMOVEDPADS lists V7 layer ids. Writers refuse to change the map.
@Test func viaRemovedLandMaps() async throws {
    func via(length: Int, removed: [Int]) -> [UInt8] {
        var payload = [UInt8](repeating: 0, count: length)
        payload.replaceSubrange(0..<13, with: [74] + little(12,2) + little(65535,2) + little(65535,2) + little(65535,2) + little(-1))
        payload[29] = 1; payload[30] = 32
        for slot in removed { payload[209 + slot] = 1 }
        return [3] + little(length) + payload
    }
    var document = try await PcbDocument(data: Data(TestCFB([
        ("Vias6/Data", via(length: 241, removed: [1, 31]) + via(length: 203, removed: [])),
        ("Board6/Data", prop("|LAYER1NAME=Top|LAYER32NAME=Bottom")),
    ]).bytes))
    let ids = Array(document.board.vias.ids)
    var first = try #require(document.board.vias[ids[0]])
    #expect(first.removedLands == 1 << 1 | 1 << 31 && document.board.vias[ids[1]]?.removedLands == nil)
    #expect(first.landRemoved(on: PcbLayer(0x0100_0002)) == true && first.landRemoved(on: PcbLayer(0x0100_0003)) == false)
    #expect(first.landRemoved(on: PcbLayer(0x0100_FFFF)) == true && document.board.vias[ids[1]]?.landRemoved(on: PcbLayer(0x0100_0002)) == nil)
    first.removedLands = 0
    try document.board.vias.update(ids[0], to: first)
    #expect(throws: PcbWriteError.self) { try document.preservingData() }

    let ascii = try AsciiPcbDocument(data: Data(("|RECORD=Board|KIND=Protel_Advanced_PCB|VERSION=5.00|LAYER1NAME=Top Layer|LAYER32NAME=Bottom Layer\r\n" + """
    |RECORD=Via|X=0mil|Y=0mil|DIAMETER=20mil|HOLESIZE=8mil|STARTLAYER=TOP|ENDLAYER=BOTTOM|REMOVEDPADS=SerializeLayerHash.Version=2,ClassName=TLayerToBoolean,16777218=1,16777220=1,16777219=0
    |RECORD=Via|X=0mil|Y=0mil|DIAMETER=20mil|HOLESIZE=8mil|STARTLAYER=TOP|ENDLAYER=BOTTOM
    |RECORD=Via|X=0mil|Y=0mil|DIAMETER=20mil|HOLESIZE=8mil|STARTLAYER=TOP|ENDLAYER=BOTTOM|REMOVEDPADS=SerializeLayerHash.Version=2,ClassName=TLayerToBoolean,65537=1
    |RECORD=Via|X=0mil|Y=0mil|DIAMETER=20mil|HOLESIZE=8mil|STARTLAYER=TOP|ENDLAYER=BOTTOM|REMOVEDPADS=SerializeLayerHash.Version=3,ClassName=TLayerToBoolean
    |RECORD=Via|X=0mil|Y=0mil|DIAMETER=20mil|HOLESIZE=8mil|STARTLAYER=TOP|ENDLAYER=BOTTOM|REMOVEDPADS=
    |RECORD=Via|X=0mil|Y=0mil|DIAMETER=20mil|HOLESIZE=8mil|STARTLAYER=TOP|ENDLAYER=BOTTOM|REMOVEDPADS=SerializeLayerHash.Version=2,ClassName=TLayerToBoolean,16777218==1
    |RECORD=Via|X=0mil|Y=0mil|DIAMETER=20mil|HOLESIZE=8mil|STARTLAYER=TOP|ENDLAYER=BOTTOM|REMOVEDPADS=SerializeLayerHash.Version=2,ClassName=TLayerToBoolean,16777218=1,
    |RECORD=Via|X=0mil|Y=0mil|DIAMETER=20mil|HOLESIZE=8mil|STARTLAYER=TOP|ENDLAYER=BOTTOM|REMOVEDPADS=SerializeLayerHash.Version=2,,ClassName=TLayerToBoolean,16777218=1
    """).utf8))
    // Malformed entries (a doubled `=`, an empty entry) are no map.
    #expect((0..<8).map { ascii.board.vias.columns.removedLands[$0] } == [1 << 1 | 1 << 3, 0, nil, nil, nil, nil, nil, nil])
    // JSON (library scripts): a missing key is a new via's zero map, an explicit null round-trips as no map.
    let json = #"{"header":{"layer":{"rawValue":16973839},"flags":12},"x":0,"y":0,"diameter":500000,"holeSize":280000,"startLayer":{"rawValue":16777217},"endLayer":{"rawValue":16842751}}"#
    #expect(try JSONDecoder().decode(Via.self, from: Data(json.utf8)).removedLands == 0)
    let short = try #require(document.board.vias[ids[1]])
    #expect(try JSONDecoder().decode(Via.self, from: JSONEncoder().encode(short)) == short)
}

/// DF-79: the component Type decodes from `COMPONENTKIND` and its VERSION2/3 key in one place (binary and ASCII) with its BOM,
/// net-tie and Pick Place flags; a combination that maps to no type keeps its raw tokens.
@Test func componentKindDecodeTable() async throws {
    let table: [(String, PcbComponentKind, bom: Bool, tie: Bool, pickPlaceOut: Bool)] = [
        ("", .standard, true, false, false), ("|COMPONENTKIND=0|COMPONENTKINDVERSION3=0", .standard, true, false, false),
        ("|COMPONENTKIND=1", .mechanical, true, false, true), ("|COMPONENTKIND=2", .graphical, false, false, true),
        ("|COMPONENTKIND=3", .netTieInBOM, true, true, false), ("|COMPONENTKIND=4", .netTieNoBOM, false, true, true),
        ("|COMPONENTKIND=0|COMPONENTKINDVERSION2=5", .standardNoBOM, false, false, false),
        ("|COMPONENTKIND=0|COMPONENTKINDVERSION2=5|COMPONENTKINDVERSION3=5", .standardNoBOM, false, false, false),
        ("|COMPONENTKIND=0|COMPONENTKINDVERSION3=6", .jumper, true, false, false),
        ("|COMPONENTKIND=4|COMPONENTKINDVERSION2=4", .unmapped("4", "4", ""), false, true, true),
        ("|COMPONENTKIND=5", .unmapped("5", "", ""), true, false, false),
    ]
    for (keys, kind, bom, tie, out) in table {
        let d = try await PcbDocument(data: Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), ("Components6/Data", prop("|X=0mil|Y=0mil" + keys))]).bytes))
        let ascii = try AsciiPcbDocument(data: Data("|RECORD=Board|KIND=Protel_Advanced_PCB|\n|RECORD=Component|ID=0|LAYER=TOP|X=0mil|Y=0mil\(keys)|\n".utf8))
        for board in [d.board, ascii.board] {
            let c = try #require(board.components[ComponentID(board.document, 0)!])
            #expect(c.kind == kind && c.includedInBOM == bom && c.netTie == tie && c.pickPlaceExcluded == out, "\(keys)")
        }
    }
}

/// DF-79: setting a Type writes Altium 26's keys: `COMPONENTKIND` (inserted when absent; a keyless record already
/// reads Standard, so picking Standard is no change and writes nothing), `0` plus
/// `COMPONENTKINDVERSION2=5` / `COMPONENTKINDVERSION3=6` for a kind of 5 or more, a VERSION2/3 key the new type no longer needs set
/// to 0; no other byte changes (the next record kept), the reopen reads the type, the opened Type saves the opened bytes (undo).
@Test(arguments: [
    ("|COMPONENTKIND=1", PcbComponentKind.standard, "|COMPONENTKIND=0"), ("", .mechanical, "|COMPONENTKIND=1"), ("", .graphical, "|COMPONENTKIND=2"),
    ("", .netTieInBOM, "|COMPONENTKIND=3"), ("", .netTieNoBOM, "|COMPONENTKIND=4"),
    ("", .standardNoBOM, "|COMPONENTKIND=0|COMPONENTKINDVERSION2=5"), ("", .jumper, "|COMPONENTKIND=0|COMPONENTKINDVERSION3=6"),
    ("|COMPONENTKIND=0|COMPONENTKINDVERSION3=6", .standard, "|COMPONENTKIND=0|COMPONENTKINDVERSION3=0"),
    ("|COMPONENTKIND=0|COMPONENTKINDVERSION2=5", .jumper, "|COMPONENTKIND=0|COMPONENTKINDVERSION2=0|COMPONENTKINDVERSION3=6"),
    ("|COMPONENTKIND=4|COMPONENTKINDVERSION3=0", .standardNoBOM, "|COMPONENTKIND=0|COMPONENTKINDVERSION3=0|COMPONENTKINDVERSION2=5"),
])
func componentKindWritesAltiumKeys(_ stored: String, _ kind: PcbComponentKind, _ expected: String) async throws {
    let head = "|X=100mil|Y=200mil|SOURCEDESIGNATOR=C1", next = "|X=0mil|Y=0mil|SOURCEDESIGNATOR=C2"
    let d = try await PcbDocument(data: Data(TestCFB([("Board6/Data", prop("|LAYER1NAME=Top")), ("Components6/Data", prop(head + stored) + prop(next))]).bytes))
    let id = ComponentID(d.board.document, 0)!, opened = try #require(d.board.components[id])
    var edited = d, row = opened
    row.kind = kind
    try edited.board.components.update(id, to: row)
    let saved = try CompoundFile(data: edited.verifiedPreservingData())
    #expect(saved.bytes(of: saved.stream("Components6/Data")!) == Data(prop(head + expected) + prop(next)))
    let reopened = try await PcbDocument(data: saved.data, document: d.board.document).board
    #expect(reopened.components[id]?.kind == kind)
    var undone = edited
    try undone.board.components.update(id, to: opened)
    let back = try CompoundFile(data: undone.preservingData())
    #expect(back.bytes(of: back.stream("Components6/Data")!) == Data(prop(head + stored) + prop(next)))
}

/// DF-79: a record whose stored kind tokens map to no type refuses a Type edit (kept as stored).
@Test func unmappedComponentKindRefusesTypeEdits() async throws {
    let d = try await PcbDocument(data: Data(TestCFB([("Board6/Data", prop("|LAYER1NAME=Top")), ("Components6/Data", prop("|X=0mil|Y=0mil|COMPONENTKIND=4|COMPONENTKINDVERSION2=4"))]).bytes))
    let id = ComponentID(d.board.document, 0)!
    var edited = d, row = try #require(d.board.components[id])
    row.kind = .standard
    try edited.board.components.update(id, to: row)
    #expect(throws: PcbWriteError.self) { try edited.preservingData() }
}

/// Text content of another length (pcb-properties P4): the text record and its WideStrings6 entry resize, every other record keeps
/// its bytes, `verifyPreservedStreams` accepts the save and refuses a corrupted unedited record.
@Test(arguments: ["HELLO, A LONGER TEXT", "HI", ""])
func textContentResizesRecordAndWideCopy(_ value: String) async throws {
    let document = try await PcbDocument(data: PcbPrimitiveFixture.data), d = document.board.document
    var edited = document
    for slot: UInt32 in [2, 3] {
        let id = try #require(TextID(d, slot)); var row = try #require(edited.board.texts[id]); row.text = value
        try edited.board.texts.update(id, to: row)
    }
    let bytes = try edited.preservingData()
    try edited.verifyPreservedStreams(bytes)
    let reopened = try await PcbDocument(data: bytes, document: d).board
    for slot: UInt32 in 0..<5 {
        let id = try #require(TextID(d, slot))
        #expect(reopened.texts[id] == edited.board.texts[id], "text \(slot)")
    }
    #expect(PcbDocument.samePrimitives(reopened, edited.board))
    let saved = try CompoundFile(data: bytes), source = document.source.container
    let wide: [UInt8] = value.isEmpty ? [] : Array(value.utf16).flatMap { little(Int($0), 2) } + [0, 0]
    #expect(Data(try saved.bytes(of: #require(saved.stream("WideStrings6/Data")))) == Data(little(0) + little(2 * value.utf16.count + 2) + wide))
    let before = try source.bytes(of: #require(source.stream("Texts6/Data")))
    var texts = Data(try saved.bytes(of: #require(saved.stream("Texts6/Data"))))
    #expect(texts.count == before.count + (value.utf8.count - 5) + (value.utf8.count - 3))
    // The last text ("UNION") is not edited: one changed byte of it fails the stream check.
    texts[texts.count - 1] ^= 1
    let corrupted = try saved.patching(streams: ["Texts6/Data": texts])
    #expect(throws: PcbWriteError.verificationFailed) { try edited.verifyPreservedStreams(corrupted) }
}

/// Several wide entries resized in one edit (one longer, one shorter): the untouched entry after them keeps its bytes, and the bytes
/// after a resized 8-bit string in the text's block 1 survive.
@Test func textContentResizesSeveralWideEntries() async throws {
    let document = try await PcbDocument(data: PcbPrimitiveFixture.board(wideTail: true)), d = document.board.document
    var edited = document
    for (slot, value) in [(2, "HELLO, A LONGER TEXT"), (3, "R")] as [(UInt32, String)] {
        let id = try #require(TextID(d, slot)); var row = try #require(edited.board.texts[id]); row.text = value
        try edited.board.texts.update(id, to: row)
    }
    let bytes = try edited.preservingData()
    try edited.verifyPreservedStreams(bytes)
    let reopened = try await PcbDocument(data: bytes, document: d).board
    for slot: UInt32 in 0..<5 { let id = try #require(TextID(d, slot)); #expect(reopened.texts[id] == edited.board.texts[id], "text \(slot)") }
    let saved = try CompoundFile(data: bytes)
    func entry(_ index: Int, _ value: String) -> [UInt8] { little(index) + little(2 * value.utf16.count + 2) + Array(value.utf16).flatMap { little(Int($0), 2) } + [0, 0] }
    #expect(Data(try saved.bytes(of: #require(saved.stream("WideStrings6/Data")))) == Data(entry(0, "HELLO, A LONGER TEXT") + entry(1, "R") + entry(2, "UNION")))
    let texts = Array(try saved.bytes(of: #require(saved.stream("Texts6/Data"))))
    let block: [UInt8] = little(1 + 1 + 2) + [1] + Array("R".utf8) + [0xAB, 0xCD]
    #expect(texts.firstRange(of: block) != nil)
}

/// Text content outside Windows-1252 or longer than 255 bytes is refused; DF-1573: resized while a component move is pending, it saves.
@Test func textContentRefusals() async throws {
    let document = try await PcbDocument(data: PcbPrimitiveFixture.board(clean: true)), d = document.board.document
    func save(_ text: String, slot: UInt32 = 2, in document: PcbDocument) throws {
        var edited = document
        let id = try #require(TextID(d, slot)); var row = try #require(edited.board.texts[id]); row.text = text
        try edited.board.texts.update(id, to: row)
        _ = try edited.preservingData()
    }
    #expect(throws: PcbWriteError.unsupported(RecordEncoder.textEncodingRefusal)) { try save("\u{65E5}\u{672C}", in: document) }
    #expect(throws: PcbWriteError.unsupported(RecordEncoder.textEncodingRefusal)) { try save("A\u{0}B", in: document) }
    #expect(throws: PcbWriteError.unsupported(RecordEncoder.textLengthRefusal)) { try save(String(repeating: "A", count: 256), in: document) }
    try save(String(repeating: "\u{E9}", count: 255), in: document)
    let component = try #require(document.board.components.ids.first(where: { _ in true }))
    let moved = try MoveComponent(component: component, deltaX: 100_000, deltaY: 0).apply(to: document)
    try save("HELLO!", in: moved)
    try save("WORLD", in: moved)
}

/// DF-1484: a component move's commit check and save encode its changed rows only and agree. DF-1573: a text resized after the
/// move checks and saves; DF-1641: so does a free track removed next to it.
@Test func componentMoveCheckAgreesWithTheSave() async throws {
    let document = try await PcbDocument(data: PcbPrimitiveFixture.board(clean: true, headers: true, maskEntry: false)), d = document.board.document
    let component = try #require(document.board.components.ids.first(where: { _ in true }))
    let moved = try MoveComponent(component: component, deltaX: 100_000, deltaY: 0).moved(document)
    #expect(try moved.checkWritable())
    var resized = moved
    let text = try #require(TextID(d, 2)); var row = try #require(resized.board.texts[text]); row.text = "HELLO!"
    try resized.board.texts.update(text, to: row)
    #expect(try resized.checkWritable())
    let saved = try await PcbDocument(data: try resized.preservingData(), document: d).board
    #expect(PcbDocument.samePrimitives(saved, resized.board) && saved.texts[text]?.text == "HELLO!" && saved.components[component]?.x == resized.board.components[component]?.x)
    var removed = moved
    let track = try #require(removed.board.tracks.ids.first { removed.board.tracks[$0]!.header.component == nil })
    try removed.board.tracks.remove(track)
    #expect(try removed.checkWritable())
    let reopened = try await PcbDocument(data: try removed.preservingData(), document: d).board
    #expect(PcbDocument.samePrimitives(reopened, removed.board) && reopened.tracks.count == document.board.tracks.count - 1)
}

/// DF-1484: the move's check and save run the same rows, so they agree on an unchanged opened row the encoder refuses (a free fill
/// with a NaN rotation, as `untouchedTablesAreNotEncoded`): both accept, the save verifies and keeps the fill's bytes as opened.
@Test func componentMoveCheckAndSaveAgreeOnAnUnencodableUntouchedRow() async throws {
    let document = try await PcbDocument(data: PcbPrimitiveFixture.board(clean: true, owned: true, headers: true, fillRotation: .nan))
    let component = try #require(document.board.components.ids.first(where: { _ in true }))
    #expect(throws: PcbWriteError.self) { try document.preservingEncodingExclusions() }
    let moved = try MoveComponent(component: component, deltaX: 100_000, deltaY: 0).moved(document)
    #expect(try moved.checkWritable())
    let saved = try moved.verifiedPreservingData()
    let source = document.source.container, file = try CompoundFile(data: saved)
    #expect(file.bytes(of: file.stream("Fills6/Data")!).prefix(51) == source.bytes(of: source.stream("Fills6/Data")!).prefix(51))
    let reopened = try await PcbDocument(data: saved).board
    #expect(reopened.components[ComponentID(reopened.document, component.slot)!]?.x == 10_100_000)
}

/// Pad designator rename at another length (P4): a component pad with its own stack and a free pad, both resized in one save; the
/// pads' later sub-blocks (main block, stack) are found after the resized block 0 and every other pad keeps its bytes.
@Test(arguments: ["1-A-LONGER-NAME", ""])
func padDesignatorResizesRecord(_ value: String) async throws {
    let document = try await PcbDocument(data: PcbPrimitiveFixture.data), d = document.board.document
    var edited = document
    for slot: UInt32 in [0, 1] {
        let id = try #require(PadID(d, slot)); var row = try #require(edited.board.pads[id]); row.designator = value
        try edited.board.pads.update(id, to: row)
    }
    let bytes = try edited.preservingData()
    try edited.verifyPreservedStreams(bytes)
    let reopened = try await PcbDocument(data: bytes, document: d).board
    for slot: UInt32 in 0..<5 { let id = try #require(PadID(d, slot)); #expect(reopened.pads[id] == edited.board.pads[id], "pad \(slot)") }
    #expect(reopened.padStacks == document.board.padStacks)
    #expect(PcbDocument.samePrimitives(reopened, edited.board))
    let saved = try CompoundFile(data: bytes), source = document.source.container
    let before = try source.bytes(of: #require(source.stream("Pads6/Data"))), after = try saved.bytes(of: #require(saved.stream("Pads6/Data")))
    #expect(after.count == before.count + 2 * (value.utf8.count - 1))
}

/// A pad rename is refused while saved from-tos, pad class members or a rule scope may name the pad; text rules as for texts.
@Test func padDesignatorRefusals() async throws {
    func save(_ name: String, slot: UInt32 = 1, in data: Data) async throws {
        var edited = try await PcbDocument(data: data); let d = edited.board.document
        let id = try #require(PadID(d, slot)); var row = try #require(edited.board.pads[id]); row.designator = name
        try edited.board.pads.update(id, to: row)
        _ = try edited.preservingData()
    }
    func props(_ text: String) -> [UInt8] { little(text.utf8.count + 1) + Array(text.utf8) + [0] }
    let plain = PcbPrimitiveFixture.data
    await #expect(throws: PcbWriteError.unsupported(RecordEncoder.textEncodingRefusal)) { try await save("\u{65E5}", in: plain) }
    await #expect(throws: PcbWriteError.unsupported(RecordEncoder.textLengthRefusal)) { try await save(String(repeating: "A", count: 256), in: plain) }
    let fromTo = PcbPrimitiveFixture.board(streams: [("FromTos6/Data", props("|FROM=U1-1|TO=U1-2|NET=GND"))])
    await #expect(throws: PcbWriteError.unsupported("The board saves from-tos, which name pads by designator: renaming a pad is not saved yet")) { try await save("B", in: fromTo) }
    let padClass = PcbPrimitiveFixture.board(streams: [("Classes6/Data", props("|NAME=Pads|KIND=3|SUPERCLASS=FALSE|M0=U1-1"))])
    await #expect(throws: PcbWriteError.unsupported("The board saves pad classes, which name pads by designator: renaming a pad is not saved yet")) { try await save("B", in: padClass) }
    let rule = PcbPrimitiveFixture.board(scope: "HasPad('Free-2')")
    await #expect(throws: PcbWriteError.unsupported("A design rule scope names pads (Clearance): renaming a pad is not saved yet")) { try await save("B", in: rule) }
    let wildcard = PcbPrimitiveFixture.board(scope: "HasPad('U1-*')")
    await #expect(throws: PcbWriteError.unsupported("A design rule scope names pads (Clearance): renaming a pad is not saved yet")) { try await save("B", slot: 0, in: wildcard) }
    let isPad = PcbPrimitiveFixture.board(scope: "IsPad And Name = 'U1-1'")
    await #expect(throws: PcbWriteError.unsupported("A design rule scope names pads (Clearance): renaming a pad is not saved yet")) { try await save("B", slot: 0, in: isPad) }
    try await save("B", slot: 0, in: PcbPrimitiveFixture.board(scope: "InNet('1')"))
    let damaged = PcbPrimitiveFixture.board(streams: [("Classes6/Data", little(1000) + [1, 2, 3])])
    await #expect(throws: PcbWriteError.unsupported("The board's class data could not be read completely: renaming a pad is not saved yet")) { try await save("B", in: damaged) }
    try await save("B", in: PcbPrimitiveFixture.board(streams: [("Classes6/Data", props("|NAME=All Pads|KIND=3|SUPERCLASS=TRUE"))]))
}

/// `document` with row `index` of `table` changed by `change`.
private func edited<S: RowStorage>(_ document: PcbDocument, _ table: WritableKeyPath<Board, Table<S>>, _ index: Int = 0, _ change: (inout S.Row) -> Void) throws -> PcbDocument {
    var d = document
    let id = Array(d.board[keyPath: table].ids)[index]
    var row = try #require(d.board[keyPath: table][id])
    change(&row)
    try d.board[keyPath: table].update(id, to: row)
    return d
}

/// The writer's output with unchanged rows kept as opened (`rowwise`, the default) and with every row of an edited table
/// encoded (before DF-224's row step): the same bytes, or the same refusal; the bytes pass the stream check. Nil when refused.
@discardableResult private func sameAsFullTableEncode(_ d: PcbDocument, _ comment: Comment) throws -> Data? {
    var exclusions: [(path: String, range: Range<Int>)] = []
    let full = Result { try d.preservingData(exclusions: &exclusions, rowwise: false) }, rowwise = Result { try d.preservingData(exclusions: &exclusions) }
    switch (full, rowwise) {
    case let (.success(a), .success(b)):
        #expect(a == b, comment)
        try d.verifyPreservedStreams(b)
        return b
    case let (.failure(a), .failure(b)): #expect(String(describing: a) == String(describing: b), comment); return nil
    default: Issue.record("\(comment): full table \(full), rowwise \(rowwise)"); return nil
    }
}

/// Text (same length, longer, shorter, moved), pad (moved, renamed longer), track, arc, via, fill and component edits, alone and
/// together, on the primitive fixture with and without wide-string tails: rowwise bytes equal the full table encode.
@Test func rowwiseEncodeEqualsFullTableEncode() async throws {
    for data in [PcbPrimitiveFixture.data, PcbPrimitiveFixture.board(wideTail: true)] {
        let d = try await PcbDocument(data: data)
        let cases: [(String, PcbDocument)] = [
            ("text same length", try edited(d, \.texts, 2) { $0.text = "WORLD" }), ("text longer", try edited(d, \.texts, 2) { $0.text = "HELLO, A LONGER TEXT" }),
            ("text shorter", try edited(d, \.texts, 3) { $0.text = "R" }), ("text moved", try edited(d, \.texts, 4) { $0.x += 10_000 }),
            ("pad moved", try edited(d, \.pads, 1) { $0.x += 10_000 }), ("pad renamed", try edited(d, \.pads, 1) { $0.designator = "2-LONGER" }),
            ("track", try edited(d, \.tracks) { $0.width += 10_000 }), ("arc", try edited(d, \.arcs) { $0.radius += 10_000 }),
            ("via", try edited(d, \.vias) { $0.x += 10_000 }), ("fill", try edited(d, \.fills) { $0.x1 += 10_000 }),
            ("component", try edited(d, \.components) { $0.x += 10_000 }),
            ("together", try edited(edited(edited(d, \.texts, 2) { $0.text = "HI" }, \.pads, 1) { $0.designator = "22" }, \.tracks) { $0.width += 10_000 }),
        ]
        for (name, document) in cases { #expect(try sameAsFullTableEncode(document, "\(name)") != nil, "\(name)") }
    }
}

/// The TI board (18556 texts): one text longer, one pad and one track moved; corpus-gated.
@Test func corpusRowwiseEncodeEqualsFullTableEncode() async throws {
    let url = Corpus.root.appending(path: "ti-tmds62levm/design/PROC181E1-1_BRD_11_3.pcbdoc")
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("TI board missing: \(url.path)") }
    let d = try await PcbDocument(contentsOf: url)
    let text = try #require(Array(d.board.texts.ids).firstIndex { d.board.texts[$0]?.header.component == nil && d.board.texts[$0]?.text.isEmpty == false })
    let edit = try edited(edited(edited(d, \.texts, text) { $0.text += "X" }, \.pads) { $0.x += 10_000 }, \.tracks) { $0.width += 10_000 }
    #expect(try sameAsFullTableEncode(edit, "TI text, pad and track") != nil)
}

/// A pad's sub-block 6 bytes (block 5 of the record).
private func subBlock6(_ record: UnsafeRawBufferPointer) -> [UInt8] {
    var at = 1
    for _ in 0..<5 { at += 4 + Int(record.le(at, UInt32.self)) }
    let n = Int(record.le(at, UInt32.self))
    return Array(record[at + 4..<at + 4 + n])
}

/// Pad hole shapes (pcb-editing `#pad-hole-stack`): an own stack's slot rewrites only @262-274 of its block (a 596-byte block keeps
/// @261); a pad without a block gets none: a stack appended for it refuses, as does another pad moved onto a new one.
@Test func padHoleShapeRewritesItsBlockAndRefusesAGeneratedOne() async throws {
    let document = try await PcbDocument(data: PcbPrimitiveFixture.board(plainHole: true)), d = document.board.document
    let first = try #require(PadID(d, 0)), second = try #require(PadID(d, 1))
    func block(_ doc: PcbDocument, _ id: PadID) throws -> [UInt8] {
        let src = try #require(doc.board.pads.source(of: id))
        return doc.source.streams[Int(src.stream)].bytes.withUnsafeBytes { subBlock6(UnsafeRawBufferPointer(rebasing: $0[src.range])) }
    }
    var slot = document, stack = slot.board.padStacks[Int(slot.board.pads[first]!.stack!)]
    (stack.holeShape, stack.slotLength, stack.slotRotation) = (2, 500_000, 90)
    slot.board.padStacks[Int(slot.board.pads[first]!.stack!)] = stack
    let reopened = try await PcbDocument(data: try slot.verifiedPreservingData(), document: d)
    let (before, after) = (try block(document, first), try block(reopened, first))
    #expect(before.count == 596 && after.count == 596 && before.indices.filter { before[$0] != after[$0] }.allSatisfy { (262..<275).contains($0) })
    #expect(reopened.board.padStacks[Int(reopened.board.pads[first]!.stack!)] == stack)
    #expect(try block(document, second).isEmpty)

    var appended = document, pad = try #require(appended.board.pads[second])
    pad.stack = UInt32(appended.board.padStacks.count); appended.board.padStacks.append(stack)
    try appended.board.pads.update(second, to: pad)
    #expect(throws: PcbWriteError.unsupported("pad stack reassignment")) { try appended.preservingData() }
    // A grown stack list no pad uses writes nothing (batch C accepts appended stacks; the reopen drops an unused one).
    var unreferenced = document; unreferenced.board.padStacks.append(stack)
    #expect(try await PcbDocument(data: unreferenced.verifiedPreservingData()).board.padStacks == document.board.padStacks)
    var moved = document, row = try #require(moved.board.pads[first])
    row.stack = UInt32(moved.board.padStacks.count); moved.board.padStacks.append(stack)
    try moved.board.pads.update(first, to: row)
    #expect(throws: PcbWriteError.unsupported("pad stack reassignment")) { try moved.preservingData() }
}

/// @261 of a 636+ byte sub-block 6 follows the hole shape only when it changes (pcb-editing `#pad-hole-stack`): Round -> Square sets 1,
/// Square -> Slot or Round clears it, a slot length/rotation edit keeps it, and every other byte outside @262-274 stays.
@Test func padHoleShapeSetsTheSquareHoleByteOnALongBlock() async throws {
    let document = try await PcbDocument(data: PcbPrimitiveFixture.board(longStack: true)), d = document.board.document
    let first = try #require(PadID(d, 0))
    func block(_ doc: PcbDocument) throws -> [UInt8] {
        let src = try #require(doc.board.pads.source(of: first))
        return doc.source.streams[Int(src.stream)].bytes.withUnsafeBytes { subBlock6(UnsafeRawBufferPointer(rebasing: $0[src.range])) }
    }
    func edited(_ doc: PcbDocument, _ shape: UInt8, _ length: Int64 = 0, _ rotation: Double = 0) async throws -> (PcbDocument, [UInt8]) {
        var copy = doc, index = Int(copy.board.pads[first]!.stack!), stack = copy.board.padStacks[index]
        (stack.holeShape, stack.slotLength, stack.slotRotation) = (shape, length, rotation)
        copy.board.padStacks[index] = stack
        let reopened = try await PcbDocument(data: try copy.verifiedPreservingData(), document: d)
        #expect(reopened.board.padStacks[Int(reopened.board.pads[first]!.stack!)] == stack)
        return (reopened, try block(reopened))
    }
    func outside(_ a: [UInt8], _ b: [UInt8]) -> Bool { a.count == b.count && a.indices.filter { a[$0] != b[$0] }.allSatisfy { (262..<275).contains($0) } }
    let original = try block(document)
    #expect(original.count == 651 && original[261] == 0)
    let (square, squareBlock) = try await edited(document, 1)
    #expect(squareBlock[261] == 1 && squareBlock[262] == 1 && outside(original, squareBlock.enumerated().map { $0.offset == 261 ? 0 : $0.element }))
    let (_, slotBlock) = try await edited(square, 2, 500_000, 90)
    #expect(slotBlock[261] == 0 && outside(squareBlock.enumerated().map { $0.offset == 261 ? 0 : $0.element }, slotBlock))
    let (_, roundBlock) = try await edited(square, 0)
    #expect(roundBlock[261] == 0 && outside(original, roundBlock))
    let (resized, _) = try await edited(square, 1)
    let (_, keptBlock) = try await edited(resized, 1, 300_000, 45)
    #expect(keptBlock[261] == 1 && outside(squareBlock, keptBlock))
    let (slotted, _) = try await edited(document, 2, 400_000, 0)
    let (_, slotAgain) = try await edited(slotted, 2, 600_000, 30)
    let slottedBlock = try block(slotted)
    #expect(slotAgain[261] == 0 && outside(slottedBlock, slotAgain))
}

/// DF-835: a pad appended with its own stack (here Pad(0)'s with a square hole) writes @261 of its 636+ byte block from the
/// stack's hole shape, and reopens with that stack.
@Test func appendedPadWritesTheSquareHoleByteFromItsStack() async throws {
    let document = try await PcbDocument(data: PcbPrimitiveFixture.board(longStack: true, headers: true)), d = document.board.document
    var copy = document
    var pad = try #require(copy.board.pads[PadID(d, 0)!]), stack = copy.board.padStacks[Int(try #require(pad.stack))]
    stack.holeShape = 1; pad.x += 2_000_000; pad.stack = UInt32(copy.board.padStacks.count)
    copy.board.padStacks.append(stack)
    _ = copy.board.pads.append(pad, source: try #require(copy.board.pads.source(of: PadID(d, 0)!)))
    let reopened = try await PcbDocument(data: try copy.verifiedPreservingData(), document: d)
    let last = try #require(PadID(d, UInt32(reopened.board.pads.count - 1)))
    #expect(reopened.board.padStacks[Int(try #require(reopened.board.pads[last]?.stack))].holeShape == 1)
    let src = try #require(reopened.board.pads.source(of: last))
    let block = reopened.source.streams[Int(src.stream)].bytes.withUnsafeBytes { subBlock6(UnsafeRawBufferPointer(rebasing: $0[src.range])) }
    #expect(block.count == 651 && block[261] == 1)
}

/// A 636 + 15 n sub-block 6 from a decoded stack: every field from `stack`, entry byte 14 zero, @261 `squareHoleFlag`.
private func padStackBlock(_ stack: PadStack) throws -> Data {
    let length = 636 + 15 * stack.entries.count
    var e = RecordEncoder(bytes: libraryLE(UInt32(length)) + Data(count: length), payload: 4)
    e.integer(UInt32(stack.entries.count), at: 628); e.integer(UInt32(15), at: 632)
    e.integer(RecordEncoder.squareHoleFlag(stack.holeShape), at: 261)
    try e.padStack(stack)
    return Data(e.bytes.dropFirst(4))
}

/// Sub-block 6 re-encoding evidence (pcb-editing `#pad-hole-stack`), corpus-gated: every stored 636 + 15 n block re-encodes from its
/// decoded stack to its stored bytes (@261 included; 12 boards, 2026-11-06), and every Top-Middle-Bottom block stores Top and Bottom
/// Layer entries besides the whole-stack one, which is why a stack is never generated for a pad without a block.
@Test func padStackBlocksRegenerateFromTheirStacks() async throws {
    let files = Corpus.files(under: Corpus.root.resolvingSymlinksInPath())
        .filter { $0.pathExtension.lowercased() == "pcbdoc" }
    var boards = 0, blocks = 0, regenerated = 0, tmb = 0, tmbWithSides = 0, simple = 0, simpleDiffering = 0
    for url in files {
        let data = try Data(contentsOf: url)
        guard ContainerKind(identifying: data.prefix(8)) == .cfb else { continue }
        let d = try await PcbDocument(data: data), b = d.board
        boards += 1
        for id in b.pads.ids {
            let pad = b.pads[id]!
            if pad.stackMode == 0 { simple += 1; if pad.middle != pad.top || pad.bottom != pad.top { simpleDiffering += 1 } }
            guard let index = pad.stack, let src = b.pads.source(of: id) else { continue }
            let s = b.padStacks[Int(index)]
            let six = d.source.streams[Int(src.stream)].bytes.withUnsafeBytes { subBlock6(UnsafeRawBufferPointer(rebasing: $0[src.range])) }
            if pad.stackMode == 1 {
                tmb += 1
                if s.entries.map(\.layer.rawValue) == [0x0180_0004, 0x0100_0001, 0x0100_FFFF] { tmbWithSides += 1 }
            }
            guard six.count >= 636, six[632] == 15, six.count == 636 + 15 * s.entries.count else { continue }
            blocks += 1
            if [UInt8](try padStackBlock(s)) == six { regenerated += 1 }
        }
    }
    if boards == 0 && !Corpus.qualifyingGates { try Test.cancel("binary PCB corpus unavailable or empty") }
    print("pad-hole-stack: \(regenerated) of \(blocks) blocks re-encode from their stacks; \(simpleDiffering) of \(simple) Simple pads store middle or bottom parts different from the top")
    #expect(regenerated == blocks && blocks == 17_138)
    #expect(tmb == 16 && tmbWithSides == tmb)
}

/// A polygon record's property text (after its UInt32 length).
private func polygonRecord(_ doc: PcbDocument, _ slot: UInt32) throws -> String {
    let src = try #require(doc.board.polygons.source(of: PolygonID(doc.board.document, slot)!))
    return doc.source.streams[Int(src.stream)].bytes.withUnsafeBytes { String(decoding: $0[src.range].dropFirst(4), as: UTF8.self) }
}

/// Polygon name, pour order and ignore violations (pcb-editing `#polygon-fields`): each rewrites only its own token, at any length
/// (the record and its length prefix resize), a swap rewrites exactly the two records; any other field, a key the record does not
/// store and a name that would not reopen as typed refuse.
@Test func polygonFieldsRewriteOnlyTheirTokens() async throws {
    let document = try await PcbDocument(data: PcbPrimitiveFixture.board(polygons: PcbPrimitiveFixture.polygonRecords)), d = document.board.document
    func edit(_ doc: PcbDocument, _ slot: UInt32, _ body: (inout Polygon) -> Void) throws -> PcbDocument {
        var copy = doc, id = try #require(PolygonID(d, slot)), row = try #require(copy.board.polygons[id])
        body(&row); try copy.board.polygons.update(id, to: row)
        return copy
    }
    func saved(_ doc: PcbDocument) async throws -> PcbDocument {
        let reopened = try await PcbDocument(data: try doc.verifiedPreservingData(), document: d)
        #expect(Array(reopened.board.polygons.ids).allSatisfy { reopened.board.polygons[$0] == doc.board.polygons[$0] })
        return reopened
    }
    let records = try (0..<4).map { try polygonRecord(document, UInt32($0)) }
    // A renamed record's AUTONAME=TRUE becomes FALSE (Altium regenerates an auto name on open).
    func expectRecords(_ doc: PcbDocument, _ changes: [Int: (String, String)], renamed: Bool = false) throws {
        for slot in 0..<4 {
            var expected = changes[slot].map { records[slot].replacingOccurrences(of: $0.0, with: $0.1) } ?? records[slot]
            if renamed, changes[slot] != nil { expected = expected.replacingOccurrences(of: "AUTONAME=TRUE", with: "AUTONAME=FALSE") }
            #expect(try polygonRecord(doc, UInt32(slot)) == expected, "\(slot)")
        }
    }
    let first = try #require(document.board.polygons[PolygonID(d, 0)!]), plane = try #require(document.board.polygons[PolygonID(d, 3)!])
    #expect(first.name == "P1" && first.pourIndex == 9 && first.ignoreViolations == false && !first.locked)
    #expect(plane.pourIndex == nil && plane.ignoreViolations == nil && document.board.polygons[PolygonID(d, 2)!]?.locked == true)
    // A charlist name and a plain one at another length.
    try expectRecords(try await saved(try edit(document, 0) { $0.name = "Pour A" }), [0: ("NAME=80,49|", "NAME=80,111,117,114,32,65|")], renamed: true)
    try expectRecords(try await saved(try edit(document, 1) { $0.name = "Ground" }), [1: ("NAME=GND|", "NAME=Ground|")], renamed: true)
    // A swap of a one- and a two-digit order; the flag at another length.
    let swapped = try edit(try edit(document, 0) { $0.pourIndex = 11 }, 1) { $0.pourIndex = 9 }
    try expectRecords(try await saved(swapped), [0: ("POURINDEX=9|", "POURINDEX=11|"), 1: ("POURINDEX=11|", "POURINDEX=9|")])
    try expectRecords(try await saved(try edit(document, 1) { $0.ignoreViolations = true }), [1: ("IGNOREVIOLATIONS=FALSE", "IGNOREVIOLATIONS=TRUE")])
    // All three on one record: each key found afresh after the one before resized it.
    let all = try await saved(try edit(document, 0) { $0.name = "Q2"; $0.pourIndex = 100; $0.ignoreViolations = true })
    try expectRecords(all, [0: ("NAME=80,49|NET=0|POURINDEX=9|IGNOREVIOLATIONS=FALSE", "NAME=81,50|NET=0|POURINDEX=100|IGNOREVIOLATIONS=TRUE")], renamed: true)

    #expect(throws: PcbWriteError.unsupported("polygon HATCHSTYLE not stored in its record")) { try edit(document, 0) { $0.hatchStyle = "None" }.preservingData() }
    #expect(throws: PcbWriteError.unsupported("unsupported field or structural edit")) { try edit(document, 2) { $0.locked = false }.preservingData() }
    // One character reads back as plain text from a charlist; digits and commas in a plain name read back as a charlist.
    #expect(throws: PcbWriteError.unsupported(PcbDocument.oneCharacterNameRefusal)) { try edit(document, 0) { $0.name = "X" }.preservingData() }
    #expect(PcbDocument.oneCharacterNameRefusal == "A one-character name cannot be stored in this polygon's character-list NAME: kept as stored")
    #expect(throws: PcbWriteError.unsupported(PcbDocument.polygonNameRefusal)) { try edit(document, 1) { $0.name = "1,2" }.preservingData() }
    #expect(throws: PcbWriteError.unsupported("polygon name not stored as one NAME key, kept as stored")) { try edit(document, 3) { $0.name = "Plane" }.preservingData() }
    #expect(throws: PcbWriteError.unsupported("polygon pour order not stored in its record")) { try edit(document, 3) { $0.pourIndex = 5 }.preservingData() }
    #expect(throws: PcbWriteError.unsupported("polygon ignore violations not stored in its record")) { try edit(document, 3) { $0.ignoreViolations = true }.preservingData() }
}

/// Pour-fields P1: polygon 1's pour settings (`PcbPrimitiveFixture.pourSettings`), all edited at another token length in one save,
/// rewrite only their own tokens (the record resizes) and reopen as edited; a key the record does not store (polygon 0) and a
/// fill Altium does not store refuse.
@Test func polygonPourSettingsRewriteOnlyTheirTokens() async throws {
    let document = try await PcbDocument(data: PcbPrimitiveFixture.board(polygons: PcbPrimitiveFixture.polygonRecords)), d = document.board.document
    let records = try (0..<4).map { try polygonRecord(document, UInt32($0)) }
    func edit(_ slot: UInt32, _ body: (inout Polygon) -> Void) throws -> PcbDocument {
        var copy = document, id = try #require(PolygonID(d, slot)), row = try #require(copy.board.polygons[id])
        body(&row); try copy.board.polygons.update(id, to: row)
        return copy
    }
    let edited = try edit(1) {
        $0.hatchStyle = "45Degree"; $0.trackWidth = 100_000; $0.pour.gridSize = 1_000_000; $0.pour.pourOverStyle = 2; $0.pour.pourOver = false
        $0.pour.removeDead = false; $0.pour.removeIslandsByArea = false; $0.pour.areaThreshold = 1e12; $0.pour.removeNecks = false
        $0.pour.neckWidthThreshold = 120_000
    }
    let reopened = try await PcbDocument(data: try edited.verifiedPreservingData(), document: d)
    for slot in UInt32(0)..<4 { #expect(reopened.board.polygons[PolygonID(d, slot)!] == edited.board.polygons[PolygonID(d, slot)!]) }
    let expected = [("HATCHSTYLE=Solid", "HATCHSTYLE=45Degree"), ("TRACKWIDTH=8mil", "TRACKWIDTH=10mil"), ("GRIDSIZE=20mil", "GRIDSIZE=100mil"),
                    ("POUROVER=TRUE|POUROVERSTYLE=1", "POUROVER=FALSE|POUROVERSTYLE=2"), ("REMOVEDEAD=TRUE", "REMOVEDEAD=FALSE"),
                    ("REMOVEISLANDSBYAREA=TRUE|AREATHRESHOLD=250000000000.000000", "REMOVEISLANDSBYAREA=FALSE|AREATHRESHOLD=1000000000000.000000"),
                    ("REMOVENECKS=TRUE|NECKWIDTHTHRESHOLD=5mil", "REMOVENECKS=FALSE|NECKWIDTHTHRESHOLD=12mil")]
        .reduce(records[1]) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    #expect(expected != records[1])
    for slot in 0..<4 { #expect(try polygonRecord(reopened, UInt32(slot)) == (slot == 1 ? expected : records[slot]), "\(slot)") }

    #expect(throws: PcbWriteError.unsupported("polygon GRIDSIZE not stored in its record")) { try edit(0) { $0.pour.gridSize = 200_000 }.preservingData() }
    #expect(throws: PcbWriteError.unsupported("polygon TRACKWIDTH not stored in its record")) { try edit(0) { $0.trackWidth = 200_000 }.preservingData() }
    #expect(throws: PcbWriteError.unsupported("polygon REMOVEDEAD not stored in its record")) { try edit(0) { $0.pour.removeDead = true }.preservingData() }
    #expect(throws: PcbWriteError.unsupported("polygon fill style Hatched is not a stored polygon fill style")) { try edit(1) { $0.hatchStyle = "Hatched" }.preservingData() }
    // A setting the writer does not edit still refuses.
    #expect(throws: PcbWriteError.unsupported("unsupported field or structural edit")) { try edit(1) { $0.pour.useOctagons = true }.preservingData() }
}

/// A pour setting stored with a `%UTF8%` twin would keep its old value: editing it refuses; another single key still saves.
@Test func polygonPourSettingTwinRefuses() async throws {
    let records = PcbPrimitiveFixture.polygonRecords.map { $0.replacingOccurrences(of: "|HATCHSTYLE=Solid", with: "|%UTF8%HATCHSTYLE=Solid|HATCHSTYLE=Solid") }
    #expect(records[1].contains("%UTF8%HATCHSTYLE"))
    let document = try await PcbDocument(data: PcbPrimitiveFixture.board(polygons: records)), d = document.board.document
    func edit(_ body: (inout Polygon) -> Void) throws -> PcbDocument {
        var copy = document, id = try #require(PolygonID(d, 1)), row = try #require(copy.board.polygons[id])
        body(&row); try copy.board.polygons.update(id, to: row)
        return copy
    }
    #expect(throws: PcbWriteError.unsupported("polygon HATCHSTYLE not stored as one HATCHSTYLE key, kept as stored")) { try edit { $0.hatchStyle = "45Degree" }.preservingData() }
    _ = try edit { $0.trackWidth = 100_000 }.verifiedPreservingData()
}

/// The same on a corpus board (bunny-brain): Fill, Pour over and Remove necks of each pour edited in one save reopen as edited.
@Test func corpusPolygonPourSettingsRoundTrip() async throws {
    let url = Corpus.root.appending(path: "bunny-brain/design/bunny_brain_D.PCBdoc")
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("bunny-brain absent under SWIFTIUM_CORPUS") }
    let document = try await PcbDocument(data: Data(contentsOf: url)), d = document.board.document
    var edited = document
    let pours = document.board.polygons.ids.filter { document.board.polygons[$0]?.isSplitPlane == false }
    #expect(!pours.isEmpty)
    for id in pours {
        var row = try #require(edited.board.polygons[id])
        row.hatchStyle = "90Degree"; row.pour.pourOverStyle = 2; row.pour.pourOver = false; row.pour.removeNecks = row.pour.removeNecks != true
        try edited.board.polygons.update(id, to: row)
    }
    let reopened = try await PcbDocument(data: try edited.verifiedPreservingData(), document: d)
    #expect(PcbDocument.samePrimitives(reopened.board, edited.board))
    for id in pours { #expect(reopened.board.polygons[id] == edited.board.polygons[id]) }
}

/// The save check compares a renamed polygon's reopened outline points, not only its other fields: one corrupted vertex fails.
@Test func polygonSaveVerificationComparesOutlinePoints() async throws {
    let ring = "|KIND0=0|VX0=0mil|VY0=0mil|KIND1=0|VX1=1000mil|VY1=0mil|KIND2=0|VX2=0mil|VY2=1000mil"
    let records = PcbPrimitiveFixture.polygonRecords.map { $0.hasSuffix("NET=1") ? $0 : $0 + ring }
    let document = try await PcbDocument(data: PcbPrimitiveFixture.board(polygons: records)), d = document.board.document
    var edited = document, id = try #require(PolygonID(d, 1)), row = try #require(edited.board.polygons[id])
    row.name = "Ground"; try edited.board.polygons.update(id, to: row)
    let bytes = try edited.verifiedPreservingData()
    try await edited.verifySaved(bytes)
    let saved = try CompoundFile(data: bytes)
    var stream = Data(try saved.bytes(of: #require(saved.stream("Polygons6/Data"))))
    let old = Data("VX1=1000mil".utf8), at = try #require(stream.range(of: old))
    stream.replaceSubrange(at, with: Data("VX1=2000mil".utf8))
    let corrupted = try saved.patching(streams: ["Polygons6/Data": stream])
    await #expect(throws: PcbWriteError.verificationFailed) { try await edited.verifySaved(corrupted) }
}

/// The primitive comparison (the editor save's reopen check) compares polygon outlines by points: same row, other vertex differs.
@Test func samePrimitivesComparesPolygonOutlinePoints() async throws {
    let d = DocumentID()
    func board(_ x: Int) async throws -> Board {
        let ring = "|KIND0=0|VX0=0mil|VY0=0mil|KIND1=0|VX1=\(x)mil|VY1=0mil|KIND2=0|VX2=0mil|VY2=1000mil"
        return try await PcbDocument(data: PcbPrimitiveFixture.board(polygons: PcbPrimitiveFixture.polygonRecords.map { $0.hasSuffix("NET=1") ? $0 : $0 + ring }), document: d).board
    }
    let a = try await board(1000)
    #expect(PcbDocument.samePrimitives(a, try await board(1000)))
    #expect(!PcbDocument.samePrimitives(a, try await board(2000)))
}

/// An edited polygon record keeps its opaque tokens: a changed POLYGONTYPE in the saved record fails the stream check.
@Test func editedPolygonRecordMustKeepOpaqueTokens() async throws {
    let document = try await PcbDocument(data: PcbPrimitiveFixture.board(polygons: PcbPrimitiveFixture.polygonRecords))
    var edited = document, id = try #require(PolygonID(document.board.document, 0)), row = try #require(edited.board.polygons[id])
    row.name = "Ground"; row.pourIndex = 3; try edited.board.polygons.update(id, to: row)
    let bytes = try edited.preservingData()
    try edited.verifyPreservedStreams(bytes)
    let saved = try CompoundFile(data: bytes)
    var stream = Data(try saved.bytes(of: #require(saved.stream("Polygons6/Data"))))
    stream.replaceSubrange(try #require(stream.range(of: Data("POLYGONTYPE=Polygon".utf8))), with: Data("POLYGONTYPE=Polygom".utf8))
    let corrupted = try saved.patching(streams: ["Polygons6/Data": stream])
    #expect(throws: PcbWriteError.verificationFailed) { try edited.verifyPreservedStreams(corrupted) }
}

/// HELLO's (text 2) sub-block 1 as saved.
private func helloBlock(_ doc: PcbDocument) throws -> [UInt8] {
    let src = try #require(doc.board.texts.source(of: TextID(doc.board.document, 2)!))
    return doc.source.streams[Int(src.stream)].bytes.withUnsafeBytes { raw in
        let record = UnsafeRawBufferPointer(rebasing: raw[src.range])
        return Array(record[5..<5 + Int(record.le(1, UInt32.self))])
    }
}

/// Text box fields (pcb-editing `#text-frame`) in 232-, 240- and 252-byte records: each rewrites only its own bytes and reopens as set;
/// turning the box off clears only @230 (size, justification and margin kept as stored).
@Test(arguments: [232, 240, 252])
func textFrameFieldsRewriteOnlyTheirBytes(_ length: Int) async throws {
    let document = try await PcbDocument(data: PcbPrimitiveFixture.board(textLength: length, hello: PcbPrimitiveFixture.helloFrame(valid: length > 240 ? 1 : nil)))
    let id = try #require(TextID(document.board.document, 2)), before = try helloBlock(document)
    #expect(before.count == length && document.board.texts[id]?.frame == PcbText.Frame(width: 2_000_000, height: 1_000_000, justification: 5, margin: 50_000))
    let edits: [(String, (inout PcbText) -> Void, Set<Int>)] = [
        ("width", { $0.frame!.width = 2_500_000 }, Set(124..<128)), ("height", { $0.frame!.height = 1_500_000 }, Set(128..<132)),
        ("justification", { $0.frame!.justification = 9 }, [132]), ("margin", { $0.frame!.margin = -10_000 }, Set(111..<115)),
        ("off", { $0.frame = nil }, [230]),
    ]
    for (label, edit, bytes) in edits {
        var edited = document, row = try #require(edited.board.texts[id]); edit(&row)
        try edited.board.texts.update(id, to: row)
        let reopened = try await PcbDocument(data: try edited.verifiedPreservingData(), document: document.board.document)
        #expect(reopened.board.texts[id] == row, "\(label) reopens")
        let after = try helloBlock(reopened)
        let changed = Set(before.indices.filter { before[$0] != after[$0] })
        // A framed 252-byte record's snap point @244/@248 follows its box: the justification point J.
        let snap = length == 252 && row.frame != nil ? Set(244..<252) : []
        #expect(after.count == length && !changed.isEmpty && changed.isSubset(of: bytes.union(snap)), "\(label) bytes \(changed.sorted())")
        if let f = row.frame, length == 252 {
            func int(_ at: Int) -> Int64 { Int64(Int32(littleEndian: after[at..<at + 4].withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })) }
            let (col, rowIndex) = (Int64(f.justification - 1) / 3, Int64(f.justification - 1) % 3)
            #expect(int(244) == row.x + col * f.width / 2 && int(248) == row.y + (2 - rowIndex) * f.height / 2, "\(label) snap point")
        }
    }
}

/// A new box (pcb-editing `#text-frame`) starts from the stored justification and margin: @230 and the size change. On a 252-byte record
/// whose @240 is 0 (left-bottom whatever @132 holds) a justification sets @132 and @240 = 1.
@Test func textFrameTurnsOnAndSetsJustificationValid() async throws {
    let document = try await PcbDocument(data: PcbPrimitiveFixture.board(textLength: 252, hello: [132: [5], 240: [0], 111: [0x50, 0xC3, 0, 0]]))
    let id = try #require(TextID(document.board.document, 2)), before = try helloBlock(document)
    var on = document, row = try #require(on.board.texts[id])
    #expect(row.frame == nil)
    row.frame = .init(width: 2_000_000, height: 1_000_000, justification: 3, margin: 50_000)
    try on.board.texts.update(id, to: row)
    let framed = try await PcbDocument(data: try on.verifiedPreservingData(), document: document.board.document)
    #expect(framed.board.texts[id] == row)
    let middle = try helloBlock(framed)
    let changed = Set(before.indices.filter { before[$0] != middle[$0] })
    #expect(changed.contains(230) && changed.contains(124) && changed.contains(128) && changed.isSubset(of: Set([230] + Array(124..<132) + Array(244..<252))), "\(changed.sorted())")
    var justified = framed; row.frame!.justification = 2
    try justified.board.texts.update(id, to: row)
    let reopened = try await PcbDocument(data: try justified.verifiedPreservingData(), document: document.board.document)
    #expect(reopened.board.texts[id] == row)
    let after = try helloBlock(reopened)
    #expect(Set(middle.indices.filter { middle[$0] != after[$0] }).subtracting(244..<252) == [132, 240] && after[132] == 2 && after[240] == 1)
}

/// A text whose content length and box width change in one edit: the record resizes with the new content and the frame bytes, its
/// WideStrings6 copy follows, and the other texts reopen unchanged.
@Test func textContentAndFrameChangeTogether() async throws {
    let document = try await PcbDocument(data: PcbPrimitiveFixture.board(textLength: 252, hello: PcbPrimitiveFixture.helloFrame(valid: 1))), d = document.board.document
    let id = try #require(TextID(d, 2)), value = "HELLO, A LONGER TEXT"
    var edited = document, row = try #require(edited.board.texts[id])
    row.text = value; row.frame!.width = 2_500_000
    try edited.board.texts.update(id, to: row)
    let bytes = try edited.verifiedPreservingData()
    let reopened = try await PcbDocument(data: bytes, document: d)
    #expect(reopened.board.texts[id] == row)
    for slot: UInt32 in [0, 1, 3, 4] { let other = try #require(TextID(d, slot)); #expect(reopened.board.texts[other] == document.board.texts[other], "text \(slot)") }
    let saved = try CompoundFile(data: bytes)
    let wide: [UInt8] = Array(value.utf16).flatMap { little(Int($0), 2) } + [0, 0]
    #expect(Data(try saved.bytes(of: #require(saved.stream("WideStrings6/Data")))) == Data(little(0) + little(2 * value.utf16.count + 2) + wide))
}

/// Refused: a box in a record without the frame flag (230 bytes), a margin in offset mode (@231 = 1, the offset @133 being Likely),
/// an inverted text's box size; an inverted framed text's justification saves.
@Test func textFrameRefusals() async throws {
    func edit(_ data: Data, _ body: (inout PcbText) -> Void) async throws -> PcbDocument {
        var document = try await PcbDocument(data: data)
        let id = try #require(TextID(document.board.document, 2)); var row = try #require(document.board.texts[id]); body(&row)
        try document.board.texts.update(id, to: row)
        return document
    }
    let short = try await edit(PcbPrimitiveFixture.data) { $0.frame = .init(width: 2_000_000, height: 1_000_000, justification: 5) }
    #expect(throws: PcbWriteError.unsupported(RecordEncoder.textFrameRefusal)) { try short.preservingData() }
    let offset = try await edit(PcbPrimitiveFixture.board(textLength: 252, hello: PcbPrimitiveFixture.helloFrame(valid: 1, offset: true))) { $0.frame!.margin = 10_000 }
    #expect(throws: PcbWriteError.unsupported("text box offset mode")) { try offset.preservingData() }
    let inverted = PcbPrimitiveFixture.board(textLength: 252, hello: PcbPrimitiveFixture.helloFrame(valid: 1, inverted: true))
    let sized = try await edit(inverted) { $0.frame!.width = 2_500_000 }
    #expect(throws: PcbWriteError.unsupported("inverted text box")) { try sized.preservingData() }
    let unframed = try await edit(inverted) { $0.frame = nil }
    #expect(throws: PcbWriteError.unsupported("inverted text box")) { try unframed.preservingData() }
    let justified = try await edit(inverted) { $0.frame!.justification = 1 }
    let reopened = try await PcbDocument(data: try justified.verifiedPreservingData(), document: justified.board.document)
    #expect(reopened.board.texts[TextID(justified.board.document, 2)!]?.frame?.justification == 1)
}

// MARK: Structural saves (batch B plan, B1): tracks, arcs, vias and fills removed or appended.

/// A board with Header counts (a structural splice needs them): four tracks on Top (net 0 on track 1), two Top-Bottom vias, one
/// arc, one fill; `PrimitiveGuids` for every track and via plus an unknown kind; `UniqueIDPrimitiveInformation` naming tracks 1 and
/// 3 and pad 0; `ExtendedPrimitiveInformation` with a mask entry for track 0. `extra` streams are added (a refusal stream).
private enum StructuralFixture {
    static func header(_ layer: UInt8, net: Int = 0xFFFF) -> [UInt8] { [layer] + little(0x0C, 2) + little(net, 2) + little(0xFFFF, 2) + little(0xFFFF, 2) + little(-1) }
    static func track(_ i: Int) -> [UInt8] {
        let payload = header(1, net: i == 1 ? 0 : 0xFFFF) + [i * 100, 0, i * 100 + 50, 0, 10 + i].flatMap { little($0) } + [UInt8](repeating: UInt8(0x40 + i), count: 8) + little(0x0100_0001)
        return [4] + little(payload.count) + payload
    }
    static func via(_ i: Int) -> [UInt8] {
        let payload = header(74) + [i * 300, 500, 50, 20].flatMap { little($0) } + [1, 32] + [UInt8](repeating: UInt8(0x60 + i), count: 41)
        return [3] + little(payload.count) + payload
    }
    static let arc: [UInt8] = {
        let payload = header(1) + [700, 700, 30].flatMap { little($0) } + little(0, 8) + little(Int(truncatingIfNeeded: Double(90).bitPattern), 8) + little(4) + [UInt8](repeating: 0, count: 7) + little(0x0100_0001)
        return [1] + little(payload.count) + payload
    }()
    static let fill: [UInt8] = {
        let payload = header(1) + [800, 800, 900, 850].flatMap { little($0) } + little(0, 8) + [UInt8](repeating: 0, count: 5) + little(0x0100_0001)
        return [6] + little(payload.count) + payload
    }()
    static func guid(_ kind: Int, _ ordinal: Int) -> [UInt8] { little(kind) + little(ordinal) + (0..<16).map { UInt8(truncatingIfNeeded: kind + ordinal * 16 + $0) } }
    static let guids: [UInt8] = (0..<4).flatMap { guid(0x1004, $0) } + (0..<2).flatMap { guid(0x0F03, $0) } + guid(0x0309, 0)
    static func data(extra: [(path: String, bytes: [UInt8])] = []) -> Data {
        Data(TestCFB([
            ("Board6/Header", little(1)), ("Board6/Data", prop("|LAYER1NAME=Top|LAYER32NAME=Bottom")),
            ("Nets6/Header", little(1)), ("Nets6/Data", prop("|NAME=GND")),
            ("Tracks6/Header", little(4)), ("Tracks6/Data", (0..<4).flatMap(track)),
            ("Vias6/Header", little(2)), ("Vias6/Data", (0..<2).flatMap(via)),
            ("Arcs6/Header", little(1)), ("Arcs6/Data", arc), ("Fills6/Header", little(1)), ("Fills6/Data", fill),
            ("PrimitiveGuids/Header", little(7)), ("PrimitiveGuids/Data", guids),
            ("UniqueIDPrimitiveInformation/Header", little(3)),
            ("UniqueIDPrimitiveInformation/Data", prop("|PRIMITIVEINDEX=1|PRIMITIVEOBJECTID=Track|UNIQUEID=AAAAAAAA") + prop("|PRIMITIVEINDEX=3|PRIMITIVEOBJECTID=Track|UNIQUEID=BBBBBBBB") + prop("|PRIMITIVEINDEX=0|PRIMITIVEOBJECTID=Pad|UNIQUEID=CCCCCCCC")),
            ("ExtendedPrimitiveInformation/Header", little(1)),
            ("ExtendedPrimitiveInformation/Data", prop("|PRIMITIVEINDEX=0|PRIMITIVEOBJECTID=Track|TYPE=Mask|SOLDERMASKEXPANSIONMODE=Rule|PASTEMASKEXPANSIONMODE=None")),
            ("Unknown/Data", [1, 2, 3, 4, 5]),
        ] + extra).bytes)
    }
    static func streams(_ data: Data) throws -> [String: Data] {
        let file = try CompoundFile(data: data)
        return Dictionary(file.streams.map { ($0.path, Data(file.bytes(of: $0))) }, uniquingKeysWith: { first, _ in first })
    }
}

/// Track 2 removed, a track appended with track 1 as its template (its source record, as `BoardDelta.applied` sets from `like`)
/// and a via appended without a template (the fixture's short via records save no removed-land map, so no sibling is compatible
/// with the new via's map and the minimal form is written): the records splice, the Header counts follow, the GUID entries
/// renumber (track 3 to 2, two new entries last), the UniqueID table renumbers track 3, the mask entry of track 0 (below the
/// removal) stays, every other stream is byte for byte the source, and the file reopens with the rows in order.
@Test func structuralSaveSplicesRecordsAndRenumbersSideStreams() async throws {
    let source = StructuralFixture.data()
    var document = try await PcbDocument(data: source)
    let id = document.board.document
    let template = try #require(document.board.tracks[TrackID(id, 1)!])
    var stub = template; stub.startX = 1000; stub.endX = 1500; stub.header.net = nil
    try document.board.tracks.remove(TrackID(id, 2)!)
    _ = document.board.tracks.append(stub, source: document.board.tracks.source(of: TrackID(id, 1)!)!)
    let via = Via.altiumDefault(x: 2000, y: 2000)
    _ = document.board.vias.append(via)
    #expect(document.primitivesEdited)
    let bytes = try document.verifiedPreservingData()
    let saved = try StructuralFixture.streams(bytes), original = try StructuralFixture.streams(source)
    #expect(Set(saved.keys) == Set(original.keys))
    var expectedTrack = Data(StructuralFixture.track(1))
    expectedTrack.replaceSubrange(18..<22, with: little(1000)); expectedTrack.replaceSubrange(26..<30, with: little(1500)); expectedTrack.replaceSubrange(8..<10, with: little(0xFFFF, 2))
    // The fixture's opaque bytes @33-40 hold the union index @36: the clone leaves its template's union.
    expectedTrack.replaceSubrange(5 + 36..<5 + 40, with: [0, 0, 0, 0])
    #expect(saved["Tracks6/Data"] == Data([0, 1, 3].flatMap(StructuralFixture.track)) + expectedTrack)
    #expect(saved["Tracks6/Header"] == Data(little(4)))
    #expect(saved["Vias6/Data"] == Data((0..<2).flatMap(StructuralFixture.via)) + (try PcbRecordCodec.via(via, original: nil, raw: nil)), "the minimal via after the two records")
    #expect(saved["Vias6/Header"] == Data(little(3)))
    let guids = try #require(saved["PrimitiveGuids/Data"])
    let kept: [UInt8] = StructuralFixture.guid(0x1004, 0) + StructuralFixture.guid(0x1004, 1) + (StructuralFixture.guid(0x1004, 3).prefix(4) + little(2) + StructuralFixture.guid(0x1004, 3).dropFirst(8))
        + StructuralFixture.guid(0x0F03, 0) + StructuralFixture.guid(0x0F03, 1) + StructuralFixture.guid(0x0309, 0)
    #expect(guids.count == 8 * 24 && Array(guids.prefix(kept.count)) == kept)
    #expect(Array(guids[kept.count..<kept.count + 8]) == little(0x1004) + little(3) && Array(guids[kept.count + 24..<kept.count + 32]) == little(0x0F03) + little(2))
    #expect(saved["PrimitiveGuids/Header"] == Data(little(8)))
    // A renumbered record carries its PRIMITIVEINDEX last (`libraryEditedBlock`, as the PcbLib writer's edits do); the others keep their bytes.
    #expect(saved["UniqueIDPrimitiveInformation/Data"] == Data(prop("|PRIMITIVEINDEX=1|PRIMITIVEOBJECTID=Track|UNIQUEID=AAAAAAAA") + prop("|PRIMITIVEOBJECTID=Track|UNIQUEID=BBBBBBBB|PRIMITIVEINDEX=2") + prop("|PRIMITIVEINDEX=0|PRIMITIVEOBJECTID=Pad|UNIQUEID=CCCCCCCC")))
    #expect(saved["UniqueIDPrimitiveInformation/Header"] == Data(little(3)))
    for path in original.keys where !["Tracks6/Data", "Tracks6/Header", "Vias6/Data", "Vias6/Header", "PrimitiveGuids/Data", "PrimitiveGuids/Header", "UniqueIDPrimitiveInformation/Data"].contains(path) {
        #expect(saved[path] == original[path], "\(path)")
    }
    let reopened = try await PcbDocument(data: bytes, document: id)
    // The fixture's Board6 declares no Multi-Layer: every via reports it as opened, the appended one too.
    #expect(reopened.problems.count == document.problems.count + 1 && reopened.problems.allSatisfy { $0.description.hasSuffix("unknownLayer(16973839)") }, "\(reopened.problems)")
    #expect(PcbDocument.samePrimitives(reopened.board, document.board) && PcbDocument.samePrimitives(document.board, reopened.board))
    #expect(reopened.board.tracks.count == 4 && Array(reopened.board.tracks.ids).map(\.slot) == [0, 1, 2, 3] && reopened.board.tracks[TrackID(id, 3)!]?.startX == 1000)
    // The same twice: the reserved identities make a check and the save write the same bytes.
    #expect(try document.verifiedPreservingData() == bytes)
}

/// The union fields a clone zeroes, against the LimeSDR ASCII export (its UNIONINDEX equals these bytes in all 2,099 vias):
/// a via's is the uint16 @70-71 (72 LimeSDR vias hold unions 256 and up with byte 70 zero), not byte 70 alone; the flag byte
/// @72 (0x10 on DM3370's 407 union vias) stays. A fill clone zeroes @37-41 (DF-793).
@Test func structuralCloneLeavesItsUnion() {
    var via = Data([3] + little(203) + [UInt8](repeating: 0, count: 203)); via[5 + 71] = 1; via[5 + 72] = 0x10
    let left = PcbDocument.StructuralKind.vias.leavingUnion(via)
    #expect(Array(left[5 + 70..<5 + 73]) == [0, 0, 0x10])
    var fill = Data([6] + little(46) + [UInt8](repeating: 0, count: 46)); fill.replaceSubrange(5 + 37..<5 + 42, with: [1, 2, 3, 4, 5])
    #expect(Array(PcbDocument.StructuralKind.fills.leavingUnion(fill)[5 + 37..<5 + 42]) == [0, 0, 0, 0, 0])
}

/// Via 0 removed and a via appended with via 1 as its template: Vias6 holds via 1 and the clone (its union bytes @70-71 zeroed),
/// the 0x0F03 GUID entries renumber (via 0 dropped, via 1 to 0, the new entry 1 last), the track entries keep their bytes, and
/// the file reopens with the rows in order. A removal alone saves too.
@Test func structuralViaRemovalAndReplacementSave() async throws {
    let source = StructuralFixture.data()
    for append in [false, true] {
        var document = try await PcbDocument(data: source)
        let id = document.board.document
        var clone = try #require(document.board.vias[ViaID(id, 1)!]); clone.x = 5000
        try document.board.vias.remove(ViaID(id, 0)!)
        if append { _ = document.board.vias.append(clone, source: document.board.vias.source(of: ViaID(id, 1)!)!) }
        let bytes = try document.verifiedPreservingData()
        let saved = try StructuralFixture.streams(bytes)
        var expectedClone = Data(StructuralFixture.via(1)); expectedClone.replaceSubrange(18..<22, with: little(5000)); expectedClone[5 + 70] = 0; expectedClone[5 + 71] = 0
        #expect(saved["Vias6/Data"] == Data(StructuralFixture.via(1)) + (append ? expectedClone : Data()))
        #expect(saved["Vias6/Header"] == Data(little(append ? 2 : 1)))
        let guids = try #require(saved["PrimitiveGuids/Data"])
        let kept: [UInt8] = (0..<4).flatMap { StructuralFixture.guid(0x1004, $0) } + (StructuralFixture.guid(0x0F03, 1).prefix(4) + little(0) + StructuralFixture.guid(0x0F03, 1).dropFirst(8))
            + StructuralFixture.guid(0x0309, 0)
        #expect(guids.count == (append ? 7 : 6) * 24 && Array(guids.prefix(kept.count)) == kept)
        if append { #expect(Array(guids[kept.count..<kept.count + 8]) == little(0x0F03) + little(1)) }
        #expect(saved["Tracks6/Data"] == Data((0..<4).flatMap(StructuralFixture.track)))
        let reopened = try await PcbDocument(data: bytes, document: id)
        #expect(PcbDocument.samePrimitives(reopened.board, document.board) && PcbDocument.samePrimitives(document.board, reopened.board))
        #expect(reopened.board.vias.count == (append ? 2 : 1) && reopened.board.vias[ViaID(id, 0)!]?.x == 300 && (!append || reopened.board.vias[ViaID(id, 1)!]?.x == 5000))
    }
}

/// An appended track without a `like` source takes a sibling outside a union on its layer before a union member: track 1
/// (union 0) over track 0 (union 0x40 @36), its opaque bytes kept.
@Test func structuralAppendPrefersATemplateOutsideAUnion() async throws {
    var outside = StructuralFixture.track(1); outside.replaceSubrange(5 + 36..<5 + 40, with: [0, 0, 0, 0])
    let data = Data(TestCFB([("Board6/Header", little(1)), ("Board6/Data", prop("|LAYER1NAME=Top|LAYER32NAME=Bottom")),
                             ("Tracks6/Header", little(2)), ("Tracks6/Data", StructuralFixture.track(0) + outside)]).bytes)
    var document = try await PcbDocument(data: data)
    let id = document.board.document
    var track = try #require(document.board.tracks[TrackID(id, 0)!]); track.startX = 7000
    _ = document.board.tracks.append(track)
    let saved = try StructuralFixture.streams(try document.verifiedPreservingData())
    let appended = try #require(saved["Tracks6/Data"]).dropFirst(2 * outside.count)
    #expect(appended.count == outside.count && appended[appended.startIndex + 5 + 33] == 0x41 && appended[appended.startIndex + 5 + 36] == 0, "track 1 is the template")
}

/// Each refusal of plan B1 left after DF-791, with the stream named: a removal of a kind is refused when a stream the writer does
/// not renumber names that kind at or above the removed ordinal; an append of the same kind on the same board is not refused.
/// (`Connections6` removals save since D9: `Connections6WriterTests`.)
@Test(arguments: [
    ("SharedUnion", "props"), ("Mystery", "props"),
]) func structuralRemovalRefusals(_ stream: String, _ framing: String) async throws {
    let record: [UInt8]
    switch stream {
    case "SharedUnion": record = prop("|UNIONINDEX=1|PRIMITIVEINDEX=3")
    case "Mystery": record = prop("|SOMETHING=1|PRIMITIVEINDEX=3")
    default: record = prop("|PRIMITIVEINDEX=3|PRIMITIVEOBJECTID=Track|TYPE=Mask|SOLDERMASKEXPANSIONMODE=Rule|PASTEMASKEXPANSIONMODE=None")
    }
    let extra: [(path: String, bytes: [UInt8])] = stream == "ExtendedPrimitiveInformation" ? [] : [(stream + "/Header", little(1)), (stream + "/Data", record)]
    var data = StructuralFixture.data(extra: extra)
    if stream == "ExtendedPrimitiveInformation" {
        data = Data(TestCFB([("Board6/Header", little(1)), ("Board6/Data", prop("|LAYER1NAME=Top|LAYER32NAME=Bottom")), ("Tracks6/Header", little(4)), ("Tracks6/Data", (0..<4).flatMap(StructuralFixture.track)),
                             ("ExtendedPrimitiveInformation/Header", little(1)), ("ExtendedPrimitiveInformation/Data", record)]).bytes)
    }
    let opened = try await PcbDocument(data: data)
    let id = opened.board.document
    var removal = opened
    try removal.board.tracks.remove(TrackID(id, 1)!)
    let error = #expect(throws: PcbWriteError.self) { try removal.preservingData() }
    guard case let .unsupported(reason)? = error else { Issue.record("\(stream): no refusal"); return }
    #expect(reason.contains("not saved yet") && reason.lowercased().contains(stream == "ExtendedPrimitiveInformation" ? "mask side table" : stream.lowercased()), "\(stream): \(reason)")
    var append = opened
    _ = append.board.tracks.append(try #require(opened.board.tracks[TrackID(id, 0)!]))
    let bytes = try append.verifiedPreservingData()
    let reopened = try await PcbDocument(data: bytes, document: id)
    #expect(PcbDocument.samePrimitives(reopened.board, append.board), "\(stream): an append is not refused")
}

/// B1838 (DM3370's repour refused: the mask side table names a region past the removed pour pieces): a removal below a
/// mask-table entry saves with the entry renumbered, a removed row's own entry is dropped (Header count following), and the
/// reopen equals `boardAsSaved`.
@Test(arguments: [(1, [2]), (3, [])]) func structuralRemovalRenumbersMaskSideTable(_ removed: Int, _ want: [UInt32]) async throws {
    let record = prop("|PRIMITIVEINDEX=3|PRIMITIVEOBJECTID=Track|TYPE=Mask|SOLDERMASKEXPANSIONMODE=Rule|PASTEMASKEXPANSIONMODE=None")
    let data = Data(TestCFB([("Board6/Header", little(1)), ("Board6/Data", prop("|LAYER1NAME=Top|LAYER32NAME=Bottom")), ("Tracks6/Header", little(4)), ("Tracks6/Data", (0..<4).flatMap(StructuralFixture.track)),
                             ("ExtendedPrimitiveInformation/Header", little(1)), ("ExtendedPrimitiveInformation/Data", record)]).bytes)
    let opened = try await PcbDocument(data: data)
    #expect(opened.board.primitiveMasks["Track"].map { Array($0.keys) } == [3])
    var removal = opened
    try removal.board.tracks.remove(TrackID(opened.board.document, UInt32(removed))!)
    let bytes = try removal.verifiedPreservingData()
    try await removal.verifySaved(bytes)
    let reopened = try await PcbDocument(data: bytes, document: opened.board.document)
    #expect(reopened.board.tracks.count == 3 && reopened.board.maskIssues.isEmpty)
    #expect((reopened.board.primitiveMasks["Track"].map { Array($0.keys) } ?? []) == want, "\(reopened.board.primitiveMasks)")
    let header = try StructuralFixture.streams(bytes)["ExtendedPrimitiveInformation/Header"]
    #expect(header == Data(little(want.count)), "Header count")
}

/// The propblock texts of a side stream (`Dimensions6` records carry a two-byte prefix), as the sweep's `prop` writes them.
private func sideRecords(_ data: Data?, prefixed: Bool = false) -> [String] {
    guard var data else { return [] }
    var out: [String] = []
    while data.count >= 4 + (prefixed ? 2 : 0) {
        if prefixed { data = data.dropFirst(2) }
        let length = Int(data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }) & 0xFFFFFF
        let payload = data.dropFirst(4).prefix(length)
        out.append(String(decoding: payload.last == 0 ? payload.dropLast() : payload, as: UTF8.self))
        data = data.dropFirst(4 + length)
    }
    return out
}

/// DF-791: a removal saves when a classified side stream names the kind at or above the removed ordinal: the surviving ordinals
/// are renumbered (the edited key last, as the PcbLib writer spells it; a dimension's value in place), a record naming the removed
/// row is dropped with the Header count lowered, every other stream and record is byte for byte, and the file reopens equal by
/// order (`boardAsSaved`: the live dimension records with their references renumbered). Track 1 is removed (3 becomes 2), or via
/// 0 (1 becomes 0) for the via tables.
@Test(arguments: [
    ("CustomMaskShapes", ["|PRIMITIVEOBJECTID=Track|PRIMITIVEINDEX=3|SPM0.LAYER=TOPSOLDER|SPM0.SHAPE=ROUND", "|PRIMITIVEOBJECTID=Track|PRIMITIVEINDEX=1|SPM0.LAYER=TOPSOLDER", "|PRIMITIVEINDEX=1|SPM0.LAYER=TOPPASTE"],
     ["|PRIMITIVEOBJECTID=Track|SPM0.LAYER=TOPSOLDER|SPM0.SHAPE=ROUND|PRIMITIVEINDEX=2", "|PRIMITIVEINDEX=1|SPM0.LAYER=TOPPASTE"]),
    ("ViaStructures", ["|PRIMITIVEINDEX=1|VIASTRUCTUREINDEX=0", "|PRIMITIVEINDEX=0|VIASTRUCTUREINDEX=0"], ["|VIASTRUCTUREINDEX=0|PRIMITIVEINDEX=0"]),
    ("PadViaLibraryLinks", ["|PRIMITIVEINDEX=1|PRIMITIVEOBJECTID=Via|TEMPLATELINK.LIBRARYID={X}", "|PRIMITIVEINDEX=0|PRIMITIVEOBJECTID=Via|TEMPLATELINK.LIBRARYID={X}"],
     ["|PRIMITIVEOBJECTID=Via|TEMPLATELINK.LIBRARYID={X}|PRIMITIVEINDEX=0"]),
    ("Dimensions6", ["|RECORD=Dimension|DIMENSIONKIND=1|REFERENCE0PRIM=3|REFERENCE0OBJECTID=4|REFERENCE1PRIM=1|REFERENCE1OBJECTID=2|REFERENCES_COUNT=2", "|RECORD=Dimension|DIMENSIONKIND=1|REFERENCE0PRIM=0|REFERENCE0OBJECTID=4|REFERENCES_COUNT=1"],
     ["|RECORD=Dimension|DIMENSIONKIND=1|REFERENCE0PRIM=2|REFERENCE0OBJECTID=4|REFERENCE1PRIM=1|REFERENCE1OBJECTID=2|REFERENCES_COUNT=2", "|RECORD=Dimension|DIMENSIONKIND=1|REFERENCE0PRIM=0|REFERENCE0OBJECTID=4|REFERENCES_COUNT=1"]),
    ("TClearanceViolation", ["|DESCRIPTION=x|RULEINDEX=0|PRIM1ID=Pad|PRIM1INDEX=0|PRIM2ID=Track|PRIM2INDEX=3", "|DESCRIPTION=y|RULEINDEX=0|PRIM1ID=Track|PRIM1INDEX=1|PRIM2ID=Track|PRIM2INDEX=2", "|DESCRIPTION=z|RULEINDEX=0|PRIM1ID=Arc|PRIM1INDEX=0"],
     ["|DESCRIPTION=x|RULEINDEX=0|PRIM1ID=Pad|PRIM1INDEX=0|PRIM2ID=Track|PRIM2INDEX=2", "|DESCRIPTION=z|RULEINDEX=0|PRIM1ID=Arc|PRIM1INDEX=0"]),
    ("WaivedViolations", ["|RULEINDEX=3|PRIM1KIND=Track|PRIM1INDEX=2|PRIM2KIND=Net|PRIM2INDEX=5|COMMENT=c", "|RULEINDEX=3|PRIM1KIND=Track|PRIM1INDEX=1"],
     ["|RULEINDEX=3|PRIM1KIND=Track|PRIM2KIND=Net|PRIM2INDEX=5|COMMENT=c|PRIM1INDEX=1"]),
]) func structuralRemovalRenumbersClassifiedSideStreams(_ stream: String, _ records: [String], _ expected: [String]) async throws {
    let via = stream == "ViaStructures" || stream == "PadViaLibraryLinks", prefixed = stream == "Dimensions6"
    let data = StructuralFixture.data(extra: [(stream + "/Header", little(records.count)), (stream + "/Data", records.flatMap { (prefixed ? little(0, 2) : []) + prop($0) })])
    let source = try StructuralFixture.streams(data)
    var document = try await PcbDocument(data: data)
    let id = document.board.document
    if via { try document.board.vias.remove(ViaID(id, 0)!) } else { try document.board.tracks.remove(TrackID(id, 1)!) }
    let bytes = try document.verifiedPreservingData()
    let saved = try StructuralFixture.streams(bytes)
    #expect(sideRecords(saved[stream + "/Data"], prefixed: prefixed) == expected, "\(stream): records")
    #expect(saved[stream + "/Header"] == Data(little(expected.count)), "\(stream): Header count")
    let rewritten = Set([via ? "vias6" : "tracks6", "primitiveguids", "uniqueidprimitiveinformation", stream.lowercased()])
    for (path, want) in source where !rewritten.contains(String(path.lowercased().split(separator: "/")[0])) {
        #expect(saved[path] == want, "\(stream): \(path) differs")
    }
    let reopened = try await PcbDocument(data: bytes, document: id)
    #expect(PcbDocument.samePrimitives(reopened.board, try document.boardAsSaved()), "\(stream): the reopened rows differ")
    #expect(reopened.board.tracks.count == (via ? 4 : 3) && reopened.board.vias.count == (via ? 1 : 2))
}

/// DF-1120: a dimension reference to the removed row names no object, as Altium stores a free reference (`PRIM`, `OBJECTID`,
/// `ANCHOR` -1, `OBJECTSTRING` `NoObject`; the keys a record lacks stay absent), its point and `REFERENCES_COUNT` kept: here
/// both references of record 0 go; record 1's via reference stays and its later track renumbers. The other kind's removal
/// only renumbers. The reopen equals `boardAsSaved()`, the save verifying against the computed record.
@Test func structuralRemovalFreesADimensionReferenceToTheRemovedRow() async throws {
    let both = "|RECORD=Dimension|DIMENSIONKIND=1|REFERENCES_COUNT=2|REFERENCE0PRIM=1|REFERENCE0OBJECTID=4|REFERENCE0OBJECTSTRING=Track|REFERENCE0POINTX=10mil"
        + "|REFERENCE0POINTY=20mil|REFERENCE0ANCHOR=2|REFERENCE1PRIM=1|REFERENCE1OBJECTID=4|REFERENCE1OBJECTSTRING=Track|REFERENCE1POINTX=30mil|REFERENCE1POINTY=20mil|REFERENCE1ANCHOR=1"
    let mixed = "|RECORD=Dimension|DIMENSIONKIND=1|REFERENCE0PRIM=1|REFERENCE0OBJECTID=3|REFERENCE1PRIM=3|REFERENCE1OBJECTID=4|REFERENCES_COUNT=2"
    let data = StructuralFixture.data(extra: [("Dimensions6/Header", little(2)), ("Dimensions6/Data", [both, mixed].flatMap { little(0, 2) + prop($0) })])
    var document = try await PcbDocument(data: data)
    let id = document.board.document
    var via = document
    try via.board.vias.remove(ViaID(id, 0)!)
    #expect(sideRecords(try StructuralFixture.streams(try via.verifiedPreservingData())["Dimensions6/Data"], prefixed: true)
            == [both, mixed.replacingOccurrences(of: "REFERENCE0PRIM=1", with: "REFERENCE0PRIM=0")])
    try document.board.tracks.remove(TrackID(id, 1)!)
    let bytes = try document.verifiedPreservingData()
    let free = both.replacingOccurrences(of: "PRIM=1|", with: "PRIM=-1|").replacingOccurrences(of: "OBJECTID=4", with: "OBJECTID=-1")
        .replacingOccurrences(of: "OBJECTSTRING=Track", with: "OBJECTSTRING=NoObject").replacingOccurrences(of: #"ANCHOR=\d"#, with: "ANCHOR=-1", options: .regularExpression)
    #expect(sideRecords(try StructuralFixture.streams(bytes)["Dimensions6/Data"], prefixed: true) == [free, mixed.replacingOccurrences(of: "REFERENCE1PRIM=3", with: "REFERENCE1PRIM=2")])
    let reopened = try await PcbDocument(data: bytes, document: id).board, saved = try document.boardAsSaved()
    #expect(reopened.dimensionRecords == saved.dimensionRecords && reopened.dimensionRecords.count == 2)
    #expect(reopened.dimensionRecords[0].values.referencesCount == 2 && reopened.dimensionRecords[0].values.references == [.init(x: 100_000, y: 200_000), .init(x: 300_000, y: 200_000)])
}

/// An edited dimension in a renumbered Dimensions6 (the rewrite shorter than the opened stream: 10 becomes 9, the unit shorter)
/// saves with the edit, verifies against the rewrite and reopens equal.
@Test func structuralRemovalRenumbersAnEditedDimension() async throws {
    let record = little(0, 2) + prop("|RECORD=Dimension|DIMENSIONKIND=1|REFERENCE0PRIM=10|REFERENCE0OBJECTID=4|TEXTDIMENSIONUNIT=Millimeters|REFERENCES_COUNT=1")
    let data = Data(TestCFB([("Board6/Header", little(1)), ("Board6/Data", prop("|LAYER1NAME=Top|LAYER32NAME=Bottom")), ("Tracks6/Header", little(11)), ("Tracks6/Data", (0..<11).flatMap(StructuralFixture.track)),
                             ("Dimensions6/Header", little(1)), ("Dimensions6/Data", record)]).bytes)
    var document = try await PcbDocument(data: data)
    let id = document.board.document
    document.board.dimensionRecords[0] = try PcbDocument.dimensionRecord(document.board.dimensionRecords[0], setting: ["TEXTDIMENSIONUNIT": .text("Mils")])
    try document.board.tracks.remove(TrackID(id, 3)!)
    let bytes = try document.verifiedPreservingData()
    #expect(sideRecords(try StructuralFixture.streams(bytes)["Dimensions6/Data"], prefixed: true)
            == ["|RECORD=Dimension|DIMENSIONKIND=1|REFERENCE0PRIM=9|REFERENCE0OBJECTID=4|TEXTDIMENSIONUNIT=Mils|REFERENCES_COUNT=1"])
    let reopened = try await PcbDocument(data: bytes, document: id)
    let saved = try document.boardAsSaved()
    #expect(PcbDocument.samePrimitives(reopened.board, saved) && reopened.board.dimensionRecords == saved.dimensionRecords)
    #expect(reopened.board.tracks.count == 10)
}

/// A scanned side stream that does not cut into whole records (here a violation record cut short) refuses a removal, named.
@Test func structuralRemovalRefusesACutProblem() async throws {
    let stream = prop("|DESCRIPTION=x|RULEINDEX=0|PRIM1ID=Pad|PRIM1INDEX=0") + little(400) + Array("|PRIM1ID=Track|PRIM1INDEX=3".utf8)
    var document = try await PcbDocument(data: StructuralFixture.data(extra: [("TClearanceViolation/Header", little(2)), ("TClearanceViolation/Data", stream)]))
    try document.board.tracks.remove(TrackID(document.board.document, 1)!)
    #expect(throws: PcbWriteError.unsupported("Removing a track is not saved yet: TClearanceViolation/Data does not cut into whole records")) { try document.preservingData() }
}

/// The pad and text fixture (`PcbPrimitiveFixture`) with Header counts, a `PrimitiveGuids` entry per pad and text and a UniqueID
/// record naming pad 3. `hello`: bytes put into HELLO's record (`wideTail` then gives REF and UNION wide entries 1 and 2).
private func padTextBoard(hello: [Int: [UInt8]] = [:], textLength: Int = 230) -> Data {
    let guids = (0..<5).flatMap { StructuralFixture.guid(0x0E02, $0) } + (0..<5).flatMap { StructuralFixture.guid(0x1105, $0) }
    return PcbPrimitiveFixture.board(streams: [("Pads6/Header", little(5)), ("Texts6/Header", little(5)), ("WideStrings6/Header", little(hello.isEmpty ? 1 : 3)),
                                               ("PrimitiveGuids/Header", little(10)), ("PrimitiveGuids/Data", guids), ("UniqueIDPrimitiveInformation/Header", little(1)),
                                               ("UniqueIDPrimitiveInformation/Data", prop("|PRIMITIVEINDEX=3|PRIMITIVEOBJECTID=Pad|UNIQUEID=DDDDDDDD"))],
                                     wideTail: !hello.isEmpty, textLength: textLength, hello: hello)
}

/// One region (Top, KIND=0, free) on (0, 0), (100, 0), (100, 100) mil in both tables, with a `PrimitiveGuids` entry each;
/// `twin` false leaves out ShapeBasedRegions6 (not slot-aligned).
private func regionBoard(twin: Bool = true) -> Data {
    let points = [(0, 0), (1_000_000, 0), (1_000_000, 1_000_000)]
    let prefix = [UInt8(1)] + little(0x0C, 2) + little(0xFFFF, 2) + little(0xFFFF, 2) + little(0xFFFF, 2) + little(-1) + [UInt8](repeating: 0, count: 5) + prop("|KIND=0")
    let plain = prefix + little(3) + points.flatMap { little(Int(truncatingIfNeeded: Double($0.0).bitPattern), 8) + little(Int(truncatingIfNeeded: Double($0.1).bitPattern), 8) }
    let shape = prefix + little(3) + (points + [points[0]]).flatMap { [UInt8(0)] + [$0.0, $0.1, 0, 0, 0].flatMap { little($0) } + little(0, 8) + little(0, 8) }
    return Data(TestCFB([("Board6/Header", little(1)), ("Board6/Data", prop("|LAYER1NAME=Top|LAYER32NAME=Bottom")),
                         ("Regions6/Header", little(1)), ("Regions6/Data", [11] + little(plain.count) + plain),
                         ("PrimitiveGuids/Header", little(twin ? 2 : 1)), ("PrimitiveGuids/Data", StructuralFixture.guid(0x1359, 0) + (twin ? StructuralFixture.guid(0x1459, 0) : []))]
                        + (twin ? [("ShapeBasedRegions6/Header", little(1)), ("ShapeBasedRegions6/Data", [11] + little(shape.count) + shape)] : [])).bytes)
}

/// Saves `document`, checks the reopen is equal by order and every stream but `changed` is byte for byte `source`'s; returns the
/// saved streams and the reopened board.
private func savedStructurally(_ document: PcbDocument, _ source: Data, changed: Set<String>, sourceLocation: SourceLocation = #_sourceLocation) async throws -> ([String: Data], Board) {
    let bytes = try document.verifiedPreservingData()
    let saved = try StructuralFixture.streams(bytes), original = try StructuralFixture.streams(source)
    #expect(Set(saved.keys) == Set(original.keys), sourceLocation: sourceLocation)
    for path in original.keys where !changed.contains(path) { #expect(saved[path] == original[path], "\(path)", sourceLocation: sourceLocation) }
    let reopened = try await PcbDocument(data: bytes, document: document.board.document)
    #expect(PcbDocument.samePrimitives(reopened.board, document.board) && PcbDocument.samePrimitives(document.board, reopened.board), sourceLocation: sourceLocation)
    #expect(try document.verifiedPreservingData() == bytes, "the reserved identities give the same bytes twice", sourceLocation: sourceLocation)
    return (saved, reopened.board)
}

/// Pads (DF-751): pad 1 removed, pad 3 cloned (its stack shared), a pad appended with its own new stack (cloned from pad 3's
/// record, its stack block written from the new stack), and a removal plus an append. Pads6 splices, the 0x0E02 GUID entries
/// renumber with one new entry per appended pad, the UniqueID record of pad 3 follows, other streams stay byte for byte. Pad
/// stacks: a kept pad cannot take the appended stack, and an unreferenced stack edit still refuses.
@Test func structuralPadSavesWithItsStack() async throws {
    let source = padTextBoard()
    let opened = try await PcbDocument(data: source), id = opened.board.document
    let template = try #require(opened.board.pads[PadID(id, 3)!]), like = try #require(opened.board.pads.source(of: PadID(id, 3)!))
    func guid(_ o: Int, _ n: Int) -> [UInt8] { Array(StructuralFixture.guid(0x0E02, o).prefix(4)) + little(n) + Array(StructuralFixture.guid(0x0E02, o).dropFirst(8)) }
    let texts = (0..<5).flatMap { StructuralFixture.guid(0x1105, $0) }
    var removal = opened
    try removal.board.pads.remove(PadID(id, 1)!)
    var (saved, reopened) = try await savedStructurally(removal, source, changed: ["Pads6/Data", "Pads6/Header", "PrimitiveGuids/Data", "PrimitiveGuids/Header", "UniqueIDPrimitiveInformation/Data"])
    #expect(saved["Pads6/Header"] == Data(little(4)) && saved["PrimitiveGuids/Header"] == Data(little(9)))
    #expect(saved["PrimitiveGuids/Data"] == Data(StructuralFixture.guid(0x0E02, 0) + guid(2, 1) + guid(3, 2) + guid(4, 3) + texts))
    #expect(saved["UniqueIDPrimitiveInformation/Data"] == Data(prop("|PRIMITIVEOBJECTID=Pad|UNIQUEID=DDDDDDDD|PRIMITIVEINDEX=2")))
    #expect(reopened.pads.count == 4 && reopened.padStacks.count == 2)

    for newStack in [false, true] {
        var document = opened
        var clone = template; clone.x += 1_000_000
        if newStack {
            var stack = opened.board.padStacks[Int(template.stack!)]; stack.innerSizeX[0] += 10_000
            clone.stack = UInt32(document.board.padStacks.count); document.board.padStacks.append(stack)
        }
        _ = document.board.pads.append(clone, source: like)
        (saved, reopened) = try await savedStructurally(document, source, changed: ["Pads6/Data", "Pads6/Header", "PrimitiveGuids/Data", "PrimitiveGuids/Header"])
        let pads = try #require(saved["Pads6/Data"]), original = try StructuralFixture.streams(source)["Pads6/Data"]!
        #expect(pads.prefix(original.count) == original && saved["Pads6/Header"] == Data(little(6)))
        let guids = try #require(saved["PrimitiveGuids/Data"])
        #expect(guids.count == 11 * 24 && Array(guids[10 * 24..<10 * 24 + 8]) == little(0x0E02) + little(5))
        let readStack = try #require(reopened.pads[PadID(id, 5)!]?.stack.map { reopened.padStacks[Int($0)] })
        #expect(readStack == document.board.padStacks[Int(clone.stack!)] && reopened.padStacks.count == (newStack ? 3 : 2), "newStack \(newStack)")
    }
    // Removal plus an append of the removed pad's twin.
    var replaced = opened
    try replaced.board.pads.remove(PadID(id, 3)!)
    var moved = template; moved.y += 500_000
    _ = replaced.board.pads.append(moved, source: like)
    (saved, _) = try await savedStructurally(replaced, source, changed: ["Pads6/Data", "Pads6/Header", "PrimitiveGuids/Data", "PrimitiveGuids/Header", "UniqueIDPrimitiveInformation/Data", "UniqueIDPrimitiveInformation/Header"])
    #expect(saved["UniqueIDPrimitiveInformation/Header"] == Data(little(0)), "pad 3's record dropped")

    var kept = opened
    var reassigned = try #require(kept.board.pads[PadID(id, 4)!]); reassigned.stack = 2
    kept.board.padStacks.append(opened.board.padStacks[1]); try kept.board.pads.update(PadID(id, 4)!, to: reassigned)
    _ = kept.board.pads.append(template, source: like)
    #expect(throws: PcbWriteError.unsupported("pad stack reassignment"), "a kept pad on the appended stack") { try kept.preservingData() }
    var unreferenced = opened
    try unreferenced.board.pads.remove(PadID(id, 0)!)
    unreferenced.board.padStacks[0].innerSizeX[0] += 1
    #expect(throws: PcbWriteError.unsupported("unreferenced pad stack edit")) { try unreferenced.preservingData() }

    // A removal below the mask entry's ordinal (track 4) is not refused by it.
    var document = try await PcbDocument(data: StructuralFixture.data())
    try document.board.tracks.remove(TrackID(document.board.document, 3)!)
    let tracks = try await PcbDocument(data: try document.verifiedPreservingData(), document: document.board.document)
    #expect(tracks.board.tracks.count == 3 && PcbDocument.samePrimitives(tracks.board, document.board), "track 0's mask entry is below the removal")
}

/// Texts and WideStrings6: a clone of HELLO (wide entry 0) gets entry 1 holding its own string, never its template's; a clone of
/// UNION (no entry, union 2 @119) stores -1 and leaves the union; a removed text keeps its entry. With HELLO and REF sharing entry
/// 1 (`hello` sets HELLO's index): a removal of REF keeps the shared entry, a clone of HELLO takes entry 3, and an edit of HELLO
/// alone still refuses (the shared entry would change REF too).
@Test func structuralTextSavesWithItsWideEntry() async throws {
    let source = padTextBoard()
    let opened = try await PcbDocument(data: source), id = opened.board.document
    let original = try StructuralFixture.streams(source)
    var document = opened
    var hello = try #require(opened.board.texts[TextID(id, 2)!]); hello.text = "WORLD"; hello.y += 5_000_000
    _ = document.board.texts.append(hello, source: try #require(opened.board.texts.source(of: TextID(id, 2)!)))
    var union = try #require(opened.board.texts[TextID(id, 4)!]); union.y += 5_000_000
    _ = document.board.texts.append(union, source: try #require(opened.board.texts.source(of: TextID(id, 4)!)))
    var (saved, reopened) = try await savedStructurally(document, source, changed: ["Texts6/Data", "Texts6/Header", "WideStrings6/Data", "WideStrings6/Header", "PrimitiveGuids/Data", "PrimitiveGuids/Header"])
    #expect(saved["WideStrings6/Data"] == original["WideStrings6/Data"]! + PcbDocument.wideEntry(1, "WORLD") && saved["WideStrings6/Header"] == Data(little(2)))
    let records = try #require(saved["Texts6/Data"]).dropFirst(original["Texts6/Data"]!.count)
    let first = Data(records.prefix(5 + 230 + 4 + 6)), second = Data(records.dropFirst(first.count))
    #expect(Array(first[5 + 115..<5 + 119]) == little(1) && Array(second[5 + 115..<5 + 119]) == little(-1) && Array(second[5 + 119..<5 + 123]) == little(0))
    #expect(reopened.texts[TextID(id, 5)!]?.text == "WORLD" && reopened.texts[TextID(id, 2)!]?.text == "HELLO" && reopened.texts[TextID(id, 6)!]?.text == "UNION")
    var removal = opened
    try removal.board.texts.remove(TextID(id, 2)!)
    (saved, reopened) = try await savedStructurally(removal, source, changed: ["Texts6/Data", "Texts6/Header", "PrimitiveGuids/Data", "PrimitiveGuids/Header"])
    #expect(saved["WideStrings6/Data"] == original["WideStrings6/Data"] && reopened.texts.count == 4, "HELLO's entry stays")

    let shared = padTextBoard(hello: [115: little(1)])
    let sharing = try await PcbDocument(data: shared), sid = sharing.board.document
    #expect(sharing.board.texts[TextID(sid, 2)!]?.text == "REF")
    var both = sharing
    try both.board.texts.remove(TextID(sid, 3)!)
    var clone = try #require(sharing.board.texts[TextID(sid, 2)!]); clone.text = "NEW"
    _ = both.board.texts.append(clone, source: try #require(sharing.board.texts.source(of: TextID(sid, 2)!)))
    (saved, reopened) = try await savedStructurally(both, shared, changed: ["Texts6/Data", "Texts6/Header", "WideStrings6/Data", "WideStrings6/Header", "PrimitiveGuids/Data", "PrimitiveGuids/Header"])
    #expect(saved["WideStrings6/Data"] == (try StructuralFixture.streams(shared))["WideStrings6/Data"]! + PcbDocument.wideEntry(3, "NEW"))
    #expect(reopened.texts.ids.map { reopened.texts[$0]!.text } == ["U1", "SOIC", "REF", "UNION", "NEW"])
    var edit = sharing
    var renamed = try #require(sharing.board.texts[TextID(sid, 2)!]); renamed.text = "X"
    try edit.board.texts.update(TextID(sid, 2)!, to: renamed)
    #expect(throws: PcbWriteError.unsupported("conflicting shared text edit")) { try edit.preservingData() }
}

/// DF-836: a text storing a WideStrings6 index with no entry (HELLO storing 3 over entries 0..2; it reads its 8-bit copy) keeps
/// that index: a clone's new entry starts above the stored indices too (4), or HELLO would read the clone's text on reopen.
@Test func structuralTextWideEntryStartsAboveTheStoredIndices() async throws {
    let source = padTextBoard(hello: [115: little(3)])
    let opened = try await PcbDocument(data: source), id = opened.board.document
    #expect(opened.board.texts[TextID(id, 2)!]?.text == "HELLO")
    var document = opened
    var clone = try #require(opened.board.texts[TextID(id, 4)!]); clone.text = "NEW"
    _ = document.board.texts.append(clone, source: try #require(opened.board.texts.source(of: TextID(id, 4)!)))
    let (saved, reopened) = try await savedStructurally(document, source, changed: ["Texts6/Data", "Texts6/Header", "WideStrings6/Data", "WideStrings6/Header", "PrimitiveGuids/Data", "PrimitiveGuids/Header"])
    #expect(saved["WideStrings6/Data"] == (try StructuralFixture.streams(source))["WideStrings6/Data"]! + PcbDocument.wideEntry(4, "NEW"))
    #expect(reopened.texts[TextID(id, 2)!]?.text == "HELLO" && reopened.texts[TextID(id, 5)!]?.text == "NEW")
}

/// A text edited in place to another length (HELLO, wide entry 0) with a text appended in the same save: the splice
/// composes the resized record and the append in one pass over the opened records, and the commit check decides it.
@Test func structuralTextSaveComposesAResizedRecord() async throws {
    let source = padTextBoard()
    let opened = try await PcbDocument(data: source), id = opened.board.document
    var document = opened
    var hello = try #require(opened.board.texts[TextID(id, 2)!]); hello.text = "HELLO, A LONGER TEXT"
    try document.board.texts.update(TextID(id, 2)!, to: hello)
    var union = try #require(opened.board.texts[TextID(id, 4)!]); union.y += 5_000_000
    _ = document.board.texts.append(union, source: try #require(opened.board.texts.source(of: TextID(id, 4)!)))
    #expect(try document.checkWritable(), "the commit check decides a resized record in a structural stream")
    let (_, reopened) = try await savedStructurally(document, source, changed: ["Texts6/Data", "Texts6/Header", "WideStrings6/Data", "PrimitiveGuids/Data", "PrimitiveGuids/Header"])
    #expect(reopened.texts[TextID(id, 2)!]?.text == "HELLO, A LONGER TEXT" && reopened.texts[TextID(id, 5)!]?.text == "UNION" && reopened.texts.count == 6)
}

/// DF-832: a copy of a framed text keeps its box. HELLO (252 bytes, box 200 x 100 mil, justification 5, margin 5 mil, @240 set;
/// `inverted` adds @110/@123): the clone's record is the template's but for its position, its wide index (a new entry) and its
/// snap point @244/@248 (J of the new position), and it reopens equal to the row. A framed row with no template of the same box
/// (an inversion no text has) still refuses with `framedTextRefusal`.
@Test(arguments: [false, true]) func structuralFramedTextClonesItsTemplatesBox(inverted: Bool) async throws {
    let source = padTextBoard(hello: PcbPrimitiveFixture.helloFrame(valid: 1, inverted: inverted), textLength: 252)
    let opened = try await PcbDocument(data: source), id = opened.board.document, original = try StructuralFixture.streams(source)
    let hello = try #require(opened.board.texts[TextID(id, 2)!]), src = try #require(opened.board.texts.source(of: TextID(id, 2)!))
    #expect(hello.frame?.justification == 5 && (hello.inverted != nil) == inverted)
    var document = opened, copy = hello; copy.x += 1_000_000; copy.y += 2_000_000
    _ = document.board.texts.append(copy, source: src)
    let (saved, reopened) = try await savedStructurally(document, source, changed: ["Texts6/Data", "Texts6/Header", "WideStrings6/Data", "WideStrings6/Header", "PrimitiveGuids/Data", "PrimitiveGuids/Header"])
    let cut = try #require(PcbRecordCut(try CompoundFile(data: source)).stream("Texts6/Data")), range = cut.records[2]
    let template = Data(cut.bytes[cut.bytes.startIndex + range.lowerBound..<cut.bytes.startIndex + range.upperBound])
    let texts = try #require(saved["Texts6/Data"])
    #expect(texts.count == original["Texts6/Data"]!.count + template.count)
    let clone = Data(texts.suffix(template.count))
    let changed = Set(template.indices.filter { template[$0] != clone[$0] })
    #expect(changed.isSubset(of: Set(18..<26).union(120..<124).union(249..<257)) && changed.isSuperset(of: [18, 22, 120, 249, 253]), "\(changed.sorted())")
    func int(_ at: Int) -> Int64 { Int64(Int32(littleEndian: clone[at..<at + 4].withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })) }
    #expect(int(249) == copy.x + 1_000_000 && int(253) == copy.y + 500_000, "snap point J of the clone")
    #expect(clone[5 + 230] == 1 && clone[5 + 110] == (inverted ? 1 : 0) && reopened.texts[TextID(id, 5)!] == copy)
    var refused = opened, odd = hello
    odd.inverted = inverted ? nil : .init(margin: 50_000, width: 2_000_000, height: 1_000_000)
    _ = refused.board.texts.append(odd, source: src)
    #expect(throws: PcbWriteError.unsupported(PcbDocument.framedTextRefusal)) { try refused.preservingData() }
}

/// DF-832 on a corpus board (bunny-brain, Myriad Pro Bold frames): a free copy of its first framed text clones the template's
/// record but for its position, component, designator and comment flags, wide and union indices and snap point, and reopens equal.
@Test func corpusFramedTextCopyKeepsItsBox() async throws {
    guard ProcessInfo.processInfo.environment["SWIFTIUM_CORPUS"] != nil else { try Test.cancel("SWIFTIUM_CORPUS is not set") }
    let url = Corpus.root.appending(path: "bunny-brain/design/bunny_brain_D.PCBdoc")
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("no corpus board") }
    let data = try Data(contentsOf: url), opened = try await PcbDocument(data: data), id = opened.board.document
    let framed = try #require(opened.board.texts.ids.first { opened.board.texts[$0]?.frame != nil })
    var copy = try #require(opened.board.texts[framed]); copy.x += 1_000_000; copy.y += 2_000_000
    copy.header.component = nil; copy.isDesignator = false; copy.isComment = false
    let src = try #require(opened.board.texts.source(of: framed))
    var document = opened
    let slot = document.board.texts.append(copy, source: src).slot
    let bytes = try document.verifiedPreservingData()
    let reopened = try await PcbDocument(data: bytes, document: id)
    #expect(reopened.board.texts[TextID(id, slot)!] == copy && reopened.board.texts.count == opened.board.texts.count + 1)
    let template = opened.source.streams[Int(src.stream)].bytes.withUnsafeBytes { Data($0[src.range]) }
    let texts = try #require(try StructuralFixture.streams(bytes)["Texts6/Data"])
    let clone = Data(texts.suffix(template.count))
    let changed = Set(template.indices.filter { template[$0] != clone[$0] })
    #expect(changed.isSubset(of: Set(12..<14).union(18..<26).union(45..<47).union(120..<128).union(249..<257)) && clone[5 + 230] == 1, "\(changed.sorted())")
}

/// B1444 (bunny-brain): Altium re-derives an unframed text's (X, Y) from its snap point J @244/@248 when @240 = 1. A free copy of
/// such a text saves @240 = 0 and J = (X, Y); the text itself moved and turned 90 degrees carries J (its offset turned), and both
/// reopen equal.
@Test func corpusUnframedTextSnapPointFollows() async throws {
    guard ProcessInfo.processInfo.environment["SWIFTIUM_CORPUS"] != nil else { try Test.cancel("SWIFTIUM_CORPUS is not set") }
    let url = Corpus.root.appending(path: "bunny-brain/design/bunny_brain_D.PCBdoc")
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("no corpus board") }
    let data = try Data(contentsOf: url), opened = try await PcbDocument(data: data), id = opened.board.document
    func record(_ texts: CutStream, _ ordinal: Int) -> Data { Data(texts.bytes[texts.bytes.startIndex + texts.records[ordinal].lowerBound..<texts.bytes.startIndex + texts.records[ordinal].upperBound]) }
    func int(_ r: Data, _ at: Int) -> Int64 { Int64(Int32(littleEndian: r[r.startIndex + 5 + at..<r.startIndex + 9 + at].withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })) }
    let stored = try #require(PcbRecordCut(try CompoundFile(data: data)).stream("Texts6/Data"))
    let id0 = try #require(opened.board.texts.ids.first { t in
        let row = opened.board.texts[t]!, r = record(stored, Int(t.slot))
        return row.frame == nil && row.inverted == nil && row.header.component == nil && row.rotation == 0 && r.count >= 257 && r[5 + 240] == 1
            && (int(r, 244), int(r, 248)) != (row.x, row.y)
    })
    let row = try #require(opened.board.texts[id0]), old = record(stored, Int(id0.slot)), j = (int(old, 244) - row.x, int(old, 248) - row.y)
    var document = opened, copy = row, turned = row
    copy.x += 1_000_000; copy.y += 2_000_000
    turned.x += 3_000_000; turned.rotation = 90
    let slot = document.board.texts.append(copy, source: try #require(opened.board.texts.source(of: id0))).slot
    let inPlace = document.board.texts.append(row, source: try #require(opened.board.texts.source(of: id0))).slot
    // An inverted unframed text copied (moved or in place) takes the same rule; the corpus board may hold none.
    let invertedID = opened.board.texts.ids.first { t in
        let r = opened.board.texts[t]!, bytes = record(stored, Int(t.slot))
        return r.frame == nil && r.inverted != nil && bytes.count >= 257
    }
    var invertedSlots: [(UInt32, PcbText)] = []
    if let invertedID, let irow = opened.board.texts[invertedID], let source = opened.board.texts.source(of: invertedID) {
        var moved = irow; moved.x += 1_000_000
        for c in [irow, moved] { invertedSlots.append((document.board.texts.append(c, source: source).slot, c)) }
    }
    try document.board.texts.update(id0, to: turned)
    let bytes = try document.verifiedPreservingData()
    let reopened = try await PcbDocument(data: bytes, document: id)
    #expect(reopened.board.texts[TextID(id, slot)!] == copy && reopened.board.texts[id0] == turned)
    let texts = try #require(PcbRecordCut(try CompoundFile(data: bytes)).stream("Texts6/Data"))
    let clone = record(texts, Int(slot)), edited = record(texts, Int(id0.slot))
    #expect(clone[5 + 240] == 0 && int(clone, 244) == copy.x && int(clone, 248) == copy.y, "a new text: J = (X, Y), @240 = 0")
    let same = record(texts, Int(inPlace))
    #expect(same[5 + 240] == 0 && int(same, 244) == row.x && int(same, 248) == row.y, "a copy in place: J = (X, Y), @240 = 0")
    for (slot, c) in invertedSlots {
        let r = record(texts, Int(slot))
        #expect(r[5 + 240] == 0 && int(r, 244) == c.x && int(r, 248) == c.y, "an inverted copy: J = (X, Y), @240 = 0")
    }
    #expect(edited[5 + 240] == 1 && int(edited, 244) == turned.x - j.1 && int(edited, 248) == turned.y + j.0, "J turned with the text")
}

/// Regions (DF-754, the twin rule): an append to both tables (a clone of region 0 with a new outline), a removal of both and a
/// removal plus an append save with Regions6 and ShapeBasedRegions6 spliced alike (one ordinal map), the 0x1359 and 0x1459 GUID
/// entries following. Refused: one table edited alone, a board without the shape twins (not slot-aligned), a pour piece.
@Test func structuralRegionSavesWithItsTwin() async throws {
    let source = regionBoard()
    let opened = try await PcbDocument(data: source), id = opened.board.document
    func append(_ document: inout PcbDocument, y: Int64, polygon: PolygonID? = nil) throws {
        let corners: [(Int64, Int64)] = [(0, y), (1_000_000, y), (1_000_000, y + 1_000_000)]
        var region = try #require(opened.board.regions[RegionID(id, 0)!]); region.header.polygon = polygon
        region.contours = document.board.contours.append(outline: corners.map { ContourPoint(x: $0.0, y: $0.1) }); region.layerByte = nil
        var shape = try #require(opened.board.shapeBasedRegions[ShapeBasedRegionID(id, 0)!]); shape.header.polygon = polygon
        shape.outline = document.board.shapeOutlines.append((corners + [corners[0]]).map { ShapeVertex(x: $0.0, y: $0.1) }); shape.layerByte = nil
        shape.holes = region.contours.upperBound..<region.contours.upperBound
        _ = document.board.regions.append(region, source: try #require(opened.board.regions.source(of: RegionID(id, 0)!)))
        _ = document.board.shapeBasedRegions.append(shape, source: try #require(opened.board.shapeBasedRegions.source(of: ShapeBasedRegionID(id, 0)!)))
    }
    let streams = Set(["Regions6/Data", "Regions6/Header", "ShapeBasedRegions6/Data", "ShapeBasedRegions6/Header", "PrimitiveGuids/Data", "PrimitiveGuids/Header"])
    for variant in ["append", "remove", "remove+append"] {
        var document = opened
        if variant != "append" { try document.board.regions.remove(RegionID(id, 0)!); try document.board.shapeBasedRegions.remove(ShapeBasedRegionID(id, 0)!) }
        if variant != "remove" { try append(&document, y: 2_000_000) }
        let (saved, reopened) = try await savedStructurally(document, source, changed: streams)
        let count = variant == "append" ? 2 : variant == "remove" ? 0 : 1
        #expect(saved["Regions6/Header"] == Data(little(count)) && saved["ShapeBasedRegions6/Header"] == Data(little(count)), "\(variant)")
        #expect(reopened.regions.count == count && reopened.shapeBasedRegions.count == count, "\(variant)")
        if count > 0 { #expect(reopened.regionOutline(UInt32(count - 1))?.first?.y == 2_000_000, "\(variant): the appended outline last") }
        let guids = try #require(saved["PrimitiveGuids/Data"])
        #expect(guids.count == (variant == "remove" ? 0 : 2 + (variant == "append" ? 2 : 0)) * 24, "\(variant)")
        let plain = try StructuralFixture.streams(source)["Regions6/Data"]!, shape = try StructuralFixture.streams(source)["ShapeBasedRegions6/Data"]!
        #expect(saved["Regions6/Data"]!.count == count * plain.count && saved["ShapeBasedRegions6/Data"]!.count == count * shape.count, "\(variant): clones of region 0's records")
        if variant == "append" { #expect(Array(guids[48..<56]) == little(0x1359) + little(1) && Array(guids[72..<80]) == little(0x1459) + little(1) && guids[56..<72] != guids[80..<96]) }
    }
    var alone = opened
    try alone.board.regions.remove(RegionID(id, 0)!)
    #expect(throws: PcbWriteError.unsupported(PcbDocument.regionTwinRefusal), "one table alone") { try alone.preservingData() }
    var piece = opened
    try append(&piece, y: 2_000_000, polygon: PolygonID(id, 0)!)
    #expect(throws: PcbWriteError.unsupported(PcbDocument.pourPieceRefusal)) { try piece.preservingData() }
    let twinless = try await PcbDocument(data: regionBoard(twin: false))
    var unaligned = twinless
    try unaligned.board.regions.remove(RegionID(twinless.board.document, 0)!)
    #expect(throws: PcbWriteError.unsupported(PcbDocument.regionTwinRefusal), "no shape twins") { try unaligned.preservingData() }
}

/// A kind with no sibling and no stream: an appended fill on a board without Fills6 takes the minimal form and gets the new
/// storage with its Header.
@Test func structuralAppendCreatesTheKindsStorage() async throws {
    let data = Data(TestCFB([("Board6/Header", little(1)), ("Board6/Data", prop("|LAYER1NAME=Top|LAYER32NAME=Bottom")), ("Tracks6/Header", little(1)), ("Tracks6/Data", StructuralFixture.track(0))]).bytes)
    var document = try await PcbDocument(data: data)
    let fill = Fill(header: .init(layer: PcbLayer(0x0100_0001)), x1: 10, y1: 20, x2: 30, y2: 40, rotation: 0)
    _ = document.board.fills.append(fill)
    let bytes = try document.verifiedPreservingData(), saved = try CompoundFile(data: bytes)
    #expect(saved.bytes(of: try #require(saved.stream("Fills6/Header"))) == Data(little(1)))
    #expect(try saved.bytes(of: #require(saved.stream("Fills6/Data"))) == PcbRecordCodec.fill(fill, original: nil, raw: nil))
    let reopened = try await PcbDocument(data: bytes, document: document.board.document)
    #expect(reopened.problems.isEmpty && reopened.board.fills.count == 1 && reopened.board.fills[FillID(document.board.document, 0)!] == fill)
    #expect(saved.bytes(of: try #require(saved.stream("Tracks6/Data"))) == Data(StructuralFixture.track(0)))
}

/// A pending Board6 layer-stack edit refuses a structural edit (its bytes were checked against the opened records' layers only,
/// so an appended track could name a layer the saved stack lacks); the stack edit alone and the structural edit alone save.
@Test func structuralEditWithAStackEditRefuses() async throws {
    let stack = StackFixture()
    let opened = try await PcbDocument(data: stack.data(stack.boardText, streams: [("Tracks6/Header", little(2)), ("Tracks6/Data", [0, 2].flatMap(StructuralFixture.track))]))
    let id = opened.board.document
    let dielectric = try #require(opened.board.layerStack.layers.first { $0.name == "Dielectric 1" }.flatMap(PcbConstraintEdit.LayerRef.init))
    let edited = try opened.applying([.layerDielectricConstant(dielectric, "4.1")])
    func structural(_ document: PcbDocument, remove: Bool) throws -> PcbDocument {
        var d = document
        if remove { try d.board.tracks.remove(TrackID(id, 1)!); return d }
        var track = try #require(d.board.tracks[TrackID(id, 0)!]); track.startX = 7000
        _ = d.board.tracks.append(track, source: try #require(d.board.tracks.source(of: TrackID(id, 0)!)))
        return d
    }
    for remove in [false, true] {
        #expect(throws: PcbWriteError.unsupported("Save the layer stack edit before adding or removing primitives"), "remove: \(remove)") {
            try structural(edited, remove: remove).preservingData()
        }
        let saved = try structural(opened, remove: remove).verifiedPreservingData()
        #expect(try await PcbDocument(data: saved, document: id).board.tracks.count == (remove ? 1 : 3))
    }
    let data = try edited.preservingData()
    try edited.verifyPreservedStreams(data)
    #expect(try await PcbDocument(data: data).board.layerStack.layers.first { $0.name == "Dielectric 1" }?.dielectricConstant == 4.1)
    // save-base: after the stack edit is saved (the document rebased on the saved bytes) the structural edit saves.
    let rebased = edited.rebased(on: try await PcbDocument(data: data, document: id))
    for remove in [false, true] {
        let bytes = try structural(rebased, remove: remove).verifiedPreservingData()
        #expect(try await PcbDocument(data: bytes, document: id).board.tracks.count == (remove ? 1 : 3), "rebased, remove: \(remove)")
    }
}

/// On corpus copies (in memory): per kind, an append, a removal and a removal plus an append save, reopen equal by order and leave
/// every stream but the kind's own and the renumbered side streams byte for byte. A removal a side stream refuses is skipped
/// (the reason is printed).
@Test func corpusStructuralSavesReopenByOrder() async throws {
    guard ProcessInfo.processInfo.environment["SWIFTIUM_CORPUS"] != nil else { try Test.cancel("SWIFTIUM_CORPUS is not set") }
    let boards = ["bunny-brain/design/bunny_brain_D.PCBdoc", "oak-dm3370-rae/design/PCB/DM3370.PcbDoc", "einsy-rambo/design/Einsy_Rambo.PcbDoc"]
        .map { Corpus.root.appending(path: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
    guard !boards.isEmpty else { try Test.cancel("no corpus board") }
    // The side streams a structural save renumbers (DF-791 added the PRIMITIVEINDEX tables, the violation streams and Dimensions6).
    let sideStorages = Set(["primitiveguids", "uniqueidprimitiveinformation", "extendedprimitiveinformation", "custommaskshapes", "viastructures",
                            "padvialibrarylinks", "dimensions6"])
    func isSideStream(_ path: String) -> Bool {
        let storage = String(path.lowercased().split(separator: "/")[0])
        return sideStorages.contains(storage) || storage.contains("viola")
    }
    var saves = 0, skipped: [String] = [], savedEdits: [String] = []
    for url in boards {
        let data = try Data(contentsOf: url)
        let opened = try await PcbDocument(data: data), id = opened.board.document
        let source = try StructuralFixture.streams(data)
        // The PrimitiveGuids type ids of the batch C kinds: each id's ordinals stay below its stream's record count.
        if let guids = source["PrimitiveGuids/Data"] {
            for (kind, path) in [(0x0E02, "Pads6/Data"), (0x1105, "Texts6/Data"), (0x1359, "Regions6/Data"), (0x1459, "ShapeBasedRegions6/Data")] {
                let ordinals = stride(from: 0, to: guids.count, by: 24).compactMap { at -> Int? in
                    guids.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: UInt32.self) } == UInt32(kind) ? Int(guids.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at + 4, as: UInt32.self) }) : nil
                }
                let records = opened.source.stream(path)?.records.count ?? 0
                print("guid ids \(url.lastPathComponent) 0x\(String(kind, radix: 16)) \(path): \(ordinals.count) entries, max ordinal \(ordinals.max() ?? -1), \(records) records")
                #expect(ordinals.allSatisfy { $0 < records }, "\(url.lastPathComponent) 0x\(String(kind, radix: 16)) names an ordinal beyond \(path)")
            }
        }
        for kind in ["tracks", "arcs", "vias", "fills", "pads", "texts", "regions"] {
            /// Live free rows of the kind (no component or polygon; a net is a header reference, not an ordinal, and every corpus via
            /// has one), last first: a removal near the end shifts few ordinals.
            func free() -> [UInt32] {
                func keep(_ h: PrimitiveHeader) -> Bool { h.component == nil && h.polygon == nil }
                let board = opened.board
                let slots: [UInt32]
                switch kind {
                case "tracks": slots = board.tracks.ids.filter { keep(board.tracks[$0]!.header) }.map(\.slot)
                case "arcs": slots = board.arcs.ids.filter { keep(board.arcs[$0]!.header) }.map(\.slot)
                case "vias": slots = board.vias.ids.filter { keep(board.vias[$0]!.header) }.map(\.slot)
                // Free pads are rare (corpus pads belong to footprints): a component's pad counts too, its owner a header
                // reference. Texts: no designator or comment text (the component's designator check reads them), no framed or
                // inverted one (a clone of it refuses, `framedTextRefusal`).
                case "pads": slots = board.pads.ids.filter { board.pads[$0]!.header.polygon == nil }.map(\.slot)
                case "texts": slots = board.texts.ids.filter { let t = board.texts[$0]!; return t.header.polygon == nil && !t.isDesignator && !t.isComment && t.frame == nil && t.inverted == nil }.map(\.slot)
                case "regions": slots = board.regions.ids.filter { keep(board.regions[$0]!.header) && board.shapeBasedRegions.isLive(Int($0.slot)) }.map(\.slot)
                default: slots = board.fills.ids.filter { keep(board.fills[$0]!.header) }.map(\.slot)
                }
                return slots.reversed()
            }
            func edit(_ document: inout PcbDocument, remove: UInt32?, append: Bool) throws {
                let like = free().last { $0 != remove }
                switch kind {
                case "tracks":
                    if let remove { try document.board.tracks.remove(TrackID(id, remove)!) }
                    if append, let like { var r = document.board.tracks[TrackID(id, like)!]!; r.startX += 10_000; r.endX += 10_000; _ = document.board.tracks.append(r, source: document.board.tracks.source(of: TrackID(id, like)!)!) }
                case "arcs":
                    if let remove { try document.board.arcs.remove(ArcID(id, remove)!) }
                    if append, let like { var r = document.board.arcs[ArcID(id, like)!]!; r.centerX += 10_000; _ = document.board.arcs.append(r, source: document.board.arcs.source(of: ArcID(id, like)!)!) }
                case "vias":
                    if let remove { try document.board.vias.remove(ViaID(id, remove)!) }
                    if append, let like { var r = document.board.vias[ViaID(id, like)!]!; r.x += 10_000; _ = document.board.vias.append(r, source: document.board.vias.source(of: ViaID(id, like)!)!) }
                case "pads":
                    if let remove { try document.board.pads.remove(PadID(id, remove)!) }
                    if append, let like { var r = document.board.pads[PadID(id, like)!]!; r.x += 10_000; _ = document.board.pads.append(r, source: document.board.pads.source(of: PadID(id, like)!)!) }
                case "texts":
                    if let remove { try document.board.texts.remove(TextID(id, remove)!) }
                    if append, let like { var r = document.board.texts[TextID(id, like)!]!; r.y += 10_000; _ = document.board.texts.append(r, source: document.board.texts.source(of: TextID(id, like)!)!) }
                case "regions":
                    // Both twins (the twin rule); the appended pair repeats the like pair's outlines (shared pool entries).
                    if let remove { try document.board.regions.remove(RegionID(id, remove)!); try document.board.shapeBasedRegions.remove(ShapeBasedRegionID(id, remove)!) }
                    if append, let like {
                        _ = document.board.regions.append(document.board.regions[RegionID(id, like)!]!, source: document.board.regions.source(of: RegionID(id, like)!)!)
                        _ = document.board.shapeBasedRegions.append(document.board.shapeBasedRegions[ShapeBasedRegionID(id, like)!]!, source: document.board.shapeBasedRegions.source(of: ShapeBasedRegionID(id, like)!)!)
                    }
                default:
                    if let remove { try document.board.fills.remove(FillID(id, remove)!) }
                    if append, let like { var r = document.board.fills[FillID(id, like)!]!; r.x1 += 10_000; r.x2 += 10_000; _ = document.board.fills.append(r, source: document.board.fills.source(of: FillID(id, like)!)!) }
                }
            }
            guard !free().isEmpty else { skipped.append("\(url.lastPathComponent) \(kind): no free row"); continue }
            for variant in ["append", "remove", "remove+append"] {
                var done = false
                for candidate in (variant == "append" ? [nil] : free().prefix(8).map(Optional.some)) where !done {
                    var document = opened
                    try edit(&document, remove: candidate, append: variant != "remove")
                    let bytes: Data
                    do { bytes = try document.verifiedPreservingData() } catch PcbWriteError.unsupported(let reason) where reason.contains("not saved") {
                        skipped.append("\(url.lastPathComponent) \(kind) \(variant) ordinal \(candidate ?? 0): \(reason)"); continue
                    }
                    let reopened = try await PcbDocument(data: bytes, document: id)
                    #expect(PcbDocument.samePrimitives(reopened.board, try document.boardAsSaved()), "\(url.lastPathComponent) \(kind) \(variant): the reopened rows differ")
                    #expect(reopened.problems.map(\.description) == opened.problems.map(\.description), "\(url.lastPathComponent) \(kind) \(variant): new problems")
                    let saved = try StructuralFixture.streams(bytes)
                    #expect(Set(saved.keys) == Set(source.keys))
                    let own = [kind + "6/"] + (kind == "regions" ? ["shapebasedregions6/"] : kind == "texts" ? ["widestrings6/"] : [])
                    for (path, want) in source where !isSideStream(path) && !own.contains(where: path.lowercased().hasPrefix) {
                        #expect(saved[path] == want, "\(url.lastPathComponent) \(kind) \(variant): \(path) differs")
                    }
                    saves += 1; done = true; savedEdits.append("\(url.lastPathComponent) \(kind) \(variant)")
                }
                if !done { skipped.append("\(url.lastPathComponent) \(kind) \(variant): every candidate refused") }
            }
        }
    }
    print("corpus structural saves: \(saves) saved (\(savedEdits.joined(separator: "; "))), \(skipped.count) skipped: \(skipped.joined(separator: "; "))")
    #expect(saves > 0)
    // DF-791: the removals the classified side streams used to refuse now save (DM3370's stored violations name tracks and arcs,
    // its and bunny-brain's ViaStructures name every via, bunny-brain's CustomMaskShapes its last pads).
    for edit in ["DM3370.PcbDoc tracks remove", "DM3370.PcbDoc arcs remove", "DM3370.PcbDoc vias remove", "bunny_brain_D.PCBdoc vias remove", "bunny_brain_D.PCBdoc pads remove"]
    where boards.contains(where: { edit.hasPrefix($0.lastPathComponent) }) {
        #expect(savedEdits.contains(edit), "\(edit) is still skipped")
    }
    // What remains skipped: boards without a free row of a kind (Einsy Rambo's Connections6 removals save since D9).
    #expect(skipped.allSatisfy { $0.contains("no free row") }, "unexpected skips: \(skipped.filter { !$0.contains("no free row") })")
}
