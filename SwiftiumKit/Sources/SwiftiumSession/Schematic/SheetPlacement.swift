import Foundation
import SwiftiumModel
import SwiftiumDerived

/// Plain placement values shared by the sheet editor and headless scripts.
public enum SheetPlacement {
    public struct State: Sendable {
        public let tool: PlacementTool, template: SchematicNode, sheet: Schematic?, grid: Double, parameters: [SchematicNode]
        public let image: SheetImage?
        public let fonts: [SchematicFont]
        public let entryOwners: [SchematicNodeID]
        public let owner: SchematicNodeID?
        public let symbol: SchematicEdit?, designator: SchematicNode?
        public let text: String?, file: String?, parameterValues: [(name: String, value: String)]
        public init(tool: PlacementTool, template: SchematicNode? = nil, sheet: Schematic? = nil, grid: Double = 1_000_000,
                    parameters: [SchematicNode] = [], fonts: [SchematicFont] = [], entryOwners: [SchematicNodeID]? = nil, owner: SchematicNodeID? = nil, symbol: SchematicEdit? = nil, designator: SchematicNode? = nil, text: String? = nil, file: String? = nil, parameterValues: [(name: String, value: String)] = [], image: SheetImage? = nil) {
            self.image = image
            self.tool = tool; self.template = template ?? SheetPlacement.template(tool); self.sheet = sheet; self.grid = grid
            self.fonts = fonts; self.parameters = parameters; self.symbol = symbol; self.designator = designator
            self.owner = owner
            self.text = text; self.file = file; self.parameterValues = parameterValues
            self.entryOwners = entryOwners ?? sheet?.drawingOrder.filter { [.sheetSymbol, .harnessConnector].contains(sheet?.nodes[$0]?.record) } ?? []
        }
    }
    /// A tool's record and options: (record, off-sheet connector).
    public static func record(_ tool: PlacementTool) -> (SchematicRecord, Bool)? {
        switch tool {
        case .wire: (.wire, false)
        case .bus: (.bus, false)
        case .busEntry: (.busEntry, false)
        case .netLabel: (.netLabel, false)
        case .powerPort: (.powerPort, false)
        case .offSheet: (.powerPort, true)
        case .port: (.port, false)
        case .noERC: (.noERC, false)
        case .sheetSymbol: (.sheetSymbol, false)
        case .sheetEntry: (.sheetEntry, false)
        case .parameterSet, .differentialPair: (.parameterSet, false)
        case .blanket: (.blanket, false)
        case .harnessConnector: (.harnessConnector, false)
        case .harnessEntry: (.harnessEntry, false)
        case .signalHarness: (.signalHarness, false)
        case .image: (.image, false)
        case .text: (.label, false)
        case .textFrame: (.textFrame, false)
        case .note: (.note, false)
        case .line: (.polyline, false)
        case .polygon: (.polygon, false)
        case .bezier: (.bezier, false)
        case .arc: (.arc, false)
        case .ellipticalArc: (.ellipticalArc, false)
        case .ellipse: (.ellipse, false)
        case .pie: (.pie, false)
        case .rectangle: (.rectangle, false)
        case .roundRectangle: (.roundRectangle, false)
        default: nil
        }
    }
    public static func template(_ tool: PlacementTool, remembered: SchematicNode? = nil) -> SchematicNode {
        if let remembered { return remembered }
        guard let (record, offSheet) = record(tool) else { return SchematicNode.altiumDefault(.label) }
        var node = SchematicNode.altiumDefault(record, offSheet: offSheet)
        if tool == .busEntry { node.content = .path([.init(), .init(x: 1_000_000, y: 1_000_000)], closed: false) }
        if tool == .differentialPair { node.properties["NAME"] = "DIFFPAIR" }
        return node
    }
    /// Single-click templates stay at the origin, so each placement moves them once.
    public static func rememberedTemplate(_ node: SchematicNode, tool: PlacementTool) throws -> SchematicNode {
        var node = node
        if PlacementSequence(tool).count == 1 || tool == .port {
            let x = Int64.zero.subtractingReportingOverflow(node.location.x), y = Int64.zero.subtractingReportingOverflow(node.location.y)
            guard !x.overflow, !y.overflow else { throw CommandError.invalidArgument("Drawing extent overflow") }
            try node.transform(.move(dx: x.partialValue, dy: y.partialValue))
        }
        return node
    }
    public static func rememberedParameters(_ parameters: [SchematicNode], relativeTo origin: SchematicPoint) throws -> [SchematicNode] {
        try parameters.map { parameter in
            var parameter = parameter
            let x = parameter.location.x.subtractingReportingOverflow(origin.x), y = parameter.location.y.subtractingReportingOverflow(origin.y)
            guard !x.overflow, !y.overflow else { throw CommandError.invalidArgument("Drawing extent overflow") }
            parameter.location = .init(x: x.partialValue, y: y.partialValue)
            return parameter
        }
    }
    public static func partTurns(_ turns: Int, mirrored: Bool, quarterTurns: Int = 0, flip: Bool = false) -> (turns: Int, mirrored: Bool) {
        let turns = (turns % 4 + 4) % 4, quarterTurns = (quarterTurns % 4 + 4) % 4
        return (((flip ? -turns : turns) + quarterTurns + 4) % 4, flip ? !mirrored : mirrored)
    }
    public static func transformedTemplate(_ node: SchematicNode, quarterTurns: Int = 0, flip: Bool = false) throws -> SchematicNode {
        var node = node
        if flip { try node.transform(.mirror(axis: 0)) }
        if quarterTurns != 0 { try node.transform(.rotate(quarterTurns: quarterTurns, pivot: .init())) }
        return node
    }
    public static func nextTemplate(_ node: SchematicNode, tool: PlacementTool) -> SchematicNode {
        var node = node
        if [.netLabel, .part].contains(tool), case let .text(text) = node.content { node.content = .text(PlacementSequence.incremented(text)) }
        return node
    }
    /// Last drawn matching box wins, including one grid step beyond its outline.
    public static func entryOwner(_ record: SchematicRecord, at point: SchematicPoint, in sheet: Schematic, grid: Double, candidates: [SchematicNodeID]? = nil) -> SchematicNodeID? {
        guard [.sheetEntry, .harnessEntry].contains(record), grid.isFinite, grid < Double(Int64.max) else { return nil }
        let box: SchematicRecord = record == .sheetEntry ? .sheetSymbol : .harnessConnector
        let margin = Double(Int64(max(1, grid)))
        return (candidates ?? sheet.drawingOrder).last { id in
            guard let node = sheet.nodes[id], node.record == box, case let .rectangle(corner) = node.content else { return false }
            return Double(point.x) >= Double(min(node.location.x, corner.x)) - margin && Double(point.x) <= Double(max(node.location.x, corner.x)) + margin
                && Double(point.y) >= Double(min(node.location.y, corner.y)) - margin && Double(point.y) <= Double(max(node.location.y, corner.y)) + margin
        }
    }
    /// The tool's root record through `points`: its template (`typed`: edit mode's values) at a one-click object's point, else
    /// placed through them, wires, buses and harnesses turning their corners at right angles (Altium's 90 degree mode).
    public static func root(_ state: State, _ points: [SchematicPoint], typed: SchematicNode? = nil) throws -> SchematicNode {
        var node = typed ?? state.template
        if let expected = record(state.tool)?.0, node.record != expected { throw CommandError.invalidArgument("Placement template does not match tool") }
        if state.tool == .image {
            guard let image = state.image else { throw CommandError.invalidArgument("Choose an image file first") }
            return try image.placed(node, through: points)
        }
        guard let first = points.first else { return node }
        if PlacementSequence(state.tool).count == 1 { if typed == nil { try node.transform(.move(dx: first.x, dy: first.y)) } }
        else { try node.place(through: [.wire, .bus, .signalHarness].contains(node.record) ? Self.orthogonal(points) : points) }
        return node
    }
    /// The edits `tool` makes through `points` (`typed`: edit mode's values while placing) and its root record (a part: its
    /// designator): a part from the shown symbol (`SchematicEdit.place`) with the designator's text, font, colour, visibility
    /// and locks as typed (its place comes with the symbol); an entry on the sheet symbol or harness connector under its
    /// point; else Altium's Place fragment (`Schematic.placing`: a sheet symbol's names, a directive's parameters) with the
    /// tool's `root` as its root. Off the main actor (the preview worker) from `state`.
    public static func placement(_ state: State, _ points: [SchematicPoint], typed: SchematicNode? = nil) throws -> (node: SchematicNode?, edits: [SchematicEdit])? {
        let tool = state.tool
        guard let first = points.first, let sheet = state.sheet else { return nil }
        if tool == .part {
            guard let s = state.symbol else { throw CommandError.refused(reason: "Choose a symbol with Place > Part") }
            let edit = try s.translatedPlacement(to: first)
            guard case .insert(var fragment, var fonts) = edit, let id = fragment.drawingOrder.first(where: { fragment.nodes[$0]?.record == .designator }),
                  var designator = fragment.nodes[id] else { return (nil, [edit]) }
            if let d = typed ?? state.designator {
                designator.content = d.content; designator.font = d.font; designator.color = d.color; designator.hidden = d.hidden
                designator.properties["READONLYSTATE"] = d.properties["READONLYSTATE"]
                designator.properties["NOTAUTOPOSITION"] = d.properties["NOTAUTOPOSITION"]
            }
            if let text = state.text { designator.content = .text(text) }
            let template = designator
            try designator.remapFonts(from: state.fonts, into: &fonts)
            try fragment.nodes.update(id, to: designator)
            return (template, [.insert(fragment, fonts: fonts)])
        }
        guard let (record, offSheet) = Self.record(tool) else { return nil }
        var node = try root(state, points, typed: typed)
        if tool == .image, let image = state.image { return (node, [.insert(image.fragment(node))]) }
        if let text = state.text, tool != .differentialPair {
            switch node.content {
            case .text: node.content = .text(text)
            case let .power(_, style): node.content = .power(name: text, style: style)
            case let .port(_, width, height, style): node.content = .port(name: text, width: width, height: height, style: style)
            default:
                if [.sheetEntry, .harnessEntry, .parameterSet].contains(record) { node.properties["NAME"] = text }
                if [.textFrame, .note].contains(record) { node.properties["TEXT"] = text }
            }
        }
        let pair = tool == .differentialPair
        if record == .sheetEntry || record == .harnessEntry {
            guard let owner = entryOwner(record, at: first, in: sheet, grid: state.grid, candidates: state.entryOwners) else {
                throw CommandError.refused(reason: "Place the entry on a \(record == .sheetEntry ? "sheet symbol" : "harness connector")")
            }
            node.location = .init(); try node.place(on: sheet.nodes[owner]!, at: first); node.parent = owner
            return (node, [.add(node, fonts: state.fonts)])
        }
        if let owner = state.owner {
            node.parent = owner
            return (node, [.add(node, fonts: state.fonts)])
        }
        if [.wire, .bus, .signalHarness].contains(record) {
            // The root is already placed through its corners; no child records or second placement are needed.
            node.parent = nil
            var fragment = Schematic(); let id = fragment.nodes.append(node); fragment.drawingOrder = [id]
            return (node, [.insert(fragment, fonts: state.fonts)])
        }
        let parameters = state.parameters
        var fragment = try Schematic.placing(record, through: PlacementSequence(tool).count == 1 ? [first] : points, text: pair ? "DIFFPAIR" : state.text, file: state.file,
                                             parameters: pair ? [("DifferentialPair", "True")] : state.parameterValues, offSheet: offSheet)
        node.parent = nil
        let owner = fragment.drawingOrder[0]
        try fragment.nodes.update(owner, to: node)
        let dx = node.location.x.subtractingReportingOverflow(state.template.location.x), dy = node.location.y.subtractingReportingOverflow(state.template.location.y)
        guard !dx.overflow, !dy.overflow else { throw CommandError.invalidArgument("Drawing extent overflow") }
        for var parameter in parameters {
            parameter.parent = owner
            try parameter.transform(.move(dx: dx.partialValue, dy: dy.partialValue))
            fragment.drawingOrder.append(fragment.nodes.append(parameter))
        }
        return (node, [.insert(fragment, fonts: state.fonts)])
    }
    /// A corner between clicks that differ in both axes, horizontal first.
    public static func orthogonal(_ points: [SchematicPoint]) -> [SchematicPoint] {
        var out = points.prefix(1).map { $0 }
        for p in points.dropFirst() {
            if let q = out.last, q.x != p.x, q.y != p.y { out.append(.init(x: p.x, y: q.y)) }
            if out.last != p { out.append(p) }
        }
        return out
    }
}
