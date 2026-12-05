import Foundation
import SwiftiumModel

/// The Board6 decoder of `PcbLayerStack` (SwiftiumModel); `PcbImport` keeps the result on `Board.layerStack`.
extension PcbLayerStack {
    public init(cut: PcbRecordCut) {
        guard let stream = cut.stream("Board6/Data"), let range = stream.records.first else {
            self.init(properties: [:]); issues = ["No Board6 record."]; return
        }
        self.init(properties: previewProperties(stream.bytes.withUnsafeBytes { Data($0[range]) }, offset: 4))
    }

    /// Decodes from upper-cased Board6 keys (first occurrence wins, as Altium reads them).
    public init(properties p: [String: String]) {
        self.init(source: nil, layers: [], drillPairs: [], raw: [], issues: [])
        let v9 = Self.rows(p, prefix: "V9_STACK_LAYER", separator: "_")
        let v8 = Self.rows(p, prefix: "LAYER_V8_", separator: "")
        let (rows, family) = v9.isEmpty ? (v8, "LAYER_V8_") : (v9, "V9_STACK_LAYER")
        source = rows.isEmpty ? nil : family
        issues = []
        layers = rows.compactMap { row, fields in
            let id = fields["LAYERID"].flatMap { UInt32($0.trimmingCharacters(in: .whitespaces)) }
            guard let kind = Self.kind(id, dielectricType: fields["DIELTYPE"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }) else { return nil }
            let decoded: Set<String> = ["NAME", "LAYERID", "COPTHICK", "DIELHEIGHT", "DIELMATERIAL", "DIELCONST", "COMPONENTPLACEMENT", "COPPERORIENTATION"]
            let thickness = kind.isCopper ? fields["COPTHICK"] : fields["DIELHEIGHT"]  // mil in Board6; mm or um also in `.stackup`
            return Layer(row: row, name: fields["NAME"] ?? "", layerID: id, kind: kind,
                         material: kind.isCopper ? nil : fields["DIELMATERIAL"],
                         thicknessTicks: impedanceLength(thickness) ?? previewCoordinate(thickness),
                         dielectricConstant: kind.isCopper ? nil : fields["DIELCONST"].flatMap { Double($0.trimmingCharacters(in: .whitespaces)) },
                         componentPlacement: fields["COMPONENTPLACEMENT"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) },
                         copperOrientation: fields["COPPERORIENTATION"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) },
                         raw: fields.filter { !decoded.contains($0.key) }.map { Property(key: $0.key, value: $0.value) }.sorted { $0.key < $1.key })
        }
        drillPairs = []
        while let low = p["LAYERPAIR\(drillPairs.count)LOW"], let high = p["LAYERPAIR\(drillPairs.count)HIGH"] { drillPairs.append("\(low) - \(high)") }
        let stackPrefixes = ["LAYERMASTERSTACK_", "LAYERSUBSTACK_", "V9_MASTERSTACK", "V9_SUBSTACK", "LAYERPAIR",
                             "VIASPAN_", "DRILLPAIR_", "IMPEDANCEPROFILE_", "TRACEIMPEDANCE_", "V9_IMPEDANCEPROFILE", "V9_TRACEIMPEDANCE", "V9_STACKCUSTOMDATA"]
        let impedance = Self.impedance(p)
        raw = p.filter { key, _ in stackPrefixes.contains { key.hasPrefix($0) } && !impedance.used.contains(key) }
            .map { Property(key: $0.key, value: $0.value.count > 200 ? "\($0.value.prefix(200))… (\($0.value.count) characters)" : $0.value) }
            .sorted { $0.key < $1.key }

        // 1-based, up to the first missing index.
        while let name = p["LAYERSET\(layerSets.count + 1)NAME"] {
            let i = layerSets.count + 1
            layerSets.append(LayerSet(name: name.replacingOccurrences(of: "&", with: ""),
                                      layers: (p["LAYERSET\(i)LAYERS"] ?? "").split(separator: ",").compactMap { PcbLayer(setToken: String($0)) },
                                      activeLayer: p["LAYERSET\(i)ACTIVELAYER.7"].flatMap { PcbLayer(setToken: $0) },
                                      locked: p["LAYERSET\(i)ISLOCKED"]?.trimmingCharacters(in: .whitespaces).uppercased() == "TRUE"))
        }
        if rows.isEmpty { issues.append("No LAYER_V8_ or V9_STACK_LAYER rows; legacy LAYER<n> stacks are not decoded.") }
        let substacks = max(Self.rows(p, prefix: "LAYERSUBSTACK_V8_", separator: "").count, Self.rows(p, prefix: "V9_SUBSTACK", separator: "_").count)
        if substacks > 1 { issues.append("\(substacks) substacks; layers are listed once and per-substack keys are shown raw.") }
        for layer in layers where layer.thicknessTicks == nil && layer.kind != .overlay && layer.kind != .paste {
            issues.append("\(layer.name): no thickness.")
        }
        let profiles = impedance.profiles, layerIDs = impedance.layerIDs, customData = p["V9_STACKCUSTOMDATA"]
        decodeImpedanceLater { Self.enrichImpedance(profiles, xml: customData, layerIDs: layerIDs) }
    }

    /// Rows `<prefix><i><separator><FIELD>` by index; a digit after `<i>` belongs to a longer index.
    static func rows(_ p: [String: String], prefix: String, separator: String) -> [(Int, [String: String])] {
        var rows: [Int: [String: String]] = [:]
        for (key, value) in p where key.hasPrefix(prefix) {
            let rest = key.dropFirst(prefix.count)
            let digits = rest.prefix { $0.isASCII && $0.isNumber }
            guard let index = Int(digits), rest.dropFirst(digits.count).hasPrefix(separator) else { continue }
            let field = String(rest.dropFirst(digits.count + separator.count))
            guard !field.isEmpty, !(field.first!.isNumber) else { continue }
            rows[index, default: [:]][field] = value
        }
        return rows.sorted { $0.key < $1.key }
    }

    /// Physical kind from the V7 family; nil for non-physical rows (mechanical, keep-out, drill layers...).
    static func kind(_ id: UInt32?, dielectricType: Int?) -> Kind? {
        guard let id else { return .other }
        switch (id >> 16, id & 0xFFFF) {
        case (0x0100, _): return .signal
        case (0x0101, _): return .plane
        case (0x0104, _): return dielectricType == 1 ? .core : dielectricType == 2 ? .prepreg : .dielectric
        case (0x0103, 6), (0x0103, 7): return .overlay
        case (0x0103, 8), (0x0103, 9): return .paste
        case (0x0103, 10), (0x0103, 11): return .solderMask
        default: return nil
        }
    }
}

