import CoreText
import Foundation
import SwiftiumDerived
import SwiftiumModel

/// Library editor length units (Q toggles them). PCB and symbol coordinates share one tick: 1/10000 mil.
public enum LengthUnit: String, CaseIterable, Sendable {
    case mil, mm
    public var ticks: Double { self == .mil ? 10_000 : 10_000 / 0.0254 }
}

/// Editor-ux C2, the one formatter of the selection bar and the edit sheet: mm with 0-4 decimals, mil with 0-2, the unit always
/// written, angles in degrees, no grouping (so the text parses back).
public enum PropertyFormat {
    public static func length(_ ticks: Int64, _ unit: LengthUnit, locale: Locale = .current) -> String { length(measured: Double(ticks), unit, locale: locale) }
    /// A derived length (a track's), which may exceed the Int64 tick range.
    public static func length(measured ticks: Double, _ unit: LengthUnit, locale: Locale = .current) -> String {
        number(ticks / unit.ticks, digits: unit == .mm ? 4 : 2, locale: locale) + " " + unit.rawValue
    }
    public static func angle(_ degrees: Double, locale: Locale = .current) -> String { number(degrees, digits: 3, locale: locale) + "°" }
    public static func number(_ value: Double, digits: Int, locale: Locale = .current) -> String {
        let text = value.formatted(.number.precision(.fractionLength(0...digits)).grouping(.never).locale(locale))
        return text.trimmingCharacters(in: CharacterSet(charactersIn: "-−")).allSatisfy { $0 == "0" } ? "0" : text
    }
    /// A typed number: the locale's or a point decimal separator, a minus or U+2212, `suffix` (°, %) allowed.
    public static func parse(_ text: String, suffix: String = "", locale: Locale = .current) -> Double? {
        var t = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "−", with: "-")
        if !suffix.isEmpty, t.hasSuffix(suffix) { t = String(t.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces) }
        if let separator = locale.decimalSeparator, separator != "." { t = t.replacingOccurrences(of: separator, with: ".") }
        guard let value = Double(t), value.isFinite else { return nil }
        return value
    }
    /// Editor-ux G2: a pad's mask expansion in Rule mode with where it comes from, "4 mil (Default)" or "0.1 mm (rule Name)".
    public static func ruleExpansion(paste: Bool, header: PrimitiveHeader, board: Board, _ unit: LengthUnit, locale: Locale = .current) -> String {
        guard let rule = board.maskRule(paste: paste, kind: .pads, header: header), let expansion = rule.expansion else { return "No rule" }
        return length(expansion, unit, locale: locale) + (rule.priority == .max ? " (Default)" : " (rule \(rule.name))")
    }
    /// A propagation delay stored in seconds (`1.000000E-009`) as picoseconds; a value that does not parse is shown as stored.
    public static func delay(_ stored: String, locale: Locale = .current) -> String {
        guard let seconds = Double(stored.isEmpty ? "0" : stored) else { return stored }
        return number(seconds * 1e12, digits: 3, locale: locale) + " ps"
    }
    /// A typed time in ps, or in the unit it names (fs, ps, ns, us, µs, ms, s), in seconds.
    public static func parseDelay(_ text: String, locale: Locale = .current) -> Double? {
        var t = text.trimmingCharacters(in: .whitespaces).lowercased(), scale = 1e-12
        for (suffix, value) in [("fs", 1e-15), ("ps", 1e-12), ("ns", 1e-9), ("us", 1e-6), ("µs", 1e-6), ("ms", 1e-3), ("s", 1.0)] where t.hasSuffix(suffix) {
            scale = value; t.removeLast(suffix.count); break
        }
        return parse(t, locale: locale).map { $0 * scale }
    }
    /// Altium's float text, `0.000000E+000` (six decimals, a three-digit exponent).
    public static func exponent(_ value: Double) -> String {
        let text = String(format: "%.6E", value), parts = text.split(separator: "E")
        guard parts.count == 2, let power = Int(parts[1]) else { return text }
        return parts[0] + "E" + String(format: "%+04d", power)
    }
    /// A typed length in `unit`, or in the unit it names (Altium accepts "10mil" or "0.25mm" whatever the current unit).
    public static func parseLength(_ text: String, _ unit: LengthUnit, locale: Locale = .current) -> Int64? {
        var t = text.trimmingCharacters(in: .whitespaces).lowercased(), unit = unit
        if let named = LengthUnit.allCases.first(where: { t.hasSuffix($0.rawValue) }) { unit = named; t.removeLast(named.rawValue.count) }
        guard let value = parse(t, locale: locale) else { return nil }
        let ticks = (value * unit.ticks).rounded()
        guard ticks > Double(Int64.min), ticks < Double(Int64.max) else { return nil }
        return Int64(ticks)
    }
}

/// Editor-ux C1: one property of a library object, as the selection bar shows it and the edit sheet edits it.
public struct LibraryProperty: Sendable, Equatable {
    /// `lines`: text of several lines (a text frame's or note's, I6). `font`: "Family size [Bold] [Italic]" with the families
    /// offered (editor-ux J5). `multiChoice`: a comma-separated list of selected native values.
    public enum Kind: Sendable, Equatable { case text, lines, length, angle, integer, percent, flag, choice([String]), multiChoice([String]), color, points, font([String]) }
    public struct ChoiceMetadata: Sendable, Equatable {
        public var value, caption, group: String
        public var checkedBySwiftium: Bool
    }
    /// Parallel metadata for multi-choice values; captions never become stored values.
    public var options: [ChoiceMetadata] = []
    public var key: String
    /// Altium's Properties panel section (a pad: General, Size and Shape, Hole, Masks).
    public var group: String
    public var kind: Kind
    public var editable: Bool
    /// As shown and as the edit field starts: lengths in the context unit with the unit, angles in degrees, layers by name.
    public var value: String
    /// Why a stored value is read-only (the writers keep it as it is); nil for an editable or derived value.
    public var reason: String? = nil
    /// Separate from the text so an actual text value of "mixed" remains distinguishable.
    public var mixed: Bool = false
    // Exact values; display rounding must not hide differences in a selection.
    public var comparison: String? = nil
}

extension LibraryProperty {
    /// An editable property outside the schema (the route head's Corner mode and Arc radius in the Tab modal).
    public init(key: String, group: String, kind: Kind, value: String) { self.init(key: key, group: group, kind: kind, editable: true, value: value) }
}

/// A library object as its properties read and write it: the primitive and, for a pad, its per-layer stack (`Board.padStacks`).
public struct LibraryObject: Sendable, Equatable {
    public var primitive: LibraryPrimitive
    public var stack: PadStack?
    /// Owned parameters and identity texts, in drawing order; a directive's net class is one of them (`className`).
    public var parameters: [SchematicNode]
    public init(_ primitive: LibraryPrimitive, stack: PadStack? = nil, parameters: [SchematicNode] = []) { self.primitive = primitive; self.stack = stack; self.parameters = parameters }
    /// Top copper shape, including a native stack's rounded-rectangle override.
    public var topPadShape: PadShape? {
        guard case let .pad(pad) = primitive else { return nil }
        let target = PadTarget(pad: pad, stack: stack)
        var shape = pad.top; shape.shape = target[code: .top]
        return shape
    }
    public var designator: String {
        get { parameters.first { $0.record == designatorRecord }.map { if case let .text(t) = $0.content { t } else { "" } } ?? "" }
        set { setOwnedText(newValue, record: designatorRecord) }
    }
    private var designatorRecord: SchematicRecord { if case let .node(n) = primitive, n.record == .sheetSymbol { .sheetName } else { .designator } }
    public var fileName: String {
        get { parameters.first { $0.record == .sheetFileName }.map { if case let .text(t) = $0.content { t } else { "" } } ?? "" }
        set { setOwnedText(newValue, record: .sheetFileName) }
    }
    public var comment: String {
        get { parameters.first { $0.record == .parameter && $0.properties["NAME"]?.caseInsensitiveCompare("Comment") == .orderedSame }.map { if case let .text(t) = $0.content { t } else { "" } } ?? "" }
        set { setOwnedText(newValue, record: .parameter, name: "Comment") }
    }
    private mutating func setOwnedText(_ value: String, record: SchematicRecord, name: String? = nil) {
        let index = parameters.firstIndex { $0.record == record && (name == nil || $0.properties["NAME"]?.caseInsensitiveCompare(name!) == .orderedSame) }
        if let index { parameters[index].content = .text(value); parameters[index].properties["TEXT"] = value }
        else if case let .node(owner) = primitive {
            var node = SchematicNode.altiumDefault(record)
            node.content = .text(value); node.properties["TEXT"] = value; if let name { node.properties["NAME"] = name }
            node.location = owner.location; node.hidden = true; parameters.append(node)
        }
    }
    /// A parameter set's net class: its `ClassName` parameter's value; set on a set without one, a hidden one at its location.
    public var className: String {
        get { parameters.first { $0.properties["NAME"]?.caseInsensitiveCompare("ClassName") == .orderedSame }.map { if case let .text(t) = $0.content { t } else { "" } } ?? "" }
        set {
            if let i = parameters.firstIndex(where: { $0.properties["NAME"]?.caseInsensitiveCompare("ClassName") == .orderedSame }) {
                parameters[i].content = .text(newValue); parameters[i].properties["TEXT"] = newValue; return
            }
            guard !newValue.isEmpty, case let .node(set) = primitive else { return }
            var p = SchematicNode.altiumDefault(.parameter); p.content = .text(newValue); p.properties["TEXT"] = newValue; p.properties["NAME"] = "ClassName"
            p.hidden = true; p.location = set.location; parameters.append(p)
        }
    }
}

/// What property values depend on besides the object.
public struct LibraryPropertyContext {
    public var unit: LengthUnit
    public var locale: Locale
    /// The footprint layers the Layer choice lists (the object's own is added when missing) and layer names.
    public var layers: [PcbLayer]
    /// A pad's Layer choice (editor-ux G1, `Board.layerChoices`); nil lists `layers`.
    public var padLayers: [PcbLayer]?
    public var layerName: (PcbLayer) -> String
    /// The board whose mask rules a pad in Rule mode takes (editor-ux G2), the Settings defaults last (`withMaskDefaults`);
    /// nil shows no effective expansion.
    public var masks: Board?
    /// The footprint's copper stack (`Board.copperLayers`): the layers a via's span lists, as the scene draws only those.
    public var copper: [PcbLayer] = [PcbLayer(0x0100_0001), PcbLayer(0x0100_FFFF)]
    /// The symbol's font table (font ID n is `fonts[n - 1]`), part and display mode counts.
    public var fonts: [SchematicFont]
    public var partCount, modeCount: Int
    /// Font table entry used by a zero reference.
    public var systemFont = 1
    /// Typed component model associations, supplied by the same inspection query used in view mode.
    public var componentDetails: [ObjectInfo.Field] = []
    public var schematicDetails: [ObjectInfo.Field] = []
    /// Parent boxes for entry property edits; the sheet supplies document-qualified lookup.
    public var entryBox: (SchematicNodeID) -> SchematicNode? = { _ in nil }
    /// Sheet parts can add missing owned text; a library root is edited through its aggregate instead.
    public var editingComponent = false
    /// True only for objects inside a SchLib symbol, never for placed sheet objects.
    public var editingSymbol = false
    /// Fonts the edits added past `fonts` (editor-ux J5: any family, size, bold, italic and underline): font ID `fonts.count + n` is
    /// `added.fonts[n - 1]`. A box, so the setters append; the shared command appends only the ones still used.
    public var added = FontAdditions()
    public final class FontAdditions { public var fonts: [SchematicFont] = []; public init() {} }
    /// Font ID `id` of the table and the additions.
    public func font(_ id: Int) -> SchematicFont? {
        if id == 0 { return systemFont > 0 && systemFont <= fonts.count ? fonts[systemFont - 1] : fonts.first ?? SchematicFont() }
        let all = fonts + added.fonts
        return id > 0 && id <= all.count ? all[id - 1] : nil
    }
    /// The ID of `font`, appended to the additions when no entry has it.
    public func fontID(_ font: SchematicFont) -> Int {
        if let i = (fonts + added.fonts).firstIndex(of: font) { return i + 1 }
        added.fonts.append(font); return fonts.count + added.fonts.count
    }
    public init(unit: LengthUnit, locale: Locale = .current, layers: [PcbLayer] = [], layerName: @escaping (PcbLayer) -> String = { _ in "Unknown layer" },
                fonts: [SchematicFont] = [], partCount: Int = 1, modeCount: Int = 1, editingSymbol: Bool = false) {
        self.unit = unit; self.locale = locale; self.layers = layers; self.layerName = layerName; self.fonts = fonts; self.partCount = partCount; self.modeCount = modeCount; self.editingSymbol = editingSymbol
    }
}

