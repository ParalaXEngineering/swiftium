import Foundation
import AltiumContainer
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived

/// A sheet's editing session (E2.1, editor-ux H2): the library session lifecycle (transactions, undo to clean, safe save and
/// close) over the sheet's original snapshot, saved by the preserving SchDoc writer. The store owns one per file
/// (`ProjectSession.sheetEditor(at:)`, a project sheet or a lone file); each commit publishes a version that every owner's
/// scenes and compiles follow.
public typealias SheetEditingSession = EditingSession<SchematicDocument>
public typealias SheetEditingState = EditingState<SchematicDocument>
extension SchematicDocument {
    public func owns(_ document: SchematicDocument) -> Bool { schematic.document == document.schematic.document }
    public func recoveryAssets(_ document: SchematicDocument) -> [String: Data] { document.schematic.imageAssets }
    public func recoveryArchive(_ data: Data, assets: [String: Data], url: URL) async throws -> (Self, Self) {
        var document = try Self(data: data, document: DocumentID(), sourceURL: url)
        document.schematic.imageAssets.merge(assets) { _, recovered in recovered }
        for name in assets.keys { document.schematic.imageProblems[name] = nil }
        _ = try await document.savedData(document)
        return (document, document)
    }
}
extension EditingState where Document == SchematicDocument {
    /// The sheet as this version has it (the app's editor reads no format types).
    public var sheet: Schematic { document.schematic }
    /// An ASCII sheet: the writer saves none, so it is not edited.
    public var isReadOnly: Bool { document.isASCII }
}

/// Sheet commands (E2.6, editor-ux H3). Each ends with Altium's wiring rules at the joints it touched (`normalizeWiring`):
/// T joints split the wire they meet and get a junction, as do pins on wires; collinear wires meeting alone merge. Buses and
/// signal harnesses alike, each with its own kind (harness T joints get no junction, as Altium's sheets have none).
public enum SchematicEdit: Command {
    public typealias Document = SchematicDocument
    /// A record's new typed fields and properties (property edit); a kind change is refused here, unsafe ownership by the writer.
    case replace(SchematicNodeID, SchematicNode, fonts: [SchematicFont] = [])
    /// Change a leaf graphics record within its family, retaining ownership, UNIQUEID and drawing order.
    case convert(SchematicNodeID, SchematicNode, fonts: [SchematicFont] = [])
    /// Replace the source while retaining geometry, options and drawing order.
    case replaceImage(SchematicNodeID, SheetImage)
    /// Sheet setup, template replacement and parameters share the normal undoable transaction path.
    case size(SchematicSheetSize, portrait: Bool = false)
    case sheetOptions(SchematicSheetOptions)
    case template(Schematic?, filename: String = "")
    case parameters([String: String])
    /// A new record with a new unique ID (`SchematicNode.altiumDefault`: wire, bus, bus entry, net label, power port, off-sheet
    /// connector, port, no-ERC, text, note, junction, signal harness, blanket, symbol graphics): last in the drawing order, or
    /// last of its owner's records (a sheet or harness entry, a harness type, a parameter). A junction placed by hand is locked
    /// (kept when no joint needs it). A part comes from a library (`place`).
    case add(SchematicNode, fonts: [SchematicFont] = [])
    /// Records of another sheet or a library with their owners (`Schematic.placing`: a sheet symbol, harness connector or
    /// directive with what it owns; `place`: a part), last in the drawing order under the sheet; each gets a new unique ID
    /// (when it had one, its roots always). `fonts`: the table the records' font IDs index (a library's); each font joins the
    /// sheet's table unless it has it.
    case insert(Schematic, fonts: [SchematicFont] = [])
    /// Update from Library (PF5, `ProjectSession.updateFromLibrary`): the part record keeps its slot, unique ID, designator, place,
    /// orientation, part and lock flags; its graphics, pins and models come from `choice` (`Schematic.updatedPart`); `skipping`: the
    /// `LibraryUpdateChange` ids that keep the sheet's value.
    case updatePart(SchematicNodeID, PlacingPart, skipping: Set<String> = [])
    /// Records with everything they own. Alone, a part's designator and parameters and a sheet symbol's name texts move, and its
    /// entries slide along its edges (`Schematic.movedEntry`); its pins and graphics move with it (Altium's locked primitives).
    case move([SchematicNodeID], dx: Int64, dy: Int64)
    /// Quarter turns counterclockwise about `pivot`.
    case rotate([SchematicNodeID], quarterTurns: Int, pivot: SchematicPoint)
    /// Across the vertical line `x = axis` (Altium X; Y is this and two quarter turns).
    case mirror([SchematicNodeID], axis: Int64)
    /// Records with everything they own; alone, owned parameters hide and sheet/harness entries go.
    case delete([SchematicNodeID])
    /// Permanently remove records with everything they own, including owned parameters removed in Properties or Parameter Manager.
    case remove([SchematicNodeID])
    /// A move keeping wires connected (editor-ux G3 engine, 90 degrees): wire ends on the moved pins, power ports, ports, sheet
    /// and harness entries, harness connectors and bus entries follow, and the wires they belong to keep their directions; moved
    /// wires drag the wires joined to them, and net labels on reshaped wires go along. A moved anchor leaving a staying one (pin
    /// on pin) gets a wire back to it (a signal harness on a harness connector). Refused when the result would lose a connection
    /// the compile sees (I3, `SheetDrag`). The ⌥-drag that breaks connections is `move`.
    case drag([SchematicNodeID], dx: Int64, dy: Int64)
    /// The same command using the graph and original connectivity prepared by the canvas gesture; a different base is refused.
    case preparedDrag(SheetDrag, dx: Int64, dy: Int64)
    /// A wire's, bus's or signal harness's vertex handle dragged keeping connections (editor-ux G3 corner drag, 90 degrees): the lines meeting
    /// there keep their angles; an end on a pin, port, sheet entry or partway along another line drags its segment across
    /// itself; a free end moves alone. The ⌥ reshape is `replace`.
    case dragVertex(SchematicNodeID, vertex: Int, dx: Int64, dy: Int64)

    public func apply(to document: SchematicDocument) throws(CommandError) -> SchematicDocument {
        var result = document
        result.schematic = try apply(to: document.schematic)
        return result
    }

    /// The command on a sheet alone (an editor's preview).
    public func apply(to before: Schematic) throws(CommandError) -> Schematic {
        return try apply(to: before, preview: nil).sheet
    }

    func apply(to before: Schematic, preview: SheetPreview?, insertions: SheetWireInsertions? = nil) throws(CommandError) -> (sheet: Schematic, touched: Set<SchematicNodeID>) {
        var sheet = before, touched: Set<SchematicNodeID>? = nil
        switch self {
        case let .size(size, portrait):
            try sheet.setSheetOptions(.init(size: size, portrait: portrait, useCustomSheet: false))
        case let .sheetOptions(options): try sheet.setSheetOptions(options)
        case let .template(template, filename): try sheet.applyTemplate(template, filename: filename)
        case let .parameters(values): try sheet.setSheetParameters(values)
        case let .replaceImage(id, image):
            try sheet.replaceImage(id, with: image)
            return (sheet, [id])
        case .convert(let id, var node, let fonts):
            try sheet.remapFonts(&node, from: fonts)
            let added = try sheet.convert(id, to: node)
            return (sheet, [id, added])
        case .replace(let id, var node, let fonts):
            guard let original = sheet.nodes[id] else { throw .invalidArgument("Missing schematic node") }
            guard original.recordKind == node.recordKind else { throw .refused(reason: "Replace cannot change a record kind; use convert") }
            try sheet.remapFonts(&node, from: fonts)
            // A blanket's LOCATION and CORNER are its vertices' bounds, whatever edited them.
            if node.record == .blanket { node.fitBlanketBounds() }
            try sheet.retainImageBytes(from: original, for: &node)
            try sheet.nodes.update(id, to: node); touched = [id]
            var appearance = original
            appearance.color = node.color; appearance.areaColor = node.areaColor
            appearance.lineWidth = node.lineWidth; appearance.lineStyle = node.lineStyle; appearance.font = node.font
            if original.record == .junction {
                appearance.content = node.content; appearance.properties["LOCKED"] = node.properties["LOCKED"]
            }
            // Appearance alone must not split, merge or renumber existing wiring.
            if appearance == node { return (sheet, [id]) }
        case .add(var node, let fonts):
            try sheet.remapFonts(&node, from: fonts)
            try sheet.add(node, preview: preview); touched = []
        case let .insert(fragment, fonts):
            guard fragment.drawingOrder.allSatisfy({ id in fragment.nodes[id]?.record != .image || fragment.imageAssets[fragment.nodes[id]?.properties["FILENAME"] ?? ""] != nil }) else { throw .refused(reason: "Copied image bytes are unavailable") }
            try sheet.insert(fragment, fonts: fonts, preview: preview); touched = []
        case let .updatePart(id, choice, skip): try sheet.updatePart(id, from: choice, skipping: skip)
        case let .move(ids, dx, dy): try sheet.transform(ids, .move(dx: dx, dy: dy))
        case let .rotate(ids, turns, pivot):
            guard (-3...3).contains(turns) else { throw .invalidArgument("Quarter turns must be -3...3") }
            try sheet.transform(ids, .rotate(quarterTurns: turns, pivot: pivot))
        case let .mirror(ids, axis): try sheet.transform(ids, .mirror(axis: axis))
        case let .delete(ids), let .remove(ids):
            var gone = Set(try sheet.selection(ids, deleting: true))
            let selected = Set(ids)
            if case .delete = self {
                for id in selected {
                    var node = sheet.nodes[id]!
                    if node.record == .parameter, sheet.ownedAlone(node, selected: selected) {
                        node.hidden = true; try sheet.nodes.update(id, to: node); gone.remove(id)
                    }
                }
            }
            for id in gone { try sheet.nodes.remove(id); sheet.copiedRecords[id] = nil }
            sheet.drawingOrder.removeAll { gone.contains($0) }
        // A drag applies its own wiring rules (`SheetDrag`), as its preview steps do, and keeps every connection (I3).
        case let .drag(ids, dx, dy):
            guard let steps = try before.dragSteps(ids, by: .init(x: dx, y: dy)) else { try sheet.transform(ids, .move(dx: dx, dy: dy)); break }
            // Lone entries each drag by their own slide, after the rest (`dragSteps`), each step checked on the one before.
            var changed = Set<SchematicNodeID>()
            for (ids, by) in steps where by != .init() {
                let drag = try SheetDrag(sheet, ids), step = try drag.apply(to: sheet, by: by)
                sheet = try drag.kept(step.sheet, from: sheet); changed.formUnion(step.touched)
            }
            return (sheet, changed)
        case let .preparedDrag(drag, dx, dy):
            guard before.nodes.sharesContent(with: drag.objects.sheet.nodes), before.drawingOrder == drag.objects.sheet.drawingOrder else {
                throw .refused(reason: "The sheet changed since this drag was prepared")
            }
            let step = try drag.apply(to: before, by: .init(x: dx, y: dy))
            return (try drag.kept(step.sheet, from: before), step.touched)
        case let .dragVertex(id, vertex, dx, dy):
            let drag = try SheetDrag(before, [id], vertex: vertex), step = try drag.apply(to: before, by: .init(x: dx, y: dy))
            return (try drag.kept(step.sheet, from: before), step.touched)
        }
        if let preview {
            if touched == nil {
                // ponytail: sheet setup and detached transforms keep the page diff; optimize if they become pointer hotspots.
                let changes = before.changes(to: sheet)
                touched = Set((changes.added + changes.removed + changes.changed).compactMap { SchematicNodeID(before.document, $0.slot) })
            } else if sheet.nodes.slotCount > before.nodes.slotCount {
                touched!.formUnion((before.nodes.slotCount..<sheet.nodes.slotCount).compactMap { SchematicNodeID(sheet.document, UInt32($0)) })
                // An inserted symbol can append fonts to the sheet record.
                if let root = sheet.drawingOrder.first, before.nodes[root] != sheet.nodes[root] { touched!.insert(root) }
            }
            var ids: Set<String>? = preview.uniqueIDs
            try sheet.normalizeWiring(comparedTo: before, touched: &touched!, wiring: preview.wiring, used: &ids, insertions: insertions)
        } else {
            try sheet.normalizeWiring(comparedTo: before)
        }
        return (sheet, touched ?? [])
    }
}

