import SwiftiumFileIO
import Foundation
import SwiftiumModel

public enum AsciiPcbError: Error, Equatable {
    case gitLFSPointer, notAsciiPcb, unsupportedEdit, sourceOverwrite
}

/// Read-only ASCII PCB preview. Original bytes, including unmodelled records, are immutable.
/// No typed rewrite is supported; unchanged preservation is the original file, not a serializer.
public struct AsciiPcbDocument: Sendable {
    public let board: Board
    public let source: Data
    public let records: [AsciiPcbRecord]
    public let problems: [RecordProblem]
    public let sourceURL: URL?

    public static func recognizes(_ data: Data) -> Bool { data.starts(with: Data("|RECORD=Board|".utf8)) }

    public init(contentsOf url: URL, document: DocumentID = DocumentID()) throws {
        try self.init(data: Data(contentsOf: url), document: document, sourceURL: url)
    }

    public init(data: Data, document: DocumentID = DocumentID()) throws {
        try self.init(data: data, document: document, sourceURL: nil)
    }

    public init(data: Data, document: DocumentID, sourceURL: URL?) throws {
        if data.starts(with: Data("version https://git-lfs.github.com/spec/v1".utf8)) { throw AsciiPcbError.gitLFSPointer }
        guard Self.recognizes(data), !data.contains(0) else { throw AsciiPcbError.notAsciiPcb }
        let firstLine = data.prefix { $0 != 10 && $0 != 13 }
        let validHeader = firstLine.withUnsafeBytes { raw in AsciiPcbProperties(raw).string("KIND") == "Protel_Advanced_PCB" }
        guard validHeader else { throw AsciiPcbError.notAsciiPcb }
        var board = Board(document: document), records: [AsciiPcbRecord] = [], problems: [RecordProblem] = []
        var boardProperties = Data(), start = 0, line = 0
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            // A record runs until a line break followed by `|RECORD=` or `RECORD=` (Region and ComponentBody
            // records are written without the bar): TEXT values may contain CRLF (corpus: LimeSDR, 13 texts).
            func startsRecord(_ i: Int) -> Bool {
                var j = i
                if j < raw.count, raw[j] == UInt8(ascii: "|") { j += 1 }
                return i >= raw.count || (j + 7 <= raw.count && raw[j..<j + 7].elementsEqual("RECORD=".utf8))
            }
            for end in 0...raw.count where end == raw.count || ((raw[end] == 10 || (raw[end] == 13 && (end + 1 == raw.count || raw[end + 1] != 10))) && startsRecord(end + 1)) {
                defer { start = end + 1; line += 1 }
                var stop = end
                while stop > start, raw[stop - 1] == 13 || raw[stop - 1] == 10 { stop -= 1 }
                guard stop > start else { continue }
                let range = start..<stop, bytes = UnsafeRawBufferPointer(rebasing: raw[range])
                let p = AsciiPcbProperties(bytes)
                let kind = p.string("RECORD")
                records.append(.init(kind: kind, range: start..<(end < raw.count ? end + 1 : end)))
                let origin = SourceRecord(stream: 0, range: range)
                var bad = false
                func issue(_ key: String) { bad = true; problems.append(.init(path: "ASCII", range: range, reason: .badValue(key))) }
                func coord(_ key: String, required: Bool = false) -> Int64 {
                    guard let pick = p.values[key] else { if required { issue(key) }; return 0 }
                    // The PCB model holds integer ticks: refuse sub-tick text instead of rounding it.
                    let spelling = bytes.string(pick.range).trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "mil", with: "")
                    if let dot = spelling.firstIndex(of: ".") {
                        let fraction = spelling[spelling.index(after: dot)...]
                        if fraction.count > 4, fraction.dropFirst(4).contains(where: { $0 != "0" }) { issue(key); return 0 }
                    }
                    guard let value = bytes.coord(pick.range) else { issue(key); return 0 }
                    return value
                }
                func angle(_ key: String) -> Double {
                    guard let pick = p.values[key] else { return 0 }
                    guard let value = bytes.double(pick.range), value.isFinite else { issue(key); return 0 }
                    return value
                }
                func byte(_ key: String) -> UInt8 {
                    guard let pick = p.values[key] else { return 0 }
                    guard let n = bytes.int(pick.range), let value = UInt8(exactly: n) else { issue(key); return 0 }
                    return value
                }
                func layer(_ key: String, fallback: PcbLayer = .noLayer) -> PcbLayer {
                    guard let pick = p.values[key] else { return fallback }
                    guard let value = PcbLayer(token: bytes.string(pick.range)) else { issue(key); return fallback }
                    return value
                }
                func reference<T>(_ key: String, _: T.Type) -> ID<T>? {
                    guard let pick = p.values[key] else { return nil }
                    guard let value = bytes.int(pick.range), value >= -1, value <= Int(UInt32.max) else { issue(key); return nil }
                    return value == -1 || value == 65535 ? nil : ID(document, UInt32(value))
                }
                var flags: UInt16 = 0
                if !p.bool("LOCKED") { flags |= 4 }
                if p.bool("USERROUTED") { flags |= 8 }
                if p.bool("SELECTION") { flags |= 1 }
                if p.bool("POLYGONOUTLINE") { flags |= 2 }
                if p.bool("KEEPOUT") { flags |= 0x0200 }
                let header = PrimitiveHeader(layer: layer("LAYER", fallback: kind == "Via" ? PcbLayer(legacy: 74) : .noLayer), flags: flags,
                    net: reference("NET", Net.self), polygon: reference("POLYGON", Polygon.self), component: reference("COMPONENT", Component.self))
                func append<S>(_ row: S.Row, to table: inout Table<S>) {
                    if bad { table.skipSlot() } else { table.append(row, source: origin) }
                }
                func checkID(_ slot: Int) {
                    if let pick = p.values["ID"], bytes.int(pick.range) != slot { issue("ID (must match record order)") }
                }
                func vertices() -> [ShapeVertex] {
                    var count = 0
                    for key in p.values.keys where key.hasPrefix("VX") {
                        guard let index = Int(key.dropFirst(2)), (0..<100_000).contains(index) else { issue("vertex count"); return [] }
                        count = max(count, index + 1)
                    }
                    return (0..<count).map { i in
                        ShapeVertex(x: coord("VX\(i)", required: true), y: coord("VY\(i)", required: true), isArc: p.string("KIND\(i)") == "1",
                            centerX: coord("CX\(i)"), centerY: coord("CY\(i)"), radius: coord("R\(i)"), startAngle: angle("SA\(i)"), endAngle: angle("EA\(i)"))
                    }
                }
                switch kind {
                case "Board": boardProperties.append(contentsOf: bytes); boardProperties.append(UInt8(ascii: "|"))
                case "Net":
                    checkID(board.nets.slotCount); append(Net(name: p.string("NAME")), to: &board.nets)
                case "Component":
                    checkID(board.components.slotCount)
                    append(Component(layer: header.layer, x: coord("X", required: true), y: coord("Y", required: true), rotation: angle("ROTATION"), designator: p.string("SOURCEDESIGNATOR"), pattern: p.string("PATTERN"), uniqueID: p.string("UNIQUEID"), sourceUniqueID: p.string("SOURCEUNIQUEID"), nameVisible: p.values["NAMEON"] == nil || p.bool("NAMEON"), commentVisible: p.bool("COMMENTON"), kind: PcbComponentKind(kind: p.string("COMPONENTKIND"), version2: p.string("COMPONENTKINDVERSION2"), version3: p.string("COMPONENTKINDVERSION3")), locked: p.bool("LOCKED"), primitivesLocked: p.bool("PRIMITIVELOCK")), to: &board.components)
                case "Track": append(Track(header: header, startX: coord("X1", required: true), startY: coord("Y1", required: true), endX: coord("X2", required: true), endY: coord("Y2", required: true), width: coord("WIDTH", required: true)), to: &board.tracks)
                case "Arc": append(Arc(header: header, centerX: coord("LOCATION.X", required: true), centerY: coord("LOCATION.Y", required: true), radius: coord("RADIUS", required: true), startAngle: angle("STARTANGLE"), endAngle: angle("ENDANGLE"), width: coord("WIDTH", required: true)), to: &board.arcs)
                case "Via":
                    // `REMOVEDPADS=SerializeLayerHash.Version=2,ClassName=TLayerToBoolean,<V7 layer id>=1,...`, absent when none is removed
                    // (LimeSDR: equal to the binary map in all 2,099 vias). Anything else is unreadable: no map.
                    var removed: UInt32? = 0
                    let entries = p.string("REMOVEDPADS").split(separator: ",", omittingEmptySubsequences: false)
                    if p.values["REMOVEDPADS"] != nil, entries.prefix(2) != ["SerializeLayerHash.Version=2", "ClassName=TLayerToBoolean"] { removed = nil }
                    for entry in entries.dropFirst(2) where removed != nil {
                        let pair = entry.split(separator: "=", omittingEmptySubsequences: false)
                        guard pair.count == 2, let slot = UInt32(pair[0]).flatMap({ Via.slot(PcbLayer($0)) }), pair[1] == "0" || pair[1] == "1" else { removed = nil; break }
                        if pair[1] == "1" { removed? |= 1 << slot }
                    }
                    append(Via(header: header, x: coord("X", required: true), y: coord("Y", required: true), diameter: coord("DIAMETER", required: true), holeSize: coord("HOLESIZE"), startLayer: layer("STARTLAYER"), endLayer: layer("ENDLAYER"), removedLands: removed), to: &board.vias)
                case "Fill": append(Fill(header: header, x1: coord("X1", required: true), y1: coord("Y1", required: true), x2: coord("X2", required: true), y2: coord("Y2", required: true), rotation: angle("ROTATION")), to: &board.fills)
                case "Pad":
                    func shape(_ key: String) -> UInt8 {
                        switch p.string(key).uppercased() { case "ROUND": return 1; case "RECTANGLE": return 2; case "OCTAGONAL": return 3; case "ROUNDEDRECTANGLE": return 1; case "": if key == "SHAPE" { issue(key); return 0 }; return shape("SHAPE"); default: issue(key); return 0 }
                    }
                    let base = PadShape(shape: shape("SHAPE"), sizeX: coord("XSIZE", required: true), sizeY: coord("YSIZE", required: true))
                    func padShape(_ prefix: String) -> PadShape {
                        guard p.values[prefix + "XSIZE"] != nil || p.values[prefix + "SHAPE"] != nil else { return base }
                        return PadShape(shape: shape(prefix + "SHAPE"), sizeX: p.values[prefix + "XSIZE"] == nil ? base.sizeX : coord(prefix + "XSIZE"), sizeY: p.values[prefix + "YSIZE"] == nil ? base.sizeY : coord(prefix + "YSIZE"))
                    }
                    var stack: UInt32?
                    // A layer is rounded by its own SHAPE key (TOP/MID/BOT) or, when that is absent, by the base SHAPE.
                    func roundedLayer(_ prefix: String) -> Bool {
                        let own = p.string(prefix + "SHAPE").uppercased()
                        return (own.isEmpty ? p.string("SHAPE").uppercased() : own) == "ROUNDEDRECTANGLE"
                    }
                    let roundedLayers = (0..<32).map { roundedLayer($0 == 0 ? "TOP" : $0 == 31 ? "BOT" : "MID") }
                    if roundedLayers.contains(true) {
                        var radii = [UInt8](repeating: 0, count: 32)
                        for i in 0..<32 {
                            let key = i == 0 ? "TOPLAYERCRPCT" : i == 31 ? "BOTTOMLAYERCRPCT" : "MIDLAYER\(i)CRPCT"
                            if let spelling = p.values[key] {
                                if let n = bytes.int(spelling.range), (0...100).contains(n) { radii[i] = UInt8(n) } else { issue(key) }
                            }
                        }
                        stack = UInt32(board.padStacks.count)
                        board.padStacks.append(PadStack(innerSizeX: [], innerSizeY: [], innerShape: [], holeShape: byte("HOLETYPE"), slotLength: coord("HOLEWIDTH"), slotRotation: angle("HOLEROTATION"), offsetX: [], offsetY: [], roundedRectangle: true, alternativeShape: roundedLayers.map { $0 ? 9 : 0 }, cornerRadius: radii, removed: [], entries: []))
                    }
                    append(Pad(header: header, designator: p.string("NAME"), x: coord("X", required: true), y: coord("Y", required: true), top: padShape("TOP"), middle: padShape("MID"), bottom: padShape("BOT"), holeSize: coord("HOLESIZE"), rotation: angle("ROTATION"), plated: p.bool("PLATED"), stackMode: byte("PADMODE"), stack: stack), to: &board.pads)
                case "ComponentBody":
                    // Same model values as ComponentBodies6 for the imported fields (see file-io-and-formats.md).
                    // The declared count bounds the work; the first missing vertex stops the loop.
                    var points: [ContourPoint] = [], arcs = false
                    if let count = Int(p.string("MAINCONTOURVERTEXCOUNT")), (3...100_000).contains(count) {
                        for i in 0..<count {
                            if bad { break }
                            points.append(ContourPoint(x: FractionalCoord(coord("VX\(i)", required: true)), y: FractionalCoord(coord("VY\(i)", required: true))))
                            arcs = arcs || p.string("KIND\(i)") == "1"
                        }
                    } else { issue("main contour count") }
                    if arcs { problems.append(.init(path: "ASCII", range: range, reason: .approximation("body outline arcs are read as straight chords"))) }
                    let first = board.contours.append(bad ? [] : points)
                    append(ComponentBody(header: header, contours: first..<first + 1, standoffHeight: coord("STANDOFFHEIGHT"), overallHeight: coord("OVERALLHEIGHT")), to: &board.bodies)
                case "Text":
                    var text = p.string("TEXT")
                    if let wide = p.values["WIDESTRING"] {
                        let spelling = bytes.string(wide.range)
                        if spelling.isEmpty { text = "" }
                        else if spelling.split(separator: ",", omittingEmptySubsequences: false).allSatisfy({ UInt16($0) != nil }) { text = bytes.string(wide.range, .charlist) } else { issue("WIDESTRING") }
                    }
                    append(PcbText(header: header, x: coord("X", required: true), y: coord("Y", required: true), height: coord("HEIGHT", required: true), strokeWidth: coord("WIDTH"), rotation: angle("ROTATION"), mirrored: p.bool("MIRROR"), kind: p.bool("USETTFONTS") ? 1 : 0, font: p.string("FONTNAME"), text: text, isDesignator: p.bool("DESIGNATOR"), isComment: p.bool("COMMENT")), to: &board.texts)
                case "Polygon":
                    checkID(board.polygons.slotCount)
                    let outline = board.shapeOutlines.append(vertices())
                    var polygonName = p.string("NAME")
                    if let pick = p.values["NAME"], polygonName.contains(","), polygonName.split(separator: ",", omittingEmptySubsequences: false).allSatisfy({ UInt16($0) != nil }) { polygonName = bytes.string(pick.range, .charlist) }
                    append(Polygon(layer: header.layer, net: header.net, name: polygonName, isSplitPlane: p.string("POLYGONTYPE") == "Split Plane", hatchStyle: p.string("HATCHSTYLE"), trackWidth: coord("TRACKWIDTH"), shelved: p.bool("SHELVED"), outline: outline), to: &board.polygons)
                case "Region":
                    let shaped = p.bool("ISSHAPEBASED")
                    let vs = shaped ? vertices() : []
                    if shaped, let count = Int(p.string("MAINCONTOURVERTEXCOUNT")), count != vs.count {
                        let repeated = count == vs.count - 1 && vs.first?.x == vs.last?.x && vs.first?.y == vs.last?.y
                        if !repeated { issue("MAINCONTOURVERTEXCOUNT") }
                    }
                    let contourStart = UInt32(board.contours.count)
                    func tick(_ key: String) -> FractionalCoord {
                        guard let pick = p.values[key], let number = bytes.double(pick.range), let value = FractionalCoord(exactly: number) else { issue(key); return FractionalCoord(0) }
                        return value
                    }
                    var remainingVertices = 100_000 - vs.count
                    func contour(_ count: Int, prefix: String) -> [ContourPoint]? {
                        guard count <= remainingVertices else { issue("region vertex budget"); return nil }
                        remainingVertices -= count
                        var points: [ContourPoint] = []
                        for vertex in 0..<count {
                            let point = ContourPoint(x: tick("\(prefix)X\(vertex)"), y: tick("\(prefix)Y\(vertex)"))
                            guard !bad else { return nil }
                            points.append(point)
                        }
                        return points
                    }
                    if shaped { if vs.count < 3 { issue("region outline") } }
                    else if let count = Int(p.string("MAINCONTOURVERTEXCOUNT")), (3...100_000).contains(count) {
                        if let points = contour(count, prefix: "MV") { _ = board.contours.append(points) }
                    } else { issue("main contour count") }
                    let firstHole = UInt32(board.contours.count)
                    if p.values["HOLECOUNT"] != nil, Int(p.string("HOLECOUNT")) == nil { issue("HOLECOUNT") }
                    let holeCount = Int(p.string("HOLECOUNT")) ?? 0
                    if !(0...100_000).contains(holeCount) { issue("HOLECOUNT") }
                    else {
                        for hole in 0..<holeCount {
                            guard let count = Int(p.string("HOLE\(hole)VERTEXCOUNT")), (3...100_000).contains(count) else { issue("hole vertex count"); break }
                            // ASCII region holes are raw ticks, unlike the mil-valued main contour (corpus confirmed).
                            guard !bad, let points = contour(count, prefix: "H\(hole)V") else { break }
                            _ = board.contours.append(points)
                        }
                    }
                    if shaped {
                        let outline = board.shapeOutlines.append(vs)
                        append(ShapeBasedRegion(header: header, kind: byte("KIND"), outline: outline, holes: firstHole..<UInt32(board.contours.count)), to: &board.shapeBasedRegions)
                        board.regions.skipSlot()
                    } else {
                        append(Region(header: header, kind: byte("KIND"), contours: contourStart..<UInt32(board.contours.count)), to: &board.regions)
                        board.shapeBasedRegions.skipSlot()
                    }
                default: break
                }
            }
        }
        // Reuse the board-layer property decoder on a property payload, never a fabricated container.
        guard let propertyLength = UInt32(exactly: boardProperties.count) else { throw AsciiPcbError.notAsciiPcb }
        var payload = Data(); var length = propertyLength.littleEndian
        withUnsafeBytes(of: &length) { payload.append(contentsOf: $0) }; payload.append(boardProperties)
        let stream = CutStream(path: "Board6/Data", framing: .props, bytes: payload, head: 0..<0, records: [0..<payload.count], problems: [], headerCount: 1)
        let layers = PcbImport.layers(Source(index: 0, stream: stream), document)
        board.readView(payload, record: 0..<payload.count)
        // Layer rows span Board sections; do not expose decoder-adapter offsets as source provenance.
        for id in layers.0.ids { board.layers.append(layers.0[id]!) }
        problems += layers.1.map { .init(path: "ASCII Board properties", range: 0..<0, reason: $0.reason) }
        let linkedNets = board.nets, linkedComponents = board.components, linkedPolygons = board.polygons
        func link<S: PrimitiveStorage>(_ table: inout Table<S>) {
            for id in Array(table.ids) {
                var row = table[id]!
                let range = table.source(of: id)?.range ?? 0..<0
                if let net = row.header.net, linkedNets[net] == nil { problems.append(.init(path: "ASCII", range: range, reason: .unresolved("net", net.slot))); row.header.net = nil }
                if let component = row.header.component, linkedComponents[component] == nil { problems.append(.init(path: "ASCII", range: range, reason: .unresolved("component", component.slot))); row.header.component = nil }
                if let polygon = row.header.polygon, !polygon.isBoardOutline, linkedPolygons[polygon] == nil { problems.append(.init(path: "ASCII", range: range, reason: .unresolved("polygon", polygon.slot))); row.header.polygon = nil }
                try! table.update(id, to: row)
            }
        }
        link(&board.tracks); link(&board.arcs); link(&board.pads); link(&board.vias); link(&board.fills); link(&board.texts); link(&board.regions); link(&board.shapeBasedRegions); link(&board.bodies)
        board.adoptDesignatorTexts()
        self.board = board; self.source = data; self.records = records; self.problems = problems; self.sourceURL = sourceURL
    }

    public var counts: [String: Int] {
        var result = ["components": board.components.count, "nets": board.nets.count, "layers": board.layers.count, "polygons": board.polygons.count]
        for (kind, table) in board.primitiveTables { result[kind] = (0..<table.slotCount).count(where: table.isLive) }
        return result
    }
    public var recordCounts: [String: Int] { Dictionary(grouping: records, by: \.kind).mapValues(\.count) }
    public func preservingData() -> Data { source }
    public func savePreserving(to url: URL) throws {
        if let sourceURL, sourceURL.standardizedFileURL.resolvingSymlinksInPath() == url.standardizedFileURL.resolvingSymlinksInPath() { throw AsciiPcbError.sourceOverwrite }
        try SafeWrite.write(source, to: url)
    }
    public func saveEdited(_ edited: Board, to url: URL) throws { throw AsciiPcbError.unsupportedEdit }
}

public struct AsciiPcbRecord: Sendable {
    public let kind: String
    /// Exact source bytes, including the original line ending. Unknown lines stay in order.
    public let range: Range<Int>
}

private struct AsciiPcbProperties {
    let raw: UnsafeRawBufferPointer
    var values: [String: Pick] = [:]
    init(_ raw: UnsafeRawBufferPointer) {
        self.raw = raw
        var unicode: [String: Pick] = [:]
        forEachProperty(raw) { key, value in
            let (name, encoding) = raw.twin(key)
            let nameString = raw.string(name).uppercased()
            if encoding == .charlist { unicode[nameString].offer(value, encoding) }
            else { values[nameString].offer(value, encoding) }
        }
        if string("UNICODE").uppercased().contains("EXISTS") {
            for (key, pick) in unicode { values[key].offer(pick.range, pick.encoding) }
        }
    }
    func string(_ key: String) -> String { values[key]?.string(raw) ?? "" }
    func bool(_ key: String) -> Bool { values[key].map { raw.bool($0.range) } ?? false }
}