/// The property schema per library object kind: the key, group, kind and editability of each property, its value and how an edit
/// field writes it back. Only what the preserving writers save is editable; the rest is listed read-only.
public enum LibraryProperties {
    public static func context(_ unit: LengthUnit, fonts: [SchematicFont] = [], partCount: Int = 1, modeCount: Int = 1, board: Board? = nil, editingSymbol: Bool = false, locale: Locale = .current) -> LibraryPropertyContext {
        var context = LibraryPropertyContext(unit: unit, locale: locale, layers: Board.syntheticLayers.map(\.layer) + [Board.syntheticMultiLayer], layerName: {
            let name = Board.standardLayerName($0); return name.hasPrefix("Layer 0x") ? "Unknown layer" : name
        }, fonts: fonts, partCount: partCount, modeCount: modeCount, editingSymbol: editingSymbol)
        if let board {
            context.copper = board.copperLayers; context.masks = board
            context.layers = board.layerChoices(pad: false); context.padLayers = board.layerChoices(pad: true)
        }
        return context
    }

    /// The bottom bar keeps the few facts needed while drawing. The modal uses the full schema.
    public static func compact(_ source: ObjectInfo) -> ObjectInfo {
        var info = source
        if ["Part", "Component"].contains(info.kind) {
            info.notes = []
            info.properties = info.properties.filter { $0.name == "Footprint" || $0.name.hasPrefix("Footprint (") }
            // ComponentLink n URL stays so the bar's ParameterPresentation can pair it with its Description (it then drops the link row itself).
            info.parameters = info.parameters.filter { !["comment", "designator"].contains($0.name.lowercased()) && (ObjectInfo.link(name: $0.name, value: $0.value) == nil || $0.name.lowercased().filter { $0.isLetter || $0.isNumber }.hasPrefix("componentlink") && $0.isUsable) }
        } else if ["pad", "wire", "net label", "text", "parameter", "designator", "track", "line", "polyline", "bezier", "arc", "elliptical arc", "ellipse", "pie", "via", "fill", "region", "rectangle", "round rectangle", "text frame", "note", "image", "pin", "port", "power port", "off sheet connector", "sheet symbol", "sheet entry", "bus", "bus entry", "signal harness", "harness connector", "harness entry", "parameter set", "blanket", "junction", "no erc"].contains(info.kind.lowercased()) {
            let useful: [String]
            switch info.kind.lowercased() {
            case "pad": useful = ["Designator", "Size X", "Size Y", "Top size X", "Top size Y", "Middle size X", "Middle size Y", "Bottom size X", "Bottom size Y", "Top layer", "Bottom layer", "Hole size", "Net"]
            case "wire", "net label": useful = source.properties.contains { $0.name == "Net" } ? ["Net"] : ["Text"]
            case "text": useful = ["Text"]
            case "parameter", "designator": useful = ["Text", "Name", "Value"]
            case "track", "line", "polyline": useful = ["Width", "Line width", "Length", "Layer", "Net"]
            case "arc", "elliptical arc": useful = ["Radius", "Radius X", "Radius Y", "Width", "Start angle", "End angle"]
            case "via": useful = ["Diameter", "Hole size", "Start layer", "End layer", "Net"]
            default: useful = ["Name", "Width", "Height", "Size", "Radius", "Color", "Layer", "Entries"]
            }
            let fields = info.properties.filter { useful.contains($0.name) || info.kind.lowercased() == "pad" && $0.name.hasPrefix("Mid ") }
            info.properties = info.kind.lowercased() == "pad" ? fields : Array(fields.prefix(4))
            info.parameters = []
        }
        info.properties = info.properties.map { var f = $0; f.group = nil; return f }
        return info
    }
    /// Dimension labels shared by the modal guide and headless checks.
    public static func dimensionGuide(_ object: LibraryObject) -> [String] {
        switch kind(object) {
        case "Track", "Line", "Wire", "Polyline": ["Width", "Line width", "Length"]
        case "Arc", "Elliptical Arc", "Pie": ["Radius", "Radius X", "Radius Y", "Start angle", "End angle", "Width", "Line width"]
        case "Pad": ["Shape", "Size X", "Size Y", "Top size X", "Top size Y", "Middle size X", "Middle size Y", "Bottom size X", "Bottom size Y", "Top layer", "Bottom layer", "Hole size", "Corner radius"] + fields(object, .init(unit: .mil)).map(\.key).filter { $0.hasPrefix("Mid ") }
        case "Via": ["Diameter", "Hole size"]
        case "Text", "Parameter", "Designator": ["Justification", "Orientation", "Rotation"]
        case "Rectangle", "Round Rectangle", "Fill": ["Width", "Height", "Corner X radius", "Corner Y radius"]
        default: []
        }
    }
    /// Values of `object`, in panel order.
    public static func fields(_ object: LibraryObject, _ c: LibraryPropertyContext, fixed: Set<String> = []) -> [LibraryProperty] {
        specs(object, c).map { .init(options: $0.options, key: $0.key, group: $0.group, kind: $0.kind, editable: $0.set != nil && !fixed.contains($0.key), value: $0.get(object), reason: $0.set == nil ? $0.reason : nil, comparison: $0.compare?(object)) }
    }
    /// Read-only region properties retain fractional ticks even when the editing primitive cannot represent them.
    public static func fields(_ region: Region, in board: Board, _ c: LibraryPropertyContext) -> [LibraryProperty] {
        let contours = region.contours.map { Array(board.contours[$0]) }
        func points(_ key: String, _ contours: [[ContourPoint]]) -> LibraryProperty {
            func n(_ value: FractionalCoord) -> String {
                PropertyFormat.number(value.doubleValue / c.unit.ticks, digits: c.unit == .mm ? 4 : 2, locale: posix)
            }
            let text = contours.map { $0.map { "\(n($0.x)), \(n($0.y))" }.joined(separator: "; ") + " " + c.unit.rawValue }.joined(separator: "\n")
            let exact = contours.map { $0.map { "\($0.x.fixed),\($0.y.fixed)" }.joined(separator: ";") }
            return .init(key: key, group: "Location", kind: .points, editable: false, value: text,
                         comparison: exact.joined(separator: "\n"))
        }
        var fields: [LibraryProperty] = [.init(key: "Layer", group: "General", kind: .choice([]), editable: false, value: c.layerName(region.header.layer))]
        fields.append(points("Outline", [contours.first ?? []]))
        if contours.count > 1 { fields.append(points("Holes", Array(contours.dropFirst()))) }
        return fields
    }
    /// Union in panel order. Missing or incompatible keys remain visible but cannot edit the entire selection.
    public static func fields(_ objects: [LibraryObject], _ c: LibraryPropertyContext) -> [LibraryProperty] {
        common(objects.map { fields($0, c) })
    }
    /// Merge independently assembled rows, including each object's own context and edit restrictions.
    public static func common(_ rows: [[LibraryProperty]]) -> [LibraryProperty] {
        var keys = Set<String>(), result: [LibraryProperty] = []
        for row in rows.flatMap({ $0 }) where keys.insert(row.key).inserted {
            let values = rows.compactMap { $0.first { $0.key == row.key } }
            var field = row
            field.mixed = values.count != rows.count || values.contains { $0.value != row.value || $0.comparison != row.comparison }
            if field.mixed { field.value = "mixed" }
            field.editable = values.count == rows.count && values.allSatisfy { $0.editable && $0.kind == row.kind }
            if !field.editable {
                let shared = row.reason != nil && values.count == rows.count && values.allSatisfy { !$0.editable && $0.reason == row.reason }
                field.reason = shared ? row.reason : "Not editable for every selected object"
            }
            result.append(field)
        }
        return result
    }

    public static let parameterOwners: Set<SchematicRecord> = [.sheet, .component, .pin, .sheetSymbol, .port, .parameterSet, .implementationParameters]
    public static func ownedParameters(_ id: SchematicNodeID, in sheet: Schematic) -> [SchematicNodeID] {
        guard let record = sheet.nodes[id]?.record, parameterOwners.contains(record) else { return [] }
        return sheet.drawingOrder.filter { sheet.nodes[$0]?.parent == id && ([.parameter, .designator].contains(sheet.nodes[$0]?.record) || record == .sheetSymbol && [.sheetName, .sheetFileName].contains(sheet.nodes[$0]?.record)) }
    }
    public static func children(_ id: SchematicNodeID, in sheet: Schematic) -> [SchematicNode] {
        sheet.drawingOrder.compactMap { sheet.nodes[$0] }.filter { $0.parent == id && [.pin, .sheetEntry, .harnessEntry].contains($0.record) }
    }
    public static func sheetContext(_ sheet: Schematic?, selected: SchematicNodeID?, info: ObjectInfo?, context: LibraryPropertyContext) -> LibraryPropertyContext {
        var context = context
        context.editingSymbol = false
        context.entryBox = { sheet?.nodes[$0] }
        if let sheet, let root = sheet.drawingOrder.first, case let .sheet(_, _, table)? = sheet.nodes[root]?.content {
            context.fonts = table; context.systemFont = Int(sheet.nodes[root]?.properties["SYSTEMFONT"] ?? "") ?? 1
        }
        if let selected, sheet?.nodes[selected]?.record == .component, let info {
            context.editingComponent = true
            context.componentDetails = info.properties.filter { ["Footprint", "Simulation", "3D model", "Signal integrity", "Source library", "Library path", "Design item"].contains($0.name) }
        }
        context.schematicDetails = info?.properties.filter { ["Net", "Harness", "Harness type", "Entries", "File", "Sheet"].contains($0.name) } ?? []
        return context
    }

    /// The property form and headless scripts emit the same primitive and optional stack edits.
    public static func edits(_ value: LibraryObject, original: LibraryObject, item: EditableLibraryItemID, object: LibraryObjectID,
                             fonts: [SchematicFont] = []) -> [LibraryEdit] {
        var edits = [LibraryEdit.replaceObject(item, object, value.primitive, fonts: fonts)]
        if case let .pad(pad) = object, let stack = value.stack, stack != original.stack { edits.append(.replacePadStack(item, pad, stack)) }
        return edits
    }
    /// Writes the edit text of `key`; a `CommandError` names the property when the text does not parse.
    public static func set(_ key: String, _ text: String, in object: inout LibraryObject, _ c: LibraryPropertyContext) throws {
        try set([key: text], in: &object, c)
    }
    /// Writes several edit texts through the schema `object` has now, so a choice that adds or removes properties (stack mode)
    /// cannot make another pending field read-only. Fields go before choices and flags, which then see the typed values (Simple
    /// copies the typed top size to every layer).
    public static func set(_ edits: [String: String], in object: inout LibraryObject, _ c: LibraryPropertyContext) throws {
        let specs = specs(object, c).filter { edits[$0.key] != nil }
        func structural(_ spec: Spec) -> Bool { if case .choice = spec.kind { true } else { spec.kind == .flag || spec.key == "Distance from top" } }
        for key in edits.keys where !specs.contains(where: { $0.key == key }) { throw CommandError.refused(reason: "\(key) is read-only") }
        for spec in specs.filter({ !structural($0) }) + specs.filter(structural) {
            guard let set = spec.set else { throw CommandError.refused(reason: "\(spec.key) is read-only") }
            if spec.kind == .flag, !["Yes", "No"].contains(edits[spec.key]!) {
                throw CommandError.invalidArgument("\(spec.key): enter Yes or No")
            }
            try set(&object, edits[spec.key]!)
        }
    }
    /// Altium's part names: Part A, Part B, ...; 0 is common to all parts.
    public static func partName(_ part: Int) -> String { part == 0 ? "All Parts" : "Part " + (1...26 ~= part ? String(UnicodeScalar(UInt8(64 + part))) : String(part)) }
    /// Altium's display mode names: Normal, Alternate 1, ...
    public static func modeName(_ mode: Int) -> String { mode == 0 ? "Normal" : "Alternate \(mode)" }
    /// The object kind as Altium names it.
    public static func kind(_ object: LibraryObject) -> String {
        switch object.primitive {
        case .track: "Track"
        case .arc: "Arc"
        case .pad: "Pad"
        case .via: "Via"
        case .fill: "Fill"
        case .text: "Text"
        case .region: "Region"
        case let .node(n):
            switch n.record {
            case .component: "Part"
            case .pin: "Pin"
            case .label: "Text"
            case .parameter: "Parameter"
            case .designator: "Designator"
            case .line: "Line"
            case .polyline: "Polyline"
            case .polygon: "Polygon"
            case .bezier: "Bezier"
            case .rectangle: "Rectangle"
            case .roundRectangle: "Round Rectangle"
            case .arc: "Arc"
            case .ellipticalArc: "Elliptical Arc"
            case .ellipse: "Ellipse"
            case .pie: "Pie"
            case .textFrame: "Text Frame"
            case .image: "Image"
            case .ieeeSymbol: "IEEE Symbol"
            case .wire: "Wire"
            case .bus: "Bus"
            case .busEntry: "Bus Entry"
            case .signalHarness: "Signal Harness"
            case .netLabel: "Net Label"
            case .powerPort: n.properties["ISCROSSSHEETCONNECTOR"] == "T" ? "Off Sheet Connector" : "Power Port"
            case .port: "Port"
            case .junction: "Junction"
            case .noERC: "No ERC"
            case .note: "Note"
            case .sheetSymbol: "Sheet Symbol"
            case .sheetEntry: "Sheet Entry"
            case .sheetName: "Sheet Name"
            case .sheetFileName: "File Name"
            case .harnessConnector: "Harness Connector"
            case .harnessEntry: "Harness Entry"
            case .harnessType: "Harness Type"
            case .parameterSet: "Parameter Set"
            case .blanket: "Blanket"
            default: "Symbol Object"
            }
        }
    }
    /// The selection bar's object (editor-ux C3, F3): every property in its group, General led by the kind and the object's name
    /// (designator, text, a footprint primitive's layer; the bar has no header column). The title is that name; unnamed symbol
    /// graphics take `title`.
    public static func info(_ object: LibraryObject, title fallback: String? = nil, _ c: LibraryPropertyContext) -> ObjectInfo {
        var fields = fields(object, c)
        let titleKey: String?
        switch object.primitive {
        case .pad: titleKey = "Designator"
        case .text: titleKey = "Text"
        case let .node(n):
            switch n.record {
            case .pin: titleKey = "Designator"
            case .parameter: titleKey = "Name"
            case .label, .designator: titleKey = "Text"
            default: titleKey = nil
            }
        default: titleKey = "Layer"
        }
        let title = fields.first { $0.key == titleKey }?.value ?? fallback ?? kind(object)
        // The sidebar shows the part and the status area the display mode; the name is already General's first property.
        fields.removeAll { $0.key == "Part" || $0.key == "Display mode" }
        return ObjectInfo(kind: kind(object), title: title.isEmpty ? "—" : title,
                          properties: [.init("Kind", kind(object), group: "General")] + fields.map { ObjectInfo.Field($0.key, $0.value, group: $0.group) })
    }

