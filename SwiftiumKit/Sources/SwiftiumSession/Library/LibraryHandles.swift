import Foundation
import SwiftiumDerived
import SwiftiumModel

/// Editing handles of one selected library object (editor-ux D6): line, polyline, Bezier and track vertices and endpoints;
/// region and polygon vertices; an arc's start, end and radius; rectangle, round rectangle, text frame and unrotated fill
/// corners and a round rectangle's corner radii; ellipse radii; on a sheet, note, sheet symbol and harness connector corners
/// (editor-ux H6). Pins, pads, vias and text have none (they move whole).
public enum LibraryHandles {
    /// Where the handles are, in the order `moved` numbers them.
    public static func points(_ value: LibraryPrimitive) -> [ScenePoint] {
        func s(_ x: Int64, _ y: Int64) -> ScenePoint { .init(x: Double(x), y: Double(y)) }
        func s(_ p: SchematicPoint) -> ScenePoint { s(p.x, p.y) }
        switch value {
        case let .track(t): return [s(t.startX, t.startY), s(t.endX, t.endY)]
        case let .arc(a):
            let c = s(a.centerX, a.centerY), r = Double(a.radius)
            return [a.startAngle, a.endAngle, middle(a.startAngle, a.endAngle)].map { SchematicCurves.ellipsePoint(center: c, radiusX: r, radiusY: r, degrees: $0) }
        case let .fill(f) where f.rotation.truncatingRemainder(dividingBy: 360) == 0: return corners(s(f.x1, f.y1), s(f.x2, f.y2))
        case let .region(_, _, outline, _): return outline.map(s)
        case let .node(n):
            let c = s(n.location)
            switch n.content {
            case let .path(points, _): return points.map(s)
            case let .rectangle(corner) where [.rectangle, .roundRectangle, .textFrame, .note, .sheetSymbol, .harnessConnector].contains(n.record):
                let box = corners(c, s(corner))
                guard n.record == .roundRectangle else { return box }
                // Where the corner is drawn: radii clamped to half the sides, as `SchematicCurves.roundedRectangle`.
                let (minX, maxY) = (box[0].x, box[2].y), (w, h) = (box[1].x - minX, maxY - box[0].y)
                return box + [.init(x: minX + min(max(0, Double(n[coordinate: "CORNERXRADIUS"])), w / 2), y: maxY),
                              .init(x: minX, y: maxY - min(max(0, Double(n[coordinate: "CORNERYRADIUS"])), h / 2))]
            case let .arc(rx, ry, start, end):
                let (x, y) = (Double(rx), Double(ry)), ends = [start, end].map { SchematicCurves.ellipsePoint(center: c, radiusX: x, radiusY: y, degrees: $0) }
                return ends + (rx == ry && n.record != .ellipticalArc ? [SchematicCurves.ellipsePoint(center: c, radiusX: x, radiusY: x, degrees: middle(start, end))]
                                                                     : [.init(x: c.x + x, y: c.y), .init(x: c.x, y: c.y + y)])
            case let .ellipse(rx, ry): return [.init(x: c.x + Double(rx), y: c.y), .init(x: c.x, y: c.y + Double(ry == 0 ? rx : ry))] // no Y: drawn round
            default: return []
            }
        default: return []
        }
    }

    public static func hit(_ value: LibraryPrimitive, at point: ScenePoint, reach: Double, stacking: Double = 0) -> (index: Int, stacked: [Int])? {
        let handles = points(value)
        let near = handles.indices.min { hypot(handles[$0].x - point.x, handles[$0].y - point.y) < hypot(handles[$1].x - point.x, handles[$1].y - point.y) }
        guard let index = near, hypot(handles[index].x - point.x, handles[index].y - point.y) <= reach else { return nil }
        let p = handles[index]
        return (index, stacking > 0 ? handles.indices.filter { hypot(handles[$0].x - p.x, handles[$0].y - p.y) < stacking } : [index])
    }

