import Foundation
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSession
import SwiftiumSTEP

private func conversionGrid(_ value: Double?) throws -> Int64 {
    guard let value else { return 1_000_000 }
    guard value.isFinite, value > 0, value.rounded() == value, let grid = Int64(exactly: value) else { throw CommandError.invalidArgument("Conversion grid must be positive whole ticks") }
    return grid
}
private func placementTool(_ name: String) throws -> PlacementTool {
    let aliases: [String: PlacementTool] = ["label": .text, "polyline": .line, "offSheetConnector": .offSheet]
    guard let tool = aliases[name] ?? PlacementTool.allCases.first(where: { String(describing: $0) == name || $0.rawValue.caseInsensitiveCompare(name) == .orderedSame }), tool != .select else {
        throw CommandError.invalidArgument("Unknown placement tool: \(name)")
    }
    return tool
}
/// Script records name owners by slot, like the edited object; session document IDs are local to this process.
private func scriptNode(_ value: SchematicNode, in sheet: Schematic) throws -> SchematicNode {
    var value = value
    if let owner = value.parent {
        guard let id = SchematicNodeID(sheet.document, owner.slot), sheet.nodes.contains(id) else { throw CommandError.invalidArgument("Missing record owner") }
        value.parent = id
    }
    return value
}
private struct LibraryScriptObject: Decodable { let kind: String; let slot: UInt32 }
private struct LibraryScriptStep: Decodable {
    let action: String
    let mode: SelectionArrangement?
    /// Consecutive steps with the same group label form one transaction.
    let group: String?
    let handle: Int?
    let item, name, library: String?
    let kind: String?
    let record: String?
    let slot: UInt32?
    let id: UInt32?
    let dx, dy: Int64?
    let quarterTurns: Int?
    let pivot: SchematicPoint?
    let fonts: [SchematicFont]?
    let value: LibraryPrimitive?
    let fields: [String: String]?
    let parameters: [SchematicNode]?
    let parameterIndices: [Int?]?
    let stack: PadStack?
    let footprintProperties: FootprintProperties?
    let placement: FootprintBodyPlacement?
    let file: String?
    let properties: SchLibComponentProperties?
    let footprint: SchLibFootprint?
    let part: Int?
    let displayMode: Int?
    let order: [Int]?
    let text: String?
    let mappings: [SchLibPinMapping]?
    let objects: [LibraryScriptObject]?
    let point: SchematicPoint?
    let grid: Double?
    let tool: String?
    let points: [SchematicPoint]?
    let snap: PlacementSnap.Options?
    let flip, defaults, detached, embedded, keepAspect, smooth: Bool?
    let layer: PcbLayer?
}
private struct LibraryScriptResult: Encodable {
    let transactions: [TransactionResult]
    let handles: [[ScenePoint]]?
    let state: LibraryInspection
    let output: String?
    let saved: Bool
}
private struct LibraryScriptFailure: Encodable {
    let failedStep: Int?
    let transactions: [TransactionResult]
    let saved: Bool
    let error: String
    private enum CodingKeys: String,CodingKey { case failedStep,transactions,saved,error }
    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy:CodingKeys.self)
        try values.encode(failedStep,forKey:.failedStep); try values.encode(transactions,forKey:.transactions)
        try values.encode(saved,forKey:.saved); try values.encode(error,forKey:.error)
    }
}
func libraryInspect(_ args: ArraySlice<String>) async throws {
    let arguments = parse(args), store = DocumentStore(), owner = DocumentStore.Owner.make()
    let session = try await store.library(at:arguments.file,for:owner)
    let inspection = await session.inspect()
    if arguments.json { print(try jsonLine(inspection)) }
    else { for item in inspection.items { print("\(item.id.slot)\t\(item.name)\t\(item.objects.count) objects\(item.issue.map { " — "+$0 } ?? "")") } }
    await store.releaseLibraryOwner(owner)
}
/// One headless lease and one shared command/history path. No implicit disk write.
func libraryScript(_ args: ArraySlice<String>) async throws {
    let arguments = parse(args,options:["--script","--output","--recovery-dir"],flags:["--recover"])
    var results: [TransactionResult] = [],failedStep: Int? = nil,saved = false
    var handles: [[ScenePoint]] = []
    let recovery = arguments.options["--recovery-dir"].map { RecoveryStore(directory: URL(filePath: $0)) }
    let store = DocumentStore(recovery: recovery),owner = DocumentStore.Owner.make()
    var opened: LibraryEditingSession?,control: ControlLease?
    var clipboard: LibrarySelection?
    var templates: [PlacementTool: LibraryPrimitive] = [:]
    var templateFonts: [PlacementTool: [SchematicFont]] = [:]
    var currentLayer: PcbLayer?
    var numbers: [EditableLibraryItemID: [PlacementTool: String]] = [:]
    do {
        guard let path = arguments.options["--script"] else { throw CommandError.invalidArgument("library-script requires --script JSON-file") }
        let file = try FileHandle(forReadingFrom:URL(filePath:path)); defer { try? file.close() }
        let data = try file.read(upToCount:16*1024*1024+1) ?? Data()
        guard data.count <= 16*1024*1024 else { throw CommandError.invalidArgument("Library script exceeds 16 MiB") }
        let steps = try JSONDecoder().decode([LibraryScriptStep].self,from:data)
        guard steps.count <= 10000 else { throw CommandError.invalidArgument("Library script exceeds 10000 steps") }
        // Stateful script actions cannot publish or change history inside a transaction.
        let groupedActions: Set<String> = ["footprint-properties", "body-placement", "remove-body", "component-properties", "add-unit", "remove-unit", "reorder-units", "parameter", "remove-parameter", "footprint", "remove-footprint", "pin-map", "rename-item", "delete-item", "add", "edit", "convert", "delete", "move", "rotate", "properties", "pad-stack", "drag-handle", "drag"]
        for step in steps where step.group != nil {
            guard step.group?.isEmpty == false, groupedActions.contains(step.action) else { throw CommandError.invalidArgument("This action cannot be grouped: \(step.action)") }
        }
        let saves = steps.indices.filter { steps[$0].action == "save" }
        if saves.count > 1 || saves.first.map({ $0 != steps.count-1 }) == true || (!saves.isEmpty && arguments.options["--output"] != nil) {
            failedStep = saves.first
            throw CommandError.invalidArgument("save must occur once as the final step and cannot be combined with --output")
        }
        if let output = arguments.options["--output"],DocumentStore.locator(output) == DocumentStore.locator(arguments.file.path) {
            failedStep = steps.count
            throw CommandError.invalidArgument("--output is a new copy; use a final save step to replace the input")
        }
        let session = try await store.library(at:arguments.file,for:owner); opened = session
        let recoveryPath = await session.backingURL.path
        if let recovery, !arguments.flags.contains("--recover"), try await recovery.candidates().contains(where: { $0.path == recoveryPath }) {
            throw CommandError.refused(reason: "A recovery snapshot exists; use --recover or recovery discard before editing")
        }
        let lease = try await session.acquireControl(client:"swiftium library-script"); control = lease
        if arguments.flags.contains("--recover") {
            guard let recovery else { throw CommandError.invalidArgument("--recover requires --recovery-dir") }
            try await session.recover(from: recovery, as: lease)
        }
        var grouped: [LibraryEdit] = [], staged: EditableLibrary?
        for (index,step) in steps.enumerated() {
            failedStep = index
            if step.action == "undo" { results.append(try await session.undo(as:lease)); continue }
            if step.action == "redo" { results.append(try await session.redo(as:lease)); continue }
            if step.action == "snapshot" {
                guard let recovery else { throw CommandError.invalidArgument("snapshot requires --recovery-dir") }
                try await recovery.flush(); continue
            }
            if step.action == "discard" { results.append(try await session.discard(as:lease)); continue }
            if step.action == "save" { try await session.save(as:lease); saved = true; continue }
            if step.action == "duplicate-item" || step.action == "copy-item" {
                guard let itemName = step.item else { throw CommandError.invalidArgument("Item copy needs item name") }
                let source: LibraryEditingSession
                if let library = step.library { source = try await store.library(at:URL(filePath:library),for:owner) }
                else { source = session }
                let sourceModel = await source.current.document
                let matches = sourceModel.order.filter { sourceModel.items[$0]!.name.caseInsensitiveCompare(itemName) == .orderedSame }
                guard matches.count == 1 else { throw CommandError.invalidArgument("Missing or ambiguous library item: \(itemName)") }
                let copy = try await source.copyItem(matches[0])
                let draft = try await session.copiedItemDraft(copy,named:step.name)
                let current = await session.current
                results.append(try await session.apply([.add(draft)],base:current.token,label:step.action,as:lease))
                continue
            }
            let selectionSession: LibraryEditingSession
            if step.action == "copy", let library = step.library {
                selectionSession = try await store.library(at: URL(filePath: library), for: owner)
            } else { selectionSession = session }
            let current = await selectionSession.current
            let model = try staged ?? (step.group == nil ? current.document : current.document.forked())
            let command: LibraryEdit
            var additional: [LibraryEdit] = []
            if step.action == "add-item" {
                guard let name = step.name else { throw CommandError.invalidArgument("add-item needs name") }
                command = .add(try await session.newItemDraft(named:name))
            } else {
                guard let itemName = step.item else { throw CommandError.invalidArgument("Library edit needs item name") }
                let matches = model.order.filter { model.items[$0]!.name.caseInsensitiveCompare(itemName) == .orderedSame }
                guard matches.count == 1 else { throw CommandError.invalidArgument("Missing or ambiguous library item: \(itemName)") }
                let itemID = matches[0], item = model.items[itemID]!
                func object(kind: String? = nil, slot: UInt32? = nil) throws -> LibraryObjectID {
                    guard let slot = slot ?? step.slot,let kind = kind ?? step.kind,slot != UInt32.max else { throw CommandError.invalidArgument("Primitive edit needs kind and slot") }
                    if let sheet = item.schematic, kind == "node" { return .node(SchematicNodeID(sheet.document,slot)!) }
                    guard let board = item.board else { throw CommandError.invalidArgument("Primitive kind does not match library") }
                    switch kind {
                    case "track": return .track(TrackID(board.document,slot)!)
                    case "arc": return .arc(ArcID(board.document,slot)!)
                    case "pad": return .pad(PadID(board.document,slot)!)
                    case "via": return .via(ViaID(board.document,slot)!)
                    case "fill": return .fill(FillID(board.document,slot)!)
                    case "region": return .region(RegionID(board.document,slot)!)
                    case "text": return .text(TextID(board.document,slot)!)
                    default: throw CommandError.invalidArgument("Unknown library primitive kind")
                    }
                }
                if step.action == "handles" {
                    guard let value = LibraryInteraction.primitive(try object(), in: item) else { throw CommandError.invalidArgument("Missing primitive") }
                    handles.append(LibraryHandles.points(value)); continue
                }
                if ["placement-template", "turn-placement", "place", "wire"].contains(step.action) {
                    let tool = try placementTool(step.tool ?? (step.action == "wire" ? (model.kind == .schematic ? "line" : "track") : step.kind ?? ""))
                    let schematic = model.kind == .schematic
                    guard (schematic ? [.pin,.line,.polygon,.bezier,.arc,.ellipticalArc,.ellipse,.pie,.rectangle,.roundRectangle,.text,.textFrame,.parameter] : [.pad,.via,.track,.arc,.arcEdge,.circle,.fill,.region,.text]).contains(tool) else {
                        throw CommandError.invalidArgument("Tool does not match library kind")
                    }
                    if step.action == "placement-template" {
                        guard let value = step.value else { throw CommandError.invalidArgument("placement-template needs value") }
                        templateFonts[tool] = step.fonts ?? item.fonts
                        templates[tool] = LibraryPlacement.rememberedTemplate(value, part: step.part ?? 1, displayMode: step.displayMode ?? 0)
                        if let layer = LibraryPlacement.layer(of: value) { currentLayer = layer }
                        if let number = LibraryPlacement.designator(of: value) { numbers[itemID, default: [:]][tool] = number }
                        continue
                    }
                    if step.action == "turn-placement" {
                        let turns = ((step.quarterTurns ?? 0) % 4 + 4) % 4
                        templates[tool] = LibraryPlacement.transformedTemplate(templates[tool] ?? LibraryPlacement.defaultPrimitive(tool, schematic: schematic), quarterTurns: turns, flip: step.flip ?? false)
                        continue
                    }
                    let options = step.snap ?? step.grid.map { PlacementSnap.Options(grid: $0) }
                    var points = try PlacementSnap.points(step.points ?? step.point.map { [$0] } ?? [], options: options, board: item.board)
                    if step.defaults == true { points = PlacementSequence.defaultPoints(tool: tool, at: points.first ?? .init(), grid: options?.grid ?? 1_000_000) }
                    guard points.count >= (tool == .bezier && step.smooth != true ? 4 : PlacementSequence(tool).minimum) else { throw CommandError.invalidArgument("Not enough placement points") }
                    if step.action == "wire" { points = SheetPlacement.orthogonal(points) }
                    if tool == .bezier { points = step.smooth == true ? try PlacementSequence.smoothBezier(points) : LibraryPlacement.wholeSegments(points) }
                    let number = LibraryPlacement.nextDesignator(in: item, remembered: numbers[itemID]?[tool])
                    let values = try LibraryPlacement.primitives(tool, points: points, schematic: schematic, template: templates[tool], typed: step.value,
                                                                 part: step.part ?? 1, displayMode: step.displayMode ?? 0, layer: step.layer ?? currentLayer, designator: number)
                    guard !values.isEmpty else { throw CommandError.invalidArgument("Nothing to place") }
                    results.append(try await session.apply(values.map { .insertObject(itemID, $0, fonts: step.fonts ?? templateFonts[tool] ?? []) }, base: current.token, label: "Place " + tool.rawValue, as: lease))
                    if let value = values.last, let number = LibraryPlacement.designator(of: value) {
                        numbers[itemID, default: [:]][tool] = PlacementSequence.incremented(number)
                    }
                    continue
                }
                if ["copy", "cut", "paste", "duplicate"].contains(step.action) {
                    if step.action == "paste" {
                        guard let clipboard, let point = step.point else { throw CommandError.invalidArgument("paste needs copied primitives and point") }
                        results.append(try await session.apply(clipboard.placing(in: model, item: itemID, at: point, grid: step.grid ?? 1_000_000, part: step.part ?? 1, displayMode: step.displayMode ?? 0), base: current.token, label: "Paste", as: lease))
                    } else {
                        let copied = try await selectionSession.selection(item: itemID, objects: try step.objects.map { try $0.map { try object(kind: $0.kind, slot: $0.slot) } } ?? [try object()])
                        if step.action == "duplicate" {
                            guard let point = step.point else { throw CommandError.invalidArgument("duplicate needs point") }
                            results.append(try await session.apply(copied.placing(in: model, item: itemID, at: point, grid: step.grid ?? 1_000_000, part: step.part ?? 1, displayMode: step.displayMode ?? 0), base: current.token, label: "Duplicate", as: lease))
                        } else {
                            if step.action == "cut" { results.append(try await session.apply([.delete(itemID, copied.objects.reversed())], base: current.token, label: "Cut", as: lease)) }
                            clipboard = copied
                        }
                    }
                    continue
                }
                switch step.action {
                case "footprint-properties":
                    guard let properties = step.footprintProperties else { throw CommandError.invalidArgument("footprint-properties needs footprintProperties") }
                    command = .footprint(itemID,.properties(properties))
                case "link-step":
                    guard let path = step.file else { throw CommandError.invalidArgument("link-step needs file") }
                    command = .footprint(itemID,STEPModelLoader.outlining(try FootprintAuthoring.linkSTEP(contentsOf:URL(filePath:path),placement:step.placement ?? .init())))
                case "body-placement":
                    guard let slot = step.slot,let placement = step.placement else { throw CommandError.invalidArgument("body-placement needs slot and placement") }
                    // An X/Y tilt change re-measures the outline from the body's model, as Done does in the editor.
                    var edit = FootprintEdit.placement(slot,placement)
                    if edit.retilts(item) != nil {
                        var step = item.stepBodies[slot]?.step
                        if step == nil { step = await session.stepPayload(itemID,slot:slot) }
                        if let step { edit = STEPModelLoader.outlining(edit,step:step) }
                    }
                    command = .footprint(itemID,edit)
                case "remove-body":
                    guard let slot = step.slot else { throw CommandError.invalidArgument("remove-body needs slot") }
                    command = .footprint(itemID,.removeBody(slot))
                case "component-properties":
                    guard let properties = step.properties else { throw CommandError.invalidArgument("component-properties needs properties") }; command = .component(itemID,.properties(properties))
                case "add-unit": command = .component(itemID,.addUnit)
                case "remove-unit": guard let part = step.part else { throw CommandError.invalidArgument("remove-unit needs part") }; command = .component(itemID,.removeUnit(part))
                case "reorder-units": guard let order = step.order else { throw CommandError.invalidArgument("reorder-units needs order") }; command = .component(itemID,.reorderUnits(order))
                case "parameter": guard let name = step.name,let text = step.text else { throw CommandError.invalidArgument("parameter needs name and text") }; command = .component(itemID,.parameter(slot:step.slot,name:name,value:text))
                case "remove-parameter": guard let slot = step.slot else { throw CommandError.invalidArgument("remove-parameter needs slot") }; command = .component(itemID,.removeParameter(slot))
                case "footprint": guard let footprint = step.footprint else { throw CommandError.invalidArgument("footprint needs footprint") }; command = .component(itemID,.footprint(slot:step.slot,footprint))
                case "remove-footprint": guard let slot = step.slot else { throw CommandError.invalidArgument("remove-footprint needs slot") }; command = .component(itemID,.removeFootprint(slot))
                case "pin-map": guard let slot = step.slot,let mappings = step.mappings else { throw CommandError.invalidArgument("pin-map needs model slot and mappings") }; command = .component(itemID,.pinMap(model:slot,mappings))
                case "rename-item": guard let name = step.name else { throw CommandError.invalidArgument("rename-item needs name") }; command = .rename(itemID,name)
                case "delete-item": command = .remove(itemID)
                case "image-file":
                    guard let file = step.file, let slot = step.id ?? step.slot, let sheet = item.schematic,
                          let id = SchematicNodeID(sheet.document, slot) else { throw CommandError.invalidArgument("image-file needs id and file") }
                    command = .replaceImage(itemID, id, try SheetImage(contentsOf: URL(filePath: file)))
                case "image":
                    guard let file = step.file, let points = step.points else { throw CommandError.invalidArgument("image needs file and two points") }
                    let image = try SheetImage(contentsOf: URL(filePath: file))
                    var template = image.template(embedded: step.embedded ?? true, keepAspect: step.keepAspect ?? true)
                    template.part = step.part ?? 1; template.displayMode = step.displayMode ?? 0
                    let node = try image.placed(template, through: PlacementSnap.points(points, options: step.snap ?? step.grid.map { .init(grid: $0) }))
                    command = .insertImage(itemID, node, bytes: image.bytes(for: node))
                case "convert":
                    guard case let .node(id) = try object(), let node = item.schematic?.nodes[id],
                          let record = SchematicRecord.allCases.first(where: { String(describing: $0) == step.record }) else { throw CommandError.invalidArgument("convert needs a node object and record case name") }
                    command = .convertObject(itemID, id, try node.converted(to: record, grid: conversionGrid(step.grid)), fonts: step.fonts ?? [])
                case "add": guard let value = step.value else { throw CommandError.invalidArgument("add needs typed value") }; command = .insertObject(itemID,value,fonts:step.fonts ?? [])
                case "drag":
                    let objects = try step.objects.map { try $0.map { try object(kind: $0.kind, slot: $0.slot) } } ?? [try object()]
                    guard let start = step.points?.first, let end = step.points?.last, step.points?.count == 2 else { throw CommandError.invalidArgument("drag needs two points") }
                    additional = try LibraryInteraction.drag(itemID, objects: objects, from: start, to: end, board: item.board, detached: step.detached ?? false)
                    if additional.isEmpty { additional = [.move(itemID, objects, dx: 0, dy: 0)] }
                    command = additional.removeFirst()
                case "drag-handle":
                    let id = try object()
                    guard let handle = step.handle, let end = step.points?.last,
                          let value = LibraryInteraction.primitive(id, in: item) else { throw CommandError.invalidArgument("drag-handle needs handle and points") }
                    let start: SchematicPoint
                    if step.points?.count == 1, case let .track(track) = value {
                        start = handle == 1 ? .init(x: track.endX, y: track.endY) : .init(x: track.startX, y: track.startY)
                    } else { start = step.points?.first ?? end }
                    additional = try LibraryInteraction.drag(itemID, objects: [id], from: start, to: end, handle: (handle, value), board: item.board, detached: step.detached ?? false)
                    if additional.isEmpty { additional = [.replaceObject(itemID, id, value)] }
                    command = additional.removeFirst()
                case "arrange":
                    guard let mode = step.mode else { throw CommandError.invalidArgument("arrange needs mode") }
                    let ids = try step.objects.map { try $0.map { try object(kind: $0.kind, slot: $0.slot) } } ?? [try object()]
                    additional = try LibraryInteraction.arrange(ids, item: itemID, in: item, mode: mode, grid: step.grid ?? (item.schematic == nil ? 100_000 : 1_000_000), part: step.part ?? 1, displayMode: step.displayMode ?? 0)
                    command = additional.isEmpty ? .move(itemID, ids, dx: 0, dy: 0) : additional.removeFirst()
                case "properties":
                    guard let fields = step.fields else { throw CommandError.invalidArgument("properties needs objects and fields") }
                    let ids = try step.objects.map { try $0.map { try object(kind: $0.kind, slot: $0.slot) } } ?? [try object()]
                    let root = item.schematic.flatMap { sheet in sheet.drawingOrder.first.flatMap { sheet.nodes[$0] } }
                    var context = LibraryProperties.context(.mil, fonts: item.fonts, partCount: max(1, (Int(root?.properties["PARTCOUNT"] ?? "") ?? 2) - 1), modeCount: max(1, Int(root?.properties["DISPLAYMODECOUNT"] ?? "") ?? 1), board: item.board, editingSymbol: item.schematic != nil)
                    context.locale = Locale(identifier: "en_US_POSIX")
                    additional = try LibraryInteraction.properties(ids, item: itemID, in: item, fields: fields, context: context, parameters: step.parameters, parameterIndices: step.parameterIndices)
                    command = additional.isEmpty ? .replaceObject(itemID, ids[0], try LibraryInteraction.propertyObject(ids[0], in: item).primitive) : additional.removeFirst()
                case "pad-stack":
                    guard case let .pad(pad) = try object(), let stack = step.stack else { throw CommandError.invalidArgument("pad-stack needs a pad and stack") }
                    command = .replacePadStack(itemID, pad, stack)
                case "edit":
                    guard var value = step.value else { throw CommandError.invalidArgument("edit needs typed value") }
                    if case let .node(node) = value, let sheet = item.schematic { value = .node(try scriptNode(node, in: sheet)) }
                    command = .replaceObject(itemID,try object(),value,fonts:step.fonts ?? [])
                case "delete": command = .delete(itemID,[try object()])
                case "move": guard let dx = step.dx,let dy = step.dy else { throw CommandError.invalidArgument("move needs dx/dy in exact ticks") }; command = .move(itemID,[try object()],dx:dx,dy:dy)
                case "rotate": guard let turns = step.quarterTurns else { throw CommandError.invalidArgument("rotate needs quarterTurns") }; command = .rotate(itemID,[try object()],quarterTurns:turns,pivot:step.pivot ?? .init())
                default: throw CommandError.invalidArgument("Unknown library script action: \(step.action)")
                }
            }
            let commands = [command] + additional
            if let group = step.group {
                var next = model
                for command in commands { next = try command.apply(to: next) }
                staged = next; grouped += commands
                if index + 1 == steps.count || steps[index + 1].group != group {
                    results.append(try await session.apply(grouped, base: current.token, label: group, as: lease))
                    grouped = []; staged = nil
                }
            } else { results.append(try await session.apply(commands,base:current.token,label:step.action,as:lease)) }
        }
        failedStep = steps.count
        if let output = arguments.options["--output"] { try await session.save(to:URL(filePath:output),as:lease); saved = true }
        let result = LibraryScriptResult(transactions:results,handles:handles.isEmpty ? nil : handles,state:await session.inspect(),output:arguments.options["--output"],saved:saved)
        try await session.releaseControl(lease); await store.releaseLibraryOwner(owner)
        if arguments.json { print(try jsonLine(result)) } else { print("\(results.count) transactions; \(result.state.dirty ? "unsaved changes" : "clean")") }
    } catch {
        if let session = opened,let lease = control { try? await session.releaseControl(lease) }
        await store.releaseLibraryOwner(owner)
        if arguments.json { print(try jsonLine(LibraryScriptFailure(failedStep:failedStep,transactions:results,saved:saved,error:String(describing:error)))) }
        throw error
    }
}

