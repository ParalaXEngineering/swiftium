import Foundation
import SwiftiumModel
import Testing
@testable import SwiftiumDerived

/// Rank bus joins, the channel letter of net names, label priority across channels and the ERC of bus and harness objects.
struct BusAndChannelNetTests {
    private var options: CompiledProject.Options {
        var options = CompiledProject.Options(); options.scope = .hierarchical; options.channelDesignatorFormat = "$Component$ChannelAlpha"
        return options
    }
    private func symbol(_ sheet: inout TestSheet, _ uid: String, name: String, file: String?, x: Int = 100, y: Int = 500) -> Int {
        let s = sheet.add("|RECORD=15|UNIQUEID=\(uid)|LOCATION.X=\(x)|LOCATION.Y=\(y)|XSIZE=100|YSIZE=100")
        sheet.add("|RECORD=32|OWNERINDEX=\(s)|TEXT=\(name)")
        if let file { sheet.add("|RECORD=33|OWNERINDEX=\(s)|TEXT=\(file)") }
        return s
    }

    /// Top: entry A[0..1] (at 100,490) on a bus with the given labels; J1 pins on wires labelled B2, B3. Child: R1 pins on A0, A1.
    private func bus(_ labels: [String], entry: String = "A[0..1]") throws -> (CompiledProject, SheetConnectivity) {
        var top = TestSheet(), child = TestSheet()
        let s = symbol(&top, "SYMBOLAA", name: "CHILD", file: "C.SchDoc")
        top.add("|RECORD=16|OWNERINDEX=\(s)|DISTANCEFROMTOP=1|NAME=\(entry)")
        top.wire((20, 490), (100, 490), record: 26)
        for (i, label) in labels.enumerated() { top.add("|RECORD=25|TEXT=\(label)|LOCATION.X=\(30 + 10 * i)|LOCATION.Y=490") }
        top.part("J1", "TOPPART1", pins: [("1", 20, 600), ("2", 20, 700)])
        top.wire((20, 600), (60, 600)); top.add("|RECORD=25|TEXT=B2|LOCATION.X=40|LOCATION.Y=600")
        top.wire((20, 700), (60, 700)); top.add("|RECORD=25|TEXT=B3|LOCATION.X=40|LOCATION.Y=700")
        child.part("R1", "PARTPART", pins: [("1", 100, 100), ("2", 100, 200)])
        child.wire((100, 100), (150, 100)); child.add("|RECORD=25|TEXT=A0|LOCATION.X=120|LOCATION.Y=100")
        child.wire((100, 200), (150, 200)); child.add("|RECORD=25|TEXT=A1|LOCATION.X=120|LOCATION.Y=200")
        child.wire((200, 400), (250, 400), record: 26); child.add("|RECORD=18|NAME=\(entry)|LOCATION.X=250|LOCATION.Y=400|WIDTH=20")
        let connectivity = try top.connectivity()
        return (CompiledProject(sheets: [("Top.SchDoc", connectivity), ("C.SchDoc", try child.connectivity())], options: options), connectivity)
    }

    @Test func equalWidthRangesJoinByRank() throws {
        func joined(_ label: String) throws -> [String?] {
            let (project, _) = try bus([label])
            return [project.net(ofPin: "R1.1")?.members.map(\.key).joined(separator: " "), project.net(ofPin: "R1.2")?.members.map(\.key).joined(separator: " ")]
        }
        // An offset range, written in either direction, joins lowest to lowest.
        #expect(try joined("B[2..3]") == ["J1.1 R1.1", "J1.2 R1.2"])
        #expect(try joined("B[3..2]") == ["J1.1 R1.1", "J1.2 R1.2"])
        // Other widths keep their own index: no member of B[2..4] is at 0 or 1.
        #expect(try joined("B[2..4]") == ["R1.1", "R1.2"])
        // Rank ignores the entry's direction too.
        let (reversed, _) = try bus(["B[2..3]"], entry: "A[1..0]")
        #expect(reversed.net(ofPin: "R1.1")?.members.map(\.key) == ["J1.1", "R1.1"])
        // Equal index sets join index to index, whatever the written direction.
        let (same, _) = try bus(["B[1..0]"])
        #expect(same.net(ofPin: "R1.1")?.namers.contains { $0.name == "B0" } == true)
        #expect(same.net(ofPin: "R1.2")?.namers.contains { $0.name == "B1" } == true)
    }

