import Foundation

/// Altium schematic record numbers (checked against sample boards).
/// Only the decoder and the typed views below should name the numbers; every other reader uses these cases or the views.
public enum SchematicRecord: Int, Sendable, CaseIterable {
    case component = 1, pin, ieeeSymbol, label, bezier, polyline, polygon, ellipse, pie, roundRectangle, ellipticalArc, arc, line, rectangle,
         sheetSymbol, sheetEntry, powerPort, port
    case noERC = 22, netLabel = 25, bus, wire, textFrame, junction, image, sheet, sheetName, sheetFileName, designator
    case busEntry = 37, template = 39, parameter = 41, parameterSet = 43, implementationList, implementation, mapDefinerList, mapDefiner,
         implementationParameters
    case objectDefinition = 129, note = 209, harnessConnector = 215, harnessEntry, harnessType, signalHarness, blanket = 225, hyperlink
}

extension SchematicNode {
    public var record: SchematicRecord? { SchematicRecord(rawValue: recordKind) }
    public var uniqueID: String { properties["UNIQUEID"] ?? "" }
    /// Eight random capitals (Altium's `UNIQUEID` form) not in `used`.
    public static func newUniqueID(avoiding used: Set<String>) -> String {
        var value: String
        repeat { value = String((0..<8).map { _ in Character(UnicodeScalar(UInt8.random(in: 65...90))) }) } while used.contains(value)
        return value
    }
    func string(_ key: String) -> String { properties[key] ?? "" }
    func flag(_ key: String, default fallback: Bool = false) -> Bool { properties[key].map { ["T", "TRUE"].contains($0.uppercased()) } ?? fallback }
    func int(_ key: String, default fallback: Int = 0) -> Int { properties[key].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } ?? fallback }
    var text: String { if case let .text(value) = content { value } else { string("TEXT") } }
    /// A coordinate property in ticks (whole 10 mil units plus `_FRAC`), 0 when missing, such as a round rectangle's
    /// `CORNERXRADIUS`. Set: an unchanged value and a zero fraction stay unwritten (unless the file had one), as Altium omits
    /// zero values.
    public subscript(coordinate key: String) -> Int64 {
        get { Int64(int(key)) &* 100_000 &+ Int64(int(key + "_FRAC")) }
        set {
            guard newValue != self[coordinate: key] else { return }
            properties[key] = String(newValue / 100_000)
            let fraction = newValue % 100_000
            if fraction != 0 || properties[key + "_FRAC"] != nil { properties[key + "_FRAC"] = String(fraction) }
        }
    }
    /// A blanket's `LOCATION` and `CORNER`: the bounds of its vertices (as Altium stores them).
    public mutating func fitBlanketBounds() {
        guard case let .path(p, _) = content, !p.isEmpty else { return }
        location = .init(x: p.map(\.x).min()!, y: p.map(\.y).min()!)
        self[coordinate: "CORNER.X"] = p.map(\.x).max()!; self[coordinate: "CORNER.Y"] = p.map(\.y).max()!
    }
}

/// Pin `ELECTRICAL` (0 is written as a missing key).
public enum SchematicElectricalType: Int, Sendable { case input, inputOutput, output, openCollector, passive, hiZ, openEmitter, power }
/// Port and sheet entry `IOTYPE`.
public enum SchematicIOType: Int, Sendable { case unspecified, output, input, bidirectional }
/// Sheet entry and harness `SIDE`.
public enum SchematicSide: Int, Sendable { case left, right, top, bottom }

/// Record 41. Owned by a component, pin, port, sheet symbol, directive, model, or the sheet itself (sheet parameters).
public struct SchematicParameter: Sendable, Equatable {
    public var id: SchematicNodeID, owner: SchematicNodeID?
    public var name, value: String
    public var hidden: Bool
    public init?(_ id: SchematicNodeID, _ node: SchematicNode) {
        guard node.record == .parameter else { return nil }
        self.id = id; owner = node.parent; name = node.string("NAME"); value = node.text; hidden = node.hidden
    }
}

