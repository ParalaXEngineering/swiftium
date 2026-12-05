import Foundation
import SwiftiumModel

/// A component's translation by (deltaX, deltaY), then (`flip`) its side flip, then its rotation by `degrees` counter-clockwise
/// about the moved origin, its children following as Altium's own move, flip and rotate place them (they are stored placed
/// in Components6). Unknown children, locks, poured children and a CustomShapes stream cause a refusal; a Connections6 line
/// end on a moved pad and a SharedUnion shape of the component follow it (a flip moves the shape's layer too), a flip moves its
/// pads' CustomMaskShapes layers to the other side; the other dependency streams are kept byte for byte (pcb-editing `#component-rotation`, `#component-flip`, `#movement-dependencies`).
public struct MoveComponent: Command {
    public let component: ComponentID
    public let deltaX, deltaY: Int64
    /// Counter-clockwise; 0 moves only.
    public let degrees: Double
    /// To the other side (Top Layer / Bottom Layer): mirrored about the moved origin's vertical axis before the rotation.
    public let flip: Bool
    public init(component: ComponentID, deltaX: Int64, deltaY: Int64, degrees: Double = 0, flip: Bool = false) {
        self.component = component; self.deltaX = deltaX; self.deltaY = deltaY; self.degrees = degrees; self.flip = flip
    }
    private var isIdentity: Bool { deltaX == 0 && deltaY == 0 && degrees == 0 && !flip }
    /// Header flags with the per-side bits of the other side: tent top 0x20 <-> bottom 0x40, fabrication test point
    /// top 0x80 <-> bottom 0x100.
    static func sidesSwapped(_ f: UInt16) -> UInt16 { f & ~0x1E0 | (f & 0x20) << 1 | (f & 0x40) >> 1 | (f & 0x80) << 1 | (f & 0x100) >> 1 }
    /// The move, then the writer check: one preserving-writer run on the result, which also refuses an input it cannot preserve.
    public func apply(to document: PcbDocument) throws(CommandError) -> PcbDocument {
        let result = try moved(document)
        if isIdentity { return result }
        do { _ = try result.preservingData() } catch { throw .refused(reason: "cannot preserve this move: \(error)") }
        return result
    }

    /// The move without the writer run, for a caller that runs the writer on the result itself (`PcbPrimitiveEdit`) or only
    /// draws it (the Properties preview). Every other refusal stands.
    public func moved(_ document: PcbDocument) throws(CommandError) -> PcbDocument {
        guard let row = document.board.components[component] else { throw .invalidArgument("component not found") }
        if isIdentity { return document }
        var pairs: [PcbLayer: PcbLayer] = [:]
        if flip {
            guard let found = document.mechanicalPairs() else { throw .refused(reason: "Board6 mechanical layer pairs are invalid, incomplete or conflicting") }
            pairs = found
        }
        let t = try ComponentPlacement(row, dx: deltaX, dy: deltaY, degrees: degrees, flip: flip, pairs: flip ? pairs : [:])
        let childStreams: Set<String> = ["tracks6/data", "arcs6/data", "pads6/data", "vias6/data", "fills6/data", "texts6/data", "regions6/data", "shapebasedregions6/data", "componentbodies6/data", "shapebasedcomponentbodies6/data", "components6/data"]
        if let problem = document.problems.first(where: {
            guard childStreams.contains($0.path.lowercased()) else { return false }
            switch $0.reason { case .unknownLayer, .approximation: return false; default: return true }
        }) {
            throw .refused(reason: "movement requires complete child decoding: \(problem)")
        }
        guard !document.isLocked(component) else { throw .refused(reason: "component is locked or belongs to a union") }
        var result = document
        // SmartUnions, EmbeddedBoards6, FromTos6, ExtendedPrimitiveInformation and CustomMaskShapes (but a flip's layers) are kept
        // byte for byte (none stores a component position; pcb-editing `#movement-dependencies`); a Connections6 line end on a pad of the component follows the pad and a SharedUnion
        // shape of its pads follows them, the rest of each stream stays; CustomShapes' layout is unknown, so it still refuses.
        if document.source.stream("CustomShapes/Data").map({ !$0.bytes.isEmpty }) == true {
            throw .refused(reason: "board stores custom pad shapes (CustomShapes), which a move cannot keep in place")
        }
        try Self.connectionEndsMoved(component, t, in: &result)
        try Self.sharedUnionMoved(component, t, in: &result)
        if flip {
            // DF-1493: a CustomMaskShapes record names a pad and paste or solder layers of its side: a flip moves them to the other
            // side (`customMaskSidesSwapped`). ExtendedPrimitiveInformation stores no layer: it stays byte for byte.
            let b = document.board
            let slots = Set(b.customMaskShapes.keys.filter { PadID(b.document, $0).flatMap { b.pads[$0] }?.header.component == component })
            if !slots.isEmpty {
                guard b.maskIssues.isEmpty, let stream = document.source.stream("CustomMaskShapes/Data"), stream.problems.isEmpty, stream.head.isEmpty,
                      let bytes = Self.customMaskSidesSwapped(result.dependentStreams[stream.path] ?? stream.bytes.withUnsafeBytes { Data($0) }, stream, slots: slots) else {
                    throw .refused(reason: "a component pad's custom solder or paste mask (CustomMaskShapes) cannot be read to follow the flip to the other side")
                }
                result.dependentStreams[stream.path] = bytes
                for s in slots { result.board.customMaskShapes[s] = b.customMaskShapes[s]!.map { var e = $0; e.layer = PcbLayer($0.layer.rawValue ^ 1); return e } }
            }
            // Per-side pad flags the board model does not hold: Pads6 main block @118/@119, assembly test point top/bottom.
            for id in document.board.pads.ids where document.board.pads[id]!.header.component == component {
                guard let src = document.board.pads.source(of: id) else { continue }
                let testPoint = document.source.streams[Int(src.stream)].bytes.withUnsafeBytes { raw -> Bool in
                    let r = UnsafeRawBufferPointer(rebasing: raw[src.range])
                    var at = 1
                    for _ in 0..<4 { guard at + 4 <= r.count else { return true }; at += 4 + Int(r.le(at, UInt32.self)) }
                    guard at + 4 <= r.count else { return true }
                    let length = Int(r.le(at, UInt32.self))
                    return length >= 120 && at + 4 + 120 <= r.count && (r[at + 4 + 118] != 0 || r[at + 4 + 119] != 0)
                }
                guard !testPoint else { throw .refused(reason: "component pad is an assembly test point (per-side flag)") }
            }
        }
        try Self.place(component, t, in: &result.board)
        // Bodies have an opaque shape-based twin and model placements stored as properties. MODEL.2D.ROTATION stays; a model's
        // MODEL.3D.ROTZ follows the component's rotation, subtracted on the bottom side (the side after a flip: a flip alone keeps it); an extruded body's (model type 0) stays, its
        // outline carries it. A flip moves both records' layer (byte and same-length V7_LAYER) and toggles BODYPROJECTION.
        let bottom = result.board.components[component]?.layer == .bottom
        for stream in document.source.streams where ["componentbodies6/data", "shapebasedcomponentbodies6/data"].contains(stream.path.lowercased()) {
            guard stream.problems.isEmpty else { throw .refused(reason: "body stream could not be completely decoded") }
            var bytes = result.dependentStreams[stream.path] ?? stream.bytes.withUnsafeBytes { Data($0) }
            // DF-1495: a moved value may grow its record, so the ranges are those of these bytes (an earlier move's resize
            // included), rewritten from the last one so a resized record moves only those after it.
            guard let ranges = stream.records(in: bytes) else { throw .refused(reason: "body stream could not be cut into its records after an earlier move") }
            for range in ranges.reversed() {
                // Every record is checked; only the component's own are copied (DF-1484).
                guard range.count >= 27, bytes[range.lowerBound] == 12 else { throw .refused(reason: "unsupported body record") }
                guard bytes.withUnsafeBytes({ $0.le(range.lowerBound + 12, UInt16.self) }) == component.slot else { continue }
                bytes.replaceSubrange(range, with: try t.placedBody(Data(bytes[range]), shape: stream.path.lowercased() == "shapebasedcomponentbodies6/data", bottom: bottom))
            }
            result.dependentStreams[stream.path] = bytes
        }
        if flip { try Self.sideClassesFlipped(&result, from: document.board) }
        result.outlineSavePlan = result.board
        return result
    }
}

