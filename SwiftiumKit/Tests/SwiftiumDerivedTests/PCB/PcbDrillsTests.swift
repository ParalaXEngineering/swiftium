import Foundation
import SwiftiumDerived
import SwiftiumModel
import Testing

/// PE8 facts: via types from a board's vias, their kind against the stack, drill pair coverage, aspect ratio, the board-wide
/// plane clearance rule and saved back-drill data (the app's `DrillTable` words them).
@Suite struct PcbDrillsTests {
    private static let top: UInt32 = 0x0100_0001, gnd: UInt32 = 0x0101_0001, in1: UInt32 = 0x0100_0002, in2: UInt32 = 0x0100_0003
    private static let bottom: UInt32 = 0x0100_FFFF

    /// The owner board's six-layer stack (StackupIso): Top, PP, GND, core, In1, PP, In2, core, PWR, PP, Bottom.
    private func sixLayers() -> PcbLayerStack {
        let rows: [(String, PcbLayerStack.Kind, Int64, UInt32?)] = [
            ("Top", .signal, 13_780, Self.top), ("PP 2116", .prepreg, 39_370, nil), ("GND", .plane, 13_780, Self.gnd), ("Core", .core, 118_110, nil),
            ("In1", .signal, 7_087, Self.in1), ("PP 7628", .prepreg, 157_480, nil), ("In2", .signal, 7_087, Self.in2), ("Core 2", .core, 118_110, nil),
            ("PWR", .plane, 13_780, 0x0101_0002), ("PP 2116 b", .prepreg, 39_370, nil), ("Bottom", .signal, 13_780, Self.bottom),
        ]
        let layers = rows.enumerated().map { i, r in
            PcbLayerStack.Layer(row: i, name: r.0, layerID: r.3, kind: r.1, material: nil, thicknessTicks: r.2, dielectricConstant: nil,
                                componentPlacement: nil, copperOrientation: nil, raw: [])
        }
        return PcbLayerStack(source: "V9_STACK_LAYER", layers: layers, drillPairs: [], raw: [], issues: [])
    }

    /// Vias (start, end, hole, pad, net) on the six-layer stack, with the renderer's copper stack in the layer list.
    private func board(_ vias: [(UInt32, UInt32, Int64, Int64, String?)]) -> Board {
        var board = Board()
        board.layerStack = sixLayers()
        for (i, layer) in board.layerStack.layers.filter(\.kind.isCopper).enumerated() {
            _ = board.layers.append(BoardLayer(layer: PcbLayer(layer.layerID!), name: layer.name, stackPosition: i))
        }
        var nets: [String: NetID] = [:]
        for (i, v) in vias.enumerated() {
            let net = v.4.map { name in nets[name] ?? { let id = board.nets.append(Net(name: name)); nets[name] = id; return id }() }
            _ = board.vias.append(Via(header: .init(layer: PcbLayer(0x0103_0000 + 13), net: net), x: Int64(i), y: 0, diameter: v.3, holeSize: v.2,
                                      startLayer: PcbLayer(v.0), endLayer: PcbLayer(v.1)))
        }
        return board
    }

    @Test func groupsClassifyAndCoverTheSavedPairs() {
        let (top, in1, in2, bottom) = (Self.top, Self.in1, Self.in2, Self.bottom)
        // A through via saved Bottom→Top groups with Top→Bottom; the blind and buried spans by their ends.
        let b = board([(top, bottom, 120_000, 240_000, "GND"), (bottom, top, 120_000, 240_000, "GND"), (top, bottom, 120_000, 240_000, "VCC"),
                       (top, in1, 40_000, 100_000, "USB"), (in1, in2, 80_000, 160_000, nil), (top, bottom, 100_000, 240_000, nil)])
        let groups = ViaGroup.groups(b)
        // Through first (the smaller hole first), then blind, then buried.
        #expect(groups.map(\.count) == [1, 3, 1, 1])
        #expect(groups[1].nets == ["GND": 2, "VCC": 1] && groups[3].nets == ["": 1] && groups.allSatisfy(\.drawn))
        #expect(groups[1].vias.count == 3 && groups[1].start == top && groups[1].end == bottom)
        var stack = sixLayers()
        stack.drillPairs = ["TOP - BOTTOM", "TOP - MID1", "MID2 - BOTTOM"]
        let drills = PcbDrills(stack: stack, groups: groups, rules: [])
        #expect(drills.types.map(\.kind) == [.through, .through, .blind, .buried])
        #expect(drills.types.map(\.pair) == [0, 0, 1, nil] && drills.types.map(\.uncovered) == [false, false, false, true])
        #expect(drills.pairs.map(\.types) == [2, 1, 0] && drills.pairs.map(\.low) == [top, top, in2] && drills.pairs.map(\.high) == [bottom, in1, bottom])
        // Top copper to Bottom copper (no masks in this stack) over a 12 mil hole.
        #expect(drills.aspectRatio(groups[1]) == Double(stack.totalThicknessTicks) / 120_000)
        let copper = stack.layers.filter(\.kind.isCopper)
        #expect(PcbDrills.kind(start: top, end: Self.gnd, copper: copper) == .blind)
        #expect(PcbDrills.kind(start: top, end: 0x0100_0010, copper: copper) == .unknown)
        #expect(PcbDrills.drillLayer("MID2") == in2 && PcbDrills.drillLayer(" top ") == top && PcbDrills.drillLayer("X") == nil)
        #expect(PcbDrills.drillLayer("MID4294967295") == nil && PcbDrills.drillLayer("MID-1") == nil && PcbDrills.drillLayer("MID4278190078") == 0xFFFF_FFFF)
        #expect(PcbDrills.covers(bottom, top, groups[1]) && !PcbDrills.covers(top, nil, groups[1]) && !PcbDrills.covers(top, in1, groups[1]))
        #expect(drills.backDrill.isEmpty)
    }

