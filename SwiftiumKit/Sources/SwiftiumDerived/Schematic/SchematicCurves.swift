import Foundation

/// The curved symbol outlines (altium-format 10b, 5.3-5.9) as polylines: the scene draws them, the library editor puts its
/// handles on them.
public enum SchematicCurves {
    /// A cubic Bezier chain (points 1-4, then three more per segment), 16 lines per segment; leftover points are joined by
    /// straight lines (n = 5 in the corpus, drawn as S2 does).
    public static func bezier(_ points: [ScenePoint]) -> [ScenePoint] {
        guard points.count >= 4 else { return points }
        var out = [points[0]], i = 0
        while i + 3 < points.count {
            let (a, b, c, d) = (points[i], points[i + 1], points[i + 2], points[i + 3])
            for step in 1...16 {
                let t = Double(step) / 16, u = 1 - t
                func mix(_ k: KeyPath<ScenePoint, Double>) -> Double { u*u*u*a[keyPath: k] + 3*u*u*t*b[keyPath: k] + 3*u*t*t*c[keyPath: k] + t*t*t*d[keyPath: k] }
                out.append(.init(x: mix(\.x), y: mix(\.y)))
            }
            i += 3
        }
        return out + points[(i + 1)...]
    }

    /// The point at geometric angle `degrees` (counter-clockwise, measured on the ellipse itself, 5.9) of an axis-aligned
    /// ellipse (reduced below 360 first: a huge finite angle stays finite).
    public static func ellipsePoint(center: ScenePoint, radiusX: Double, radiusY: Double, degrees: Double) -> ScenePoint {
        let a = degrees.truncatingRemainder(dividingBy: 360) * .pi / 180, t = atan2(radiusX * sin(a), radiusY * cos(a))
        return .init(x: center.x + radiusX * cos(t), y: center.y + radiusY * sin(t))
    }

    /// The counter-clockwise sweep from `start` to `end` degrees, in (0, 360] (end before start wraps through 360; equal: a
    /// whole turn), and `start` reduced below 360. Each angle is reduced first, so any finite stored angle (1e308) stays finite;
    /// nil for an infinite or NaN one.
    public static func sweep(start: Double, end: Double) -> (start: Double, sweep: Double)? {
        guard start.isFinite, end.isFinite else { return nil }
        let s = start.truncatingRemainder(dividingBy: 360)
        var sweep = (end.truncatingRemainder(dividingBy: 360) - s).truncatingRemainder(dividingBy: 360); if sweep <= 0 { sweep += 360 }
        return (s, sweep)
    }

    /// An elliptical arc from `start` to `end` degrees counter-clockwise (`sweep`), one point per 3.75 degrees; none for an
    /// infinite or NaN angle.
    public static func ellipticalArc(center: ScenePoint, radiusX: Double, radiusY: Double, start: Double, end: Double) -> [ScenePoint] {
        guard let (start, sweep) = sweep(start: start, end: end) else { return [] }
        let count = max(2, Int((sweep / 3.75).rounded(.up)))
        return (0...count).map { ellipsePoint(center: center, radiusX: radiusX, radiusY: radiusY, degrees: start + sweep * Double($0) / Double(count)) }
    }

    /// A rectangle between two corners with elliptical corners of these radii (clamped to half the sides), counter-clockwise
    /// from the bottom edge, 8 lines per corner.
    public static func roundedRectangle(_ p: ScenePoint, _ q: ScenePoint, radiusX: Double, radiusY: Double) -> [ScenePoint] {
        let minX = min(p.x, q.x), maxX = max(p.x, q.x), minY = min(p.y, q.y), maxY = max(p.y, q.y)
        let rx = min(max(0, radiusX), (maxX - minX) / 2), ry = min(max(0, radiusY), (maxY - minY) / 2)
        guard rx > 0, ry > 0 else { return [.init(x: minX, y: minY), .init(x: maxX, y: minY), .init(x: maxX, y: maxY), .init(x: minX, y: maxY)] }
        let centres = [ScenePoint(x: maxX - rx, y: minY + ry), .init(x: maxX - rx, y: maxY - ry), .init(x: minX + rx, y: maxY - ry), .init(x: minX + rx, y: minY + ry)]
        return centres.enumerated().flatMap { k, c in
            (0...8).map { i in let a = (Double(k) * 90 - 90 + Double(i) * 11.25) * .pi / 180; return ScenePoint(x: c.x + rx * cos(a), y: c.y + ry * sin(a)) }
        }
    }
}
