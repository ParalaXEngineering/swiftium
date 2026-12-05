import Foundation
import Testing
import SwiftiumModel

private let top = PcbLayer(0x0100_0001)

private func track(_ i: Int64) -> Track {
    Track(header: PrimitiveHeader(layer: top), startX: i, startY: -i, endX: i + 100, endY: i, width: 10)
}

/// Base address of each page buffer, to see which pages two versions share.
private func buffers<T>(_ column: Column<T>) -> [UnsafeRawPointer?] {
    column.pages.map { $0.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress) } }
}

@Test func appendAssignsSlotsInOrderAndReadsBack() throws {
    var board = Board()
    let source = SourceRecord(stream: 3, range: 10..<55)
    let a = board.tracks.append(track(1), source: source)
    let b = board.tracks.append(track(2))
    #expect(a.slot == 0 && b.slot == 1 && a.document == board.document)
    #expect(board.tracks[a] == track(1) && board.tracks[b] == track(2))
    #expect(board.tracks.source(of: a) == source && board.tracks.source(of: b)?.isGenerated == true)
    #expect(Array(board.tracks.ids) == [a, b] && board.tracks.count == 2)
    #expect(Board().tracks[a] == nil, "an ID of another document reads nothing")
}

@Test func everyKindRoundTripsItsFields() {
    var board = Board()
    let net = board.nets.append(Net(name: "GND"))
    let component = board.components.append(
        Component(layer: top, x: 1, y: 2, rotation: 90, designator: "U1", pattern: "SOIC8", uniqueID: "ABCDEFGH",
                  sourceUniqueID: "\\HEIGLWMX"))
    let header = PrimitiveHeader(layer: PcbLayer(0x0103_000F), flags: 0x6C, net: net, component: component)
    let shape = PadShape(shape: 2, sizeX: 600, sizeY: 400)
    let outline = [ContourPoint(x: 0, y: 0), ContourPoint(x: 10, y: 0), ContourPoint(x: 10, y: 10)]
    let contours = board.contours.append(outline: outline, holes: [[ContourPoint(x: 2, y: 2)]])

    let arc = Arc(header: header, centerX: 5, centerY: 6, radius: 7, startAngle: 0, endAngle: 360, width: 8)
    let pad = Pad(header: header, designator: "1", x: 3, y: 4, top: shape, middle: shape, bottom: shape, holeSize: 300,
                  rotation: 45, plated: true, stackMode: 0)
    let via = Via(header: header, x: 1, y: 1, diameter: 500, holeSize: 250, startLayer: top,
                  endLayer: PcbLayer(0x0100_FFFF))
    let fill = Fill(header: header, x1: 0, y1: 0, x2: 9, y2: 9, rotation: 30)
    let region = Region(header: header, kind: 1, contours: contours)
    let text = PcbText(header: header, x: 1, y: 2, height: 600, strokeWidth: 60, rotation: 180, mirrored: true,
                       kind: 1, font: "Arial", text: ".Designator")
    let body = ComponentBody(header: header, contours: contours.prefix(1), standoffHeight: 0, overallHeight: 5000)
    let layer = BoardLayer(layer: top, name: "Top Layer")

    // Append before reading: in `t[t.append(r)]` Swift reads the table before the append.
    let ids = (board.arcs.append(arc), board.pads.append(pad), board.vias.append(via), board.fills.append(fill),
               board.regions.append(region), board.texts.append(text), board.bodies.append(body),
               board.layers.append(layer))
    #expect(board.arcs[ids.0] == arc && board.pads[ids.1] == pad && board.vias[ids.2] == via)
    #expect(board.fills[ids.3] == fill && board.regions[ids.4] == region && board.texts[ids.5] == text)
    #expect(board.bodies[ids.6] == body && board.layers[ids.7] == layer)
    #expect(board.components[component]?.designator == "U1" && board.nets[net]?.name == "GND")
    let t = board.tracks.append(Track(header: header, startX: 0, startY: 0, endX: 1, endY: 1, width: 2))
    #expect(board.tracks[t]?.header == header)
}

@Test func idsStayStableAcrossEdits() throws {
    var board = Board()
    let ids = (0..<5).map { board.tracks.append(track($0)) }
    try board.tracks.remove(ids[1])
    var moved = track(2)
    moved.startX = 999
    try board.tracks.update(ids[2], to: moved)
    let added = board.tracks.append(track(9))

    #expect(added.slot == 5, "a removed slot is not reused")
    #expect(board.tracks[ids[1]] == nil && board.tracks[ids[2]] == moved && board.tracks[ids[4]] == track(4))
    #expect(Array(board.tracks.ids) == [ids[0], ids[2], ids[3], ids[4], added])
    #expect(board.tracks.count == 5 && board.tracks.slotCount == 6)
    #expect(throws: CommandError.self) { try board.tracks.update(ids[1], to: moved) }
    #expect(throws: CommandError.self) { try board.tracks.remove(ids[1]) }
}

