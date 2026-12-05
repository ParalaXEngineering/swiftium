import Foundation

/// A generated binary PcbDoc whose Board6 saves its layer stack the way the corpus Altium 17-25 boards do:
/// legacy `LAYER<n>` rows with the `NEXT`/`PREV` chain, `LAYER_V8_`, `V9_STACK_LAYER` and `V9_CACHE_LAYER` rows (a
/// registry row for every unused Mid-Layer and Internal Plane), the built-in layer sets, one drill pair and, optionally, the
/// stack XML. No corpus bytes. Tests change `boardText` (one value per key) before building the file with `data(_:)`.
public struct StackFixture: Sendable {
    /// Copper layers top to bottom: name and V7 id (`top`, `mid(1)`, `plane(1)`, `bottom`); a dielectric between each two.
    public var copper: [(name: String, id: UInt32)]
    public var xml: Bool
    /// Rules6 scope texts, one Clearance rule each.
    public var scopes: [String]

    public static let top: UInt32 = 0x0100_0001, bottom: UInt32 = 0x0100_FFFF
    public static func mid(_ n: Int) -> UInt32 { 0x0100_0001 + UInt32(n) }
    public static func plane(_ n: Int) -> UInt32 { 0x0101_0000 + UInt32(n) }
    /// Top, Mid-Layer 1, Internal Plane 1, Bottom.
    public static let fourLayers: [(name: String, id: UInt32)] = [("Top Layer", top), ("Mid-Layer 1", mid(1)), ("Internal Plane 1", plane(1)), ("Bottom Layer", bottom)]

    public init(copper: [(name: String, id: UInt32)] = StackFixture.fourLayers, xml: Bool = true, scopes: [String] = ["All"]) {
        self.copper = copper; self.xml = xml; self.scopes = scopes
    }

    public static func guid(_ i: Int) -> String { String(format: "{%08X-0000-4000-8000-%012X}", i, i) }
    public static let substack = guid(900)

    /// The legacy id of a copper V7 id.
    public static func legacy(_ id: UInt32) -> Int {
        id == top ? 1 : id == bottom ? 32 : id >> 16 == 0x0101 ? 38 + Int(id & 0xFFFF) : Int(id & 0xFFFF)
    }

    /// Physical rows top to bottom: name, V7 id and fields after `NAME`, `LAYERID`, `USEDBYPRIMS`.
    public var rows: [(name: String, id: UInt32, fields: [(String, String)])] {
        let mask = [("DIELTYPE", "3"), ("DIELCONST", "3.500"), ("DIELHEIGHT", "0.4mil"), ("DIELMATERIAL", "Solder Resist"), ("COVERLAY_EXPANSION", "0mil")]
        var rows: [(String, UInt32, [(String, String)])] = [("Top Paste", 0x0103_0008, []), ("Top Overlay", 0x0103_0006, []), ("Top Solder", 0x0103_000A, mask)]
        for (i, c) in copper.enumerated() {
            rows.append((c.name, c.id, c.id >> 16 == 0x0101 ? [("COPTHICK", "1.4mil"), ("PULLBACKDISTANCE", "20mil")]
                         : [("COPTHICK", "1.4mil"), ("COMPONENTPLACEMENT", i == 0 ? "1" : i == copper.count - 1 ? "2" : "0")]))
            if i < copper.count - 1 {
                rows.append(("Dielectric \(i + 1)", 0x0104_0001 + UInt32(i), [("DIELTYPE", i % 2 == 0 ? "2" : "1"), ("DIELCONST", "4.200"),
                                                                            ("DIELHEIGHT", "\(5 + i)mil"), ("DIELMATERIAL", i % 2 == 0 ? "PP-006" : "FR-4"), ("DIELLOSSTANGENT", "0.020")]))
            }
        }
        return rows + [("Bottom Solder", 0x0103_000B, mask), ("Bottom Overlay", 0x0103_0007, []), ("Bottom Paste", 0x0103_0009, [])]
    }

