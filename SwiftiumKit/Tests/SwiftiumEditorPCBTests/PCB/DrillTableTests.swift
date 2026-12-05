import Foundation
import CoreGraphics
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import Testing
@testable import SwiftiumEditorPCB

/// PE8: via types from a board's vias, their kind against the stack, drill pair coverage, aspect ratio, saved plane clearance and
/// back-drill data, and the cut-away's via overlay.
private let enUS = Locale(identifier: "en_US")

@Suite struct DrillTableTests {
    /// The six-layer stack's copper ids: Top 0x01000001, GND 0x01010001, In1 0x01000002, In2 0x01000003, PWR 0x01010002, Bottom.
    private func board(_ vias: [(UInt32, UInt32, Int64, Int64, String?)]) -> Board {
        var board = Board()
        board.layerStack = sixLayers()
        // The renderer's copper stack (`Board.copperLayers`) from the layer list's stack positions.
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
        let top: UInt32 = 0x0100_0001, in1: UInt32 = 0x0100_0002, in2: UInt32 = 0x0100_0003, bottom: UInt32 = 0x0100_FFFF
        // A through via saved Bottom→Top groups with Top→Bottom; the blind and buried spans by their ends.
        let b = board([(top, bottom, 120_000, 240_000, "GND"), (bottom, top, 120_000, 240_000, "GND"), (top, bottom, 120_000, 240_000, "VCC"),
                       (top, in1, 40_000, 100_000, "USB"), (in1, in2, 80_000, 160_000, nil), (top, bottom, 100_000, 240_000, nil)])
        let groups = ViaGroup.groups(b)
        // Through first (the smaller hole first), then blind, then buried.
        #expect(groups.map(\.count) == [1, 3, 1, 1])
        var stack = sixLayers()
        stack.drillPairs = ["TOP - BOTTOM", "TOP - MID1", "MID2 - BOTTOM"]
        let table = DrillTable(stack: stack, groups: groups, rules: [], unit: .mm)
        #expect(table.rows.map(\.kind) == [.through, .through, .blind, .buried])
        #expect(table.rows.map(\.span) == ["L1 – L6", "L1 – L6", "L1 – L3", "L3 – L4"])
        #expect(table.rows.map(\.uncovered) == [false, false, false, true])
        #expect(table.pairs.map(\.types) == [2, 1, 0] && table.pairs.map(\.span) == ["L1 – L6", "L1 – L3", "L4 – L6"])
        let through = table.rows.first { $0.group.hole == 120_000 }!
        #expect(through.group.count == 3 && DrillTable.usedBy(through.group) == "3 vias · GND, VCC")
        #expect(DrillTable.usedBy(table.rows[3].group) == "1 via · no net")
        // Top copper to Bottom copper (no masks in this stack) over a 12 mil hole.
        #expect(table.aspectRatio(through.group) == (Double(stack.totalThicknessTicks) / 120_000).formatted(.number.precision(.fractionLength(1)).grouping(.never)) + " : 1")
        #expect(PcbDrills.kind(start: top, end: 0x0101_0001, copper: stack.layers.filter(\.kind.isCopper)) == .blind)
        #expect(PcbDrills.kind(start: top, end: 0x0100_0010, copper: stack.layers.filter(\.kind.isCopper)) == .unknown)
        #expect(PcbDrills.drillLayer("MID2") == 0x0100_0003 && PcbDrills.drillLayer("top") == top && PcbDrills.drillLayer("X") == nil)
        let items = table.items(table.rows[3])
        #expect(items.map(\.name) == ["Type · span", "Hole / pad", "Aspect ratio", "Used by", "Drill pair", "Process"])
        #expect(items[4].value == "No saved drill pair" && items[5].value == "—")
    }