    /// Only surviving common fields are evaluated after the first object; no titles, links or per-object info models.
    public static func selectionInfo(_ objects: [LibraryObject], _ c: LibraryPropertyContext, kind name: ((LibraryObject) -> String)? = nil) -> ObjectInfo? {
        guard objects.count > 1 else { return objects.first.map { info($0, c) } }
        var counts: [String: Int] = [:], common: [ObjectInfo.Field]?
        for object in objects {
            counts[name?(object) ?? kind(object), default: 0] += 1
            if common?.isEmpty == true { continue }
            let schema = specs(object, c)
            if let fields = common {
                common = fields.filter { field in schema.first { $0.key == field.name && $0.group == field.group }.map { $0.get(object) == field.value } ?? false }
            } else {
                common = schema.filter { $0.key != "Part" && $0.key != "Display mode" }.map { .init($0.key, $0.get(object), group: $0.group) }
            }
        }
        guard var summary = ObjectInfo.selection(counts, properties: common ?? []) else { return nil }
        summary.properties.insert(.init("Selection", summary.subtitle ?? "", group: "General"), at: 0)
        return summary
    }

    // MARK: Schema

    struct Spec {
        var key: String, group: String, kind: LibraryProperty.Kind
        var get: (LibraryObject) -> String
        var set: ((inout LibraryObject, String) throws -> Void)?
        var reason: String?
        var compare: ((LibraryObject) -> String)? = nil
        var options: [LibraryProperty.ChoiceMetadata] = []
    }

    /// Adds the specs of one payload type `T` (`current` is the object's), read from and written into the object.
    struct Builder<T> {
        let c: LibraryPropertyContext
        let current: T
        let read: (LibraryObject) -> T
        let write: (inout LibraryObject, T) -> Void
        /// False for records the writers only preserve: everything is listed read-only.
        var editable = true
        /// Why, for such a record.
        var reason: String?
        var group = "General"
        var specs: [Spec] = []

        mutating func add(_ key: String, _ kind: LibraryProperty.Kind, editable: Bool = true, reason: String? = nil, compare: ((T) -> String)? = nil, get: @escaping (T) -> String, set: @escaping (inout T, String) throws -> Void) {
            let read = read, write = write
            specs.append(.init(key: key, group: group, kind: kind, get: { get(read($0)) },
                               set: self.editable && editable ? { object, text in var value = read(object); try set(&value, text); write(&object, value) } : nil,
                               reason: self.editable ? reason : self.reason, compare: compare.map { compare in { compare(read($0)) } }))
        }
        mutating func length(_ key: String, _ path: WritableKeyPath<T, Int64>, editable: Bool = true, reason: String? = nil) {
            let c = c
            add(key, .length, editable: editable, reason: reason, compare: { String($0[keyPath: path]) }, get: { PropertyFormat.length($0[keyPath: path], c.unit, locale: c.locale) }) { value, text in
                guard let ticks = PropertyFormat.parseLength(text, c.unit, locale: c.locale) else { throw CommandError.invalidArgument("\(key): enter a length (\(c.unit.rawValue), or with mm or mil)") }
                value[keyPath: path] = ticks
            }
        }
        mutating func angle(_ key: String, _ path: WritableKeyPath<T, Double>) {
            let c = c
            add(key, .angle, compare: { String($0[keyPath: path]) }, get: { PropertyFormat.angle($0[keyPath: path], locale: c.locale) }) { value, text in
                guard let degrees = PropertyFormat.parse(text, suffix: "°", locale: c.locale) else { throw CommandError.invalidArgument("\(key): enter an angle in degrees") }
                value[keyPath: path] = degrees
            }
        }
        mutating func text(_ key: String, _ path: WritableKeyPath<T, String>, editable: Bool = true) {
            add(key, .text, editable: editable, get: { $0[keyPath: path] }) { $0[keyPath: path] = $1 }
        }
        /// Text of several lines, stored with Altium's `~1` breaks (altium-format 10, 3.8); any newline typed or pasted is one.
        mutating func lines(_ key: String, _ path: WritableKeyPath<T, String>) {
            add(key, .lines, get: { $0[keyPath: path].replacingOccurrences(of: "~1", with: "\n") }) { $0[keyPath: path] = $1.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).joined(separator: "~1") }
        }
        mutating func flag(_ key: String, _ path: WritableKeyPath<T, Bool>, editable: Bool = true) {
            add(key, .flag, editable: editable, get: { $0[keyPath: path] ? "Yes" : "No" }) { $0[keyPath: path] = $1 == "Yes" }
        }
        /// A one-bit field as a flag.
        mutating func flag(_ key: String, _ path: WritableKeyPath<T, Int>) {
            add(key, .flag, get: { $0[keyPath: path] != 0 ? "Yes" : "No" }) { $0[keyPath: path] = $1 == "Yes" ? 1 : 0 }
        }
        /// One of named `options`; a stored value outside them is listed under its own name (`other`) and kept unless changed.
        mutating func choice<V: Equatable>(_ key: String, _ options: [(String, V)], _ path: WritableKeyPath<T, V>, other: (V) -> String, editable: Bool = true, reason: String? = nil) {
            var options = options
            let now = current[keyPath: path]
            if !options.contains(where: { $0.1 == now }) { options.append((other(now), now)) }
            // Labels are the choice's identity: a repeated one gets its position.
            let all = options.enumerated().map { i, o in options.filter { $0.0 == o.0 }.count > 1 ? ("\(o.0) (\(i + 1))", o.1) : o }
            add(key, .choice(all.map(\.0)), editable: editable, reason: reason, get: { value in all.first { $0.1 == value[keyPath: path] }?.0 ?? "" }) { value, text in
                guard let picked = all.first(where: { $0.0 == text }) else { throw CommandError.invalidArgument("\(key): choose one of \(all.map(\.0).joined(separator: ", "))") }
                value[keyPath: path] = picked.1
            }
        }
        mutating func layer(_ path: WritableKeyPath<T, PcbLayer>, _ layers: [PcbLayer]? = nil) {
            let c = c
            choice("Layer", (layers ?? c.layers).map { (c.layerName($0), $0) }, path, other: c.layerName)
        }
    }
}

extension LibraryProperties.Builder where T == SchematicNode {
    /// A placed part's shown part and display mode (Altium's Part choice): `CURRENTPARTID` and `DISPLAYMODE` only, offered when the
    /// symbol has more than one (stored `PARTCOUNT` - 1, as `SheetEditing.place`). A SchLib symbol edits its children's instead.
    mutating func placedPart(_ n: SchematicNode) {
        guard !c.editingSymbol, case .component = n.content else { return }
        let parts = (Int(n.properties["PARTCOUNT"] ?? "") ?? 2) - 1, modes = Int(n.properties["DISPLAYMODECOUNT"] ?? "") ?? 1
        if parts > 1 { choice("Part", (1...parts).map { (LibraryProperties.partName($0), $0) }, \.currentPart, other: { "Part \($0)" }) }
        if modes > 1 { choice("Display mode", (0..<modes).map { (LibraryProperties.modeName($0), $0) }, \.componentMode, other: { _ in "Unsupported mode" }) }
    }

    /// B1795: a placed part's or SchLib component's Type (Altium's seven, `PcbComponentKind`): `COMPONENTKIND` and its
    /// VERSION2/3 key. The schematic type decides the BOM (DF-79) and Update PCB carries it to the footprint. A stored combination
    /// that maps to no type is shown as stored, not editable.
    mutating func componentKind(_ n: SchematicNode) {
        guard case .component = n.content else { return }
        if case .unmapped = n.componentKind {
            choice("Type", [], \.componentKind, other: \.name, editable: false, reason: "Its stored component kind tokens map to no known type: kept as stored")
        } else {
            choice("Type", PcbComponentKind.types.map { ($0.name, $0) }, \.componentKind, other: \.name)
        }
    }
}

// MARK: Schema per object kind

