import Foundation
import SwiftiumDerived

/// The selection as the canvas draws it: scene objects encoded in the board's own render pass (like the net highlight), so it
/// moves with the board. Sizes that stay constant on screen (lines, dashes, handles) are built for the current zoom.
public struct SelectionOverlay: Sendable {
    /// The selection's own identity, carried by the drawn frame, dash and handle objects.
    public var identity: SceneIdentity
    /// PCB: the selected shapes, tinted. Schematic: a selected line's (wire, bus) segments, banded green a point each side.
    public var shapes: [PCBSceneObject] = []
    /// Schematic: owner bounds, each a dashed rectangle, with handles at the corners and edge midpoints of their union.
    public var boxes: [SceneBounds] = []
    /// Handles at these points (a line's vertices; the library editor's editing handles, editor-ux D6) instead of the boxes'
    /// handles; PCB shapes get handles only from here.
    public var handles: [ScenePoint]?
    public var schematic = false

    public static let tint = SceneColor(red: 1, green: 1, blue: 1, alpha: 0.45), frame = SceneColor(red: 1, green: 1, blue: 1, alpha: 0.9)
    /// Bright green, close to Altium's default schematic selection colour.
    public static let green = SceneColor(red: 0, green: 0.9, blue: 0)
    /// PCB: the palette's selection colour (`PCBPalette.selection`, white by default). Schematic: the theme's
    /// (`DisplaySettings.selection`).
    public var color: SceneColor?

    public init(identity: SceneIdentity, shapes: [PCBSceneObject] = [], boxes: [SceneBounds] = [], handles: [ScenePoint]? = nil,
                schematic: Bool = false, color: SceneColor? = nil) {
        self.identity = identity; self.shapes = shapes; self.boxes = boxes; self.handles = handles
        self.schematic = schematic; self.color = color
    }

    /// The PCB colour (white unless set) at the tint (0.45) or frame (0.9) alpha.
    private func shade(_ alpha: Float) -> SceneColor { let c = color ?? Self.frame; return SceneColor(red: c.red, green: c.green, blue: c.blue, alpha: alpha) }
    private var accent: SceneColor { color ?? Self.green }

    /// What Zoom to Selection frames.
    public var bounds: SceneBounds {
        var b = SceneBounds.empty
        // DF-971: shape by shape without corner lists, not one array of every corner (0.43 s for a whole-board selection's 283k
        // shapes in Debug). `while` through the pointer: Debug iterates arrays through generic witnesses and copies their elements.
        shapes.withUnsafeBufferPointer { shapes in
            guard let base = shapes.baseAddress else { return }
            var i = 0
            while i < shapes.count { (base + i).pointee.geometry.include(into: &b); i += 1 }
        }
        for box in boxes { b.include(ScenePoint(x: box.minX, y: box.minY)); b.include(ScenePoint(x: box.maxX, y: box.maxY)) }
        return b
    }

    /// Everything drawn when one view point spans `unit` world ticks (`scale` device pixels).
    public func objects(unit: Double, scale: Double = 1) -> [PCBSceneObject] { tinted + decorations(unit: unit, scale: scale) }

    /// PCB: the selected shapes tinted, independent of zoom (built once per selection).
    public var tinted: [PCBSceneObject] {
        schematic ? [] : shapes.map { var tinted = $0; tinted.color = shade(0.45); return tinted }
    }

    /// The screen-sized decorations at `unit` world ticks per view point: the PCB frame, schematic dashes, 7-point handles and
    /// wire bands, lines one point wide, dashes 4 on 3 off. Handles and solid frame lines are pixel-sized (`scale` device
    /// pixels per point) and hold at any zoom; dashes (their steps run along the edge in points) and bands (a world width plus
    /// two points) keep `unit`, so a zoom sets them again.
    public func decorations(unit: Double, scale: Double = 1) -> [PCBSceneObject] {
        var out: [PCBSceneObject] = []
        func line(_ a: ScenePoint, _ b: ScenePoint, _ color: SceneColor, pixelSized: Bool) {
            var line = PCBSceneObject(identity: identity, layer: .schematic, geometry: .track(start: a, end: b, width: pixelSized ? scale : unit), color: color)
            line.pixelSized = pixelSized; out.append(line)
        }
        func rectangle(_ b: SceneBounds, dashed: Bool, _ color: SceneColor) {
            let c = [ScenePoint(x: b.minX, y: b.minY), .init(x: b.maxX, y: b.minY), .init(x: b.maxX, y: b.maxY), .init(x: b.minX, y: b.maxY)]
            for (a, e) in zip(c, c.dropFirst() + [c[0]]) {
                let length = hypot(e.x - a.x, e.y - a.y), step = 7 * unit
                // ponytail: an edge of more than 2,000 dashes on screen is drawn solid.
                guard dashed, length / step < 2_000 else { line(a, e, color, pixelSized: true); continue }
                func at(_ t: Double) -> ScenePoint { .init(x: a.x + (e.x - a.x) * t / length, y: a.y + (e.y - a.y) * t / length) }
                for t in stride(from: 0, to: length, by: step) { line(at(t), at(min(length, t + 4 * unit)), color, pixelSized: false) }
            }
        }
        /// A 7-point square with a 3-point centre in `inner`, so it shows on the selection band and tint it sits on.
        func handle(_ p: ScenePoint, _ color: SceneColor, _ inner: SceneColor) {
            for (size, c) in [(7.0, color), (3.0, inner)] {
                var square = PCBSceneObject(identity: identity, layer: .schematic, geometry: .pad(center: p, size: .init(x: size * scale, y: size * scale), rotation: 0, shape: 2, cornerRadius: 0), color: c)
                square.pixelSized = true; out.append(square)
            }
        }
        let all = bounds
        if schematic {
            for shape in shapes {
                var band = shape; band.color = SceneColor(red: accent.red, green: accent.green, blue: accent.blue, alpha: 0.6)
                switch shape.geometry {
                case let .track(a, b, width): band.geometry = .track(start: a, end: b, width: width + 2 * unit)
                case let .arc(center, radius, start, end, width): band.geometry = .arc(center: center, radius: radius, startAngle: start, endAngle: end, width: width + 2 * unit)
                default: break
                }
                band.layer = .schematic; out.append(band)
            }
            for b in boxes where !b.isEmpty { rectangle(b, dashed: true, accent) }
            var points = handles ?? []
            if handles == nil, !all.isEmpty {
                for x in [all.minX, all.center.x, all.maxX] { for y in [all.minY, all.center.y, all.maxY] where x != all.center.x || y != all.center.y { points.append(.init(x: x, y: y)) } }
            }
            for p in points {
                handle(p, accent, .init(red: 1, green: 1, blue: 1))
            }
        } else {
            for p in handles ?? [] {
                handle(p, shade(0.9), .init(red: 0, green: 0, blue: 0))
            }
        }
        return out
    }
}
