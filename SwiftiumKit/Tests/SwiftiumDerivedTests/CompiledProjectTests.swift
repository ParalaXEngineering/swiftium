import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import Testing

/// An ASCII SchDoc built record by record; `OWNERINDEX` is a record's position after the sheet record.
struct TestSheet {
    var records = ["|RECORD=31"]
    @discardableResult mutating func add(_ record: String) -> Int { records.append(record); return records.count - 1 }
    /// A part whose pins point right, with their hot spots at the given points (10 mil units).
    mutating func part(_ reference: String, _ uid: String, pins: [(String, Int, Int)], _ fields: String = "") {
        let c = add("|RECORD=1|UNIQUEID=\(uid)" + fields)
        add("|RECORD=34|OWNERINDEX=\(c)|TEXT=\(reference)")
        for (d, x, y) in pins { add("|RECORD=2|OWNERINDEX=\(c)|LOCATION.X=\(x - 10)|LOCATION.Y=\(y)|PINLENGTH=10|DESIGNATOR=\(d)|NAME=P\(d)") }
    }
    mutating func wire(_ points: (Int, Int)..., record: Int = 27) {
        add("|RECORD=\(record)|LOCATIONCOUNT=\(points.count)" + points.enumerated().map { "|X\($0 + 1)=\($1.0)|Y\($0 + 1)=\($1.1)" }.joined())
    }
    /// `document`: the identity a new version of the same sheet keeps (else a new incarnation).
    func schematic(document: DocumentID = DocumentID()) throws -> Schematic {
        let text = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=\(records.count - 1)\n" + records.joined(separator: "\n") + "\n"
        return try SchematicDocument(data: Data(text.utf8), document: document).schematic
    }
    func connectivity(document: DocumentID = DocumentID()) throws -> SheetConnectivity { SheetConnectivity(try schematic(document: document)) }
}

@Test func compiledNetsFollowAltiumConnectionRules() throws {
    var a = TestSheet(), b = TestSheet()
    // T connection: W2 ends on W1's middle without a junction; W3 crosses W1 without one (no connection), W4 with one.
    a.part("R1", "AAAAAAAA", pins: [("1", 110, 100), ("2", 110, 300)])
    a.part("R2", "BBBBBBBB", pins: [("1", 200, 50)])
    a.part("R3", "CCCCCCCC", pins: [("1", 250, 150)])
    a.part("R4", "DDDDDDDD", pins: [("1", 270, 150)])
    a.wire((110, 100), (300, 100))
    a.wire((200, 100), (200, 50))
    a.wire((250, 150), (250, 50))
    a.wire((270, 150), (270, 50))
    a.add("|RECORD=29|LOCATION.X=270|LOCATION.Y=100")
    // A label on the middle of a wire names it; a power port on a pin end joins the global net.
    a.add("|RECORD=25|TEXT=SIG|LOCATION.X=150|LOCATION.Y=100")
    a.add("|RECORD=17|TEXT=GND|LOCATION.X=110|LOCATION.Y=300")
    // Bus D[0..1] with a port; wire labels D0 and D1 are its members.
    a.part("R6", "EEEEEEEE", pins: [("1", 400, 100)])
    a.wire((400, 100), (450, 100))
    a.add("|RECORD=25|TEXT=D0|LOCATION.X=420|LOCATION.Y=100")
    a.wire((500, 200), (600, 200), record: 26)
    a.add("|RECORD=25|TEXT=D[0..1]|LOCATION.X=550|LOCATION.Y=200")
    a.add("|RECORD=18|NAME=D[0..1]|LOCATION.X=600|LOCATION.Y=200|WIDTH=20")

    b.part("R5", "FFFFFFFF", pins: [("1", 100, 100)])
    b.wire((100, 100), (100, 150))
    b.add("|RECORD=17|TEXT=GND|LOCATION.X=100|LOCATION.Y=150")
    b.part("R7", "GGGGGGGG", pins: [("1", 300, 100)])
    b.wire((300, 100), (350, 100))
    b.add("|RECORD=25|TEXT=D0|LOCATION.X=320|LOCATION.Y=100")
    b.wire((400, 200), (480, 200), record: 26)
    b.add("|RECORD=25|TEXT=D[0..1]|LOCATION.X=450|LOCATION.Y=200")
    b.add("|RECORD=18|NAME=D[0..1]|LOCATION.X=380|LOCATION.Y=200|WIDTH=20")

    let project = CompiledProject(sheets: [("A.SchDoc", try a.connectivity()), ("B.SchDoc", try b.connectivity())], options: .init())
    // Ports and no sheet entries: Automatic resolves to Flat (ports global, labels per sheet).
    #expect(project.effectiveScope == .flat)
    func net(_ pin: String) -> CompiledProject.Net? { project.net(ofPin: pin) }
    #expect(net("R1.1")?.name == "SIG" && net("R1.1")?.members.map(\.key) == ["R1.1", "R2.1", "R4.1"])
    #expect(net("R3.1")?.name == "NetR3_1" && net("R3.1")?.members.count == 1)
    #expect(net("R1.2")?.name == "GND" && net("R1.2")?.members.map(\.key) == ["R1.2", "R5.1"])
    #expect(net("R6.1")?.name == "D0" && net("R6.1")?.members.map(\.key) == ["R6.1", "R7.1"])
    #expect(net("R1.1")?.namers.map(\.kind) == [.netLabel])
}

@Test func pinsJoinWithinOneMilAndPowerPinsAndPadListsCompile() throws {
    var a = TestSheet()
    // R1.1 ends 0.787 mil below its wire (joins, Altium: LimeSDR); R2.1 ends 1.575 mil away (does not, NG2092 X1.2).
    a.part("R1", "AAAAAAAA", pins: [("1", 100, 100)])
    a.part("R2", "BBBBBBBB", pins: [("1", 100, 200)])
    a.part("R3", "CCCCCCCC", pins: [("1", 200, 100)])
    a.add("|RECORD=27|LOCATIONCOUNT=2|X1=100|Y1=100|Y1_FRAC=7870|X2=200|Y2=100")
    a.add("|RECORD=27|LOCATIONCOUNT=2|X1=100|Y1=200|Y1_FRAC=15750|X2=200|Y2=200")
    a.add("|RECORD=25|TEXT=SIG|LOCATION.X=150|LOCATION.Y=100")
    a.add("|RECORD=25|TEXT=FAR|LOCATION.X=150|LOCATION.Y=200")
    // A hidden power pin joins the global net of its name; a `2,3` pin is pads 2 and 3.
    let u = a.add("|RECORD=1|UNIQUEID=DDDDDDDD")
    a.add("|RECORD=34|OWNERINDEX=\(u)|TEXT=U1")
    a.add("|RECORD=2|OWNERINDEX=\(u)|LOCATION.X=400|LOCATION.Y=400|PINLENGTH=10|PINCONGLOMERATE=4|ELECTRICAL=7|DESIGNATOR=7|NAME=VCC")
    a.add("|RECORD=2|OWNERINDEX=\(u)|LOCATION.X=390|LOCATION.Y=100|PINLENGTH=10|DESIGNATOR=2,3|NAME=GND")
    a.add("|RECORD=17|TEXT=VCC|LOCATION.X=200|LOCATION.Y=100")
    let project = CompiledProject(sheets: [("A.SchDoc", try a.connectivity())], options: .init())
    #expect(project.net(ofPin: "R1.1")?.name == "SIG" && project.net(ofPin: "R1.1")?.members.map(\.key) == ["R1.1", "R3.1", "U1.7"])
    #expect(project.net(ofPin: "R2.1")?.name == "NetR2_1")
    #expect(project.net(ofPin: "U1.2")?.members.map(\.key) == ["U1.2", "U1.3"])
}

/// A hidden pin touching nothing forms no net (Altium 26.1.1, azure-mt3620 Q4-4 NC); a shown bare pin keeps its one-pin net.
@Test func aLoneHiddenPinFormsNoNet() throws {
    var a = TestSheet()
    a.part("R1", "AAAAAAAA", pins: [("1", 100, 100)])
    let q = a.add("|RECORD=1|UNIQUEID=BBBBBBBB")
    a.add("|RECORD=34|OWNERINDEX=\(q)|TEXT=Q4")
    a.add("|RECORD=2|OWNERINDEX=\(q)|LOCATION.X=300|LOCATION.Y=100|PINLENGTH=10|PINCONGLOMERATE=37|ELECTRICAL=4|DESIGNATOR=4|NAME=NC")
    let project = CompiledProject(sheets: [("A.SchDoc", try a.connectivity())], options: .init())
    #expect(project.net(ofPin: "R1.1")?.name == "NetR1_1")
    #expect(project.net(ofPin: "Q4.4") == nil && project.nets.map(\.name) == ["NetR1_1"])
}

