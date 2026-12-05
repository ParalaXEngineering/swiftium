// Picking (E0.4): what lies under a point of a PCB or schematic scene, by the shapes the renderers draw, in scene units
// (ticks), as typed, document-qualified IDs. Shared by the app's canvases and the CLI `pick`/`inspect` verbs.
import CoreGraphics
import Foundation
import Synchronization
import SwiftiumGeometry
import SwiftiumModel

/// A selectable object of one open document: a PCB primitive, a whole PCB component, polygon pour or dimension (by its
/// `Dimensions6` record slot), or a schematic record.
public enum ObjectRef: Hashable, Sendable, CustomStringConvertible {
    case primitive(DocumentID, PrimitiveRef)
    case component(ComponentID)
    case polygon(PolygonID)
    case dimension(DimensionID)
    case schematic(SchematicNodeID)

    public var document: DocumentID {
        switch self {
        case let .primitive(document, _): document
        case let .component(id): id.document
        case let .polygon(id): id.document
        case let .dimension(id): id.document
        case let .schematic(id): id.document
        }
    }

    /// `Pad(5)`, `Component(2)`, `Polygon(0)`, `Dimension(3)`, `SchematicNode(17)`: the CLI's object ids (its file names the document).
    public var description: String {
        switch self {
        case let .primitive(_, ref): ref.description
        case let .component(id): id.description
        case let .polygon(id): id.description
        case let .dimension(id): id.description
        case let .schematic(id): id.description
        }
    }

    /// Parses `description` for an object of `document`; nil for anything else.
    public init?(_ text: String, document: DocumentID) {
        guard text.last == ")", let open = text.firstIndex(of: "("), let slot = UInt32(text[text.index(after: open)..<text.index(before: text.endIndex)]) else { return nil }
        let name = String(text[..<open])
        if let kind = PrimitiveKind.allCases.first(where: { PrimitiveRef($0, slot).description == text }) {
            self = .primitive(document, PrimitiveRef(kind, slot)); return
        }
        switch name {
        case "Component": guard let id = ComponentID(document, slot) else { return nil }; self = .component(id)
        case "Polygon": guard let id = PolygonID(document, slot) else { return nil }; self = .polygon(id)
        case "Dimension": guard let id = DimensionID(document, slot) else { return nil }; self = .dimension(id)
        case "SchematicNode": guard let id = SchematicNodeID(document, slot) else { return nil }; self = .schematic(id)
        default: return nil
        }
    }
}

/// A click's outcome, the same in schematic, library and PCB (editor-ux F5): every object at the spot (within the pick
/// tolerance) in chooser order, and the one the click selects at once. `direct` is, on sheets and symbols, the object whose
/// inked part under the point is painted front-most (`init(frontmost:)`: a parameter text over its part's body, a sheet
/// symbol over what lies behind it); on PCB and footprints the first inked object in chooser order (the current layer, then
/// smallest, so a pad beats the pour around it); or the only object. nil is a near miss, where `all` goes to the chooser when
/// it holds two or more. A double-click on a spot of two or more lists `all` in the chooser whatever `direct` is.
public struct PickSpot<Item> {
    public var all: [Item]
    public var direct: Item?
    /// `ranked`: the objects in chooser order, each with whether the point is on its ink.
    public init(_ ranked: [(item: Item, exact: Bool)]) {
        all = ranked.map(\.item)
        direct = ranked.count == 1 ? ranked[0].item : ranked.first(where: \.exact)?.item
    }
    /// `ranked`: the objects in chooser order, each with the paint order of its front-most part whose ink is under the point
    /// (nil: the point is on none of its ink).
    public init(frontmost ranked: [(item: Item, ink: Int?)]) {
        all = ranked.map(\.item)
        let inked = ranked.compactMap { r in r.ink.map { (r.item, $0) } }
        direct = ranked.count == 1 ? ranked[0].item : inked.max { $0.1 < $1.1 }?.0
    }
    /// The chooser of a single click: none when it selects at once or the spot holds one object or none.
    public var chooser: [Item] { direct == nil && all.count > 1 ? all : [] }
    /// The chooser of a double-click: the spot's objects when there are two or more.
    public var doubleClickChooser: [Item] { all.count > 1 ? all : [] }
}
extension PickSpot: Sendable where Item: Sendable {}