    @Test func aBusLineNameDoesNotDependOnRecordOrder() throws {
        for labels in [["Z[0..1]", "Y[0..1]"], ["Y[0..1]", "Z[0..1]"]] {
            let (project, top) = try bus(labels)
            let line = try #require(top.groups.first { $0.layer == .bus }?.wires.first)
            #expect(project.group(at: line, sheet: "Top.SchDoc") == "Y[0..1]")
        }
    }

    /// Two copies placed ZETA, then ALPHA: designators follow placement, net names the symbols' order.
    @Test func netNamesLetterCopiesBySymbolName() throws {
        var top = TestSheet(), child = TestSheet()
        for (uid, name) in [("SYMBOLAA", "ZETA"), ("SYMBOLBB", "ALPHA")] { _ = symbol(&top, uid, name: name, file: "C.SchDoc") }
        child.part("R1", "PARTPART", pins: [("1", 100, 100), ("2", 100, 200)])
        child.wire((100, 100), (150, 100)); child.add("|RECORD=25|TEXT=CLK|LOCATION.X=120|LOCATION.Y=100")
        let project = CompiledProject(sheets: [("Top.SchDoc", try top.connectivity()), ("C.SchDoc", try child.connectivity())], options: options)
        #expect(project.components.map(\.designator) == ["R1A", "R1B"])
        #expect(project.instances.map(\.channel) == [nil, 0, 1] && project.instances.map(\.netChannel) == [nil, 1, 0])
        #expect(project.net(ofPin: "R1A.1")?.name == "CLKB" && project.net(ofPin: "R1B.1")?.name == "CLKA")
        #expect(project.net(ofPin: "R1A.2")?.name == "NetR1B_2" && project.net(ofPin: "R1B.2")?.name == "NetR1A_2")
    }

    @Test func repeatCopiesKeepTheirOrderForNetNames() throws {
        var top = TestSheet(), child = TestSheet()
        _ = symbol(&top, "SYMBOLAA", name: "Repeat(B, 1, 2)", file: "C.SchDoc")
        _ = symbol(&top, "SYMBOLBB", name: "Repeat(A, 1, 2)", file: "C.SchDoc", y: 300)
        child.part("R1", "PARTPART", pins: [("1", 100, 100)])
        let project = CompiledProject(sheets: [("Top.SchDoc", try top.connectivity()), ("C.SchDoc", try child.connectivity())], options: options)
        #expect(project.instances.map(\.symbol) == [nil, "B1", "B2", "A1", "A2"] && project.instances.map(\.netChannel).allSatisfy { $0 == nil })
    }

    /// Top: copy ONE's entry wired to sheet D's entry, with a root label M2; copy TWO's entry on a root label ZED only.
    @Test func aLabelOnAChildSheetOutsideChannelsBeatsLabelsInside() throws {
        var top = TestSheet(), child = TestSheet(), other = TestSheet()
        let one = symbol(&top, "SYMBOLAA", name: "ONE", file: "C.SchDoc"), two = symbol(&top, "SYMBOLBB", name: "TWO", file: "C.SchDoc", y: 300)
        let d = symbol(&top, "SYMBOLCC", name: "D", file: "D.SchDoc", x: 300)
        top.add("|RECORD=16|OWNERINDEX=\(one)|SIDE=1|DISTANCEFROMTOP=1|NAME=P")
        top.add("|RECORD=16|OWNERINDEX=\(two)|SIDE=1|DISTANCEFROMTOP=1|NAME=P")
        top.add("|RECORD=16|OWNERINDEX=\(d)|DISTANCEFROMTOP=1|NAME=Q")
        top.wire((200, 490), (300, 490)); top.add("|RECORD=25|TEXT=M2|LOCATION.X=250|LOCATION.Y=490")
        top.wire((200, 290), (260, 290)); top.add("|RECORD=25|TEXT=ZED|LOCATION.X=240|LOCATION.Y=290")
        child.part("R1", "PARTPART", pins: [("1", 100, 100)])
        child.wire((100, 100), (150, 100)); child.add("|RECORD=25|TEXT=M0|LOCATION.X=120|LOCATION.Y=100")
        child.add("|RECORD=18|NAME=P|LOCATION.X=150|LOCATION.Y=100|WIDTH=20")
        other.wire((100, 100), (150, 100)); other.add("|RECORD=25|TEXT=M2|LOCATION.X=120|LOCATION.Y=100")
        other.add("|RECORD=18|NAME=Q|LOCATION.X=150|LOCATION.Y=100|WIDTH=20")
        let project = CompiledProject(sheets: [("Top.SchDoc", try top.connectivity()), ("C.SchDoc", try child.connectivity()), ("D.SchDoc", try other.connectivity())], options: options)
        #expect(project.net(ofPin: "R1A.1")?.name == "M2")
        #expect(project.net(ofPin: "R1B.1")?.name == "M0B")
    }

