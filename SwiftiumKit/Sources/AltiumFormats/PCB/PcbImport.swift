import Foundation
import SwiftiumModel

/// Pipeline step 4 (Architecture 6.1) for binary PcbDoc: the cut records decoded into the
/// board tables, one child task per stream. Rows are appended in file order, so a row's slot
/// is its record index and loading the same file always gives the same IDs. Reference
/// fields (net, polygon, component) hold the ID of the record they index; the linker
/// (step 5) checks that each one resolves.
///
/// Every row keeps its record's byte range (`SourceRecord.stream` indexes `cut.streams`),
/// so fields not decoded stay in the source bytes; streams not decoded stay in `cut`.
public struct PcbImport: Sendable {
    public var board: Board
    /// The source bytes: every stream, cut into records.
    public let cut: PcbRecordCut
    /// The cut's problems, then records the decoders could not read (each one's slot is
    /// skipped, so later rows keep their file-order slots).
    public let problems: [RecordProblem]
    /// Winning Board6 tokens; overridden names and cache rows remain separate source data.
    let layerProperties: [LayerProperties]

    public init(_ cut: PcbRecordCut, document: DocumentID = DocumentID()) async {
        await self.init(cut, document: document, aliases: [:], textStrings: [:])
        // Read by the Layer Stack/Design Rules tabs, 3D and the writer, never by the load itself: decoded on first read.
        board.decodeLater(layerStack: { PcbLayerStack(cut: cut) }, rules: { PcbRules(cut: cut) }, classes: { PcbClasses(cut: cut) })
    }

    // PcbLib records reuse these decoders while keeping their original stream and byte ranges.
    init(_ cut: PcbRecordCut, document: DocumentID, aliases: [String:Int], textStrings: [Int32:String]) async {
        func source(_ path: String) -> Source? {
            (aliases[path] ?? cut.streams.firstIndex { $0.path.caseInsensitiveCompare(path) == .orderedSame })
                .map { Source(index: UInt32($0), stream: cut.streams[$0]) }
        }
        let d = document
        async let tracks = Self.binary(source("Tracks6/Data"), type: 4, minimum: 33, TrackColumns.self, d) { p, _ in
            Track(
                header: primitiveHeader(p, v7At: 41, d), startX: p.coord(13), startY: p.coord(17), endX: p.coord(21),
                endY: p.coord(25), width: p.coord(29))
        }
        async let arcs = Self.binary(source("Arcs6/Data"), type: 1, minimum: 45, ArcColumns.self, d) { p, _ in
            Arc(
                header: primitiveHeader(p, v7At: 52, d), centerX: p.coord(13), centerY: p.coord(17), radius: p.coord(21),
                startAngle: p.f64(25), endAngle: p.f64(33), width: p.coord(41))
        }
        async let vias = Self.binary(source("Vias6/Data"), type: 3, minimum: 31, ViaColumns.self, d) { p, _ in
            Via(
                header: primitiveHeader(p, v7At: nil, d), x: p.coord(13), y: p.coord(17), diameter: p.coord(21),
                holeSize: p.coord(25), startLayer: PcbLayer(legacy: p[29]), endLayer: PcbLayer(legacy: p[30]), mask: Self.maskSettings(p, via: true),
                nativeStackMode: p.count > 74 && p[74] != 0 ? p[74] : nil,
                // one byte per copper slot, non-zero removed.
                removedLands: p.count >= 241 ? (0..<32).reduce(UInt32(0)) { p[209 + $1] != 0 ? $0 | 1 << UInt32($1) : $0 } : nil,
                // @75: 32 coords, read only for a non-simple stack mode.
                layerDiameters: p.count >= 203 && p[74] != 0 ? (0..<32).map { p.coord(75 + 4 * $0) } : nil)
        }
        async let fills = Self.binary(source("Fills6/Data"), type: 6, minimum: 37, FillColumns.self, d) { p, _ in
            Fill(
                header: primitiveHeader(p, v7At: 42, d), x1: p.coord(13), y1: p.coord(17), x2: p.coord(21), y2: p.coord(25),
                rotation: p.f64(29))
        }
        async let texts = Self.texts(source("Texts6/Data"), wideStrings: source("WideStrings6/Data"), d, strings: textStrings)
        // Component parameters name components by unique ID: read in the components task, off the sequential tail.
        async let components = Self.components(source("Components6/Data"), d, parameters: source("PrimitiveParameters/Data"))
        async let nets = Self.nets(source("Nets6/Data"), d)
        async let layers = Self.layers(source("Board6/Data"), d)
        async let pads = Self.pads(source("Pads6/Data"), d)
        async let regions = Self.outlined(source("Regions6/Data"), type: 11, shapeBased: false, keys: ["KIND"], RegionColumns.self, d) {
            header, byte, values, outline, holes, bad in
            Region(header: header, kind: values.kind(bad), contours: outline..<holes.upperBound, layerByte: byte)
        }
        async let shapeBasedRegions = Self.outlined(
            source("ShapeBasedRegions6/Data"), type: 11, shapeBased: true, keys: ["KIND"], ShapeBasedRegionColumns.self, d
        ) { header, byte, values, outline, holes, bad in
            ShapeBasedRegion(header: header, kind: values.kind(bad), outline: outline, holes: holes, layerByte: byte)
        }
        async let bodies = Self.outlined(
            source("ComponentBodies6/Data"), type: 12, shapeBased: false, keys: ["STANDOFFHEIGHT", "OVERALLHEIGHT"],
            ComponentBodyColumns.self, d
        ) { header, byte, values, outline, _, bad in
            ComponentBody(
                header: header, contours: outline..<outline + 1, standoffHeight: values.coord(1, bad),
                overallHeight: values.coord(2, bad), layerByte: byte)
        }
        async let polygons = Self.polygons(source("Polygons6/Data"), d)

        var board = Board(document: document)
        var problems = cut.problems
        func take<S>(_ decoded: (Table<S>, [RecordProblem])) -> Table<S> {
            problems += decoded.1
            return decoded.0
        }
        board.tracks = take(await tracks)
        board.arcs = take(await arcs)
        (board.dimensionRecords, board.dimensions, board.dimensionIssues) = PcbDocument.dimensions(cut, board: board)
        board.vias = take(await vias)
        for id in board.vias.ids {
            if let message = board.vias[id]?.diameterApproximation, let record = board.vias.source(of: id) {
                problems.append(.init(path: cut.streams[Int(record.stream)].path, range: record.range,
                    reason: .approximation(message)))
            }
        }
        board.fills = take(await fills)
        board.texts = take(await texts)
        let decodedComponents = await components
        board.components = take((decodedComponents.0, decodedComponents.1))
        board.componentParameters = decodedComponents.2
        board.nets = take(await nets)
        let decodedLayers = await layers
        board.layers = take((decodedLayers.0, decodedLayers.1))
        layerProperties = decodedLayers.2
        if let s = source("Board6/Data"), let record = s.stream.records.first { board.readView(s.stream.bytes, record: record) }
        let (padTable, padProblems, stacks) = await pads
        board.pads = take((padTable, padProblems))
        board.padStacks = stacks

        // Each stream filled its own outline pools; append them and rebase the rows' indices.
        let plain = await regions
        board.regions = take((plain.table, plain.problems))
        board.contours = plain.contours
        let shaped = await shapeBasedRegions
        board.shapeOutlines = shaped.shapes
        let holes = board.contours.append(contentsOf: shaped.contours)
        board.shapeBasedRegions = take((rebased(shaped.table, by: holes) { $0.holes = $0.holes.shifted($1) }, shaped.problems))
        let body = await bodies
        let outlines = board.contours.append(contentsOf: body.contours)
        board.bodies = take((rebased(body.table, by: outlines) { $0.contours = $0.contours.shifted($1) }, body.problems))
        let polygon = await polygons
        let corners = board.shapeOutlines.append(contentsOf: polygon.shapes)
        board.polygons = take((rebased(polygon.table, by: corners) { $0.outline += $1 }, polygon.problems))
        board.planeRules = Self.planeRules(source("Rules6/Data"))
        board.planeIssues = Self.planeOverrideIssues(source("Pads6/Data"),via:false) + Self.planeOverrideIssues(source("Vias6/Data"),via:true)
        board.boardCutoutRegions = Self.boardCutouts(source("Regions6/Data"))
        board.boardCutoutShapeRegions = Self.boardCutouts(source("ShapeBasedRegions6/Data"))
        let keepoutStreams: [(String, String, UInt8, Int?)] = [("Track", "Tracks6", 4, 45), ("Arc", "Arcs6", 1, 56), ("Fill", "Fills6", 6, 46),
                                                               ("Region", "Regions6", 11, nil), ("ShapeBasedRegion", "ShapeBasedRegions6", 11, nil)]
        for (kind, path, type, offset) in keepoutStreams {
            let bits = Self.keepoutRestrictions(source(path + "/Data"), type: type, at: offset)
            if !bits.isEmpty { board.keepoutRestrictions[kind] = bits }
        }
        board.maskRules = Self.maskRules(source("Rules6/Data"))
        board.waivedViolations = Self.waivedViolations(source("WaivedViolations/Data"))
        board.rulesToCheck = Self.rulesToCheck(source("Design Rule Checker Options6/Data"))
        Self.primitiveMasks(source("ExtendedPrimitiveInformation/Data"), board: &board)
        Self.customMaskShapes(source("CustomMaskShapes/Data"), board: &board)
        Self.embeddedFonts(source("EmbeddedFonts6/Data"), board: &board)
        board.adoptDesignatorTexts()
        self.board = board
        self.cut = cut
        self.problems = problems
    }
}

