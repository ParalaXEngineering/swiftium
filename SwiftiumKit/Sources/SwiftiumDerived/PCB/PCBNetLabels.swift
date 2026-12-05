import CoreText
import Foundation
import SwiftiumModel

/// Screen-only, single centered labels; the existing SceneText renderer supplies the glyphs.
public enum PCBNetLabels {
    public static let maximumTicksPerPoint = 10_000.0
    public static let minimumPointHeight = 7.0
    public static let minimumSameNetPointSpacing = 150.0

    private struct Endpoint: Hashable {
        var net: NetID
        var layer: SceneLayer
        var point: ScenePoint
    }

    private static func clipped(_ a: ScenePoint, _ b: ScenePoint, to visible: SceneBounds) -> (ScenePoint, ScenePoint)? {
        guard [a.x, a.y, b.x, b.y].allSatisfy(\.isFinite) else { return nil }
        var lower = 0.0, upper = 1.0
        for (origin, delta, low, high) in [(a.x, b.x-a.x, visible.minX, visible.maxX), (a.y, b.y-a.y, visible.minY, visible.maxY)] {
            if delta == 0 {
                guard origin >= low, origin <= high else { return nil }
            } else {
                let t = (low-origin)/delta, u = (high-origin)/delta
                lower = max(lower, min(t,u)); upper = min(upper, max(t,u))
                guard lower < upper else { return nil }
            }
        }
        return (.init(x: a.x+(b.x-a.x)*lower, y: a.y+(b.y-a.y)*lower),
                .init(x: a.x+(b.x-a.x)*upper, y: a.y+(b.y-a.y)*upper))
    }

