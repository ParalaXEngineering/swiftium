import AltiumContainer
import AltiumFormats
import CryptoKit
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

private func props(_ text: String) -> [UInt8] {
    let n = text.utf8.count + 1
    return (0..<4).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) } + Array(text.utf8) + [0]
}

@Test func loadPublishesVersionOneWithProblems() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "board.PcbDoc")
    // Polygon 0 names net 3, which does not exist; the layer list has Top only.
    try Data(TestCFB([
        ("Board6/Data", props("|LAYER1NAME=Top")), ("Nets6/Data", props("|NAME=GND")),
        ("Polygons6/Data", props("|LAYER=TOP|NET=3|NAME=P")),
    ]).bytes).write(to: url)

    let session = try await PcbDocument.load(url: url)
    let version = await session.current
    #expect(version.token == VersionToken(1))
    #expect(version.document.problems.map(\.reason) == [.unresolved("net", 3)])
    #expect(version.document.board.polygons.count == 1)

    let stats = try await session.run(PcbStatsQuery())
    #expect(stats.counts["polygons"] == 1 && stats.counts["nets"] == 1 && stats.counts["tracks"] == 0)
    #expect(stats.problems.byKind == ["unresolved net": 1])
    let dump = try await session.run(PcbDumpQuery(kind: "polygons"))
    #expect(dump.total == 1)
    #expect(dump.problems?.count == 1)
    #expect(dump.objects.first?.text.hasPrefix("{id=Polygon(0) layer={id=0x01000001 name=Top} net=- name=P ") == true)
    let top = PcbLayer(0x0100_0001)
    #expect(try await session.run(derived: LayerRectQuery(layer: top, rect: .init(minX: 0, minY: 0, maxX: 1, maxY: 1))) == [])
    await #expect(throws: CommandError.invalidArgument(
        "unknown kind wires; one of \(PcbDumpQuery.kinds.joined(separator: ", "))")) {
        try await session.run(PcbDumpQuery(kind: "wires"))
    }
}

/// Architecture 2: the published document keeps the original container, the whole file
/// (header, directory, FAT and sector padding included) and every stream's mapping, beside
/// the cut records, so an unchanged save can write it back byte for byte (P2.12).
@Test(arguments: ["hand-made", "R1"])
func publishedDocumentKeepsTheOriginalFile(_ name: String) async throws {
    let url: URL
    var directory: URL?
    if name == "R1" {
        url = try Corpus.file(.r1)
    } else {
        directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory!, withIntermediateDirectories: true)
        url = directory!.appending(path: "board.PcbDoc")
        // 5000 bytes: a regular stream; the rest sits in the mini stream; sectors end in padding.
        try Data(TestCFB([("Board6/Data", props("|LAYER1NAME=Top")), ("Tracks6/Data", [UInt8](repeating: 9, count: 5000))]).bytes)
            .write(to: url)
    }
    defer { if let directory { try? FileManager.default.removeItem(at: directory) } }
    let fileBytes = try Data(contentsOf: url)

    let session = try await PcbDocument.load(url: url)
    let source = await session.current.document.source
    #expect(source.container.data == fileBytes)
    #expect(Data(SHA256.hash(data: source.container.data)) == Data(SHA256.hash(data: fileBytes)))
    #expect(source.container.streams.map(\.path) == source.streams.map(\.path))
    for (stream, cut) in zip(source.container.streams, source.streams) {
        #expect(source.container.bytes(of: stream) == cut.bytes, "\(stream.path)")
    }
}

@Test func dumpValuesRoundTripThroughJSON() throws {
    let value = DumpValue.object([
        "at": .length(-12_345), "n": .int(3), "f": .number(0.5), "b": .bool(true), "s": .string("x"), "none": .null,
    ])
    #expect(value.text == "{at=-0.0313563mm/-1.2345mil n=3 f=0.5 b=true s=x none=-}")
    let decoded = try JSONDecoder().decode(DumpValue.self, from: JSONEncoder().encode(value))
    guard case .object(let object) = decoded else { Issue.record("not an object"); return }
    #expect(Set(object.fields) == Set(DumpObject.init(dictionaryLiteral: ("at", .length(-12_345)), ("n", .int(3)),
        ("f", .number(0.5)), ("b", .bool(true)), ("s", .string("x")), ("none", .null)).fields))
}