@Test func slotsAreNotReusedAfterUndo() {
    var v1 = Board()
    let first = v1.tracks.append(track(0))
    var v2 = v1
    let undone = v2.tracks.append(track(1))
    // Undo returns to v1; the next edit on v1 must not hand out `undone` again.
    var v3 = v1
    let next = v3.tracks.append(track(2))
    #expect(undone.slot == 1 && next.slot == 2)
    #expect(v3.tracks[undone] == nil && v3.tracks[next] == track(2) && v3.tracks[first] == track(0))
    #expect(Array(v3.tracks.ids) == [first, next])
}

@Test func aForkTakesSlotsOfItsOwn() {
    var board = Board()
    _ = board.tracks.append(track(0))
    var preview = board.tracks.forked()
    let a = preview.append(track(1)), b = preview.append(track(2))
    // Previews leave the document's next slot as it was; the fork still compares as a version.
    #expect(a.slot == 1 && b.slot == 2 && board.tracks.append(track(3)).slot == 1 && preview.isVersion(of: board.tracks))
}

@Test func versionsSharePagesAnEditDidNotTouch() throws {
    var v1 = Board()
    let n = Column<Int64>.pageSize * 2 + 100
    let ids = (0..<n).map { v1.tracks.append(track(Int64($0))) }
    #expect(v1.tracks.columns.width.pages.count == 3)

    var v2 = v1
    var edited = track(Int64(Column<Int64>.pageSize + 5))
    edited.width = 77
    try v2.tracks.update(ids[Column<Int64>.pageSize + 5], to: edited)

    let w1 = buffers(v1.tracks.columns.width), w2 = buffers(v2.tracks.columns.width)
    #expect(w1[0] == w2[0] && w1[1] != w2[1] && w1[2] == w2[2], "only the edited page is copied")
    #expect(buffers(v1.tracks.columns.startX) == buffers(v2.tracks.columns.startX), "unchanged fields stay shared")
    #expect(buffers(v1.pads.columns.x) == buffers(v2.pads.columns.x))
    #expect(v1.tracks[ids[Column<Int64>.pageSize + 5]]?.width == 10, "the published version never changes")
    #expect(v2.tracks[ids[Column<Int64>.pageSize + 5]]?.width == 77)
}

/// Memory: a small table's first page grows with its rows (a footprint `Board` per library item); full pages keep `pageSize`.
@Test func firstPagesGrowWithTheirRowsAndFullPagesStayWhole() {
    let page = Column<Int64>.pageSize
    var small = Board()
    for i in 0..<3 { small.tracks.append(track(Int64(i))) }
    _ = small.contours.append(outline: [ContourPoint(x: 0, y: 0), ContourPoint(x: 1, y: 0), ContourPoint(x: 1, y: 1)])
    #expect(small.tracks.columns.width.pages[0].capacity < page / 8 && small.tracks.live.pages[0].capacity < page / 8)
    #expect(small.contours.chunks[0].capacity < ContourPool.chunkSize / 8)

    var v1 = Board()
    let n = page * 2 + 3
    for i in 0..<n { v1.tracks.append(track(Int64(i))) }
    let widths = v1.tracks.columns.startX.pages
    #expect(widths.map(\.count) == [page, page, 3])
    #expect(widths[0].capacity == widths[1].capacity && widths[0].capacity < page * 2, "the grown first page is a full page")
    #expect((0..<n).allSatisfy { v1.tracks.columns.startX[$0] == Int64($0) })

    var v2 = v1
    let added = v2.tracks.append(track(-1))
    let x1 = v1.tracks.columns.startX, x2 = v2.tracks.columns.startX
    #expect(x2.sharesPage(0, with: x1) && x2.sharesPage(1, with: x1) && !x2.sharesPage(2, with: x1))
    #expect(v2.tracks[added] == track(-1) && v1.tracks.slotCount == n && x1[n - 1] == Int64(n - 1))
}

@Test func slotsThatMayDifferAreTheSlotsWrittenSinceTheVersionsParted() throws {
    let page = Column<Int64>.pageSize
    var v1 = Board()
    let ids = (0..<page + 10).map { v1.tracks.append(track(Int64($0))) }
    var v2 = v1
    try v2.tracks.update(ids[3], to: track(1000))
    try v2.tracks.remove(ids[page + 2])
    try v2.tracks.update(ids[7], to: track(7)) // an equal row written: a candidate, the caller compares it
    #expect(v2.tracks.slotsThatMayDiffer(from: v1.tracks) == [3, 7, page + 2])
    #expect(v1.tracks.slotsThatMayDiffer(from: v2.tracks) == [3, 7, page + 2])
    #expect(v2.tracks.slotsThatMayDiffer(from: v2.tracks) == [])
    // Undo then another edit: both branches' writes.
    var v3 = v1
    try v3.tracks.update(ids[5], to: track(500))
    #expect(v3.tracks.slotsThatMayDiffer(from: v2.tracks) == [3, 5, 7, page + 2])
    // A fork's append and the document's append take the same slot with different rows.
    var preview = v1.tracks.forked(), document = v1.tracks
    _ = preview.append(track(1)); _ = document.append(track(2))
    #expect(preview.slotsThatMayDiffer(from: document) == [ids.count])
    #expect(document.slotsThatMayDiffer(from: v1.tracks) == nil, "slot counts differ")
    #expect(v1.tracks.slotsThatMayDiffer(from: Board().tracks) == nil, "not a version")
    // Grown: the slots written since and every appended one, never a shrink.
    var grown = v2.tracks
    try grown.update(ids[4], to: track(400)); let added = grown.append(track(3))
    #expect(Int(added.slot) == grown.slotCount - 1 && grown.slotCount > ids.count)
    #expect(grown.slotsThatMayDiffer(from: v2.tracks, growing: true) == [4] + Array(ids.count..<grown.slotCount))
    #expect(v2.tracks.slotsThatMayDiffer(from: grown, growing: true) == nil)
}