@Test func wireListNumbersAndListsANamedNetWithoutPins() throws {
    var a = TestSheet()
    a.part("R1", "AAAAAAAA", pins: [("1", 100, 100)])
    a.part("R2", "BBBBBBBB", pins: [("1", 200, 100)])
    a.wire((100, 100), (200, 100))
    a.add("|RECORD=25|TEXT=B|LOCATION.X=150|LOCATION.Y=100")
    // A label on a wire that reaches no pin: named net "A" sorts first, so "B" is number 2.
    a.wire((100, 300), (200, 300))
    a.add("|RECORD=25|TEXT=A|LOCATION.X=150|LOCATION.Y=300")
    let list = WireList(CompiledProject(sheets: [("A.SchDoc", try a.connectivity())], options: .init()))
    #expect(list.nets.map(\.name) == ["B", "A"] && list.nets.map(\.number) == [2, 1] && list.nets[1].nodes.isEmpty)
    #expect(list.text.contains("[00001] A\n\n[00002] B\n") == false && list.text.contains("[00001] A\n\n"))
}

@Test func wireListPadsValueAndPinTypeWholeAndPrintsStarForNoComment() throws {
    var a = TestSheet()
    let long = "AMQ-VALUE-COLUMN-0123456789-ABCDEFGHIJKL" // 40 characters
    let r = a.add("|RECORD=1|UNIQUEID=AAAAAAAA")
    a.add("|RECORD=34|OWNERINDEX=\(r)|TEXT=R8")
    a.add("|RECORD=41|OWNERINDEX=\(r)|NAME=Comment|TEXT=\(long)")
    a.add("|RECORD=2|OWNERINDEX=\(r)|LOCATION.X=90|LOCATION.Y=100|PINLENGTH=10|ELECTRICAL=3|DESIGNATOR=1|NAME=ABCDEFGHIJKLMNOPQRST")
    let e = a.add("|RECORD=1|UNIQUEID=BBBBBBBB")
    a.add("|RECORD=34|OWNERINDEX=\(e)|TEXT=R9")
    a.add("|RECORD=41|OWNERINDEX=\(e)|NAME=Comment|TEXT=")
    a.add("|RECORD=2|OWNERINDEX=\(e)|LOCATION.X=190|LOCATION.Y=100|PINLENGTH=10|ELECTRICAL=6|DESIGNATOR=1|NAME=P1")
    a.part("R10", "CCCCCCCC", pins: [("1", 300, 100)]) // no Comment record at all
    a.wire((100, 100), (200, 100), (300, 100))
    let text = WireList(CompiledProject(sheets: [("A.SchDoc", try a.connectivity())], options: .init())).text
    #expect(text.contains(long + "R8             \n")) // value whole, then the 15-column designator
    #expect(text.contains("*" + String(repeating: " ", count: 31) + "R9             \n"))
    #expect(text.contains("*" + String(repeating: " ", count: 31) + "R10            \n"))
    #expect(text.contains("ABCDEFGHIJKLMNO" + "OPEN COLLECTOR" + long + "\n")) // pin name cut at 15, pin type whole, then the value
    #expect(text.contains("P1             " + "OPEN EMITTER" + "*\n"))
}

/// One member sheet of a two-sheet design compiled on its own: only its parts and nodes; the port net is named
/// from its pin and kept with one node; nets listed from 1 up.
@Test func memberSheetWireListKeepsItsPortNetsNamedFromPins() throws {
    var a = TestSheet(), b = TestSheet()
    a.part("R1", "AAAAAAAA", pins: [("1", 100, 100), ("2", 100, 200)])
    a.part("R2", "BBBBBBBB", pins: [("1", 200, 200)])
    a.wire((100, 100), (150, 100)); a.add("|RECORD=18|NAME=SIG|LOCATION.X=150|LOCATION.Y=100|WIDTH=20")
    a.wire((100, 200), (200, 200))
    b.part("R3", "CCCCCCCC", pins: [("1", 100, 100)])
    b.wire((100, 100), (150, 100)); b.add("|RECORD=18|NAME=SIG|LOCATION.X=150|LOCATION.Y=100|WIDTH=20")
    let project = WireList(CompiledProject(sheets: [("A.SchDoc", try a.connectivity()), ("B.SchDoc", try b.connectivity())], options: .init()))
    #expect(project.nets.map(\.name) == ["NetR1_2", "NetR1_1"] && project.nets[1].nodes.count == 2)
    let sheet = WireList(CompiledProject(sheets: [("A.SchDoc", try a.connectivity())], options: .init()), sheet: true)
    #expect(sheet.components.map(\.designator) == ["R1", "R2"])
    #expect(sheet.nets.map(\.name) == ["NetR1_1", "NetR1_2"] && sheet.nets.map(\.number) == [1, 2])
    #expect(sheet.nets[0].nodes.map { "\($0.designator).\($0.pin)" } == ["R1.1"])
    // Without the port a single-pin net still drops.
    #expect(WireList(CompiledProject(sheets: [("B.SchDoc", try b.connectivity())], options: .init())).nets.isEmpty)
}

/// A PcbDoc wire list: PCB net names and pad numbers, no pin names, every pin PASSIVE; single-pad nets numbered and left out.
@Test func pcbWireListUsesPadNets() throws {
    let side = try JSONDecoder().decode(PCBSide.self, from: Data("""
        {"components":[{"designator":"U3","uniqueID":"A","sourceUniqueID":"","comment":"TLV","footprint":"SOT23"},
                       {"designator":"C13","uniqueID":"B","sourceUniqueID":"","comment":"","footprint":"0603"}],
         "nets":[{"name":"FB","pads":["U3.6","C13.1","U3.6"],"classes":[],"layers":[]},{"name":"LONE","pads":["U3.1"],"classes":[],"layers":[]},
                 {"name":"VIN","pads":["U3.4","C13.2"],"classes":[],"layers":[]}],
         "padNet":{}}
        """.utf8))
    let list = WireList(pcb: side)
    #expect(list.components.map(\.designator) == ["C13", "U3"] && list.components[0].comment == "*")
    #expect(list.nets.map(\.name) == ["FB", "VIN"] && list.nets.map(\.number) == [1, 3])
    #expect(list.nets[0].nodes.map { "\($0.designator) \($0.pin) \($0.pinName)|\($0.pinType) \($0.value)" } == ["C13 1 |PASSIVE *", "U3 6 |PASSIVE TLV"])
}

@Test func netlistCheckComparesPartitionsAndReadsWireLists() {
    let other = NetlistCheck.wireList("""
        Wire List

        <<< Component List >>>
        10k                             U1             R0603
        10k                             U2             R0603
        10k                             U3             R0603
        10k                             U4             R0603
        PCB Fiducial                    U5             Fiducial

        <<< Wire List >>>

          NODE  REFERENCE  PIN #   PIN NAME       PIN TYPE    PART VALUE

        [00001] A
                U1         1       1              PASSIVE     10k
                U2         1       1              PASSIVE     10k

        [00002] N1
                U3         1       1              PASSIVE     10k
                U3         2       2              PASSIVE     10k

        [00003] N2
                U4         1       1              PASSIVE     10k
                U5         1       1              PASSIVE     10k
        """)
    #expect(other.components == ["U1", "U2", "U3", "U4", "U5"] && other.nets.count == 3)
    let schematic = NetlistCheck.Netlist(nets: [("a", ["U1.1", "U2.1"]), ("B", ["U1.2"]), ("C", ["U3.1", "U3.2", "U4.1"])],
                                         components: ["U1", "U2", "U3", "U4", "X1"])
    let check = NetlistCheck(schematic: schematic, other: other)
    #expect(check.matched == 1 && check.sameName == 0 && check.caseOnlyNames.map(\.other) == ["A"])
    #expect(check.singlePinNets == ["B"] && check.schematicOnlyComponents == ["X1"] && check.otherOnlyComponents == ["U5"])
    #expect(check.differences.map(\.kind) == ["split"] && check.differences.first?.other.map(\.name) == ["N1", "N2"])
}