struct Source: Sendable {
    var index: UInt32
    var stream: CutStream
}

/// Rows decoded from one stream and the outline pools they point into.
struct Outlined<S: RowStorage>: Sendable {
    var table: Table<S>
    var problems: [RecordProblem] = []
    var contours = ContourPool()
    var shapes = ShapeOutlinePool()
}

/// `table` with every live row's pool indices moved by `offset` (`edit` does one row).
private func rebased<S>(_ table: Table<S>, by offset: UInt32, _ edit: (inout S.Row, UInt32) -> Void) -> Table<S> {
    guard offset != 0 else { return table }
    var table = table
    for id in Array(table.ids) {
        var row = table[id]!
        edit(&row, offset)
        try! table.update(id, to: row)
    }
    return table
}

extension Range<UInt32> {
    func shifted(_ offset: UInt32) -> Self { lowerBound + offset..<upperBound + offset }
}

extension PcbImport {
    /// Restriction bits of the keep-out records (flags `0x0200`) of a stream, by slot: the byte at `offset` of
    /// a Tracks6/Arcs6/Fills6 record, a region's `KEEPOUTRESTRICTIONS` (`offset` nil). A record too short for the byte or a region without
    /// the key bars all (0x1F, the spec default); a saved 0 is kept (it bars nothing, `PcbCopper`);
    /// an unreadable value leaves the slot out.
    static func keepoutRestrictions(_ source: Source?, type: UInt8, at offset: Int?) -> [UInt32: UInt8] {
        guard let stream = source?.stream else { return [:] }
        var result: [UInt32: UInt8] = [:]
        stream.bytes.withUnsafeBytes { raw in
            for (slot, range) in stream.records.enumerated() where raw[range.lowerBound] == type {
                let p = BinaryRecord(raw: raw, range: range).block(0)
                guard p.count >= 3, p.le(1, UInt16.self) & 0x0200 != 0 else { continue }
                if let offset { result[UInt32(slot)] = offset < p.count ? p[offset] : 0x1F; continue }
                guard p.count >= 22, case let length = Int(p.le(18, UInt32.self)), length <= p.count - 22 else { continue }
                let value = previewProperties(Data(p[22..<22 + length]), offset: 0)["KEEPOUTRESTRICTIONS"]
                if let bits = value.map({ UInt8($0.trimmingCharacters(in: .whitespaces)) }) ?? 0x1F { result[UInt32(slot)] = bits }
            }
        }
        return result
    }

    /// `WaivedViolations` records in file order. An unreadable `RULEINDEX` or `PRIM<i>KIND`/`PRIM<i>INDEX` pair
    /// is kept as nil, and bytes that do not cut into records add one waiver with neither, so the rule check can say so.
    /// drc-view U4: `RULESETTOCHECK` and `ONLINERULESETTOCHECK` of the `DesignRuleCheckerOptions` record, comma
    /// lists of rule-kind ordinals (a token that is no integer is dropped); nil for an absent stream or key. The stream is never
    /// rewritten (not a counted storage), so a save keeps its bytes.
    static func rulesToCheck(_ source: Source?) -> PcbRulesToCheck {
        guard let stream = source?.stream, let range = stream.records.first, range.count >= 4 else { return PcbRulesToCheck() }
        var values: [String: String] = [:]
        stream.bytes.withUnsafeBytes { raw in
            let p = UnsafeRawBufferPointer(rebasing: raw[range.lowerBound + 4..<range.upperBound])
            forEachProperty(p) { key, value in values[p.string(key).uppercased()] = p.string(value) }
        }
        func ordinals(_ key: String) -> Set<Int>? {
            values[key].map { Set($0.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }) }
        }
        return PcbRulesToCheck(batch: ordinals("RULESETTOCHECK"), online: ordinals("ONLINERULESETTOCHECK"))
    }

    static func waivedViolations(_ source: Source?) -> [PCBWaivedViolation] {
        guard let stream = source?.stream else { return [] }
        var result = stream.problems.map { _ in PCBWaivedViolation(rule: nil, objects: nil) }
        stream.bytes.withUnsafeBytes { raw in
            for range in stream.records {
                guard range.count >= 4 else { result.append(PCBWaivedViolation(rule: nil, objects: nil)); continue }
                let p = UnsafeRawBufferPointer(rebasing: raw[range.lowerBound + 4..<range.upperBound])
                var values: [String: String] = [:]
                forEachProperty(p) { key, value in values[p.string(key).uppercased()] = p.string(value).trimmingCharacters(in: .whitespaces) }
                var objects: [PCBWaivedViolation.Object]? = []
                for i in 1... {
                    let kind = values["PRIM\(i)KIND"], index = values["PRIM\(i)INDEX"]
                    if kind == nil, index == nil { break }
                    guard let kind, let slot = index.flatMap({ UInt32($0) }) else { objects = nil; break }
                    objects?.append(.init(kind: kind, index: slot))
                }
                result.append(PCBWaivedViolation(rule: values["RULEINDEX"].flatMap { Int($0) }.flatMap { $0 >= 0 ? $0 : nil },
                                                 objects: objects?.isEmpty == false ? objects : nil,
                                                 createdAt: values["CREATEDAT"], author: values["AUTHORTITLE"], comment: values["COMMENT"]))
            }
        }
        return result
    }
}