/// Documents loaded from their file's bytes keep the file as their source, through `load(url:)` and through a project
/// session (binary and ASCII boards): saving over the original is refused.
@Test func sessionLoadedDocumentsKeepTheirSourceAndRefuseOverwritingIt() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let binary = directory.appending(path: "B.PcbDoc"), ascii = directory.appending(path: "A.PcbDoc")
    try Data(TestCFB([("Board6/Data", props("|LAYER1NAME=Top")), ("Nets6/Data", props("|NAME=GND"))]).bytes).write(to: binary)
    try Data("|RECORD=Board|KIND=Protel_Advanced_PCB|\n|RECORD=Track|LAYER=TOP|X1=0mil|Y1=0mil|X2=100mil|Y2=0mil|WIDTH=10mil|\n".utf8).write(to: ascii)
    try Data("[Design]\n[Document1]\nDocumentPath=B.PcbDoc\n[Document2]\nDocumentPath=A.PcbDoc\n".utf8)
        .write(to: directory.appending(path: "P.PrjPcb"))
    func same(_ a: URL?, _ b: URL) -> Bool { a?.standardizedFileURL.resolvingSymlinksInPath() == b.standardizedFileURL.resolvingSymlinksInPath() }

    let loaded = await (try PcbDocument.load(url: binary)).current.document
    #expect(same(loaded.sourceURL, binary))
    await #expect(throws: PcbWriteError.self) { try await loaded.savePreserving(to: binary) }

    let project = try await ProjectSession.open(directory)
    let board = await (try project.pcb(at: binary.path)).current.document
    #expect(same(board.sourceURL, binary))
    await #expect(throws: PcbWriteError.self) { try await board.savePreserving(to: binary) }
    let asciiBoard = await (try project.asciiPcb(at: ascii.path)).current.document
    #expect(same(asciiBoard.sourceURL, ascii))
    #expect(throws: AsciiPcbError.self) { try asciiBoard.savePreserving(to: ascii) }
    // (A sheet keeps no source URL; it resolves linked images from its file's folder: `sharedImagesAreDecodedOnceAndCountedOnce`.)
    // Saving elsewhere still works.
    try await board.savePreserving(to: directory.appending(path: "Copy.PcbDoc"))
}

@Test func sharedPCBLoaderRefusesNonBoardsAndAcceptsLowercaseIdentity() async throws {
    let folder = Corpus.package.appending(path: ".build/l3-load/" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "Board.PcbDoc")
    let nonBoard = schematicFixture(["|RECORD=31"])
    await #expect(throws: PcbReadError.notPCB) { try await PcbDocument(data: nonBoard) }
    try nonBoard.write(to: file)
    await #expect(throws: PcbReadError.notPCB) { try await PcbDocument.load(url: file) }
    try ProjectDocument.newProject().addingDocument(path: "Board.PcbDoc").originalData.write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder, store: DocumentStore())
    await #expect(throws: PcbReadError.notPCB) { try await project.pcb(at: file.path) }
    let bytes = Data(TestCFB([("board6/data", props("|LAYER1NAME=Top"))]).bytes)
    try bytes.write(to: file)
    let document = try await PcbDocument(contentsOf: file)
    #expect(document.containsBoard && document.board.layers.count == 1)
    #expect(try document.preservingData() == bytes)
    #expect(try await project.pcbInfo(at: file.path).has3D)
    await project.close()
}

