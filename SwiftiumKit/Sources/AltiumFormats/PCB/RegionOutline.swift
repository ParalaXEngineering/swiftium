import Foundation
import SwiftiumModel

/// Region outline edits (pcb-properties P4). A free region's outline as edges (no closing vertex) in the FLIME convention
/// an arc vertex starts an arc around its centre that ends at the next vertex, its saved angles the CCW interval
/// traversed either way. `setRegionOutline` rewrites both saved outlines; the preserving writer resizes their records.
extension Board {
    public static let regionArcsWithoutTwin = "The board saves no shape-based region for this region: arcs cannot be saved"

    /// The live ShapeBasedRegions6 row saved beside region `slot` (the same slot), if any.
    public func shapeTwin(of slot: UInt32) -> ShapeBasedRegion? {
        ShapeBasedRegionID(document, slot).flatMap { shapeBasedRegions[$0] }
    }

    /// Region `slot`'s outline as edges: its shape twin's (closing copy and trailing straight copies of the first vertex dropped,
    /// as FOAK saves one), else its Regions6 ring (repeated points dropped) as straight vertices. Nil when it is no live region,
    /// its two saved outlines disagree (`twinIndices`, holes) or a twinless ring point is not on a whole tick.
    public func regionOutline(_ slot: UInt32) -> [ShapeVertex]? {
        guard let region = RegionID(document, slot).flatMap({ regions[$0] }), !region.contours.isEmpty,
              region.contours.upperBound <= UInt32(contours.count) else { return nil }
        let ring = Array(contours[region.contours.lowerBound])
        guard let twin = shapeTwin(of: slot) else {
            var points: [ShapeVertex] = []
            for p in ring {
                guard p.x.fraction == 0, p.y.fraction == 0 else { return nil }
                if points.last.map({ $0.x == p.x.whole && $0.y == p.y.whole }) != true { points.append(ShapeVertex(x: p.x.whole, y: p.y.whole)) }
            }
            while points.count > 1, points.last!.x == points[0].x, points.last!.y == points[0].y { points.removeLast() }
            return points
        }
        guard twin.outline < UInt32(shapeOutlines.count), twin.holes.upperBound <= UInt32(contours.count),
              twin.holes.map({ Array(contours[$0]) }) == region.contours.dropFirst().map({ Array(contours[$0]) }) else { return nil }
        var outline = Array(shapeOutlines[twin.outline])
        guard outline.count >= 2, outline.last == outline.first else { return nil }
        outline.removeLast()
        while outline.count > 1, !outline.last!.isArc, outline.last!.x == outline[0].x, outline.last!.y == outline[0].y { outline.removeLast() }
        return Self.twinIndices(ring, outline) == nil ? nil : outline
    }

    /// Where each vertex of `outline` (edges) starts in `ring` (a Regions6 ring), nil when they disagree. From a run start of the
    /// first vertex, a straight edge steps to the next distinct point, which must be its end; an arc edge passes any points (its
    /// tangent chain) up to its end; the walk covers the ring once. Trailing copies of the ring's first point are its closing.
    static func twinIndices(_ ring: [ContourPoint], _ outline: [ShapeVertex]) -> [Int]? {
        var n = ring.count
        while n > 1, ring[n - 1] == ring[0] { n -= 1 }
        guard n > 0, !outline.isEmpty else { return nil }
        func point(_ v: ShapeVertex) -> ContourPoint { ContourPoint(x: v.x, y: v.y) }
        func at(_ i: Int) -> ContourPoint { ring[i % n] }
        for start in 0..<n where ring[start] == point(outline[0]) && ring[(start + n - 1) % n] != ring[start] {
            var pos = start, indices: [Int] = [], ok = true
            for (k, v) in outline.enumerated() {
                indices.append(pos % n)
                while pos - start < n, at(pos + 1) == at(pos) { pos += 1 }
                let end = point(outline[(k + 1) % outline.count])
                if v.isArc { repeat { pos += 1 } while pos - start < n && at(pos) != end } else { pos += 1 }
                guard pos - start <= n, at(pos) == end else { ok = false; break }
            }
            if ok, pos - start == n { return indices }
        }
        return nil
    }

    /// Whether the arc starting at `v` runs clockwise to `next`: `v` lies at its saved end angle rather than its start angle.
    public static func isClockwise(_ v: ShapeVertex, to next: ShapeVertex) -> Bool {
        let angle = atan2(Double(v.y - v.centerY), Double(v.x - v.centerX)) * 180 / .pi
        func distance(_ a: Double) -> Double { let d = abs(angle - a).truncatingRemainder(dividingBy: 360); return min(d, 360 - d) }
        return distance(v.endAngle) < distance(v.startAngle)
    }