/// Exact hit geometry of scene objects: the outlines the renderers fill and stroke, in scene units.
public enum SceneHit {
    /// A pad or drill shape (Altium pad shape codes: 1 round, 3 octagonal, 9 rounded rectangle, 10 slot, else rectangle);
    /// nil for an angle outside the supported display range.
    public static func padPath(center: ScenePoint, size: ScenePoint, rotation: Double, shape: UInt8, cornerRadius: Double) -> CGPath? {
        guard let degrees = SceneAngle.rotation(rotation) else { return nil }
        var transform = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: degrees * .pi / 180)
        let rect = CGRect(x: -size.x / 2, y: -size.y / 2, width: size.x, height: size.y), round = min(size.x, size.y) / 2
        switch shape {
        case 1, 10: return CGPath(roundedRect: rect, cornerWidth: round, cornerHeight: round, transform: &transform)
        case 3:
            let p = CGMutablePath(), cut = min(size.x, size.y) / 4
            p.addLines(between: [CGPoint(x: rect.minX + cut, y: rect.minY), CGPoint(x: rect.maxX - cut, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY + cut),
                                 CGPoint(x: rect.maxX, y: rect.maxY - cut), CGPoint(x: rect.maxX - cut, y: rect.maxY), CGPoint(x: rect.minX + cut, y: rect.maxY),
                                 CGPoint(x: rect.minX, y: rect.maxY - cut), CGPoint(x: rect.minX, y: rect.minY + cut)], transform: transform)
            p.closeSubpath(); return p
        case 9: return CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: &transform)
        default: return CGPath(rect: rect, transform: &transform)
        }
    }

    /// A drill hole's shape (round, square or slot).
    static func holePath(_ hole: SceneHole) -> CGPath? {
        padPath(center: hole.center, size: hole.size, rotation: hole.rotation, shape: hole.shape == 1 ? 2 : (hole.shape == 2 ? 10 : 1), cornerRadius: 0)
    }

    /// World-space filled outline of one scene object; text uses its laid-out, clipped ink.
    public static func outline(_ geometry: SceneGeometry) -> CGPath {
        let path = CGMutablePath()
        switch geometry {
        case let .track(start, end, width):
            path.move(to: CGPoint(x: start.x, y: start.y)); path.addLine(to: CGPoint(x: end.x, y: end.y))
            return path.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 10)
        case let .arc(center, radius, start, end, width):
            guard let angles = SceneAngle.arc(start: start, end: end) else { break }
            path.addArc(center: CGPoint(x: center.x, y: center.y), radius: radius, startAngle: angles.start * .pi / 180, endAngle: angles.end * .pi / 180, clockwise: false)
            return path.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 10)
        case let .pad(center, size, rotation, shape, cornerRadius):
            if let pad = padPath(center: center, size: size, rotation: rotation, shape: shape, cornerRadius: cornerRadius) { return pad }
        case let .polygon(contours, _):
            for contour in contours where !contour.isEmpty {
                path.addLines(between: contour.map { CGPoint(x: $0.x, y: $0.y) }); path.closeSubpath()
            }
            return path
        case let .text(text): return text.hitPath()
        case .image: break
        }
        var b = SceneBounds.empty
        for p in geometry.boundsCorners { b.include(p) }
        return b.isEmpty ? path : CGPath(rect: CGRect(x: b.minX, y: b.minY, width: b.width, height: b.height), transform: nil)
    }

    /// Whether a point is on an object's shape within `tolerance`; a drill hole is off it. Tracks, arcs and polygons by today's
    /// Double test where its distance lies outside the kernel's band of the hit boundary (`clearHits`); inside that band, and for
    /// pads always, on the kernel (`decide`, batch B2), then the Double test (`approximateHits`) where the kernel cannot tell;
    /// text by its path, images by their bounds.
    public static func hits(_ object: PCBSceneObject, at p: ScenePoint, tolerance t: Double) -> Bool {
        hits(object, at: p, tolerance: t, alwaysKernel: false)
    }

    /// `alwaysKernel`: the B2 path for every shape, without `clearHits` (the test that proves the band rule keeps every hit).
    static func hits(_ object: PCBSceneObject, at p: ScenePoint, tolerance t: Double, alwaysKernel: Bool) -> Bool {
        guard !inHole(object, at: p) else { return false }
        if case .text = object.geometry, !near(object, p, t) { return false }
        if !alwaysKernel, let hit = clearHits(object.geometry, at: p, tolerance: t) { return hit }
        // `need` one tick above the tolerance: the Double test hits at a gap of exactly t, the kernel is clear at a gap of need.
        if t >= 0, t < 0x1p29, let hit = decide(object.geometry, against: probe(p), need: Int64(t) + 1, reach: t, region: SceneBounds(minX: p.x, minY: p.y, maxX: p.x, maxY: p.y), strokes: false) {
            return hit
        }
        return approximateHits(object.geometry, at: p, tolerance: t)
    }

    /// Today's Double test for a track, an arc or a polygon when its distance lies farther than the kernel's band from the hit
    /// boundary (a gap of t); nil inside the band and for pads, text and images. There `decide` can only agree: it never answers
    /// wrong, and these Double distances are exact far below a tick, so it runs only inside the band. The band is what `decide`
    /// budgets for a point: the probe's tick, two ticks of rounding (`Ticks.error`), the tick `need` stands above t, and an arc's
    /// chord error (`chords`: a sagitta of at most 100 ticks, more at its 4096-chord cap, rounded up plus one). No CG slack: no
    /// path is read here.
    static func clearHits(_ geometry: SceneGeometry, at p: ScenePoint, tolerance t: Double) -> Bool? {
        var band = 4.0, d: Double, limit: Double
        switch geometry {
        case let .track(a, b, width): d = distance(p, a, b); limit = width / 2 + t
        case let .arc(c, radius, start, end, width):
            guard let angles = SceneAngle.arc(start: start, end: end) else { return false }
            d = arcDistance(p, c, radius, angles); limit = width / 2 + t
            // The chord's half-angle at the cap; 1 - cos h <= h^2 / 2. Radius plus one for its rounding.
            let h = (angles.end - angles.start) * .pi / 180 / 8192
            band += max(100, (radius + 1) * h * h / 2) + 2
        case let .polygon(contours, _):
            // The hit boundary is the edges grown by t: near an edge (inside or out) the kernel decides.
            let (inside, edge) = polygonDistance(p, contours)
            guard abs(edge - t) > band else { return nil }
            return inside || (t > 0 && edge <= t)
        case .pad, .text, .image: return nil
        }
        return abs(d - limit) > band ? d <= limit : nil
    }

    /// Today's Double test of `hits` (before B2), the fallback inside the kernel's band: tracks, arcs and polygons by distance (no
    /// path is built: pours have thousands of vertices), pads and text by their path, images by their bounds.
    static func approximateHits(_ geometry: SceneGeometry, at p: ScenePoint, tolerance t: Double) -> Bool {
        switch geometry {
        case let .track(a, b, width): return distance(p, a, b) <= width / 2 + t
        case let .arc(c, radius, start, end, width):
            guard let angles = SceneAngle.arc(start: start, end: end) else { return false }
            return arcDistance(p, c, radius, angles) <= width / 2 + t
        case let .polygon(contours, _):
            let (inside, edge) = polygonDistance(p, contours)
            return inside || (t > 0 && edge <= t)
        case .pad, .text, .image:
            let shape = outline(geometry), point = CGPoint(x: p.x, y: p.y)
            return shape.contains(point, using: .evenOdd)
                || (t > 0 && shape.copy(strokingWithWidth: 2 * t, lineCap: .round, lineJoin: .round, miterLimit: 10).contains(point))
        }
    }

    /// Rectangle selection follows the filled/stroked geometry, including holes, rather than just overlapping bounds.
    public static func intersects(_ object: PCBSceneObject, rectangle: SceneBounds, enclosing: Bool) -> Bool {
        guard !rectangle.isEmpty else { return false }
        let bounds = bounds(object.geometry)
        guard !bounds.isEmpty else { return false }
        let box = CGRect(x: rectangle.minX, y: rectangle.minY, width: rectangle.width, height: rectangle.height)
        let objectBox = CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height)
        if enclosing { return box.contains(objectBox) }
        guard bounds.minX <= rectangle.maxX, rectangle.minX <= bounds.maxX, bounds.minY <= rectangle.maxY, rectangle.minY <= bounds.maxY else { return false }
        // The kernel touch (need 0, touching included) stands for the Double test's 0.001-tick slack; inside the band, that test.
        // ponytail: crossing allows 0.001 tick for boundary-only contact; this tolerance never scales with zoom.
        guard decide(object.geometry, against: probe(rectangle), need: 0, reach: 0, region: rectangle, strokes: true)
                ?? outline(object.geometry).intersects(CGPath(rect: box.insetBy(dx: -0.001, dy: -0.001), transform: nil), using: .evenOdd) else { return false }
        // A rectangle wholly inside a drill does not touch drawn copper.
        let corners = [ScenePoint(x: box.minX, y: box.minY), ScenePoint(x: box.maxX, y: box.minY), ScenePoint(x: box.maxX, y: box.maxY), ScenePoint(x: box.minX, y: box.maxY)]
        return !object.holes.contains { hole in corners.allSatisfy { contains(hole, $0) } }
    }

    /// The kernel's answer (`SwiftiumGeometry.relation`) for an object against a probe in whole ticks: true when they share area,
    /// false when they are at least `need` apart; nil inside the band and for text, images and shapes it does not model, where the
    /// Double test decides. The band: one tick per shape once a coordinate was rounded, one more once a radius was rounded up (as
    /// `PcbRuleCheck.Outline.tickError`), the probe's own tick, the arc chords' sagitta (in the kernel), and the slack of CG's Bezier
    /// curves where the Double test reads a `CGPath`: pads and holes always, tracks and arcs when `strokes` (rectangle crossing
    /// fills their stroked outline), within 0.1 % of the curve radius plus `reach` (the tolerance CG strokes a pad's path with).
    /// `region` is the probe's area: polygon rings whose box is farther from it than `need` plus the band take no part (they
    /// neither contain a point of it nor come near), and none left is a miss without a shape.
    static func decide(_ geometry: SceneGeometry, against probe: SwiftiumGeometry.Shape, need: Int64, reach: Double, region: SceneBounds, strokes: Bool) -> Bool? {
        var ticks = Ticks(), shape: SwiftiumGeometry.Shape
        /// CG's curve slack for a curve of radius `r`, in ticks.
        func curves(_ r: Double) -> Int64 { Int64(exactly: (1e-3 * (r + reach)).rounded(.up)).map { $0 &+ 1 } ?? 1 << 62 }
        switch geometry {
        case let .track(a, b, width):
            shape = .init(.segment(ticks.point(a), ticks.point(b)), radius: ticks.radius(width / 2))
            if strokes { shape.error = curves(width / 2) }
        case let .arc(c, r, start, end, width):
            guard let angles = SceneAngle.arc(start: start, end: end), angles.end > angles.start else { return nil }
            shape = .init(.arc(center: ticks.point(c), radius: ticks.value(r), startDegrees: angles.start, endDegrees: angles.end), radius: ticks.radius(width / 2))
            if strokes { shape.error = curves(r + width / 2) }
        case let .pad(c, size, rotation, kind, corner):
            guard let pad = padCore(c, size, rotation, kind, corner, &ticks) else { return nil }
            shape = .init(pad.core, radius: pad.radius, error: curves(max(size.x, size.y) / 2))
        case let .polygon(contours, _):
            let margin = Double(need) + 4
            var rings: [[P64]] = []
            // CG fills no area for a ring under three points (crossing skips it); the point test measures its edges (keeps it).
            // ponytail: a collinear ring of three or more points has edges the kernel meets but no area for CG; no scene builds one.
            for contour in contours where contour.count >= (strokes ? 3 : 1) {
                var b = SceneBounds.empty
                for p in contour { b.include(p) }
                if b.minX - margin <= region.maxX, region.minX <= b.maxX + margin, b.minY - margin <= region.maxY, region.minY <= b.maxY + margin {
                    rings.append(contour.map { ticks.point($0) })
                }
            }
            guard !rings.isEmpty else { return false }
            shape = .init(.polygon(rings: rings, nonZero: false))
        case .text, .image: return nil
        }
        shape.error = shape.error &+ ticks.error
        switch SwiftiumGeometry.relation(probe, shape, need: need) {
        case .overlap: return true
        case .clear: return false
        case .closer, .uncertain: return nil
        }
    }

    /// A pad as `padPath` draws it: a round or slot pad is a segment along its long axis swept by half its short side, a rounded
    /// rectangle its inset rectangle swept by the corner radius, a rectangle or octagon its corners; nil where `padPath` builds no
    /// path or CG would refuse the corner radius.
    private static func padCore(_ c: ScenePoint, _ size: ScenePoint, _ rotation: Double, _ kind: UInt8, _ corner: Double, _ ticks: inout Ticks) -> (core: SwiftiumGeometry.Shape.Core, radius: Int64)? {
        guard let degrees = SceneAngle.rotation(rotation), size.x > 0, size.y > 0 else { return nil }
        let a = degrees * .pi / 180, cs = cos(a), sn = sin(a), hx = size.x / 2, hy = size.y / 2, small = min(hx, hy)
        func at(_ x: Double, _ y: Double) -> P64 { ticks.point(ScenePoint(x: c.x + x * cs - y * sn, y: c.y + x * sn + y * cs)) }
        switch kind {
        case 1, 10: return (.segment(at(small - hx, small - hy), at(hx - small, hy - small)), ticks.radius(small))
        case 3:
            let cut = small / 2
            return (.convex([at(-hx + cut, -hy), at(hx - cut, -hy), at(hx, -hy + cut), at(hx, hy - cut), at(hx - cut, hy), at(-hx + cut, hy), at(-hx, hy - cut), at(-hx, -hy + cut)]), 0)
        case 9:
            guard corner >= 0, corner <= small else { return nil }
            let x = hx - corner, y = hy - corner
            return (.convex([at(-x, -y), at(x, -y), at(x, y), at(-x, y)]), ticks.radius(corner))
        default: return (.convex([at(-hx, -hy), at(hx, -hy), at(hx, hy), at(-hx, hy)]), 0)
        }
    }

    /// A click as a kernel point. ponytail: one tick of error even on a whole-tick click, so a point on a boundary always goes to
    /// the Double test (its `<=` and CG's boundary rule) rather than to a kernel touch.
    static func probe(_ p: ScenePoint) -> SwiftiumGeometry.Shape {
        var ticks = Ticks()
        let q = ticks.point(p)
        return .init(.segment(q, q), error: 1)
    }

    /// A selection rectangle as a kernel convex shape.
    static func probe(_ r: SceneBounds) -> SwiftiumGeometry.Shape {
        var ticks = Ticks()
        let ring = [ticks.point(.init(x: r.minX, y: r.minY)), ticks.point(.init(x: r.maxX, y: r.minY)), ticks.point(.init(x: r.maxX, y: r.maxY)), ticks.point(.init(x: r.minX, y: r.maxY))]
        return .init(.convex(ring), error: ticks.error)
    }

    /// Scene Doubles as whole ticks, with the error their rounding adds: one tick once a coordinate was rounded, one more once a
    /// radius was rounded up. A value beyond Int64 lands on 2^62, which the kernel answers `.uncertain`.
    private struct Ticks {
        var rounded = false, roundedUp = false
        var error: Int64 { (rounded ? 1 : 0) + (roundedUp ? 1 : 0) }
        mutating func value(_ v: Double) -> Int64 {
            let r = v.rounded()
            if r != v { rounded = true }
            return Int64(exactly: r) ?? (v > 0 ? 1 << 62 : -(1 << 62))
        }
        mutating func point(_ p: ScenePoint) -> P64 { P64(value(p.x), value(p.y)) }
        mutating func radius(_ v: Double) -> Int64 {
            let r = v.rounded(.up)
            if r != v { roundedUp = true }
            return Int64(exactly: r) ?? 1 << 62
        }
    }

    /// Distance from `p` to the segment `a`-`b`.
    static func distance(_ p: ScenePoint, _ a: ScenePoint, _ b: ScenePoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y, length = dx * dx + dy * dy
        let u = length == 0 ? 0 : max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / length))
        return hypot(p.x - a.x - u * dx, p.y - a.y - u * dy)
    }

    /// Distance from `p` to an arc's center line: radial on its sweep, to the nearer end off it (the round caps).
    static func arcDistance(_ p: ScenePoint, _ c: ScenePoint, _ radius: Double, _ angles: (start: Double, end: Double)) -> Double {
        var angle = atan2(p.y - c.y, p.x - c.x) * 180 / .pi
        while angle < angles.start { angle += 360 }
        while angle >= angles.start + 360 { angle -= 360 }
        if angle <= angles.end { return abs(hypot(p.x - c.x, p.y - c.y) - radius) }
        func at(_ degrees: Double) -> ScenePoint { .init(x: c.x + radius * cos(degrees * .pi / 180), y: c.y + radius * sin(degrees * .pi / 180)) }
        return min(distance(p, at(angles.start), at(angles.start)), distance(p, at(angles.end), at(angles.end)))
    }

    /// Whether `p` is inside the contours (even-odd over every contour, holes included) and its distance to the nearest edge.
    static func polygonDistance(_ p: ScenePoint, _ contours: [[ScenePoint]]) -> (inside: Bool, edge: Double) {
        var inside = false, edge = Double.infinity
        for contour in contours where !contour.isEmpty {
            var j = contour.count - 1
            for i in contour.indices {
                let a = contour[i], b = contour[j]
                if (a.y > p.y) != (b.y > p.y), p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x { inside.toggle() }
                edge = min(edge, distance(p, b, a))
                j = i
            }
        }
        return (inside, edge)
    }

    /// Whether a point is inside one of an object's drill holes.
    public static func inHole(_ object: PCBSceneObject, at point: ScenePoint) -> Bool {
        object.holes.contains { contains($0, point) }
    }

    /// Whether a point lies in a drill hole: on the kernel, inside its band by the hole's path.
    static func contains(_ hole: SceneHole, _ point: ScenePoint) -> Bool {
        let pad = SceneGeometry.pad(center: hole.center, size: hole.size, rotation: hole.rotation, shape: hole.shape == 1 ? 2 : (hole.shape == 2 ? 10 : 1), cornerRadius: 0)
        return decide(pad, against: probe(point), need: 0, reach: 0, region: SceneBounds(minX: point.x, minY: point.y, maxX: point.x, maxY: point.y), strokes: false)
            ?? (holePath(hole)?.contains(CGPoint(x: point.x, y: point.y)) == true)
    }

    /// Whether a point is on one of these scene objects (by index) on a shown layer, by shape; inside any of their drill holes it
    /// is not (a drill is empty on every layer: mask and paste openings over it carry no hole of their own). Multi-Layer objects
    /// skip the `multiLayerHidden` layers instead (default `hidden`).
    public static func hitsAny(_ scene: PCBScene, _ indices: [Int], hidden: Set<PcbLayer>, multiLayerHidden: Set<PcbLayer>? = nil, at point: ScenePoint, tolerance: Double) -> Bool {
        if indices.contains(where: { inHole(scene.objects[$0], at: point) }) { return false }
        return indices.contains { i in
            let object = scene.objects[i]
            if let layer = object.layer.pcb, (object.multiLayer ? multiLayerHidden ?? hidden : hidden).contains(layer) { return false }
            return near(object, point, tolerance) && hits(object, at: point, tolerance: tolerance)
        }
    }

    /// Whether the object's bounds grown by `tolerance` contain the point.
    static func near(_ object: PCBSceneObject, _ point: ScenePoint, _ tolerance: Double) -> Bool {
        let b: SceneBounds
        if case let .text(text) = object.geometry { b = text.hitBounds() }
        else { b = bounds(object.geometry) }
        return !b.isEmpty && b.minX - tolerance <= point.x && point.x <= b.maxX + tolerance && b.minY - tolerance <= point.y && point.y <= b.maxY + tolerance
    }

    static func bounds(_ geometry: SceneGeometry) -> SceneBounds {
        if case let .text(text) = geometry {
            let box = text.hitPath().boundingBoxOfPath
            return box.isNull ? .empty : .init(minX: box.minX, minY: box.minY, maxX: box.maxX, maxY: box.maxY)
        }
        var b = SceneBounds.empty
        geometry.include(into: &b)
        return b
    }
}

