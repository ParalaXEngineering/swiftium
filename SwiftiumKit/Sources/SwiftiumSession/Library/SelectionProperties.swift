import SwiftiumDerived
import SwiftiumModel

extension LibraryProperties {
    /// Keep keys shared by the selected kinds; per-object restrictions still disable the assembled field.
    public static func shared(_ objects: [LibraryObject], _ context: LibraryPropertyContext) -> [LibraryProperty] {
        shared(objects, context: { _ in context })
    }

    public static func shared(_ objects: [LibraryObject], context: (Int) -> LibraryPropertyContext) -> [LibraryProperty] {
        let rows = objects.indices.map { fields(objects[$0], context($0)) }
        let keys = Dictionary(grouping: objects.indices, by: { kind(objects[$0]) }).values.map { group in
            Set(group.flatMap { rows[$0].map(\.key) })
        }
        return common(rows).filter { field in keys.allSatisfy { $0.contains(field.key) } }
    }

    private static func fontKey(_ key: String, node: SchematicNode) -> String? {
        switch key { case "Font": [.sheetEntry, .harnessEntry].contains(node.record) ? "TEXTFONTID" : "FONTID"; case "Name font": "NAME_CUSTOMFONTID"; case "Designator font": "DESIGNATOR_CUSTOMFONTID"; default: nil }
    }
    public static func font(_ key: String, in object: LibraryObject, context: LibraryPropertyContext) -> SchematicFont? {
        guard case let .node(node) = object.primitive, let field = fontKey(key, node: node) else { return nil }
        return context.font(field == "FONTID" ? node.font : Int(node.properties[field] ?? "") ?? 0)
    }

    public static func setting(_ fields: [String: String], in objects: [LibraryObject], _ context: LibraryPropertyContext) throws -> [LibraryObject] {
        guard !objects.isEmpty else { throw CommandError.invalidArgument("Select at least one object") }
        let schema = shared(objects, context)
        let components = ["family", "size", "bold", "italic", "underline"]
        var fontKeys: [String: String] = [:]
        for field in schema { if case .font = field.kind {
            for component in components { fontKeys[field.key + " " + component] = field.key }
        } }
        for key in fields.keys {
            let name = fontKeys[key] ?? key
            guard let field = schema.first(where: { $0.key == name }), field.editable else {
                throw CommandError.refused(reason: "\(key) is not editable for every selected object")
            }
            if fontKeys[key] != nil, fields[name] != nil { throw CommandError.invalidArgument("Edit either \(name) or its components") }
        }
        return try objects.map { original in
            var value = original
            try set(fields.filter { fontKeys[$0.key] == nil }, in: &value, context)
            for key in Set(fields.keys.compactMap { fontKeys[$0] }) {
                guard var font = font(key, in: original, context: context), case var .node(node) = value.primitive, let field = fontKey(key, node: node) else {
                    throw CommandError.refused(reason: "\(key) is unavailable")
                }
                if let family = fields[key + " family"] { font.name = family }
                if let size = fields[key + " size"] {
                    guard let size = PropertyFormat.parse(size, locale: context.locale), size > 0 else { throw CommandError.invalidArgument("\(key) size: enter positive points") }
                    font.size = size
                }
                for component in ["bold", "italic", "underline"] { if let text = fields[key + " " + component] {
                    guard ["Yes", "No"].contains(text) else { throw CommandError.invalidArgument("\(key) \(component): enter Yes or No") }
                    if component == "bold" { font.bold = text == "Yes" } else if component == "italic" { font.italic = text == "Yes" } else { font.underline = text == "Yes" }
                } }
                if font != self.font(key, in: original, context: context) {
                    let id = context.fontID(font)
                    if field == "FONTID" { node.font = id } else { node.properties[field] = String(id) }
                    value.primitive = .node(node)
                }
            }
            return value
        }
    }
}

extension SheetInteraction {
    public static func propertyObject(_ id: SchematicNodeID, in sheet: Schematic) throws -> LibraryObject {
        guard let node = sheet.nodes[id] else { throw CommandError.invalidArgument("Missing selected record") }
        return .init(.node(node), parameters: LibraryProperties.ownedParameters(id, in: sheet).compactMap { sheet.nodes[$0] })
    }