    /// An arc vertex at (x, y) around (centerX, centerY) to `next`: radius from (x, y), angles the CCW interval in [0, 360).
    public static func regionArc(x: Int64, y: Int64, centerX: Int64, centerY: Int64, clockwise: Bool, to next: (x: Int64, y: Int64)) -> ShapeVertex {
        func angle(_ px: Int64, _ py: Int64) -> Double {
            let a = atan2(Double(py - centerY), Double(px - centerX)) * 180 / .pi
            return a < 0 ? a + 360 : (a >= 360 ? a - 360 : a)
        }
        let here = angle(x, y), there = angle(next.x, next.y)
        return ShapeVertex(x: x, y: y, isArc: true, centerX: centerX, centerY: centerY,
                           radius: Int64(hypot(Double(x - centerX), Double(y - centerY)).rounded()),
                           startAngle: clockwise ? there : here, endAngle: clockwise ? here : there)
    }

    /// An arc edge's Regions6 points: its start, then the intersections of consecutive tangents (FLIME): n =
    /// ceil(sweep / 11.25°) equal steps, the points at the step mid-angles at radius r / cos(step / 2), on whole ticks.
    static func tangentChain(_ v: ShapeVertex, to next: ShapeVertex) -> [ContourPoint] {
        let cx = Double(v.centerX), cy = Double(v.centerY), clockwise = isClockwise(v, to: next)
        let radius = hypot(Double(v.x) - cx, Double(v.y) - cy)
        let a0 = atan2(Double(v.y) - cy, Double(v.x) - cx), a1 = atan2(Double(next.y) - cy, Double(next.x) - cx)
        var sweep = (clockwise ? a0 - a1 : a1 - a0).truncatingRemainder(dividingBy: 2 * .pi)
        if sweep <= 0 { sweep += 2 * .pi }
        let steps = max(1, Int((sweep / (11.25 * .pi / 180) - 1e-9).rounded(.up)))
        let step = sweep / Double(steps) * (clockwise ? -1 : 1), reach = radius / cos(abs(step) / 2)
        return [ContourPoint(x: v.x, y: v.y)] + (0..<steps).map { k in
            let a = a0 + (Double(k) + 0.5) * step
            return ContourPoint(x: Int64((cx + reach * cos(a)).rounded()), y: Int64((cy + reach * sin(a)).rounded()))
        }
    }

    /// Whether `a` (to `aNext`) and `b` (to `bNext`) are the same arc edge: endpoints, centre and direction.
    static func sameArc(_ a: ShapeVertex, _ aNext: ShapeVertex, _ b: ShapeVertex, _ bNext: ShapeVertex) -> Bool {
        a.isArc && b.isArc && a.x == b.x && a.y == b.y && aNext.x == bNext.x && aNext.y == bNext.y && a.centerX == b.centerX
            && a.centerY == b.centerY && isClockwise(a, to: aNext) == isClockwise(b, to: bNext)
    }

    /// Whether two outlines (edges) mean the same: starts, and for arcs centre and direction (unused straight fields aside).
    public static func sameOutline(_ a: [ShapeVertex], _ b: [ShapeVertex]) -> Bool {
        a.count == b.count && a.indices.allSatisfy { k in
            let next = (k + 1) % a.count
            return a[k].x == b[k].x && a[k].y == b[k].y && a[k].isArc == b[k].isArc && (!a[k].isArc || sameArc(a[k], a[next], b[k], b[next]))
        }
    }

    /// Why `outline` (edges) cannot be saved as a region outline, nil when it can: at least 3 vertices, coordinates and arc radii in the
    /// PCB range, no vertex equal to the one before it, each arc with a nonzero radius ending on its circle within a tick. An arc
    /// identical to one of `kept` (the saved and opened outlines) is exempt from the arc checks. One check for Session's reason and the writer.
    public static func outlineRefusal(_ outline: [ShapeVertex], keeping kept: [[ShapeVertex]] = []) -> String? {
        guard outline.count >= 3 else { return "Outline: a region needs at least 3 vertices" }
        guard outline.allSatisfy({ [$0.x, $0.y, $0.isArc ? $0.centerX : 0, $0.isArc ? $0.centerY : 0].allSatisfy { Int32(exactly: $0) != nil } }) else {
            return "Outline: a coordinate exceeds the PCB coordinate range"
        }
        for k in outline.indices {
            let v = outline[k], next = outline[(k + 1) % outline.count]
            if v.x == next.x, v.y == next.y { return "Outline: vertex \(k + 1 == outline.count ? 1 : k + 2) repeats the vertex before it" }
            guard v.isArc, !kept.contains(where: { o in o.indices.contains { sameArc(o[$0], o[($0 + 1) % o.count], v, next) && o[$0] == v } }) else { continue }
            let radius = hypot(Double(v.x - v.centerX), Double(v.y - v.centerY))
            if radius == 0 { return "Outline: the arc from vertex \(k + 1) has a zero radius" }
            if radius > Double(Int32.max) { return "Outline: the arc from vertex \(k + 1) has a radius outside the PCB coordinate range" }
            if abs(hypot(Double(next.x - v.centerX), Double(next.y - v.centerY)) - radius) > 1 {
                return "Outline: the arc from vertex \(k + 1) does not end on its circle around its centre"
            }
        }
        return nil
    }