/// Picking on one PCB version: candidates from the board's `SpatialIndex`, then the exact shapes of their scene objects.
/// Rules: only shown layers; objects the scene does not draw (hidden designators and comments) are never picked; inside a
/// drill hole only the drilled pad or via keeps its copper on the layers the drill spans (a blind via leaves deeper copper);
/// a component is picked
/// inside its footprint (the union bounds of its shown non-text objects) or on its net-less non-pad objects (text included),
/// which never list on their own; a polygon pour lists once for all its pieces. Order: smallest bounds first (a pad before
/// the pour around it), equal ones topmost in painter order first. Points are board coordinates: a flipped (bottom) view maps
/// its clicks through `PCBViewState.worldPoint`, and flipping does not change the painter order.
public struct PCBPicker: Sendable {
    public let scene: PCBScene
    public let board: Board
    public let index: SpatialIndex
    /// Scene objects of each primitive: `order[bases[kind] + starts[kind][slot]..<bases[kind] + starts[kind][slot + 1]]`.
    private let starts: [[Int32]]
    private let bases: [Int]
    private let order: [Int32]
    /// How far any scene object reaches beyond its index box (mask and paste openings), added to every index query.
    let slack: Double
    /// Each component's footprint on each layer: the union bounds of its non-text scene objects there.
    let footprints: [(component: UInt32, layer: PcbLayer, bounds: SceneBounds)]
    /// Copper layers, which a drill hole empties and a selected component highlights.
    public let copper: Set<PcbLayer>
    /// Each kind's header columns (layer, net, component, polygon by slot).
    private let headers: [HeaderColumns]
    /// Each component's and each pour's rows, so a selection's shapes and overlay visit only their objects (DF-811).
    private let componentRows: OwnerRows, polygonRows: OwnerRows
    /// Copper layers by their position in the layer stack.
    private let stackPositions: [PcbLayer: Int]
    /// The selection bar's board-wide facts (`ObjectInfo.pcb`), each a scan of every primitive, so made once per version: the
    /// layer menus (`Board.layerChoices`, plain and pad) and each pour's live piece count.
    public let layerChoices: (plain: [PcbLayer], pad: [PcbLayer])
    public let polygonPieces: [UInt32: Int]

    /// One pick chooser entry: the object, its title (`Pad U6-1 · GND · L1`), its effective net (a pour piece's polygon net) and
    /// whether the point lies on its drawn ink (`exact`: a shape hit at zero tolerance, a drill, a component's own artwork; a
    /// component's footprint box or an unpoured polygon's inside is not ink).
    public struct Candidate: Sendable, Equatable {
        public var object: ObjectRef
        public var title: String
        public var net: NetID?
        public var exact = false
    }

    /// `scene`, `board` and `index` of the same board version. `reusing`: the picker of an earlier version of the board, whose
    /// board-wide facts (layer menus, pour pieces, copper layers; footprints and opening slack when only texts changed or the
    /// changed shapes only grow) are
    /// kept when that version's changes cannot alter them: the result equals a fresh build either way.
    public init(scene: PCBScene, board: Board, index: SpatialIndex, reusing previous: PCBPicker? = nil) {
        precondition(scene.document == board.document && index.document == board.document, "picker inputs of different documents")
        self.scene = scene; self.board = board; self.index = index
        let headers = PrimitiveKind.allCases.map { board.table($0).header }
        self.headers = headers
        // The owner rows (two counting sorts over every row, ~7 ms on the large board) are the previous picker's when the owner
        // counts and every table's component and polygon columns are equal (shared pages compare by identity): a fresh build reads
        // nothing else, dead rows included.
        if let previous, previous.board.document == board.document, previous.board.components.slotCount == board.components.slotCount,
           previous.board.polygons.slotCount == board.polygons.slotCount,
           zip(previous.headers, headers).allSatisfy({ $0.component == $1.component && $0.polygon == $1.polygon }) {
            componentRows = previous.componentRows; polygonRows = previous.polygonRows
        } else {
            componentRows = OwnerRows(headers.map(\.component), owners: board.components.slotCount)
            polygonRows = OwnerRows(headers.map(\.polygon), owners: board.polygons.slotCount)
        }
        // Rows changed in place, each keeping its layer and pour, and rows added or removed on a layer the menus list anyway (an
        // added row's layer is in the plain menu already; a removed row's layer still has an entry in the index): the layer menus
        // are the same, and the pour pieces are the previous counts with the added and removed pieces (a polygon edit, a repour).
        var kept: PCBPicker?, changes: [PrimitiveKind: SlotChanges] = [:]
        if let previous, previous.board.document == board.document, sameRows(previous.board.layers, board.layers),
           let changed = board.changedSlots(from: previous.board),
           changed.allSatisfy({ kind, slots in
               let old = previous.headers[Int(kind.rawValue)], new = headers[Int(kind.rawValue)]
               return slots.changed.allSatisfy { old.layer[$0] == new.layer[$0] && old.polygon[$0] == new.polygon[$0] }
                   && slots.added.allSatisfy { previous.layerChoices.plain.contains(new.layer[$0]) }
                   && slots.removed.allSatisfy { index.layers.contains(old.layer[$0]) }
           }) { kept = previous; changes = changed }
        // Else the layer menus and pour pieces (each a scan of every primitive) on other threads while the objects are indexed.
        var facts: ClaimedJobs?
        nonisolated(unsafe) var plainChoices: [PcbLayer] = [], padChoices: [PcbLayer] = [], pieces: [UInt32: Int] = [:]
        if let kept {
            copper = kept.copper; stackPositions = kept.stackPositions
            plainChoices = kept.layerChoices.plain; padChoices = kept.layerChoices.pad; pieces = kept.polygonPieces
            for (kind, slots) in changes {
                let old = kept.headers[Int(kind.rawValue)].polygon, new = headers[Int(kind.rawValue)].polygon
                for s in slots.removed where old[s] != .max { pieces[old[s], default: 0] -= 1; if pieces[old[s]]! <= 0 { pieces[old[s]] = nil } }
                for s in slots.added where new[s] != .max { pieces[new[s], default: 0] += 1 }
            }
        } else {
            copper = Self.copperLayers(board)
            stackPositions = board.layers.ids.reduce(into: [:]) { positions, id in
                if let row = board.layers[id], let position = row.stackPosition, positions[row.layer] == nil { positions[row.layer] = Int(position) }
            }
            facts = ClaimedJobs(3, helpers: 3) { job in
                switch job {
                case 0: plainChoices = board.layerChoices(pad: false)
                case 1: padChoices = board.layerChoices(pad: true)
                default:
                    for kind in PrimitiveKind.allCases {
                        let table = board.table(kind), polygon = headers[Int(kind.rawValue)].polygon
                        for s in 0..<table.slotCount where polygon[s] != .max && table.isLive(s) { pieces[polygon[s], default: 0] += 1 }
                    }
                }
            }
        }
        // Only texts changed (never footprint or opening shapes) and the same masks (a changed pad's own stack aside): the
        // footprints and slack are the same.
        let sameMasks = kept.map { old in
            old.board.maskRules == board.maskRules && board.samePadStacks(as: old.board, apartFrom: changes[.pads]?.live ?? [])
                && old.board.primitiveMasks == board.primitiveMasks && old.board.customMaskShapes == board.customMaskShapes
        } ?? false
        let keepsShapes = sameMasks && Set(changes.keys).isSubset(of: [.texts])
        var slack = 0.0, footprints: [UInt64: SceneBounds] = [:]
        let counts = PrimitiveKind.allCases.map { board.table($0).slotCount }
        // A scene patched from the previous picker's (`PCBScene.lineage`): the previous object lists with the replaced runs swapped
        // in, instead of the two scans of every scene object below (805k on the TI board), when only texts changed or the changed
        // primitives' shapes only grow (`grownShapes`).
        let patched = sameMasks ? kept.flatMap { Self.patchedObjects(scene, from: $0, counts: counts) } : nil
        let grown = keepsShapes ? nil : patched.flatMap { lists in kept.flatMap { Self.grownShapes(scene, lists, board: board, headers: headers, from: $0, changes: changes) } }
        if let patched, keepsShapes || grown != nil {
            self.starts = patched.starts; self.bases = patched.bases; self.order = patched.order
        } else {
            if previous != nil { WorkCount.record(.pickerScan, board.document) }
            // Every kind's starts in one array, at `first[kind]`, written through buffers (nested array writes are slow in Debug).
            var first: [Int] = [], length = 0
            for count in counts { first.append(length); length += count + 1 }
            var flat = [Int32](repeating: 0, count: length)
            // The opening slack and footprints (a shape's bounds per owned, pad, via or opening object: most of this pass's time,
            // 250 ms Debug on the TI board when one thread did both) in four chunks on helpers while this thread counts and
            // orders the objects; chunk results merge by max and bounds union, so the facts are the same.
            let parts = keepsShapes ? 0 : 4, all = scene.objects, shaped = Mutex<[(slack: Double, footprints: [UInt64: SceneBounds])]>([])
            let shapes = ClaimedJobs(parts, helpers: parts) { part in
                let readers = PrimitiveKind.allCases.map { PrimitiveBounds.reader($0, of: board) }
                var slack = 0.0, footprints: [UInt64: SceneBounds] = [:]
                // Through the buffer: an element read from the array copies the whole object in Debug (805k objects on the TI
                // board). `while`, not `for in` a range: Debug iterates a range through generic witnesses (half these loops' time).
                all.withUnsafeBufferPointer { objects in
                    var i = objects.count * part / parts - 1
                    let end = objects.count * (part + 1) / parts
                    while i + 1 < end {
                        i += 1
                        guard case let .pcb(ref) = objects[i].identity, Int(ref.slot) < counts[Int(ref.kind.rawValue)] else { continue }
                        let component = headers[Int(ref.kind.rawValue)].component[Int(ref.slot)]
                        let owned = component != .max && ref.kind != .texts
                        // Only pads, vias and primitive-mask openings get scene shapes beyond their own fields; a free pour's pieces
                        // are its region contours, which the index boxes already hold (and are too many vertices to bound on every load).
                        let opening = objects[i].layer.rawValue >= 0x01030008 && objects[i].layer.rawValue <= 0x0103000B
                        guard owned || ref.kind == .pads || ref.kind == .vias || opening, let layer = objects[i].layer.pcb else { continue }
                        let b = SceneHit.bounds(objects[i].geometry)
                        // Any kind's mask or paste opening counts (a primitive mask grows a track, arc, fill or region by its expansion).
                        if !b.isEmpty, ref.kind == .pads || ref.kind == .vias || opening {
                            let box = readers[Int(ref.kind.rawValue)](Int(ref.slot))
                            slack = max(slack, Double(box.minX) - b.minX, b.maxX - Double(box.maxX), Double(box.minY) - b.minY, b.maxY - Double(box.maxY))
                        }
                        if owned { footprints[UInt64(component) << 32 | UInt64(layer.rawValue), default: .empty].include(b) }
                    }
                }
                shaped.withLock { $0.append((slack, footprints)) }
            }
            scene.objects.withUnsafeBufferPointer { objects in flat.withUnsafeMutableBufferPointer { flat in
                var i = -1
                while i + 1 < objects.count {
                    i += 1
                    guard case let .pcb(ref) = objects[i].identity, Int(ref.slot) < counts[Int(ref.kind.rawValue)] else { continue }
                    flat[first[Int(ref.kind.rawValue)] + Int(ref.slot) + 1] += 1
                }
            } }
            var bases: [Int] = [], total = 0
            flat.withUnsafeMutableBufferPointer { flat in
                for k in counts.indices {
                    var s = first[k] + 1
                    while s < first[k] + counts[k] + 1 { flat[s] += flat[s - 1]; s += 1 }
                    bases.append(total); total += Int(flat[first[k] + counts[k]])
                }
            }
            var next = flat, order = [Int32](repeating: 0, count: total)
            scene.objects.withUnsafeBufferPointer { objects in next.withUnsafeMutableBufferPointer { next in order.withUnsafeMutableBufferPointer { order in
                var i = -1
                while i + 1 < objects.count {
                    i += 1
                    guard case let .pcb(ref) = objects[i].identity, Int(ref.slot) < counts[Int(ref.kind.rawValue)] else { continue }
                    let k = Int(ref.kind.rawValue), at = first[k] + Int(ref.slot)
                    order[bases[k] + Int(next[at])] = Int32(i)
                    next[at] += 1
                }
            } } }
            let starts = counts.indices.map { Array(flat[first[$0]...first[$0] + counts[$0]]) }
            self.starts = starts; self.bases = bases; self.order = order
            shapes.finish()
            for part in shaped.withLock({ $0 }) {
                slack = max(slack, part.slack)
                footprints.merge(part.footprints) { var b = $0; b.include($1); return b }
            }
        }
        facts?.finish()
        layerChoices = (plainChoices, padChoices); polygonPieces = pieces
        if let grown { self.slack = grown.slack; self.footprints = grown.footprints }
        else if keepsShapes, let kept { self.slack = kept.slack; self.footprints = kept.footprints }
        else {
            self.slack = slack
            self.footprints = footprints.map { (UInt32($0.key >> 32), PcbLayer(UInt32(truncatingIfNeeded: $0.key)), $0.value) }
        }
        if let lineage = scene.lineage, lineage.describes(scene.objects) { lineage.objectLists.withLock { [starts, bases, order] in $0 = (starts, bases, order) } }
    }

