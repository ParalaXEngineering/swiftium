import Foundation
import SwiftiumModel

private typealias EditError = PcbConstraintEditError

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespaces) }
}

/// One Board6 row family (`V9_STACK_LAYER<i>_`, `LAYER_V8_<i>`, `V9_CACHE_LAYER<i>_`): rows `0..<n` one
/// after another in index order, each as its properties after the index (`_NAME`, `NAME`, `_{GUID}CONTEXT`) with their value
/// bytes. Rebuilding gives the span's bytes back with the rows numbered from 0, so inserting or removing a row renumbers only
/// the rows after it.
struct RowFamily {
    typealias Row = [(field: String, value: Data)]
    let prefix: String
    /// From the `|` before the first key to the end of the last value; nil without rows.
    let span: Range<Int>?
    var rows: [Row]

    init(_ text: Data, prefix: String, separator: String) throws {
        self.prefix = prefix
        var found: [(index: Int, field: String, key: Range<Int>, value: Range<Int>, ordinal: Int)] = []
        var ordinal = 0
        text.withUnsafeBytes { raw in
            forEachProperty(raw) { key, value in
                defer { ordinal += 1 }
                let k = raw.string(key)
                guard k.uppercased().hasPrefix(prefix) else { return }
                let rest = k.dropFirst(prefix.count), digits = rest.prefix { $0.isASCII && $0.isNumber }
                let field = String(rest.dropFirst(digits.count))
                guard let i = Int(digits), field.hasPrefix(separator), let first = field.dropFirst(separator.count).first, !first.isNumber else { return }
                found.append((i, field, key, value, ordinal))
            }
        }
        rows = []
        guard let head = found.first, let last = found.last else { span = nil; return }
        let refused = EditError.refused("The \(prefix) rows of Board6 are not one plain run of keys in row order.")
        for (j, f) in found.enumerated() {
            guard f.ordinal == head.ordinal + j, f.index == rows.count - 1 || f.index == rows.count else { throw refused }
            if f.index == rows.count { rows.append([]) }
            rows[f.index].append((f.field, Data(text[f.value])))
        }
        guard head.key.lowerBound > 0, text[head.key.lowerBound - 1] == UInt8(ascii: "|") else { throw refused }
        span = head.key.lowerBound - 1..<last.value.upperBound
        guard Data(text[span!]) == bytes else { throw refused }
    }

    var bytes: Data {
        var data = Data()
        for (i, row) in rows.enumerated() { for p in row { data += Data("|\(prefix)\(i)\(p.field)=".utf8) + p.value } }
        return data
    }

    static func value(_ row: Row, _ field: String) -> String? {
        row.first { $0.field.uppercased() == field }.flatMap { String(data: $0.value, encoding: .windowsCP1252) }
    }

    /// `row` with saved fields replaced: each of `values` must be there, `optional` ones only when they are.
    static func setting(_ row: Row, _ values: [String: String], optional: [String: String] = [:]) throws -> Row {
        var row = row
        for (field, value) in values.merging(optional, uniquingKeysWith: { a, _ in a }) {
            guard let i = row.firstIndex(where: { $0.field.uppercased() == field }) else {
                if optional[field] != nil { continue }
                throw EditError.refused("A stack row to copy has no \(field.drop { $0 == "_" }).")
            }
            row[i].value = try encoded(value, key: field)
        }
        return row
    }

    /// The `_{substack GUID}CONTEXT` and `USEDBYPRIMS` fields: rows in the stack carry them, the cache's other rows do not.
    static func isContext(_ field: String) -> Bool { field.contains("{") }

    /// A V9 or cache row as a `LAYER_V8_` row: the same fields without the separator (`_NAME` → `NAME`), and no
    /// `COPPERORIENTATION` (V9 and cache rows save it when 1; no corpus `LAYER_V8_` row does).
    static func v8(_ row: Row) -> Row {
        row.filter { $0.field.uppercased() != "_COPPERORIENTATION" }.map { (isContext($0.field) ? $0.field : String($0.field.dropFirst()), $0.value) }
    }
}

/// Adding and removing copper layers: every Board6 representation of the stack and the stack XML together.
extension BoardStackEditor {
    private static let dielectricKinds: Set<PcbLayerStack.Kind> = [.core, .prepreg, .dielectric]

    private static func bare(_ guid: String) -> String { impedanceID(guid) }

    /// The checked row families. The V9 rows are the decoded stack, in order; `LAYER_V8_` rows `0..<n` are the same layers (GUID
    /// and id); the cache has one row with the GUID of each stack layer; the legacy `NEXT` chain from Top is the copper layers in
    /// order with `PREV` its reverse; the XML `Layer` elements are the stack's rows in order (pastes may be absent, copper and
    /// dielectrics not). Rows with Unicode twins are refused: no saved board shows how Altium numbers them.
    private func families() throws -> (v9: RowFamily, v8: RowFamily?, cache: RowFamily) {
        let families = ["V9_STACK_LAYER", "LAYER_V8_", "V9_CACHE_LAYER"]
        if let twin = index.keys.first(where: { k in ["%UTF8%", "UNICODE__"].contains { k.hasPrefix($0) && families.contains(where: k.dropFirst($0.count).hasPrefix) } }) {
            throw EditError.refused("\(twin) is a Unicode twin of a stack row key; no saved board shows how such rows are numbered.")
        }
        // Flat span and V8 impedance families name layers by GUID; no corpus board has them, so they are not rewritten.
        if let key = index.keys.sorted().first(where: { k in ["VIASPAN_V8_", "DRILLPAIR_V8_", "IMPEDANCEPROFILE_V8_", "TRACEIMPEDANCE_V8_"].contains(where: k.hasPrefix) }) {
            throw EditError.refused("Board6 saves \(key) (V8 via spans, drill spans or impedance profiles naming layers); adding or removing a layer would leave them stale.")
        }
        let v9 = try RowFamily(text, prefix: "V9_STACK_LAYER", separator: "_")
        guard stack.layers.map(\.row) == Array(v9.rows.indices), stack.layers.allSatisfy({ $0.layerID != nil && $0.guid != nil }) else {
            throw EditError.refused("The V9 stack has rows that are not physical layers with an ID and a LAYERID.")
        }
        let guids = stack.layers.map { impedanceID($0.guid!) }
        guard Set(guids).count == guids.count else { throw EditError.refused("Two stack rows share a GUID.") }
        var v8: RowFamily?
        if index.keys.contains(where: { $0.hasPrefix("LAYER_V8_") }) {
            let f = try RowFamily(text, prefix: "LAYER_V8_", separator: "")
            guard f.rows.count >= v9.rows.count, zip(f.rows, stack.layers).allSatisfy({ row, layer in
                RowFamily.value(row, "ID").map(impedanceID) == impedanceID(layer.guid!) && RowFamily.value(row, "LAYERID")?.trimmed == String(layer.layerID!)
            }) else { throw EditError.refused("The LAYER_V8_ rows do not start with the V9 stack rows; the saved representations disagree.") }
            v8 = f
        }
        let cache = try RowFamily(text, prefix: "V9_CACHE_LAYER", separator: "_")
        for layer in stack.layers {
            let rows = cache.rows.filter { RowFamily.value($0, "_LAYERID")?.trimmed == String(layer.layerID!) }
            guard rows.count == 1, RowFamily.value(rows[0], "_ID").map(impedanceID) == impedanceID(layer.guid!) else {
                throw EditError.refused("\(layer.name) has no single V9_CACHE_LAYER row with its GUID; the saved representations disagree.")
            }
        }
        let copper = try stack.layers.filter(\.kind.isCopper).map(legacy)
        var chain: [Int] = [], n = 1
        while n != 0, chain.count <= 82 {
            chain.append(n)
            n = value("LAYER\(n)NEXT").flatMap { Int($0.trimmed) } ?? -1
        }
        guard chain == copper, chain.indices.allSatisfy({ value("LAYER\(chain[$0])PREV").flatMap { Int($0.trimmed) } == ($0 == 0 ? 0 : chain[$0 - 1]) }) else {
            throw EditError.refused("The legacy LAYER<n>NEXT/PREV chain is not the copper stack; the saved representations disagree.")
        }
        if let xml {
            let ids = xmlLayerElements().map { xml.attribute($0, "Id").map(impedanceID) ?? "" }
            let needed = stack.layers.filter { $0.kind.isCopper || Self.dielectricKinds.contains($0.kind) }.map { impedanceID($0.guid!) }
            guard Set(ids).count == ids.count, ids.allSatisfy(guids.contains), guids.filter(ids.contains) == ids, needed.allSatisfy(ids.contains) else {
                throw EditError.refused("The layer stack XML does not list the stack's layers in order.")
            }
        }
        try checkFields(v9, v8, cache)
        return (v9, v8, cache)
    }