extension PcbDocument {
    /// `board` with the layer stack and the layer names decoded from the Board6 bytes with `constraintStreams` applied.
    func stackDecoded(onto board: Board) -> Board {
        guard let i = source.streams.firstIndex(where: { $0.path == "Board6/Data" }) else { return board }
        let stream = source.streams[i], bytes = Data(constraintStreams[stream.path] ?? stream.bytes)
        var board = board
        board.layerStack = PcbLayerStack(properties: previewProperties(bytes, offset: 4))
        let cut = CutStream(path: stream.path, framing: stream.framing, bytes: bytes, head: 0..<0, records: [0..<bytes.count],
                            problems: [], headerCount: 1)
        let decoded = PcbImport.layers(Source(index: UInt32(i), stream: cut), board.document).0
        for (id, fresh) in zip(Array(board.layers.ids), Array(decoded.ids)) {
            // A rename changes the name; adding or removing a layer the copper positions and a plane's V9 pullback too.
            guard let row = board.layers[id], let new = decoded[fresh], row.layer == new.layer, row != new else { continue }
            try? board.layers.update(id, to: new)
        }
        return board
    }
}

extension PcbDocument {
    /// Why the embedded stack XML (`V9_STACKCUSTOMDATA`) cannot become one rigid `.stackup`: several `Stack`
    /// elements, a `ViaSpan` other than `ThruVia` or any `DrillSpan`; undecodable XML refuses too. Nil without XML or when plain.
    public var stackXMLRefusal: String? {
        guard let stream = source.streams.first(where: { $0.path == "Board6/Data" }),
              let text = previewProperties(Data(constraintStreams[stream.path] ?? stream.bytes), offset: 4)["V9_STACKCUSTOMDATA"] else { return nil }
        guard var xml = PcbLayerStack.customXML(text) else { return "the stack XML cannot be decoded" }
        if xml.first == 0x3f { xml.removeFirst() }
        let scan = StackXMLScan(), parser = XMLParser(data: xml)
        parser.shouldProcessNamespaces = true; parser.shouldResolveExternalEntities = false; parser.delegate = scan
        guard parser.parse() else { return "the stack XML cannot be parsed" }
        if scan.stacks > 1 { return "\(scan.stacks) stacks in the stack XML (rigid-flex)" }
        return scan.spans > 0 ? "blind, buried or back-drill spans in the stack XML" : nil
    }
}

private final class StackXMLScan: NSObject, XMLParserDelegate {
    var stacks = 0, spans = 0
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        if name == "Stack" { stacks += 1 }
        if name == "DrillSpan" || (name == "ViaSpan" && attributes["Type"] != "ThruVia") { spans += 1 }
    }
}