extension SchematicEdit {
    /// Altium's Place Part (editor-ux H3): `item`'s symbol (a SchLib item, its component record first, coordinates from the
    /// symbol origin) at `location` showing `part`, with every record it owns (all parts' pins and graphics, the implementation
    /// list: footprint and model links) and its fonts, its designator ending in `?` (annotation numbers it, H4), `library` (the
    /// file it comes from) as its source library and new unique IDs. `database`: the DbLib or catalog row placed through that
    /// symbol: its key as the design item ID, its table, its `[Description]`, its other mapped fields as parameters (hidden
    /// unless mapped `VisibleOnAdd`; a parameter of the symbol takes the value; an empty value adds none), a Comment left empty or
    /// `*` set to the library reference, and its footprints in place of the symbol's.
    /// Refused: a symbol whose decoding kept bytes it could not read (a sheet cannot carry them) or an image without its payload.
    /// `keepEmpty`: new parameters keep an empty mapped field (Update From Libraries; Place Part skips them).
    /// `quarterTurns` and `mirrored` (X, first): the part as Space and X turned it while placing (editor-ux H6).
    public static func place(_ item: EditableLibraryItem, part: Int = 1, at location: SchematicPoint, library: String, database: CatalogInspection? = nil,
                             quarterTurns: Int = 0, mirrored: Bool = false, keepEmpty: Bool = false) throws(CommandError) -> SchematicEdit {
        if let reason = database?.placementRefusal(library: library) { throw .refused(reason: reason) }
        guard var s = item.schematic else { throw .invalidArgument("\(item.name) is not a symbol") }
        // Rows added here take no slots of the library's own table (each preview of a placement calls this).
        s.nodes = s.nodes.forked()
        guard item.problems.isEmpty else { throw .refused(reason: "\(item.name) holds data Swiftium cannot carry to a sheet: \(item.problems[0])") }
        guard let root = s.drawingOrder.first, var component = s.nodes[root], case let .component(_, _, reference) = component.content else { throw .invalidArgument("A symbol starts with its component record") }
        let parts = max(1, Int(component.properties["PARTCOUNT"] ?? "") ?? 2) - 1
        guard (1...max(1, parts)).contains(part) else { throw .invalidArgument("The symbol has \(max(1, parts)) parts") }
        // A SchLib symbol's records are drawn from its origin; the component's own stored location is unused.
        guard s.drawingOrder.allSatisfy({ id in s.nodes[id]?.record != .image || s.imageAssets[s.nodes[id]?.properties["FILENAME"] ?? ""] != nil }) else { throw .refused(reason: "Symbol image bytes are unavailable") }
        component.content = .component(currentPart: part, displayMode: 0, reference: reference); component.location = .init()
        component.properties["SOURCELIBRARYNAME"] = library
        if (component.properties["DESIGNITEMID"] ?? "").isEmpty { component.properties["DESIGNITEMID"] = reference }
        func children(_ owner: SchematicNodeID, _ record: SchematicRecord) -> [SchematicNodeID] { s.drawingOrder.filter { s.nodes[$0]?.parent == owner && s.nodes[$0]?.record == record } }
        /// Last among its siblings (`insert` keeps each subtree whole).
        func append(_ node: SchematicNode, under owner: SchematicNodeID) -> SchematicNodeID {
            var node = node; node.parent = owner
            let id = s.nodes.append(node); s.drawingOrder.append(id); return id
        }
        // `U1`, `U?` and `U` all place as `U?`.
        if let id = children(root, .designator).first, var designator = s.nodes[id], case let .text(text) = designator.content {
            var prefix = Substring(text); while let last = prefix.last, last.isNumber || last == "?" { prefix.removeLast() }
            designator.content = .text(prefix + "?"); try s.nodes.update(id, to: designator)
        } else {
            var designator = SchematicNode.altiumDefault(.designator); designator.content = .text("?"); _ = append(designator, under: root)
        }
        if let row = database {
            let keys = row.mapped.filter(\.isKey).map(\.value)
            component.properties["DATABASETABLENAME"] = row.record.key.table; component.properties["DESIGNITEMID"] = keys[0].display
            // ponytail: of the reserved `[...]` fields only `[Description]`; symbol and footprint ones arrive as `references`.
            if let description = row.mapped.first(where: { $0.parameter.caseInsensitiveCompare("[Description]") == .orderedSame && $0.value != .null }) {
                component.properties["COMPONENTDESCRIPTION"] = description.value.display
            }
            // ponytail: approximates Altium (its own rule not observed): a new visible parameter goes one text line under the lowest
            // visible designator or Comment (their justification, orientation and font), else right of the body's top; several stack.
            var lowest = s.drawingOrder.compactMap { id in s.nodes[id].flatMap { n in
                n.parent == root && !n.hidden && (n.record == .designator || (n.record == .parameter && n.properties["NAME"]?.caseInsensitiveCompare("Comment") == .orderedSame)) ? n : nil
            } }.min { $0.location.y < $1.location.y }
            var body: (right: Int64, top: Int64)? // the first text's line top sits at `top`
            if lowest == nil {
                var points: [SchematicPoint] = []
                for id in s.drawingOrder { if let n = s.nodes[id], n.parent == root {
                    switch n.content {
                    case let .rectangle(corner): points += [n.location, corner]
                    case let .path(path, _): points += path
                    case let .ellipse(rx, ry): points += [.init(x: n.location.x + rx, y: n.location.y + ry)]
                    case .pin: points.append(n.location)
                    default: break
                    }
                } }
                body = (points.map(\.x).max() ?? 0, points.map(\.y).max() ?? 0)
            }
            for field in row.mapped where !field.parameter.hasPrefix("[") && (keepEmpty || field.value != .null) {
                let text = field.value == .null ? "" : field.value.display // NULL clears like "" (B1850)
                let visible = field.options.contains { $0.count == 2 && $0[0].caseInsensitiveCompare("VisibleOnAdd") == .orderedSame && $0[1].caseInsensitiveCompare("True") == .orderedSame }
                // A symbol's parameter keeps its visibility unless the field is mapped `VisibleOnAdd`.
                if let id = children(root, .parameter).first(where: { s.nodes[$0]?.properties["NAME"]?.caseInsensitiveCompare(field.parameter) == .orderedSame }) {
                    var p = s.nodes[id]!; p.content = .text(text); p.properties["TEXT"] = text; p.hidden = p.hidden && !visible
                    try s.nodes.update(id, to: p); continue
                }
                // B1810: a new parameter needs a value (Altium adds none for an empty field; SQL Server returns "" rather than NULL).
                // `keepEmpty` (Update From Libraries, B1850): the emptied field stays, so the update lists and applies "old -> none".
                guard keepEmpty || !text.isEmpty else { continue }
                // `TEXT` set too (`SchematicObjects` reads one without it as none, as before a save).
                var p = SchematicNode.altiumDefault(.parameter); p.content = .text(text); p.properties["TEXT"] = text; p.properties["NAME"] = field.parameter
                p.hidden = !visible
                if visible {
                    if let below = lowest { p.orientation = below.orientation; p.justification = below.justification; p.font = below.font; p.location = below.location }
                    else if let body { p.location = .init(x: body.right + 100_000, y: body.top + (item.fonts.first.map { Int64($0.size * 100_000) } ?? 1_000_000)) }
                    let size = item.fonts.indices.contains(p.font - 1) ? item.fonts[p.font - 1].size : 10
                    // The text's own down: (0,-1) turned by its orientation (quarter turns counter-clockwise).
                    let step = Int64(size * 100_000), down = [(0, -1), (1, 0), (0, 1), (-1, 0)][((p.orientation % 4) + 4) % 4]
                    p.location.x += Int64(down.0) * step; p.location.y += Int64(down.1) * step
                    lowest = p
                }
                _ = append(p, under: root)
            }
            // B1810: a Comment left empty or `*` takes the library reference, as Altium places a database row.
            if let id = children(root, .parameter).first(where: { s.nodes[$0]?.properties["NAME"]?.caseInsensitiveCompare("Comment") == .orderedSame }),
               var comment = s.nodes[id], case let .text(text) = comment.content, text.isEmpty || text == "*" {
                comment.content = .text(reference); comment.properties["TEXT"] = reference; try s.nodes.update(id, to: comment)
            }
            // Every footprint association must read (editor-ux I4): an ambiguous or unreadable one refuses the row rather than
            // place the part with some of its models; an empty item (an optional column left empty) is none; a path may be unmapped.
            let associations = row.references.filter { $0.kind == .footprint }
            if let bad = row.diagnostics.first(where: { $0.hasPrefix("Unsupported footprint association") }) ?? associations.flatMap(\.diagnostics).first(where: { $0 != "Missing path mapping" }) {
                throw .refused(reason: "The row's footprints cannot be read: \(bad)")
            }
            let footprints = associations.filter { !($0.item ?? "").isEmpty }
            if !associations.isEmpty {
                // The symbol's footprints go with their map and parameter records, also for a row whose footprints are all empty.
                for list in children(root, .implementationList) { for model in children(list, .implementation) where s.nodes[model]?.properties["MODELTYPE"]?.uppercased() == "PCBLIB" {
                    var gone: Set<SchematicNodeID> = [model], grew = true
                    while grew { let more = Set(s.drawingOrder.filter { s.nodes[$0]?.parent.map(gone.contains) == true }); grew = !more.isSubset(of: gone); gone.formUnion(more) }
                    for id in gone { try s.nodes.remove(id) }
                    s.drawingOrder.removeAll { gone.contains($0) }
                } }
                for (n, footprint) in footprints.enumerated() {
                    let list = children(root, .implementationList).first ?? append(SchematicNode(recordKind: SchematicRecord.implementationList.rawValue, content: .container), under: root)
                    var model = SchematicNode(recordKind: SchematicRecord.implementation.rawValue, content: .container, properties: [
                        "MODELNAME": footprint.item!, "MODELTYPE": "PCBLIB", "DATAFILECOUNT": "1", "MODELDATAFILEENTITY0": footprint.item!, "MODELDATAFILEKIND0": "PCBLib",
                        "USECOMPONENTLIBRARY": "T", "DATALINKSLOCKED": "T", "DATABASEDATALINKSLOCKED": "T", "UNIQUEID": ""])   // a new one on insert
                    if n == 0 { model.properties["ISCURRENT"] = "T" }
                    if let path = footprint.path, !path.isEmpty {
                        model.properties["MODELDATAFILE0"] = path
                        // Native explicit-path links omit the own-library and locked-link flags.
                        for key in ["USECOMPONENTLIBRARY", "DATALINKSLOCKED", "DATABASEDATALINKSLOCKED"] { model.properties[key] = nil }
                    }
                    let id = append(model, under: list)
                    for kind in [SchematicRecord.mapDefinerList, .implementationParameters] { _ = append(SchematicNode(recordKind: kind.rawValue, content: .container), under: id) }
                }
            }
        }
        try s.nodes.update(root, to: component)
        // A binary pin's strings keep real pipes (SWAPIDPART `|&|`), as may a row's value; a text record escapes them as
        // `¦`, in the typed strings the writer stores too.
        func escaped(_ text: String) -> String { text.replacingOccurrences(of: "|", with: "¦") }
        for id in s.nodes.ids {
            var node = s.nodes[id]!; node.properties = node.properties.mapValues(escaped)
            switch node.content {
            case let .text(t): node.content = .text(escaped(t))
            case let .pin(length, c, name, number): node.content = .pin(length: length, conglomerate: c, name: escaped(name), designator: escaped(number))
            case let .component(p, m, r): node.content = .component(currentPart: p, displayMode: m, reference: escaped(r))
            default: break
            }
            if node != s.nodes[id]! { try s.nodes.update(id, to: node) }
        }
        // X then Space as Altium stores it (B1813): turned first (a mirrored part's turns count back), then mirrored, so the texts
        // take Altium's orientation and justification and the record its `ORIENTATION`.
        let turns = ((mirrored ? -quarterTurns : quarterTurns) % 4 + 4) % 4
        if turns != 0 { try s.transform([root], .rotate(quarterTurns: turns, pivot: .init())) }
        if mirrored { try s.transform([root], .mirror(axis: 0)) }
        try s.transform([root], .move(dx: location.x, dy: location.y))
        return .insert(s, fonts: item.fonts)
    }