    /// Replaces region `slot`'s outline with `outline` (edges, at least three, checked by the caller): a new plain ring (outline then
    /// the unchanged holes, copied) and, when the board saves a shape twin, a new N + 1 shape outline pointing at the same holes,
    /// appended to the pools (as `MoveComponent` does). The ring keeps the saved one's closing copies; an unchanged arc edge keeps
    /// its saved shape vertex and its saved ring sub-chain, a new one gets a tangent chain. A straight shape vertex keeps the
    /// unused fields of the saved straight vertex at its position (else zero). `opened` (the board as opened, whose pool entries
    /// this one still holds): an outline equal to its outline points the rows back at its entries, so the edit is undone exactly.
    public mutating func setRegionOutline(_ slot: UInt32, to outline: [ShapeVertex], opened: Board? = nil) throws {
        guard outline.count >= 3, let id = RegionID(document, slot), var region = regions[id], let saved = regionOutline(slot) else {
            throw PcbWriteError.unsupported("region outline")
        }
        if let reason = regionRowRefusal(slot) { throw PcbWriteError.unsupported(reason) }
        let twin = shapeTwin(of: slot)
        guard twin != nil || !outline.contains(where: \.isArc) else { throw PcbWriteError.unsupported(Self.regionArcsWithoutTwin) }
        if let opened, opened.contours.count <= contours.count, opened.shapeOutlines.count <= shapeOutlines.count,
           let first = opened.regionOutline(slot), Self.sameOutline(first, outline), let row = opened.regions[id], (twin == nil) == (opened.shapeTwin(of: slot) == nil) {
            region.contours = row.contours
            try regions.update(id, to: region)
            if var shape = twin, let original = opened.shapeTwin(of: slot), let shapeID = ShapeBasedRegionID(document, slot) {
                shape.outline = original.outline; shape.holes = original.holes
                try shapeBasedRegions.update(shapeID, to: shape)
            }
            return
        }
        if let reason = Self.outlineRefusal(outline, keeping: [saved] + [opened?.regionOutline(slot)].compactMap { $0 }) { throw PcbWriteError.unsupported(reason) }
        let raw = Array(contours[region.contours.lowerBound])
        var n = raw.count
        while n > 1, raw[n - 1] == raw[0] { n -= 1 }
        let indices = twin == nil ? nil : Self.twinIndices(raw, saved)
        let previous = twin.map { Array(shapeOutlines[$0.outline]) } ?? []
        var ring: [ContourPoint] = [], vertices: [ShapeVertex] = []
        for (k, v) in outline.enumerated() {
            let next = outline[(k + 1) % outline.count]
            guard v.isArc else {
                ring.append(ContourPoint(x: v.x, y: v.y))
                var kept = previous.indices.contains(k) && !previous[k].isArc ? previous[k] : ShapeVertex(x: 0, y: 0)
                kept.x = v.x; kept.y = v.y
                vertices.append(kept)
                continue
            }
            if let indices, let j = saved.indices.first(where: { Self.sameArc(saved[$0], saved[($0 + 1) % saved.count], v, next) }) {
                var i = indices[j]
                let stop = indices[(j + 1) % saved.count]
                repeat { ring.append(raw[i]); i = (i + 1) % n } while i != stop
                vertices.append(saved[j])
            } else {
                ring += Self.tangentChain(v, to: next)
                vertices.append(v)
            }
        }
        ring += Array(repeating: ring[0], count: raw.count - n)
        let holes = region.contours.dropFirst().map { Array(contours[$0]) }
        region.contours = contours.append(outline: ring, holes: holes)
        try regions.update(id, to: region)
        if var shape = twin, let shapeID = ShapeBasedRegionID(document, slot) {
            shape.outline = shapeOutlines.append(vertices + [vertices[0]])
            shape.holes = region.contours.lowerBound + 1..<region.contours.upperBound
            try shapeBasedRegions.update(shapeID, to: shape)
        }
    }

