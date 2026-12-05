import Foundation
import Testing
@testable import SwiftiumDerived

/// The ECO popup's list (eco-view): tags and tones, row states, sections by kind and by component, the filter and counts.
@Suite struct EcoChangeListTests {
    static let gate = "waits for a reference run"
    /// A plan's lines in `EcoDiff` order (kind, then subject).
    static let lines: [EcoChange] = [
        .init(.componentAdded, "U12", after: "SOT-23-5", reason: "placement gate"),
        .init(.componentRemoved, "R31", before: "0402"),
        .init(.footprintChanged, "Q2", before: "SOT-23", after: "SOT-23-6"),
        .init(.relink, "R10", before: "@A", after: "@B"),
        .init(.designator, "R2", before: "R2", after: "R20"),
        .init(.comment, "C8", before: "100nF", after: "100nF 50V"),
        .init(.parameter, "R22 value", before: "10k", after: "4k7"),
        .init(.parameter, "R22 Tolerance", after: "1%"),
        .init(.parameter, "C8 Voltage", before: "50V"),
        .init(.netAdded, "+5V01", after: "+5V01", reason: gate),
        .init(.netRenamed, "NetQ1_G", before: "NetQ1_G", after: "GATE_Q1"),
        .init(.netRemoved, "OLD", before: "OLD", reason: "Net is in class X"),
        .init(.pinNet, "J3.7", before: "+5V0", after: "+5v01", reason: "Net +5v01 is not on the board (its Net added line is not applied)"),
        .init(.pinNet, "R18.2", before: "NetR18_2", after: "DGND"),
        .init(.pinNet, "TP4.1", before: "BGND"),
        .init(.pinNet, "U12.1", after: "DGND", reason: "Pad is locked"),
        .init(.netClass, "PWR", after: "+5V0, +5V01"),
        .init(.netClass, "SIG", before: "A", after: "A, B"),
        .init(.pcbOnlyComponent, "MH1", before: "HOLE"),
        .init(.pcbOnlyNet, "KEPT", before: "KEPT"),
    ]
    static let list = EcoChangeList(lines)
    static func row(_ subject: String) -> EcoChangeList.Row { list.rows.first { $0.line.subject == subject }! }