    /// Tools > Annotate (editor-ux H4): designators ending in `?` (with `reset`, every designator, as Altium's Reset Schematic
    /// Designators then Annotate) get the lowest free number of their prefix, parts in position order over `sheets` (top to
    /// bottom, then left to right on each sheet, sheet after sheet). The parts of a multi-part component (same prefix and
    /// library reference, comment and unit count) complete an existing package before allocating another. Locked designators
    /// and their numbered packages stay unchanged, including during reset. Reset keeps numbered packages together and refuses
    /// a repeated unit. Per sheet, its designator edits (none: unchanged).
    public static func annotate(_ sheets: [Schematic], reset: Bool = false, order: AnnotationOrder = .acrossThenDown, only selected: Set<Int>? = nil) throws(CommandError) -> [[SchematicEdit]] {
        try checkAnnotationScope(sheets, reset: reset, order: order, only: selected)
        let locked = try lockedAnnotationParts(sheets)
        var used: [String: Set<Int>] = [:], next: [String: Int] = [:]
        var open: [String: [(key: String, reference: String, parts: Set<Int>)]] = [:], assigned: [String: String] = [:]
        var todo: [(sheet: Int, at: SchematicPoint, id: SchematicNodeID, node: SchematicNode, prefix: String, package: String?, group: String?, part: Int)] = []
        var kept: [String: Set<Int>] = [:], ambiguous: Set<String> = []
        for (s, sheet) in sheets.enumerated() {
            let objects = SchematicObjects(sheet)
            for id in sheet.nodes.ids {
                guard let part = objects.component(id), !part.isGraphical,
                      let d = objects.children(of: id).first(where: { sheet.nodes[$0]?.record == .designator }), let node = sheet.nodes[d], case let .text(text) = node.content else { continue }
                var prefix = Substring(text); while let last = prefix.last, last.isNumber || last == "?" { prefix.removeLast() }
                // Altium's default strict package matches: library reference and comment, with equal unit counts.
                let package = part.partCount > 1 ? String(prefix) + "|" + part.libraryReference + "|" + part.comment + "|" + String(part.partCount) : nil
                let number = text.dropFirst(prefix.count)
                let group = package.flatMap { _ in Int(number) == nil ? nil : String(prefix) + "|" + number }
                if let package, let group {
                    if let index = open[package]?.firstIndex(where: { $0.key == group }) {
                        if !open[package]![index].parts.insert(part.currentPart).inserted { ambiguous.insert(group) }
                    }
                    else { open[package, default: []].append((group, text, [part.currentPart])) }
                }
                if reset, selected == nil || selected!.contains(s), let group {
                    guard kept[group, default: []].insert(part.currentPart).inserted else { throw .refused(reason: "\(text) has part \(part.currentPart) twice: its packages cannot be kept") }
                }
                if !locked.contains(id), (selected == nil || selected!.contains(s)) && (reset || text.hasSuffix("?")) {
                    todo.append((s, sheet.nodes[id]!.location, d, node, String(prefix), package, group, part.currentPart))
                } else if let n = Int(number) {
                    used[String(prefix), default: []].insert(n)
                    if let group { assigned[group] = text }
                }
            }
        }
        for key in open.keys { open[key]!.sort { $0.reference.localizedStandardCompare($1.reference) == .orderedAscending } }
        todo.sort { a, b in
            if a.sheet != b.sheet { return a.sheet < b.sheet }
            if a.at != b.at { return order.precedes(a.at, b.at) }
            return a.id.slot < b.id.slot
        }
        var edits = sheets.map { _ in [SchematicEdit]() }
        for t in todo {
            var group = t.group
            if let package = t.package, group == nil {
                if let index = open[package]?.firstIndex(where: { !ambiguous.contains($0.key) && !$0.parts.contains(t.part) }) {
                    group = open[package]![index].key; open[package]![index].parts.insert(t.part)
                } else {
                    group = package + "|new\(t.sheet):\(t.id.slot)"
                    open[package, default: []].append((group!, "", [t.part]))
                }
            }
            let reference: String
            if let group, let existing = assigned[group] { reference = existing }
            else {
                var n = next[t.prefix] ?? 1; while used[t.prefix]?.contains(n) == true { n += 1 }
                reference = t.prefix + String(n); next[t.prefix] = n + 1; used[t.prefix, default: []].insert(n)
                if let group { assigned[group] = reference }
            }
            var node = t.node; node.content = .text(reference)
            if node != t.node { edits[t.sheet].append(.replace(t.id, node)) }
        }
        return edits
    }
}

extension Schematic {
    /// Owned anywhere below a part, sheet symbol or harness connector, without a selected ancestor.
    func ownedAlone(_ node: SchematicNode, selected: Set<SchematicNodeID>) -> Bool {
        var owner = node.parent, ownerSelected = false, owned = false
        while let o = owner, !ownerSelected {
            ownerSelected = selected.contains(o); owned = owned || nodes[o]?.record.map([.component, .sheetSymbol, .harnessConnector].contains) == true
            owner = nodes[o]?.parent
        }
        return owned && !ownerSelected
    }

    /// `ids` with everything they own, each once; for a move without a part's model records (no geometry); a pin carries
    /// its parameters (drawn). Refused: the sheet record, and an owned record that does not go alone (`SchematicEdit`).
    func selection(_ ids: [SchematicNodeID], deleting: Bool) throws(CommandError) -> [SchematicNodeID] {
        guard !ids.isEmpty else { throw .invalidArgument("Nothing selected") }
        var children: [SchematicNodeID: [SchematicNodeID]] = [:]
        for id in nodes.ids { if let parent = nodes[id]!.parent { children[parent, default: []].append(id) } }
        let selected = Set(ids)
        let alone: Set<SchematicRecord> = deleting ? [.parameter, .sheetEntry, .harnessEntry] : [.designator, .parameter, .sheetName, .sheetFileName, .harnessType, .sheetEntry, .harnessEntry]
        var result: [SchematicNodeID] = [], seen: Set<SchematicNodeID> = []
        for id in ids {
            guard let node = nodes[id] else { throw .invalidArgument("Missing record") }
            guard node.record != .sheet else { throw .refused(reason: "The sheet record cannot be moved or deleted") }
            if ownedAlone(node, selected: selected), !(node.record.map(alone.contains) ?? false) {
                throw .refused(reason: deleting ? "This record is deleted with its owner" : "This record moves with its owner")
            }
            var stack = [id]
            while let next = stack.popLast() {
                guard seen.insert(next).inserted else { continue }
                let record = nodes[next]?.record
                if !deleting, record == .implementationList { continue }
                result.append(next)
                stack += children[next] ?? []
            }
        }
        return result
    }

    mutating func transform(_ ids: [SchematicNodeID], _ t: SchematicTransform) throws(CommandError) {
        let selected = Set(ids)
        for id in try selection(ids, deleting: false) {
            var node = nodes[id]!
            if case let .move(dx, dy) = t, let entry = try movedEntry(id, node, selected: selected, by: .init(x: dx, y: dy)) { node = entry } else { try node.transform(t) }
            try nodes.update(id, to: node)
        }
    }

    static let entries: Set<SchematicRecord> = [.sheetEntry, .harnessEntry]

    /// A sheet or harness entry moved by `d` without its sheet symbol (DF-135): on the symbol's edge nearest its moved point (`place(on:at:)`,
    /// Altium's `SIDE` and `DISTANCEFROMTOP`), so it slides along its side or turns onto another, clamped to the side's length.
    /// A copied one (no owner, `SchematicSelection`) carries its point as its location until pasted (`insert`). Nil: neither.
    func movedEntry(_ id: SchematicNodeID, _ node: SchematicNode, selected: Set<SchematicNodeID>, by d: SchematicPoint) throws(CommandError) -> SchematicNode? {
        guard node.record.map(Self.entries.contains) == true else { return nil }
        func moved(_ p: SchematicPoint) throws(CommandError) -> SchematicPoint {
            let x = p.x.addingReportingOverflow(d.x), y = p.y.addingReportingOverflow(d.y)
            guard !x.overflow, !y.overflow else { throw .invalidArgument("Coordinate overflow") }
            return .init(x: x.partialValue, y: y.partialValue)
        }
        var node = node
        guard let owner = node.parent else { node.location = try moved(node.location); return node }
        guard !selected.contains(owner), let box = nodes[owner], let entry = SchematicEntry(id, node, on: box) else { return nil }
        try node.place(on: box, at: try moved(entry.location))
        return node
    }

    /// A drag of `ids` by `d` as `SheetDrag` steps of one offset each, in order: the records that are not lone sheet or harness
    /// entries by `d` (if any), then each lone entry (`movedEntry`) by how far its point slides along its symbol's edges, which
    /// its wires follow (a wire from a moved record stretches from the staying entry first, then follows its slide). Nil: an
    /// entry off a readable symbol (moved apart, `SchematicEdit.move`).
    func dragSteps(_ ids: [SchematicNodeID], by d: SchematicPoint) throws(CommandError) -> [(ids: [SchematicNodeID], by: SchematicPoint)]? {
        let selected = Set(ids)
        func lone(_ id: SchematicNodeID) -> Bool { nodes[id].map { $0.record.map(Self.entries.contains) == true && $0.parent.map { !selected.contains($0) } == true } == true }
        let rest = ids.filter { !lone($0) }
        var steps: [(ids: [SchematicNodeID], by: SchematicPoint)] = rest.isEmpty ? [] : [(rest, d)]
        for id in ids where lone(id) {
            guard let node = nodes[id], let box = node.parent.flatMap({ nodes[$0] }), let from = SchematicEntry(id, node, on: box),
                  let moved = try movedEntry(id, node, selected: selected, by: d), let to = SchematicEntry(id, moved, on: box) else { return nil }
            steps.append(([id], .init(x: to.location.x &- from.location.x, y: to.location.y &- from.location.y)))
        }
        return steps
    }

    mutating func add(_ node: SchematicNode, preview: SheetPreview? = nil) throws(CommandError) {
        guard node.record != .component else { throw .refused(reason: "A part is placed from a library with its symbol") }
        var fragment = Schematic(), single = node
        single.parent = nil; fragment.drawingOrder = [fragment.nodes.append(single)]
        try insert(fragment, under: node.parent, preview: preview)
    }