    /// The object lists (`starts`, `bases`, `order`) of `scene` from `previous`'s, when `scene` is `previous.scene` or was patched
    /// from it (`PCBSceneLineage`, both lineages still describing their objects): every replaced run's primitive gets its new
    /// objects, every later index shifts by the runs' size changes before it. Nil when the lineage does not join the two scenes.
    /// `counts`: the new board's slot counts, which the lists grow to (an added slot) or shrink to (an undone append, once its run is
    /// out). Equal to the two scans (`PCBScenePatchTests.sessionPatchesTextEdit`).
    private static func patchedObjects(_ scene: PCBScene, from previous: PCBPicker, counts: [Int]) -> (starts: [[Int32]], bases: [Int], order: [Int32])? {
        guard let lineage = scene.lineage, lineage.describes(scene.objects), let base = previous.scene.lineage,
              base.describes(previous.scene.objects) else { return nil }
        guard let runs = lineage === base ? [] : lineage.base === base ? lineage.runs : nil else { return nil }
        // Each run's end in the old scene and the shift of the indices from there on; each changed primitive's new indices.
        var ends: [Int32] = [], shifts: [Int32] = [], placed: [PrimitiveRef: [Int32]] = [:], shift = 0
        for run in runs {
            // A dimension's or an unpoured polygon's run is in no list: it only moves the later indices.
            if case let .pcb(ref) = run.identity { placed[ref, default: []] += (run.range.lowerBound + shift..<run.range.lowerBound + shift + run.count).map(Int32.init) }
            shift += run.count - run.range.count
            ends.append(Int32(run.range.upperBound)); shifts.append(Int32(shift))
        }
        var starts = previous.starts, bases = previous.bases, order = previous.order
        // Slots appended since: no objects yet (a run places an added primitive's).
        for k in starts.indices where starts[k].count < counts[k] + 1 { starts[k] += repeatElement(starts[k].last ?? 0, count: counts[k] + 1 - starts[k].count) }
        // Through buffers and `while`: 805k indices on the TI board, and Debug pays generic calls per element otherwise. Indices
        // inside a run are replaced below.
        if shifts.contains(where: { $0 != 0 }) {
            order.withUnsafeMutableBufferPointer { order in ends.withUnsafeBufferPointer { ends in shifts.withUnsafeBufferPointer { shifts in
                let first = ends[0]
                var i = -1
                while i + 1 < order.count {
                    i += 1
                    let v = order[i]
                    guard v >= first else { continue }
                    // Binary search: the last run ending at or before v (ends ascend).
                    var lo = 1, hi = ends.count
                    while lo < hi { let mid = (lo + hi) / 2; if ends[mid] <= v { lo = mid + 1 } else { hi = mid } }
                    order[i] = v + shifts[lo - 1]
                }
            } } }
        }
        // Last primitive first, so the earlier ones' old positions in `order` still hold; the splice itself is one pass below.
        var splices: [(range: Range<Int>, indices: [Int32])] = []
        for (ref, indices) in placed.sorted(by: { $0.key > $1.key }) {
            let k = Int(ref.kind.rawValue), s = Int(ref.slot)
            guard s + 1 < starts[k].count else { return nil }
            let low = bases[k] + Int(starts[k][s]), high = bases[k] + Int(starts[k][s + 1]), change = Int32(indices.count - (high - low))
            splices.append((low..<high, indices))
            guard change != 0 else { continue }
            starts[k].withUnsafeMutableBufferPointer { starts in
                var t = s
                while t + 1 < starts.count { t += 1; starts[t] += change }
            }
            for later in k + 1..<bases.count { bases[later] += Int(change) }
        }
        var spliced: [Int32] = []
        spliced.reserveCapacity(order.count + splices.reduce(0) { $0 + $1.indices.count - $1.range.count })
        var at = 0
        for splice in splices.reversed() {
            spliced.append(contentsOf: order[at..<splice.range.lowerBound])
            spliced.append(contentsOf: splice.indices)
            at = splice.range.upperBound
        }
        spliced.append(contentsOf: order[at...])
        order = spliced
        // Slots gone since (an undone append): dropped once their runs left them without objects.
        for k in starts.indices where starts[k].count > counts[k] + 1 {
            guard starts[k][counts[k]] == starts[k].last else { return nil }
            starts[k].removeLast(starts[k].count - counts[k] - 1)
        }
        return (starts, bases, order)
    }

    /// The opening slack and footprints of `scene` (object lists `lists`) from `previous`'s, whose scene it was patched from, when
    /// every changed primitive keeps its component and its shapes only grow: on each layer its new objects' bounds contain its old
    /// ones', and a pad's or via's reach past its index box does not shrink. The maximum and the unions then only take the new
    /// shapes in, which is exactly what the scan gives. A free primitive other than a pad or via counts in neither. Nil otherwise.
    private static func grownShapes(_ scene: PCBScene, _ lists: (starts: [[Int32]], bases: [Int], order: [Int32]), board: Board, headers: [HeaderColumns],
                                    from previous: PCBPicker, changes: [PrimitiveKind: SlotChanges]) -> (slack: Double, footprints: [(component: UInt32, layer: PcbLayer, bounds: SceneBounds)])? {
        var slack = previous.slack, grown: [UInt64: SceneBounds] = [:], shrunk = Set<UInt32>()
        typealias Shapes = (layers: [UInt32: SceneBounds], reach: Double)
        /// One primitive's bounds on each layer and its farthest reach past `box` (`-infinity` without objects).
        func shapes(_ objects: [PCBSceneObject], _ indices: ArraySlice<Int32>, _ box: BoundingBox?) -> Shapes {
            var layers: [UInt32: SceneBounds] = [:], reach = -Double.infinity
            for i in indices {
                guard let layer = objects[Int(i)].layer.pcb else { continue }
                let b = SceneHit.bounds(objects[Int(i)].geometry)
                if let box, !b.isEmpty { reach = max(reach, Double(box.minX) - b.minX, b.maxX - Double(box.maxX), Double(box.minY) - b.minY, b.maxY - Double(box.maxY)) }
                layers[layer.rawValue, default: .empty].include(b)
            }
            return (layers, reach)
        }
        let none: Shapes = ([:], -.infinity)
        for (kind, slots) in changes where kind != .texts {
            let k = Int(kind.rawValue), padLike = kind == .pads || kind == .vias
            let readers = padLike ? (PrimitiveBounds.reader(kind, of: previous.board), PrimitiveBounds.reader(kind, of: board)) : nil
            // An added primitive had no shapes (its footprint and reach only grow), a removed one has none now (shrinks).
            for (s, before, after) in slots.changed.map({ ($0, true, true) }) + slots.added.map({ ($0, false, true) }) + slots.removed.map({ ($0, true, false) }) {
                let component = after ? headers[k].component[s] : previous.headers[k].component[s]
                if before, after { guard component == previous.headers[k].component[s] else { return nil } }
                guard component != .max || padLike else { continue }
                guard !after || s + 1 < lists.starts[k].count else { return nil }
                let old = before ? shapes(previous.scene.objects, previous.objects(of: PrimitiveRef(kind, UInt32(s))), readers?.0(s)) : none
                let new = after ? shapes(scene.objects, lists.order[(lists.bases[k] + Int(lists.starts[k][s]))..<(lists.bases[k] + Int(lists.starts[k][s + 1]))], readers?.1(s)) : none
                // A shrinking reach keeps the slack only when another primitive reaches farther (the old one was below it).
                if new.reach < old.reach, old.reach >= previous.slack { return nil }
                if padLike { slack = max(slack, new.reach) }
                guard component != .max else { continue }
                // Every old layer too: the scan lists a footprint on each layer an owned object is on, even with empty bounds.
                for (layer, b) in old.layers {
                    guard let n = new.layers[layer], b.isEmpty || n.minX <= b.minX && n.minY <= b.minY && n.maxX >= b.maxX && n.maxY >= b.maxY else { shrunk.insert(component); break }
                }
                for (layer, b) in new.layers { grown[UInt64(component) << 32 | UInt64(layer), default: .empty].include(b) }
            }
        }
        guard !grown.isEmpty || !shrunk.isEmpty else { return (slack, previous.footprints) }
        // A shrunk component's footprints again from all its own objects (its primitives are found by the component columns).
        if !shrunk.isEmpty {
            grown = grown.filter { !shrunk.contains(UInt32($0.key >> 32)) }
            let starts = lists.starts, bases = lists.bases
            var redone: [UInt64: SceneBounds] = [:]
            scene.objects.withUnsafeBufferPointer { objects in lists.order.withUnsafeBufferPointer { order in
                for k in PrimitiveKind.allCases.indices where PrimitiveKind(rawValue: UInt8(k)) != .texts {
                    let counts = starts[k].count - 1
                    for (p, page) in headers[k].component.pages.enumerated() {
                        page.withUnsafeBufferPointer { components in
                            var j = -1
                            while j + 1 < components.count {
                                j += 1
                                let c = components[j], s = p * Column<UInt32>.pageSize + j
                                guard c != .max, s < counts, shrunk.contains(c) else { continue }
                                var o = bases[k] + Int(starts[k][s])
                                let end = bases[k] + Int(starts[k][s + 1])
                                while o < end {
                                    let object = objects[Int(order[o])]
                                    o += 1
                                    guard let layer = object.layer.pcb else { continue }
                                    redone[UInt64(c) << 32 | UInt64(layer.rawValue), default: .empty].include(SceneHit.bounds(object.geometry))
                                }
                            }
                        }
                    }
                }
            } }
            var footprints = previous.footprints.filter { !shrunk.contains($0.component) }
            footprints += redone.map { (UInt32($0.key >> 32), PcbLayer(UInt32(truncatingIfNeeded: $0.key)), $0.value) }
            for i in footprints.indices {
                let key = UInt64(footprints[i].component) << 32 | UInt64(footprints[i].layer.rawValue)
                if let b = grown.removeValue(forKey: key) { footprints[i].bounds.include(b) }
            }
            footprints += grown.map { (UInt32($0.key >> 32), PcbLayer(UInt32(truncatingIfNeeded: $0.key)), $0.value) }
            return (slack, footprints)
        }
        var footprints = previous.footprints
        for i in footprints.indices {
            let key = UInt64(footprints[i].component) << 32 | UInt64(footprints[i].layer.rawValue)
            if let b = grown.removeValue(forKey: key) { footprints[i].bounds.include(b) }
        }
        footprints += grown.map { (UInt32($0.key >> 32), PcbLayer(UInt32(truncatingIfNeeded: $0.key)), $0.value) }
        return (slack, footprints)
    }