    public static func propertyEdits(_ value: LibraryObject, original: LibraryObject, id: SchematicNodeID, in sheet: Schematic,
                                     fonts: [SchematicFont], parameterIndices: [Int?]? = nil) throws -> [SchematicEdit] {
        guard case var .node(node) = value.primitive, case let .node(before) = original.primitive else { throw CommandError.invalidArgument("Expected schematic record") }
        var transforms: [SchematicEdit] = []
        if before.record == .component {
            let offset = try LibraryInteraction.offset(from: before.location, to: node.location)
            if offset != .init() { transforms.append(.move([id], dx: offset.x, dy: offset.y)) }
            // Turned first, then mirrored, as Altium stores `ORIENTATION` and `ISMIRRORED` (B1813): a mirror keeps the orientation, a
            // turn of a mirrored part counts back, the texts take Altium's orientation and justification.
            let turns = ((before.mirrored ? before.orientation - node.orientation : node.orientation - before.orientation) % 4 + 4) % 4
            if turns != 0 { transforms.append(.rotate([id], quarterTurns: turns, pivot: node.location)) }
            if before.mirrored != node.mirrored { transforms.append(.mirror([id], axis: node.location.x)) }
            // Transform the owned records with the part after applying text/metadata edits in their original coordinates.
            node.location = before.location; node.orientation = before.orientation; node.mirrored = before.mirrored
            for key in ["ORIENTATION", "ISMIRRORED"] { node.properties[key] = before.properties[key] }
        }
        var edits: [SchematicEdit] = node == before ? [] : [.replace(id, node, fonts: fonts)]
        let ids = LibraryProperties.ownedParameters(id, in: sheet)
        let supplied = parameterIndices ?? value.parameters.indices.map { $0 < ids.count ? $0 : nil }
        let indices = supplied + Array<Int?>(repeating: nil, count: max(0, value.parameters.count - supplied.count))
        guard indices.count == value.parameters.count, indices.compactMap({ $0 }).allSatisfy({ ids.indices.contains($0) }) else {
            throw CommandError.invalidArgument("Missing owned parameter identities")
        }
        let retained = Set(indices.compactMap { $0 })
        guard retained.count == indices.compactMap({ $0 }).count else {
            throw CommandError.invalidArgument("Duplicate owned parameter identities")
        }
        let removed = ids.indices.filter { !retained.contains($0) }.map { ids[$0] }
        if !removed.isEmpty { edits.append(.remove(removed)) }
        for (i, parameter) in value.parameters.enumerated() {
            if let index = indices[i] {
                if parameter != sheet.nodes[ids[index]] { edits.append(.replace(ids[index], parameter, fonts: fonts)) }
            } else { var p = parameter; p.parent = id; edits.append(.add(p, fonts: fonts)) }
        }
        return edits + transforms
    }

    public static func properties(_ ids: [SchematicNodeID], in sheet: Schematic, fields: [String: String], context: LibraryPropertyContext) throws -> [SchematicEdit] {
        let context = LibraryProperties.sheetContext(sheet, selected: nil, info: nil, context: context)
        let ids = Array(Set(ids)).sorted { $0.slot < $1.slot }
        let originals = try ids.map { try propertyObject($0, in: sheet) }
        let values = try LibraryProperties.setting(fields, in: originals, context)
        return try propertyEdits(values, originals: originals, ids: ids, in: sheet, fonts: context.fonts + context.added.fonts, fields: fields, context: context)
    }