    public var boardText: String {
        let rows = rows, s = Self.substack, ids = Set(copper.map(\.id))
        func row(_ prefix: String, _ i: Int, _ separator: String, _ guid: String, _ name: String, _ id: UInt32, _ fields: [(String, String)], context: Bool) -> String {
            let p = "|\(prefix)\(i)\(separator)", c = "|\(prefix)\(i)_"
            return (context ? "\(c)\(s)CONTEXT=0\(c)\(s)USEDBYPRIMS=FALSE" : "")
                + "\(p)ID=\(guid)\(p)NAME=\(name)\(p)LAYERID=\(id)\(p)USEDBYPRIMS=FALSE" + fields.map { "\(p)\($0.0)=\($0.1)" }.joined()
        }
        var t = "|SELECTION=FALSE|LAYER=UNKNOWN|KIND=Protel_Advanced_PCB|VERSION=5.01"
        for n in 1...16 { t += "|PLANE\(n)NETNAME=(No Net)" }
        t += "\r|RECORD=Board|V9_MASTERSTACK_ID=\(Self.guid(901))|V9_SUBSTACK0_ID=\(s)|V9_SUBSTACK0_NAME=Board Layer Stack|V9_SUBSTACK0_TYPE=1"
        for (i, r) in rows.enumerated() { t += row("V9_STACK_LAYER", i, "_", Self.guid(i), r.name, r.id, r.fields, context: true) }
        t += row("V9_CACHE_LAYER", 0, "_", Self.guid(800), "Multi-Layer", 0x0103_000F, [], context: false)
        for (i, r) in rows.enumerated() { t += row("V9_CACHE_LAYER", i + 1, "_", Self.guid(i), r.name, r.id, r.fields, context: true) }
        var cache = rows.count + 1
        for n in 1...30 where !ids.contains(Self.mid(n)) {
            t += row("V9_CACHE_LAYER", cache, "_", Self.guid(1000 + n), "Mid-Layer \(n)", Self.mid(n), [("COPTHICK", "1.4mil"), ("COMPONENTPLACEMENT", "0")], context: false)
            cache += 1
        }
        for n in 1...16 where !ids.contains(Self.plane(n)) {
            t += row("V9_CACHE_LAYER", cache, "_", Self.guid(1100 + n), "Internal Plane \(n)", Self.plane(n), [("COPTHICK", "1.4mil"), ("PULLBACKDISTANCE", "20mil")], context: false)
            cache += 1
        }
        t += "|LAYERMASTERSTACK_V8ID=\(Self.guid(901))|LAYERSUBSTACK_V8_0ID=\(s)|LAYERSUBSTACK_V8_0NAME=Board Layer Stack"
        for (i, r) in rows.enumerated() { t += row("LAYER_V8_", i, "", Self.guid(i), r.name, r.id, r.fields, context: true) }
        t += row("LAYER_V8_", rows.count, "", Self.guid(700), "Mechanical 1", 0x0102_0001, [("MECHENABLED", "TRUE")], context: false)

        // Legacy rows: the copper chain, the dielectric below each copper layer.
        let chain = copper.map { Self.legacy($0.id) }
        var names: [Int: String] = [1: "Top Layer", 32: "Bottom Layer", 33: "Top Overlay", 34: "Bottom Overlay", 35: "Top Paste", 36: "Bottom Paste",
                                    37: "Top Solder", 38: "Bottom Solder", 57: "Mechanical 1"]
        for n in 2...31 { names[n] = "Mid-Layer \(n - 1)" }
        for n in 39...54 { names[n] = "Internal Plane \(n - 38)" }
        for c in copper { names[Self.legacy(c.id)] = c.name }
        for (i, n) in names.keys.sorted().enumerated() {
            let at = chain.firstIndex(of: n), below = at.flatMap { a in rows.firstIndex { $0.id == copper[a].id }.map { rows[$0 + 1] } }
            let diel = below.flatMap { b in b.id >> 16 == 0x0104 ? Dictionary(uniqueKeysWithValues: b.fields) : nil } ?? ["DIELTYPE": "0", "DIELCONST": "4.800", "DIELHEIGHT": "12.6mil", "DIELMATERIAL": "FR-4"]
            let prev = at.map { $0 == 0 ? 0 : chain[$0 - 1] } ?? 0, next = at.map { $0 == chain.count - 1 ? 0 : chain[$0 + 1] } ?? 0
            if i % 20 == 19 { t += "\r|RECORD=Board" }
            t += "|LAYER\(n)NAME=\(names[n]!)|LAYER\(n)PREV=\(prev)|LAYER\(n)NEXT=\(next)|LAYER\(n)MECHENABLED=\(n == 57 ? "TRUE" : "FALSE")|LAYER\(n)COPTHICK=1.4mil"
                + "|LAYER\(n)DIELTYPE=\(diel["DIELTYPE"]!)|LAYER\(n)DIELCONST=\(diel["DIELCONST"]!)|LAYER\(n)DIELHEIGHT=\(diel["DIELHEIGHT"]!)|LAYER\(n)DIELMATERIAL=\(diel["DIELMATERIAL"]!)"
        }
        t += "\r|RECORD=Board|LAYERPAIR0LOW=TOP|LAYERPAIR0HIGH=BOTTOM|LAYERPAIR0DRILLGUIDE=FALSE|LAYERPAIR0SUBSTACK_0=\(s)"
        func token(_ id: UInt32) -> String {
            id == Self.top ? "TopLayer" : id == Self.bottom ? "BottomLayer" : id >> 16 == 0x0101 ? "InternalPlane\(id & 0xFFFF)" : "MidLayer\((id & 0xFFFF) - 1)"
        }
        let signal = ["TopLayer", "BottomLayer"] + copper.filter { $0.id >> 16 == 0x0100 && $0.id != Self.top && $0.id != Self.bottom }.map { token($0.id) }
        let planes = copper.filter { $0.id >> 16 == 0x0101 }.map { token($0.id) }
        let sets = [("&All Layers", (["MultiLayer"] + signal + planes).joined(separator: ","), "TRUE"), ("&Signal Layers", (["MultiLayer"] + signal).joined(separator: ","), "TRUE"),
                    ("&Plane Layers", planes.joined(separator: ","), "TRUE"), ("Work", "TopLayer,BottomLayer", "FALSE")]
        t += "|LAYERSETSCOUNT=\(sets.count)"
        for (i, set) in sets.enumerated() {
            t += "|LAYERSET\(i + 1)NAME=\(set.0)|LAYERSET\(i + 1)LAYERS=\(set.1)|LAYERSET\(i + 1)ACTIVELAYER.7=TOP|LAYERSET\(i + 1)ISLOCKED=\(set.2)"
        }
        if xml { t += "|V9_STACKCUSTOMDATA=\(Self.packed(stackXML))" }
        return t + "\r|RECORD=Board|CURRENT2D3DVIEWSTATE=2D"
    }

