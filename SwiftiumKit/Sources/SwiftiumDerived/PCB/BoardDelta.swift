// The one currency of board edits (PCB editor contracts C1, decision D2): what a tool, a drag or a command changes in the
// primitive tables, applied to a version in a fixed order. Derived, because `PrimitiveRef` lives here; Session and the Editor
// targets import it, the writer diffs versions instead (C2).
import Foundation
import SwiftiumModel

public struct BoardDelta: Sendable, Equatable {
    public struct Added: Sendable, Equatable {
        /// The complete new row. Never `.node`.
        public var row: LibraryPrimitive
        /// The row it was made from (`TrackDrag`'s `like`, a copied object): provenance for the writer's clone source (C5).
        public var like: PrimitiveRef?
        /// A pad's own new stack (DF-751), appended to `Board.padStacks` for it; nil: the pad row's `stack` names an existing one.
        public var stack: PadStack?
        /// t21-ecofirst: a pad's own PcbLib record (`Board.padRecords`, kept on the new slot by `applied`); nil: none.
        public var padRecord: PadRecord?
        /// B1929: a text's own PcbLib record (`Board.textRecords`), as `padRecord`.
        public var textRecord: TextRecord?
        public init(_ row: LibraryPrimitive, like: PrimitiveRef? = nil, stack: PadStack? = nil, padRecord: PadRecord? = nil, textRecord: TextRecord? = nil) {
            self.row = row; self.like = like; self.stack = stack; self.padRecord = padRecord; self.textRecord = textRecord
        }
    }
    /// New row, same slot, same kind.
    public var changed: [PrimitiveRef: LibraryPrimitive]
    /// Appended in this order.
    public var added: [Added]
    public var removed: Set<PrimitiveRef>
    /// Rows named but not changed: the fixed arcs a drag's runs end on (plan 3c "arcs fixed anchors named in the delta"), so
    /// `applied` refuses the delta when one is gone and the preview redraws them with the run. Never refused as edits.
    public var anchors: Set<PrimitiveRef>
    /// A polygon's new row and outline (pcb-copper C2a): `applied` appends `outline` to `Board.shapeOutlines` and points the row at
    /// it (the row's own `outline` index is ignored), so the opened entry stays for undo and any other row sharing it.
    public struct PolygonChange: Sendable, Equatable {
        public var row: Polygon
        public var outline: [ShapeVertex]
        public init(_ row: Polygon, outline: [ShapeVertex]) { self.row = row; self.outline = outline }
    }
    /// Polygons by slot: changed (moved, reshaped) and removed. Their pour pieces go in `removed` in the same delta ("unpour").
    public var changedPolygons: [UInt32: PolygonChange]
    public var removedPolygons: Set<UInt32>
    /// DF-1232: `Dimensions6` record slots removed (`Board.removedDimensions`: dead, not shifted).
    public var removedDimensions: Set<UInt32>
    /// DF-1232: `Components6` slots removed (dead, not shifted); every row they own goes in `removed` in the same delta
    /// (`componentsRemoved`), else `applied` refuses.
    public var removedComponents: Set<UInt32>
    /// ECO E2 (eco-sync plan): nets appended by name, in this order (added net i takes Nets6 slot `board.nets.slotCount + i`, so
    /// `changed` and `added` rows of the same delta may name it; `applied` moves them along when the document's slot counter has
    /// run past `slotCount`); the writer clones a sibling Nets6 record.
    public var addedNets: [String]
    /// Nets renamed, by slot; their copper keeps the slot, so it follows the rename (EC3).
    public var renamedNets: [UInt32: String]
    /// Nets removed, by slot. Their copper comes as `changed` rows with net none in the same delta: `applied` refuses a removed
    /// net any row still names after the delta (EC3: the copper stays, no-net).
    public var removedNets: Set<UInt32>
    /// Components6 rows replaced, by slot (designator, `SOURCEUNIQUEID` relink, ...); the designator text is a `changed` text row.
    public var changedComponents: [UInt32: Component]
    /// A component's whole parameter set (`Board.componentParameters`), by slot; an empty set clears it.
    public var componentParameters: [UInt32: [String: String]]
    /// The board's classes after the delta (net and component class appends and member edits), whole value; nil keeps them.
    public var classes: PcbClasses?
    /// Set by the ECO apply only (`EcoApply`): `refusal` lets a component child or locked row change its net, and a designator
    /// or comment text its text (`isEcoFieldChange`). Every other caller keeps the component and lock rules.
    public var ecoFields = false
    /// eco-place E3: a component placed from a footprint, with its rows (their `header.component` is set by `applied`).
    public struct AddedComponent: Sendable, Equatable {
        public var component: Component
        public var rows: [Added]
        /// eco-place E3 P3: its `Board.componentParameters` (set by `applied` on the new slot); empty: none.
        public var parameters: [String: String]
        /// eco-place E3 P4: its 3D bodies, placed (`applied` appends each row, owned, and keeps it in `Board.placedBodies`).
        public var bodies: [PlacedBody]
        /// pcb-paste C2: the Components6 record a pasted component clones (`Board.placedComponentRecords`); nil: the ECO template.
        public var record: Data?
        public init(_ component: Component, rows: [Added], parameters: [String: String] = [:], bodies: [PlacedBody] = [], record: Data? = nil) {
            self.component = component; self.rows = rows; self.parameters = parameters; self.bodies = bodies; self.record = record
        }
    }
    /// eco-place E3 P4: bodies of a footprint changed in place (`PcbFootprintPlacement.changed`), their rows naming the component.
    public var addedBodies: [PlacedBody] = []
    /// Appended after `added`, each component then its rows, in this order (`PcbFootprintPlacement.added`).
    public var addedComponents: [AddedComponent] = []
    /// pcb-paste C1: a polygon pasted on the canvas: its row (the `outline` index is ignored), outline (stored form) and the clone
    /// source the writer patches (`Board.placedPolygons`, set by `applied`). No pour pieces: it lands unpoured.
    public struct AddedPolygon: Sendable, Equatable {
        public var row: Polygon
        public var outline: [ShapeVertex]
        public var placed: PlacedPolygon
        public init(_ row: Polygon, outline: [ShapeVertex], placed: PlacedPolygon) { self.row = row; self.outline = outline; self.placed = placed }
    }
    /// Appended after `addedComponents`, in this order.
    public var addedPolygons: [AddedPolygon] = []
    public init(changed: [PrimitiveRef: LibraryPrimitive] = [:], added: [Added] = [], removed: Set<PrimitiveRef> = [], anchors: Set<PrimitiveRef> = [],
                changedPolygons: [UInt32: PolygonChange] = [:], removedPolygons: Set<UInt32> = [], removedDimensions: Set<UInt32> = [],
                removedComponents: Set<UInt32> = [], addedNets: [String] = [], renamedNets: [UInt32: String] = [:], removedNets: Set<UInt32> = [],
                changedComponents: [UInt32: Component] = [:], componentParameters: [UInt32: [String: String]] = [:], classes: PcbClasses? = nil) {
        self.changed = changed; self.added = added; self.removed = removed; self.anchors = anchors
        self.changedPolygons = changedPolygons; self.removedPolygons = removedPolygons; self.removedDimensions = removedDimensions
        self.removedComponents = removedComponents
        self.addedNets = addedNets; self.renamedNets = renamedNets; self.removedNets = removedNets
        self.changedComponents = changedComponents; self.componentParameters = componentParameters; self.classes = classes
    }
    public var isEmpty: Bool {
        changed.isEmpty && added.isEmpty && removed.isEmpty && changedPolygons.isEmpty && removedPolygons.isEmpty && removedDimensions.isEmpty && removedComponents.isEmpty
            && addedNets.isEmpty && renamedNets.isEmpty && removedNets.isEmpty && changedComponents.isEmpty && componentParameters.isEmpty && classes == nil
            && addedComponents.isEmpty && addedBodies.isEmpty && addedPolygons.isEmpty
    }
    /// Why `applied` refuses a removed net a row still names.
    public static let removedNetReferenced = "A removed net is still named by a board object"
    /// The polygons the delta changes or removes.
    public var editedPolygons: Set<UInt32> { removedPolygons.union(changedPolygons.keys) }
    /// The refs the delta names before it applies: changed and removed keys, every `like` (placed components' rows too) and the anchors.
    public var touched: Set<PrimitiveRef> {
        Set(changed.keys).union(removed).union(added.compactMap(\.like)).union(addedComponents.flatMap { $0.rows.compactMap(\.like) }).union(anchors)
    }

    /// Why `applied` refuses a region added, removed or moved here (DF-1180): the twin at the same slot may be another region.
    public static let mismatchedRegionTables = "This board's region tables do not hold the same regions slot by slot"

