import Foundation
import SwiftiumModel

public enum PlacementTool: String, CaseIterable, Sendable {
    case select = "Select", pin = "Pin", line = "Line", arc = "Arc", rectangle = "Rectangle", text = "Text", parameter = "Parameter", pad = "Pad", track = "Track", fill = "Fill", region = "Region"
    // editor-ux D3, D4.
    case polygon = "Polygon", bezier = "Bezier", ellipse = "Ellipse", ellipticalArc = "Elliptical Arc", pie = "Pie", roundRectangle = "Round Rectangle", textFrame = "Text Frame"
    case via = "Via", arcEdge = "Arc Edge", circle = "Full Circle"
    // The schematic editor's (editor-ux H6, `SheetViewer`).
    case wire = "Wire", bus = "Bus", busEntry = "Bus Entry", netLabel = "Net Label", powerPort = "Power Port", port = "Port", offSheet = "Off Sheet Connector"
    case noERC = "Generic No ERC", part = "Part", sheetSymbol = "Sheet Symbol", sheetEntry = "Sheet Entry", parameterSet = "Parameter Set"
    case differentialPair = "Differential Pair", blanket = "Blanket", harnessConnector = "Harness Connector", harnessEntry = "Harness Entry"
    case signalHarness = "Signal Harness", note = "Note", image = "Image"
}

/// Altium's multi-click placement (editor-ux D1): one click (tap) per point. An object of `count` points ends at its last
/// click; a path (polyline, track chain, region: no count) ends on right-click, Done, a double click or a second click on its
/// last point, with at least `minimum` points, else nothing is placed. The tool then starts the next object (repeat). Esc drops
/// the object in progress (a complete Bezier finishes) and leaves the tool (editor-ux F14: the viewer replaces the sequence).
/// From point `repeatsFrom` on, a point may repeat the one before (an elliptical arc's start on its Y radius point, its end on
/// its start; a Bezier's coincident control points): a later click there adds it, only a double click's second click ends.
public struct PlacementSequence: Sendable {
    public let count: Int?, minimum: Int, repeatsFrom: Int?
    public private(set) var points: [SchematicPoint] = []
    /// When the last point was added.
    private var added: Date?
    /// Where and when a click (or a double click) ended the last object: the other click of that double click (or tap) there,
    /// within `doubleClick`, adds nothing. Done and right-click leave none. The viewer clears it when the pointer moves away.
    public var ended: (point: SchematicPoint, at: Date)?
    public static let doubleClick: TimeInterval = 0.5
    public var inProgress: Bool { !points.isEmpty }

    public init(count: Int?, minimum: Int, repeatsFrom: Int? = nil) { self.count = count; self.minimum = minimum; self.repeatsFrom = repeatsFrom }
    /// The points each tool takes: centre, radius and start, end for an arc or pie; centre, X and Y radius for an ellipse,
    /// then start and end for an elliptical arc; two corners; start and end of an arc by edge; centre and radius of a full
    /// circle; one point; a path (a Bezier: start, control, end, then one end per smooth segment). Sheets: wires, buses, harnesses
    /// and blankets are paths, sheet symbols, harness connectors and notes two corners, a port an end and its length, the rest
    /// one point.
    public init(_ tool: PlacementTool) {
        switch tool {
        // A port: its anchored end, then its length (Altium, I6).
        case .image, .rectangle, .roundRectangle, .textFrame, .fill, .arcEdge, .circle, .sheetSymbol, .harnessConnector, .note, .port: self.init(count: 2, minimum: 2)
        case .arc, .pie, .ellipse: self.init(count: 3, minimum: 3)
        case .ellipticalArc: self.init(count: 5, minimum: 5, repeatsFrom: 3)
        // A blanket of two corners is their rectangle.
        case .line, .track, .wire, .bus, .signalHarness, .blanket: self.init(count: nil, minimum: 2)
        case .region, .polygon: self.init(count: nil, minimum: 3)
        case .bezier: self.init(count: nil, minimum: 3, repeatsFrom: 1)
        default: self.init(count: 1, minimum: 1)
        }
    }

    /// A click on `p` at `now`; returns the points of the object it finished.
    public mutating func click(_ p: SchematicPoint, at now: Date = .now) -> [SchematicPoint]? {
        if !inProgress, let e = ended, e.point == p, now.timeIntervalSince(e.at) < Self.doubleClick { ended = nil; return nil }
        if points.last == p, points.count < repeatsFrom ?? .max || added.map({ now.timeIntervalSince($0) < Self.doubleClick }) != false { return end(clicked: now) }
        points.append(p); added = now
        return points.count == count ? end(clicked: now) : nil
    }

    /// Backspace while routing: drops the last placed point (the first stays: the object remains in progress).
    public mutating func removeLast() { if points.count > 1 { points.removeLast() } }

    /// Ends the object in progress: its points when it has enough, else nil (nothing is placed). `clicked`: a click or double
    /// click at that time ended it.
    public mutating func end(clicked: Date? = nil) -> [SchematicPoint]? {
        guard inProgress else { return nil }
        defer { points = [] }
        ended = clicked.map { (points.last!, $0) }
        return points.count >= minimum ? points : nil
    }

    /// D5: the next pin or pad designator after `designator`: its numeric suffix plus one, keeping its zero padding (1, 2, 3;
    /// A1, A2; A09, A10). Without a numeric suffix it stays the same.
    public static func incremented(_ designator: String) -> String {
        let digits = designator.reversed().prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, let n = Int(String(digits.reversed())), n < .max else { return designator }
        let next = String(n + 1)
        return designator.dropLast(digits.count) + String(repeating: "0", count: max(0, digits.count - next.count)) + next
    }

