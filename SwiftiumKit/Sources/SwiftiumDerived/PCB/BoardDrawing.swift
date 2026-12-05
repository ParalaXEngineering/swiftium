import Foundation
import SwiftiumModel

/// Assembly and fabrication drawings as vector pages for the schematic PDF path (`CoreGraphicsPCBRenderer.pdf(pages:)`): board
/// ticks and page ticks are both 10,000,000 per inch, so a drawing prints 1:1. Text is real PDF text (selectable).
public enum BoardDrawing {
    public struct Title: Sendable {
        public var project, board, revision, date: String
        public init(project: String, board: String, revision: String, date: String) {
            self.project = project; self.board = board; self.revision = revision; self.date = date
        }
    }
    /// One drill table row: holes of one size and plating (slots apart), with the symbol the drawing uses.
    public struct Drill: Sendable, Equatable {
        public var symbol: String
        public var diameterMM: Double
        public var plated, slot: Bool
        public var count: Int
        /// Hit centres in board ticks; the drawing prints the symbol at each.
        public var centers: [ScenePoint] = []
    }
    /// Fab notes printed when the output settings give none.
    public static let defaultNotes = [
        "Material: FR-4, Tg 150 C minimum.",
        "Finished board thickness and layer stack as the stack table.",
        "Copper: 1 oz (35 um) finished outer layers unless the stack table says otherwise.",
        "Solder mask: green LPI both sides; legend: white epoxy ink.",
        "Surface finish: ENIG.",
        "Hole sizes are finished sizes; plated holes +/-0.075 mm, non-plated +/-0.05 mm.",
        "Dimensions in millimetres.",
    ]

    static let mm = 10_000_000 / 25.4

    /// One page per side (Top, then Bottom seen from below, mirrored left-right): board outline and cutouts, each component's
    /// body outlines (its pads' extent when it has no body) and its designator centred on them.
    public static func assembly(board: Board, rings: [[ScenePoint]], title: Title, skipping: Set<UInt32> = []) throws -> [SchematicOutputPage] {
        let outline = try boardBounds(rings)
        let bottomLayer = PcbLayer(0x0100FFFF)
        var outlines: [UInt32: [[ScenePoint]]] = [:]
        for id in board.bodies.ids {
            guard let body = board.bodies[id], let owner = body.header.component?.slot else { continue }
            outlines[owner, default: []] += body.contours.map { board.contours[$0].map { ScenePoint(x: $0.x.doubleValue, y: $0.y.doubleValue) } }.filter { $0.count >= 3 }
        }
        var padExtent: [UInt32: SceneBounds] = [:]
        for id in board.pads.ids {
            guard let pad = board.pads[id], let owner = pad.header.component?.slot else { continue }
            let shape = pad.top.sizeX > 0 ? pad.top : pad.bottom, a = pad.rotation * .pi / 180
            let hx = Double(max(shape.sizeX, pad.holeSize)) / 2, hy = Double(max(shape.sizeY, pad.holeSize)) / 2
            for (dx, dy) in [(-hx, -hy), (hx, -hy), (hx, hy), (-hx, hy)] {
                padExtent[owner, default: .empty].include(.init(x: Double(pad.x) + dx * cos(a) - dy * sin(a), y: Double(pad.y) + dx * sin(a) + dy * cos(a)))
            }
        }
        return [false, true].map { bottom in
            var page = Page(outline: outline, mirrored: bottom)
            page.rings(rings, width: 0.2 * mm)
            var placed = 0
            for id in board.components.ids {
                guard let c = board.components[id], (c.layer == bottomLayer) == bottom, !skipping.contains(id.slot) else { continue }
                var shapes = outlines[id.slot] ?? []
                if shapes.isEmpty, let b = padExtent[id.slot], !b.isEmpty {
                    shapes = [[.init(x: b.minX, y: b.minY), .init(x: b.maxX, y: b.minY), .init(x: b.maxX, y: b.maxY), .init(x: b.minX, y: b.maxY)]]
                }
                var extent = SceneBounds.empty
                for ring in shapes { for p in ring { extent.include(p) } }
                if extent.isEmpty { extent.include(.init(x: Double(c.x), y: Double(c.y))) }
                page.rings(shapes, width: 0.1 * mm)
                // ponytail: one size rule (60 % of the short side, 0.5-1.5 mm); crowded parts can overlap, as Altium's do.
                let height = max(0.5 * mm, min(1.5 * mm, 0.6 * min(extent.width, extent.height)))
                page.text(c.designator, at: extent.center, height: height, rotation: extent.height > extent.width * 1.5 ? 90 : 0, justification: 4, board: true)
                placed += 1
            }
            page.titleBlock(title, sheet: bottom ? "Assembly drawing - Bottom (view from below)" : "Assembly drawing - Top", extra: "\(placed) components")
            return page.output(name: bottom ? "Assembly Bottom" : "Assembly Top")
        }
    }