    /// Removals (DF-1232: a removed dimension's slot marked dead in `Board.removedDimensions`, its geometry dropped from
    /// `Board.dimensions`), then changes, then appends in `added` order; `added[i]` gets `refs[i]`. On a fork (`Board.forked()`) the new
    /// slots are private, so a preview consumes no live ID. Refuses (`CommandError.invalidArgument`) a ref dead in `board` or
    /// whose kind differs from its row, a `.node` row, a header naming another document, a pad naming no stack, and a region
    /// added, removed or moved on a board whose two region tables differ in slots (a move on a board saving no shape-based region
    /// at all has no twin to carry and passes). The twin rule (DF-754): Regions6 and
    /// ShapeBasedRegions6 hold the same regions slot by slot, so an added region appends its `ShapeBasedRegion` twin (straight
    /// edges, the same holes) at the same slot and a removal of either removes both. A region change keeps its layer byte, and its twin
    /// unless it is a translation (a move: the twin moves with it, DF-1101) or a quarter turn and translation (DF-1195: turned with it).
    public func applied(to board: Board) throws(CommandError) -> (board: Board, refs: [PrimitiveRef]) {
        for ref in touched where !board.table(ref.kind).isLive(Int(ref.slot)) { throw .invalidArgument("no \(ref) in this version") }
        for slot in editedPolygons where !board.polygons.isLive(Int(slot)) { throw .invalidArgument("no Polygon(\(slot)) in this version") }
        for slot in removedNets.union(renamedNets.keys) where !board.nets.isLive(Int(slot)) { throw .invalidArgument("no Net(\(slot)) in this version") }
        for slot in removedDimensions where !board.isDimensionLive(slot) { throw .invalidArgument("no Dimension(\(slot)) in this version") }
        for slot in removedComponents where !board.components.isLive(Int(slot)) { throw .invalidArgument("no Component(\(slot)) in this version") }
        for slot in Set(changedComponents.keys).union(componentParameters.keys) where !board.components.isLive(Int(slot)) {
            throw .invalidArgument("no Component(\(slot)) in this version")
        }
        // Nets first, so the rows below may name an added net (its slot is `slotCount + i`).
        var board = board, rows = self
        for (slot, name) in renamedNets.sorted(by: { $0.key < $1.key }) { try board.nets.update(NetID(board.document, slot)!, to: Net(name: name)) }
        // The document's slot counter runs past `slotCount` once a version was undone or another delta tried on it (EcoApply
        // checks several): an added net then lands later, and the rows naming `slotCount + i` follow it.
        let base = UInt32(board.nets.slotCount)
        var moved: [UInt32: NetID] = [:]
        for (i, name) in addedNets.enumerated() {
            let id = board.nets.append(Net(name: name), source: .generated)
            if id.slot != base + UInt32(i) { moved[base + UInt32(i)] = id }
        }
        if !moved.isEmpty {
            func follow(_ row: inout LibraryPrimitive) { if let n = row.boardHeader?.net, let id = moved[n.slot] { row.boardHeader?.net = id } }
            for ref in rows.changed.keys { follow(&rows.changed[ref]!) }
            for i in rows.added.indices { follow(&rows.added[i].row) }
            for i in rows.addedComponents.indices { for j in rows.addedComponents[i].rows.indices { follow(&rows.addedComponents[i].rows[j].row) } }
        }
        for slot in removedNets.sorted() { try board.nets.remove(NetID(board.document, slot)!) }
        for (slot, row) in changedComponents.sorted(by: { $0.key < $1.key }) { try board.components.update(ComponentID(board.document, slot)!, to: row) }
        for (slot, parameters) in componentParameters { board.componentParameters[slot] = parameters.isEmpty ? nil : parameters }
        if let classes { board.classes = classes }
        let result = try rows.appliedRows(to: board)
        if !removedNets.isEmpty {
            // ponytail: one scan of every table's net column per delta naming a removed net (an ECO apply, once).
            for kind in PrimitiveKind.allCases {
                let table = result.board.table(kind), net = table.header.net
                for s in 0..<table.slotCount where table.isLive(s) && removedNets.contains(net[s]) { throw .invalidArgument(Self.removedNetReferenced) }
            }
            for id in result.board.polygons.ids where result.board.polygons[id]!.net.map({ removedNets.contains($0.slot) }) == true {
                throw .invalidArgument(Self.removedNetReferenced)
            }
        }
        return result
    }

