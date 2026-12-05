import Foundation

extension SchematicNode {
    /// Convert within a graphics family. Coordinates stay exact except the new round corners and cubic controls.
    public func converted(to target: SchematicRecord, grid: Int64 = 1_000_000) throws(CommandError) -> SchematicNode {
        let families: [[SchematicRecord]] = [[.rectangle, .roundRectangle], [.arc, .ellipticalArc, .ellipse, .pie], [.line, .polyline, .polygon, .bezier]]
        guard let record, families.contains(where: { $0.contains(record) && $0.contains(target) }) else {
            throw .refused(reason: "Shape conversion must stay within the rectangle, arc or path family")
        }
        var node = self
        node.recordKind = target.rawValue; node.properties["RECORD"] = String(target.rawValue)
        func drop(_ keys: [String]) { for key in keys { node.properties[key] = nil } }
        func dropCoordinates(_ keys: [String]) { for key in keys { drop([key, key + "_FRAC"]) } }
        switch content {
        case let .rectangle(corner) where [.rectangle, .roundRectangle].contains(record):
            dropCoordinates(["CORNERXRADIUS", "CORNERYRADIUS"])
            if target == .roundRectangle {
                if record == .roundRectangle {
                    node[coordinate: "CORNERXRADIUS"] = self[coordinate: "CORNERXRADIUS"]
                    node[coordinate: "CORNERYRADIUS"] = self[coordinate: "CORNERYRADIUS"]
                } else {
                    guard grid > 0 else { throw .invalidArgument("Conversion grid must be positive") }
                    let width = abs(Int128(corner.x) - Int128(location.x)), height = abs(Int128(corner.y) - Int128(location.y))
                    let step = Int128(grid), radius = max(step, ((min(width, height) + step * 5) / (step * 10)) * step)
                    guard let radius = Int64(exactly: radius) else { throw .invalidArgument("Corner radius overflow") }
                    node[coordinate: "CORNERXRADIUS"] = radius; node[coordinate: "CORNERYRADIUS"] = radius
                }
            }
        case .arc, .ellipse:
            let x, y: Int64, start, end: Double
            switch content {
            case let .arc(rx, ry, s, e): (x, y, start, end) = (rx, ry, s, e)
            case let .ellipse(rx, ry): (x, y, start, end) = (rx, ry, 0, 360)
            default: throw .invalidArgument("Invalid arc geometry")
            }
            guard [.arc, .ellipticalArc, .ellipse, .pie].contains(record), x > 0, y > 0, start.isFinite, end.isFinite else {
                throw .invalidArgument("Conversion needs positive radii and finite angles")
            }
            dropCoordinates(["RADIUS", "SECONDARYRADIUS"]); drop(["STARTANGLE", "ENDANGLE"])
            if target == .ellipse { node.content = .ellipse(radiusX: x, radiusY: y) }
            else { node.content = .arc(radiusX: x, radiusY: target == .ellipticalArc ? (record == .arc || record == .pie ? x : y) : x, start: start, end: end) }
        case let .path(original, _) where [.line, .polyline, .polygon, .bezier].contains(record):
            var points = original
            guard points.count >= 2 else { throw .invalidArgument("Conversion needs at least two path points") }
            if record == .bezier {
                guard points.count >= 4, (points.count - 1) % 3 == 0 else { throw .refused(reason: "Bezier conversion needs complete cubic segments (3k + 1 points)") }
                if target != .bezier { points = stride(from: 0, to: points.count, by: 3).map { points[$0] } }
            }
            if target == .polygon, points.count < 3 { throw .refused(reason: "A polygon needs at least three points") }
            if target == .line, points.count != 2 { throw .refused(reason: "A line needs exactly two endpoints") }
            if target == .bezier, record != .bezier {
                if record == .polygon { points.append(points[0]) }
                var controls = [points[0]]
                for (a, b) in zip(points, points.dropFirst()) {
                    func control(_ n: Int128) -> SchematicPoint {
                        // ponytail: straight cubic controls round to the nearest tick; at most half a tick per coordinate.
                        func coordinate(_ a: Int64, _ b: Int64) -> Int64 {
                            let value = Int128(a) * (3 - n) + Int128(b) * n
                            return Int64((value + (value < 0 ? -1 : 1)) / 3)
                        }
                        return .init(x: coordinate(a.x, b.x), y: coordinate(a.y, b.y))
                    }
                    controls += [control(1), control(2), b]
                }
                points = controls
            }
            // Old vertex and endpoint keys must not survive a change of representation or vertex count.
            dropCoordinates(["CORNER.X", "CORNER.Y"]); drop(["LOCATIONCOUNT", "EXTRALOCATIONCOUNT"])
            for key in node.properties.keys {
                let plain = key.hasSuffix("_FRAC") ? String(key.dropLast(5)) : key
                if ["X", "Y", "EX", "EY"].contains(where: { plain.hasPrefix($0) && Int(plain.dropFirst($0.count)) != nil }) { node.properties[key] = nil }
            }
            node.content = .path(points, closed: target == .polygon)
            if target == .line { node.location = points[0] }
            if target != .polyline { drop(["STARTLINESHAPE", "ENDLINESHAPE", "LINESHAPESIZE"]) }
            if record == .polygon, target != .polygon { node.solid = false; node.transparent = false }
        default: throw .invalidArgument("Shape content does not match its graphics family")
        }
        drop(["LINESTYLE", "LINESTYLEEXT"])
        if [.bezier, .arc, .pie].contains(target) { node.lineStyle = 0 }
        return node
    }
}

extension Schematic {
    /// Replace a leaf's native record, retaining its painter position and ownership. Find the new ID by drawing index or UNIQUEID.
    @discardableResult
    public mutating func convert(_ id: SchematicNodeID, to draft: SchematicNode) throws(CommandError) -> SchematicNodeID {
        guard let old = nodes[id], let index = drawingOrder.firstIndex(of: id), let record = draft.record else { throw .invalidArgument("Missing shape or unknown conversion kind") }
        guard !nodes.ids.contains(where: { nodes[$0]?.parent == id }) else { throw .refused(reason: "A shape with owned children cannot be converted") }
        guard old.recordKind != draft.recordKind else { throw .invalidArgument("Use replace for a shape of the same kind") }
        _ = try old.converted(to: record)
        var node = try draft.converted(to: record)
        node.parent = old.parent; node.part = old.part; node.displayMode = old.displayMode
        node.properties["UNIQUEID"] = old.properties["UNIQUEID"]
        try nodes.remove(id); copiedRecords[id] = nil
        let added = nodes.append(node); drawingOrder[index] = added
        return added
    }
}
