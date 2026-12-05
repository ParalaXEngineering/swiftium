import Foundation
import AltiumContainer
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel

/// A binary PcbDoc's editing session (owner decision 2026-10-27): the shared lifecycle (transactions, undo to clean, safe save
/// and close, recovery) over the board as opened, saving its edited Rules6 and Board6 streams or edited primitive records. The
/// store owns one per file (`ProjectSession.pcbEditor(at:)`); the PCB view, Layer Stack and Rules tabs read its versions (`pcb(at:)`).
public typealias PcbEditingSession = EditingSession<PcbConstraintArchive>
public typealias PcbEditingState = EditingState<PcbDocument>

/// One edit of a board: constraint edits applied in order (`PcbDocument.applying(_:)`: each reference names the state after the
/// edits before it, so a rename goes last), one primitive's properties, or a `BoardDelta` of changed, added and removed rows (a
/// canvas move or drag, `pcb add`, `pcb delete`, `pcb move`: one case for every structural command, contracts C7 and D2). All
/// kinds save together; with a layer stack edit pending, primitives keep their layers (`PcbPreservingWriter`). A delta is
/// refused with its reason before anything applies (`BoardDelta.refusal(in:)`: D9, pour pieces, component children, locked
/// rows). Each command ends with the commit check (`PcbConstraintArchive.checked`: the writer's rules and record encoders, the
/// full writer where they cannot decide), so a transaction straight on the board's `DocumentSession` refuses what the writer
/// cannot save; the full writer and its verification follow in the session's background run and at save (plan D7).
public enum PcbEdit: Command, Equatable {
    case constraints([PcbConstraintEdit])
    case primitive(PcbPrimitiveEdit)
    case delta(BoardDelta)
    /// A canvas move of components with free rows (`BoardEditController`): the free rows' `delta` as `.delta` applies it, then each
    /// component's origin turned `degrees` counter-clockwise about `pivot` (nil: its own origin; as `.turn`), translated by (`dx`,
    /// `dy`) ticks with its children and turned `degrees` about that moved origin (`MoveComponent.moved`, its refusals standing;
    /// Space during the move, DF-1230: the whole selection about the grabbed point), then the one writer check, so the selection
    /// moves as one transaction.
    case move(BoardDelta, components: [ComponentID], dx: Int64, dy: Int64, degrees: Double = 0, about: SchematicPoint? = nil)
    /// Rotate Selection (`BoardEditController.rotateSelection(quarterTurns:)`): the free rows' `delta` (already turned) as `.delta`,
    /// then each component's origin turned `degrees` counter-clockwise about `pivot` (nil: its own origin; exact for a multiple of
    /// 90, else rounded to a tick) and the component turned as much about it (`MoveComponent.moved` with its own offset, its
    /// refusals standing), then the one writer check.
    case turn(BoardDelta, components: [ComponentID], about: SchematicPoint?, degrees: Double)
    /// DF-1231: a component's designator or comment text dragged alone (`BoardEditController`), as Altium: the text translated by
    /// (`dx`, `dy`) ticks and its component's `nameAutoPosition` or `commentAutoPosition` set to 0 (Manual); the component and its
    /// other rows stay. Refused for any other row and on a locked component; then the one writer check.
    case componentText(PrimitiveRef, dx: Int64, dy: Int64)
    /// Define Board Shape from Selected Objects (`boardShape(from:in:)`): the Board6 outline replaced by these vertices
    /// (`PcbDocument.settingBoardOutline`); the selected rows stay. Saved behind `PcbDocument.savesBoardShape`.
    case boardShape([ShapeVertex])
    public func apply(to document: PcbDocument) throws(CommandError) -> PcbDocument {
        switch self {
        case let .constraints(edits):
            do { let next = try document.applying(edits); try PcbConstraintArchive.checked(next); return next }
            catch { throw .refused(reason: String(describing: error)) }
        case let .primitive(edit): return try edit.apply(to: document)
        case let .delta(delta): return try Self.move(delta, [], in: document)
        case let .move(delta, components, dx, dy, degrees, pivot):
            return try Self.move(delta, try Self.placements(components, about: pivot, degrees: degrees, dx: dx, dy: dy, in: document.board), in: document)
        case let .turn(delta, components, pivot, degrees):
            guard BoardDelta.normalised(degrees: degrees) != 0 else { return try Self.move(delta, [], in: document) }
            return try Self.move(delta, try Self.placements(components, about: pivot, degrees: degrees, dx: 0, dy: 0, in: document.board), in: document)
        case let .boardShape(vertices):
            do { let next = try document.settingBoardOutline(vertices); try PcbConstraintArchive.checked(next); return next }
            catch { throw .refused(reason: String(describing: error)) }
        case let .componentText(ref, dx, dy):
            let board = document.board
            guard ref.kind == .texts, let id = TextID(board.document, ref.slot), let text = board.texts[id], text.isDesignator || text.isComment,
                  let owner = text.header.component, var component = board.components[owner] else {
                throw .invalidArgument("\(ref) is not a component's designator or comment")
            }
            if component.locked { throw .refused(reason: "\(component.designator) is locked; unlock it in Properties first.") }
            if text.isDesignator { component.nameAutoPosition = 0 } else { component.commentAutoPosition = 0 }
            var next = document
            next.board = try BoardDelta(changed: [ref: BoardDelta.moved(.text(text), by: dx, dy)], changedComponents: [owner.slot: component]).applied(to: board).board
            do { try PcbConstraintArchive.checked(next) } catch { throw .refused(reason: "The PCB writer cannot save this edit: \(error)") }
            return next
        }
    }

    /// Each component's `MoveComponent` for `.move` and `.turn`: its origin turned `degrees` about `pivot` (nil: its own origin;
    /// `BoardDelta.turned(_:_:degrees:about:)`, exact at a quarter turn, else rounded to a tick) and moved by (`dx`, `dy`), the
    /// component turned as much about it. The canvas preview places the same (`BoardDelta.componentsTurned`).
    static func placements(_ components: [ComponentID], about pivot: SchematicPoint?, degrees: Double, dx: Int64, dy: Int64, in board: Board) throws(CommandError) -> [MoveComponent] {
        let d = BoardDelta.normalised(degrees: degrees)
        var moves: [MoveComponent] = []
        for id in components {
            guard let c = board.components[id] else { throw .invalidArgument("component not found") }
            let (x, y) = pivot.map { BoardDelta.turned(c.x, c.y, degrees: d, about: $0) } ?? (c.x, c.y)
            moves.append(MoveComponent(component: id, deltaX: x - c.x + dx, deltaY: y - c.y + dy, degrees: d))
        }
        return moves
    }

    private static func move(_ delta: BoardDelta, _ moves: [MoveComponent], in document: PcbDocument) throws(CommandError) -> PcbDocument {
        if let reason = delta.refusal(in: document) { throw .refused(reason: reason) }
        var next = document
        if !delta.isEmpty || moves.isEmpty { next.board = try delta.applied(to: document.board).board }
        for move in moves { next = try move.moved(next) }
        do { try PcbConstraintArchive.checked(next) } catch { throw .refused(reason: "The PCB writer cannot save this edit: \(error)") }
        return next
    }