    /// Copper layers: the layer stack's (layers with a stack position), always the outer top and bottom (a Board6 without NEXT
    /// links imports a top-only stack), plus multi-layer.
    public static func copperLayers(_ board: Board) -> Set<PcbLayer> {
        let stacked = board.layers.ids.compactMap { board.layers[$0] }.filter { $0.stackPosition != nil }.map(\.layer)
        return Set(stacked).union([PcbLayer(0x0100_0001), PcbLayer(0x0100_FFFF), PcbLayer(0x0103_000F)])
    }

    /// The scene objects (indices) drawn for one primitive.
    func objects(of ref: PrimitiveRef) -> ArraySlice<Int32> { order[range(of: ref)] }
    /// `objects(of:)`'s positions in `order`.
    private func range(of ref: PrimitiveRef) -> Range<Int> {
        let k = Int(ref.kind.rawValue), s = Int(ref.slot)
        guard s + 1 < starts[k].count else { return 0..<0 }
        return (bases[k] + Int(starts[k][s]))..<(bases[k] + Int(starts[k][s + 1]))
    }

    /// The copper layers a drill passes through: a via's from its start to its end layer in stack order (a blind or buried via
    /// leaves the other layers' copper), a pad's every copper layer; multi-layer always.
    func drillLayers(_ ref: PrimitiveRef) -> Set<PcbLayer> {
        guard ref.kind == .vias else { return copper }
        let s = Int(ref.slot), c = board.vias.columns
        // The outer layers sit at the ends of the stack whatever it lists; an unknown layer spans the whole stack.
        func position(_ layer: PcbLayer, unknown: Int) -> Int {
            stackPositions[layer] ?? (layer == PcbLayer(0x0100_0001) ? .min : layer == PcbLayer(0x0100_FFFF) ? .max : unknown)
        }
        let a = position(c.startLayer[s], unknown: .min), b = position(c.endLayer[s], unknown: .max), span = min(a, b)...max(a, b)
        return copper.filter { $0 == PcbLayer(0x0103_000F) || span.contains(position($0, unknown: .min)) }
    }

    /// The board's layer list name, else the layer id.
    public func layerName(_ layer: PcbLayer) -> String {
        board.layers.ids.lazy.compactMap { board.layers[$0] }.first { $0.layer == layer && !$0.name.isEmpty }?.name
            ?? String(format: "Layer 0x%08X", layer.rawValue)
    }

    /// Everything under `point` (grown by `tolerance`) on shown layers, in chooser order. With a `current` layer (editor-ux B7)
    /// only what is on it (Multi-Layer pads and vias included, a via on a copper layer only within its drill span; a component
    /// placed on it, or by its footprint or text there), else the topmost object alone (painter order, `scene.layers`).
    /// Multi-Layer objects skip the `multiLayerHidden` layers instead of `hidden` (single layer mode keeps them).
    public func candidates(at point: ScenePoint, tolerance: Double, hidden: Set<PcbLayer> = [], multiLayerHidden: Set<PcbLayer>? = nil,
                           current: PcbLayer? = nil, layerName: ((PcbLayer) -> String)? = nil) -> [Candidate] {
        let reach = tolerance + slack
        guard point.x.isFinite, point.y.isFinite, reach.isFinite, abs(point.x) + reach < 0x1p62, abs(point.y) + reach < 0x1p62 else { return [] }
        let rect = BoundingBox(minX: Int64((point.x - reach).rounded(.down)), minY: Int64((point.y - reach).rounded(.down)),
                               maxX: Int64((point.x + reach).rounded(.up)), maxY: Int64((point.y + reach).rounded(.up)))
        // Shape hits on shown layers: the object, its bounds area and whether the point is in its drill.
        var hits: [(ref: PrimitiveRef, index: Int, area: Double, drilled: Bool, exact: Bool)] = [], vias: [PrimitiveRef] = []
        for layer in index.layers {
            index.forEach(on: layer, intersecting: rect) { ref in
                if ref.kind == .vias { vias.append(ref) }
                for i in objects(of: ref) {
                    let object = scene.objects[Int(i)]
                    guard let shown = object.layer.pcb, !(object.multiLayer ? multiLayerHidden ?? hidden : hidden).contains(shown),
                          SceneHit.near(object, point, tolerance) else { continue }
                    let drilled = SceneHit.inHole(object, at: point)
                    guard drilled || SceneHit.hits(object, at: point, tolerance: tolerance) else { continue }
                    let b = SceneHit.bounds(object.geometry)
                    hits.append((ref, Int(i), b.width * b.height, drilled, drilled || SceneHit.hits(object, at: point, tolerance: 0)))
                }
            }
        }
        // A via's drill is shown where a copper layer it spans is (and Multi-Layer), whether or not its land there is removed.
        let through = multiLayerHidden ?? hidden
        func drillShown(_ ref: PrimitiveRef) -> Bool {
            !through.contains(PCBViewState.multiLayer) && drillLayers(ref).contains { $0 != PCBViewState.multiLayer && !through.contains($0) }
        }
        func holeArea(_ object: PCBSceneObject) -> Double { object.holes.reduce(0) { $0 + $1.size.x * $1.size.y } }
        // A via without a land on the shown layers of its drill (removed there, the rest hidden) is picked inside its hole.
        for ref in Set(vias) where drillShown(ref) && !hits.contains(where: { $0.ref == ref }) {
            guard let i = objects(of: ref).first, SceneHit.inHole(scene.objects[Int(i)], at: point) else { continue }
            hits.append((ref, Int(i), holeArea(scene.objects[Int(i)]), true, true))
        }
        // Pads and vias without copper (`drillOnly`, indices after the scene objects) are picked inside their drill.
        // ponytail: linear scan, the list holds only copper-less holes; index it if boards carry thousands.
        func object(_ i: Int) -> PCBSceneObject { i < scene.objects.count ? scene.objects[i] : scene.drillOnly[i - scene.objects.count] }
        for (k, only) in scene.drillOnly.enumerated() {
            guard let ref = only.identity.pcb, let shown = only.layer.pcb, ref.kind == .vias ? drillShown(ref) : !(only.multiLayer ? through : hidden).contains(shown),
                  SceneHit.inHole(only, at: point) else { continue }
            hits.append((ref, scene.objects.count + k, holeArea(only), true, true))
        }
        // A drill removes the copper under it on the layers it spans: only the drilled pads and vias keep theirs there.
        let drilled = Set(hits.filter(\.drilled).map(\.ref))
        if !drilled.isEmpty {
            let spanned = drilled.reduce(into: Set<PcbLayer>()) { $0.formUnion(drillLayers($1)) }
            hits.removeAll { !drilled.contains($0.ref) && object($0.index).layer.pcb.map(spanned.contains) == true }
        }

        // Per candidate: smallest bounds area, topmost object index, effective net, a layer for its title, whether one of its
        // hits is on the current layer, its topmost painted hit (layer position, then object index) and whether one is on its ink.
        typealias Hit = (area: Double, top: Int, net: NetID?, layer: PcbLayer, current: Bool, paint: Int, exact: Bool)
        func merge(_ old: Hit?, _ new: Hit) -> Hit {
            guard let old else { return new }
            var best = new.area < old.area ? new : old
            best.top = max(old.top, new.top); best.current = old.current || new.current; best.paint = max(old.paint, new.paint); best.exact = old.exact || new.exact
            return best
        }
        var rank: [PcbLayer: Int] = [:]
        for (i, layer) in scene.layers.enumerated() { if let layer = layer.pcb, rank[layer] == nil { rank[layer] = i } }
        var found: [PrimitiveRef: Hit] = [:], polygons: [UInt32: Hit] = [:], onText: [UInt32: Hit] = [:]
        for hit in hits {
            let h = headers[Int(hit.ref.kind.rawValue)], s = Int(hit.ref.slot), component = h.component[s]
            let object = object(hit.index), layer = object.layer.pcb!
            // A Multi-Layer object is on every current layer, a via on a copper one only where its drill spans it.
            let onCurrent = current.map { layer == $0 || object.multiLayer && (hit.ref.kind != .vias || !copper.contains($0) || drillLayers(hit.ref).contains($0)) } ?? false
            let new: Hit = (hit.area, hit.index, object.net, layer, onCurrent, (rank[layer] ?? 0) << 32 | hit.index, hit.exact)
            if component != .max, h.net[s] == .max, hit.ref.kind != .pads { onText[component] = merge(onText[component], new); continue }
            if h.polygon[s] != .max { polygons[h.polygon[s]] = merge(polygons[h.polygon[s]], new) } else { found[hit.ref] = merge(found[hit.ref], new) }
        }
        let name = layerName ?? self.layerName
        func netName(_ net: NetID?) -> String? { net.flatMap { board.nets[$0]?.name } }
        let document = board.document
        var list: [(candidate: Candidate, area: Double, top: Int, current: Bool, paint: Int)] = found.map { ref, hit in
            (Candidate(object: .primitive(document, ref), title: Self.title(ref, net: netName(hit.net), board, name), net: hit.net, exact: hit.exact), hit.area, hit.top, hit.current, hit.paint)
        }
        for (polygon, hit) in polygons {
            guard let id = PolygonID(document, polygon) else { continue }
            let title = (["Polygon", netName(hit.net), name(hit.layer)] as [String?]).compactMap { $0 }.joined(separator: " · ")
            list.append((Candidate(object: .polygon(id), title: title, net: hit.net, exact: hit.exact), hit.area, hit.top, hit.current, hit.paint))
        }
        // Dimensions are few and not in the index: their drawn shapes are hit-tested here, above every scene object of their layer in painter order (the scene appends dimension geometry after the primitives).
        for dimension in board.dimensions where !hidden.contains(dimension.layer) {
            guard let id = DimensionID(document, dimension.slot) else { continue }
            var best: Hit?
            for object in Self.objects(of: dimension) where SceneHit.near(object, point, tolerance) && SceneHit.hits(object, at: point, tolerance: tolerance) {
                let b = SceneHit.bounds(object.geometry)
                best = merge(best, (b.width * b.height, -1, nil, dimension.layer, dimension.layer == current, (rank[dimension.layer] ?? 0) << 32 | 0xFFFF_FFFF,
                                    SceneHit.hits(object, at: point, tolerance: 0)))
            }
            guard let best else { continue }
            let kind = board.dimensionRecords.indices.contains(Int(dimension.slot)) ? board.dimensionRecords[Int(dimension.slot)].kindName : "Dimension"
            list.append((Candidate(object: .dimension(id), title: "\(kind) · \(name(dimension.layer))", exact: best.exact), best.area, best.top, best.current, best.paint))
        }
        // pcb-copper C2a: an unpoured polygon (no piece: `polygonPieces` has no entry) is picked on its drawn outline or inside it.
        // ponytail: a pass over the board's polygons per pick (tens on corpus boards); index them if a board holds thousands.
        for id in board.polygons.ids where polygonPieces[id.slot] == nil && polygons[id.slot] == nil {
            guard let row = board.polygons[id], !row.isSplitPlane, !hidden.contains(row.layer) else { continue }
            let outline = PCBSceneBuilder.polygonOutline(id.slot, in: board)
            var inside = false
            for case let .track(a, b, _) in outline.map(\.geometry) where (a.y > point.y) != (b.y > point.y) {
                if point.x < a.x + (point.y - a.y) * (b.x - a.x) / (b.y - a.y) { inside.toggle() }
            }
            guard inside || outline.contains(where: { SceneHit.near($0, point, tolerance) && SceneHit.hits($0, at: point, tolerance: tolerance) }) else { continue }
            let onOutline = outline.contains { SceneHit.near($0, point, 0) && SceneHit.hits($0, at: point, tolerance: 0) }
            var box = SceneBounds.empty
            for object in outline { for p in object.geometry.boundsCorners { box.include(p) } }
            let title = (["Polygon", netName(row.net), name(row.layer)] as [String?]).compactMap { $0 }.joined(separator: " · ")
            list.append((Candidate(object: .polygon(id), title: title, net: row.net, exact: onOutline), box.width * box.height, -1, row.layer == current, (rank[row.layer] ?? 0) << 32))
        }
        func contains(_ b: SceneBounds) -> Bool { b.minX - tolerance <= point.x && point.x <= b.maxX + tolerance && b.minY - tolerance <= point.y && point.y <= b.maxY + tolerance }
        var footprint: [UInt32: SceneBounds] = [:], onCurrent: Set<UInt32> = []
        for f in footprints where !hidden.contains(f.layer) {
            footprint[f.component, default: .empty].include(f.bounds)
            if f.layer == current, contains(f.bounds) { onCurrent.insert(f.component) }
        }
        let c = board.components.columns
        for (component, b) in footprint where onText[component] != nil || contains(b) {
            guard let id = ComponentID(document, component) else { continue }
            let side = [0x0100_0001: "Top", 0x0100_FFFF: "Bottom"][c.layer[Int(component)].rawValue] ?? name(c.layer[Int(component)])
            let text = onText[component]
            list.append((Candidate(object: .component(id), title: "Component \(c.designator[Int(component)]) · \(side)", exact: text?.exact == true), b.width * b.height, text?.top ?? -1,
                         onCurrent.contains(component) || c.layer[Int(component)] == current || text?.current == true, text?.paint ?? -1))
        }
        for (component, text) in onText where footprint[component] == nil {
            guard let id = ComponentID(document, component) else { continue }
            list.append((Candidate(object: .component(id), title: "Component \(c.designator[Int(component)])", exact: text.exact), 0, text.top, text.current, text.paint))
        }
        list.sort { a, b in a.area != b.area ? a.area < b.area : a.top != b.top ? a.top > b.top : a.candidate.title < b.candidate.title }
        guard current != nil else { return list.map(\.candidate) }
        let preferred = list.filter(\.current)
        return preferred.isEmpty ? list.max { $0.paint < $1.paint }.map { [$0.candidate] } ?? [] : preferred.map(\.candidate)
    }