// MARK: Binary primitives

extension PcbImport {
    /// Decodes each `binrec` of `source` whose type byte is `type` and whose sub-block `block`
    /// has at least `minimum` bytes; `row` gets that sub-block's payload and the record.
    static func binary<S: RowStorage>(
        _ source: Source?, type: UInt8, block: Int = 0, minimum: Int, _: S.Type, _ document: DocumentID,
        row: (UnsafeRawBufferPointer, BinaryRecord) -> S.Row
    ) -> (Table<S>, [RecordProblem]) {
        var table = Table<S>(document: document)
        var problems: [RecordProblem] = []
        guard let source else { return (table, problems) }
        let stream = source.stream
        stream.bytes.withUnsafeBytes { raw in
            for range in stream.records {
                let record = BinaryRecord(raw: raw, range: range)
                let first = raw[range.lowerBound] == type ? record.block(block) : UnsafeRawBufferPointer(start: nil, count: 0)
                if raw[range.lowerBound] != type || first.count < minimum {
                    let reason: RecordProblem.Reason =
                        raw[range.lowerBound] != type ? .unexpectedType(raw[range.lowerBound]) : .shortRecord
                    problems.append(RecordProblem(path: stream.path, range: range, reason: reason))
                    table.skipSlot()
                    continue
                }
                table.append(row(first, record), source: SourceRecord(stream: source.index, range: range))
            }
        }
        return (table, problems)
    }

    /// Texts6 records with their text from `WideStrings6` when the record
    /// names an entry, else the 8-bit copy of sub-block 2. Special strings stay unresolved.
    static func texts(_ source: Source?, wideStrings: Source?, _ d: DocumentID, strings: [Int32:String] = [:]) -> (Table<TextColumns>, [RecordProblem]) {
        var wide = strings
        if let stream = wideStrings?.stream {
            stream.bytes.withUnsafeBytes { raw in
                for range in stream.records {
                    let entry = UnsafeRawBufferPointer(rebasing: raw[range])
                    wide[entry.le(0, Int32.self)] = utf16(UnsafeRawBufferPointer(rebasing: entry[8...]))
                }
            }
        }
        var missing: [RecordProblem] = []
        let (table, problems) = binary(source, type: 5, minimum: 44, TextColumns.self, d) { p, record in
            let n = p.count
            let index = n >= 119 ? p.le(115, Int32.self) : -1
            let text: String
            if index >= 0, let string = wide[index] {
                text = string
            } else {
                if index >= 0 {
                    missing.append(
                        RecordProblem(
                            path: source!.stream.path, range: record.range,
                            reason: .unresolved("WideStrings6", UInt32(index))))
                }
                text = record.blocks > 1 ? pstring(record.block(1)) : ""
            }
            return PcbText(
                header: primitiveHeader(p, v7At: 226, d), x: p.coord(13), y: p.coord(17), height: p.coord(21),
                strokeWidth: p.coord(36), rotation: p.f64(27), mirrored: p[35] != 0, kind: n >= 161 ? p[160] : p[43],
                font: n >= 110 ? utf16(UnsafeRawBufferPointer(rebasing: p[46..<110])) : "", text: text, isDesignator: p[41] != 0, isComment: p[40] != 0, shortRecord: n < 226,
                frame: n > 230 && p[230] != 0 ? .init(width: p.coord(124), height: p.coord(128), justification: n <= 240 || p[240] != 0 ? p[132] : 3,
                                                      margin: n > 231 && p[231] != 0 ? 0 : p.coord(111)) : nil,
                inverted: n >= 132 && p[110] != 0 ? .init(margin: p.coord(111), width: p.coord(124), height: p.coord(128), fixed: p[123] != 0) : nil,
                bold: n > 45 && p[44] != 0, italic: n > 45 && p[45] != 0, strokeFont: p.le(25, UInt16.self))
        }
        return (table, problems + missing)
    }
}

// MARK: Pads

extension PcbImport {
    /// Pads6 records; sub-block 6 becomes a shared `PadStack` (equal bytes, one stack).
    static func pads(_ source: Source?, _ d: DocumentID) -> (Table<PadColumns>, [RecordProblem], [PadStack]) {
        var stacks: [PadStack] = []
        var known: [[UInt8]: UInt32] = [:]
        var bad: [RecordProblem] = []
        let (table, problems) = binary(source, type: 2, block: 4, minimum: 63, PadColumns.self, d) { p, record in
            var stack: UInt32?
            let six = record.block(5)
            if !six.isEmpty {
                let key = [UInt8](six)
                if let index = known[key] {
                    stack = index
                } else if let decoded = padStack(six) {
                    stack = UInt32(stacks.count)
                    known[key] = stack
                    stacks.append(decoded)
                } else {
                    bad.append(RecordProblem(path: source!.stream.path, range: record.range, reason: .badValue("PADSTACK")))
                }
            }
            return Pad(
                header: primitiveHeader(p, v7At: 114, d), designator: pstring(record.block(0)), x: p.coord(13),
                y: p.coord(17), top: PadShape(shape: p[49], sizeX: p.coord(21), sizeY: p.coord(25)),
                middle: PadShape(shape: p[50], sizeX: p.coord(29), sizeY: p.coord(33)),
                bottom: PadShape(shape: p[51], sizeX: p.coord(37), sizeY: p.coord(41)), holeSize: p.coord(45),
                rotation: p.f64(52), plated: p[60] != 0, stackMode: p[62], stack: stack, mask: Self.maskSettings(p, via: false))
        }
        return (table, problems + bad, stacks)
    }