@Test func netProbeListsSheetSpansAndResolvesObjects() throws {
    var a = TestSheet(), b = TestSheet()
    a.part("R1", "AAAAAAAA", pins: [("1", 100, 100)])
    a.wire((100, 100), (300, 100))
    a.add("|RECORD=17|TEXT=GND|LOCATION.X=300|LOCATION.Y=100")
    b.part("R2", "BBBBBBBB", pins: [("1", 100, 100)])
    b.add("|RECORD=17|TEXT=GND|LOCATION.X=100|LOCATION.Y=100")
    let sheetA = try a.connectivity()
    let project = CompiledProject(sheets: [("A.SchDoc", sheetA), ("B.SchDoc", try b.connectivity())], options: .init())
    let probe = try #require(project.probe(net: "gnd"))
    #expect(probe.net == "GND" && probe.pins == 2 && probe.sheets == 2 && probe.layers == 0)
    #expect(probe.tiles.map(\.title) == ["A.SchDoc", "B.SchDoc"] && probe.tiles.map(\.members) == [1, 1])
    // Sheet A: pin, wire and power port, framed from the pin end to the port (10 mil is 100,000 units).
    #expect(probe.tiles[0].schematicObjects.count == 3)
    #expect(probe.tiles[0].bounds == BoundingBox(minX: 10_000_000, minY: 10_000_000, maxX: 30_000_000, maxY: 10_000_000))
    let wire = try #require(sheetA.groups.first?.wires.first)
    #expect(project.net(at: wire, sheet: "a.schdoc")?.name == "GND")
    #expect(project.probe(net: "NOPE") == nil)
}

@Test func netHighlightResolvesSheetObjectsAndPcbNetNames() throws {
    var a = TestSheet(), b = TestSheet()
    a.part("R1", "AAAAAAAA", pins: [("1", 100, 100)])
    a.wire((100, 100), (300, 100))
    a.add("|RECORD=17|TEXT=GND|LOCATION.X=300|LOCATION.Y=100")
    b.part("R2", "BBBBBBBB", pins: [("1", 100, 100)])
    b.add("|RECORD=17|TEXT=GND|LOCATION.X=100|LOCATION.Y=100")
    var board = Board()
    let top = PcbLayer(0x01000001)
    _ = board.layers.append(.init(layer: top, name: "L1", stackPosition: 0))
    let pwr = board.nets.append(.init(name: "PWR"))
    _ = board.nets.append(.init(name: "GND")) // PCB-only, unrelated to the schematic GND
    _ = board.tracks.append(.init(header: .init(layer: top, net: pwr), startX: 0, startY: 0, endX: 4000, endY: 0, width: 500))
    var project = CompiledProject(sheets: [("A.SchDoc", try a.connectivity()), ("B.SchDoc", try b.connectivity())], options: .init(), pcb: PCBSide(board: board))
    let probe = try #require(project.probe(net: "GND"))
    #expect(project.objects(ofNet: "gnd", onSheet: "b.schdoc") == Set(probe.tiles[1].schematicObjects))
    #expect(project.objects(ofNet: "GND", onSheet: "A.SchDoc").count == 3 && project.objects(ofNet: "GND", onSheet: "C.SchDoc").isEmpty)
    // PCB names: a PCB-only net resolves case-insensitively; an unmapped compiled net matches nothing on the compiled board and its
    // own name on another board; a mapped one only its PCB net, never an unrelated PCB net of the schematic name.
    #expect(project.netName("pwr") == "PWR" && project.pcbNetNames("pwr") == ["PWR"])
    #expect(project.pcbNetNames("GND").isEmpty && project.pcbNetNames("GND", compiledBoard: false) == ["GND"])
    let gnd = try #require(project.nets.firstIndex { $0.name == "GND" })
    project.nets[gnd].pcbNets = ["PWR"]
    #expect(project.pcbNetNames("gnd") == ["PWR"] && project.pcbNetNames("GND", compiledBoard: false) == ["PWR"])
}

/// Bus members by name (labels D0, D1 under bus label D[0..1]) and harness members through connector entries, probed as one.
@Test func busAndHarnessMembersResolveAndProbeTogether() throws {
    var a = TestSheet()
    a.part("R1", "AAAAAAAA", pins: [("1", 100, 100)])
    a.part("R2", "BBBBBBBB", pins: [("1", 100, 200)])
    a.wire((100, 100), (150, 100)); a.add("|RECORD=25|TEXT=D0|LOCATION.X=120|LOCATION.Y=100")
    a.wire((100, 200), (150, 200)); a.add("|RECORD=25|TEXT=D1|LOCATION.X=120|LOCATION.Y=200")
    a.wire((300, 100), (300, 300), record: 26); a.add("|RECORD=25|TEXT=D[0..1]|LOCATION.X=300|LOCATION.Y=150")
    // Harness connector USB (top-left 500,500, 50 x 50) with right-side entries DP and DN wired to two pins.
    let connector = a.add("|RECORD=215|LOCATION.X=500|LOCATION.Y=500|XSIZE=50|YSIZE=50")
    a.add("|RECORD=217|OWNERINDEX=\(connector)|TEXT=USB")
    a.add("|RECORD=216|OWNERINDEX=\(connector)|SIDE=1|DISTANCEFROMTOP=1|NAME=DP")
    a.add("|RECORD=216|OWNERINDEX=\(connector)|SIDE=1|DISTANCEFROMTOP=2|NAME=DN")
    a.part("R3", "CCCCCCCC", pins: [("1", 600, 490)])
    a.part("R4", "DDDDDDDD", pins: [("1", 600, 480)])
    a.wire((550, 490), (600, 490)); a.wire((550, 480), (600, 480))
    let project = CompiledProject(sheets: [("A.SchDoc", try a.connectivity())], options: .init())
    #expect(project.groups["D[0..1]"]?.map { project.nets[$0].name } == ["D0", "D1"])
    let usb = try #require(project.groups["USB"]?.map { project.nets[$0].name })
    #expect(Set(usb) == Set(["R3.1", "R4.1"].compactMap { project.net(ofPin: $0)?.name }) && usb.count == 2)
    let probe = try #require(project.probe(group: "d[0..1]"))
    #expect(probe.net == "d[0..1]" && probe.members == ["D0", "D1"] && probe.pins == 2 && probe.sheets == 1)
    #expect(Set(probe.tiles[0].schematicObjects).isSuperset(of: Set(["R1.1", "R2.1"].compactMap { project.net(ofPin: $0)?.members.first?.id })))
    #expect(project.probe(group: "NOPE") == nil)
}