    public static func labels(objects: [PCBSceneObject], netNames: [NetID: String], visible: SceneBounds,
                              ticksPerPoint: Double, padDesignators: [PrimitiveRef: String] = [:]) -> [PCBSceneObject] {
        guard !Task.isCancelled, ticksPerPoint.isFinite, ticksPerPoint > 0, ticksPerPoint <= maximumTicksPerPoint, !visible.isEmpty else { return [] }
        var widths: [String: Double] = [:]
        func width(_ name: String) -> Double {
            if let cached = widths[name] { return cached }
            let text = SceneText(anchor: .init(x: 0, y: 0), height: 100, strokeWidth: 0, rotation: 0,
                                 mirrored: false, kind: 0, font: "", text: name, justification: 4)
            let result = CTLineGetTypographicBounds(text.coreTextLine(pixelHeight: 100), nil, nil, nil) / 100
            widths[name] = result
            return result
        }
        let candidates = objects.filter { object in
            guard !Task.isCancelled else { return false }
            let family = object.layer.rawValue & 0xFFFF_0000
            guard family == 0x0100_0000 || family == 0x0101_0000 else { return false }
            let bounds = SceneHit.bounds(object.geometry)
            guard [bounds.minX, bounds.minY, bounds.maxX, bounds.maxY].allSatisfy({ $0.isFinite && abs($0) < 0x1p62 }) else { return false }
            return bounds.maxX >= visible.minX && bounds.minX <= visible.maxX &&
                bounds.maxY >= visible.minY && bounds.minY <= visible.maxY
        }
        func label(_ object: PCBSceneObject) -> (object: PCBSceneObject, box: SceneBounds)? {
            guard let net = object.net, let name = netNames[net], !name.isEmpty else { return nil }
            var center: ScenePoint, length: Double, height: Double, rotation: Double
            switch object.geometry {
            case let .track(a, b, w) where object.identity.kind == .tracks:
                guard let (a,b) = clipped(a, b, to: visible) else { return nil }
                center = .init(x: (a.x+b.x)/2, y: (a.y+b.y)/2)
                length = hypot(b.x-a.x, b.y-a.y)*0.85; height = w*0.7
                rotation = atan2(b.y-a.y, b.x-a.x)*180 / .pi
            case let .pad(c, size, angle, _, _) where object.identity.kind == .pads:
                center = c; length = max(size.x, size.y)*0.65; height = min(size.x, size.y)*0.65
                rotation = angle + (size.y > size.x ? 90 : 0)
                // Keep the label above the drill, in the remaining copper band.
                if !object.holes.isEmpty {
                    // Hole extent across the label (normal n), so a slot along the label leaves its band.
                    let a = rotation * .pi/180, n = (x: -sin(a), y: cos(a))
                    let reach = object.holes.map { h -> Double in
                        let t = h.rotation * .pi/180, along = abs(cos(t)*n.x + sin(t)*n.y), across = abs(-sin(t)*n.x + cos(t)*n.y)
                        return abs((h.center.x-c.x)*n.x + (h.center.y-c.y)*n.y) + (h.size.x*along + h.size.y*across)/2
                    }.max() ?? 0
                    let band = min(size.x, size.y)/2 - reach
                    height = min(height, band*0.65); length *= 0.7
                    let offset = reach + band/2
                    center = .init(x: c.x+n.x*offset, y: c.y+n.y*offset)
                }
            default: return nil
            }
            guard [center.x, center.y, length, height, rotation].allSatisfy(\.isFinite), length > 0,
                  height/ticksPerPoint >= minimumPointHeight else { return nil }
            var value = name
            if let ref = object.identity.pcb, let number = padDesignators[ref], !number.isEmpty,
               min(height, length/width(number + " " + name))/ticksPerPoint >= minimumPointHeight { value = number + " " + name }
            let advance = width(value)
            guard advance > 0 else { return nil }
            height = min(height, length/advance)
            guard height/ticksPerPoint >= minimumPointHeight else { return nil }
            rotation = rotation.truncatingRemainder(dividingBy: 180)
            if rotation > 90 { rotation -= 180 }; if rotation < -90 { rotation += 180 }
            let a = rotation * .pi/180
            var corners: [ScenePoint] = []
            for x in [-height*advance/2, height*advance/2] { for y in [-height/2, height/2] {
                corners.append(.init(x: center.x+x*cos(a)-y*sin(a), y: center.y+x*sin(a)+y*cos(a)))
            } }
            guard corners.allSatisfy({ visible.minX <= $0.x && $0.x <= visible.maxX && visible.minY <= $0.y && $0.y <= visible.maxY &&
                SceneHit.hits(object, at: $0, tolerance: 0) }) else { return nil }
            var label = object
            label.holes = []
            label.geometry = .text(.init(anchor: center, height: height, strokeWidth: height/10, rotation: rotation,
                                         mirrored: false, kind: 0, font: "", text: value, justification: 4))
            label.color = .init(red: 1, green: 1, blue: 1)
            var box = SceneBounds.empty
            for corner in corners { box.include(corner) }
            return (label, box)
        }
        guard !Task.isCancelled else { return [] }
        let pads = candidates.filter { $0.identity.kind == .pads }.map { (object: $0, box: SceneHit.bounds($0.geometry)) }
        func indexed(_ box: SceneBounds) -> BoundingBox {
            BoundingBox(minX: Int64(floor(box.minX)), minY: Int64(floor(box.minY)),
                        maxX: Int64(ceil(box.maxX)), maxY: Int64(ceil(box.maxY)))
        }
        let padIndex = PackedRTree(pads.map { indexed($0.box) }, pads.indices.map { PrimitiveRef(.pads, UInt32($0)) })
        var placed: [(object: PCBSceneObject, box: SceneBounds)] = []
        var labelled = Set<SceneIdentity>()
        func overlaps(_ a: SceneBounds, _ b: SceneBounds) -> Bool {
            a.minX <= b.maxX && b.minX <= a.maxX && a.minY <= b.maxY && b.minY <= a.maxY
        }
        func place(_ candidate: (object: PCBSceneObject, box: SceneBounds), track: Bool) -> Bool {
            guard !labelled.contains(candidate.object.identity),
                  !placed.contains(where: { overlaps($0.box, candidate.box) }) else { return false }
            var blocked = false
            padIndex.forEach(intersecting: indexed(candidate.box)) { ref in
                let pad = pads[Int(ref.slot)].object
                if !blocked, pad.identity != candidate.object.identity,
                   SceneHit.intersects(pad, rectangle: candidate.box, enclosing: false) { blocked = true }
            }
            guard !blocked else { return false }
            if track, case let .text(text) = candidate.object.geometry {
                let spacing = minimumSameNetPointSpacing*ticksPerPoint
                guard !placed.contains(where: {
                    guard $0.object.net == candidate.object.net, case let .text(other) = $0.object.geometry else { return false }
                    return hypot(text.anchor.x-other.anchor.x, text.anchor.y-other.anchor.y) < spacing
                }) else { return false }
            }
            placed.append(candidate); labelled.insert(candidate.object.identity)
            return true
        }
        for pad in pads where !labelled.contains(pad.object.identity) {
            guard !Task.isCancelled else { return [] }
            if let candidate = label(pad.object) { _ = place(candidate, track: false) }
        }

        // Only viewport segments participate; the index finds endpoint-to-interior contacts too.
        var segments: [(object: PCBSceneObject, a: ScenePoint, b: ScenePoint, endpoints: [Endpoint], length: Double)] = []
        var adjoining: [Endpoint: [Int]] = [:]
        for object in candidates {
            guard !Task.isCancelled else { return [] }
            guard object.identity.kind == .tracks, let net = object.net, let name = netNames[net], !name.isEmpty,
                  case let .track(a,b,_) = object.geometry, let (c,d) = clipped(a, b, to: visible), c != d else { continue }
            let ends = [Endpoint(net: net, layer: object.layer, point: a), Endpoint(net: net, layer: object.layer, point: b)]
                .filter { visible.minX <= $0.point.x && $0.point.x <= visible.maxX && visible.minY <= $0.point.y && $0.point.y <= visible.maxY }
            for end in ends { adjoining[end, default: []].append(segments.count) }
            segments.append((object, a, b, ends, hypot(d.x-c.x, d.y-c.y)))
        }
        guard !Task.isCancelled else { return [] }
        let segmentIndex = PackedRTree(segments.map {
            indexed(.init(minX: min($0.a.x, $0.b.x), minY: min($0.a.y, $0.b.y),
                          maxX: max($0.a.x, $0.b.x), maxY: max($0.a.y, $0.b.y)))
        }, segments.indices.map { PrimitiveRef(.tracks, UInt32($0)) })
        for end in Array(adjoining.keys) {
            guard !Task.isCancelled else { return [] }
            let point = SceneBounds(minX: end.point.x, minY: end.point.y, maxX: end.point.x, maxY: end.point.y)
            segmentIndex.forEach(intersecting: indexed(point)) { ref in
                let j = Int(ref.slot), segment = segments[j]
                guard segment.object.net == end.net, segment.object.layer == end.layer,
                      !adjoining[end]!.contains(j) else { return }
                let dx = segment.b.x-segment.a.x, dy = segment.b.y-segment.a.y
                let px = end.point.x-segment.a.x, py = end.point.y-segment.a.y, along = px*dx + py*dy
                // Bounding boxes supply candidates; contacts must lie on the actual centreline.
                guard along > 0, along < dx*dx + dy*dy, px*dy == py*dx else { return }
                adjoining[end]!.append(j); segments[j].endpoints.append(end)
            }
        }
        var visited = Set<Int>(), runs: [(segments: [Int], length: Double)] = []
        for i in segments.indices where !visited.contains(i) {
            guard !Task.isCancelled else { return [] }
            var pending = [i], run: [Int] = [], length = 0.0
            visited.insert(i)
            while let next = pending.popLast() {
                guard !Task.isCancelled else { return [] }
                run.append(next); length += segments[next].length
                for end in segments[next].endpoints {
                    for neighbour in adjoining.removeValue(forKey: end) ?? [] where visited.insert(neighbour).inserted {
                        pending.append(neighbour)
                    }
                }
            }
            run.sort { segments[$0].length == segments[$1].length ? $0 < $1 : segments[$0].length > segments[$1].length }
            runs.append((run, length))
        }
        guard !Task.isCancelled else { return [] }
        runs.sort { $0.length == $1.length ? $0.segments[0] < $1.segments[0] : $0.length > $1.length }
        for run in runs {
            guard !Task.isCancelled else { return [] }
            for i in run.segments {
                guard !Task.isCancelled else { return [] }
                if let candidate = label(segments[i].object), place(candidate, track: true) { break }
            }
        }
        return placed.map(\.object)
    }
}