    /// The objects whose rows differ between two versions (`ChangeSet.init(from:to:)`, `kind` = `PrimitiveKind.name`), with the
    /// `constraints` category when a Rules6 or Board6 stream changed. Bounds stay nil: no reader asks for them yet, and they would
    /// cost a row walk per publish. A reparse (no common version) names nothing.
    static func changes(from old: PcbDocument, to new: PcbDocument) -> ChangeSet {
        var set = ChangeSet(from: old.board, to: new.board) ?? ChangeSet()
        if old.constraintStreams != new.constraintStreams { set.categories = ["constraints"] }
        return set
    }
}

extension BoardDelta {
    /// `board` with components `ids` turned `degrees` counter-clockwise, each origin about `pivot` (nil: its own) and the component
    /// about it, as `PcbEdit.move` places them with no offset (`PcbEdit.placements`, `MoveComponent.placed`: children's text, pad
    /// and fill rules, region and body outlines; no document checks): the canvas preview of components turned during their move
    /// (DF-1230), whose commit is `PcbEdit.move` with the same degrees and pivot.
    public static func componentsTurned(_ ids: [ComponentID], degrees: Double, about pivot: SchematicPoint?, in board: Board) throws(CommandError) -> Board {
        var board = board
        for move in try PcbEdit.placements(ids, about: pivot, degrees: degrees, dx: 0, dy: 0, in: board) { board = try move.placed(board) }
        return board
    }

    /// `row` turned `degrees` counter-clockwise about `pivot` by `ComponentPlacement`'s rules, each point rounded to a tick (Rotate
    /// Selection at a rotation step that is not a quarter turn, DF-1480; a quarter turn is `turned`, exact).
    public static func rowTurned(_ row: LibraryPrimitive, degrees: Double, about pivot: SchematicPoint, in board: Board) throws(CommandError) -> LibraryPrimitive {
        try ComponentPlacement(turning: degrees, about: pivot).placed(row, stacks: board.padStacks)
    }

    /// Why a command or the canvas may not change or remove `ref`'s row, nil for a free, unlocked track, arc, pad, via, fill, text or
    /// region of `board`: a component's child or body (D4: Move Component moves them), a pour piece (D3: its pour owns it), a locked
    /// row (flags bit `0x0004` clear). The one place for these rules: `PcbEdit.delta` and the board edit controller share it.
    public static func rowRefusal(_ ref: PrimitiveRef, in board: Board) -> String? {
        let table = board.primitiveTables[Int(ref.kind.rawValue)].table, h = table.header, s = Int(ref.slot)
        guard table.isLive(s) else { return "There is no \(ref) in this version of the board." }
        if ref.kind == .bodies || h.component[s] != .max { return "\(ref) belongs to a component; move the component instead." }
        if h.polygon[s] != .max { return "\(ref) is a piece of a polygon pour; it moves with its polygon (repour it outside Swiftium)." }
        if h.flags[s] & 0x0004 == 0 { return "\(ref) is locked; unlock it in Properties first." }
        return nil
    }

    /// Why this delta cannot apply to `document`, nil when it can: `rowRefusal` of each changed or removed row (an ECO field change,
    /// `isEcoFieldChange`, passes it in a delta of the ECO apply: `ecoFields`), an added row that
    /// names a component or a polygon. Checked before the writer runs; the writer's own refusals
    /// (`PcbPreservingWriter.structuralRefusal`, pour pieces, framed texts) still apply after.
    /// pcb-copper C2a: a changed or removed polygon refuses when locked or a split plane, an outline change that leaves fewer than
    /// three corners, a reshape with a changed arc edge that is no consistent arc (pcb-arcs A1: `arcRefusal`; a translation or a turn at any angle keeps its arcs, DF-1486), a reshape whose changed edges have no length
    /// or cross the outline (poly-handles P2: `outlineRefusal`, vertex and edge drags alike); the pieces of an edited polygon removed in
    /// the same delta pass (the save removes them with the polygon edit, C2b).
    public func refusal(in document: PcbDocument) -> String? {
        let board = document.board, edited = editedPolygons
        func owner(_ ref: PrimitiveRef) -> UInt32 {
            let table = board.primitiveTables[Int(ref.kind.rawValue)].table
            return Int(ref.slot) < table.slotCount ? table.header.polygon[Int(ref.slot)] : .max
        }
        // DF-1232: a removed dimension must be live and unlocked (Swiftium does not unlock dimensions yet).
        for slot in removedDimensions.sorted() {
            guard board.isDimensionLive(slot) else { return "There is no Dimension(\(slot)) in this version of the board." }
            if board.dimensionRecords[Int(slot)].values.locked == true { return "Dimension(\(slot)) is locked; unlock it outside Swiftium first." }
        }
        // DF-1232: a removed component must be live and unlocked; its own rows removed with it pass `rowRefusal` below.
        for slot in removedComponents.sorted() {
            guard let id = ComponentID(board.document, slot), let c = board.components[id] else { return "There is no Component(\(slot)) in this version of the board." }
            if c.locked { return "\(c.designator) is locked; unlock it in Properties first." }
        }
        func removedOwner(_ ref: PrimitiveRef) -> Bool {
            let table = board.primitiveTables[Int(ref.kind.rawValue)].table
            return removed.contains(ref) && Int(ref.slot) < table.slotCount && removedComponents.contains(table.header.component[Int(ref.slot)])
        }
        for slot in edited.sorted() {
            guard let id = PolygonID(board.document, slot), let row = board.polygons[id] else { return "There is no Polygon(\(slot)) in this version of the board." }
            if row.isSplitPlane { return "Split planes cannot be edited on the canvas yet." }
            if row.locked { return "\(id) is locked; unlock it in Properties first." }
            guard let change = changedPolygons[slot], Int(row.outline) < board.shapeOutlines.count else { continue }
            let old = Self.polygonCorners(Array(board.shapeOutlines[row.outline])), new = Self.polygonCorners(change.outline)
            guard new.count >= 3 else { return "A polygon outline needs at least three vertices." }
            // A drag never changes the stored count: fewer corners then means a corner landed on corner 0 (its copy was dropped).
            if new.count < old.count, change.outline.count == board.shapeOutlines[row.outline].count { return "A polygon edge cannot have zero length." }
            // A translation, or (pcb-rotate R2, `polygonTurned`) a turn of it, keeps its arcs: corners and centres move as one (a
            // quarter turn exactly, any other angle within its tick rounding, DF-1486; `isRigidOutline`, which the writer shares).
            guard !PcbDocument.isRigidOutline(old, new) else { continue }
            // pcb-arcs A1: a reshape's arc edges that are not stored as they were (the same arc vertex ending at the same corner) must be
            // consistent arcs (`arcRefusal`).
            let a = Array(old), b = Array(new), same = a.count == b.count
            let kept = Set(a.indices.filter { a[$0].isArc }.map { [a[$0], a[($0 + 1) % a.count]] })
            for k in b.indices where b[k].isArc && !kept.contains([b[k], b[(k + 1) % b.count]]) {
                if let reason = Self.arcRefusal(b[k], to: b[(k + 1) % b.count]) { return reason }
            }
            var moved = same ? b.indices.filter { a[$0] != b[$0] } : []
            // DF-1251: a count change (a vertex added or removed) replaces the corners between the common prefix and suffix. Its
            // changed corners are the new ones, else (a removal) the corner before the gap, whose edge is the new one.
            if !same {
                var p = 0, s = 0
                while p < min(a.count, b.count), a[p] == b[p] { p += 1 }
                while s < min(a.count, b.count) - p, a[a.count - 1 - s] == b[b.count - 1 - s] { s += 1 }
                moved = p < b.count - s ? Array(p..<b.count - s) : [(p + b.count - 1) % b.count]
            }
            // poly-handles P2: the edges at a changed corner keep a length and cross no edge. A degeneracy the outline already had
            // at those corners (Altium accepts spikes) does not refuse a drag.
            // ponytail: a drag adding a new crossing next to an old degeneracy passes; per-edge old/new comparison if that matters.
            if let reason = Self.outlineRefusal(b, changed: moved), !(same && Self.outlineRefusal(a, changed: moved) != nil) { return reason }
        }
        // eco-place E3 P3: an ECO footprint change in place (`PcbFootprintPlacement.changed`: the component row changes its PATTERN)
        // removes that component's rows and adds the new footprint's, owned by it.
        let swapped = ecoFields ? Set(changedComponents.compactMap { slot, row in board.components[ComponentID(board.document, slot)!].flatMap { $0.pattern != row.pattern ? slot : nil } }) : []
        func swappedRow(_ ref: PrimitiveRef) -> Bool {
            let table = board.primitiveTables[Int(ref.kind.rawValue)].table
            return !swapped.isEmpty && Int(ref.slot) < table.slotCount && swapped.contains(table.header.component[Int(ref.slot)])
        }
        var eco = Set<PrimitiveRef>()
        for ref in Set(changed.keys).union(removed).sorted() {
            if removed.contains(ref), edited.contains(owner(ref)) || swappedRow(ref) || removedOwner(ref) { continue }
            guard let reason = Self.rowRefusal(ref, in: board) else { continue }
            guard ecoFields, !removed.contains(ref), let row = changed[ref], Self.isEcoFieldChange(ref, to: row, in: board) else { return reason }
            eco.insert(ref)
        }
        let changedRows = changed.sorted(by: { $0.key < $1.key }).filter({ !eco.contains($0.key) }).map(\.value)
        for (i, row) in (changedRows + added.map(\.row)).enumerated() {
            guard let h = row.boardHeader else { return "A schematic node is not a board row." }
            if let c = h.component, i < changedRows.count || !swapped.contains(c.slot) { return "A new row cannot belong to a component; place the footprint instead." }
            if h.polygon != nil { return "A new row cannot be a piece of a polygon pour; the pour owns its pieces." }
        }
        return nil
    }