    /// The first candidate under `point`.
    public func pick(at point: ScenePoint, tolerance: Double, hidden: Set<PcbLayer> = []) -> ObjectRef? {
        candidates(at: point, tolerance: tolerance, hidden: hidden).first?.object
    }

    /// The net of the first candidate under `point` that has one.
    public func net(at point: ScenePoint, tolerance: Double, hidden: Set<PcbLayer> = []) -> NetID? {
        candidates(at: point, tolerance: tolerance, hidden: hidden).lazy.compactMap(\.net).first
    }

    /// The scene objects of every primitive whose index box (grown by `slack`) meets `rect`, on `layer` when given, in painter
    /// order: a superset of the primitives drawn there, without a pass over the whole scene (805k objects on the TI board).
    /// ponytail: dimensions are not indexed and are left out; index them if a thumbnail must show them.
    public func objects(meeting rect: SceneBounds, on layer: PcbLayer? = nil) -> [PCBSceneObject] {
        guard let box = indexBox(meeting: rect) else { return [] }
        var indices: [Int32] = []
        // Through the buffer: an element read from the array copies the whole object in Debug.
        scene.objects.withUnsafeBufferPointer { objects in
            for tree in index.layers {
                index.forEach(on: tree, intersecting: box) { ref in
                    for i in self.objects(of: ref) where layer == nil || objects[Int(i)].layer.pcb == layer { indices.append(i) }
                }
            }
        }
        return objects(at: painterOrder(indices))
    }

    /// The scene objects at `indices`, in that order, through the buffer: an element read from the array copies the whole object
    /// in Debug, and `map` calls its closure through generic witnesses (DF-971: 283k shapes of a whole-board selection).
    private func objects(at indices: [Int32]) -> [PCBSceneObject] {
        var out: [PCBSceneObject] = []
        out.reserveCapacity(indices.count)
        scene.objects.withUnsafeBufferPointer { objects in indices.withUnsafeBufferPointer { indices in
            var k = 0
            while k < indices.count { out.append(objects[Int(indices[k])]); k += 1 }
        } }
        return out
    }

    /// The index query box for `rect`: grown by `slack`, whole ticks; nil when empty or out of range.
    private func indexBox(meeting rect: SceneBounds) -> BoundingBox? {
        let r = SceneBounds(minX: rect.minX - slack, minY: rect.minY - slack, maxX: rect.maxX + slack, maxY: rect.maxY + slack)
        guard !r.isEmpty, [r.minX, r.minY, r.maxX, r.maxY].allSatisfy({ $0.isFinite && abs($0) < 0x1p62 }) else { return nil }
        return BoundingBox(minX: Int64(r.minX.rounded(.down)), minY: Int64(r.minY.rounded(.down)), maxX: Int64(r.maxX.rounded(.up)), maxY: Int64(r.maxY.rounded(.up)))
    }

    /// Scene object indices sorted, each once: a sort for a few, else one flag per scene object (DF-971: sorting the 805k of a
    /// whole-board rectangle took 0.49 s in Debug, a `Set` of a 156k selection's 289k shapes 0.22 s).
    private func painterOrder(_ indices: [Int32]) -> [Int32] {
        guard indices.count > 4096 else { return Set(indices).sorted() }
        var seen = [Bool](repeating: false, count: scene.objects.count), out: [Int32] = []
        out.reserveCapacity(indices.count)
        // `while` over buffers: Debug iterates ranges and arrays through generic witnesses.
        seen.withUnsafeMutableBufferPointer { seen in indices.withUnsafeBufferPointer { indices in
            var k = 0
            while k < indices.count { seen[Int(indices[k])] = true; k += 1 }
            var i = 0
            while i < seen.count { if seen[i] { out.append(Int32(i)) }; i += 1 }
        } }
        return out
    }

    /// DF-1252: what a rectangle selects among the unpoured polygons (no piece, so no index box and no entry in `rectangleHits`),
    /// on drawn layers: every outline object inside `rect` when `enclosing`; any outline object crossing it, or the rectangle
    /// inside the polygon (its centre inside, the outline not crossed), otherwise. One pass over the board's polygons.
    public func unpouredPolygonHits(_ rect: SceneBounds, enclosing: Bool, hidden: Set<PcbLayer>) -> [(polygon: PolygonID, hit: Bool)] {
        var hits: [(polygon: PolygonID, hit: Bool)] = []
        let centre = rect.center
        for id in board.polygons.ids where polygonPieces[id.slot] == nil {
            guard let row = board.polygons[id], !row.isSplitPlane, !hidden.contains(row.layer) else { continue }
            let outline = PCBSceneBuilder.polygonOutline(id.slot, in: board)
            guard !outline.isEmpty else { continue }
            if enclosing { hits.append((id, outline.allSatisfy { SceneHit.intersects($0, rectangle: rect, enclosing: true) })); continue }
            var inside = false
            for case let .track(a, b, _) in outline.map(\.geometry) where (a.y > centre.y) != (b.y > centre.y) {
                if centre.x < a.x + (centre.y - a.y) * (b.x - a.x) / (b.y - a.y) { inside.toggle() }
            }
            hits.append((id, inside || outline.contains { SceneHit.intersects($0, rectangle: rect, enclosing: false) }))
        }
        return hits
    }

    /// What a rectangle selects, by primitive: each primitive `objects(meeting:)` lists for `rect` that has a scene object on a
    /// drawn layer (not in `hidden`; a Multi-Layer object not in `multiLayerHidden`), with whether those objects hit `rect`
    /// (`SceneHit.intersects`): all of them when `enclosing`, any of them when crossing. DF-971: a primitive whose index box
    /// grown by `slack` lies inside `rect` hits at its first drawn object, without the shape test (a shape inside the rectangle
    /// is enclosed and crosses it); texts always take the test (glyphs may leave their box). Index order.
    /// ponytail: an empty polygon of an inside self-owned primitive counts as a hit (the shape test calls it a miss; it draws
    /// nothing); components and pours still go out in the owners' pass, which tests every owned object.
    public func rectangleHits(_ rect: SceneBounds, enclosing: Bool, hidden: Set<PcbLayer>, multiLayerHidden: Set<PcbLayer>) -> [(ref: PrimitiveRef, hit: Bool)] {
        guard let query = indexBox(meeting: rect) else { return [] }
        // DF-971: a hidden layer's whole tree is skipped (on the TI board 218k of the 387k primitives listed drew nothing).
        let trees = index.layers.filter { !index.undrawn($0, hidden: hidden, multiLayerHidden: multiLayerHidden) }
        var hits: [(ref: PrimitiveRef, hit: Bool)] = []
        for tree in trees { hits += rectangleHits(rect, query: query, tree: tree, enclosing: enclosing, hidden: hidden, multiLayerHidden: multiLayerHidden) }
        return hits
    }

    /// `rectangleHits` on one index tree.
    private func rectangleHits(_ rect: SceneBounds, query: BoundingBox, tree: PcbLayer, enclosing: Bool, hidden: Set<PcbLayer>,
                               multiLayerHidden: Set<PcbLayer>) -> [(ref: PrimitiveRef, hit: Bool)] {
        var hits: [(ref: PrimitiveRef, hit: Bool)] = []
        // The last layer's drawn state: a primitive's objects, and the next primitive's, are mostly on the same layer.
        var last: (layer: PcbLayer, multiLayer: Bool, drawn: Bool)?
        // Through pointers and `while`: an element read from the array copies the whole object in Debug (805k on the TI board).
        scene.objects.withUnsafeBufferPointer { objects in order.withUnsafeBufferPointer { order in
            guard let objects = objects.baseAddress else { return }
            index.forEachBox(on: tree, intersecting: query) { box, ref in
                let inside = ref.kind != .texts && rect.minX <= Double(box.minX) - slack && Double(box.maxX) + slack <= rect.maxX
                    && rect.minY <= Double(box.minY) - slack && Double(box.maxY) + slack <= rect.maxY
                let range = self.range(of: ref)
                var hit: Bool?, k = range.lowerBound
                while k < range.upperBound {
                    let object = objects + Int(order[k]); k += 1
                    guard let layer = object.pointee.layer.pcb else { continue }
                    let multiLayer = object.pointee.multiLayer, drawn: Bool
                    if let last, last.layer == layer, last.multiLayer == multiLayer { drawn = last.drawn } else {
                        drawn = !(multiLayer ? multiLayerHidden : hidden).contains(layer); last = (layer, multiLayer, drawn)
                    }
                    guard drawn else { continue }
                    if inside { hit = true; break }
                    let h = SceneHit.intersects(object.pointee, rectangle: rect, enclosing: enclosing)
                    hit = enclosing ? (hit ?? true) && h : (hit ?? false) || h
                }
                if let hit { hits.append((ref, hit)) }
            }
        } }
        return hits
    }