extension LibraryProperties {
    static func specs(_ object: LibraryObject, _ c: LibraryPropertyContext) -> [Spec] {
        switch object.primitive {
        case let .track(r):
            var b = Builder(c: c, current: r, read: { if case let .track(v) = $0.primitive { v } else { r } }, write: { $0.primitive = .track($1) })
            b.flag("Locked", \.header.locked); b.flag("Keepout", \.header.keepout)
            b.layer(\.header.layer); b.length("Width", \.width)
            b.info("Length", .length, compare: { String(hypot(Double($0.endX) - Double($0.startX), Double($0.endY) - Double($0.startY))) }) { PropertyFormat.length(measured: hypot(Double($0.endX) - Double($0.startX), Double($0.endY) - Double($0.startY)).rounded(), c.unit, locale: c.locale) }
            b.group = "Location"; b.length("Start X", \.startX); b.length("Start Y", \.startY); b.length("End X", \.endX); b.length("End Y", \.endY)
            return b.specs
        case let .arc(r):
            var b = Builder(c: c, current: r, read: { if case let .arc(v) = $0.primitive { v } else { r } }, write: { $0.primitive = .arc($1) })
            b.flag("Locked", \.header.locked); b.flag("Keepout", \.header.keepout)
            b.layer(\.header.layer); b.length("Width", \.width)
            b.group = "Location"; b.length("Center X", \.centerX); b.length("Center Y", \.centerY); b.length("Radius", \.radius)
            b.angle("Start angle", \.startAngle); b.angle("End angle", \.endAngle)
            return b.specs
        case let .fill(r):
            var b = Builder(c: c, current: r, read: { if case let .fill(v) = $0.primitive { v } else { r } }, write: { $0.primitive = .fill($1) })
            b.flag("Locked", \.header.locked); b.flag("Keepout", \.header.keepout)
            b.layer(\.header.layer); b.angle("Rotation", \.rotation)
            for (key, first, second) in [("Width", \Fill.x1, \Fill.x2), ("Height", \Fill.y1, \Fill.y2)] {
                b.add(key, .length, compare: { String(abs(Double($0[keyPath: second]) - Double($0[keyPath: first]))) }, get: { PropertyFormat.length(measured: abs(Double($0[keyPath: second]) - Double($0[keyPath: first])), c.unit, locale: c.locale) }) { value, text in
                    guard let size = PropertyFormat.parseLength(text, c.unit, locale: c.locale), size >= 0 else { throw CommandError.invalidArgument("\(key): enter a nonnegative length") }
                    let start = value[keyPath: first], delta = value[keyPath: second] < start ? -size : size
                    let (end, overflow) = start.addingReportingOverflow(delta)
                    guard !overflow, Int32(exactly: end) != nil else { throw CommandError.invalidArgument("\(key): corner exceeds the PCB coordinate range") }
                    value[keyPath: second] = end
                }
            }
            b.group = "Location"; b.length("X1", \.x1); b.length("Y1", \.y1); b.length("X2", \.x2); b.length("Y2", \.y2)
            return b.specs
        case let .text(r):
            var b = Builder(c: c, current: r, read: { if case let .text(v) = $0.primitive { v } else { r } }, write: { $0.primitive = .text($1) })
            // Editor-ux I5: a short record keeps to layers its writer can save (not Mechanical 17+, its own excepted).
            b.flag("Locked", \.header.locked); b.flag("Keepout", \.header.keepout)
            b.text("Text", \.text); b.layer(\.header.layer, r.shortRecord ? c.layers.filter { $0.rawValue >> 16 != 0x0102 || $0.rawValue & 0xFFFF < 17 } : nil)
            b.length("Height", \.height); b.length("Stroke width", \.strokeWidth)
            b.info("Font type", .text) { ["Stroke", "TrueType", "Barcode"].indices.contains(Int($0.kind)) ? ["Stroke", "TrueType", "Barcode"][Int($0.kind)] : "Unsupported kind" }
            if r.kind != 0 { b.text("Font", \.font) }
            b.flag("Mirrored", \.mirrored)
            b.group = "Location"; b.length("X", \.x); b.length("Y", \.y); b.angle("Rotation", \.rotation)
            return b.specs
        case let .region(header, kind, outline, holes):
            let r = RegionTarget(header: header, kind: kind, outline: outline, holes: holes)
            var b = Builder(c: c, current: r, read: { if case let .region(h, k, o, hs) = $0.primitive { .init(header: h, kind: k, outline: o, holes: hs) } else { r } },
                            write: { $0.primitive = .region(header: $1.header, kind: $1.kind, outline: $1.outline, holes: $1.holes) })
            // A cutout (KIND other than 0) keeps its layer: the writer moves plain regions only.
            b.flag("Locked", \.header.locked); b.flag("Keepout", \.header.keepout)
            if kind == 0 { b.layer(\.header.layer) } else { b.choice("Layer", [], \.header.layer, other: c.layerName, editable: false, reason: "A cutout region keeps its layer") }
            b.group = "Location"; b.points("Outline", \.outline)
            if !holes.isEmpty { b.points("Holes", \.holes) }
            return b.specs
        case let .pad(r): return pad(PadTarget(pad: r, stack: object.stack), c)
        case let .via(r): return via(r, c)
        case let .node(n) where n.record == .component && (c.editingComponent || !object.parameters.isEmpty):
            var b = Builder(c: c, current: object, read: { $0 }, write: { $0 = $1 })
            b.text("Designator", \.designator); b.text("Comment", \.comment)
            b.info("Library reference", .text) { value in if case let .node(node) = value.primitive, case let .component(_, _, ref) = node.content { ref } else { "" } }
            var geometry = Builder(c: c, current: n, read: { if case let .node(node) = $0.primitive { node } else { n } }, write: { $0.primitive = .node($1) })
            geometry.placedPart(n); geometry.componentKind(n)
            geometry.lines("Description", \.[text: "COMPONENTDESCRIPTION"])
            let names = c.componentDetails.map(\.name).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            for name in names {
                let values = c.componentDetails.filter { $0.name == name }.map(\.value).joined(separator: ", ")
                b.info(name, .text) { _ in values }
            }
            geometry.group = "Location"
            geometry.length("X", \.location.x); geometry.length("Y", \.location.y)
            geometry.choice("Orientation", (0...3).map { ("\($0 * 90)°", $0) }, \.orientation, other: { _ in "Unsupported orientation" })
            geometry.flag("Mirrored", \.mirrored)
            return b.specs + geometry.specs
        case let .node(n) where n.record == .sheetSymbol:
            var context = c; context.schematicDetails.removeAll { $0.name == "File" }
            var b = Builder(c: c, current: object, read: { $0 }, write: { $0 = $1 })
            b.text("Designator", \.designator); b.text("File name", \.fileName)
            return b.specs + node(n, context)
        case let .node(n) where n.record == .parameterSet:
            // The net class after the name (a directive's label).
            var specs = node(n, c), b = Builder(c: c, current: object, read: { $0 }, write: { $0 = $1 })
            b.text("Net class", \.className)
            specs.insert(contentsOf: b.specs, at: min(1, specs.count))
            return specs
        case let .node(n): return node(n, c)
        }
    }

    private static let shapes: [(String, UInt8)] = [("Round", 1), ("Rectangular", 2), ("Octagonal", 3)]
    static func shapeName(_ code: UInt8) -> String { (shapes + [("Rounded Rectangle", 9)]).first { $0.1 == code }?.0 ?? "Unsupported shape" }

    /// Altium's pad Properties panel: General, Size and Shape (stack mode, per-layer size and shape, corner radius), Hole and Masks.
    /// A full stack's per-layer sizes are read-only: their copper slots and full-stack entries have no consistent writer here.
    static func pad(_ r: PadTarget, _ c: LibraryPropertyContext) -> [Spec] {
        var b = Builder(c: c, current: r, read: { if case let .pad(v) = $0.primitive { PadTarget(pad: v, stack: $0.stack) } else { r } },
                        write: { $0.primitive = .pad($1.pad); $0.stack = $1.stack })
        b.text("Designator", \.pad.designator); b.layer(\.pad.header.layer, c.padLayers)
        b.flag("Locked", \.pad.header.locked); b.flag("Keepout", \.pad.header.keepout)
        b.length("X", \.pad.x); b.length("Y", \.pad.y); b.angle("Rotation", \.pad.rotation)
        b.group = "Size and Shape"
        let full = r.pad.stackMode == 2
        b.choice("Stack mode", full ? [] : [("Simple", 0), ("Top-Middle-Bottom", 1)], \.mode, other: { $0 == 2 ? "Full Stack" : "Unsupported mode" }, editable: !full,
                 reason: full ? "A full stack's per-layer sizes are kept as stored" : nil)
        // A rounded rectangle needs the per-layer block (sub-block 6), which only pads that have one can keep.
        let options = shapes + (r.stack == nil ? [] : [("Rounded Rectangle", UInt8(9))])
        if full {
            func row(_ code: UInt8, _ x: Int64, _ y: Int64) -> String {
                "\(shapeName(code)) \(PropertyFormat.number(Double(x) / c.unit.ticks, digits: c.unit == .mm ? 4 : 2, locale: c.locale)) × \(PropertyFormat.length(y, c.unit, locale: c.locale))"
            }
            b.info("Top layer", .text, compare: { String(describing: ($0[code: .top], $0.pad.top.sizeX, $0.pad.top.sizeY)) }) { row($0[code: .top], $0.pad.top.sizeX, $0.pad.top.sizeY) }
            if let stack = r.stack, stack.innerSizeX.count == 29, stack.innerSizeY.count == 29, stack.innerShape.count == 29 {
                // Runs of equal inner layers: "Mid 1–29".
                var start = 0
                for i in 1...29 where i == 29 || (stack.innerShape[i], stack.innerSizeX[i], stack.innerSizeY[i]) != (stack.innerShape[start], stack.innerSizeX[start], stack.innerSizeY[start]) {
                    let name = i - start == 1 ? "Mid \(start + 1)" : "Mid \(start + 1)–\(i)", value = row(stack.innerShape[start], stack.innerSizeX[start], stack.innerSizeY[start])
                    let range = start..<i
                    b.info(name, .text, compare: { target in String(describing: target.stack.map { (Array($0.innerShape[range]), Array($0.innerSizeX[range]), Array($0.innerSizeY[range])) }) }) { _ in value }; start = i
                }
            }
            b.info("Bottom layer", .text, compare: { String(describing: ($0[code: .bottom], $0.pad.bottom.sizeX, $0.pad.bottom.sizeY)) }) { row($0[code: .bottom], $0.pad.bottom.sizeX, $0.pad.bottom.sizeY) }
        } else {
            for part in r.pad.stackMode == 0 ? [PadTarget.Part.all] : [.top, .middle, .bottom] {
                let name = part == .all ? "" : ["Top", "Middle", "Bottom"][part.rawValue] + " "
                b.choice(name.isEmpty ? "Shape" : name + "shape", options, \.[code: part], other: shapeName)
                b.length(name.isEmpty ? "Size X" : name + "size X", \.[sizeX: part]); b.length(name.isEmpty ? "Size Y" : name + "size Y", \.[sizeY: part])
            }
        }
        if r.cornerRadius != nil {
            b.add("Corner radius", .percent, editable: !full, get: { "\($0.cornerRadius ?? 0)%" }) { value, text in
                guard let n = PropertyFormat.parse(text, suffix: "%", locale: c.locale), (0...100).contains(n) else { throw CommandError.invalidArgument("Corner radius: enter 0 to 100 %") }
                value.cornerRadius = Int(n.rounded())
            }
        }
        b.group = "Hole"
        b.length("Hole size", \.pad.holeSize)
        if r.pad.holeSize > 0 {
            if r.stack != nil {
                b.choice("Hole shape", [("Round", 0), ("Square", 1), ("Slot", 2)], \.holeShape, other: { _ in "Unsupported shape" })
                if r.holeShape == 2 { b.length("Slot length", \.slotLength); b.angle("Slot rotation", \.slotRotation) }
            } else {
                b.add("Hole shape", .choice(["Round"]), editable: false, reason: "A square or slotted hole needs a per-layer block (sub-block 6), which Swiftium does not generate yet", get: { _ in "Round" }) { _, _ in }
            }
            b.flag("Plated", \.pad.plated)
            if let stack = r.stack {
                let uniform = Set(stack.offsetX).count <= 1 && Set(stack.offsetY).count <= 1
                b.length("Offset X", \.offsetX, editable: uniform); b.length("Offset Y", \.offsetY, editable: uniform)
            }
        }
        b.group = "Masks"
        // Rule mode shows the expansion the rule (or the Settings default) gives, read-only (editor-ux G2); a pad with a hole
        // takes no paste, so shows none. A short record without mask fields follows the rules (no mode is stored to edit).
        let hole = r.pad.holeSize > 0 || r.pad.header.layer.rawValue == 0x0103_000F
        func rule(_ key: String, paste: Bool) {
            guard let board = c.masks, !paste || !hole else { return }
            b.info(key, .length, compare: { String(describing: board.maskRule(paste: paste, kind: .pads, header: $0.pad.header)?.expansion) }) { PropertyFormat.ruleExpansion(paste: paste, header: $0.pad.header, board: board, c.unit, locale: c.locale) }
        }
        if let mask = r.pad.mask {
            let modes: [(String, Bool)] = [("Rule", false), ("Manual", true)]
            b.choice("Paste mask", modes, \.pasteManual, other: { _ in "" })
            if mask.pasteMode == 2 { b.length("Paste expansion", \.paste) } else { rule("Paste expansion", paste: true) }
            b.choice("Solder mask", modes, \.solderManual, other: { _ in "" })
            if mask.solderMode == 2 { b.length("Solder expansion", \.solder) } else { rule("Solder expansion", paste: false) }
            if mask.fromHole != nil { b.flag("Solder from hole edge", \.fromHole) }
        } else { rule("Paste expansion", paste: true); rule("Solder expansion", paste: false) }
        b.flag("Tented top", \.pad.header.tentTop); b.flag("Tented bottom", \.pad.header.tentBottom)
        // Assembly test points (Pads6 @118/@119) are not in the model: not listed.
        b.flag("Fabrication test point top", \.pad.header.testPointTop); b.flag("Fabrication test point bottom", \.pad.header.testPointBottom)
        return b.specs
    }