    private func appliedRows(to board: Board) throws(CommandError) -> (board: Board, refs: [PrimitiveRef]) {
        for (ref, row) in changed { try Self.check(row, as: ref, in: board) }
        let appended = addedComponents.isEmpty ? added : added + addedComponents.flatMap(\.rows)
        for item in appended {
            try Self.check(item.row, as: item.like, in: board)
            if case let .pad(r) = item.row, item.stack == nil, let s = r.stack, Int(s) >= board.padStacks.count { throw .invalidArgument("The pad names no pad stack") }
        }
        let regionRefs = removed.filter { $0.kind == .regions || $0.kind == .shapeBasedRegions }
        if !regionRefs.isEmpty || appended.contains(where: { if case .region = $0.row { true } else { false } }) {
            guard board.regions.slotCount == board.shapeBasedRegions.slotCount else { throw .invalidArgument(Self.mismatchedRegionTables) }
        }
        let opened = board
        var board = board
        for slot in Set(regionRefs.map(\.slot)) {
            if let id = RegionID(board.document, slot), board.regions.isLive(Int(slot)) { try board.regions.remove(id) }
            if let id = ShapeBasedRegionID(board.document, slot), board.shapeBasedRegions.isLive(Int(slot)) { try board.shapeBasedRegions.remove(id) }
        }
        for ref in removed.sorted() where !regionRefs.contains(ref) {
            switch ref.kind {
            case .tracks: try board.tracks.remove(TrackID(board.document, ref.slot)!)
            case .arcs: try board.arcs.remove(ArcID(board.document, ref.slot)!)
            case .pads: try board.pads.remove(PadID(board.document, ref.slot)!)
            case .vias: try board.vias.remove(ViaID(board.document, ref.slot)!)
            case .fills: try board.fills.remove(FillID(board.document, ref.slot)!)
            case .texts: try board.texts.remove(TextID(board.document, ref.slot)!)
            case .bodies: try board.bodies.remove(ComponentBodyID(board.document, ref.slot)!)
            case .regions, .shapeBasedRegions: break  // both twins, above
            }
        }
        for slot in removedPolygons.sorted() { try board.polygons.remove(PolygonID(board.document, slot)!) }
        // DF-1391: Altium deletes a radial diameter dimension (kind 10) with the arc it names (REFERENCE0OBJECTID 1, REFERENCE0PRIM
        // the arc's slot: dead slots do not shift, DF-1232), so the delta does too and the screen, undo and the file agree.
        var removedDimensions = removedDimensions
        let removedArcs = Set(removed.lazy.filter { $0.kind == .arcs }.map { String($0.slot) })
        if !removedArcs.isEmpty {
            for record in opened.dimensionRecords where record.values.kind == 10 && opened.isDimensionLive(record.slot) {
                func value(_ key: String) -> String? { record.properties.first { $0.key.uppercased() == key }.map { String(decoding: $0.value, as: UTF8.self) } }
                if value("REFERENCE0OBJECTID") == "1", let prim = value("REFERENCE0PRIM"), removedArcs.contains(prim) { removedDimensions.insert(record.slot) }
            }
        }
        if !removedDimensions.isEmpty {
            board.removedDimensions.formUnion(removedDimensions)
            board.dimensions.removeAll { removedDimensions.contains($0.slot) }
            // An undecoded dimension's reader issue names its slot ("PCB dimension <slot> (<path>)"): it goes with the record.
            board.dimensionIssues.removeAll { issue in removedDimensions.contains { issue.contains("PCB dimension \($0) (") } }
        }
        if !removedComponents.isEmpty {
            // DF-1232: a removed component takes every row it owns, removed above; one left would name a dead slot.
            guard Self.rows(ofComponents: removedComponents, in: board).isEmpty else { throw .invalidArgument("A removed component's rows must be removed with it") }
            for slot in removedComponents.sorted() { try board.components.remove(ComponentID(board.document, slot)!) }
        }
        for (slot, change) in changedPolygons.sorted(by: { $0.key < $1.key }) {
            guard change.outline.count >= 3 else { throw .invalidArgument("A polygon outline needs three vertices") }
            let id = PolygonID(board.document, slot)!, current = board.polygons[id]!
            var row = change.row
            // A pour moved, reshaped or with other fill settings (`PcbRepour.needsRepour`'s edit test) needs a repour: its copper is
            // not current (`Polygon.pourStale`) until a repour lands (`PcbEditingSession.land`); another change keeps the state.
            let outlineChanged = Int(current.outline) >= board.shapeOutlines.count || Array(board.shapeOutlines[current.outline]) != change.outline
            row.pourStale = current.pourStale || outlineChanged || row.hatchStyle != current.hatchStyle || row.trackWidth != current.trackWidth || row.pour != current.pour
            row.outline = board.shapeOutlines.append(change.outline)
            try board.polygons.update(id, to: row)
        }
        for (ref, row) in changed.sorted(by: { $0.key < $1.key }) {
            let document = board.document
            switch row {
            case let .track(r): try board.tracks.update(TrackID(document, ref.slot)!, to: r)
            case let .arc(r): try board.arcs.update(ArcID(document, ref.slot)!, to: r)
            case let .pad(r): try board.pads.update(PadID(document, ref.slot)!, to: r)
            case let .via(r): try board.vias.update(ViaID(document, ref.slot)!, to: r)
            case let .fill(r): try board.fills.update(FillID(document, ref.slot)!, to: r)
            case let .text(r):
                // `shortRecord` is the saved record's, not the payload's (as `LibraryPrimitive.store`).
                let id = TextID(document, ref.slot)!
                var r = r; r.shortRecord = board.texts[id]?.shortRecord ?? false
                try board.texts.update(id, to: r)
            case let .region(header, kind, outline, holes):
                let id = RegionID(document, ref.slot)!
                guard outline.count >= 3, holes.allSatisfy({ $0.count >= 3 }) else { throw .invalidArgument("Region contours need three vertices") }
                // DF-1101: a translation (`moved`) moves the saved rings exactly (fractions and closing copies kept) and the shape
                // twin at the same slot with them, arcs included; DF-1195: a quarter turn and translation (`turned`) turns both
                // first (exact, the twin's arc centres and angles with it); U5: a mirror before the turn (`mirrored(_:about:)`, the
                // twin's arcs by the outline rule). Any other change keeps the twin.
                if let old = board.regions[id], let (k, mirrored, dx, dy) = Self.offset(ofRegion: Int(ref.slot), to: outline, holes, in: board), (k, mirrored, dx, dy) != (0, false, 0, 0) {
                    // DF-1180: on mismatched tables the twin at this slot may be another region (and this one's left behind).
                    guard board.shapeBasedRegions.slotCount == 0 || board.regions.slotCount == board.shapeBasedRegions.slotCount else {
                        throw .invalidArgument(Self.mismatchedRegionTables)
                    }
                    let rings = old.contours.map { board.contours[$0].map { p in
                        var p = p
                        if mirrored { p.x.fixed = -p.x.fixed }
                        (p.x.fixed, p.y.fixed) = switch k { case 1: (-p.y.fixed, p.x.fixed); case 2: (-p.x.fixed, -p.y.fixed); case 3: (p.y.fixed, -p.x.fixed); default: (p.x.fixed, p.y.fixed) }
                        p.x.fixed += Int128(dx) << 64; p.y.fixed += Int128(dy) << 64; return p
                    } }
                    let contours = board.contours.append(outline: rings[0], holes: Array(rings.dropFirst()))
                    if let twinID = ShapeBasedRegionID(document, ref.slot), var twin = board.shapeBasedRegions[twinID] {
                        let stored = Array(board.shapeOutlines[twin.outline]), origin = SchematicPoint(x: 0, y: 0)
                        twin.outline = board.shapeOutlines.append(Self.translated(Self.turned(mirrored ? Self.mirrored(stored, about: origin) : stored, degrees: Double(90 * k), about: origin), by: dx, dy))
                        twin.holes = contours.lowerBound + 1..<contours.upperBound
                        try board.shapeBasedRegions.update(twinID, to: twin)
                    }
                    try board.regions.update(id, to: Region(header: header, kind: kind, contours: contours, layerByte: old.layerByte))
                    continue
                }
                let contours = board.contours.append(outline: outline.map { ContourPoint(x: $0.x, y: $0.y) }, holes: holes.map { $0.map { ContourPoint(x: $0.x, y: $0.y) } })
                try board.regions.update(id, to: Region(header: header, kind: kind, contours: contours, layerByte: board.regions[id]?.layerByte))
            case .node: throw .invalidArgument("A schematic node is not a board row")
            }
        }
        var refs: [PrimitiveRef] = []
        // eco-place E3: a placed component's rows name it (`owner`), appended after `added`'s.
        func append(_ item: Added, owner: ComponentID? = nil) throws(CommandError) {
            // Appended with its `like` row's source record: the writer clones and patches that record (C5, plan B1 template).
            // `removedToo`: a region or track `like` removed in this delta still gives its record (R2b, R3b: a repoured pour's new
            // piece clones its old piece).
            func source<S: RowStorage>(_ table: Table<S>, removedToo opened: Table<S>? = nil) -> SourceRecord {
                item.like.flatMap { ID<S.Row>(board.document, $0.slot) }.flatMap { table.source(of: $0) ?? opened?.source(of: $0) } ?? .generated
            }
            switch owner.map({ Self.owned(item.row, by: $0) }) ?? item.row {
            case let .track(r): refs.append(.init(.tracks, board.tracks.append(r, source: source(board.tracks, removedToo: opened.tracks)).slot))
            case let .arc(r): refs.append(.init(.arcs, board.arcs.append(r, source: source(board.arcs)).slot))
            case let .pad(r):
                var r = r
                if let stack = item.stack { r.stack = UInt32(board.padStacks.count); board.padStacks.append(stack) }
                let slot = board.pads.append(r, source: source(board.pads)).slot
                if let record = item.padRecord { board.padRecords[slot] = record }
                refs.append(.init(.pads, slot))
            case let .via(r): refs.append(.init(.vias, board.vias.append(r, source: source(board.vias)).slot))
            case let .fill(r): refs.append(.init(.fills, board.fills.append(r, source: source(board.fills)).slot))
            case let .text(r):
                var r = r; r.shortRecord = false
                // DF-834: a row read from a file always carries its stroke font (@25); one made from nothing takes its `like` row's,
                // else 1 (Altium's Default stroke font, as `PcbCreation`), so the saved record reopens equal.
                if r.strokeFont == nil { r.strokeFont = item.like.flatMap { TextID(board.document, $0.slot) }.flatMap { board.texts[$0]?.strokeFont } ?? 1 }
                let slot = board.texts.append(r, source: source(board.texts)).slot
                if let record = item.textRecord { board.textRecords[slot] = record }
                refs.append(.init(.texts, slot))
            case let .region(header, kind, outline, holes):
                guard outline.count >= 3, holes.allSatisfy({ $0.count >= 3 }) else { throw .invalidArgument("Region contours need three vertices") }
                let contours = board.contours.append(outline: outline.map { ContourPoint(x: $0.x, y: $0.y) }, holes: holes.map { $0.map { ContourPoint(x: $0.x, y: $0.y) } })
                let vertices = outline.map { ShapeVertex(x: $0.x, y: $0.y) }
                let slot = board.regions.append(Region(header: header, kind: kind, contours: contours), source: source(board.regions, removedToo: opened.regions)).slot
                _ = board.shapeBasedRegions.append(ShapeBasedRegion(header: header, kind: kind, outline: board.shapeOutlines.append(vertices + [vertices[0]]),
                                                                    holes: contours.lowerBound + 1..<contours.upperBound),
                                                   source: source(board.shapeBasedRegions, removedToo: opened.shapeBasedRegions))
                refs.append(.init(.regions, slot))
            case .node: throw .invalidArgument("A schematic node is not a board row")
            }
        }
        // eco-place E3 P4: a placed body's row with its outline appended, the placement kept for the writer.
        func append(_ body: PlacedBody, owner: ComponentID?) throws(CommandError) {
            guard owner.map({ board.components.isLive(Int($0.slot)) }) ?? false, body.outline.count >= 3 else { throw .invalidArgument("A placed body needs its live component and an outline") }
            var row = body.row
            row.header.component = owner; row.header.net = nil; row.header.polygon = nil
            row.contours = board.contours.append(outline: body.outline, holes: [])
            board.placedBodies[board.bodies.append(row).slot] = body
        }
        for item in added { try append(item) }
        for body in addedBodies { try append(body, owner: body.row.header.component) }
        // t21-ecofirst B1917: a placed footprint on Mechanical 17 or above that the board lacks (the placement lets it through only
        // behind the writer's gate) adds the layer, enabled, after the board's V7 rows: Mechanical 17 up to it (at least to 32, as
        // Altium-saved boards list them), the others disabled. The writer appends their Board6 rows.
        func upper(_ id: UInt32) -> Bool { id >> 16 == 0x0102 && id & 0xFFFF >= 17 }
        let v7: Set<UInt32> = Set(board.layers.ids.compactMap { board.layers[$0]?.layer.rawValue }.filter(upper))
        var wanted = Set<UInt32>()
        for placed in addedComponents {
            for item in placed.rows { if let id = item.row.boardHeader?.layer.rawValue, upper(id) { wanted.insert(id) } }
            for body in placed.bodies where upper(body.row.header.layer.rawValue) { wanted.insert(body.row.header.layer.rawValue) }
        }
        wanted.subtract(v7)
        if let top = wanted.max(), UInt32(0x0102_0011 + v7.count) <= top {
            for id in UInt32(0x0102_0011 + v7.count)...max(top, 0x0102_0020) {
                _ = board.layers.append(BoardLayer(layer: PcbLayer(id), name: "Mechanical \(id & 0xFFFF)", mechanicalEnabled: wanted.contains(id)))
            }
        }
        for placed in addedComponents {
            let owner = board.components.append(placed.component)
            if !placed.parameters.isEmpty { board.componentParameters[owner.slot] = placed.parameters }
            if let record = placed.record { board.placedComponentRecords[owner.slot] = record }
            for item in placed.rows { try append(item, owner: owner) }
            for body in placed.bodies { try append(body, owner: owner) }
        }
        // pcb-paste C1: a pasted polygon at the next slot, its outline appended, its clone source kept for the writer.
        for pasted in addedPolygons {
            guard pasted.outline.count >= 3 else { throw .invalidArgument("A polygon outline needs three vertices") }
            if let net = pasted.row.net, net.document != board.document || !board.nets.isLive(Int(net.slot)) { throw .invalidArgument("The polygon's net is not on this board") }
            var row = pasted.row
            row.pourStale = true  // a pasted pour has no copper until its repour
            row.outline = board.shapeOutlines.append(pasted.outline)
            board.placedPolygons[board.polygons.append(row, source: .generated).slot] = pasted.placed
        }
        return (board, refs)
    }