    /// The plane clearance shows only for a span crossing a plane and a board-wide rule; back-drill only as saved.
    @Test func planeClearanceAndBackDrillOnlyAsSaved() {
        let b = board([(0x0100_0001, 0x0100_FFFF, 120_000, 240_000, nil), (0x0100_0002, 0x0100_0003, 80_000, 160_000, nil)])
        func rule(_ kind: String, _ name: String, scope: String, priority: Int, _ constraints: [PcbRules.Property]) -> PcbRules.Rule {
            var r = PcbRules.Rule(index: priority, kind: kind, category: .plane, name: name, enabled: true, priority: priority, comment: "",
                                  scope1: scope, scope2: "", constraints: constraints, raw: [])
            r.constraints = constraints
            return r
        }
        let clearance = PcbRules.Property(key: "Clearance", value: "20 mil (0.508 mm)")
        let rules = [rule("PlaneClearance", "Scoped", scope: "InNet('GND')", priority: 1, [clearance]),
                     rule("PlaneClearance", "PlaneClearance", scope: "All", priority: 2, [clearance]), rule("BackDrilling", "BD", scope: "All", priority: 1, [])]
        var stack = sixLayers()
        stack.raw = [.init(key: "DRILLPAIR_V8_{G}_0BACKDRILL", value: "True"), .init(key: "DRILLPAIR_V8_{G}_0NAME", value: "BD 1:6")]
        let table = DrillTable(stack: stack, groups: ViaGroup.groups(b), rules: rules, unit: .mm, locale: Locale(identifier: "en_US"))
        let through = table.rows[0], buried = table.rows[1]
        #expect(table.planeClearance(through.group) == "0.508 mm (PlaneClearance)")
        #expect(table.planeClearance(buried.group) == nil)   // In1–In2 crosses no plane
        #expect(table.backDrill == ["Rule BD", "Span BD 1:6"])
        #expect(table.items(through).suffix(2).map(\.name) == ["Plane clearance", "Back-drill (saved)"])
        #expect(DrillTable(stack: sixLayers(), groups: ViaGroup.groups(b), rules: [], unit: .mm).items(through).count == 6)
    }

    /// A via starting and ending on one layer is no drill span: its own kind, no aspect ratio, no coverage or warning; a span
    /// whose layers the stack lacks cannot be shown.
    @Test func sameLayerAndUnknownSpans() {
        let top: UInt32 = 0x0100_0001, in1: UInt32 = 0x0100_0002
        let b = board([(top, top, 40_000, 100_000, nil), (in1, in1, 40_000, 100_000, nil), (top, 0x0100_0010, 40_000, 100_000, nil)])
        var stack = sixLayers()
        stack.drillPairs = ["TOP - TOP", "MID1 - MID1"]
        let table = DrillTable(stack: stack, groups: ViaGroup.groups(b), rules: [], unit: .mm)
        let copper = stack.layers.filter(\.kind.isCopper)
        #expect(PcbDrills.kind(start: top, end: top, copper: copper) == .sameLayer && PcbDrills.kind(start: in1, end: in1, copper: copper) == .sameLayer)
        #expect(PcbDrills.kind(start: 0x0100_0010, end: 0x0100_0010, copper: copper) == .unknown)
        let same = table.rows.filter { $0.kind == .sameLayer }
        #expect(same.count == 2 && same.allSatisfy { table.aspectRatio($0.group) == nil && $0.pair == nil && !$0.uncovered && $0.showRefusal == nil })
        #expect(table.pairs.allSatisfy { $0.types == 0 })
        let unknown = table.rows.first { $0.kind == .unknown }!
        #expect(unknown.showRefusal == "The span's layers are not in the board's copper stack, so the board does not draw these vias." && !unknown.group.drawn)
        // A stack row the renderer's copper stack lacks (a board whose layer list misses it) is not drawn either.
        var bare = Board()
        bare.layerStack = sixLayers()
        _ = bare.vias.append(Via(header: .init(layer: PcbLayer(0x0103_000F)), x: 0, y: 0, diameter: 100_000, holeSize: 40_000, startLayer: PcbLayer(top), endLayer: PcbLayer(in1)))
        #expect(ViaGroup.groups(bare).map(\.drawn) == [false])   // copperLayers falls back to Top and Bottom only
        #expect(table.row(matching: "Same layer")?.kind == .sameLayer && table.row(matching: "L3 – L3")?.group.start == in1)
    }

