import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorPCB

@Suite struct ImpedanceFactsTests {
    @Test func missingValuesReadDashAndNoToleranceIsNotJudged() throws {
        var stack = try stackupFixture()
        var bare = PcbLayerStack.ImpedanceProfile(id: "{X}")
        var s = PcbLayerStack.TraceSolution(id: 0)
        s.layer = PcbLayer(0x0100_0001); s.bottomReference = PcbLayer(0x0101_0002)
        bare.solutions = [s]
        stack.impedanceProfiles = [bare]
        let facts = ImpedanceFacts(stack: stack, rules: [usbRule()])
        #expect(facts.card(bare) == .init(name: "Unnamed profile", value: "—", detail: "L1 · W —", fit: .unknown))
        #expect(facts.target(bare) == "target —")
        #expect(facts.rules(using: bare).isEmpty)
        let info = facts.info(bare)
        #expect(info.subtitle == "Profile · used by 0 rules")
        #expect(info.properties.map(\.value) == ["— · —", "L1 → L3", "None", "Values saved in the file"])
    }

    /// Only rules saved with IMPEDANCEPROFILEDRIVEN=TRUE are driven by the profile; the ID alone (flag false or absent) is not.
    @Test func onlyDrivenRulesCountAsUsedByTheProfile() throws {
        let stack = try stackupFixture()
        var off = usbRule(), absent = usbRule()
        off.name = "Off"; off.impedanceProfileDriven = false
        absent.name = "Absent"; absent.impedanceProfileDriven = nil
        let usb = stack.impedanceProfiles[1]
        let none = ImpedanceFacts(stack: stack, rules: [off, absent])
        #expect(none.rules(using: usb).isEmpty)
        #expect(none.info(usb).subtitle == "Profile · used by 0 rules")
        #expect(none.info(usb).properties[2].value == "None")
        let driven = ImpedanceFacts(stack: stack, rules: [off, usbRule(), absent])
        #expect(driven.rules(using: usb).map(\.name) == ["USB_Pair"])
    }

    /// A profile pick follows its GUID through a reload (reordered or removed profiles); without a GUID it is a position.
    @Test func profilePickFollowsTheGUIDAcrossReloads() throws {
        let profiles = try stackupFixture().impedanceProfiles
        let pick = ImpedanceFacts.Pick(profiles, at: 1)
        #expect(pick == .id("p1"))
        #expect(pick.index(in: Array(profiles.reversed())) == 1)
        #expect(pick.index(in: [profiles[0], profiles[2]]) == nil)
        let anonymous = [PcbLayerStack.ImpedanceProfile(id: nil), PcbLayerStack.ImpedanceProfile(id: nil)]
        #expect(ImpedanceFacts.Pick(anonymous, at: 1) == .index(1))
        #expect(ImpedanceFacts.Pick.index(5).index(in: anonymous) == nil)
    }

    /// Opening Impedances shows the first profile; a stale position clamps; a board without profiles shows none (the empty state).
    @Test func shownProfileDefaultsClampsAndIsNilWithoutProfiles() throws {
        let facts = ImpedanceFacts(stack: try stackupFixture(), rules: [usbRule()])
        let count = facts.stack.impedanceProfiles.count
        #expect(count > 1)
        #expect(facts.shownProfile(nil) == 0 && facts.shownProfile(1) == 1)
        #expect(facts.shownProfile(-3) == 0 && facts.shownProfile(count + 5) == count - 1)
        #expect(ImpedanceFacts(stack: try stackupFixture(profiles: false), rules: []).shownProfile(0) == nil)
    }