    /// A bus mixing widths joins by plain index, whatever the line's width: B10 and C20 stay apart, C20 and D20 join.
    @Test func aMixedWidthBusJoinsByIndex() throws {
        let (project, _) = try bus(["A[0..1]", "B[10..12]", "C[20..22]", "D[20..21]"])
        let b10 = try #require(project.nets.first { $0.namers.contains { $0.name == "B10" } })
        #expect(!b10.namers.contains { $0.name == "C20" })
        let c20 = try #require(project.nets.first { $0.namers.contains { $0.name == "C20" } })
        #expect(c20.namers.contains { $0.name == "D20" })
    }

    /// Two copies of a parent (ZETA, ALPHA) each place one copy of a leaf: the leaf letters follow the symbol chain from the root.
    @Test func nestedCopiesLetterByTheSymbolChain() throws {
        var top = TestSheet(), mid = TestSheet(), leaf = TestSheet()
        for (uid, name) in [("SYMBOLAA", "ZETA"), ("SYMBOLBB", "ALPHA")] { _ = symbol(&top, uid, name: name, file: "M.SchDoc") }
        _ = symbol(&mid, "SYMBOLCC", name: "S", file: "L.SchDoc")
        leaf.part("R1", "PARTPART", pins: [("1", 100, 100)])
        leaf.wire((100, 100), (150, 100)); leaf.add("|RECORD=25|TEXT=CLK|LOCATION.X=120|LOCATION.Y=100")
        let project = CompiledProject(sheets: [("Top.SchDoc", try top.connectivity()), ("M.SchDoc", try mid.connectivity()), ("L.SchDoc", try leaf.connectivity())], options: options)
        #expect(project.net(ofPin: "R1A.1")?.name == "CLKB" && project.net(ofPin: "R1B.1")?.name == "CLKA")
    }

    /// A scalar port P on a bus plus a lone pin on a wire labelled P: the pin is still alone.
    @Test func aScalarPortOnABusDoesNotExemptALonePin() throws {
        var s = TestSheet()
        s.part("R1", "AAAAAAAA", pins: [("1", 100, 100)])
        s.wire((100, 100), (150, 100)); s.add("|RECORD=25|TEXT=P|LOCATION.X=120|LOCATION.Y=100")
        s.wire((300, 300), (300, 400), record: 26); s.add("|RECORD=25|TEXT=D[0..1]|LOCATION.X=300|LOCATION.Y=350")
        s.add("|RECORD=18|NAME=P|LOCATION.X=300|LOCATION.Y=400|WIDTH=20")
        var levels = options; levels.ercErrorLevels["Type59"] = 2
        let project = CompiledProject(sheets: [("A.SchDoc", try s.connectivity())], options: levels)
        #expect(project.violations.filter { $0.kind == "Nets with only one pin" }.count == 1)
    }

