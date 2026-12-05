import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// One property as `pcb fields` prints it: the edit text, editability and why a field is read-only.
struct PcbField: Encodable {
    var key, group, kind, value: String
    var options: [String]?
    var editable: Bool
    var reason: String?
    /// Exact stored value (ticks, half ticks for a fill centre) behind the rounded text.
    var exact: String?
    init(_ p: LibraryProperty) {
        key = p.key; group = p.group; value = p.value; editable = p.editable; reason = p.reason; exact = p.comparison
        if case let .choice(names) = p.kind { kind = "choice"; options = names } else { kind = "\(p.kind)" }
    }
}
struct PcbFields: Encodable { var object: String; var fields: [PcbField] }

/// `pcb fields FILE --object ID`: a track's, arc's, via's, fill's, pad's, text's, region's, component's or dimension's properties (the ids
/// `pick` prints: `Track(3)`, `Pad(0)`, `PcbText(2)`, `Region(0)`, `Component(0)`, `Dimension(0)`; a region's Outline: x, y; x, y arc cx, cy [cw]; ...). `pcb set FILE --object ID --set KEY=VALUE…`: one transaction under a lease,
/// saved in place or as a copy (`--output`). Lengths in `--unit` (mil) unless the value names mm or mil.
/// Structural commands (pcb-editing `#structural-commands`), each one `PcbEdit.delta` transaction under a lease, saved
/// the same way: `pcb add FILE --like ID [--set KEY=VALUE]…` appends a free copy of a row with `pcb set`'s overrides and prints its
/// id; `pcb delete FILE --object ID…` removes rows; `pcb move FILE --object ID… --by DX,DY` translates them. `pcb place FILE --tool
/// track|arc|via|pad|fill|region|text --at X,Y… [--layer NAME] [--width W] [--net NAME] [--text STRING]` places a new object from
/// its points (3b, `BoardDelta.placing`) and prints the new ids. `--json` prints the change set (added, removed and changed objects
/// by kind and slot).
func pcbCommand(_ arguments: ArraySlice<String>) async throws {
    let usage = "pcb fields|set <PcbDoc> --object Track(3)|Pad(0)|PcbText(2)|Region(0)|Component(0)|Dimension(0) [--set KEY=VALUE]... [--unit mil|mm] [--output PATH] [--json]"
        + " | pcb add <PcbDoc> --like <id> [--set KEY=VALUE]... | pcb delete <PcbDoc> --object <id>... | pcb move <PcbDoc> --object <id>... --by DX,DY"
        + " | pcb place <PcbDoc> --tool track|arc|via|pad|fill|region|text --at X,Y [--at X,Y]... [--layer <name>] [--width W] [--net <name>] [--text <string>] [--corner 45|45arc|90|90arc] [--layer-at N=<name>]..."
        + " | pcb place <PcbDoc> --lib <PcbLib> --footprint <name> --designator <D> [--comment <text>] [--at X,Y] [--rotation DEG] [--bottom]"
        + " | pcb repour <PcbDoc> [--pour <name-or-id>]... [--all] [--output PATH] [--json]"
        + " | pcb assembly-pdf|fab-pdf <PcbDoc> --output <new.pdf> [--project <PrjPcb>] [--notes <text file>]"
        + " | pcb export-step <PcbDoc> --output <new.step> [--project <PrjPcb>] [--json]"
    if let verb = arguments.first, ["assembly-pdf", "fab-pdf"].contains(verb) { return try await boardOutput(verb, arguments.dropFirst()) }
    if arguments.first == "export-step" { return try await boardSTEP(arguments.dropFirst()) }
    guard let verb = arguments.first, ["fields", "set", "add", "delete", "move", "place", "repour"].contains(verb) else { throw CommandError.invalidArgument("Use \(usage)") }
    if verb == "repour" { return try await pcbRepour(try editArguments(arguments.dropFirst(), usage: usage, options: [], repeating: ["--pour"], flags: ["--all"])) }
    let several = ["delete", "move"].contains(verb)
    let options: Set<String> = verb == "place" ? ["--tool", "--layer", "--width", "--net", "--unit", "--text", "--corner", "--lib", "--footprint", "--designator", "--comment", "--rotation"]
        : several ? ["--unit", "--by"] : ["--object", "--unit", "--like"]
    let a = try editArguments(arguments.dropFirst(), usage: usage, options: options,
                              repeating: Set(verb == "fields" ? [] : verb == "place" ? ["--at", "--layer-at"] : ["--set"]).union(several ? ["--object"] : []),
                              flags: verb == "place" ? ["--bottom"] : [])
    guard let unit = LengthUnit(rawValue: a.one("--unit") ?? "mil") else { throw CommandError.invalidArgument("--unit takes mil or mm") }
    var values: [String: String] = [:]
    for pair in a.values["--set"] ?? [] {
        let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, values.updateValue(String(parts[1]), forKey: String(parts[0])) == nil else {
            throw CommandError.invalidArgument("--set takes KEY=VALUE, each key once")
        }
    }
    /// The primitive refs of `ids` on `board`: the ids `pick` prints for tracks, arcs, vias, fills, pads, texts and regions.
    func refs(_ ids: [String], _ board: Board) throws -> [PrimitiveRef] {
        try ids.map { id in
            guard let object = ObjectRef(id, document: board.document), case let .primitive(_, ref) = object else {
                throw CommandError.invalidArgument("\(id) is not a track, arc, via, fill, pad, text or region id (Track(3), Pad(0), PcbText(2), Region(0))")
            }
            return ref
        }
    }
    func objectID(_ object: ChangeSet.Object) -> String { PrimitiveKind.allCases.first { $0.name == object.kind }.map { PrimitiveRef($0, object.slot).description } ?? "\(object.kind)(\(object.slot))" }
    /// `X,Y` in `--unit` (or with their own unit) as ticks.
    func point(_ text: String, _ option: String) throws -> (Int64, Int64) {
        let parts = text.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2, let x = PropertyFormat.parseLength(String(parts[0]), unit, locale: cliLocale), let y = PropertyFormat.parseLength(String(parts[1]), unit, locale: cliLocale) else {
            throw CommandError.invalidArgument("\(option) takes X,Y in \(unit.rawValue) (or with a unit: 10mil,0.5mm)")
        }
        return (x, y)
    }
    switch verb {
    case "place" where a.one("--lib") != nil:
        // eco-place E3 P2: a PcbLib footprint placed as a new component (`PcbFootprintPlacement.added`), at `--at` or else the EC2 slot
        // right of the outline; the save refuses until `savesEcoPlacements` opens.
        let name = try a.required("--footprint"), designator = try a.required("--designator")
        let library = try PcbLibrary(contentsOf: URL(filePath: try a.required("--lib")))
        let footprint = try await library.footprint(named: name), bodies = try library.placementBodies(footprint)
        let at = try (a.values["--at"] ?? []).map { try point($0, "--at") }
        guard at.count <= 1 else { throw CommandError.invalidArgument("--at takes one X,Y with --lib") }
        let rotation = try a.one("--rotation").map { text -> Double in
            guard let degrees = Double(text), degrees.isFinite else { throw CommandError.invalidArgument("--rotation takes degrees") }
            return degrees
        } ?? 0
        return try await editPcb(a, label: "Place \(footprint.name)", commands: { document, _ in
            let origin = at.first.map { SchematicPoint(x: $0.0, y: $0.1) } ?? PcbFootprintPlacement.slots([(designator, footprint.board)], in: document)[0]
            var delta = BoardDelta()
            delta.addedComponents = [try PcbFootprintPlacement.added(footprint.board, name: footprint.name, designator: designator, comment: a.one("--comment") ?? footprint.name,
                                                                     at: origin, rotation: rotation, bottom: a.flags.contains("--bottom"), bodies: bodies, in: document)]
            return [.delta(delta)]
        }, result: { _, applied in applied.changes })
    case "place":
        let tools = Dictionary(uniqueKeysWithValues: BoardDelta.placementTools.map { ($0.rawValue.lowercased(), $0) })
        guard let tool = tools[try a.required("--tool").lowercased()] else { throw CommandError.invalidArgument("--tool takes track, arc, via, pad, fill, region or text") }
        let points = try (a.values["--at"] ?? []).map { try point($0, "--at") }.map { SchematicPoint(x: $0.0, y: $0.1) }
        let sequence = PlacementSequence(tool)
        guard points.count >= sequence.minimum, sequence.count.map({ points.count == $0 }) ?? true else {
            throw CommandError.invalidArgument("--tool \(tool.rawValue.lowercased()) takes \(sequence.count.map { "\($0)" } ?? "at least \(sequence.minimum)") --at points")
        }
        let width = try a.one("--width").map { text -> Int64 in
            guard [.track, .arc, .via, .pad].contains(tool) else { throw CommandError.invalidArgument("--width applies to a track, arc, via or pad") }
            guard let w = PropertyFormat.parseLength(text, unit, locale: cliLocale), w > 0 else { throw CommandError.invalidArgument("--width takes a length in \(unit.rawValue) (or with a unit: 12mil)") }
            return w
        }
        if a.one("--text") != nil, tool != .text { throw CommandError.invalidArgument("--text applies to --tool text") }
        // The route head's options (3d): the corner mode and the layer switches ("N=<layer name>": from the Nth point on, 0-based).
        guard let corner = RouteCorner(rawValue: a.one("--corner") ?? "45") else { throw CommandError.invalidArgument("--corner takes 45, 45arc, 90 or 90arc") }
        let switches = try (a.values["--layer-at"] ?? []).map { text -> (at: Int, layer: String) in
            let parts = text.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, let n = Int(parts[0]), n >= 0, n < points.count, !parts[1].isEmpty else { throw CommandError.invalidArgument("--layer-at takes N=<layer name>, N an --at point index") }
            return (n, String(parts[1]))
        }
        if tool != .track, a.one("--corner") != nil || !switches.isEmpty { throw CommandError.invalidArgument("--corner and --layer-at apply to --tool track") }
        return try await editPcb(a, label: "Place \(tool.rawValue)", commands: { document, editor in
            let board = document.board
            func namedLayer(_ name: String) throws -> PcbLayer {
                guard let found = board.layers.ids.compactMap({ board.layers[$0] }).first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })?.layer else {
                    throw CommandError.invalidArgument("No layer named \(name) on this board")
                }
                return found
            }
            // The template: the tool's default with `--width` (a track's or arc's width, a via's or pad's diameter) and `--text`; E2's
            // resolver takes over here.
            var template = BoardDelta.placementTemplate(tool)
            if let width {
                switch template {
                case var .track(r): r.width = width; template = .track(r)
                case var .arc(r): r.width = width; template = .arc(r)
                case var .via(r): r.diameter = width; template = .via(r)
                case var .pad(r): for shape in [\Pad.top, \.middle, \.bottom] { r[keyPath: shape].sizeX = width; r[keyPath: shape].sizeY = width }; template = .pad(r)
                default: break
                }
            }
            if case var .text(t) = template, let string = a.one("--text") { t.text = string; template = .text(t) }
            var layer = LibraryPlacement.topLayer
            if let name = a.one("--layer") { layer = try namedLayer(name) } else if ![.via, .pad].contains(tool) { throw CommandError.invalidArgument("Missing --layer") }
            let net: NetID?, clicked: Int64?
            if let name = a.one("--net") {
                guard let found = board.nets.ids.first(where: { board.nets[$0]?.name == name }) else { throw CommandError.invalidArgument("No net named \(name) on this board") }
                net = found; clicked = nil
            } else if tool == .text {
                net = nil; clicked = nil
            } else {
                // The net under the first point, on the given layer (a via without one: its template's start layer; a pad: Top).
                let lookup = a.one("--layer") == nil, template = template
                let on: PcbLayer = if lookup, case let .via(v) = template { v.startLayer } else { layer }
                (net, clicked) = BoardDelta.copper(under: points[0], layer: on, board: board, index: try await editor.spatialIndex().value)
            }
            guard tool == .track else { return [.delta(try BoardDelta.placing(tool, points: points, layer: layer, template: template, net: net))] }
            // The route head: `layers[i]` the layer of the run leaving point i; widths from the Width rules unless `--width`.
            var layers = [PcbLayer](repeating: layer, count: points.count)
            for (at, name) in switches.sorted(by: { $0.at < $1.at }) { let switched = try namedLayer(name); for i in at..<points.count { layers[i] = switched } }
            let oracle = width == nil ? PcbRuleOracle(board, rules: board.rules.rules.filter(\.enabled)) : nil
            return [.delta(try BoardDelta.routing(points: points, layers: layers, corner: corner, width: { on in
                width ?? BoardDelta.routeWidth(net: net, layer: on, oracle: oracle, clicked: clicked, template: 60_000)
            }, stack: board.copperLayers, net: net))]
        }, result: { _, applied in applied.changes }, note: { _, applied in applied.changes.added.filter { $0.kind != PrimitiveKind.shapeBasedRegions.name }.map(objectID).joined(separator: " ") })
    case "add":
        let like = try a.required("--like")
        return try await editPcb(a, label: "Add", commands: { document, _ in
            try PcbPrimitiveEdit.copy(of: refs([like], document.board)[0], setting: values, in: document, unit: unit, locale: cliLocale)
        }, result: { _, applied in applied.changes }, note: { _, applied in applied.changes.added.filter { $0.kind != PrimitiveKind.shapeBasedRegions.name }.map(objectID).joined(separator: " ") })
    case "delete", "move":
        let ids = a.values["--object"] ?? []
        guard !ids.isEmpty else { throw CommandError.invalidArgument("Missing --object") }
        guard values.isEmpty else { throw CommandError.invalidArgument("--set belongs to pcb set and pcb add") }
        var offset: (Int64, Int64)?
        if verb == "move" { offset = try point(try a.required("--by"), "--by") }
        return try await editPcb(a, label: verb == "move" ? "Move" : "Delete", commands: { document, _ in
            // pcb-copper C2a: `Polygon(n)` alone moves or deletes the polygon (its pour pieces go: "unpour"; `--output` refuses it).
            if ids.count == 1, let object = ObjectRef(ids[0], document: document.board.document), case let .polygon(polygon) = object {
                guard let (dx, dy) = offset else { return [.delta(try BoardDelta.polygonRemoved(polygon, in: document.board))] }
                return [.delta(try BoardDelta.polygonMoved(polygon, by: dx, dy, in: document.board))]
            }
            // DF-1232: `Dimension(n)` alone deletes the dimension (its gate `savesDimensionRemovals` decides the save).
            if ids.count == 1, offset == nil, let object = ObjectRef(ids[0], document: document.board.document), case let .dimension(dimension) = object {
                return [.delta(BoardDelta(removedDimensions: [dimension.slot]))]
            }
            // DF-1232: `Component(n)` (one or more) deletes each component with its rows (gate `savesComponentRemovals`).
            let components = ids.compactMap { id -> ComponentID? in
                if case let .component(c)? = ObjectRef(id, document: document.board.document) { c } else { nil }
            }
            if offset == nil, !components.isEmpty {
                guard components.count == ids.count else { throw CommandError.invalidArgument("Delete components and primitives separately") }
                return [.delta(try BoardDelta.componentsRemoved(components, in: document.board))]
            }
            let found = try refs(ids, document.board)
            guard let (dx, dy) = offset else { return [.delta(BoardDelta(removed: Set(found)))] }
            var changed: [PrimitiveRef: LibraryPrimitive] = [:]
            for ref in found {
                // DF-1180: an owned region is named up front, in the canvas's words (`BoardEditController.refusal`), not at commit.
                let table = document.board.primitiveTables[Int(ref.kind.rawValue)].table, s = Int(ref.slot)
                if ref.kind == .regions || ref.kind == .shapeBasedRegions, table.isLive(s) {
                    if table.header.component[s] != .max { throw CommandError.invalidArgument("This object belongs to a component; move the component instead.") }
                    if table.header.polygon[s] != .max { throw CommandError.invalidArgument("This object is a piece of a polygon pour; it moves with its polygon.") }
                }
                guard let row = BoardDelta.row(ref, in: document.board) else { throw CommandError.invalidArgument("No \(ref) in \(a.file.lastPathComponent)") }
                changed[ref] = BoardDelta.moved(row, by: dx, dy)
            }
            return [.delta(BoardDelta(changed: changed))]
        }, result: { _, applied in applied.changes })
    default: break
    }
    let id = try a.required("--object")
    func fields(_ document: PcbDocument) throws -> PcbFields {
        guard let object = ObjectRef(id, document: document.board.document), let fields = PcbProperties.fields(object, in: document, unit: unit, locale: cliLocale) else {
            throw CommandError.invalidArgument("No track, arc, via, fill, pad, text, region, component, dimension or polygon \(id) in \(a.file.lastPathComponent)")
        }
        return PcbFields(object: id, fields: fields.map(PcbField.init))
    }
    guard verb == "set" else {
        let listed = try fields(try await PcbDocument(contentsOf: a.file))
        if a.json { return print(try jsonLine(listed)) }
        for f in listed.fields { print("\(f.key): \(f.value)" + (f.editable ? "" : " (read-only\(f.reason.map { ": \($0)" } ?? ""))")) }
        return
    }
    try await editPcb(a, label: "Properties \(id)", command: { board in
        guard let object = ObjectRef(id, document: board.document) else { throw CommandError.invalidArgument("No object \(id)") }
        return .primitive(PcbPrimitiveEdit(object, values, unit: unit, locale: cliLocale))
    }, result: { try fields(await $0.current.document) })
}