    /// The quarter turns `k` (0 to 3, counter-clockwise about (0, 0)) and the offset after them carrying region `slot`'s rings
    /// (whole ticks, as `row` reads them) onto `outline` and `holes`, point by point (a move: `k` 0); nil for any other change.
    /// U5: `mirrored`, x negated before the turn (X during a move, `mirrored(_:about:)`).
    private static func offset(ofRegion slot: Int, to outline: [SchematicPoint], _ holes: [[SchematicPoint]], in board: Board) -> (k: Int, mirrored: Bool, dx: Int64, dy: Int64)? {
        guard case let .region(_, _, old, oldHoles)? = row(.regions, slot, in: board), old.count == outline.count, oldHoles.map(\.count) == holes.map(\.count) else { return nil }
        let from = old + oldHoles.joined(), to = outline + holes.joined(), origin = SchematicPoint(x: 0, y: 0)
        for mirrored in [false, true] {
            for k in 0..<4 {
                func map(_ p: SchematicPoint) -> (Int64, Int64) { turned(mirrored ? -p.x : p.x, p.y, k, about: origin) }
                let (x, y) = map(from[0]), dx = to[0].x - x, dy = to[0].y - y
                if zip(from, to).allSatisfy({ a, b in let (x, y) = map(a); return x + dx == b.x && y + dy == b.y }) { return (k, mirrored, dx, dy) }
            }
        }
        return nil
    }

    /// `row` is a board row of `ref`'s kind (when given) whose header names only `board`'s objects.
    private static func check(_ row: LibraryPrimitive, as ref: PrimitiveRef?, in board: Board) throws(CommandError) {
        let kind: PrimitiveKind, header: PrimitiveHeader
        switch row {
        case let .track(r): (kind, header) = (.tracks, r.header)
        case let .arc(r): (kind, header) = (.arcs, r.header)
        case let .pad(r): (kind, header) = (.pads, r.header)
        case let .via(r): (kind, header) = (.vias, r.header)
        case let .fill(r): (kind, header) = (.fills, r.header)
        case let .text(r): (kind, header) = (.texts, r.header)
        case let .region(h, _, _, _): (kind, header) = (.regions, h)
        case .node: throw .invalidArgument("A schematic node is not a board row")
        }
        if let ref, ref.kind != kind { throw .invalidArgument("\(ref) is not a \(kind.name) row") }
        for other in [header.net?.document, header.polygon?.document, header.component?.document].compactMap({ $0 }) where other != board.document {
            throw .invalidArgument("The row's header names another document")
        }
    }

    /// The delta between two versions of one board (C1 "grows by `pcb-live`"): undo and redo publish versions without a tool
    /// delta, so the live check reads it off `Board.changedSlots`. Nil for a reparse (a table that is not a version of `old`'s).
    /// `added` rows carry no `like`; a region's contours are read back from its pool, its layer byte is not carried.
    public init?(from old: Board, to new: Board) {
        // ponytail: a placed or removed component (eco-place E3) is not carried: the reader rebuilds, as for a reparse.
        guard new.components.slotCount == old.components.slotCount, let slots = new.changedSlots(from: old) else { return nil }
        self.init()
        for (kind, changes) in slots.sorted(by: { $0.key < $1.key }) {
            for s in changes.removed { removed.insert(PrimitiveRef(kind, UInt32(s))) }
            for s in changes.changed { if let row = Self.row(kind, s, in: new) { changed[PrimitiveRef(kind, UInt32(s))] = row } }
            for s in changes.added {
                guard let row = Self.row(kind, s, in: new) else { continue }
                // DF-833: a pad naming a stack appended after `old` carries it, so `applied` on `old` appends it again.
                if case let .pad(r) = row, let stack = r.stack, Int(stack) >= old.padStacks.count, Int(stack) < new.padStacks.count {
                    added.append(Added(row, stack: new.padStacks[Int(stack)]))
                } else { added.append(Added(row)) }
            }
        }
        // Polygon rows (pcb-copper C2a): removed, or changed with the outline they point at; pcb-paste C1: added (a redone paste)
        // with its clone source, in slot order.
        guard let polygonSlots = new.polygons.slotCount >= old.polygons.slotCount ? new.polygons.slotsThatMayDiffer(from: old.polygons, growing: true)
            : old.polygons.slotsThatMayDiffer(from: new.polygons, growing: true) else { return nil }
        for s in polygonSlots {
            switch (old.polygons.isLive(s), new.polygons.isLive(s)) {
            case (true, false): removedPolygons.insert(UInt32(s))
            case (true, true):
                let row = new.polygons.columns.row(at: s, document: new.document)
                if row != old.polygons.columns.row(at: s, document: old.document), Int(row.outline) < new.shapeOutlines.count {
                    changedPolygons[UInt32(s)] = PolygonChange(row, outline: Array(new.shapeOutlines[row.outline]))
                }
            case (false, true):
                let row = new.polygons.columns.row(at: s, document: new.document)
                guard let placed = new.placedPolygons[UInt32(s)], Int(row.outline) < new.shapeOutlines.count else { return nil }
                addedPolygons.append(AddedPolygon(row, outline: Array(new.shapeOutlines[row.outline]), placed: placed))
            default: break
            }
        }
        // DF-1232: a removed dimension (a restored one, undo, is not carried: no live check reads dimensions).
        removedDimensions = new.removedDimensions.subtracting(old.removedDimensions)
        // DF-1232: a removed component (its rows are in `removed` above; a restored one, undo, is not carried as polygons).
        guard let componentSlots = new.components.slotCount >= old.components.slotCount ? new.components.slotsThatMayDiffer(from: old.components, growing: true)
            : old.components.slotsThatMayDiffer(from: new.components, growing: true) else { return nil }
        for s in componentSlots where old.components.isLive(s) && !new.components.isLive(s) { removedComponents.insert(UInt32(s)) }
    }

    /// The `LibraryPrimitive` of `ref`'s row; nil for a dead ref, a body or a region twin (`row(_:_:in:)`).
    public static func row(_ ref: PrimitiveRef, in board: Board) -> LibraryPrimitive? {
        guard board.primitiveTables[Int(ref.kind.rawValue)].table.isLive(Int(ref.slot)) else { return nil }
        return row(ref.kind, Int(ref.slot), in: board)
    }

    /// `row` translated by (`dx`, `dy`) ticks: a track's ends, an arc's centre, a pad's, via's or text's anchor, a fill's corners, a
    /// region's outline and holes (`applied` sees the translation and moves the saved rings and the shape twin, arcs included). The
    /// one row translation of the canvas move and `pcb move`. A schematic node is returned as it is.
    public static func moved(_ row: LibraryPrimitive, by dx: Int64, _ dy: Int64) -> LibraryPrimitive {
        switch row {
        case var .track(r): r.startX += dx; r.startY += dy; r.endX += dx; r.endY += dy; return .track(r)
        case var .arc(r): r.centerX += dx; r.centerY += dy; return .arc(r)
        case var .pad(r): r.x += dx; r.y += dy; return .pad(r)
        case var .via(r): r.x += dx; r.y += dy; return .via(r)
        case var .fill(r): r.x1 += dx; r.x2 += dx; r.y1 += dy; r.y2 += dy; return .fill(r)
        case var .text(r): r.x += dx; r.y += dy; return .text(r)
        case let .region(header, kind, outline, holes):
            func shift(_ ring: [SchematicPoint]) -> [SchematicPoint] { ring.map { SchematicPoint(x: $0.x + dx, y: $0.y + dy) } }
            return .region(header: header, kind: kind, outline: shift(outline), holes: holes.map(shift))
        case .node: return row
        }
    }

    // MARK: Polygon edits (pcb-copper C2a): each removes the pour's pieces in the same delta ("unpour"; repour stays Altium's).

    /// The live rows of every kind whose header names polygon `slot`: its pour pieces, region twins included.
    /// ponytail: one scan of every table's polygon column per call (one call per commit); keep a per-version index if a tool calls it per frame.
    public static func pieces(ofPolygon slot: UInt32, in board: Board) -> Set<PrimitiveRef> {
        var refs: Set<PrimitiveRef> = []
        for kind in PrimitiveKind.allCases {
            let table = board.table(kind), polygon = table.header.polygon
            for s in 0..<table.slotCount where polygon[s] == slot && table.isLive(s) { refs.insert(PrimitiveRef(kind, UInt32(s))) }
        }
        return refs
    }

    /// Polygon `id`'s row and stored outline, refused for a polygon not live in `board`.
    public static func polygon(_ id: PolygonID, in board: Board) throws(CommandError) -> (row: Polygon, outline: [ShapeVertex]) {
        guard id.document == board.document, let row = board.polygons[id], Int(row.outline) < board.shapeOutlines.count else { throw .invalidArgument("No \(id) in this version of the board") }
        return (row, Array(board.shapeOutlines[row.outline]))
    }

