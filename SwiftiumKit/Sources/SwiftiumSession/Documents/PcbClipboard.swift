import Foundation
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel

/// pcb-paste C1: the polygons of a canvas Copy or Cut as values and their Paste as `BoardDelta.addedPolygons`; C2: the components
/// (`BoardDelta.addedComponents`, the ECO placement path with the source's record cloned). A copy names no live
/// ID and no source range (a Cut removes the source, a save reopens it): it holds the record bytes the writer clones. Here because
/// Editor targets never import AltiumFormats.
public enum PcbClipboard {
    public struct Polygon: Sendable, Equatable {
        /// The row without its net (`net`, by name); its `outline` index is ignored.
        public var row: SwiftiumModel.Polygon
        public var net: String?
        /// Its outline as stored (closing copies kept).
        public var outline: [ShapeVertex]
        /// The clone source: the opened record (or a pasted polygon's) with the row and outline it encodes.
        public var placed: PlacedPolygon
    }

    public static let splitPlaneRefusal = "Split planes cannot be copied on the canvas yet."
    public static let otherBoardRefusal = "Polygons can be pasted only on the board they were copied from."

    /// `polygons` copied from board `source`, as they paste on board `target`: all of them there, none elsewhere (a clone keeps
    /// its source board's bytes: net index, layer, units).
    /// ponytail: no cross-board polygon paste until the same-board one is known to open in Altium.
    public static func pastable(_ polygons: [Polygon], from source: DocumentID, on target: DocumentID?) -> [Polygon] { source == target ? polygons : [] }

    /// Polygons `ids` of `state`'s board, in this order, or the refusal: a split plane, `gone` for one not live, a polygon with no
    /// stored record. A shelved polygon copies as it is.
    public static func polygons(_ ids: [PolygonID], in state: PcbEditingState, gone: String) throws(CommandError) -> [Polygon] {
        try polygons(ids, in: state.document, gone: gone)
    }
    static func polygons(_ ids: [PolygonID], in document: PcbDocument, gone: String) throws(CommandError) -> [Polygon] {
        let board = document.board, opened = document.originalBoard
        var copies: [Polygon] = []
        for id in ids {
            guard id.document == board.document, let (row, outline) = try? BoardDelta.polygon(id, in: board) else { throw .refused(reason: gone) }
            if row.isSplitPlane { throw .refused(reason: splitPlaneRefusal) }
            let placed: PlacedPolygon
            if let pasted = board.placedPolygons[id.slot] { placed = pasted }
            else if let src = opened.polygons.source(of: id), !src.isGenerated, let stored = opened.polygons[id], Int(stored.outline) < opened.shapeOutlines.count {
                let record = document.source.streams[Int(src.stream)].bytes.withUnsafeBytes { Data($0[src.range]) }
                placed = PlacedPolygon(record: record, row: stored, outline: Array(opened.shapeOutlines[stored.outline]))
            } else { throw .refused(reason: "This polygon has no stored record to copy.") }
            var bare = row
            bare.net = nil
            copies.append(Polygon(row: bare, net: row.net.flatMap { board.nets[$0]?.name }, outline: outline, placed: placed))
        }
        return copies
    }

    /// The Paste of `polygons` moved by (`dx`, `dy`) on `board`: every vertex and arc centre translated, the net by name (none when
    /// `board` has no net of that name, `nets`: `name -> ID`), no pour pieces. `naming` (the commit, not the hover preview): each
    /// name takes the next free `_<n>` suffix among the live polygon names ("GND" and "GND_1" give "GND_2" while "GND_2" is free)
    /// and POURINDEX the board's highest plus one, in paste order.
    /// DF-1500: before the offset, each outline mirrored left-right about `pivot` (`mirrored`: `BoardDelta.mirrored(_:about:)`, arc
    /// edges too), then turned `degrees` about it (`BoardDelta.turned(_:degrees:about:)`).
    public static func added(_ polygons: [Polygon], turned degrees: Double = 0, mirrored: Bool = false, about pivot: SchematicPoint = .init(),
                             by dx: Int64, _ dy: Int64, on board: Board, nets: [String: NetID], naming: Bool) -> [BoardDelta.AddedPolygon] {
        var names = Set<String>(), pour = 0
        if naming && !polygons.isEmpty {
            for id in board.polygons.ids {
                guard let p = board.polygons[id] else { continue }
                names.insert(p.name); pour = max(pour, p.pourIndex ?? 0)
            }
        }
        return polygons.map { copy in
            var row = copy.row
            row.net = copy.net.flatMap { nets[$0] }
            if naming {
                row.name = freeName(row.name, taken: names); names.insert(row.name)
                if row.pourIndex != nil { pour += 1; row.pourIndex = pour }
            }
            let outline = mirrored ? BoardDelta.mirrored(copy.outline, about: pivot) : copy.outline
            return BoardDelta.AddedPolygon(row, outline: BoardDelta.translated(BoardDelta.turned(outline, degrees: degrees, about: pivot), by: dx, dy), placed: copy.placed)
        }
    }