    /// The first designator a placement gives: after the highest numbered one in the item (natural order), else "1".
    public static func first(after designators: [String]) -> String {
        designators.filter { $0.last?.isASCII == true && $0.last?.isNumber == true }
            .max { $0.localizedStandardCompare($1) == .orderedAscending }.map(incremented) ?? "1"
    }
}

public extension PlacementTool {
    /// One-point primitives and an unanchored port float under the pointer.
    var floats: Bool { self != .select && (PlacementSequence(self).count == 1 || self == .port) }
}

extension PlacementSequence {
    public func draftPoints(tool: PlacementTool, pointer: SchematicPoint?, grid: Double) throws -> [SchematicPoint] {
        var points = self.points + [pointer].compactMap { $0 }.filter { $0 != self.points.last || tool == .bezier && self.points.count == 2 }
        if points.count < 2 || tool == .bezier && points.count < 3 { return Self.defaultPoints(tool: tool, at: points.first ?? .init(), grid: grid) }
        if tool == .bezier { return try Self.smoothBezier(points) }
        if points.count < minimum {
            // Only the missing points: an arc's end a quarter turn after its start, a region's third vertex.
            let a = points[0], b = points[1], (dx, dy) = (b.x.subtractingReportingOverflow(a.x), b.y.subtractingReportingOverflow(a.y))
            let x = a.x.subtractingReportingOverflow(dy.partialValue), y = a.y.addingReportingOverflow(dx.partialValue)
            guard !dx.overflow, !dy.overflow, !x.overflow, !y.overflow else { throw CommandError.invalidArgument("Drawing extent overflow") }
            points.append(.init(x: x.partialValue, y: y.partialValue))
        }
        return points
    }
    /// Start, quadratic control, end, then further ends with the control mirrored through each joint.
    /// Degree elevation keeps Altium's cubic storage (4 + 3n points), rounded to the nearest tick.
    public static func smoothBezier(_ clicks: [SchematicPoint]) throws -> [SchematicPoint] {
        guard clicks.count >= 3 else { throw CommandError.invalidArgument("Not enough placement points") }
        func checked(_ result: (partialValue: Int64, overflow: Bool)) throws -> Int64 {
            guard !result.overflow else { throw CommandError.invalidArgument("Drawing extent overflow") }
            return result.partialValue
        }
        func reflected(_ control: Int64, through joint: Int64) throws -> Int64 {
            let delta = try checked(joint.subtractingReportingOverflow(control))
            return try checked(joint.addingReportingOverflow(delta))
        }
        func elevated(_ anchor: Int64, _ control: Int64) throws -> Int64 {
            let delta = try checked(control.subtractingReportingOverflow(anchor)), remainder = delta % 3
            // Divide before multiplying so a representable two-thirds offset does not overflow.
            let offset = delta / 3 * 2 + (remainder * 2 + remainder.signum()) / 3
            return try checked(anchor.addingReportingOverflow(offset))
        }
        var result = [clicks[0]], a = clicks[0], q = clicks[1]
        for b in clicks.dropFirst(2) {
            if result.count > 1 {
                q = try .init(x: reflected(q.x, through: a.x), y: reflected(q.y, through: a.y))
            }
            result.append(try .init(x: elevated(a.x, q.x), y: elevated(a.y, q.y)))
            result.append(try .init(x: elevated(b.x, q.x), y: elevated(b.y, q.y)))
            result.append(b); a = b
        }
        return result
    }
    /// The points of the tool's default object at `a` (Tab with nothing clicked): 4 by 2 grid steps, an arc of 90 degrees.
    public static func defaultPoints(tool: PlacementTool, at a: SchematicPoint, grid: Double) -> [SchematicPoint] {
        // A port keeps its own width there.
        guard !tool.floats else { return [a] }
        guard grid.isFinite else { return [a] }
        let step = Int64(min(max(1, grid), 100_000_000).rounded()).multipliedReportingOverflow(by: 4)
        let x = a.x.addingReportingOverflow(step.partialValue), y = a.y.addingReportingOverflow(step.partialValue / 2), y2 = a.y.addingReportingOverflow(step.partialValue)
        guard !step.overflow, !x.overflow, !y.overflow, !y2.overflow else { return [a] }
        switch PlacementSequence(tool).count {
        case 3 where tool == .ellipse: return [a, .init(x: x.partialValue, y: a.y), .init(x: a.x, y: y.partialValue)]
        case 3: return [a, .init(x: x.partialValue, y: a.y), .init(x: a.x, y: y2.partialValue)]
        case 5: return [a, .init(x: x.partialValue, y: a.y), .init(x: a.x, y: y.partialValue), .init(x: x.partialValue, y: a.y), .init(x: a.x, y: y.partialValue)]
        case nil where tool == .bezier: return [a, .init(x: a.x, y: y.partialValue), .init(x: x.partialValue, y: y.partialValue), .init(x: x.partialValue, y: a.y)]
        default: return tool == .region || tool == .polygon ? [a, .init(x: x.partialValue, y: a.y), .init(x: x.partialValue, y: y.partialValue), .init(x: a.x, y: y.partialValue)] : [a, .init(x: x.partialValue, y: y.partialValue)]
        }
    }
}