    /// The Layer Stack Manager type GUID of each decoded kind; `.dielectric` is the generic dielectric (`DIELTYPE` 0).
    static let typeIDs: [PcbLayerStack.Kind: String] = [
        .signal: "f4eccd87-2cfb-4f37-be50-4f3a272b4d01", .plane: "f59fab94-c5ed-467d-94cd-f60a323c5d5b", .core: "136c62ef-1fa6-4897-ae71-7e797b632b92",
        .prepreg: "1a79611a-039d-4d40-a204-53c26c50f8b5", .dielectric: "92b02d5e-8d69-48a8-880e-ac4b77db099d", .solderMask: "7b384237-13d8-4318-8bcb-accd8d9a51e7",
        .overlay: "c7ef040e-8d00-490b-b00c-a7e7823ff174", .paste: "e6a36257-b90f-45e5-9f8d-a213ecdb687c",
    ]

    /// Altium 26.1.1's default copper of an added layer: 1 oz `CF-004` foil, its XML properties as
    /// Altium writes them (`CopperOrientation` added by the writer).
    static let foil = (thickness: "1.378mil", weight: "1oz", material: "CF-004", xml: [
        ("Material", "EntityReference", "e85f4f0a-a124-40fc-8272-9070953eff8f:CF-004"),
        ("Weight", "Altium.Data.Dimensional.MassOunceValue, Altium.Data.Dimensional, Version=1.0.0.0, Culture=neutral, PublicKeyToken=51600b9dd346ed18", "1oz"),
        ("Process", "String", "ED"), ("Material.Manufacturer", "String", "Altium Designer"), ("Material.Description", "String", "Copper Foil"),
        ("Thickness", "LengthValue", "0.035mm"),
    ])
    /// Altium 26.1.1's default dielectric of an added layer: `PP-006` prepreg, 2.8 mil, Dk 4.1, Df 0.02.
    static let prepreg = (height: "2.8mil", material: "PP-006", dk: "4.100", df: "0.020", xml: [
        ("Material", "EntityReference", "ef276e5f-84aa-4704-bba3-5eac9085db70:PP-006"), ("Material.Constructions", "String", "1080"),
        ("Material.Resin", "Altium.Data.Dimensional.RelativePercentValue, Altium.Data.Dimensional, Version=1.0.0.0, Culture=neutral, PublicKeyToken=51600b9dd346ed18", "62%"),
        ("Material.Frequency", "FrequencyValue", "1GHz"), ("DielectricConstant", "DimensionlessValue", "4.1"), ("LossTangent", "DimensionlessValue", "0.02"),
        ("Material.GlassTransTemp", "TemperatureValue", "180C"), ("Material.Manufacturer", "String", "Altium Designer"), ("Thickness", "LengthValue", "0.07112mm"),
    ])

    /// Fields compared across representations: lengths by value, decimals by value, text as saved.
    private enum Compare { case length, decimal, text }
    private static let physical: [(field: String, compare: Compare)] = [("NAME", .text), ("COPTHICK", .length), ("DIELHEIGHT", .length), ("DIELMATERIAL", .text),
                                                                        ("DIELCONST", .decimal), ("DIELLOSSTANGENT", .decimal), ("DIELTYPE", .text), ("PULLBACKDISTANCE", .length)]