    /// Sub-block 6; nil when it is too short for its fields or entry table.
    static func padStack(_ q: UnsafeRawBufferPointer) -> PadStack? {
        guard q.count >= 596 else { return nil }
        func coords(_ o: Int, _ n: Int) -> [Int64] { (0..<n).map { q.coord(o + 4 * $0) } }
        func bytes(_ o: Int, _ n: Int) -> [UInt8] { Array(q[o..<o + n]) }
        var entries: [PadStackEntry] = []
        if q.count >= 636 {
            let count = Int(q.le(628, UInt32.self)), size = Int(q.le(632, UInt32.self))
            guard size >= 14, count <= (q.count - 636) / size else { return nil }
            entries = (0..<count).map { i in
                let o = 636 + i * size
                return PadStackEntry(
                    layer: PcbLayer(q.le(o, UInt32.self)), shape: q[o + 4], sizeX: q.coord(o + 5), sizeY: q.coord(o + 9),
                    cornerRadius: q[o + 13])
            }
        }
        return PadStack(
            innerSizeX: coords(0, 29), innerSizeY: coords(116, 29), innerShape: bytes(232, 29), holeShape: q[262],
            slotLength: q.coord(263), slotRotation: q.f64(267), offsetX: coords(275, 32), offsetY: coords(403, 32),
            roundedRectangle: q[531] != 0, alternativeShape: bytes(532, 32), cornerRadius: bytes(564, 32),
            removed: q.count >= 628 ? q[596..<628].map { $0 != 0 } : [], entries: entries)
    }
}

// MARK: Regions and bodies

extension PcbImport {
    /// Region and body records: header, property block at 18, outline vertex count and
    /// vertices (plain `float64` pairs, or N + 1 shape-based vertices), then hole contours
    /// (count at 14; zero for bodies). `row` gets the header, whose layer is the `V7_LAYER`
    /// token's (Altium reads the token, not the byte: 21 5.3.1, 5.5.1) or the byte's when the
    /// token is absent or unreadable, the stored layer byte, the properties (`keys` from index
    /// the outline index (in `contours` or `shapes`) and the hole range in `contours`. A record whose parts overrun
    /// is `shortRecord`; one with a vertex the model cannot hold exactly is `badValue`; both
    /// skip their slot (contours already appended stay unreferenced).
    static func outlined<S: RowStorage>(
        _ source: Source?, type: UInt8, shapeBased: Bool, keys: [StaticString], _: S.Type, _ d: DocumentID,
        row: (
            PrimitiveHeader, _ layerByte: UInt8, Values, _ outline: UInt32, _ holes: Range<UInt32>,
            _ bad: (StaticString) -> Void
        ) -> S.Row
    ) -> Outlined<S> {
        var out = Outlined(table: Table<S>(document: d))
        guard let source else { return out }
        let stream = source.stream
        let keys: [StaticString] = ["V7_LAYER"] + keys
        // Scratch buffers: each contour is built here, then copied into the pool in one go.
        var points = ContiguousArray<ContourPoint>()
        var vertices = ContiguousArray<ShapeVertex>()
        stream.bytes.withUnsafeBytes { raw in
            for range in stream.records {
                func problem(_ reason: RecordProblem.Reason) {
                    out.problems.append(RecordProblem(path: stream.path, range: range, reason: reason))
                }
                guard raw[range.lowerBound] == type else {
                    problem(.unexpectedType(raw[range.lowerBound]))
                    out.table.skipSlot()
                    continue
                }
                let p = BinaryRecord(raw: raw, range: range).block(0)
                // Bounds first: property block, outline, every hole.
                var o = 22
                var fits = p.count >= o
                if fits { o += Int(p.le(18, UInt32.self)) }
                fits = fits && o + 4 <= p.count
                let propsEnd = o
                let count = fits ? Int(p.le(o, UInt32.self)) : 0
                let outlineStart = o + 4
                if fits { o = outlineStart + (shapeBased ? 37 * (count + 1) : 16 * count) }
                let holeCount = fits ? Int(p.le(14, UInt16.self)) : 0
                for _ in 0..<holeCount where fits {
                    fits = o + 4 <= p.count
                    if fits { o += 4 + 16 * Int(p.le(o, UInt32.self)) }
                }
                guard fits, o <= p.count else {
                    problem(.shortRecord)
                    out.table.skipSlot()
                    continue
                }

                var exact = true
                func plain(_ at: Int, _ n: Int) -> UInt32 {
                    points.removeAll(keepingCapacity: true)
                    for i in 0..<n {
                        let x = FractionalCoord(exactly: p.f64(at + 16 * i))
                        let y = FractionalCoord(exactly: p.f64(at + 16 * i + 8))
                        if x == nil || y == nil { exact = false }
                        points.append(ContourPoint(x: x ?? FractionalCoord(0), y: y ?? FractionalCoord(0)))
                    }
                    return out.contours.append(points)
                }
                let outline: UInt32
                if shapeBased {
                    vertices.removeAll(keepingCapacity: true)
                    for i in 0...count {
                        let v = outlineStart + 37 * i
                        vertices.append(
                            ShapeVertex(
                                x: p.coord(v + 1), y: p.coord(v + 5), isArc: p[v] != 0, centerX: p.coord(v + 9),
                                centerY: p.coord(v + 13), radius: p.coord(v + 17), startAngle: p.f64(v + 21),
                                endAngle: p.f64(v + 29)))
                    }
                    outline = out.shapes.append(vertices)
                    o = outlineStart + 37 * (count + 1)
                } else {
                    outline = plain(outlineStart, count)
                    o = outlineStart + 16 * count
                }
                let firstHole = UInt32(out.contours.count)
                for _ in 0..<holeCount {
                    let n = Int(p.le(o, UInt32.self))
                    _ = plain(o + 4, n)
                    o += 4 + 16 * n
                }
                guard exact else {
                    problem(.badValue("vertex"))
                    out.table.skipSlot()
                    continue
                }

                let values = Values(UnsafeRawBufferPointer(rebasing: p[22..<propsEnd]), keys)
                var header = primitiveHeader(p, v7At: nil, d)
                var badKeys: [StaticString] = []
                if let pick = values[0] {
                    if let layer = PcbLayer(token: values.p.string(pick.range)) {
                        header.layer = layer
                    } else {
                        badKeys.append("V7_LAYER")
                    }
                }
                let decoded = row(header, p[0], values, outline, firstHole..<UInt32(out.contours.count)) { badKeys.append($0) }
                for key in badKeys { problem(.badValue("\(key)")) }
                out.table.append(decoded, source: SourceRecord(stream: source.index, range: range))
            }
        }
        return out
    }
}

extension Values {
    /// `KIND` (key 1) as a byte.
    func kind(_ bad: (StaticString) -> Void) -> UInt8 {
        guard let pick = self[1] else { return 0 }
        if let kind = p.int(pick.range).flatMap(UInt8.init(exactly:)) { return kind }
        bad(names[1])
        return 0
    }

    /// A `coord-text` key in ticks, 0 when absent or unreadable.
    func coord(_ i: Int, _ bad: (StaticString) -> Void) -> Int64 {
        guard let pick = self[i] else { return 0 }
        if let ticks = p.coord(pick.range) { return ticks }
        bad(names[i])
        return 0
    }
}

// MARK: Polygons

