import SwiftiumModel

/// Connected track drag on a board (contract C7, 3c): `TrackDrag` on the tracks one drag can reach, instead of every track and
/// scene object of the board (`TrackDrag.footprint`, the library's entry). The window walks breadth-first from the grabbed
/// tracks through the board's index, following each run to an anchor or a free end, and takes in every track that meets one of
/// its tracks partway (a T), so the engine computes on it what it would on the whole board.
/// Filters (fp-interaction appendix 1): pour pieces and keep-outs are neither tracks nor anchors; a locked track or a
/// component's track is fixed (its own shape anchors it, so a joint on it stays and gets a connector); pads, vias (one shape per
/// copper layer it spans) and arcs are fixed anchors; a joint needs equal nets or one unset. A via or free pad seed is carried
/// (`drag` with `.whole`): its tracks on every copper layer it spans are the run's seeds, its shapes there the moving anchors.
public struct RouteGraph: Sendable {
    /// Over this many tracks a window refuses: the engine recomputes the window's delta on every pointer step (the window itself is built once, at the first drag sample).
    public static let maxTracks = 2_000

    public struct Refusal: Error, Sendable, Equatable {
        /// Why, for the canvas banner.
        public var reason: String
    }

    /// The engine on the window: segment `i` is `tracks[i]` (slot order, as `footprint`). Fixed tracks are segments on their
    /// own anchors: grab only free ones (a seed).
    public let engine: TrackDrag
    public let tracks: [TrackID]
    /// Each engine anchor's primitive.
    public let anchors: [PrimitiveRef]
    private let rows: [Track]
    /// The via and pad seeds' rows: `drag` moves them by its offset.
    public let carried: [PrimitiveRef: LibraryPrimitive]