/// Record 2. `location` is the body end; `hotspot` (location plus length along the orientation) is where wires connect.
public struct SchematicPin: Sendable, Equatable {
    public var id: SchematicNodeID, owner: SchematicNodeID?
    public var designator, name: String
    /// Nil for a value outside Altium's eight types (kept in properties).
    public var electrical: SchematicElectricalType?
    public var location, hotspot: SchematicPoint
    /// 0 right, 1 up, 2 left, 3 down: the direction from the body to the hotspot.
    public var orientation: Int
    public var length: Int64
    /// Owner part (`OWNERPARTID`), -1 for all parts.
    public var part: Int
    public var hidden: Bool
    public init?(_ id: SchematicNodeID, _ node: SchematicNode) {
        guard node.record == .pin, case let .pin(length, flags, name, designator) = node.content else { return nil }
        self.id = id; owner = node.parent; self.designator = designator; self.name = name
        electrical = SchematicElectricalType(rawValue: node.int("ELECTRICAL"))
        location = node.location; orientation = flags & 3; self.length = length; part = node.part
        hidden = flags & 4 != 0 || node.hidden
        let (dx, dy): (Int64, Int64) = [(1, 0), (0, 1), (-1, 0), (0, -1)][orientation]
        hotspot = .init(x: location.x &+ dx &* length, y: location.y &+ dy &* length)
    }
}

/// Record 45 under the component's implementation list (44): one footprint, simulation, signal-integrity or 3D model link.
public struct SchematicImplementation: Sendable, Equatable {
    public var id: SchematicNodeID
    public var modelName, modelType, description: String
    /// The default model of its type.
    public var isCurrent: Bool
    /// Footprint pin map (records 46/47): symbol pin designator to its pad designators, only for mapped pins.
    public var pinMap: [String: [String]] = [:]
    public init?(_ id: SchematicNodeID, _ node: SchematicNode) {
        guard node.record == .implementation else { return nil }
        self.id = id; modelName = node.string("MODELNAME"); modelType = node.string("MODELTYPE"); description = node.string("DESCRIPTION")
        isCurrent = node.flag("ISCURRENT")
    }
}

/// Record 1, one placed part (a multi-part component has one record per placed part).
public struct SchematicComponent: Sendable, Equatable {
    public var id: SchematicNodeID
    /// As drawn: the designator text plus the part letter of a multi-part component (`U6A`).
    public var designator: String
    /// The designator text (record 34) without the part letter, empty when there is none.
    public var reference: String
    /// The `Comment` parameter with `=Name` resolved through the component and sheet parameters.
    public var comment: String
    public var libraryReference, designItemID, description, uniqueID: String
    public var sourceLibrary, libraryPath, databaseTable, itemGUID, revisionGUID: String
    /// Number of parts (`PARTCOUNT` is parts plus one) and the part this record shows (1-based).
    public var partCount, currentPart: Int
    /// `COMPONENTKIND`: 0 standard, 1 mechanical, 2 graphical, 3 and 4 net tie.
    public var kind: Int
    public var parameters: [SchematicParameter]
    public var implementations: [SchematicImplementation]
    public var isGraphical: Bool { kind == 2 }
    /// The current PCB footprint, else the first one.
    public var footprint: String? { footprintModel?.modelName }
    public var footprintModel: SchematicImplementation? {
        let footprints = implementations.filter { $0.modelType.uppercased() == "PCBLIB" }
        return footprints.first { $0.isCurrent } ?? footprints.first
    }
    /// The pads of a pin on the current footprint: its pin map entry, else the designator split at commas (Altium
    /// netlists `2,74` as pads 2 and 74: bunny_brain J1, RT_SUPER_C1 X2).
    public func pads(ofPin designator: String) -> [String] {
        if let mapped = footprintModel?.pinMap[designator] { return mapped }
        let parts = designator.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return parts.count > 1 ? parts : [designator]
    }
    /// Altium's part letter, A for part 1; nil for a single part and beyond Z (unverified).
    public static func partLetter(_ part: Int, of count: Int) -> String? {
        count > 1 && part >= 1 && part <= min(count, 26) ? String(UnicodeScalar(UInt8(64 + part))) : nil
    }
}

/// Record 27 wire, 26 bus or 218 signal harness: each vertex is a connection point.
public struct SchematicWire: Sendable, Equatable {
    public var id: SchematicNodeID
    public var record: SchematicRecord
    public var vertices: [SchematicPoint]
    public init?(_ id: SchematicNodeID, _ node: SchematicNode) {
        guard let record = node.record, [.wire, .bus, .signalHarness].contains(record), case let .path(points, _) = node.content else { return nil }
        self.id = id; self.record = record; vertices = points
    }
}