    /// Altium mirrors a footprint only with a warning; Swiftium does not mirror components.
    public static let componentMirrorRefusal = "Components cannot be mirrored while pasting; flip them to the other side outside Swiftium."

    // MARK: Components (pcb-paste C2)

    /// A copied component as values: its row, its rows, parameters, 3D bodies and the Components6 record its paste clones.
    public struct Component: Sendable, Equatable {
        /// One owned row without component, polygon and net (`net`, by name), a pad's stack with it.
        public struct Row: Sendable, Equatable {
            public var row: LibraryPrimitive
            public var net: String?
            public var stack: PadStack?
        }
        public var row: SwiftiumModel.Component
        public var rows: [Row]
        /// Copied only while `savesEcoChanges` was on at open (a paste then waits for one gate, as the ECO placement).
        public var parameters: [String: String]
        public var bodies: [PlacedBody]
        /// The opened record (length-prefixed), or a pasted component's.
        public var record: Data
    }

    public static let unionRefusal = "Components in a union cannot be copied on the canvas yet."
    public static let componentOtherBoardRefusal = "Components can be pasted only on the board they were copied from."

    /// Components `ids` of `state`'s board, in this order, or the refusal: `gone` for one not live, a union member, one with no
    /// stored record (an unsaved ECO placement), a 3D body `PcbDocument.bodyRecord` refuses. One scan of the tables for their rows.
    public static func components(_ ids: [ComponentID], in state: PcbEditingState, gone: String) throws(CommandError) -> [Component] {
        try components(ids, in: state.document, gone: gone)
    }
    static func components(_ ids: [ComponentID], in document: PcbDocument, gone: String) throws(CommandError) -> [Component] {
        guard !ids.isEmpty else { return [] }
        let board = document.board, slots = Set(ids.map(\.slot))
        var rows: [UInt32: [Component.Row]] = [:], bodies: [UInt32: [PlacedBody]] = [:]
        for kind in PrimitiveKind.allCases {
            let table = board.primitiveTables[Int(kind.rawValue)].table, owner = table.header.component
            for s in 0..<table.slotCount where slots.contains(owner[s]) && table.isLive(s) {
                if kind == .bodies { bodies[owner[s], default: []].append(try document.bodyRecord(ComponentBodyID(board.document, UInt32(s))!)); continue }
                guard var row = BoardDelta.row(PrimitiveRef(kind, UInt32(s)), in: board) else { continue }   // a region's twin
                let net = row.boardHeader?.net
                row.boardHeader?.net = nil; row.boardHeader?.component = nil; row.boardHeader?.polygon = nil
                let stack: PadStack? = if case let .pad(p) = row, let i = p.stack.map(Int.init), board.padStacks.indices.contains(i) { board.padStacks[i] } else { nil }
                rows[owner[s], default: []].append(Component.Row(row: row, net: net.flatMap { board.nets[$0]?.name }, stack: stack))
            }
        }
        return try ids.map { id throws(CommandError) in
            guard id.document == board.document, let row = board.components[id] else { throw .refused(reason: gone) }
            let record: Data
            if let pasted = board.placedComponentRecords[id.slot] { record = pasted }
            else if let src = document.originalBoard.components.source(of: id), !src.isGenerated {
                if document.inUnion(id) { throw .refused(reason: unionRefusal) }
                record = document.source.streams[Int(src.stream)].bytes.withUnsafeBytes { Data($0[src.range]) }
            } else { throw .refused(reason: "Save the board before copying a footprint placed since it was opened.") }
            return Component(row: row, rows: rows[id.slot] ?? [], parameters: document.savesEcoChangesAtOpen ? board.componentParameters[id.slot] ?? [:] : [:],
                             bodies: bodies[id.slot] ?? [], record: record)
        }
    }