    /// Why region `slot`'s outline stays as stored, from its row alone: locked, a teardrop, owned by a polygon or component (flags1 0x10), a fractional
    /// plain outline (no twin and `regionOutline` nil) or two saved outlines that disagree; `setRegionOutline` throws it, the writer refuses it. `outlines` false leaves
    /// the last two out (DF-1561: a move carries both saved outlines exactly, so a disagreement Altium saved is kept as it was).
    func regionRowRefusal(_ slot: UInt32, outlines: Bool = true) -> String? {
        guard let row = RegionID(document, slot).flatMap({ regions[$0] }) else { return "No region \(slot)" }
        if row.header.flags & 0x04 == 0 { return "Locked, kept as stored" }
        if row.header.flags & 0x10 != 0 { return "A teardrop, kept as stored" }
        // Polygon pieces and component regions change with their owner (a repour, a component move's plan).
        if row.header.polygon != nil { return "Part of a polygon pour: it keeps the polygon's net and shape until repoured" }
        if row.header.component != nil { return "Part of a component: edit its footprint" }
        if outlines, regionOutline(slot) == nil {
            return shapeTwin(of: slot) == nil ? "Its outline has fractional coordinates, kept as stored" : "Its two saved outlines differ: kept as stored"
        }
        return nil
    }

    /// Whether each arc edge's plain-ring points (between its endpoints) are its tangent chain, or for an arc identical in `old` the
    /// opened ring's points for it.
    func regionArcChainsSaved(_ slot: UInt32, opened old: Board) -> Bool {
        guard let outline = regionOutline(slot), let region = RegionID(document, slot).flatMap({ regions[$0] }), let indices = Self.twinIndices(Array(contours[region.contours.lowerBound]), outline) else { return false }
        let ring = Array(contours[region.contours.lowerBound])
        var n = ring.count
        while n > 1, ring[n - 1] == ring[0] { n -= 1 }
        let opening = old.regionOutline(slot), oldRing = RegionID(old.document, slot).flatMap { old.regions[$0] }.map { Array(old.contours[$0.contours.lowerBound]) }
        let oldIndices = opening.flatMap { o in oldRing.flatMap { Self.twinIndices($0, o) } }
        for k in outline.indices where outline[k].isArc {
            let next = (k + 1) % outline.count
            let from = indices[k], to = indices[next]
            let count = (to - from + n) % n == 0 ? n : (to - from + n) % n
            let points = (0..<count).map { ring[(from + $0) % n] }
            // A generated chain needs the arc fields `regionArc` computes for its endpoints, centre and direction.
            let v = outline[k], made = Self.regionArc(x: v.x, y: v.y, centerX: v.centerX, centerY: v.centerY, clockwise: Self.isClockwise(v, to: outline[next]), to: (outline[next].x, outline[next].y))
            if points == Self.tangentChain(v, to: outline[next]), v.radius == made.radius, abs(v.startAngle - made.startAngle) < 1e-6, abs(v.endAngle - made.endAngle) < 1e-6 { continue }
            // A kept saved chain needs the whole saved arc vertex unchanged.
            guard let opening, let oldRing, let oldIndices, let j = opening.indices.first(where: { Self.sameArc(opening[$0], opening[($0 + 1) % opening.count], v, outline[next]) }), opening[j] == v else { return false }
            var m = oldRing.count
            while m > 1, oldRing[m - 1] == oldRing[0] { m -= 1 }
            let a = oldIndices[j], b = oldIndices[(j + 1) % opening.count]
            let oldCount = (b - a + m) % m == 0 ? m : (b - a + m) % m
            guard points == (0..<oldCount).map({ oldRing[(a + $0) % m] }) else { return false }
        }
        return true
    }