extension ComponentPlacement {
    /// A ComponentBodies6 (`shape` false) or ShapeBasedComponentBodies6 record (type byte, length) moved by this transform, the
    /// component's side after it `bottom`: the body rewrite of a component move, flip and a footprint's placement (eco-place E3 P4).
    /// `plainOutline`: a plain record's outline points too (a placement; a move's are written from the row's contours).
    func placedBody(_ record: Data, shape: Bool, bottom: Bool, plainOutline: Bool = false) throws(CommandError) -> Data {
        let t = self
                var e = RecordEncoder(bytes: record)
                guard e.bytes.count >= 27, e.bytes[0] == 12 else { throw .refused(reason: "unsupported body record") }
                let propsLength = e.bytes.withUnsafeBytes { Int($0.le(23, UInt32.self)) }
                guard propsLength <= e.bytes.count - 31 else { throw .refused(reason: "invalid body property length") }
                let flags = e.bytes.withUnsafeBytes { $0.le(6,UInt16.self) }
                let polygon = e.bytes.withUnsafeBytes { $0.le(10,UInt16.self) }
                guard flags & 4 != 0, polygon == .max else { throw .refused(reason: "body dependency is locked or belongs to a polygon") }
                var x: Int64?, y: Int64?, rotation: Double?, modelType: Int?, unsafe = false, projection: Range<Int>?, v7: Range<Int>?
                e.bytes.withUnsafeBytes { raw in
                    let props = UnsafeRawBufferPointer(rebasing: raw[27..<27 + propsLength])
                    forEachProperty(props) { key, value in
                        if props.matches(key, "MODEL.2D.X") { if x != nil { unsafe = true }; x = props.coord(value); if x == nil { unsafe = true } }
                        if props.matches(key, "MODEL.2D.Y") { if y != nil { unsafe = true }; y = props.coord(value); if y == nil { unsafe = true } }
                        if props.matches(key, "MODEL.3D.ROTZ") { if rotation != nil { unsafe = true }; rotation = props.double(value); if rotation == nil { unsafe = true } }
                        if props.matches(key, "MODEL.MODELTYPE") { modelType = props.int(value); if modelType == nil { unsafe = true } }
                        if props.matches(key, "BODYPROJECTION") { if projection != nil { unsafe = true }; projection = value }
                        if props.matches(key, "V7_LAYER") { if v7 != nil { unsafe = true }; v7 = value }
                        if props.matches(key, "MODEL.SNAPCOUNT"), props.int(value) != 0 { unsafe = true }
                        if props.matches(key, "TEXTURE"), !props.string(value).isEmpty { unsafe = true }
                    }
                }
                if (x == nil) != (y == nil) || (modelType != nil && x == nil) { unsafe = true }
                guard !unsafe else { throw .refused(reason: "body has unsupported snap points or texture placement") }
                let turnsModel = t.degrees != 0 && (1...3).contains(modelType ?? 0)
                guard !turnsModel || rotation != nil else { throw .refused(reason: "body model has no MODEL.3D.ROTZ to rotate") }
                do {
                    e.payload = 27
                    e.propertyLength = propsLength
                    // The flip's same-length edits first: the ranges read above stay valid until a placement resizes a value below.
                    if t.flip {
                        if let projection {
                            let token = String(decoding: e.bytes[27 + projection.lowerBound..<27 + projection.upperBound], as: UTF8.self)
                            guard ["0", "1"].contains(token) else { throw PcbWriteError.unsupported("body projection \(token)") }
                            e.bytes.replaceSubrange(27 + projection.lowerBound..<27 + projection.upperBound, with: Data((token == "0" ? "1" : "0").utf8))
                        }
                        let stored = v7.flatMap { PcbLayer(token: String(decoding: e.bytes[27 + $0.lowerBound..<27 + $0.upperBound], as: UTF8.self)) }
                        let next = try t.layer(stored ?? PcbLayer(legacy: e.bytes[5]))
                        guard let byte = next.legacyByte else { throw PcbWriteError.unsupported("body layer byte") }
                        e.bytes[5] = byte
                        if let v7 {
                            let token = String(decoding: e.bytes[27 + v7.lowerBound..<27 + v7.upperBound], as: UTF8.self)
                            guard let text = next.token(preferred: token), text.utf8.count == v7.count else { throw PcbWriteError.unsupported("body layer token length") }
                            e.bytes.replaceSubrange(27 + v7.lowerBound..<27 + v7.upperBound, with: Data(text.utf8))
                        }
                    }
                    // A move keeps the stored token's form and pads a shorter value; a longer one resizes the record (DF-1495,
                    // its property block and record lengths following). A placement's record is new, its values written at any length.
                    func resized(_ key: StaticString, _ text: String) throws {
                        guard let pick = e.bytes.withUnsafeBytes({ Values(e.propertyBytes($0), [key])[0] }) else { throw PcbWriteError.unsupported("missing \(key)") }
                        try e.resizeValue(pick.range, to: text)
                    }
                    if let x, let y {
                        let (nx, ny) = try t.point(x, y)
                        if plainOutline { try resized("MODEL.2D.X", coordinateText(nx)); try resized("MODEL.2D.Y", coordinateText(ny)) } else {
                            try e.coordinateProperty("MODEL.2D.X", value: nx, original: x, resizable: true)
                            try e.coordinateProperty("MODEL.2D.Y", value: ny, original: y, resizable: true)
                        }
                    }
                    if turnsModel, let rotation {
                        let next = ComponentPlacement.normalised(rotation + (bottom ? -t.degrees : t.degrees))
                        if plainOutline { try resized("MODEL.3D.ROTZ", String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), next)) } else {
                            try e.numericProperty("MODEL.3D.ROTZ", value: next, original: rotation, resizable: true)
                        }
                    }
                    let length = e.propertyLength ?? propsLength
                    e.payload = 5
                    e.propertyLength = nil
                    if plainOutline, !shape {
                        // The outline: a point count and (x, y) doubles, nothing after them (holes or a tail refuse).
                        let at = 22 + length
                        let count = e.bytes.withUnsafeBytes { Int($0.le(5 + at, UInt32.self)) }
                        guard e.bytes.count == 5 + at + 4 + 16 * count else { throw PcbWriteError.unsupported("body outline with holes or a tail") }
                        for i in 0..<count {
                            let p = at + 4 + 16 * i
                            let (x, y) = e.bytes.withUnsafeBytes { ($0.f64(5 + p), $0.f64(5 + p + 8)) }
                            guard let fx = FractionalCoord(exactly: x), let fy = FractionalCoord(exactly: y) else { throw PcbWriteError.unsupported("body outline point") }
                            let q = try t.point(ContourPoint(x: fx, y: fy))
                            try e.double(q.x.doubleValue, at: p); try e.double(q.y.doubleValue, at: p + 8)
                        }
                    }
                    if shape {
                        let at = 22 + length
                        let count = e.bytes.withUnsafeBytes { Int($0.le(5 + at, UInt32.self)) }
                        guard count < (e.bytes.count - 5 - at - 4) / 37 else { throw PcbWriteError.unsupported("invalid shape body outline") }
                        for i in 0...count {
                            let vertex = at + 4 + 37 * i
                            let arc = e.bytes[5 + vertex] != 0
                            func coordinate(_ offset: Int) -> Int64 { e.bytes.withUnsafeBytes { Int64($0.le(5 + vertex + offset, Int32.self)) } }
                            for (ox, oy) in [(1, 5)] + (arc ? [(9, 13)] : []) {
                                let (px, py) = try t.point(coordinate(ox), coordinate(oy))
                                try e.coord(px, at: vertex + ox); try e.coord(py, at: vertex + oy)
                            }
                            if arc, t.degrees != 0 || t.flip {
                                let (s, end) = e.bytes.withUnsafeBytes { ($0.f64(5 + vertex + 21), $0.f64(5 + vertex + 29)) }
                                let (ns, ne) = t.arc(s, end)
                                try e.double(ns, at: vertex + 21); try e.double(ne, at: vertex + 29)
                            }
                        }
                    }
                } catch { throw .refused(reason: "cannot safely translate body dependency: \(error)") }
                return e.bytes
    }
}

