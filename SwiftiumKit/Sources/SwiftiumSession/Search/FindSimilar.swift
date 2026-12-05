import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel

/// Search uses the same property assembly as the inspector, including exact values behind rounded display text.
public enum FindSimilar {
    public enum Mode: String, CaseIterable, Codable, Sendable { case any, same, different, range }
    public struct Rule: Equatable, Codable, Sendable {
        public var key: String
        public var mode: Mode
        public var value: String
        public var minimum: Double?
        public var maximum: Double?
        public init(_ key: String, mode: Mode = .any, value: String = "", minimum: Double? = nil, maximum: Double? = nil) {
            self.key = key; self.mode = mode; self.value = value; self.minimum = minimum; self.maximum = maximum
        }
    }
    public struct Match: Hashable, Codable, Sendable {
        public var path: String
        public var item: EditableLibraryItemID?
        public var itemName: String?
        public var id: LibraryObjectID
        public var kind: String
        public var name: String
        public var instance: Int? = nil
        public var copy: String? = nil
    }
    public struct Object: Sendable {
        public var match: Match
        public var properties: [LibraryProperty]
        public init(path: String, item: EditableLibraryItemID? = nil, itemName: String? = nil, id: LibraryObjectID, value: LibraryObject, context: LibraryPropertyContext) {
            let info = LibraryProperties.info(value, context)
            match = .init(path: path, item: item, itemName: itemName, id: id, kind: LibraryProperties.kind(value), name: info.title)
            properties = LibraryProperties.fields(value, context)
        }
        fileprivate init(path: String, item: EditableLibraryItemID, itemName: String, id: RegionID, region: Region, board: Board, context: LibraryPropertyContext) {
            properties = LibraryProperties.fields(region, in: board, context)
            match = .init(path: path, item: item, itemName: itemName, id: .region(id), kind: "Region", name: context.layerName(region.header.layer))
        }
        /// Project search reads the selected variant's resolved values; the editable source records remain untouched.
        public func effective(_ component: CompiledProject.Component, copy: String? = nil) -> Object {
            var object = self
            object.match.instance = component.instance; object.match.copy = copy; object.match.name = component.designator
            func set(_ key: String, _ value: String, group: String = "General") {
                if let index = object.properties.firstIndex(where: { $0.key == key }) {
                    object.properties[index].value = value; object.properties[index].comparison = nil
                } else { object.properties.append(.init(key: key, group: group, kind: .text, editable: false, value: value)) }
            }
            set("Designator", component.designator); set("Comment", component.comment)
            set("Library reference", component.libraryReference); set("Footprint", component.footprint)
            for (name, value) in component.parameters.sorted(by: { $0.key < $1.key }) where name.caseInsensitiveCompare("Comment") != .orderedSame {
                set("Parameter: " + name, value, group: "Parameters")
            }
            return object
        }
        public var rules: [Rule] {
            [.init("Kind", mode: .same, value: match.kind)] + properties.map { .init($0.key, value: $0.comparison ?? $0.value) }
        }
    }
    /// Numeric ranges use ticks for lengths, degrees for angles, and stored codes for numeric choices (wire line width: 0...3).
    public static func number(_ field: LibraryProperty) -> Double? {
        if let exact = field.comparison.flatMap(Double.init) { return exact }
        let locale = Locale(identifier: "en_US_POSIX")
        switch field.kind {
        case .length: return PropertyFormat.parseLength(field.value, .mil, locale: locale).map(Double.init)
        case .angle: return PropertyFormat.parse(field.value, suffix: "°", locale: locale)
        case .integer: return Double(field.value)
        case .percent: return PropertyFormat.parse(field.value, suffix: "%", locale: locale)
        case .choice where field.key == "Line width":
            return ["Smallest": 0, "Small": 1, "Medium": 2, "Large": 3][field.value].map(Double.init)
        default: return nil
        }
    }
    public static func matches(_ objects: [Object], rules: [Rule]) throws -> [Match] {
        for rule in rules where rule.mode == .range {
            guard rule.minimum != nil || rule.maximum != nil,
                  rule.minimum?.isFinite != false, rule.maximum?.isFinite != false,
                  rule.minimum ?? -.infinity <= rule.maximum ?? .infinity else {
                throw CommandError.invalidArgument("\(rule.key): enter an ordered numeric range")
            }
        }
        return objects.filter { object in
            rules.allSatisfy { rule in
                if rule.mode == .any { return true }
                let field = object.properties.first { $0.key == rule.key }
                let value = rule.key == "Kind" ? object.match.kind : field.map { $0.comparison ?? $0.value }
                guard let value else { return false }
                switch rule.mode {
                case .any: return true
                case .same: return value == rule.value
                case .different: return value != rule.value
                case .range:
                    guard let field, let n = number(field), n.isFinite else { return false }
                    return n >= rule.minimum ?? -.infinity && n <= rule.maximum ?? .infinity
                }
            }
        }.map(\.match)
    }
    /// The Kind a search requires (its Kind rule set to Same): objects of other kinds can never match.
    public static func requiredKind(_ rules: [Rule]) -> String? { rules.first { $0.key == "Kind" && $0.mode == .same }?.value }
    /// `kind`: only objects of that kind, the others skipped before their properties are built (most of a search's cost).
    public static func objects(in sheet: Schematic, path: String, compiled: CompiledProject? = nil, instance: Int? = nil, selected: Set<SchematicNodeID>? = nil, kind: String? = nil) -> [Object] {
        if let instance, let compiled, !compiled.instances.indices.contains(instance) { return [] }
        var base = LibraryProperties.context(.mil); base.locale = Locale(identifier: "en_US_POSIX")
        let typed = SchematicObjects(sheet)
        var parameters: [SchematicNodeID: [SchematicNode]] = [:]
        for id in sheet.drawingOrder {
            if let node = sheet.nodes[id], let parent = node.parent, [.parameter, .designator].contains(node.record) { parameters[parent, default: []].append(node) }
        }
        return sheet.drawingOrder.compactMap { id in
            guard selected?.contains(id) ?? true, let node = sheet.nodes[id], node.record != .sheet, SchematicPicker.owner(of: id, in: sheet) == id else { return nil }
            if let kind, LibraryProperties.kind(.init(.node(node), parameters: [])) != kind { return nil }
            let info = ObjectInfo.schematic(id, in: sheet, sheetName: URL(filePath: path).lastPathComponent, compiled: compiled, file: URL(filePath: path).lastPathComponent, instance: instance, objects: typed)
            var context = LibraryProperties.sheetContext(sheet, selected: id, info: info, context: base)
            context.editingComponent = node.record == .component
            var object = Object(path: path, id: .node(id), value: .init(.node(node), parameters: parameters[id] ?? []), context: context)
            if let instance, let compiled {
                let placed = compiled.instances[instance]
                object.match.instance = instance; object.match.copy = placed.channel == nil ? nil : placed.path
                if let component = compiled.components.first(where: { $0.instance == instance && $0.id == id }) {
                    object = object.effective(component, copy: object.match.copy)
                }
            }
            return object
        }
    }
    public static func objects(in library: EditableLibrary, path: String, item selected: EditableLibraryItemID? = nil, selected objects: Set<LibraryObjectID>? = nil) -> [Object] {
        library.order.filter { selected == nil || selected == $0 }.flatMap { itemID -> [Object] in
            guard let item = library.items[itemID] else { return [] }
            let root = item.schematic.flatMap { s in s.drawingOrder.first.flatMap { s.nodes[$0] } }
            let parts = max(1, (Int(root?.properties["PARTCOUNT"] ?? "") ?? 2) - 1)
            let modes = max(1, Int(root?.properties["DISPLAYMODECOUNT"] ?? "") ?? 1)
            var context = LibraryProperties.context(.mil, fonts: item.fonts, partCount: parts, modeCount: modes, board: item.board, editingSymbol: item.schematic != nil)
            context.locale = Locale(identifier: "en_US_POSIX")
            let metadata: Set<SchematicRecord> = [.component, .sheet, .template, .implementationList, .implementation, .mapDefinerList, .mapDefiner, .implementationParameters, .objectDefinition]
            var ids: [LibraryObjectID] = item.schematic.map { sheet in
                sheet.drawingOrder.compactMap { id in
                    guard let node = sheet.nodes[id], let record = node.record, !metadata.contains(record),
                          node.parent.flatMap({ sheet.nodes[$0]?.record }).map({ !metadata.contains($0) || $0 == .component }) ?? true else { return nil }
                    return .node(id)
                }
            } ?? []
            if let b = item.board {
                ids += b.tracks.ids.map(LibraryObjectID.track) + b.arcs.ids.map(LibraryObjectID.arc) + b.pads.ids.map(LibraryObjectID.pad)
                ids += b.vias.ids.map(LibraryObjectID.via) + b.fills.ids.map(LibraryObjectID.fill) + b.texts.ids.map(LibraryObjectID.text) + b.regions.ids.map(LibraryObjectID.region)
            }
            return ids.compactMap { id in
                guard objects?.contains(id) ?? true else { return nil }
                if case let .region(regionID) = id, let board = item.board, let region = board.regions[regionID] {
                    return Object(path: path, item: itemID, itemName: item.name, id: regionID, region: region, board: board, context: context)
                }
                guard let primitive = LibraryInteraction.primitive(id, in: item) else { return nil }
                let stack: PadStack? = if case let .pad(pad) = primitive { pad.stack.flatMap { Int($0) < (item.board?.padStacks.count ?? 0) ? item.board?.padStacks[Int($0)] : nil } } else { nil }
                let parameters: [SchematicNode] = if case let .node(node) = id, let sheet = item.schematic { LibraryProperties.ownedParameters(node, in: sheet).compactMap { sheet.nodes[$0] } } else { [] }
                return Object(path: path, item: itemID, itemName: item.name, id: id, value: .init(primitive, stack: stack, parameters: parameters), context: context)
            }
        }
    }
}

