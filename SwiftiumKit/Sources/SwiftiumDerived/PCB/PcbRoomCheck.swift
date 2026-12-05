// The unary RoomDefinition kind (B3 rules U4; "Room Definition"): a room confines the components its scope 1
// selects. ConfineIn: a component's extent must lie inside the room outline (boundary allowed); ConfineOut: it must not overlap the
// room (touching allowed). A component is governed by the first room by priority whose scope matches it, as Height. The extent is the
// bounding box of the component's own live primitives other than texts and 3D bodies (Guess); the decision is Clipper's exact integer
// area of the box outside (ConfineIn) or inside (ConfineOut) the room. Live: the components owning a changed row are decided again
// (`advanceRooms`, `previewRooms`), their rows kept on the state (`roomRows`); a component row change rebuilds (`advanced` answers nil).
import Foundation
import SwiftiumGeometry
import SwiftiumModel

extension PcbRuleOracle {
    /// The RULEKIND word (ordinal 22).
    static let roomKinds = ["RoomDefinition"]

    public struct Room: Sendable {
        public let rule: Int
        public let name: String
        let scope: PcbQueryEvaluator.Scope
        /// The outline in whole ticks, arcs flattened as the scene draws shape regions (`approximateShapeOutline`).
        public let ring: [P64]
        /// CONFINEMENTSTYLE ConfineOut (Likely: never seen in the corpus); absent or ConfineIn: false.
        public let confineOut: Bool
        public let reasons: [String]
    }

    /// Parses the RoomDefinition rules as `heightRules`: priority order, a refused rule (no saved fields, no outline, an unreadable
    /// vertex key, arcs that do not join their vertices, fewer than 3 distinct points, an unknown CONFINEMENTSTYLE, an invalid scope)
    /// shadows the rules below it; a scope unknown for some component (`WithinRoom`, `TouchesRoom`) makes it (and those below) partial.
    static func roomRules(_ board: Board, _ rules: [PcbRules.Rule], scope: (String) -> PcbQueryEvaluator.Scope, refused: inout [Int: String]) -> [Room] {
        var shadow: String?, out: [Room] = []
        let c = board.components
        for i in ordered(rules, roomKinds) {
            let rule = rules[i]
            var why = shadow.map { [$0] } ?? []
            func refuse(_ reason: String) {
                refused[i] = reason
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) is not checked" }
            }
            guard !rule.native.isEmpty else { refuse("the rule's saved fields are not available (ASCII PcbDoc)"); continue }
            let style = PcbRuleCheck.value(rule, "CONFINEMENTSTYLE") ?? "ConfineIn"
            guard let confineOut = ["confinein": false, "confineout": true][style.lowercased()] else { refuse("CONFINEMENTSTYLE \(style) is unreadable"); continue }
            let ring: [P64]
            switch roomOutline(rule) {
            case .success(let r): ring = r
            case .failure(let refusal): refuse(refusal.reason); continue
            }
            let one = scope(rule.scope1)
            if let invalid = invalid(one, 1) { refuse(invalid); continue }
            if let unknown = unknown(one, 1, board), (0..<c.slotCount).contains(where: { c.isLive($0) && one.matches(component: UInt32($0), in: board) == nil }) {
                why.append(unknown)
                if shadow == nil { shadow = "the higher-priority rule \(rule.name) has unknown scope matches" }
            }
            out.append(Room(rule: i, name: rule.name, scope: one, ring: ring, confineOut: confineOut, reasons: why))
        }
        return out
    }

    /// The room outline from `KINDn`, `VXn`, `VYn`, `CXn`, `CYn`, `Rn`, `SAn`, `EAn` (n from 0 until `VXn` is missing; coordinates
    /// coord-text, angles Delphi reals; an absent key reads its spec default, 0, except `VYn`); KIND 0 is a line, any other integer
    /// an arc ending at its vertex (as Board6 outlines read).
    static func roomOutline(_ rule: PcbRules.Rule) -> Result<[P64], Refusal> {
        var vertices: [ShapeVertex] = []
        while PcbRuleCheck.value(rule, "VX\(vertices.count)") != nil {
            let n = vertices.count
            var v: [String: Double] = [:]
            for key in ["KIND", "VX", "VY", "CX", "CY", "R", "SA", "EA"] {
                let text = PcbRuleCheck.value(rule, "\(key)\(n)")
                let read: Double? = switch (key, text) {
                case ("VY", nil): nil
                case (_, nil): 0
                case ("KIND", let t?): Int(t).map(Double.init)
                case ("SA", let t?), ("EA", let t?): Double(t).flatMap { $0.isFinite ? $0 : nil }
                case (_, let t?): PcbRuleCheck.ticks(t)
                }
                guard let read else { return .failure(Refusal(reason: "\(key)\(n) \(text ?? "(missing)") is unreadable")) }
                v[key] = read
            }
            vertices.append(ShapeVertex(x: Int64(v["VX"]!), y: Int64(v["VY"]!), isArc: v["KIND"]! != 0, centerX: Int64(v["CX"]!), centerY: Int64(v["CY"]!),
                                        radius: Int64(v["R"]!), startAngle: v["SA"]!, endAngle: v["EA"]!))
        }
        guard !vertices.isEmpty else { return .failure(Refusal(reason: "no room outline (VX0)")) }
        guard let points = try? PCBSceneBuilder.approximateShapeOutline(vertices) else { return .failure(Refusal(reason: "the room outline's arcs do not join its vertices")) }
        let ring = points.map { P64(Int64($0.x.rounded()), Int64($0.y.rounded())) }
        guard Set(ring).count >= 3 else { return .failure(Refusal(reason: "the room outline has fewer than 3 distinct points")) }
        return .success(ring)
    }
}