/// One pour of `pcb repour` as printed: its name, `poured`, `refused <reason>` or `cancelled`, the pieces and milliseconds.
struct PcbRepoured: Encodable { var pour, name, outcome: String; var pieces: Int?; var ms: Int }

/// `pcb repour FILE [--pour NAME|Polygon(n)]... [--all]` (pour R2c): rebuilds the stale pours (`needsRepour`), the named ones, or
/// every live pour (`--all`), and the later pours their new copper reaches, until none (`repourSettling`), under a lease; saves in
/// place or as a copy (`--output`, written even when nothing changed).
func pcbRepour(_ a: EditArguments) async throws {
    let project = try await ProjectSession.open(document: a.file)
    do {
        let editor = try await project.pcbEditor(at: a.file.path)
        let lease = try await editor.acquireControl(client: "swiftium repour")
        let printed: [PcbRepoured]
        do {
            let board = await editor.current.document.board
            let ids: [PolygonID]
            if a.flags.contains("--all") { ids = board.polygons.ids.filter { board.polygons[$0]?.shelved == false } }
            else if let names = a.values["--pour"] {
                ids = try names.map { name in
                    if let object = ObjectRef(name, document: board.document), case let .polygon(id) = object, board.polygons[id] != nil { return id }
                    guard let id = board.polygons.ids.first(where: { board.polygons[$0]?.name == name }) else { throw CommandError.invalidArgument("No pour named \(name) on this board") }
                    return id
                }
            } else { ids = await editor.needsRepour() }
            let outcomes = try await editor.repourSettling(ids, as: lease)
            if let output = a.one("--output") { try await editor.save(to: URL(filePath: output), as: lease) } else if await editor.state().dirty { try await editor.save(as: lease) }
            try await editor.releaseControl(lease)
            printed = outcomes.map { o in
                let name = PcbRepour.name(o.pour, in: board), id = "Polygon(\(o.pour.slot))"
                switch o.status {
                case let .poured(pieces): return PcbRepoured(pour: id, name: name, outcome: "poured", pieces: pieces, ms: o.milliseconds)
                case let .refused(.engine(reason)): return PcbRepoured(pour: id, name: name, outcome: "refused \(reason)", ms: o.milliseconds)
                case .cancelled: return PcbRepoured(pour: id, name: name, outcome: "cancelled", ms: o.milliseconds)
                }
            }
        } catch { try? await editor.releaseControl(lease); throw error }
        let saved = a.one("--output") ?? a.file.path
        if a.json { print(try jsonLine(SavedEdit(saved: saved, result: printed))) } else {
            for p in printed { print("\(p.name) \(p.pour): \(p.outcome)\(p.pieces.map { ", \($0) pieces" } ?? ""), \(p.ms) ms") }
            print("saved \(saved)")
        }
        await project.close()
    } catch { await project.close(); throw error }
}
