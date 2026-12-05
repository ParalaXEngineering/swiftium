import Foundation
import SwiftiumDerived
import SwiftiumModel

public enum LibraryInteraction {
    public static func primitive(_ id: LibraryObjectID, in item: EditableLibraryItem) -> LibraryPrimitive? {
        switch id {
        case let .node(id): return item.schematic?.nodes[id].map(LibraryPrimitive.node)
        case let .track(id): return item.board?.tracks[id].map(LibraryPrimitive.track)
        case let .arc(id): return item.board?.arcs[id].map(LibraryPrimitive.arc)
        case let .pad(id): return item.board?.pads[id].map(LibraryPrimitive.pad)
        case let .via(id): return item.board?.vias[id].map(LibraryPrimitive.via)
        case let .fill(id): return item.board?.fills[id].map(LibraryPrimitive.fill)
        case let .text(id): return item.board?.texts[id].map(LibraryPrimitive.text)
        case let .region(id):
            guard let board = item.board,let r = board.regions[id] else { return nil }
            let c = r.contours.map { Array(board.contours[$0]) }
            guard c.flatMap({ $0 }).allSatisfy({ $0.x.fraction == 0 && $0.y.fraction == 0 }) else { return nil }
            let points = c.map { $0.map { SchematicPoint(x:$0.x.whole,y:$0.y.whole) } }
            return .region(header:r.header,kind:r.kind,outline:points.first ?? [],holes:Array(points.dropFirst()))
        }
    }

    public static func selection(_ ids: Set<LibraryObjectID>, in item: EditableLibraryItem, objects: [PCBSceneObject], editing: Bool) -> (shapes: [PCBSceneObject], handles: [ScenePoint]) {
        let shapes = objects.filter { LibraryScene.object($0.identity, in: item).map(ids.contains) == true }
        let handles = ids.count == 1 && editing ? ids.first.flatMap { primitive($0, in: item) }.map(LibraryHandles.points) ?? [] : []
        return (shapes, handles)
    }

    public static func offset(from start: SchematicPoint, to end: SchematicPoint) throws(CommandError) -> SchematicPoint {
        let x = end.x.subtractingReportingOverflow(start.x), y = end.y.subtractingReportingOverflow(start.y)
        guard !x.overflow, !y.overflow else { throw .invalidArgument("Move coordinate overflow") }
        return .init(x: x.partialValue, y: y.partialValue)
    }

    /// Stacked handles choose the one following the pointer best; a tie prefers the later radius handle.
    public static func handle(_ indices: [Int], of value: LibraryPrimitive, to end: SchematicPoint) -> Int? {
        func miss(_ i: Int) -> Double {
            guard let moved = LibraryHandles.moved(value, handle: i, to: end) else { return .infinity }
            let q = LibraryHandles.points(moved)[i]
            return hypot(q.x - Double(end.x), q.y - Double(end.y))
        }
        return indices.filter { LibraryHandles.points(value).indices.contains($0) }.reversed().min { miss($0) < miss($1) - 0.5 }
    }

    public static func trackDrag(_ board: Board, scene: PCBScene? = nil, objects: Set<LibraryObjectID>, end: Bool? = nil)
        -> (engine: TrackDrag, grab: TrackDrag.Grab, tracks: [TrackID], anchors: [LibraryObjectID])? {
        let drag = TrackDrag.footprint(board, scene: scene)
        let grab: TrackDrag.Grab
        if objects.count == 1, case let .track(track)? = objects.first, let i = drag.tracks.firstIndex(of: track) {
            if let end {
                guard let found = drag.drag.grab(end: end, of: i) else { return nil }
                grab = found
            } else { grab = .segment(i) }
        } else {
            guard end == nil else { return nil }
            grab = .whole(segments: Set(drag.tracks.indices.filter { objects.contains(.track(drag.tracks[$0])) }),
                          anchors: Set(drag.anchors.indices.filter { objects.contains(drag.anchors[$0]) }))
        }
        return (drag.drag, grab, drag.tracks, drag.anchors)
    }

    public static func drag(_ item: EditableLibraryItemID, objects: [LibraryObjectID], from start: SchematicPoint, to end: SchematicPoint,
                            handle: (index: Int, value: LibraryPrimitive)? = nil, board: Board? = nil, detached: Bool = true) throws(CommandError) -> [LibraryEdit] {
        if let handle {
            guard objects.count == 1, LibraryHandles.points(handle.value).indices.contains(handle.index) else { throw .invalidArgument("Invalid library handle") }
            if !detached, case .track = objects[0], let board,
               let drag = trackDrag(board, objects: Set(objects), end: handle.index == 1) {
                let by = try offset(from: start, to: end)
                return try tracks(drag.engine.drag(drag.grab, by: by), item: item, board: board, tracks: drag.tracks)
            }
            return LibraryHandles.moved(handle.value, handle: handle.index, to: end).flatMap {
                $0 == handle.value ? nil : [.replaceObject(item, objects[0], $0)]
            } ?? []
        }
        let by = try offset(from: start, to: end)
        guard by != .init(), !objects.isEmpty else { return [] }
        if !detached, let board, let drag = trackDrag(board, objects: Set(objects)) {
            return try tracks(drag.engine.drag(drag.grab, by: by, grid: 1), item: item, board: board,
                              tracks: drag.tracks, moving: objects, by: by)
        }
        return [.move(item, objects, dx: by.x, dy: by.y)]
    }

    public static func tracks(_ result: TrackDrag.Result, item: EditableLibraryItemID, board: Board, tracks: [TrackID], moving objects: [LibraryObjectID] = [], by: SchematicPoint = .init()) throws(CommandError) -> [LibraryEdit] {
        let used = Set(result.changed.keys).union(result.removed).union(result.added.map(\.like))
        guard used.allSatisfy({ tracks.indices.contains($0) && board.tracks.contains(tracks[$0]) }) else { throw .invalidArgument("Invalid track drag result") }
        func track(_ i: Int, _ segment: TrackDrag.Segment) -> LibraryPrimitive {
            var t = board.tracks[tracks[i]]!
            (t.startX, t.startY, t.endX, t.endY) = (segment.start.x, segment.start.y, segment.end.x, segment.end.y)
            return .track(t)
        }
        let whole = objects.filter { if case .track = $0 { false } else { true } }
        var edits: [LibraryEdit] = whole.isEmpty || by == .init() ? [] : [.move(item, whole, dx: by.x, dy: by.y)]
        edits += result.changed.sorted { $0.key < $1.key }.map { LibraryEdit.replaceObject(item, .track(tracks[$0.key]), track($0.key, $0.value)) }
        if !result.removed.isEmpty { edits.append(.delete(item, result.removed.sorted().map { .track(tracks[$0]) })) }
        edits += result.added.map { .insertObject(item, track($0.like, $0.segment), like: tracks[$0.like]) }
        return edits
    }
}