    /// The Layer Stack Manager XML of `rows`, pastes omitted as Altium does, CRLF lines.
    public var stackXML: String {
        func bare(_ guid: String) -> String { guid.trimmingCharacters(in: CharacterSet(charactersIn: "{}")).lowercased() }
        let placement = "Altium.LayerStackManager.LayerSchema.ComponentPlacement, Altium.LayerStackManager.Abstractions, Version=1.0.0.0, Culture=neutral, PublicKeyToken=51600b9dd346ed18"
        var layers = ""
        for (i, r) in rows.enumerated() where !r.name.hasSuffix("Paste") {
            let f = Dictionary(uniqueKeysWithValues: r.fields), type: String, properties: [String]
            switch r.id >> 16 {
            case 0x0100:
                type = "f4eccd87-2cfb-4f37-be50-4f3a272b4d01"
                properties = ["Thickness|LengthValue|0.03556mm", "ComponentPlacement|\(placement)|\(["0": "None", "1": "BodyUp", "2": "BodyDown"][f["COMPONENTPLACEMENT"]!]!)",
                              "CopperOrientation|Int32|0", "Weight|MassValue|28.34952g"]
            case 0x0101:
                type = "f59fab94-c5ed-467d-94cd-f60a323c5d5b"
                properties = ["Thickness|LengthValue|0.03556mm", "PullbackDistance|LengthValue|0.508mm", "CopperOrientation|Int32|0", "Weight|MassValue|28.34952g"]
            case 0x0104:
                type = f["DIELTYPE"] == "1" ? "136c62ef-1fa6-4897-ae71-7e797b632b92" : "1a79611a-039d-4d40-a204-53c26c50f8b5"
                properties = ["Thickness|LengthValue|\(f["DIELHEIGHT"]!)", "Material|String|\(f["DIELMATERIAL"]!)", "DielectricConstant|DimensionlessValue|4.2", "LossTangent|DimensionlessValue|0.02"]
            default:
                type = r.name.hasSuffix("Solder") ? "7b384237-13d8-4318-8bcb-accd8d9a51e7" : "c7ef040e-8d00-490b-b00c-a7e7823ff174"
                properties = r.name.hasSuffix("Solder") ? ["Thickness|LengthValue|0.4mil", "Material|String|Solder Resist", "DielectricConstant|DimensionlessValue|3.5"] : []
            }
            let body = properties.map { p -> String in
                let f = p.split(separator: "|", maxSplits: 2).map(String.init)
                return "              <Property Name=\"\(f[0])\" Type=\"\(f[1])\">\(f[2])</Property>\r\n"
            }.joined()
            layers += "          <Layer Id=\"\(bare(Self.guid(i)))\" TypeId=\"\(type)\" Name=\"\(r.name)\" IsShared=\"True\">\r\n"
                + (body.isEmpty ? "            <Properties />\r\n" : "            <Properties>\r\n\(body)            </Properties>\r\n") + "          </Layer>\r\n"
        }
        let topGUID = bare(Self.guid(rows.firstIndex { $0.id == Self.top }!)), bottomGUID = bare(Self.guid(rows.firstIndex { $0.id == Self.bottom }!))
        return "<StackupDocument SerializerVersion=\"1.1.0.0\" Version=\"2.1.0.0\" Id=\"0fcc3810-c404-4e22-84af-25715bdbccfd\" xmlns=\"http://altium.com/ns/LayerStackManager\">\r\n"
            + "  <Stackup Type=\"Standard\">\r\n    <Stacks>\r\n      <Stack Id=\"\(bare(Self.substack))\" Name=\"Board Layer Stack\" IsSymmetric=\"True\">\r\n"
            + "        <Layers>\r\n\(layers)        </Layers>\r\n        <ViaSpans>\r\n"
            + "          <ViaSpan Id=\"\(bare(Self.guid(950)))\" AutoName=\"Thru 1:\(copper.count)\" Type=\"ThruVia\" StartLayerId=\"\(topGUID)\" StopLayerId=\"\(bottomGUID)\" />\r\n"
            + "        </ViaSpans>\r\n        <DrillSpans />\r\n      </Stack>\r\n    </Stacks>\r\n  </Stackup>\r\n</StackupDocument>"
    }