    @Test func tagsAndTonesPerKind() {
        let expected: [String: (String, EcoChangeList.Tone)] = [
            "U12": ("New", .add), "R31": ("Remove", .remove), "Q2": ("Footprint", .change), "R10": ("Relink", .change),
            "R2": ("Designator", .change), "C8": ("Comment", .change), "R22 value": ("Value", .change),
            "R22 Tolerance": ("Parameter", .add), "C8 Voltage": ("Parameter", .remove), "+5V01": ("New", .add),
            "NetQ1_G": ("Rename", .change), "OLD": ("Remove", .remove), "J3.7": ("Move", .change), "TP4.1": ("Disconnect", .remove),
            "U12.1": ("Connect", .add), "PWR": ("New", .add), "SIG": ("Members", .change), "MH1": ("Kept", .info), "KEPT": ("Kept", .info),
        ]
        for (subject, (tag, tone)) in expected { #expect(Self.row(subject).tag == tag && Self.row(subject).tone == tone, "\(subject)") }
        #expect(Self.row("R31").old == "0402" && Self.row("R31").new == nil)
        #expect(Self.row("U12.1").old == nil && Self.row("U12.1").new == "DGND")
        // A Disconnect reads "no net"; a kept component shows its footprint, never struck through.
        #expect(Self.row("TP4.1").old == "BGND" && Self.row("TP4.1").new == nil)
        #expect(Self.row("MH1").old == nil && Self.row("MH1").new == "HOLE" && Self.row("KEPT").new == nil)
    }

    @Test func aPinOnABlockedNewNetWaitsOtherBlockedLinesAreBlocked() {
        #expect(Self.row("J3.7").state == .waiting(on: "+5V01", reason: Self.gate))
        #expect(Self.row("J3.7").note == "Needs +5V01 above")
        #expect(Self.row("U12.1").state == .blocked("Pad is locked") && Self.row("U12.1").note == "Pad is locked")
        #expect(Self.row("+5V01").state == .blocked(Self.gate) && Self.row("R18.2").state == .ready && Self.row("MH1").state == .info)
        // By component, the note names the net and its reason (the Nets section is below).
        let j3 = Self.list.sections(.component).first { $0.title == "J3" }!
        #expect(j3.rows.map(\.note) == ["Needs the new net +5V01: \(Self.gate)"] && j3.waiting == 1 && j3.blocked == 0)
    }

    @Test func sectionsByKindInOrderRowsInPlanOrder() {
        let sections = Self.list.sections(.kind)
        #expect(sections.map(\.title) == ["Nets", "Pin connections", "Components", "Parameters", "Classes", "Only on the board (kept)"])
        #expect(sections.map(\.expanded) == [true, true, true, false, true, false])
        #expect(sections.map(\.isInfo) == [false, false, false, false, false, true])
        #expect(sections[1].rows.map(\.line.subject) == ["J3.7", "R18.2", "TP4.1", "U12.1"])
        #expect(sections[0].blocked == 2 && sections[1].blocked == 1 && sections[1].waiting == 1)
        #expect(sections.map(\.flag) == ["2 blocked", "1 blocked, 1 waiting", "1 blocked", nil, nil, nil])
        #expect(EcoChangeList([.init(.netAdded, "A", after: "A")]).sections(.kind).map(\.title) == ["Nets"])
    }

    @Test func sectionsByComponentSplitPinsAndParametersToTheirDesignator() {
        let sections = Self.list.sections(.component)
        #expect(sections.map(\.title) == ["C8", "J3", "MH1", "Q2", "R2", "R10", "R18", "R22", "R31", "TP4", "U12", "Nets", "Classes"])
        #expect(sections.first { $0.title == "C8" }!.rows.map(\.line.subject) == ["C8", "C8 Voltage"])
        #expect(sections.first { $0.title == "U12" }!.rows.map(\.line.subject) == ["U12", "U12.1"])
        #expect(sections.first { $0.title == "Nets" }!.rows.map(\.line.subject) == ["+5V01", "NetQ1_G", "OLD", "KEPT"])
        #expect(sections.first { $0.title == "Classes" }!.count == 2)
    }

    @Test func onlyBlockedKeepsBlockedAndWaitingRows() {
        #expect(Self.list.sections(.kind, onlyBlocked: true).map { $0.rows.map(\.line.subject) } ==
                [["+5V01", "OLD"], ["J3.7", "U12.1"], ["U12"]])
        #expect(Self.list.sections(.component, onlyBlocked: true).map(\.title) == ["J3", "U12", "Nets"])
    }

    @Test func counts() {
        #expect(Self.list.total == 18 && Self.list.applicable == 13 && Self.list.blocked == 5)
    }

    @Test func csvListsEveryRowWithItsStatusAndMessage() {
        let csv = Self.list.csv
        let lines = csv.components(separatedBy: "\r\n")
        #expect(lines.first == "kind,object,action,old,new,status,message")
        #expect(lines.count == Self.lines.count + 2 && lines.last == "")
        #expect(lines[1] == "componentAdded,U12,New,,SOT-23-5,blocked,placement gate")
        #expect(lines.contains("pinNet,J3.7,Move,+5V0,+5v01,waiting,Needs +5V01 above"))
        #expect(lines.contains("pinNet,R18.2,Move,NetR18_2,DGND,ready,"))
        #expect(lines.contains("netClass,PWR,New,,\"+5V0, +5V01\",ready,"))
        #expect(lines.contains("pcbOnlyNet,KEPT,Kept,KEPT,,info,"))
        // A quote and a line break inside a field are quoted (RFC 4180).
        let odd = EcoChangeList([.init(.netRemoved, "N\"1", before: "N\"1", reason: "a\nb")]).csv
        #expect(odd == "kind,object,action,old,new,status,message\r\nnetRemoved,\"N\"\"1\",Remove,\"N\"\"1\",,blocked,\"a\nb\"\r\n")
    }

    @Test func aSubjectEqualToTheNewValueIsShownOnce() {
        #expect(Self.row("+5V01").subject == nil)
        #expect(Self.row("U12").subject == "U12" && Self.row("NetQ1_G").subject == "NetQ1_G" && Self.row("TP4.1").subject == "TP4.1")
    }
}