    /// A bottom blind span at 1:1 on a thick board: the separated pills move up together and stay inside the view.
    @Test func viaPillsStayAboveTheBottom() {
        func ticks(_ mm: Double) -> Int64 { Int64((mm / 2.54e-6).rounded()) }
        let layers = [row(0, "Top", .signal, ticks(0.018), id: 0x0100_0001), row(1, "Core", .core, ticks(3.926), "FR-4"),
                      row(2, "In1", .signal, ticks(0.018), id: 0x0100_0002), row(3, "PP", .prepreg, ticks(0.02), "1080"), row(4, "Bottom", .signal, ticks(0.018), id: 0x0100_FFFF)]
        let v = StackupCutawayGeometry.ViaOverlay(start: 2, end: 4, hole: 0.1, pad: 0.25, holeText: "⌀ 0.1 mm", padText: "0.25 mm")
        let size = CGSize(width: 620, height: 520)
        for mode in StackupCutawayGeometry.Mode.allCases {
            let g = StackupCutawayGeometry(layers: layers, mode: mode, size: size, selected: nil, via: v)
            #expect(g.pills.count == 2 && g.pills.allSatisfy { $0.centre.y - 7 >= 0 && $0.centre.y + 7 <= size.height }, "\(mode) \(g.pills.map(\.centre.y))")
            #expect(abs(g.pills[1].centre.y - g.pills[0].centre.y) >= 18 - 1e-9, "\(mode)")
        }
    }