    /// One page: board outline with its overall width and height dimensioned, the drill table, the layer stack table and the
    /// fab notes, then the title block.
    public static func fabrication(rings: [[ScenePoint]], drills: [Drill], stack: [PCB3DParameters.StackLayer], notes: [String], title: Title) throws -> [SchematicOutputPage] {
        let outline = try boardBounds(rings)
        var page = Page(outline: outline, mirrored: false)
        page.rings(rings, width: 0.2 * mm)
        // Each hit gets its drill symbol (the Drill Drawing convention), about the hole's size.
        for drill in drills {
            let height = max(0.4 * mm, min(1.2 * mm, drill.diameterMM * mm))
            for p in drill.centers { page.text(drill.symbol, at: p, height: height, justification: 4, board: true) }
        }
        // Overall dimensions, 6 mm below and left of the board.
        let gap = 6 * mm, w = outline.width, h = outline.height
        let below = outline.minY - gap, left = outline.minX - gap
        page.line(.init(x: outline.minX, y: below), .init(x: outline.maxX, y: below))
        for x in [outline.minX, outline.maxX] { page.line(.init(x: x, y: outline.minY - 1 * mm), .init(x: x, y: below - 1 * mm)) }
        page.text(String(format: "%.2f mm", w / mm), at: .init(x: outline.center.x, y: below + 0.5 * mm), height: 1.8 * mm, justification: 1, board: true)
        page.line(.init(x: left, y: outline.minY), .init(x: left, y: outline.maxY))
        for y in [outline.minY, outline.maxY] { page.line(.init(x: outline.minX - 1 * mm, y: y), .init(x: left - 1 * mm, y: y)) }
        page.text(String(format: "%.2f mm", h / mm), at: .init(x: left - 0.5 * mm, y: outline.center.y), height: 1.8 * mm, rotation: 90, justification: 7, board: true)
        // Drill table, then the stack table, then the notes: one column right of the board.
        var rows = [["Symbol", "Size (mm)", "Plated", "Count"]] + drills.map { [$0.symbol, String(format: "%.3f", $0.diameterMM) + ($0.slot ? " slot" : ""), $0.plated ? "PTH" : "NPTH", String($0.count)] }
        rows.append(["", "Total", "", String(drills.reduce(0) { $0 + $1.count })])
        page.table("Drill table", rows)
        let total = stack.compactMap(\.thicknessTicks).reduce(0, +)
        page.table("Layer stack (top to bottom)", [["Layer", "Type", "Thickness (mm)"]] + stack.map {
            [$0.name, "\($0.kind)", $0.thicknessTicks.map { String(format: "%.3f", Double($0) / mm) } ?? "-"]
        } + [["Total", "", String(format: "%.3f", Double(total) / mm)]])
        let notes = notes.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        page.table("Fabrication notes", (notes.isEmpty ? defaultNotes : notes).enumerated().map { ["\($0.offset + 1). \($0.element)"] })
        page.titleBlock(title, sheet: "Fabrication drawing", extra: String(format: "Board %.2f x %.2f mm", w / mm, h / mm))
        return [page.output(name: "Fabrication")]
    }