extension MoveComponent {
    /// The board rows the move changes (the component, its children, region and body outlines), without the document's checks and
    /// its body and class streams: what the canvas draws while a component turns during its move (`BoardDelta.componentsTurned`,
    /// DF-1230). ponytail: no Board6 mechanical pairs here, so a flip would leave mechanical layers where they are (the canvas never flips).
    public func placed(_ board: Board) throws(CommandError) -> Board {
        guard let row = board.components[component] else { throw .invalidArgument("component not found") }
        if isIdentity { return board }
        var board = board
        try Self.place(component, try ComponentPlacement(row, dx: deltaX, dy: deltaY, degrees: degrees, flip: flip), in: &board)
        return board
    }

    /// The component row and its children of `board` placed by `t`, every refusal of a child standing (`moved`, `placed`).
    static func place(_ component: ComponentID, _ t: ComponentPlacement, in board: inout Board) throws(CommandError) {
        guard var row = board.components[component] else { throw .invalidArgument("component not found") }
        /// DF-1484: the component's live rows of `table` from its header's owner column (no row built per slot of the board).
        /// ponytail: still one column scan per kind per move (about 13 ms Debug on OpenRex); a per-component child index if it matters.
        func owned<S: PrimitiveStorage>(_ table: Table<S>) -> [ID<S.Row>] {
            let owner = table.header.component
            return (0..<table.slotCount).compactMap { s in table.isLive(s) && owner[s] == component.slot ? ID<S.Row>(table.document, UInt32(s)) : nil }
        }
        func children<S: PrimitiveStorage>(_ table: inout Table<S>, edit: (inout S.Row) throws(CommandError) -> Void) throws(CommandError) {
            for id in owned(table) {
                var child = table[id]!
                guard child.header.flags & 4 != 0, child.header.polygon == nil else {
                    throw .refused(reason: "component child is locked or belongs to a polygon")
                }
                try edit(&child)
                child.header.layer = try t.layer(child.header.layer)
                do { try table.update(id, to: child) } catch { throw .refused(reason: "child update failed") }
            }
        }
        if t.flip {
            guard [PcbLayer.top, .bottom].contains(row.layer) else { throw .refused(reason: "component is on neither the top nor the bottom side") }
            row.layer = row.layer == .top ? .bottom : .top
        }
        (row.x, row.y) = try t.point(row.x, row.y); row.rotation = t.angle(row.rotation)
        do { try board.components.update(component, to: row) } catch { throw .refused(reason: "component update failed") }
        // The per-row transform is `ComponentPlacement.place` (eco-place E3: shared with a footprint's placement).
        try children(&board.tracks) { r throws(CommandError) in try t.place(&r) }
        try children(&board.arcs) { r throws(CommandError) in try t.place(&r) }
        let stacks = board.padStacks
        try children(&board.pads) { r throws(CommandError) in try t.place(&r, stacks: stacks) }
        try children(&board.vias) { r throws(CommandError) in try t.place(&r) }
        try children(&board.fills) { r throws(CommandError) in try t.place(&r) }
        try children(&board.texts) { r throws(CommandError) in try t.place(&r) }
        func moveContour(_ index: UInt32) throws(CommandError) -> UInt32 {
            var moved: [ContourPoint] = []
            for point in board.contours[index] { moved.append(try t.point(point)) }
            return board.contours.append(moved)
        }
        func check(_ header: PrimitiveHeader) throws(CommandError) {
            guard header.flags & 4 != 0, header.polygon == nil else { throw .refused(reason: "region is locked or poured") }
        }
        /// An outline record's layer and its saved layer byte (Mechanical 17+ save 72).
        func flipLayer(_ header: inout PrimitiveHeader, _ byte: inout UInt8?) throws(CommandError) {
            let layer = try t.layer(header.layer)
            guard layer != header.layer else { return }
            header.layer = layer; byte = layer.legacyByte
        }
        for id in owned(board.regions) {
            var r = board.regions[id]!
            try check(r.header)
            try flipLayer(&r.header, &r.layerByte)
            let start = UInt32(board.contours.count)
            for index in r.contours { _ = try moveContour(index) }
            r.contours = start..<UInt32(board.contours.count)
            do { try board.regions.update(id, to: r) } catch { throw .refused(reason: "region update failed") }
        }
        for id in owned(board.shapeBasedRegions) {
            var r = board.shapeBasedRegions[id]!
            try check(r.header)
            try flipLayer(&r.header, &r.layerByte)
            var points = Array(board.shapeOutlines[r.outline])
            for i in points.indices {
                (points[i].x, points[i].y) = try t.point(points[i].x, points[i].y)
                if points[i].isArc {
                    (points[i].centerX, points[i].centerY) = try t.point(points[i].centerX, points[i].centerY)
                    (points[i].startAngle, points[i].endAngle) = t.arc(points[i].startAngle, points[i].endAngle)
                }
            }
            r.outline = board.shapeOutlines.append(points)
            let start = UInt32(board.contours.count)
            for index in r.holes { _ = try moveContour(index) }
            r.holes = start..<UInt32(board.contours.count)
            do { try board.shapeBasedRegions.update(id, to: r) } catch { throw .refused(reason: "shape region update failed") }
        }
        for id in owned(board.bodies) {
            var body = board.bodies[id]!
            try check(body.header)
            try flipLayer(&body.header, &body.layerByte)
            let start = UInt32(board.contours.count)
            for index in body.contours { _ = try moveContour(index) }
            body.contours = start..<UInt32(board.contours.count)
            do { try board.bodies.update(id, to: body) } catch { throw .refused(reason: "body update failed") }
        }
    }

