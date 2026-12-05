import Foundation
import SwiftiumModel

/// Editor-ux G3: connected track drag, Altium's "Preserve Angle When Dragging" with obstacles ignored. Pure geometry on
/// segments, so the footprint, board and schematic wire editors share it (`diagonal` false: 90 degree connecting segments).
/// Built at grab (the joint graph); `drag` gives each pointer offset's result from the segments as they were.
public struct TrackDrag: Sendable {
    public struct Segment: Hashable, Sendable {
        public var start, end: SchematicPoint
        public var layer: UInt32
        public init(_ start: SchematicPoint, _ end: SchematicPoint, layer: UInt32) { self.start = start; self.end = end; self.layer = layer }
    }
    public enum Grab: Sendable {
        /// One segment: it moves across itself (fully when an end is free); its neighbours keep their direction.
        case segment(Int)
        /// The joint at a point on a layer: its segments keep their angles; two perpendicular tracks chamfer when diagonal.
        case corner(SchematicPoint, layer: UInt32)
        /// Segments and anchors moved whole (a pad or via drag, several objects); the segments attached to them follow, as does
        /// a listed segment with an end on an anchor that stays (that joint is fixed).
        case whole(segments: Set<Int>, anchors: Set<Int>)
    }
    public struct Added: Hashable, Sendable {
        public var segment: Segment
        /// The segment it joins, whose width, layer and net it copies.
        public var like: Int
    }
    public struct Result: Hashable, Sendable {
        /// The segments' new ends.
        public var changed: [Int: Segment] = [:]
        public var removed: Set<Int> = []
        public var added: [Added] = []
    }
    public let segments: [Segment]
    private struct Key: Hashable { var x, y: Int64; var layer: UInt32 }
    private struct End: Hashable { var segment: Int; var last: Bool }
    private let joints: [Key: [End]]
    /// Every anchor an end is on (none: no entry).
    private let anchorOf: [End: [Int]]
    /// Ends that meet another segment partway (a T, as a drag leaves them): that segment (ends off anchors), and each segment's such ends.
    private let onto: [End: Int], inside: [Int: [End]]

