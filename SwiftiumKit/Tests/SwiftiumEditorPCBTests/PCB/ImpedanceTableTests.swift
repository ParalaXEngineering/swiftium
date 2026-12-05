import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import Testing
@testable import SwiftiumEditorPCB

private let enUS = Locale(identifier: "en_US")

@Suite struct ImpedanceTableTests {
    /// The impedance bar keeps the profile's facts: its rule count and driven constraints after the row's.
    @Test func impedanceBarKeepsTheProfileFacts() throws {
        let stack = try stackupFixture(), table = ImpedanceTable(stack: stack, profile: 1), facts = ImpedanceFacts(stack: stack, rules: [usbRule()])
        let info = table.info(table.rows[0], pairs: nil, tracks: nil, changed: false, profile: facts.info(table.profile))
        #expect(info.notes.last == "Profile · used by 1 rule")
        #expect(info.properties.first { $0.name == "Driven Constraints" }?.value == "USB_Pair" && info.properties.contains { $0.name == "Target · Tolerance" })
        #expect(info.properties.first?.name == "Width W")
    }

    /// Pairs count on a layer where both nets have a track; a pair naming a missing net makes the count partial.
    @Test func pairRoutingFromTheBoard() {
        var board = Board()
        let top = PcbLayer(0x0100_0001), inner = PcbLayer(0x0100_0002)
        let p = board.nets.append(Net(name: "USB_P")), n = board.nets.append(Net(name: "USB_N")), q = board.nets.append(Net(name: "LVDS_P"))
        for (layer, net) in [(top, p), (top, n), (inner, p), (inner, q)] {
            _ = board.tracks.append(Track(header: .init(layer: layer, net: net), startX: 0, startY: 0, endX: 10, endY: 0, width: 1))
        }
        var classes = PcbClasses()
        classes.differentialPairs = [.init(name: "USB", positiveNet: "USB_P", negativeNet: "USB_N")]
        board.classes = classes
        #expect(PcbStackFacts.pairRouting(board) == .init(routed: [top.rawValue: ["USB"]], pairs: 1))
        classes.differentialPairs.append(.init(name: "LVDS", positiveNet: "LVDS_P", negativeNet: "LVDS_MISSING"))
        board.classes = classes
        #expect(PcbStackFacts.pairRouting(board) == .init(routed: [top.rawValue: ["USB"]], pairs: 2, unresolved: 1, partial: true))
        // No pair decoded but the pair data reported issues: partial.
        var broken = PcbClasses()
        broken.issues = ["DifferentialPairs6 record 0 has no positive net"]
        board.classes = broken
        #expect(PcbStackFacts.pairRouting(board) == .init(pairs: 0, partial: true))
        #expect(ImpedanceTable.pairs(PcbStackFacts.pairRouting(board), layer: top.rawValue) == "partial")
    }

    /// PE7: one row per copper layer: planes greyed, disabled rows and layers without a row noted; W and S as saved; Z is
    /// Swiftium's estimate with a pass mark against the target, Altium's saved solve beside it.
    @Test func impedanceTableRowsPerCopperLayer() throws {
        let stack = try stackupFixture()
        let usb = ImpedanceTable(stack: stack, profile: 1, locale: enUS)
        #expect(usb.rows.map(\.name) == ["L1 · Top", "L2 · GND", "L3 · PWR", "L4 · Bottom"])
        #expect(usb.rows.map(\.note) == [nil, "plane · not routable", "plane · not routable", nil])
        let top = usb.rows[0]
        #expect(top.w == "0.20" && top.s == "0.16" && top.altium == "89.6")
        #expect(top.references == "L2" && top.structure == "Microstrip")
        let estimate = try #require(top.detail?.impedance)
        #expect(top.estimate == estimate.formatted(.number.precision(.fractionLength(1)).grouping(.never).locale(enUS)))
        #expect(top.pass == PcbImpedanceDetail.pass(estimate, target: 90, tolerance: 10))
        #expect(usb.rows[3].references == "L3" && usb.rows[3].routable)
        #expect(usb.kind == "Differential pair · one geometry per layer" && usb.title == "USB 90 Ω diff.")
        let single = ImpedanceTable(stack: stack, profile: 0, locale: enUS)
        #expect(single.rows[0].s == "—" && single.rows[0].w == "0.36")
        #expect(single.rows[3].note == "not enabled")
        let outside = ImpedanceTable(stack: stack, profile: 2, locale: enUS)
        #expect(outside.rows[3].note == "no row in this profile")
        #expect(outside.next(after: outside.rows[0].id) == nil)
        #expect(usb.next(after: usb.rows[0].id) == usb.rows[3].id && usb.next(after: usb.rows[3].id) == usb.rows[0].id)
        #expect(usb.next(after: nil) == usb.rows[0].id && usb.first?.id == usb.rows[0].id)
    }