    /// Whether region `slot`'s saved outlines may be written as they are now (the writer's check of an outline edit made without a
    /// component move): a free region, its holes as opened and, with a shape twin (in both versions alike), its two outlines agreeing.
    /// Also the row-level refusals (`regionRowRefusal`) and the arc chains; the record's own are `PcbDocument.regionRecordRefusal`.
    /// A move (`BoardDelta.applied`, DF-1101: every ring, holes included, and the twin's vertices, arc centres included, carried by
    /// one whole-tick offset, after a quarter turn for a turn, DF-1195) is savable with the row-level refusals alone, the outline
    /// clauses aside (DF-1561: fractional ring points, a twin vertex a tick off its ring point or a straight closing copy after an
    /// arc vertex, as Altium saves them, move exactly with the rest; the writer then needs `regionRecordRefusal(outlines: false)`).
    func regionOutlineSavable(_ slot: Int, opened old: Board) -> Bool {
        guard regions.isLive(slot) == old.regions.isLive(slot), shapeBasedRegions.isLive(slot) == old.shapeBasedRegions.isLive(slot) else { return false }
        guard regions.isLive(slot) else { return !shapeBasedRegions.isLive(slot) }
        let r = regions.columns.row(at: slot, document: document), o = old.regions.columns.row(at: slot, document: old.document)
        // Free regions only: polygon pieces and component regions change with their owner (a repour, a component move's plan).
        guard r.header.polygon == nil, r.header.component == nil, !r.contours.isEmpty, r.contours.upperBound <= UInt32(contours.count), !o.contours.isEmpty, o.contours.upperBound <= UInt32(old.contours.count) else { return false }
        // The opened row must pass too: a flag cleared or a refused outline replaced by a valid one is no savable edit (the
        // outline clauses: `regionOutline` of both below).
        guard old.regionRowRefusal(UInt32(slot), outlines: false) == nil, regionRowRefusal(UInt32(slot), outlines: false) == nil else { return false }
        if regionTranslated(r, o, slot, from: old) { return true }
        guard r.contours.dropFirst().map({ Array(contours[$0]) }) == o.contours.dropFirst().map({ Array(old.contours[$0]) }),
              let now = regionOutline(UInt32(slot)), let was = old.regionOutline(UInt32(slot)) else { return false }
        // A changed outline must be a valid one (an unchanged one may hold what Session never validated).
        return (Self.sameOutline(now, was) || Self.outlineRefusal(now, keeping: [was]) == nil) && (shapeTwin(of: UInt32(slot)) == nil || regionArcChainsSaved(UInt32(slot), opened: old))
    }

    /// Whether region row `r` (slot `slot`) and its shape twin are opened row `o` and its twin carried by one whole-tick offset,
    /// after `k` quarter turns counter-clockwise about (0, 0) (DF-1195, `BoardDelta.applied`'s turn: the twin's arc centres turned,
    /// its angles plus 90 `k` below 360, a full circle kept full), after a mirror (U5: x negated, an arc's sweep (start, end) to
    /// (180 - end, 180 - start), a full circle from its reflected start, as `BoardDelta.mirrored`'s outline rule).
    private func regionTranslated(_ r: Region, _ o: Region, _ slot: Int, from old: Board) -> Bool {
        let rings = r.contours.map { Array(contours[$0]) }, was = o.contours.map { Array(old.contours[$0]) }
        guard rings.count == was.count, let p = rings[0].first, let q = was[0].first else { return false }
        for transform in 0..<8 {
            let k = transform % 4, mirrored = transform >= 4
            func turned<T: SignedInteger>(_ x: T, _ y: T) -> (T, T) { let x = mirrored ? -x : x; return switch k { case 1: (-y, x); case 2: (-x, -y); case 3: (y, -x); default: (x, y) } }
            let (qx, qy) = turned(q.x.fixed, q.y.fixed), dx = p.x.fixed - qx, dy = p.y.fixed - qy
            guard dx & 0xFFFF_FFFF_FFFF_FFFF == 0, dy & 0xFFFF_FFFF_FFFF_FFFF == 0 else { continue }
            func shifted(_ ring: [ContourPoint]) -> [ContourPoint] { ring.map { var p = $0; (p.x.fixed, p.y.fixed) = turned(p.x.fixed, p.y.fixed); p.x.fixed += dx; p.y.fixed += dy; return p } }
            guard rings == was.map(shifted) else { continue }
            let twin = shapeTwin(of: UInt32(slot)), opened = old.shapeTwin(of: UInt32(slot))
            guard let twin, let opened else { return twin == nil && opened == nil }
            guard twin.outline < UInt32(shapeOutlines.count), twin.holes.upperBound <= UInt32(contours.count),
                  opened.outline < UInt32(old.shapeOutlines.count), opened.holes.upperBound <= UInt32(old.contours.count) else { return false }
            let (sx, sy) = (Int64(dx >> 64), Int64(dy >> 64)), d = Double(90 * k)
            let moved = old.shapeOutlines[opened.outline].map { v in
                var v = v
                (v.x, v.y) = turned(v.x, v.y); v.x += sx; v.y += sy
                if v.isArc {
                    (v.centerX, v.centerY) = turned(v.centerX, v.centerY); v.centerX += sx; v.centerY += sy
                    if mirrored {
                        func reflected(_ a: Double) -> Double { let r = (180 - a).truncatingRemainder(dividingBy: 360); return r < 0 ? r + 360 : r + 0 }
                        if v.endAngle - v.startAngle >= 360 { v.startAngle = reflected(v.startAngle); v.endAngle = v.startAngle + 360 }
                        else { let end = reflected(v.startAngle); (v.startAngle, v.endAngle) = (reflected(v.endAngle), end == 0 ? 360 : end) }
                    }
                    if k != 0 {
                        let full = v.endAngle - v.startAngle >= 360
                        v.startAngle = (v.startAngle + d).truncatingRemainder(dividingBy: 360); v.endAngle = full ? v.startAngle + 360 : (v.endAngle + d).truncatingRemainder(dividingBy: 360)
                    }
                }
                return v
            }
            return Array(shapeOutlines[twin.outline]) == moved && twin.holes.map({ Array(contours[$0]) }) == opened.holes.map({ shifted(Array(old.contours[$0])) })
        }
        return false
    }
}