    mutating func remapFonts(_ node: inout SchematicNode, from source: [SchematicFont]) throws(CommandError) {
        guard !source.isEmpty else { return }
        guard let id = drawingOrder.first, var root = nodes[id], case let .sheet(w,h,fonts) = root.content else { throw .invalidArgument("Missing sheet record") }
        var table = fonts
        try node.remapFonts(from: source, into: &table)
        if table != fonts {
            root.content = .sheet(width: w, height: h, fonts: table)
            try nodes.update(id, to: root)
        }
    }
    /// `fragment`'s records, owners first and each subtree whole, its roots under `owner` (default the sheet): after the
    /// owner's records, or last (`end(for:)`). Its font IDs index `fonts` when given (`SchematicEdit.insert`).
    mutating func insert(_ fragment: Schematic, under owner: SchematicNodeID? = nil, fonts: [SchematicFont] = [], preview: SheetPreview? = nil) throws(CommandError) {
        // A copied sheet entry without its symbol (its point as its location, `movedEntry`) goes on the last drawn sheet symbol
        // at that point, within 100 mil of its outline (`SheetPlacement.entryOwner`), on its nearest edge; the rest goes on.
        var fragment = fragment
        if owner == nil, fragment.drawingOrder.contains(where: { fragment.nodes[$0]?.record.map(Self.entries.contains) == true && fragment.nodes[$0]?.parent == nil }) {
            fragment.nodes = fragment.nodes.forked()
            for id in fragment.drawingOrder {
                guard var node = fragment.nodes[id], let record = node.record, Self.entries.contains(record), node.parent == nil else { continue }
                guard let box = SheetPlacement.entryOwner(record, at: node.location, in: self, grid: 1_000_000) else { throw .refused(reason: record == .sheetEntry ? "Paste a sheet entry on a sheet symbol" : "Paste a harness entry on a harness connector") }
                let at = node.location; node.location = .init(); try node.place(on: nodes[box]!, at: at)
                var one = Schematic(); let added = one.nodes.append(node); one.drawingOrder = [added]; one.copiedRecords[added] = fragment.copiedRecords[id]
                try insert(one, under: box, fonts: fonts, preview: preview)
                try fragment.nodes.remove(id); fragment.copiedRecords[id] = nil
            }
            fragment.drawingOrder.removeAll { !fragment.nodes.contains($0) }
            if fragment.drawingOrder.isEmpty { return }
        }
        guard let sheetRecord = drawingOrder.first, let owner = owner ?? drawingOrder.first, let ownerKind = nodes[owner]?.record else { throw .invalidArgument("Missing owner") }
        fragment = try separatingImageNames(in: fragment)
        try importImages(from: fragment)
        let order = fragment.drawingOrder, ordered = Set(fragment.drawingOrder)
        guard !order.isEmpty, ordered == Set(fragment.nodes.ids), ordered.count == order.count else { throw .invalidArgument("Incomplete records to insert") }
        var children: [SchematicNodeID: [SchematicNodeID]] = [:], roots: [SchematicNodeID] = []
        for id in order { if let p = fragment.nodes[id]!.parent, fragment.nodes.contains(p) { children[p, default: []].append(id) } else { roots.append(id) } }
        var dfs: [SchematicNodeID] = [], stack = Array(roots.reversed())
        dfs.reserveCapacity(order.count)
        while let id = stack.popLast() { dfs.append(id); stack += (children[id] ?? []).reversed() }
        guard dfs.count == order.count else { throw .invalidArgument("Records to insert own each other") }
        var at = drawingOrder.count
        if owner != sheetRecord, var i = drawingOrder.firstIndex(of: owner) {
            func owned(_ id: SchematicNodeID) -> Bool { var p = nodes[id]?.parent; while let o = p, o != owner { p = nodes[o]?.parent }; return p == owner }
            i += 1; while i < drawingOrder.count, owned(drawingOrder[i]) { i += 1 }
            at = i
        }
        var map: [SchematicNodeID: SchematicNodeID] = [:], used: Set<String>? = preview?.uniqueIDs
        map.reserveCapacity(dfs.count)
        for id in dfs {
            var node = fragment.nodes[id]!
            guard let record = node.record, record != .sheet else { throw .refused(reason: "This record cannot be placed") }
            // Template fragments carry embedded payloads; a new image without its bytes cannot be stored.
            guard record != .image || fragment.imageAssets[node.properties["FILENAME"] ?? ""] != nil || !["T", "TRUE"].contains(node.properties["EMBEDIMAGE"]?.uppercased() ?? "") else { throw .refused(reason: "Embedded image bytes are missing") }
            let root = node.parent.flatMap { map[$0] } == nil
            guard let ownerRecord = root ? ownerKind : fragment.nodes[node.parent!]?.record, Self.owners(of: record).contains(ownerRecord) else { throw .refused(reason: "This record cannot be placed there") }
            node.parent = root ? owner : map[node.parent!]
            try remapFonts(&node, from: fonts)
            if case let .path(points, _) = node.content, points.count < 2 { throw .invalidArgument("A line needs two points") }
            if record == .junction, node.properties["LOCKED"] == nil { node.properties["LOCKED"] = "T" }
            // A copy's ID is never kept (a junction has none unless copied with one; a part's model records have none).
            // A preview returns only ink, never publishable records; native IDs are assigned by the real insertion.
            if preview == nil, node.properties["UNIQUEID"] != nil || (root && record != .junction && record != .image) { node.properties["UNIQUEID"] = newUniqueID(&used) }
            if root, owner == sheetRecord {
                if let preview {
                    at = SchematicDocument.additionalKinds.contains(node.recordKind) ? drawingOrder.count : preview.additional.flatMap { drawingOrder.firstIndex(of: $0) } ?? drawingOrder.count
                } else { at = end(for: node.recordKind) }
            }
            map[id] = nodes.append(node); copiedRecords[map[id]!] = fragment.copiedRecords[id]; drawingOrder.insert(map[id]!, at: at); at += 1
        }
    }

    /// Where a new record of the sheet goes last in the drawing order: an `Additional` kind at the end, any other before the
    /// first `Additional` record, the order the saved file reads back (FileHeader records, then Additional ones; editor-ux I4).
    func end(for kind: Int) -> Int {
        let additional = SchematicDocument.additionalKinds
        return additional.contains(kind) ? drawingOrder.count : drawingOrder.firstIndex { nodes[$0].map { additional.contains($0.recordKind) } == true } ?? drawingOrder.count
    }

    /// Eight letters no record of the sheet uses (Altium's `UNIQUEID` form); `used` keeps the sheet's IDs, read on the first
    /// call, for the next ones (editor-ux I1: one scan per edit, not per new record).
    func newUniqueID(_ used: inout Set<String>?) -> String {
        if used == nil { used = Set(nodes.ids.compactMap { nodes[$0]?.properties["UNIQUEID"] }) }
        let id = SchematicNode.newUniqueID(avoiding: used!); used!.insert(id); return id
    }

    /// `X3`, `EY51_FRAC`...: a path vertex the encoder writes from the content.
    static func isVertexKey(_ key: String) -> Bool {
        let name = key.hasPrefix("E") ? key.dropFirst() : Substring(key), digits = name.dropFirst().prefix { $0.isNumber }, rest = name.dropFirst(1 + digits.count)
        return ["X", "Y"].contains(name.first) && !digits.isEmpty && (rest.isEmpty || rest == "_FRAC")
    }

    /// The wire `id` as `chains` (the first keeps the record, each other one a copy with a new unique ID drawn after it; none
    /// removes it). Vertex keys the new vertex list no longer uses go. `used`: as `newUniqueID`.
    mutating func setWire(_ id: SchematicNodeID, _ chains: [[SchematicPoint]], used: inout Set<String>?, insertions: SheetWireInsertions? = nil) throws(CommandError) {
        guard var node = nodes[id] else { throw .invalidArgument("Missing wire") }
        guard let first = chains.first else { try nodes.remove(id); drawingOrder.removeAll { $0 == id }; return }
        for key in node.properties.keys where Self.isVertexKey(key) { node.properties[key] = nil }
        node.content = .path(first, closed: false); try nodes.update(id, to: node)
        guard var at = drawingOrder.firstIndex(of: id) else { return }
        var previous = id
        for chain in chains.dropFirst() {
            var copy = node; copy.content = .path(chain, closed: false); copy.properties["UNIQUEID"] = newUniqueID(&used)
            let added = nodes.append(copy)
            insertions?.insert(added, after: previous); previous = added
            at += 1; drawingOrder.insert(added, at: at)
        }
    }

    /// Altium's wiring at the joints an edit touched (the vertices of the wires and buses, pin hot spots and junctions it changed,
    /// before and after): a wire that another wire's vertex meets partway is split there; two collinear wire ends meeting alone
    /// (no pin, alike) merge; a joint of three or more connections with a wire end, vertex or pin on it gets a junction, and
    /// an unlocked junction no joint needs goes. Buses alike, without pins; signal harnesses split and merge as buses, with no
    /// junction (Altium's harness T joints have none: oak-dm3370-rae TopLevel, 13 of them). A kind never joins another here.
    /// ponytail: exact points (the editor places on the grid), where the compile joins within 1 mil.
    mutating func normalizeWiring(comparedTo before: Schematic) throws(CommandError) {
        // The slots that may differ (a superset; their pages' last writes) instead of comparing whole pages.
        let slots = nodes.slotsThatMayDiffer(from: before.nodes, growing: true) ?? {
            let changes = before.changes(to: self)
            return (changes.added + changes.removed + changes.changed).map { Int($0.slot) }
        }()
        var touched = Set(slots.compactMap { SchematicNodeID(document, UInt32($0)) }), used: Set<String>?
        // Joints come only from wires, buses, signal harnesses, pins and junctions: an edit touching none has none (no sheet scan).
        func joins(_ node: SchematicNode?) -> Bool { [.wire, .bus, .signalHarness, .pin, .junction].contains(node?.record) }
        guard touched.contains(where: { before.nodes[$0] != nodes[$0] && (joins(before.nodes[$0]) || joins(nodes[$0])) }) else { return }
        try normalizeWiring(comparedTo: before, touched: &touched, wiring: Wiring(before), used: &used)
    }
    /// `touched`: the records the edit added, changed or removed (a superset will do), with those these rules change on return;
    /// `wiring`: `before`'s, which a drag prepares once (editor-ux I1: only the touched records are read again, no sheet scan);
    /// `used`: as `newUniqueID`.
    mutating func normalizeWiring(comparedTo before: Schematic, touched: inout Set<SchematicNodeID>, wiring prepared: Wiring, used: inout Set<String>?, insertions: SheetWireInsertions? = nil) throws(CommandError) {
        /// Where `p` lies inside `line`: at vertex `i` (neither end), or partway along the segment from vertex `i` (`along`).
        func inside(_ p: SchematicPoint, _ line: [SchematicPoint]) -> (i: Int, along: Bool)? {
            if let i = line.dropFirst().dropLast().firstIndex(of: p) { return (i, false) }
            return zip(line, line.dropFirst()).enumerated().first { strictlyInside(p, $0.1.0, $0.1.1) }.map { ($0.0, true) }
        }
        // The touched joints: changed vertices, pins and junctions, and every vertex, pin and junction partway on a changed line.
        var points: Set<SchematicPoint> = [], changedLines: [[SchematicPoint]] = [], wiring = prepared
        func collect(_ id: SchematicNodeID, _ node: SchematicNode?, in sheet: Schematic) {
            guard let node else { return }
            switch node.record {
            case .wire?, .bus?, .signalHarness?: if case let .path(p, _) = node.content { points.formUnion(p); changedLines.append(p) }
            case .pin?: if let pin = SchematicPin(id, node), SheetConnectivity.shows(pin, node, in: sheet) { points.insert(pin.hotspot) }
            case .junction?: points.insert(node.location)
            default: break
            }
        }
        for id in touched.sorted(by: { $0.slot < $1.slot }) {
            let old = before.nodes[id], new = nodes[id]
            guard old != new else { continue }
            collect(id, old, in: before); collect(id, new, in: self)
            wiring.read(id, old, in: before, removing: true); wiring.read(id, new, in: self)
        }
        for line in changedLines {
            for (a, b) in zip(line, line.dropFirst()) {
                let candidates = a.y == b.y ? wiring.byY[a.y] ?? [] : a.x == b.x ? wiring.byX[a.x] ?? [] : Array(wiring.byX.values.joined())
                for p in candidates where !points.contains(p) && strictlyInside(p, a, b) { points.insert(p) }
            }
        }
        guard !points.isEmpty else { return }
        var (wires, index) = (wiring.wires, wiring.index)
        func near(_ p: SchematicPoint) -> [Int] { var found = Set<Int>(); index.touching(p) { found.insert($0) }; return found.sorted() }
        let joints = points.sorted { ($0.x, $0.y) < ($1.x, $1.y) }
        for p in joints {
            var candidates = near(p)
            for w in candidates {
                let wire = wires[w]
                if let (i, along) = inside(p, wire.points), candidates.contains(where: { wires[$0].id != wire.id && wires[$0].kind == wire.kind && wires[$0].points.contains(p) }) {
                    let head = Array(wire.points[...i]) + (along ? [p] : []), tail = [p] + wire.points[(i + 1)...]
                    try setWire(wire.id, [head, tail], used: &used, insertions: insertions)
                    wires[w].points = head; touched.insert(wire.id)
                    if let index = drawingOrder.firstIndex(of: wire.id) { wires.append((drawingOrder[index + 1], wire.kind, tail)); touched.insert(drawingOrder[index + 1]) }
                    index.add(tail, line: wires.count - 1); candidates.append(wires.count - 1)
                }
            }
        }
        for p in joints where wiring.pins[p] == nil {
            let candidates = near(p), ends = candidates.filter { (wires[$0].points.first == p) != (wires[$0].points.last == p) }
            guard ends.count == 2, wires[ends[0]].kind == wires[ends[1]].kind, !candidates.contains(where: { inside(p, wires[$0].points) != nil }) else { continue }
            let (x, y) = (nodes[wires[ends[0]].id]!, nodes[wires[ends[1]].id]!)
            // Alike: every stored field but the geometry, ID and sheet index (the gone record's other fields would be lost).
            func information(_ node: SchematicNode) -> [String: String]? {
                var node = node; node.content = .path([], closed: false); node.location = .init()
                guard var stored = try? symbolProperties(node) else { return nil }
                for key in stored.keys where Self.isVertexKey(key) || ["UNIQUEID", "INDEXINSHEET", "LOCATIONCOUNT", "EXTRALOCATIONCOUNT"].contains(key) { stored[key] = nil }
                return stored
            }
            guard let info = information(x), info == information(y) else { continue }
            let a = wires[ends[0]].points.last == p ? wires[ends[0]].points : wires[ends[0]].points.reversed()
            let b = wires[ends[1]].points.first == p ? wires[ends[1]].points : wires[ends[1]].points.reversed()
            let (u, v) = ((Int128(a[a.count - 2].x) - Int128(p.x), Int128(a[a.count - 2].y) - Int128(p.y)), (Int128(b[1].x) - Int128(p.x), Int128(b[1].y) - Int128(p.y)))
            guard u.0 * v.1 == u.1 * v.0, u.0 * v.0 + u.1 * v.1 < 0 else { continue }
            let order = ends.map { i in drawingOrder.firstIndex(of: wires[i].id) ?? .max }
            let (keep, gone) = order[0] <= order[1] ? (ends[0], ends[1]) : (ends[1], ends[0])
            let merged = Array(a.dropLast()) + b.dropFirst()
            try setWire(wires[keep].id, [merged], used: &used, insertions: insertions); try setWire(wires[gone].id, [], used: &used, insertions: insertions)
            wires[keep].points = merged; wires[gone].points = []; touched.formUnion([wires[keep].id, wires[gone].id])
            index.add(merged, line: keep)
        }
        // New junctions go one after another before the first Additional record (`end(for:)`, found once); the junctions that
        // go leave the drawing order in one pass: the order each insert's own scan gave (B1815, one scan per call, not per junction).
        var junctionAt: Int?, goneJunctions: Set<SchematicNodeID> = []
        defer {
            if !goneJunctions.isEmpty { drawingOrder.removeAll { goneJunctions.contains($0) }; WorkCount.record(.junctionOrderScans, document) }
        }
        for p in joints {
            var needed = false
            let candidates = near(p)
            // A joint with only harness lines keeps its junctions (the compile joins harnesses through them) and gets none.
            guard wiring.pins[p] != nil || candidates.contains(where: { wires[$0].kind != .signalHarness }) else { continue }
            for kind in [SchematicRecord.wire, .bus] { // not harnesses: their T joints have no junction in Altium's sheets
                var count = kind == .wire ? wiring.pins[p] ?? 0 : 0, vertex = count > 0
                for w in candidates where wires[w].kind == kind {
                    let wire = wires[w]
                    for end in [wire.points.first, wire.points.last] where end == p { count += 1; vertex = true }
                    if let (_, along) = inside(p, wire.points) { count += 2; vertex = vertex || !along }
                }
                needed = needed || count >= 3 && vertex
            }
            let here = wiring.junctions[p] ?? []
            if needed, here.isEmpty {
                var junction = SchematicNode.altiumDefault(.junction); junction.location = p; junction.parent = drawingOrder.first
                if junctionAt == nil { junctionAt = end(for: junction.recordKind); WorkCount.record(.junctionOrderScans, document) }
                let id = nodes.append(junction); drawingOrder.insert(id, at: junctionAt!); junctionAt! += 1; touched.insert(id)
            } else if !needed {
                for id in here where !["T", "TRUE"].contains(nodes[id]!.properties["LOCKED"]?.uppercased() ?? "") { try nodes.remove(id); goneJunctions.insert(id); touched.insert(id) }
            }
        }

    }
}