/// Cross-select: a part maps to its PCB component by the linked unique ID (or its designator when unlinked), and a PCB
/// component back to every part of it on a sheet.
@Test func crossSelectMapsPartsAndPcbComponents() throws {
    var a = TestSheet(), b = TestSheet()
    for (uid, part) in [("U1A", 1), ("U1B", 2)] {
        let c = a.add("|RECORD=1|UNIQUEID=\(uid)|PARTCOUNT=3|CURRENTPARTID=\(part)")
        a.add("|RECORD=34|OWNERINDEX=\(c)|TEXT=U1")
    }
    b.part("R1", "R1R1R1R1", pins: [])
    var board = Board()
    let top = PcbLayer(0x01000001)
    _ = board.components.append(.init(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "SOIC", uniqueID: "PCBU1", sourceUniqueID: "\\U1A"))
    _ = board.components.append(.init(layer: top, x: 0, y: 0, rotation: 0, designator: "R1", pattern: "0402", uniqueID: "PCBR1", sourceUniqueID: "\\STALE"))
    let project = CompiledProject(sheets: [("A.SchDoc", try a.connectivity()), ("B.SchDoc", try b.connectivity())], options: .init(), pcb: PCBSide(board: board))
    func id(_ designator: String) throws -> SchematicNodeID { try #require(project.components.first { $0.designator == designator }?.id) }
    let u1b = try project.pcbComponent(ofPart: id("U1B"), sheet: "a.schdoc"), r1 = try project.pcbComponent(ofPart: id("R1"), sheet: "B.SchDoc")
    #expect(u1b?.uniqueID == "PCBU1" && u1b?.designator == "U1" && r1?.uniqueID == nil && r1?.designator == "R1")
    #expect(try project.pcbComponent(ofPart: id("R1"), sheet: "A.SchDoc") == nil)
    #expect(try project.parts(ofPCBComponent: "PCBU1", designator: "U1", onSheet: "A.SchDoc") == [id("U1A"), id("U1B")])
    #expect(project.parts(ofPCBComponent: "PCBU1", designator: "U1", onSheet: "B.SchDoc").isEmpty)
    // Unlinked: by designator, case-insensitively.
    #expect(try project.parts(ofPCBComponent: "PCBR1", designator: "r1", onSheet: "B.SchDoc") == [id("R1")])
}

/// Sheet-local nets with one name (D0 and D1 under bus D[0..1] on two sheets, hierarchical scope) stay distinct members, probe
/// together and highlight by identity.
@Test func sameNamedLocalNetsStayDistinctInGroups() throws {
    func sheet(_ uid: String) throws -> SheetConnectivity {
        var s = TestSheet()
        s.part("R1", uid + "1", pins: [("1", 100, 100)]); s.part("R2", uid + "2", pins: [("1", 100, 200)])
        s.wire((100, 100), (150, 100)); s.add("|RECORD=25|TEXT=D0|LOCATION.X=120|LOCATION.Y=100")
        s.wire((100, 200), (150, 200)); s.add("|RECORD=25|TEXT=D1|LOCATION.X=120|LOCATION.Y=200")
        s.wire((300, 100), (300, 300), record: 26); s.add("|RECORD=25|TEXT=D[0..1]|LOCATION.X=300|LOCATION.Y=150")
        return try s.connectivity()
    }
    var options = CompiledProject.Options(); options.scope = .hierarchical
    let project = CompiledProject(sheets: [("A.SchDoc", try sheet("AAAAAAA")), ("B.SchDoc", try sheet("BBBBBBB"))], options: options)
    let members = try #require(project.groups["D[0..1]"])
    #expect(members.count == 4 && members.map { project.nets[$0].name } == ["D0", "D0", "D1", "D1"])
    // The navigator lists them apart, by sheet, each probed by its own key.
    #expect(project.netList.named.map(\.name) == ["D0 · A.SchDoc", "D0 · B.SchDoc", "D1 · A.SchDoc", "D1 · B.SchDoc"])
    #expect(Set(project.netList.named.map(\.key)).count == 4 && project.netList.buses == ["D[0..1]"])
    let probe = try #require(project.probe(group: "D[0..1]"))
    #expect(probe.members.count == 4 && Set(probe.memberKeys).count == 4 && probe.pins == 4)
    // Each key resolves to its own net: B's D0 only on B.
    let keys = probe.memberKeys.filter { $0.hasPrefix("D0") }
    #expect(keys.map { project.netName($0) } == keys)
    let onB = keys.filter { !project.objects(ofNet: $0, onSheet: "B.SchDoc").isEmpty }
    #expect(onB.count == 1 && project.objects(ofNet: onB[0], onSheet: "A.SchDoc").isEmpty)
    // A single-net probe of B's D0 keeps its key (focus highlights that net), titled by its name; so does Option-click on B.
    let single = try #require(project.probe(net: onB[0]))
    #expect(single.net == "D0" && single.key == onB[0])
    let k = try #require(project.nets.indices.first { project.netKey($0) == onB[0] })
    // Its pin (a label can sit on several member nets' spans).
    let pin = try #require(project.nets[k].members.first?.id)
    #expect(project.netKey(at: pin, sheet: "B.SchDoc") == onB[0])
}

/// Components without unique IDs: an empty PCB unique ID is no link, so lookups fall back to designators both ways.
@Test func crossSelectTreatsEmptyUniqueIDsAsAbsent() throws {
    var a = TestSheet()
    a.part("U1", "U1U1U1U1", pins: []); a.part("R1", "R1R1R1R1", pins: [])
    var board = Board()
    let top = PcbLayer(0x01000001)
    _ = board.components.append(.init(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "SOIC", sourceUniqueID: "\\U1U1U1U1"))
    _ = board.components.append(.init(layer: top, x: 0, y: 0, rotation: 0, designator: "R1", pattern: "0402", sourceUniqueID: "\\R1R1R1R1"))
    let project = CompiledProject(sheets: [("A.SchDoc", try a.connectivity())], options: .init(), pcb: PCBSide(board: board))
    let u1 = try #require(project.components.first { $0.designator == "U1" }?.id)
    let key = try #require(project.pcbComponent(ofPart: u1, sheet: "A.SchDoc"))
    #expect(key.uniqueID == nil && key.designator == "U1")
    #expect(project.parts(ofPCBComponent: "", designator: "U1", onSheet: "A.SchDoc") == [u1])
}

/// A variant's Not Fitted parts hide their PCB components' bodies in 3D: linked by unique ID (every part of a multi-part
/// component must be Not Fitted), else by designator; Base hides nothing.
@Test func notFittedPartsHideTheirPCBBodies() throws {
    var a = TestSheet()
    a.part("R1", "R1R1R1R1", pins: []); a.part("R2", "R2R2R2R2", pins: []); a.part("R3", "R3R3R3R3", pins: [])
    var board = Board()
    let top = PcbLayer(0x01000001)
    let r1 = board.components.append(.init(layer: top, x: 0, y: 0, rotation: 0, designator: "R1", pattern: "0402", uniqueID: "P1", sourceUniqueID: "\\R1R1R1R1"))
    let r2 = board.components.append(.init(layer: top, x: 0, y: 0, rotation: 0, designator: "R2", pattern: "0402", uniqueID: "P2", sourceUniqueID: "\\R2R2R2R2"))
    // Unlinked (stale source ID): matched by designator.
    let r3 = board.components.append(.init(layer: top, x: 0, y: 0, rotation: 0, designator: "R3", pattern: "0402", uniqueID: "P3", sourceUniqueID: "\\STALE"))
    let contour = board.contours.append(outline: [.init(x: 0, y: 0), .init(x: 10, y: 0), .init(x: 0, y: 10)])
    for owner in [r1, r2, r2, r3] {
        _ = board.bodies.append(.init(header: .init(layer: PcbLayer(57), component: owner), contours: contour, standoffHeight: 0, overallHeight: 10))
    }
    _ = board.bodies.append(.init(header: .init(layer: PcbLayer(57)), contours: contour, standoffHeight: 0, overallHeight: 10))
    let sheets = [("A.SchDoc", try a.connectivity())]
    let variant = CompiledProject.Variant(name: "Lite", notFitted: ["\\R2R2R2R2", "\\R3R3R3R3"])
    #expect(CompiledProject(sheets: sheets, options: .init(), variant: variant, pcb: PCBSide(board: board)).notFittedBodies(on: board) == [1, 2, 3])
    #expect(CompiledProject(sheets: sheets, options: .init(), pcb: PCBSide(board: board)).notFittedBodies(on: board).isEmpty)
    // Another board of the project (same designators, other unique IDs): matched by designator.
    var other = Board()
    let o2 = other.components.append(.init(layer: top, x: 0, y: 0, rotation: 0, designator: "R2", pattern: "0402", uniqueID: "Q2", sourceUniqueID: "\\R2R2R2R2"))
    let o1 = other.components.append(.init(layer: top, x: 0, y: 0, rotation: 0, designator: "R1", pattern: "0402", uniqueID: "Q1", sourceUniqueID: "\\R1R1R1R1"))
    let c2 = other.contours.append(outline: [.init(x: 0, y: 0), .init(x: 10, y: 0), .init(x: 0, y: 10)])
    for owner in [o1, o2] { _ = other.bodies.append(.init(header: .init(layer: PcbLayer(57), component: owner), contours: c2, standoffHeight: 0, overallHeight: 10)) }
    let lite = CompiledProject(sheets: sheets, options: .init(), variant: variant, pcb: PCBSide(board: board))
    #expect(lite.notFittedBodies(on: other) == [1])
    // Channel copies share a sheet designator only when the project names them alike: Not Fitted only if every one is.
    var b = TestSheet()
    b.part("R2", "R2R2R2R3", pins: [])
    let both = CompiledProject(sheets: sheets + [("B.SchDoc", try b.connectivity())], options: .init(), variant: variant, pcb: PCBSide(board: board))
    #expect(both.notFittedBodies(on: other).isEmpty)
}

/// Channel copies (Urukul's DDS channels): every variant's fitting per copy by unique-ID path, Not Fitted paths that match
/// nothing, the navigator's nets as compiled (channel-suffixed local nets, one global power net, the bus), a bus line's name
/// and a part's pin nets on one copy.
@Test func compiledProjectFitsEveryVariantPerCopyAndListsItsNets() throws {
    var top = TestSheet(), ch = TestSheet()
    for (uid, name) in [("SSSSSSS1", "CH1"), ("SSSSSSS2", "CH2")] {
        let s = top.add("|RECORD=15|UNIQUEID=\(uid)")
        top.add("|RECORD=32|OWNERINDEX=\(s)|TEXT=\(name)"); top.add("|RECORD=33|OWNERINDEX=\(s)|TEXT=Ch.SchDoc")
    }
    top.wire((300, 100), (300, 300), record: 26); top.add("|RECORD=25|TEXT=D[0..1]|LOCATION.X=300|LOCATION.Y=150")
    ch.part("R1", "RRRRRRRR", pins: [("1", 100, 100), ("2", 100, 200)])
    ch.wire((100, 100), (150, 100)); ch.add("|RECORD=25|TEXT=CLK|LOCATION.X=120|LOCATION.Y=100")
    ch.wire((100, 200), (150, 200)); ch.add("|RECORD=17|TEXT=GND|LOCATION.X=150|LOCATION.Y=200")
    var options = CompiledProject.Options(); options.scope = .hierarchical
    let variants = [CompiledProject.Variant(name: "Lite", notFitted: ["\\SSSSSSS2\\RRRRRRRR", "\\ZZZZZZZZ"]), .init(name: "Full", notFitted: [])]
    let topConnectivity = try top.connectivity()
    let project = CompiledProject(sheets: [("Top.SchDoc", topConnectivity), ("Ch.SchDoc", try ch.connectivity())], options: options,
                                  variant: variants[0], variants: variants)
    #expect(project.variants == ["Lite", "Full"] && project.unmatchedNotFitted == [1, 0])
    #expect(project.components.map(\.designator) == ["R1_CH1", "R1_CH2"] && project.components.map(\.fitting) == [[true, true], [false, true]])
    #expect(project.components.map(\.fitted) == [true, false])
    #expect(project.netList.named.map(\.name) == ["CLK_CH1", "CLK_CH2", "D0", "D1"] && project.netList.power.map(\.name) == ["GND"])
    #expect(project.netList.buses == ["D[0..1]"] && project.netList.harnesses.isEmpty)
    let bus = try #require(topConnectivity.groups.first { $0.layer == .bus }?.wires.first)
    #expect(project.group(at: bus, sheet: "Top.SchDoc") == "D[0..1]" && project.group(at: bus, sheet: "Ch.SchDoc") == nil)
    let second = project.components[1]
    let c = try #require(project.component(ofPart: second.id, sheet: "Ch.SchDoc", instance: second.instance))
    #expect(c == 1 && project.component(ofPart: second.id, sheet: "Ch.SchDoc") == 0)
    #expect(project.pins(ofComponent: c).map { "\($0.pad) \($0.name) \($0.net)" } == ["1 P1 CLK_CH2", "2 P2 GND"])
}

/// A pin shared by every part of a multi-part component (OWNERPARTID=-1) is one electrical member, yet each part lists it.
@Test func everyPartOfAMultiPartComponentListsItsSharedPins() throws {
    var a = TestSheet()
    for (part, x) in [(1, 100), (2, 400)] {
        let c = a.add("|RECORD=1|UNIQUEID=U1U1U1U\(part)|PARTCOUNT=3|CURRENTPARTID=\(part)")
        a.add("|RECORD=34|OWNERINDEX=\(c)|TEXT=U1")
        a.add("|RECORD=2|OWNERINDEX=\(c)|OWNERPARTID=\(part)|LOCATION.X=\(x - 10)|LOCATION.Y=100|PINLENGTH=10|DESIGNATOR=\(part)|NAME=IO\(part)")
        a.add("|RECORD=2|OWNERINDEX=\(c)|OWNERPARTID=-1|LOCATION.X=\(x - 10)|LOCATION.Y=200|PINLENGTH=10|DESIGNATOR=7|NAME=VCC")
        a.add("|RECORD=17|TEXT=VCC|LOCATION.X=\(x)|LOCATION.Y=200")
    }
    let project = CompiledProject(sheets: [("A.SchDoc", try a.connectivity())], options: .init())
    #expect(project.net(ofPin: "U1.7")?.members.count == 1)
    let parts = project.components.indices.map { c in project.pins(ofComponent: c).map { "\($0.pad) \($0.net)" } }
    #expect(project.components.map(\.designator) == ["U1A", "U1B"] && parts[0] == ["1 NetU1_1", "7 VCC"] && parts[1] == ["2 NetU1_2", "7 VCC"])
}

/// A net's split plane on an internal plane layer (negative plane: no primitive of its own there) gives it a layer tile with
/// the plane's outline, framed on it; a net only passing through with vias still gets none there.
@Test func planeLayersOfANetGetProbeTiles() throws {
    var board = Board()
    let top = PcbLayer(0x01000001), plane = PcbLayer(0x01010001), bottom = PcbLayer(0x0100FFFF)
    for (i, l) in [top, plane, bottom].enumerated() { _ = board.layers.append(.init(layer: l, name: ["L1", "L2", "L3"][i], stackPosition: i)) }
    let gnd = board.nets.append(.init(name: "GND")), vcc = board.nets.append(.init(name: "VCC"))
    let outline = board.shapeOutlines.append([.init(x: -100_000, y: -100_000), .init(x: 100_000, y: -100_000), .init(x: 100_000, y: 100_000), .init(x: -100_000, y: 100_000)])
    _ = board.polygons.append(.init(layer: plane, net: gnd, name: "", isSplitPlane: true, hatchStyle: "", trackWidth: 0, shelved: false, outline: outline))
    board.tracks.append(Track(header: .init(layer: top, net: gnd), startX: 0, startY: 0, endX: 50_000, endY: 0, width: 1000))
    board.tracks.append(Track(header: .init(layer: top, net: vcc), startX: 0, startY: 30_000, endX: 50_000, endY: 30_000, width: 1000))
    for (x, net) in [(Int64(0), gnd), (30_000, vcc)] {
        board.vias.append(Via(header: .init(layer: PcbLayer(0x0103000F), net: net), x: x, y: 30_000, diameter: 12_000, holeSize: 6_000, startLayer: top, endLayer: bottom))
    }
    let project = CompiledProject(sheets: [], options: .init(), pcb: PCBSide(board: board))
    let probe = try #require(project.probe(net: "GND"))
    #expect(probe.tiles.map(\.title) == ["L1", "L2"])
    let tile = try #require(probe.tiles.last)
    #expect(tile.layer == plane && tile.planes.count == 1 && tile.planes.first?.count == 4 && tile.pcbObjects == [PrimitiveRef(.vias, 0)])
    #expect(tile.bounds == BoundingBox(minX: -100_000, minY: -100_000, maxX: 100_000, maxY: 100_000))
    #expect(try #require(project.probe(net: "VCC")).tiles.map(\.title) == ["L1"])
}

/// A variant's parameter variations (by physical designator) and alternate part (by path) in the compiled parts: values,
/// comment through a varied `=Name`, footprint, library reference and catalog keys of the alternate, every variant's view,
/// and a note that the PCB keeps the placed footprint. Not Fitted wins over an alternate.
@Test func variantsApplyParameterVariationsAndAlternateParts() throws {
    var a = TestSheet()
    for (reference, uid) in [("C1", "CCCCCCC1"), ("C2", "CCCCCCC2"), ("C3", "CCCCCCC3")] {
        let c = a.add("|RECORD=1|UNIQUEID=\(uid)|SOURCELIBRARYNAME=Lib.SchLib|DESIGNITEMID=CAP|LIBREFERENCE=CAP")
        a.add("|RECORD=34|OWNERINDEX=\(c)|TEXT=\(reference)")
        a.add("|RECORD=41|OWNERINDEX=\(c)|NAME=Comment|TEXT==Capacitance"); a.add("|RECORD=41|OWNERINDEX=\(c)|NAME=Capacitance|TEXT=100uF")
    }
    let alternate = CompiledProject.Alternate(comment: "=Capacitance", libraryReference: "", designItemID: "EEH-ZC1H121P", sourceLibrary: "Custom.SchLib",
                                              footprint: "CAP_ELEC_SIZE_G")
    let big = CompiledProject.Variant(name: "Big", notFitted: ["\\CCCCCCC3"], alternates: ["\\CCCCCCC1": alternate, "\\CCCCCCC3": alternate],
                                      parameters: ["C1": ["Capacitance": "120uF"], "C2": ["Capacitance": "47uF", "Voltage": "50V"]])
    let sheets = [("A.SchDoc", try a.connectivity())]
    let project = CompiledProject(sheets: sheets, options: .init(), variant: big, variants: [big])
    let (c1, c2, c3) = (project.components[0], project.components[1], project.components[2])
    #expect(c1.alternate == alternate && c1.comment == "120uF" && c1.footprint == "CAP_ELEC_SIZE_G" && c1.libraryReference == "EEH-ZC1H121P")
    #expect(c1.catalogKeys == ["CUSTOM.SCHLIB\\EEH-ZC1H121P"] && c1.parameters["Capacitance"] == "120uF")
    #expect(c2.alternate == nil && c2.comment == "47uF" && c2.parameters == ["Comment": "47uF", "Capacitance": "47uF", "Voltage": "50V"])
    #expect(c2.catalogKeys == ["LIB.SCHLIB\\CAP"] && !c3.fitted && c3.alternate == nil && c3.alternates == [nil])
    #expect(c1.alternates == [alternate] && c2.parameterVariations == [["Capacitance": "47uF", "Voltage": "50V"]])
    #expect(project.issues.contains { $0.contains("1 alternate parts use another footprint (C1)") })
    // Base is as drawn; the variant's view of each part is still there for the Variants tab.
    let base = CompiledProject(sheets: sheets, options: .init(), variants: [big])
    #expect(base.components[0].comment == "100uF" && base.components[0].alternate == nil && base.components[0].alternates == [alternate] && base.issues.isEmpty)
}

/// `Repeat(M,1,3)` places one copy per index: designators and paths with the index (`$ChannelIndex$Component`: 2R1; PCB
/// path `\SYM\2REPEATS\PART`); a `Repeat(X)` entry on a wire labelled X gives copy r the net Xr, on a bus the member
/// numbered r whatever the label's order (ENC[3..1]), a missing member an issue; a plain entry is shared by every copy. A
/// variant names a copy's part by that path.
@Test func repeatSymbolsPlaceOneCopyPerIndexWithTheirOwnEntryNets() throws {
    var top = TestSheet(), m = TestSheet()
    let symbol = top.add("|RECORD=15|UNIQUEID=REPEATSS|LOCATION.X=100|LOCATION.Y=500|XSIZE=100|YSIZE=100")
    top.add("|RECORD=32|OWNERINDEX=\(symbol)|TEXT=Repeat(M, 1, 3)"); top.add("|RECORD=33|OWNERINDEX=\(symbol)|TEXT=M.SchDoc")
    // Entries on the symbol's left side (x = 100) at 100, 200 and 300 mil from its top (y = 490, 480, 470).
    top.add("|RECORD=16|OWNERINDEX=\(symbol)|DISTANCEFROMTOP=1|NAME=Repeat(PWM)")
    top.add("|RECORD=16|OWNERINDEX=\(symbol)|DISTANCEFROMTOP=2|NAME=Repeat(ENC)")
    top.add("|RECORD=16|OWNERINDEX=\(symbol)|DISTANCEFROMTOP=3|NAME=VBUS")
    top.wire((20, 490), (100, 490)); top.add("|RECORD=25|TEXT=PWM|LOCATION.X=40|LOCATION.Y=490")
    top.wire((20, 480), (100, 480), record: 26); top.add("|RECORD=25|TEXT=ENC[3..1]|LOCATION.X=40|LOCATION.Y=480")
    top.part("R9", "TOPPART1", pins: [("1", 20, 470)]); top.wire((20, 470), (100, 470))
    top.part("J1", "TOPPART2", pins: [("1", 20, 600), ("2", 20, 700)])
    top.wire((20, 600), (60, 600)); top.add("|RECORD=25|TEXT=PWM2|LOCATION.X=40|LOCATION.Y=600")
    top.wire((20, 700), (60, 700)); top.add("|RECORD=25|TEXT=ENC3|LOCATION.X=40|LOCATION.Y=700")
    m.part("R1", "PARTPART", pins: [("1", 100, 100), ("2", 100, 200), ("3", 100, 300)])
    for (y, name) in [(100, "PWM"), (200, "ENC"), (300, "VBUS")] {
        m.wire((100, y), (150, y)); m.add("|RECORD=18|NAME=\(name)|LOCATION.X=150|LOCATION.Y=\(y)|WIDTH=20")
    }
    var options = CompiledProject.Options(); options.scope = .hierarchical; options.channelDesignatorFormat = "$ChannelIndex$Component"
    let project = CompiledProject(sheets: [("Top.SchDoc", try top.connectivity()), ("M.SchDoc", try m.connectivity())], options: options)
    #expect(project.instances.map(\.symbol) == [nil, "M1", "M2", "M3"] && project.instances.map(\.repeatIndex) == [nil, 1, 2, 3])
    #expect(project.instances.map(\.channel) == [nil, 0, 1, 2] && project.instances[2].path == "\\2REPEATSS")
    #expect(project.components.map(\.designator) == ["R9", "J1", "1R1", "2R1", "3R1"] && project.components[3].uniqueIDPath == "\\2REPEATSS\\PARTPART")
    func net(_ pin: String) -> String? { project.net(ofPin: pin)?.name }
    #expect(net("1R1.1") == "PWM1" && net("2R1.1") == "PWM2" && net("3R1.1") == "PWM3")
    #expect(project.net(ofPin: "2R1.1")?.members.map(\.key) == ["2R1.1", "J1.1"])
    #expect(net("1R1.2") == "ENC1" && net("3R1.2") == "ENC3" && project.net(ofPin: "3R1.2")?.members.map(\.key) == ["3R1.2", "J1.2"])
    #expect(project.net(ofPin: "R9.1")?.members.map(\.key) == ["1R1.3", "2R1.3", "3R1.3", "R9.1"] && project.issues.isEmpty)
    // A bus without member 3: copy M3's ENC has no net there, reported.
    var short = top
    short.records = short.records.map { $0.replacingOccurrences(of: "TEXT=ENC[3..1]", with: "TEXT=ENC[1..2]") }
    let partial = CompiledProject(sheets: [("Top.SchDoc", try short.connectivity()), ("M.SchDoc", try m.connectivity())], options: options)
    #expect(partial.net(ofPin: "3R1.2")?.members.map(\.key) == ["3R1.2"] && partial.issues == ["Top.SchDoc: Repeat(ENC) has no member 3 on bus ENC[1..2] for M3"])
    // A variant's path with the copy index parses and fits that copy only; a malformed index is refused.
    func variant(_ path: String) throws -> CompiledProject.Variant {
        let document = try ProjectDocument(data: Data("[Design]\n[ProjectVariant1]\nDescription=V\nVariationCount=1\nVariation1=Designator=2R1|UniqueId=\(path)|Kind=1\n".utf8))
        return CompiledProject.Variant(name: "V", notFitted: try document.variant(named: "V").notFittedPaths)
    }
    let v = try variant("\\2REPEATSS\\PARTPART")
    let fitted = CompiledProject(sheets: [("Top.SchDoc", try top.connectivity()), ("M.SchDoc", try m.connectivity())], options: options, variant: v)
    #expect(fitted.components.map(\.fitted) == [true, true, true, false, true])
    #expect(throws: (any Error).self) { try variant("\\02REPEATS\\PARTPART") }
    #expect(throws: (any Error).self) { try variant("\\2REPEATSS\\2PARTPART") }
}

/// Net keys carry the identity of a sheet object (instance path, sheet, document incarnation and slot, and a namer's member
/// name), never an index or a designator: two flat sheets reusing one part's unique ID keep distinct keys; a key resolves
/// in a later compile to the net holding its object even when its pin was renumbered or another net now shares its name;
/// a key whose object is gone, or whose sheet was read again as another incarnation, resolves to nothing.
@Test func netKeysResolveByObjectIdentity() throws {
    func sheet(_ designator: String, label: String = "D0") -> TestSheet {
        var s = TestSheet()
        s.part(designator, "AAAAAAAA", pins: [("1", 100, 100)]); s.wire((100, 100), (150, 100)); s.add("|RECORD=25|TEXT=\(label)|LOCATION.X=120|LOCATION.Y=100")
        return s
    }
    var options = CompiledProject.Options(); options.scope = .flat
    let both = CompiledProject(sheets: [("A.SchDoc", try sheet("R1").connectivity()), ("B.SchDoc", try sheet("R1").connectivity())], options: options)
    let keys = both.nets.indices.map(both.netKey)
    #expect(both.nets.map(\.name) == ["D0", "D0"] && Set(keys).count == 2 && keys.map { both.netName($0) } == keys)
    #expect(keys.map { both.objects(ofNet: $0, onSheet: "A.SchDoc").isEmpty } == [false, true])
    // A unique D0 on A; then A's R1 renumbered R7 (same incarnation) and a D0 on another sheet that sorts first.
    let a = DocumentID()
    let alone = CompiledProject(sheets: [("A.SchDoc", try sheet("R1").connectivity(document: a))], options: options)
    let key = alone.netKey(0)
    let later = CompiledProject(sheets: [("0.SchDoc", try sheet("R2").connectivity()), ("A.SchDoc", try sheet("R7").connectivity(document: a))], options: options)
    let k = try #require(later.nets.firstIndex { $0.members.map(\.key) == ["R7.1"] })
    #expect(later.netName(key) == later.netKey(k) && later.probe(net: key)?.pins == 1 && later.objects(ofNet: key, onSheet: "0.SchDoc").isEmpty)
    // A bare name resolves by name (the first D0); a key of a removed sheet's net, or of another incarnation, to nothing.
    let gone = CompiledProject(sheets: [("B.SchDoc", try sheet("R1").connectivity(document: a))], options: options)
    let reread = CompiledProject(sheets: [("A.SchDoc", try sheet("R1").connectivity())], options: options)
    #expect(later.netName("D0") != nil && gone.netName(key) == nil && reread.netName(key) == nil)
}

/// Pinless member nets of one harness port or bus label share that object: each key names its member, so every key of every
/// net resolves back to itself.
@Test func pinlessMemberKeysResolveToTheirOwnMember() throws {
    var s = TestSheet()
    s.add("|RECORD=215|LOCATION.X=400|LOCATION.Y=500|XSIZE=40|YSIZE=60")
    let connector = s.records.count - 1
    s.add("|RECORD=217|OWNERINDEX=\(connector)|TEXT=SPI_BUS")
    for (i, entry) in ["MOSI", "MISO", "SCK"].enumerated() { s.add("|RECORD=216|OWNERINDEX=\(connector)|DISTANCEFROMTOP=\(i + 1)|NAME=\(entry)") }
    s.wire((300, 500), (400, 500), record: 218); s.add("|RECORD=18|NAME=SPI|HARNESSTYPE=SPI_BUS|LOCATION.X=250|LOCATION.Y=500|WIDTH=50")
    s.wire((300, 300), (300, 400), record: 26); s.add("|RECORD=25|TEXT=D[0..2]|LOCATION.X=300|LOCATION.Y=350")
    var options = CompiledProject.Options(); options.allowPortNetNames = true
    let project = CompiledProject(sheets: [("A.SchDoc", try s.connectivity())], options: options)
    #expect(Set(project.nets.map(\.name)).isSuperset(of: ["SPI.MOSI", "SPI.MISO", "SPI.SCK", "D0", "D1", "D2"]))
    let keys = project.nets.indices.map(project.netKey)
    #expect(Set(keys).count == keys.count && keys.allSatisfy { project.netName($0) == $0 })
}
/// H5: each simple ERC rule on a small sheet; a no-ERC marker silences its pin.
@Test func simpleERCFindsEachRule() throws {
    var a = TestSheet()
    a.part("R1", "AAAAAAAA", pins: [("1", 100, 100), ("2", 100, 200)])
    a.add("|RECORD=22|LOCATION.X=100|LOCATION.Y=200")
    a.part("R2", "BBBBBBBB", pins: [("1", 300, 100)])
    a.wire((300, 100), (400, 100))
    a.part("R3", "CCCCCCCC", pins: [("1", 100, 300)])
    a.part("R3", "DDDDDDDD", pins: [("1", 200, 300)])
    a.wire((100, 300), (200, 300))
    a.add("|RECORD=25|TEXT=OK|LOCATION.X=150|LOCATION.Y=300")
    a.add("|RECORD=25|TEXT=FLOAT|LOCATION.X=500|LOCATION.Y=500")
    a.add("|RECORD=17|TEXT=VCC|LOCATION.X=600|LOCATION.Y=500")
    a.add("|RECORD=18|NAME=P|LOCATION.X=700|LOCATION.Y=500|WIDTH=20")
    // Type11 off: these untyped (Input) pins would also be floating inputs (ERCDrivingSourceTests covers that).
    var options = CompiledProject.Options(); options.ercErrorLevels["Type59"] = 1; options.ercErrorLevels["Type11"] = 0
    let project = CompiledProject(sheets: [("A.SchDoc", try a.connectivity())], options: options)
    let single = try #require(project.net(ofPin: "R2.1")).name
    #expect(project.violations.map(\.message) == ["Duplicate designator R3", "Duplicate designator R3", "Net label FLOAT touches no wire or pin",
        "Net \(single) has only one pin (R2-1)", "Power port VCC touches no wire or pin", "Unconnected pin R1-1"])
    let pin = try #require(project.violations.last)
    #expect(try a.connectivity(document: pin.id.document).pins.first { $0.id == pin.id }?.designator == "1")
}