/// Record 37: a 45-degree stub from a wire end to a bus.
public struct SchematicBusEntry: Sendable, Equatable {
    public var id: SchematicNodeID
    public var wireEnd, busEnd: SchematicPoint
    public init?(_ id: SchematicNodeID, _ node: SchematicNode) {
        guard node.record == .busEntry, case let .path(points, _) = node.content, points.count == 2 else { return nil }
        self.id = id; wireEnd = points[0]; busEnd = points[1]
    }
}

/// Record 29, a stored connection dot.
public struct SchematicJunction: Sendable, Equatable {
    public var id: SchematicNodeID
    public var location: SchematicPoint
    public init?(_ id: SchematicNodeID, _ node: SchematicNode) {
        guard node.record == .junction else { return nil }
        self.id = id; location = node.location
    }
}

/// Record 25: names the net at its location (also the text anchor).
public struct SchematicNetLabel: Sendable, Equatable {
    public var id: SchematicNodeID
    public var text: String
    public var location: SchematicPoint
    public init?(_ id: SchematicNodeID, _ node: SchematicNode) {
        guard node.record == .netLabel else { return nil }
        self.id = id; text = node.text; location = node.location
    }
}

/// Record 18. Horizontal styles (0-3) extend in +X from `location`, vertical styles (4-7) in -Y; both ends can connect.
public struct SchematicPort: Sendable, Equatable {
    public var id: SchematicNodeID
    public var name: String
    public var ioType: SchematicIOType?
    public var location, otherEnd: SchematicPoint
    public var width, height: Int64
    public var style: Int
    public var harnessType: String
    public init?(_ id: SchematicNodeID, _ node: SchematicNode) {
        guard node.record == .port, case let .port(name, width, height, style) = node.content else { return nil }
        self.id = id; self.name = name; self.width = width; self.height = height; self.style = style
        ioType = SchematicIOType(rawValue: node.int("IOTYPE")); location = node.location; harnessType = node.string("HARNESSTYPE")
        otherEnd = style >= 4 ? .init(x: location.x, y: location.y &- width) : .init(x: location.x &+ width, y: location.y)
    }
}

/// Record 17: a power port names a global net; with `isCrossSheetConnector` it is an off-sheet connector instead.
public struct SchematicPowerPort: Sendable, Equatable {
    public var id: SchematicNodeID
    public var text: String
    /// Power style 0-10 (circle, arrow, bar, wave, power ground, signal ground, earth, GOST...); cross-sheet: 0 left, 1 right.
    public var style, orientation: Int
    public var location: SchematicPoint
    public var showNetName, isCrossSheetConnector: Bool
    public var isGlobal: Bool { !isCrossSheetConnector }
    public init?(_ id: SchematicNodeID, _ node: SchematicNode) {
        guard node.record == .powerPort, case let .power(text, style) = node.content else { return nil }
        self.id = id; self.text = text; self.style = style; orientation = node.orientation; location = node.location
        showNetName = node.flag("SHOWNETNAME", default: true); isCrossSheetConnector = node.flag("ISCROSSSHEETCONNECTOR")
    }
}

/// Record 22, an ERC suppression marker.
public struct SchematicNoERC: Sendable, Equatable {
    public var id: SchematicNodeID
    public var location: SchematicPoint
    public var isActive, suppressAll: Bool
    /// What a marker with `suppressAll` false silences: quoted violation names, and connection matrix pairs (`SEU_UNC`).
    public var errorKinds, connectionPairs: String
    /// A generic No ERC silences every message at its location: `SuppressAll=T`, or `SuppressAll=F` with no violation and no pair listed (Altium compile).
    public var silencesAll: Bool { suppressAll || (errorKinds.allSatisfy(\.isWhitespace) && connectionPairs.allSatisfy(\.isWhitespace)) }
    public init?(_ id: SchematicNodeID, _ node: SchematicNode) {
        guard node.record == .noERC else { return nil }
        self.id = id; location = node.location; isActive = node.flag("ISACTIVE", default: true); suppressAll = node.flag("SUPPRESSALL", default: true)
        errorKinds = node.string("ERRORKINDSETTOSUPPRESS"); connectionPairs = node.string("CONNECTIONPAIRSTOSUPPRESS")
    }
}