    /// Connections6: each ratsnest line stores its two end points (payload @13-28) and their layers (legacy
    /// @29/@30, V7 @35/@39), not the pads. An end within 1 mil (10,000 ticks) of a pre-move pad centre of the component follows
    /// the pad (`t`, keeping its own offset from the centre); on a flip its two layer fields follow a single-layer pad to the
    /// other side (a Multi-Layer pad's end keeps them). Every other byte and record stays; an edited stream goes to
    /// `dependentStreams` (a group move edits the previous move's bytes). An undecoded stream or a short record refuses.
    static func connectionEndsMoved(_ component: ComponentID, _ t: ComponentPlacement, in document: inout PcbDocument) throws(CommandError) {
        guard let stream = document.source.stream("Connections6/Data"), !stream.bytes.isEmpty else { return }
        guard stream.problems.isEmpty, stream.head.isEmpty else { throw .refused(reason: "Connections6 could not be completely decoded, so its ratsnest lines cannot follow the move") }
        let pads = document.board.pads, multiLayer = PcbLayer(legacy: 74)
        let centres = pads.ids.compactMap { id in pads[id].flatMap { $0.header.component == component ? ($0.x, $0.y, $0.header.layer != multiLayer) : nil } }
        guard !centres.isEmpty else { return }
        let stored = document.dependentStreams[stream.path] ?? stream.bytes.withUnsafeBytes { Data($0) }
        // Offsets from the record start (its uint32le length word, then the payload).
        var e = RecordEncoder(bytes: stored, payload: 0)
        for r in stream.records {
            guard r.count >= 4 + 29 else { throw .refused(reason: "a Connections6 record is too short to read its ratsnest line ends") }
            for (end, at) in [(0, r.lowerBound + 17), (1, r.lowerBound + 25)] {
                let (x, y) = e.bytes.withUnsafeBytes { (Int64($0.le(at, Int32.self)), Int64($0.le(at + 4, Int32.self))) }
                guard let pad = centres.first(where: { abs(x - $0.0) <= 10_000 && abs(y - $0.1) <= 10_000 }) else { continue }
                let (nx, ny) = try t.point(x, y)
                do { try e.coord(nx, at: at); try e.coord(ny, at: at + 4) } catch { throw .refused(reason: "move exceeds coordinate range") }
                guard t.flip, pad.2 else { continue }
                guard r.count >= 4 + 43 else { throw .refused(reason: "a Connections6 record is too short to hold its ratsnest line end layers") }
                let legacy = r.lowerBound + 4 + 29 + end, v7 = r.lowerBound + 4 + 35 + 4 * end
                guard let byte = try t.layer(PcbLayer(legacy: e.bytes[legacy])).legacyByte else { throw .refused(reason: "a ratsnest line end layer has no layer byte") }
                e.integer(byte, at: legacy)
                e.integer(try t.layer(PcbLayer(e.bytes.withUnsafeBytes { $0.le(v7, UInt32.self) })).rawValue, at: v7)
            }
        }
        if e.bytes != stored { document.dependentStreams[stream.path] = e.bytes }
    }