/// What Altium's wiring rules read of a sheet (`normalizeWiring`), indexed: its wires, buses and signal harnesses, the hot spots of the pins it
/// shows, its junctions, and each such point by its X and by its Y. A drag builds it once at grab (editor-ux I1); an edit then
/// reads again only the records it touched (`read`).
struct Wiring: Sendable {
    /// In the sheet's order; a wire gone keeps its place with no points.
    var wires: [(id: SchematicNodeID, kind: SchematicRecord, points: [SchematicPoint])] = []
    var line: [SchematicNodeID: Int] = [:]
    /// The wires' segments; those a touched wire had stay (candidates only: the exact tests read `wires`).
    var index = SchematicSegmentIndex()
    var pins: [SchematicPoint: Int] = [:], junctions: [SchematicPoint: [SchematicNodeID]] = [:]
    /// Those a touched record had stay too: they are joints of the edit already.
    var byX: [Int64: [SchematicPoint]] = [:], byY: [Int64: [SchematicPoint]] = [:]

    init() {}
    init(_ sheet: Schematic) { for id in sheet.nodes.ids { read(id, sheet.nodes[id], in: sheet) } }

    /// What the record `id` (`node` in `sheet`) adds, or with `removing`, no longer holds.
    mutating func read(_ id: SchematicNodeID, _ node: SchematicNode?, in sheet: Schematic, removing: Bool = false) {
        guard let node, let record = node.record else { return }
        let at: [SchematicPoint]
        switch record {
        case .wire, .bus, .signalHarness:
            guard case let .path(p, _) = node.content, p.count >= 2 else { return }
            at = removing ? [] : p
            if let w = line[id] { wires[w].points = at } else { line[id] = wires.count; wires.append((id, record, at)) }
            index.add(at, line: line[id]!)
        case .pin:
            guard let pin = SchematicPin(id, node), SheetConnectivity.shows(pin, node, in: sheet) else { return }
            at = [pin.hotspot]; pins[pin.hotspot, default: 0] += removing ? -1 : 1
            if pins[pin.hotspot] == 0 { pins[pin.hotspot] = nil }
        case .junction:
            at = [node.location]
            if !removing { junctions[node.location, default: []].append(id) }
            else { junctions[node.location]?.removeAll { $0 == id }; if junctions[node.location]?.isEmpty == true { junctions[node.location] = nil } }
        default: return
        }
        if !removing { for p in at { byX[p.x, default: []].append(p); byY[p.y, default: []].append(p) } }
    }
}

/// A drag prepared at grab (editor-ux G3, I1, I3): the sheet's wires, buses and signal harnesses cut at their joints, the points
/// that hold line ends (shown pins, power ports, both port ends, sheet and harness entries, a harness connector's primary point,
/// a bus entry's wire end) and the joint graph, built once per gesture, so each pointer step only moves geometry (`apply`), and
/// the wiring rules read the records it touched, not the sheet. `SchematicEdit.drag` and `dragVertex` prepare and move in one
/// go, then check the result keeps the compile's connections (`kept`).
/// The compile's attachments (I3): a point holds every line within 1 mil of it (snapped, `SheetConnectivity`), at that line's
/// vertex there or at its foot on it, so the offset between them stays; every vertex of a line partway along another of its
/// kind and every junction are joints, a junction following its joint.
/// ponytail: line to line joints are exact (a wire end 1 mil off another wire is refused by `kept`, not kept); a bus entry keeps
/// its wire and must stay on its bus (slid along it), else the drag is refused.
public struct SheetDrag: Sendable {
    let ids: [SchematicNodeID], vertex: Int?
    let moved: Set<SchematicNodeID>
    let segments: [TrackDrag.Segment], wires: [SchematicNodeID: Range<Int>]
    /// Each segment's wire, bus or signal harness.
    let wireOf: [SchematicNodeID]
    let engine: TrackDrag
    /// nil: a free vertex end, reshaped alone.
    let grab: TrackDrag.Grab?
    /// A moved point within 1 mil of a staying one (pin on pin): a wire from the staying one (`from`) to the moved one (`to`) once
    /// moved, so the joint keeps its connections; a signal harness when one is a harness connector's primary point (the compile
    /// puts a port straight on a connector on the harness).
    let stubs: [(from: SchematicPoint, to: SchematicPoint, harness: Bool)]
    /// The net labels that stay and the segments they lie on (none: on a moved point, so carried with it).
    let labels: [(id: SchematicNodeID, at: SchematicPoint, on: [Int])]
    /// The junctions that stay, their joints and the segment ends there.
    let junctions: [(id: SchematicNodeID, at: SchematicPoint, ends: [(segment: Int, last: Bool)])]
    /// The bus entries' ends on a bus, and the buses they are on.
    let busEnds: [(id: SchematicNodeID, at: SchematicPoint, buses: Set<SchematicNodeID>)]
    /// The sheet's wiring and unique IDs at grab (`normalizeWiring`, `newUniqueID`).
    let wiring: Wiring, uniqueIDs: Set<String>
    /// The sheet's owners and parameter values at grab: a step changes neither, so its scene reuses them.
    public let objects: SchematicObjects
    /// Electrical records at grab; untouched graphics and model metadata never enter a connectivity check.
    let electrical: [SchematicNodeID]
    typealias Connections = [SchematicNodeID: [(group: Int, layer: SheetConnectivity.Layer)]]
    private var commit: CommitMap?

    /// The exact original safety map of a sheet (`preparingCommit`), built beside its drag's graph (it does not read it), and
    /// what `kept` reads to check a drag of simple records (`simple`) near them only: each group's records and each
    /// electrical record's points (`extent`).
    public struct CommitMap: Sendable {
        let sheet: Schematic, connections: Connections, members: [Int: [SchematicNodeID]]
        let extents: [(id: SchematicNodeID, box: BoundingBox)], simple: Set<SchematicNodeID>
    }
    public static func commitMap(_ sheet: Schematic) -> CommitMap { commitMap(sheet, objects: SchematicObjects(sheet), electrical: electrical(of: sheet)) }
    private static func commitMap(_ sheet: Schematic, objects: SchematicObjects, electrical: [SchematicNodeID]) -> CommitMap {
        let connections = connections(of: sheet, objects: objects, records: electrical)
        var members: [Int: [SchematicNodeID]] = [:], extents: [(id: SchematicNodeID, box: BoundingBox)] = [], simple: Set<SchematicNodeID> = []
        for (id, groups) in connections { for g in groups { members[g.group, default: []].append(id) } }
        for id in electrical {
            guard let node = sheet.nodes[id] else { continue }
            let e = extent(id, node, in: sheet, objects: objects)
            extents.append((id, e.box)); if !e.complex { simple.insert(id) }
        }
        return .init(sheet: sheet, connections: connections, members: members, extents: extents, simple: simple)
    }

    /// The exact original safety map, built off the editing actors once per gesture and reused by its commit: `map` when it
    /// was built from this drag's sheet.
    public func preparingCommit(_ map: CommitMap? = nil) -> SheetDrag {
        let sheet = objects.sheet
        var result = self
        result.commit = map.flatMap { $0.sheet.nodes.sharesContent(with: sheet.nodes) && $0.sheet.drawingOrder == sheet.drawingOrder ? $0 : nil }
            ?? Self.commitMap(sheet, objects: objects, electrical: electrical)
        return result
    }