/// Record 28 text frame or 209 note.
public struct SchematicTextFrame: Sendable, Equatable {
    public var id: SchematicNodeID
    public var text: String
    public var location, corner: SchematicPoint
    public var isNote: Bool
    public init?(_ id: SchematicNodeID, _ node: SchematicNode) {
        guard node.record == .textFrame || node.record == .note, case let .rectangle(corner) = node.content else { return nil }
        self.id = id; text = node.string("TEXT"); location = node.location; self.corner = corner; isNote = node.record == .note
    }
}

/// Record 16 on a sheet symbol, or 216 on a harness connector: `distance` runs from the top (left and right sides) or
/// from the left (top and bottom), and `location` is the resulting point on the box edge.
public struct SchematicEntry: Sendable, Equatable {
    public var id: SchematicNodeID, owner: SchematicNodeID?
    public var name: String
    public var ioType: SchematicIOType?
    public var side: SchematicSide?
    public var distance: Int64
    public var location: SchematicPoint
    public var harnessType: String
    init(_ id: SchematicNodeID, _ node: SchematicNode, topLeft: SchematicPoint, size: SchematicPoint) {
        self.id = id; owner = node.parent; name = node.string("NAME"); harnessType = node.string("HARNESSTYPE")
        ioType = SchematicIOType(rawValue: node.int("IOTYPE")); side = SchematicSide(rawValue: node.int("SIDE"))
        // _FRAC1 distances: whole 100 mil steps plus millionths of a step (one step is 1,000,000 ticks).
        distance = Int64(node.int("DISTANCEFROMTOP")) &* 1_000_000 &+ Int64(node.int("DISTANCEFROMTOP_FRAC1"))
        location = switch side ?? .left {
        case .left: .init(x: topLeft.x, y: topLeft.y &- distance)
        case .right: .init(x: topLeft.x &+ size.x, y: topLeft.y &- distance)
        case .top: .init(x: topLeft.x &+ distance, y: topLeft.y)
        case .bottom: .init(x: topLeft.x &+ distance, y: topLeft.y &- size.y)
        }
    }
    /// The entry `node` on `box`, its sheet symbol or harness connector record.
    public init?(_ id: SchematicNodeID, _ node: SchematicNode, on box: SchematicNode) {
        guard [.sheetSymbol, .harnessConnector].contains(box.record), case let .rectangle(corner) = box.content else { return nil }
        self.init(id, node, topLeft: box.location, size: .init(x: corner.x &- box.location.x, y: box.location.y &- corner.y))
    }
}

/// Record 15 with its name (32), file name (33) and entries (16). `location` is the top-left corner.
public struct SchematicSheetSymbol: Sendable, Equatable {
    public var id: SchematicNodeID
    public var uniqueID: String
    public var location, size: SchematicPoint
    public var name, fileName: String?
    public var entries: [SchematicEntry]
    public var parameters: [SchematicParameter]
}

/// Record 215 with its harness type (217) and entries (216). `location` is the top-left corner.
public struct SchematicHarnessConnector: Sendable, Equatable {
    public var id: SchematicNodeID
    public var location, size: SchematicPoint
    public var side: SchematicSide?
    public var type: String?
    public var entries: [SchematicEntry]
}

extension Schematic {
    /// Every node a typed view accepts, in node order: `sheet.all(SchematicPin.init)`.
    public func all<T>(_ view: (SchematicNodeID, SchematicNode) -> T?) -> [T] {
        nodes.ids.compactMap { id in nodes[id].flatMap { view(id, $0) } }
    }
}

/// Read-only typed view of one sheet: ownership built once, so owned objects (parameters, designators, entries, models)
/// and `=Name` text resolve without rescanning the sheet.
public struct SchematicObjects: Sendable {
    public private(set) var sheet: Schematic
    private var owned: [SchematicNodeID: [SchematicNodeID]] = [:]
    /// The first value of each upper-cased parameter name per owner.
    private var values: [SchematicNodeID: [String: String]] = [:]