    /// SharedUnion: records name primitives by kind and record ordinal (`OBJECTID` + `PRIMITIVEINDEX`,
    /// `REF<i>OBJID` + `REF<i>INDEX`; the corpus: pads and their paste Regions6/Tracks6 children); a record with
    /// `HIDDENPRIMITIVESCOUNT` n is followed by n shape records (a region with absolute `VX<i>`/`VY<i>`/`CX<i>`/`CY<i>` text
    /// coordinates and `SA<i>`/`EA<i>` angles). A record naming children of the component follows it: its shape records' vertices
    /// (an arc vertex's centre too) placed by `t` (mirrored by a flip, vertex order kept as the ShapeBasedRegions6 flip does),
    /// their arc angles mapped by `t.arc` on a rotation or a flip, and on a flip `LAYER` moved to its other side (uppercase
    /// token), each value rewritten at any length (the polygon vertex write, the record's length word following); REF records
    /// and every other record keep their bytes (the children they name are moved as rows). A record naming children of the
    /// component and other primitives, a shape with holes, an unknown key or a layer that cannot flip, a reference Swiftium
    /// cannot read (missing half, unknown kind, bad ordinal) or an undecoded stream refuses. The edited stream goes to `dependentStreams`
    /// (a group move edits the previous move's bytes).
    static func sharedUnionMoved(_ component: ComponentID, _ t: ComponentPlacement, in document: inout PcbDocument) throws(CommandError) {
        guard let stream = document.source.stream("SharedUnion/Data"), !stream.bytes.isEmpty else { return }
        guard stream.problems.isEmpty, stream.head.isEmpty else { throw .refused(reason: "SharedUnion could not be completely decoded, so its members cannot be checked against the move") }
        // The component's children as "<stream path>#<record ordinal>".
        var owned: Set<String> = []
        func add<S: RowStorage>(_ table: Table<S>, _ owner: (S.Row) -> ComponentID?) throws(CommandError) {
            for id in table.ids where table[id].flatMap(owner) == component {
                guard let src = table.source(of: id), !src.isGenerated else { continue }
                let s = document.source.streams[Int(src.stream)]
                guard let i = s.records.firstIndex(where: { $0.lowerBound == src.range.lowerBound }) else { throw .refused(reason: "a primitive of the component cannot be located in its stream, so SharedUnion cannot be checked against the move") }
                owned.insert("\(s.path.lowercased())#\(i)")
            }
        }
        let b = document.board
        try add(b.tracks) { $0.header.component }; try add(b.arcs) { $0.header.component }; try add(b.pads) { $0.header.component }
        try add(b.vias) { $0.header.component }; try add(b.fills) { $0.header.component }; try add(b.texts) { $0.header.component }
        try add(b.regions) { $0.header.component }; try add(b.shapeBasedRegions) { $0.header.component }; try add(b.bodies) { $0.header.component }
        let kinds = ["track": "tracks6/data", "arc": "arcs6/data", "pad": "pads6/data", "via": "vias6/data", "fill": "fills6/data",
                     "text": "texts6/data", "region": "regions6/data", "componentbody": "componentbodies6/data"]
        var bytes = document.dependentStreams[stream.path] ?? stream.bytes.withUnsafeBytes { Data($0) }
        let records = bytes.withUnsafeBytes { CutStream.walk($0, framing: stream.framing, expected: nil).records }
        guard records.count == stream.records.count else { throw .refused(reason: "SharedUnion could not be cut into its records, so its members cannot follow the move") }
        func properties(_ r: Range<Int>) -> [String: Range<Int>]? {
            guard r.count >= 4 else { return nil }
            var keys: [String: Range<Int>] = [:], duplicate = false
            bytes.withUnsafeBytes { raw in
                let p = UnsafeRawBufferPointer(rebasing: raw[r.lowerBound + 4..<r.upperBound])
                forEachProperty(p) { key, value in if keys.updateValue(value, forKey: p.string(key).uppercased()) != nil { duplicate = true } }
            }
            return duplicate ? nil : keys
        }
        func text(_ r: Range<Int>, _ value: Range<Int>) -> String { bytes.withUnsafeBytes { UnsafeRawBufferPointer(rebasing: $0[r.lowerBound + 4..<r.upperBound]).string(value) } }
        // The shape records of the records that name children of the component, and how many shapes the current owner still has.
        var shapes: [Range<Int>] = [], pending = 0, owner = false
        for r in records {
            guard let keys = properties(r) else { throw .refused(reason: "a SharedUnion record could not be read") }
            if pending > 0 {
                pending -= 1
                if owner { shapes.append(r) }
                continue
            }
            // "<stream path>#<ordinal>" of each primitive the record names: its own ("") and each "REF<i>".
            var named: Set<String> = []
            for key in keys.keys {
                let stem: String
                if key == "OBJECTID" || key == "PRIMITIVEINDEX" { stem = "" } else {
                    let digits = key.dropFirst(3).dropLast(5)
                    guard key.hasPrefix("REF"), key.hasSuffix("OBJID") || key.hasSuffix("INDEX"), !digits.isEmpty, digits.allSatisfy(\.isNumber) else { continue }
                    stem = String(key.dropLast(5))
                }
                let kind = keys[stem.isEmpty ? "OBJECTID" : stem + "OBJID"].map { text(r, $0) }, index = keys[stem.isEmpty ? "PRIMITIVEINDEX" : stem + "INDEX"].map { text(r, $0) }
                guard let kind, let path = kinds[kind.lowercased()], let ordinal = index.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) else {
                    throw .refused(reason: "a SharedUnion record names a primitive Swiftium cannot identify")
                }
                named.insert("\(path)#\(ordinal)")
            }
            guard !named.isEmpty else { throw .refused(reason: "a SharedUnion record names no primitive (a shape record without its owner)") }
            owner = !named.isDisjoint(with: owned)
            guard let hidden = keys["HIDDENPRIMITIVESCOUNT"].map({ Int(text(r, $0).trimmingCharacters(in: .whitespaces)) }) ?? 0, hidden >= 0 else {
                throw .refused(reason: "a SharedUnion record has an unreadable shape count")
            }
            pending = hidden
            guard owner else { continue }
            // ponytail: a record shared with another component or a free primitive refuses (none in the corpus); moving its shapes
            // would need Altium's rule for a union split by a move.
            guard named.isSubset(of: owned) else { throw .refused(reason: "a SharedUnion record names primitives of the component and others") }
        }
        guard pending == 0 else { throw .refused(reason: "a SharedUnion record lacks its shape records") }
        // Vertex keys; every other key of a shape record must be one of these, which a move keeps.
        let vertexKeys: Set<String> = ["KIND", "VX", "VY", "CX", "CY", "SA", "EA", "R"]
        let keptKeys: Set<String> = ["PRIMITIVEOBJECTID", "SELECTION", "LAYER", "LOCKED", "POLYGONOUTLINE", "USERROUTED", "KEEPOUT", "UNIONINDEX", "SOLDERMASKEXPANSIONMODE",
                                     "PASTEMASKEXPANSIONMODE", "NAME", "KIND", "SUBPOLYINDEX", "ARCRESOLUTION", "ISSHAPEBASED", "MAINCONTOURVERTEXCOUNT", "HOLECOUNT"]
        for r in shapes.reversed() {
            guard let keys = properties(r) else { throw .refused(reason: "a SharedUnion record could not be read") }
            var vertices: [Int: [String: Range<Int>]] = [:]
            for (key, value) in keys {
                let stem = String(key.prefix { $0.isLetter }), digits = key.dropFirst(stem.count)
                if vertexKeys.contains(stem), !digits.isEmpty, digits.allSatisfy(\.isNumber), let i = Int(digits) { vertices[i, default: [:]][stem] = value; continue }
                guard keptKeys.contains(key) else { throw .refused(reason: "a SharedUnion shape stores \(key), which a move cannot place") }
            }
            guard keys["HOLECOUNT"].map({ text(r, $0).trimmingCharacters(in: .whitespaces) }) ?? "0" == "0" else { throw .refused(reason: "a SharedUnion shape has holes, which a move cannot place") }
            // (value range, new text), written from the record's end so a resized value leaves the earlier ranges valid.
            var edits: [(Range<Int>, String)] = []
            // A flip moves the shape to its layer's other side (TOPPASTE <-> BOTTOMPASTE), the uppercase token as stored.
            if t.flip {
                guard let range = keys["LAYER"] else { throw .refused(reason: "a SharedUnion shape has no LAYER to flip") }
                let token = text(r, range)
                guard let layer = PcbLayer(token: token), let next = try t.layer(layer).token(preferred: token), token == token.uppercased() else {
                    throw .refused(reason: "a SharedUnion shape layer \(token) cannot follow a flip")
                }
                if next != token { edits.append((range, next)) }
            }
            for v in vertices.values {
                func read(_ stem: String) throws(CommandError) -> (Range<Int>, String) {
                    guard let range = v[stem] else { throw .refused(reason: "a SharedUnion shape vertex lacks \(stem)") }
                    return (range, text(r, range))
                }
                func move(_ xKey: String, _ yKey: String) throws(CommandError) {
                    let (xr, xt) = try read(xKey), (yr, yt) = try read(yKey)
                    guard let xl = PropertyLexeme(xt, coordinate: true), let yl = PropertyLexeme(yt, coordinate: true),
                          let x = Array(xt.utf8).withUnsafeBytes({ $0.coord(0..<$0.count) }), let y = Array(yt.utf8).withUnsafeBytes({ $0.coord(0..<$0.count) }),
                          xl.coordinate(x, originalTicks: x) == xt, yl.coordinate(y, originalTicks: y) == yt else {
                        throw .refused(reason: "a SharedUnion shape coordinate is not stored exactly")
                    }
                    let (nx, ny) = try t.point(x, y)
                    if nx != x { edits.append((xr, xl.coordinate(nx, originalTicks: x) ?? coordinateText(nx))) }
                    if ny != y { edits.append((yr, yl.coordinate(ny, originalTicks: y) ?? coordinateText(ny))) }
                }
                try move("VX", "VY")
                let kind = try read("KIND").1.trimmingCharacters(in: .whitespaces)
                guard kind == "0" || kind == "1" else { throw .refused(reason: "a SharedUnion shape vertex kind \(kind) cannot be placed") }
                guard kind == "1" else { continue }
                try move("CX", "CY")
                guard t.degrees != 0 || t.flip else { continue }
                let (sr, st) = try read("SA"), (er, et) = try read("EA")
                guard let sl = PropertyLexeme(st), let el = PropertyLexeme(et), let s = Double(st.trimmingCharacters(in: .whitespaces)), let e = Double(et.trimmingCharacters(in: .whitespaces)),
                      sl.double(s) == st, el.double(e) == et else { throw .refused(reason: "a SharedUnion shape angle is not stored exactly") }
                let (ns, ne) = t.arc(s, e)
                // pcb-rotate R2's angle write: the stored lexeme where it reopens to exactly the value, else `String(value)` right-aligned.
                for (range, token, lexeme, value) in [(sr, st, sl, ns), (er, et, el, ne)] {
                    let encoded = lexeme.double(value).flatMap { Double($0.trimmingCharacters(in: .whitespaces)) == value ? $0 : nil } ?? String(value)
                    edits.append((range, String(repeating: " ", count: max(0, token.utf8.count - encoded.utf8.count)) + encoded))
                }
            }
            var e = RecordEncoder(bytes: Data(bytes[r]), payload: 4)
            do { for (range, value) in edits.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) { try e.resizeValue(range, to: value) } }
            catch { throw .refused(reason: "cannot rewrite a SharedUnion shape: \(error)") }
            bytes.replaceSubrange(r, with: e.bytes)
        }
        if !shapes.isEmpty { document.dependentStreams[stream.path] = bytes }
    }

    /// CustomMaskShapes (P framing) with every `SPM<k>.LAYER` of the records naming a pad slot of `slots` on the
    /// other side (TOPPASTE <-> BOTTOMPASTE, TOPSOLDER <-> BOTTOMSOLDER), each record's length word following; every other byte
    /// stays (the Header count too). The flip's rewrite, and the writer's check of it. nil: the bytes cannot be cut into the
    /// stream's records, or a record lacks a readable PRIMITIVEINDEX or holds another layer value.
    static func customMaskSidesSwapped(_ bytes: Data, _ stream: CutStream, slots: Set<UInt32>) -> Data? {
        guard !slots.isEmpty else { return bytes }
        let records = bytes.withUnsafeBytes { CutStream.walk($0, framing: stream.framing, expected: nil).records }
        guard records.count == stream.records.count else { return nil }
        let partner = ["TOPPASTE": "BOTTOMPASTE", "BOTTOMPASTE": "TOPPASTE", "TOPSOLDER": "BOTTOMSOLDER", "BOTTOMSOLDER": "TOPSOLDER"]
        var out = bytes
        // From the last record, so a resized one leaves the earlier ranges valid.
        for r in records.reversed() {
            guard r.count >= 4 else { return nil }
            var slot: UInt32?, layers: [(Range<Int>, String)] = []
            out.withUnsafeBytes { raw in
                let p = UnsafeRawBufferPointer(rebasing: raw[r.lowerBound + 4..<r.upperBound])
                forEachProperty(p) { key, value in
                    let k = p.string(key).uppercased()
                    if k == "PRIMITIVEINDEX" { slot = UInt32(p.string(value)) } else if k.hasPrefix("SPM"), k.hasSuffix(".LAYER") { layers.append((value, p.string(value))) }
                }
            }
            guard let slot else { return nil }
            guard slots.contains(slot) else { continue }
            var e = RecordEncoder(bytes: Data(out[r]), payload: 4)
            for (range, text) in layers.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) {
                guard let next = partner[text], (try? e.resizeValue(range, to: next)) != nil else { return nil }
            }
            out.replaceSubrange(r, with: e.bytes)
        }
        return out
    }

    /// Classes6 after a flip (B1021): Altium moves the designator from the KIND 1 class "Top Side
    /// Components" to "Bottom Side Components" (or back), the target's members kept in Components6 order and the M keys renumbered
    /// from 0 (`PcbClasses.followingComponents`, the rule a save applies to the other component edits, B1440). Only a designator
    /// the side it left lists moves; every other record keeps its bytes (`editedClasses`), and no class is created. A group move
    /// edits the previous flip's bytes; `board.classes` is decoded again from the edited stream, as a reopen reads it.
    /// poly-mirror U2b: unsaved class edits before the flip (an ECO apply: `board.classes` differs from the bytes' decode) stay
    /// out of the bytes (the writer composes them, `ecoSideStreams`); `board.classes` keeps them and follows the flip.
    static func sideClassesFlipped(_ document: inout PcbDocument, from before: Board) throws(CommandError) {
        guard let stream = document.source.stream("Classes6/Data") else { return }
        guard stream.problems.isEmpty else { throw .refused(reason: "Classes6 could not be completely decoded, so the side component classes cannot follow the flip") }
        func decoded(_ bytes: Data) -> (cut: CutStream, classes: PcbClasses) { document.classesDecoded(bytes, stream) }
        let (cut, old) = decoded(document.dependentStreams[stream.path] ?? stream.bytes.withUnsafeBytes { Data($0) })
        let new = old.followingComponents(from: before, to: document.board)
        guard new.componentClasses != old.componentClasses else { return }
        let bytes: Data
        do { bytes = try document.editedClasses(try PcbDocument.wholeRecords(cut), new, old).reduce(into: Data()) { $0 += $1 } }
        catch {
            let why = (error as? PcbWriteError).flatMap { if case .unsupported(let s) = $0 { s } else { nil } } ?? "\(error)"
            throw .refused(reason: "the side component classes cannot follow the flip: \(why)")
        }
        let current = document.board.classes
        document.board.classes = current == old ? decoded(bytes).classes : current.followingComponents(from: before, to: document.board)
        document.dependentStreams[stream.path] = bytes
    }
}