    /// ECO E2c (the one exception to `rowRefusal`'s component and lock rules): a component child or locked row whose only change
    /// is its net (pin-net and removed-net lines), or a component's designator or comment text whose only change is its text
    /// (designator and comment lines). Altium's ECO changes them on locked rows and components too. Pour pieces and bodies never pass.
    static func isEcoFieldChange(_ ref: PrimitiveRef, to new: LibraryPrimitive, in board: Board) -> Bool {
        guard var old = row(ref, in: board), old.boardHeader?.polygon == nil else { return false }
        old.boardHeader?.net = new.boardHeader?.net
        if case let .text(t) = new, case var .text(o) = old, o.isDesignator || o.isComment { o.text = t.text; old = .text(o) }
        return old == new
    }

    /// The refusal of an inconsistent polygon arc edge (`arcRefusal`).
    public static let inconsistentArcRefusal = "This polygon arc does not fit its corners; undo the edit or reshape it outside Swiftium."

    /// pcb-arcs A1: why the arc that `v` starts and `next` ends is no consistent arc, nil when it is: a radius above zero, finite
    /// angles, a sweep in (0, 360), and its two ends at the stored angles' points within 2 ticks (the scene builder's tolerance),
    /// either way round.
    static func arcRefusal(_ v: ShapeVertex, to next: ShapeVertex) -> String? {
        guard v.radius > 0, v.startAngle.isFinite, v.endAngle.isFinite, (v.endAngle - v.startAngle).truncatingRemainder(dividingBy: 360) != 0 else { return inconsistentArcRefusal }
        let r = Double(v.radius)
        func near(_ degrees: Double, _ p: ShapeVertex) -> Bool {
            hypot(Double(v.centerX) + r * cos(degrees * .pi / 180) - Double(p.x), Double(v.centerY) + r * sin(degrees * .pi / 180) - Double(p.y)) <= 2
        }
        return (near(v.startAngle, v) && near(v.endAngle, next)) || (near(v.endAngle, v) && near(v.startAngle, next)) ? nil : inconsistentArcRefusal
    }

    /// poly-handles P2: why the outline `c` (its corners) is degenerate at the corners `changed`, nil when not: an edge from or to
    /// one of them has no length, meets an edge it shares no corner with, or folds back over its neighbour. O(changed x n), exact
    /// (Int128). ponytail: an arc edge counts as its chord, so an edge crossing only the arc's bulge passes.
    static func outlineRefusal(_ c: [ShapeVertex], changed: [Int]) -> String? {
        let n = c.count
        func vector(_ p: ShapeVertex, _ q: ShapeVertex) -> (x: Int128, y: Int128) { (Int128(q.x) - Int128(p.x), Int128(q.y) - Int128(p.y)) }
        func cross(_ p: ShapeVertex, _ q: ShapeVertex, _ r: ShapeVertex) -> Int128 {
            let u = vector(p, q), v = vector(p, r)
            return (u.x * v.y - u.y * v.x).signum()
        }
        // r, collinear with p q, lies on the segment.
        func on(_ p: ShapeVertex, _ q: ShapeVertex, _ r: ShapeVertex) -> Bool { min(p.x, q.x) <= r.x && r.x <= max(p.x, q.x) && min(p.y, q.y) <= r.y && r.y <= max(p.y, q.y) }
        func meet(_ a: ShapeVertex, _ b: ShapeVertex, _ p: ShapeVertex, _ q: ShapeVertex) -> Bool {
            let (d1, d2, d3, d4) = (cross(p, q, a), cross(p, q, b), cross(a, b, p), cross(a, b, q))
            // A shared corner position (a keyhole, a repeated corner) is a touch, not a crossing, unless the edges fold over each other.
            for (u, ou, w, ow) in [(a, b, p, q), (a, b, q, p), (b, a, p, q), (b, a, q, p)] where (u.x, u.y) == (w.x, w.y) {
                let s = vector(u, ou), t = vector(u, ow)
                return d1 == 0 && d2 == 0 && s.x * t.x + s.y * t.y > 0
            }
            if d1 * d2 < 0 && d3 * d4 < 0 { return true }
            return (d1 == 0 && on(p, q, a)) || (d2 == 0 && on(p, q, b)) || (d3 == 0 && on(a, b, p)) || (d4 == 0 && on(a, b, q))
        }
        // The edges p v and v q fold back over each other (a spike at v).
        func spike(_ p: ShapeVertex, _ v: ShapeVertex, _ q: ShapeVertex) -> Bool {
            let a = vector(v, p), b = vector(v, q)
            return cross(p, v, q) == 0 && a.x * b.x + a.y * b.y > 0
        }
        let edges = Set(changed.flatMap { [($0 + n - 1) % n, $0] }).sorted()
        if edges.contains(where: { (c[$0].x, c[$0].y) == (c[($0 + 1) % n].x, c[($0 + 1) % n].y) }) { return "A polygon edge cannot have zero length." }
        for i in edges {
            let a = c[i], b = c[(i + 1) % n]
            if spike(c[(i + n - 1) % n], a, b) || spike(a, b, c[(i + 2) % n]) { return "A polygon outline cannot cross itself." }
            for j in 0..<n where j != i && j != (i + 1) % n && (j + 1) % n != i && meet(a, b, c[j], c[(j + 1) % n]) { return "A polygon outline cannot cross itself." }
        }
        return nil
    }
}

