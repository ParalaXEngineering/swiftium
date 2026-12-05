import Foundation
import SwiftiumSession

/// A region's Outline field as a vertex table (pcb-properties P4): the Session's text "x, y; x, y arc cx, cy [cw]; ... unit"
/// (POSIX numbers, mil or mm, `ccw` accepted), each vertex starting a straight edge or an arc around its centre to the next
/// vertex; the last edge closes to the first. Cells keep their text as typed (no rounding until the Session parses it), and an
/// unedited table gives back the exact text it read, which the Session treats as no change. Computed points are whole ticks.
public struct PcbOutlineText: Equatable, Sendable {
    public struct Point: Equatable, Sendable {
        public var x, y: String
    }
    public struct Vertex: Equatable, Sendable {
        public var point: Point
        /// The arc's centre from this vertex to the next; nil for a straight edge.
        public var centre: Point?
        public var clockwise = false
    }
    public private(set) var vertices: [Vertex]
    /// The text's unit (its suffix, else the one given).
    public let unit: LengthUnit
    private let original: String, read: [Vertex]
    private static let posix = Locale(identifier: "en_US_POSIX")

    /// nil when `text` is not an outline (the view then edits it as text); `unit` when it names none.
    public init?(_ text: String, unit: LengthUnit = .mil) {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), unit = unit
        if let named = LengthUnit.allCases.first(where: { t.hasSuffix($0.rawValue) }) { unit = named; t.removeLast(named.rawValue.count) }
        func point(_ s: String) -> Point? {
            let xy = s.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard xy.count == 2, xy.allSatisfy({ PropertyFormat.parseLength($0, unit, locale: Self.posix) != nil }) else { return nil }
            return Point(x: xy[0], y: xy[1])
        }
        var vertices: [Vertex] = []
        for item in t.split(separator: ";") {
            let parts = item.components(separatedBy: "arc")
            guard parts.count <= 2, let p = point(parts[0]) else { return nil }
            guard parts.count == 2 else { vertices.append(Vertex(point: p)); continue }
            var arc = parts[1].trimmingCharacters(in: .whitespaces), clockwise = false
            if arc.hasSuffix("ccw") { arc.removeLast(3) } else if arc.hasSuffix("cw") { arc.removeLast(2); clockwise = true }
            guard let c = point(arc) else { return nil }
            vertices.append(Vertex(point: p, centre: c, clockwise: clockwise))
        }
        guard !vertices.isEmpty else { return nil }
        self.vertices = vertices; self.unit = unit; original = text; read = vertices
    }

    public var text: String {
        guard vertices != read else { return original }
        return vertices.map { v in
            "\(v.point.x), \(v.point.y)" + (v.centre.map { " arc \($0.x), \($0.y)" + (v.clockwise ? " cw" : "") } ?? "")
        }.joined(separator: "; ") + " " + unit.rawValue
    }

    /// A cell's text: `axis` 0 is x, 1 is y.
    public func coordinate(_ vertex: Int, _ axis: Int) -> String { axis == 0 ? vertices[vertex].point.x : vertices[vertex].point.y }

    /// A cell typed in `unit` (the field's), or with a mm or mil suffix; the locale's decimal separator is stored as a point, as
    /// `InspectorPointText.set` does.
    public mutating func set(_ value: String, vertex: Int, axis: Int, unit: LengthUnit, locale: Locale = Locale(identifier: "en_US_POSIX")) {
        var value = value.trimmingCharacters(in: .whitespaces)
        if let decimal = locale.decimalSeparator, decimal != ".", value.contains(decimal) {
            if let grouping = locale.groupingSeparator, !grouping.isEmpty { value = value.replacingOccurrences(of: grouping, with: "") }
            value = value.replacingOccurrences(of: decimal, with: ".")
        }
        if unit != self.unit, !value.isEmpty, !LengthUnit.allCases.contains(where: { value.lowercased().hasSuffix($0.rawValue) }) { value += unit.rawValue }
        if axis == 0 { vertices[vertex].point.x = value } else { vertices[vertex].point.y = value }
    }

    /// The edge from `vertex` to the next: "Line", or "Arc · r 100 mil" (its start's distance from the centre, as the modal
    /// writes lengths) with " cw" for a clockwise one.
    public func segment(_ vertex: Int, locale: Locale = .current) -> String {
        let v = vertices[vertex]
        guard v.centre != nil else { return "Line" }
        guard let p = ticks(v.point), let c = v.centre.flatMap(ticks) else { return "Arc" + (v.clockwise ? " cw" : "") }
        return "Arc · r " + PropertyFormat.length(measured: hypot(p.x - c.x, p.y - c.y), unit, locale: locale) + (v.clockwise ? " cw" : "")
    }

    /// A vertex after `vertex`, halving its edge: a straight edge at its midpoint, an arc at half its sweep on its circle, both
    /// halves keeping the centre and direction. Nothing while a coordinate of the edge does not parse.
    public mutating func insert(after vertex: Int) {
        let v = vertices[vertex], next = vertices[(vertex + 1) % vertices.count]
        guard let a = ticks(v.point), let b = ticks(next.point) else { return }
        var added = Vertex(point: v.point, centre: v.centre, clockwise: v.clockwise)
        if let centre = v.centre {
            guard let c = ticks(centre) else { return }
            let r0 = hypot(a.x - c.x, a.y - c.y), r1 = hypot(b.x - c.x, b.y - c.y), a0 = atan2(a.y - c.y, a.x - c.x)
            var sweep = (v.clockwise ? a0 - atan2(b.y - c.y, b.x - c.x) : atan2(b.y - c.y, b.x - c.x) - a0).truncatingRemainder(dividingBy: 2 * .pi)
            if sweep <= 0 { sweep += 2 * .pi }
            let mid = a0 + sweep / 2 * (v.clockwise ? -1 : 1), r = (r0 + r1) / 2
            // The whole-tick point whose radius keeps both halves ending on their circles (the Session allows a tick).
            added.point = whole(c.x + r * cos(mid), c.y + r * sin(mid)) { x, y in
                let rm = hypot(x - c.x, y - c.y); return max(abs(rm - r0), abs(r1 - rm))
            }
        } else {
            added.point = whole((a.x + b.x) / 2, (a.y + b.y) / 2) { _, _ in 0 }
        }
        vertices.insert(added, at: vertex + 1)
    }

    /// A region keeps at least 3 vertices.
    public var canRemove: Bool { vertices.count > 3 }
    /// Removes `vertex`; the edge before it, now ending elsewhere, becomes straight when it was an arc.
    public mutating func remove(vertex: Int) {
        guard canRemove else { return }
        vertices.remove(at: vertex)
        makeLine(vertex: (vertex + vertices.count - 1) % vertices.count)
    }

    /// The edge from `vertex` to the next becomes a 90 degree counterclockwise arc: its centre on the chord's left normal at half
    /// the chord's length from its midpoint (the whole tick keeping both ends on one circle). Nothing while a coordinate does not parse.
    public mutating func makeArc(vertex: Int) {
        guard let a = ticks(vertices[vertex].point), let b = ticks(vertices[(vertex + 1) % vertices.count].point) else { return }
        let dx = b.x - a.x, dy = b.y - a.y
        vertices[vertex].centre = whole((a.x + b.x - dy) / 2, (a.y + b.y + dx) / 2) { x, y in abs(hypot(a.x - x, a.y - y) - hypot(b.x - x, b.y - y)) }
        vertices[vertex].clockwise = false
    }
    /// The edge from `vertex` to the next becomes straight.
    public mutating func makeLine(vertex: Int) {
        guard vertices[vertex].centre != nil else { return }
        vertices[vertex].centre = nil; vertices[vertex].clockwise = false
    }

    private func ticks(_ p: Point) -> (x: Double, y: Double)? {
        guard let x = PropertyFormat.parseLength(p.x, unit, locale: Self.posix), let y = PropertyFormat.parseLength(p.y, unit, locale: Self.posix) else { return nil }
        return (Double(x), Double(y))
    }
    /// Of the whole ticks around (x, y), the one with the lowest `error`, as cells in the text's unit (exact digits, as the
    /// Session writes the outline).
    private func whole(_ x: Double, _ y: Double, error: (Double, Double) -> Double) -> Point {
        let candidates = [x.rounded(.down), x.rounded(.up)].flatMap { cx in [y.rounded(.down), y.rounded(.up)].map { (cx, $0) } }
        let best = candidates.min { (error($0.0, $0.1), hypot($0.0 - x, $0.1 - y)) < (error($1.0, $1.1), hypot($1.0 - x, $1.1 - y)) }!
        func n(_ t: Double) -> String { PropertyFormat.number(t / unit.ticks, digits: unit == .mm ? 7 : 4, locale: Self.posix) }
        return Point(x: n(best.0), y: n(best.1))
    }
}
