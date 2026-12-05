import Foundation
import SwiftiumDerived
import SwiftiumModel

/// A route head's corner mode (plan 3d, E2): Altium's interactive routing modes without Any Angle. The raw values are the CLI's
/// `--corner` spellings; Shift+Space cycles them in this order.
public enum RouteCorner: String, CaseIterable, Sendable {
    case diagonal = "45", diagonalArc = "45arc", orthogonal = "90", orthogonalArc = "90arc"
    /// 45 degree legs (else 90 degree ones).
    public var isDiagonal: Bool { self == .diagonal || self == .diagonalArc }
    /// The corner is a tangent arc.
    public var hasArc: Bool { self == .diagonalArc || self == .orthogonalArc }
    public var next: RouteCorner { Self.allCases[(Self.allCases.firstIndex(of: self)! + 1) % Self.allCases.count] }
}

// MARK: Route head (3d, batch E2)

extension BoardDelta {
    /// `TrackDrag.corner` (the drag's connector corner, the one corner function) on board points: the corner between `a` and `b`
    /// in `corner` mode, `swapped` the other leg first; nil when one segment joins them.
    public static func corner(from a: SchematicPoint, to b: SchematicPoint, _ corner: RouteCorner, swapped: Bool = false) -> SchematicPoint? {
        TrackDrag.corner(from: v(a), to: v(b), diagonal: corner.isDiagonal, swapped: swapped).map(point)
    }
    private static func v(_ p: SchematicPoint) -> SIMD2<Double> { .init(Double(p.x), Double(p.y)) }
    private static func point(_ v: SIMD2<Double>) -> SchematicPoint { .init(x: Int64(v.x.rounded()), y: Int64(v.y.rounded())) }

    /// The width a route segment takes on `layer` (E2 decision 4): the preferred width of the Width rule governing a free track
    /// of `net` there (`PcbRuleOracle.preferredWidth`), else `clicked` (the track the first click landed on, `copper(under:)`),
    /// else `template` (the Track tool's template: the last track placed, or the default 6 mil).
    public static func routeWidth(net: NetID?, layer: PcbLayer, oracle: PcbRuleOracle?, clicked: Int64?, template: Int64) -> Int64 {
        if let preferred = oracle?.preferredWidth(net: net, layer: layer), preferred >= 1 { return Int64(preferred.rounded()) }
        return clicked ?? template
    }

    /// The rows a route head places (E2) as one delta: over the clicked `points`, `layers[i]` the layer of the run leaving
    /// `points[i]` (a change between two clicks ends the run at that click, puts a via there and continues on the new layer; a
    /// change at the last click keeps its via), each pair of clicks joined by the one or two segments `corner` gives (`swapped`:
    /// the other leg first); an arc mode replaces the corner by a tangent arc of radius `radius` (default the larger of twice the
    /// run's width and 10 mil, shrunk to the shorter leg's tangent length; under a tick: a plain corner). `width(layer)` is each
    /// track's and arc's width (`routeWidth`). The via is `via`'s row (`placementTemplate(.via)` when nil) at the switch point,
    /// its span widened along `stack` (`Board.copperLayers`) to reach both layers when the template's does not. `net` goes on
    /// every row. The rows carry no `like`, as `placing`'s; equal consecutive points add nothing.
    public static func routing(points: [SchematicPoint], layers: [PcbLayer], corner: RouteCorner, swapped: Bool = false, radius: Int64? = nil,
                               width: (PcbLayer) -> Int64, via: LibraryPrimitive? = nil, stack: [PcbLayer], net: NetID? = nil) throws(CommandError) -> BoardDelta {
        guard points.count >= 2, layers.count >= points.count else { throw .invalidArgument("A route takes at least 2 points, each with its layer") }
        var rows: [LibraryPrimitive] = []
        do {
            func track(_ p: SchematicPoint, _ q: SchematicPoint, on layer: PcbLayer) throws {
                guard p != q, case var .track(t) = placementTemplate(.track) else { return }
                t.width = width(layer)
                rows += try LibraryPlacement.primitives(.track, points: [p, q], schematic: false, template: .track(t), layer: layer)
            }
            for i in 0 ..< points.count - 1 {
                let a = points[i], b = points[i + 1], layer = layers[i], w = width(layer)
                guard let c = Self.corner(from: a, to: b, corner, swapped: swapped) else { try track(a, b, on: layer); continue }
                if corner.hasArc, let arc = arc(a, c, b, radius: Double(radius ?? max(2 * w, 100_000))), case var .arc(row) = placementTemplate(.arc) {
                    row.width = w
                    try track(a, arc.start, on: layer)
                    rows += try LibraryPlacement.primitives(.arc, points: [arc.centre, arc.from, arc.to], schematic: false, template: .arc(row), layer: layer)
                    try track(arc.end, b, on: layer)
                } else { try track(a, c, on: layer); try track(c, b, on: layer) }
            }
            for k in 1 ..< points.count where layers[k] != layers[k - 1] {
                guard case var .via(row)? = try LibraryPlacement.primitives(.via, points: [points[k]], schematic: false, template: via ?? placementTemplate(.via)).first else {
                    throw CommandError.invalidArgument("The via template is not a via")
                }
                if let s = stack.firstIndex(of: row.startLayer), let e = stack.firstIndex(of: row.endLayer),
                   let f = stack.firstIndex(of: layers[k - 1]), let t = stack.firstIndex(of: layers[k]) {
                    (row.startLayer, row.endLayer) = (stack[min(s, e, f, t)], stack[max(s, e, f, t)])
                }
                rows.append(.via(row))
            }
        } catch let error as CommandError { throw error } catch { throw .invalidArgument(String(describing: error)) }
        return added(rows, net: net)
    }

    /// The tangent arc replacing corner `c` between legs `a`-`c` and `c`-`b`: where the legs now end (`start`, `end`), the arc's
    /// centre and its counterclockwise ends (`from`, `to`: the 3-point arc `LibraryPlacement.primitives` takes). Nil for a leg
    /// without length, a straight joint or a radius under a tick.
    private static func arc(_ a: SchematicPoint, _ c: SchematicPoint, _ b: SchematicPoint, radius: Double)
        -> (start: SchematicPoint, end: SchematicPoint, centre: SchematicPoint, from: SchematicPoint, to: SchematicPoint)? {
        let (pa, pc, pb) = (v(a), v(c), v(b)), l1 = pc - pa, l2 = pb - pc
        let n1 = (l1 * l1).sum().squareRoot(), n2 = (l2 * l2).sum().squareRoot()
        guard n1 > 0, n2 > 0 else { return nil }
        let u1 = l1 / n1, u2 = l2 / n2, cross = u1.x * u2.y - u1.y * u2.x
        let turn = atan2(abs(cross), (u1 * u2).sum())
        guard turn > 1e-9, turn < .pi - 1e-9 else { return nil }
        let tangent = tan(turn / 2), r = min(radius, min(n1, n2) / tangent)
        guard r >= 1 else { return nil }
        let t = r * tangent, start = pc - u1 * t, end = pc + u2 * t
        // The centre lies inside the turn: a left turn (positive cross) runs counterclockwise from start to end.
        let inward = cross > 0 ? SIMD2(-u1.y, u1.x) : SIMD2(u1.y, -u1.x), centre = start + inward * r
        return (point(start), point(end), point(centre), point(cross > 0 ? start : end), point(cross > 0 ? end : start))
    }
}