    /// The points the connectivity reads of a record, grown past its tolerance (and the 0.1 mil snap); `complex`: a kind `kept`
    /// checks on the whole sheet (buses, signal harnesses, ports, sheet symbols, harness connectors, bus entries, what sheet
    /// symbols and harness connectors own), whose points only find what it touches.
    static func extent(_ id: SchematicNodeID, _ node: SchematicNode, in sheet: Schematic, objects: SchematicObjects) -> (box: BoundingBox, complex: Bool) {
        var points: [SchematicPoint] = [], complex = true
        switch node.record {
        case .component?: complex = false
        case .pin?: complex = false; if let pin = SchematicPin(id, node), SheetConnectivity.shows(pin, node, in: sheet) { points = [pin.hotspot] }
        case .wire?: complex = false; points = SchematicWire(id, node)?.vertices ?? []
        case .netLabel?: complex = false; points = SchematicNetLabel(id, node).map { [$0.location] } ?? []
        case .powerPort?: complex = false; points = SchematicPowerPort(id, node).map { [$0.location] } ?? []
        case .junction?: complex = false; points = [node.location]
        case .bus?, .signalHarness?: points = SchematicWire(id, node)?.vertices ?? []
        case .port?: points = SchematicPort(id, node).map { [$0.location, $0.otherEnd] } ?? []
        case .busEntry?: points = SchematicBusEntry(id, node).map { [$0.wireEnd, $0.busEnd] } ?? []
        case .sheetSymbol?: points = objects.sheetSymbol(id)?.entries.map(\.location) ?? []
        case .harnessConnector?: if let c = objects.harnessConnector(id) { points = [SheetConnectivity.primaryPoint(c, node)] + c.entries.map(\.location) }
        default: complex = node.parent.flatMap { sheet.nodes[$0]?.record }.map { [.sheetSymbol, .harnessConnector].contains($0) } ?? false
        }
        let reach = 2 * SheetConnectivity.tolerance
        var box = BoundingBox.empty
        for p in points { box.formUnion(.init(minX: p.x &- reach, minY: p.y &- reach, maxX: p.x &+ reach, maxY: p.y &+ reach)) }
        return (box, complex)
    }

    /// `kept`'s check of a drag changing simple records (`CommitMap.simple`) only, near simple records only: the records it
    /// changed, those near them before or after (`extent`) and the whole groups of both (with their pins' parts). Records near
    /// each other in `after` that it did not change were so in `before`, in one group, so every group of `after` holding one of
    /// them holds them only and comes out as the whole sheet's would. `checked`: the records of those groups. Nil: checked whole.
    func local(_ after: Schematic, from before: Schematic) -> (records: [SchematicNodeID], checked: Set<SchematicNodeID>)? {
        guard let map = commit, let slots = after.nodes.slotsThatMayDiffer(from: before.nodes, growing: true) else { return nil }
        var region = BoundingBox.empty, changed: Set<SchematicNodeID> = []
        for slot in slots {
            guard let id = SchematicNodeID(after.document, UInt32(slot)) else { return nil }
            let a = before.nodes[id], b = after.nodes[id]
            guard a != b else { continue }
            changed.insert(id)
            // A part showing another part or mode shows other pins.
            if a?.record == .component || b?.record == .component {
                guard case let .component(p, m, _)? = a?.content, case let .component(q, n, _)? = b?.content, p == q, m == n else { return nil }
            }
            for (node, sheet) in [(a, before), (b, after)] {
                guard let node else { continue }
                let e = Self.extent(id, node, in: sheet, objects: objects)
                guard !e.complex else { return nil }
                region.formUnion(e.box)
            }
        }
        var groups: Set<Int> = [], records = changed
        for e in map.extents where !changed.contains(e.id) && e.box.intersects(region) {
            guard map.simple.contains(e.id) else { return nil }
            records.insert(e.id)
        }
        for id in records { for g in map.connections[id] ?? [] { groups.insert(g.group) } }
        var checked: Set<SchematicNodeID> = []
        for g in groups { for id in map.members[g] ?? [] { guard map.simple.contains(id) else { return nil }; checked.insert(id) } }
        records.formUnion(checked)
        for id in records where after.nodes[id]?.record == .pin { if let part = after.nodes[id]?.parent { records.insert(part) } }
        return (records.sorted { $0.slot < $1.slot }, checked)
    }

    /// `ids` dragged (with what they own), or `vertex` of the one wire or bus `ids` names.
    public init(_ sheet: Schematic, _ ids: [SchematicNodeID], vertex: Int? = nil) throws(CommandError) {
        self.ids = ids; self.vertex = vertex
        var moved = vertex == nil ? Set(try sheet.selection(ids, deleting: false)) : []
        let snap = SchematicSegmentIndex.snapped, tolerance = SheetConnectivity.tolerance
        // B1822 (owner option a): a power port on a moved part's pin goes with it, as a net label there does; its wires follow
        // as the pin's do (it moves as a selected record).
        var pins = SchematicSegmentIndex(), anyPin = false
        for id in moved {
            guard let node = sheet.nodes[id], node.record == .pin, let pin = SchematicPin(id, node), SheetConnectivity.shows(pin, node, in: sheet) else { continue }
            pins.add([snap(pin.hotspot), snap(pin.hotspot)], line: 0); anyPin = true
        }
        if anyPin {
            for id in sheet.nodes.ids where !moved.contains(id) {
                guard let node = sheet.nodes[id], node.record == .powerPort else { continue }
                var on = false; pins.touching(snap(node.location)) { _ in on = true }
                if on { moved.insert(id) }
            }
        }
        func near(_ a: SchematicPoint, _ b: SchematicPoint) -> Bool { let (p, q) = (snap(a), snap(b)); return abs(p.x - q.x) <= tolerance && abs(p.y - q.y) <= tolerance }
        // Lines on layers 0 (wires), 1 (buses) and 2 (signal harnesses); `wiresOnly`: a bus entry's ends hold wires only.
        var paths: [(id: SchematicNodeID, points: [SchematicPoint], layer: UInt32)] = [], spots: [(at: SchematicPoint, owner: SchematicNodeID, wiresOnly: Bool)] = []
        var dots: [(id: SchematicNodeID, at: SchematicPoint)] = [], netLabels: [(id: SchematicNodeID, at: SchematicPoint)] = [], entries: [SchematicBusEntry] = [], boxes: [SchematicNodeID] = []
        var wiring = Wiring(), uniqueIDs: Set<String> = []
        for id in sheet.nodes.ids {
            let node = sheet.nodes[id]!
            wiring.read(id, node, in: sheet)
            if let u = node.properties["UNIQUEID"] { uniqueIDs.insert(u) }
            switch node.record {
            case .wire?, .bus?, .signalHarness?: if case let .path(p, _) = node.content, p.count >= 2 { paths.append((id, p, node.record == .wire ? 0 : node.record == .bus ? 1 : 2)) }
            case .pin?: if let pin = SchematicPin(id, node), SheetConnectivity.shows(pin, node, in: sheet) { spots.append((pin.hotspot, id, false)) }
            case .powerPort?: spots.append((node.location, id, false))
            case .port?: if let port = SchematicPort(id, node) { spots += [(port.location, id, false), (port.otherEnd, id, false)] }
            case .junction?: dots.append((id, node.location))
            case .netLabel?: if !moved.contains(id) { netLabels.append((id, node.location)) }
            case .busEntry?: if let e = SchematicBusEntry(id, node) { entries.append(e); spots += [(e.wireEnd, id, true), (e.busEnd, id, true)] }
            case .sheetSymbol?, .harnessConnector?: boxes.append(id)
            default: break
            }
        }
        objects = SchematicObjects(sheet)
        electrical = Self.electrical(of: sheet)
        for id in boxes {
            for entry in objects.sheetSymbol(id)?.entries ?? [] { spots.append((entry.location, entry.id, false)) }
            if let c = objects.harnessConnector(id) { spots += [(SheetConnectivity.primaryPoint(c, sheet.nodes[id]), id, false)] + c.entries.map { ($0.location, $0.id, false) } }
        }
        // The lines' segments, indexed snapped (the compile's attachments; candidates of the exact joint tests too).
        var raw: [(path: Int, a: SchematicPoint, b: SchematicPoint)] = [], index = SchematicSegmentIndex()
        for (k, path) in paths.enumerated() { for (a, b) in zip(path.points, path.points.dropFirst()) { index.add([snap(a), snap(b)], line: raw.count); raw.append((k, a, b)) } }
        // A segment is cut at each vertex of another line of its layer partway along it and at each junction (an imported T, a
        // crossing at a junction): the engine joins segment ends only, so a rigid line would leave the other behind.
        var cuts = [Set<SchematicPoint>](repeating: [], count: raw.count)
        func cut(_ q: SchematicPoint, layer: UInt32?, around: SchematicPoint? = nil) { index.touching(snap(around ?? q)) { r in if layer == nil || paths[raw[r].path].layer == layer, strictlyInside(q, raw[r].a, raw[r].b) { cuts[r].insert(q) } } }
        for path in paths { for q in path.points { cut(q, layer: path.layer) } }
        // A junction holds every line within 1 mil (the compile): at each line's vertex near it, else its foot on that line, cut
        // there (a crossing's point; the feet of diagonals may differ), so it follows each line it holds.
        // ponytail: a line the joint is not exactly on (a vertex 1 mil off it) is not cut, so `kept` refuses.
        let dotJoints: [[SchematicPoint]] = dots.map { d in
            var feet: [SchematicPoint] = []
            index.touching(snap(d.at)) { r in
                let (a, b) = (raw[r].a, raw[r].b), f = near(a, d.at) ? a : near(b, d.at) ? b : foot(d.at, a, b)
                if strictlyInside(f, a, b) { cuts[r].insert(f) }
                if !feet.contains(f) { feet.append(f) }
            }
            return feet
        }
        // Each point holds every line within 1 mil of it: at that line's vertex there, else at its foot on it (a cut).
        var anchors: [(at: SchematicPoint, layer: UInt32, owner: SchematicNodeID)] = []
        for spot in spots {
            index.touching(snap(spot.at)) { r in
                let (a, b, layer) = (raw[r].a, raw[r].b, paths[raw[r].path].layer)
                guard !spot.wiresOnly || layer == 0 else { return }
                let at = near(a, spot.at) ? a : near(b, spot.at) ? b : foot(spot.at, a, b)
                if at != a && at != b { cuts[r].insert(at) }
                anchors.append((at, layer, spot.owner))
            }
        }
        var stubs: Set<[SchematicPoint]> = [], harness: Set<[SchematicPoint]> = []
        if !moved.isEmpty {
            var still = SchematicSegmentIndex(), stay: [(at: SchematicPoint, owner: SchematicNodeID)] = []
            for s in spots where !moved.contains(s.owner) { still.add([snap(s.at), snap(s.at)], line: stay.count); stay.append((s.at, s.owner)) }
            // A line end on both points stays with the staying one and the engine joins it to the moved one: no stub there.
            let held = Dictionary(grouping: anchors, by: \.owner)
            for s in spots where moved.contains(s.owner) {
                still.touching(snap(s.at)) { i in
                    guard held[s.owner]?.contains(where: { a in held[stay[i].owner]?.contains { $0.at == a.at && $0.layer == a.layer } == true }) != true else { return }
                    let stub = [stay[i].at, s.at]; stubs.insert(stub)
                    if [stay[i].owner, s.owner].contains(where: { sheet.nodes[$0]?.record == .harnessConnector }) { harness.insert(stub) }
                }
            }
        }
        self.stubs = stubs.sorted { ($0[0].x, $0[0].y, $0[1].x, $0[1].y) < ($1[0].x, $1[0].y, $1[1].x, $1[1].y) }.map { ($0[0], $0[1], harness.contains($0)) }
        var segments: [TrackDrag.Segment] = [], wires: [SchematicNodeID: Range<Int>] = [:], wireOf: [SchematicNodeID] = [], r = 0
        for (id, p, layer) in paths {
            let first = segments.count
            for (a, b) in zip(p, p.dropFirst()) {
                var from = a
                for c in cutOrder(cuts[r], from: a) + [b] { segments.append(.init(from, c, layer: layer)); from = c }
                r += 1
            }
            wires[id] = first..<segments.count; wireOf += Array(repeating: id, count: segments.count - first)
        }
        let listed = Set(moved.compactMap { wires[$0] }.joined()), rigid = Set(anchors.indices.filter { moved.contains(anchors[$0].owner) })
        let engine = TrackDrag(segments, anchors: anchors.map { a in
            let q = ScenePoint(x: Double(a.at.x), y: Double(a.at.y))
            return PCBSceneObject(identity: .schematic(a.owner), layer: .pcb(PcbLayer(a.layer)), geometry: .track(start: q, end: q, width: 2))
        })
        var grab: TrackDrag.Grab? = .whole(segments: listed, anchors: rigid)
        if let k = vertex {
            guard let id = ids.first, let node = sheet.nodes[id], case let .path(p, _) = node.content, p.indices.contains(k) else { throw .invalidArgument("Missing vertex") }
            // The vertex's segment (cuts keep every vertex a segment end): the first one's start, else the one ending there.
            grab = wires[id].flatMap { r in k == 0 ? r.first : r.first { segments[$0].end == p[k] } }.flatMap { engine.grab(end: k != 0, of: $0) }
        }
        var lines = SchematicSegmentIndex(), carried = SchematicSegmentIndex(), dotEnds: [SchematicPoint: [(segment: Int, last: Bool)]] = [:]
        let dotAt = Set(dotJoints.joined())
        for (i, s) in segments.enumerated() {
            lines.add([snap(s.start), snap(s.end)], line: i)
            for (p, last) in [(s.start, false), (s.end, true)] where dotAt.contains(p) { dotEnds[p, default: []].append((i, last)) }
        }
        var kept: [(id: SchematicNodeID, at: SchematicPoint, ends: [(segment: Int, last: Bool)])] = []
        for (d, feet) in zip(dots, dotJoints) where !moved.contains(d.id) {
            var ends: [(segment: Int, last: Bool)] = []
            for f in feet { ends += dotEnds[f] ?? [] }
            if !ends.isEmpty { kept.append((d.id, d.at, ends)) }
        }
        junctions = kept
        for s in spots where moved.contains(s.owner) { carried.add([snap(s.at), snap(s.at)], line: 0) }
        labels = netLabels.compactMap { l in
            var on: [Int] = [], held = false
            lines.touching(snap(l.at)) { on.append($0) }
            if on.isEmpty { carried.touching(snap(l.at)) { _ in held = true } }
            return on.isEmpty && !held ? nil : (l.id, l.at, on.sorted())
        }
        busEnds = entries.compactMap { e in
            var on: Set<SchematicNodeID> = []; index.touching(snap(e.busEnd)) { if paths[raw[$0].path].layer == 1 { on.insert(paths[raw[$0].path].id) } }
            return on.isEmpty ? nil : (e.id, e.busEnd, on)
        }
        self.moved = moved; self.segments = segments; self.wires = wires; self.wireOf = wireOf; self.engine = engine; self.grab = grab
        self.wiring = wiring; self.uniqueIDs = uniqueIDs
    }

