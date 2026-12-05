import SwiftiumDerived
import SwiftiumModel

/// Canvas geometry and gesture commands, independent of viewport and presentation state.
public enum SheetInteraction {
    public struct Selection: Sendable {
        public var shapes: [PCBSceneObject] = []
        public var boxes: [SceneBounds] = []
        public var handles: [ScenePoint]? = nil
    }

    public static func selection(_ selection: Set<SchematicNodeID>, in sheet: Schematic, scene: PCBScene, editing: Bool) -> Selection {
        Self.selection(selection, in: sheet, objects: scene.objects, editing: editing)
    }
    /// `objects`: what is drawn, a drag's preview included (its line handles still read `sheet`, the records before the drag).
    public static func selection(_ selection: Set<SchematicNodeID>, in sheet: Schematic, objects: [PCBSceneObject], editing: Bool) -> Selection {
        var result = Selection(), lines = Set<SchematicNodeID>(), handles: [ScenePoint] = []
        for id in selection.sorted(by: { $0.slot < $1.slot }) {
            guard let node = sheet.nodes[id], let record = node.record, SchematicPicker.paths.contains(record), case let .path(points, _) = node.content else { continue }
            lines.insert(id); handles += points.map { ScenePoint(x: Double($0.x), y: Double($0.y)) }
        }
        let owners = selection.subtracting(lines)
        var boxes: [SchematicNodeID: SceneBounds] = [:]
        for object in objects {
            guard let id = object.identity.schematic else { continue }
            if lines.contains(id) { result.shapes.append(object); continue }
            guard !owners.isEmpty, let owner = SchematicPicker.owner(of: id, in: sheet), owners.contains(owner) else { continue }
            for p in object.geometry.boundsCorners(textAdvance: 0.62) { boxes[owner, default: .empty].include(p) }
        }
        result.boxes = boxes.values.filter { !$0.isEmpty }
        if editing, selection.count == 1, let id = selection.first, let node = sheet.nodes[id] {
            let points = LibraryHandles.points(.node(node))
            if !points.isEmpty { handles = points }
        }
        result.handles = handles.isEmpty ? nil : handles
        return result
    }

    /// B1832: `scene` with only the schematic objects of `ids` and of the records they own (a part's pins and texts, a sheet
    /// symbol's entries): what Copy draws for other apps.
    public static func clip(_ ids: [SchematicNodeID], in sheet: Schematic, scene: PCBScene) -> PCBScene {
        let chosen = Set(ids)
        func copied(_ id: SchematicNodeID) -> Bool {
            var next: SchematicNodeID? = id
            while let at = next { if chosen.contains(at) { return true }; next = sheet.nodes[at]?.parent }
            return false
        }
        var clip = scene
        clip.objects = scene.objects.filter { $0.layer == .schematic && $0.identity.schematic.map(copied) == true }
        return clip
    }

    public static func drag(_ ids: [SchematicNodeID], from start: SchematicPoint, to end: SchematicPoint,
                            detached: Bool, handle: (index: Int, node: SchematicNode)? = nil, in sheet: Schematic? = nil) throws(CommandError) -> [SchematicEdit] {
        if let h = handle {
            guard ids.count == 1, LibraryHandles.points(.node(h.node)).indices.contains(h.index) else { throw .invalidArgument("Invalid sheet handle") }
            if !detached, [.wire, .bus, .signalHarness].contains(h.node.record), case let .path(points, _) = h.node.content {
                let by = try LibraryInteraction.offset(from: points[h.index], to: end)
                return by == .init() ? [] : [.dragVertex(ids[0], vertex: h.index, dx: by.x, dy: by.y)]
            }
            guard case let .node(node)? = LibraryHandles.moved(.node(h.node), handle: h.index, to: end), node != h.node else { return [] }
            return [.replace(ids[0], node)] + (try pulledEntries(of: ids[0], into: node, in: sheet))
        }
        let by = try LibraryInteraction.offset(from: start, to: end)
        guard by != .init(), !ids.isEmpty else { return [] }
        // Each lone sheet entry drags by how far it slides along its symbol's edges, after the rest (`Schematic.dragSteps`), its
        // wires following. A step that does not slide yet stays (a no-op): the viewer prepares the first one's graph once.
        // ponytail: steps after the first preview unprepared (one `SheetDrag` graph per lone entry per frame); fine for a few
        // entries, prepare one graph per step if many lone entries drag slowly.
        var steps: [(ids: [SchematicNodeID], by: SchematicPoint)]? = [(ids, by)]
        if !detached, let sheet { steps = try sheet.dragSteps(ids, by: by) }
        guard !detached, let steps else { return [.move(ids, dx: by.x, dy: by.y)] }
        return steps.allSatisfy { $0.by == .init() } ? [] : steps.map { .drag($0.ids, dx: $0.by.x, dy: $0.by.y) }
    }

    /// A sheet symbol's or harness connector's entries a resize left beyond its bottom (left and right sides) or right edge (top
    /// and bottom sides), back on the last position inside `box`; the others stay (`sheet`: the records before the resize).
    private static func pulledEntries(of id: SchematicNodeID, into box: SchematicNode, in sheet: Schematic?) throws(CommandError) -> [SchematicEdit] {
        guard let sheet, [.sheetSymbol, .harnessConnector].contains(box.record), case let .rectangle(corner) = box.content else { return [] }
        let objects = SchematicObjects(sheet)
        let entries = (box.record == .sheetSymbol ? objects.sheetSymbol(id)?.entries : objects.harnessConnector(id)?.entries) ?? []
        var edits: [SchematicEdit] = []
        for e in entries {
            let side = e.side ?? .left
            let extent = side == .left || side == .right ? box.location.y - corner.y : corner.x - box.location.x
            guard e.distance > extent, var node = sheet.nodes[e.id] else { continue }
            try node.place(on: box, side: side, distance: extent)
            edits.append(.replace(e.id, node))
        }
        return edits
    }

    /// A drag's edits with its graph prepared at grab; a turn Space gave during it follows.
    public static func prepared(_ edits: [SchematicEdit], drag: SheetDrag) -> [SchematicEdit] {
        return switch edits.first {
        case let .drag(_, dx, dy)?, let .dragVertex(_, _, dx, dy)?: [SchematicEdit.preparedDrag(drag, dx: dx, dy: dy)] + edits.dropFirst()
        default: edits
        }
    }
}