@Test func padsDumpEffectiveShapeIsNullWhenTheStackRemovesTheTopLayer() throws {
    var board = Board()
    let shape = PadShape(shape: 2, sizeX: 100, sizeY: 100)
    var pad = Pad(header: .init(layer: PcbLayer(0x01000001)), designator: "1", x: 0, y: 0, top: shape, middle: shape, bottom: shape,
        holeSize: 0, rotation: 0, plated: true, stackMode: 0)
    pad.stack = 0
    _ = board.pads.append(pad)
    board.padStacks = [PadStack(innerSizeX: [], innerSizeY: [], innerShape: [], holeShape: 0, slotLength: 0, slotRotation: 0, offsetX: [], offsetY: [],
        roundedRectangle: false, alternativeShape: [], cornerRadius: [], removed: [true], entries: [])]
    let dump = try PcbDumpQuery(kind: "pads").run(onBoard: board)
    guard case .object(let object) = try #require(dump.objects.first) else { Issue.record("not an object"); return }
    #expect(object.fields.first { $0.name == "effectiveShape" }?.value == .null)
}

@Test func textDumpRetainsFramesPositionedLinesAndDimensionLabels() throws {
    var board = Board()
    let layer = PcbLayer(0x01020001)
    _ = board.texts.append(.init(header: .init(layer: layer), x: 100_000, y: 200_000, height: 100_000, strokeWidth: 10_000, rotation: 90, mirrored: true, kind: 0, font: "", text: "AB\r\nCD",
        frame: .init(width: 1_000_000, height: 1_000_000, justification: 3)))
    board.dimensions = [.init(layer: layer, lines: [], text: "10.00 mm", textPosition: .init(x: 300_000, y: 400_000), textHeight: 100_000, textWidth: 10_000, textAngle: 90, mirrored: false, textGap: 50_000)]
    let texts = try PcbDumpQuery(kind: "texts").run(onBoard: board)
    let bytes = try JSONEncoder().encode(texts)
    let values = DumpValue.array([.string("line"), .number(1.25), .int(7)])
    #expect(try JSONDecoder().decode(DumpValue.self, from: JSONEncoder().encode(values)) == values)
    let json = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    let rows = try #require(json["objects"] as? [[String: Any]])
    let frame = try #require(rows[0]["frame"] as? [String: Any])
    #expect((frame["width"] as? [String: Any])?["ticks"] as? Int == 1_000_000)
    #expect((rows[0]["positionedLines"] as? [[String: Any]])?.count == 2)
    let dimensions = try PcbDumpQuery(kind: "dimensions").run(onBoard: board)
    #expect(dimensions.total == 1)
    let decoded = try JSONDecoder().decode(PcbDump.self, from: JSONEncoder().encode(dimensions))
    #expect(decoded.total == 1 && decoded.objects.count == 1)
    let dimensionJSON = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(dimensions)) as? [String: Any])
    let dimensionRows = try #require(dimensionJSON["objects"] as? [[String: Any]])
    let line = try #require((dimensionRows[0]["positionedLines"] as? [[String: Any]])?.first)
    #expect(abs(try #require(line["xMM"] as? Double) - 0.762) < 1e-12)
    #expect(abs(try #require(line["yMM"] as? Double) - 1.016) < 1e-12)
}


@Test func textDumpPositionsResolvedComponentStrings() throws {
    var board = Board()
    let component = board.components.append(.init(layer: PcbLayer(0x01000001), x: 0, y: 0, rotation: 0, designator: "R5", pattern: "R", uniqueID: "R5", sourceDesignator: "R5"))
    _ = board.texts.append(.init(header: .init(layer: PcbLayer(0x01030006), component: component), x: 0, y: 0, height: 100_000, strokeWidth: 0, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: ".Designator"))
    let dump = try PcbDumpQuery(kind: "texts").run(onBoard: board)
    let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(dump)) as? [String: Any])
    let rows = try #require(json["objects"] as? [[String: Any]])
    #expect(rows[0]["text"] as? String == ".Designator")
    #expect(rows[0]["layoutText"] as? String == "R5")
    #expect((rows[0]["positionedLines"] as? [[String: Any]])?.first?["text"] as? String == "R5")
}