    /// The sheet as it was at grab, dragged by `delta`, with Altium's wiring rules at the joints it touched: a preview step,
    /// and the records it added, changed or removed.
    public func apply(to before: Schematic, by delta: SchematicPoint) throws(CommandError) -> (sheet: Schematic, touched: Set<SchematicNodeID>) {
        return try apply(to: before, by: delta, insertions: nil)
    }

    func apply(to before: Schematic, by delta: SchematicPoint, insertions: SheetWireInsertions?) throws(CommandError) -> (sheet: Schematic, touched: Set<SchematicNodeID>) {
        var sheet = before, used: Set<String>? = uniqueIDs
        guard delta != .init() else { return (sheet, []) }
        var touched = try move(&sheet, by: delta, used: &used, insertions: insertions)
        try sheet.normalizeWiring(comparedTo: before, touched: &touched, wiring: wiring, used: &used, insertions: insertions)
        return (sheet, touched)
    }

    /// Editor-ux I3: `after`, this drag's result from `before`, when it keeps every connection the compile sees on `before`: the
    /// pins, namers, harness entries and connectors, lines, junctions and bus entries (on their wire) still there of each geometry
    /// group, wiring on no net too (not a moved net label, which may leave its net), still share one, on the same layer (a harness
    /// stays one, so its members keep their names). What the drag cannot keep is refused, never committed half connected.
    /// Commits rebuild the electrical graph of what the drag changed and every group near it (`local`), including untouched
    /// destination neighbours, else the full one.
    func kept(_ after: Schematic, from before: Schematic, indexed: Bool = true) throws(CommandError) -> Schematic {
        let old = indexed ? commit?.connections ?? connections(of: before, indexed: true) : connections(of: before, indexed: false)
        // Destination neighbours can change a group's layer even when their original groups were untouched.
        let local = indexed ? local(after, from: before) : nil
        let new = local.map { Self.connections(of: after, objects: objects, records: $0.records) } ?? connections(of: after, indexed: indexed)
        var now: [Int: Int] = [:]
        // A line merged into another is gone; its joint is the other's. A bus entry is on each wire's group at its wire end:
        // each of its old groups must still be one of its new ones.
        // Records on one group fix the mapping first; an entry on several then matches against it (sorted, so not order-dependent).
        let live = old.filter { id, _ in local?.checked.contains(id) != false && !(moved.contains(id) && before.nodes[id]?.record == .netLabel) && after.nodes[id] != nil }
        // Pass 1 maps the single-group records; pass 2 checks every group of each multi-group entry against the completed map.
        let refusal = CommandError.refused(reason: "This drag would break a connection Swiftium cannot keep yet")
        let ordered = live.keys.sorted(by: { $0.slot < $1.slot })
        for id in ordered where live[id]!.count == 1 {
            let g = live[id]![0], ns = new[id] ?? []
            guard let n = now[g.group].map({ k in ns.first { $0.group == k } }) ?? ns.first(where: { $0.layer == g.layer }), n.layer == g.layer else { throw refusal }
            now[g.group] = n.group
        }
        for id in ordered where live[id]!.count > 1 {
            let ns = new[id] ?? []
            for g in live[id]! {
                if let k = now[g.group] {
                    guard let n = ns.first(where: { $0.group == k }), n.layer == g.layer else { throw refusal }
                } else {
                    guard let n = ns.first(where: { $0.layer == g.layer && !now.values.contains($0.group) }) ?? ns.first(where: { $0.layer == g.layer }) else { throw refusal }
                    now[g.group] = n.group
                }
            }
        }
        // A dragged bus entry's wire must not short two nets (at its own end or on the wire it lands on); wire drags may still join.
        // A moved net label (left out of `live`) still joins its old group to the new groups it sits on.
        // ponytail: groups already one net by name are refused too; exempting them needs the compiler's case-insensitive net identity.
        if moved.contains(where: { before.nodes[$0]?.record == .busEntry }) {
            var joined: [Int: Set<Int>] = [:]
            for (g, n) in now { joined[n, default: []].insert(g) }
            for id in moved where before.nodes[id]?.record == .netLabel && after.nodes[id] != nil {
                for g in old[id] ?? [] { for n in new[id] ?? [] { joined[n.group, default: []].insert(g.group) } }
            }
            if joined.values.contains(where: { $0.count > 1 }) { throw .refused(reason: "This drag would join two nets at the bus entry") }
        }
        return after
    }

    /// Directives and blankets assign classes but do not change the connection groups checked at commit.
    private static func electrical(of sheet: Schematic) -> [SchematicNodeID] {
        let kinds: Set<SchematicRecord> = [.component, .pin, .sheetSymbol, .harnessConnector, .wire, .bus, .signalHarness, .netLabel, .powerPort, .port, .junction, .busEntry]
        return sheet.nodes.ids.filter { sheet.nodes[$0]?.record.map(kinds.contains) == true }
    }

    private func connections(of sheet: Schematic, indexed: Bool) -> Connections {
        let added = (objects.sheet.nodes.slotCount..<sheet.nodes.slotCount).compactMap { SchematicNodeID(sheet.document, UInt32($0)) }
        return Self.connections(of: sheet, objects: indexed ? objects : nil, records: indexed ? electrical + added : Array(sheet.nodes.ids))
    }

    private static func connections(of sheet: Schematic, objects: SchematicObjects?, records: [SchematicNodeID]) -> Connections {
        let c = SheetConnectivity(sheet, everyLine: true, objects: objects, nodes: records)
        var of: [SchematicNodeID: [(group: Int, layer: SheetConnectivity.Layer)]] = [:]
        for (i, g) in c.groups.enumerated() {
            for id in g.pins.map({ c.pins[$0].id }) + g.namers.map({ c.namers[$0].id }) + g.wires { of[id] = [(i, g.layer)] }
            // An entry is on its wire's group (each member its own), its connector on the harness.
            for e in g.harnessEntries { of[e.id] = [(e.group, c.groups[e.group].layer)]; if let box = sheet.nodes[e.id]?.parent { of[box] = [(i, g.layer)] } }
        }
        // A bus entry (drawing only to the compile) is on the group of each wire at its wire end.
        let snap = SchematicSegmentIndex.snapped
        var wires = SchematicSegmentIndex(), ids: [SchematicNodeID] = [], entries: [SchematicBusEntry] = []
        for id in records {
            guard let node = sheet.nodes[id] else { continue }
            if let e = SchematicBusEntry(id, node) { entries.append(e) }
            else if node.record == .wire, let w = SchematicWire(id, node) { wires.add(w.vertices.map(snap), line: ids.count); ids.append(id) }
        }
        for e in entries {
            var found: [Int] = []; wires.touching(snap(e.wireEnd)) { found.append($0) }
            var groups: [(group: Int, layer: SheetConnectivity.Layer)] = []
            for w in found.sorted() { for g in of[ids[w]] ?? [] where !groups.contains(where: { $0.group == g.group }) { groups.append(g) } }
            if !groups.isEmpty { of[e.id] = groups }
        }
        return of
    }