extension PcbImport {
    static let polygonKeys: [StaticString] = ["LAYER", "NET", "NAME", "POLYGONTYPE", "HATCHSTYLE", "TRACKWIDTH", "SHELVED", "POURINDEX", "IGNOREVIOLATIONS", "LOCKED",
                                              // 10...22: `PolygonPour`, in its field order.
                                              "REMOVENECKS", "NECKWIDTHTHRESHOLD", "NECKWIDTHFROMRULE", "REMOVEISLANDSBYAREA", "AREATHRESHOLD", "REMOVEDEAD",
                                              "ARCRESOLUTION", "POUROVER", "POUROVERSTYLE", "OBEYPOLYGONCUTOUT", "GRIDSIZE", "MINPRIMLENGTH", "USEOCTAGONS",
                                              // 23...25: the pour state (`Polygon.pourStale`).
                                              "POURED", "COPPERINVALID", "COPPERINVALIDATE"]

    /// Keys 10...22 of `polygonKeys`; an unreadable number is reported and left nil.
    static func polygonPour(_ p: UnsafeRawBufferPointer, _ values: Values, _ bad: (StaticString) -> Void) -> PolygonPour {
        func flag(_ i: Int) -> Bool? { values[i].map { p.bool($0.range) } }
        func coord(_ i: Int) -> Int64? {
            guard let pick = values[i] else { return nil }
            if let ticks = p.coord(pick.range) { return ticks }
            bad(polygonKeys[i]); return nil
        }
        var pour = PolygonPour()
        pour.removeNecks = flag(10); pour.neckWidthThreshold = coord(11); pour.neckWidthFromRule = flag(12)
        pour.removeIslandsByArea = flag(13)
        if let pick = values[14] { pour.areaThreshold = p.double(pick.range); if pour.areaThreshold == nil { bad("AREATHRESHOLD") } }
        pour.removeDead = flag(15); pour.arcResolution = coord(16); pour.pourOver = flag(17)
        if let pick = values[18] { pour.pourOverStyle = p.int(pick.range); if pour.pourOverStyle == nil { bad("POUROVERSTYLE") } }
        pour.obeyPolygonCutout = flag(19); pour.gridSize = coord(20); pour.minPrimLength = coord(21); pour.useOctagons = flag(22)
        return pour
    }

    /// `NAME`, read as a `charlist` when its plain value holds comma-separated integers (23 section 3).
    static func polygonName(_ p: UnsafeRawBufferPointer, _ pick: Pick) -> String {
        p.string(pick.range, isNameList(p, pick) ? .charlist : pick.encoding)
    }
    static func isNameList(_ p: UnsafeRawBufferPointer, _ pick: Pick) -> Bool {
        pick.encoding == .ansi && p[pick.range].contains(UInt8(ascii: ",")) && p[pick.range].allSatisfy { $0 == UInt8(ascii: ",") || (0x30...0x39).contains($0) }
    }

    /// Polygons6 records with their `KIND<i>`/`VX<i>`... outline in `shapes`.
    static func polygons(_ source: Source?, _ d: DocumentID) -> Outlined<PolygonColumns> {
        var shapes = ShapeOutlinePool()
        var vertices: [ShapeVertex] = []
        let (table, problems) = props(source, PolygonColumns.self, d) { p, bad in
            let values = Values(p, polygonKeys)
            var layer = PcbLayer.noLayer
            if let pick = values[0] {
                if let parsed = PcbLayer(token: p.string(pick.range)) { layer = parsed } else { bad("LAYER") }
            }
            var net: NetID?
            if let pick = values[1] {
                if let n = p.int(pick.range), let index = UInt16(exactly: n) {
                    net = index == 0xFFFF ? nil : ID(d, UInt32(index))
                } else {
                    bad("NET")
                }
            }
            let name = values[2].map { polygonName(p, $0) } ?? ""
            var shelved = false
            if let pick = values[6] { shelved = p.bool(pick.range) }
            var pourIndex: Int?
            if let pick = values[7] { pourIndex = p.int(pick.range); if pourIndex == nil { bad("POURINDEX") } }

            // Size the outline from actual coordinate pairs, never an untrusted largest index.
            var xs: Set<Int> = [], ys: Set<Int> = [], valid = true
            forEachProperty(p) { key, _ in
                for prefix: StaticString in ["VX", "VY"] where p.hasPrefix(key, prefix) {
                    guard let i = p.index(key, prefix, ""), i < min(p.count, 1_000_000) else {
                        valid = false; return
                    }
                    if p.matches(key.lowerBound..<key.lowerBound+2, "VX") { xs.insert(i) }
                    else { ys.insert(i) }
                }
            }
            valid = valid && xs == ys && (xs.isEmpty || xs.max() == xs.count - 1)
            if !valid { bad("vertices") }
            vertices = Array(repeating: ShapeVertex(x: 0, y: 0), count: valid ? xs.count : 0)
            forEachProperty(p) { key, value in
                func vertex(_ prefix: StaticString) -> Int? {
                    guard valid, let i = p.index(key, prefix, "") else { return nil }
                    guard vertices.indices.contains(i) else { bad("vertices"); valid = false; return nil }
                    return i
                }
                func coord(_ name: StaticString) -> Int64 {
                    if let ticks = p.coord(value) { return ticks }
                    bad(name)
                    return 0
                }
                func angle(_ name: StaticString) -> Double {
                    if let degrees = p.double(value) { return degrees }
                    bad(name)
                    return 0
                }
                if let i = vertex("VX") {
                    vertices[i].x = coord("VX")
                } else if let i = vertex("VY") {
                    vertices[i].y = coord("VY")
                } else if let i = vertex("KIND") {
                    vertices[i].isArc = (p.int(value) ?? 0) != 0
                } else if let i = vertex("CX") {
                    vertices[i].centerX = coord("CX")
                } else if let i = vertex("CY") {
                    vertices[i].centerY = coord("CY")
                } else if let i = vertex("R") {
                    vertices[i].radius = coord("R")
                } else if let i = vertex("SA") {
                    vertices[i].startAngle = angle("SA")
                } else if let i = vertex("EA") {
                    vertices[i].endAngle = angle("EA")
                }
            }
            if !valid { vertices.removeAll(keepingCapacity: true) }
            return Polygon(
                layer: layer, net: net, name: name, isSplitPlane: values[3].map { p.matches($0.range, "SPLIT PLANE") } ?? false,
                hatchStyle: values.string(4), trackWidth: values.coord(5, bad), shelved: shelved,
                outline: shapes.append(vertices), pourIndex: pourIndex, ignoreViolations: values[8].map { p.bool($0.range) },
                locked: values[9].map { p.bool($0.range) } ?? false, nameStored: values[2] != nil, pour: polygonPour(p, values, bad),
                trackWidthStored: values[5] != nil,
                pourStale: (values[23].map { p.matches($0.range, "F") || p.matches($0.range, "FALSE") } ?? false)
                    || (values[24].map { p.bool($0.range) } ?? false) || (values[25].map { p.bool($0.range) } ?? false))
        }
        return Outlined(table: table, problems: problems, shapes: shapes)
    }
}

/// A `pstring` sub-block: length byte, then 8-bit text.
func pstring(_ block: UnsafeRawBufferPointer) -> String {
    block.isEmpty ? "" : ansi(UnsafeRawBufferPointer(rebasing: block[1..<min(block.count, 1 + Int(block[0]))]))
}