    /// PE7 strip: estimate facts beside Altium's saved values; pair counts say partial, never 0, on incomplete data.
    @Test func impedanceStripFacts() throws {
        let stack = try stackupFixture(), usb = ImpedanceTable(stack: stack, profile: 1, locale: enUS), top = usb.rows[0]
        let d = try #require(top.detail), facts = ImpedanceFacts(stack: stack, rules: [], locale: enUS)
        let routing = PcbStackFacts.PairRouting(routed: [0x0100_0001: ["USB"]], pairs: 1)
        let items = usb.items(top, pairs: routing, tracks: nil)
        #expect(items.map(\.name) == ["Width W", "Gap S", "Z diff · Swiftium estimate (closed-form)", "Z odd · εr eff", "Saved", "Saved structure",
                                     "h1 / h2", "Delay", "Sensitivity", "Routed pairs on L1"])
        let values = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value) })
        #expect(values["Width W"] == "0.20 mm" && values["Gap S"] == "0.16 mm")
        #expect(values["Z diff · Swiftium estimate (closed-form)"]?.hasPrefix(facts.ohms(d.impedance)) == true)
        #expect(values["Z odd · εr eff"] == "\(facts.ohms(d.oddMode)) · \(try #require(d.effectivePermittivity).formatted(.number.precision(.fractionLength(2)).locale(enUS)))")
        #expect(values["Saved"] == "89.6 Ω · Z0 68.0 Ω · odd 44.8 Ω · 6.1 ps/mm" && values["Saved structure"] == "Edge-Coupled Coated Microstrip")
        #expect(values["h1 / h2"] == "— / 0.21 mm" && values["Routed pairs on L1"] == "1 · USB")
        #expect(values["Sensitivity"]?.hasPrefix("±0.01 mm ≈ ±") == true && values["Delay"]?.hasSuffix(" ps/mm") == true)
        #expect(usb.heading(top) == "USB 90 Ω diff. · L1" && usb.subtitle(top) == "Microstrip · ref. L2")
        // Single-ended: tracks on the layer, no gap.
        let single = ImpedanceTable(stack: stack, profile: 0, locale: enUS)
        let one = single.items(single.rows[0], pairs: nil, tracks: [0x0100_0001: 12])
        #expect(one.map(\.name).contains("Gap S") == false && one.last == .init(name: "Routed tracks on L1", value: "12"))
        #expect(single.items(single.rows[0], pairs: nil, tracks: nil).last?.value == "…")
        // A single-ended row saving only Z0 (V8 `_ELECTRICPARAMS_Z`, no CALC_IMPEDANCE) still shows it.
        var v8 = stack
        v8.impedanceProfiles[0].solutions[0].impedance = nil
        v8.impedanceProfiles[0].solutions[0].z = 50
        let z0 = ImpedanceTable(stack: v8, profile: 0, locale: enUS)
        #expect(z0.items(z0.rows[0], pairs: nil, tracks: nil).first { $0.name == "Saved" }?.value == "Z0 50.0 Ω")
        // Pair counts.
        #expect(ImpedanceTable.pairs(nil, layer: 1) == "…")
        #expect(ImpedanceTable.pairs(.init(), layer: 1) == "No saved pairs")
        #expect(ImpedanceTable.pairs(.init(pairs: 3, unresolved: 1, partial: true), layer: 1) == "partial")
        #expect(ImpedanceTable.pairs(.init(routed: [1: ["A"]], pairs: 3, unresolved: 1, partial: true), layer: 1) == "1+ · A · partial")
        #expect(ImpedanceTable.pairs(.init(pairs: 2), layer: 1) == "0")
        // Every saved pair failed to decode (classes report issues): partial, not "No saved pairs".
        #expect(ImpedanceTable.pairs(.init(pairs: 0, partial: true), layer: 1) == "partial")
        #expect(PcbImpedanceDetail.pass(95, target: 90, tolerance: 10) == .pass && PcbImpedanceDetail.pass(100, target: 90, tolerance: 10) == .fail)
        #expect(PcbImpedanceDetail.pass(nil, target: 90, tolerance: 10) == .unknown && PcbImpedanceDetail.pass(90, target: 90, tolerance: nil) == .unknown)
    }
}
