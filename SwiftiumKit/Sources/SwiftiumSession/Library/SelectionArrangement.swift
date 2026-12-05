import SwiftiumDerived
import SwiftiumModel

public enum SelectionArrangement: String, CaseIterable, Codable, Sendable {
    case left, right, top, bottom, horizontalCenters, verticalCenters, horizontalGaps, verticalGaps, grid

    public var title: String {
        switch self {
        case .left: "Align Left"; case .right: "Align Right"; case .top: "Align Top"; case .bottom: "Align Bottom"
        case .horizontalCenters: "Align Horizontal Centres"; case .verticalCenters: "Align Vertical Centres"
        case .horizontalGaps: "Distribute Horizontally"; case .verticalGaps: "Distribute Vertically"; case .grid: "Align to Grid"
        }
    }

    /// Offsets are computed from the original selection, then quantized at each object's origin.
    public func offsets(bounds: [SceneBounds], origins: [ScenePoint], grid: Double) throws(CommandError) -> [SchematicPoint] {
        guard bounds.count == origins.count, !bounds.isEmpty, bounds.allSatisfy({ !$0.isEmpty }),
              grid.isFinite, grid >= 1, grid <= 100_000_000 else { throw .invalidArgument("Select objects with geometry and a valid snap grid") }
        var outer = SceneBounds.empty
        for box in bounds { outer.include(box) }
        var delta = Array(repeating: ScenePoint(x: 0, y: 0), count: bounds.count)
        let horizontal = self == .horizontalGaps
        if horizontal || self == .verticalGaps {
            guard bounds.count >= 3 else { return delta.map { _ in .init() } }
            let order = bounds.indices.sorted {
                let a = horizontal ? bounds[$0].minX : bounds[$0].minY, b = horizontal ? bounds[$1].minX : bounds[$1].minY
                return a == b ? $0 < $1 : a < b
            }
            let size = bounds.reduce(0) { $0 + (horizontal ? $1.width : $1.height) }
            // ponytail: indivisible gap targets round to the snap grid, within one grid step.
            let gap = ((horizontal ? outer.width : outer.height) - size) / Double(bounds.count - 1)
            var position = horizontal ? outer.minX : outer.minY
            for i in order {
                if horizontal { delta[i].x = position - bounds[i].minX } else { delta[i].y = position - bounds[i].minY }
                position += (horizontal ? bounds[i].width : bounds[i].height) + gap
            }
        } else {
            for i in bounds.indices {
                switch self {
                case .left: delta[i].x = outer.minX - bounds[i].minX
                case .right: delta[i].x = outer.maxX - bounds[i].maxX
                case .top: delta[i].y = outer.maxY - bounds[i].maxY
                case .bottom: delta[i].y = outer.minY - bounds[i].minY
                case .horizontalCenters: delta[i].x = outer.center.x - bounds[i].center.x
                case .verticalCenters: delta[i].y = outer.center.y - bounds[i].center.y
                default: break
                }
            }
        }
        return try bounds.indices.map { i throws(CommandError) in
            let x = self == .grid || [.left, .right, .horizontalCenters, .horizontalGaps].contains(self)
            let y = self == .grid || [.top, .bottom, .verticalCenters, .verticalGaps].contains(self)
            guard let before = PlacementSnap.grid(origins[i], step: 1, enabled: false),
                  let after = PlacementSnap.grid(.init(x: x ? origins[i].x + delta[i].x : origins[i].x,
                                                       y: y ? origins[i].y + delta[i].y : origins[i].y), step: grid) else {
                throw .invalidArgument("Arrangement exceeds drawing coordinates")
            }
            return try LibraryInteraction.offset(from: before, to: .init(x: x ? after.x : before.x, y: y ? after.y : before.y))
        }
    }
}