private struct ScriptPropertyValue: Decodable {
    let text: String
    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let string = try? value.decode(String.self) { text = string }
        else {
            let list = try value.decode([String].self)
            guard list.allSatisfy({ !$0.contains(",") && !$0.contains("\"") }) else {
                throw CommandError.invalidArgument("Suppression names and codes cannot contain commas or quotes")
            }
            text = list.joined(separator: ",")
        }
    }
}
private struct SheetScriptStep: Decodable {
    let fields: [String: ScriptPropertyValue]?
    let action: String
    let mode: SelectionArrangement?
    /// Consecutive steps with the same group label form one transaction.
    let group: String?
    let handle: Int?
    /// Records by slot, as `pick` and `inspect` name them (`SchematicNode(41)`).
    let slots: [UInt32]?
    let id: UInt32?
    let dx, dy, axis: Int64?
    /// Paste/duplicate anchor grid in ticks; defaults to 100 mil (1 disables snapping).
    let grid: Double?
    let quarterTurns: Int?
    /// `drag`: that vertex of the one wire or bus at `slots[0]` (the corner handle, `SchematicEdit.dragVertex`).
    let vertex: Int?
    let pivot: SchematicPoint?
    let fonts: [SchematicFont]?
    let value: SchematicNode?
    /// `place`: a `SchematicRecord` case name (`wire`, `netLabel`, `sheetSymbol`...), `offSheetConnector` or `differentialPair`,
    /// its points and text, a sheet symbol's `file`, a directive's `parameters` (name, value pairs); an entry, harness type or
    /// parameter goes on the record at `slots[0]`.
    let record, text, file: String?
    let points: [SchematicPoint]?
    let parameters: [[String]]?
    /// `place-part` at `points[0]`, showing `part`: a SchLib's `symbol` (`library`), or a catalog row (`catalog` SQLite file,
    /// `schema`, `table`, `row`) whose symbol and footprints resolve under the granted `root`, recorded as from `dblib` (checked
    /// against the catalog; else the catalog file's name).
    let library, symbol, catalog, schema, table, root, dblib: String?
    let row: Int64?
    let part: Int?
    let size: SchematicSheetSize?
    let portrait: Bool?
    let options: SchematicSheetOptions?
    let tool: String?
    let snap: PlacementSnap.Options?
    let flip, defaults, detached, embedded, keepAspect, smooth, preview: Bool?
    /// `update-from-library`: per component id the change ids left as on the sheet (`LibraryUpdatePlan.Component`).
    let skip: [String: [String]]?
}
private struct SheetScriptResult: Encodable {
    let transactions: [TransactionResult]
    let handles: [[ScenePoint]]?
    /// `update-from-library`: pins moved, gone or new.
    let notes: [String]?
    /// `update-from-library` with `preview`: per part its change list, per library component its changes (with ids) and drawing lines.
    let changes: [LibraryUpdatePlan.Part]?
    let components: [LibraryUpdatePlan.Component]?
    let dirty: Bool
    let output: String?
    let saved: Bool
}
/// `sheet-script`: `library-script` for a binary SchDoc (editor-ux H3), one lease and the sheet's command/history path.
func sheetScript(_ args: ArraySlice<String>) async throws {
    let arguments = parse(args,options:["--script","--output","--recovery-dir"],flags:["--recover"])
    var results: [TransactionResult] = [],failedStep: Int? = nil,saved = false
    var handles: [[ScenePoint]] = [], notes: [String] = [], changes: [LibraryUpdatePlan.Part] = [], components: [LibraryUpdatePlan.Component] = []
    var project: ProjectSession?,opened: SheetEditingSession?,control: ControlLease?
    var clipboard: SchematicSelection?
    var templates: [PlacementTool: SchematicNode] = [:]
    var templateFonts: [PlacementTool: [SchematicFont]] = [:]
    var partSource: [String]?, partNumber: String?
    var partTurns = (turns: 0, mirrored: false)
    do {
        guard let path = arguments.options["--script"] else { throw CommandError.invalidArgument("sheet-script requires --script JSON-file") }
        let file = try FileHandle(forReadingFrom:URL(filePath:path)); defer { try? file.close() }
        let data = try file.read(upToCount:16*1024*1024+1) ?? Data()
        guard data.count <= 16*1024*1024 else { throw CommandError.invalidArgument("Sheet script exceeds 16 MiB") }
        let steps = try JSONDecoder().decode([SheetScriptStep].self,from:data)
        guard steps.count <= 10000 else { throw CommandError.invalidArgument("Sheet script exceeds 10000 steps") }
        let groupedActions: Set<String> = ["size", "parameters", "place", "wire", "place-part", "add", "edit", "convert", "delete", "move", "drag", "rotate", "mirror", "drag-handle", "properties"]
        for step in steps where step.group != nil {
            guard step.group?.isEmpty == false, groupedActions.contains(step.action) else { throw CommandError.invalidArgument("This action cannot be grouped: \(step.action)") }
        }
        let saves = steps.indices.filter { steps[$0].action == "save" }
        if saves.count > 1 || saves.first.map({ $0 != steps.count-1 }) == true || (!saves.isEmpty && arguments.options["--output"] != nil) {
            failedStep = saves.first
            throw CommandError.invalidArgument("save must occur once as the final step and cannot be combined with --output")
        }
        if let output = arguments.options["--output"],DocumentStore.locator(output) == DocumentStore.locator(arguments.file.path) {
            failedStep = steps.count
            throw CommandError.invalidArgument("--output is a new copy; use a final save step to replace the input")
        }
        let recovery = arguments.options["--recovery-dir"].map { RecoveryStore(directory: URL(filePath: $0)) }
        let store = DocumentStore(recovery: recovery),opening = try await ProjectSession.open(document:arguments.file,store:store); project = opening
        let session = try await opening.sheetEditor(at:arguments.file.path); opened = session
        let recoveryPath = await session.backingURL.path
        if let recovery, !arguments.flags.contains("--recover"), try await recovery.candidates().contains(where: { $0.path == recoveryPath }) {
            throw CommandError.refused(reason: "A recovery snapshot exists; use --recover or recovery discard before editing")
        }
        let lease = try await session.acquireControl(client:"swiftium sheet-script"); control = lease
        if arguments.flags.contains("--recover") {
            guard let recovery else { throw CommandError.invalidArgument("--recover requires --recovery-dir") }
            try await session.recover(from: recovery, as: lease)
        }
        var grouped: [SchematicEdit] = [], staged: SchematicDocument?
        for (index,step) in steps.enumerated() {
            failedStep = index
            if step.action == "undo" { results.append(try await session.undo(as:lease)); continue }
            if step.action == "redo" { results.append(try await session.redo(as:lease)); continue }
            if step.action == "snapshot" {
                guard let recovery else { throw CommandError.invalidArgument("snapshot requires --recovery-dir") }
                try await recovery.flush(); continue
            }
            if step.action == "discard" { results.append(try await session.discard(as:lease)); continue }
            if step.action == "save" { try await session.save(as:lease); saved = true; continue }
            let current = await session.current
            if step.group != nil, staged == nil {
                var next = current.document; next.schematic.nodes = next.schematic.nodes.forked(); staged = next
            }
            let sheet = (staged ?? current.document).schematic
            let ids = try (step.slots ?? []).map { slot in
                guard let id = SchematicNodeID(sheet.document,slot),sheet.nodes.contains(id) else { throw CommandError.invalidArgument("No record at slot \(slot)") }
                return id
            }
            if step.action == "handles" {
                guard ids.count == 1, let node = sheet.nodes[ids[0]] else { throw CommandError.invalidArgument("handles needs one slot") }
                handles.append(LibraryHandles.points(.node(node))); continue
            }
            // PF5 Update from Library of the parts at `slots` (and their same-code parts on this sheet: the script opens one sheet), one
            // transaction; `library`: a SchLib, IntLib or DbLib searched first;
            // `preview`: only the change lists, nothing written; `skip`: the changes left as on the sheet.
            if step.action == "update-from-library", step.preview == true || step.skip != nil {
                let plan = try await opening.updateFromLibraryPlan(sheet: arguments.file.path, components: ids, libraries: step.library.map { [URL(filePath: $0)] } ?? [])
                guard step.preview != true else { changes += plan.parts; components += plan.components; continue }
                results += try await opening.updateFromLibrary(plan, skipping: (step.skip ?? [:]).mapValues { Set($0) }, as: lease); notes += plan.notes; continue
            }
            if step.action == "update-from-library" {
                let update = try await opening.updateFromLibrary(sheet: arguments.file.path, components: ids, libraries: step.library.map { [URL(filePath: $0)] } ?? [],
                                                                 base: current.token, as: lease)
                results += update.results; notes += update.notes; continue
            }
            func placed() throws -> SchematicEdit {
                guard let name = step.tool ?? step.record ?? (step.action == "wire" ? "wire" : nil), step.defaults == true || step.points?.isEmpty == false else { throw CommandError.invalidArgument("place needs record and points") }
                var points = try PlacementSnap.points(step.points ?? [], options: step.snap ?? step.grid.map { .init(grid: $0) })
                if step.defaults == true { points = PlacementSequence.defaultPoints(tool: try placementTool(name), at: points.first ?? .init(), grid: step.snap?.grid ?? step.grid ?? 1_000_000) }
                let parameters = try (step.parameters ?? []).map { pair -> (name: String, value: String) in
                    guard pair.count == 2 else { throw CommandError.invalidArgument("A parameter is a name and a value") }
                    return (pair[0], pair[1])
                }
                if let tool = try? placementTool(name), SheetPlacement.record(tool) != nil {
                    if tool == .bezier, step.smooth == true { points = try PlacementSequence.smoothBezier(points) }
                    let state = SheetPlacement.State(tool: tool, template: templates[tool], sheet: sheet, grid: step.snap?.grid ?? step.grid ?? 1_000_000,
                                                     fonts: step.fonts ?? templateFonts[tool] ?? [], entryOwners: ids.isEmpty ? nil : ids, owner: ids.first, text: step.text, file: step.file, parameterValues: parameters)
                    guard let placement = try SheetPlacement.placement(state, points), let command = placement.edits.first else { throw CommandError.invalidArgument("Nothing to place") }
                    if let node = placement.node, tool == .netLabel {
                        let remembered = try SheetPlacement.rememberedTemplate(node, tool: tool)
                        templates[tool] = SheetPlacement.nextTemplate(remembered, tool: tool)
                    }
                    return command
                }
                guard let record = SchematicRecord.allCases.first(where: { "\($0)" == name }) else { throw CommandError.invalidArgument("Unknown record \(name)") }
                // Non-tool child records (parameters and harness types) keep the explicit-owner API.
                let fragment = try Schematic.placing(record, through: points, text: step.text, file: step.file, parameters: parameters)
                guard let owner = ids.first else { return .insert(fragment) }
                var node = fragment.nodes[fragment.drawingOrder[0]]!; node.parent = owner
                return .add(node)
            }
            /// The symbol of `name` in the SchLib at `url` as the shared library session holds it (unsaved edits included).
            func symbol(_ name: String,in url: URL) async throws -> EditableLibraryItem {
                let owner = DocumentStore.Owner.make(),library = try await store.library(at:url,for:owner)
                let model = await library.current.document
                await store.releaseLibraryOwner(owner)
                guard let item = model.order.compactMap({ model.items[$0] }).first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }),item.schematic != nil else { throw CommandError.invalidArgument("No symbol \(name)") }
                return item
            }
            func part() async throws -> (edit: SchematicEdit, source: [String]) {
                guard step.points?.isEmpty == false else { throw CommandError.invalidArgument("place-part needs a point") }
                if let path = step.library,let name = step.symbol {
                    return (try .place(try await symbol(name,in:URL(filePath:path)),part:step.part ?? 1,at:.init(),library:URL(filePath:path).lastPathComponent,quarterTurns:step.quarterTurns ?? partTurns.turns,mirrored:step.flip ?? partTurns.mirrored), [DocumentStore.locator(path), name.lowercased()])
                }
                guard let path = step.catalog,let schema = step.schema,let table = step.table,let row = step.row,let root = step.root else { throw CommandError.invalidArgument("place-part needs library and symbol, or catalog, schema, table, row and root") }
                let catalog = try await CatalogSession.open(URL(filePath:path))
                if let dblib = step.dblib { try await DatabaseLibrary.validate(try await DatabaseLibrary.definition(at:URL(filePath:dblib)),session:catalog) }
                let inspection = try await catalog.inspect(.init(catalog:await catalog.summary().catalogID,schema:schema,table:table,row:row))
                if let reason = inspection.placementRefusal(library: URL(filePath: step.dblib ?? path).lastPathComponent) { throw CommandError.refused(reason: reason) }
                guard let reference = inspection.references.first(where: { $0.kind == .symbol }) else { throw CommandError.invalidArgument("The row names no symbol") }
                let resolution = try await CatalogReferenceResolver(root:URL(filePath:root)).resolve(reference)
                guard [.found,.foundByFallback].contains(resolution.status),let entry = resolution.candidates.first else { throw CommandError.invalidArgument("Symbol \(resolution.status.rawValue): \(resolution.diagnostics.joined(separator:"; "))") }
                let found: EditableLibraryItem
                if let embedded = entry.embeddedPath {
                    let s = try SchematicLibrary(data:IntegratedLibrary(contentsOf:entry.source).embeddedData(at:embedded)).symbol(named:entry.name,preservingRoot:true)
                    found = .init(name:s.name,storage:s.name,schematic:s.schematic,fonts:s.fonts,problems:s.problems.map(\.message))
                } else { found = try await symbol(entry.name,in:entry.source) }
                return (try .place(found,part:step.part ?? 1,at:.init(),library:URL(filePath:step.dblib ?? path).lastPathComponent,database:inspection,quarterTurns:step.quarterTurns ?? partTurns.turns,mirrored:step.flip ?? partTurns.mirrored), [DocumentStore.locator(entry.source.path), entry.embeddedPath ?? "", entry.name.lowercased()])
            }
            if ["placement-template", "turn-placement"].contains(step.action) {
                guard let name = step.tool ?? step.record else { throw CommandError.invalidArgument("Placement template needs tool") }
                let tool = try placementTool(name)
                if step.action == "placement-template" {
                    guard let value = step.value else { throw CommandError.invalidArgument("placement-template needs value") }
                    if let fonts = step.fonts { templateFonts[tool] = fonts }
                    else if let root = sheet.drawingOrder.first, case let .sheet(_, _, fonts)? = sheet.nodes[root]?.content { templateFonts[tool] = fonts }
                    else { templateFonts[tool] = [] }
                    templates[tool] = try SheetPlacement.rememberedTemplate(value, tool: tool)
                    if tool == .part { partNumber = nil }
                } else if tool == .part {
                    partTurns = SheetPlacement.partTurns(partTurns.turns, mirrored: partTurns.mirrored, quarterTurns: step.quarterTurns ?? 0, flip: step.flip ?? false)
                } else {
                    templates[tool] = try SheetPlacement.transformedTemplate(SheetPlacement.template(tool, remembered: templates[tool]), quarterTurns: (step.quarterTurns ?? 0) % 4, flip: step.flip ?? false)
                }
                continue
            }
            let command: SchematicEdit
            var additional: [SchematicEdit] = []
            switch step.action {
            case "arrange":
                guard let mode = step.mode else { throw CommandError.invalidArgument("arrange needs mode") }
                let context = try await opening.schematicContext(variant: nil, sheet: arguments.file.path)
                additional = try SheetInteraction.arrange(ids, in: sheet, mode: mode, grid: step.grid ?? 1_000_000, context: context, sourceName: arguments.file.lastPathComponent)
                command = additional.isEmpty ? .move(ids, dx: 0, dy: 0) : additional.removeFirst()
            case "properties":
                guard let fields = step.fields else { throw CommandError.invalidArgument("properties needs slots and fields") }
                var context = LibraryProperties.sheetContext(sheet, selected: ids.first, info: nil, context: LibraryProperties.context(.mil))
                context.locale = Locale(identifier: "en_US_POSIX"); context.editingComponent = true
                additional = try SheetInteraction.properties(ids, in: sheet, fields: fields.mapValues(\.text), context: context)
                command = additional.isEmpty ? .replace(ids[0], sheet.nodes[ids[0]]!) : additional.removeFirst()
            case "drag-handle":
                guard ids.count == 1, let node = sheet.nodes[ids[0]], let handle = step.handle, let end = step.points?.last else { throw CommandError.invalidArgument("drag-handle needs one slot, handle and points") }
                let edits = try SheetInteraction.drag(ids, from: step.points?.first ?? end, to: end, detached: step.detached ?? false, handle: (handle, node), in: sheet)
                additional = Array(edits.dropFirst())
                command = edits.first ?? .replace(ids[0], node)
            case "size": guard let size = step.size else { throw CommandError.invalidArgument("size needs size (A4, A3, Letter…)") }; command = .size(size, portrait: step.portrait ?? false)
            case "sheet-options":
                guard let options = step.options else { throw CommandError.invalidArgument("sheet-options needs options") }
                command = .sheetOptions(options)
            case "template": command = try step.file.map { try SchematicEdit.template(contentsOf: URL(filePath: $0), relativeTo: URL(filePath: path)) } ?? .template(nil)
            case "parameters":
                var values: [String:String] = [:]
                for pair in step.parameters ?? [] { guard pair.count == 2 else { throw CommandError.invalidArgument("parameters needs name/value pairs") }; values[pair[0]] = pair[1] }
                command = .parameters(values)
            case "image-file":
                guard let file = step.file, let slot = step.id ?? (ids.count == 1 ? ids[0].slot : nil),
                      let id = SchematicNodeID(sheet.document, slot) else { throw CommandError.invalidArgument("image-file needs id and file") }
                command = .replaceImage(id, try SheetImage(contentsOf: URL(filePath: file)))
            case "image":
                guard let file = step.file, let points = step.points else { throw CommandError.invalidArgument("image needs file and two points") }
                let image = try SheetImage(contentsOf: URL(filePath: file))
                let node = try image.placed(image.template(embedded: step.embedded ?? true, keepAspect: step.keepAspect ?? true), through: PlacementSnap.points(points, options: step.snap ?? step.grid.map { .init(grid: $0) }))
                command = .insert(image.fragment(node))
            case "place", "wire": command = try placed()
            case "place-part":
                let prepared = try await part()
                if let partSource, partSource != prepared.source { templates[.part] = nil; templateFonts[.part] = nil; partNumber = nil }
                partSource = prepared.source
                let at = try PlacementSnap.points(step.points ?? [], options: step.snap ?? step.grid.map { .init(grid: $0) })[0]
                let designator = templates[.part]
                let state = SheetPlacement.State(tool: .part, sheet: sheet, fonts: step.fonts ?? templateFonts[.part] ?? [], symbol: prepared.edit, designator: designator, text: step.text ?? partNumber)
                guard let placement = try SheetPlacement.placement(state, [at]), let edit = placement.edits.first else { throw CommandError.invalidArgument("Nothing to place") }
                command = edit
                if let node = placement.node, case let .text(text) = node.content, designator != nil || step.text != nil || partNumber != nil { partNumber = PlacementSequence.incremented(text) }
            case "add": guard let value = step.value else { throw CommandError.invalidArgument("add needs typed value") }; command = .add(value,fonts:step.fonts ?? [])
            case "convert":
                guard ids.count == 1, let node = sheet.nodes[ids[0]],
                      let record = SchematicRecord.allCases.first(where: { String(describing: $0) == step.record }) else { throw CommandError.invalidArgument("convert needs one slot and record case name") }
                command = .convert(ids[0], try node.converted(to: record, grid: conversionGrid(step.grid)), fonts: step.fonts ?? [])
            case "edit": guard let value = step.value,ids.count == 1 else { throw CommandError.invalidArgument("edit needs one slot and typed value") }; command = .replace(ids[0],try scriptNode(value, in: sheet),fonts:step.fonts ?? [])
            case "copy", "cut", "duplicate":
                let copied = try SchematicSelection(document: current.document, ids: ids)
                if step.action == "copy" { clipboard = copied; continue }
                if step.action == "cut" { clipboard = copied; command = .delete(ids) }
                else { guard let point = step.points?.first else { throw CommandError.invalidArgument("duplicate needs a point") }; command = try copied.placing(at: point, grid: step.grid ?? 1_000_000) }
            case "paste":
                guard let copied = clipboard, let point = step.points?.first else { throw CommandError.invalidArgument("paste needs a copied selection and a point") }
                command = try copied.placing(at: point, grid: step.grid ?? 1_000_000)
            case "delete": command = .delete(ids)
            case "remove": command = .remove(ids)
            case "move","drag":
                guard let dx = step.dx,let dy = step.dy else { throw CommandError.invalidArgument("\(step.action) needs dx/dy in exact ticks") }
                if let vertex = step.vertex {
                    guard step.action == "drag",ids.count == 1 else { throw CommandError.invalidArgument("vertex needs drag and one slot") }
                    command = .dragVertex(ids[0],vertex:vertex,dx:dx,dy:dy)
                } else { command = step.action == "move" ? .move(ids,dx:dx,dy:dy) : .drag(ids,dx:dx,dy:dy) }
            case "rotate": guard let turns = step.quarterTurns else { throw CommandError.invalidArgument("rotate needs quarterTurns") }; command = .rotate(ids,quarterTurns:turns,pivot:step.pivot ?? .init())
            case "mirror": command = .mirror(ids,axis:step.axis ?? 0)
            default: throw CommandError.invalidArgument("Unknown sheet script action: \(step.action)")
            }
            if let group = step.group {
                for edit in [command] + additional { staged = try edit.apply(to: staged ?? current.document); grouped.append(edit) }
                if index + 1 == steps.count || steps[index + 1].group != group {
                    results.append(try await session.apply(grouped, base: current.token, label: group, as: lease))
                    grouped = []; staged = nil
                }
            } else { results.append(try await session.apply([command] + additional,base:current.token,label:step.action,as:lease)) }
        }
        failedStep = steps.count
        if let output = arguments.options["--output"] { try await session.save(to:URL(filePath:output),as:lease); saved = true }
        let result = SheetScriptResult(transactions:results,handles:handles.isEmpty ? nil : handles,notes:notes.isEmpty ? nil : notes,changes:changes.isEmpty ? nil : changes,components:components.isEmpty ? nil : components,dirty:await session.state().dirty,output:arguments.options["--output"],saved:saved)
        try await session.releaseControl(lease); await opening.close()
        if arguments.json { print(try jsonLine(result)) } else { print("\(results.count) transactions; \(result.dirty ? "unsaved changes" : "clean")") }
    } catch {
        if let session = opened,let lease = control { try? await session.releaseControl(lease) }
        await project?.close()
        if arguments.json { print(try jsonLine(LibraryScriptFailure(failedStep:failedStep,transactions:results,saved:saved,error:String(describing:error)))) }
        throw error
    }
}