    /// Altium's via Properties panel: Location, Definition (start and end layers, land, hole) and the solder mask (Rule or Manual,
    /// top and bottom, tenting). Vias are always on Multi-Layer and carry no paste mask, so neither is listed.
    static func via(_ r: Via, _ c: LibraryPropertyContext) -> [Spec] {
        var b = Builder(c: c, current: r, read: { if case let .via(v) = $0.primitive { v } else { r } }, write: { $0.primitive = .via($1) })
        b.flag("Locked", \.header.locked); b.flag("Keepout", \.header.keepout)
        b.group = "Location"; b.length("X", \.x); b.length("Y", \.y)
        b.group = "Definition"
        // The footprint's copper stack (a stored other layer is listed under its own name).
        b.choice("Start layer", c.copper.map { (c.layerName($0), $0) }, \.startLayer, other: c.layerName)
        b.choice("End layer", c.copper.map { (c.layerName($0), $0) }, \.endLayer, other: c.layerName)
        b.length("Diameter", \.diameter, editable: r.nativeStackMode == nil, reason: "Per-layer via diameters are preserved but cannot be edited")
        b.length("Hole size", \.holeSize)
        b.group = "Masks"
        if let mask = r.mask {
            b.choice("Solder mask", [("Rule", false), ("Manual", true)], \.solderManual, other: { _ in "" })
            if mask.solderMode == 2 {
                // @241 set: a separate back value at @242 (Einsy, Altium 26.1.1); clear (or no back field): one value.
                if mask.bottomSolder == nil || mask.linked != true { b.length("Solder expansion", \.solder) } else { b.length("Top expansion", \.solder); b.length("Bottom expansion", \.bottomSolder) }
            }
            if mask.fromHole != nil { b.flag("Solder from hole edge", \.fromHole) }
        }
        b.flag("Tented top", \.header.tentTop); b.flag("Tented bottom", \.header.tentBottom)
        b.flag("Fabrication test point top", \.header.testPointTop); b.flag("Fabrication test point bottom", \.header.testPointBottom)
        return b.specs
    }

    /// Altium's IEEE symbol names, as the pin's Symbols section lists them.
    static func ieeeSymbol(_ value: Int) -> String {
        let names = ["No Symbol", "Dot", "Right Left Signal Flow", "Clock", "Active Low Input", "Analog Signal In", "Not Logic Connection", "Shift Right",
                     "Postponed Output", "Open Collector", "HiZ", "High Current", "Pulse", "Schmitt", "Delay", "Group Line", "Group Binary", "Active Low Output",
                     "Pi", "Greater Equal", "Less Equal", "Sigma", "Open Collector Pull Up", "Open Emitter", "Open Emitter Pull Up", "Digital Signal In", "And",
                     "Invertor", "Or", "Xor", "Shift Left", "Input Output", "Open Output", "Left Right Signal Flow", "Bidirectional Signal Flow",
                     "Internal Pull Up", "Internal Pull Down"]
        return names.indices.contains(value) ? names[value] : "Unsupported symbol"
    }

    /// Symbol records the SchLib writer edits, and the sheet records the SchDoc writer edits (editor-ux H6); any other is listed
    /// read-only.
    private static let editableRecords: Set<SchematicRecord> = [.image, .component, .pin, .label, .bezier, .polyline, .polygon, .ellipse, .pie, .roundRectangle, .ellipticalArc, .arc, .line, .rectangle, .textFrame, .designator, .parameter,
        .wire, .bus, .busEntry, .signalHarness, .netLabel, .powerPort, .port, .junction, .noERC, .note, .sheetSymbol, .sheetEntry, .harnessConnector, .harnessEntry, .parameterSet, .blanket, .sheetName, .sheetFileName, .harnessType]
    /// Wires, buses and harnesses have a width, no line style.
    private static let wiring: Set<SchematicRecord> = [.wire, .bus, .busEntry, .signalHarness]