    /// 1:1 with a thin stack and a large pad: the pad fits half the section, centred, and its pills stay in the view.
    @Test func oneToOneViaFitsTheView() {
        func ticks(_ mm: Double) -> Int64 { Int64((mm / 2.54e-6).rounded()) }
        let layers = [row(0, "Top", .signal, ticks(0.035), id: 0x0100_0001), row(1, "Core", .core, ticks(0.33), "FR-4"), row(2, "Bottom", .signal, ticks(0.035), id: 0x0100_FFFF)]
        let v = StackupCutawayGeometry.ViaOverlay(start: 0, end: 2, hole: 0.5, pad: 1, holeText: "⌀ 0.5 mm", padText: "1 mm")
        let size = CGSize(width: 620, height: 520)
        for mode in [StackupCutawayGeometry.Mode.scale, .section, .iso] {
            let g = StackupCutawayGeometry(layers: layers, mode: mode, size: size, selected: nil, via: v)
            let shapes = (g.barrel.map { [$0] } ?? []) + g.viaPads
            #expect(shapes.joined().allSatisfy { $0.x >= 0 && $0.x <= size.width && $0.y >= 0 && $0.y <= size.height }, "\(mode)")
            for pill in g.pills { #expect(pill.centre.x - 40 >= 0 && pill.centre.x + 40 <= size.width, "\(mode) \(pill.centre)") }
            if mode == .scale {
                let perMm = g.slabs.reduce(0) { $0 + $1.height } / (CGFloat(layers.reduce(0) { $0 + ($1.thicknessTicks ?? 0) }) * 2.54e-6)
                let pad = g.viaPads[0].map(\.x)
                #expect(abs((pad.max()! - pad.min()!) - perMm) < 1e-6 && pad.max()! - pad.min()! <= (size.width - 32 - StackupCutawayGeometry.labelColumn) / 2 + 1e-6)
            }
        }
    }

    /// A selection kept by identity (GUID, else layer id, else row) carries to a new version: the same layer at its new row, else
    /// its copper neighbour below, else above, else none.
    @Test func selectionCarriesByIdentity() {
        var stack = sixLayers()
        for i in stack.layers.indices { stack.layers[i].raw = [.init(key: "ID", value: "{G\(i)}")] }
        let facts = StackupLayerFacts(stack: stack), in1 = stack.layers[4]
        let kept = facts.selection(of: in1.id)
        #expect(kept?.layer == .guid("{G4}") && kept?.fallbacks == [.guid("{G6}"), .guid("{G2}")])
        // In1 moves down two rows: the same layer.
        var moved = stack
        moved.layers.insert(contentsOf: [stack.layers[0], stack.layers[1]].map { var l = $0; l.raw = [.init(key: "ID", value: "{NEW\($0.row)}")]; return l }, at: 0)
        for i in moved.layers.indices { moved.layers[i].row = i }
        #expect(StackupLayerFacts(stack: moved).row(of: StackupLayerFacts(stack: moved).carried(kept)) == 6)
        // In1 gone: In2 (below); In1 and In2 gone: GND (above); all gone: none.
        var gone = stack
        gone.layers.removeAll { $0.guid == "{G4}" }
        #expect(StackupLayerFacts(stack: gone).carried(kept)?.layer == .guid("{G6}"))
        gone.layers.removeAll { $0.guid == "{G6}" }
        #expect(StackupLayerFacts(stack: gone).carried(kept)?.layer == .guid("{G2}"))
        gone.layers.removeAll { $0.guid == "{G2}" }
        #expect(StackupLayerFacts(stack: gone).carried(kept) == nil)
        // Without a GUID, the layer id; without either, the row.
        #expect(StackupLayerFacts.Identity(sixLayers().layers[4]) == .layerID(0x0100_0002) && StackupLayerFacts.Identity(sixLayers().layers[3]) == .row(3))
    }

    /// Add / Delete Layer's cheap refusals: the editor's read-only reason first, copper only, the outer edges, full id ranges.
    @Test func layerEditRefusals() {
        let stack = sixLayers(), facts = StackupLayerFacts(stack: stack)
        var top = stack.layers[0], in1 = stack.layers[4]
        #expect(facts.addRefusal(in1, below: false, readOnly: "Read-only: rigid-flex") == "Read-only: rigid-flex")
        #expect(facts.addRefusal(in1, below: false, readOnly: nil) == "This layer has no saved identity to edit.")
        top.raw = [.init(key: "ID", value: "{T}")]; in1.raw = [.init(key: "ID", value: "{I}")]
        var bottom = stack.layers[10]; bottom.raw = [.init(key: "ID", value: "{B}")]
        #expect(facts.addRefusal(in1, below: false, readOnly: nil) == nil && facts.addRefusal(in1, below: true, readOnly: nil) == nil)
        #expect(facts.addRefusal(top, below: false, readOnly: nil) == "Nothing can be added above the top layer." && facts.addRefusal(top, below: true, readOnly: nil) == nil)
        #expect(facts.addRefusal(bottom, below: true, readOnly: nil) == "Nothing can be added below the bottom layer.")
        #expect(facts.addRefusal(stack.layers[3], below: true, readOnly: nil) == "Select a copper layer.")
        #expect(facts.deleteRefusal(top, readOnly: nil) == "The top and bottom layers cannot be deleted." && facts.deleteRefusal(in1, readOnly: nil) == nil)
        #expect(facts.dielectricBelow(in1)?.name == "PP 7628")
        // 30 Mid-Layers and 16 Internal Planes: nothing more to add.
        var full = [row(0, "Top", .signal, 1_000, id: 0x0100_0001)]
        for i in 1...30 { full.append(row(full.count, "S\(i)", .signal, 1_000, id: 0x0100_0001 + UInt32(i))) }
        for i in 1...16 { full.append(row(full.count, "P\(i)", .plane, 1_000, id: 0x0101_0000 + UInt32(i))) }
        full.append(row(full.count, "Bottom", .signal, 1_000, id: 0x0100_FFFF))
        full[1].raw = [.init(key: "ID", value: "{S1}")]
        let packed = StackupLayerFacts(stack: PcbLayerStack(source: nil, layers: full, drillPairs: [], raw: [], issues: []))
        #expect(!packed.canAdd(plane: false) && !packed.canAdd(plane: true))
        #expect(packed.addRefusal(full[1], below: true, readOnly: nil) == "The stack already has 30 Mid-Layers and 16 Internal Planes.")
    }

    /// The layer bar keeps the former layer bar's facts (Dk, placement, orientation, Layer ID), less the ones it already gives.
    @Test func layerBarKeepsTheFormerFacts() {
        var stack = sixLayers()
        stack.layers[0].componentPlacement = 1; stack.layers[0].copperOrientation = 0
        stack.layers[0].raw = [.init(key: "COMPONENTPLACEMENT", value: "1")]
        let info = StackupLayerFacts(stack: stack).info(stack.layers[0], unit: .mm, tracks: nil)
        let names = info.properties.map(\.name)
        #expect(names.contains("Layer ID") && names.contains("Component placement") && names.contains("Copper orientation") && names.contains("Copper weight"))
        #expect(!names.contains("Type") && !names.contains("Thickness") && Set(names).count == names.count)
        #expect(info.notes == ["Position 1 from the top"] && info.parameters.map(\.name) == ["COMPONENTPLACEMENT"])
        let core = StackupLayerFacts(stack: stack).info(stack.layers[3], unit: .mm, tracks: nil).properties.map(\.name)
        #expect(core.filter { $0 == "Material" }.count == 1 && core.contains("Dielectric constant") == (stack.layers[3].dielectricConstant != nil))
    }

    @Test func viaOverlayRunsThroughItsSpan() {
        let stack = sixLayers(), size = CGSize(width: 620, height: 520)
        let blind = StackupCutawayGeometry.ViaOverlay(start: 0, end: 4, hole: 0.1, pad: 0.25, holeText: "⌀ 0.1 mm", padText: "0.25 mm")
        for mode in StackupCutawayGeometry.Mode.allCases {
            let g = StackupCutawayGeometry(layers: stack.layers, mode: mode, size: size, selected: nil, via: blind)
            let barrel = try! #require(g.barrel)
            // From the top of L1 to the bottom of In1 (one vertical edge spans those rows' heights), a pad on each end row,
            // both pills inside the view.
            #expect(abs((barrel[3].y - barrel[0].y) - g.slabs[0...4].reduce(0) { $0 + $1.height }) < 1e-6, "\(mode)")
            #expect(g.viaPads.count == 2 && g.pills.map(\.text) == ["0.25 mm", "⌀ 0.1 mm"])
            for pill in g.pills { #expect(pill.centre.x > 0 && pill.centre.x < size.width && pill.centre.y > 0 && pill.centre.y < size.height, "\(mode)") }
            if mode == .scale {
                // 1:1: pad and hole at the thicknesses' points per mm.
                let perMm = g.slabs.reduce(0) { $0 + $1.height } / (CGFloat(stack.totalThicknessTicks) * 2.54e-6)
                func span(_ p: [CGPoint]) -> CGFloat { p.map(\.x).max()! - p.map(\.x).min()! }
                #expect(abs(span(barrel) - 0.1 * perMm) < 1e-6 && abs(span(g.viaPads[0]) - 0.25 * perMm) < 1e-6)
            }
        }
        #expect(StackupCutawayGeometry(layers: stack.layers, mode: .iso, size: size, selected: nil).barrel == nil)
    }

    /// Hole and pad read rounded (thousandths of a mm, hundredths of a mil) but group and keep the exact text by tick: 50,000 and
    /// 50,001 ticks are two via types that read alike, apart in the help.
    @Test func lengthsAreRoundedForReadingExactForHelp() {
        let posix = Locale(identifier: "en_US_POSIX")
        #expect(DrillTable.length(50_000, .mil, locale: enUS) == "5 mil" && DrillTable.length(50_001, .mil, locale: enUS) == "5.0001 mil")
        #expect(DrillTable.length(50_000, .mm, locale: enUS) == "0.127 mm" && DrillTable.length(50_001, .mm, locale: enUS) == "0.12700254 mm")
        #expect(DrillTable.display(118_110, .mm, locale: posix) == "0.300 mm" && DrillTable.display(118_110, .mil, locale: posix) == "11.81 mil")
        let b = board([(0x0100_0001, 0x0100_FFFF, 50_000, 100_000, nil), (0x0100_0001, 0x0100_FFFF, 50_001, 100_000, nil)])
        for unit in [LengthUnit.mil, .mm] {
            let table = DrillTable(stack: sixLayers(), groups: ViaGroup.groups(b), rules: [], unit: unit)
            #expect(table.rows.count == 2 && Set(table.rows.map(\.holeExact)).count == 2, "\(unit)")
        }
    }
}
