import Foundation
import SwiftiumGeometry
import SwiftiumModel

/// Which pours an edit has left stale: Swiftium cannot repour, so Altium has to, and the user is told which pours.
public enum PcbRepour {
    /// The kinds that carry copper a pour reacts to.
    private static let copperKinds: [PrimitiveKind] = [.tracks, .arcs, .pads, .vias, .fills, .regions, .shapeBasedRegions, .texts]

    /// The live, not shelved pours of `board` (polygon slot order) with copper changed since `original` next to them: a changed,
    /// added or removed row on the pour's layer (a Multi-Layer pad or via: a layer its copper reaches) whose box meets the pour's
    /// outline box grown by the largest Clearance gap of the enabled rules, and then the outline itself (the row's box within that
    /// gap of the outline or inside it, so a notch of an L-shaped pour is not a hit). A pour's own pieces (rows whose header polygon is
    /// the pour) are skipped for it; another pour's pieces count only for a pour of another net with a higher `POURINDEX` (the chain
    /// rule `touched` uses, so a repour's pieces do not name every pour they cross). Built on `changedSlots`, so undoing back to
    /// the opened state lists nothing.
    /// A track or arc meets the outline with its own shape, other rows with their box; an arc outline is flattened as
    /// the scene does with the chords' sagitta as slack, and one that does not flatten keeps the box test alone. Keep-out layer
    /// objects, polygon name, pour order and ignore-violations edits and plane-layer rules are not looked at (an outline or pour
    /// setting edit lists the pour itself, below).
    public static func needsRepour(_ board: Board, since original: Board) -> [PolygonID] {
        // ponytail: nil is a reparse (the tables are not versions of each other): nothing to compare, nothing listed.
        guard let changes = board.changedSlots(from: original) else { return [] }
        // pcb-copper C2a: a pour moved or reshaped on the canvas (its row points at another outline) or one whose pieces were removed;
        // pcb-paste C1: a pasted one (no row in `original`); pour-fields P1: one whose pour settings (fill, track width, `PolygonPour`) changed.
        var edited = Set<UInt32>()
        if !board.polygons.sharesContent(with: original.polygons) {
            for id in board.polygons.ids {
                let (a, b) = (original.polygons[id], board.polygons[id])
                if a?.outline != b?.outline || a?.hatchStyle != b?.hatchStyle || a?.trackWidth != b?.trackWidth || a?.pour != b?.pour { edited.insert(id.slot) }
            }
        }
        for (kind, slots) in changes {
            let owner = original.table(kind).header.polygon
            for s in slots.removed where owner[s] != .max { edited.insert(owner[s]) }
        }
        let listed = needsRepour(changes, board, since: original, counted: false)
        return board.polygons.ids.filter { id in board.polygons[id]?.shelved == false && (edited.contains(id.slot) || listed.contains(id)) }
    }

    /// `needsRepour` less the pours repoured since (pour R2c, `PcbDocument.repoured`): a pour of a round stays off the list until
    /// the per-delta trigger from that round's board to `board` names it again. The badge, the DRC stale-pour filter and the fab
    /// warning read this. `pending` (save-base, `PcbDocument.pendingRepours`): the pours a save left needing one, listed too while
    /// live and not shelved (`original` is then the saved board).
    public static func needsRepour(_ board: Board, since original: Board, repoured: [(board: Board, pours: Set<UInt32>)], pending: Set<UInt32> = []) -> [PolygonID] {
        var listed = needsRepour(board, since: original)
        if !pending.isEmpty {
            let named = Set(listed)
            listed = board.polygons.ids.filter { named.contains($0) || (pending.contains($0.slot) && board.polygons[$0]?.shelved == false) }
        }
        guard !repoured.isEmpty, !listed.isEmpty else { return listed }
        var settled = Set<UInt32>()
        for round in repoured { settled.formUnion(round.pours.subtracting(touched(board, since: round.board).map(\.slot))) }
        return listed.filter { !settled.contains($0.slot) }
    }