    static func node(_ n: SchematicNode, _ c: LibraryPropertyContext) -> [Spec] {
        var b = Builder(c: c, current: n, read: { if case let .node(v) = $0.primitive { v } else { n } }, write: { $0.primitive = .node($1) })
        b.editable = n.record.map(editableRecords.contains) ?? false
        b.reason = "Swiftium keeps this record as stored; it has no writer for it"
        let quarter = (0...3).map { ("\($0 * 90)°", $0) }, weights = [("Smallest", 0), ("Small", 1), ("Medium", 2), ("Large", 3)]
        // One family, size, bold, italic and underline (editor-ux J5); a combination the table lacks is appended (`FontAdditions`).
        func font(_ key: String = "Font", _ path: WritableKeyPath<SchematicNode, Int> = \.font) {
            let own = Set(c.fonts.map(\.name))
            let families = own.sorted() + LibraryProperties.systemFamilies.filter { !own.contains($0) }
            b.add(key, .font(families), compare: { String(describing: c.font($0[keyPath: path])) }, get: { c.font($0[keyPath: path]).map { LibraryProperties.fontText($0, locale: c.locale) } ?? "Unavailable font" }) { node, text in
                guard var font = LibraryProperties.parseFont(text, locale: c.locale) else { throw CommandError.invalidArgument("\(key): enter a family, a size in points, then Bold, Italic or Underline") }
                if let now = c.font(node[keyPath: path]) { font.strikeout = now.strikeout; font.rotation = now.rotation }
                node[keyPath: path] = c.fontID(font)
            }
        }
        // Dash-dot is confirmed only for polylines, lines and rectangles (owner D8).
        func style() {
            let styles = [("Solid", 0), ("Dashed", 1), ("Dotted", 2)] + ([.polyline, .line, .rectangle].contains(n.record) ? [("Dash Dotted", 3)] : [])
            b.choice("Line style", styles, \.lineStyle, other: { _ in "Unsupported style" })
        }
        // Moves the object to another part (or all) and display mode; the bar leaves these out (`info`).
        if c.editingSymbol, c.partCount > 1, n.part >= 0, n.record != .component { b.choice("Part", (0...c.partCount).map { (partName($0), $0) }, \.part, other: { "Part \($0)" }) }
        if c.editingSymbol, c.modeCount > 1, n.record != .component { b.choice("Display mode", (0..<c.modeCount).map { (modeName($0), $0) }, \.displayMode, other: { _ in "Unsupported mode" }) }
        func stroke(filled: Bool) {
            b.choice("Line width", weights, \.lineWidth, other: { _ in "Unsupported width" }); b.color("Color", \.color)
            if filled { b.color("Fill color", \.areaColor); b.flag("Filled", \.solid); if ![.sheetSymbol, .harnessConnector].contains(n.record) { b.flag("Transparent", \.transparent) } }
        }
        switch n.content {
        case .component:
            b.text("Design item ID", \.[text: "DESIGNITEMID"])
            b.add("Library reference", .text, get: { node in if case let .component(_,_,ref) = node.content { ref } else { "" } }) { node,text in
                guard !text.isEmpty,!text.contains("|"),!text.contains("\0") else { throw CommandError.invalidArgument("Invalid library reference") }
                if case let .component(part,mode,_) = node.content { node.content = .component(currentPart:part,displayMode:mode,reference:text) }
            }
            b.placedPart(n); b.componentKind(n)
            b.lines("Description", \.[text: "COMPONENTDESCRIPTION"])
        case .pin:
            b.text("Designator", \.pinDesignator); b.flag("Show designator", \.[pinFlag: 16])
            b.text("Name", \.pinName); b.flag("Show name", \.[pinFlag: 8])
            b.choice("Electrical type", ["Input", "I/O", "Output", "Open Collector", "Passive", "HiZ", "Open Emitter", "Power"].enumerated().map { ($1, $0) }, \.electrical, other: { _ in "Unsupported type" })
            b.text("Description", \.pinDescription)
            b.flag("Hidden", \.[pinFlag: 4]); b.color("Color", \.color)
            b.length("Package length", \.[coordinate: "PINPACKAGELENGTH"])
            // Defined functions (PinFunctionData): read-only; the stream is kept as stored.
            if n[int: "PINDEFINEDFUNCTIONSCOUNT"] > 0 { b.info("Functions", .text) { node in (1...node[int: "PINDEFINEDFUNCTIONSCOUNT"]).map { node[text: "PINDEFINEDFUNCTION\($0)"] }.joined(separator: ", ") } }
            b.add("Propagation delay", .text, compare: { node in let stored = node[text: "PINPROPAGATIONDELAY"]; return Double(stored.isEmpty ? "0" : stored).map { String($0) } ?? stored }, get: { PropertyFormat.delay($0[text: "PINPROPAGATIONDELAY"], locale: c.locale) }) { value, text in
                guard let seconds = PropertyFormat.parseDelay(text, locale: c.locale) else { throw CommandError.invalidArgument("Propagation delay: enter a time (ps, or with ns, us, ms or s)") }
                if seconds != Double(value[text: "PINPROPAGATIONDELAY"]) ?? 0 { value[text: "PINPROPAGATIONDELAY"] = PropertyFormat.exponent(seconds) }
            }
            // Swapping options: the part before `|&|` in SWAPIDPART (the pin sequence after it is kept) and the pin's group.
            b.add("Part swap ID", .text, get: { $0.swapPart }) { value, text in
                guard !text.contains("|") else { throw CommandError.invalidArgument("Part swap ID: | separates the pin sequence") }
                value.swapPart = text
            }
            b.text("Pin swap ID", \.[text: c.editingSymbol ? "SWAPIDGROUP" : "SWAPIDPIN"])
            b.group = "Symbols"
            let symbols: [(String, String, [Int])] = [("Inside", "SYMBOL_INSIDE", [0, 8, 9, 10, 11, 12, 13, 22, 23, 24, 30, 32]), ("Inside edge", "SYMBOL_INNEREDGE", [0, 3]),
                                                     ("Outside edge", "SYMBOL_OUTEREDGE", [0, 1, 4, 17]), ("Outside", "SYMBOL_OUTSIDE", [0, 2, 5, 6, 25, 33, 34])]
            for (key, field, options) in symbols { b.choice(key, options.map { (ieeeSymbol($0), $0) }, \.[int: field], other: ieeeSymbol) }
            b.choice("Symbol line width", Array(weights.prefix(2)), \.[int: "SYMBOL_LINEWIDTH"], other: { _ in "Unsupported width" })
            // The SchLib writer keeps a custom text position as stored, so it refuses to rotate such a pin, or to move one whose
            // text is placed relative to the component.
            let texts = [n[int: "PINNAME_POSITIONCONGLOMERATE"], n[int: "PINDESIGNATOR_POSITIONCONGLOMERATE"]]
            let rotates = !texts.contains { $0 & 1 != 0 }, moves = !texts.contains { $0 & 3 == 3 }
            b.group = "Location"
            b.length("X", \.location.x, editable: moves, reason: "A name or designator placed relative to the component keeps the pin in place")
            b.length("Y", \.location.y, editable: moves, reason: "A name or designator placed relative to the component keeps the pin in place")
            b.choice("Orientation", quarter, \.pinOrientation, other: { _ in "Unsupported orientation" }, editable: rotates, reason: "A custom name or designator position keeps the pin's orientation")
            b.length("Length", \.pinLength)
            // Font settings of the name and the designator (PinTextData): custom position (margin from the body, rotation
            // relative to the pin or the component) and custom font and colour.
            for (label, field) in [("Name", "NAME"), ("Designator", "DESIGNATOR")] {
                let flags = "PIN\(field)_POSITIONCONGLOMERATE", custom = n[int: flags]
                b.group = label + " Font"
                // Off clears the reference and rotation too: they are only valid with a custom position.
                b.add(label + " custom position", .flag, get: { $0[bits: flags, 0x01] != 0 ? "Yes" : "No" }) { value, text in
                    if text == "Yes" { value[bits: flags, 0x01] = 1 } else { value[bits: flags, 0x0F] = 0 }
                }
                if custom & 0x01 != 0 {
                    b.length(label + " margin", \.[coordinate: field + "_CUSTOMPOSITION_MARGIN"])
                    b.choice(label + " orientation", quarter, \.[bits: flags, 0x0C], other: { _ in "Unsupported orientation" })
                    b.choice(label + " relative to", [("Pin", 0), ("Component", 1)], \.[bits: flags, 0x02], other: { _ in "Unsupported orientation" })
                }
                b.add(label + " custom font", .flag, get: { $0[bits: flags, 0x10] != 0 ? "Yes" : "No" }) { value, text in
                    value[bits: flags, 0x10] = text == "Yes" ? 1 : 0
                    // Altium's first font and black until chosen.
                    if text == "Yes", value.properties[field + "_CUSTOMFONTID"] == nil { value.properties[field + "_CUSTOMFONTID"] = "1"; value.properties[field + "_CUSTOMCOLOR"] = "0" }
                }
                if custom & 0x10 != 0 {
                    font(label + " font", \.[int: field + "_CUSTOMFONTID"])
                    b.color(label + " color", \.[color: field + "_CUSTOMCOLOR"])
                }
            }
        case .path:
            stroke(filled: n.record == .polygon)
            if n.record != .bezier, !(n.record.map(wiring.contains) ?? false) { style() }
            if n.record == .polyline {
                let ends = ["None", "Arrow", "Solid Arrow", "Tail", "Solid Tail", "Circle", "Square"].enumerated().map { ($1, $0) }
                b.choice("Start line shape", ends, \.[int: "STARTLINESHAPE"], other: { _ in "Unsupported shape" }); b.choice("End line shape", ends, \.[int: "ENDLINESHAPE"], other: { _ in "Unsupported shape" })
                b.choice("Line shape size", weights, \.[int: "LINESHAPESIZE"], other: { _ in "Unsupported size" })
            }
            b.info("Segments", .integer) { String($0.record == .bezier ? max(0, $0.vertices.count - 1) / 3 : $0.record == .polygon ? $0.vertices.count : max(0, $0.vertices.count - 1)) }
            b.measuredLength("Length") { node in
                var vertices = node.vertices.map { ScenePoint(x: Double($0.x), y: Double($0.y)) }
                // ponytail: curve length uses the renderer's 16 chords per cubic; refine both if finer measurement is needed.
                if node.record == .bezier { vertices = SchematicCurves.bezier(vertices) }
                if node.record == .polygon, let first = vertices.first { vertices.append(first) }
                return zip(vertices, vertices.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
            }
            b.group = "Location"
            b.add("Vertices", .points, compare: { String(describing: $0.vertices) }, get: { format($0.vertices, c.unit) }) { value, text in
                let points = try parse(text, c.unit, key: "Vertices"), count = points.count
                let rule: String?
                switch value.record {
                case .bezier: rule = count >= 4 && (count - 1) % 3 == 0 ? nil : "Bezier needs 4 points plus 3 per additional segment"
                case .polygon: rule = count >= 3 ? nil : "Polygon needs at least 3 points"
                case .line: rule = count == 2 ? nil : "Line needs exactly 2 points"
                default: rule = count >= 2 ? nil : "Path needs at least 2 points"
                }
                if let rule { throw CommandError.invalidArgument("Vertices: " + rule) }
                value.vertices = points
            }
        case .rectangle, .image:
            if n.record == .textFrame || n.record == .note {
                if n.record == .note { b.text("Author", \.[text: "AUTHOR"]) }
                b.lines("Text", \.[text: "TEXT"]); font(); b.color("Text color", \.textColor)
                // 0 or missing is centred.
                b.choice("Alignment", [("Center", 0), ("Left", 1), ("Right", 2)], \.[int: "ALIGNMENT"], other: { _ in "Unsupported alignment" })
                b.flag("Word wrap", \.[flag: "WORDWRAP"]); b.flag("Clip to area", \.[flag: "CLIPTORECT"]); b.length("Text margin", \.[coordinate: "TEXTMARGIN"])
                b.flag("Show border", \.[flag: "SHOWBORDER"])
            }
            if n.record == .image {
                b.text("File name", \.[text: "FILENAME"]); b.flag("Embedded", \.[flag: "EMBEDIMAGE"])
                b.flag("Keep aspect", \.[flag: "KEEPASPECT"]); b.flag("Show border", \.[flag: "SHOWBORDER"])
            }
            stroke(filled: n.record != .image)
            if ![.image, .sheetSymbol, .harnessConnector].contains(n.record) { style() }
            // The size moves the second corner (editor-ux J5, the boards' W and H).
            b.length("Width", \.width); b.length("Height", \.height)
            b.group = "Location"; b.length("X1", \.location.x); b.length("Y1", \.location.y); b.length("X2", \.corner.x); b.length("Y2", \.corner.y)
            if n.record == .roundRectangle { b.length("Corner X radius", \.[coordinate: "CORNERXRADIUS"]); b.length("Corner Y radius", \.[coordinate: "CORNERYRADIUS"]) }
        case let .arc(rx, ry, _, _):
            stroke(filled: n.record == .pie)
            if n.record == .ellipticalArc { style() }
            b.group = "Location"; b.length("X", \.location.x); b.length("Y", \.location.y)
            if rx == ry, n.record != .ellipticalArc { b.length("Radius", \.radius) } else { b.length("Radius X", \.radiusX); b.length("Radius Y", \.radiusY) }
            b.angle("Start angle", \.startAngle); b.angle("End angle", \.endAngle)
        case .ellipse:
            stroke(filled: true); style()
            b.group = "Location"; b.length("X", \.location.x); b.length("Y", \.location.y); b.length("Radius X", \.radiusX); b.length("Radius Y", \.radiusY)
        case .text:
            if n.record == .parameter { b.text("Name", \.parameterName); b.text("Value", \.textValue) } else { b.text("Text", \.textValue) }
            font(); b.color("Color", \.color)
            if n.record != .label, n.record != .netLabel { b.flag("Hidden", \.hidden) }
            if n.record == .parameter { b.flag("Show name", \.[flag: "SHOWNAME"]) }
            // READONLYSTATE bits: 1 name, 2 value; Altium's lock icons.
            if n.record == .parameter || n.record == .designator { b.flag("Auto position", \.autoPosition); b.flag("Name locked", \.[bits: "READONLYSTATE", 1]); b.flag("Value locked", \.[bits: "READONLYSTATE", 2]) }
            b.group = "Location"; b.length("X", \.location.x); b.length("Y", \.location.y); b.choice("Orientation", quarter, \.orientation, other: { _ in "Unsupported orientation" })
            let corners = ["Bottom Left", "Bottom Center", "Bottom Right", "Center Left", "Center", "Center Right", "Top Left", "Top Center", "Top Right"]
            b.choice("Justification", corners.enumerated().map { ($1, $0) }, \.justification, other: { _ in "Unsupported justification" })
            b.flag("Mirrored", \.mirrored)
        case .power:
            b.text("Name", \.powerName)
            // Altium's power port styles; an off-sheet connector keeps its own.
            if n.properties["ISCROSSSHEETCONNECTOR"] != "T" {
                let styles = ["Circle", "Arrow", "Bar", "Wave", "Power Ground", "Signal Ground", "Earth", "GOST Arrow", "GOST Power Ground", "GOST Earth", "GOST Bar"]
                b.choice("Style", styles.enumerated().map { ($1, $0) }, \.powerStyle, other: { _ in "Unsupported style" }); b.flag("Show net name", \.[flag: "SHOWNETNAME"])
            } else { b.choice("Style", [("Left", 0), ("Right", 1)], \.powerStyle, other: { _ in "Unsupported style" }) }
            font(); b.color("Color", \.color)
            b.group = "Location"; b.length("X", \.location.x); b.length("Y", \.location.y); b.choice("Orientation", quarter, \.orientation, other: { _ in "Unsupported orientation" })
        case .port:
            b.text("Name", \.portName)
            b.choice("IO type", ["Unspecified", "Output", "Input", "Bidirectional"].enumerated().map { ($1, $0) }, \.[int: "IOTYPE"], other: { _ in "Unsupported io type" })
            let styles = ["None (Horizontal)", "Left", "Right", "Left & Right", "None (Vertical)", "Top", "Bottom", "Top & Bottom"]
            b.choice("Style", styles.enumerated().map { ($1, $0) }, \.portStyle, other: { _ in "Unsupported style" })
            b.choice("Border width", weights, \.[int: "BORDERWIDTH"], other: { _ in "Unsupported width" })
            b.flag("Autosize", \.[flag: "AUTOSIZE"]); b.text("Harness type", \.[text: "HARNESSTYPE"])
            font(); b.color("Border color", \.color); b.color("Fill color", \.areaColor); b.color("Text color", \.textColor)
            b.group = "Location"; b.length("X", \.location.x); b.length("Y", \.location.y); b.length("Width", \.portWidth); b.length("Height", \.portHeight)
        // An entry's place is its box edge and distance (`place(on:at:)`), not a location.
        case _ where n.record == .sheetEntry || n.record == .harnessEntry:
            b.text("Name", \.[text: "NAME"])
            if n.record == .sheetEntry { b.choice("IO type", ["Unspecified", "Output", "Input", "Bidirectional"].enumerated().map { ($1, $0) }, \.[int: "IOTYPE"], other: { _ in "Unsupported io type" }) }
            b.text("Harness type", \.[text: "HARNESSTYPE"])
            if n.record == .sheetEntry {
                let styles = ["None (Horizontal)", "Left", "Right", "Left & Right", "None (Vertical)", "Top", "Bottom", "Top & Bottom"]
                b.choice("Style", styles.enumerated().map { ($1, $0) }, \.[int: "STYLE"], other: { _ in "Unsupported style" })
                let arrows = ["Block & Triangle", "Triangle", "Arrow", "Arrow Tail"]
                b.choice("Arrow kind", arrows.map { ($0, $0) }, \.entryArrow, other: { $0 })
            }
            b.choice("Text style", [("Full", "Full"), ("Prefix", "Prefix")], \.entryTextStyle, other: { $0 })
            font("Font", \.[int: "TEXTFONTID"])
            b.color("Color", \.color); b.color("Fill color", \.areaColor); b.color("Text color", \.textColor)
            b.group = "Location"
            let sides = ["Left", "Right", "Top", "Bottom"], box = n.parent.flatMap(c.entryBox)
            b.add("Side", .choice(sides), editable: box != nil, reason: "An entry needs its parent box", get: { sides.indices.contains($0[int: "SIDE"]) ? sides[$0[int: "SIDE"]] : "Unsupported side" }) { value, text in
                guard let side = sides.firstIndex(of: text), let box else { throw CommandError.invalidArgument("Side: choose an edge of the parent box") }
                try value.place(on: box, side: SchematicSide(rawValue: side)!, distance: value.entryDistance)
            }
            // Apply after Side when both are edited, so the new edge sets the distance limit.
            b.add("Distance from top", .length, editable: box != nil, reason: "An entry needs its parent box", compare: { String($0.entryDistance) }, get: { PropertyFormat.length($0.entryDistance, c.unit, locale: c.locale) }) { value, text in
                guard let distance = PropertyFormat.parseLength(text, c.unit, locale: c.locale), let side = SchematicSide(rawValue: value[int: "SIDE"]), let box else { throw CommandError.invalidArgument("Distance from top: enter a length on the parent box") }
                try value.place(on: box, side: side, distance: distance)
            }
        default:
            if n.record == .junction { b.choice("Size", weights.map { ($0.0, Int64($0.1)) }, \.junctionSize, other: { _ in "Unsupported size" }); b.flag("Locked", \.[flag: "LOCKED"]) }
            if n.record == .parameterSet {
                b.text("Name", \.parameterName)
                b.choice("Style", [("Large", 0), ("Tiny", 1)], \.[int: "STYLE"], other: { _ in "Unsupported style" })
            }
            if n.record == .noERC {
                b.choice("Symbol", NoERCProperties.symbols.map { ($0, $0) }, \.noERCSymbol, other: { $0 })
                b.flag("Active", \.noERCActive)
                b.choice("Suppress", [("All violations", true), ("Specific violations", false)], \.noERCSuppressAll, other: { _ in "" })
                for (key, field, options, quoted) in [("Suppressed violations", "ERRORKINDSETTOSUPPRESS", NoERCProperties.violations, true),
                                                      ("Connection pairs", "CONNECTIONPAIRSTOSUPPRESS", NoERCProperties.pairs, false)] {
                    b.add(key, .multiChoice(options.map(\.value)), get: { NoERCProperties.selected($0.properties[field] ?? "", options) }) { value, text in
                        let stored = value.properties[field] ?? ""
                        let changed = try NoERCProperties.replacing(stored, with: text, options: options, quoted: quoted)
                        if changed != stored { value.properties[field] = changed }
                    }
                    b.specs[b.specs.count - 1].options = options
                }
                b.info("Other stored suppressions", .text) { node in
                    [("ERRORKINDSETTOSUPPRESS", NoERCProperties.violations), ("CONNECTIONPAIRSTOSUPPRESS", NoERCProperties.pairs)].flatMap { field, options in
                        NoERCProperties.tokens(node.properties[field] ?? "").filter { token in !options.contains { $0.value.caseInsensitiveCompare(NoERCProperties.name(token)) == .orderedSame } }
                    }.joined(separator: ",")
                }
            }
            b.color("Color", \.color)
            b.group = "Location"; b.length("X", \.location.x); b.length("Y", \.location.y)
            if n.record == .noERC || n.record == .parameterSet { b.choice("Orientation", quarter, \.orientation, other: { _ in "Unsupported orientation" }) }
        }
        for field in c.schematicDetails where !b.specs.contains(where: { $0.key == field.name }) { b.info(field.name, .text) { _ in field.value } }
        return b.specs
    }
}

extension LibraryProperties.Builder {
    /// A read-only derived value.
    mutating func info(_ key: String, _ kind: LibraryProperty.Kind, compare: ((T) -> String)? = nil, _ get: @escaping (T) -> String) { add(key, kind, editable: false, compare: compare, get: get) { _, _ in } }
    mutating func measuredLength(_ key: String, _ get: @escaping (T) -> Double) {
        let c = c
        info(key, .length, compare: { String(get($0)) }) { PropertyFormat.length(measured: get($0), c.unit, locale: c.locale) }
    }
    /// A Windows COLORREF (0x00BBGGRR) as #RRGGBB.
    mutating func color(_ key: String, _ path: WritableKeyPath<T, UInt32>) {
        add(key, .color, get: { v in let c = v[keyPath: path]; return String(format: "#%02X%02X%02X", c & 0xFF, c >> 8 & 0xFF, c >> 16 & 0xFF) }) { value, text in
            let hex = text.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            guard hex.count == 6, let rgb = UInt32(hex, radix: 16) else { throw CommandError.invalidArgument("\(key): enter #RRGGBB") }
            value[keyPath: path] = (rgb >> 16) | (rgb & 0xFF00) | (rgb & 0xFF) << 16
        }
    }
    /// Vertices as "x, y; x, y unit" (point decimals, so commas only separate); several contours one per line.
    mutating func points(_ key: String, _ path: WritableKeyPath<T, [SchematicPoint]>) {
        let c = c
        add(key, .points, compare: { String(describing: $0[keyPath: path]) }, get: { LibraryProperties.format($0[keyPath: path], c.unit) }) { value, text in value[keyPath: path] = try LibraryProperties.parse(text, c.unit, key: key) }
    }
    mutating func points(_ key: String, _ path: WritableKeyPath<T, [[SchematicPoint]]>) {
        let c = c
        add(key, .points, compare: { String(describing: $0[keyPath: path]) }, get: { $0[keyPath: path].map { LibraryProperties.format($0, c.unit) }.joined(separator: "\n") }) { value, text in
            value[keyPath: path] = try text.split(separator: "\n").map { try LibraryProperties.parse(String($0), c.unit, key: key) }
        }
    }
}

extension LibraryProperties {
    /// The installed font families, offered beside the table's own.
    static let systemFamilies = (CTFontManagerCopyAvailableFontFamilyNames() as? [String] ?? []).sorted()
    /// "Times New Roman 10 Bold Italic Underline".
    public static func fontText(_ font: SchematicFont, locale: Locale = .current) -> String {
        font.name + " " + PropertyFormat.number(font.size, digits: 2, locale: locale) + (font.bold ? " Bold" : "") + (font.italic ? " Italic" : "") + (font.underline ? " Underline" : "")
    }
    /// `fontText`'s inverse, read from the end (a family may end in Bold): Bold, Italic and Underline, an optional pt, the size, the family.
    public static func parseFont(_ text: String, locale: Locale = .current) -> SchematicFont? {
        var words = text.split(separator: " ").map(String.init), font = SchematicFont()
        while let last = words.last, ["Bold", "Italic", "Underline"].contains(last) { if last == "Bold" { font.bold = true } else if last == "Italic" { font.italic = true } else { font.underline = true }; words.removeLast() }
        if words.last?.lowercased() == "pt" { words.removeLast() }
        guard words.count > 1, let size = PropertyFormat.parse(words.removeLast(), suffix: "pt", locale: locale), size > 0 else { return nil }
        font.name = words.joined(separator: " "); font.size = size
        return font
    }
    private static let posix = Locale(identifier: "en_US_POSIX")
    static func format(_ points: [SchematicPoint], _ unit: LengthUnit) -> String {
        let digits = unit == .mm ? 4 : 2
        func n(_ v: Int64) -> String { PropertyFormat.number(Double(v) / unit.ticks, digits: digits, locale: posix) }
        return points.map { "\(n($0.x)), \(n($0.y))" }.joined(separator: "; ") + " " + unit.rawValue
    }
    static func parse(_ text: String, _ unit: LengthUnit, key: String) throws -> [SchematicPoint] {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), unit = unit
        if let named = LengthUnit.allCases.first(where: { t.hasSuffix($0.rawValue) }) { unit = named; t.removeLast(named.rawValue.count) }
        return try t.split(separator: ";").map { pair in
            let xy = pair.split(separator: ",").compactMap { PropertyFormat.parseLength(String($0), unit, locale: posix) }
            guard xy.count == 2 else { throw CommandError.invalidArgument("\(key): use x, y; x, y in \(unit.rawValue)") }
            return SchematicPoint(x: xy[0], y: xy[1])
        }
    }
}