    /// The joint graph: segment ends at the same point on the same layer join; an end on an anchor (a scene's pad, via or arc,
    /// on the same layer: the builder puts a Multi-Layer pad or a via once on each copper layer it spans) joins it, else one
    /// within a tick of another segment partway joins that. Candidates come from 100 mil cells (anchors) and the schematic
    /// segment index (segments), so a sheet of thousands of wires builds in milliseconds (editor-ux I1).
    public init(_ segments: [Segment], anchors: [PCBSceneObject]) {
        self.segments = segments
        // Holes off: a track ends at a through-hole pad's centre.
        let anchors = anchors.map { var o = $0; o.holes = []; return o }
        let size = 1_000_000.0
        func cell(_ x: Double, _ y: Double) -> SIMD2<Int64> { .init(Int64((x / size).rounded(.down)), Int64((y / size).rounded(.down))) }
        var cells: [SIMD2<Int64>: [Int]] = [:], wide: [Int] = []
        for (k, o) in anchors.enumerated() {
            let b = SceneHit.bounds(o.geometry)
            guard !b.isEmpty, [b.minX, b.minY, b.maxX, b.maxY].allSatisfy({ abs($0) < 1e20 }) else { continue }
            let lo = cell(b.minX, b.minY), hi = cell(b.maxX, b.maxY)
            if (hi.x - lo.x + 1) * (hi.y - lo.y + 1) > 64 { wide.append(k); continue }
            for x in lo.x...hi.x { for y in lo.y...hi.y { cells[.init(x, y), default: []].append(k) } }
        }
        var joints: [Key: [End]] = [:], anchorOf: [End: [Int]] = [:], index = SchematicSegmentIndex()
        for (i, s) in segments.enumerated() {
            index.add([s.start, s.end], line: i)
            for last in [false, true] {
                let p = last ? s.end : s.start, end = End(segment: i, last: last)
                joints[Key(x: p.x, y: p.y, layer: s.layer), default: []].append(end)
                let q = ScenePoint(x: Double(p.x), y: Double(p.y))
                let on = ((cells[cell(q.x, q.y)] ?? []) + wide).filter { anchors[$0].layer.rawValue == s.layer && SceneHit.near(anchors[$0], q, 0) && SceneHit.hits(anchors[$0], at: q, tolerance: 0) }
                if !on.isEmpty { anchorOf[end] = on.sorted() }
            }
        }
        var onto: [End: Int] = [:], inside: [Int: [End]] = [:]
        for (i, s) in segments.enumerated() {
            for last in [false, true] {
                let p = last ? s.end : s.start, e = End(segment: i, last: last)
                var near: [Int] = []
                index.touching(p) { near.append($0) }
                guard let j = near.filter({ j in
                    let t = segments[j], ax = Double(t.start.x), ay = Double(t.start.y), bx = Double(t.end.x) - ax, by = Double(t.end.y) - ay
                    let px = Double(p.x) - ax, py = Double(p.y) - ay, along = px * bx + py * by, span = bx * bx + by * by
                    return j != i && t.layer == s.layer && along > 0 && along < span && abs(px * by - py * bx) <= span.squareRoot()
                }).min() else { continue }
                // One on an anchor stays joined there (its grab and joint are the anchor's) but still meets `j` partway.
                if anchorOf[e] == nil { onto[e] = j }; inside[j, default: []].append(e)
            }
        }
        self.joints = joints; self.anchorOf = anchorOf; self.onto = onto; self.inside = inside
    }
    /// What dragging segment `i`'s end handle (`last`: its end) grabs: on an anchor or partway along another segment the
    /// segment (that joint is fixed, or slides), where segments meet the corner, else nothing (a free end: the plain reshape).
    public func grab(end last: Bool, of i: Int) -> Grab? {
        let s = segments[i], p = last ? s.end : s.start, e = End(segment: i, last: last)
        if anchorOf[e] != nil || onto[e] != nil { return .segment(i) }
        return joints[Key(x: p.x, y: p.y, layer: s.layer)]!.count > 1 ? .corner(p, layer: s.layer) : nil
    }

    /// The corner of the one or two segments from `a` to `b` (a drag's connectors, the route head's corner modes; no Any Angle):
    /// `diagonal` is Altium's 45 degrees, the axis-aligned leg first and the 45 degree leg last; else 90 degrees, across then up.
    /// `swapped` puts the other leg first (Altium's Space while routing). Nil when one segment joins them (on one axis, or at
    /// exactly 45 degrees when diagonal).
    public static func corner(from a: SIMD2<Double>, to b: SIMD2<Double>, diagonal: Bool, swapped: Bool = false) -> SIMD2<Double>? {
        let e = b - a, c: SIMD2<Double>
        if diagonal {
            let m = min(abs(e.x), abs(e.y)), step = SIMD2(e.x < 0 ? -m : m, e.y < 0 ? -m : m)
            c = swapped ? a + step : b - step
        } else { c = swapped ? SIMD2(a.x, b.y) : SIMD2(b.x, a.y) }
        return c == a || c == b ? nil : c
    }