/// H5: a marker listing what it suppresses silences only that, an inactive one nothing; a lone junction connects nothing;
/// a single part beside a package's part is a duplicate, as are parts of two library symbols; two parts of one package are not.
@Test func simpleERCReadsMarkerListsJunctionsAndPackages() throws {
    var a = TestSheet()
    a.part("R1", "AAAAAAAA", pins: [("1", 100, 100), ("2", 100, 200), ("3", 100, 300)])
    a.add("|RECORD=22|LOCATION.X=100|LOCATION.Y=100|SUPPRESSALL=F|ERRORKINDSETTOSUPPRESS=\"Nets with no driving source\"")
    a.add("|RECORD=22|LOCATION.X=100|LOCATION.Y=200|SUPPRESSALL=F|CONNECTIONPAIRSTOSUPPRESS=SEU_UNC")
    a.add("|RECORD=22|LOCATION.X=100|LOCATION.Y=300|ISACTIVE=F")
    a.add("|RECORD=25|TEXT=QUIET|LOCATION.X=500|LOCATION.Y=500")
    a.add("|RECORD=22|LOCATION.X=500|LOCATION.Y=500|SUPPRESSALL=F|ERRORKINDSETTOSUPPRESS=\"Floating net labels\"")
    a.add("|RECORD=25|TEXT=J|LOCATION.X=600|LOCATION.Y=600")
    a.add("|RECORD=29|LOCATION.X=600|LOCATION.Y=600")
    a.part("U1", "BBBBBBBB", pins: [])
    a.part("U1", "CCCCCCCC", pins: [], "|PARTCOUNT=3|CURRENTPARTID=1")
    a.part("U2", "DDDDDDDD", pins: [], "|PARTCOUNT=3|CURRENTPARTID=1")
    a.part("U2", "EEEEEEEE", pins: [], "|PARTCOUNT=3|CURRENTPARTID=2")
    a.part("U3", "FFFFFFFF", pins: [], "|PARTCOUNT=3|CURRENTPARTID=1|LIBREFERENCE=Gate")
    a.part("U3", "GGGGGGGG", pins: [], "|PARTCOUNT=3|CURRENTPARTID=2|LIBREFERENCE=OpAmp")
    var options = CompiledProject.Options(); options.ercErrorLevels["Type11"] = 0
    let project = CompiledProject(sheets: [("A.SchDoc", try a.connectivity())], options: options)
    #expect(project.violations.map(\.message) == ["Duplicate designator U1", "Duplicate designator U1A", "Duplicate designator U3A",
                                                   "Duplicate designator U3B", "Net label J touches no wire or pin",
                                                   "Unconnected pin R1-1", "Unconnected pin R1-2", "Unconnected pin R1-3"])
}