    /// A1[0..1] and A01[0..1] are natural-equal: the line name is the same whatever the record order.
    @Test func aBusLineNameTieBreaksByString() throws {
        for labels in [["A1[0..1]", "A01[0..1]"], ["A01[0..1]", "A1[0..1]"]] {
            let (project, top) = try bus(labels)
            let line = try #require(top.groups.first { $0.layer == .bus }?.wires.first)
            #expect(project.group(at: line, sheet: "Top.SchDoc") == "A01[0..1]")
        }
    }

    @Test func repeatCopiesDoNotStopTheirPeersSorting() throws {
        var top = TestSheet(), child = TestSheet()
        for (uid, name, y) in [("SYMBOLAA", "ZETA", 500), ("SYMBOLBB", "ALPHA", 400), ("SYMBOLCC", "Repeat(R, 1, 2)", 300)] {
            _ = symbol(&top, uid, name: name, file: "C.SchDoc", y: y)
        }
        child.part("R1", "PARTPART", pins: [("1", 100, 100)])
        let project = CompiledProject(sheets: [("Top.SchDoc", try top.connectivity()), ("C.SchDoc", try child.connectivity())], options: options)
        let plain = project.instances.filter { $0.repeatIndex == nil && $0.channel != nil }
        #expect(plain.map(\.symbol) == ["ZETA", "ALPHA"] && plain.map(\.netChannel) == [plain[1].channel, plain[0].channel])
        #expect(project.instances.filter { $0.repeatIndex != nil }.allSatisfy { $0.netChannel == nil })
    }

    /// Copy ONE's R1 is labelled M0 inside the channel; sheet D, outside channels, adds `mark` on the same net.
    private func channelNet(beside mark: String, inside extra: String? = nil) throws -> String? {
        var top = TestSheet(), child = TestSheet(), other = TestSheet()
        let one = symbol(&top, "SYMBOLAA", name: "ONE", file: "C.SchDoc"), two = symbol(&top, "SYMBOLBB", name: "TWO", file: "C.SchDoc", y: 300)
        let d = symbol(&top, "SYMBOLCC", name: "D", file: "D.SchDoc", x: 300)
        top.add("|RECORD=16|OWNERINDEX=\(one)|SIDE=1|DISTANCEFROMTOP=1|NAME=P")
        top.add("|RECORD=16|OWNERINDEX=\(two)|SIDE=1|DISTANCEFROMTOP=1|NAME=P")
        top.add("|RECORD=16|OWNERINDEX=\(d)|DISTANCEFROMTOP=1|NAME=Q")
        top.wire((200, 490), (300, 490))
        child.part("R1", "PARTPART", pins: [("1", 100, 100)])
        child.wire((100, 100), (150, 100)); child.add("|RECORD=25|TEXT=M0|LOCATION.X=120|LOCATION.Y=100")
        child.add("|RECORD=18|NAME=P|LOCATION.X=150|LOCATION.Y=100|WIDTH=20")
        if let extra { child.add(extra) }
        other.wire((100, 100), (150, 100)); other.add(mark)
        other.add("|RECORD=18|NAME=Q|LOCATION.X=150|LOCATION.Y=100|WIDTH=20")
        let project = CompiledProject(sheets: [("Top.SchDoc", try top.connectivity()), ("C.SchDoc", try child.connectivity()), ("D.SchDoc", try other.connectivity())], options: options)
        return project.net(ofPin: "R1A.1")?.name
    }

    @Test func onlyANamingNetLabelOutsideChannelsOverridesChannelLabels() throws {
        #expect(try channelNet(beside: "|RECORD=25|TEXT=ZLABEL|LOCATION.X=120|LOCATION.Y=100") == "ZLABEL")
        #expect(try channelNet(beside: "|RECORD=17|TEXT=ZLINK|ISCROSSSHEETCONNECTOR=T|LOCATION.X=120|LOCATION.Y=100") == "M0A")
        #expect(try channelNet(beside: "|RECORD=25|TEXT=|LOCATION.X=120|LOCATION.Y=100") == "M0A")
    }