    /// The window of `seeds` (tracks, vias, pads) on `picker`'s board version. Refuses a seed that is not a live free track, via
    /// or pad (locked, a component's, a pour piece, a keep-out) and a window over `maxTracks`.
    public static func window(_ picker: PCBPicker, seeds: [PrimitiveRef]) throws(Refusal) -> RouteGraph {
        let board = picker.board, scene = picker.scene, columns = board.tracks.columns, h = columns.header
        let tables = PrimitiveKind.allCases.map { board.table($0) }
        func usable(_ r: PrimitiveRef) -> Bool {
            let t = tables[Int(r.kind.rawValue)], s = Int(r.slot)
            return t.isLive(s) && t.header.polygon[s] == .max && t.header.flags[s] & 0x0200 == 0
        }
        func fixed(_ s: Int) -> Bool { h.component[s] != .max || h.flags[s] & 0x0004 == 0 }
        func joins(_ r: PrimitiveRef, _ net: UInt32) -> Bool {
            let other = tables[Int(r.kind.rawValue)].header.net[Int(r.slot)]
            return other == net || other == .max || net == .max
        }
        for ref in seeds {
            let s = Int(ref.slot)
            guard [.tracks, .vias, .pads].contains(ref.kind) else { throw .init(reason: "A connected drag starts from a track, a via or a free pad.") }
            let h = tables[Int(ref.kind.rawValue)].header
            guard tables[Int(ref.kind.rawValue)].isLive(s) else { throw .init(reason: "The selection changed; select it again.") }
            if h.polygon[s] != .max { throw .init(reason: "This object is a piece of a polygon pour; it moves with its polygon.") }
            if h.flags[s] & 0x0200 != 0 { throw .init(reason: "Keep-out tracks do not drag connected; move them on their own.") }
            if h.component[s] != .max { throw .init(reason: "This object belongs to a component; move the component instead.") }
            if h.flags[s] & 0x0004 == 0 { throw .init(reason: "Locked objects cannot be moved; unlock them in Properties first.") }
        }
        var rows: [Int: Track] = [:], queue: [Int] = [], objects: Set<Int32> = []
        let reach = Int64(picker.slack.rounded(.up)) + 1
        /// `ref`'s copper shapes on `layer` (all of a fixed track's): those holding `q` (holes off, as `TrackDrag`) anchor.
        func anchor(_ ref: PrimitiveRef, on layer: PcbLayer, at q: ScenePoint?) -> Bool {
            var hit = false
            for i in picker.objects(of: ref) {
                var o = scene.objects[Int(i)]; o.holes = []
                guard o.layer.rawValue == layer.rawValue, ref.kind == .arcs || ref.kind == .tracks || (0x0100...0x0101).contains(layer.rawValue >> 16),
                      q.map({ SceneHit.near(o, $0, 0) && SceneHit.hits(o, at: $0, tolerance: 0) }) ?? true else { continue }
                objects.insert(i); hit = true
            }
            return hit
        }
        /// Takes track `s` in: a free one is walked, a fixed one is a segment on its own shapes (none drawn: left out).
        func include(_ s: Int) throws(Refusal) {
            guard rows[s] == nil else { return }
            let t = columns.row(at: s, document: board.document)
            if fixed(s) { if anchor(.init(.tracks, UInt32(s)), on: t.header.layer, at: nil) { rows[s] = t }; return }
            rows[s] = t; queue.append(s)
            if rows.count > maxTracks { throw .init(reason: "This run has more than \(maxTracks) tracks; drag a shorter run or move the tracks on their own.") }
        }
        /// `p` strictly inside `t`, within one tick of its centreline (`TrackDrag`'s T joint).
        func partway(_ p: SchematicPoint, _ t: Track) -> Bool {
            let ax = Double(t.startX), ay = Double(t.startY), bx = Double(t.endX) - ax, by = Double(t.endY) - ay
            let px = Double(p.x) - ax, py = Double(p.y) - ay, along = px * bx + py * by, span = bx * bx + by * by
            return along > 0 && along < span && abs(px * by - py * bx) <= span.squareRoot()
        }
        var carried: [PrimitiveRef: LibraryPrimitive] = [:]
        for ref in seeds {
            guard ref.kind != .tracks else { try include(Int(ref.slot)); continue }
            carried[ref] = BoardDelta.row(ref, in: board)
            // Each copper shape anchors (holes off), and the tracks with an end on it seed the run.
            let net = tables[Int(ref.kind.rawValue)].header.net[Int(ref.slot)]
            for i in picker.objects(of: ref) {
                var o = scene.objects[Int(i)]; o.holes = []
                guard let layer = o.layer.pcb, (0x0100...0x0101).contains(layer.rawValue >> 16) else { continue }
                objects.insert(i)
                let b = SceneHit.bounds(o.geometry)
                guard !b.isEmpty else { continue }
                var ending: [Int] = []
                picker.index.forEachCopper(on: layer, intersecting: .init(minX: Int64(b.minX.rounded(.down)), minY: Int64(b.minY.rounded(.down)),
                                                                          maxX: Int64(b.maxX.rounded(.up)), maxY: Int64(b.maxY.rounded(.up)))) { r in
                    guard r.kind == .tracks, usable(r), joins(r, net) else { return }
                    let t = columns.row(at: Int(r.slot), document: board.document)
                    let on = [ScenePoint(x: Double(t.startX), y: Double(t.startY)), ScenePoint(x: Double(t.endX), y: Double(t.endY))]
                    if on.contains(where: { SceneHit.near(o, $0, 0) && SceneHit.hits(o, at: $0, tolerance: 0) }) { ending.append(Int(r.slot)) }
                }
                for u in ending { try include(u) }
            }
        }
        var next = 0
        while next < queue.count {
            let s = queue[next], t = rows[s]!, layer = t.header.layer, net = h.net[s]; next += 1
            let ends = [SchematicPoint(x: t.startX, y: t.startY), SchematicPoint(x: t.endX, y: t.endY)]
            // Each end: its anchors, else the tracks ending there or that it meets partway (each walked in turn).
            for p in ends {
                let q = ScenePoint(x: Double(p.x), y: Double(p.y))
                var anchored = false, joined: [Int] = []
                picker.index.forEachCopper(on: layer, intersecting: .init(minX: p.x - reach, minY: p.y - reach, maxX: p.x + reach, maxY: p.y + reach)) { r in
                    guard usable(r), joins(r, net) else { return }
                    switch r.kind {
                    case .pads, .vias, .arcs: if anchor(r, on: layer, at: q) { anchored = true }
                    case .tracks where Int(r.slot) != s:
                        let u = Int(r.slot)
                        if fixed(u) { if anchor(r, on: layer, at: q) { anchored = true; joined.append(u) }; return }
                        let o = rows[u] ?? columns.row(at: u, document: board.document)
                        if SchematicPoint(x: o.startX, y: o.startY) == p || SchematicPoint(x: o.endX, y: o.endY) == p || partway(p, o) { joined.append(u) }
                    default: break
                    }
                }
                // An end on an anchor stays there: what else meets it there does not move with this run.
                for u in joined where !anchored || fixed(u) { try include(u) }
            }
            // Tracks with an end partway along this one (a T it carries or slides).
            let box = BoundingBox(minX: min(ends[0].x, ends[1].x) - 1, minY: min(ends[0].y, ends[1].y) - 1, maxX: max(ends[0].x, ends[1].x) + 1, maxY: max(ends[0].y, ends[1].y) + 1)
            var tees: [Int] = []
            picker.index.forEach(on: layer, intersecting: box) { r in
                guard r.kind == .tracks, Int(r.slot) != s, rows[Int(r.slot)] == nil, usable(r), joins(r, net) else { return }
                let o = columns.row(at: Int(r.slot), document: board.document)
                if partway(.init(x: o.startX, y: o.startY), t) || partway(.init(x: o.endX, y: o.endY), t) { tees.append(Int(r.slot)) }
            }
            for u in tees { try include(u) }
        }
        let slots = rows.keys.sorted()
        let segments = slots.map { s in rows[s].map { TrackDrag.Segment(.init(x: $0.startX, y: $0.startY), .init(x: $0.endX, y: $0.endY), layer: $0.header.layer.rawValue) }! }
        let shapes = objects.sorted()
        return RouteGraph(engine: TrackDrag(segments, anchors: shapes.map { scene.objects[Int($0)] }),
                          tracks: slots.map { TrackID(board.document, UInt32($0))! }, anchors: shapes.map { scene.objects[Int($0)].identity.pcb! },
                          rows: slots.map { rows[$0]! }, carried: carried)
    }