    /// The NC drill tools merged by size, plating and slot (rows plated first, then by size), symbols A, B, ... Z, AA, ...
    public static func drillTable(_ tools: [(tool: PCBFabrication.DrillTool, centers: [ScenePoint])]) -> [Drill] {
        var merged: [String: Drill] = [:]
        for (tool, centers) in tools {
            let plated = !tool.file.contains("-NPTH-"), slot = tool.file.hasSuffix("-slots.drl")
            let key = "\(plated) \(slot) \(String(format: "%.4f", tool.diameterMM))"
            merged[key, default: .init(symbol: "", diameterMM: tool.diameterMM, plated: plated, slot: slot, count: 0)].count += tool.hits
            merged[key]!.centers += centers
        }
        let rows = merged.values.sorted { ($0.plated ? 0 : 1, $0.slot ? 1 : 0, $0.diameterMM) < ($1.plated ? 0 : 1, $1.slot ? 1 : 0, $1.diameterMM) }
        return rows.enumerated().map { i, row in
            var row = row
            let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
            row.symbol = (i >= 26 ? String(letters[i / 26 - 1]) : "") + String(letters[i % 26])
            return row
        }
    }

    private static func boardBounds(_ rings: [[ScenePoint]]) throws -> SceneBounds {
        var b = SceneBounds.empty
        for p in rings.first ?? [] { b.include(p) }
        guard !b.isEmpty, b.width > 0, b.height > 0 else { throw CommandError.invalidArgument("Board drawing needs a board outline") }
        return b
    }