    /// `value` with handle `index` dragged to `p`; nil when the result has no radius. Boxes come out bottom-left to top-right.
    public static func moved(_ value: LibraryPrimitive, handle index: Int, to p: SchematicPoint) -> LibraryPrimitive? {
        guard points(value).indices.contains(index) else { return nil }
        func angle(from c: SchematicPoint) -> Double {
            let d = (atan2(Double(p.y) - Double(c.y), Double(p.x) - Double(c.x)) * 180 / .pi * 1000).rounded() / 1000
            return d < 0 ? d + 360 : d + 0
        }
        func distance(_ d: Double) -> Int64? { d.rounded() >= 1 && d < 1e15 ? Int64(d.rounded()) : nil }
        /// A box between two corners with its corner `index` (counterclockwise from the bottom left) at `p`: its bottom-left
        /// and top-right corners.
        func box(_ c: SchematicPoint, _ d: SchematicPoint) -> (SchematicPoint, SchematicPoint) {
            var (a, b) = (SchematicPoint(x: min(c.x, d.x), y: min(c.y, d.y)), SchematicPoint(x: max(c.x, d.x), y: max(c.y, d.y)))
            if index == 0 || index == 3 { a.x = p.x } else { b.x = p.x }
            if index < 2 { a.y = p.y } else { b.y = p.y }
            return (.init(x: min(a.x, b.x), y: min(a.y, b.y)), .init(x: max(a.x, b.x), y: max(a.y, b.y)))
        }
        switch value {
        case var .track(t):
            if index == 0 { (t.startX, t.startY) = (p.x, p.y) } else { (t.endX, t.endY) = (p.x, p.y) }
            return .track(t)
        case var .arc(a):
            let c = SchematicPoint(x: a.centerX, y: a.centerY)
            switch index {
            case 0: a.startAngle = angle(from: c)
            case 1: a.endAngle = angle(from: c)
            default: guard let r = distance(hypot(Double(p.x) - Double(c.x), Double(p.y) - Double(c.y))) else { return nil }; a.radius = r
            }
            return .arc(a)
        case var .fill(f):
            let (a, b) = box(.init(x: f.x1, y: f.y1), .init(x: f.x2, y: f.y2)); (f.x1, f.y1, f.x2, f.y2) = (a.x, a.y, b.x, b.y)
            return .fill(f)
        case .region(let header, let kind, var outline, let holes):
            outline[index] = p
            return .region(header: header, kind: kind, outline: outline, holes: holes)
        case var .node(n):
            let c = n.location
            switch n.content {
            case .path(var points, let closed):
                // A line's location is its first point (the writer requires it); other paths keep a location equal to it.
                if index == 0, n.location == points[0] { n.location = p }
                points[index] = p; n.content = .path(points, closed: closed)
            case let .rectangle(corner) where index >= 4:
                // A corner radius from the left edge (X, on the top edge) or the top edge (Y, on the left edge), 0 (square) to
                // half the side (the most that is drawn).
                let d = index == 4 ? Double(p.x) - Double(min(c.x, corner.x)) : Double(max(c.y, corner.y)) - Double(p.y)
                let half = (index == 4 ? Double(corner.x) - Double(c.x) : Double(corner.y) - Double(c.y)).magnitude / 2
                n[coordinate: index == 4 ? "CORNERXRADIUS" : "CORNERYRADIUS"] = Int64(min(max(0, d), half))
            case let .rectangle(corner):
                // Stored bottom-left to top-right after the edit, whichever corner came first; a sheet symbol or harness connector
                // from its top-left corner (its entries keep their distance from the top; `SheetInteraction` pulls those a smaller box leaves outside back in).
                let (a, b) = box(c, corner)
                if [.sheetSymbol, .harnessConnector].contains(n.record) { n.location = .init(x: a.x, y: b.y); n.content = .rectangle(.init(x: b.x, y: a.y)) }
                else { n.location = a; n.content = .rectangle(b) }
            case let .arc(rx, ry, start, end):
                switch index {
                case 0: n.content = .arc(radiusX: rx, radiusY: ry, start: angle(from: c), end: end)
                case 1: n.content = .arc(radiusX: rx, radiusY: ry, start: start, end: angle(from: c))
                case 2 where rx == ry && n.record != .ellipticalArc:
                    guard let r = distance(hypot(Double(p.x) - Double(c.x), Double(p.y) - Double(c.y))) else { return nil }
                    n.content = .arc(radiusX: r, radiusY: r, start: start, end: end)
                case 2: guard let r = distance(abs(Double(p.x) - Double(c.x))) else { return nil }; n.content = .arc(radiusX: r, radiusY: ry, start: start, end: end)
                default: guard let r = distance(abs(Double(p.y) - Double(c.y))) else { return nil }; n.content = .arc(radiusX: rx, radiusY: r, start: start, end: end)
                }
            case .ellipse(let rx, var ry):
                if ry == 0 { ry = rx } // no Y radius stored: drawn round, written as such
                guard let r = distance(abs(index == 0 ? Double(p.x) - Double(c.x) : Double(p.y) - Double(c.y))) else { return nil }
                n.content = index == 0 ? .ellipse(radiusX: r, radiusY: ry) : .ellipse(radiusX: rx, radiusY: r)
            default: return nil
            }
            return .node(n)
        default: return nil
        }
    }

    /// The angle halfway along an arc counterclockwise from `start` to `end` (equal: a whole turn).
    private static func middle(_ start: Double, _ end: Double) -> Double { SchematicCurves.sweep(start: start, end: end).map { $0.start + $0.sweep / 2 } ?? start }
    /// A box's corners counterclockwise from the bottom left.
    private static func corners(_ a: ScenePoint, _ b: ScenePoint) -> [ScenePoint] {
        let (minX, maxX, minY, maxY) = (min(a.x, b.x), max(a.x, b.x), min(a.y, b.y), max(a.y, b.y))
        return [.init(x: minX, y: minY), .init(x: maxX, y: minY), .init(x: maxX, y: maxY), .init(x: minX, y: maxY)]
    }
}