    /// Polygon `id` translated by (`dx`, `dy`) ticks, its arc vertices' centres with it, and its pour pieces removed.
    /// `pieces`: `pieces(ofPolygon:in:)` when the caller has it (a canvas drag computes it once at the press), else scanned here.
    public static func polygonMoved(_ id: PolygonID, by dx: Int64, _ dy: Int64, in board: Board, pieces: Set<PrimitiveRef>? = nil) throws(CommandError) -> BoardDelta {
        try polygonReshaped(id, outline: translated(try polygon(id, in: board).outline, by: dx, dy), in: board, pieces: pieces)
    }

    /// A stored polygon outline translated by (`dx`, `dy`) ticks, arc centres with it (a move, a paste).
    public static func translated(_ outline: [ShapeVertex], by dx: Int64, _ dy: Int64) -> [ShapeVertex] {
        outline.map { v in
            var v = v; v.x += dx; v.y += dy
            if v.isArc { v.centerX += dx; v.centerY += dy }
            return v
        }
    }

    /// Polygon `id` with `outline` (stored form: a closing copy of the first vertex kept where the opened outline has one) and its
    /// pour pieces removed.
    public static func polygonReshaped(_ id: PolygonID, outline: [ShapeVertex], in board: Board, pieces: Set<PrimitiveRef>? = nil) throws(CommandError) -> BoardDelta {
        BoardDelta(removed: pieces ?? Self.pieces(ofPolygon: id.slot, in: board), changedPolygons: [id.slot: PolygonChange(try polygon(id, in: board).row, outline: outline)])
    }

    /// Polygon `id` with vertex `index` (of `polygonCorners`) at `point` (`cornerMoved`: its arc edges keep their sweep, the closing
    /// copies follow vertex 0); a point on a neighbour corner gives an empty delta (DF-1440: the drag is dropped).
    public static func polygonVertexMoved(_ id: PolygonID, vertex index: Int, to point: SchematicPoint, in board: Board, pieces: Set<PrimitiveRef>? = nil) throws(CommandError) -> BoardDelta {
        let outline = try polygon(id, in: board).outline
        guard polygonCorners(outline).indices.contains(index) else { throw .invalidArgument("\(id) has no vertex \(index)") }
        guard let moved = try cornerMoved(outline, index, to: point) else { return BoardDelta() }
        return try polygonReshaped(id, outline: moved, in: board, pieces: pieces)
    }

    /// DF-1251: polygon `id` with a new corner on edge `edge` (corner `edge` to `edge + 1`, wrapping), after corner `edge` (before the
    /// closing copies when `edge` is the last corner), at `point`. pcb-arcs A1: on an arc edge the arc splits at the point of its arc
    /// nearest `press` (default `point`; the insert drag's press) into two arcs of its circle (`arcSplit`), then the new corner moves
    /// to `point` as a vertex drag (`cornerMoved`). A new corner on a neighbour corner gives an empty delta (DF-1440: dropped).
    public static func polygonVertexInserted(_ id: PolygonID, edge: Int, at point: SchematicPoint, press: SchematicPoint? = nil, in board: Board, pieces: Set<PrimitiveRef>? = nil) throws(CommandError) -> BoardDelta {
        var outline = try polygon(id, in: board).outline
        let n = polygonCorners(outline).count
        guard (0..<n).contains(edge) else { throw .invalidArgument("\(id) has no edge \(edge)") }
        let a = outline[edge], b = outline[(edge + 1) % n]
        if a.isArc {
            guard let (first, second) = arcSplit(a, to: b, at: press ?? point) else { return BoardDelta() }
            outline[edge] = first
            outline.insert(second, at: edge + 1)
            if edge == 0 { closingCopiesFollow(&outline, corners: n + 1, was: a) }
            guard let moved = try cornerMoved(outline, edge + 1, to: point) else { return BoardDelta() }
            outline = moved
        } else {
            guard (point.x, point.y) != (a.x, a.y), (point.x, point.y) != (b.x, b.y) else { return BoardDelta() }
            outline.insert(ShapeVertex(x: point.x, y: point.y), at: edge + 1)
        }
        return try polygonReshaped(id, outline: outline, in: board, pieces: pieces)
    }

    /// DF-1251: polygon `id` without corner `index` (of `polygonCorners`); refused below three corners. pcb-arcs A1: the edge from the
    /// corner before it to the one after it is the one arc of both edges' circle when both are arcs of one circle turning the same way
    /// (a split merged back exactly), else straight (default: Altium's rule is unknown). The closing copies follow corner 0.
    public static func polygonVertexRemoved(_ id: PolygonID, vertex index: Int, in board: Board, pieces: Set<PrimitiveRef>? = nil) throws(CommandError) -> BoardDelta {
        var outline = try polygon(id, in: board).outline
        let n = polygonCorners(outline).count, was = outline[0]
        guard (0..<n).contains(index) else { throw .invalidArgument("\(id) has no vertex \(index)") }
        guard n > 3 else { throw .invalidArgument("A polygon outline needs at least three vertices.") }
        let prev = (index + n - 1) % n, a = outline[prev], b = outline[index]
        if a.isArc {
            if b.isArc, (a.centerX, a.centerY, a.radius) == (b.centerX, b.centerY, b.radius), isClockwise(a) == isClockwise(b) {
                if isClockwise(a) { outline[prev].startAngle = b.startAngle } else { outline[prev].endAngle = b.endAngle }
            } else { outline[prev] = ShapeVertex(x: a.x, y: a.y) }
        }
        outline.remove(at: index)
        if outline[0] != was { closingCopiesFollow(&outline, corners: n - 1, was: was) }
        return try polygonReshaped(id, outline: outline, in: board, pieces: pieces)
    }

    // MARK: Polygon arc edges (pcb-arcs A1, DF-1251). FLIME: an arc vertex starts an arc around its centre that ends at
    // the next corner, its stored CCW interval SA..EA traversed either way (corpus 2026-11-23: 226 of 228 polygon arc vertices, 73
    // counter-clockwise and 153 clockwise; the other 2 within 4 ticks). Edge k's arc is corner k when `arcSweep(corner k)` is not nil.

    /// The signed sweep in degrees (positive counter-clockwise, |sweep| in (0, 360]) of the arc that `v` starts; nil for a straight vertex.
    public static func arcSweep(_ v: ShapeVertex) -> Double? {
        guard v.isArc else { return nil }
        var sweep = (v.endAngle - v.startAngle).truncatingRemainder(dividingBy: 360)
        if sweep <= 0 { sweep += 360 }
        return isClockwise(v) ? -sweep : sweep
    }

    /// Whether the arc that `v` starts runs clockwise: `v` lies at its stored end angle rather than its start angle (as
    /// AltiumFormats' `Board.isClockwise`, which SwiftiumDerived does not import).
    public static func isClockwise(_ v: ShapeVertex) -> Bool {
        let angle = atan2(Double(v.y - v.centerY), Double(v.x - v.centerX)) * 180 / .pi
        func distance(_ a: Double) -> Double { let d = abs(angle - a).truncatingRemainder(dividingBy: 360); return min(d, 360 - d) }
        return distance(v.endAngle) < distance(v.startAngle)
    }

    /// An arc vertex at `p` whose arc ends at `q` turning `sweep` degrees (signed as `arcSweep`): its centre on the chord's bisector
    /// and its radius from `p`, rounded to ticks, its angles the CCW interval in [0, 360) as stored (as `Board.regionArc`). Nil for a
    /// zero chord, a sweep outside (0, 360) or a centre off the coordinate range.
    public static func arcVertex(from p: (x: Int64, y: Int64), to q: (x: Int64, y: Int64), sweep: Double) -> ShapeVertex? {
        let dx = Double(q.x - p.x), dy = Double(q.y - p.y)
        guard dx != 0 || dy != 0, sweep.isFinite, abs(sweep) > 0, abs(sweep) < 360 else { return nil }
        let half = sweep * .pi / 360, offset = cos(half) / sin(half) / 2   // the centre's distance left of p->q, in chords
        let cx = (Double(p.x) + Double(q.x)) / 2 - dy * offset, cy = (Double(p.y) + Double(q.y)) / 2 + dx * offset
        guard abs(cx) <= Double(Int32.max), abs(cy) <= Double(Int32.max) else { return nil }
        let c = (x: Int64(cx.rounded()), y: Int64(cy.rounded()))
        func angle(_ p: (x: Int64, y: Int64)) -> Double {
            let a = atan2(Double(p.y - c.y), Double(p.x - c.x)) * 180 / .pi
            return a < 0 ? a + 360 : a
        }
        let here = angle(p), there = angle(q)
        return ShapeVertex(x: p.x, y: p.y, isArc: true, centerX: c.x, centerY: c.y, radius: Int64(hypot(Double(p.x - c.x), Double(p.y - c.y)).rounded()),
                           startAngle: sweep < 0 ? there : here, endAngle: sweep < 0 ? here : there)
    }