extension SheetInteraction {
    public static func arrange(_ ids: [SchematicNodeID], in sheet: Schematic, mode: SelectionArrangement, grid: Double,
                               context: SchematicProjectContext = .init(), sourceName: String? = nil) throws -> [SchematicEdit] {
        let selected = Set(ids)
        // An owner's descendants follow its drag; never move them twice.
        let roots = ids.filter { id in
            var parent = sheet.nodes[id]?.parent
            while let p = parent { if selected.contains(p) { return false }; parent = sheet.nodes[p]?.parent }
            return true
        }.reduce(into: [SchematicNodeID]()) { if !$0.contains($1) { $0.append($1) } }.sorted {
            // Connection-driving drags must precede labels they can carry along a wire.
            (sheet.nodes[$0]?.record == .netLabel ? 1 : 0, $0.slot) < (sheet.nodes[$1]?.record == .netLabel ? 1 : 0, $1.slot)
        }
        func bounds(_ sheet: Schematic) -> [SchematicNodeID: SceneBounds] {
            let scene = SchematicSceneBuilder.build(sheet, text: context.text, sourceName: sourceName, variant: context.variant)
            var boxes = Dictionary(uniqueKeysWithValues: roots.map { ($0, SceneBounds.empty) })
            for object in scene.objects {
                var id = object.identity.schematic
                while let current = id {
                    if boxes[current] != nil {
                        for point in object.geometry.boundsCorners(textAdvance: 0.62) { boxes[current]!.include(point) }
                        break
                    }
                    id = sheet.nodes[current]?.parent
                }
            }
            return boxes
        }
        let boxes = bounds(sheet)
        func origin(_ id: SchematicNodeID, in sheet: Schematic) throws -> SchematicPoint {
            guard let node = sheet.nodes[id], node.record != .sheet else { throw CommandError.refused(reason: "A selected object is no longer movable") }
            if case let .path(points, _) = node.content { return points.first ?? node.location }
            return node.location
        }
        let origins = try roots.map { id -> ScenePoint in
            let point = try origin(id, in: sheet)
            return .init(x: Double(point.x), y: Double(point.y))
        }
        let offsets = try mode.offsets(bounds: roots.map { boxes[$0]! }, origins: origins, grid: grid)
        let targets = roots.indices.map { SchematicPoint(x: Int64(origins[$0].x) + offsets[$0].x, y: Int64(origins[$0].y) + offsets[$0].y) }
        var current = sheet; current.nodes = sheet.nodes.forked()
        var edits: [SchematicEdit] = []
        for i in roots.indices {
            // Earlier connected drags may already have carried this object to its original target.
            let next = try drag([roots[i]], from: origin(roots[i], in: current), to: targets[i], detached: false)
            for edit in next { current = try edit.apply(to: current) }
            edits += next
        }
        let resultingBounds = bounds(current)
        for i in roots.indices {
            let before = boxes[roots[i]]!, after = resultingBounds[roots[i]]!
            let dx = Double(offsets[i].x), dy = Double(offsets[i].y)
            guard abs(after.minX - before.minX - dx) < 1, abs(after.maxX - before.maxX - dx) < 1,
                  abs(after.minY - before.minY - dy) < 1, abs(after.maxY - before.maxY - dy) < 1 else {
                throw CommandError.refused(reason: "Connected reshaping cannot preserve the requested arrangement bounds")
            }
            guard try origin(roots[i], in: current) == targets[i] else {
                throw CommandError.refused(reason: "Connected drags could not preserve every arrangement target")
            }
        }
        return edits
    }
}

extension LibraryInteraction {
    private static func origin(_ value: LibraryPrimitive) -> SchematicPoint? {
        switch value {
        case let .node(n): if case let .path(points, _) = n.content { return points.first }; return n.location
        case let .pad(p): return .init(x: p.x, y: p.y)
        case let .via(v): return .init(x: v.x, y: v.y)
        case let .track(t): return .init(x: t.startX, y: t.startY)
        case let .arc(a): return .init(x: a.centerX, y: a.centerY)
        case let .fill(f): return .init(x: f.x1, y: f.y1)
        case let .text(t): return .init(x: t.x, y: t.y)
        case let .region(_, _, outline, _): return outline.first
        }
    }
    public static func arrange(_ ids: [LibraryObjectID], item itemID: EditableLibraryItemID, in item: EditableLibraryItem,
                               mode: SelectionArrangement, grid: Double, part: Int = 1, displayMode: Int = 0) throws -> [LibraryEdit] {
        let selected = Set(ids)
        let ids = ids.filter { id in
            guard case let .node(node) = id, let sheet = item.schematic else { return true }
            var parent = sheet.nodes[node]?.parent
            while let p = parent { if selected.contains(.node(p)) { return false }; parent = sheet.nodes[p]?.parent }
            return true
        }.reduce(into: [LibraryObjectID]()) { if !$0.contains($1) { $0.append($1) } }
        let scene = try LibraryScene.build(item, part: part, displayMode: displayMode)
        var boxes = Dictionary(uniqueKeysWithValues: ids.map { ($0, SceneBounds.empty) })
        for object in scene.objects + scene.drillOnly {
            var id = LibraryScene.object(object.identity, in: item)
            while let current = id {
                if boxes[current] != nil {
                    for point in object.geometry.boundsCorners(textAdvance: 0.62) { boxes[current]!.include(point) }
                    break
                }
                if case let .node(node) = current { id = item.schematic?.nodes[node]?.parent.map(LibraryObjectID.node) } else { id = nil }
            }
        }
        let origins = try ids.map { id -> ScenePoint in
            if case let .region(id) = id {
                guard let board = item.board, let region = board.regions[id], !region.contours.isEmpty,
                      region.contours.upperBound <= UInt32(board.contours.count),
                      let point = board.contours[region.contours.lowerBound].first else {
                    throw CommandError.refused(reason: "This selection has no movable origin")
                }
                return .init(x: point.x.doubleValue, y: point.y.doubleValue)
            }
            guard let value = primitive(id, in: item), let point = origin(value) else {
                throw CommandError.refused(reason: "This selection has no movable origin")
            }
            return .init(x: Double(point.x), y: Double(point.y))
        }
        let offsets = try mode.offsets(bounds: ids.map { boxes[$0]! }, origins: origins, grid: grid)
        var groups = Dictionary(uniqueKeysWithValues: ids.map { ($0, [$0]) })
        if let sheet = item.schematic {
            for node in sheet.drawingOrder where groups[.node(node)] == nil {
                var parent = sheet.nodes[node]?.parent
                while let p = parent {
                    if groups[.node(p)] != nil { groups[.node(p)]!.append(.node(node)); break }
                    parent = sheet.nodes[p]?.parent
                }
            }
        }
        return ids.indices.compactMap { i in offsets[i] == .init() ? nil : .move(itemID, groups[ids[i]]!, dx: offsets[i].x, dy: offsets[i].y) }
    }
}