    /// Owners precede descendants; an unchanged draft field keeps the value an earlier owner edit produced.
    public static func propertyEdits(_ values: [LibraryObject], originals: [LibraryObject], ids: [SchematicNodeID],
                                     in sheet: Schematic, fonts: [SchematicFont], fields: [String: String] = [:],
                                     context: LibraryPropertyContext = .init(unit: .mil)) throws -> [SchematicEdit] {
        guard values.count == ids.count, originals.count == ids.count, Set(ids).count == ids.count,
              ids.allSatisfy({ sheet.drawingOrder.contains($0) }) else { throw CommandError.invalidArgument("Missing selected property identities") }
        let indices = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($0.element, $0.offset) })
        let batches = try sheet.drawingOrder.compactMap { id -> [SchematicEdit]? in
            guard let i = indices[id] else { return nil }
            return try propertyEdits(values[i], original: originals[i], id: id, in: sheet, fonts: fonts)
        }
        guard ids.count > 1, batches.joined().contains(where: {
            switch $0 { case .move, .rotate, .mirror: true; default: false }
        }) else { return batches.flatMap { $0 } }
        var current = sheet, result: [SchematicEdit] = []
        current.nodes = current.nodes.forked()
        for (id, edits) in zip(sheet.drawingOrder.filter { indices[$0] != nil }, batches) {
            for var edit in edits {
                if case let .replace(target, value, fonts) = edit, let before = sheet.nodes[target], let after = current.nodes[target] {
                    var node = value
                    if node.location.x == before.location.x { node.location.x = after.location.x }
                    if node.location.y == before.location.y { node.location.y = after.location.y }
                    if node.content == before.content { node.content = after.content }
                    if node.orientation == before.orientation { node.orientation = after.orientation }
                    if node.mirrored == before.mirrored { node.mirrored = after.mirrored }
                    if node.justification == before.justification { node.justification = after.justification }
                    for key in Set(before.properties.keys).union(after.properties.keys) where node.properties[key] == before.properties[key] {
                        node.properties[key] = after.properties[key]
                    }
                    edit = .replace(target, node, fonts: fonts)
                }
                current = try edit.apply(to: current)
                result.append(edit)
            }
            // An explicit value still wins when it equalled the child's original value before its owner transformed it.
            if !fields.isEmpty {
                let original = try propertyObject(id, in: current)
                let value = try LibraryProperties.setting(fields, in: [original], context)[0]
                for edit in try propertyEdits(value, original: original, id: id, in: current, fonts: fonts) {
                    current = try edit.apply(to: current); result.append(edit)
                }
            }
        }
        return result
    }
}

extension LibraryInteraction {
    public static func propertyObject(_ id: LibraryObjectID, in item: EditableLibraryItem) throws -> LibraryObject {
        guard let primitive = primitive(id, in: item) else { throw CommandError.refused(reason: "This object has no supported property editor; fractional contours are preserved") }
        if case let .node(node) = id, let sheet = item.schematic {
            // Owned parameters must not give a library root the placed-part schema.
            if node == sheet.drawingOrder.first, sheet.nodes[node]?.record == .component { return .init(primitive) }
            return try SheetInteraction.propertyObject(node, in: sheet)
        }
        let stack: PadStack?
        if case let .pad(pad) = primitive, let index = pad.stack { stack = item.board?.padStacks[Int(index)] } else { stack = nil }
        return .init(primitive, stack: stack)
    }

    public static func properties(_ ids: [LibraryObjectID], item itemID: EditableLibraryItemID, in item: EditableLibraryItem,
                                  fields: [String: String], context: LibraryPropertyContext, parameters: [SchematicNode]? = nil, parameterIndices: [Int?]? = nil) throws -> [LibraryEdit] {
        var seen = Set<LibraryObjectID>()
        let ids = ids.filter { seen.insert($0).inserted }
        let originals = try ids.map { try propertyObject($0, in: item) }
        guard parameters == nil && parameterIndices == nil || ids.count == 1 else { throw CommandError.invalidArgument("Owned parameters need one selected object") }
        var values = try LibraryProperties.setting(fields, in: originals, context)
        if let parameters { values[0].parameters = parameters }
        let fonts = context.fonts + context.added.fonts
        return try ids.indices.flatMap { try propertyEdits(values[$0], original: originals[$0], id: ids[$0], item: itemID, in: item, fonts: fonts, parameterIndices: parameterIndices) }
    }