extension PcbDrc {
    /// The RoomDefinition check of `components` (nil: every live one) on `board`, `cache` their rows. A component owning no live row
    /// other than texts and bodies is read, not tested. One violation per component breaking its room: keyed by its stand-in row (as
    /// Height: its first body, else its lowest row) on its side, measured and required 0, at its extent's centre, `slot` set for
    /// ConfineOut (the component is inside). Returns the components read (`WorkCount.drcRooms` of a full pass).
    @discardableResult func rooms(_ components: Set<UInt32>?, in board: Board, _ cache: PlacementCache, _ pass: inout Pass) -> Int {
        let rooms = oracle.rooms
        guard !rooms.isEmpty else { return 0 }
        let table = board.components
        var read = 0, tested: [(slot: UInt32, room: PcbRuleOracle.Room, standIn: PrimitiveRef, rows: [PrimitiveRef])] = []
        for (n, s) in (components.map { $0.sorted() } ?? (0..<table.slotCount).map(UInt32.init)).enumerated() where table.isLive(Int(s)) {
            if n % 4096 == 0, Task.isCancelled { pass.counts.cancelled = true; break }
            read += 1
            let list = Self.live(cache.rows(of: s), of: s, in: board), drawn = list.filter { $0.kind != .texts && $0.kind != .bodies }
            guard !drawn.isEmpty, let r = rooms.first(where: { $0.scope.matches(component: s, in: board) == true }) else { continue }
            pass.counts.objectsTested[r.rule] += 1
            tested.append((s, r, list.first { $0.kind == .bodies } ?? list[0], drawn))
        }
        guard !pass.countsOnly, !tested.isEmpty else { return read }
        // The tested components' extents: one scene build of their rows.
        var extents: [UInt32: SceneBounds] = [:]
        for object in PCBScene.objects(of: Set(tested.flatMap(\.rows)), in: board, text: .init()) {
            guard case .pcb(let ref) = object.identity else { continue }
            object.geometry.include(into: &extents[board.table(ref.kind).header.component[Int(ref.slot)], default: .empty])
        }
        for t in tested {
            // ponytail: a zero-area extent (no drawn area) is never a violation; a point or segment test if a footprint shows it.
            guard let e = extents[t.slot], !e.isEmpty else { continue }
            let lo = P64(Int64(e.minX.rounded(.down)), Int64(e.minY.rounded(.down))), hi = P64(Int64(e.maxX.rounded(.up)), Int64(e.maxY.rounded(.up)))
            let box = [lo, P64(hi.x, lo.y), hi, P64(lo.x, hi.y)]
            guard let area = PolygonBoolean.tree(t.room.confineOut ? .intersection : .difference, [box], [t.room.ring], evenOdd: true)?.area, area > 0 else { continue }
            let s = Int(t.slot), layer = table.columns.layer[s]
            let key = Violation.Key(rule: t.room.rule, layer: layer, t.standIn)
            pass.found.append((key, Violation(key: key, rule: t.room.name, objects: ComponentID(board.document, t.slot).map { [.component($0)] } ?? [], layer: layer, measured: 0, required: 0,
                                              location: ScenePoint(x: (e.minX + e.maxX) / 2, y: (e.minY + e.maxY) / 2), bounds: e, slot: t.room.confineOut, designator: table.columns.designator[s])))
        }
        return read
    }