    /// The plane clearance is given only for a span crossing a plane and a board-wide enabled rule; back-drill only as saved.
    @Test func planeClearanceAndBackDrillOnlyAsSaved() {
        let b = board([(Self.top, Self.bottom, 120_000, 240_000, nil), (Self.in1, Self.in2, 80_000, 160_000, nil)])
        func rule(_ kind: String, _ name: String, scope: String, priority: Int, enabled: Bool = true, _ constraints: [PcbRules.Property]) -> PcbRules.Rule {
            PcbRules.Rule(index: priority, kind: kind, category: .plane, name: name, enabled: enabled, priority: priority, comment: "",
                          scope1: scope, scope2: "", constraints: constraints, raw: [])
        }
        let clearance = PcbRules.Property(key: "Clearance", value: "20 mil (0.508 mm)")
        let rules = [rule("PlaneClearance", "Scoped", scope: "InNet('GND')", priority: 1, [clearance]),
                     rule("PlaneClearance", "Off", scope: "All", priority: 0, enabled: false, [clearance]),
                     rule("PlaneClearance", "PlaneClearance", scope: " all ", priority: 2, [clearance]), rule("BackDrilling", "BD", scope: "All", priority: 1, [])]
        var stack = sixLayers()
        stack.raw = [.init(key: "DRILLPAIR_V8_{G}_0BACKDRILL", value: "True"), .init(key: "DRILLPAIR_V8_{G}_0NAME", value: "BD 1:6"),
                     .init(key: "DRILLPAIR_V8_{G}_1BACKDRILL", value: "FALSE")]
        let groups = ViaGroup.groups(b), drills = PcbDrills(stack: stack, groups: groups, rules: rules)
        #expect(drills.planeClearance(groups[0])?.rule.name == "PlaneClearance" && drills.planeClearance(groups[0])?.clearance == "20 mil (0.508 mm)")
        #expect(drills.planeClearance(groups[1]) == nil)   // In1–In2 crosses no plane
        #expect(drills.backDrill == ["Rule BD", "Span BD 1:6"])
        #expect(PcbDrills(stack: sixLayers(), groups: groups, rules: []).planeClearance(groups[0]) == nil)
    }

    /// A via starting and ending on one layer is no drill span: its own kind, no aspect ratio or coverage; a span whose layers
    /// the board's copper stack lacks is not drawn.
    @Test func sameLayerAndUnknownSpans() {
        let (top, in1) = (Self.top, Self.in1)
        let b = board([(top, top, 40_000, 100_000, nil), (in1, in1, 40_000, 100_000, nil), (top, 0x0100_0010, 40_000, 100_000, nil)])
        var stack = sixLayers()
        stack.drillPairs = ["TOP - TOP", "MID1 - MID1"]
        let drills = PcbDrills(stack: stack, groups: ViaGroup.groups(b), rules: [])
        let copper = stack.layers.filter(\.kind.isCopper)
        #expect(PcbDrills.kind(start: top, end: top, copper: copper) == .sameLayer && PcbDrills.kind(start: 0x0100_0010, end: 0x0100_0010, copper: copper) == .unknown)
        let same = drills.types.filter { $0.kind == .sameLayer }
        #expect(same.count == 2 && same.allSatisfy { drills.aspectRatio($0.group) == nil && $0.pair == nil && !$0.uncovered })
        #expect(drills.pairs.allSatisfy { $0.types == 0 })
        #expect(drills.types.first { $0.kind == .unknown }?.group.drawn == false)
        var bare = Board()
        bare.layerStack = sixLayers()
        _ = bare.vias.append(Via(header: .init(layer: PcbLayer(0x0103_000F)), x: 0, y: 0, diameter: 100_000, holeSize: 40_000, startLayer: PcbLayer(top), endLayer: PcbLayer(in1)))
        #expect(ViaGroup.groups(bare).map(\.drawn) == [false])   // copperLayers falls back to Top and Bottom only
    }
}