/// One `binrec` in its stream bytes; the cut has checked its sub-block lengths.
struct BinaryRecord {
    let raw: UnsafeRawBufferPointer
    let range: Range<Int>

    var blocks: Int { raw[range.lowerBound] == 2 ? 6 : raw[range.lowerBound] == 5 ? 2 : 1 }

    /// The payload of sub-block `n` (0-based).
    func block(_ n: Int) -> UnsafeRawBufferPointer {
        var o = range.lowerBound + 1
        for _ in 0..<n { o += 4 + Int(raw.le(o, UInt32.self)) }
        return UnsafeRawBufferPointer(rebasing: raw[o + 4..<o + 4 + Int(raw.le(o, UInt32.self))])
    }
}

/// The common primitive header. The layer is the V7 field at `v7At` when the
/// payload is long enough and that field names a layer the legacy byte cannot.
func primitiveHeader(_ p: UnsafeRawBufferPointer, v7At: Int?, _ d: DocumentID) -> PrimitiveHeader {
    func reference<Kind>(_ offset: Int) -> ID<Kind>? {
        let index = p.le(offset, UInt16.self)
        return index == 0xFFFF ? nil : ID(d, UInt32(index))
    }
    let v7 = v7At.flatMap { p.count >= $0 + 4 ? p.le($0, UInt32.self) : nil }
    return PrimitiveHeader(
        layer: PcbLayer(legacy: p[0], v7: v7), flags: p.le(1, UInt16.self), net: reference(3), polygon: reference(5),
        component: reference(7))
}

extension UnsafeRawBufferPointer {
    func le<T: FixedWidthInteger>(_ offset: Int, _: T.Type) -> T {
        T(littleEndian: loadUnaligned(fromByteOffset: offset, as: T.self))
    }

    /// A `coord`.
    func coord(_ offset: Int) -> Int64 { Int64(le(offset, Int32.self)) }

    func f64(_ offset: Int) -> Double { Double(bitPattern: le(offset, UInt64.self)) }
}

// MARK: Text property records

extension PcbImport {
    /// Decodes each text `propblock` of `source`; `row` gets its payload and reports bad values.
    static func props<S: RowStorage>(
        _ source: Source?, _: S.Type, _ document: DocumentID,
        row: (UnsafeRawBufferPointer, (StaticString) -> Void) -> S.Row
    ) -> (Table<S>, [RecordProblem]) {
        var table = Table<S>(document: document)
        var problems: [RecordProblem] = []
        guard let source else { return (table, problems) }
        let stream = source.stream
        stream.bytes.withUnsafeBytes { raw in
            for range in stream.records {
                guard raw[range.lowerBound + 3] == 0 else {
                    problems.append(RecordProblem(path: stream.path, range: range, reason: .unexpectedType(raw[range.lowerBound + 3])))
                    table.skipSlot()
                    continue
                }
                let payload = UnsafeRawBufferPointer(rebasing: raw[range.lowerBound + 4..<range.upperBound])
                let decoded = row(payload) { key in
                    problems.append(RecordProblem(path: stream.path, range: range, reason: .badValue("\(key)")))
                }
                table.append(decoded, source: SourceRecord(stream: source.index, range: range))
            }
        }
        return (table, problems)
    }

    static let componentKeys: [StaticString] = [
        "LAYER", "X", "Y", "ROTATION", "SOURCEDESIGNATOR", "PATTERN", "UNIQUEID", "SOURCEUNIQUEID", "NAMEON", "COMMENTON",
        "COMPONENTKIND", "COMPONENTKINDVERSION2", "COMPONENTKINDVERSION3", "SOURCEDESCRIPTION", "LOCKED", "PRIMITIVELOCK",
        "NAMEAUTOPOSITION", "COMMENTAUTOPOSITION", "HEIGHT",
    ]
    static let netKeys: [StaticString] = ["NAME"]

    static func components(_ source: Source?, _ d: DocumentID) -> (Table<ComponentColumns>, [RecordProblem]) {
        props(source, ComponentColumns.self, d) { p, bad in
            let values = Values(p, componentKeys)
            func coord(_ i: Int) -> Int64 {
                guard let range = values[i]?.range else { return 0 }
                if let ticks = p.coord(range) { return ticks }
                bad(values.names[i])
                return 0
            }
            var layer = PcbLayer(legacy: 1)
            if let range = values[0]?.range {
                if let parsed = PcbLayer(token: p.string(range)) { layer = parsed } else { bad("LAYER") }
            }
            var rotation = 0.0
            if let range = values[3]?.range {
                if let parsed = p.double(range) { rotation = parsed } else { bad("ROTATION") }
            }
            return Component(
                layer: layer, x: coord(1), y: coord(2), rotation: rotation, designator: values.string(4),
                pattern: values.string(5), uniqueID: values.string(6), sourceUniqueID: values.string(7),
                nameVisible: values[8].map { p.bool($0.range) } ?? true,
                commentVisible: values[9].map { p.bool($0.range) } ?? false,
                kind: PcbComponentKind(kind: values.string(10), version2: values.string(11), version3: values.string(12)),
                sourceDescription: values.string(13),
                locked: values[14].map { p.bool($0.range) } ?? false, primitivesLocked: values[15].map { p.bool($0.range) } ?? false,
                nameAutoPosition: values[16].flatMap { p.int($0.range) } ?? 0, commentAutoPosition: values[17].flatMap { p.int($0.range) } ?? 0,
                // Read-only (Height rule); a placed component's blanked HEIGHT reads 0, so an unreadable token is no record problem.
                height: values[18].flatMap { p.coord($0.range) } ?? 0)
        }
    }

    static func components(_ source: Source?, _ d: DocumentID, parameters: Source?) -> (Table<ComponentColumns>, [RecordProblem], [UInt32: [String: String]]) {
        let (table, problems) = components(source, d)
        return (table, problems, componentParameters(parameters, components: table))
    }

    /// `PrimitiveParameters` records of components, by component slot.
    static func componentParameters(_ source: Source?, components: Table<ComponentColumns>) -> [UInt32: [String: String]] {
        var parameters: [UInt32: [String: String]] = [:]
        guard let stream = source?.stream else { return parameters }
        var owner: UInt32?, remaining = 0
        let ids = Dictionary(grouping: components.ids, by: { components[$0]!.uniqueID.uppercased() })
        stream.bytes.withUnsafeBytes { raw in
            for range in stream.records {
                let record = UnsafeRawBufferPointer(rebasing: raw[range].dropFirst(4))
                let p = Values(record, ["PRIMITIVEID", "ID", "VARIANTGUID", "COUNT", "NAME", "VALUE"])
                if let count = p[3].flatMap({ record.int($0.range) }) {
                    remaining = max(0, count); owner = nil
                    let variant = p.string(2)
                    guard variant.isEmpty || ["SYSTEM", "FOOTPRINT"].contains(variant.uppercased()) else { continue }
                    let matches = ids[p.string(0).uppercased()] ?? []
                    if !p.string(0).isEmpty, matches.count == 1 { owner = matches[0].slot }
                    else if p.string(1).hasPrefix("Component#"), let slot = UInt32(p.string(1).dropFirst(10)),
                            let id = ComponentID(components.document, slot), components[id] != nil { owner = slot }
                } else if remaining > 0 {
                    remaining -= 1
                    if let owner, !p.string(4).isEmpty { parameters[owner, default: [:]][p.string(4)] = p.string(5) }
                }
            }
        }
        return parameters
    }