    /// Arc vertex `v` (its arc ending at `next`) split at the point of its arc nearest `point` (the nearer end outside its span): `v`
    /// up to the new corner, and the new corner's arc on to `next`, both on `v`'s circle (centre and radius as stored) with `v`'s
    /// stored angles at the old ends, so `polygonVertexRemoved` merges them back exactly. Nil when the new corner rounds onto an end.
    static func arcSplit(_ v: ShapeVertex, to next: ShapeVertex, at point: SchematicPoint) -> (ShapeVertex, ShapeVertex)? {
        let cx = Double(v.centerX), cy = Double(v.centerY), r = Double(v.radius)
        var span = (v.endAngle - v.startAngle).truncatingRemainder(dividingBy: 360)
        if span <= 0 { span += 360 }
        var t = (atan2(Double(point.y) - cy, Double(point.x) - cx) * 180 / .pi - v.startAngle).truncatingRemainder(dividingBy: 360)
        if t < 0 { t += 360 }
        if t > span { t = t - span < 360 - t ? span : 0 }
        var a = v.startAngle + t
        if a >= 360 { a -= 360 }
        let m = (x: Int64((cx + r * cos(a * .pi / 180)).rounded()), y: Int64((cy + r * sin(a * .pi / 180)).rounded()))
        guard m != (v.x, v.y), m != (next.x, next.y) else { return nil }
        var first = v, second = v
        second.x = m.x; second.y = m.y
        if isClockwise(v) { first.startAngle = a; second.endAngle = a } else { first.endAngle = a; second.startAngle = a }
        return (first, second)
    }

    /// `outline` (stored) with corner `index` (of `polygonCorners`) at `point`: an arc edge at it (the one it starts, the one ending
    /// at it) keeps its signed sweep, its centre and radius from the new chord (pcb-arcs A1 default: Altium's rule unknown); the closing copies follow corner 0 (`closingCopiesFollow`). Nil when `point` is a neighbour corner (DF-1440: dropped);
    /// throws when an arc's centre would leave the coordinate range.
    public static func cornerMoved(_ outline: [ShapeVertex], _ index: Int, to point: SchematicPoint) throws(CommandError) -> [ShapeVertex]? {
        var o = outline
        let n = polygonCorners(o).count, was = o[0], prev = (index + n - 1) % n, next = (index + 1) % n, p = (x: point.x, y: point.y)
        guard p != (o[prev].x, o[prev].y), p != (o[next].x, o[next].y) else { return nil }
        guard p != (o[index].x, o[index].y) else { return o }
        // The sweeps before the corner moves (`isClockwise` reads the arc vertex's own place).
        let sweeps = (here: arcSweep(o[index]), before: arcSweep(o[prev]))
        func arc(_ k: Int, _ sweep: Double?, _ from: (x: Int64, y: Int64), _ to: (x: Int64, y: Int64)) throws(CommandError) {
            guard let sweep else { return }
            guard let v = arcVertex(from: from, to: to, sweep: sweep) else { throw .invalidArgument("This polygon arc would leave the board; drag the corner less far.") }
            o[k] = v
        }
        o[index].x = p.x; o[index].y = p.y
        try arc(index, sweeps.here, p, (o[next].x, o[next].y))
        try arc(prev, sweeps.before, (o[prev].x, o[prev].y), p)
        if o[0] != was { closingCopiesFollow(&o, corners: n, was: was) }
        return o
    }

    /// The closing copies of `outline` (after its `n` corners) following a changed corner 0 (`was` before): a copy holding `was`'s arc
    /// fields (Altium's form: KIND 0 with vertex 0's centre, radius and angles, 23 of 23 corpus arc polygons) takes the new corner
    /// 0's, its KIND kept; another its x/y only.
    static func closingCopiesFollow(_ outline: inout [ShapeVertex], corners n: Int, was: ShapeVertex) {
        for k in n..<outline.count {
            let c = outline[k]
            if (c.centerX, c.centerY, c.radius, c.startAngle, c.endAngle) == (was.centerX, was.centerY, was.radius, was.startAngle, was.endAngle) {
                outline[k] = outline[0]; outline[k].isArc = c.isArc
            } else { outline[k].x = outline[0].x; outline[k].y = outline[0].y }
        }
    }

    /// poly-handles P2: the edge handles of a stored outline: edge k (corner k to k + 1, wrapping) at its midpoint; pcb-arcs A2
    /// (DF-1360): an arc edge (corner k an arc vertex) at its arc's midpoint, halfway along its stored span (either way round).
    public static func polygonEdgeHandles(_ outline: [ShapeVertex]) -> [(edge: Int, point: ScenePoint)] {
        let c = Array(polygonCorners(outline)), n = c.count
        guard n >= 3 else { return [] }
        return c.indices.map { k in
            let a = c[k], b = c[(k + 1) % n]
            guard let sweep = arcSweep(a) else { return (k, ScenePoint(x: (Double(a.x) + Double(b.x)) / 2, y: (Double(a.y) + Double(b.y)) / 2)) }
            let m = (a.startAngle + abs(sweep) / 2) * .pi / 180, r = Double(a.radius)
            return (k, ScenePoint(x: Double(a.centerX) + r * cos(m), y: Double(a.centerY) + r * sin(m)))
        }
    }

    /// poly-handles P2: polygon `id` with straight edge `edge` moved parallel to itself by the part of (`dx`, `dy`) across it (the
    /// part along it is dropped). Its two corners slide along the neighbour edges' lines to the moved line, rounded to whole ticks;
    /// a corner moves by the offset across instead when its neighbour edge is parallel to the edge, an arc (pcb-arcs A2, DF-1360:
    /// that arc keeps its signed sweep, `cornerMoved`), or shorter than the slide (DF-1362: a nearly collinear neighbour sent the
    /// corner far along it). pcb-arcs A2 (DF-1360): an arc edge bulges with both ends fixed, its sagitta (signed as its sweep,
    /// positive right of the chord for a counter-clockwise arc) plus the offset right of the chord giving the new sweep
    /// (4 atan(sagitta / half chord), at most 359 degrees either way); a sagitta under 2 ticks makes the edge straight.
    /// Every closing copy follows corner 0; an edge that does not move gives an empty delta. Throws when the edge has no length or
    /// a corner or an arc centre would leave the coordinate range (a near-parallel neighbour, a nearly flat bulge on a long chord).
    public static func polygonEdgeMoved(_ id: PolygonID, edge: Int, by dx: Int64, _ dy: Int64, in board: Board, pieces: Set<PrimitiveRef>? = nil) throws(CommandError) -> BoardDelta {
        var outline = try polygon(id, in: board).outline
        let c = Array(polygonCorners(outline)), n = c.count, was = outline[0]
        guard n >= 3, (0..<n).contains(edge) else { throw .invalidArgument("\(id) has no edge \(edge).") }
        let a = c[edge], b = c[(edge + 1) % n], d = (x: Double(b.x - a.x), y: Double(b.y - a.y)), length2 = d.x * d.x + d.y * d.y
        guard length2 > 0 else { throw .invalidArgument("This polygon edge has no length; drag a corner instead.") }
        let across = d.x * Double(dy) - d.y * Double(dx)   // cross(d, offset): only the part across the edge counts
        if let sweep = arcSweep(a) {
            guard across != 0 else { return BoardDelta() }
            // The sagitta comes from the grabbed point (the stored arc midpoint in ticks, plus the offset), so a drop on the chord is
            // exactly 0; under 2 ticks (`arcRefusal`'s tolerance) counts as straight.
            let length = length2.squareRoot(), h = polygonEdgeHandles(outline)[edge].point
            let sagitta = -(d.x * (h.y.rounded() - Double(a.y)) - d.y * (h.x.rounded() - Double(a.x)) + across) / length
            if abs(sagitta) < 2 { outline[edge] = ShapeVertex(x: a.x, y: a.y) } else {
                let bulge = min(359, max(-359, 4 * atan(sagitta * 2 / length) * 180 / .pi))
                guard let v = arcVertex(from: (a.x, a.y), to: (b.x, b.y), sweep: bulge) else { throw .invalidArgument("This polygon arc's centre would leave the board; drag the edge further or back to straight.") }
                outline[edge] = v
            }
            if outline[0] != was { closingCopiesFollow(&outline, corners: n, was: was) }
            return try polygonReshaped(id, outline: outline, in: board, pieces: pieces)
        }
        // Corner `k` where the moved edge's line meets the line through it and corner `other` (its neighbour edge, `arc` when that
        // edge is an arc), else moved by the offset across.
        func moved(_ k: Int, along other: Int, arc: Bool) -> (x: Int64, y: Int64)? {
            let p = c[k], e = (x: Double(c[other].x - p.x), y: Double(c[other].y - p.y)), s = d.x * e.y - d.y * e.x
            // The slide, in neighbour edge lengths; infinite (offset across instead) for a parallel or arc neighbour, and (DF-1362) when
            // longer than the neighbour edge with the neighbour nearly collinear (|sin| < 0.25, about 14 degrees).
            let t = arc || s == 0 ? Double.infinity : across / s
            let nearly = abs(s) < 0.25 * length2.squareRoot() * (e.x * e.x + e.y * e.y).squareRoot()
            let slide = abs(t) <= 1 || (t.isFinite && !nearly)
            let x = Double(p.x) + (slide ? e.x * t : -d.y * across / length2), y = Double(p.y) + (slide ? e.y * t : d.x * across / length2)
            guard abs(x) <= Double(Int32.max), abs(y) <= Double(Int32.max) else { return nil }
            return (Int64(x.rounded()), Int64(y.rounded()))
        }
        let arcs = (before: c[(edge + n - 1) % n].isArc, after: b.isArc)
        guard let first = moved(edge, along: (edge + n - 1) % n, arc: arcs.before), let second = moved((edge + 1) % n, along: (edge + 2) % n, arc: arcs.after) else {
            throw .invalidArgument("The moved edge does not meet its neighbour edges on the board; drag a corner instead.")
        }
        guard first != (a.x, a.y) || second != (b.x, b.y) else { return BoardDelta() }   // moved along itself: nothing changes
        for (k, p, arc) in [(edge, first, arcs.before), ((edge + 1) % n, second, arcs.after)] {
            // A corner on an arc moves as a vertex drag (the arc keeps its sweep); one landing on the arc's other end keeps the plain
            // placement, which the commit check refuses (zero length).
            if arc, let o = try cornerMoved(outline, k, to: SchematicPoint(x: p.x, y: p.y)) { outline = o; continue }
            outline[k].x = p.x; outline[k].y = p.y
            if k == 0 { for j in n..<outline.count { outline[j].x = p.x; outline[j].y = p.y } }
        }
        return try polygonReshaped(id, outline: outline, in: board, pieces: pieces)
    }