@Test func fractionalCoordsAreExact() throws {
    for value in [0.0, 1.5, -0.3, -1.25, 123_456_789.123, -987_654.000_1, 0x1p-12, -0x1p-12] {
        let coord = try #require(FractionalCoord(exactly: value))
        #expect(coord.doubleValue == value)
        #expect(Double(coord.whole) <= value && value < Double(coord.whole) + 1)
    }
    #expect(FractionalCoord(exactly: -0.3)?.whole == -1)
    #expect(FractionalCoord(exactly: 2.5)?.fraction == 1 << 63)
    #expect(FractionalCoord(exactly: 1e-30) == nil && FractionalCoord(exactly: .nan) == nil)
    #expect(FractionalCoord(exactly: 1e19) == nil)
    #expect(FractionalCoord(exactly: -0.3)! < FractionalCoord(exactly: -0.2)!)
}

@Test func contoursAreSlicesAndAppendsCopyOnlyTheLastChunk() {
    var v1 = Board()
    let big = (0..<ContourPool.chunkSize - 10).map { ContourPoint(x: Int64($0), y: 0) }
    let hole = [ContourPoint(x: FractionalCoord(exactly: 0.5)!, y: FractionalCoord(exactly: -0.25)!)]
    let range = v1.contours.append(outline: big, holes: [hole])
    #expect(range == 0..<2 && v1.contours[0].elementsEqual(big) && Array(v1.contours[1]) == hole)

    var v2 = v1
    let more = v2.contours.append(big)
    #expect(v2.contours.chunks.count == 2, "a contour never crosses a chunk")
    #expect(v2.contours[more].elementsEqual(big) && v1.contours.count == 2)
    let c1 = v1.contours.chunks.map { $0.withUnsafeBufferPointer { $0.baseAddress } }
    let c2 = v2.contours.chunks.map { $0.withUnsafeBufferPointer { $0.baseAddress } }
    #expect(c1[0] == c2[0])
}

/// `sameSlots`: tables built apart (no shared page) compare column by column; any differing value, liveness or document is
/// not the same.
@Test func tablesBuiltApartCompareSlotBySlot() throws {
    let document = DocumentID()
    func tracks(_ widths: [Int64], in document: DocumentID = document) -> Table<TrackColumns> {
        var table = Table<TrackColumns>(document: document)
        for (i, width) in widths.enumerated() { var row = track(Int64(i)); row.width = width; table.append(row) }
        return table
    }
    let widths = [Int64](repeating: 10, count: 5000), table = tracks(widths)  // two pages
    #expect(table.sameSlots(as: tracks(widths)) && !table.sharesContent(with: tracks(widths)))
    var changed = widths; changed[4500] = 11
    #expect(!table.sameSlots(as: tracks(changed)))
    #expect(!table.sameSlots(as: tracks(widths, in: DocumentID())), "another document")
    var removed = table; try removed.remove(try #require(ID(document, 3)))
    #expect(!table.sameSlots(as: removed))
}

/// Work gate for the Debug read path (`Table.swift`): every column type of the PCB row storages has a concrete subscript.
/// Without one a column reads through the generic subscript, which Debug runs with runtime metadata lookups on every read
/// (a tenth of the CPU of a TI board open). Source check: a new column type fails here instead of slowing the open.
@Test func pcbColumnTypesReadThroughConcreteSubscripts() throws {
    let model = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Sources/SwiftiumModel").standardized
    let table = try String(contentsOf: model.appending(path: "Table.swift"), encoding: .utf8)
    let concrete = Set(table.matches(of: /extension Column where Element == (.+?) \{ (?:@inlinable public )?subscript/).map { String($0.1) })
    var used = Set<String>()
    // Initializers (`Column<T>()`) and declared types (`: Column<T>`) in any file below PCB/.
    let files = try #require(FileManager.default.enumerator(at: model.appending(path: "PCB"), includingPropertiesForKeys: nil))
    for case let file as URL in files where file.pathExtension == "swift" {
        for match in try String(contentsOf: file, encoding: .utf8).matches(of: /Column<(.+?)>(?=[\s(),;\]\[=?{]|$)/) { used.insert(String(match.1)) }
    }
    #expect(used.count >= 20 && used.contains("Int64") && used.contains("PcbText.Frame?"), "\(used.sorted())")
    #expect(used.subtracting(concrete).isEmpty, "add a concrete Column subscript in Table.swift for \(used.subtracting(concrete).sorted())")
}