extension ProjectSession {
    /// Reads edited session snapshots, never just the last saved bytes. A missing sheet refuses whole-project scope. `kind`:
    /// only that kind (`FindSimilar.requiredKind`). A sheet's objects are kept until its version, the compile or `kind` changes.
    public func similarObjects(paths: Set<String>? = nil, kind: String? = nil) async throws -> [FindSimilar.Object] {
        let selected = paths.map { Set($0.map(DocumentStore.locator)) }
        if let selected {
            guard selected.isSubset(of: Set(sheets.map { DocumentStore.locator($0.path) })) else { throw CommandError.invalidArgument("The sheet is not in this project") }
            if selected.isEmpty { return [] }
        }
        if selected == nil, let lost = references.first(where: { $0.kind == "schdoc" && $0.status != .found }) {
            throw CommandError.refused(reason: "\(lost.path) is \(lost.status): search needs every project sheet")
        }
        let snapshot = try? await self.snapshot()
        var seen = Set<String>(), result: [FindSimilar.Object] = []
        for url in sheets where selected == nil || selected!.contains(DocumentStore.locator(url.path)) {
            let locator = DocumentStore.locator(url.path)
            guard seen.insert(locator).inserted else { continue }
            let version = try await sheetEditor(at: url.path).current
            if let kept = similarCache[locator], kept.token == version.token, kept.compile == snapshot?.id, kept.kind == kind { result += kept.objects; continue }
            let objects = FindSimilar.objects(in: version.document.schematic, path: url.path, compiled: snapshot?.compiled, kind: kind)
            similarCache[locator] = (version.token, snapshot?.id, kind, objects)
            result += objects
        }
        return result
    }
    public func findSimilar(_ rules: [FindSimilar.Rule], paths: Set<String>? = nil) async throws -> [FindSimilar.Match] {
        try await FindSimilar.matches(similarObjects(paths: paths, kind: FindSimilar.requiredKind(rules)), rules: rules)
    }
}