    static func nets(_ source: Source?, _ d: DocumentID) -> (Table<NetColumns>, [RecordProblem]) {
        props(source, NetColumns.self, d) { p, _ in
            let values = Values(p, netKeys)
            return Net(name: values.string(0))
        }
    }

    /// The layer list from Board6: legacy layers 1-82 (`LAYER<n>`) as V7 ids, then
    /// the `LAYERV7_<i>` rows, named by the V9 cache row with the same id when there is one
    /// (22 section 6); stack positions from the `LAYER<n>NEXT` chain starting at Top. Values
    /// that do not fit (a `NEXT`/`PREV` that is no legacy id 0-82 or names an unlisted layer, a
    /// `PREV` that disagrees with the chain, a `NEXT` that closes a cycle, a V7 id that is not a
    /// layer family id, a `LAYERV7_` row without one) are `badValue` problems located at their
    /// `key=value` bytes, which stay in the record; the first of duplicate keys counts. Names
    /// follow `Values`: `UNICODE__<KEY>` counts only when the first `UNICODE` value contains
    /// `EXISTS`, whatever the key order.
    static func layers(_ source: Source?, _ d: DocumentID) -> (Table<LayerColumns>, [RecordProblem], [LayerProperties]) {
        var table = Table<LayerColumns>(document: d)
        var properties: [LayerProperties] = []
        guard let source, let range = source.stream.records.first else { return (table, [], []) }
        /// A value and its `key=value` bytes in the payload.
        struct Link {
            var value: Int
            var at: Range<Int>
            var range: Range<Int>
        }
        struct Row {
            /// The row's first key, where a missing `LAYERID` is reported.
            var at: Range<Int>?
            var id: UInt32?
            var idSeen = false
            var idRange: Range<Int>?
            var name: Pick?
            /// The `UNICODE__` name, set aside until the `UNICODE` marker is known.
            var unicodeName: Pick?
            var next, prev: Link?
            var enabled: Bool?
            var enabledRange: Range<Int>?
        }
        var legacy = [Row](repeating: Row(), count: 83)
        var v7: [Int: Row] = [:]
        var cache: [Int: Row] = [:]
        var problems: [RecordProblem] = []
        var marker: Bool?
        source.stream.bytes.withUnsafeBytes { raw in
            let payload = range.lowerBound + 4
            let p = UnsafeRawBufferPointer(rebasing: raw[payload..<range.upperBound])
            /// A problem on the `key=value` bytes `at`, named by their key unless `key` is given.
            func bad(_ at: Range<Int>, key: String? = nil) {
                let name = key ?? p.string(at.lowerBound..<(p[at].firstIndex(of: UInt8(ascii: "=")) ?? at.upperBound))
                problems.append(
                    RecordProblem(
                        path: source.stream.path, range: payload + at.lowerBound..<payload + at.upperBound,
                        reason: .badValue(name.trimmingCharacters(in: .whitespaces))))
            }
            /// A V7 id: decimal, family 0x0100-0x0104.
            func layerID(_ value: Range<Int>, _ at: Range<Int>) -> UInt32? {
                if let id = p.int(value).flatMap(UInt32.init(exactly:)), (0x0100...0x0104).contains(id >> 16) { return id }
                bad(at)
                return nil
            }
            forEachProperty(p) { rawKey, value in
                guard let start = rawKey.first else { return }
                let first = p[start] & 0xDF
                guard first == UInt8(ascii: "L") || first == UInt8(ascii: "V") || first == UInt8(ascii: "%")
                    || first == UInt8(ascii: "U")
                else { return }
                let (key, encoding) = p.twin(rawKey)
                if encoding == .ansi, marker == nil, p.matches(key, "UNICODE") {
                    marker = p.string(value).uppercased().contains("EXISTS")
                    return
                }
                let at = rawKey.lowerBound..<value.upperBound
                func name(_ row: inout Row) {
                    if encoding == .charlist { row.unicodeName.offer(value, encoding) } else { row.name.offer(value, encoding) }
                }
                /// A legacy `NEXT`/`PREV`: a legacy id 0-82.
                func link(_ link: inout Link?) {
                    guard link == nil else { return }
                    if let n = p.int(value), (0...82).contains(n) { link = Link(value: n, at: at, range: value) } else { bad(at) }
                }
                func id(_ row: inout Row) {
                    guard !row.idSeen else { return }
                    row.idSeen = true
                    row.id = layerID(value, at)
                    row.idRange = value
                }
                func flag(_ row: inout Row) { if row.enabled == nil { row.enabled = p.bool(value); row.enabledRange = value } }
                // By prefix first: Board6 has thousands of other keys (V8/V9 stack rows, ...).
                if p.hasPrefix(key, "LAYERV7_") {
                    if let i = p.index(key, "LAYERV7_", "NAME") {
                        name(&v7[i, default: Row(at: at)])
                    } else if encoding != .ansi {
                        return
                    } else if let i = p.index(key, "LAYERV7_", "LAYERID") {
                        id(&v7[i, default: Row(at: at)])
                    } else if let i = p.index(key, "LAYERV7_", "NEXT") ?? p.index(key, "LAYERV7_", "PREV") {
                        // Links no layer (always 0x01030000), but must still be a uint32.
                        if p.int(value).flatMap(UInt32.init(exactly:)) == nil { bad(at) }
                        if v7[i] == nil { v7[i] = Row(at: at) }
                    } else if let i = p.index(key, "LAYERV7_", "MECHENABLED") {
                        flag(&v7[i, default: Row(at: at)])
                    }
                } else if p.hasPrefix(key, "LAYER") {
                    if let n = p.index(key, "LAYER", "NAME"), n < 83 {
                        name(&legacy[n])
                    } else if encoding != .ansi {
                        return
                    } else if let n = p.index(key, "LAYER", "NEXT"), n < 83 {
                        link(&legacy[n].next)
                    } else if let n = p.index(key, "LAYER", "PREV"), n < 83 {
                        link(&legacy[n].prev)
                    } else if let n = p.index(key, "LAYER", "MECHENABLED"), n < 83 {
                        flag(&legacy[n])
                    }
                } else if p.hasPrefix(key, "V9_CACHE_LAYER") {
                    if let i = p.index(key, "V9_CACHE_LAYER", "_NAME") {
                        name(&cache[i, default: Row()])
                    } else if encoding == .ansi, let i = p.index(key, "V9_CACHE_LAYER", "_LAYERID") {
                        id(&cache[i, default: Row()])
                    }
                }
            }

            if marker == true {
                func merge(_ row: inout Row) { if let u = row.unicodeName { row.name.offer(u.range, u.encoding) } }
                for n in legacy.indices { merge(&legacy[n]) }
                for i in v7.keys { merge(&v7[i]!) }
                for i in cache.keys { merge(&cache[i]!) }
            }

            // Links must name listed layers; the NEXT chain from Top must not cycle and every
            // PREV on it must name the layer before (0 for Top).
            for n in 1...82 {
                for link in [legacy[n].next, legacy[n].prev] {
                    if let link, link.value != 0, legacy[link.value].name == nil { bad(link.at) }
                }
            }
            var position: [Int: Int] = [:]
            var (n, previous) = (1, 0)
            while (1...82).contains(n), legacy[n].name != nil {
                if let prev = legacy[n].prev, prev.value != previous { bad(prev.at) }
                position[n] = position.count
                guard let next = legacy[n].next, next.value != 0, legacy[next.value].name != nil else { break }
                if position[next.value] != nil {
                    bad(next.at)
                    break
                }
                (n, previous) = (next.value, n)
            }

            var cacheNames: [UInt32: (name: Pick, id: Range<Int>)] = [:]
            for i in cache.keys.sorted() {
                if let id = cache[i]?.id, let name = cache[i]?.name, let range = cache[i]?.idRange, cacheNames[id] == nil { cacheNames[id] = (name, range) }
            }
            let record = SourceRecord(stream: source.index, range: range)
            let planeProperties = previewProperties(Data(p), offset: 0)
            var planePullbacks: [PcbLayer: Int64] = [:], planeNets: [PcbLayer: String] = [:]
            for i in 1...16 {
                let layer = planeProperties["PLANE\(i)PULLBACK.LAYER"].flatMap { PcbLayer(setToken: $0) } ?? PcbLayer(0x01010000 + UInt32(i))
                if let value = previewCoordinate(planeProperties["PLANE\(i)PULLBACK"]) { planePullbacks[layer] = value }
                if let net = planeProperties["PLANE\(i)NETNAME"] { planeNets[PcbLayer(0x01010000 + UInt32(i))] = net.trimmingCharacters(in: .whitespaces) }
            }
            // The legacy key exists for some planes only; the V9 stack row agrees wherever both exist and is the
            // only one for a plane Swiftium's stack editor added (Altium 26.1.1 plots its 20 mil V9 pullback).
            for (key, value) in planeProperties where key.hasPrefix("V9_STACK_LAYER") && key.hasSuffix("_LAYERID") {
                if let id = UInt32(value), id >> 16 == 0x0101, planePullbacks[PcbLayer(id)] == nil,
                   let pullback = previewCoordinate(planeProperties[String(key.dropLast("LAYERID".count)) + "PULLBACKDISTANCE"]) { planePullbacks[PcbLayer(id)] = pullback }
            }
            for n in 1...82 {
                guard let name = legacy[n].name else { continue }
                let layer = PcbLayer(legacy: UInt8(n))
                table.append(
                    BoardLayer(
                        layer: layer, name: (cacheNames[layer.rawValue]?.name ?? name).string(p), stackPosition: position[n],
                        mechanicalEnabled: legacy[n].enabled ?? false,
                        planePullback: planePullbacks[layer], planeNetName: planeNets[layer]),
                    source: record)
                let chain = position.keys.sorted { position[$0]! < position[$1]! }
                let at = chain.firstIndex(of: n)
                let next = at.flatMap { $0 + 1 < chain.count ? chain[$0 + 1] : 0 }
                let prev = at.map { $0 > 0 ? chain[$0 - 1] : 0 }
                properties.append(LayerProperties(
                    name: cacheNames[layer.rawValue]?.name ?? name, enabled: legacy[n].enabledRange, cacheID: cacheNames[layer.rawValue]?.id,
                    legacy: n, next: legacy[n].next.flatMap { $0.value == next ? $0.range : nil },
                    prev: legacy[n].prev.flatMap { $0.value == prev ? $0.range : nil }))
            }
            for i in v7.keys.sorted() {
                guard let row = v7[i] else { continue }
                guard let id = row.id else {
                    // A malformed id was reported where it stands; a missing one at the row's first key.
                    if !row.idSeen, let at = row.at { bad(at, key: "LAYERV7_\(i)LAYERID") }
                    continue
                }
                table.append(
                    BoardLayer(
                        layer: PcbLayer(id), name: (cacheNames[id]?.name ?? row.name)?.string(p) ?? "",
                        mechanicalEnabled: row.enabled ?? false, planePullback: planePullbacks[PcbLayer(id)], planeNetName: planeNets[PcbLayer(id)]),
                    source: record)
                properties.append(LayerProperties(name: cacheNames[id]?.name ?? row.name, enabled: row.enabledRange, id: row.idRange, cacheID: cacheNames[id]?.id))
            }
        }
        return (table, problems, properties)
    }
}