// MARK: Placement tools (3b, batch E1a and E1b)

extension BoardDelta {
    /// The tools that place on a board: E1a's track, arc and via, E1b's pad, fill, region and text.
    public static let placementTools: [PlacementTool] = [.track, .arc, .via, .pad, .fill, .region, .text]

    /// The rows a placement tool adds (plan 3b): `LibraryPlacement.primitives` (the footprint editor's row builder, not a second
    /// one) over the clicked `points` on `layer`: a track chain as one track per segment, the 3-point arc (centre, radius and start,
    /// end), a via or a pad at one point (their template's Multi-Layer header and span or hole; `layer` is not applied to them), a
    /// fill from two corners, a region from its path (3 points or more; fewer give the track chain the footprint editor previews),
    /// a text at one point. `template`: the last row that tool placed, else `placementTemplate` (the Track tool routes through
    /// `routing` instead, `PcbRouting.swift`: corners, layer switches and the width resolver). `net` goes on every copper row (`net(under:layer:board:index:tolerance:)`), never on a text. The rows carry no
    /// `like`: the writer picks a sibling template of the row's record layout or the minimal form (`PcbPreservingWriter.structuralTemplate`);
    /// a pad names no stack (a round hole, no sub-block 6: a like-less row cannot know a clone template's stack block layout) unless
    /// its template does, and keeps its template's designator; `applied` appends a region's shape twin and refuses where the
    /// region tables differ.
    public static func placing(_ tool: PlacementTool, points: [SchematicPoint], layer: PcbLayer, template: LibraryPrimitive? = nil,
                               net: NetID? = nil) throws(CommandError) -> BoardDelta {
        guard placementTools.contains(tool) else { throw .invalidArgument("The \(tool.rawValue) tool does not place on a board") }
        let template = template ?? placementTemplate(tool), rows: [LibraryPrimitive]
        do { rows = try LibraryPlacement.primitives(tool, points: points, schematic: false, template: template, layer: layer, designator: LibraryPlacement.designator(of: template) ?? "0") }
        catch let error as CommandError { throw error } catch { throw .invalidArgument(String(describing: error)) }
        return added(rows, net: net)
    }

    /// New rows as a delta of adds, `net` on every copper row and never on a text (`placing`, `routing`).
    static func added(_ rows: [LibraryPrimitive], net: NetID?) -> BoardDelta {
        BoardDelta(added: rows.map { var row = $0; if case .text = row {} else { row.boardHeader?.net = net }; return Added(row) })
    }

    /// A tool's first object on a board: the footprint editor's default row (`LibraryPlacement.defaultPrimitive`: track and arc 6 mil
    /// wide, via 50 / 28 mil Top to Bottom, fill, copper region) except Altium's PCB editor defaults where the board differs from a
    /// footprint: a free pad is a Multi-Layer through pad (round 60 mil, 30 mil hole, designator "0": Altium numbers free board pads
    /// 0, a footprint's from 1; solder and paste mask expansions from the rules, not from the hole edge) and a text is the stroke
    /// font's "String", 60 mil high, 10 mil stroke (`applied` gives it stroke font 1, DF-834), unframed and not inverted.
    public static func placementTemplate(_ tool: PlacementTool) -> LibraryPrimitive {
        switch tool {
        case .pad:
            let round = PadShape(shape: 1, sizeX: 600_000, sizeY: 600_000)
            return .pad(.init(header: PrimitiveHeader(layer: PcbLayer(0x0103_000F)), designator: "0", x: 0, y: 0, top: round, middle: round, bottom: round,
                              holeSize: 300_000, rotation: 0, plated: true, stackMode: 0, mask: PCBMaskSettings(fromHole: false)))
        case .text:
            return .text(.init(header: PrimitiveHeader(layer: LibraryPlacement.topLayer), x: 0, y: 0, height: 600_000, strokeWidth: 100_000, rotation: 0,
                               mirrored: false, kind: 0, font: "Arial", text: "String"))
        default: return LibraryPlacement.defaultPrimitive(tool, schematic: false)
        }
    }

    /// The net a placement at `point` on `layer` joins: that of the one copper row (a track, arc, fill, pad or via whose copper
    /// reaches `layer`: via spans and pad stacks as the index files them, pour pieces left out) whose shape holds `point` within
    /// `tolerance` (a via's or pad's hole counts). Nil over empty space, or where rows of two nets meet. The index's layer query
    /// (`SpatialIndex.forEachCopper`) names the few candidates and only their own scene objects are built for the exact test
    /// (`PCBScene.objects(of:)`): no pass over the board's rows.
    public static func net(under point: SchematicPoint, layer: PcbLayer, board: Board, index: SpatialIndex, tolerance: Double = 0) -> NetID? {
        copper(under: point, layer: layer, board: board, index: index, tolerance: tolerance).net
    }

    /// `net(under:...)` with the width of the track or arc there (the widest when several hold `point`, whatever their nets): the
    /// route head's fallback width (E2). Nil `width` over anything else.
    public static func copper(under point: SchematicPoint, layer: PcbLayer, board: Board, index: SpatialIndex, tolerance: Double = 0) -> (net: NetID?, width: Int64?) {
        let reach = Int64(min(max(0, tolerance), 1e9).rounded(.up)) + 1
        let rect = BoundingBox(minX: point.x - reach, minY: point.y - reach, maxX: point.x + reach, maxY: point.y + reach)
        let tables = board.primitiveTables.map(\.table)
        var refs: Set<PrimitiveRef> = []
        index.forEachCopper(on: layer, intersecting: rect) { ref in
            let h = tables[Int(ref.kind.rawValue)].header, s = Int(ref.slot)
            if [.tracks, .arcs, .vias, .pads, .fills].contains(ref.kind), h.polygon[s] == .max, h.net[s] != .max { refs.insert(ref) }
        }
        guard !refs.isEmpty else { return (nil, nil) }
        let p = ScenePoint(x: Double(point.x), y: Double(point.y))
        var nets: Set<UInt32> = [], width: Int64?
        for object in PCBScene.objects(of: refs, in: board, text: PCBTextContext()) {
            guard let ref = object.identity.pcb, refs.contains(ref), SceneHit.hits(object, at: p, tolerance: tolerance) || SceneHit.inHole(object, at: p) else { continue }
            nets.insert(tables[Int(ref.kind.rawValue)].header.net[Int(ref.slot)])
            switch row(ref, in: board) {
            case let .track(t)?: width = max(width ?? 0, t.width)
            case let .arc(a)?: width = max(width ?? 0, a.width)
            default: break
            }
        }
        return (nets.count == 1 ? NetID(board.document, nets.first!) : nil, width)
    }
}

