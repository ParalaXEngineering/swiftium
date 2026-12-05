import Foundation
import SwiftiumModel
import SwiftiumDerived

/// Grid and object capture use drawing ticks; capture reach stays in screen points.
public enum PlacementSnap {
    public enum Target: String, Codable, Sendable { case pads, vias, vertices, arcs, midpoints }
    public struct Options: Codable, Sendable {
        public var grid: Double?, enabled: Bool?, objects: [Target]?, ticksPerPoint: Double?, reach: Double?
        public init(grid: Double? = nil, enabled: Bool? = nil, objects: [Target]? = nil, ticksPerPoint: Double? = nil, reach: Double? = nil) {
            self.grid = grid; self.enabled = enabled; self.objects = objects; self.ticksPerPoint = ticksPerPoint; self.reach = reach
        }
        public func validate() throws(CommandError) {
            if let grid { guard grid.isFinite, grid >= 1, grid <= 100_000_000 else { throw .invalidArgument("Invalid snap grid") } }
            if let ticksPerPoint { guard ticksPerPoint.isFinite, ticksPerPoint > 0 else { throw .invalidArgument("Invalid snap scale") } }
            if let reach { guard reach.isFinite, reach >= 0 else { throw .invalidArgument("Invalid snap reach") } }
        }
    }
    public static func grid(_ point: ScenePoint, step: Double, enabled: Bool = true) -> SchematicPoint? {
        guard !enabled || step.isFinite else { return nil }
        let step = enabled ? max(1, step) : 1
        let x = ((point.x / step).rounded() * step).rounded(), y = ((point.y / step).rounded() * step).rounded()
        guard x.isFinite, y.isFinite, x > Double(Int64.min), x < Double(Int64.max), y > Double(Int64.min), y < Double(Int64.max) else { return nil }
        return .init(x: Int64(x), y: Int64(y))
    }
    public static func anchors(in board: Board, targets: [Target], visible: Set<LibraryObjectID>? = nil, excluding: Set<LibraryObjectID> = []) -> [ScenePoint] {
        func includes(_ id: LibraryObjectID) -> Bool { !excluding.contains(id) && (visible?.contains(id) ?? true) }
        var points: [ScenePoint] = []
        if targets.contains(.pads) { for id in board.pads.ids where includes(.pad(id)) { if let pad = board.pads[id] { points.append(.init(x: Double(pad.x), y: Double(pad.y))) } } }
        if targets.contains(.vias) { for id in board.vias.ids where includes(.via(id)) { if let via = board.vias[id] { points.append(.init(x: Double(via.x), y: Double(via.y))) } } }
        if targets.contains(.vertices) { for id in board.tracks.ids where includes(.track(id)) { if let track = board.tracks[id] { points += [.init(x: Double(track.startX), y: Double(track.startY)), .init(x: Double(track.endX), y: Double(track.endY))] } } }
        if targets.contains(.midpoints) { for id in board.tracks.ids where includes(.track(id)) { if let t = board.tracks[id] { points.append(.init(x: Double(t.startX + t.endX) / 2, y: Double(t.startY + t.endY) / 2)) } } }
        if targets.contains(.arcs) { for id in board.arcs.ids where includes(.arc(id)) {
            guard let arc = board.arcs[id] else { continue }
            let center = ScenePoint(x: Double(arc.centerX), y: Double(arc.centerY))
            points += [center] + [arc.startAngle, arc.endAngle].map { SchematicCurves.ellipsePoint(center: center, radiusX: Double(arc.radius), radiusY: Double(arc.radius), degrees: $0) }
        } }
        return points
    }
    public static func point(_ point: ScenePoint, options: Options, anchors: [ScenePoint] = []) -> (point: SchematicPoint, marker: ScenePoint?)? {
        guard (try? options.validate()) != nil else { return nil }
        if let target = ObjectSnap.nearest(anchors, to: point, ticksPerPoint: options.ticksPerPoint ?? 1, reach: options.reach ?? 5),
           let snapped = grid(target, step: 1, enabled: false) { return (snapped, target) }
        return grid(point, step: options.grid ?? 1_000_000, enabled: options.enabled ?? true).map { ($0, nil) }
    }
    /// Scripts with no snap options retain their exact input coordinates.
    public static func points(_ points: [SchematicPoint], options: Options?, board: Board? = nil) throws(CommandError) -> [SchematicPoint] {
        guard let options else { return points }
        try options.validate()
        let anchors = board.map { anchors(in: $0, targets: options.objects ?? []) } ?? []
        return try points.map { p throws(CommandError) in
            guard let snapped = point(.init(x: Double(p.x), y: Double(p.y)), options: options, anchors: anchors) else { throw .invalidArgument("Drawing coordinates exceed the supported range") }
            return snapped.point
        }
    }
}