    /// The grab of a via or pad seed: all its copper shapes (one per layer it spans) move whole, so its tracks on every layer follow.
    public func whole(_ ref: PrimitiveRef) -> TrackDrag.Grab { .whole(segments: [], anchors: Set(anchors.indices.filter { anchors[$0] == ref })) }

    /// `TrackDrag.drag` on the window as a delta: each changed segment a changed row, each removed one removed, each added one
    /// a copy of its `like` row (width, layer, net, flags) with the new ends; the carried via or pad seeds moved by `delta`; the
    /// window's arcs (each one an end of the run is on) named as `anchors`.
    /// `turn` (DF-1195, a `.whole` grab): the engine turns the carried points `degrees` about `pivot` before the offset, and
    /// `carried` (the seeds as the caller turned them, by the same point rule) take the place of the seeds' rows.
    /// ponytail: every window arc is named, not only those whose joint this offset moves; a superset, at most the run's ends.
    public func drag(_ grab: TrackDrag.Grab, by delta: SchematicPoint, grid: Double = 1, diagonal: Bool = true,
                     turn: (degrees: Double, pivot: SchematicPoint, carried: [PrimitiveRef: LibraryPrimitive])? = nil) -> BoardDelta {
        let r = engine.drag(grab, by: delta, grid: grid, diagonal: diagonal, turn: turn.map { (degrees: $0.degrees, about: $0.pivot) })
        func ref(_ i: Int) -> PrimitiveRef { .init(.tracks, tracks[i].slot) }
        func row(_ i: Int, _ s: TrackDrag.Segment) -> LibraryPrimitive {
            var t = rows[i]; t.startX = s.start.x; t.startY = s.start.y; t.endX = s.end.x; t.endY = s.end.y; return .track(t)
        }
        var changed = Dictionary(uniqueKeysWithValues: r.changed.map { (ref($0.key), row($0.key, $0.value)) })
        for (ref, row) in turn?.carried ?? carried { changed[ref] = BoardDelta.moved(row, by: delta.x, delta.y) }
        return BoardDelta(changed: changed, added: r.added.map { .init(row($0.like, $0.segment), like: ref($0.like)) }, removed: Set(r.removed.map(ref)),
                          anchors: Set(anchors.filter { $0.kind == .arcs }))
    }
}