/// One component placement change applied to every child point p: o + d + R(p - o), the translation d, then the rotation R by
/// `degrees` counter-clockwise about the moved origin. A multiple of 90 degrees is exact integer arithmetic; any other angle
/// rounds each point to the nearest tick (an outline point's fractional remainder included). Results outside the 32-bit
/// coordinate range refuse. `flip`: p - o is mirrored (x negated, exact) before R, and layers move to their other side.
public struct ComponentPlacement: Sendable {
    let x, y, dx, dy: Int64
    let degrees: Double
    let flip: Bool
    /// Mechanical layer partners (Board6 `MECHPAIR`), both ways.
    private let pairs: [PcbLayer: PcbLayer]
    private let turns: Int?, cos: Double, sin: Double

    init(_ origin: Component, dx: Int64, dy: Int64, degrees: Double, flip: Bool = false, pairs: [PcbLayer: PcbLayer] = [:]) throws(CommandError) {
        try self.init(x: origin.x, y: origin.y, dx: dx, dy: dy, degrees: degrees, flip: flip, pairs: pairs)
    }

    /// A pure turn of `degrees` counter-clockwise about `pivot` (Rotate Selection at a step that is not a quarter turn, DF-1480).
    public init(turning degrees: Double, about pivot: SchematicPoint) throws(CommandError) {
        try self.init(x: pivot.x, y: pivot.y, dx: 0, dy: 0, degrees: degrees)
    }

    /// The origin (`x`, `y`) of the component's frame; a footprint's placement (eco-place E3) is the origin (0, 0) moved by its target.
    init(x: Int64, y: Int64, dx: Int64, dy: Int64, degrees: Double, flip: Bool = false, pairs: [PcbLayer: PcbLayer] = [:]) throws(CommandError) {
        guard degrees.isFinite else { throw .invalidArgument("rotation must be a finite angle") }
        let nx = x.addingReportingOverflow(dx), ny = y.addingReportingOverflow(dy)
        guard Int32(exactly: x) != nil, Int32(exactly: y) != nil, !nx.overflow, !ny.overflow,
              Int32(exactly: nx.partialValue) != nil, Int32(exactly: ny.partialValue) != nil else { throw .refused(reason: "move exceeds coordinate range") }
        self.x = x; self.y = y; self.dx = dx; self.dy = dy; self.degrees = degrees; self.flip = flip; self.pairs = pairs
        let quarter = (degrees / 90).truncatingRemainder(dividingBy: 4), radians = degrees.truncatingRemainder(dividingBy: 360) * .pi / 180
        turns = quarter == quarter.rounded() ? (Int(quarter) + 4) % 4 : nil
        cos = Foundation.cos(radians); sin = Foundation.sin(radians)
    }