    @Test func aCrossSheetConnectorInsideAChannelKeepsItsNameBesideAnOutsideLabel() throws {
        #expect(try channelNet(beside: "|RECORD=25|TEXT=ZLABEL|LOCATION.X=120|LOCATION.Y=100", inside: "|RECORD=17|TEXT=ALINK|ISCROSSSHEETCONNECTOR=T|LOCATION.X=120|LOCATION.Y=100") == "ALINKA")
    }

    /// Output and bidirectional entries on one net, the matrix all Error: wires conflict, buses do not.
    @Test func busEntriesAreNotMatrixEndpointsOfTheirMembers() throws {
        func conflicts(_ out: String, _ both: String, _ label: String, record: Int) throws -> Int {
            var top = TestSheet()
            let a = symbol(&top, "SYMBOLAA", name: "A", file: nil), b = symbol(&top, "SYMBOLBB", name: "B", file: nil, y: 300)
            top.add("|RECORD=16|OWNERINDEX=\(a)|DISTANCEFROMTOP=1|IOTYPE=1|NAME=\(out)")
            top.add("|RECORD=16|OWNERINDEX=\(b)|DISTANCEFROMTOP=1|IOTYPE=3|NAME=\(both)")
            top.wire((20, 490), (100, 490), record: record); top.add("|RECORD=25|TEXT=\(label)|LOCATION.X=40|LOCATION.Y=490")
            top.wire((20, 290), (100, 290), record: record); top.add("|RECORD=25|TEXT=\(label)|LOCATION.X=40|LOCATION.Y=290")
            var all = options; all.ercConnectionMatrix = Array(repeating: String(repeating: "E", count: 17), count: 17)
            return CompiledProject(sheets: [("Top.SchDoc", try top.connectivity())], options: all).violations.filter { $0.message.contains("conflicts with") }.count
        }
        #expect(try conflicts("OUT", "BI", "L", record: 27) == 1)
        #expect(try conflicts("OUT[0..1]", "BI[0..1]", "L[0..1]", record: 26) == 0)
    }

    /// A pin on `SPI.CLK` beside a harness port SPI: the port is no endpoint of the member's net.
    @Test func harnessPortsAreNotMatrixEndpointsOfTheirMembers() throws {
        var s = TestSheet()
        s.wire((300, 500), (400, 500), record: 218); s.add("|RECORD=18|NAME=SPI|HARNESSTYPE=SPI_BUS|LOCATION.X=400|LOCATION.Y=500|WIDTH=50")
        s.part("U1", "AAAAAAAA", pins: [("1", 100, 100)])
        s.wire((100, 100), (150, 100)); s.add("|RECORD=25|TEXT=SPI.CLK|LOCATION.X=120|LOCATION.Y=100")
        var all = options; all.ercConnectionMatrix = Array(repeating: String(repeating: "E", count: 17), count: 17)
        let project = CompiledProject(sheets: [("A.SchDoc", try s.connectivity())], options: all, harnesses: ["SPI_BUS": .init(entries: ["CLK"])])
        #expect(project.net(ofPin: "U1.1")?.namers.contains { $0.kind == .port } == true)
        #expect(project.violations.allSatisfy { !$0.message.contains("conflicts with") })
    }

    /// One pin on a bus member stays silent; one pin on a plain label is reported.
    @Test func aLonePinOnABusMemberIsNotASinglePinNet() throws {
        func findings(_ busLabel: String?) throws -> Int {
            var s = TestSheet()
            s.part("R1", "AAAAAAAA", pins: [("1", 100, 100)])
            s.wire((100, 100), (150, 100)); s.add("|RECORD=25|TEXT=D0|LOCATION.X=120|LOCATION.Y=100")
            if let busLabel { s.wire((300, 300), (300, 400), record: 26); s.add("|RECORD=25|TEXT=\(busLabel)|LOCATION.X=300|LOCATION.Y=350") }
            var levels = options; levels.ercErrorLevels["Type59"] = 2
            return CompiledProject(sheets: [("A.SchDoc", try s.connectivity())], options: levels).violations.filter { $0.kind == "Nets with only one pin" }.count
        }
        #expect(try findings(nil) == 1)
        #expect(try findings("D[0..1]") == 0)
    }
}