extension PcbDocument {
    /// Why region `slot`'s outline stays as stored: `Board.regionRowRefusal`, else a board cutout or board region, a pad's custom
    /// shape, an outline also saved as text, a union member or a mask record, from the saved record's property block (@18:
    /// uint32le length, then KEY=VALUE pairs). Nil for a free region the writer saves. One check for the Session reason and the writer.
    /// `outlines` false: `regionRowRefusal(outlines: false)` (the writer, after `Board.regionOutlineSavable` decided those clauses).
    public func regionRecordRefusal(_ slot: UInt32, outlines: Bool = true) -> String? {
        if let reason = board.regionRowRefusal(slot, outlines: outlines) { return reason }
        if !board.maskIssues.isEmpty || board.primitiveMasks["Region"]?[slot] != nil { return "It has a mask record, kept as stored" }
        guard let id = RegionID(board.document, slot), let src = board.regions.source(of: id), !src.isGenerated, source.streams.indices.contains(Int(src.stream)) else { return nil }
        let bytes = source.streams[Int(src.stream)].bytes, end = bytes.startIndex + src.range.upperBound
        func length(_ at: Int) -> Int? { at + 4 <= end ? (0..<4).reduce(0) { $0 | Int(bytes[at + $1]) << (8 * $1) } : nil }
        let at = bytes.startIndex + src.range.lowerBound + 1
        guard let n = length(at), n >= 22, at + 4 + n <= end, let props = length(at + 4 + 18) else { return nil }
        // The linker clears an index naming no record (net @3, polygon @5, component @7); the stored one still holds.
        func stored(_ o: Int) -> Bool { (UInt16(bytes[at + 4 + o]) | UInt16(bytes[at + 4 + o + 1]) << 8) != 0xFFFF }
        if let header = board.regions[id]?.header, (header.net == nil && stored(3)) || (header.polygon == nil && stored(5)) || (header.component == nil && stored(7)) {
            return "Its saved net, polygon or component reference names no record, kept as stored"
        }
        let start = at + 4 + 22
        var keys: [String: String] = [:]
        for field in String(decoding: bytes[start..<min(at + 4 + n, start + props)], as: UTF8.self).split(separator: "|") {
            let pair = field.split(separator: "=", maxSplits: 1)
            if pair.count == 2 { keys[pair[0].uppercased()] = pair[1].trimmingCharacters(in: .whitespaces.union(.controlCharacters)) }
        }
        if keys["ISBOARDCUTOUT"]?.uppercased() == "TRUE" || keys["OBJECTKIND"] != nil { return "A board cutout or board region, kept as stored" }
        if keys["PADINDEX"] != nil { return "The custom shape of a pad, kept as stored" }
        // DF-72: a text outline follows a move or turn (`PcbRecordCodec.textOutlineCarried`, the writer); an outline edit does not.
        if keys["MAINCONTOURVERTEXCOUNT"] != nil || keys["VX0"] != nil {
            do { _ = try PcbRecordCodec.textOutlineCarried(Data(bytes[bytes.startIndex + src.range.lowerBound..<end])) } catch { return PcbRecordCodec.textOutlineRefusal }
            if outlines { return "It also saves its outline as text, kept as stored" }
        }
        if let union = keys["UNIONINDEX"], union != "0" { return "Part of a union, kept as stored" }
        return nil
    }
}

extension PcbRecordCodec {
    static let textOutlineRefusal = "Its outline saved as text differs from its saved outline, kept as stored"
    static let textOutlineEditRefusal = "It also saves its outline as text, which follows only a move, quarter turn or mirror: kept as stored"