    /// One row placed: its geometry (`place`) and its layer (`layer`); a region's whole-tick outline and holes point by point. The one
    /// transform of a component move, flip and a footprint's placement (eco-place E3); `stacks` are the pad stacks a pad's `stack` names.
    public func placed(_ row: LibraryPrimitive, stacks: [PadStack]) throws(CommandError) -> LibraryPrimitive {
        switch row {
        case var .track(r): try place(&r); r.header.layer = try layer(r.header.layer); return .track(r)
        case var .arc(r): try place(&r); r.header.layer = try layer(r.header.layer); return .arc(r)
        case var .pad(r): try place(&r, stacks: stacks); r.header.layer = try layer(r.header.layer); return .pad(r)
        case var .via(r): try place(&r); r.header.layer = try layer(r.header.layer); return .via(r)
        case var .fill(r): try place(&r); r.header.layer = try layer(r.header.layer); return .fill(r)
        case var .text(r): try place(&r); r.header.layer = try layer(r.header.layer); return .text(r)
        case var .region(header, kind, outline, holes):
            func ring(_ points: [SchematicPoint]) throws(CommandError) -> [SchematicPoint] {
                var out: [SchematicPoint] = []
                for p in points { let (px, py) = try point(p.x, p.y); out.append(SchematicPoint(x: px, y: py)) }
                return out
            }
            outline = try ring(outline)
            var placedHoles: [[SchematicPoint]] = []
            for hole in holes { placedHoles.append(try ring(hole)) }
            header.layer = try layer(header.layer)
            return .region(header: header, kind: kind, outline: outline, holes: placedHoles)
        case .node: return row
        }
    }

    func place(_ r: inout Track) throws(CommandError) { (r.startX, r.startY) = try point(r.startX, r.startY); (r.endX, r.endY) = try point(r.endX, r.endY) }
    func place(_ r: inout Arc) throws(CommandError) { (r.centerX, r.centerY) = try point(r.centerX, r.centerY); (r.startAngle, r.endAngle) = arc(r.startAngle, r.endAngle) }
    /// Pad offsets and stacks are in the pad's frame: they follow its rotation. A flip mirrors that frame: a Top-Middle-Bottom pad
    /// swaps its top and bottom; a pad stack (shared by pads) must read the same mirrored (no X offset, top and bottom slots
    /// equal, a slot along an axis); a full stack refuses.
    func place(_ r: inout Pad, stacks: [PadStack]) throws(CommandError) {
        (r.x, r.y) = try point(r.x, r.y); r.rotation = angle(r.rotation)
        guard flip else { return }
        guard r.stackMode != 2 else { throw .refused(reason: "component pad has a full layer stack") }
        r.header.flags = MoveComponent.sidesSwapped(r.header.flags)
        if r.stackMode == 1 { swap(&r.top, &r.bottom) }
        if let i = r.stack.map(Int.init) {
            guard stacks.indices.contains(i), stacks[i].flipInvariant else { throw .refused(reason: "component pad stack has per-side or X-offset settings") }
        }
    }
    func place(_ r: inout Via) throws(CommandError) {
        (r.x, r.y) = try point(r.x, r.y)
        guard !flip || Set([r.startLayer, r.endLayer]) == [.top, .bottom] else { throw .refused(reason: "component via has a blind or buried span") }
        // Per-side settings swap: tent and test-point flags, a separate back solder expansion (Vias6 @241 set: @54 <-> @242).
        guard flip else { return }
        r.header.flags = MoveComponent.sidesSwapped(r.header.flags)
        if r.mask?.linked == true, let back = r.mask?.bottomSolder, let front = r.mask?.solder { r.mask?.solder = back; r.mask?.bottomSolder = front }
    }
    /// A fill rotates about its centre: a quarter turn rotates its corners (rotation stays), else the centre follows and its rotation adds the angle.
    func place(_ r: inout Fill) throws(CommandError) { (r.x1, r.y1, r.x2, r.y2) = try fill(r.x1, r.y1, r.x2, r.y2); r.rotation = fillRotation(r.rotation) }
    /// A mirrored text draws its glyphs mirrored in its own frame, then rotated (`PCBSceneBuilder` text corners): it adds the angle
    /// too; a flip negates its angle and toggles `mirrored` (M R(a) = R(-a) M).
    func place(_ r: inout PcbText) throws(CommandError) {
        (r.x, r.y) = try point(r.x, r.y); r.rotation = angle(r.rotation)
        if flip { r.mirrored.toggle() }
    }

    /// The offset (a, b) mirrored (flip), then rotated.
    private func turned<T: FixedWidthInteger & SignedInteger>(_ a: T, _ b: T, ticks: (Double) -> T?) throws(CommandError) -> (T, T) {
        guard a != .min, b != .min else { throw .refused(reason: "move exceeds coordinate range") }
        let a = flip ? -a : a
        switch turns {
        case 0?: return (a, b)
        case 1?: return (-b, a)
        case 2?: return (-a, -b)
        case 3?: return (b, -a)
        default:
            guard let ra = ticks(Double(a) * cos - Double(b) * sin), let rb = ticks(Double(a) * sin + Double(b) * cos) else {
                throw .refused(reason: "move exceeds coordinate range")
            }
            return (ra, rb)
        }
    }

    /// `p` placed; `by`: a fill corner moves by its centre's shift instead.
    func point(_ px: Int64, _ py: Int64, by shift: (Int64, Int64)? = nil) throws(CommandError) -> (Int64, Int64) {
        guard Int32(exactly: px) != nil, Int32(exactly: py) != nil else { throw .refused(reason: "move exceeds coordinate range") }
        let (nx, ny): (Int64, Int64)
        if let shift { (nx, ny) = (px + shift.0, py + shift.1) } else {
            let (a, b) = try turned(px - x, py - y) { Int64(exactly: $0.rounded()) }
            (nx, ny) = (x + dx + a, y + dy + b)
        }
        guard Int32(exactly: nx) != nil, Int32(exactly: ny) != nil else { throw .refused(reason: "move exceeds coordinate range") }
        return (nx, ny)
    }

    /// Whether `degrees` is a multiple of 90.
    var isQuarterTurn: Bool { turns != nil }

    /// A fill's corners placed. A quarter turn rotates the two corners exactly (the rectangle comes out with swapped dimensions
    /// for an odd turn; the fill keeps its own rotation). Any other angle moves the centre by its shift, rounded once from full
    /// precision, the size staying whole.
    func fill(_ x1: Int64, _ y1: Int64, _ x2: Int64, _ y2: Int64) throws(CommandError) -> (Int64, Int64, Int64, Int64) {
        guard [x1, y1, x2, y2].allSatisfy({ Int32(exactly: $0) != nil }) else { throw .refused(reason: "move exceeds coordinate range") }
        if turns != nil {
            let (ax, ay) = try point(x1, y1), (bx, by) = try point(x2, y2)
            return (min(ax, bx), min(ay, by), max(ax, bx), max(ay, by))
        }
        let cx = Double(x1 + x2 - 2 * x) / 2, cy = Double(y1 + y2 - 2 * y) / 2, fx = flip ? -cx : cx
        guard let sx = Int64(exactly: (Double(dx) + fx * cos - cy * sin - cx).rounded()),
              let sy = Int64(exactly: (Double(dy) + fx * sin + cy * cos - cy).rounded()) else { throw .refused(reason: "move exceeds coordinate range") }
        let (px, py) = try point(x1, y1, by: (sx, sy)), (qx, qy) = try point(x2, y2, by: (sx, sy))
        return (px, py, qx, qy)
    }