    private var parameterIDs: [SchematicNodeID: [SchematicNodeID]] = [:]

    public init(_ sheet: Schematic) {
        self.sheet = sheet
        for id in sheet.nodes.ids {
            guard let node = sheet.nodes[id], let parent = node.parent else { continue }
            owned[parent, default: []].append(id)
            if node.record == .parameter { parameterIDs[parent, default: []].append(id) }
            // The typed value (an edit or placement sets it; `TEXT` follows on save); a parameter without one has no value.
            if node.record == .parameter, let name = node.properties["NAME"], !node.text.isEmpty || node.properties["TEXT"] != nil, values[parent]?[name.uppercased()] == nil {
                values[parent, default: [:]][name.uppercased()] = node.text
            }
        }
    }

    /// The same owners and parameter values over `sheet`, a later version whose records kept them (a drag step: editor-ux I1,
    /// no whole-sheet pass per step).
    public func over(_ sheet: Schematic) -> SchematicObjects { var objects = self; objects.sheet = sheet; return objects }

    /// Updates ownership and parameter values from the records an edit named, without reading unrelated geometry.
    public func updating(to next: Schematic, touched: Set<SchematicNodeID>) -> SchematicObjects {
        var result = self, parents = Set<SchematicNodeID>(), owners = Set<SchematicNodeID>()
        for id in touched.sorted(by: { $0.slot < $1.slot }) {
            let old = sheet.nodes[id], new = next.nodes[id]
            if old?.parent != new?.parent {
                if let parent = old?.parent { result.owned[parent]?.removeAll { $0 == id } }
                if let parent = new?.parent { result.owned[parent, default: []].append(id); owners.insert(parent) }
            }
            if old?.record == .parameter, let parent = old?.parent {
                result.parameterIDs[parent]?.removeAll { $0 == id }; parents.insert(parent)
            }
            if new?.record == .parameter, let parent = new?.parent {
                result.parameterIDs[parent, default: []].append(id); parents.insert(parent)
            }
        }
        for parent in owners { result.owned[parent]?.sort { $0.slot < $1.slot } }
        for parent in parents {
            result.parameterIDs[parent]?.sort { $0.slot < $1.slot }
            result.values[parent] = [:]
            for id in result.parameterIDs[parent] ?? [] {
                guard let node = next.nodes[id], let name = node.properties["NAME"], !node.text.isEmpty || node.properties["TEXT"] != nil,
                      result.values[parent]?[name.uppercased()] == nil else { continue }
                result.values[parent, default: [:]][name.uppercased()] = node.text
            }
        }
        result.sheet = next
        return result
    }

    public func children(of id: SchematicNodeID) -> [SchematicNodeID] { owned[id] ?? [] }
    func children<T>(of id: SchematicNodeID, _ view: (SchematicNodeID, SchematicNode) -> T?) -> [T] {
        children(of: id).compactMap { child in sheet.nodes[child].flatMap { view(child, $0) } }
    }
    private func firstText(_ record: SchematicRecord, under id: SchematicNodeID) -> String? {
        children(of: id).lazy.compactMap { self.sheet.nodes[$0] }.first { $0.record == record }?.text
    }

    public func parameters(of owner: SchematicNodeID) -> [SchematicParameter] { children(of: owner, SchematicParameter.init) }
    /// Upper-cased name to value of an owner's parameters (first wins).
    public func parameterValues(of owner: SchematicNodeID) -> [String: String] { values[owner] ?? [:] }

    /// The owner rule of `=Name` text: the first value other than `*` among the parameters of `owner` and each of its owners
    /// (object, component, sheet), then `fallback` (upper-cased project and built-in values), then `*` when an owner had
    /// only that. Other text is returned as is; nil is unresolved. `TextResolver` (SwiftiumDerived) supplies the fallback;
    /// use it for anything shown. A nil owner starts at the sheet.
    public func resolve(_ text: String, owner: SchematicNodeID?, fallback: [String: String] = [:]) -> String? {
        guard text.first == "=" else { return text }
        let name = text.dropFirst().trimmingCharacters(in: .whitespaces).uppercased()
        var current = owner ?? sheet.drawingOrder.first, starred = false
        while let id = current {
            if let value = values[id]?[name] {
                if value != "*" { return value }
                starred = true
            }
            current = sheet.nodes[id]?.parent
        }
        return fallback[name] ?? (starred ? "*" : nil)
    }