extension EditingSession where Archive == PcbConstraintArchive {
    /// The spatial index of the current version (derived from the open on, patched per version): `pcb place`'s net lookup.
    public func spatialIndex() async throws -> (version: VersionToken, value: SpatialIndex) {
        try await session.derived(DerivedKey<SpatialIndex>(), orDerive: pcbSpatialIndexBuilder())
    }
}

extension LibraryPrimitive {
    // `boardHeader` lives in SwiftiumDerived (BoardDelta.swift): `BoardDelta.applied` moves rows onto added nets.
    /// The table a board row belongs to (`.regions` for a region; `.tracks` for a node, which no board accepts).
    var kind: PrimitiveKind {
        switch self {
        case .track, .node: .tracks
        case .arc: .arcs
        case .via: .vias
        case .fill: .fills
        case .pad: .pads
        case .text: .texts
        case .region: .regions
        }
    }
}

extension PcbPrimitiveEdit {
    /// The edits of `pcb add --like` (one transaction, one undo step): a free copy of `ref`'s track, arc, via, fill, pad, text or
    /// region (its component and polygon cleared, its `like` set for the writer's clone source), then with `values` the `pcb set`
    /// of the new row (DF-1100 resolved): the copy's own fields decide what is editable (no mask side-table entry, the union index
    /// the writer zeroes), not `ref`'s. The new ref is the one `applied` gives on a fork of `document`'s board (the next slot). A
    /// pad copied with values gets its own copy of `ref`'s stack (`Added.stack`), so a stack edit does not touch `ref`'s.
    public static func copy(of ref: PrimitiveRef, setting values: [String: String], in document: PcbDocument, unit: LengthUnit = .mil,
                            locale: Locale = .current) throws(CommandError) -> [PcbEdit] {
        var object: LibraryObject
        if ref.kind == .regions {
            guard let row = BoardDelta.row(ref, in: document.board) else { throw .invalidArgument("No region \(ref) on this board") }
            object = LibraryObject(row)
        } else {
            guard let found = PcbProperties.libraryObject(ref, in: document.board) else { throw .invalidArgument("No track, arc, via, fill, pad, text or region \(ref) on this board") }
            object = found
        }
        object.primitive.boardHeader?.component = nil; object.primitive.boardHeader?.polygon = nil
        if case var .text(t) = object.primitive { t.isDesignator = false; t.isComment = false; object.primitive = .text(t) }
        let add = BoardDelta(added: [.init(object.primitive, like: ref, stack: values.isEmpty ? nil : object.stack)])
        guard !values.isEmpty else { return [.delta(add)] }
        let new = try add.applied(to: document.board.forked()).refs[0]
        return [.delta(add), .primitive(PcbPrimitiveEdit(.primitive(document.board.document, new), values, unit: unit, locale: locale))]
    }
}

/// The writer of one opened file: every version carries its source container, so the archive only names the document it reads
/// (a recovered file is another). Undo publishes the earlier document snapshot, whose streams save the opened bytes again.
public struct PcbConstraintArchive: EditingArchive {
    public typealias Document = PcbDocument
    public typealias Edit = PcbEdit
    let document: DocumentID

    /// Nothing more to check: `next` comes from `PcbEdit` commands (this archive's `Edit`), each of which runs the commit check
    /// (`checked`) before it returns. The full writer verifies each published version in the session's background run
    /// (`backgroundVerified`) and at save; recovery verifies the recovered one (`savedData`).
    public func check(_ next: PcbDocument, from current: PcbDocument) async throws {}

    /// The full writer and `verifyPreservedStreams` on a published version, off the actor (`EditingSession.verifyInBackground`);
    /// its refusal is the state's `writerFailure`, shown by the board tab.
    /// pcb-paste C2: a version a save gate refuses (`recoveryUnavailable`: a pasted polygon or component, a polygon edit; only
    /// with a gate off, which a test sets) is not run: it applies and undoes as designed, and its save refuses with the gate's sentence, not this "undo it" banner.
    public func backgroundVerified(_ document: PcbDocument) async throws -> Data? {
        if recoveryUnavailable(document) { return nil }
        do { return try Self.patched(document) } catch { throw CommandError.refused(reason: "The PCB writer cannot save the last edit; undo it: \(error)") }
    }

    /// The saved bytes, reopened as a board whose rules, stack, layer names and primitive rows (tracks, arcs, vias, fills, pads,
    /// texts, regions, compared in order: a structural save renumbers them) are the edited ones.
    public func savedData(_ document: PcbDocument) async throws -> Data { try await savedData(document, verified: nil) }

    /// The same; `verified` (the bytes the full writer left for exactly this document: the background run, or a commit or
    /// preflight whose check fell back to `patched`) skips the writer run, never the reopen check.
    public func savedData(_ document: PcbDocument, verified: Data?) async throws -> Data { try await savedDocument(document, verified: verified).bytes }

    /// The same, with the reopened document when the check read one (the save's rebase reuses it: one parse per save).
    public func savedDocument(_ document: PcbDocument, verified: Data?) async throws -> (bytes: Data, reopened: PcbDocument?) {
        let bytes = try verified ?? Self.patched(document), primitives = document.primitivesEdited
        guard !document.constraintStreams.isEmpty || primitives else { return (bytes, nil) }
        let read = try await PcbDocument(data: bytes, document: document.board.document), reopened = read.board, board = try document.boardAsSaved()
        // In order, by layer: t21-ecofirst B1917, a placement's added layers may follow dead slots of a tried delta (the reopen has none).
        func layerNames(_ b: Board) -> [String] { b.layers.ids.compactMap { b.layers[$0].map { "\($0.layer.rawValue) \($0.name)" } } }
        guard !primitives || PcbDocument.samePrimitives(reopened, board, pourState: false), document.keepsNetsByName(reopened), reopened.rules == board.rules, reopened.planeRules == board.planeRules, reopened.maskRules == board.maskRules,
              reopened.layerStack == board.layerStack, layerNames(reopened) == layerNames(board) else { throw PcbWriteError.verificationFailed }
        return (bytes, read)
    }

    /// save-base: the document an in-place save of `document` as `bytes` continues from (`PcbDocument.rebased(on:)`): the
    /// save's reopened board (`reopened`), else the bytes read here. The pours `document` still badges carry over by saved
    /// ordinal (a structural save renumbers polygons in slot order). Nil (no rebase) unless `document.rebasesOnSave`.
    public func rebased(_ document: PcbDocument, saved bytes: Data, reopened: PcbDocument?) async throws -> PcbDocument? {
        guard document.rebasesOnSave else { return nil }
        let read: PcbDocument
        if let reopened { read = reopened } else { read = try await PcbDocument(data: bytes, document: document.board.document) }
        var next = document.rebased(on: read)
        let pending = document.needsRepour
        if !pending.isEmpty {
            let live = Array(document.board.polygons.ids), saved = Array(read.board.polygons.ids)
            next.pendingRepours = Set(pending.compactMap { id in live.firstIndex(of: id).flatMap { saved.indices.contains($0) ? saved[$0].slot : nil } })
        }
        return next
    }

    public func owns(_ document: PcbDocument) -> Bool { document.board.document == self.document }