    /// DF-72: region record `record` (type byte, length, payload; plain outline vertices, or with `shape` a
    /// ShapeBasedRegions6 record's N + 1 shape vertices) with its text outline (`MAINCONTOURVERTEXCOUNT`, `KINDi VXi VYi CXi CYi SAi
    /// EAi Ri`) carried to `ring` (the outline now written, point for point as stored; nil: the check alone). The map is the quarter
    /// turn after an optional mirror (x negated) and whole-tick offset taking the stored outline to `ring` point for point: every text
    /// vertex and arc centre mapped, order, kinds and R kept, a turn adding its angle to SA and EA, a mirror making (SA, EA)
    /// (phi - EA, phi - SA) with phi = 180 + the turn (a full circle stays full), angles in [0, 360). Changed values only are
    /// rewritten (coordinates in mil, up to 4 decimals; angles `%E` style), the property and record lengths following. The binary
    /// outline stays the caller's, the exact transform of the stored one (within a tick of Altium's rebuilt chain, 5.3.4).
    /// Unchanged without text keys or for the stored outline. Throws `textOutlineRefusal` when the text does not read exactly or
    /// does not match the stored outline (`Board.twinIndices`), `textOutlineEditRefusal` when `ring` is no such map of it.
    static func textOutlineCarried(_ record: Data, shape: Bool = false, to ring: [ContourPoint]? = nil) throws(PcbWriteError) -> Data {
        var bytes = [UInt8](record)
        func u32(_ at: Int) -> Int? { at >= 0 && at + 4 <= bytes.count ? (0..<4).reduce(0) { $0 | Int(bytes[at + $1]) << (8 * $1) } : nil }
        guard let p = u32(23), 27 + p <= bytes.count else { return record }
        var keys: [String: Range<Int>] = [:], duplicate = false
        bytes.withUnsafeBytes { raw in
            let block = UnsafeRawBufferPointer(rebasing: raw[27..<27 + p])
            forEachProperty(block) { k, v in if keys.updateValue(27 + v.lowerBound..<27 + v.upperBound, forKey: block.string(k).uppercased()) != nil { duplicate = true } }
        }
        guard keys["MAINCONTOURVERTEXCOUNT"] != nil || keys["VX0"] != nil else { return record }
        let refused = PcbWriteError.unsupported(textOutlineRefusal)
        guard !duplicate else { throw refused }
        func text(_ key: String) -> String? { keys[key].map { String(decoding: bytes[$0], as: UTF8.self) } }
        func coord(_ key: String) -> Int64? {
            guard let t = text(key), let v = Array(t.utf8).withUnsafeBytes({ $0.coord(0..<$0.count) }),
                  PropertyLexeme(t, coordinate: true)?.hasCoordinateRemainder(v) == false else { return nil }
            return v
        }
        func angle(_ key: String) -> Double? { text(key).flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }.flatMap { $0.isFinite ? $0 : nil } }
        // The stored outline, after the property block.
        guard let count = u32(27 + p) else { throw refused }
        let size = shape ? 37 : 16, at = 31 + p, stored = shape ? count + 1 : count
        guard count > 0, at + stored * size <= bytes.count else { throw refused }
        var old: [ContourPoint] = []
        for k in 0..<stored {
            let o = at + k * size
            if shape {
                guard let x = u32(o + 1), let y = u32(o + 5) else { throw refused }
                old.append(ContourPoint(x: Int64(Int32(truncatingIfNeeded: x)), y: Int64(Int32(truncatingIfNeeded: y))))
            } else {
                func f64(_ o: Int) -> FractionalCoord? { FractionalCoord(exactly: Double(bitPattern: (0..<8).reduce(UInt64(0)) { $0 | UInt64(bytes[o + $1]) << (8 * UInt64($1)) })) }
                guard let x = f64(o), let y = f64(o + 8) else { throw refused }
                old.append(ContourPoint(x: x, y: y))
            }
        }
        // An edit leaving the outline as stored keeps the text as it is, whatever it holds.
        if let ring, ring == old { return record }
        var n = 0
        while keys["VX\(n)"] != nil { n += 1 }
        guard n >= 3, text("MAINCONTOURVERTEXCOUNT").map({ Int($0.trimmingCharacters(in: .whitespaces)) == n }) ?? true else { throw refused }
        var vertices: [ShapeVertex] = []
        for i in 0..<n {
            guard let kind = text("KIND\(i)")?.trimmingCharacters(in: .whitespaces), kind == "0" || kind == "1",
                  let x = coord("VX\(i)"), let y = coord("VY\(i)") else { throw refused }
            guard kind == "1" else { vertices.append(ShapeVertex(x: x, y: y)); continue }
            guard let cx = coord("CX\(i)"), let cy = coord("CY\(i)"), let r = coord("R\(i)"), let sa = angle("SA\(i)"), let ea = angle("EA\(i)") else { throw refused }
            vertices.append(ShapeVertex(x: x, y: y, isArc: true, centerX: cx, centerY: cy, radius: r, startAngle: sa, endAngle: ea))
        }
        guard Board.twinIndices(old, vertices) != nil else { throw refused }
        guard let ring else { return record }
        // The one map taking `old` to `ring` point for point (three points not on a line fix it).
        guard ring.count == old.count else { throw .unsupported(textOutlineEditRefusal) }
        var found: (mirror: Bool, k: Int, dx: Int128, dy: Int128)?
        func mapped<T: SignedInteger>(_ x: T, _ y: T, _ mirror: Bool, _ k: Int) -> (T, T) {
            let a = mirror ? -x : x
            switch k { case 1: return (-y, a); case 2: return (-a, -y); case 3: return (y, -a); default: return (a, y) }
        }
        search: for mirror in [false, true] {
            for k in 0..<4 {
                let (mx, my) = mapped(old[0].x.fixed, old[0].y.fixed, mirror, k), dx = ring[0].x.fixed - mx, dy = ring[0].y.fixed - my
                guard dx & 0xFFFF_FFFF_FFFF_FFFF == 0, dy & 0xFFFF_FFFF_FFFF_FFFF == 0,
                      zip(old, ring).allSatisfy({ o, q in let (x, y) = mapped(o.x.fixed, o.y.fixed, mirror, k); return x + dx == q.x.fixed && y + dy == q.y.fixed }) else { continue }
                found = (mirror, k, dx, dy); break search
            }
        }
        guard let found else { throw .unsupported(textOutlineEditRefusal) }
        let (mirror, k, dx, dy) = found
        let (tx, ty) = (Int64(dx >> 64), Int64(dy >> 64))
        func norm(_ a: Double) -> Double { let r = a.truncatingRemainder(dividingBy: 360); return r < 0 ? r + 360 : r + 0 }
        func angleText(_ a: Double) -> String {
            let parts = String(format: "%.14E", locale: Locale(identifier: "en_US_POSIX"), a).split(separator: "E")
            let e = Int(parts[1]) ?? 0
            return (a < 0 ? "" : " ") + parts[0] + "E" + (e < 0 ? "-" : "+") + String(format: "%04d", abs(e))
        }
        var edits: [(Range<Int>, String)] = []
        func set(_ key: String, _ value: Int64, was: Int64) { if value != was, let r = keys[key] { edits.append((r, coordinateText(value))) } }
        for (i, v) in vertices.enumerated() {
            let (x, y) = mapped(v.x, v.y, mirror, k)
            set("VX\(i)", x + tx, was: v.x); set("VY\(i)", y + ty, was: v.y)
            guard v.isArc else { continue }
            let (cx, cy) = mapped(v.centerX, v.centerY, mirror, k)
            set("CX\(i)", cx + tx, was: v.centerX); set("CY\(i)", cy + ty, was: v.centerY)
            guard mirror || k != 0 else { continue }
            let turn = Double(90 * k), phi = 180 + turn
            var (sa, ea) = mirror ? (norm(phi - v.endAngle), norm(phi - v.startAngle)) : (norm(v.startAngle + turn), norm(v.endAngle + turn))
            if v.endAngle - v.startAngle >= 360 { sa = norm(mirror ? phi - v.startAngle : v.startAngle + turn); ea = sa + 360 }
            if sa != v.startAngle, let r = keys["SA\(i)"] { edits.append((r, angleText(sa))) }
            if ea != v.endAngle, let r = keys["EA\(i)"] { edits.append((r, angleText(ea))) }
        }
        var delta = 0
        for (r, value) in edits.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) {
            bytes.replaceSubrange(r, with: Array(value.utf8)); delta += value.utf8.count - r.count
        }
        guard let length = UInt32(exactly: bytes.count - 5), let block = UInt32(exactly: p + delta) else { throw .unsupported("property size change") }
        bytes.replaceSubrange(1..<5, with: (0..<4).map { UInt8(truncatingIfNeeded: length >> (8 * $0)) })
        bytes.replaceSubrange(23..<27, with: (0..<4).map { UInt8(truncatingIfNeeded: block >> (8 * $0)) })
        return Data(bytes)
    }
}