    /// The grabbed objects moved by `delta` (on the grid, but the pointer's own offset for a dragged segment, whose offset across
    /// itself, or each axis when an end is free, snaps to `grid`: snapping both would move a diagonal one off the pointer).
    /// `turn` (a `.whole` grab, DF-1195): every carried point (an end on a moving anchor or a segment carried whole) turns
    /// `degrees` counter-clockwise about `about` before the offset (`BoardDelta.turned`: exact at a quarter turn, else rounded to a
    /// tick); a follower with one carried end keeps its direction through the turned point, one carried whole turns with it.
    public func drag(_ grab: Grab, by delta: SchematicPoint, grid: Double = 1, diagonal: Bool = true, turn: (degrees: Double, about: SchematicPoint)? = nil) -> Result {
        typealias V = SIMD2<Double>
        func v(_ p: SchematicPoint) -> V { .init(Double(p.x), Double(p.y)) }
        func point(_ v: V) -> SchematicPoint { .init(x: Int64(min(max(v.x.rounded(), -9e18), 9e18)), y: Int64(min(max(v.y.rounded(), -9e18), 9e18))) }
        func cross(_ a: V, _ b: V) -> Double { a.x * b.y - a.y * b.x }
        func at(_ e: End) -> SchematicPoint { e.last ? segments[e.segment].end : segments[e.segment].start }
        func key(_ e: End) -> Key { let p = at(e); return .init(x: p.x, y: p.y, layer: segments[e.segment].layer) }
        func others(_ e: End) -> [End] { joints[key(e)]!.filter { $0.segment != e.segment } }
        let raw = v(delta), d: V
        if case .segment = grab, grid > 1 { d = (raw / grid).rounded(.toNearestOrAwayFromZero) * grid } else { d = raw }
        let degrees = turn.map { BoardDelta.normalised(degrees: $0.degrees) } ?? 0
        let pivot: SchematicPoint? = if case .whole = grab, let turn, degrees != 0 { turn.about } else { nil }
        let (cosine, sine) = degrees.truncatingRemainder(dividingBy: 90) == 0 ? [(1.0, 0.0), (0, 1), (-1, 0), (0, -1)][Int(degrees / 90)]
            : (cos(degrees * .pi / 180), sin(degrees * .pi / 180))
        /// Where a carried point (whole ticks) goes: turned, then offset.
        func carry(_ p: V) -> V {
            guard let pivot else { return p + d }
            let (x, y) = BoardDelta.turned(Int64(p.x), Int64(p.y), degrees: degrees, about: pivot)
            return V(Double(x), Double(y)) + d
        }
        var rigidKeys: Set<Key> = [], rigidSegments: Set<Int> = [], rigidAnchors: Set<Int> = [], followers: [Int] = [], listed: Set<Int> = []
        switch grab {
        case let .segment(i): followers = [i]
        case let .corner(p, layer):
            let k = Key(x: p.x, y: p.y, layer: layer); rigidKeys = [k]; followers = (joints[k] ?? []).map(\.segment)
        case let .whole(s, a):
            listed = s; rigidAnchors = a
            rigidSegments = s.filter { i in [false, true].allSatisfy { anchorOf[End(segment: i, last: $0)]?.allSatisfy(a.contains) ?? true } }
        }
        func free(_ e: End) -> Bool { anchorOf[e] == nil && onto[e] == nil && others(e).isEmpty }
        func rigid(_ e: End) -> Bool {
            rigidKeys.contains(key(e)) || anchorOf[e]?.allSatisfy(rigidAnchors.contains) == true || onto[e].map(rigidSegments.contains) == true
                || others(e).contains { rigidSegments.contains($0.segment) }
        }
        if case .whole = grab {
            followers = segments.indices.filter { i in
                !rigidSegments.contains(i) && (listed.contains(i) || [false, true].contains { rigid(End(segment: i, last: $0)) })
            }
        }
        let following = Set(followers)
        /// Each follower's moved line (a point on it, its direction and normal) and the offset of its free ends: fully when an
        /// end is free or both are carried, else across itself, snapped for a dragged segment. None when it has no length.
        /// Turned (`turned`): one carried whole turns (its ends `carry`); else it moves across itself by its carried end's shift
        /// (its middle's when none is).
        let lines = Dictionary(uniqueKeysWithValues: followers.compactMap { i -> (Int, (at: V, dir: V, normal: V, offset: V, turned: Bool))? in
            let s = segments[i], a = v(s.start), b = v(s.end), length = ((b - a) * (b - a)).sum().squareRoot()
            guard length > 0 else { return nil }
            let dir = (b - a) / length, normal = V(-dir.y, dir.x), ends = [End(segment: i, last: false), End(segment: i, last: true)]
            let whole = ends.contains(where: free) || ends.allSatisfy(rigid)
            if pivot != nil {
                if whole { let turned = V(dir.x * cosine - dir.y * sine, dir.x * sine + dir.y * cosine); return (i, (carry(a), turned, V(-turned.y, turned.x), d, true)) }
                let p = ends.first(where: rigid).map { v(at($0)) } ?? ((a + b) / 2).rounded(.toNearestOrAwayFromZero), offset = normal * ((carry(p) - p) * normal).sum()
                return (i, (a + offset, dir, normal, offset, false))
            }
            var across = (raw * normal).sum()
            if case .segment = grab, grid > 1 { across = (across / grid).rounded() * grid }
            let offset = whole ? d : normal * across
            return (i, (a + offset, dir, normal, offset, false))
        })
        var result = Result(), linked: Set<Key> = []
        func connector(_ a: V, _ b: V, like: Int, into r: inout Result) {
            if point(a) != point(b) { r.added.append(.init(segment: .init(point(a), point(b), layer: segments[like].layer), like: like)) }
        }
        /// Segments like `like`'s from `a` to `b`: straight, then 45 degrees (`diagonal`), else across then up (`corner`).
        func route(_ a: V, _ b: V, like: Int, into r: inout Result) {
            let corner = Self.corner(from: a, to: b, diagonal: diagonal) ?? b
            for (p, q) in [(a, corner), (corner, b)] { connector(p, q, like: like, into: &r) }
        }
        if diagonal, case let .corner(p, layer) = grab,
           let ends = joints[Key(x: p.x, y: p.y, layer: layer)], ends.count == 2, ends[0].segment != ends[1].segment,
           ends.allSatisfy({ anchorOf[$0] == nil && onto[$0] == nil }) {
            let q = v(p), far = ends.map { at(End(segment: $0.segment, last: !$0.last)) }, arms = far.map { v($0) - q }
            let lengths = arms.map { ($0 * $0).sum().squareRoot() }
            let x = (Int128(far[0].x) - Int128(p.x)).multipliedReportingOverflow(by: Int128(far[1].x) - Int128(p.x))
            let y = (Int128(far[0].y) - Int128(p.y)).multipliedReportingOverflow(by: Int128(far[1].y) - Int128(p.y))
            let dot = x.partialValue.addingReportingOverflow(y.partialValue)
            if lengths.allSatisfy({ $0 > 0 }), !x.overflow, !y.overflow, !dot.overflow, dot.partialValue == 0 {
                let directions = zip(arms, lengths).map { $0 / $1 }, shortest = lengths.min()!
                // DF-89: an arm keeps at least one mil or one grid step, else it is consumed (removed, the diagonal ending at its
                // far end, which stays); the cut never passes the shorter arm. ponytail: no sliding onto the next segment.
                let remainder = max(10_000, grid), projected = max(0, (d * (directions[0] + directions[1])).sum())
                var limit = shortest
                while true {
                    var cut = max(0, min(projected, limit))
                    if cut > 0, shortest - cut < remainder { cut = limit >= shortest ? shortest : max(0, shortest - remainder) }
                    let cuts = lengths.map { cut > 0 && $0 - cut < remainder ? $0 : cut }
                    let tips = (0..<2).map { cuts[$0] == lengths[$0] ? far[$0] : point(q + directions[$0] * cuts[$0]) }
                    let a = v(tips[0]), chord = v(tips[1]) - a
                    var r = Result(), carried: Set<Int> = [], stop: Double?
                    // A T joint the cut passes is carried along its own line onto the diagonal (its other end stays); one that
                    // cannot be (on an anchor, missing the diagonal, its track flipping or vanishing) stops the cut before it.
                    passed: for (k, e) in ends.enumerated() {
                        for joint in inside[e.segment] ?? [] {
                            let t = v(at(joint)), along = ((t - q) * (t - q)).sum().squareRoot()
                            guard along < cuts[k] else { continue }
                            let f = v(at(End(segment: joint.segment, last: !joint.last))), line = t - f, c = cross(line, chord)
                            // Parallel (c == 0) is checked before dividing: u, w and `to` stay finite for `point`.
                            guard anchorOf[joint] == nil, abs(c) > 1e-9 * (line * line).sum().squareRoot() * (chord * chord).sum().squareRoot()
                            else { stop = along; break passed }
                            let u = cross(a - f, chord) / c, w = cross(a - f, line) / c
                            guard u > 0, w > -1e-9, w < 1 + 1e-9 else { stop = along; break passed }
                            let to = point(f + line * u)
                            guard to != point(f), carried.insert(joint.segment).inserted else { stop = along; break passed }
                            var s = segments[joint.segment]
                            if joint.last { s.end = to } else { s.start = to }
                            r.changed[joint.segment] = s
                        }
                    }
                    // Strictly lower each time (a passed joint lies under `cut + remainder`), so the loop ends.
                    if let stop { limit = min(limit, stop - remainder); continue }
                    for (k, e) in ends.enumerated() {
                        var s = segments[e.segment]
                        if cuts[k] == lengths[k] { r.removed.insert(e.segment); continue }
                        if e.last { s.end = tips[k] } else { s.start = tips[k] }
                        if s != segments[e.segment] { r.changed[e.segment] = s }
                    }
                    connector(a, v(tips[1]), like: (ends.first { !r.removed.contains($0.segment) } ?? ends[0]).segment, into: &r)
                    return r
                }
            }
        }
        /// Follower `i` on its moved line; false when its connecting segments at 45 degrees leave it no length.
        func follow(_ i: Int, diagonal: Bool, into r: inout Result) -> Bool {
            let s = segments[i], a = v(s.start), b = v(s.end), ends = [End(segment: i, last: false), End(segment: i, last: true)]
            guard let (line, dir, normal, offset, turned) = lines[i] else {
                // No length: it moves whole, joined to what stays at its point (a pad, the segment it is on, a neighbour).
                let e = ends[0], stays = anchorOf[e].map { !$0.allSatisfy(rigidAnchors.contains) } == true
                    || onto[e].map { !following.contains($0) && !rigidSegments.contains($0) } == true
                    || others(e).contains { !following.contains($0.segment) && !rigidSegments.contains($0.segment) }
                if stays, linked.insert(key(e)).inserted { route(a, carry(a), like: i, into: &r) }
                r.changed[i] = .init(point(carry(a)), point(carry(b)), layer: s.layer); return true
            }
            /// A free end's place: carried (a turned follower carried whole), else on the moved line by its offset.
            func shifted(_ p: V) -> V { turned ? carry(p) : p + offset }
            var moved: [V] = [], candidates: [V] = [], inward = dir
            /// A segment from `q`, which stays, to the moved line: 45 degrees (towards `inward`), else 90.
            func connect(_ q: V) {
                let h = ((line - q) * normal).sum(), foot = q + normal * h
                guard abs(h) >= 0.5 else { candidates.append(foot); return }
                let to = diagonal ? foot + inward * abs(h) : foot
                candidates.append(to); r.added.append(.init(segment: .init(point(q), point(to), layer: s.layer), like: i))
            }
            /// The joint at `e`'s point: a fixed anchor connects; each neighbour slides along itself to the moved line.
            func join(_ e: End) {
                let q = v(at(e))
                if let anchors = anchorOf[e] { connect(anchors.allSatisfy(rigidAnchors.contains) ? carry(q) : q); return }
                if rigid(e) { connect(carry(q)); return }
                if let j = onto[e] {
                    // Partway along another segment: it slides along that one's line, moved when that one follows; along a
                    // parallel one (an overlap) it connects from its place there.
                    let t = segments[j], (p2, d2) = lines[j].map { ($0.at, $0.dir) } ?? (v(t.start), v(t.end) - v(t.start)), c = cross(dir, d2)
                    if abs(c) > 1e-6 * (d2 * d2).sum().squareRoot() { candidates.append(line + dir * (cross(p2 - line, d2) / c)) }
                    else { connect(p2 + d2 * (((q - p2) * d2).sum() / (d2 * d2).sum())) }
                }
                var connected = false
                for o in others(e) where !r.removed.contains(o.segment) { slide(o, &connected) }
            }
            /// Neighbour end `o` slides along its segment to the moved line; a parallel one connects (once a joint); one shrinking
            /// to nothing goes, the next in the chain taking its place.
            func slide(_ o: End, _ connected: inout Bool) {
                let q = v(at(o))
                if following.contains(o.segment) {
                    // Two followers meet where their moved lines cross (taken in one order, so both get the same point);
                    // parallel ones at the joint's foot on this line.
                    if let other = lines[o.segment] {
                        let (p1, d1, p2, d2) = i < o.segment ? (line, dir, other.at, other.dir) : (other.at, other.dir, line, dir), c = cross(d1, d2)
                        candidates.append(abs(c) > 1e-6 ? p1 + d1 * (cross(p2 - p1, d2) / c) : q + normal * ((line - q) * normal).sum())
                    }
                    return
                }
                let far = End(segment: o.segment, last: !o.last), toFar = v(at(far)) - q, span = (toFar * toFar).sum()
                let c = cross(toFar, dir), t = cross(line - q, dir) / c
                guard span > 0, abs(c) > 1e-6 * span.squareRoot(), t.isFinite, abs(t) < 1e12 else {
                    if !connected { connect(q); connected = true }; return
                }
                let x = q + toFar * t
                // Its far end is at 1, or on another follower's moved line: it goes when this end reaches or passes that.
                var farAt = 1.0
                if let f = others(far).lazy.compactMap({ $0.segment != i && following.contains($0.segment) ? lines[$0.segment] : nil }).first {
                    let cf = cross(toFar, f.dir); if abs(cf) > 1e-6 * span.squareRoot() { farAt = cross(f.at - q, f.dir) / cf }
                }
                if t >= farAt - 1e-9 {
                    r.removed.insert(o.segment); r.changed[o.segment] = nil
                    let before = candidates.count; join(far); if candidates.count == before { candidates.append(x) }
                } else {
                    var n = r.changed[o.segment] ?? segments[o.segment]
                    if o.last { n.end = point(x) } else { n.start = point(x) }
                    r.changed[o.segment] = n; candidates.append(x)
                }
            }
            for e in ends {
                let p = e.last ? b : a
                inward = e.last ? -dir : dir
                if rigid(e) { moved.append(carry(p)); continue }
                if free(e) { moved.append(shifted(p)); continue }
                candidates = []; join(e)
                // The outermost meeting point, so every neighbour still touches the follower (a joint whose neighbours do not
                // meet the moved line at one point joins it partway, a T the next drag keeps).
                moved.append(candidates.max { ($0 * inward).sum() > ($1 * inward).sum() } ?? shifted(p))
            }
            // Ends that meet it partway (a T, an overlap) join its moved line as a neighbour at an end does (editor-ux I5); a
            // meeting point beyond its moved ends lengthens it (what met that end then meets it partway), or a segment along it
            // reaches there from an end that moves with the grab.
            let overlaps = Set(ends.compactMap { onto[$0] })
            var seen: Set<Int> = []
            for o in inside[i] ?? [] where !following.contains(o.segment) && !r.removed.contains(o.segment) && !overlaps.contains(o.segment) && seen.insert(o.segment).inserted {
                inward = (((moved[0] + moved[1]) / 2 - v(at(o))) * dir).sum() < 0 ? -dir : dir
                candidates = []; var connected = false
                if let on = anchorOf[o] { connect(on.allSatisfy(rigidAnchors.contains) ? carry(v(at(o))) : v(at(o))) } else { slide(o, &connected) }
                for x in candidates {
                    let along = ((x - moved[0]) * dir).sum(), k = along < 0 ? 0 : 1
                    guard along < 0 || along > ((moved[1] - moved[0]) * dir).sum() else { continue }
                    if !rigid(ends[k]) { moved[k] = x } else { r.added.append(.init(segment: .init(point(moved[k]), point(x), layer: s.layer), like: i)) }
                }
            }
            r.changed[i] = .init(point(moved[0]), point(moved[1]), layer: s.layer)
            return ((moved[1] - moved[0]) * dir).sum() > 0
        }
        for i in followers.sorted() {
            var r = result
            if !follow(i, diagonal: diagonal, into: &r), diagonal { r = result; _ = follow(i, diagonal: false, into: &r) }
            result = r
        }
        for i in rigidSegments { let s = segments[i]; result.changed[i] = .init(point(carry(v(s.start))), point(carry(v(s.end))), layer: s.layer) }
        // An end on anchors of which only some move stays with those that stay, joined to the moved ones (editor-ux I5).
        for i in segments.indices where !rigidSegments.contains(i) {
            for e in [End(segment: i, last: false), End(segment: i, last: true)] {
                guard let on = anchorOf[e], on.contains(where: rigidAnchors.contains), !on.allSatisfy(rigidAnchors.contains), linked.insert(key(e)).inserted else { continue }
                route(v(at(e)), carry(v(at(e))), like: i, into: &result)
            }
        }
        // An end carried with its anchors off a segment it met partway, which stays, or left on them by one carried whole, is
        // joined back to it (where that point went).
        for (j, es) in inside where !following.contains(j) {
            let carried = rigidSegments.contains(j)
            for e in es where anchorOf[e].map({ $0.allSatisfy(rigidAnchors.contains) != carried }) == true && linked.insert(key(e)).inserted { route(v(at(e)), carry(v(at(e))), like: e.segment, into: &result) }
        }
        // A segment the drag shrank to nothing goes; one that had no length keeps it.
        for (i, s) in result.changed where s == segments[i] || s.start == s.end && segments[i].start != segments[i].end {
            result.changed[i] = nil; if s != segments[i] { result.removed.insert(i) }
        }
        // One connecting segment per joint, however many of its ends reach it (an overlap and its end's neighbour).
        var unique: Set<Segment> = []; result.added.removeAll { !unique.insert($0.segment).inserted }
        return result
    }
}