    /// pcb-copper C2a/C2b: no crash recovery while the writer refuses a standing polygon edit (`PcbDocument.polygonEditBlocker`:
    /// any polygon edit while `savesPolygonEdits` is off; DF-1254: one with a component move has its snapshot).
    /// eco-place E3: the same while a placed component waits for its gate (`PcbDocument.ecoPlacementBlocker`), or a board shape
    /// for its own (`boardShapeBlocker`). Every gate is on by default: only a test that opens the board with one off reaches this.
    public func recoveryUnavailable(_ document: PcbDocument) -> Bool { document.polygonEditBlocker != nil || document.ecoPlacementBlocker != nil || document.boardShapeBlocker != nil }

    public func recoveryArchive(_ data: Data, assets: [String: Data], url: URL) async throws -> (Self, PcbDocument) {
        let recovered = try await PcbDocument(data: data, document: DocumentID(), sourceURL: url)
        let archive = Self(document: recovered.board.document)
        _ = try await archive.savedData(recovered)
        return (archive, recovered)
    }

    /// The preserving writer's bytes, with each stream of the reopened container compared to its source or edited bytes, outside
    /// the records of edited primitives (`verifyPreservedStreams`); left in `WriterOutput.capture` when one is set.
    static func patched(_ document: PcbDocument) throws -> Data {
        let bytes = try document.verifiedPreservingData()
        WriterOutput.capture?.keep(bytes)
        return bytes
    }

    /// The commit check (plan D7, 1e), run by each `PcbEdit` command on its result: `PcbDocument.checkWritable` (the writer's
    /// rules and record encoders over the changed and added rows; no container built or verified), else `patched` where it
    /// cannot decide, so the check is never weaker than the full writer, only faster on the common path.
    static func checked(_ document: PcbDocument) throws {
        // pcb-copper C2a: a polygon edit the writer refuses (`PcbDocument.polygonEditBlocker`; the gates are on by default since
        // 2026-11-19, a test turns one off) applies on screen and in undo; only the save refuses it. A polygon edit the writer saves
        // (C2b, gate on) is checked like any other.
        // ponytail: edits made on top of a refused one skip the commit check, as the save refuses while it stands; check them with
        // the polygon rows set back if that ever needs to be saveable alongside them.
        if document.polygonEditBlocker != nil || document.ecoPlacementBlocker != nil || document.boardShapeBlocker != nil { WriterOutput.capture?.drop(); return }
        if try !document.checkWritable() { _ = try patched(document) } else { WriterOutput.capture?.drop() }
    }
}

extension EditingSession where Archive == PcbConstraintArchive {
    static func open(data: Data, document id: DocumentID, url: URL, backingURL: URL) async throws -> PcbEditingSession {
        // Its own copy of the bytes (the store maps files): the in-place save compares the file with bytes no other writer changes.
        var bytes = Data(count: data.count)
        data.withUnsafeBytes { source in bytes.withUnsafeMutableBytes { $0.copyMemory(from: source) } }
        let board = try await PcbDocument(data: bytes, document: id, sourceURL: url)
        @Sendable func cost(_ document: PcbDocument) -> Int { document.constraintStreams.values.reduce(0) { $0 + $1.count } }
        // Dirty compares the unsaved streams (constraints, component moves) and whether an outline plan is pending.
        // A recovered file is another source: its document differs from the opened one with no stream edited.
        // save-base: versions of two baselines (before and after a save's rebase) differ: their unsaved edits are relative to other files.
        @Sendable func sameFile(_ a: PcbDocument, _ b: PcbDocument) -> Bool {
            a.board.document == b.board.document && a.originalBoard.isVersion(of: b.originalBoard) && a.sameEdits(as: b)
        }
        let session = DocumentSession(board, historyLimit: 100,
            historyCost: { cost($0) + cost($1) },
            validate: { (old, next) throws(CommandError) in
                guard old.board.document == next.board.document else { throw .refused(reason: "A board edit must keep its source file") }
            },
            changes: { PcbEdit.changes(from: $0, to: $1) },
            // The `repoured` rounds count for a publication: a landing that only clears badges (I2) changes nothing else. They
            // save nothing, so dirty leaves them out (DF-1541: a badge-only landing after a save leaves the board clean).
            equal: { sameFile($0, $1) && $0.repoured.count == $1.repoured.count
                && zip($0.repoured, $1.repoured).allSatisfy { $0.pours == $1.pours && PcbDocument.samePrimitives($0.board, $1.board) } },
            sameFile: sameFile)
        await session.derive(DerivedKey<SpatialIndex>(), pcbSpatialIndexBuilder())
        return PcbEditingSession(archive: PcbConstraintArchive(document: id), session: session, url: url, backingURL: backingURL, diskBytes: bytes)
    }

    /// The current board (rules, layer stack, impedance profiles); the app's editor reads no format types.
    public func board() async -> Board { await current.document.board }

    /// Why the writer refuses each identified stack row, by `ID` GUID (absent: editable). The probe is an unchanged name, which
    /// every layer edit resolves first (board, row families, stack XML); it runs the writer only (Board6 decoded once,
    /// `PcbDocument.refusals`), nothing is applied.
    public func layerRefusals() async -> [String: String] {
        let document = await current.document
        return await Task.detached(priority: .userInitiated) {
            let refs = document.board.layerStack.layers.compactMap { layer in PcbConstraintEdit.LayerRef(layer).map { ($0, layer.name) } }
            var refusals: [String: String] = [:]
            for (ref, error) in zip(refs, document.refusals(refs.map { .layerName($0.0, $0.1) })) {
                if let error { refusals[ref.0.guid] = String(describing: error) }
            }
            return refusals
        }.value
    }

    /// Swiftium's estimate for every saved profile solution of the current version, next to Altium's last solve as saved
    /// (Swiftium saves do not recompute it); `inputsChanged` flags inputs changed in this session.
    public func impedanceEstimates() async throws -> [PcbImpedanceEstimate] {
        let document = await current.document
        return try await cancellableDetached {
            PcbImpedanceEstimate.estimates(document.board.layerStack, opened: document.openedLayerStack, rules: document.board.rules.rules)
        }
    }
}

extension EditingState where Document == PcbDocument {
    public var board: Board { document.board }
    /// `PcbDocument.samePrimitives` of this version's board and `other` (the editor's test for a save's rebase, DF-1620), the pour
    /// state left out as in the save's reopen check.
    public func samePrimitives(as other: Board) -> Bool { PcbDocument.samePrimitives(board, other, pourState: false) }
}

extension EditingSession where Archive == PcbConstraintArchive {
    /// A rule scope's matches on the current version, as `DocumentSession.queryMatches`.
    public func queryMatches(_ text: String) async -> PcbQueryMatch { await session.queryMatches(text) }
    /// Clearance and Width check of the current version, as `DocumentSession.checkRules`.
    public func checkRules(_ rules: [PcbRules.Rule]? = nil, cap: Int = PcbRuleCheck.violationCap, text: PCBTextContext = .init()) async -> PcbRuleCheck.Report { await session.checkRules(rules, cap: cap, text: text) }
    /// An unsaved rule's check on one version, as `DocumentSession.checkDraft`.
    public func checkDraft(_ draft: PcbRules.Rule, text: PCBTextContext = .init()) async -> (result: PcbRuleCheck.Result, version: VersionToken) { await session.checkDraft(draft, text: text) }
}