    /// Pour R2c's per-delta trigger: the live, not shelved pours that the delta `old` -> `board` touches (the same box-and-gap and
    /// outline test as `needsRepour`), so their copper is out of date after it. Like `needsRepour`, another pour's pieces count
    /// only for a pour of another net with a higher `POURINDEX` (exactly the pieces `PcbPour` subtracts), so a B names only later
    /// pours and a repour chain ends. Unlike it:
    /// - a pour's own pieces never name it, removed or added (its delta B does not trigger it again);
    /// - a polygon whose row changed (moved, reshaped, a property, `BoardDelta.changedPolygons`) is named; an added one too.
    /// Tables that are not versions of each other (a reparse) name every live pour. Row compares count as `repourRowCompares`.
    /// ponytail: same-net pours' pieces are anchors for `REMOVEDEAD` in the engine but do not trigger here (the brief's rule).
    public static func touched(_ board: Board, since old: Board) -> Set<PolygonID> {
        let live = board.polygons.ids.filter { board.polygons[$0]?.shelved == false }
        guard let changes = board.changedSlots(from: old) else { return Set(live) }
        var named = needsRepour(changes, board, since: old, counted: true)
        if !board.polygons.sharesContent(with: old.polygons) {
            // The pour state alone (`Polygon.pourStale`, a landing's clear) names nothing: B would trigger its own pour again.
            for id in live {
                guard var was = old.polygons[id] else { named.insert(id); continue }
                was.pourStale = board.polygons[id]!.pourStale
                if was != board.polygons[id] { named.insert(id) }
            }
        }
        return named
    }

    /// Pour R2c's rebase rule: those of `pours` (polygon slots) a delta B built on `stamp` may not land on `live` for: `touched`
    /// names them over the whole span (the copper B would land on differs from the copper it saw only there), or a row of their own
    /// pieces changed (B removes those by slot). Every pour when the tables are not versions of each other.
    public static func rebaseRefusals(_ pours: Set<UInt32>, live: Board, since stamp: Board) -> Set<UInt32> {
        guard let changes = live.changedSlots(from: stamp) else { return pours }
        var named = Set(touched(live, since: stamp).map(\.slot)).intersection(pours)
        for kind in [PrimitiveKind.regions, .shapeBasedRegions, .tracks, .arcs] {
            guard let slots = changes[kind] else { continue }
            let before = stamp.table(kind).header.polygon, after = live.table(kind).header.polygon
            for s in slots.removed + slots.changed where pours.contains(before[s]) { named.insert(before[s]) }
            for s in slots.added + slots.changed where pours.contains(after[s]) { named.insert(after[s]) }
        }
        return named
    }

