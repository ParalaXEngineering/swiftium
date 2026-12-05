import AltiumContainer
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import AltiumFormats

@Suite struct PcbStackWriterTests {
    private typealias LayerRef = PcbConstraintEdit.LayerRef
    private typealias ProfileRef = PcbConstraintEdit.ProfileRef

    private static func guid(_ i: Int) -> String { String(format: "{%08X-0000-4000-8000-%012X}", i, i) }
    private static func bare(_ guid: String) -> String { guid.trimmingCharacters(in: CharacterSet(charactersIn: "{}")).lowercased() }
    private static let substack = guid(99), p0 = guid(100), p1 = guid(101)
    /// name, V7 id, Board6 fields, XML properties (`Name|Type|text`).
    private static let rows: [(String, UInt32, [(String, String)], [String])] = [
        ("Top Paste", 0x0103_0008, [], []),
        ("Top Overlay", 0x0103_0006, [], []),
        ("Top Solder", 0x0103_000A, [("DIELTYPE", "3"), ("DIELCONST", "3.800"), ("DIELHEIGHT", "0.4mil"), ("DIELMATERIAL", "Solder Resist")],
         ["Thickness|LengthValue|0.01016mm", "Material|String|Solder Resist", "DielectricConstant|DimensionlessValue|3.80"]),
        ("Top Layer", 0x0100_0001, [("COPTHICK", "1.4mil"), ("COMPONENTPLACEMENT", "1")],
         ["Thickness|LengthValue|0.03556mm", "Weight|MassValue|28.34952g"]),
        ("Dielectric 1", 0x0104_0001, [("DIELTYPE", "2"), ("DIELCONST", "4.400"), ("DIELHEIGHT", "8.2835mil"), ("DIELMATERIAL", "PP-006"), ("DIELLOSSTANGENT", "0.020")],
         ["Thickness|LengthValue|0.2104mm", "Material|String|PP-006", "DielectricConstant|DimensionlessValue|4.4", "LossTangent|DimensionlessValue|0.02"]),
        ("IN1", 0x0100_0002, [("COPTHICK", "0.689mil"), ("COMPONENTPLACEMENT", "0")],
         ["Thickness|LengthValue|0.0175mm", "Weight|DimValue|0.5oz"]),
        ("Core A", 0x0104_0002, [("DIELTYPE", "1"), ("DIELCONST", "4.600"), ("DIELHEIGHT", "20mil"), ("DIELMATERIAL", "FR-4")],
         ["Thickness|LengthValue|0.508mm", "Material|String|FR-4", "DielectricConstant|DimensionlessValue|4.6"]),
        ("Core B", 0x0104_0003, [("DIELTYPE", "1"), ("DIELCONST", "4.300"), ("DIELHEIGHT", "21.9291mil"), ("DIELMATERIAL", "CORE-1"), ("DIELLOSSTANGENT", "0.015")],
         ["Thickness|LengthValue|0.557mm", "Material|EntityReference|e85f4f0a-a124-40fc-8272-9070953eff8f:CORE-1", "DielectricConstant|DimensionlessValue|4.3",
          "LossTangent|DimensionlessValue|0.015", "Material.Manufacturer|String|Altium Designer"]),
        ("Bottom Layer", 0x0100_FFFF, [("COPTHICK", "1.4mil"), ("COMPONENTPLACEMENT", "2")],
         ["Thickness|LengthValue|0.03556mm", "Weight|MassValue|28.34952g"]),
        ("Bottom Solder", 0x0103_000B, [("DIELTYPE", "3"), ("DIELCONST", "3.800"), ("DIELHEIGHT", "0.4mil"), ("DIELMATERIAL", "Solder Resist")],
         ["Thickness|LengthValue|0.01016mm", "Material|String|Solder Resist", "DielectricConstant|DimensionlessValue|3.8"]),
        ("Bottom Overlay", 0x0103_0007, [], []),
        ("Bottom Paste", 0x0103_0009, [], []),
    ]

    /// The XML `TypeId` of a row: dielectrics by `DIELTYPE`.
    private static func typeID(_ row: (String, UInt32, [(String, String)], [String])) -> String {
        switch row.1 >> 16 {
        case 0x0100: "f4eccd87-2cfb-4f37-be50-4f3a272b4d01"
        case 0x0104: ["92b02d5e-8d69-48a8-880e-ac4b77db099d", "136c62ef-1fa6-4897-ae71-7e797b632b92", "1a79611a-039d-4d40-a204-53c26c50f8b5"][Int(row.2.first { $0.0 == "DIELTYPE" }!.1)!]
        default: row.0.hasSuffix("Solder") ? "7b384237-13d8-4318-8bcb-accd8d9a51e7" : "c7ef040e-8d00-490b-b00c-a7e7823ff174"
        }
    }

    private static var xml: String {
        var layers = ""
        for (i, row) in rows.enumerated() where !row.0.hasSuffix("Paste") {
            let properties = row.3.map { p -> String in
                let f = p.split(separator: "|", maxSplits: 2).map(String.init)
                return "<Property Name=\"\(f[0])\" Type=\"\(f[1])\">\(f[2])</Property>"
            }
            layers += "          <Layer Id=\"\(bare(guid(i)))\" TypeId=\"\(typeID(row))\" Name=\"\(row.0)\" IsShared=\"True\">\r\n"
                + (properties.isEmpty ? "            <Properties />\r\n" : "            <Properties>\r\n" + properties.map { "              \($0)\r\n" }.joined() + "            </Properties>\r\n")
                + "          </Layer>\r\n"
        }
        let s = bare(substack)
        return """
        <StackupDocument SerializerVersion="1.1.0.0" Version="2.1.0.0" Id="0fcc3810-c404-4e22-84af-25715bdbccfd" xmlns="http://altium.com/ns/LayerStackManager">\r
          <Stackup Type="Standard">\r
            <Stacks>\r
              <Stack Id="\(s)" Name="Board Layer Stack">\r
                <Layers>\r
        \(layers)        </Layers>\r
              </Stack>\r
            </Stacks>\r
            <ImpedanceProfiles>\r
              <ImpedanceProfile Id="\(bare(p0))" AutoName="S50" CustomName="50R" Type="Single" Impedance="50ohm" Tolerance="10%">\r
                <TransmissionLines>\r
                  <TransmissionLine LayerId="\(bare(guid(3)))" StackId="\(s)" TLTypeName="Coated Microstrip" TraceWidth="0.367418968505859mm" ImpedanceError="0.026591%">\r
                    <ElectricParameters Z="49.9867045557489ohm" TP="6.08120649805479ns/m" />\r
                  </TransmissionLine>\r
                </TransmissionLines>\r
              </ImpedanceProfile>\r
              <ImpedanceProfile Id="\(bare(p1))" AutoName="D100" Type="Differential" Impedance="100ohm" Tolerance="10%">\r
                <TransmissionLines>\r
                  <TransmissionLine LayerId="\(bare(guid(3)))" StackId="\(s)" IsDifferential="True" TraceWidth="5mil" TraceGap="4mil" />\r
                  <TransmissionLine LayerId="\(bare(guid(5)))" StackId="\(s)" IsDifferential="True" TraceWidth="4mil" TraceGap="6mil" />\r
                </TransmissionLines>\r
              </ImpedanceProfile>\r
            </ImpedanceProfiles>\r
          </Stackup>\r
        </StackupDocument>
        """
    }

    private static func packed(_ xml: String) throws -> String {
        let raw = try (Data(("?" + xml).utf8) as NSData).compressed(using: .zlib) as Data
        return (Data([0x78, 0xDA]) + raw + Data(repeating: 0, count: 4)).base64EncodedString()
    }