/// A region primitive's payload.
struct RegionTarget {
    var header: PrimitiveHeader, kind: UInt8, outline: [SchematicPoint], holes: [[SchematicPoint]]
}

/// A pad with its per-layer stack. Shape and size edits keep the stack consistent: the whole-stack entry (`0x01800004`) and the
/// inner-layer arrays follow the top and middle sizes they matched before.
struct PadTarget {
    /// `all`: a simple stack's one shape on every layer.
    enum Part: Int, Hashable { case all = -1, top, middle, bottom }
    var pad: Pad, stack: PadStack?

    /// Copper slots of a part: 0 Top, 1-30 Mid, 31 Bottom.
    func slots(_ part: Part) -> Range<Int> { switch part { case .all: 0..<32; case .top: 0..<1; case .middle: 1..<31; case .bottom: 31..<32 } }
    func shape(_ part: Part) -> PadShape { part == .middle ? pad.middle : part == .bottom ? pad.bottom : pad.top }
    mutating func setShape(_ part: Part, _ s: PadShape) {
        switch part {
        case .all: pad.top = s; pad.middle = s; pad.bottom = s
        case .top: pad.top = s
        case .middle: pad.middle = s
        case .bottom: pad.bottom = s
        }
    }
    private var perLayer: Bool { stack.map { $0.alternativeShape.count == 32 && $0.cornerRadius.count == 32 } ?? false }
    /// The shape code; 9 (rounded rectangle) when the stack says so.
    subscript(code part: Part) -> UInt8 {
        get { perLayer && stack!.roundedRectangle && stack!.alternativeShape[slots(part).lowerBound] == 9 ? 9 : shape(part).shape }
        set {
            update { t in
                var s = t.shape(part); s.shape = newValue == 9 ? 2 : newValue; t.setShape(part, s)
                guard t.perLayer, var st = t.stack else { return }
                // Unflagged per-layer bytes are defaults (B55): seed every slot from its main shape before the flag can be set.
                if !st.roundedRectangle {
                    for part in [Part.top, .middle, .bottom] { for i in t.slots(part) { st.alternativeShape[i] = t.shape(part).shape; st.cornerRadius[i] = 0 } }
                }
                for i in t.slots(part) { st.alternativeShape[i] = newValue; st.cornerRadius[i] = newValue == 9 ? (st.cornerRadius[i] == 0 ? 50 : st.cornerRadius[i]) : 0 }
                st.roundedRectangle = st.alternativeShape.contains(9); t.stack = st
            }
        }
    }
    subscript(sizeX part: Part) -> Int64 {
        get { shape(part).sizeX }
        set { update { var s = $0.shape(part); s.sizeX = newValue; $0.setShape(part, s) } }
    }
    subscript(sizeY part: Part) -> Int64 {
        get { shape(part).sizeY }
        set { update { var s = $0.shape(part); s.sizeY = newValue; $0.setShape(part, s) } }
    }
    /// Percent of the first rounded-rectangle layer; nil when no layer is one.
    var cornerRadius: Int? {
        get { guard perLayer, let i = stack!.alternativeShape.firstIndex(of: 9) else { return nil }; return Int(stack!.cornerRadius[i]) }
        set { update { t in guard var st = t.stack, let n = newValue else { return }; for i in 0..<32 where st.alternativeShape[i] == 9 { st.cornerRadius[i] = UInt8(n) }; t.stack = st } }
    }
    /// Simple uses the top shape on every layer.
    var mode: UInt8 {
        get { pad.stackMode }
        set {
            update { t in
                t.pad.stackMode = newValue
                guard newValue == 0 else { return }
                t.pad.middle = t.pad.top; t.pad.bottom = t.pad.top
                if t.perLayer, var st = t.stack { for i in 1..<32 { st.alternativeShape[i] = st.alternativeShape[0]; st.cornerRadius[i] = st.cornerRadius[0] }; t.stack = st }
            }
        }
    }
    private mutating func update(_ body: (inout PadTarget) -> Void) {
        let before = self
        body(&self)
        guard var st = stack else { return }
        // The whole-stack entry follows the top part only while it still equals the previous top part (stored shape and sizes; its radius too
        // for a rounded stack, ignored otherwise: Altium's blocks store 50 % there, kept).
        let radius = { (t: PadTarget) -> UInt8? in t.perLayer && t.stack?.roundedRectangle == true ? t.stack!.cornerRadius[0] : nil }
        let old = (before[code: .top], before.pad.top.sizeX, before.pad.top.sizeY), r = radius(before)
        for i in st.entries.indices where st.entries[i].layer.rawValue == 0x0180_0004 && (st.entries[i].shape, st.entries[i].sizeX, st.entries[i].sizeY) == old
            && (r == nil || st.entries[i].cornerRadius == r) {
            st.entries[i].shape = self[code: .top]; st.entries[i].sizeX = pad.top.sizeX; st.entries[i].sizeY = pad.top.sizeY
            if let n = radius(self) ?? (r == nil ? nil : 0) { st.entries[i].cornerRadius = n }
        }
        let m = before.pad.middle
        if st.innerSizeX.allSatisfy({ $0 == m.sizeX }), st.innerSizeY.allSatisfy({ $0 == m.sizeY }), st.innerShape.allSatisfy({ $0 == m.shape }) {
            st.innerSizeX = st.innerSizeX.map { _ in pad.middle.sizeX }; st.innerSizeY = st.innerSizeY.map { _ in pad.middle.sizeY }; st.innerShape = st.innerShape.map { _ in pad.middle.shape }
        }
        stack = st
    }
    var holeShape: UInt8 { get { stack?.holeShape ?? 0 } set { stack?.holeShape = newValue } }
    var slotLength: Int64 { get { stack?.slotLength ?? 0 } set { stack?.slotLength = newValue } }
    var slotRotation: Double { get { stack?.slotRotation ?? 0 } set { stack?.slotRotation = newValue } }
    /// The pad's offset from its hole, the same on every layer.
    var offsetX: Int64 { get { stack?.offsetX.first ?? 0 } set { if let n = stack?.offsetX.count { stack?.offsetX = Array(repeating: newValue, count: n) } } }
    var offsetY: Int64 { get { stack?.offsetY.first ?? 0 } set { if let n = stack?.offsetY.count { stack?.offsetY = Array(repeating: newValue, count: n) } } }
    // Mask modes: 2 is a manual value, 0/1 the rule; leaving Manual writes 0 (cache invalid, Altium recomputes), 0/1 keep their byte.
    var pasteManual: Bool { get { pad.mask?.pasteMode == 2 } set { let m = pad.mask?.pasteMode ?? 0; pad.mask?.pasteMode = newValue ? 2 : (m == 2 ? 0 : m) } }
    var solderManual: Bool { get { pad.mask?.solderMode == 2 } set { let m = pad.mask?.solderMode ?? 0; pad.mask?.solderMode = newValue ? 2 : (m == 2 ? 0 : m) } }
    var paste: Int64 { get { pad.mask?.paste ?? 0 } set { pad.mask?.paste = newValue } }
    var solder: Int64 { get { pad.mask?.solder ?? 0 } set { pad.mask?.solder = newValue } }
    var fromHole: Bool { get { pad.mask?.fromHole == true } set { pad.mask?.fromHole = newValue } }
}

extension PrimitiveHeader {
    var locked: Bool { get { flags & 0x04 == 0 } set { flags = newValue ? flags & ~0x04 : flags | 0x04 } }
    var keepout: Bool { get { flags & 0x0200 != 0 } set { flags = newValue ? flags | 0x0200 : flags & ~0x0200 } }
    // Header flags 0x20 / 0x40, pads and vias.
    var tentTop: Bool { get { flags & 0x20 != 0 } set { flags = newValue ? flags | 0x20 : flags & ~0x20 } }
    var tentBottom: Bool { get { flags & 0x40 != 0 } set { flags = newValue ? flags | 0x40 : flags & ~0x40 } }
    // Fabrication test point top / bottom, flags 0x80 / 0x100; the lock bit stays the Locked field's.
    var testPointTop: Bool { get { flags & 0x80 != 0 } set { flags = newValue ? flags | 0x80 : flags & ~0x80 } }
    var testPointBottom: Bool { get { flags & 0x100 != 0 } set { flags = newValue ? flags | 0x100 : flags & ~0x100 } }
}