extension PcbRuleCheck {
    /// The rules an edited rule competes with as if it were saved: the enabled rules of its kind other than its own record
    /// (`index`), their priorities moved as `PcbConstraintEdit.rulePriority` moves them (dense 1…n), then the draft, enabled
    /// or not.
    public static func competing(_ draft: PcbRules.Rule, among rules: [PcbRules.Rule]) -> [PcbRules.Rule] {
        var others = rules.filter { $0.kind.caseInsensitiveCompare(draft.kind) == .orderedSame && $0.index != draft.index }
        if let from = rules.first(where: { $0.index == draft.index })?.priority, let to = draft.priority, from != to {
            for i in others.indices {
                guard let p = others[i].priority else { continue }
                if to < from, (to..<from).contains(p) { others[i].priority = p + 1 }
                else if to > from, (from + 1...to).contains(p) { others[i].priority = p - 1 }
            }
        }
        return others.filter(\.enabled) + [draft]
    }
}

extension DocumentSession where Document == PcbDocument {
    /// A rule scope's matches on the current version, evaluated off the actor; the evaluator's index is derived once per
    /// version. Callers drop a stale answer themselves: the evaluation is short and not cancelled.
    public func queryMatches(_ text: String) async -> PcbQueryMatch {
        let evaluator = (try? await derived(DerivedKey<PcbQueryEvaluator>()) { PcbQueryEvaluator($0.board) })?.value
        let board = current.document.board
        return await Task.detached(priority: .userInitiated) { (evaluator ?? PcbQueryEvaluator(board)).match(text) }.value
    }