/// An asymmetric Unconnected pair reports at the worse level in either direction, as the half matrix shows it.
@Test func unconnectedPinReadsWorseOfAsymmetricPair() throws {
    var a = TestSheet()
    a.part("R1", "AAAAAAAA", pins: [("1", 100, 100)])
    for (row, column) in [(0, 16), (16, 0)] {
        var rows = Array(repeating: Array(repeating: Character("N"), count: 17), count: 17)
        rows[row][column] = "F"
        var options = CompiledProject.Options(); options.ercConnectionMatrix = rows.map { String($0) }
        let found = CompiledProject(sheets: [("A.SchDoc", try a.connectivity())], options: options).violations.filter { $0.message == "Unconnected pin R1-1" }
        #expect(found.map(\.severity) == [.fatal])
    }
}

@Test func repeatExtremeBoundsReportUnsupportedRangeWithoutOverflow() throws {
    var top = TestSheet()
    let symbol = top.add("|RECORD=15|UNIQUEID=REPEATSS")
    top.add("|RECORD=32|OWNERINDEX=\(symbol)|TEXT=Repeat(X,\(Int.min),\(Int.max))")
    top.add("|RECORD=33|OWNERINDEX=\(symbol)|TEXT=Child.SchDoc")
    let project = CompiledProject(sheets: [("Top.SchDoc", try top.connectivity()), ("Child.SchDoc", try TestSheet().connectivity())], options: .init())
    #expect(project.instances.count == 2)
    #expect(project.issues.contains { $0.contains("unsupported Repeat range") })
}