    /// The corners of a stored outline: without its closing copies of the first vertex (Altium stores one or more). An outline of
    /// only copies is returned as it is.
    public static func polygonCorners(_ outline: [ShapeVertex]) -> ArraySlice<ShapeVertex> {
        guard let first = outline.first, let end = outline.lastIndex(where: { ($0.x, $0.y) != (first.x, first.y) }) else { return outline[...] }
        return outline[...end]
    }

    /// Polygon `id` removed with its pour pieces (lane pcb-input's Delete and `pcb delete --object 'Polygon(n)'`).
    public static func polygonRemoved(_ id: PolygonID, in board: Board) throws(CommandError) -> BoardDelta {
        _ = try polygon(id, in: board)
        return BoardDelta(removed: pieces(ofPolygon: id.slot, in: board), removedPolygons: [id.slot])
    }

    // MARK: Component removal (DF-1232): the canvas Delete, `pcb delete --object 'Component(n)'` and the eco lane's sync.

    /// The live rows of every kind (bodies and region twins included) whose header names one of the component `slots`.
    /// ponytail: one scan of every table's component column per call; index it if a tool calls it per frame.
    public static func rows(ofComponents slots: Set<UInt32>, in board: Board) -> Set<PrimitiveRef> {
        var refs: Set<PrimitiveRef> = []
        guard !slots.isEmpty else { return refs }
        for kind in PrimitiveKind.allCases {
            let table = board.table(kind), component = table.header.component
            for s in 0..<table.slotCount where slots.contains(component[s]) && table.isLive(s) { refs.insert(PrimitiveRef(kind, UInt32(s))) }
        }
        return refs
    }

    /// Components `ids` removed with every row they own (pads, tracks, arcs, vias, fills, texts, regions and 3D bodies): one
    /// delta, one undo step. Refuses a component not live in `board` or of another document. A polygon has no owner in the
    /// model: it stays (the writer refuses a `Polygons6` record naming a removed component).
    public static func componentsRemoved(_ ids: [ComponentID], in board: Board) throws(CommandError) -> BoardDelta {
        var slots: Set<UInt32> = []
        for id in ids {
            guard id.document == board.document, board.components[id] != nil else { throw .invalidArgument("no \(id) in this version") }
            slots.insert(id.slot)
        }
        return BoardDelta(removed: rows(ofComponents: slots, in: board), removedComponents: slots)
    }

    /// `row` turned `quarterTurns` times 90 degrees counter-clockwise about `pivot` (DF-1113: Space during a canvas move), exact on
    /// whole ticks: a track's ends, an arc's centre (its angles add the turn), a pad's or text's anchor (its rotation adds the turn;
    /// a pad's offsets and stack are in its frame), a via's centre, a fill's corners (its rotation stays, as `MoveComponent`'s quarter
    /// turn), a region's outline and holes (DF-1195: `applied` sees the turn and turns the saved rings and the shape twin). A
    /// schematic node is returned as it is.
    public static func turned(_ row: LibraryPrimitive, _ quarterTurns: Int, about pivot: SchematicPoint) -> LibraryPrimitive {
        let k = (quarterTurns % 4 + 4) % 4
        guard k != 0 else { return row }
        func p(_ x: inout Int64, _ y: inout Int64) { (x, y) = turned(x, y, k, about: pivot) }
        func a(_ degrees: Double) -> Double { turnedAngle(degrees, k) }
        switch row {
        case var .track(r): p(&r.startX, &r.startY); p(&r.endX, &r.endY); return .track(r)
        case var .arc(r):
            let full = r.endAngle - r.startAngle >= 360
            p(&r.centerX, &r.centerY); r.startAngle = a(r.startAngle); r.endAngle = full ? r.startAngle + 360 : a(r.endAngle); return .arc(r)
        case var .pad(r): p(&r.x, &r.y); r.rotation = a(r.rotation); return .pad(r)
        case var .via(r): p(&r.x, &r.y); return .via(r)
        case var .fill(r): p(&r.x1, &r.y1); p(&r.x2, &r.y2); return .fill(r)
        case var .text(r): p(&r.x, &r.y); r.rotation = a(r.rotation); return .text(r)
        case let .region(header, kind, outline, holes):
            func ring(_ points: [SchematicPoint]) -> [SchematicPoint] { points.map { let (x, y) = turned($0.x, $0.y, k, about: pivot); return SchematicPoint(x: x, y: y) } }
            return .region(header: header, kind: kind, outline: ring(outline), holes: holes.map(ring))
        case .node: return row
        }
    }

    /// DF-1500: `row` mirrored left-right about the vertical line through `pivot` (X while a paste floats; Y is this then a half
    /// turn), exact: every point's x reflected, an arc's angles (start, end) to (180 - end, 180 - start) (a full circle keeps
    /// them), a pad's, fill's and text's rotation negated, a text's `mirrored` toggled (M R(a) = R(-a) M, as a component flip
    /// places a text), a region's rings. A pad's offsets and stack are the caller's to refuse. A schematic node is returned as it is.
    public static func mirrored(_ row: LibraryPrimitive, about pivot: SchematicPoint) -> LibraryPrimitive {
        func x(_ v: Int64) -> Int64 { 2 * pivot.x - v }
        func a(_ degrees: Double) -> Double { normalised(degrees: -degrees) }
        switch row {
        case var .track(r): r.startX = x(r.startX); r.endX = x(r.endX); return .track(r)
        case var .arc(r):
            r.centerX = x(r.centerX)
            if r.endAngle - r.startAngle < 360 { (r.startAngle, r.endAngle) = mirroredSweep(r.startAngle, r.endAngle) }
            return .arc(r)
        case var .pad(r): r.x = x(r.x); r.rotation = a(r.rotation); return .pad(r)
        case var .via(r): r.x = x(r.x); return .via(r)
        case var .fill(r): (r.x1, r.x2) = (x(r.x2), x(r.x1)); r.rotation = a(r.rotation); return .fill(r)
        case var .text(r): r.x = x(r.x); r.rotation = a(r.rotation); r.mirrored.toggle(); return .text(r)
        case let .region(header, kind, outline, holes):
            func ring(_ points: [SchematicPoint]) -> [SchematicPoint] { points.map { SchematicPoint(x: x($0.x), y: $0.y) } }
            return .region(header: header, kind: kind, outline: ring(outline), holes: holes.map(ring))
        case .node: return row
        }
    }

    /// A counter-clockwise sweep (`start`, `end`) mirrored left-right: (180 - end, 180 - start) in [0, 360), an end of 0 written 360
    /// (as a sweep ending there is stored, so a second mirror restores it).
    static func mirroredSweep(_ start: Double, _ end: Double) -> (Double, Double) {
        let e = normalised(degrees: 180 - start)
        return (normalised(degrees: 180 - end), e == 0 ? 360 : e)
    }

    /// DF-1500: a stored polygon outline mirrored left-right about the vertical line through `pivot`: every vertex's x (the closing
    /// copies with vertex 0) and an arc vertex's centre reflected, its angles by `mirroredSweep` (a full circle, end - start >= 360,
    /// from its reflected start), radius and vertex order kept. An arc vertex still starts the arc that ends at the next corner
    /// (FLIME: the stored interval traversed either way), now from the interval's other end: it runs the other way
    /// round, as `isClockwise` reads it. The winding reverses (no consumer needs one: the pour fills non-zero).
    public static func mirrored(_ outline: [ShapeVertex], about pivot: SchematicPoint) -> [ShapeVertex] {
        outline.map { v in
            var v = v
            v.x = 2 * pivot.x - v.x
            if v.isArc {
                v.centerX = 2 * pivot.x - v.centerX
                if v.endAngle - v.startAngle >= 360 { v.startAngle = normalised(degrees: 180 - v.startAngle); v.endAngle = v.startAngle + 360 }
                else { (v.startAngle, v.endAngle) = mirroredSweep(v.startAngle, v.endAngle) }
            }
            return v
        }
    }

