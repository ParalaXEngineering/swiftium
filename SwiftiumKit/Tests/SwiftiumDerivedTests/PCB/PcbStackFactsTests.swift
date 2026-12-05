import Foundation
import SwiftiumDerived
import SwiftiumModel
import Testing

/// PE5 facts: tracks and routed differential pairs per layer, and the stack's mirror symmetry (the app's `StackupLayerFacts`
/// words them).
@Suite struct PcbStackFactsTests {
    private func row(_ i: Int, _ name: String, _ kind: PcbLayerStack.Kind, _ ticks: Int64, _ material: String? = nil) -> PcbLayerStack.Layer {
        PcbLayerStack.Layer(row: i, name: name, layerID: nil, kind: kind, material: material, thicknessTicks: ticks, dielectricConstant: nil,
                            componentPlacement: nil, copperOrientation: nil, raw: [])
    }

    @Test func trackCountsPerLayer() {
        var board = Board()
        for (layer, n) in [(UInt32(0x0100_0001), 3), (0x0100_0002, 1)] {
            for i in 0..<n { _ = board.tracks.append(Track(header: .init(layer: PcbLayer(layer)), startX: Int64(i), startY: 0, endX: 10, endY: 0, width: 1)) }
        }
        #expect(PcbStackFacts.trackCounts(board) == [0x0100_0001: 3, 0x0100_0002: 1])
    }

    /// Pairs count on a layer where both nets have a track; a pair naming a missing net, or pair decode issues, make it partial.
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
        var broken = PcbClasses()
        broken.issues = ["DifferentialPairs6 record 0 has no positive net"]
        board.classes = broken
        #expect(PcbStackFacts.pairRouting(board) == .init(pairs: 0, partial: true))
    }

    /// A copper row's dielectrics are the rows directly above and below that are not copper; a dielectric row has none of its own
    /// kind to ask about copper neighbours.
    @Test func dielectricsAroundACopperRow() {
        let stack = PcbLayerStack(source: nil, layers: [row(0, "Top", .signal, 1), row(1, "Core", .core, 1), row(2, "Mid", .signal, 1), row(3, "Bottom", .signal, 1)],
                                  drillPairs: [], raw: [], issues: [])
        let names = { (l: PcbLayerStack.Layer) in
            let d = PcbStackFacts.dielectrics(around: l, in: stack); return [d.above?.name, d.below?.name]
        }
        #expect(names(stack.layers[0]) == [nil, "Core"] && names(stack.layers[2]) == ["Core", nil] && names(stack.layers[3]) == [nil, nil])
    }

    /// A row mirrors the one at the same distance from the other end with the same type, exact thickness and trimmed material;
    /// the asymmetry is the outermost pair that differs.
    @Test func mirrorAndSymmetry() {
        var stack = PcbLayerStack(source: nil, layers: [row(0, "Top", .signal, 13_780), row(1, "Core", .core, 118_110, "FR-4"), row(2, "Mid", .prepreg, 157_480, "7628"),
                                                        row(3, "Core 2", .core, 118_110, "FR-4"), row(4, "Bottom", .signal, 13_780)],
                                  drillPairs: [], raw: [], issues: [])
        #expect(PcbStackFacts.mirror(of: stack.layers[1], in: stack)?.name == "Core 2" && PcbStackFacts.mirror(of: stack.layers[2], in: stack)?.name == "Mid")
        #expect(PcbStackFacts.asymmetry(stack) == nil)
        stack.layers[3].material = " FR-4 "
        #expect(PcbStackFacts.asymmetry(stack) == nil)
        stack.layers[3].material = "FR-4 HTg"
        stack.layers[3].thicknessTicks = 118_111
        #expect(PcbStackFacts.mirror(of: stack.layers[1], in: stack) == nil)
        let core = PcbStackFacts.asymmetry(stack)
        #expect(core?.upper.name == "Core" && core?.lower.name == "Core 2" && core?.difference == "thickness")
        stack.layers[0].kind = .plane
        let outer = PcbStackFacts.asymmetry(stack)
        #expect(outer?.upper.name == "Top" && outer?.lower.name == "Bottom" && outer?.difference == "type")
        #expect(PcbStackFacts.mirror(of: row(9, "Elsewhere", .core, 1), in: stack) == nil)
    }

    /// Copper neighbours and reference planes are the nearest rows of that kind on each side (nil at an edge or without one);
    /// profiles are those with a saved row on the copper layer, named by display name, name, else "Unnamed profile".
    @Test func neighboursPlanesAndProfiles() {
        var stack = PcbLayerStack(source: nil, layers: [row(0, "Top", .signal, 1), row(1, "Pre", .prepreg, 1), row(2, "GND", .plane, 1), row(3, "Core", .core, 1),
                                                        row(4, "In2", .signal, 1), row(5, "Core 2", .core, 1), row(6, "Bottom", .signal, 1)],
                                  drillPairs: [], raw: [], issues: [])
        for i in stack.layers.indices { stack.layers[i].layerID = UInt32(100 + i) }
        let l = stack.layers
        #expect(PcbStackFacts.copperNeighbours(of: l[1], in: stack).above?.name == "Top" && PcbStackFacts.copperNeighbours(of: l[1], in: stack).below?.name == "GND")
        #expect(PcbStackFacts.copperNeighbours(of: l[0], in: stack).above == nil && PcbStackFacts.copperNeighbours(of: l[0], in: stack).below?.name == "GND")
        #expect(PcbStackFacts.referencePlanes(of: l[0], in: stack).above == nil && PcbStackFacts.referencePlanes(of: l[0], in: stack).below?.name == "GND")
        #expect(PcbStackFacts.referencePlanes(of: l[4], in: stack).above?.name == "GND" && PcbStackFacts.referencePlanes(of: l[4], in: stack).below == nil)
        #expect(PcbStackFacts.referencePlanes(of: row(9, "Elsewhere", .signal, 1), in: stack).above == nil)
        func profile(_ display: String?, _ name: String?, on layer: UInt32?) -> PcbLayerStack.ImpedanceProfile {
            var p = PcbLayerStack.ImpedanceProfile(id: nil); p.displayName = display; p.name = name
            var s = PcbLayerStack.TraceSolution(id: 0); s.layer = layer.map(PcbLayer.init); p.solutions = [s]
            return p
        }
        stack.impedanceProfiles = [profile("  Shown ", "n", on: l[0].layerID), profile(" ", "Named", on: l[0].layerID), profile(nil, nil, on: l[0].layerID),
                                   profile("Other", nil, on: l[6].layerID)]
        #expect(PcbStackFacts.profiles(using: l[0], in: stack) == ["Shown", "Named", "Unnamed profile"])
        #expect(PcbStackFacts.profiles(using: l[6], in: stack) == ["Other"] && PcbStackFacts.profiles(using: l[1], in: stack).isEmpty)
    }
}