/// Unlinked PCB components (no identity link) match parts by a source name only when exactly one PCB component carries it
/// and an eligible (not yet linked) part has it, else by physical name; names shown stay physical.
@Test func unlinkedFallbackUsesUniqueSourceNamesBothWays() throws {
    var a = TestSheet()
    a.part("R1", "R1R1R1R1", pins: []); a.part("R3", "R3R3R3R3", pins: [])
    let top = PcbLayer(0x01000001)
    func component(_ physical: String, source: String, id: String) -> Component {
        var c = Component(layer: top, x: 0, y: 0, rotation: 0, designator: source, pattern: "0402", uniqueID: id, sourceUniqueID: "\\STALE")
        c.designator = physical
        return c
    }
    // Pasted part: physical R2 kept source R1, the only PCB component with that source.
    var board = Board()
    let pasted = board.components.append(component("R2", source: "R1", id: "PR2"))
    let contour = board.contours.append(outline: [.init(x: 0, y: 0), .init(x: 10, y: 0), .init(x: 0, y: 10)])
    _ = board.bodies.append(.init(header: .init(layer: PcbLayer(57), component: pasted), contours: contour, standoffHeight: 0, overallHeight: 10))
    let sheets = [("A.SchDoc", try a.connectivity())]
    let project = CompiledProject(sheets: sheets, options: .init(), pcb: PCBSide(board: board))
    let r1 = try #require(project.components.first { $0.reference == "R1" }?.id)
    #expect(project.parts(ofPCBComponent: "PR2", designator: "R2", onSheet: "A.SchDoc") == [r1])
    #expect(project.parts(ofPCBComponent: nil, designator: "r2", onSheet: "A.SchDoc") == [r1])
    let key = try #require(project.pcbComponent(ofPart: r1, sheet: "A.SchDoc"))
    #expect(key.uniqueID == nil && key.designator == "R2")
    #expect(project.probe(parts: ["R1"])?.components == ["R1", "R2"] && project.probe(parts: ["R2"])?.components == ["R2"])
    let variant = CompiledProject.Variant(name: "Lite", notFitted: ["\\R1R1R1R1"])
    #expect(CompiledProject(sheets: sheets, options: .init(), variant: variant, pcb: PCBSide(board: board)).notFittedBodies(on: board) == [0])
    // Repeated source name (R1 and pasted R2 both keep R1): only the physical name matches, so R2 stays fitted.
    var repeated = Board()
    let first = repeated.components.append(component("R1", source: "R1", id: "PR1")), second = repeated.components.append(component("R2", source: "R1", id: "PR2"))
    let c2 = repeated.contours.append(outline: [.init(x: 0, y: 0), .init(x: 10, y: 0), .init(x: 0, y: 10)])
    for owner in [first, second] { _ = repeated.bodies.append(.init(header: .init(layer: PcbLayer(57), component: owner), contours: c2, standoffHeight: 0, overallHeight: 10)) }
    let lite = CompiledProject(sheets: sheets, options: .init(), variant: variant, pcb: PCBSide(board: repeated))
    #expect(lite.notFittedBodies(on: repeated) == [0])
    #expect(lite.parts(ofPCBComponent: "PR2", designator: "R2", onSheet: "A.SchDoc").isEmpty)
    #expect(lite.parts(ofPCBComponent: "PR1", designator: "R1", onSheet: "A.SchDoc") == [r1])
    #expect(lite.probe(parts: ["R1"])?.components == ["R1"])
}