    /// What a snap point is (DF-1330): one per Grid and Snap object toggle (`EditorSettings.SnapTarget` but the grid and guides).
    public enum SnapSource: Sendable, Hashable { case pad, via, trackEnd, trackMiddle, arc, outline, origin }

    /// DF-850: the snap points of `sources` (pad and via centres, track ends and middles, arc centres and ends, component
    /// origins) of the primitives whose index box meets the square of half-side `reach` around `point`, by the index (no pass
    /// over the board), each with its source. DF-1113: a primitive none of whose scene objects is on a shown layer (`hidden`,
    /// Multi-Layer objects `multiLayerHidden`, as `candidates`) gives none; nor do `skipping`'s rows. DF-1330: a component's
    /// origin comes once, through the first of its rows found (any kind; ref that row), so only when one of them meets the
    /// square; `outline` (the board shape, not indexed) gives its vertices and arc ends inside the square (no ref).
    public func snapPoints(near point: ScenePoint, reach: Double, hidden: Set<PcbLayer> = [], multiLayerHidden: Set<PcbLayer>? = nil,
                           sources: Set<SnapSource> = [.pad, .via, .trackEnd, .arc], skipping: Set<PrimitiveRef> = [],
                           outline: [ShapeVertex] = []) -> [(ref: PrimitiveRef?, source: SnapSource, point: ScenePoint)] {
        guard point.x.isFinite, point.y.isFinite, reach.isFinite, abs(point.x) + reach < 0x1p62, abs(point.y) + reach < 0x1p62 else { return [] }
        let rect = BoundingBox(minX: Int64((point.x - reach).rounded(.down)), minY: Int64((point.y - reach).rounded(.down)),
                               maxX: Int64((point.x + reach).rounded(.up)), maxY: Int64((point.y + reach).rounded(.up)))
        var refs = Set<PrimitiveRef>()
        let origin = sources.contains(.origin)
        for layer in index.layers {
            index.forEach(on: layer, intersecting: rect) { ref in
                guard !skipping.contains(ref) else { return }
                // Any component-owned row (a body, a text) leads to its component's origin.
                if [.tracks, .arcs, .pads, .vias].contains(ref.kind) || origin && headers[Int(ref.kind.rawValue)].component[Int(ref.slot)] != .max { refs.insert(ref) }
            }
        }
        if !hidden.isEmpty || multiLayerHidden?.isEmpty == false {
            refs = refs.filter { ref in
                objects(of: ref).contains { i in
                    let o = scene.objects[Int(i)]
                    return o.layer.pcb.map { !(o.multiLayer ? multiLayerHidden ?? hidden : hidden).contains($0) } == true
                }
            }
        }
        func p(_ x: Int64, _ y: Int64) -> ScenePoint { ScenePoint(x: Double(x), y: Double(y)) }
        func arcEnds(_ c: ScenePoint, _ radius: Int64, _ angles: [Double]) -> [ScenePoint] {
            angles.map { SchematicCurves.ellipsePoint(center: c, radiusX: Double(radius), radiusY: Double(radius), degrees: $0) }
        }
        var points: [(ref: PrimitiveRef?, source: SnapSource, point: ScenePoint)] = [], origins = Set<UInt32>()
        for ref in refs.sorted() {
            let d = board.document, s = ref.slot
            switch ref.kind {
            case .pads where sources.contains(.pad): if let r = PadID(d, s).flatMap({ board.pads[$0] }) { points.append((ref, .pad, p(r.x, r.y))) }
            case .vias where sources.contains(.via): if let r = ViaID(d, s).flatMap({ board.vias[$0] }) { points.append((ref, .via, p(r.x, r.y))) }
            case .tracks:
                guard let r = TrackID(d, s).flatMap({ board.tracks[$0] }) else { continue }
                if sources.contains(.trackEnd) { points += [(ref, .trackEnd, p(r.startX, r.startY)), (ref, .trackEnd, p(r.endX, r.endY))] }
                if sources.contains(.trackMiddle) { points.append((ref, .trackMiddle, ScenePoint(x: (Double(r.startX) + Double(r.endX)) / 2, y: (Double(r.startY) + Double(r.endY)) / 2))) }
            case .arcs where sources.contains(.arc):
                guard let r = ArcID(d, s).flatMap({ board.arcs[$0] }) else { continue }
                let c = p(r.centerX, r.centerY)
                points += ([c] + arcEnds(c, r.radius, [r.startAngle, r.endAngle])).map { (ref, .arc, $0) }
            default: break
            }
            // The owner column, not a pass over the components (pcb-snap-hover).
            if sources.contains(.origin) {
                let c = headers[Int(ref.kind.rawValue)].component[Int(s)]
                if c != .max, origins.insert(c).inserted, let row = ComponentID(d, c).flatMap({ board.components[$0] }) { points.append((ref, .origin, p(row.x, row.y))) }
            }
        }
        if sources.contains(.outline) {
            for v in outline {
                let ends = v.isArc ? arcEnds(p(v.centerX, v.centerY), v.radius, [v.startAngle, v.endAngle].filter(\.isFinite)) : []
                for q in [p(v.x, v.y)] + ends where abs(q.x - point.x) <= reach && abs(q.y - point.y) <= reach { points.append((nil, .outline, q)) }
            }
        }
        return points
    }

    /// The scene objects a selection highlights: a primitive's shapes, a component's copper (copper layers, no text: hidden or
    /// far-away special strings never stretch its frame), a polygon's pieces.
    public func shapes(of selection: Set<ObjectRef>) -> [PCBSceneObject] {
        var components = Set<UInt32>(), polygons = Set<UInt32>(), primitives: [PrimitiveRef] = [], dimensions: [PCBSceneObject] = []
        for object in selection where object.document == board.document {
            switch object {
            case let .primitive(_, ref): primitives.append(ref)
            case let .component(id): components.insert(id.slot)
            case let .polygon(id): polygons.insert(id.slot)
            case let .dimension(id): dimensions += board.dimension(slot: id.slot).map(Self.objects(of:)) ?? []
            case .schematic: break
            }
        }
        var indices: [Int32] = []
        // pcb-perf P2: through pointers and `while`: an element read from the array copies the whole object in Debug, and a slice
        // iterates through generic witnesses (a whole-board selection's 156k primitives, 1,585 components' rows).
        scene.objects.withUnsafeBufferPointer { objects in order.withUnsafeBufferPointer { order in
            guard let base = objects.baseAddress else { return }
            /// `ref`'s scene objects: every one, or (`onPcb`) those on a board layer, or (`copperOnly`) on a copper layer.
            func add(_ ref: PrimitiveRef, onPcb: Bool, copperOnly: Bool = false) {
                let r = range(of: ref)
                var k = r.lowerBound
                while k < r.upperBound {
                    let i = order[k]; k += 1
                    if onPcb { guard let layer = (base + Int(i)).pointee.layer.pcb, !copperOnly || copper.contains(layer) else { continue } }
                    indices.append(i)
                }
            }
            var p = 0
            while p < primitives.count { add(primitives[p], onPcb: false); p += 1 }
            // A component's copper (no texts), a pour's every piece: from the owner index, not a pass over the scene.
            for c in components { for ref in componentRows[c] where ref.kind != .texts { add(ref, onPcb: true, copperOnly: true) } }
            for p in polygons { for ref in polygonRows[p] { add(ref, onPcb: true) } }
        } }
        // Appended to, not `+`: the sum copies the 283k objects of a whole-board selection in Debug (pcb-perf P2).
        var shapes = objects(at: painterOrder(indices))
        // B1320: an unpoured polygon (no piece) is its drawn outline, which the selection highlight and its handles hang on.
        shapes += polygons.filter { polygonPieces[$0] == nil }.sorted().flatMap { PCBSceneBuilder.polygonOutline($0, in: board) }
        shapes += dimensions
        return shapes
    }

    /// The scene objects of every row (texts too unless `texts` is false) that `components` or `polygons` (board slots) own,
    /// plus `rows`' own: from the owner index, not a pass over the scene. Row order, not painter order; an object of a row
    /// listed twice (a component's pour piece, or also in `rows`) comes twice. `first`: only each row's first object (a colour
    /// per row: DF-971, stroke texts make most of 1,585 components' 292k objects).
    public func objects(ownedBy components: Set<UInt32>, polygons: Set<UInt32> = [], rows: Set<PrimitiveRef> = [], texts: Bool = true, first: Bool = false) -> [PCBSceneObject] {
        var indices: [Int32] = []
        func add(_ ref: PrimitiveRef) { let o = objects(of: ref); if !first { indices += o } else if let i = o.first { indices.append(i) } }
        for ref in rows { add(ref) }
        for c in components { for ref in componentRows[c] where texts || ref.kind != .texts { add(ref) } }
        for p in polygons { for ref in polygonRows[p] where texts || ref.kind != .texts { add(ref) } }
        // pcb-copper C2a: an unpoured polygon's shapes are its drawn outline. Appended to, not `+` (a copy of every object in Debug).
        var shapes = objects(at: indices)
        shapes += polygons.filter { polygonPieces[$0] == nil }.sorted().flatMap { PCBSceneBuilder.polygonOutline($0, in: board) }
        return shapes
    }

    /// The rows component `slot` owns, every kind, from the owner index (a dead row may be listed).
    public func rows(ownedBy slot: UInt32) -> ArraySlice<PrimitiveRef> { componentRows[slot] }

    /// Rows by owner slot (a component's or a pour's), every kind: `rows[starts[o]..<starts[o + 1]]`, by a counting sort of the
    /// header columns (two passes over every row, through buffers for Debug). A dead row may stay listed: it has no scene
    /// objects. Owner values at or past `owners` (no such component or pour) are left out.
    struct OwnerRows: Sendable {
        private let starts: [Int32], rows: [PrimitiveRef]

        init(_ columns: [Column<UInt32>], owners: Int) {
            var starts = [Int32](repeating: 0, count: owners + 1)
            starts.withUnsafeMutableBufferPointer { starts in
                for column in columns { for page in column.pages { page.withUnsafeBufferPointer { page in
                    var j = 0
                    while j < page.count { let o = Int(page[j]); if o < owners { starts[o + 1] += 1 }; j += 1 }
                } } }
                var o = 0
                while o < owners { starts[o + 1] += starts[o]; o += 1 }
            }
            var next = Array(starts.dropLast()), rows = [PrimitiveRef](repeating: PrimitiveRef(.tracks, 0), count: Int(starts[owners]))
            rows.withUnsafeMutableBufferPointer { rows in next.withUnsafeMutableBufferPointer { next in
                for (k, column) in columns.enumerated() {
                    let kind = PrimitiveKind.allCases[k]
                    for (p, page) in column.pages.enumerated() { page.withUnsafeBufferPointer { page in
                        var j = 0
                        while j < page.count {
                            let o = Int(page[j])
                            if o < owners { rows[Int(next[o])] = PrimitiveRef(kind, UInt32(p * Column<UInt32>.pageSize + j)); next[o] += 1 }
                            j += 1
                        }
                    } }
                }
            } }
            self.starts = starts; self.rows = rows
        }

        subscript(owner: UInt32) -> ArraySlice<PrimitiveRef> {
            let o = Int(owner)
            return o + 1 < starts.count ? rows[Int(starts[o])..<Int(starts[o + 1])] : []
        }
    }

    /// A dimension's scene objects, as the board scene draws them (none for geometry it cannot draw).
    public static func objects(of dimension: PCBDimension) -> [PCBSceneObject] {
        dimension.sceneGeometry.geometry.map { .init(identity: .dimension(Int(dimension.slot)), layer: .pcb(dimension.layer), geometry: $0) }
    }

