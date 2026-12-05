import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel

/// eco-place E3 P2 (eco-sync-plan "Placement from a PcbLib (D4)", "EC2 grouping"): a footprint of a PcbLib placed on a board as a
/// new component (`added`), and the slots new parts take right of the board outline (`slots`). The writer saves it behind
/// `PcbDocument.savesEcoPlacements`.
public enum PcbFootprintPlacement {
    static let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), topOverlay = PcbLayer(0x0103_0006), bottomOverlay = PcbLayer(0x0103_0007)
    static let mil: Int64 = 10_000

    /// `footprint` (a `PcbLibrary.footprint(named:)` board: origin (0, 0), top side) as component `designator` with origin `at`, turned
    /// `rotation` degrees, on the bottom side when `bottom`: the component row (`pattern` = `name`, a new `UNIQUEID`, primitives locked)
    /// and its rows: each live track, arc, pad (with its library stack), via, fill, text and region placed by the one component
    /// transform (`ComponentPlacement.placed`), and `bodies` (`PcbLibrary.placementBodies`, P4) placed by the same; then a designator and a comment text cloned from the board's first
    /// on that side's overlay (the other side's, mirrored, when the side has none), above and below the footprint. Refuses a row on a
    /// copper, plane or mechanical layer the board lacks, and a board with no designator or comment text. `rows`: `rows(footprint)`,
    /// computed once by a caller placing one footprint many times. `avoiding`: UNIQUEIDs taken besides the board's (the components
    /// placed before in the same delta); the new one is added to it.
    public static func added(_ footprint: Board, name: String, designator: String, comment: String, sourceUniqueID: String = "",
                             at origin: SchematicPoint, rotation: Double = 0, bottom: Bool = false, rows footprintRows: [BoardDelta.Added]? = nil,
                             bodies: [PlacedBody] = [], avoiding taken: inout Set<String>, in document: PcbDocument) throws(CommandError) -> BoardDelta.AddedComponent {
        let board = document.board
        var rows = try placed(footprint, rows: footprintRows, at: origin, rotation: rotation, bottom: bottom, addsLayers: true, in: document)
        let box = Self.box(rows.map(\.row)) ?? (origin.x, origin.y, origin.x, origin.y)
        let side = bottom ? Self.bottomOverlay : Self.topOverlay, gap = 10 * Self.mil
        for (kind, text, y) in [(true, designator, box.maxY + gap), (false, comment, box.minY - gap)] {
            var row = try Self.labelTemplate(designator: kind, side: side, in: board)
            row.text.header.component = nil; row.text.header.net = nil; row.text.header.polygon = nil
            row.text.text = text; row.text.x = box.minX; row.text.y = kind ? y : y - row.text.height
            rows.append(BoardDelta.Added(.text(row.text), like: row.like))
        }
        let column = board.components.columns.uniqueID
        var ids = taken.union((0..<board.components.slotCount).map { column[$0] })
        ids.insert("")
        var degrees = rotation.truncatingRemainder(dividingBy: 360)
        if degrees < 0 { degrees += 360 }
        let component = Component(layer: bottom ? Self.bottom : Self.top, x: origin.x, y: origin.y, rotation: degrees == 360 ? 0 : degrees, designator: designator,
                                  pattern: name, uniqueID: SchematicNode.newUniqueID(avoiding: ids), sourceUniqueID: sourceUniqueID, nameVisible: true,
                                  commentVisible: false, sourceDescription: "", sourceDesignator: designator, primitivesLocked: true)
        taken.insert(component.uniqueID)
        return BoardDelta.AddedComponent(component, rows: rows, bodies: try placed(bodies, at: origin, rotation: rotation, bottom: bottom, addsLayers: true, in: document))
    }

    /// `added` with no other component placed in the delta.
    public static func added(_ footprint: Board, name: String, designator: String, comment: String, sourceUniqueID: String = "",
                             at origin: SchematicPoint, rotation: Double = 0, bottom: Bool = false, rows footprintRows: [BoardDelta.Added]? = nil,
                             bodies: [PlacedBody] = [], in document: PcbDocument) throws(CommandError) -> BoardDelta.AddedComponent {
        var taken = Set<String>()
        return try added(footprint, name: name, designator: designator, comment: comment, sourceUniqueID: sourceUniqueID, at: origin, rotation: rotation,
                         bottom: bottom, rows: footprintRows, bodies: bodies, avoiding: &taken, in: document)
    }

    /// eco-place E3 P4: a footprint's bodies (`PcbLibrary.placementBodies`, read once per footprint) placed as its rows are (the
    /// shared body rewrite of a move and flip, `ComponentPlacement.placed(_:bottom:)`). Refuses a body on a mechanical layer the
    /// board lacks (`lacks`).
    static func placed(_ bodies: [PlacedBody], at origin: SchematicPoint, rotation: Double, bottom: Bool, addsLayers: Bool = false, in document: PcbDocument) throws(CommandError) -> [PlacedBody] {
        guard !bodies.isEmpty else { return [] }
        let t = try document.footprintPlacement(x: origin.x, y: origin.y, degrees: rotation, bottom: bottom)
        let lacks = Self.lacks(document, adding: addsLayers)
        var out: [PlacedBody] = []
        for body in bodies {
            let placed = try t.placed(body, bottom: bottom)
            let layer = placed.row.header.layer
            if lacks(layer) { throw .refused(reason: layerRefusal(layer, body: true)) }
            out.append(placed)
        }
        return out
    }

    /// eco-place E3 P3 (eco-sync-plan "Footprint change in place"): component `component` changed to footprint `footprint` (item `name`):
    /// the row keeps x, y, rotation, layer, designator and IDs, `pattern` = `name` (`changedComponents`); every row it owns is removed
    /// except its designator and comment texts (its 3D bodies too, P4); the footprint's rows and `bodies` (`PcbLibrary.placementBodies`,
    /// in `addedBodies`) are placed at its origin (bottom: flipped) and owned by it. A new pad takes `nets[designator]` (absent: no net); `nets` nil (the CLI, no project) takes the net of the first old pad
    /// of that designator. Refuses a locked component and a row on a layer the board lacks. An `ecoFields` delta (the refusal lets
    /// it replace the component's rows).
    public static func changed(_ component: ComponentID, to footprint: Board, name: String, nets: [String: NetID?]? = nil, rows footprintRows: [BoardDelta.Added]? = nil,
                               bodies: [PlacedBody] = [], in document: PcbDocument) throws(CommandError) -> BoardDelta {
        let board = document.board
        guard var row = board.components[component] else { throw .invalidArgument("no \(component) in this version") }
        if document.isLocked(component) { throw .refused(reason: "Component \(row.designator) is locked") }
        var delta = BoardDelta(), old: [String: NetID] = [:]
        delta.ecoFields = true
        let t = board.texts.columns, p = board.pads.columns
        for kind in PrimitiveKind.allCases {
            let table = board.primitiveTables[Int(kind.rawValue)].table, h = table.header
            for s in 0..<table.slotCount where table.isLive(s) && h.component[s] == component.slot {
                if kind == .texts, t.isDesignator[s] || t.isComment[s] { continue }
                if kind == .pads, old[p.designator[s]] == nil, h.net[s] != .max { old[p.designator[s]] = NetID(board.document, h.net[s]) }
                delta.removed.insert(PrimitiveRef(kind, UInt32(s)))
            }
        }
        for var item in try placed(footprint, rows: footprintRows, at: SchematicPoint(x: row.x, y: row.y), rotation: row.rotation, bottom: row.layer == Self.bottom, in: document) {
            item.row.boardHeader?.component = component
            if case let .pad(pad) = item.row { item.row.boardHeader?.net = nets.map { $0[pad.designator] ?? nil } ?? old[pad.designator] }
            delta.added.append(item)
        }
        for var body in try placed(bodies, at: SchematicPoint(x: row.x, y: row.y), rotation: row.rotation, bottom: row.layer == Self.bottom, in: document) {
            body.row.header.component = component
            delta.addedBodies.append(body)
        }
        row.pattern = name
        delta.changedComponents[component.slot] = row
        return delta
    }

    /// `footprint`'s rows (`rows`, else `rows(footprint)`) placed with origin `origin`, turned `rotation`, flipped when `bottom`, each
    /// track, arc and fill's `like` the board's first row on its layer. Refuses a copper, plane or mechanical layer the board lacks (`lacks`).
    static func placed(_ footprint: Board, rows footprintRows: [BoardDelta.Added]?, at origin: SchematicPoint, rotation: Double, bottom: Bool,
                       addsLayers: Bool = false, in document: PcbDocument) throws(CommandError) -> [BoardDelta.Added] {
        let board = document.board
        let t = try document.footprintPlacement(x: origin.x, y: origin.y, degrees: rotation, bottom: bottom)
        let lacks = Self.lacks(document, adding: addsLayers)
        var rows: [BoardDelta.Added] = []
        for var item in footprintRows ?? Self.rows(footprint) {
            item.row = try t.placed(item.row, stacks: footprint.padStacks)
            if let layer = item.row.boardHeader?.layer, lacks(layer) {
                throw .refused(reason: layerRefusal(layer, body: false))
            }
            rows.append(item)
        }
        // The writer clones a track, arc or fill from its `like`: one board pass per kind here instead of its sibling scan per row.
        var likes: [PrimitiveKind: [PcbLayer: PrimitiveRef]] = [:]
        func sibling<S: PrimitiveStorage>(_ table: Table<S>, _ kind: PrimitiveKind) {
            let wanted = Set(rows.filter { $0.row.kind == kind }.compactMap { $0.row.boardHeader?.layer })
            guard !wanted.isEmpty else { return }
            let header = table.header
            var found: [PcbLayer: PrimitiveRef] = [:]
            for s in 0..<table.slotCount where header.polygon[s] == .max && table.isLive(s) {
                let layer = header.layer[s]
                guard wanted.contains(layer), found[layer] == nil else { continue }
                found[layer] = PrimitiveRef(kind, UInt32(s))
                if found.count == wanted.count { break }
            }
            likes[kind] = found
        }
        sibling(board.tracks, .tracks); sibling(board.arcs, .arcs); sibling(board.fills, .fills)
        for i in rows.indices { if let layer = rows[i].row.boardHeader?.layer { rows[i].like = likes[rows[i].row.kind]?[layer] } }
        return rows
    }

    /// Whether a placed row's copper, plane or mechanical layer is one the board lacks. t21-ecofirst B1917: a new component (`adding`)
    /// adds Mechanical 17 and above past the board's own V7 rows (`BoardDelta.applied`).
    static func lacks(_ document: PcbDocument, adding: Bool) -> (PcbLayer) -> Bool {
        let layers = Set(document.board.layers.ids.compactMap { document.board.layers[$0]?.layer })
        let first = 17 + UInt32(layers.filter { $0.rawValue >> 16 == 0x0102 && $0.rawValue & 0xFFFF >= 17 }.count)
        let adds = adding
        return { layer in
            guard (0x0100...0x0102).contains(layer.rawValue >> 16), !layers.contains(layer) else { return false }
            return !(adds && layer.rawValue >> 16 == 0x0102 && layer.rawValue & 0xFFFF >= first)
        }
    }

    /// B1923: a footprint row (or body) on a layer the board lacks, named as Altium names it ("Mechanical 20"), not by its raw id.
    static func layerRefusal(_ layer: PcbLayer, body: Bool) -> String {
        "The footprint\(body ? "'s 3D body" : "") uses \(Board.standardLayerName(layer)), which this board does not have"
    }

    /// t21-ecofirst P1 (B1910): a first component's designator or comment text on `side` (no text to copy): Altium's PCB editor
    /// default for both (Preferences > PCB Editor > Defaults: 60 mil high, 10 mil stroke, stroke font Default), mirrored on the
    /// bottom overlay. OWNER DECISION (default taken): Altium's preference default, since corpus boards carry each designer's own sizes.
    static func defaultLabel(designator: Bool, side: PcbLayer) -> PcbText {
        PcbText(header: PrimitiveHeader(layer: side), x: 0, y: 0, height: 60 * mil, strokeWidth: 10 * mil, rotation: 0, mirrored: side == bottomOverlay, kind: 0,
                font: "Arial", text: "", isDesignator: designator, isComment: !designator, strokeFont: 1)
    }

    /// The board's first designator (or comment) text on `side`, else on the other overlay moved to `side` and mirrored, with its ref;
    /// none: `defaultLabel`.
    static func labelTemplate(designator: Bool, side: PcbLayer, in board: Board) throws(CommandError) -> (text: PcbText, like: PrimitiveRef?) {
        var other: Int?
        let texts = board.texts, flag = designator ? texts.columns.isDesignator : texts.columns.isComment
        for s in 0..<texts.slotCount where texts.isLive(s) && flag[s] {
            let layer = texts.header.layer[s]
            if layer == side { return (texts.columns.row(at: s, document: board.document), PrimitiveRef(.texts, UInt32(s))) }
            if other == nil, layer == Self.topOverlay || layer == Self.bottomOverlay { other = s }
        }
        guard var found = other.map({ (text: texts.columns.row(at: $0, document: board.document), like: Optional(PrimitiveRef(.texts, UInt32($0)))) }) else {
            return (Self.defaultLabel(designator: designator, side: side), nil)
        }
        found.text.header.layer = side; found.text.mirrored.toggle()
        return found
    }

    /// `footprint`'s live track, arc, pad, via, fill, text and region rows (bodies left out), headers naming nothing, a pad's library
    /// stack carried (`Added.stack`) and its own record (`Added.padRecord`, t21-ecofirst: `Board.padRecords` of the footprint).
    public static func rows(_ footprint: Board) -> [BoardDelta.Added] {
        var out: [BoardDelta.Added] = []
        for kind in [PrimitiveKind.tracks, .arcs, .pads, .vias, .fills, .texts, .regions] {
            for s in 0..<footprint.primitiveTables[Int(kind.rawValue)].table.slotCount {
                guard var row = BoardDelta.row(PrimitiveRef(kind, UInt32(s)), in: footprint) else { continue }
                row.boardHeader?.net = nil; row.boardHeader?.polygon = nil; row.boardHeader?.component = nil
                var stack: PadStack?
                if case let .pad(p) = row, let i = p.stack.map(Int.init), footprint.padStacks.indices.contains(i) { stack = footprint.padStacks[i] }
                if case var .text(text) = row { text.isDesignator = false; text.isComment = false; row = .text(text) }
                out.append(BoardDelta.Added(row, stack: stack, padRecord: kind == .pads ? footprint.padRecords[UInt32(s)] : nil,
                                          textRecord: kind == .texts ? footprint.textRecords[UInt32(s)] : nil))
            }
        }
        return out
    }

    /// The bounds of `rows`' copper and outlines (EC2 box): pads (their largest top size, any rotation), tracks and arcs with their
    /// width, fills, region outlines; texts left out (no metrics). Nil when none.
    static func box(_ rows: [LibraryPrimitive]) -> (minX: Int64, minY: Int64, maxX: Int64, maxY: Int64)? {
        var b: (minX: Int64, minY: Int64, maxX: Int64, maxY: Int64)?
        func add(_ x: Int64, _ y: Int64, _ r: Int64 = 0) {
            b = (min(b?.minX ?? .max, x - r), min(b?.minY ?? .max, y - r), max(b?.maxX ?? .min, x + r), max(b?.maxY ?? .min, y + r))
        }
        for row in rows {
            switch row {
            case let .pad(p): add(p.x, p.y, max(p.top.sizeX, p.top.sizeY) / 2)
            case let .track(t): add(t.startX, t.startY, t.width / 2); add(t.endX, t.endY, t.width / 2)
            case let .arc(a): add(a.centerX, a.centerY, a.radius + a.width / 2)
            case let .via(v): add(v.x, v.y, v.diameter / 2)
            case let .fill(f): add(f.x1, f.y1); add(f.x2, f.y2)
            case let .region(_, _, outline, _): for p in outline { add(p.x, p.y) }
            case .text, .node: break
            }
        }
        return b
    }

    /// EC2 origins for new parts, in `parts` order: sorted by designator (`CompiledProject.natural`), shelf rows from the board
    /// outline's top (the bounds of the Board6 outline, `PcbDocument.boardOutline`, an arc vertex counting its whole circle; no
    /// outline: the bounds of the board's tracks, arcs, pads, vias and fills),
    /// left edge at the outline's right + 200 mil; a row takes parts left to right with 50 mil gaps until it passes the outline
    /// width (at least 1000 mil); the next row starts 50 mil under the row's tallest box. A part's origin puts its box (top side,
    /// 0 degrees) at its slot, rounded to 1 mil.
    public static func slots(_ parts: [(designator: String, footprint: Board)], in document: PcbDocument) -> [SchematicPoint] {
        let board = document.board
        let outline: (minX: Int64, minY: Int64, maxX: Int64, maxY: Int64)
        // The Board6 outline's vertices (an arc vertex with its circle's box): its bounds are ring 0's without building the 3D shape.
        let vertices = document.boardOutline()
        if vertices.count >= 3 {
            let points = vertices.flatMap { v in v.isArc ? [(v.centerX - v.radius, v.centerY - v.radius), (v.centerX + v.radius, v.centerY + v.radius), (v.x, v.y)] : [(v.x, v.y)] }
            outline = (points.map(\.0).min()!, points.map(\.1).min()!, points.map(\.0).max()!, points.map(\.1).max()!)
        } else {
            // ponytail: one row read per live primitive of the listed kinds, only for a board without an outline.
            var rows: [LibraryPrimitive] = []
            for kind in [PrimitiveKind.tracks, .arcs, .pads, .vias, .fills] {
                for s in 0..<board.primitiveTables[Int(kind.rawValue)].table.slotCount { if let row = BoardDelta.row(PrimitiveRef(kind, UInt32(s)), in: board) { rows.append(row) } }
            }
            outline = Self.box(rows) ?? (0, 0, 0, 0)
        }
        let width = max(outline.maxX - outline.minX, 1000 * Self.mil), left = outline.maxX + 200 * Self.mil, gap = 50 * Self.mil
        func round(_ v: Int64) -> Int64 { Int64((Double(v) / Double(Self.mil)).rounded()) * Self.mil }
        var out = [SchematicPoint](repeating: SchematicPoint(x: 0, y: 0), count: parts.count)
        var x = left, top = outline.maxY, tallest: Int64 = 0
        // ponytail: one box per footprint, keyed by its document (a `footprint(named:)` call's own unless the caller shares one).
        var boxes: [DocumentID: (minX: Int64, minY: Int64, maxX: Int64, maxY: Int64)] = [:]
        for i in parts.indices.sorted(by: { CompiledProject.natural(parts[$0].designator, parts[$1].designator) }) {
            let f = parts[i].footprint
            let b = boxes[f.document] ?? (Self.box(Self.rows(f).map(\.row)) ?? (0, 0, 0, 0))
            boxes[f.document] = b
            let w = b.maxX - b.minX, h = b.maxY - b.minY
            if x > left, x + w - left > width { x = left; top -= tallest + gap; tallest = 0 }
            // The box's top-left corner at (x, top): origin = corner less the box offset.
            out[i] = SchematicPoint(x: round(x - b.minX), y: round(top - b.maxY))
            x += w + gap; tallest = max(tallest, h)
        }
        return out
    }
}