    /// (`x`, `y`) turned `k` (0 to 3) quarter turns counter-clockwise about `pivot`, exact on whole ticks.
    public static func turned(_ x: Int64, _ y: Int64, _ k: Int, about pivot: SchematicPoint) -> (Int64, Int64) {
        let dx = x - pivot.x, dy = y - pivot.y
        return switch k { case 0: (x, y); case 1: (pivot.x - dy, pivot.y + dx); case 2: (pivot.x - dx, pivot.y - dy); default: (pivot.x + dy, pivot.y - dx) }
    }

    /// An angle in degrees plus `k` quarter turns, below 360 (as stored angles are).
    static func turnedAngle(_ degrees: Double, _ k: Int) -> Double { (degrees + Double(90 * k)).truncatingRemainder(dividingBy: 360) }

    /// `degrees` in [0, 360).
    public static func normalised(degrees: Double) -> Double { (degrees.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) }

    /// (`x`, `y`) turned `degrees` counter-clockwise about `pivot`: exact for a multiple of 90, else rounded to the nearest tick
    /// (as `ComponentPlacement` rounds a child point). The one origin turn of `PcbEdit.turn` and `PcbEdit.move` (DF-1230, DF-1486).
    public static func turned(_ x: Int64, _ y: Int64, degrees: Double, about pivot: SchematicPoint) -> (Int64, Int64) {
        let d = normalised(degrees: degrees)
        if d.truncatingRemainder(dividingBy: 90) == 0 { return turned(x, y, Int(d / 90), about: pivot) }
        let r = d * .pi / 180, dx = Double(x - pivot.x), dy = Double(y - pivot.y)
        return (pivot.x + Int64((dx * cos(r) - dy * sin(r)).rounded()), pivot.y + Int64((dx * sin(r) + dy * cos(r)).rounded()))
    }

    /// pcb-rotate R2: polygon `id` turned `quarterTurns` counter-clockwise about `pivot` (`polygonTurned(_:degrees:...)` at 90 each).
    public static func polygonTurned(_ id: PolygonID, quarterTurns: Int, about pivot: SchematicPoint, in board: Board, pieces: Set<PrimitiveRef>? = nil) throws(CommandError) -> BoardDelta {
        try polygonTurned(id, degrees: Double(90 * quarterTurns), about: pivot, in: board, pieces: pieces)
    }

    /// Polygon `id` turned `degrees` counter-clockwise about `pivot` (Rotate Selection, Space during a move; DF-1486: any step)
    /// with its pour pieces removed (`turned(_:degrees:about:)`).
    public static func polygonTurned(_ id: PolygonID, degrees: Double, about pivot: SchematicPoint, in board: Board, pieces: Set<PrimitiveRef>? = nil) throws(CommandError) -> BoardDelta {
        try polygonReshaped(id, outline: turned(try polygon(id, in: board).outline, degrees: degrees, about: pivot), in: board, pieces: pieces)
    }

    /// A stored polygon outline turned `degrees` counter-clockwise about `pivot`: every vertex (the closing copies with vertex 0) and
    /// an arc vertex's centre by `turned(_:_:degrees:about:)` (exact at a multiple of 90, else rounded to ticks), its angles plus
    /// the turn (`turned`'s arc rule), radius kept.
    public static func turned(_ outline: [ShapeVertex], degrees: Double, about pivot: SchematicPoint) -> [ShapeVertex] {
        let d = normalised(degrees: degrees)
        guard d != 0 else { return outline }
        return outline.map { v in
            var v = v
            (v.x, v.y) = turned(v.x, v.y, degrees: d, about: pivot)
            if v.isArc {
                let full = v.endAngle - v.startAngle >= 360
                (v.centerX, v.centerY) = turned(v.centerX, v.centerY, degrees: d, about: pivot)
                v.startAngle = (v.startAngle + d).truncatingRemainder(dividingBy: 360); v.endAngle = full ? v.startAngle + 360 : (v.endAngle + d).truncatingRemainder(dividingBy: 360)
            }
            return v
        }
    }

    /// The `LibraryPrimitive` of a live row; nil for a body or an undrawn region twin (`ShapeBasedRegions6` rows are their region's).
    static func row(_ kind: PrimitiveKind, _ s: Int, in board: Board) -> LibraryPrimitive? {
        let d = board.document
        switch kind {
        case .tracks: return .track(board.tracks.columns.row(at: s, document: d))
        case .arcs: return .arc(board.arcs.columns.row(at: s, document: d))
        case .pads: return .pad(board.pads.columns.row(at: s, document: d))
        case .vias: return .via(board.vias.columns.row(at: s, document: d))
        case .fills: return .fill(board.fills.columns.row(at: s, document: d))
        case .texts: return .text(board.texts.columns.row(at: s, document: d))
        case .regions:
            // ponytail: whole ticks (the row payload is whole ticks); a fractional contour round-trips through `applied` rounded.
            let r = board.regions.columns.row(at: s, document: d), c = board.contours
            guard !r.contours.isEmpty, r.contours.upperBound <= UInt32(c.count) else { return nil }
            let rings = r.contours.map { c[$0].map { SchematicPoint(x: $0.x.whole, y: $0.y.whole) } }
            return .region(header: r.header, kind: r.kind, outline: rings[0], holes: Array(rings.dropFirst()))
        case .shapeBasedRegions, .bodies: return nil
        }
    }
}

extension ChangeSet {
    /// The objects written between two versions of one board (`Table.slotsThatMayDiffer`, sorted by liveness alone: dead to live
    /// added, live to dead removed, live to live changed), `kind` = `PrimitiveKind.name`, in kind then slot order; no bounds, no
    /// row compare (a row rewritten to an equal value is listed as changed). Nil for a reparse (a table that is not a version of `old`'s).
    public init?(from old: Board, to new: Board) {
        self.init()
        var failed = false
        func scan<S: RowStorage>(_ kind: PrimitiveKind?, _ a: Table<S>, _ b: Table<S>) {
            guard let slots = b.slotCount >= a.slotCount ? b.slotsThatMayDiffer(from: a, growing: true) : a.slotsThatMayDiffer(from: b, growing: true) else { failed = true; return }
            for s in slots {
                let object = Object(document: new.document, kind: kind?.name ?? "Polygon", slot: UInt32(s))
                switch (a.isLive(s), b.isLive(s)) {
                case (false, true): added.append(object)
                case (true, false): removed.append(object)
                case (true, true): changed.append(object)
                case (false, false): break
                }
            }
        }
        scan(.tracks, old.tracks, new.tracks); scan(.arcs, old.arcs, new.arcs); scan(.pads, old.pads, new.pads); scan(.vias, old.vias, new.vias)
        scan(.fills, old.fills, new.fills); scan(.regions, old.regions, new.regions); scan(.shapeBasedRegions, old.shapeBasedRegions, new.shapeBasedRegions)
        scan(.texts, old.texts, new.texts); scan(.bodies, old.bodies, new.bodies)
        scan(nil, old.polygons, new.polygons) // kind "Polygon" (pcb-copper C2a)
        // DF-1232: a removed component, and one an undo restores (its rows are listed above; a moved one is its rows).
        if let slots = new.components.slotCount >= old.components.slotCount ? new.components.slotsThatMayDiffer(from: old.components, growing: true)
            : old.components.slotsThatMayDiffer(from: new.components, growing: true) {
            for s in slots where old.components.isLive(s) != new.components.isLive(s) {
                let object = Object(document: new.document, kind: "Component", slot: UInt32(s))
                if new.components.isLive(s) { added.append(object) } else { removed.append(object) }
            }
        } else { failed = true }
        if failed { return nil }
        // DF-1232: a removed dimension, and one an undo restores.
        if old.removedDimensions != new.removedDimensions {
            for s in new.removedDimensions.subtracting(old.removedDimensions).sorted() { removed.append(Object(document: new.document, kind: "Dimension", slot: s)) }
            for s in old.removedDimensions.subtracting(new.removedDimensions).sorted() { added.append(Object(document: new.document, kind: "Dimension", slot: s)) }
        }
    }
}

extension LibraryPrimitive {
    /// The board header of a track, arc, via, fill, pad, text or region; nil for a schematic node.
    public var boardHeader: PrimitiveHeader? {
        get {
            switch self {
            case let .track(r): r.header
            case let .arc(r): r.header
            case let .via(r): r.header
            case let .fill(r): r.header
            case let .pad(r): r.header
            case let .text(r): r.header
            case let .region(h, _, _, _): h
            case .node: nil
            }
        }
        set {
            guard let newValue else { return }
            switch self {
            case var .track(r): r.header = newValue; self = .track(r)
            case var .arc(r): r.header = newValue; self = .arc(r)
            case var .via(r): r.header = newValue; self = .via(r)
            case var .fill(r): r.header = newValue; self = .fill(r)
            case var .pad(r): r.header = newValue; self = .pad(r)
            case var .text(r): r.header = newValue; self = .text(r)
            case let .region(_, k, o, h): self = .region(header: newValue, kind: k, outline: o, holes: h)
            case .node: break
            }
        }
    }
}