    /// The Board6 text: legacy table, solder mask surfaces, V8, V9 and cache rows, two profiles, the XML. Section ends carry
    /// their CR, `LAYER1NAME` has a `%UTF8%` twin.
    private static func boardText() throws -> String {
        var t = "|SELECTION=FALSE|LAYER=UNKNOWN|LOCKED=FALSE|FILENAME=C:\\fixture.PcbDoc|KIND=Protel_Advanced_PCB|VERSION=5.01"
        let legacy: [(Int, String, Int, Int, String, [String])] = [
            (1, "Top Layer", 0, 2, "1.4mil", ["2", "4.400", "8.2835mil", "PP-006"]),
            (2, "IN1", 1, 32, "0.689mil", ["1", "4.600", "20mil", "FR-4"]),
            (32, "Bottom Layer", 2, 0, "1.4mil", ["0", "4.800", "12.6mil", "FR-4"]),
            (33, "Top Overlay", 0, 0, "1.4mil", ["0", "4.800", "12.6mil", "FR-4"]),
            (34, "Bottom Overlay", 0, 0, "1.4mil", ["0", "4.800", "12.6mil", "FR-4"]),
            (35, "Top Paste", 0, 0, "1.4mil", ["0", "4.800", "12.6mil", "FR-4"]),
            (36, "Bottom Paste", 0, 0, "1.4mil", ["0", "4.800", "12.6mil", "FR-4"]),
            (37, "Top Solder", 0, 1, "1.4mil", ["0", "4.800", "12.6mil", "FR-4"]),
            (38, "Bottom Solder", 32, 0, "1.4mil", ["0", "4.800", "12.6mil", "FR-4"]),
            (57, "Mechanical 1", 0, 0, "1.4mil", ["0", "4.800", "12.6mil", "FR-4"]),
        ]
        for (n, name, prev, next, copper, d) in legacy {
            t += "|LAYER\(n)NAME=\(name)|LAYER\(n)PREV=\(prev)|LAYER\(n)NEXT=\(next)|LAYER\(n)MECHENABLED=FALSE|LAYER\(n)COPTHICK=\(copper)"
                + "|LAYER\(n)DIELTYPE=\(d[0])|LAYER\(n)DIELCONST=\(d[1])|LAYER\(n)DIELHEIGHT=\(d[2])|LAYER\(n)DIELMATERIAL=\(d[3])"
            if n == 1 { t += "|%UTF8%LAYER1NAME=Top Layer" }
        }
        t += "\r|RECORD=Board|TOPTYPE=3|TOPCONST=3.800|TOPHEIGHT=0.4mil|TOPMATERIAL=Solder Resist|BOTTOMTYPE=3|BOTTOMCONST=3.800"
            + "|BOTTOMHEIGHT=0.4mil|BOTTOMMATERIAL=Solder Resist\r|RECORD=Board|LAYERMASTERSTACK_V8ID=\(guid(98))|LAYERSUBSTACK_V8_0ID=\(substack)"
        func fields(_ i: Int, _ prefix: String, _ name: String, _ id: UInt32, _ f: [(String, String)], _ separator: String) -> String {
            "|\(prefix)\(i)\(separator)ID=\(guid(i))|\(prefix)\(i)\(separator)NAME=\(name)|\(prefix)\(i)\(separator)LAYERID=\(id)"
                + f.map { "|\(prefix)\(i)\(separator)\($0.0)=\($0.1)" }.joined()
        }
        for (i, row) in rows.enumerated() { t += fields(i, "LAYER_V8_", row.0, row.1, row.2, "") }
        t += "\r|RECORD=Board|V9_SUBSTACK0_ID=\(substack)|V9_SUBSTACK0_NAME=Board Layer Stack|V9_SUBSTACK0_TYPE=1"
        for (i, row) in rows.enumerated() {
            t += "|V9_STACK_LAYER\(i)_\(substack)CONTEXT=0" + fields(i, "V9_STACK_LAYER", row.0, row.1, row.2, "_")
            if i == 3 { t += "\r|RECORD=Board|SHOWSHEET=TRUE" }
        }
        // The cache: system rows first, then the physical rows.
        t += "|V9_CACHE_LAYER0_NAME=DRC Detail Markers|V9_CACHE_LAYER0_LAYERID=16973850"
        for (i, row) in rows.enumerated() {
            t += "|V9_CACHE_LAYER\(i + 1)_NAME=\(row.0)|V9_CACHE_LAYER\(i + 1)_LAYERID=\(row.1)" + row.2.map { "|V9_CACHE_LAYER\(i + 1)_\($0.0)=\($0.1)" }.joined()
        }
        t += "|V9_IMPEDANCEPROFILE0_ID=\(p0)|V9_IMPEDANCEPROFILE0_NAME=50R|V9_IMPEDANCEPROFILE0_DISPLAY_NAME=S50 (50R)|V9_IMPEDANCEPROFILE0_IMPEDANCE=50.000000"
            + "|V9_IMPEDANCEPROFILE0_ISDIFFPAIR=FALSE|V9_IMPEDANCEPROFILE0_IMPEDANCE_TOLERANCE=10.000000"
            + "|V9_IMPEDANCEPROFILE1_ID=\(p1)|V9_IMPEDANCEPROFILE1_NAME=|V9_IMPEDANCEPROFILE1_DISPLAY_NAME=D100|V9_IMPEDANCEPROFILE1_IMPEDANCE=100.000000"
            + "|V9_IMPEDANCEPROFILE1_ISDIFFPAIR=TRUE"
        func trace(_ i: Int, _ profile: String, _ layer: UInt32, _ width: String, min: String, max: String, gap: String, gapLimits: (String, String)? = nil) -> String {
            let p = "|V9_TRACEIMPEDANCE\(i)_"
            return "\(p)PROFILE_ID=\(profile)\(p)SUBSTACK_ID=\(substack)\(p)LAYER_V7ID=\(layer)\(p)REF_TOP_V7ID=16973824\(p)ENABLED=TRUE"
                + "\(p)CALC_IMPEDANCE=49.986705\(p)IMPEDANCE_ERR=0.026591\(p)TRACE_WIDTH=\(width)\(p)TRACE_MINWIDTH=\(min)\(p)TRACE_MAXWIDTH=\(max)"
                + "\(p)DIFF_PAIR_GAP=\(gap)\(p)DIFF_PAIR_MINGAP=\(gapLimits?.0 ?? gap)\(p)DIFF_PAIR_MAXGAP=\(gapLimits?.1 ?? gap)\(p)PROPAGATION_SPEED=0.154463"
        }
        t += trace(0, p0, 0x0100_0001, "14.4653mil", min: "10mil", max: "214748.3647mil", gap: "5mil")
            + trace(1, p1, 0x0100_0001, "5mil", min: "5mil", max: "5mil", gap: "4mil")
            + trace(2, p1, 0x0100_0002, "4mil", min: "4mil", max: "4mil", gap: "6mil", gapLimits: ("5mil", "7mil"))
        return t + "|V9_STACKCUSTOMDATA=\(try packed(xml))\r|RECORD=Board|CURRENT2D3DVIEWSTATE=2D"
    }