    /// The records it changed or added (a superset).
    func move(_ sheet: inout Schematic, by delta: SchematicPoint, used: inout Set<String>?, insertions: SheetWireInsertions? = nil) throws(CommandError) -> Set<SchematicNodeID> {
        let slots = sheet.nodes.slotCount, snap = SchematicSegmentIndex.snapped
        var touched: Set<SchematicNodeID> = []
        let segments = segments
        /// A bus entry stays on its bus (slid along it): the drag is refused when one would leave `buses` (each segment's bus),
        /// the buses once moved.
        func keepEntries(on buses: [(segment: TrackDrag.Segment, bus: SchematicNodeID)]) throws(CommandError) {
            var index = SchematicSegmentIndex()
            for (i, b) in buses.enumerated() { index.add([snap(b.segment.start), snap(b.segment.end)], line: i) }
            for (id, p, own) in busEnds {
                var on = false
                // Its own bus: another one beside it is not where it was joined.
                index.touching(snap(moved.contains(id) ? .init(x: p.x &+ delta.x, y: p.y &+ delta.y) : p)) { on = on || own.contains(buses[$0].bus) }
                guard on else { throw .refused(reason: "A bus entry keeps to its bus: drag it along the bus") }
            }
        }
        guard let grab else {
            guard let k = vertex, let id = ids.first, var node = sheet.nodes[id], case let .path(p, closed) = node.content else { return [] }
            var q = p; q[k] = .init(x: p[k].x &+ delta.x, y: p[k].y &+ delta.y)
            if busEnds.contains(where: { $0.buses.contains(id) }) {
                try keepEntries(on: segments.indices.filter { segments[$0].layer == 1 && wireOf[$0] != id }.map { (segments[$0], wireOf[$0]) } + zip(q, q.dropFirst()).map { (.init($0, $1, layer: 1), id) })
            }
            if k == 0, node.location == p[0] { node.location = q[0] }
            node.content = .path(q, closed: closed); try sheet.nodes.update(id, to: node); return [id]
        }
        let result = engine.drag(grab, by: delta, diagonal: false)
        if !busEnds.isEmpty, busEnds.contains(where: { moved.contains($0.id) }) || result.changed.keys.contains(where: { segments[$0].layer == 1 }) || result.removed.contains(where: { segments[$0].layer == 1 }) {
            try keepEntries(on: segments.indices.filter { segments[$0].layer == 1 && !result.removed.contains($0) }.map { (result.changed[$0] ?? segments[$0], wireOf[$0]) }
                + result.added.filter { $0.segment.layer == 1 }.map { ($0.segment, wireOf[$0.like]) })
        }
        let selected = Set(ids)
        for id in moved where wires[id] == nil {
            var node = sheet.nodes[id]!
            if let entry = try sheet.movedEntry(id, node, selected: selected, by: delta) { node = entry } else { try node.transform(.move(dx: delta.x, dy: delta.y)) }
            try sheet.nodes.update(id, to: node); touched.insert(id)
        }
        // A net label on a moved point goes with it. One on wire segments that all changed or went goes along: on the first
        // changed one, moved with its start onto its new line; on removed ones only, to the nearest point of the segments they
        // joined (through removed ones) and the drag's connecting segments from those.
        for (id, l, on) in labels {
            guard !on.contains(where: { result.changed[$0] == nil && !result.removed.contains($0) }) else { continue }
            let to: SchematicPoint
            if on.isEmpty { to = .init(x: l.x &+ delta.x, y: l.y &+ delta.y) }
            else if let i = on.first(where: { result.changed[$0] != nil }), let n = result.changed[i] {
                // As far along it as from its old start.
                to = foot(.init(x: l.x &- segments[i].start.x &+ n.start.x, y: l.y &- segments[i].start.y &+ n.start.y), n.start, n.end)
            } else {
                var seen = Set(on), stack = on, near: [TrackDrag.Segment] = []
                while let i = stack.popLast() {
                    let s = segments[i]
                    for j in segments.indices where s.layer == segments[j].layer && !seen.contains(j) && !Set([s.start, s.end]).isDisjoint(with: [segments[j].start, segments[j].end]) {
                        seen.insert(j)
                        if result.removed.contains(j) { stack.append(j) } else { near.append(result.changed[j] ?? segments[j]) }
                    }
                }
                near += result.added.filter { seen.contains($0.like) }.map(\.segment)
                let feet = near.map { foot(l, $0.start, $0.end) }
                guard let foot = feet.min(by: { hypot(Double($0.x) - Double(l.x), Double($0.y) - Double(l.y)) < hypot(Double($1.x) - Double(l.x), Double($1.y) - Double(l.y)) }) else { continue }
                to = foot
            }
            var node = sheet.nodes[id]!
            try node.transform(.move(dx: to.x - l.x, dy: to.y - l.y)); try sheet.nodes.update(id, to: node); touched.insert(id)
        }
        // A junction goes as its joint's ends went.
        for (id, _, ends) in junctions {
            // By how far the first end that moved went (each end is its own foot on its line).
            guard let by = ends.lazy.compactMap({ e -> SchematicPoint? in
                guard let n = result.changed[e.segment] else { return nil }
                let (from, to) = e.last ? (segments[e.segment].end, n.end) : (segments[e.segment].start, n.start)
                return from == to ? nil : .init(x: to.x - from.x, y: to.y - from.y)
            }).first else { continue }
            var node = sheet.nodes[id]!
            try node.transform(.move(dx: by.x, dy: by.y)); try sheet.nodes.update(id, to: node); touched.insert(id)
        }
        // The wires with a segment changed, removed or added beside one of theirs.
        var reshaped: [SchematicNodeID: [TrackDrag.Added]] = [:]
        for i in Array(result.changed.keys) + result.removed where reshaped[wireOf[i]] == nil { reshaped[wireOf[i]] = [] }
        for a in result.added { reshaped[wireOf[a.like], default: []].append(a) }
        for (id, added) in reshaped.sorted(by: { $0.key.slot < $1.key.slot }) {
            let range = wires[id]!
            var chains: [[SchematicPoint]] = []
            for i in range where !result.removed.contains(i) {
                let s = result.changed[i] ?? segments[i]
                if chains.last?.last == s.start { chains[chains.count - 1].append(s.end) } else { chains.append([s.start, s.end]) }
            }
            for a in added { chains.append([a.segment.start, a.segment.end]) }
            // Chains meeting end to start (a connecting segment at a wire end, either way round) are one wire.
            var i = 0
            while i < chains.count {
                let c = chains[i]
                if let j = chains.indices.first(where: { $0 != i && chains[$0].first == c.last }) { chains[i] += chains[j].dropFirst(); chains.remove(at: j); i = 0 }
                else if let j = chains.indices.first(where: { $0 != i && chains[$0].last == c.last && chains[$0].count == 2 }) { chains[i].append(chains[j][0]); chains.remove(at: j); i = 0 }
                else { i += 1 }
            }
            try sheet.setWire(id, chains, used: &used, insertions: insertions); touched.insert(id)
        }
        for (from, to, harness) in stubs {
            let end = SchematicPoint(x: to.x &+ delta.x, y: to.y &+ delta.y)
            var path = [from]
            for q in [SchematicPoint(x: end.x, y: from.y), end] where q != path.last { path.append(q) }
            guard path.count > 1 else { continue }
            var stub = SchematicNode.altiumDefault(harness ? .signalHarness : .wire); stub.content = .path(path, closed: false); try sheet.add(stub)
        }
        // New records (wire copies, stubs) take the slots after the sheet's; a stub's unique ID joins `used` (`add` read its own).
        for slot in slots..<sheet.nodes.slotCount where sheet.nodes.isLive(slot) {
            let id = SchematicNodeID(sheet.document, UInt32(slot))!
            touched.insert(id); if let u = sheet.nodes[id]?.properties["UNIQUEID"] { used?.insert(u) }
        }
        return touched
    }
}

/// ponytail: schematic coordinates are exact within +-2^62 ticks (differences < 2^63, so every Int128 product and dot product
/// below fits); beyond that `foot` returns the start and `strictlyInside` finds no cut, never a trap. No `abs` (Int64.min traps).
private func inExactRange(_ ps: SchematicPoint...) -> Bool {
    let limit = Int64(1) << 62
    return ps.allSatisfy { $0.x > -limit && $0.x < limit && $0.y > -limit && $0.y < limit }
}

/// The point of the segment from `a` to `b` nearest `p` among the whole-tick points exactly on it (a diagonal's foot is
/// rarely a whole tick, so it is not rounded off the line: `strictlyInside` finds the cut).
func foot(_ p: SchematicPoint, _ a: SchematicPoint, _ b: SchematicPoint) -> SchematicPoint {
    guard inExactRange(p, a, b) else { return a }
    let (ix, iy) = (Int128(b.x) - Int128(a.x), Int128(b.y) - Int128(a.y))
    let g = gcd(ix.magnitude, iy.magnitude)
    guard g > 0 else { return a }
    // The lattice points are a + k*u, k in 0...g; the nearest to p is the rounded projection k = (p-a).u / u.u.
    let (ux, uy) = (ix / Int128(g), iy / Int128(g)), uu = ux * ux + uy * uy
    let dot = (Int128(p.x) - Int128(a.x)) * ux + (Int128(p.y) - Int128(a.y)) * uy
    var k = dot <= 0 ? 0 : dot / uu
    if dot > 0, dot % uu >= uu - dot % uu { k += 1 }
    k = min(k, Int128(g))
    return .init(x: Int64(Int128(a.x) + k * ux), y: Int64(Int128(a.y) + k * uy))
}
private func gcd(_ a: UInt128, _ b: UInt128) -> UInt128 { b == 0 ? a : gcd(b, a % b) }

/// The cuts of a segment starting at `a`, nearest first (Manhattan distance in Int128: near-limit diagonals overflow Int64).
func cutOrder(_ cuts: Set<SchematicPoint>, from a: SchematicPoint) -> [SchematicPoint] {
    func distance(_ p: SchematicPoint) -> Int128 { abs(Int128(p.x) - Int128(a.x)) + abs(Int128(p.y) - Int128(a.y)) }
    return cuts.sorted { distance($0) < distance($1) }
}

/// `p` on the segment from `a` to `b`, neither end.
func strictlyInside(_ p: SchematicPoint, _ a: SchematicPoint, _ b: SchematicPoint) -> Bool {
    guard inExactRange(p, a, b) else { return false }
    let (ax, ay, bx, by, px, py) = (Int128(a.x), Int128(a.y), Int128(b.x), Int128(b.y), Int128(p.x), Int128(p.y))
    return a != p && b != p && (bx - ax) * (py - ay) == (by - ay) * (px - ax) && min(ax, bx) <= px && px <= max(ax, bx) && min(ay, by) <= py && py <= max(ay, by)
}

extension SchematicDocument: EditingArchive {
    public typealias Edit = SchematicEdit
    /// Nothing more: the writer's own refusals (drawing order complete, owners before their subtrees, kinds kept, binary) are
    /// the sheet session's validation, which every transaction meets once (`open`; editor-ux I1: one writer pass per commit).
    public func check(_ next: SchematicDocument, from current: SchematicDocument) async throws {}
    public func savedData(_ document: SchematicDocument) async throws -> Data { try preservingData(document.schematic) }
    public func checkAssets(_ document: SchematicDocument, to destination: URL) async throws {
        try await SheetFile.saveLinkedAssets(document.schematic, to: destination, publish: false)
    }
    public func saveAssets(_ document: SchematicDocument, to destination: URL, publication: @escaping SafeWrite.Publication) async throws -> LinkedAssets {
        try await SheetFile.saveLinkedAssets(document.schematic, to: destination, publication: publication)
    }
}

extension ProjectSession {
    /// The paths of the project's open sheets with unsaved edits (a sheet not open is not read); with `closing`, only those no
    /// owner outside it references (another window keeps the rest).
    public func editedSheets(closing owners: Set<DocumentStore.Owner>? = nil) async -> [String] {
        var paths: [String] = []
        for url in sheets where await store.isOpen(url.path, onlyFor: owners) {
            if let editor = try? await sheetEditor(at: url.path), await editor.state().dirty { paths.append(url.path) }
        }
        return paths
    }
}

extension EditingSession where Archive == SchematicDocument {
    static func open(data: Data, document id: DocumentID, url: URL, backingURL: URL) throws -> SheetEditingSession {
        // A binary sheet keeps its own copy of the bytes (the store maps files): the in-place save compares the file with
        // bytes no other writer can change. ASCII sheets are never saved.
        var bytes = data
        if ContainerKind(identifying: data.prefix(8)) == .cfb {
            bytes = Data(count: data.count)
            data.withUnsafeBytes { source in bytes.withUnsafeMutableBytes { $0.copyMemory(from: source) } }
        }
        let sheet = try SchematicDocument(data: bytes, document: id, sourceURL: url)
        // The first edit's writer check reads them otherwise (tens of ms on a large sheet); below the open's scene build.
        Task.detached(priority: .background) { sheet.prepareWriterChecks() }
        let session = DocumentSession<SchematicDocument>(sheet, historyLimit: 100, historyCost: { $0.schematic.historyCost(comparedTo: $1.schematic) },
            // Every transaction (the local user, a lease, a raw `schematic(at:)` reader) meets the writer's refusals.
            validate: { (old, next) throws(CommandError) in
                guard old.schematic.document == next.schematic.document, old.originalData == next.originalData else { throw .refused(reason: "A sheet edit must keep its source archive") }
                // `old` is a published version, so it passed this check: an edit keeping its structure checks its changed records.
                do { try next.checkWritable(next.schematic, editing: old.schematic) } catch { throw .refused(reason: String(describing: error)) }
            },
            changes: { $0.schematic.changes(to: $1.schematic) },
            // Linked caches may refresh; explicitly replaced payloads are undoable content.
            equal: { (left: SchematicDocument, right: SchematicDocument) in
                guard sameRows(left.schematic.nodes, right.schematic.nodes) else { return false }
                guard left.schematic.drawingOrder == right.schematic.drawingOrder else { return false }
                return left.schematic.authoredImages == right.schematic.authoredImages
            })
        return SheetEditingSession(archive: sheet, session: session, url: url, backingURL: backingURL, diskBytes: bytes)
    }
}