    /// Whether two saved values of a field agree; nil and nil agree. `slack` ticks are allowed between a flat length and its XML
    /// text (Board6 rounds to 1/10000 mil).
    private static func same(_ a: String?, _ b: String?, _ compare: Compare, slack: Int64 = 0) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        switch compare {
        case .text: return a.trimmed == b.trimmed
        case .decimal: return plainDecimal(a).map { $0 == plainDecimal(b) } ?? false
        case .length:
            guard let x = impedanceLength(a.trimmed.lowercased()), let y = impedanceLength(b.trimmed.lowercased()) else { return false }
            return abs(x - y) <= slack
        }
    }

    /// The legacy keys of the plane pullback of `id`: `PLANE<i>PULLBACK` whose `.LAYER` names it, or plane i.
    private func legacyPullbackKeys(_ id: UInt32) -> [String] {
        (1...16).filter { i in
            index["PLANE\(i)PULLBACK"] != nil && (value("PLANE\(i)PULLBACK.LAYER").flatMap { PcbLayer(setToken: $0) }?.rawValue ?? 0x0101_0000 + UInt32(i)) == id
        }.map { "PLANE\($0)PULLBACK" }
    }

    /// Every stack row's name, thickness, material, Dk, Df, dielectric type and plane pullback agree across the V9 row, its V8 and
    /// cache rows, the legacy keys that hold it (copper rows, the dielectric alone between two copper layers, solder mask
    /// surfaces, plane pullbacks) and its XML layer. Copper weight is saved only in the XML: nothing to compare it with.
    private func checkFields(_ v9: RowFamily, _ v8: RowFamily?, _ cache: RowFamily) throws {
        func disagree(_ layer: Layer, _ field: String, _ a: String?, _ whereA: String, _ b: String?, _ whereB: String) -> EditError {
            .refused("\(layer.name): \(field) is “\(a ?? "absent")” in \(whereA) and “\(b ?? "absent")” in \(whereB); the saved representations disagree.")
        }
        let copper = stack.layers.indices.filter { stack.layers[$0].kind.isCopper }
        for (i, layer) in stack.layers.enumerated() {
            let row = v9.rows[i], guid = impedanceID(layer.guid!)
            let cached = cache.rows.first { RowFamily.value($0, "_ID").map(impedanceID) == guid }!
            var legacy: [String: String] = [:]
            switch layer.kind {
            case .signal, .plane:
                let n = try self.legacy(layer)
                legacy = ["NAME": "LAYER\(n)NAME", "COPTHICK": "LAYER\(n)COPTHICK"]
                if let key = legacyPullbackKeys(layer.layerID!).first { legacy["PULLBACKDISTANCE"] = key }
            case .core, .prepreg, .dielectric:
                if let above = copper.last(where: { $0 < i }), let below = copper.first(where: { $0 > i }),
                   stack.layers[above + 1..<below].count(where: { Self.dielectricKinds.contains($0.kind) }) == 1 {
                    let n = try self.legacy(stack.layers[above])
                    legacy = ["DIELHEIGHT": "LAYER\(n)DIELHEIGHT", "DIELMATERIAL": "LAYER\(n)DIELMATERIAL", "DIELCONST": "LAYER\(n)DIELCONST", "DIELTYPE": "LAYER\(n)DIELTYPE"]
                }
            case .solderMask:
                let side = layer.layerID == 0x0103_000A ? "TOP" : "BOTTOM"
                legacy = ["DIELHEIGHT": side + "HEIGHT", "DIELMATERIAL": side + "MATERIAL", "DIELCONST": side + "CONST"]
            default: break
            }
            for (field, compare) in Self.physical {
                let v = RowFamily.value(row, "_" + field), c = RowFamily.value(cached, "_" + field)
                if !Self.same(v, c, compare) { throw disagree(layer, field, v, "V9_STACK_LAYER\(i)", c, "its V9_CACHE_LAYER row") }
                if let v8 {
                    let e = RowFamily.value(v8.rows[i], field)
                    if !Self.same(v, e, compare) { throw disagree(layer, field, v, "V9_STACK_LAYER\(i)", e, "LAYER_V8_\(i)") }
                }
                if let key = legacy[field], let saved = value(key), let v, !Self.same(v, saved, compare) {
                    throw disagree(layer, field, v, "V9_STACK_LAYER\(i)", saved, key)
                }
            }
            // The type GUID of the decoded kind, where the XML or a flat `TYPEID` saves one.
            let type = Self.typeIDs[layer.kind]
            for (saved, place) in [(RowFamily.value(row, "_TYPEID"), "V9_STACK_LAYER\(i)"), (RowFamily.value(cached, "_TYPEID"), "its V9_CACHE_LAYER row"),
                                   (v8.flatMap { RowFamily.value($0.rows[i], "TYPEID") }, "LAYER_V8_\(i)"),
                                   (xml.flatMap { x in xmlElement(layer).flatMap { x.attribute($0, "TypeId") } }, "the stack XML")] {
                guard let saved else { continue }
                if impedanceID(saved) != type {
                    throw EditError.refused("\(layer.name): the type is \(layer.kind.rawValue.lowercased()) in V9_STACK_LAYER\(i) but TypeId \(saved) in \(place); the saved representations disagree.")
                }
            }
            guard let xml, let element = xmlElement(layer) else { continue }
            let properties = xml.only(element, "Properties").map { xml.children($0, "Property") } ?? []
            let reference = properties.contains { xml.attribute($0, "Name") == "Material" && xml.attribute($0, "Type") == "EntityReference" }
            let material = xmlProperty(element, "Material").map { reference ? String($0.split(separator: ":", maxSplits: 1).last ?? "") : $0 }
            let pairs: [(String, String?, Compare, Int64)] = [("NAME", xml.attribute(element, "Name"), .text, 0),
                                                             (layer.kind.isCopper ? "COPTHICK" : "DIELHEIGHT", xmlProperty(element, "Thickness"), .length, 1),
                                                             ("DIELMATERIAL", material, .text, 0), ("DIELCONST", xmlProperty(element, "DielectricConstant"), .decimal, 0),
                                                             ("DIELLOSSTANGENT", xmlProperty(element, "LossTangent"), .decimal, 0),
                                                             ("PULLBACKDISTANCE", xmlProperty(element, "PullbackDistance"), .length, 1)]
            for (field, x, compare, slack) in pairs {
                guard let x, let v = RowFamily.value(row, "_" + field) else { continue }
                if !Self.same(v, x, compare, slack: slack) { throw disagree(layer, field, v, "V9_STACK_LAYER\(i)", x, "the stack XML") }
            }
        }
    }

    /// The text of the `Property` named `name` of an XML layer element.
    private func xmlProperty(_ element: Int, _ name: String) -> String? {
        guard let xml else { return nil }
        return (xml.only(element, "Properties").map { xml.children($0, "Property") } ?? []).first { xml.attribute($0, "Name") == name }
            .flatMap { p in xml.elements[p].content.map(xml.text) }
    }

    private func xmlLayerElements() -> [Int] {
        guard let xml, let layers = xml.only(nil, "StackupDocument", "Stackup", "Stacks", "Stack", "Layers") else { return [] }
        return xml.children(layers, "Layer")
    }

    private func xmlElement(_ layer: Layer) -> Int? {
        xmlLayerElements().first { xml!.attribute($0, "Id").map(impedanceID) == impedanceID(layer.guid ?? "") }
    }

    /// The line of an XML element (of `document`, default the board's XML): its indentation, the element and the line break after it.
    func line(_ element: Int, in document: StackXML? = nil) throws -> Range<Int> {
        let x = document ?? xml!, b = x.bytes, r = x.elements[element].range
        var start = r.lowerBound, end = r.upperBound
        while start > 0, b[start - 1] == 0x20 || b[start - 1] == 0x09 { start -= 1 }
        if end < b.count, b[end] == 0x0D { end += 1 }
        guard start == 0 || b[start - 1] == 0x0A, end < b.count, b[end] == 0x0A else {
            throw EditError.refused("The layer stack XML does not hold one layer element per line.")
        }
        return start..<end + 1
    }

    /// The line of `element` with attribute values and `Property` texts replaced; a property the element lacks stays absent.
    /// `pullback`: a signal element becomes a plane one (Urukul): its `ComponentPlacement` property line (else a new
    /// line after `Thickness`) becomes `PullbackDistance` with that text; the caller sets the plane `TypeId`.
    private func cloned(_ element: Int, attributes: [String: String], properties: [String: String], pullback: String? = nil) throws -> [UInt8] {
        let xml = xml!, line = try line(element)
        var patches: [(Range<Int>, [UInt8])] = []
        for (name, value) in attributes {
            guard let r = xml.elements[element].attributes[name] else { throw EditError.refused("An XML layer to copy has no \(name).") }
            patches.append((r, xml.escaped(value, at: r)))
        }
        let list = xml.only(element, "Properties").map { xml.children($0, "Property") } ?? []
        for (name, value) in properties {
            let found = list.filter { xml.attribute($0, "Name") == name }
            guard found.count <= 1 else { throw EditError.refused("An XML layer to copy has more than one \(name).") }
            if let p = found.first, let r = xml.elements[p].content { patches.append((r, xml.escaped(value, at: r))) }
        }
        if let pullback {
            let placement = list.first { xml.attribute($0, "Name") == "ComponentPlacement" }
            guard let p = placement ?? list.first(where: { xml.attribute($0, "Name") == "Thickness" }) else {
                throw EditError.refused("An XML layer to copy has no Thickness to place the plane pullback after.")
            }
            let r = try self.line(p), indent = xml.bytes[r].prefix { $0 == 0x20 || $0 == 0x09 }
            let new = Array(indent) + Array("<Property Name=\"PullbackDistance\" Type=\"LengthValue\">\(pullback)</Property>".utf8)
                + (xml.bytes[r.upperBound - 2] == 0x0D ? [0x0D, 0x0A] : [0x0A])
            patches.append((placement == nil ? r.upperBound..<r.upperBound : r, new))
        }
        var bytes = Array(xml.bytes[line])
        for (r, new) in patches.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) {
            bytes.replaceSubrange(r.lowerBound - line.lowerBound..<r.upperBound - line.lowerBound, with: new)
        }
        return bytes
    }

    /// The `V9_STACKCUSTOMDATA` value of the stack XML with `patches` applied (ranges of the inflated XML): the source text when
    /// the XML is the source's again.
    func packedXML(_ patches: [(Range<Int>, [UInt8])]) throws -> String {
        var bytes = xml!.bytes
        for (r, new) in patches.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) { bytes.replaceSubrange(r, with: new) }
        let data = Data(bytes)
        _ = try StackXML(data)
        if let sourceXML, data == sourceXML.xml { return sourceXML.value }
        let value = try libraryDeflate(data).base64EncodedString()
        guard PcbLayerStack.enrichImpedance([], xml: value, layerIDs: [:]).issues.isEmpty else {
            throw EditError.refused("The edited layer stack XML does not read back.")
        }
        return value
    }

    /// The thru via spans' automatic names (`Thru 1:4`) for `count` copper layers; other via spans and back-drill spans name
    /// layer numbers this edit would shift, so they are refused.
    private func spanPatches(from old: Int, to count: Int) throws -> [(Range<Int>, [UInt8])] {
        guard let xml, let stack = xml.only(nil, "StackupDocument", "Stackup", "Stacks", "Stack") else { return [] }
        if let drills = xml.only(stack, "DrillSpans"), !xml.children(drills, "DrillSpan").isEmpty {
            throw EditError.refused("The stack has back-drill spans; their layer numbers would change.")
        }
        var patches: [(Range<Int>, [UInt8])] = []
        for span in xml.only(stack, "ViaSpans").map({ xml.children($0, "ViaSpan") }) ?? [] {
            guard xml.attribute(span, "Type") == "ThruVia" else {
                throw EditError.refused("The stack has the \(xml.attribute(span, "Type") ?? "") span \(xml.attribute(span, "AutoName") ?? ""); its layer numbers would change.")
            }
            if let r = xml.elements[span].attributes["AutoName"], xml.text(r) == "Thru 1:\(old)" { patches.append((r, Array("Thru 1:\(count)".utf8))) }
        }
        return patches
    }

    /// Every saved impedance line (V9 trace rows and XML transmission lines) as copper positions: its layer and references,
    /// with its V9 row index or XML element.
    private func impedanceLines() -> [(layer: Int, references: [Int], row: Int?, element: Int?)] {
        let copper = stack.layers.filter(\.kind.isCopper)
        func position(_ id: String?) -> Int? { id.flatMap { id in copper.firstIndex { String($0.layerID!) == id.trimmed } } }
        func position(guid: String?) -> Int? { guid.flatMap { g in copper.firstIndex { impedanceID($0.guid!) == impedanceID(g) } } }
        var lines = traceRows.compactMap { row -> (Int, [Int], Int?, Int?)? in
            position(row.fields["LAYER_V7ID"]).map { ($0, [row.fields["REF_TOP_V7ID"], row.fields["REF_BOT_V7ID"]].compactMap { position($0) }, row.row, nil) }
        }
        if let xml, let profiles = xml.only(nil, "StackupDocument", "Stackup", "ImpedanceProfiles") {
            for profile in xml.children(profiles, "ImpedanceProfile") {
                for line in xml.only(profile, "TransmissionLines").map({ xml.children($0, "TransmissionLine") }) ?? [] {
                    guard let layer = position(guid: xml.attribute(line, "LayerId")) else { continue }
                    lines.append((layer, ["TopRefLayerId", "BottomRefLayerId"].compactMap { position(guid: xml.attribute(line, $0)) }, nil, line))
                }
            }
        }
        return lines
    }

    /// The V9 trace keys holding Altium's solve: dropped from a line whose solve the edit makes stale.
    private static let solverResults: Set<String> = ["_CALC_IMPEDANCE", "_IMPEDANCE_ERR", "_PROPAGATION_SPEED"]

    /// The XML patches dropping the saved solve of the `TransmissionLine` `line`: its `ImpedanceError` attribute and its
    /// `ElectricParameters` values (Altium's empty `<ElectricParameters />` of a line not updated yet).
    private func droppedSolve(_ line: Int) throws -> [(Range<Int>, [UInt8])] {
        let xml = xml!, b = xml.bytes
        var patches: [(Range<Int>, [UInt8])] = []
        if let r = xml.elements[line].attributes["ImpedanceError"] {
            let start = r.lowerBound - " ImpedanceError=\"".utf8.count
            guard start >= 0, b[start..<r.lowerBound].dropFirst().elementsEqual("ImpedanceError=\"".utf8), [0x20, 0x09, 0x0D, 0x0A].contains(b[start]),
                  r.upperBound < b.count, b[r.upperBound] == UInt8(ascii: "\"") else {
                throw EditError.refused("The layer stack XML does not save an impedance line's ImpedanceError in the plain form that can be edited.")
            }
            patches.append((start..<r.upperBound + 1, []))
        }
        if let e = xml.only(line, "ElectricParameters"), !xml.elements[e].attributes.isEmpty {
            patches.append((xml.elements[e].range, Array("<ElectricParameters />".utf8)))
        }
        return patches
    }

    /// The locked built-in layer sets (`&All Layers`, `&Signal Layers`, `&Plane Layers`) Altium keeps equal to the
    /// stack, by `LAYERSET<i>` index and name.
    private func layerSets() -> [(index: Int, name: String, builtIn: Bool)] {
        var sets: [(Int, String, Bool)] = [], i = 1
        while let name = value("LAYERSET\(i)NAME") {
            sets.append((i, name, ["&All Layers", "&Signal Layers", "&Plane Layers"].contains(name) && value("LAYERSET\(i)ISLOCKED")?.trimmed.uppercased() == "TRUE"))
            i += 1
        }
        return sets
    }

    /// Replaces the rows of `family` (as parsed before the other writes of the edit, which leave its keys alone) with `rows`.
    private mutating func replace(_ family: RowFamily, separator: String, with rows: [RowFamily.Row]) throws {
        let current = try RowFamily(text, prefix: family.prefix, separator: separator)
        guard let span = current.span, current.bytes == family.bytes else { throw EditError.refused("The \(family.prefix) rows changed during the edit.") }
        var new = current
        new.rows = rows
        text.replaceSubrange(span, with: new.bytes)
        guard text.count + 1 < 0xFF_FFFF else { throw EditError.refused("Board6 would exceed the propblock size limit.") }
        reindex()
    }

    /// Writes `plan` and the row families, then decodes the stack again and checks every representation agrees.
    private mutating func commit(_ plan: Plan, v9: (RowFamily, [RowFamily.Row]), v8: (RowFamily, [RowFamily.Row])?, cache: (RowFamily, [RowFamily.Row])) throws {
        try commit(plan)
        try replace(v9.0, separator: "_", with: v9.1)
        if let v8 { try replace(v8.0, separator: "", with: v8.1) }
        try replace(cache.0, separator: "_", with: cache.1)
        decodeRows(previewProperties(text, offset: 0))
        try readXML()
        _ = try families()
    }

    mutating func addLayer(_ ref: PcbConstraintEdit.LayerRef, below: Bool, plane: Bool, name: String?) throws -> [FollowUp] {
        let (v9, v8, cache) = try families()
        let (position, anchor) = try resolve(ref)
        guard anchor.kind.isCopper else { throw EditError.refused("\(anchor.name) is not a copper layer; a layer is added next to a copper layer.") }
        let copper = stack.layers.indices.filter { stack.layers[$0].kind.isCopper }
        // The new copper layer and its dielectric go directly above `c`, below the dielectrics already above it.
        let c: Int
        if below {
            guard let next = copper.first(where: { $0 > position }) else { throw EditError.refused("No layer is added below the bottom layer \(anchor.name).") }
            c = next
        } else {
            guard position != copper.first else { throw EditError.refused("No layer is added above the top layer \(anchor.name).") }
            c = position
        }
        let p = copper.last { $0 < c }!, neighbour = c - 1
        guard neighbour > p, Self.dielectricKinds.contains(stack.layers[neighbour].kind) else {
            throw EditError.refused("No dielectric lies directly above \(stack.layers[c].name) to copy for the new layer.")
        }
        // A line whose reference lies across the new layer keeps its layer and references (ids and GUIDs, never positions); its
        // saved solve no longer describes the stack, so it is dropped and Altium shows the line not updated (DF-205).
        let pc = copper.firstIndex(of: p)!
        let stale = impedanceLines().filter { line in line.references.contains { min($0, line.layer) <= pc && max($0, line.layer) > pc } }
        let spans = try spanPatches(from: copper.count, to: copper.count + 1)

        // The lowest free Mid-Layer (legacy 2...31) or Internal Plane (39...54) id.
        let ids = Set(stack.layers.compactMap(\.layerID))
        guard let n = (plane ? Array(39...54) : Array(2...31)).first(where: { !ids.contains(PcbLayer(legacy: UInt8($0)).rawValue) }) else {
            throw EditError.refused(plane ? "The board already has 16 internal planes, the format's limit." : "The board already has 30 mid layers, the format's limit.")
        }
        let id = PcbLayer(legacy: UInt8(n)).rawValue
        if plane, let net = value("PLANE\(n - 38)NETNAME"), net.trimmed != "(No Net)" {
            throw EditError.refused("Internal Plane \(n - 38) is saved with the net \(net); a new plane would take that net.")
        }
        // The cache keeps a row for every Mid-Layer and Internal Plane id: it becomes the layer's, in place, with
        // a new GUID.
        let registry = cache.rows.indices.filter { RowFamily.value(cache.rows[$0], "_LAYERID")?.trimmed == String(id) }
        guard registry.count == 1, !cache.rows[registry[0]].contains(where: { RowFamily.isContext($0.field) }),
              RowFamily.value(cache.rows[registry[0]], "_ID") != nil else {
            throw EditError.refused("The V9 cache has no single unused row for layer id \(id) to take.")
        }
        let guid = "{\(UUID().uuidString)}"
        let taken = stack.layers.map(\.name) + boardLayers.filter { !ids.contains($0.layer) && $0.layer != id }.map(\.name)
        func free(_ name: String) -> Bool { !taken.contains { $0.caseInsensitiveCompare(name) == .orderedSame } }
        // Altium names a new signal layer `Layer <n>`; no saved board shows a new plane's name, so it keeps the cache row's.
        let copperName = try Self.checkedText(name ?? (plane ? RowFamily.value(cache.rows[registry[0]], "_NAME") ?? ""
                                                       : (1...).lazy.map { "Layer \($0)" }.first(where: free)!), key: "NAME")
        guard free(copperName) else {
            throw EditError.invalidValue(key: "NAME", value: copperName, reason: "a layer already has this name (names are unique, ignoring case)")
        }
        let used = Set((v9.rows + cache.rows).compactMap { RowFamily.value($0, "_LAYERID") } + (v8?.rows ?? []).compactMap { RowFamily.value($0, "LAYERID") })
        guard let m = (1...0xFFFF).first(where: { !used.contains(String(0x0104_0000 + UInt32($0))) }) else { throw EditError.refused("No dielectric id is free.") }
        let dielectricID = 0x0104_0000 + UInt32(m), dielectricGUID = "{\(UUID().uuidString)}"
        let dielectricName = (1...).lazy.map { "Dielectric \($0)" }.first { free($0) && $0.caseInsensitiveCompare(copperName) != .orderedSame }!

        let kind: PcbLayerStack.Kind = plane ? .plane : .signal
        let template = copper.filter { stack.layers[$0].kind == kind }.min { abs($0 - position) < abs($1 - position) }
        let thickness = Self.foil.thickness
        let orientation = RowFamily.value(cache.rows[registry[0]], "_COPPERORIENTATION")?.trimmed ?? "0"
        // One pullback for a new plane: the nearest plane's, else its cache row's; every representation gets it.
        let pullback = plane ? try template.map { try saved("V9_STACK_LAYER\($0)_PULLBACKDISTANCE") } ?? RowFamily.value(cache.rows[registry[0]], "_PULLBACKDISTANCE") : nil
        if plane, pullback == nil { throw EditError.refused("No plane pullback to copy for the new plane.") }
        let context = v9.rows[neighbour].filter { RowFamily.isContext($0.field) }
        let copperRow = try RowFamily.setting(context + cache.rows[registry[0]],
                                              ["_ID": guid, "_NAME": copperName, "_COPTHICK": thickness, "_USEDBYPRIMS": "FALSE"].merging(pullback.map { ["_PULLBACKDISTANCE": $0] } ?? [:]) { a, _ in a },
                                              optional: ["_COMPONENTPLACEMENT": "0"])
        // The new dielectric is Altium's default prepreg in the neighbour row's shape (its fields and their order).
        let prepreg = Self.prepreg
        func dielectric(_ row: RowFamily.Row, _ s: String) throws -> RowFamily.Row {
            let type = RowFamily.value(row, s + "TYPEID").map { saved in
                let t = saved.trimmed, id = Self.typeIDs[.prepreg]!, g = t.contains(where: \.isLowercase) ? id : id.uppercased()
                return t.hasPrefix("{") ? "{\(g)}" : g
            }
            return try RowFamily.setting(row, [s + "ID": dielectricGUID, s + "NAME": dielectricName, s + "LAYERID": String(dielectricID), s + "DIELTYPE": "2",
                                               s + "DIELCONST": prepreg.dk, s + "DIELHEIGHT": prepreg.height, s + "DIELMATERIAL": prepreg.material],
                                         optional: [s + "DIELLOSSTANGENT": prepreg.df].merging(type.map { [s + "TYPEID": $0] } ?? [:]) { a, _ in a })
        }
        var v9Rows = v9.rows, cacheRows = cache.rows, v8Rows = v8?.rows
        v9Rows.insert(contentsOf: [copperRow, try dielectric(v9.rows[neighbour], "_")], at: c)
        if let v8 { v8Rows!.insert(contentsOf: [RowFamily.v8(copperRow), try dielectric(v8.rows[neighbour], "")], at: c) }
        cacheRows[registry[0]] = copperRow
        let neighbourGUID = impedanceID(stack.layers[neighbour].guid!)
        cacheRows.append(try dielectric(cache.rows.first { RowFamily.value($0, "_ID").map(impedanceID) == neighbourGUID }!, "_"))

        let pn = try legacy(stack.layers[p]), cn = try legacy(stack.layers[c])
        var plan = Plan(flat: [("LAYER\(pn)NEXT", "\(n)"), ("LAYER\(n)PREV", "\(pn)"), ("LAYER\(n)NEXT", "\(cn)"), ("LAYER\(cn)PREV", "\(n)"),
                               ("LAYER\(n)NAME", copperName), ("LAYER\(n)COPTHICK", thickness)])
        // The legacy row holds the dielectric below its copper layer: the new one.
        for (field, value) in [("DIELTYPE", "2"), ("DIELCONST", prepreg.dk), ("DIELHEIGHT", prepreg.height), ("DIELMATERIAL", prepreg.material)] {
            plan.flat.append(("LAYER\(n)" + field, value))
        }
        if let pullback {
            for key in legacyPullbackKeys(id) {
                let old = try saved(key)
                guard let text = StackLength(pullback)?.text(like: old) else { throw EditError.refused("\(key) “\(old)” is not a length.") }
                plan.flat.append((key, text))
            }
        }
        let token = plane ? "InternalPlane\(n - 38)" : "MidLayer\(n - 1)"
        for set in layerSets() where set.builtIn && (set.name == "&All Layers" || set.name == (plane ? "&Plane Layers" : "&Signal Layers")) {
            let key = "LAYERSET\(set.index)LAYERS", old = try saved(key)
            guard !old.split(separator: ",").contains(where: { PcbLayer(setToken: String($0))?.rawValue == id }) else { continue }
            plan.flat.append((key, old.isEmpty ? token : old + "," + token))
        }
        if let xml {
            guard let at = xmlElement(stack.layers[c]), xmlElement(stack.layers[neighbour]) != nil else {
                throw EditError.refused("The layer stack XML does not hold the layers next to the new one.")
            }
            // The two elements as Altium 26.1.1 writes them: its default foil and prepreg from the material
            // library, in the indentation and line breaks of the copper element they go above.
            let lines = try line(at), first = xml.bytes[lines].prefix { $0 == 0x20 || $0 == 0x09 }
            guard let properties = xml.only(at, "Properties"), let property = xml.children(properties, "Property").first else {
                throw EditError.refused("The layer stack XML element of \(stack.layers[c].name) has no properties to align the new layer's with.")
            }
            let indent = String(decoding: first, as: UTF8.self), inner = String(decoding: xml.bytes[try line(properties)].prefix { $0 == 0x20 || $0 == 0x09 }, as: UTF8.self)
            let deepest = String(decoding: xml.bytes[try line(property)].prefix { $0 == 0x20 || $0 == 0x09 }, as: UTF8.self)
            let end = xml.bytes[lines.upperBound - 2] == 0x0D ? "\r\n" : "\n", name = xml.elements[at].attributes["Name"]!
            func element(_ id: String, _ type: String, _ layerName: String, _ props: [(String, String, String)]) -> String {
                let escaped = String(decoding: xml.escaped(layerName, at: name), as: UTF8.self)
                return "\(indent)<Layer Id=\"\(Self.bare(id))\" TypeId=\"\(type)\" Name=\"\(escaped)\" IsShared=\"True\">\(end)\(inner)<Properties>\(end)"
                    + props.map { "\(deepest)<Property Name=\"\($0.0)\" Type=\"\($0.1)\">\($0.2)</Property>\(end)" }.joined()
                    + "\(inner)</Properties>\(end)\(indent)</Layer>\(end)"
            }
            var foil = Self.foil.xml
            if let pullback {
                // ponytail: a plane takes the signal foil's properties with its pullback; no saved board shows Altium's new plane.
                guard let text = StackLength(pullback)?.text(like: "0mm") else { throw EditError.refused("The plane pullback “\(pullback)” is not a length.") }
                foil.insert(("PullbackDistance", "LengthValue", text), at: foil.firstIndex { $0.0 == "Thickness" }! + 1)
            }
            foil.append(("CopperOrientation", "Int32", orientation))
            let text = element(guid, Self.typeIDs[kind]!, copperName, foil) + element(dielectricGUID, Self.typeIDs[.prepreg]!, dielectricName, Self.prepreg.xml)
            let solves = try stale.compactMap(\.element).flatMap(droppedSolve)
            plan.flat.append(("V9_STACKCUSTOMDATA", try packedXML([(lines.lowerBound..<lines.lowerBound, Array(text.utf8))] + spans + solves)))
        }
        try cutSolves(Set(stale.compactMap(\.row)))
        try commit(plan, v9: (v9, v9Rows), v8: v8.map { ($0, v8Rows!) }, cache: (cache, cacheRows))
        return []
    }

    /// Each `|KEY=value` of the saved V9 solve of the trace rows `rows` is cut out; the rest of each row stays as saved.
    private mutating func cutSolves(_ rows: Set<Int>) throws {
        var cuts: [Range<Int>] = []
        for i in rows {
            for field in Self.solverResults {
                let key = "V9_TRACEIMPEDANCE\(i)" + field
                guard let r = try range(of: key) else { continue }
                let start = r.lowerBound - key.utf8.count - 2
                guard start >= 0, text[start] == UInt8(ascii: "|"), text[r.lowerBound - 1] == UInt8(ascii: "="),
                      String(decoding: text[start + 1..<r.lowerBound - 1], as: UTF8.self).uppercased() == key else {
                    throw EditError.refused("Board6 does not save \(key) as one plain key.")
                }
                cuts.append(start..<r.upperBound)
            }
        }
        if !cuts.isEmpty {
            for r in cuts.sorted(by: { $0.lowerBound > $1.lowerBound }) { text.removeSubrange(r) }
            reindex()
        }
    }

    mutating func removeLayer(_ ref: PcbConstraintEdit.LayerRef) throws -> [FollowUp] {
        let (v9, v8, cache) = try families()
        let (position, layer) = try resolve(ref)
        guard layer.kind.isCopper else { throw EditError.refused("\(layer.name) is not a copper layer; a dielectric is removed with the copper layer above it.") }
        let copper = stack.layers.indices.filter { stack.layers[$0].kind.isCopper }
        guard position != copper.first, position != copper.last else {
            throw EditError.refused("\(layer.name) is the \(position == copper.first ? "top" : "bottom") layer; a board keeps its top and bottom layers (at least two copper layers).")
        }
        let below = position + 1, previous = copper.last { $0 < position }!, next = copper.first { $0 > position }!
        guard below < next, Self.dielectricKinds.contains(stack.layers[below].kind) else {
            throw EditError.refused("No dielectric lies directly below \(layer.name) to remove with it.")
        }
        let id = layer.layerID!, n = try legacy(layer), x = copper.firstIndex(of: position)!
        if value("V9_STACK_LAYER\(position)_USEDBYPRIMS")?.trimmed.uppercased() == "TRUE" {
            throw EditError.refused("The file marks \(layer.name) as holding primitives (USEDBYPRIMS); it is not removed.")
        }
        var i = 0
        while let low = value("LAYERPAIR\(i)LOW"), let high = value("LAYERPAIR\(i)HIGH") {
            if [low, high].contains(where: { PcbLayer(setToken: $0)?.rawValue == id }) {
                throw EditError.refused("The drill pair \(low.trimmed)-\(high.trimmed) ends on \(layer.name); it is not removed.")
            }
            i += 1
        }
        let sets = layerSets()
        for set in sets {
            let listed = value("LAYERSET\(set.index)LAYERS")?.split(separator: ",").contains { PcbLayer(setToken: String($0))?.rawValue == id } ?? false
            if listed && !set.builtIn || value("LAYERSET\(set.index)ACTIVELAYER.7").flatMap({ PcbLayer(setToken: $0) })?.rawValue == id {
                throw EditError.refused("The layer set “\(set.name.replacingOccurrences(of: "&", with: ""))” names \(layer.name); it is not removed.")
            }
        }
        if layer.kind == .plane, let net = value("PLANE\(n - 38)NETNAME"), net.trimmed != "(No Net)" {
            throw EditError.refused("\(layer.name) is the plane of the net \(net); it is not removed.")
        }
        if impedanceLines().contains(where: { line in line.layer == x || line.references.contains { $0 == x || min($0, line.layer) < x && max($0, line.layer) > x } }) {
            throw EditError.refused("An impedance profile has a saved line on, referenced to or across \(layer.name); it is not removed.")
        }
        let spans = try spanPatches(from: copper.count, to: copper.count - 1)

        // Rows Altium saved for these layers keep their cache rows without the stack's context keys (corpus leftovers); rows this
        // session added go back to the source text, so adding and removing a layer restores the source bytes.
        let dielectric = stack.layers[below]
        let sourceGUIDs = Set(PcbLayerStack(properties: sourceFlat).layers.compactMap { $0.guid.map(impedanceID) })
        let sourceCache = try RowFamily(sourceText, prefix: "V9_CACHE_LAYER", separator: "_")
        // An added copper layer took its registry row with a new GUID: its source row is the one with its layer id.
        func sourceRow(_ layer: Layer) -> RowFamily.Row? {
            sourceCache.rows.first { RowFamily.value($0, "_ID").map(impedanceID) == impedanceID(layer.guid!) }
                ?? sourceCache.rows.first { !$0.contains { RowFamily.isContext($0.field) } && RowFamily.value($0, "_LAYERID")?.trimmed == String(layer.layerID!) }
        }
        func cacheIndex(_ layer: Layer) -> Int { cache.rows.firstIndex { RowFamily.value($0, "_ID").map(impedanceID) == impedanceID(layer.guid!) }! }
        let added = !sourceGUIDs.contains(impedanceID(layer.guid!))
        var cacheRows = cache.rows, v9Rows = v9.rows, v8Rows = v8?.rows
        for row in [layer, dielectric] {
            let i = cacheIndex(row)
            if sourceGUIDs.contains(impedanceID(row.guid!)) { cacheRows[i].removeAll { RowFamily.isContext($0.field) } }
            else if let source = sourceRow(row) { cacheRows[i] = source }
        }
        if sourceRow(dielectric) == nil { cacheRows.remove(at: cacheIndex(dielectric)) }
        v9Rows.removeSubrange(position...below)
        v8Rows?.removeSubrange(position...below)

        let pn = try legacy(stack.layers[previous]), cn = try legacy(stack.layers[next])
        var plan = Plan(flat: [("LAYER\(pn)NEXT", "\(cn)"), ("LAYER\(cn)PREV", "\(pn)"), ("LAYER\(n)PREV", "0"), ("LAYER\(n)NEXT", "0")])
        // Every legacy row outside the chain saves these dielectric values (1220 corpus rows, renamed leftovers included); the
        // name and copper thickness stay as Altium leaves them, or go back to the source text for a layer this session added.
        for (field, value) in [("DIELTYPE", "0"), ("DIELCONST", "4.800"), ("DIELHEIGHT", "12.6mil"), ("DIELMATERIAL", "FR-4")] {
            plan.flat.append(("LAYER\(n)\(field)", added ? sourceFlat["LAYER\(n)\(field)"] ?? value : value))
        }
        if added {
            for field in ["NAME", "COPTHICK"] {
                if let value = sourceFlat["LAYER\(n)\(field)"] { plan.flat.append(("LAYER\(n)\(field)", value)) }
            }
            // The add wrote the new plane's pullback to its legacy keys.
            for key in legacyPullbackKeys(id) { if let value = sourceFlat[key] { plan.flat.append((key, value)) } }
        }
        for set in sets where set.builtIn {
            let key = "LAYERSET\(set.index)LAYERS", tokens = try saved(key).split(separator: ",", omittingEmptySubsequences: false)
            let kept = tokens.filter { PcbLayer(setToken: String($0))?.rawValue != id }
            if kept.count != tokens.count { plan.flat.append((key, kept.joined(separator: ","))) }
        }
        if xml != nil {
            guard let copperElement = xmlElement(layer), let dielectricElement = xmlElement(dielectric) else {
                throw EditError.refused("The layer stack XML does not hold \(layer.name) and the dielectric below it.")
            }
            plan.flat.append(("V9_STACKCUSTOMDATA", try packedXML([(try line(copperElement), []), (try line(dielectricElement), [])] + spans)))
        }
        try commit(plan, v9: (v9, v9Rows), v8: v8.map { ($0, v8Rows!) }, cache: (cache, cacheRows))
        return [.removed(layer: id, name: layer.name, saved: !added)]
    }

    /// Move Up / Move Down (as Altium 26.1.1 writes it): the copper layer swaps places with the
    /// next copper layer above (below); every dielectric keeps its position. Each row keeps its GUID, name, layer id and keys;
    /// the V9 and V8 rows are numbered by their new position, the legacy chain follows the new order and each copper layer's
    /// legacy dielectric keys describe the dielectric now below it (the two layers swap them); the cache is not changed.
    mutating func moveLayer(_ ref: PcbConstraintEdit.LayerRef, up: Bool) throws -> [FollowUp] {
        let (v9, v8, cache) = try families()
        let (position, layer) = try resolve(ref)
        guard layer.kind.isCopper else { throw EditError.refused("\(layer.name) is not a copper layer; only copper layers move (the dielectrics keep their positions).") }
        let copper = stack.layers.indices.filter { stack.layers[$0].kind.isCopper }
        let x = copper.firstIndex(of: position)!, y = up ? x - 1 : x + 1
        guard copper.indices.contains(y) else { throw EditError.refused("\(layer.name) is the \(up ? "top" : "bottom") layer; nothing is \(up ? "above" : "below") it to move past.") }
        let lo = min(x, y), hi = max(x, y)
        // ponytail: the outer layers keep their places (the legacy chain starts at Top Layer, Altium does not move one);
        // moving them is not supported.
        guard lo > 0, hi < copper.count - 1 else { throw EditError.refused("The top and bottom layers keep their places; \(layer.name) cannot move past one.") }
        let a = copper[lo], b = copper[hi]
        _ = try spanPatches(from: copper.count, to: copper.count)
        // A line on, referenced to or across the two layers keeps its layer and references; its saved solve is dropped (DF-205).
        let stale = impedanceLines().filter { line in let ends = [line.layer] + line.references; return ends.min()! <= hi && ends.max()! >= lo }

        var v9Rows = v9.rows, v8Rows = v8?.rows
        v9Rows.swapAt(a, b)
        v8Rows?.swapAt(a, b)
        let an = try legacy(stack.layers[a]), bn = try legacy(stack.layers[b])
        let pn = try legacy(stack.layers[copper[lo - 1]]), nn = try legacy(stack.layers[copper[hi + 1]])
        var plan = Plan(flat: [("LAYER\(pn)NEXT", "\(bn)"), ("LAYER\(bn)PREV", "\(pn)"), ("LAYER\(bn)NEXT", "\(an)"), ("LAYER\(an)PREV", "\(bn)"),
                               ("LAYER\(an)NEXT", "\(nn)"), ("LAYER\(nn)PREV", "\(an)")])
        for field in ["DIELTYPE", "DIELCONST", "DIELHEIGHT", "DIELMATERIAL"] {
            plan.flat += [("LAYER\(an)" + field, try saved("LAYER\(bn)" + field)), ("LAYER\(bn)" + field, try saved("LAYER\(an)" + field))]
        }
        if let xml {
            guard let ea = xmlElement(stack.layers[a]), let eb = xmlElement(stack.layers[b]) else {
                throw EditError.refused("The layer stack XML does not hold \(stack.layers[a].name) and \(stack.layers[b].name).")
            }
            let la = try line(ea), lb = try line(eb)
            let solves = try stale.compactMap(\.element).flatMap(droppedSolve)
            plan.flat.append(("V9_STACKCUSTOMDATA", try packedXML([(la, Array(xml.bytes[lb])), (lb, Array(xml.bytes[la]))] + solves)))
        }
        try cutSolves(Set(stale.compactMap(\.row)))
        try commit(plan, v9: (v9, v9Rows), v8: v8.map { ($0, v8Rows!) }, cache: (cache, cache.rows))
        return []
    }

    // MARK: Symmetry lock (owner rule 2026-11-27)

    /// Board6 keys that would hold the lock (and 5.6 names); no saved board has one, Altium keeps it in the XML.
    private static let symmetricKeys = ["V9_MASTERSTACK_SYMMETRIC", "V9_SUBSTACK0_SYMMETRIC", "LAYERMASTERSTACK_V8SYMMETRIC", "LAYERSUBSTACK_V8_0SYMMETRIC"]

    private var xmlStack: Int? { xml?.only(nil, "StackupDocument", "Stackup", "Stacks", "Stack") }

    /// Whether the board saves the lock on: `Stack@IsSymmetric="True"` or a `SYMMETRIC` key `TRUE`.
    private var symmetricFlag: Bool {
        xmlStack.flatMap { xml!.attribute($0, "IsSymmetric") }?.lowercased() == "true"
            || Self.symmetricKeys.contains { value($0)?.trimmed.uppercased() == "TRUE" }
    }

    /// Sets the lock where the board saves it: the XML attribute (absent when off, as Altium writes it) and any `SYMMETRIC` key.
    /// On is refused while the stack is not symmetric, or when the board has neither (no family is invented).
    mutating func setSymmetric(_ on: Bool, checked: Bool = true) throws {
        if on, checked, let a = PcbLayerStack(properties: previewProperties(text, offset: 0)).asymmetry() {
            throw EditError.refused("The stack is not symmetric: \(a.upper.name) and \(a.lower.name) differ in \(a.difference).")
        }
        var plan = Plan()
        for key in Self.symmetricKeys where index[key] != nil {
            let old = try saved(key).trimmed
            guard (old.uppercased() == "TRUE") != on else { continue }
            let new = on ? "True" : "False"
            plan.flat.append((key, old.allSatisfy { !$0.isLowercase } ? new.uppercased() : new))
        }
        if let xml, let stack = xmlStack {
            let element = xml.elements[stack], name = "IsSymmetric"
            var patch: (Range<Int>, [UInt8])?
            if let r = element.attributes[name] {
                if on, xml.text(r).lowercased() != "true" { patch = (r, Array("True".utf8)) }
                if !on {
                    // The attribute with the blanks before it.
                    var start = r.lowerBound - 2 - name.utf8.count
                    guard start > 0, xml.bytes[start..<r.lowerBound - 1] == ArraySlice(Array((name + "=").utf8)) else {
                        throw EditError.refused("The layer stack XML's IsSymmetric attribute is not in the plain form that can be edited.")
                    }
                    while start > 0, xml.bytes[start - 1] == 0x20 || xml.bytes[start - 1] == 0x09 { start -= 1 }
                    patch = (start..<r.upperBound + 1, [])
                }
            } else if on, let last = (element.attributes["Name"] ?? element.attributes.values.max { $0.upperBound < $1.upperBound })?.upperBound {
                // Altium's order: `Id`, `Name`, `IsSymmetric`, `TemplateId` (corpus TI board).
                patch = (last + 1..<last + 1, Array(" IsSymmetric=\"True\"".utf8))
            }
            if let patch { plan.flat.append(("V9_STACKCUSTOMDATA", try packedXML([patch]))) }
        } else if on, plan.flat.isEmpty, !symmetricFlag {
            throw EditError.refused("The board saves no symmetry flag: it has no layer stack XML, where it is kept.")
        }
        if !plan.flat.isEmpty { try commit(plan) }
    }

    /// After any other stack edit: an edit that BREAKS symmetry (symmetric before, asymmetric after) clears the lock (the file
    /// never claims a symmetric stack it lacks). A lock Altium saved on an already asymmetric stack is left as saved, so an
    /// edit and its inverse restore the source bytes.
    mutating func keepSymmetry(wasSymmetric: Bool) throws {
        if wasSymmetric, symmetricFlag, PcbLayerStack(properties: previewProperties(text, offset: 0)).asymmetry() != nil { try setSymmetric(false) }
    }
}