/// `annotate`: Tools > Annotate (editor-ux H4) over a project's sheets or a lone sheet; `--reset` renumbers every designator,
/// `--save` writes each changed sheet in place (else nothing is written).
func annotate(_ args: ArraySlice<String>) async throws {
    let arguments = parse(args, options: ["--order", "--sheet"], flags: ["--reset", "--reset-only", "--preview", "--save"])
    let order: AnnotationOrder
    if let value = arguments.options["--order"] {
        guard let chosen = AnnotationOrder(rawValue: value) else { throw CommandError.invalidArgument("Unknown annotation order: " + value) }
        order = chosen
    } else { order = .acrossThenDown }
    if arguments.flags.contains("--preview") && arguments.flags.contains("--save") { throw CommandError.invalidArgument("A preview cannot be saved") }
    struct Sheet: Encodable { let path: String; let changes: [String] }
    let store = DocumentStore()
    let project = arguments.file.pathExtension.lowercased() == "schdoc" ? try await ProjectSession.open(document:arguments.file,store:store) : try await ProjectSession.open(arguments.file,store:store)
    do {
        let plan = try await project.annotationPlan(reset: arguments.flags.contains("--reset"), resetOnly: arguments.flags.contains("--reset-only"), order: order, sheet: arguments.options["--sheet"])
        if arguments.flags.contains("--preview") {
            await project.close()
            if arguments.json { return print(try jsonLine(plan.changes)) }
            for change in plan.changes { print(URL(filePath: change.path).lastPathComponent + ": " + change.current + " -> " + change.proposed) }
            if plan.changes.isEmpty { print("Nothing to annotate") }
            return
        }
        let result = try await project.annotate(reset: arguments.flags.contains("--reset"), resetOnly: arguments.flags.contains("--reset-only"), order: order, sheet: arguments.options["--sheet"], accepting: plan)
        let sheets = result.sheets.map { Sheet(path:$0.path,changes:$0.changes) }
        if arguments.flags.contains("--save") { for sheet in sheets { try await project.sheetEditor(at:sheet.path).save() } }
        await project.close()
        if arguments.json { struct Result: Encodable { let sheets: [Sheet]; let refused: [Sheet]; let saved: Bool }; print(try jsonLine(Result(sheets:sheets,refused:result.refused.map { Sheet(path:$0.path,changes:[$0.reason]) },saved:arguments.flags.contains("--save")))); if !result.refused.isEmpty { exit(1) }; return }
        for sheet in sheets { print(URL(filePath:sheet.path).lastPathComponent + ": " + sheet.changes.joined(separator:", ")) }
        if !result.refused.isEmpty { FileHandle.standardError.write(Data((result.summary + "\n").utf8)); exit(1) }
        print(sheets.isEmpty ? "Nothing to annotate" : arguments.flags.contains("--save") ? "Saved" : "Not saved (--save writes the sheets)")
    } catch { await project.close(); throw error }
}

func libraryCreate(_ args: ArraySlice<String>) async throws {
    let arguments = parse(args)
    try await LibraryFile.create(at: arguments.file)
    if arguments.json { print(try jsonLine(["created": arguments.file.path])) }
    else { print("Created \(arguments.file.path)") }
}


func sheetCreate(_ args: ArraySlice<String>) async throws {
    let arguments = parse(args, options: ["--size", "--template"])
    let size: SchematicSheetSize
    if let value = arguments.options["--size"] {
        guard let found = SchematicSheetSize(rawValue: value) else { throw CommandError.invalidArgument("Unknown sheet size \(value)") }
        size = found
    } else { size = .a4 }
    try await SheetFile.create(at: arguments.file, size: size, template: arguments.options["--template"].map { URL(filePath: $0) })
    if arguments.json { print(try jsonLine(["created": arguments.file.path])) }
    else { print("Created \(arguments.file.path)") }
}
