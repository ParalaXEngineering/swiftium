import Foundation
import SwiftiumDerived
import SwiftiumModel

/// Read-only, two-click measurement state shared by all canvases.
public struct CanvasMeasurement: Sendable, Equatable {
    public private(set) var active = false
    public private(set) var start: ScenePoint?
    public private(set) var end: ScenePoint?
    public private(set) var complete = false
    public init() {}
    public mutating func begin() { active = true; start = nil; end = nil; complete = false }
    public mutating func cancel() { self = .init() }
    public mutating func click(_ point: ScenePoint, anchors: [ScenePoint], ticksPerPoint: Double) {
        guard active else { return }
        let point = ObjectSnap.nearest(anchors, to: point, ticksPerPoint: ticksPerPoint, reach: 6) ?? point
        if start == nil || complete { start = point; end = nil; complete = false }
        else { end = point; complete = true }
    }
    public mutating func hover(_ point: ScenePoint, anchors: [ScenePoint], ticksPerPoint: Double) {
        guard active, start != nil, !complete else { return }
        end = ObjectSnap.nearest(anchors, to: point, ticksPerPoint: ticksPerPoint, reach: 6) ?? point
    }
    public var dx: Double { guard let start, let end else { return 0 }; return end.x - start.x }
    public var dy: Double { guard let start, let end else { return 0 }; return end.y - start.y }
    public var distance: Double { hypot(dx, dy) }
    public func text(_ unit: LengthUnit, locale: Locale = .current) -> String {
        "Distance \(PropertyFormat.length(measured: distance, unit, locale: locale))   dX \(PropertyFormat.length(measured: dx, unit, locale: locale))   dY \(PropertyFormat.length(measured: dy, unit, locale: locale))"
    }
    public static func anchors(_ item: EditableLibraryItem, part: Int = 1, displayMode: Int = 0) -> [ScenePoint] {
        if let board = item.board { return anchors(board) }
        guard var sheet = item.schematic, let id = sheet.drawingOrder.first, var root = sheet.nodes[id],
              case let .component(_, _, reference) = root.content else { return [] }
        root.content = .component(currentPart: part, displayMode: displayMode, reference: reference)
        try? sheet.nodes.update(id, to: root)
        return anchors(sheet)
    }
    public static func anchors(_ board: Board) -> [ScenePoint] {
        PlacementSnap.anchors(in: board, targets: [.pads, .vias, .vertices])
    }
    public static func anchors(_ sheet: Schematic) -> [ScenePoint] {
        var points: [ScenePoint] = []
        for id in sheet.drawingOrder {
            guard let node = sheet.nodes[id], !node.hidden else { continue }
            if let pin = SchematicPin(id, node), SheetConnectivity.shows(pin, node, in: sheet) {
                points.append(.init(x: Double(pin.hotspot.x), y: Double(pin.hotspot.y)))
            } else if case let .path(vertices, _) = node.content {
                points += vertices.map { .init(x: Double($0.x), y: Double($0.y)) }
            }
        }
        return points
    }
}