    public static func propertyEdits(_ value: LibraryObject, original: LibraryObject, id: LibraryObjectID, item itemID: EditableLibraryItemID,
                                     in item: EditableLibraryItem, fonts: [SchematicFont], parameterIndices: [Int?]? = nil) throws -> [LibraryEdit] {
        var edits = value.primitive == original.primitive && value.stack == original.stack ? [] : LibraryProperties.edits(value, original: original, item: itemID, object: id, fonts: fonts)
        if case let .node(owner) = id, let sheet = item.schematic {
            let parameters = LibraryProperties.ownedParameters(owner, in: sheet)
            // A library root's property schema omits parameters; keep them unless explicitly supplied.
            if owner == sheet.drawingOrder.first, sheet.nodes[owner]?.record == .component,
               original.parameters.isEmpty && value.parameters.isEmpty && parameterIndices == nil { return edits }
            let supplied = parameterIndices ?? value.parameters.indices.map { $0 < parameters.count ? $0 : nil }
            let indices = supplied + Array<Int?>(repeating: nil, count: max(0, value.parameters.count - supplied.count))
            guard indices.count == value.parameters.count, indices.compactMap({ $0 }).allSatisfy({ parameters.indices.contains($0) }) else {
                throw CommandError.invalidArgument("Missing owned parameter identities")
            }
            let retained = Set(indices.compactMap { $0 })
            guard retained.count == indices.compactMap({ $0 }).count else {
                throw CommandError.invalidArgument("Duplicate owned parameter identities")
            }
            let removed = parameters.indices.filter { !retained.contains($0) }.map { LibraryObjectID.node(parameters[$0]) }
            if !removed.isEmpty { edits.append(.delete(itemID, removed)) }
            // B1797: a pin moved or turned in Properties carries its parameters, as a drag does (moved, then turned about it).
            var shift = SchematicPoint(), turns = 0, pivot = SchematicPoint()
            if case let .node(after) = value.primitive, case let .node(before) = original.primitive, case let .pin(_, was, _, _) = before.content,
               case let .pin(_, now, _, _) = after.content {
                shift = try LibraryInteraction.offset(from: before.location, to: after.location)
                turns = ((now & 3) - (was & 3) + 4) % 4; pivot = after.location
            }
            var used = indices.contains(nil) ? Set(sheet.nodes.ids.compactMap { sheet.nodes[$0]?.uniqueID }) : []
            var carried: [LibraryObjectID] = []
            for (j, parameter) in value.parameters.enumerated() {
                var parameter = parameter; parameter.parent = owner
                if let index = indices[j] {
                    if sheet.nodes[parameters[index]] != parameter { edits.append(.replaceObject(itemID, .node(parameters[index]), .node(parameter), fonts: fonts)) }
                    carried.append(.node(parameters[index]))
                } else {
                    var p = parameter
                    p.properties["UNIQUEID"] = SchematicNode.newUniqueID(avoiding: used); used.insert(p.uniqueID)
                    // A new row sits on the pin where it now is.
                    p.location = try LibraryInteraction.offset(from: .init(x: -shift.x, y: -shift.y), to: p.location)
                    edits.append(.insertObject(itemID, .node(p), fonts: fonts))
                }
            }
            if !carried.isEmpty, shift != .init() { edits.append(.move(itemID, carried, dx: shift.x, dy: shift.y)) }
            if !carried.isEmpty, turns != 0 { edits.append(.rotate(itemID, carried, quarterTurns: turns, pivot: pivot)) }
        }
        return edits
    }
}

/// Canvas-only pick restrictions. Disabled kinds do not affect rendering or document bytes.
public struct SelectionFilter: Sendable, Equatable {
    public var disabled: Set<String>
    public init(disabled: Set<String> = []) { self.disabled = disabled }
    public func allows(_ kind: String) -> Bool { !disabled.contains(kind) }
    public static func kind(_ id: SchematicNodeID, in sheet: Schematic) -> String {
        sheet.nodes[id].map { LibraryProperties.kind(.init(.node($0))) } ?? "Unknown"
    }
    public static func kind(_ id: LibraryObjectID, in item: EditableLibraryItem) -> String {
        if case .region = id { return "Region" }
        return LibraryInteraction.primitive(id, in: item).map { LibraryProperties.kind(.init($0)) } ?? "Unknown"
    }
}