    public func component(_ id: SchematicNodeID) -> SchematicComponent? {
        guard let node = sheet.nodes[id], node.record == .component else { return nil }
        let parameters = parameters(of: id)
        let reference = firstText(.designator, under: id) ?? ""
        // The shown part and library reference as typed (an edit sets those; the stored keys follow on save).
        let partCount = node.int("PARTCOUNT", default: 2) - 1
        let (part, libraryReference) = if case let .component(p, _, r) = node.content { (p, r) } else { (node.int("CURRENTPARTID", default: 1), node.string("LIBREFERENCE")) }
        let rawComment = parameters.first { $0.name.caseInsensitiveCompare("Comment") == .orderedSame }?.value ?? ""
        let models = children(of: id).filter { sheet.nodes[$0]?.record == .implementationList }.flatMap { children(of: $0, SchematicImplementation.init) }.map { model in
            var model = model
            for list in children(of: model.id) where sheet.nodes[list]?.record == .mapDefinerList {
                for definer in children(of: list) {
                    guard let node = sheet.nodes[definer], node.record == .mapDefiner else { continue }
                    let pin = node.string("DESINTF"), pads = (0..<node.int("DESIMPCOUNT")).map { node.string("DESIMP\($0)") }.filter { !$0.isEmpty }
                    if !pin.isEmpty, !pads.isEmpty { model.pinMap[pin] = pads }
                }
            }
            return model
        }
        return .init(id: id, designator: reference + (SchematicComponent.partLetter(part, of: partCount) ?? ""), reference: reference,
                     comment: resolve(rawComment, owner: id) ?? rawComment,
                     libraryReference: libraryReference, designItemID: node.string("DESIGNITEMID"),
                     description: node.string("COMPONENTDESCRIPTION"), uniqueID: node.uniqueID,
                     sourceLibrary: node.string("SOURCELIBRARYNAME"), libraryPath: node.string("LIBRARYPATH"),
                     databaseTable: node.string("DATABASETABLENAME"), itemGUID: node.string("ITEMGUID"), revisionGUID: node.string("REVISIONGUID"),
                     partCount: partCount, currentPart: part, kind: node.int("COMPONENTKIND"),
                     parameters: parameters, implementations: models)
    }
    public var components: [SchematicComponent] { sheet.nodes.ids.compactMap(component) }

    public func sheetSymbol(_ id: SchematicNodeID) -> SchematicSheetSymbol? {
        guard let node = sheet.nodes[id], node.record == .sheetSymbol, case let .rectangle(corner) = node.content else { return nil }
        let size = SchematicPoint(x: corner.x &- node.location.x, y: node.location.y &- corner.y)
        let entries = children(of: id).compactMap { child in
            sheet.nodes[child].flatMap { $0.record == .sheetEntry ? SchematicEntry(child, $0, topLeft: node.location, size: size) : nil }
        }
        return .init(id: id, uniqueID: node.uniqueID, location: node.location, size: size, name: firstText(.sheetName, under: id),
                     fileName: firstText(.sheetFileName, under: id), entries: entries, parameters: parameters(of: id))
    }
    public var sheetSymbols: [SchematicSheetSymbol] { sheet.nodes.ids.compactMap(sheetSymbol) }

    public func harnessConnector(_ id: SchematicNodeID) -> SchematicHarnessConnector? {
        guard let node = sheet.nodes[id], node.record == .harnessConnector, case let .rectangle(corner) = node.content else { return nil }
        let size = SchematicPoint(x: corner.x &- node.location.x, y: node.location.y &- corner.y)
        let entries = children(of: id).compactMap { child in
            sheet.nodes[child].flatMap { $0.record == .harnessEntry ? SchematicEntry(child, $0, topLeft: node.location, size: size) : nil }
        }
        return .init(id: id, location: node.location, size: size, side: SchematicSide(rawValue: node.int("HARNESSCONNECTORSIDE")),
                     type: firstText(.harnessType, under: id), entries: entries)
    }
    public var harnessConnectors: [SchematicHarnessConnector] { sheet.nodes.ids.compactMap(harnessConnector) }
}