/// A selected PCB component with a unique ID is either on the compiled board or on another board: only an ID-less one is
/// looked up on the compiled board by physical name.
@Test func crossSelectFromAnotherBoardDoesNotBorrowTheCompiledBoardsSourceName() throws {
    var a = TestSheet()
    a.part("R1", "R1R1R1R1", pins: []); a.part("R2", "R2R2R2R2", pins: [])
    var board = Board()
    var pasted = Component(layer: PcbLayer(0x01000001), x: 0, y: 0, rotation: 0, designator: "R1", pattern: "0402", uniqueID: "A2", sourceUniqueID: "\\STALE")
    pasted.designator = "R2"
    _ = board.components.append(pasted)
    let project = CompiledProject(sheets: [("A.SchDoc", try a.connectivity())], options: .init(), pcb: PCBSide(board: board))
    func id(_ reference: String) throws -> SchematicNodeID { try #require(project.components.first { $0.reference == reference }?.id) }
    #expect(try project.parts(ofPCBComponent: "A2", designator: "R2", onSheet: "A.SchDoc") == [id("R1")])
    // Second board's R2 (unique ID B2): its physical name, not the compiled board's R2 source name.
    #expect(try project.parts(ofPCBComponent: "B2", designator: "R2", onSheet: "A.SchDoc") == [id("R2")])
    #expect(try project.parts(ofPCBComponent: nil, designator: "R2", onSheet: "A.SchDoc") == [id("R1")])
}

/// Probing schematic parts uses the shared unlinked match: PCB R2 (source R1) belongs to schematic R1, not R2; a name no
/// schematic part has still finds the PCB component by its physical name.
@Test func probeOfSchematicPartsUsesTheUnlinkedMatch() throws {
    var a = TestSheet()
    a.part("R1", "R1R1R1R1", pins: []); a.part("R2", "R2R2R2R2", pins: [])
    var board = Board()
    let top = PcbLayer(0x01000001)
    var pasted = Component(layer: top, x: 0, y: 0, rotation: 0, designator: "R1", pattern: "0402", uniqueID: "A2", sourceUniqueID: "\\STALE")
    pasted.designator = "R2"
    let c = board.components.append(pasted)
    _ = board.components.append(.init(layer: top, x: 0, y: 0, rotation: 0, designator: "X1", pattern: "TP"))
    let contour = board.contours.append(outline: [.init(x: 0, y: 0), .init(x: 10, y: 0), .init(x: 0, y: 10)])
    _ = board.bodies.append(.init(header: .init(layer: PcbLayer(57), component: c), contours: contour, standoffHeight: 0, overallHeight: 10))
    let project = CompiledProject(sheets: [("A.SchDoc", try a.connectivity())], options: .init(), pcb: PCBSide(board: board))
    func boardTiles(_ refs: [String]) -> Int { project.probe(parts: refs)?.tiles.filter { $0.kind == .layer }.map(\.members).reduce(0, +) ?? -1 }
    #expect(boardTiles(["R2"]) == 0 && boardTiles(["R1"]) == 1 && boardTiles(["R1", "R2"]) == 1)
    #expect(project.probe(parts: ["R1", "R2"])?.components == ["R1", "R2"])
    #expect(boardTiles(["X1"]) == 1 && project.probe(parts: ["X1"])?.components == ["X1"])
}

/// Components without native unique IDs (TI FID7, FID8) keep their own inventory entries and pad nets in the PCB netlist.
@Test func pcbNetlistKeepsComponentsWithoutUniqueIDsApart() throws {
    var board = Board()
    let top = PcbLayer(0x01000001)
    let n1 = board.nets.append(.init(name: "N1")), n2 = board.nets.append(.init(name: "N2"))
    let shape = PadShape(shape: 1, sizeX: 10, sizeY: 10)
    for (name, net) in [("FID7", n1), ("FID8", n2)] {
        let c = board.components.append(.init(layer: top, x: 0, y: 0, rotation: 0, designator: name, pattern: "FID"))
        _ = board.pads.append(Pad(header: .init(layer: top, net: net, component: c), designator: "1", x: 0, y: 0,
                                  top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 0))
    }
    let side = PCBSide(board: board)
    #expect(side.padNet.count == 2 && Set(side.padNet.values) == ["N1", "N2"])
    let project = CompiledProject(sheets: [], options: .init(), pcb: side)
    let netlist = try #require(NetlistCheck.pcb(project))
    #expect(netlist.components == ["FID7", "FID8"])
    #expect(Dictionary(uniqueKeysWithValues: netlist.nets.map { ($0.name, $0.pins) }) == ["N1": ["FID7.1"], "N2": ["FID8.1"]])
}
