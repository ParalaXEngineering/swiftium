import Foundation
import SwiftiumDerived
import SwiftiumModel

extension PcbEdit {
    /// Altium's Define Board Shape from Selected Objects: the selected tracks and arcs (any layer; other rows are ignored) chained
    /// end to end, each joint within `tolerance` ticks (1 mil), into one closed loop that becomes the board outline: one vertex per
    /// edge at the point it starts from (an arc edge keeps its centre, radius and stored angles), the first point repeated last,
    /// as Altium saves it. Refused when the rows do not form one closed loop.
    public static func boardShape(from refs: [PrimitiveRef], in board: Board, tolerance: Int64 = 10_000) throws(CommandError) -> PcbEdit {
        typealias Point = (x: Int64, y: Int64)
        var edges: [(a: Point, b: Point, arc: Arc?)] = []
        for ref in refs.sorted() {
            switch ref.kind {
            case .tracks:
                guard let id = TrackID(board.document, ref.slot), let t = board.tracks[id] else { continue }
                edges.append(((t.startX, t.startY), (t.endX, t.endY), nil))
            case .arcs:
                guard let id = ArcID(board.document, ref.slot), let a = board.arcs[id] else { continue }
                func end(_ degrees: Double) -> Point {
                    let r = degrees * .pi / 180
                    return (a.centerX + Int64((Double(a.radius) * cos(r)).rounded()), a.centerY + Int64((Double(a.radius) * sin(r)).rounded()))
                }
                edges.append((end(a.startAngle), end(a.endAngle), a))
            default: continue
            }
        }
        func near(_ p: Point, _ q: Point) -> Bool { abs(p.x - q.x) <= tolerance && abs(p.y - q.y) <= tolerance }
        // A lone full circle (its ends meet) becomes two half arcs, as two vertices.
        if edges.count == 1, var half = edges[0].arc, near(edges[0].a, edges[0].b) {
            let start = half.startAngle, mid = (start + 180).truncatingRemainder(dividingBy: 360)
            half.endAngle = mid
            var other = half; other.startAngle = mid; other.endAngle = start
            let far: Point = (2 * half.centerX - edges[0].a.x, 2 * half.centerY - edges[0].a.y)
            edges = [(edges[0].a, far, half), (far, edges[0].a, other)]
        }
        guard edges.count >= 2 else { throw .refused(reason: "Select the tracks and arcs that form the board shape (a closed loop).") }
        // ponytail: greedy walk, O(n^2) in the selected rows; a spatial index if outlines of thousands of rows come up.
        var left = edges, first = left.removeFirst(), vertices: [ShapeVertex] = [], end = first.b
        func vertex(_ start: Point, _ arc: Arc?) -> ShapeVertex {
            guard let arc else { return .init(x: start.x, y: start.y) }
            return .init(x: start.x, y: start.y, isArc: true, centerX: arc.centerX, centerY: arc.centerY, radius: arc.radius,
                         startAngle: arc.startAngle, endAngle: arc.endAngle)
        }
        vertices.append(vertex(first.a, first.arc))
        while !left.isEmpty {
            guard let i = left.firstIndex(where: { near($0.a, end) || near($0.b, end) }) else {
                throw .refused(reason: "The selected tracks and arcs do not form a closed loop: nothing joins the end at \(Self.mils(end)).")
            }
            let e = left.remove(at: i), forward = near(e.a, end)
            vertices.append(vertex(forward ? e.a : e.b, e.arc)); end = forward ? e.b : e.a
        }
        guard near(end, first.a) else {
            throw .refused(reason: "The selected tracks and arcs do not form a closed loop: the ends at \(Self.mils(first.a)) and \(Self.mils(end)) do not meet.")
        }
        vertices.append(.init(x: vertices[0].x, y: vertices[0].y))
        return .boardShape(vertices)
    }

    private static func mils(_ p: (x: Int64, y: Int64)) -> String { "(\(Double(p.x) / 10_000), \(Double(p.y) / 10_000)) mil" }
}