/// A via's solder mask: mode 2 manual, else the rule; front at @54, back at @242, used when @241 is set.
extension Via {
    fileprivate var solderManual: Bool { get { mask?.solderMode == 2 } set { let m = mask?.solderMode ?? 0; mask?.solderMode = newValue ? 2 : (m == 2 ? 0 : m) } }
    /// The front value; with @241 clear the back follows it (they agree in every corpus via).
    fileprivate var solder: Int64 {
        get { mask?.solder ?? 0 }
        set { if mask?.linked != true, mask?.bottomSolder != nil { mask?.bottomSolder = newValue }; mask?.solder = newValue }
    }
    fileprivate var bottomSolder: Int64 { get { mask?.bottomSolder ?? 0 } set { mask?.bottomSolder = newValue } }
    fileprivate var fromHole: Bool { get { mask?.fromHole == true } set { mask?.fromHole = newValue } }
}

/// Symbol record fields the schema edits, as key paths.
extension SchematicNode {
    fileprivate var autoPosition: Bool { get { !self[flag: "NOTAUTOPOSITION"] } set { self[flag: "NOTAUTOPOSITION"] = !newValue } }
    fileprivate var junctionSize: Int64 { get { if case let .junction(size) = content { size } else { 0 } } set { content = .junction(size: newValue) } }
    fileprivate var entryDistance: Int64 { Int64(self[int: "DISTANCEFROMTOP"]) &* 1_000_000 &+ Int64(self[int: "DISTANCEFROMTOP_FRAC1"]) }
    fileprivate var entryArrow: String {
        get { let stored = properties["ARROWKIND"] ?? "Block & Triangle"; return Int(stored).flatMap { ["Block & Triangle", "Triangle", "Arrow", "Arrow Tail"].indices.contains($0) ? ["Block & Triangle", "Triangle", "Arrow", "Arrow Tail"][$0] : nil } ?? stored }
        set { if newValue != entryArrow { properties["ARROWKIND"] = Int(properties["ARROWKIND"] ?? "") == nil ? newValue : String(["Block & Triangle", "Triangle", "Arrow", "Arrow Tail"].firstIndex(of: newValue)!) } }
    }
    fileprivate var entryTextStyle: String { get { properties["TEXTSTYLE"] ?? "Full" } set { if newValue != entryTextStyle { properties["TEXTSTYLE"] = newValue } } }
    fileprivate var pinParts: (length: Int64, flags: Int, name: String, designator: String) {
        get { if case let .pin(l, f, n, d) = content { (l, f, n, d) } else { (0, 0, "", "") } }
        set { if case .pin = content { content = .pin(length: newValue.length, conglomerate: newValue.flags, name: newValue.name, designator: newValue.designator) } }
    }
    fileprivate var pinLength: Int64 { get { pinParts.length } set { pinParts.length = newValue } }
    fileprivate var pinName: String { get { pinParts.name } set { pinParts.name = newValue } }
    fileprivate var pinDesignator: String { get { pinParts.designator } set { pinParts.designator = newValue } }
    /// 0 right, 1 up, 2 left, 3 down (conglomerate bits 0-1).
    fileprivate var pinOrientation: Int { get { pinParts.flags & 3 } set { pinParts.flags = pinParts.flags & ~3 | newValue & 3 } }
    /// Conglomerate bits: 4 hidden (or the record's own hidden flag), 8 show name, 16 show designator.
    fileprivate subscript(pinFlag mask: Int) -> Bool {
        get { pinParts.flags & mask != 0 || mask == 4 && hidden }
        set { pinParts.flags = newValue ? pinParts.flags | mask : pinParts.flags & ~mask; if mask == 4, !newValue { hidden = false } }
    }
    // A missing key reads as its default and stays missing unless the value changes.
    fileprivate var electrical: Int { get { Int(properties["ELECTRICAL"] ?? "") ?? 0 } set { if newValue != electrical { properties["ELECTRICAL"] = String(newValue) } } }
    fileprivate var pinDescription: String { get { properties["DESCRIPTION"] ?? "" } set { if newValue != pinDescription { properties["DESCRIPTION"] = newValue } } }
    fileprivate var parameterName: String { get { properties["NAME"] ?? "" } set { if newValue != parameterName { properties["NAME"] = newValue } } }
    /// A text property (a text frame's `TEXT`, `~1` line breaks as stored); a missing key stays missing unless it changes.
    fileprivate subscript(text key: String) -> String { get { properties[key] ?? "" } set { if newValue != self[text: key] { properties[key] = newValue } } }
    /// The component Type from `COMPONENTKIND`, `COMPONENTKINDVERSION2`, `COMPONENTKINDVERSION3`; set writes Altium's tokens
    /// (`PcbComponentKind.tokens`), a missing key staying missing while it reads 0 (Altium omits `COMPONENTKIND=0` here).
    fileprivate var componentKind: PcbComponentKind {
        get { PcbComponentKind(kind: self[text: "COMPONENTKIND"], version2: self[text: "COMPONENTKINDVERSION2"], version3: self[text: "COMPONENTKINDVERSION3"]) }
        set {
            guard newValue != componentKind else { return }
            for (key, value) in newValue.tokens(version2: self[text: "COMPONENTKINDVERSION2"], version3: self[text: "COMPONENTKINDVERSION3"]) ?? [] { self[int: key] = Int(value)! }
            // Altium leaves a version key out when it is 0.
            for key in ["COMPONENTKINDVERSION2", "COMPONENTKINDVERSION3"] where properties[key].flatMap(Int.init) == 0 { properties[key] = nil }
        }
    }
    fileprivate subscript(flag key: String) -> Bool { get { properties[key]?.uppercased() == "T" } set { if newValue != self[flag: key] { properties[key] = newValue ? "T" : "F" } } }
    /// An integer property (0 when missing); a missing key stays missing unless the value changes.
    fileprivate subscript(int key: String) -> Int { get { Int(properties[key] ?? "") ?? 0 } set { if newValue != self[int: key] { properties[key] = String(newValue) } } }
    /// The bits of `mask` in an integer property, shifted down (a pin text's rotation is bits 2-3).
    fileprivate subscript(bits key: String, mask: Int) -> Int {
        get { (self[int: key] & mask) >> mask.trailingZeroBitCount }
        set { self[int: key] = self[int: key] & ~mask | (newValue << mask.trailingZeroBitCount) & mask }
    }
    fileprivate subscript(color key: String) -> UInt32 { get { UInt32(properties[key] ?? "") ?? 0 } set { if newValue != self[color: key] { properties[key] = String(newValue) } } }
    /// The part swap ID: SWAPIDPART before `|&|` (`¦&¦` in a text record), the pin sequence after it kept; a value without the
    /// separator is all part.
    fileprivate var swapPart: String {
        get { let raw = self[text: "SWAPIDPART"]; return raw.components(separatedBy: raw.contains("¦&¦") ? "¦&¦" : "|&|")[0] }
        set {
            let raw = self[text: "SWAPIDPART"], separator = raw.contains("¦&¦") ? "¦&¦" : "|&|"
            if let range = raw.range(of: separator) { self[text: "SWAPIDPART"] = newValue + raw[range.lowerBound...] }
            else { self[text: "SWAPIDPART"] = raw.isEmpty && !newValue.isEmpty ? newValue + separator : newValue }
        }
    }
    fileprivate var powerName: String {
        get { if case let .power(name, _) = content { name } else { "" } }
        set { if case let .power(_, style) = content { content = .power(name: newValue, style: style) } }
    }
    fileprivate var powerStyle: Int {
        get { if case let .power(_, style) = content { style } else { 0 } }
        set { if case let .power(name, _) = content { content = .power(name: name, style: newValue) } }
    }
    fileprivate var portParts: (name: String, width: Int64, height: Int64, style: Int) {
        get { if case let .port(n, w, h, s) = content { (n, w, h, s) } else { ("", 0, 0, 0) } }
        set { if case .port = content { content = .port(name: newValue.name, width: newValue.width, height: newValue.height, style: newValue.style) } }
    }
    fileprivate var portName: String { get { portParts.name } set { portParts.name = newValue } }
    fileprivate var portWidth: Int64 { get { portParts.width } set { portParts.width = newValue } }
    fileprivate var portHeight: Int64 { get { portParts.height } set { portParts.height = newValue } }
    fileprivate var portStyle: Int { get { portParts.style } set { portParts.style = newValue } }
    fileprivate var componentParts: (part: Int, mode: Int, reference: String) {
        get { if case let .component(p, m, r) = content { (p, m, r) } else { (1, 0, "") } }
        set { if case .component = content { content = .component(currentPart: newValue.part, displayMode: newValue.mode, reference: newValue.reference) } }
    }
    fileprivate var currentPart: Int { get { componentParts.part } set { componentParts.part = newValue } }
    fileprivate var componentMode: Int { get { componentParts.mode } set { componentParts.mode = newValue } }
    fileprivate var textColor: UInt32 { get { UInt32(properties["TEXTCOLOR"] ?? "") ?? 0 } set { if newValue != textColor { properties["TEXTCOLOR"] = String(newValue) } } }
    fileprivate var textValue: String { get { if case let .text(t) = content { t } else { "" } } set { if case .text = content { content = .text(newValue) } } }
    fileprivate var vertices: [SchematicPoint] {
        get { if case let .path(p, _) = content { p } else { [] } }
        set {
            guard case let .path(_, closed) = content else { return }
            content = .path(newValue, closed: closed)
            // A line's first point is its location (`CORNER` the second).
            if record == .line, let first = newValue.first { location = first }
        }
    }
    fileprivate var corner: SchematicPoint {
        get { switch content { case let .rectangle(p), let .image(p): p; default: .init() } }
        set { switch content { case .rectangle: content = .rectangle(newValue); case .image: content = .image(corner: newValue); default: break } }
    }
    /// A box's size: the second corner's distance from the location, on the side it is.
    fileprivate var width: Int64 { get { abs(corner.x - location.x) } set { corner.x = location.x + (corner.x < location.x ? -newValue : newValue) } }
    fileprivate var height: Int64 { get { abs(corner.y - location.y) } set { corner.y = location.y + (corner.y < location.y ? -newValue : newValue) } }
    fileprivate var radiusX: Int64 {
        get { switch content { case let .arc(x, _, _, _), let .ellipse(x, _): x; default: 0 } }
        set { switch content { case let .arc(_, y, a, b): content = .arc(radiusX: newValue, radiusY: y, start: a, end: b); case let .ellipse(_, y): content = .ellipse(radiusX: newValue, radiusY: y); default: break } }
    }
    fileprivate var radiusY: Int64 {
        get { switch content { case let .arc(_, y, _, _), let .ellipse(_, y): y; default: 0 } }
        set { switch content { case let .arc(x, _, a, b): content = .arc(radiusX: x, radiusY: newValue, start: a, end: b); case let .ellipse(x, _): content = .ellipse(radiusX: x, radiusY: newValue); default: break } }
    }
    /// A circular arc's one radius.
    fileprivate var radius: Int64 { get { radiusX } set { radiusX = newValue; radiusY = newValue } }
    fileprivate var startAngle: Double {
        get { if case let .arc(_, _, a, _) = content { a } else { 0 } }
        set { if case let .arc(x, y, _, b) = content { content = .arc(radiusX: x, radiusY: y, start: newValue, end: b) } }
    }
    fileprivate var endAngle: Double {
        get { if case let .arc(_, _, _, b) = content { b } else { 0 } }
        set { if case let .arc(x, y, a, _) = content { content = .arc(radiusX: x, radiusY: y, start: a, end: newValue) } }
    }
}

extension SchematicNode {
    fileprivate var noERCSymbol: String { get { properties["SYMBOL"] ?? "Thin Cross" } set { if newValue != noERCSymbol { properties["SYMBOL"] = newValue } } }
    fileprivate var noERCActive: Bool { get { properties["ISACTIVE"].map { ["T", "TRUE"].contains($0.uppercased()) } ?? true } set { if newValue != noERCActive { properties["ISACTIVE"] = newValue ? "T" : "F" } } }
    fileprivate var noERCSuppressAll: Bool { get { properties["SUPPRESSALL"].map { ["T", "TRUE"].contains($0.uppercased()) } ?? true } set { if newValue != noERCSuppressAll { properties["SUPPRESSALL"] = newValue ? "T" : "F" } } }
}