    /// The pours `changes` touch. Another pour's piece counts only for a pour of another net with a higher `POURINDEX` (the chain
    /// rule, copper-pour-plan "Scheduler"), for the opened-board list and `touched` alike, so the badge, the DRC stale-pour filter,
    /// the scheduler and the per-delta trigger agree. `counted`: record `repourRowCompares` (the `touched` callers).
    private static func needsRepour(_ changes: [PrimitiveKind: SlotChanges], _ board: Board, since original: Board, counted: Bool) -> Set<PolygonID> {
        guard !changes.isEmpty else { return [] }
        var pours: [(id: PolygonID, layer: PcbLayer, box: BoundingBox, shape: Shape?, net: UInt32, index: Int)] = []
        let grow = largestClearance(board)
        for id in board.polygons.ids {
            guard let polygon = board.polygons[id], !polygon.shelved else { continue }
            var box = BoundingBox.empty
            let vertices = Array(board.shapeOutlines[polygon.outline])
            for v in vertices {
                box.add(x: v.x, y: v.y)
                if v.isArc { box.add(x: v.centerX, y: v.centerY, reach: v.radius) }
            }
            guard !box.isEmpty else { continue }
            // Once per pour, not per row.
            let ring = vertices.contains(where: \.isArc) ? PcbPour.outlineRing(vertices, tol: 100)
                : vertices.map { P64($0.x, $0.y) }
            // An arc edge's chords lie up to 100 ticks inside it (`PcbPour.outlineRing`, the FLIME polygon arc convention), points rounded:
            // that slack makes a row near the true arc uncertain, a hit.
            let shape = ring.count >= 3 ? Shape(.polygon(rings: [ring], nonZero: false), error: vertices.contains(where: \.isArc) ? 103 : 0) : nil
            pours.append((id, polygon.layer, BoundingBox(minX: box.minX - grow, minY: box.minY - grow, maxX: box.maxX + grow, maxY: box.maxY + grow), shape,
                          polygon.net?.slot ?? .max, polygon.pourIndex ?? -1))
        }
        guard !pours.isEmpty else { return [] }
        var byLayer: [PcbLayer: [Int]] = [:]
        for (i, p) in pours.enumerated() { byLayer[p.layer, default: []].append(i) }
        var hit = Set<Int>()
        let (newCopper, oldCopper) = (board.copperLayers, original.copperLayers)
        for kind in copperKinds {
            guard let slots = changes[kind] else { continue }
            // Once per kind and board: through the existential every access copies columns.
            func look(_ slots: [Int], on b: Board, copper: [PcbLayer]) {
                guard !slots.isEmpty else { return }
                let header = b.table(kind).header, reader = PrimitiveBounds.reader(kind, of: b), pourIndex = b.polygons.columns.pourIndex
                if counted { WorkCount.record(.repourRowCompares, board.document, count: slots.count) }
                for s in slots {
                    let box = reader(s), owner = header.polygon[s], net = header.net[s]
                    // Another pour's piece counts for pour i only when that pour pours first with another net (as `PcbPour` subtracts).
                    let ownerIndex = owner != .max ? (Int(owner) < b.polygons.slotCount ? pourIndex[Int(owner)] ?? -1 : -1) : nil
                    func counts(_ i: Int) -> Bool {
                        guard let ownerIndex else { return true }
                        return ownerIndex < pours[i].index && !(pours[i].net != .max && net == pours[i].net)
                    }
                    let mask = SpatialIndex.copperMask(kind, s, of: b, copper: copper)
                    // Rows of this slot's own layers only: a masked row on each stack position it reaches, any other on its header layer.
                    for (layer, indices) in byLayer {
                        let onLayer: Bool
                        if let mask, let i = copper.firstIndex(of: layer) { onLayer = i < 64 && mask >> UInt64(i) & 1 == 1 }
                        else if mask != nil { onLayer = false } else { onLayer = header.layer[s] == layer }
                        guard onLayer else { continue }
                        for i in indices where !hit.contains(i) && owner != pours[i].id.slot && box.intersects(pours[i].box) && counts(i) {
                            // The box test is the cheap pre-filter; the outline decides (.uncertain is a hit).
                            if let shape = pours[i].shape, relation(shape, Self.probe(kind, s, of: b, box: box, grow: grow), need: 0) == .clear { continue }
                            hit.insert(i)
                        }
                    }
                }
            }
            look(slots.removed + slots.changed, on: original, copper: oldCopper)
            look(slots.added + slots.changed, on: board, copper: newCopper)
        }
        return Set(hit.map { pours[$0].id })
    }

    /// The row's copper swept by `grow`: a track's or arc's own shape (its centreline swept by half its width, rounded up), any
    /// other row's box.
    private static func probe(_ kind: PrimitiveKind, _ s: Int, of board: Board, box b: BoundingBox, grow: Int64) -> Shape {
        switch kind {
        case .tracks:
            let t = board.tracks.columns
            return Shape(.segment(P64(t.startX[s], t.startY[s]), P64(t.endX[s], t.endY[s])), radius: (t.width[s] + 1) / 2 + grow)
        case .arcs:
            let a = board.arcs.columns
            return Shape(.arc(center: P64(a.centerX[s], a.centerY[s]), radius: a.radius[s], startDegrees: a.startAngle[s], endDegrees: a.endAngle[s]),
                         radius: (a.width[s] + 1) / 2 + grow)
        default:
            return Shape(.convex([P64(b.minX, b.minY), P64(b.maxX, b.minY), P64(b.maxX, b.maxY), P64(b.minX, b.maxY)]), radius: grow)
        }
    }

    /// The polygon's name, "(unnamed)" when empty.
    public static func name(_ id: PolygonID, in board: Board) -> String {
        let name = board.polygons[id]?.name ?? ""
        return name.isEmpty ? "(unnamed)" : name
    }

    /// The largest gap, in ticks, any enabled Clearance rule asks for (its general clearance, gap and every matrix cell); 0 when
    /// none is readable.
    private static func largestClearance(_ board: Board) -> Int64 {
        var gap = 0.0
        for rule in board.rules.rules where rule.enabled && rule.kind.caseInsensitiveCompare("Clearance") == .orderedSame {
            for field in rule.native {
                switch field.key.uppercased() {
                case "GENERICCLEARANCE", "GAP": gap = max(gap, PcbRuleCheck.ticks(field.value) ?? 0)
                case "OBJECTCLEARANCES": gap = max(gap, min(Double(PcbClearanceMatrix(field.value).cells.map(\.ticks).max() ?? 0), 0x1p50))
                default: break
                }
            }
        }
        return Int64(min(gap, 0x1p50))
    }
}