    private static func block(_ text: String) -> [UInt8] {
        let bytes = Array(text.utf8) + [0]
        return (0..<4).map { UInt8(truncatingIfNeeded: bytes.count >> (8 * $0)) } + bytes
    }
    private static func rule(_ kind: String, _ name: String, priority: Int, scope: String = "All", _ extra: String) -> [UInt8] {
        let text = "|SELECTION=FALSE|RULEKIND=\(kind)|NETSCOPE=AnyNet|LAYERKIND=SameLayer|SCOPE1EXPRESSION=\(scope)|SCOPE2EXPRESSION=All|NAME=\(name)"
            + "|ENABLED=TRUE|PRIORITY=\(priority)|COMMENT=|UNIQUEID=\(name.uppercased().prefix(8))" + extra
        let n = text.utf8.count + 1
        return [1, 0] + (0..<4).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) } + Array(text.utf8) + [0]
    }
    private static let rules = [
        rule("Width", "Width_50", priority: 1, "|MINLIMIT=10mil|MAXLIMIT=14.4653mil|PREFEREDWIDTH=14.4653mil|IMPEDANCEPROFILEID=\(p0)|IMPEDANCEPROFILEVALUE=50.000000"),
        rule("DiffPairsRouting", "D100", priority: 1, "|MAXLIMIT=10mil|MINLIMIT=4mil|IMPEDANCEPROFILEDRIVEN=TRUE|IMPEDANCEPROFILEID=\(p1)|IMPEDANCEPROFILEVALUE=100.000000"),
        rule("Clearance", "Inner", priority: 1, scope: "OnLayer('IN1')", "|GAP=10mil"),
    ]

    private static func file(_ text: String) -> Data {
        Data(TestCFB([
            ("Board6/Header", [1, 0, 0, 0]),
            ("Board6/Data", block(text)),
            ("Nets6/Data", [10, 0, 0, 0] + Array("|NAME=GND".utf8) + [0]),
            ("Rules6/Header", [UInt8(rules.count), 0, 0, 0]),
            ("Rules6/Data", rules.flatMap { $0 }),
        ]).bytes)
    }

    private func document(_ change: (inout String) -> Void = { _ in }) async throws -> PcbDocument {
        var text = try Self.boardText()
        change(&text)
        return try await PcbDocument(data: Self.file(text))
    }
    private func layer(_ d: PcbDocument, _ name: String) throws -> LayerRef {
        try #require(LayerRef(try row(d.board.layerStack, name)))
    }
    private func row(_ stack: PcbLayerStack, _ name: String) throws -> PcbLayerStack.Layer {
        try #require(stack.layers.first { $0.name == name })
    }
    private func profile(_ d: PcbDocument, _ i: Int) throws -> ProfileRef { try #require(ProfileRef(d.board.layerStack.impedanceProfiles[i])) }
    private func streams(_ data: Data) throws -> [String: Data] {
        let file = try CompoundFile(data: data)
        return Dictionary(uniqueKeysWithValues: file.streams.map { ($0.path, Data(file.bytes(of: $0))) })
    }
    /// Board6 keys of a saved file, first values.
    private func keys(_ data: Data) throws -> [String: String] { previewProperties(try #require(streams(data)["Board6/Data"]), offset: 4) }
    private func inflated(_ data: Data) throws -> String {
        let value = try #require(keys(data)["V9_STACKCUSTOMDATA"])
        return String(decoding: try #require(PcbLayerStack.customXML(value)), as: UTF8.self)
    }
    private func refusal(_ d: PcbDocument, _ edit: PcbConstraintEdit) -> PcbConstraintEditError? {
        do { _ = try d.applying([edit]); return nil } catch { return error as? PcbConstraintEditError }
    }
    private func saved(_ d: PcbDocument) async throws -> (data: Data, reopened: PcbDocument) {
        let url = FileManager.default.temporaryDirectory.appending(path: "stack-\(UUID().uuidString).PcbDoc")
        defer { try? FileManager.default.removeItem(at: url) }
        try await d.savePreserving(to: url)
        let data = try Data(contentsOf: url)
        return (data, try await PcbDocument(data: data))
    }

    @Test func layerFieldsReachEveryRepresentationAndOnlyBoard6Changes() async throws {
        let d = try await document()
        let original = try streams(Self.file(try Self.boardText()))
        let edited = try d.applying([
            .layerThickness(layer(d, "Top Layer"), "0.035mm"),
            .layerMaterial(layer(d, "Dielectric 1"), "PP-1080"),
            .layerDielectricConstant(layer(d, "Dielectric 1"), "3.48"),
            .layerLossTangent(layer(d, "Dielectric 1"), "0.013"),
            .layerThickness(layer(d, "Dielectric 1"), "9mil"),
            .layerDielectricConstant(layer(d, "Top Solder"), "3.5"),
            .layerThickness(layer(d, "Bottom Solder"), "0.5mil"),
            .layerMaterial(layer(d, "Bottom Solder"), "LPI"),
            .layerLossTangent(layer(d, "Core B"), "0.02"),
            // A reference names the state after the edits before it: the rename comes last.
            .layerName(layer(d, "Top Layer"), "Signal Top"),
        ])
        #expect(Set(edited.constraintStreams.keys) == ["Board6/Data"])
        let (data, reopened) = try await saved(edited)
        let new = try streams(data)
        #expect(Set(new.keys) == Set(original.keys) && original.keys.filter { original[$0] != new[$0] } == ["Board6/Data"])
        let k = try keys(data)
        // Top Layer: V9 row 3, V8 row 3, cache row 4, legacy LAYER1 and its UTF-8 twin.
        for key in ["V9_STACK_LAYER3_NAME", "LAYER_V8_3NAME", "V9_CACHE_LAYER4_NAME", "LAYER1NAME", "%UTF8%LAYER1NAME"] { #expect(k[key] == "Signal Top", "\(key)") }
        for key in ["V9_STACK_LAYER3_COPTHICK", "LAYER_V8_3COPTHICK", "V9_CACHE_LAYER4_COPTHICK", "LAYER1COPTHICK"] { #expect(k[key] == "1.378mil", "\(key)") }
        // Dielectric 1 is alone between Top Layer and IN1: legacy LAYER1DIEL* hold it.
        for (suffix, legacyKey, value) in [("DIELMATERIAL", "LAYER1DIELMATERIAL", "PP-1080"), ("DIELCONST", "LAYER1DIELCONST", "3.480"), ("DIELHEIGHT", "LAYER1DIELHEIGHT", "9mil")] {
            for key in ["V9_STACK_LAYER4_\(suffix)", "LAYER_V8_4\(suffix)", "V9_CACHE_LAYER5_\(suffix)", legacyKey] { #expect(k[key] == value, "\(key)") }
        }
        for key in ["V9_STACK_LAYER4_DIELLOSSTANGENT", "LAYER_V8_4DIELLOSSTANGENT", "V9_CACHE_LAYER5_DIELLOSSTANGENT"] { #expect(k[key] == "0.013", "\(key)") }
        #expect(k["TOPCONST"] == "3.500" && k["V9_STACK_LAYER2_DIELCONST"] == "3.500" && k["BOTTOMHEIGHT"] == "0.5mil" && k["BOTTOMMATERIAL"] == "LPI")
        #expect(k["V9_CACHE_LAYER10_DIELHEIGHT"] == "0.5mil" && k["LAYER_V8_9DIELMATERIAL"] == "LPI")
        // Untouched representations and solver results keep their text.
        #expect(k["LAYER2DIELCONST"] == "4.600" && k["V9_TRACEIMPEDANCE0_CALC_IMPEDANCE"] == "49.986705" && k["V9_TRACEIMPEDANCE0_PROPAGATION_SPEED"] == "0.154463")
        // The section CR stays glued to the value it ended.
        let text = String(decoding: try #require(new["Board6/Data"]), as: UTF8.self)
        #expect(text.contains("|V9_STACK_LAYER3_COPTHICK=1.378mil|V9_STACK_LAYER3_COMPONENTPLACEMENT=1\r|RECORD=Board|SHOWSHEET=TRUE"))
        let xml = try inflated(data)
        #expect(xml.hasPrefix("?<StackupDocument") && xml.contains(#"<Layer Id="\#(Self.bare(Self.guid(3)))" TypeId="f4eccd87-2cfb-4f37-be50-4f3a272b4d01" Name="Signal Top""#))
        let stack = reopened.board.layerStack
        let top = try #require(stack.xmlLayer(try row(stack, "Signal Top")))
        #expect(top.properties["Thickness"] == "0.035mm" && top.weight == "28.34952g" && top.properties.count == 2)
        let pp = try #require(stack.xmlLayer(try row(stack, "Dielectric 1")))
        #expect(pp.properties == ["Thickness": "0.2286mm", "Material": "PP-1080", "DielectricConstant": "3.48", "LossTangent": "0.013"] && !pp.materialIsReference)
        #expect(stack.layers.first { $0.name == "Dielectric 1" }?.lossTangent == 0.013)
        #expect(stack.xmlLayer(try row(stack, "Core B"))?.materialIsReference == true)
        #expect(k["V9_STACK_LAYER7_DIELLOSSTANGENT"] == "0.020" && xml.contains(">0.02</Property>\r\n              <Property Name=\"Material.Manufacturer\""))
        #expect(reopened.board.layers.ids.contains { reopened.board.layers[$0]?.name == "Signal Top" })
        #expect(reopened.board.layerStack == edited.board.layerStack && reopened.board.rules == edited.board.rules)
    }

    /// An imported profile-driven rule must save the profile's own target and no source-board sub-stack values.
    @Test func importedProfileRulesMatchTheTargetAndRefuseSubstackKeys() async throws {
        let d = try await document()
        func line(_ extra: String) -> Data {
            Data("|RULEKIND=Width|NAME=Imp|PRIORITY=1|UNIQUEID=ZZZZZZZZ|MINLIMIT=5mil|MAXLIMIT=20mil|PREFEREDWIDTH=10mil\(extra)".utf8)
        }
        let driven = "|IMPEDANCEPROFILEDRIVEN=TRUE|IMPEDANCEPROFILEID=\(Self.p0)"
        func refusal(_ text: Data) -> String? {
            do { _ = try d.applying([.ruleImport(records: [text], removing: [])]); return nil } catch { return "\(error)" }
        }
        let ok = try d.applying([.ruleImport(records: [line(driven + "|IMPEDANCEPROFILEVALUE=50.000000")], removing: [])])
        #expect(ok.board.rules.rules.contains { $0.name == "Imp" })
        #expect(try #require(refusal(line(driven + "|IMPEDANCEPROFILEVALUE=75.000000"))).contains("not the profile's"))
        #expect(refusal(line("|SUBSTACK0={AAAAAAAA-0000-4000-8000-000000000001}")) != nil)
        #expect(refusal(line("|TOPLAYER_{AAAAAAAA-0000-4000-8000-000000000001}_MINWIDTH=5mil")) != nil)
        #expect(refusal(line("")) == nil)
        // A repeated driven key or a twin ID cannot hide the profile this check reads.
        #expect(refusal(line("|IMPEDANCEPROFILEDRIVEN=FALSE" + driven + "|IMPEDANCEPROFILEVALUE=50.000000")) != nil)
        #expect(refusal(line(driven + "|%UTF8%IMPEDANCEPROFILEID=\(Self.p0)|IMPEDANCEPROFILEVALUE=50.000000")) != nil)
        // An import after a stack edit is refused; before a retarget it applies.
        let stackEdit = PcbConstraintEdit.layerLossTangent(try layer(d, "Dielectric 1"), "0.013")
        let imp = PcbConstraintEdit.ruleImport(records: [line("")], removing: [])
        #expect(throws: PcbConstraintEditError.self) { _ = try d.applying([stackEdit, imp]) }
        #expect(try d.applying([imp, stackEdit]).board.rules.rules.contains { $0.name == "Imp" })
    }

    @Test func lossTangentKeepsSavedDecimals() async throws {
        let d = try await document()
        guard case .invalidValue = refusal(d, .layerLossTangent(try layer(d, "Dielectric 1"), "0.0125")) else {
            Issue.record("a loss tangent needing 4 decimals was written into 3"); return
        }
        let e = try d.applying([.layerLossTangent(layer(d, "Dielectric 1"), "0.013")])
        #expect(e.board.layerStack.layers.first { $0.name == "Dielectric 1" }?.lossTangent == 0.013)
        #expect(e.board.layerStack.xmlLayer(try row(e.board.layerStack, "Dielectric 1"))?.properties["LossTangent"] == "0.013")
    }

    @Test func xmlOutsideThePatchedSpanIsUnchanged() async throws {
        let d = try await document()
        let before = try inflated(Self.file(try Self.boardText()))
        #expect(refusal(d, .layerName(try layer(d, "IN1"), "Inner 1")) == .refused("Rule “Inner” names the layer “IN1” in its scope; rename it there first."))
        let e = try d.applying([.layerName(layer(d, "Bottom Overlay"), "Silk & <Bottom>"), .layerThickness(layer(d, "IN1"), "0.689mil")])
        let after = try inflated(try e.preservingData())
        #expect(after.replacingOccurrences(of: "Name=\"Silk &amp; &lt;Bottom&gt;\"", with: "Name=\"Bottom Overlay\"") == before)
        #expect(e.board.layerStack.xmlLayers.contains { $0.name == "Silk & <Bottom>" })
        // 0.689mil is the saved thickness (XML 0.0175mm): neither representation changes.
        #expect(try keys(e.preservingData())["V9_STACK_LAYER5_COPTHICK"] == "0.689mil" && after.contains(">0.0175mm<"))
    }

    @Test func copperWeightIsXMLOnly() async throws {
        let d = try await document()
        let e = try d.applying([.copperWeight(layer(d, "Top Layer"), "2oz"), .copperWeight(layer(d, "IN1"), "1oz")])
        let data = try e.preservingData(), k = try keys(data), base = try keys(Self.file(try Self.boardText()))
        #expect(k.filter { $0.key != "V9_STACKCUSTOMDATA" } == base.filter { $0.key != "V9_STACKCUSTOMDATA" })
        let xml = try inflated(data)
        #expect(xml.contains(">56.69905g<") && xml.contains(">1oz<") && xml.contains(">0.03556mm<"))
        guard case .invalidValue = refusal(d, .copperWeight(try layer(d, "IN1"), "30g")) else { Issue.record("g into an oz weight accepted"); return }
        guard case .invalidValue = refusal(d, .copperWeight(try layer(d, "Top Layer"), "3oz")) else { Issue.record("an unevidenced oz-to-g rounding accepted"); return }
        #expect(refusal(d, .copperWeight(try layer(d, "Top Layer"), "85.04857g")) == nil)
        guard case .refused = refusal(d, .copperWeight(try layer(d, "Core A"), "1oz")) else { Issue.record("dielectric weight accepted"); return }
    }

    @Test func dielectricTypeReachesEveryRepresentation() async throws {
        let d = try await document()
        let source = Self.file(try Self.boardText())
        for (kind, code, id) in [(PcbLayerStack.Kind.core, "1", "136c62ef-1fa6-4897-ae71-7e797b632b92"), (.dielectric, "0", "92b02d5e-8d69-48a8-880e-ac4b77db099d")] {
            let e = try d.applying([.layerType(layer(d, "Dielectric 1"), kind)])
            let (data, reopened) = try await saved(e)
            #expect(try streams(data).filter { try streams(source)[$0.key] != $0.value }.keys.sorted() == ["Board6/Data"])
            let k = try keys(data)
            // Dielectric 1 is alone between Top Layer and IN1: legacy LAYER1DIELTYPE holds it.
            for key in ["V9_STACK_LAYER4_DIELTYPE", "LAYER_V8_4DIELTYPE", "V9_CACHE_LAYER5_DIELTYPE", "LAYER1DIELTYPE"] { #expect(k[key] == code, "\(key)") }
            #expect(k["LAYER2DIELTYPE"] == "1" && k["V9_STACK_LAYER6_DIELTYPE"] == "1")
            #expect(try inflated(data).contains(#"<Layer Id="\#(Self.bare(Self.guid(4)))" TypeId="\#(id)" Name="Dielectric 1""#))
            #expect(try row(reopened.board.layerStack, "Dielectric 1").kind == kind && reopened.board.layerStack == e.board.layerStack)
            // Back to prepreg (core to prepreg) writes the saved text: the source bytes come back.
            let back = try e.applying([.layerType(layer(e, "Dielectric 1"), .prepreg)])
            #expect(back.constraintStreams.isEmpty)
            #expect(try back.preservingData() == source)
        }
        #expect(try d.applying([.layerType(layer(d, "Dielectric 1"), .prepreg)]).constraintStreams.isEmpty)
        // Within one batch the second edit sees the first's kind.
        #expect(try d.applying([.layerType(layer(d, "Dielectric 1"), .core), .layerType(layer(d, "Dielectric 1"), .prepreg)]).constraintStreams.isEmpty)
        let refused: [(PcbConstraintEdit, String)] = [
            (.layerType(try layer(d, "Top Layer"), .core), "copper"), (.layerType(try layer(d, "Top Solder"), .prepreg), "solder mask"),
            (.layerType(try layer(d, "Top Overlay"), .core), "overlay"),
            (.layerType(try layer(d, "Core A"), .prepreg), "two dielectrics between IN1 and Bottom Layer (legacy LAYER2DIELTYPE holds one)"),
        ]
        for (edit, reason) in refused {
            guard case .refused = refusal(d, edit) else { Issue.record("\(reason): \(edit) accepted"); continue }
        }
        guard case .invalidValue = refusal(d, .layerType(try layer(d, "Dielectric 1"), .solderMask)) else { Issue.record("dielectric to solder mask accepted"); return }
        for (from, to, reason) in [("|LAYER_V8_4DIELTYPE=2", "|LAYER_V8_4DIELTYPE=1", "disagreeing V8 type"), ("|LAYER1DIELTYPE=2", "|LAYER1DIELTYPE=0", "disagreeing legacy type"),
                                   ("|V9_STACK_LAYER4_DIELTYPE=2", "|V9_STACK_LAYER4_DIELTYPE=4", "film type"),
                                   ("|V9_STACK_LAYER4_DIELTYPE=2", "|V9_STACK_LAYER4_DIELTYPE=2|V9_STACK_LAYER4_TYPEID={136C62EF-1FA6-4897-AE71-7E797B632B92}", "TYPEID of a core")] {
            let bad = try await document { $0 = $0.replacingOccurrences(of: from, with: to) }
            guard case .refused = refusal(bad, .layerType(try layer(bad, "Dielectric 1"), .core)) else { Issue.record("\(reason) accepted"); continue }
        }
        // A saved TYPEID key follows, in its saved format.
        let typed = try await document { $0 = $0.replacingOccurrences(of: "|V9_STACK_LAYER4_DIELTYPE=2", with: "|V9_STACK_LAYER4_DIELTYPE=2|V9_STACK_LAYER4_TYPEID={1A79611A-039D-4D40-A204-53C26C50F8B5}") }
        let core = try typed.applying([.layerType(layer(typed, "Dielectric 1"), .core)])
        #expect(try keys(core.preservingData())["V9_STACK_LAYER4_TYPEID"] == "{136C62EF-1FA6-4897-AE71-7E797B632B92}")
    }

    @Test func undoRestoresTheSourceBytes() async throws {
        let d = try await document()
        let source = Self.file(try Self.boardText())
        let e = try d.applying([.layerThickness(layer(d, "Dielectric 1"), "0.3mm"), .profileTarget(profile(d, 0), "55"),
                                .traceWidth(profile(d, 0), layer: layer(d, "Top Layer"), "0.4mm"), .layerName(layer(d, "Top Layer"), "Signal Top")])
        #expect(Set(e.constraintStreams.keys) == ["Board6/Data", "Rules6/Data"])
        let back = try e.applying([.layerThickness(layer(e, "Dielectric 1"), "0.2104mm"), .profileTarget(profile(e, 0), "50"),
                                   .traceWidth(profile(e, 0), layer: layer(e, "Signal Top"), "0.367418968505859mm"), .layerName(layer(e, "Signal Top"), "Top Layer")])
        #expect(back.constraintStreams.isEmpty)
        #expect(try back.preservingData() == source)
        #expect(back.board.layerStack == d.board.layerStack && back.board.layers.ids.map { back.board.layers[$0]! } == d.board.layers.ids.map { d.board.layers[$0]! })
    }

    /// An edit back to the saved value writes the saved text, flat and XML, so the source bytes come back.
    @Test func editingBackRestoresSavedText() async throws {
        let text = try Self.boardText().replacingOccurrences(of: "|V9_TRACEIMPEDANCE0_TRACE_WIDTH=14.4653mil", with: "|V9_TRACEIMPEDANCE0_TRACE_WIDTH=14.46530mil")
        let d = try await PcbDocument(data: Self.file(text))
        let solder = try layer(d, "Top Solder")
        let e = try d.applying([.traceWidth(profile(d, 0), layer: layer(d, "Top Layer"), "15mil"), .layerDielectricConstant(solder, "3.9"),
                                .profileTolerance(profile(d, 0), "5")])
        #expect(try e.board.layerStack.xmlLayer(row(e.board.layerStack, "Top Solder"))?.properties["DielectricConstant"] == "3.9")
        let back = try e.applying([.traceWidth(profile(e, 0), layer: layer(e, "Top Layer"), "14.4653mil"), .layerDielectricConstant(solder, "3.8"),
                                   .profileTolerance(profile(e, 0), "10")])
        #expect(back.constraintStreams.isEmpty)
        #expect(try back.preservingData() == Self.file(text))
        // The saved ticks in another unit change nothing.
        #expect(try d.applying([.layerThickness(layer(d, "Top Layer"), "0.03556mm")]).constraintStreams.isEmpty)
    }

    /// A copper row that saves dielectric keys (here without stack XML) still has no editable material or Dk.
    @Test func copperDielectricKeysAreRefused() async throws {
        let d = try await document { t in
            t.replace(#/\|V9_STACKCUSTOMDATA=[^|\r]*/#, with: "")
            for key in ["LAYER_V8_3", "V9_STACK_LAYER3_", "V9_CACHE_LAYER4_"] {
                t = t.replacingOccurrences(of: "|\(key)COPTHICK=1.4mil", with: "|\(key)COPTHICK=1.4mil|\(key)DIELMATERIAL=FR-4|\(key)DIELCONST=4.800")
            }
        }
        let top = try layer(d, "Top Layer")
        for edit in [PcbConstraintEdit.layerMaterial(top, "FR-5"), .layerDielectricConstant(top, "4.2")] {
            guard case .refused = refusal(d, edit) else { Issue.record("\(edit) accepted on copper"); continue }
        }
        #expect(refusal(d, .layerDielectricConstant(try layer(d, "Dielectric 1"), "4.2")) == nil)
    }

    @Test func profileTargetToleranceAndRulesCopy() async throws {
        let d = try await document()
        let e = try d.applying([.profileTarget(profile(d, 0), "55"), .profileTolerance(profile(d, 0), "5")])
        let (data, reopened) = try await saved(e)
        let old = try streams(Self.file(try Self.boardText())), new = try streams(data)
        #expect(Set(old.keys.filter { old[$0] != new[$0] }) == ["Board6/Data", "Rules6/Data"])
        let k = try keys(data)
        #expect(k["V9_IMPEDANCEPROFILE0_IMPEDANCE"] == "55.000000" && k["V9_IMPEDANCEPROFILE0_DISPLAY_NAME"] == "S55 (50R)"
            && k["V9_IMPEDANCEPROFILE0_IMPEDANCE_TOLERANCE"] == "5.000000" && k["V9_IMPEDANCEPROFILE0_NAME"] == "50R")
        let xml = try inflated(data)
        #expect(xml.contains(#"AutoName="S55" CustomName="50R" Type="Single" Impedance="55ohm" Tolerance="5%""#))
        let width = try #require(reopened.board.rules.rules.first { $0.name == "Width_50" })
        #expect(width.impedanceProfileValue == 55 && width.native.first { $0.key == "IMPEDANCEPROFILEVALUE" }?.value == "55.000000")
        #expect(width.impedanceProfileDisplayName == "S55 (50R)")
        let p = reopened.board.layerStack.impedanceProfiles[0]
        #expect(p.targetOhms == 55 && p.tolerancePercent == 5 && p.solutions[0].impedance == 49.986705 && p.solutions[0].z == 49.9867045557489)
        // A profile without a display name in parentheses, and a driven rule's copy.
        let d100 = try d.applying([.profileTarget(profile(d, 1), "90")])
        #expect(d100.board.layerStack.impedanceProfiles[1].displayName == "D90")
        #expect(d100.board.rules.rules.first { $0.name == "D100" }?.impedanceProfileValue == 90)
        for bad in ["55.5", "0", "-5", "5e1"] {
            guard case .invalidValue = refusal(d, .profileTarget(try profile(d, 0), bad)) else { Issue.record("target \(bad) accepted"); continue }
        }
        // Profile 1 saves no flat tolerance: the field is missing from a representation.
        guard case .refused = refusal(d, .profileTolerance(try profile(d, 1), "5")) else { Issue.record("tolerance without IMPEDANCE_TOLERANCE accepted"); return }
    }

    @Test func traceWidthAndGap() async throws {
        let d = try await document()
        let e = try d.applying([.traceWidth(profile(d, 0), layer: layer(d, "Top Layer"), "15mil")])
        let data = try e.preservingData(), k = try keys(data)
        #expect(k["V9_TRACEIMPEDANCE0_TRACE_WIDTH"] == "15mil" && k["V9_TRACEIMPEDANCE0_TRACE_MINWIDTH"] == "10mil" && k["V9_TRACEIMPEDANCE0_CALC_IMPEDANCE"] == "49.986705")
        let xml = try inflated(data)
        #expect(xml.contains(#"TraceWidth="0.381mm" ImpedanceError="0.026591%""#) && xml.contains(#"Z="49.9867045557489ohm""#))
        #expect(e.board.layerStack.impedanceProfiles[0].solutions[0].widthTicks == 150_000)
        guard case .refused = refusal(d, .traceGap(try profile(d, 0), layer: try layer(d, "Top Layer"), "6mil")) else { Issue.record("single-ended gap accepted"); return }
        guard case .invalidValue = refusal(d, .traceWidth(try profile(d, 0), layer: try layer(d, "Top Layer"), "9mil")) else { Issue.record("width below TRACE_MINWIDTH accepted"); return }
        guard case .refused = refusal(d, .traceWidth(try profile(d, 0), layer: try layer(d, "IN1"), "11mil")) else { Issue.record("width without a solution accepted"); return }
        guard case .invalidValue = refusal(d, .traceGap(try profile(d, 1), layer: try layer(d, "IN1"), "7.5mil")) else { Issue.record("gap above MAXGAP accepted"); return }
        #expect(refusal(d, .traceWidth(try profile(d, 1), layer: try layer(d, "Top Layer"), "5mil")) == nil)
        // Rule D100 is driven by profile 1: its saved widths copy the profile's, by a rule that is not known.
        guard case .refused = refusal(d, .traceGap(try profile(d, 1), layer: try layer(d, "IN1"), "6.5mil")) else { Issue.record("driven profile gap accepted"); return }
        let undriven = try d.applying([.ruleValue(rule: .init(index: 1, kind: "DiffPairsRouting", name: "D100"), key: "IMPEDANCEPROFILEDRIVEN", value: "FALSE")])
        let gap = try undriven.applying([.traceGap(profile(d, 1), layer: layer(d, "IN1"), "6.5mil")])
        let gapData = try gap.preservingData()
        #expect(try keys(gapData)["V9_TRACEIMPEDANCE2_DIFF_PAIR_GAP"] == "6.5mil" && inflated(gapData).contains(#"TraceWidth="4mil" TraceGap="6.5mil""#))
        #expect(gap.board.layerStack.impedanceProfiles[1].solutions[1].gapTicks == 65_000)
    }

    /// DF-169: disabling writes only the V9 lines' `ENABLED` and drops their XML `TransmissionLine`s (a list left empty is
    /// Altium's `<TransmissionLines />`); enabling again in the session returns the source bytes.
    @Test func profileEnabledWritesV9AndTheXMLLines() async throws {
        let d = try await document(), source = Self.file(try Self.boardText()), old = try keys(source)
        let in1 = Self.bare(Self.guid(5)), top = Self.bare(Self.guid(3))
        let one = try d.applying([.profileEnabled(profile(d, 1), layer: layer(d, "IN1"), false)])
        let (data, reopened) = try await saved(one)
        let k = try keys(data), xml = try inflated(data)
        #expect(k.filter { old[$0.key] != $0.value }.keys.sorted() == ["V9_STACKCUSTOMDATA", "V9_TRACEIMPEDANCE2_ENABLED"] && k["V9_TRACEIMPEDANCE2_ENABLED"] == "FALSE")
        #expect(!xml.contains(#"LayerId="\#(in1)""#) && xml.contains(#"<TransmissionLine LayerId="\#(top)" StackId="\#(Self.bare(Self.substack))" IsDifferential="True""#))
        let stack = reopened.board.layerStack
        #expect(stack.impedanceProfiles[1].solutions.map(\.enabled) == [true, false] && stack.impedanceProfiles[0] == d.board.layerStack.impedanceProfiles[0])
        #expect(stack.layers == d.board.layerStack.layers)
        let back = try one.applying([.profileEnabled(profile(one, 1), layer: layer(one, "IN1"), true)])
        #expect(back.constraintStreams.isEmpty)
        #expect(try back.preservingData() == source)

        // The whole profile, then back.
        let all = try d.applying([.profileEnabled(profile(d, 1), layer: nil, false)])
        let allData = try all.preservingData(), allKeys = try keys(allData)
        #expect(allKeys["V9_TRACEIMPEDANCE1_ENABLED"] == "FALSE" && allKeys["V9_TRACEIMPEDANCE2_ENABLED"] == "FALSE" && allKeys["V9_TRACEIMPEDANCE0_ENABLED"] == "TRUE")
        #expect(try inflated(allData).contains("Tolerance=\"10%\">\r\n        <TransmissionLines />\r\n      </ImpedanceProfile>"))
        #expect(all.board.layerStack.impedanceProfiles[1].solutions.allSatisfy { $0.enabled == false })
        #expect(try all.applying([.profileEnabled(profile(all, 1), layer: nil, true)]).preservingData() == source)

        // Nothing to change, and a layer the profile has no line on.
        #expect(try d.applying([.profileEnabled(profile(d, 0), layer: nil, true)]).constraintStreams.isEmpty)
        guard case .refused = refusal(d, .profileEnabled(try profile(d, 0), layer: try layer(d, "IN1"), false)) else { Issue.record("a layer without a line accepted"); return }
    }

    /// A board without stack XML changes only V9; a line the opened file saved disabled is added to the XML as
    /// `PcbDocument.transmissionLine` builds one, with Altium's empty `ElectricParameters`.
    @Test func profileEnabledWithoutXMLOrSourceLine() async throws {
        let bare = try await document { $0.replace(#/\|V9_STACKCUSTOMDATA=[^|\r]*/#, with: "") }
        let off = try bare.applying([.profileEnabled(profile(bare, 0), layer: nil, false)])
        let before = try keys(bare.preservingData()), after = try keys(off.preservingData())
        #expect(after.filter { before[$0.key] != $0.value }.keys.sorted() == ["V9_TRACEIMPEDANCE0_ENABLED"] && after["V9_STACKCUSTOMDATA"] == nil)

        let in1 = Self.bare(Self.guid(5)), s = Self.bare(Self.substack)
        let sourceLine = "          <TransmissionLine LayerId=\"\(in1)\" StackId=\"\(s)\" IsDifferential=\"True\" TraceWidth=\"4mil\" TraceGap=\"6mil\" />\r\n"
        #expect(Self.xml.contains(sourceLine))
        let withoutLine = try Self.packed(Self.xml.replacingOccurrences(of: sourceLine, with: ""))
        let saved = try await document { t in
            t = t.replacingOccurrences(of: "|V9_TRACEIMPEDANCE2_ENABLED=TRUE", with: "|V9_TRACEIMPEDANCE2_ENABLED=FALSE")
            t.replace(#/\|V9_STACKCUSTOMDATA=[^|\r]*/#, with: "|V9_STACKCUSTOMDATA=\(withoutLine)")
        }
        #expect(saved.board.layerStack.impedanceProfiles[1].solutions[1].enabled == false)
        let on = try saved.applying([.profileEnabled(profile(saved, 1), layer: layer(saved, "IN1"), true)])
        let (data, reopened) = try await self.saved(on)
        #expect(try inflated(data).contains("\" />\r\n          <TransmissionLine LayerId=\"\(in1)\" StackId=\"\(s)\" IsDifferential=\"True\" CalcMode=\"TraceWidth\" TraceWidth=\"0.1016mm\" TraceGap=\"6mil\" ImpedanceError=\"0.026591%\" UseSolderMask=\"False\">\r\n            <ElectricParameters />\r\n          </TransmissionLine>\r\n        </TransmissionLines>"))
        #expect(try keys(data)["V9_TRACEIMPEDANCE2_ENABLED"] == "TRUE")
        #expect(reopened.board.layerStack.impedanceProfiles[1].solutions.map(\.enabled) == [true, true] && reopened.board.layerStack.issues.isEmpty)
        let back = try on.applying([.profileEnabled(profile(on, 1), layer: layer(on, "IN1"), false)])
        #expect(back.constraintStreams.isEmpty)
    }

    @Test func unsafeEditsAreRefused() async throws {
        let d = try await document()
        let top = try layer(d, "Top Layer")
        let refused: [(PcbConstraintEdit, String)] = [
            (.layerName(try layer(d, "Top Paste"), "Paste"), "paste rows are not in the XML"),
            (.layerThickness(try layer(d, "Core A"), "21mil"), "two dielectrics between IN1 and Bottom Layer"),
            (.layerMaterial(try layer(d, "Core B"), "FR-5"), "library material"),
            (.layerLossTangent(try layer(d, "Core A"), "0.02"), "no DIELLOSSTANGENT"),
            (.layerMaterial(top, "Copper"), "copper has no material"),
            (.layerThickness(try layer(d, "Top Overlay"), "1mil"), "overlay has no thickness"),
        ]
        for (edit, reason) in refused {
            guard case .refused = refusal(d, edit) else { Issue.record("\(reason): \(edit) accepted"); continue }
        }
        for (edit, reason) in [(PcbConstraintEdit.layerName(top, "mechanical 1"), "name of another layer"), (.layerName(top, "IN1"), "stack name"),
                               (.layerName(top, " Top"), "spaces"), (.layerName(top, "Töp"), "non-ASCII"), (.layerThickness(top, "1.4"), "no unit"),
                               (.layerThickness(top, "0mil"), "zero"), (.layerDielectricConstant(try layer(d, "Dielectric 1"), "0.5"), "Dk below 1"),
                               (.layerDielectricConstant(try layer(d, "Dielectric 1"), "3.4812"), "too many decimals")] {
            guard case .invalidValue = refusal(d, edit) else { Issue.record("\(reason): \(edit) accepted"); continue }
        }
        let stale = LayerRef(guid: top.guid, layerID: top.layerID, name: "Old name")
        #expect(refusal(d, .layerName(stale, "X")) == .staleLayer(stale))
        let moved = LayerRef(guid: Self.guid(77), layerID: top.layerID, name: top.name)
        #expect(refusal(d, .layerThickness(moved, "1mil")) == .staleLayer(moved))
        let gone = ProfileRef(index: 0, id: Self.p1, name: "50R")
        #expect(refusal(d, .profileTarget(gone, "40")) == .staleProfile(gone))
        // A later refusal applies nothing.
        #expect(throws: PcbConstraintEditError.self) { try d.applying([.layerName(top, "A"), .layerName(stale, "B")]) }
        // A direct stack change is not saved.
        var direct = d
        direct.board.layerStack.layers[3].name = "X"
        #expect(throws: PcbWriteError.self) { try direct.preservingData() }
        var mixed = try d.applying([.layerName(top, "Signal Top")])
        mixed.board.layerStack.layers[4].dielectricConstant = 9
        #expect(throws: PcbWriteError.self) { try mixed.preservingData() }
    }

    /// What `applying([edit])` throws for each edit alone, described (nil: it applies): `refusals` must answer the same.
    private func applied(_ d: PcbDocument, _ edits: [PcbConstraintEdit]) -> [String?] {
        edits.map { edit in do { _ = try d.applying([edit]); return nil } catch { return String(describing: error) } }
    }

    /// `refusals` decodes Board6 once and answers as `applying` edit by edit: unchanged names (the Layer Stack tab's probe),
    /// renames and profile targets (Rules6 follow-ups), thicknesses, a stale row, on boards the writer accepts or refuses.
    @Test func refusalsMatchApplyingEachEdit() async throws {
        var moving = try await document()
        moving.dependentStreams["Components6/Data"] = Data()
        let boards = [try await document(), try await document { $0 += "|V9_SUBSTACK1_ID=\(Self.guid(97))|V9_SUBSTACK1_NAME=Flex" },
                      try await document { $0 += "|LAYER_V8_3NAME=Top Layer" }, moving,
                      try await PcbDocument(data: Data(TestCFB([("Board6/Data", Self.block("|LAYER1NAME=Top Layer"))]).bytes))]
        var refused = 0, accepted = 0
        for d in boards {
            let refs = d.board.layerStack.layers.compactMap(LayerRef.init)
            let edits = refs.flatMap { [PcbConstraintEdit.layerName($0, $0.name), .layerName($0, $0.name + " X"), .layerThickness($0, "1mil")] }
                + d.board.layerStack.impedanceProfiles.compactMap(ProfileRef.init).map { .profileTarget($0, "55") }
                + [.layerName(LayerRef(guid: Self.guid(3), layerID: 0x0100_0001, name: "Old name"), "X")]
            let expected = applied(d, edits)
            #expect(d.refusals(edits).map { $0.map { String(describing: $0) } } == expected)
            refused += expected.count { $0 != nil }; accepted += expected.count { $0 == nil }
        }
        #expect(refused > 5 && accepted > 5)
    }

    @Test func boardsOutsideTheEvidenceAreRefused() async throws {
        func refused(_ change: @escaping (inout String) -> Void, _ edit: (PcbDocument) throws -> PcbConstraintEdit, _ reason: String) async throws {
            let d = try await document(change)
            guard case .refused = refusal(d, try edit(d)) else { Issue.record("\(reason) accepted"); return }
        }
        let name = { (d: PcbDocument) in PcbConstraintEdit.layerName(try self.layer(d, "Top Layer"), "Signal Top") }
        try await refused({ $0 += "|V9_SUBSTACK1_ID=\(Self.guid(97))|V9_SUBSTACK1_NAME=Flex" }, name, "two substacks")
        try await refused({ $0 += "|LAYER_V8_3NAME=Top Layer" }, name, "a duplicated key")
        try await refused({ $0 = $0.replacingOccurrences(of: "|V9_CACHE_LAYER4_NAME=Top Layer", with: "|V9_CACHE_LAYER4_NAME=Top") }, name, "disagreeing names")
        try await refused({ $0 = $0.replacingOccurrences(of: "|LAYER1DIELCONST=4.400", with: "|LAYER1DIELCONST=4.500") },
                          { .layerDielectricConstant(try self.layer($0, "Dielectric 1"), "3.5") }, "disagreeing Dk")
        try await refused({ $0 = $0.replacingOccurrences(of: "|LAYER_V8_4DIELLOSSTANGENT=0.020", with: "") },
                          { .layerLossTangent(try self.layer($0, "Dielectric 1"), "0.03") }, "Df missing from V8")
        // V8-only profiles.
        let v8 = try await document {
            $0 = $0.replacingOccurrences(of: "V9_IMPEDANCEPROFILE", with: "IMPEDANCEPROFILE_V8_").replacingOccurrences(of: "V9_TRACEIMPEDANCE", with: "TRACEIMPEDANCE_V8_")
        }
        guard case .refused = refusal(v8, .profileTarget(.init(index: 0, id: Self.p0, name: "50R"), "55")) else { Issue.record("V8 profile accepted"); return }
        // Boards without V9 rows, and without Board6 rules or stack.
        let bare = try await PcbDocument(data: Data(TestCFB([("Board6/Data", Self.block("|LAYER1NAME=Top Layer"))]).bytes))
        guard case .refused = refusal(bare, .layerName(.init(guid: Self.guid(3), layerID: 0x0100_0001, name: "Top Layer"), "X")) else { Issue.record("no V9 accepted"); return }
        // poly-mirror U2a: a pending component move no longer refuses (PcbMoveStructuralTests.constraintEditsAndABoardShapeSaveWithAComponentMove).
    }

    /// Corpus boards with a V9 stack: every row is renamed and its thickness edited where the evidence allows, saved, reopened
    /// and undone to the source bytes; the refusal reasons are counted.
    @Test func corpusStackEditsRoundTrip() async throws {
        let files = Corpus.files().filter { $0.pathExtension.lowercased() == "pcbdoc" }
        var boards = 0, written = 0, types = 0, reasons: [String: Int] = [:]
        for url in files {
            guard let data = try? Data(contentsOf: url, options: .alwaysMapped), (try? CompoundFile(data: data)) != nil,
                  let d = try? await PcbDocument(data: data), d.board.layerStack.source == "V9_STACK_LAYER" else { continue }
            boards += 1
            // The Layer Stack tab's probe (unchanged names), Board6 decoded once, answers as `applying` row by row.
            let names = d.board.layerStack.layers.compactMap(LayerRef.init).map { PcbConstraintEdit.layerName($0, $0.name) }
            #expect(d.refusals(names).map { $0.map { String(describing: $0) } } == applied(d, names), "\(url.lastPathComponent)")
            var accepted: [PcbConstraintEdit] = []
            for row in d.board.layerStack.layers {
                guard let ref = LayerRef(row) else { continue }
                var edits: [(PcbConstraintEdit, PcbConstraintEdit)] = [(.layerName(ref, row.name + " X"), .layerName(.init(guid: ref.guid, layerID: ref.layerID, name: row.name + " X"), row.name))]
                // The inverse is the XML text when there is one: Board6 mil text is a rounding of it.
                if let ticks = row.thicknessTicks {
                    edits.append((.layerThickness(ref, coordinateText(ticks + 10)),
                                  .layerThickness(ref, d.board.layerStack.xmlLayer(row)?.properties["Thickness"] ?? coordinateText(ticks))))
                }
                if let other = PcbConstraintEdit.dielectricKinds.first(where: { $0 != row.kind }), PcbConstraintEdit.dielectricKinds.contains(row.kind) {
                    edits.append((.layerType(ref, other), .layerType(ref, row.kind)))
                }
                for (edit, inverse) in edits {
                    do {
                        let e = try d.applying([edit])
                        // An edit that broke the symmetry of a locked symmetric stack cleared the lock: no source bytes back.
                        let cleared = d.board.layerStack.symmetricLock && d.board.layerStack.asymmetry() == nil && !e.board.layerStack.symmetricLock
                        #expect(try cleared || e.applying([inverse]).constraintStreams.isEmpty, "\(url.lastPathComponent) \(edit)")
                        accepted.append(edit)
                    } catch let error as PcbConstraintEditError {
                        reasons[String(error.description.replacing(#/[0-9]+/#, with: "#").prefix(90)), default: 0] += 1
                    }
                }
            }
            // Thickness and type edits first: the renames change the names their references check.
            let batch = accepted.filter { if case .layerName = $0 { false } else { true } } + accepted.filter { if case .layerName = $0 { true } else { false } }
            guard !batch.isEmpty else { continue }
            let e = try d.applying(batch)
            let reopened = try await PcbDocument(data: try e.preservingData())
            #expect(reopened.board.layerStack == e.board.layerStack, "\(url.lastPathComponent)")
            types += batch.count { if case .layerType = $0 { true } else { false } }
            written += batch.count
        }
        guard boards > 0 else { try Test.cancel("no binary PcbDoc with a V9 stack under \(Corpus.root.path)") }
        print("corpus stack edits: \(boards) boards, \(written) written (\(types) type changes), undone and reopened; refusals:")
        for (reason, count) in reasons.sorted(by: { $0.value > $1.value }).prefix(15) { print("  \(count) \(reason)") }
        #expect(written > 0)
    }
}

/// U7 Add Profile / Remove Profile on a board: new V9 rows after the saved ones and a new XML profile, the
/// opened bytes back after removing it; a saved profile removed renumbers the rows after it; refusals.
extension PcbStackWriterTests {
    @Test func addAndRemoveProfileWritesV9AndTheXML() async throws {
        let d = try await document(), source = Self.file(try Self.boardText()), old = try keys(source)
        let top = try layer(d, "Top Layer"), in1 = try layer(d, "IN1"), bottom = try layer(d, "Bottom Layer")
        let single = PcbConstraintEdit.addImpedanceProfile(differential: false, target: "60", tolerance: "10",
                                                           lines: [.init(layer: top, top: nil, bottom: in1, width: "10mil", gap: nil)])
        let one = try d.applying([single])
        let (data, reopened) = try await saved(one)
        let k = try keys(data), id = try #require(k["V9_IMPEDANCEPROFILE2_ID"])
        #expect(k["V9_IMPEDANCEPROFILE2_NAME"] == "" && k["V9_IMPEDANCEPROFILE2_DISPLAY_NAME"] == "S60" && k["V9_IMPEDANCEPROFILE2_IMPEDANCE"] == "60.000000"
                && k["V9_IMPEDANCEPROFILE2_ISDIFFPAIR"] == "FALSE" && k["V9_IMPEDANCEPROFILE2_IMPEDANCE_TOLERANCE"] == "10.000000")
        #expect(k["V9_TRACEIMPEDANCE3_PROFILE_ID"] == id && k["V9_TRACEIMPEDANCE3_SUBSTACK_ID"] == Self.substack && k["V9_TRACEIMPEDANCE3_LAYER_V7ID"] == "16777217"
                && k["V9_TRACEIMPEDANCE3_REF_TOP_V7ID"] == "16973824" && k["V9_TRACEIMPEDANCE3_REF_BOT_V7ID"] == "16777218" && k["V9_TRACEIMPEDANCE3_ENABLED"] == "TRUE"
                && k["V9_TRACEIMPEDANCE3_TRACE_WIDTH"] == "10mil" && k["V9_TRACEIMPEDANCE3_SOLDERMASK_THICKNESS_ON_TOP_OF_TRACES"] == "0.4mil"
                && k["V9_TRACEIMPEDANCE3_USESOLDERMASK"] == nil && k["V9_TRACEIMPEDANCE3_CALC_IMPEDANCE"] == nil)
        #expect(old.allSatisfy { k[$0.key] == $0.value || $0.key == "V9_STACKCUSTOMDATA" })
        let xml = try inflated(data), s = Self.bare(Self.substack)
        #expect(xml.contains("      <ImpedanceProfile Id=\"\(Self.bare(id))\" AutoName=\"S60\" Type=\"Single\" Impedance=\"60ohm\" Tolerance=\"10%\">\r\n        <TransmissionLines>\r\n"
                             + "          <TransmissionLine LayerId=\"\(Self.bare(Self.guid(3)))\" StackId=\"\(s)\" TLTypeName=\"Coated Microstrip\" CalcMode=\"TraceWidth\" "
                             + "BottomRefLayerId=\"\(Self.bare(Self.guid(5)))\" TraceWidth=\"0.254mm\" UseSolderMask=\"False\" CoatedHeight1=\"0.4mil\" CoatedHeight2=\"0.4mil\">\r\n"
                             + "            <ElectricParameters />\r\n          </TransmissionLine>\r\n        </TransmissionLines>\r\n      </ImpedanceProfile>\r\n    </ImpedanceProfiles>"), "\(xml)")
        let p = reopened.board.layerStack.impedanceProfiles
        #expect(p.count == 3 && p[2].displayName == "S60" && p[2].targetOhms == 60 && p[2].solutions.map(\.widthTicks) == [100_000] && reopened.board.layerStack.issues.isEmpty)
        // Removing it gives the opened bytes back; a pair on the inner layer (references on both sides) after it.
        #expect(try one.applying([.removeImpedanceProfile(profile(one, 2))]).preservingData() == source)
        let pair = try one.applying([.addImpedanceProfile(differential: true, target: "90", tolerance: "8",
                                                          lines: [.init(layer: in1, top: top, bottom: bottom, width: "4mil", gap: "5mil")])])
        let pk = try keys(pair.preservingData()), px = try inflated(pair.preservingData())
        #expect(pk["V9_IMPEDANCEPROFILE3_DISPLAY_NAME"] == "D90" && pk["V9_TRACEIMPEDANCE4_DIFF_PAIR_GAP"] == "5mil" && pk["V9_TRACEIMPEDANCE4_REF_TOP_V7ID"] == "16777217"
                && pk["V9_TRACEIMPEDANCE4_USESOLDERMASK"] == "FALSE")
        #expect(px.contains("IsDifferential=\"True\" TLTypeName=\"Edge-Coupled Offset Stripline\" CalcMode=\"TraceWidth\" TopRefLayerId=\"\(Self.bare(Self.guid(3)))\" BottomRefLayerId=\"\(Self.bare(Self.guid(8)))\" TraceWidth=\"0.1016mm\" TraceGap=\"5mil\""))
        let undone = try pair.applying([.removeImpedanceProfile(profile(pair, 3)), .removeImpedanceProfile(profile(pair, 2))])
        #expect(try undone.preservingData() == source)

        // A saved profile: the rows after it are renumbered; a profile a rule takes its widths from stays.
        let gone = try d.applying([.removeImpedanceProfile(profile(d, 0))])
        let g = try keys(gone.preservingData())
        #expect(g["V9_IMPEDANCEPROFILE0_ID"] == Self.p1 && g["V9_IMPEDANCEPROFILE1_ID"] == nil && g["V9_TRACEIMPEDANCE0_PROFILE_ID"] == Self.p1
                && g["V9_TRACEIMPEDANCE1_LAYER_V7ID"] == "16777218" && g["V9_TRACEIMPEDANCE2_PROFILE_ID"] == nil)
        #expect(try !inflated(gone.preservingData()).contains(Self.bare(Self.p0)) && gone.board.layerStack.impedanceProfiles.map(\.displayName) == ["D100"])
        #expect("\(try #require(refusal(d, .removeImpedanceProfile(try profile(d, 1)))))".contains("Rule “D100” takes its widths from this impedance profile"))

        // Refusals: an inner layer with one reference, a reference that skips a copper layer, a pair without a gap, a plane-less dielectric.
        func refused(_ lines: [PcbConstraintEdit.NewProfileLine], differential: Bool = false, target: String = "50") -> String {
            refusal(d, .addImpedanceProfile(differential: differential, target: target, tolerance: "10", lines: lines)).map { "\($0)" } ?? "accepted"
        }
        #expect(refused([.init(layer: in1, top: top, bottom: nil, width: "4mil", gap: nil)]).contains("inner layer"))
        #expect(refused([.init(layer: top, top: nil, bottom: bottom, width: "4mil", gap: nil)]).contains("skips a copper layer"))
        #expect(refused([.init(layer: top, top: nil, bottom: in1, width: "4mil", gap: nil)], differential: true).contains("needs a pair gap"))
        #expect(refused([.init(layer: try layer(d, "Dielectric 1"), top: nil, bottom: in1, width: "4mil", gap: nil)]).contains("not a signal layer"))
        #expect(refused([.init(layer: top, top: nil, bottom: in1, width: "4mil", gap: nil)], target: "50.5").contains("whole number"))
        #expect(refused([]).contains("at least one signal layer"))
    }

    /// A board without profiles and stack XML: the rows go after the V9 cache rows (where Altium saves them), removing gives the
    /// opened bytes back.
    @Test func addProfileToABoardWithoutProfiles() async throws {
        func strip(_ t: inout String) {
            t.replace(#/\|V9_(IMPEDANCEPROFILE|TRACEIMPEDANCE)\d+_[A-Z_0-9]+=[^|\r]*/#, with: "")
            t.replace(#/\|V9_STACKCUSTOMDATA=[^|\r]*/#, with: "")
        }
        let bare = try await document(strip)
        var text = try Self.boardText()
        strip(&text)
        #expect(bare.board.layerStack.impedanceProfiles.isEmpty)
        let added = try bare.applying([.addImpedanceProfile(differential: false, target: "50", tolerance: "10",
                                                            lines: [.init(layer: try layer(bare, "Bottom Layer"), top: try layer(bare, "IN1"), bottom: nil, width: "12mil", gap: nil)])])
        let board6 = String(decoding: try #require(try streams(added.preservingData())["Board6/Data"]), as: UTF8.self)
        let cacheEnd = try #require(board6.ranges(of: "|V9_CACHE_LAYER").last).upperBound, profileAt = try #require(board6.range(of: "|V9_IMPEDANCEPROFILE0_ID="))
        #expect(profileAt.lowerBound > cacheEnd && board6.range(of: "|V9_TRACEIMPEDANCE0_REF_TOP_V7ID=16777218")!.lowerBound > profileAt.lowerBound)
        #expect(added.board.layerStack.impedanceProfiles.map(\.displayName) == ["S50"] && added.board.layerStack.impedanceProfiles[0].solutions.count == 1)
        #expect(try added.applying([.removeImpedanceProfile(profile(added, 0))]).preservingData() == Self.file(text))
    }
}