/// The best value seen for one key: the highest `ValueEncoding`, the first of equals.
struct Pick: Sendable {
    var range: Range<Int>
    var encoding: ValueEncoding

    func string(_ p: UnsafeRawBufferPointer) -> String { p.string(range, encoding) }
}

struct LayerProperties: Sendable {
    var name: Pick?
    var enabled: Range<Int>?
    var id: Range<Int>?
    var cacheID: Range<Int>?
    var legacy: Int?
    var next: Range<Int>?
    var prev: Range<Int>?
}

extension Optional where Wrapped == Pick {
    mutating func offer(_ range: Range<Int>, _ encoding: ValueEncoding) {
        if self == nil || self!.encoding < encoding { self = Pick(range: range, encoding: encoding) }
    }
}

/// The chosen keys of one text property record: `%UTF8%<KEY>`, then
/// `UNICODE__<KEY>` only when the record's `UNICODE` value contains `EXISTS`, then `<KEY>`;
/// the first of duplicates wins. Key order does not matter: `UNICODE__` values are set
/// aside and count once the whole record is read.
struct Values {
    let p: UnsafeRawBufferPointer
    let names: [StaticString]
    private var picks: [Pick?]

    init(_ p: UnsafeRawBufferPointer, _ names: [StaticString]) {
        self.p = p
        self.names = names
        var picks = [Pick?](repeating: nil, count: names.count)
        var unicode: [Pick?] = []
        var marker: Bool?
        forEachProperty(p) { rawKey, value in
            let (key, encoding) = p.twin(rawKey)
            if encoding == .ansi, marker == nil, p.matches(key, "UNICODE") {
                marker = p.string(value).uppercased().contains("EXISTS")
            }
            guard let i = names.firstIndex(where: { p.matches(key, $0) }) else { return }
            if encoding == .charlist {
                if unicode.isEmpty { unicode = [Pick?](repeating: nil, count: names.count) }
                unicode[i].offer(value, encoding)
            } else {
                picks[i].offer(value, encoding)
            }
        }
        if marker == true {
            for (i, pick) in unicode.enumerated() { if let pick { picks[i].offer(pick.range, pick.encoding) } }
        }
        self.picks = picks
    }

    subscript(i: Int) -> Pick? { picks[i] }

    func string(_ i: Int) -> String { picks[i]?.string(p) ?? "" }
}