    /// An outline point, exact to its fraction for a translation or a quarter turn.
    func point(_ p: ContourPoint) throws(CommandError) -> ContourPoint {
        guard Int32(exactly: p.x.whole) != nil, Int32(exactly: p.y.whole) != nil else { throw .refused(reason: "outline exceeds coordinate range") }
        let (a, b) = try turned(p.x.fixed - (Int128(x) << 64), p.y.fixed - (Int128(y) << 64)) { v in
            Int64(exactly: (v * 0x1p-64).rounded()).map { Int128($0) << 64 }
        }
        var next = p
        next.x.fixed = (Int128(x + dx) << 64) + a; next.y.fixed = (Int128(y + dy) << 64) + b
        guard Int32(exactly: next.x.whole) != nil, Int32(exactly: next.y.whole) != nil else { throw .refused(reason: "outline exceeds coordinate range") }
        guard FractionalCoord(exactly: next.x.doubleValue) == next.x, FractionalCoord(exactly: next.y.doubleValue) == next.y else {
            throw .refused(reason: "move cannot retain exact fractional outline")
        }
        return next
    }

    /// A pad, text, fill or component angle: unchanged by a translation, else plus `degrees` (negated first by a flip) in [0, 360)
    /// as Altium stores it.
    func angle(_ a: Double) -> Double { degrees == 0 && !flip ? a : Self.normalised((flip ? -a : a) + degrees) }

    /// A fill's rotation: a quarter turn rotates its corners (its rotation stays, negated by a flip), else as `angle`.
    func fillRotation(_ a: Double) -> Double { isQuarterTurn ? (flip ? Self.normalised(-a) : a) : angle(a) }

    /// An arc's start and end angles (counter-clockwise); a full circle (end - start = 360) keeps its own. A flip maps an angle
    /// θ to 180 - θ and reverses the sweep: (180 - end, 180 - start).
    func arc(_ start: Double, _ end: Double) -> (Double, Double) {
        if (degrees == 0 && !flip) || end - start == 360 { return (start, end) }
        // An end that comes out 0 is written 360, as a sweep ending there is stored (180..360), so a flip back restores it.
        guard flip else { return (angle(start), angle(end)) }
        let flippedEnd = Self.normalised(180 - start + degrees)
        return (Self.normalised(180 - end + degrees), flippedEnd == 0 ? 360 : flippedEnd)
    }

    /// A child's layer after a flip: Top/Bottom copper, overlay, paste and solder swap; a mechanical layer in a `MECHPAIR` moves to
    /// its partner, an unpaired one and every other layer (Multi-Layer, Keep-Out, drill layers) stay; inner signal and plane
    /// layers refuse (ids, "Mechanical pairs").
    func layer(_ l: PcbLayer) throws(CommandError) -> PcbLayer {
        guard flip else { return l }
        switch (l.rawValue >> 16, l.rawValue & 0xFFFF) {
        case (0x0100, 0x0001): return .bottom
        case (0x0100, 0xFFFF): return .top
        case (0x0100, _), (0x0101, _): throw .refused(reason: "component child on an inner signal or plane layer has no other side")
        case (0x0103, 6...11): return PcbLayer(l.rawValue ^ 1)
        case (0x0102, _): return pairs[l] ?? l
        default: return l
        }
    }

    static func normalised(_ a: Double) -> Double {
        var r = a.truncatingRemainder(dividingBy: 360)
        if r < 0 { r += 360 }
        return r >= 360 || r == 0 ? 0 : r
    }
}

extension PcbLayer {
    static let top = PcbLayer(legacy: 1), bottom = PcbLayer(legacy: 32)
}

extension PadStack {
    /// Whether the stack reads the same mirrored in the pad frame (x negated, top and bottom swapped): no X offset, no per-layer
    /// entries, equal top (slot 0) and bottom (slot 31) settings, a slot along an axis (corpus: pcb-editing `#component-flip`).
    var flipInvariant: Bool {
        offsetX.allSatisfy { $0 == 0 } && entries.isEmpty && slotRotation.truncatingRemainder(dividingBy: 90) == 0
            && offsetY.first == offsetY.last && alternativeShape.first == alternativeShape.last && cornerRadius.first == cornerRadius.last
            && removed.first == removed.last
    }
}

extension PcbDocument {
    /// Board6 `MECHPAIR<i>L1` / `L2` mechanical layer partners, both ways.
    /// nil when a present entry is invalid, incomplete or conflicting (a flip refuses).
    func mechanicalPairs() -> [PcbLayer: PcbLayer]? {
        guard let stream = source.streams.first(where: { $0.path.lowercased() == "board6/data" }), let record = stream.records.first else { return [:] }
        let p = previewProperties(stream.bytes.withUnsafeBytes { Data($0[record]) }, offset: 4)
        // Every present MECHPAIR<i>L1/L2 key counts (any index, gaps allowed); a half, a malformed value, a non-mechanical layer or a
        // layer in two pairs refuses.
        var halves: [Int: (l1: String?, l2: String?)] = [:]
        for (key, value) in p where key.hasPrefix("MECHPAIR") && (key.hasSuffix("L1") || key.hasSuffix("L2")) {
            guard let i = Int(key.dropFirst(8).dropLast(2)), i >= 0 else { return nil }
            if key.hasSuffix("L1") { halves[i, default: (nil, nil)].l1 = value } else { halves[i, default: (nil, nil)].l2 = value }
        }
        var pairs: [PcbLayer: PcbLayer] = [:]
        for h in halves.values {
            let trim = CharacterSet.whitespacesAndNewlines
            guard let t1 = h.l1, let t2 = h.l2, let a = PcbLayer(token: t1.trimmingCharacters(in: trim)), let b = PcbLayer(token: t2.trimmingCharacters(in: trim)),
                  a != b, a.rawValue >> 16 == 0x0102, b.rawValue >> 16 == 0x0102, pairs[a] == nil, pairs[b] == nil else { return nil }
            pairs[a] = b; pairs[b] = a
        }
        return pairs
    }

    /// Whether the component is locked (its row's `LOCKED`, so an edit that unlocks it first can move it) or its stored record
    /// belongs to a union (a move or a visibility edit is refused).
    public func isLocked(_ component: ComponentID) -> Bool {
        board.components[component]?.locked == true || inUnion(component)
    }

    /// Whether the component's stored record has a `UNIONINDEX` above zero.
    public func inUnion(_ component: ComponentID) -> Bool {
        guard let src = board.components.source(of: component), !src.isGenerated else { return false }
        var union = false
        source.streams[Int(src.stream)].bytes.withUnsafeBytes { raw in
            let p = UnsafeRawBufferPointer(rebasing: raw[src.range.lowerBound + 4..<src.range.upperBound])
            forEachProperty(p) { key, value in
                if p.matches(key, "UNIONINDEX"), let index = p.int(value), index > 0 { union = true }
            }
        }
        return union
    }
}