    /// `Pad U6-1 · GND · Top Layer`, `Track · GND · L3`, `Text "REV A" · Top Overlay`.
    static func title(_ ref: PrimitiveRef, net: String?, _ board: Board, _ layerName: (PcbLayer) -> String) -> String {
        let h = board.primitiveTables[Int(ref.kind.rawValue)].table.header, s = Int(ref.slot)
        var kind = ["Track", "Arc", "Pad", "Via", "Fill", "Region", "Region", "Text", "Body"][Int(ref.kind.rawValue)]
        if ref.kind == .pads {
            kind += " " + [h.component[s] == .max ? nil : board.components.columns.designator[Int(h.component[s])], board.pads.columns.designator[s]]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "-")
        } else if ref.kind == .texts {
            kind += " \"\(board.texts.columns.text[s])\""
        }
        let layer = ref.kind == .vias ? "\(layerName(board.vias.columns.startLayer[s]))-\(layerName(board.vias.columns.endLayer[s]))" : layerName(h.layer[s])
        return ([kind.trimmingCharacters(in: .whitespaces), net, layer] as [String?]).compactMap { $0 }.joined(separator: " · ")
    }
}

/// Schematic picking: a click selects the nearest selectable owner of the scene objects under it (pins and bodies select
/// their part), on ink the one painted front-most there, else smallest, then topmost. Objects the scene does not draw (hidden parameters and pins) are never picked.
public enum SchematicPicker {
    /// Record kinds a click selects, with the names the selection bar shows.
    public static let kinds: [SchematicRecord: String] = [.component: "Part", .sheetSymbol: "Sheet symbol", .powerPort: "Power port", .port: "Port", .sheetEntry: "Sheet entry", .netLabel: "Net label",
        .wire: "Wire", .bus: "Bus", .busEntry: "Bus entry", .signalHarness: "Signal harness", .harnessConnector: "Harness connector", .harnessEntry: "Harness entry",
        // Editor-ux H6: what the sheet editor places is selected too; texts and graphics only on the sheet (a part's are the part).
        .junction: "Junction", .noERC: "No ERC", .parameterSet: "Parameter set", .blanket: "Blanket", .label: "Text", .textFrame: "Text frame", .note: "Note",
        .line: "Line", .polyline: "Line", .polygon: "Polygon", .bezier: "Bezier", .arc: "Arc", .ellipticalArc: "Elliptical arc", .ellipse: "Ellipse", .pie: "Pie",
        .rectangle: "Rectangle", .roundRectangle: "Round rectangle", .image: "Image", .ieeeSymbol: "IEEE symbol",
        // Owned texts are their own objects (Altium): a part's designator and parameters, a sheet symbol's name and child
        // file, a harness connector's type (a hidden pin's parameters are not drawn).
        .designator: "Designator", .parameter: "Parameter", .sheetName: "Sheet name", .sheetFileName: "File name", .harnessType: "Harness type"]
    /// Records selected only on the sheet itself (no owner, or the sheet record): inside a part they belong to it.
    static let free: Set<SchematicRecord> = [.label, .textFrame, .note, .line, .polyline, .polygon, .bezier, .arc, .ellipticalArc, .ellipse, .pie, .rectangle, .roundRectangle, .image, .ieeeSymbol]
    /// Line-like records, picked on their segments (not their bounds) and outlined with a handle per vertex.
    public static let paths: Set<SchematicRecord> = [.wire, .bus, .busEntry, .signalHarness]

    /// The selectable record owning `id` (itself, or its nearest selectable ancestor).
    public static func owner(of id: SchematicNodeID, in sheet: Schematic) -> SchematicNodeID? {
        var current: SchematicNodeID? = id
        for _ in 0..<32 {
            guard let c = current, let node = sheet.nodes[c] else { return nil }
            if let record = node.record, kinds[record] != nil,
               !free.contains(record) || node.parent.map({ sheet.nodes[$0]?.record == .sheet }) ?? true { return c }
            current = node.parent
        }
        return nil
    }

    /// Selectable owners of shapes (grown by `tolerance`) containing `point`, each once: only the exact (inked) hits when there
    /// are any, the one painted front-most under the point first; else smallest, then topmost. Lines and curves use their
    /// stroke, text its laid-out ink, images their box.
    /// With `index` (built from the same `scene`) only the objects whose box can lie near `point` are visited; the result is the same.
    public static func candidates(_ scene: PCBScene, sheet: Schematic, at point: ScenePoint, tolerance: Double, index: Index? = nil, allowing: (SchematicNodeID) -> Bool = { _ in true }) -> [SchematicNodeID] {
        let all = ranked(scene, sheet: sheet, at: point, tolerance: tolerance, index: index, allowing: allowing)
        let inked = all.compactMap { r in r.ink.map { (r.item, $0) } }
        // F5: on ink, front-most first (a press grabs what the click selects).
        return inked.isEmpty ? all.map(\.item) : inked.sorted { $0.1 > $1.1 }.map(\.0)
    }

    /// A click's outcome (editor-ux F5): every owner within `tolerance`, smallest then topmost; the one whose ink under the point
    /// is painted front-most is selected at once.
    public static func spot(_ scene: PCBScene, sheet: Schematic, at point: ScenePoint, tolerance: Double, index: Index? = nil, allowing: (SchematicNodeID) -> Bool = { _ in true }) -> PickSpot<SchematicNodeID> {
        PickSpot(frontmost: ranked(scene, sheet: sheet, at: point, tolerance: tolerance, index: index, allowing: allowing))
    }

    /// Every owner within `tolerance`, smallest then topmost, with the scene index of its front-most part inked under the point.
    static func ranked(_ scene: PCBScene, sheet: Schematic, at point: ScenePoint, tolerance: Double, index: Index?, allowing: (SchematicNodeID) -> Bool) -> [(item: SchematicNodeID, ink: Int?)] {
        var found: [SchematicNodeID: (area: Double, top: Int, ink: Int?)] = [:]
        for i in index?.query(point, tolerance) ?? Array(scene.objects.indices) {
            let object = scene.objects[i]
            guard let id = object.identity.schematic, SceneHit.near(object, point, tolerance), let owner = owner(of: id, in: sheet), allowing(owner) else { continue }
            let bounds = SceneHit.bounds(object.geometry)
            // A note keeps its whole paper box selectable, including the cut corner; collapsed notes use only the icon box.
            let note = sheet.nodes[id]?.record == .note
            func hit(_ reach: Double) -> Bool {
                if note { return bounds.minX-reach <= point.x && point.x <= bounds.maxX+reach && bounds.minY-reach <= point.y && point.y <= bounds.maxY+reach }
                return SceneHit.hits(object, at: point, tolerance: reach)
            }
            guard hit(tolerance) else { continue }
            let old = found[owner], ink = hit(0) ? max(i, old?.ink ?? i) : old?.ink
            found[owner] = (min(old?.area ?? .infinity, bounds.width * bounds.height), max(old?.top ?? -1, i), ink)
        }
        return found.sorted {
            $0.value.area != $1.value.area ? $0.value.area < $1.value.area : $0.value.top > $1.value.top
        }.map { ($0.key, $0.value.ink) }
    }

    /// Uniform grid over a scene's object boxes (the boxes `SceneHit.near` tests), built once per scene. Objects spanning more
    /// than 64 cells (page frame, long wires) sit in one always-visited list.
    public struct Index: Sendable {
        private let minX, minY, cell: Double
        private let nx, ny: Int
        private var cells: [[Int32]]
        private var large: [Int32] = []

        public init(_ scene: PCBScene) {
            let boxes = scene.objects.map { o -> SceneBounds in
                if case let .text(t) = o.geometry { return t.hitBounds() }
                return SceneHit.bounds(o.geometry)
            }
            func finite(_ b: SceneBounds) -> Bool { b.minX.isFinite && b.minY.isFinite && b.maxX.isFinite && b.maxY.isFinite }
            var world = SceneBounds.empty
            for b in boxes where finite(b) { world.include(b) }
            // A world too large to measure (overflowing finite boxes) sends everything to `large`.
            let measurable = world.isEmpty || (world.width.isFinite && world.height.isFinite)
            if !measurable { world = .empty }
            minX = world.isEmpty ? 0 : world.minX; minY = world.isEmpty ? 0 : world.minY
            // About one cell per object, at most 512 per side.
            cell = max(1, sqrt(world.width * world.height / Double(max(1, boxes.count))), max(world.width, world.height) / 512)
            nx = Int(world.width / cell) + 1; ny = Int(world.height / cell) + 1
            cells = Array(repeating: [], count: nx * ny)
            for (i, b) in boxes.enumerated() {
                if !measurable || !finite(b) { large.append(Int32(i)); continue }
                if b.isEmpty { continue }
                let (x0, x1, y0, y1) = range(b.minX, b.minY, b.maxX, b.maxY)
                if (x1 - x0 + 1) * (y1 - y0 + 1) > 64 { large.append(Int32(i)); continue }
                for y in y0...y1 { for x in x0...x1 { cells[y * nx + x].append(Int32(i)) } }
            }
        }

        private func range(_ ax: Double, _ ay: Double, _ bx: Double, _ by: Double) -> (Int, Int, Int, Int) {
            func c(_ v: Double, _ lo: Double, _ n: Int) -> Int { Int(min(max(((v - lo) / cell).rounded(.down), 0), Double(n - 1))) }
            return (c(ax, minX, nx), c(bx, minX, nx), c(ay, minY, ny), c(by, minY, ny))
        }

        /// Scene indices of the objects whose box may lie within `tolerance` of `point` (a superset; callers test exactly), ascending.
        func query(_ point: ScenePoint, _ tolerance: Double) -> [Int] {
            var (x0, x1, y0, y1) = range(point.x - tolerance, point.y - tolerance, point.x + tolerance, point.y + tolerance)
            // One cell of slack each side: rounding can put a box edge in the neighbouring cell.
            x0 = max(0, x0 - 1); y0 = max(0, y0 - 1); x1 = min(nx - 1, x1 + 1); y1 = min(ny - 1, y1 + 1)
            var seen = Set<Int32>(large)
            for y in y0...y1 { for x in x0...x1 { seen.formUnion(cells[y * nx + x]) } }
            return seen.map(Int.init).sorted()
        }
    }

    /// Owners whose complete drawn geometry is enclosed, or whose drawn geometry touches a crossing rectangle.
    public static func rectangle(_ scene: PCBScene, sheet: Schematic, bounds: SceneBounds, enclosing: Bool) -> Set<SchematicNodeID> {
        var matches: [SchematicNodeID: Bool] = [:]
        for object in scene.objects {
            guard let id = object.identity.schematic, let owner = owner(of: id, in: sheet) else { continue }
            if case let .text(text) = object.geometry {
                let b = text.hitBounds()
                guard !b.isEmpty else { continue }
                let overlaps = b.minX <= bounds.maxX && bounds.minX <= b.maxX && b.minY <= bounds.maxY && bounds.minY <= b.maxY
                if !overlaps {
                    if !enclosing { continue }
                    if text.clipBounds != nil && !text.hasHitInk() { continue }
                    if enclosing { matches[owner] = false }
                    continue
                }
                if !text.hasHitInk() { continue }
            }
            let hit = SceneHit.intersects(object, rectangle: bounds, enclosing: enclosing)
            matches[owner] = enclosing ? (matches[owner] ?? true) && hit : (matches[owner] ?? false) || hit
        }
        return Set(matches.filter(\.value).map(\.key))
    }

    /// The first value `net` gives for the objects under `point`, topmost first (the probed net of a wire, pin or namer).
    public static func net<T>(_ scene: PCBScene, at point: ScenePoint, tolerance: Double, net: (SchematicNodeID) -> T?) -> T? {
        for object in scene.objects.reversed() {
            guard let id = object.identity.schematic, SceneHit.near(object, point, tolerance),
                  SceneHit.hits(object, at: point, tolerance: tolerance), let value = net(id) else { continue }
            return value
        }
        return nil
    }
}