    /// Clearance and Width design rule check of the current version (`PcbRuleCheck.run`), off the actor and cancelled with
    /// the caller. `rules` nil checks every enabled rule of the board (other kinds report not checked); given rules, an unsaved
    /// draft included, compete by priority among themselves only, enabled or not. `text` is how the scene resolves special strings
    /// (the viewer's, so copper text is checked as drawn). drc-view U4: with `rules` nil, a kind the board's batch Rules To Check
    /// leaves out is reported not checked (`PcbRulesToCheck.off`); given rules are all checked.
    public func checkRules(_ rules: [PcbRules.Rule]? = nil, cap: Int = PcbRuleCheck.violationCap, text: PCBTextContext = .init()) async -> PcbRuleCheck.Report {
        // The derived evaluator only when it indexed the current version, so scopes and geometry come from one board.
        let cached = try? await derived(DerivedKey<PcbQueryEvaluator>()) { PcbQueryEvaluator($0.board) }
        let evaluator = cached?.version == current.token ? cached?.value : nil, board = current.document.board, outline = current.document.boardOutline()
        let task = Task.detached(priority: .userInitiated) {
            let scene = PCBScene(board, stopsWhenCancelled: true, triangulates: false, text: text)
            let checked = rules ?? board.rules.rules.filter(\.enabled)
            return PcbRuleCheck.run(board, scene: scene, rules: checked, evaluator: evaluator, cap: cap, boardOutline: outline,
                                    unreported: rules == nil ? board.rulesToCheck.off(checked, online: false) : [:])
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// The rule editor's Test: `draft` (unsaved) checked in place of its saved record among that version's competing rules
    /// (`PcbRuleCheck.competing`), rules and geometry from one version, returned with that version so a caller can tell a
    /// result the board has since moved past. Cancelled with the caller.
    public func checkDraft(_ draft: PcbRules.Rule, text: PCBTextContext = .init()) async -> (result: PcbRuleCheck.Result, version: VersionToken) {
        let cached = try? await derived(DerivedKey<PcbQueryEvaluator>()) { PcbQueryEvaluator($0.board) }
        let version = current, board = version.document.board, outline = version.document.boardOutline()
        let evaluator = cached?.version == version.token ? cached?.value : nil
        let task = Task.detached(priority: .userInitiated) {
            let scene = PCBScene(board, stopsWhenCancelled: true, triangulates: false, text: text)
            return PcbRuleCheck.run(board, scene: scene, rules: PcbRuleCheck.competing(draft, among: board.rules.rules), evaluator: evaluator, boardOutline: outline)
        }
        let report = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        return (report.results.last!, version.token)
    }
}

/// One profile solution (a profile on one copper layer): Swiftium's closed-form estimate from the stack as it is now, Altium's
/// last solve as saved in the file, and whether its inputs changed in this session. Swiftium saves do not recompute Altium's
/// result, and a file saved by Swiftium and reopened reads as unchanged, so `altium` may be stale even when `inputsChanged`
/// is false. An estimate the stack cannot be mapped to (or outside its formula's validity) has no `impedance` and says why in
/// `refusal`.
public struct PcbImpedanceEstimate: Sendable, Codable, Hashable {
    public var profile: String
    public var profileID: String?
    public var layer: String
    public var differential: Bool
    /// Target in ohms; tolerance in percent.
    public var target: Double?
    public var tolerance: Double?
    /// Swiftium's estimate against the target and tolerance (`PcbImpedanceDetail.pass`).
    public var pass = PcbImpedanceDetail.Pass.unknown
    /// Altium's saved solve by its saved error (`PcbImpedanceDetail.savedPass`).
    public var altiumPass = PcbImpedanceDetail.Pass.unknown
    /// Names of the rules the profile drives (`PcbImpedanceDetail.rules(drivenBy:in:)`).
    public var drivenRules: [String] = []
    /// Altium's last solve (`CALC_IMPEDANCE` as saved; Swiftium saves do not recompute it), ohms.
    public var altium: Double?
    /// `microstrip`, `embedded microstrip`, `stripline`, `asymmetric stripline`, `differential microstrip`, `differential stripline`.
    public var structure: String?
    /// Z0, or Zdiff for a pair, ohms.
    public var impedance: Double?
    public var effectivePermittivity: Double?
    public var method: String?
    public var refusal: String?
    /// The impedance inputs of this profile or the stack (thickness, Dk, copper, mask, width, gap, target) changed in this
    /// session, since the file was opened.
    public var inputsChanged: Bool

    /// `rules`: the board's rules, for `drivenRules`.
    public static func estimates(_ stack: PcbLayerStack, opened: PcbLayerStack?, rules: [PcbRules.Rule] = []) -> [Self] {
        stack.impedanceProfiles.enumerated().flatMap { index, profile in
            let changed = opened.map { old in
                // By id; a profile without one by its position and name.
                let profiles = old.impedanceProfiles
                let match = profile.id != nil ? profiles.first { $0.id == profile.id }
                    : profiles.indices.contains(index) && profiles[index].id == nil && profiles[index].name == profile.name ? profiles[index] : nil
                return match.map { Inputs($0, old) } != Inputs(profile, stack)
            } ?? false
            let differential = profile.isDifferential == true
            let driven = PcbImpedanceDetail.rules(drivenBy: profile, in: rules).map { $0.name.isEmpty ? $0.kind : $0.name }
            return profile.solutions.map { solution in
                var result = Self(profile: profile.displayName ?? profile.name ?? profile.id ?? "—", profileID: profile.id,
                    layer: solution.layer.map { id in stack.layers.first { $0.layerID == id.rawValue }?.name ?? id.hex } ?? "—",
                    differential: differential, target: profile.targetOhms, tolerance: profile.tolerancePercent,
                    altiumPass: PcbImpedanceDetail.savedPass(solution, profile), drivenRules: driven, altium: solution.impedance, inputsChanged: changed)
                do {
                    let (structure, name, uncoated) = try Self.structure(solution, differential: differential, in: stack)
                    result.structure = name
                    let estimate = try structure.impedance()
                    result.impedance = estimate.impedance; result.effectivePermittivity = estimate.effectivePermittivity
                    result.method = estimate.method + (uncoated ? " (solder mask ignored)" : "")
                    result.pass = PcbImpedanceDetail.pass(estimate.impedance, target: profile.targetOhms, tolerance: profile.tolerancePercent)
                } catch let error as Unmapped { result.refusal = error.reason }
                catch ImpedanceError.outOfRange(let why) { result.refusal = "Outside the closed form's validity: \(why)" }
                catch { result.refusal = String(describing: error) }
                return result
            }
        }
    }

    struct Unmapped: Error { let reason: String }

    /// What the estimate and Altium's solver read: each row's kind, thickness and Dk, the profile's target and each solution's
    /// layers, width, gap and solder mask. Names, materials and loss tangents are left out.
    private struct Inputs: Equatable {
        struct Row: Equatable { var id: UInt32?, kind: PcbLayerStack.Kind, thickness: Int64?, er: Double? }
        struct Line: Equatable {
            var layer, top, bottom: PcbLayer?, width, gap, mask: Int64?, useMask: Bool?
        }
        var rows: [Row], target: Double?, differential: Bool?, lines: [Line]
        init(_ profile: PcbLayerStack.ImpedanceProfile, _ stack: PcbLayerStack) {
            rows = stack.layers.map { Row(id: $0.layerID, kind: $0.kind, thickness: $0.thicknessTicks, er: $0.dielectricConstant) }
            target = profile.targetOhms; differential = profile.isDifferential
            lines = profile.solutions.map { Line(layer: $0.layer, top: $0.topReference, bottom: $0.bottomReference, width: $0.widthTicks,
                                                 gap: $0.gapTicks, mask: $0.maskThicknessOnTracesTicks, useMask: $0.useSolderMask) }
        }
    }

    /// The reference copper rows of the solution on copper row `i`, above and below: the stored references, else the nearest copper.
    static func references(_ solution: PcbLayerStack.TraceSolution, at i: Int, in rows: [PcbLayerStack.Layer]) -> (top: Int?, bottom: Int?) {
        func reference(_ stored: PcbLayer?, _ side: [Int]) -> Int? {
            if let stored, let j = side.first(where: { rows[$0].layerID == stored.rawValue && rows[$0].kind.isCopper }) { return j }
            return side.first { rows[$0].kind.isCopper }
        }
        return (reference(solution.topReference, Array(rows.indices[..<i].reversed())), reference(solution.bottomReference, Array(rows.indices[(i + 1)...])))
    }

    /// The cross-section of `solution` in mm: its copper row's thickness, the dielectric to the reference copper on each side
    /// (stored references, else the nearest copper), thickness-weighted Dk, and on an outer layer its solder mask as cover
    /// (with the mask rows' Dk) when the line says USESOLDERMASK=TRUE; `uncoated`: a mask the line leaves off.
    static func structure(_ solution: PcbLayerStack.TraceSolution, differential: Bool, in stack: PcbLayerStack) throws -> (ImpedanceStructure, String, uncoated: Bool) {
        let rows = stack.layers
        func mm(_ ticks: Int64) -> Double { Double(ticks) * 2.54e-6 }
        guard let layer = solution.layer, let i = rows.firstIndex(where: { $0.layerID == layer.rawValue && $0.kind.isCopper }) else {
            throw Unmapped(reason: "The solution's layer is not a copper row of the stack")
        }
        guard let copper = rows[i].thicknessTicks else { throw Unmapped(reason: "\(rows[i].name) has no copper thickness") }
        guard let widthTicks = solution.widthTicks, widthTicks > 0 else { throw Unmapped(reason: "The solution has no trace width") }
        let t = mm(copper), w = mm(widthTicks)
        let gap = differential ? solution.gapTicks.map(mm) : nil
        if differential, gap == nil { throw Unmapped(reason: "The differential solution has no pair gap") }
        let above = Array(rows.indices[..<i].reversed()), below = Array(rows.indices[(i + 1)...])
        /// Height and thickness-weighted Dk of the dielectric rows strictly between `a` and `b`.
        func dielectric(_ a: Int, _ b: Int) throws -> (h: Double, er: Double) {
            var h = 0.0, weighted = 0.0
            for row in rows[(min(a, b) + 1)..<max(a, b)] {
                if row.kind.isCopper { throw Unmapped(reason: "The reference skips the copper layer \(row.name)") }
                guard let ticks = row.thicknessTicks, let er = row.dielectricConstant else { throw Unmapped(reason: "\(row.name) has no height or dielectric constant") }
                h += mm(ticks); weighted += mm(ticks) * er
            }
            guard h > 0 else { throw Unmapped(reason: "No dielectric between \(rows[a].name) and \(rows[b].name)") }
            return (h, weighted / h)
        }
        switch references(solution, at: i, in: rows) {
        case (nil, nil): throw Unmapped(reason: "\(rows[i].name) has no reference copper")
        case let (top?, bottom?):
            let (h1, e1) = try dielectric(top, i), (h2, e2) = try dielectric(i, bottom), er = (h1 * e1 + h2 * e2) / (h1 + h2)
            if let gap { return (.differentialStripline(width: w, gap: gap, h1: h1, h2: h2, thickness: t, er: er), "differential stripline", false) }
            if abs(h1 - h2) < 1e-6 { return (.stripline(width: w, planeSpacing: h1 + h2 + t, thickness: t, er: er), "stripline", false) }
            return (.asymmetricStripline(width: w, h1: h1, h2: h2, thickness: t, er: er), "asymmetric stripline", false)
        case let (top?, nil), let (nil, top?):
            let (h, er) = try dielectric(top, i)
            // The outward side: solder mask rows only (overlay and paste have no height); other dielectric is not mapped.
            let outward = top < i ? below : above
            var cover = 0.0, weighted = 0.0
            for row in outward.map({ rows[$0] }) {
                switch row.kind {
                case .solderMask: let c = row.thicknessTicks.map(mm) ?? 0; cover += c; weighted += c * (row.dielectricConstant ?? er)
                case .overlay, .paste, .other: continue
                default: throw Unmapped(reason: "\(row.name) lies outside the outer layer \(rows[i].name)")
                }
            }
            let coverEr = cover > 0 ? weighted / cover : er
            // Coated only with USESOLDERMASK=TRUE, as Altium solves it: the reader takes the flag from the V9 key, else from the XML
            // line's UseSolderMask; a line Swiftium adds writes XML False and Altium solves it uncoated.
            let ignored = cover > 0 && solution.useSolderMask != true
            if ignored { cover = 0 } else if cover > 0, let stored = solution.maskThicknessOnTracesTicks { cover = mm(stored) }
            if let gap { return (.differentialMicrostrip(width: w, gap: gap, height: h, thickness: t, er: er, cover: cover, coverEr: coverEr), "differential microstrip", ignored) }
            if cover > 0 { return (.embeddedMicrostrip(width: w, height: h, thickness: t, cover: cover, er: er, coverEr: coverEr), "embedded microstrip", false) }
            return (.microstrip(width: w, height: h, thickness: t, er: er), "microstrip", ignored)
        }
    }
}