    /// The full pass over every component (`WorkCount.drcRooms`: the components read; advances do not count): builds `roomRows`
    /// (the placement kinds' owner rows when they were built, else one counting sort). Nothing without a RoomDefinition rule.
    mutating func fullRooms() {
        guard !oracle.rooms.isEmpty else { return }
        roomRows = PlacementCache(rows: placed.rows ?? PCBPicker.OwnerRows(PrimitiveKind.allCases.map { board.table($0).header.component }, owners: board.components.slotCount))
        var pass = Pass(rules: rules.count)
        WorkCount.record(.drcRooms, board.document, count: rooms(nil, in: board, roomRows, &pass))
        absorb(pass, View(base: [], extra: [], baseAdmitted: [], extraAdmitted: [], stride: stride))
    }

    /// `advanced`: the components owning `refs` on `old` or on this board, as `advancePlacement`: what they counted on `old`
    /// subtracted, their room entries dropped (keyed by a row they own on `old`), their rows re-read, the new entries added to `pass`.
    mutating func advanceRooms(from old: Board, _ refs: Set<PrimitiveRef>, _ pass: inout Pass) {
        guard !oracle.rooms.isEmpty else { return }
        let components = Self.owners(refs, in: old).union(Self.owners(refs, in: board))
        guard !components.isEmpty else { return }
        var before = Pass(rules: rules.count)
        before.countsOnly = true
        rooms(components, in: old, roomRows, &before)
        counts.add(before.counts, sign: -1)
        let mine = Set(oracle.rooms.map(\.rule))
        order.removeAll { key in
            let t = old.table(key.a.kind)
            guard mine.contains(key.rule), t.isLive(Int(key.a.slot)), components.contains(t.header.component[Int(key.a.slot)]) else { return false }
            violations.removeValue(forKey: key)
            return true
        }
        roomRows.rereadRows(components, refs, on: board)
        rooms(components, in: board, roomRows, &pass)
    }

    /// `preview`: the components owning `refs` before or after `delta` and those it changes, re-read and decided on `fork`.
    func previewRooms(_ delta: BoardDelta, _ refs: Set<PrimitiveRef>, fork: Board, _ pass: inout Pass) {
        guard !oracle.rooms.isEmpty else { return }
        let components = Self.owners(refs, in: board).union(Self.owners(refs, in: fork)).union(delta.changedComponents.keys)
        guard !components.isEmpty else { return }
        var local = roomRows
        local.rereadRows(components, refs, on: fork)
        rooms(components, in: fork, local, &pass)
    }
}