    /// `V9_STACKCUSTOMDATA`: base64 of zlib (`78 DA`, as Altium) of `?` and the XML; the reader ignores the checksum.
    public static func packed(_ xml: String) -> String {
        let raw = (try? (Data(("?" + xml).utf8) as NSData).compressed(using: .zlib) as Data) ?? Data()
        return (Data([0x78, 0xDA]) + raw + Data(repeating: 0, count: 4)).base64EncodedString()
    }

    /// The PcbDoc of a Board6 text, with one Clearance rule per scope and, when given, `Dimensions6` records (property texts,
    /// prefixed with their `DIMENSIONKIND` byte as Altium saves them), and further streams (`Regions6/Data`, ...) as given.
    public func data(_ text: String, dimensions: [String] = [], streams: [(path: String, bytes: [UInt8])] = []) -> Data {
        func block(_ bytes: [UInt8]) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: (bytes.count + 1) >> (8 * $0)) } + bytes + [0] }
        let rules = scopes.enumerated().map { i, scope in
            [1, 0] + block(Array(("|SELECTION=FALSE|RULEKIND=Clearance|NETSCOPE=AnyNet|LAYERKIND=SameLayer|SCOPE1EXPRESSION=\(scope)|SCOPE2EXPRESSION=All"
                                  + "|NAME=Clearance\(i)|ENABLED=TRUE|PRIORITY=\(i + 1)|COMMENT=|UNIQUEID=CLEARAN\(i)|GAP=10mil").utf8))
        }
        let dims = dimensions.map { d in [UInt8(d.firstMatch(of: /DIMENSIONKIND=([0-9]+)/).flatMap { Int($0.1) } ?? 0), 0] + block(Array(d.utf8)) }
        return Data(TestCFB([("Board6/Header", [1, 0, 0, 0]), ("Board6/Data", block(Array(text.utf8))),
                             ("Rules6/Header", [UInt8(rules.count), 0, 0, 0]), ("Rules6/Data", rules.flatMap { $0 })]
                            + (dims.isEmpty ? [] : [("Dimensions6/Header", [UInt8(dims.count), 0, 0, 0]), ("Dimensions6/Data", dims.flatMap { $0 })]) + streams).bytes)
    }

    public var data: Data { data(boardText) }

    /// `Dimensions6` record texts for `data(_:dimensions:)`: a radial dimension (kind 3, not decoded) and a vertical linear one
    /// (kind 1, 1000.5 mil, `25.41MM`) on Mechanical 2.
    public static let dimensions = [
        "|SELECTION=FALSE|OBJECTID=13|DIMENSIONKIND=3|DIMENSIONLAYER=MECHANICAL1|REFERENCES_COUNT=1|REFERENCE0POINTX=10mil|REFERENCE0POINTY=20mil",
        "|SELECTION=FALSE|OBJECTID=13|DIMENSIONKIND=1|DIMENSIONLAYER=MECHANICAL2|DIMENSIONLOCKED=TRUE|REFERENCES_COUNT=2|TEXTFORMAT=10"
            + "|TEXTPRECISION=2|ARROWPOSITION=Inside|ANGLE= 9.00000000000000E+0001|X1=100mil|Y1=0mil|REFERENCE0POINTX=0mil|REFERENCE0POINTY=0mil"
            + "|REFERENCE1POINTX=0mil|REFERENCE1POINTY=1000.5mil|LINEWIDTH=10mil|EXTENSIONLINEWIDTH=3mil|EXTENSIONPICKGAP=10mil|EXTENSIONOFFSET=10mil"
            + "|ARROWLENGTH=100mil|ARROWSIZE=60mil|ARROWLINEWIDTH=3mil|TEXTHEIGHT=60mil|TEXTWIDTH=6mil|TEXTLINEWIDTH=6mil|TEXTGAP=10mil|TEXTPOSITION=Auto"
            + "|TEXTDIMENSIONUNIT=Millimeters|TEXT1X=130mil|TEXT1Y=400mil|TEXT1ANGLE=90|TEXT1MIRROR=FALSE|TEXTPREFIX=|TEXTSUFFIX=MM|TEXTSUFFIXUNIV=77,77"
            + "|FONT=DEFAULT|USETTFONTS=FALSE|BOLD=FALSE|ITALIC=FALSE|STYLE=None"
    ]
}