    /// Page objects in page ticks: the board is placed with a 20 mm margin above the title block, tables right of it from the
    /// page top (their objects are kept top-relative until `output` knows the page height).
    struct Page {
        let outline: SceneBounds
        let mirrored: Bool
        var objects: [PCBSceneObject] = [], tableObjects: [PCBSceneObject] = []
        /// Next table top, top-relative (0 = page top less the margin, going negative).
        var tableTop = 0.0, tableRight = 0.0
        let margin = 20 * BoardDrawing.mm, titleHeight = 30 * BoardDrawing.mm
        var tableX: Double { margin + outline.width + margin }
        init(outline: SceneBounds, mirrored: Bool) { self.outline = outline; self.mirrored = mirrored }
        /// Board ticks to page ticks (the bottom view mirrors X).
        func place(_ p: ScenePoint) -> ScenePoint {
            .init(x: margin + (mirrored ? outline.maxX - p.x : p.x - outline.minX), y: margin + titleHeight + p.y - outline.minY)
        }
        static func object(_ geometry: SceneGeometry, _ index: Int) -> PCBSceneObject {
            .init(identity: .dimension(index), layer: .schematic, geometry: geometry, color: .init(red: 0, green: 0, blue: 0))
        }
        mutating func rings(_ rings: [[ScenePoint]], width: Double) {
            for ring in rings where ring.count >= 2 { for i in ring.indices { line(ring[i], ring[(i + 1) % ring.count], width: width) } }
        }
        mutating func line(_ a: ScenePoint, _ b: ScenePoint, width: Double = 0.1 * BoardDrawing.mm, board: Bool = true) {
            objects.append(Self.object(.track(start: board ? place(a) : a, end: board ? place(b) : b, width: width), objects.count))
        }
        static func label(_ string: String, at p: ScenePoint, height: Double, rotation: Double = 0, justification: Int = 0) -> SceneGeometry {
            .text(SceneText(anchor: p, height: height, strokeWidth: 0, rotation: rotation, mirrored: false, kind: 1, font: "Arial", text: string, justification: justification))
        }
        mutating func text(_ string: String, at p: ScenePoint, height: Double, rotation: Double = 0, justification: Int = 0, board: Bool = false) {
            guard !string.isEmpty else { return }
            objects.append(Self.object(Self.label(string, at: board ? place(p) : p, height: height, rotation: rotation, justification: justification), objects.count))
        }
        /// A titled grid of `rows` (first row the header) at the next table position, columns sized by character count.
        mutating func table(_ caption: String, _ rows: [[String]]) {
            let mm = BoardDrawing.mm, rowHeight = 4 * mm, char = 1.6 * mm, x0 = tableX
            let columns = rows.map(\.count).max() ?? 0
            let widths = (0..<columns).map { c in Double(rows.map { c < $0.count ? $0[c].count : 0 }.max() ?? 0) * char + 3 * mm }
            let width = widths.reduce(0, +)
            func rule(_ a: ScenePoint, _ b: ScenePoint) { tableObjects.append(Self.object(.track(start: a, end: b, width: 0.1 * mm), 0)) }
            func cell(_ s: String, _ p: ScenePoint, _ h: Double) { if !s.isEmpty { tableObjects.append(Self.object(Self.label(s, at: p, height: h), 0)) } }
            cell(caption, .init(x: x0, y: tableTop - 3 * mm), 3 * mm)
            let top = tableTop - 5 * mm
            var y = top
            for (r, row) in rows.enumerated() {
                rule(.init(x: x0, y: y), .init(x: x0 + width, y: y))
                var x = x0
                for (c, value) in row.enumerated() { cell(value, .init(x: x + 1.5 * mm, y: y - rowHeight + 1.2 * mm), r == 0 ? 2.5 * mm : 2.2 * mm); x += widths[c] }
                y -= rowHeight
            }
            rule(.init(x: x0, y: y), .init(x: x0 + width, y: y))
            var x = x0
            rule(.init(x: x, y: top), .init(x: x, y: y))
            for w in widths { x += w; rule(.init(x: x, y: top), .init(x: x, y: y)) }
            tableTop = y - 8 * mm
            tableRight = max(tableRight, x0 + width)
        }
        var pageWidth: Double { max(max(tableRight, margin + outline.width) + margin, 200 * BoardDrawing.mm) }
        /// Board area plus the title block, or the tables when they are taller; at least 140 mm.
        var pageHeight: Double { max(margin + titleHeight + max(outline.height, -tableTop) + margin, 140 * BoardDrawing.mm) }
        /// The title block across the page bottom: project and sheet left, board, revision, date and `extra` right.
        mutating func titleBlock(_ title: Title, sheet: String, extra: String) {
            let mm = BoardDrawing.mm, x0 = margin, y0 = margin / 2, width = pageWidth - 2 * margin, h = titleHeight - 8 * mm, split = x0 + width * 0.6
            for (a, b) in [((x0, y0), (x0 + width, y0)), ((x0 + width, y0), (x0 + width, y0 + h)), ((x0 + width, y0 + h), (x0, y0 + h)), ((x0, y0 + h), (x0, y0)),
                           ((x0, y0 + h / 2), (x0 + width, y0 + h / 2)), ((split, y0), (split, y0 + h))] {
                line(.init(x: a.0, y: a.1), .init(x: b.0, y: b.1), width: 0.25 * mm, board: false)
            }
            text("Project: \(title.project)", at: .init(x: x0 + 2 * mm, y: y0 + h / 2 + 3 * mm), height: 3.5 * mm)
            text(sheet, at: .init(x: x0 + 2 * mm, y: y0 + 3 * mm), height: 3.5 * mm)
            text("Board: \(title.board)", at: .init(x: split + 2 * mm, y: y0 + h / 2 + 3 * mm), height: 2.5 * mm)
            text("Revision: \(title.revision.isEmpty ? "-" : title.revision)   Date: \(title.date)", at: .init(x: split + 2 * mm, y: y0 + 5.5 * mm), height: 2.5 * mm)
            text(extra, at: .init(x: split + 2 * mm, y: y0 + 1.5 * mm), height: 2.2 * mm)
        }
        func output(name: String) -> SchematicOutputPage {
            let width = pageWidth, height = pageHeight, top = height - margin
            func shift(_ p: ScenePoint) -> ScenePoint { .init(x: p.x, y: p.y + top) }
            var all = objects
            for object in tableObjects {
                var o = object
                switch o.geometry {
                case let .track(a, b, w): o.geometry = .track(start: shift(a), end: shift(b), width: w)
                case var .text(t): t.anchor = shift(t.anchor); o.geometry = .text(t)
                default: break
                }
                o.identity = .dimension(all.count); all.append(o)
            }
            let scene = PCBScene(objects: all, semanticLayers: [.schematic], bounds: .init(minX: 0, minY: 0, maxX: width, maxY: height), document: DocumentID())
            return SchematicOutputPage(name: name, width: Int64(width.rounded(.up)), height: Int64(height.rounded(.up)), scene: scene)
        }
    }
}