    @Test func urukulProfilesFromTheCorpus() async throws {
        let url = Corpus.root.appending(path: "urukul/design/PCB/Urukul.PcbDoc")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Missing corpus: \(url.path)") }
        let board = try await PcbDocument(data: Data(contentsOf: url), document: DocumentID(), sourceURL: url).board
        let stack = board.layerStack, facts = ImpedanceFacts(stack: stack, rules: board.rules.rules.filter { $0.impedanceProfileID != nil }, locale: Locale(identifier: "en_US"))
        let expected: [ImpedanceFacts.Card] = [
            .init(name: "S50", value: "49.5 Ω", detail: "L1, L6 · W 0.298", fit: .pass),
            .init(name: "D100 (D100)", value: "97.8 Ω", detail: "L1, L3, L4, L6 · W 0.152 · S 0.16", fit: .pass),
        ]
        #expect(stack.impedanceProfiles.map(facts.card) == expected)
        let d100 = stack.impedanceProfiles[1], top = try #require(facts.primary(d100))
        #expect(facts.structure(top) == "Edge-Coupled Coated Microstrip")
        let table = ImpedanceTable(stack: stack, profile: 1, locale: Locale(identifier: "en_US")), rows = table.rows
        #expect(rows.map(\.name) == ["L1", "L2", "L3", "L4", "L5 · P5", "L6"])
        #expect(rows.map(\.note) == [nil, "not enabled", nil, nil, "plane · not routable", nil])
        #expect(rows[0].altium == "97.8" && rows[0].references == "L2")
        #expect(rows[2].w == "0.15")
        #expect(rows[2].s == "0.17")
        let stripline = try #require(d100.solutions.first { $0.layer == PcbLayer(0x0100_0003) })
        #expect(facts.structure(stripline) == "Edge-Coupled Offset Stripline")
        let overlay = try #require(table.overlay(rows[2]))
        #expect(overlay.h1 == "0.20" && overlay.h2 == "0.60" && overlay.s == "0.17")
        #expect(stack.impedanceProfiles.map { facts.info($0).subtitle } == ["Profile · used by 1 rule", "Profile · used by 1 rule"])
    }

    @Test func profileCardsShowAltiumValuesAndToleranceFromTheStoredError() throws {
        let stack = try stackupFixture(), facts = ImpedanceFacts(stack: stack, rules: [usbRule()], locale: Locale(identifier: "en_US"))
        #expect(stack.issues.allSatisfy { !$0.contains("V9_STACKCUSTOMDATA") })
        let cards = stack.impedanceProfiles.map(facts.card)
        let expected: [ImpedanceFacts.Card] = [
            .init(name: "50 Ω single", value: "50.4 Ω", detail: "L1 · W 0.36", fit: .pass),
            .init(name: "USB 90 Ω diff.", value: "89.6 Ω", detail: "L1, L4 · W 0.20 · S 0.16", fit: .pass),
            .init(name: "100 Ω diff.", value: "88.0 Ω", detail: "L1 · W 0.12 · S 0.127", fit: .fail),
        ]
        #expect(cards == expected)
    }

    @Test func differentialProfileShowsAltiumsSavedStructure() throws {
        let stack = try stackupFixture(), facts = ImpedanceFacts(stack: stack, rules: [usbRule()], locale: Locale(identifier: "en_US"))
        let usb = stack.impedanceProfiles[1], s = try #require(facts.primary(usb))
        #expect(facts.structure(s) == "Edge-Coupled Coated Microstrip")
        #expect(facts.target(usb) == "target 90 Ω ±10 %")
        let bottom = try #require(usb.solutions.first { $0.layer == PcbLayer(0x0100_FFFF) })
        #expect(facts.structure(bottom) == "—")
        // QV-B 27: drill pair ends by their copper layer's stack name; an unknown end reads capitalized.
        let top = try #require(stack.layers.first { $0.layerID == 0x0100_0001 }?.name), last = try #require(stack.layers.first { $0.layerID == 0x0100_FFFF }?.name)
        #expect(DrillTable.drillEnd("TOP", in: stack) == top && DrillTable.drillEnd("BOTTOM", in: stack) == last && DrillTable.drillEnd("MID30", in: stack) == "Mid30")
    }

    // Moved from the hosted StackupEditorTests (DF-244).
    @Test func selectionBarNamesTheRulesTheProfileDrives() throws {
        let stack = try stackupFixture(), facts = ImpedanceFacts(stack: stack, rules: [usbRule()], locale: Locale(identifier: "en_US"))
        let info = facts.info(stack.impedanceProfiles[1])
        #expect(info.kind == "Impedance profile")
        #expect(info.title == "USB 90 Ω diff.")
        #expect(info.subtitle == "Profile · used by 1 rule")
        #expect(info.properties.map(\.name) == ["Target · Tolerance", "Layers · Reference", "Driven Constraints", "Note"])
        #expect(info.properties.map(\.value) == ["90 Ω · ±10 %", "L1 → L2 · L4 → L3", "USB_Pair", "Values saved in the file"])
        #expect(facts.rules(using: stack.impedanceProfiles[0]).isEmpty)
    }
}