    /// The Paste of `components` moved by (`dx`, `dy`) on `board`: each row, text and the component origin translated exactly, nets by
    /// name (none when `board` has no net of that name), SOURCEUNIQUEID cleared. `naming` (the commit, not the hover preview): each
    /// takes the next free designator (`nextDesignator`) on its row and designator text, a new UNIQUEID, and its bodies placed
    /// (MODEL.2D.X/Y moved); the hover carries no body and builds no table.
    /// DF-1500: before the offset, each component turned `degrees` about `pivot` as a move turns it (its origin by
    /// `BoardDelta.turned(_:_:degrees:about:)`, its rotation plus the turn, its rows and bodies by `ComponentPlacement`); with
    /// `renumber` off (Paste Special's Duplicate designators) each keeps its copied designator.
    public static func added(_ components: [Component], turned degrees: Double = 0, about pivot: SchematicPoint = .init(), by dx: Int64, _ dy: Int64,
                             on board: Board, nets: [String: NetID], naming: Bool, renumber: Bool = true) throws(CommandError) -> [BoardDelta.AddedComponent] {
        guard !components.isEmpty else { return [] }
        var numbers: [String: Int] = [:], ids = Set<String>([""])
        if naming {
            for id in board.components.ids { if let c = board.components[id] { let (prefix, n) = split(c.designator); numbers[prefix] = max(numbers[prefix] ?? 0, n) } }
            let column = board.components.columns.uniqueID
            ids.formUnion((0..<board.components.slotCount).map { column[$0] })
        }
        let d = BoardDelta.normalised(degrees: degrees)
        let move = try naming ? ComponentPlacement.translation(dx: dx, dy: dy) : nil, turn = try d == 0 ? nil : ComponentPlacement(turning: d, about: pivot)
        return try components.map { copy throws(CommandError) in
            var row = copy.row
            if turn != nil { (row.x, row.y) = BoardDelta.turned(row.x, row.y, degrees: d, about: pivot); row.rotation = BoardDelta.normalised(degrees: row.rotation + d) }
            row.x += dx; row.y += dy; row.sourceUniqueID = ""
            if naming {
                if renumber {
                    let prefix = split(row.designator).prefix, n = (numbers[prefix] ?? 0) + 1
                    numbers[prefix] = n
                    row.designator = "\(prefix)\(n)"; row.sourceDesignator = row.designator
                }
                row.uniqueID = SchematicNode.newUniqueID(avoiding: ids); ids.insert(row.uniqueID)
            }
            let rows = try copy.rows.map { r throws(CommandError) in
                var placed = BoardDelta.moved(try turn?.placed(r.row, stacks: []) ?? r.row, by: dx, dy)   // no flip: the stacks are not read
                placed.boardHeader?.net = r.net.flatMap { nets[$0] }
                if naming, case var .text(t) = placed, t.isDesignator { t.text = row.designator; placed = .text(t) }
                return BoardDelta.Added(placed, stack: r.stack)
            }
            var bodies: [PlacedBody] = []
            let bottom = row.layer == PcbFootprintPlacement.bottom
            if let move { for body in copy.bodies { bodies.append(try move.placed(try turn?.placed(body, bottom: bottom) ?? body, bottom: bottom)) } }
            return BoardDelta.AddedComponent(row, rows: rows, parameters: copy.parameters, bodies: bodies, record: copy.record)
        }
    }

    /// A designator's prefix (trailing ASCII digits stripped) and number (0 without digits): "U12" is ("U", 12), "TP" ("TP", 0).
    static func split(_ designator: String) -> (prefix: String, n: Int) {
        let digits = designator.reversed().prefix { $0.isASCIIDigit }
        return (String(designator.dropLast(digits.count)), Int(String(digits.reversed())) ?? 0)
    }

    /// `name` without a trailing `_<digits>`, then `_<n>` with the smallest n from 1 not in `taken`.
    static func freeName(_ name: String, taken: Set<String>) -> String {
        var base = Substring(name)
        if let underscore = name.lastIndex(of: "_"), name.index(after: underscore) < name.endIndex, name[name.index(after: underscore)...].allSatisfy(\.isASCIIDigit) {
            base = name[..<underscore]
        }
        var n = 1
        while taken.contains("\(base)_\(n)") { n += 1 }
        return "\(base)_\(n)"
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
