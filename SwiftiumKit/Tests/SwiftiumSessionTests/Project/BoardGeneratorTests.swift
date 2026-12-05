import AltiumFormats
import Foundation
import SwiftiumModel
import Testing
@testable import SwiftiumSession

@Suite struct BoardGeneratorTests {
    typealias Options = BoardGenerator.Options

    func reopened(_ options: Options) async throws -> PcbDocument {
        let data = try await BoardGenerator.data(options)
        #expect(try await BoardGenerator.data(options) == data)  // fixed ids: reproducible bytes
        return try await PcbDocument(data: data)
    }

    func check(_ options: Options, width: Double, height: Double, radius: Double, holes: [(Double, Double)], diameter: Double,
               copper: [String]) async throws {
        let doc = try await reopened(options), c = BoardGenerator.corner, t = BoardGenerator.ticks
        #expect(doc.problems.isEmpty, "\(doc.problems)")
        let outline = doc.preview3DParameters().outline
        #expect(outline.count == (radius > 0 ? 9 : 5))
        #expect(outline.map(\.x).min() == c && outline.map(\.x).max() == c + t(width))
        #expect(outline.map(\.y).min() == c && outline.map(\.y).max() == c + t(height))
        #expect(outline.filter(\.isArc).map(\.radius) == Array(repeating: t(radius), count: radius > 0 ? 4 : 0))
        let stack = doc.board.layerStack
        #expect(stack.issues.isEmpty, "\(stack.issues)")
        #expect(stack.layers.filter(\.kind.isCopper).map(\.name) == copper)
        #expect(Set(doc.board.rules.rules.map(\.kind)) == ["Clearance", "Width", "HoleSize", "BoardOutlineClearance", "ShortCircuit", "UnRoutedNet", "RoutingLayers",
                                                            "PlaneConnect", "PlaneClearance", "SolderMaskExpansion", "PasteMaskExpansion"])
        let board6 = String(decoding: try #require(doc.source.stream("Board6/Data")).bytes, as: UTF8.self)
        for (layer, kind) in PcbDocument.newBoardMechanicalKinds { #expect(board6.contains("|LAYER\(56 + layer)MECHKIND=\(kind)|")) }
        #expect(board6.contains("|ORIGINX=1000mil|ORIGINY=1000mil|DISPLAYUNIT=\(options.unit == .mil ? 1 : 0)|"))
        // The outline on Mechanical 4 `Board` (as a real board): four edges and, on a rounded board, four corner arcs of the shape's radius.
        let mech4 = PcbLayer(0x0102_0004), board = doc.board
        #expect(board.layers.ids.compactMap { board.layers[$0] }.contains { $0.layer == mech4 && $0.name == "Board" && $0.mechanicalEnabled })
        #expect(board.tracks.ids.compactMap { board.tracks[$0] }.filter { $0.header.layer == mech4 }.count == 4)
        #expect(board.arcs.ids.compactMap { board.arcs[$0] }.filter { $0.header.layer == mech4 }.map(\.radius) == Array(repeating: t(radius), count: radius > 0 ? 4 : 0))
        let pads = doc.board.pads.ids.compactMap { doc.board.pads[$0] }
        #expect(pads.map { [$0.x, $0.y] }.sorted { $0.lexicographicallyPrecedes($1) }
                == holes.map { [c + t($0.0), c + t($0.1)] }.sorted { $0.lexicographicallyPrecedes($1) })
        #expect(pads.allSatisfy { $0.holeSize == t(diameter) && !$0.plated && $0.top.sizeX == t(diameter) })
    }

    @Test func standardsAndCustomReopen() async throws {
        let four = ["Top Layer", "GND", "PWR", "Bottom Layer"]
        for standard in BoardGenerator.Standard.allCases {
            let s = standard.spec
            try await check(Options(standard: standard), width: s.width, height: s.height, radius: s.cornerRadius, holes: s.holes.map { ($0.x, $0.y) },
                            diameter: s.holeDiameter, copper: four)
        }
        // The display unit (Board6 DISPLAYUNIT) is mm unless `unit` says mil; it changes nothing else.
        try await check(Options(width: 100, height: 80, cornerRadius: 2, holeDiameter: 3.2, holeInset: 4, unit: .mil),
                        width: 100, height: 80, radius: 2, holes: [(4, 4), (96, 4), (4, 76), (96, 76)], diameter: 3.2, copper: four)
        try await check(Options(width: 100, height: 80, cornerRadius: 2, holeDiameter: 3.2, holeInset: 4),
                        width: 100, height: 80, radius: 2, holes: [(4, 4), (96, 4), (4, 76), (96, 76)], diameter: 3.2, copper: four)
        let two = try StackupFile.starterProfiles().first { $0.name == "2-layer" }!.file
        try await check(Options(width: 25.4, height: 10, stackup: two), width: 25.4, height: 10, radius: 0, holes: [], diameter: 0,
                        copper: ["Top Layer", "Bottom Layer"])
    }

    /// The starter stores its Df only as `$LSM$LossTangent`; `lossTangent` falls back to it, so the generated board writes it as DIELLOSSTANGENT.
    @Test func starterLossTangentSurvivesGeneration() async throws {
        let four = try StackupFile.starterProfiles().first { $0.name == "4-layer" }!.file
        let expected = four.stack.layers.filter { !$0.kind.isCopper }.compactMap(\.lossTangent)
        #expect(!expected.isEmpty && expected.allSatisfy { $0 > 0 })
        let doc = try await reopened(Options(width: 50, height: 40, stackup: four))
        let got = doc.board.layerStack.layers.filter { !$0.kind.isCopper }.compactMap(\.lossTangent)
        #expect(got == expected)
    }

    /// the `.stackup`'s impedance profiles come with the board as the V9 Board6 keys Altium saves, lines by
    /// the board's own V7 layer ids and substack, and read back equal; a stackup without profiles writes no impedance key.
    @Test func starterImpedanceProfilesSurviveGeneration() async throws {
        let four = try StackupFile.starterProfiles().first { $0.name == "4-layer" }!.file
        let doc = try await reopened(Options(width: 50, height: 40, stackup: four))
        func summary(_ profiles: [PcbLayerStack.ImpedanceProfile]) -> [String] {
            profiles.map { p in
                "\(p.autoAndCustomNames) \(p.targetOhms ?? 0) \(p.tolerancePercent ?? 0) \(p.isDifferential ?? false) " + p.solutions.map {
                    "\($0.layer?.rawValue ?? 0)/\($0.topReference?.rawValue ?? 0)/\($0.bottomReference?.rawValue ?? 0)/\($0.widthTicks ?? 0)/\($0.gapTicks ?? 0)/\($0.useSolderMask ?? true)"
                }.joined(separator: ",")
            }
        }
        let expected = summary(four.stack.impedanceProfiles), got = doc.board.layerStack.impedanceProfiles
        #expect(expected.count == 2 && summary(got) == expected, "\(summary(got))")
        // Altium's own solution of the starter (its `.stackup` results), never made up: V9 impedance, error and delay (ns/in).
        let solved = got.flatMap(\.solutions)
        #expect(solved.allSatisfy { $0.enabled == true } && solved.map(\.widthTicks) == [142_400, 142_400, 125_729, 125_729])
        #expect(solved.map(\.impedance) == [49.994229, 49.994229, 89.998541, 89.998541] && solved.map(\.errorPercent) == [0.011542, 0.011542, 0.001621, 0.001621])
        #expect(solved.map(\.propagationSpeed) == ["0.151531", "0.151531", "0.140963", "0.140963"] && solved.allSatisfy { $0.maskThicknessOnTracesTicks == 3937 })
        // Every line names copper layers of the board's stack and its substack.
        let board6 = String(decoding: try #require(doc.source.stream("Board6/Data")).bytes, as: UTF8.self)
        let copper = Set(doc.board.layerStack.layers.filter(\.kind.isCopper).compactMap(\.layerID))
        #expect(got.flatMap(\.solutions).allSatisfy { s in
            [s.layer, s.topReference, s.bottomReference].compactMap { $0?.rawValue }.allSatisfy(copper.contains) && s.layer != nil })
        let substack = try #require(board6.split(separator: "|").first { $0.hasPrefix("V9_SUBSTACK0_ID=") }).dropFirst("V9_SUBSTACK0_ID=".count)
        #expect(got.flatMap(\.solutions).allSatisfy { $0.substackID == String(substack) })
        // The keys written are among those Altium saves in Board6 (Fastino, oak, Urukul), the identity and geometry ones all there.
        let altiumProfile: Set<String> = ["ID", "NAME", "DISPLAY_NAME", "IMPEDANCE", "ISDIFFPAIR", "ISCOPLANAR", "IMPEDANCE_TOLERANCE"]
        let altiumLine: Set<String> = ["PROFILE_ID", "SUBSTACK_ID", "LAYER_V7ID", "REF_TOP_V7ID", "REF_BOT_V7ID", "ENABLED", "TRACEWIDTH_LOCKED",
                                       "TRACEGAP_LOCKED", "CALC_IMPEDANCE", "IMPEDANCE_ERR", "TRACE_WIDTH", "TRACE_MINWIDTH", "TRACE_MAXWIDTH", "ETCH_FACTOR",
                                       "DIFF_PAIR_GAP", "DIFF_PAIR_MINGAP", "DIFF_PAIR_MAXGAP", "PROPAGATION_SPEED", "USESOLDERMASK",
                                       "SOLDERMASK_THICKNESS_BETWEEN_TRACES", "SOLDERMASK_THICKNESS_ON_TOP_OF_TRACES", "CLEARANCE_TO_PLANE"]
        func fields(_ prefix: String) -> Set<String> {
            Set(board6.split(separator: "|").filter { $0.hasPrefix(prefix) }.map { key in
                String(key.dropFirst(prefix.count).drop { $0.isNumber }.dropFirst().prefix { $0 != "=" })
            })
        }
        #expect(fields("V9_IMPEDANCEPROFILE") == ["ID", "NAME", "DISPLAY_NAME", "IMPEDANCE", "ISDIFFPAIR", "IMPEDANCE_TOLERANCE"])
        let line = fields("V9_TRACEIMPEDANCE")
        #expect(line.isSubset(of: altiumLine) && fields("V9_IMPEDANCEPROFILE").isSubset(of: altiumProfile))
        #expect(line.isSuperset(of: ["PROFILE_ID", "SUBSTACK_ID", "LAYER_V7ID", "REF_TOP_V7ID", "REF_BOT_V7ID", "ENABLED", "TRACE_WIDTH", "DIFF_PAIR_GAP"]), "\(line)")
        #expect(board6.contains("|V9_IMPEDANCEPROFILE0_ID=\(four.stack.impedanceProfiles[0].id!)|V9_IMPEDANCEPROFILE0_NAME=|V9_IMPEDANCEPROFILE0_DISPLAY_NAME=S50|"))
        // Altium's place: after the cache rows, before the V8 master stack.
        let at = try #require(board6.range(of: "|V9_IMPEDANCEPROFILE0_ID=")).lowerBound
        #expect(board6[..<at].contains("|V9_CACHE_LAYER") && board6[at...].contains("|LAYERMASTERSTACK_V8ID=") && !board6[at...].contains("|V9_CACHE_LAYER"))
        // No profiles: no impedance key.
        let two = try StackupFile.starterProfiles().first { $0.name == "2-layer" }!.file
        let plain = String(decoding: try #require(try await reopened(Options(width: 50, height: 40, stackup: two)).source.stream("Board6/Data")).bytes, as: UTF8.self)
        #expect(two.stack.impedanceProfiles.isEmpty && !plain.contains("IMPEDANCE") && !plain.contains("V9_STACKCUSTOMDATA"))
    }

    /// Altium 26.1.1's Layer Stack Manager XML of our 4-layer starter after its update (`-updated.stackupx`, BOM dropped).
    static let altiumStarterXML = #"""
    <StackupDocument SerializerVersion="1.1.0.0" Version="2.1.0.0" Id="d07dbffd-0a27-4d72-ab16-d9a5a79b0306" RevisionId="a894c386-7d2d-4b83-925c-15a1f8c43006" RevisionDate="2026-11-27T15:43:38.9067957Z" xmlns="http://altium.com/ns/LayerStackManager">
      <FeatureSet>
        <Feature Id="c8939e8a-fd0e-4d52-8860-b7a98f452016">Standard Stackup</Feature>
        <Feature Id="e3df2b86-5f1b-49ca-b266-d1ae57f0ba6f">Impedance Calculator</Feature>
      </FeatureSet>
      <TypeExtensions />
      <Stackup Type="Standard" RoughnessType="NoRoughness" RoughnessFactorSR="0um" RoughnessFactorRF="1%" RealisticRatio="True" CopperResistance="17.24nohm" ViaPlatingThickness="0.6mil" AmbientTemperature="20C" TemperatureRise="50C">
        <Stacks>
          <Stack Id="4a7d6c9a-4516-47a3-a449-a94d10e0ae03" Name="Board Layer Stack" TemplateId="c2546980-6883-48d3-b1e7-7fdf4325c5fe">
            <Layers>
              <Layer Id="ef97fc2c-f4bc-499d-8113-6ad2b247b551" TypeId="c7ef040e-8d00-490b-b00c-a7e7823ff174" Name="Top Overlay" IsShared="True">
                <Properties />
              </Layer>
              <Layer Id="3786dcad-72db-4918-a52a-6ca082ab92da" TypeId="7b384237-13d8-4318-8bcb-accd8d9a51e7" Name="Top Solder" IsShared="True">
                <Properties>
                  <Property Name="Thickness" Type="LengthValue">0.01mm</Property>
                  <Property Name="DielectricConstant" Type="String">3.5</Property>
                  <Property Name="Material" Type="String">Solder Resist</Property>
                  <Property Name="LossTangent" Type="String">0.02</Property>
                </Properties>
              </Layer>
              <Layer Id="91d61c71-56be-46e1-a8b7-74930dfae82b" TypeId="f4eccd87-2cfb-4f37-be50-4f3a272b4d01" Name="Top Layer" IsShared="True">
                <Properties>
                  <Property Name="Thickness" Type="LengthValue">0.035mm</Property>
                  <Property Name="ComponentPlacement" Type="Altium.LayerStackManager.LayerSchema.ComponentPlacement, Altium.LayerStackManager.Abstractions, Version=1.0.0.0, Culture=neutral, PublicKeyToken=51600b9dd346ed18">BodyUp</Property>
                  <Property Name="CopperOrientation" Type="Int32">0</Property>
                  <Property Name="Weight" Type="MassValue">28.34952g</Property>
                </Properties>
              </Layer>
              <Layer Id="85baf461-fcb5-4936-a628-845e607c1316" TypeId="1a79611a-039d-4d40-a204-53c26c50f8b5" Name="Dielectric 1" IsShared="True">
                <Properties>
                  <Property Name="Thickness" Type="LengthValue">0.2mm</Property>
                  <Property Name="DielectricConstant" Type="String">4.4</Property>
                  <Property Name="Material" Type="String">FR-4</Property>
                  <Property Name="LossTangent" Type="String">0.02</Property>
                </Properties>
              </Layer>
              <Layer Id="978fc603-13e7-46a2-8174-8e41288b419a" TypeId="f4eccd87-2cfb-4f37-be50-4f3a272b4d01" Name="GND" IsShared="True">
                <Properties>
                  <Property Name="Thickness" Type="LengthValue">0.0175mm</Property>
                  <Property Name="ComponentPlacement" Type="String">0</Property>
                  <Property Name="CopperOrientation" Type="Int32">0</Property>
                  <Property Name="Weight" Type="MassValue">14.17476g</Property>
                </Properties>
              </Layer>
              <Layer Id="b201e869-8dfa-4850-ab16-071d314713ce" TypeId="136c62ef-1fa6-4897-ae71-7e797b632b92" Name="Dielectric 2" IsShared="True">
                <Properties>
                  <Property Name="Thickness" Type="LengthValue">1.1mm</Property>
                  <Property Name="DielectricConstant" Type="String">4.5</Property>
                  <Property Name="Material" Type="String">FR-4</Property>
                  <Property Name="LossTangent" Type="String">0.02</Property>
                </Properties>
              </Layer>
              <Layer Id="f019657f-8375-4564-82cf-d83dbf990f71" TypeId="f4eccd87-2cfb-4f37-be50-4f3a272b4d01" Name="PWR" IsShared="True">
                <Properties>
                  <Property Name="Thickness" Type="LengthValue">0.0175mm</Property>
                  <Property Name="ComponentPlacement" Type="String">0</Property>
                  <Property Name="CopperOrientation" Type="Int32">1</Property>
                  <Property Name="Weight" Type="MassValue">14.17476g</Property>
                </Properties>
              </Layer>
              <Layer Id="a972fef0-6d26-4155-82b6-eae37fed0fb3" TypeId="1a79611a-039d-4d40-a204-53c26c50f8b5" Name="Dielectric 3" IsShared="True">
                <Properties>
                  <Property Name="Thickness" Type="LengthValue">0.2mm</Property>
                  <Property Name="DielectricConstant" Type="String">4.4</Property>
                  <Property Name="Material" Type="String">FR-4</Property>
                  <Property Name="LossTangent" Type="String">0.02</Property>
                </Properties>
              </Layer>
              <Layer Id="5ca32ca1-8904-48e6-98c4-0d5adc544e27" TypeId="f4eccd87-2cfb-4f37-be50-4f3a272b4d01" Name="Bottom Layer" IsShared="True">
                <Properties>
                  <Property Name="Thickness" Type="LengthValue">0.035mm</Property>
                  <Property Name="ComponentPlacement" Type="Altium.LayerStackManager.LayerSchema.ComponentPlacement, Altium.LayerStackManager.Abstractions, Version=1.0.0.0, Culture=neutral, PublicKeyToken=51600b9dd346ed18">BodyDown</Property>
                  <Property Name="CopperOrientation" Type="Int32">1</Property>
                  <Property Name="Weight" Type="MassValue">28.34952g</Property>
                </Properties>
              </Layer>
              <Layer Id="595a1410-2a53-44b3-9554-d72665309782" TypeId="7b384237-13d8-4318-8bcb-accd8d9a51e7" Name="Bottom Solder" IsShared="True">
                <Properties>
                  <Property Name="Thickness" Type="LengthValue">0.01mm</Property>
                  <Property Name="DielectricConstant" Type="String">3.5</Property>
                  <Property Name="Material" Type="String">Solder Resist</Property>
                  <Property Name="LossTangent" Type="String">0.02</Property>
                </Properties>
              </Layer>
              <Layer Id="6c6a6d69-99bf-4881-9d8a-f569556174ac" TypeId="c7ef040e-8d00-490b-b00c-a7e7823ff174" Name="Bottom Overlay" IsShared="True">
                <Properties />
              </Layer>
            </Layers>
            <ViaSpans>
              <ViaSpan Id="a9b03d3a-d835-4d41-a0a7-c42b8884fd24" AutoName="Thru 1:4" Type="ThruVia" StartLayerId="91d61c71-56be-46e1-a8b7-74930dfae82b" StopLayerId="5ca32ca1-8904-48e6-98c4-0d5adc544e27" />
            </ViaSpans>
            <DrillSpans />
          </Stack>
        </Stacks>
        <ImpedanceProfiles>
          <ImpedanceProfile Id="12a0acf0-f1f7-491b-943b-8cf073ca3f37" AutoName="S50" Type="Single" Impedance="50ohm" Tolerance="10%">
            <TransmissionLines>
              <TransmissionLine LayerId="91d61c71-56be-46e1-a8b7-74930dfae82b" StackId="4a7d6c9a-4516-47a3-a449-a94d10e0ae03" TLTypeName="Coated Microstrip" CalcMode="TraceWidth" BottomRefLayerId="978fc603-13e7-46a2-8174-8e41288b419a" TraceWidth="0.3616969921875mm" ImpedanceError="0.011542393063720624%" UseSolderMask="False" CoatedHeight1="0.3937mil" CoatedHeight2="0.3937mil">
                <ElectricParameters Z="49.99422880346814ohm" TP="5.96577527411698ns/m" L="298.262284365338nH/m" C="119.325698685185pF/m" />
              </TransmissionLine>
              <TransmissionLine LayerId="5ca32ca1-8904-48e6-98c4-0d5adc544e27" StackId="4a7d6c9a-4516-47a3-a449-a94d10e0ae03" TLTypeName="Coated Microstrip" CalcMode="TraceWidth" TopRefLayerId="f019657f-8375-4564-82cf-d83dbf990f71" TraceWidth="0.3616969921875mm" ImpedanceError="0.011542393063720624%" UseSolderMask="False" CoatedHeight1="0.3937mil" CoatedHeight2="0.3937mil">
                <ElectricParameters Z="49.99422880346814ohm" TP="5.96577527411698ns/m" L="298.262284365338nH/m" C="119.325698685185pF/m" />
              </TransmissionLine>
            </TransmissionLines>
          </ImpedanceProfile>
          <ImpedanceProfile Id="65540691-9712-4c5b-9df6-cfd2fa29eb90" AutoName="D90" Type="Differential" Impedance="90ohm" Tolerance="10%">
            <TransmissionLines>
              <TransmissionLine LayerId="91d61c71-56be-46e1-a8b7-74930dfae82b" StackId="4a7d6c9a-4516-47a3-a449-a94d10e0ae03" IsDifferential="True" TLTypeName="Edge-Coupled Coated Microstrip" CalcMode="TraceWidth" BottomRefLayerId="978fc603-13e7-46a2-8174-8e41288b419a" TraceWidth="0.319352290039062mm" TraceGap="7.874mil" ImpedanceError="0.0016205832809627434%" UseSolderMask="False" CoatedHeight1="0.3937mil" CoatedHeight2="0.3937mil">
                <ElectricParameters Ze="60.948279615882115ohm" Zo="44.99927073752357ohm" TP="5.5497190066414ns/m" L="499.467682962479nH/m" C="61.6644110374892pF/m" />
              </TransmissionLine>
              <TransmissionLine LayerId="5ca32ca1-8904-48e6-98c4-0d5adc544e27" StackId="4a7d6c9a-4516-47a3-a449-a94d10e0ae03" IsDifferential="True" TLTypeName="Edge-Coupled Coated Microstrip" CalcMode="TraceWidth" TopRefLayerId="f019657f-8375-4564-82cf-d83dbf990f71" TraceWidth="0.319352290039062mm" TraceGap="7.874mil" ImpedanceError="0.0016205832809627434%" UseSolderMask="False" CoatedHeight1="0.3937mil" CoatedHeight2="0.3937mil">
                <ElectricParameters Ze="60.948279615882115ohm" Zo="44.99927073752357ohm" TP="5.5497190066414ns/m" L="499.467682962479nH/m" C="61.6644110374892pF/m" />
              </TransmissionLine>
            </TransmissionLines>
          </ImpedanceProfile>
        </ImpedanceProfiles>
        <Branches>
          <Branch Id="6ff5015b-791f-42f5-8322-fc8006b38aba" Name="Board" Description="">
            <Sections>
              <BranchSection Id="246b3308-472d-49c2-b445-0b3492d507aa" Name="Branch Section-1">
                <Stacks>
                  <BranchSectionStack Id="4ec5c7fe-c948-4fff-a571-4374da21ad70" LayerStackId="4a7d6c9a-4516-47a3-a449-a94d10e0ae03" Description="Board Layer Stack" MaterialUsage="Common" Source="Design" IsLeftIntrusionsLinked="True" IntrusionLeftBottom="0m" IntrusionLeftTop="0m" IsRightIntrusionsLinked="True" IntrusionRightBottom="0m" IntrusionRightTop="0m" />
                </Stacks>
              </BranchSection>
            </Sections>
          </Branch>
        </Branches>
      </Stackup>
    </StackupDocument>
    """#

    /// Unit 9: a board with profiles carries `V9_STACKCUSTOMDATA` (base64 of `78 DA` zlib, `?` then CRLF XML) between the profile keys
    /// and `LAYERMASTERSTACK_V8`, element for element Altium's own XML of the same stack: ids mapped one to one (layer, stack and line
    /// references through the board's V9 GUIDs), every other value text-equal except the listed ones, equal at tick resolution
    /// (lengths) or to 1e-9 (numbers). The board reads it back: structure names, Altium's Z / Zo / Ze / TP, XML layers.
    @Test func starterStackXMLMatchesAltium() async throws {
        let four = try StackupFile.starterProfiles().first { $0.name == "4-layer" }!.file
        let doc = try await reopened(Options(width: 50, height: 40, stackup: four))
        let board6 = String(decoding: try #require(doc.source.stream("Board6/Data")).bytes, as: UTF8.self)
        let keys = board6.split(separator: "|").map { String($0.prefix { $0 != "=" }) }
        let at = try #require(keys.firstIndex(of: "V9_STACKCUSTOMDATA"))
        #expect(keys[at - 1].hasPrefix("V9_TRACEIMPEDANCE") && keys[at + 1] == "LAYERMASTERSTACK_V8ID")
        let value = try #require(board6.split(separator: "|").first { $0.hasPrefix("V9_STACKCUSTOMDATA=") }).dropFirst("V9_STACKCUSTOMDATA=".count)
        let packed = try #require(Data(base64Encoded: String(value)))
        #expect(packed.prefix(2) == Data([0x78, 0xDA]))
        let inflated = try (Data(packed.dropFirst(2).dropLast(4)) as NSData).decompressed(using: .zlib) as Data
        let text = String(decoding: inflated, as: UTF8.self)
        #expect(text.hasPrefix("?<StackupDocument ") && !text.replacingOccurrences(of: "\r\n", with: "").contains("\n"))

        typealias Line = (head: String, attributes: [(String, String)])
        func tokens(_ line: String) -> Line {
            var attributes = line.matches(of: #/([A-Za-z0-9]+)="([^"]*)"/#).map { (String($0.1), String($0.2)) }
            if let t = line.firstMatch(of: #/>([^<]+)<\//#) { attributes.append(("text:" + (attributes.first { $0.0 == "Name" }?.1 ?? ""), String(t.1))) }
            return (line.firstMatch(of: #/^\s*<\/?[A-Za-z]+/#).map { String($0.0) } ?? line, attributes)
        }
        func ticks(_ s: String) -> Double? {
            s.hasSuffix("mm") ? Double(s.dropLast(2)).map { ($0 / 2.54e-6).rounded() } : s.hasSuffix("mil") ? Double(s.dropLast(3)).map { ($0 * 10_000).rounded() } : nil
        }
        func close(_ a: String, _ b: String) -> Bool {
            if let x = ticks(a), let y = ticks(b) { return x == y }
            func unit(_ s: String) -> String { String(s.reversed().prefix { $0.isLetter || $0 == "/" || $0 == "%" }.reversed()) }
            guard unit(a) == unit(b), let x = Double(a.dropLast(unit(a).count)), let y = Double(b.dropLast(unit(b).count)) else { return false }
            return abs(x - y) <= 1e-9 * abs(y)
        }
        let got = text.dropFirst().components(separatedBy: "\r\n"), want = Self.altiumStarterXML.components(separatedBy: "\n")
        #expect(got.count == want.count)
        let references: Set<String> = ["Id", "RevisionId", "TemplateId", "LayerId", "StackId", "TopRefLayerId", "BottomRefLayerId", "StartLayerId", "StopLayerId", "LayerStackId"]
        var ids: [String: String] = [:], differ: [String: Set<String>] = [:]
        for (g, w) in zip(got, want) {
            let a = tokens(g), b = tokens(w)
            #expect(a.head == b.head && a.attributes.map(\.0) == b.attributes.map(\.0), "\(g)\n\(w)")
            for ((name, ours), (_, altium)) in zip(a.attributes, b.attributes) where ours != altium {
                if references.contains(name), altium.wholeMatch(of: #/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/#) != nil {
                    #expect(ids[altium, default: ours] == ours, "\(name) \(altium)")
                    ids[altium] = ours
                    continue
                }
                differ[name, default: []].insert("\(ours) / \(altium)")
                #expect(name == "RevisionDate" || close(ours, altium), "\(name): \(ours) vs \(altium)")
            }
        }
        #expect(Set(ids.values).count == ids.count)
        // Not text-equal: the fixed revision date; the width, from ticks (the `.stackup`'s `0.3616969921875mm` is 142400.39 ticks:
        // `0.361696mm`); TP, read as ps/in and written back in ns/m (`5.549719006641399ns/m` for `5.5497190066414ns/m`).
        #expect(Set(differ.keys) == ["RevisionDate", "TraceWidth", "TP"], "\(differ)")

        // Read back: the same profiles plus the XML's structure names and Altium's results; the XML layers by the V9 GUIDs.
        let stack = doc.board.layerStack, source = four.stack.impedanceProfiles.flatMap(\.solutions)
        #expect(stack.issues.isEmpty, "\(stack.issues)")
        let lines = stack.impedanceProfiles.flatMap(\.solutions)
        #expect(lines.map(\.structureName) == ["Coated Microstrip", "Coated Microstrip", "Edge-Coupled Coated Microstrip", "Edge-Coupled Coated Microstrip"])
        #expect(lines.map(\.z) == source.map(\.z) && lines.map(\.zOdd) == source.map(\.zOdd) && lines.map(\.zEven) == source.map(\.zEven))
        #expect(lines.map(\.z) == [49.99422880346814, 49.99422880346814, nil, nil] && lines.map(\.zOdd) == [nil, nil, 44.99927073752357, 44.99927073752357])
        #expect(zip(lines, source).allSatisfy { a, b in abs((a.delayPsPerInch ?? 0) - (b.delayPsPerInch ?? 1)) <= 1e-9 * (b.delayPsPerInch ?? 1) })
        #expect(stack.xmlLayers.map(\.name) == stack.layers.map(\.name))
        #expect(stack.xmlLayers.map(\.id) == stack.layers.compactMap { $0.guid?.trimmingCharacters(in: CharacterSet(charactersIn: "{}")).lowercased() })
        #expect(stack.xmlLayers.map { $0.properties["Thickness"] ?? "" } == ["", "0.01mm", "0.035mm", "0.2mm", "0.0175mm", "1.1mm", "0.0175mm", "0.2mm", "0.035mm", "0.01mm", ""])
        #expect(stack.xmlLayers.compactMap(\.weight) == ["28.34952g", "14.17476g", "14.17476g", "28.34952g"])
    }

    /// Stack edits on a generated board with XML (the Layer Stack UI's path): an internal plane on the all-signal 4-layer starter
    /// clones the anchor's signal element as a plane (plane TypeId, PullbackDistance from the row, no ComponentPlacement), then a
    /// signal layer; a `.stackup` Dk with 4 decimals saves one text in Board6 and XML, so a later thickness edit goes through; a
    /// `$LSM$Weight` becomes the XML weight. Each edit saves and reopens with no issue.
    @Test func stackEditsOnAGeneratedBoardWithXML() async throws {
        func ref(_ stack: PcbLayerStack, _ name: String) throws -> PcbConstraintEdit.LayerRef {
            let layer = try #require(stack.layers.first { $0.name == name })
            return try #require(PcbConstraintEdit.LayerRef(layer))
        }
        func saved(_ d: PcbDocument) async throws -> PcbDocument {
            let url = FileManager.default.temporaryDirectory.appending(path: "ff-b-stack-\(UUID().uuidString).PcbDoc")
            defer { try? FileManager.default.removeItem(at: url) }
            try await d.savePreserving(to: url)
            let reopened = try await PcbDocument(data: Data(contentsOf: url))
            #expect(reopened.board.layerStack.issues.isEmpty, "\(reopened.board.layerStack.issues)")
            #expect(reopened.board.layerStack.xmlLayers.map(\.name) == reopened.board.layerStack.layers.filter { $0.kind != .paste }.map(\.name))
            return reopened
        }
        let four = try StackupFile.starterProfiles().first { $0.name == "4-layer" }!.file
        var text = four.text
        try text.apply(.layerDielectricConstant(ref(text.stack, "Dielectric 2"), "4.2345"))
        var bytes = String(decoding: text.data, as: UTF8.self)
        let top = try #require(bytes.firstMatch(of: #/\|(LAYER_V8_\d+)NAME=Top Layer\|/#))
        bytes.replaceSubrange(top.range, with: "|\(top.1)NAME=Top Layer|\(top.1)$LSM$Weight=2oz|")
        let doc = try await reopened(Options(width: 50, height: 40, stackup: StackupFile(text: StackupText(data: Data(bytes.utf8)))))
        #expect(doc.board.layerStack.xmlLayers.compactMap(\.weight) == ["56.69905g", "14.17476g", "14.17476g", "28.34952g"])

        let planed = try await saved(doc.applying([.addLayer(of: ref(doc.board.layerStack, "GND"), below: true, plane: true, name: "Plane")]))
        let plane = try #require(planed.board.layerStack.xmlLayers.first { $0.name == "Plane" })
        #expect(plane.properties["PullbackDistance"] == "0.508mm" && plane.properties["ComponentPlacement"] == nil && plane.properties["Thickness"] == "0.035mm")
        #expect(planed.board.layerStack.layers.first { $0.name == "Plane" }?.kind == .plane)
        let signal = try await saved(planed.applying([.addLayer(of: ref(planed.board.layerStack, "Plane"), below: true, plane: false, name: "Inner")]))
        #expect(signal.board.layerStack.layers.filter(\.kind.isCopper).map(\.name) == ["Top Layer", "GND", "Plane", "Inner", "PWR", "Bottom Layer"])

        let thicker = try await saved(signal.applying([.layerThickness(ref(signal.board.layerStack, "Dielectric 2"), "40mil")]))
        let core = try #require(thicker.board.layerStack.layers.first { $0.name == "Dielectric 2" })
        #expect(core.thicknessTicks == 400_000 && abs((core.dielectricConstant ?? 0) - 4.2345) < 0.001)
    }

    /// A board's profile custom name survives extract -> `.stackup` -> generate: automatic and custom name equal the source board's.
    @Test func customProfileNamesSurviveExtractAndGenerate() async throws {
        var stack = try StackupFile.starterProfiles().first { $0.name == "4-layer" }!.file.stack
        stack.impedanceProfiles[0].displayName = "MIPI"  // V8 form: name S50, custom MIPI
        stack.impedanceProfiles[1].displayName = "D90"  // custom equal to the automatic name (Urukul's D100 / 'D100 (D100)')
        let dir = FileManager.default.temporaryDirectory.appending(path: "ff-b-names-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = try await reopened(Options(width: 50, height: 40, stackup: StackupFile(stack: stack)))
        let board = dir.appending(path: "Board.PcbDoc"), out = dir.appending(path: "Board.stackup")
        try await BoardGenerator.data(Options(width: 50, height: 40, stackup: StackupFile(stack: stack))).write(to: board)
        try await StackupFile.write(StackupFile.extract(fromPcbDoc: board), to: out)
        let again = try await reopened(Options(width: 50, height: 40, stackup: StackupFile.read(out)))
        let names = { (d: PcbDocument) in d.board.layerStack.impedanceProfiles.map { [$0.name ?? "", $0.displayName ?? ""] } }
        #expect(names(source) == [["MIPI", "S50 (MIPI)"], ["D90", "D90 (D90)"]], "\(names(source))")
        #expect(names(again) == names(source), "\(names(again))")
    }

    /// Mechanical 7 named `Templates` (as a real board) with connector guides; off with `templatesLayer: false`.
    @Test func templatesLayerHoldsTheGuides() async throws {
        func templates(_ options: Options) async throws -> (named: Bool, tracks: Int, texts: [String]) {
            let board = try await reopened(options).board, layer = PcbLayer(0x0102_0007)
            let named = board.layers.ids.compactMap { board.layers[$0] }.contains { $0.layer == layer && $0.name == "Templates" && $0.mechanicalEnabled }
            return (named, board.tracks.ids.compactMap { board.tracks[$0] }.filter { $0.header.layer == layer }.count,
                    board.texts.ids.compactMap { board.texts[$0] }.filter { $0.header.layer == layer }.map(\.text))
        }
        let custom = try await templates(Options(width: 80, height: 60))
        #expect(custom.named && custom.tracks == 8 && custom.texts == Array(repeating: "Connectors", count: 4))
        let hat = try await templates(Options(standard: .rpiHat))
        #expect(hat.named && hat.tracks == 4 && hat.texts == ["GPIO 40-pin header"])
        let feather = try await templates(Options(standard: .feather))
        #expect(feather.tracks == 8 && feather.texts == ["16-pin header", "12-pin header"])
        let uno = try await templates(Options(standard: .arduinoUno))
        #expect(uno.named && uno.tracks == 0 && uno.texts.isEmpty)
        let off = try await templates(Options(width: 80, height: 60, templatesLayer: false))
        #expect(!off.named && off.tracks == 0 && off.texts.isEmpty)
        // The guides survive a rules import (the preserving save keeps the streams).
        let ruled = try await templates(Options(width: 80, height: 60, rules: [RuleFile.fab(FabProfile.named("eurocircuits-6C", layers: 4))]))
        #expect(ruled.tracks == 8 && ruled.texts.count == 4)
        // The fab's rules replace the defaults of the same name: JLCPCB's 0 mask expansion and 0.3 mm plane clearance, Altium's paste.
        let jlc = try await reopened(Options(width: 80, height: 60, rules: [RuleFile.fab(FabProfile.named("jlcpcb-standard", layers: 4))])).board.rules.rules
        func rule(_ kind: String) -> PcbRules.Rule? { jlc.first { $0.kind == kind } }
        #expect(jlc.count == 17 && Set(jlc.map(\.kind)).count == 17)
        #expect(rule("SolderMaskExpansion")?.native.first { $0.key == "EXPANSION" }?.value == "0mil")
        #expect(rule("PlaneClearance")?.native.first { $0.key == "CLEARANCE" }?.value == "11.811mil")
        #expect(rule("PasteMaskExpansion")?.comment == "JLCPCB Standard (Swiftium fab profile, default value)")
        #expect(BoardGenerator.holePresets.map(\.diameter) == [2.2, 2.7, 3.2, 4.3] && BoardGenerator.defaultInset(diameter: 3.2) == 4.2)
    }

    @Test func refusesNonsense() async throws {
        for bad in [Options(), Options(width: 0, height: 10), Options(width: 10), Options(width: 10, height: 10, cornerRadius: 5.1),
                    Options(width: 10, height: 10, holeDiameter: 2), Options(width: 10, height: 10, holeDiameter: 2, holeInset: 1),
                    Options(width: 10, height: 10, holeDiameter: 3, holeInset: 4), Options(width: 10, height: 10, holeInset: 2),
                    Options(width: 20, height: 20, cornerRadius: 8, holeDiameter: 2, holeInset: 1.5),
                    Options(width: 10, height: 10, standard: .feather), Options(standard: .rpiHat, holeInset: 3),
                    Options(width: 10, height: 10, edgeMargin: -1), Options(width: 1e9, height: 10), Options(width: 10, height: .infinity)] {
            await #expect(throws: CommandError.self) { try await BoardGenerator.data(bad) }
        }
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "Board.PcbDoc")
        try await BoardGenerator.write(Options(standard: .feather), to: url)
        #expect(Array(try await PcbDocument(contentsOf: url).board.pads.ids).count == 4)
        await #expect(throws: CommandError.self) { try await BoardGenerator.write(Options(standard: .feather), to: url) }
        await #expect(throws: CommandError.self) { try await BoardGenerator.write(Options(standard: .feather), to: dir.appending(path: "Board.txt")) }
    }
}

/// U7 Add Profile through the editor: Swiftium's widths at the target (`PcbImpedanceDetail.newProfile`), one transaction, undo
/// restores the generated bytes, a saved add reopens with the profile, Remove Profile is one more step; the generated board's XML
/// gets the new profile and its line.
extension BoardGeneratorTests {
    @Test func addAndRemoveProfileThroughTheEditor() async throws {
        let four = try StackupFile.starterProfiles().first { $0.name == "4-layer" }!.file
        let original = try await BoardGenerator.data(Options(width: 50, height: 40, stackup: four))
        let folder = FileManager.default.temporaryDirectory.appending(path: "u7-profile-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Board.PcbDoc")
        try original.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.pcbEditor(at: file.path)
        let stack = await editor.board().layerStack
        let top = try #require(stack.layers.first { $0.name == "Top Layer" }?.layerID), refs = PcbImpedanceDetail.defaultReferences(stack, layer: top)
        #expect(refs.top == nil && refs.bottom != nil)
        let edit = try PcbImpedanceDetail.newProfile(stack, differential: false, target: 60, gap: nil, lines: [(top, refs.top, refs.bottom)])
        guard case .addImpedanceProfile(false, "60", "10", let lines) = edit, let text = lines.first?.width, text.hasSuffix("mil"), let mil = Decimal(string: String(text.dropLast(3))) else {
            Issue.record("\(edit)"); return
        }
        let width = Int64(truncating: (mil * 10_000) as NSDecimalNumber)
        // Swiftium's estimate at the target: a 60 ohm line is narrower than the starter's 50 ohm one.
        let s50 = try #require(stack.impedanceProfiles.first?.solutions.first?.widthTicks)
        #expect(width > 0 && width < s50)
        _ = try await editor.apply([PcbEdit.constraints([edit])], base: await editor.current.token, label: "Add Profile")
        #expect(await editor.board().layerStack.impedanceProfiles.map { $0.displayName } == ["S50", "D90", "S60"])
        _ = try await editor.undo()
        let copy = folder.appending(path: "Undone.PcbDoc")
        try await editor.save(to: copy)
        #expect(try Data(contentsOf: copy) == original)
        _ = try await editor.redo()
        try await editor.save()
        let reopened = try await PcbDocument(data: try Data(contentsOf: file))
        let p = reopened.board.layerStack.impedanceProfiles
        #expect(p.count == 3 && p[2].solutions.first?.widthTicks == width && reopened.board.layerStack.issues.isEmpty)
        #expect(p[2].solutions.first?.structureName == "Coated Microstrip" && p[2].solutions.first?.maskThicknessOnTracesTicks != nil)
        // Read back as the file says it (coated), the new line meets its target.
        let z = try #require(PcbImpedanceEstimate.estimates(reopened.board.layerStack, opened: nil).first { $0.profile == "S60" }?.impedance)
        #expect(abs(z - 60) <= 6)
        let ref = try #require(PcbConstraintEdit.ProfileRef(await editor.board().layerStack.impedanceProfiles[2]))
        _ = try await editor.apply([PcbEdit.constraints([.removeImpedanceProfile(ref)])], base: await editor.current.token, label: "Remove Profile")
        try await editor.save()
        // The opened board is now the saved one, so its XML is deflated again: the same XML, other compressed bytes.
        func board6(_ data: Data) async throws -> (String, PcbLayerStack) {
            let doc = try await PcbDocument(data: data), bytes = try #require(doc.source.stream("Board6/Data")).bytes
            return (String(decoding: bytes, as: UTF8.self).replacing(#/\|V9_STACKCUSTOMDATA=[^|\r]*/#, with: ""), doc.board.layerStack)
        }
        let (removed, expected) = (try await board6(Data(contentsOf: file)), try await board6(original))
        #expect(removed.0 == expected.0 && removed.1 == expected.1)
        // A new pair is solved as it reads back too.
        let pair = try PcbImpedanceDetail.newProfile(stack, differential: true, target: 100, gap: 78_740, lines: [(top, refs.top, refs.bottom)])
        _ = try await editor.apply([PcbEdit.constraints([pair])], base: await editor.current.token, label: "Add Profile")
        let zd = try #require(PcbImpedanceEstimate.estimates(await editor.board().layerStack, opened: nil).first { $0.profile == "D100" }?.impedance)
        #expect(abs(zd - 100) <= 10)
        await project.close()
    }
}