public extension PCBPicker {
    /// Padded viewport lookup, reusable across pans; placement still uses the actual viewport.
    func netLabelCandidates(in area: SceneBounds, currentLayer: PcbLayer? = nil) -> [PCBSceneObject] {
        guard !area.isEmpty, [area.minX, area.minY, area.maxX, area.maxY].allSatisfy({ $0.isFinite && abs($0) < 0x1p62 }) else { return [] }
        let rect = BoundingBox(minX: Int64(floor(area.minX)), minY: Int64(floor(area.minY)),
                               maxX: Int64(ceil(area.maxX)), maxY: Int64(ceil(area.maxY)))
        var refs = Set<PrimitiveRef>()
        for layer in index.layers {
            guard !Task.isCancelled else { return [] }
            index.forEach(on: layer, intersecting: rect) { ref in
                guard !Task.isCancelled else { return }
                if ref.kind == .pads || ref.kind == .tracks { refs.insert(ref) }
            }
        }
        return refs.flatMap { objects(of: $0) }.sorted().map { scene.objects[Int($0)] }
            .filter { currentLayer == nil || $0.layer.pcb == currentLayer }
    }

    /// Reuse the board's index and scene lookup: panning never scans the whole scene.
    /// Select the current layer's copper instance before deduplicating multi-layer pads; placement stays inside the actual viewport.
    func netLabels(in visible: SceneBounds, ticksPerPoint: Double, currentLayer: PcbLayer? = nil,
                   candidateBounds: SceneBounds? = nil, candidateObjects: [PCBSceneObject]? = nil) -> [PCBSceneObject] {
        let area = candidateBounds ?? visible
        guard !Task.isCancelled, ticksPerPoint.isFinite, ticksPerPoint > 0, ticksPerPoint <= PCBNetLabels.maximumTicksPerPoint,
              !visible.isEmpty, !area.isEmpty,
              [visible.minX, visible.minY, visible.maxX, visible.maxY, area.minX, area.minY, area.maxX, area.maxY]
                .allSatisfy({ $0.isFinite && abs($0) < 0x1p62 }) else { return [] }
        let candidates = candidateObjects ?? netLabelCandidates(in: area, currentLayer: currentLayer)
        var names: [NetID: String] = [:], numbers: [PrimitiveRef: String] = [:]
        for object in candidates {
            guard !Task.isCancelled else { return [] }
            if let net = object.net { names[net] = board.nets[net]?.name }
            if let ref = object.identity.pcb, ref.kind == .pads { numbers[ref] = board.pads.columns.designator[Int(ref.slot)] }
        }
        return PCBNetLabels.labels(objects: candidates, netNames: names, visible: visible, ticksPerPoint: ticksPerPoint, padDesignators: numbers)
    }
}