extension TrackDrag {
    /// `board`'s tracks (`tracks` in segment order) and its pads, vias and arcs as its scene draws them (`anchors`: each one's
    /// object): pads and vias per copper layer (not their mask and paste openings), arcs on their own layer, with offsets,
    /// removed lands and shapes, invalid ones left out.
    /// `scene`: the caller's current scene of `board` (default options), else one is built.
    public static func footprint(_ board: Board, scene: PCBScene? = nil) -> (drag: TrackDrag, tracks: [TrackID], anchors: [LibraryObjectID]) {
        let tracks = Array(board.tracks.ids)
        var anchors: [PCBSceneObject] = [], objects: [LibraryObjectID] = []
        for o in (scene ?? PCBScene(board)).objects {
            guard let ref = o.identity.pcb else { continue }
            let copper = (0x0100...0x0101).contains(o.layer.rawValue >> 16)
            let id: LibraryObjectID? = switch ref.kind {
            case .pads where copper: PadID(board.document, ref.slot).map(LibraryObjectID.pad)
            case .vias where copper: ViaID(board.document, ref.slot).map(LibraryObjectID.via)
            case .arcs: ArcID(board.document, ref.slot).map(LibraryObjectID.arc)
            default: nil
            }
            if let id { anchors.append(o); objects.append(id) }
        }
        let segments = tracks.map { id in board.tracks[id].map { Segment(.init(x: $0.startX, y: $0.startY), .init(x: $0.endX, y: $0.endY), layer: $0.header.layer.rawValue) }! }
        return (TrackDrag(segments, anchors: anchors), tracks, objects)
    }
}
