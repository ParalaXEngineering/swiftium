import Foundation
import SwiftiumModel
import Testing
@testable import SwiftiumDerived

// rules U6 (owner decision 2026-11-25): overlapping rules of one kind, the higher priority (the LOWER `PRIORITY` number) always
// wins, whatever their order in the Rules6 stream. One test per checked kind (or kind family sharing a parse function), on small
// generated boards, rules from the real Rules6 keys.
private let mil: Int64 = 10_000
private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), multi = PcbLayer(0x0103_000F), mech = PcbLayer(0x0102_000D)
private let mid1 = PcbLayer(0x0100_0002), mid2 = PcbLayer(0x0100_0003), plane1 = PcbLayer(0x0101_0001), topOverlay = PcbLayer(0x0103_0006)

private func rule(_ kind: String, _ name: String, priority: Int, scope1: String = "All", scope2: String = "All", _ fields: [String: String]) -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: kind, category: .init(kind: kind), name: name, enabled: true, priority: priority, comment: "",
                          scope1: scope1, scope2: scope2, constraints: [], raw: [])
    r.native = fields.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
    return r
}

/// A board with nets GND and SIG (net class Power: GND), components U1 and U2 at the origin (component class Power: U1); four copper
/// layers (saved drill pairs Top-Bottom and Top-Mid-Layer 1) with `inner`, Top, Internal Plane 1 (multiple nets) and Bottom with
/// `plane`, else Top and Bottom. `build` adds the objects.
private func board(inner: Bool = false, plane: Bool = false, _ build: (inout Board, NetID, NetID, ComponentID, ComponentID) -> Void) -> Board {
    var b = Board()
    let copper = inner ? [(top, "Top Layer"), (mid1, "Mid-Layer 1"), (mid2, "Mid-Layer 2"), (bottom, "Bottom Layer")]
        : plane ? [(top, "Top Layer"), (plane1, "Internal Plane 1"), (bottom, "Bottom Layer")] : [(top, "Top Layer"), (bottom, "Bottom Layer")]
    for (i, (layer, name)) in copper.enumerated() {
        b.layers.append(BoardLayer(layer: layer, name: name, stackPosition: i, planeNetName: layer == plane1 ? "(Multiple Nets)" : nil))
    }
    if inner {
        b.layerStack = PcbLayerStack(source: "V9_STACK_LAYER", layers: copper.enumerated().map { i, c in
            .init(row: i, name: c.1, layerID: c.0.rawValue, kind: .signal, material: nil, thicknessTicks: nil, dielectricConstant: nil, componentPlacement: nil, copperOrientation: nil, raw: [])
        }, drillPairs: ["TOP - BOTTOM", "TOP - MID1"], raw: [], issues: [])
    }
    let gnd = b.nets.append(Net(name: "GND")), sig = b.nets.append(Net(name: "SIG"))
    let u1 = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "P"))
    let u2 = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U2", pattern: "P"))
    var classes = PcbClasses()
    classes.netClasses = [.init(name: "Power", members: ["GND"])]
    classes.componentClasses = [.init(name: "Power", members: ["U1"])]
    b.classes = classes
    build(&b, gnd, sig, u1, u2)
    return b
}

/// A track on `layer` between two points in mil.
private func wire(_ x1: Int64, _ y1: Int64, _ x2: Int64, _ y2: Int64, net: NetID?, layer: PcbLayer = top, width: Int64 = 10, component: ComponentID? = nil,
                  polygon: PolygonID? = nil) -> Track {
    Track(header: .init(layer: layer, net: net, polygon: polygon, component: component), startX: x1 * mil, startY: y1 * mil, endX: x2 * mil, endY: y2 * mil, width: width * mil)
}

/// A via at `x` mil, 30 mil land, 15 mil hole.
private func hole(_ x: Int64, net: NetID?, from start: PcbLayer = top, to end: PcbLayer = bottom) -> Via {
    Via(header: .init(layer: multi, net: net), x: x * mil, y: 0, diameter: 30 * mil, holeSize: 15 * mil, startLayer: start, endLayer: end, removedLands: 0)
}

/// A square SMD pad `size` mil wide on Top at (x, y) mil.
private func smd(_ x: Int64, _ y: Int64 = 0, size: Int64 = 20, net: NetID?, component: ComponentID?) -> Pad {
    let land = PadShape(shape: 2, sizeX: size * mil, sizeY: size * mil)
    return Pad(header: .init(layer: top, net: net, component: component), designator: "1", x: x * mil, y: y * mil, top: land, middle: land, bottom: land,
               holeSize: 0, rotation: 0, plated: false, stackMode: 0)
}

/// A through-hole pad at (x, y) mil.
private func thPad(_ x: Int64, _ y: Int64, net: NetID?) -> Pad {
    let round = PadShape(shape: 1, sizeX: 20 * mil, sizeY: 20 * mil)
    return Pad(header: .init(layer: multi, net: net), designator: "1", x: x * mil, y: y * mil, top: round, middle: round, bottom: round,
               holeSize: 8 * mil, rotation: 0, plated: true, stackMode: 0)
}

/// A 20 mil square body of `c` around x mil, 100 mil tall.
private func body(_ b: inout Board, _ c: ComponentID, x: Int64) -> ComponentBody {
    let outline = b.contours.append(outline: [(-10, -10), (10, -10), (10, 10), (-10, 10)].map { ContourPoint(x: (x + $0.0) * mil, y: $0.1 * mil) })
    return ComponentBody(header: .init(layer: mech, component: c), contours: outline, standoffHeight: 0, overallHeight: 100 * mil)
}

/// The 1000 x 1000 mil Board6 outline of the BoardOutlineClearance board.
private let square = [ShapeVertex(x: 0, y: 0), ShapeVertex(x: 1000 * mil, y: 0), ShapeVertex(x: 1000 * mil, y: 1000 * mil), ShapeVertex(x: 0, y: 1000 * mil)]

private func check(_ board: Board, _ rules: [PcbRules.Rule], outline: [ShapeVertex] = []) -> [PcbRuleCheck.Result] {
    PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules, boardOutline: outline).results
}

/// The priority contract of one kind on `board`: a rule "Scoped" (scope `scope`) and a rule "All" whose scopes both match the board's
/// objects (and, `outside`, objects only the All rule matches). For both priority orders (the Scoped rule at PRIORITY 1 and All at
/// 2, then swapped), both limit assignments (Scoped `strict` and All `loose`, then the reverse), both stream orders and, for a
/// `binary` kind, the scope in scope 1 then in scope 2: the PRIORITY-1 rule governs the shared objects, reporting `count`
/// violations when its limits are the strict ones; the All rule reports the `outside` objects when its limits are strict. A kind
/// without limits passes `strict == loose`: the governing rule always reports.
private func expectPriority(_ board: Board, _ kind: String, scope: String, strict: [String: String], loose: [String: String], binary: Bool = false,
                            count: Int = 1, outside: Int = 0, outline: [ShapeVertex] = [], sourceLocation: SourceLocation = #_sourceLocation) {
    let limitless = strict == loose
    for scopedFirst in [true, false] {
        for scopedStrict in [true, false] {
            for slot in binary ? [1, 2] : [1] {
                let scoped = rule(kind, "Scoped", priority: scopedFirst ? 1 : 2, scope1: slot == 1 ? scope : "All", scope2: slot == 2 ? scope : "All", scopedStrict ? strict : loose)
                let all = rule(kind, "All", priority: scopedFirst ? 2 : 1, scopedStrict ? loose : strict)
                for stream in [[scoped, all], [all, scoped]] {
                    let results = Dictionary(uniqueKeysWithValues: check(board, stream, outline: outline).map { ($0.rule, $0) })
                    guard let s = results["Scoped"], let a = results["All"] else { Issue.record("\(kind): missing results", sourceLocation: sourceLocation); return }
                    let scopedHits = limitless || scopedStrict, allHits = limitless || !scopedStrict
                    let wantScoped = scopedFirst && scopedHits ? count : 0, wantAll = allHits ? (scopedFirst ? outside : count + outside) : 0
                    let label = "\(kind) \(scope) slot \(slot): Scoped PRIORITY \(scoped.priority!)\(scopedStrict ? " strict" : ""), stream \(stream.map(\.name))"
                    for r in [s, a] { if case .notChecked(let why) = r.status { Issue.record("\(label): \(r.rule) not checked: \(why)", sourceLocation: sourceLocation) } }
                    #expect(s.violationCount == wantScoped && a.violationCount == wantAll, "\(label): Scoped \(s.violationCount) (want \(wantScoped)), All \(a.violationCount) (want \(wantAll))",
                            sourceLocation: sourceLocation)
                }
            }
        }
    }
}

@Suite struct PcbRulePriorityTests {
    /// Clearance (binary): GND and SIG tracks 10 mil apart, GAP 15 against 5 mil.
    @Test func clearance() {
        let b = board { b, gnd, sig, _, _ in b.tracks.append(wire(0, 0, 100, 0, net: gnd)); b.tracks.append(wire(0, 20, 100, 20, net: sig)) }
        expectPriority(b, "Clearance", scope: "InNet('GND')", strict: ["GAP": "15mil"], loose: ["GAP": "5mil"], binary: true)
    }

    /// Width: a 10 mil GND track, minimum 15 against 5 mil.
    @Test func width() {
        let b = board { b, gnd, _, _, _ in b.tracks.append(wire(0, 0, 100, 0, net: gnd)) }
        expectPriority(b, "Width", scope: "InNetClass('Power')", strict: ["MINLIMIT": "15mil", "MAXLIMIT": "100mil"], loose: ["MINLIMIT": "5mil", "MAXLIMIT": "100mil"])
    }

    /// HoleSize and its legacy word MaxMinHoleSize: a 15 mil GND via hole, minimum 20 against 10 mil.
    @Test func holeSize() {
        let b = board { b, gnd, _, _, _ in b.vias.append(hole(0, net: gnd)) }
        for kind in ["HoleSize", "MaxMinHoleSize"] {
            expectPriority(b, kind, scope: "InNet('GND')", strict: ["MINLIMIT": "20mil", "MAXLIMIT": "100mil"], loose: ["MINLIMIT": "10mil", "MAXLIMIT": "100mil"])
        }
    }

    /// MinimumAnnularRing: a 7.5 mil ring, minimum 10 against 5 mil.
    @Test func annularRing() {
        let b = board { b, gnd, _, _, _ in b.vias.append(hole(0, net: gnd)) }
        expectPriority(b, "MinimumAnnularRing", scope: "InNetClass('Power')", strict: ["MINIMUMRING": "10mil"], loose: ["MINIMUMRING": "5mil"])
    }

    /// HoleToHoleClearance (binary): GND and SIG via holes 25 mil apart, GAP 30 against 20 mil.
    @Test func holeToHole() {
        let b = board { b, gnd, sig, _, _ in b.vias.append(hole(0, net: gnd)); b.vias.append(hole(40, net: sig)) }
        expectPriority(b, "HoleToHoleClearance", scope: "InNet('GND')", strict: ["GAP": "30mil"], loose: ["GAP": "20mil"], binary: true)
    }

    /// Height and its legacy word MaxMinHeight: U1 saves HEIGHT 80 mil, maximum 50 against 100 mil.
    @Test func height() {
        let b = board { b, _, _, u1, _ in
            try? b.components.update(u1, to: Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "P", height: 80 * mil))
            b.pads.append(smd(0, net: nil, component: u1))
        }
        for kind in ["Height", "MaxMinHeight"] {
            expectPriority(b, kind, scope: "InComponent('U1')", strict: ["MINHEIGHT": "0mil", "PREFHEIGHT": "40mil", "MAXHEIGHT": "50mil"],
                           loose: ["MINHEIGHT": "0mil", "PREFHEIGHT": "50mil", "MAXHEIGHT": "100mil"])
        }
    }

    /// ComponentClearance (binary): U1 and U2 bodies 40 mil apart, GAP 50 against 30 mil.
    @Test func componentClearance() {
        let b = board { b, _, _, u1, u2 in
            try? b.components.update(u2, to: Component(layer: top, x: 60 * mil, y: 0, rotation: 0, designator: "U2", pattern: "P"))
            b.pads.append(smd(0, net: nil, component: u1)); b.pads.append(smd(60, net: nil, component: u2))
            b.bodies.append(body(&b, u1, x: 0)); b.bodies.append(body(&b, u2, x: 60))
        }
        let fields = ["VERTICALGAP": "10mil", "COLLISIONCHECKMODE": "3"]
        expectPriority(b, "ComponentClearance", scope: "InComponentClass('Power')", strict: fields.merging(["GAP": "50mil"]) { $1 },
                       loose: fields.merging(["GAP": "30mil"]) { $1 }, binary: true)
    }

    /// RoutingVias and its legacy word RoutingViaStyle: a 30 mil GND via, minimum diameter 40 against 20 mil.
    @Test func routingVias() {
        let b = board { b, gnd, _, _, _ in b.vias.append(hole(0, net: gnd)) }
        for kind in ["RoutingVias", "RoutingViaStyle"] {
            expectPriority(b, kind, scope: "InNet('GND')", strict: ["MINWIDTH": "40mil"], loose: ["MINWIDTH": "20mil"])
        }
    }

    /// UnpouredPolygon: a modified (stale) GND polygon, modified forbidden against allowed.
    @Test func unpouredPolygon() {
        let b = board { b, gnd, _, _, _ in
            let outline = b.shapeOutlines.append([ShapeVertex(x: 0, y: 0), .init(x: 100 * mil, y: 0), .init(x: 100 * mil, y: 100 * mil), .init(x: 0, y: 100 * mil)])
            b.polygons.append(Polygon(layer: top, net: gnd, name: "P", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: outline, pourStale: true))
        }
        expectPriority(b, "UnpouredPolygon", scope: "InNet('GND')", strict: ["ALLOWUNPOURED": "FALSE"], loose: ["ALLOWUNPOURED": "TRUE"])
    }

    /// ViasUnderSMD: a via under U1's SMD pad, forbidden against allowed.
    @Test func viasUnderSmd() {
        let b = board { b, _, sig, u1, _ in
            b.pads.append(smd(0, net: sig, component: u1))
            b.vias.append(Via(header: .init(layer: multi, net: sig), x: 5 * mil, y: 0, diameter: 20 * mil, holeSize: 8 * mil, startLayer: top, endLayer: bottom))
        }
        expectPriority(b, "ViasUnderSMD", scope: "InComponent('U1')", strict: ["ALLOWED": "FALSE"], loose: ["ALLOWED": "TRUE"])
    }

    /// SMDToCorner: a 6 mil SIG pad, its track turning 5 mil out, distance 7.874 against 1 mil.
    @Test func smdToCorner() {
        let b = board { b, _, sig, u1, _ in
            b.pads.append(smd(0, size: 6, net: sig, component: u1))
            b.tracks.append(wire(0, 0, 5, 0, net: sig, width: 2)); b.tracks.append(wire(5, 0, 5, 10, net: sig, width: 2))
        }
        expectPriority(b, "SMDToCorner", scope: "InNet('SIG')", strict: ["DISTANCE": "78740"], loose: ["DISTANCE": "10000"])
    }

    /// AcuteAngle (a joint of two tracks of one net): a 30 degree GND joint, minimum 50 against 20 degrees.
    @Test func acuteAngle() {
        let b = board { b, gnd, _, _, _ in
            let arm = 100.0, r = 30 * Double.pi / 180
            b.tracks.append(wire(0, 0, 100, 0, net: gnd, width: 2))
            b.tracks.append(Track(header: .init(layer: top, net: gnd), startX: 0, startY: 0, endX: Int64((arm * cos(r) * Double(mil)).rounded()),
                                  endY: Int64((arm * sin(r) * Double(mil)).rounded()), width: 2 * mil))
        }
        expectPriority(b, "AcuteAngle", scope: "InNetClass('Power')", strict: ["MINIMUM": " 5.00000000000000E+0001", "CHECKTRACKSONLY": "FALSE"],
                       loose: ["MINIMUM": "20", "CHECKTRACKSONLY": "FALSE"])
    }

    /// LayerPairs: a GND via from Mid-Layer 1 to Mid-Layer 2 (no saved drill pair), enforced against not.
    @Test func layerPairs() {
        let b = board(inner: true) { b, gnd, _, _, _ in b.vias.append(hole(0, net: gnd, from: mid1, to: mid2)) }
        expectPriority(b, "LayerPairs", scope: "InNet('GND')", strict: ["ENFORCE": "TRUE"], loose: ["ENFORCE": "FALSE"])
    }

    /// RoutingLayers: a GND track on Mid-Layer 1, that layer off against every layer on.
    @Test func routingLayers() {
        let b = board(inner: true) { b, gnd, _, _, _ in b.tracks.append(wire(0, 0, 100, 0, net: gnd, layer: mid1)) }
        func layers(off: Bool) -> [String: String] {
            var f: [String: String] = [:]
            for layer in ["TOP LAYER"] + (1...30).map({ "MID LAYER \($0)" }) + ["BOTTOM LAYER"] { f[layer + "_V5"] = off && layer == "MID LAYER 1" ? "FALSE" : "TRUE" }
            return f
        }
        expectPriority(b, "RoutingLayers", scope: "InNetClass('Power')", strict: layers(off: true), loose: layers(off: false))
    }

    /// RoomDefinition (ConfineIn): U1 at (500, 500) mil, a room over 2000..3000 (U1 outside) against one over 0..1000 (inside).
    @Test func roomDefinition() {
        let b = board { b, _, _, u1, _ in
            try? b.components.update(u1, to: Component(layer: top, x: 500 * mil, y: 500 * mil, rotation: 0, designator: "U1", pattern: "P"))
            b.pads.append(smd(500, 500, net: nil, component: u1))
        }
        func room(_ x: Int64) -> [String: String] {
            var f = ["LAYER": "TOP", "CONFINEMENTSTYLE": "ConfineIn"]
            for (i, c) in [(x, 0), (x + 1000, 0), (x + 1000, 1000), (x, 1000), (x, 0)].enumerated() {
                f["KIND\(i)"] = "0"; f["VX\(i)"] = "\(c.0)mil"; f["VY\(i)"] = "\(c.1)mil"; f["CX\(i)"] = "0mil"; f["CY\(i)"] = "0mil"; f["R\(i)"] = "0mil"
                f["SA\(i)"] = " 0.00000000000000E+0000"; f["EA\(i)"] = " 0.00000000000000E+0000"
            }
            return f
        }
        expectPriority(b, "RoomDefinition", scope: "InComponent('U1')", strict: room(2000), loose: room(0))
    }

    /// Short-Circuit (binary): crossing GND and SIG tracks, forbidden against allowed.
    @Test func shortCircuit() {
        let b = board { b, gnd, sig, _, _ in b.tracks.append(wire(0, 0, 100, 0, net: gnd)); b.tracks.append(wire(50, -50, 50, 50, net: sig)) }
        expectPriority(b, "ShortCircuit", scope: "InNet('GND')", strict: ["ALLOWED": "FALSE"], loose: ["ALLOWED": "TRUE"], binary: true)
    }

    /// BoardOutlineClearance: a GND track 40 mil from the top edge of a 1000 mil square (a SIG one beside it), GAP 50 against 20 mil.
    @Test func boardOutlineClearance() {
        let b = board { b, gnd, sig, _, _ in b.tracks.append(wire(300, 955, 700, 955, net: gnd)); b.tracks.append(wire(100, 955, 250, 955, net: sig)) }
        expectPriority(b, "BoardOutlineClearance", scope: "InNet('GND')", strict: ["GAP": "50mil"], loose: ["GAP": "20mil"], outside: 1, outline: square)
    }

    /// NetAntennae: a 100 mil GND stub off a pad (a SIG one beside it), tolerance 50 against 200 mil.
    @Test func netAntennae() {
        let b = board { b, gnd, sig, _, _ in
            b.pads.append(smd(0, net: gnd, component: nil)); b.tracks.append(wire(0, 0, 110, 0, net: gnd))
            b.pads.append(smd(0, 200, net: sig, component: nil)); b.tracks.append(wire(0, 200, 110, 200, net: sig))
        }
        expectPriority(b, "NetAntennae", scope: "InNet('GND')", strict: ["NETANTENNAETOLERANCE": "50mil"], loose: ["NETANTENNAETOLERANCE": "200mil"], outside: 1)
    }

    /// Length and its legacy word MaxMinLength (per net): GND and SIG routed 1100 mil each, maximum 1000 against 2000 mil.
    @Test func length() {
        let b = board { b, gnd, sig, _, _ in b.tracks.append(wire(0, 0, 1100, 0, net: gnd)); b.tracks.append(wire(0, 100, 1100, 100, net: sig)) }
        for kind in ["Length", "MaxMinLength"] {
            expectPriority(b, kind, scope: "InNet('GND')", strict: ["MINLIMIT": "0mil", "MAXLIMIT": "1000mil", "USEDELAYUNITS": "FALSE"],
                           loose: ["MINLIMIT": "0mil", "MAXLIMIT": "2000mil", "USEDELAYUNITS": "FALSE"], outside: 1)
        }
    }

    /// MatchedLengths (per group, owner decision 2026-11-26: no exception): GND 1500 and SIG 1000 mil, one group under the
    /// winning rule, tolerance 200 against 1000 mil: SIG is the one violation.
    @Test func matchedLengths() {
        let b = board { b, gnd, sig, _, _ in b.tracks.append(wire(0, 0, 1500, 0, net: gnd)); b.tracks.append(wire(0, 100, 1000, 100, net: sig)) }
        func fields(_ tolerance: String) -> [String: String] {
            ["TOLERANCE": tolerance, "CHECKNETSINDIFFPAIR": "FALSE", "CHECKDIFFPAIRVSDIFFPAIR": "TRUE", "CHECKOTHERS": "TRUE", "CHECKXSIGNALS": "FALSE"]
        }
        expectPriority(b, "MatchedLengths", scope: "InNet('GND') or InNet('SIG')", strict: fields("200mil"), loose: fields("1000mil"))
    }

    /// DiffPairsRouting and its alias DifferentialPairsRouting (per saved pair, widths only): pairs PWR (GND, SIG) and LV, 10 mil
    /// tracks, Top minimum width 15 against 5 mil. The scope is a net scope: a pair keyword never gives a track its widths.
    @Test func diffPairsRouting() {
        let b = board { b, gnd, sig, _, _ in
            let lvP = b.nets.append(Net(name: "LV_P")), lvN = b.nets.append(Net(name: "LV_N"))
            b.classes.differentialPairs = [.init(name: "PWR", positiveNet: "GND", negativeNet: "SIG"), .init(name: "LV", positiveNet: "LV_P", negativeNet: "LV_N")]
            for (y, p, n) in [(Int64(0), gnd, sig), (500, lvP, lvN)] { b.tracks.append(wire(0, y, 1501, y, net: p)); b.tracks.append(wire(0, y + 20, 1000, y + 20, net: n)) }
        }
        // Each pair's two tracks: two width violations under 15 mil, none under 5.
        func fields(_ minWidth: String) -> [String: String] {
            ["MINLIMIT": "5mil", "MAXLIMIT": "20mil", "MOSTFREQGAP": "5mil", "MAXUNCOUPLEDLENGTH": "500mil", "IMPEDANCEPROFILEDRIVEN": "FALSE",
             "TOPLAYER_MINWIDTH": minWidth, "TOPLAYER_MAXWIDTH": "20mil"]
        }
        for kind in ["DiffPairsRouting", "DifferentialPairsRouting"] {
            expectPriority(b, kind, scope: "InNet('GND') or InNet('SIG')", strict: fields("15mil"), loose: fields("5mil"), count: 2, outside: 2)
        }
    }

    /// PlaneClearance and its legacy word PowerPlaneClearance: split regions GND (x 0..990 mil) and SIG (995..2000) on Internal
    /// Plane 1; a SIG via joined to its region 2.5 mil from the GND region, a GND via the same from the SIG region; 10 against 1 mil.
    @Test func planeClearance() {
        let b = board(plane: true) { b, gnd, sig, _, _ in
            for (x0, x1, net) in [(Int64(0), Int64(990), gnd), (995, 2000, sig)] {
                let outline = b.shapeOutlines.append([ShapeVertex(x: x0 * mil, y: -500 * mil), .init(x: x1 * mil, y: -500 * mil), .init(x: x1 * mil, y: 500 * mil), .init(x: x0 * mil, y: 500 * mil)])
                b.polygons.append(Polygon(layer: plane1, net: net, name: "", isSplitPlane: true, hatchStyle: "", trackWidth: 0, shelved: false, outline: outline))
            }
            b.vias.append(hole(1000, net: sig)); b.vias.append(hole(985, net: gnd))
        }
        for kind in ["PlaneClearance", "PowerPlaneClearance"] {
            expectPriority(b, kind, scope: "InNet('SIG')", strict: ["CLEARANCE": "10mil"], loose: ["CLEARANCE": "1mil"], outside: 1)
        }
    }

    /// PolygonConnect (binary: land and pour): a GND via and a GND through-hole pad, each in a 10 mil void of a solid GND pour with
    /// four 10 mil spokes; NoConnect (every touching land breaks it) against Relief 4 / 10 / 10 (clean).
    @Test func polygonConnect() {
        let b = board { b, gnd, _, _, _ in
            let outline = b.shapeOutlines.append([ShapeVertex(x: -200 * mil, y: -200 * mil), .init(x: 200 * mil, y: -200 * mil), .init(x: 200 * mil, y: 200 * mil), .init(x: -200 * mil, y: 200 * mil)])
            let pour = b.polygons.append(Polygon(layer: top, net: gnd, name: "GND pour", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: outline))
            b.vias.append(hole(-100, net: gnd)); b.pads.append(thPad(100, 0, net: gnd))
            var voids: [[ContourPoint]] = []
            for (x, radius) in [(Int64(-100), 25.0), (100, 20)] {  // land radius + 10 mil, clockwise
                voids.append((0..<64).reversed().map { k in
                    let a = Double(k) * .pi / 32
                    return ContourPoint(x: Int64(((Double(x) + radius * cos(a)) * Double(mil)).rounded()), y: Int64((radius * sin(a) * Double(mil)).rounded()))
                })
                for (dx, dy) in [(Int64(50), Int64(0)), (0, 50), (-50, 0), (0, -50)] { b.tracks.append(wire(x, 0, x + dx, dy, net: gnd, polygon: pour)) }
            }
            let square = [ContourPoint(x: -190 * mil, y: -190 * mil), .init(x: 190 * mil, y: -190 * mil), .init(x: 190 * mil, y: 190 * mil), .init(x: -190 * mil, y: 190 * mil)]
            b.regions.append(Region(header: .init(layer: top, net: gnd, polygon: pour), kind: 0, contours: b.contours.append(outline: square, holes: voids)))
        }
        func fields(_ style: String) -> [String: String] {
            ["CONNECTSTYLE": style, "RELIEFENTRIES": "4", "RELIEFCONDUCTORWIDTH": "10mil", "AIRGAPWIDTH": "10mil", "POLYGONRELIEFANGLE": "90 Angle"]
        }
        expectPriority(b, "PolygonConnect", scope: "IsVia", strict: fields("NoConnect"), loose: fields("Relief"), binary: true, outside: 1)
    }

    /// MinimumSolderMaskSliver (binary): GND and SIG pad openings 10 mil apart (no expansion), minimum 15 against 5 mil.
    @Test func solderMaskSliver() {
        let b = board { b, gnd, sig, _, _ in
            b.maskRules = [PCBMaskRule(paste: false, name: "SolderMaskExpansion", expansion: 0)]
            b.pads.append(smd(0, net: gnd, component: nil)); b.pads.append(smd(30, net: sig, component: nil))
        }
        expectPriority(b, "MinimumSolderMaskSliver", scope: "InNet('GND')", strict: ["MINSOLDERMASKWIDTH": "15mil"], loose: ["MINSOLDERMASKWIDTH": "5mil"], binary: true)
    }

    /// SilkToSolderMaskClearance and its legacy word SilkscreenOverComponentPads (binary): a 2 mil silk track 4 mil from a GND pad's
    /// opening, measured to the opening, 10 against 2 mil.
    @Test func silkToSolderMask() {
        let b = board { b, gnd, _, _, _ in
            b.maskRules = [PCBMaskRule(paste: false, name: "SolderMaskExpansion", expansion: 0)]
            b.pads.append(smd(0, net: gnd, component: nil)); b.tracks.append(wire(15, -20, 15, 20, net: nil, layer: topOverlay, width: 2))
        }
        for kind in ["SilkToSolderMaskClearance", "SilkscreenOverComponentPads"] {
            expectPriority(b, kind, scope: "InNet('GND')", strict: ["MINSILKSCREENTOMASKGAP": "10mil", "CLEARANCETOEXPOSEDCOPPER": "FALSE"],
                           loose: ["MINSILKSCREENTOMASKGAP": "2mil", "CLEARANCETOEXPOSEDCOPPER": "FALSE"], binary: true)
        }
    }

    /// SilkToSilkClearance (binary, a text in each pair): U1's 2 mil silk track about 11 mil from U2's 10 mil stroke text, 15 against 5 mil.
    @Test func silkToSilk() {
        let b = board { b, _, _, u1, u2 in
            b.tracks.append(wire(0, -20, 0, 20, net: nil, layer: topOverlay, width: 2, component: u1))
            b.texts.append(PcbText(header: .init(layer: topOverlay, component: u2), x: 12 * mil, y: 0, height: 10 * mil, strokeWidth: mil, rotation: 0,
                                   mirrored: false, kind: 0, font: "", text: "U2", isDesignator: false, strokeFont: 1))
        }
        expectPriority(b, "SilkToSilkClearance", scope: "InComponent('U1')", strict: ["SILKTOSILKCLEARANCE": "15mil"], loose: ["SILKTOSILKCLEARANCE": "5mil"], binary: true)
    }

    /// SilkToBoardRegionClearance (gap 0, no limits; the governing rule reports): U1's silk track and a free one across the top edge
    /// of a 1000 mil square.
    @Test func silkToBoardRegion() {
        let b = board { b, _, _, u1, _ in
            b.tracks.append(wire(100, 900, 100, 1100, net: nil, layer: topOverlay, component: u1)); b.tracks.append(wire(300, 900, 300, 1100, net: nil, layer: topOverlay))
        }
        let fields = ["RULEKIND": "SilkToBoardRegionClearance"]
        expectPriority(b, "SilkToBoardRegionClearance", scope: "InComponent('U1')", strict: fields, loose: fields, outside: 1, outline: square)
    }

    /// Creepage (binary): GND and SIG tracks 10 mil apart inside a 1000 mil square, DISTANCE 15 against 5 mil.
    @Test func creepage() {
        let b = board { b, gnd, sig, _, _ in b.tracks.append(wire(100, 100, 900, 100, net: gnd)); b.tracks.append(wire(100, 120, 900, 120, net: sig)) }
        expectPriority(b, "Creepage", scope: "InNet('GND')", strict: ["DISTANCE": "15mil"], loose: ["DISTANCE": "5mil"], binary: true, outline: square)
    }

    /// Un-Routed Net refusals: an invalid scope at PRIORITY 1 is not checked and shadows All (partial, its reason); an unknown scope
    /// makes its rule partial and shadows All the same. The broken net is reported by All in both (a refused or unknown rule
    /// matches no net).
    @Test func unroutedNetRefusalsShadow() {
        let b = board { b, gnd, _, _, _ in b.pads.append(thPad(0, 0, net: gnd)); b.pads.append(thPad(100, 0, net: gnd)) }
        for (scope, why) in [("InNet(", "is not checked"), ("IsBGA", "has unknown scope matches")] {
            let first = rule("UnRoutedNet", "First", priority: 1, scope1: scope, [:]), all = rule("UnRoutedNet", "All", priority: 2, [:])
            for stream in [[first, all], [all, first]] {
                let r = Dictionary(uniqueKeysWithValues: check(b, stream).map { ($0.rule, $0) })
                guard let f = r["First"], let a = r["All"] else { Issue.record("\(scope): missing results"); continue }
                if scope == "InNet(" {
                    guard case .notChecked(let reason) = f.status else { Issue.record("\(scope): First is \(f.status)"); continue }
                    #expect(reason.contains("scope 1 is invalid"), "\(reason)")
                } else {
                    guard case .partial(let reason) = f.status else { Issue.record("\(scope): First is \(f.status)"); continue }
                    #expect(reason.contains("scope 1 is unknown"), "\(reason)")
                }
                guard case .partial(let shadow) = a.status else { Issue.record("\(scope): All is \(a.status)"); continue }
                #expect(shadow.contains("the higher-priority rule First \(why)") && a.violationCount == 1, "\(scope): \(a)")
            }
        }
    }

    /// Un-Routed Net (no limits; the governing rule reports): a broken net under the first rule whose scope matches the net (GND's
    /// line under InNet('GND') at PRIORITY 1, SIG's always under All); dead copper under the first rule whose scope matches the
    /// object (the no-net track under IsTrack at PRIORITY 1, the no-net via always under All).
    @Test func unroutedNet() {
        let nets = board { b, gnd, sig, _, _ in
            b.pads.append(thPad(0, 0, net: gnd)); b.pads.append(thPad(100, 0, net: gnd))
            b.pads.append(thPad(0, 200, net: sig)); b.pads.append(thPad(100, 200, net: sig))
        }
        expectPriority(nets, "UnRoutedNet", scope: "InNet('GND')", strict: [:], loose: [:], outside: 1)
        let dead = board { b, _, _, _, _ in
            b.tracks.append(wire(0, 0, 100, 0, net: nil))
            b.vias.append(Via(header: .init(layer: multi), x: 500 * mil, y: 0, diameter: 20 * mil, holeSize: 8 * mil, startLayer: top, endLayer: bottom))
        }
        expectPriority(dead, "UnRoutedNet", scope: "IsTrack", strict: [:], loose: [:], outside: 1)
    }

    /// Un-Routed Net live: breaking and joining nets under two scoped rules keeps the advanced state equal to a fresh run, each
    /// net's line under its own rule.
    @Test func unroutedNetAdvancedEqualsAFreshRun() throws {
        let (board, a, _) = connectedBoard()
        let rules = [rule("UnRoutedNet", "All", priority: 2, [:]), rule("UnRoutedNet", "A", priority: 1, scope1: "InNet('A')", [:])]
        var state = fresh(board, rules), current = board
        let steps: [(String, BoardDelta, [Int])] = [
            ("remove the bottom track: A breaks", BoardDelta(removed: [PrimitiveRef(.tracks, 2)]), [0, 1]),
            ("remove Track(1): B breaks", BoardDelta(removed: [PrimitiveRef(.tracks, 1)]), [1, 1]),
            ("join A again", BoardDelta(added: [.init(.track(track(100, 0, 300, 0, net: a, layer: PcbLayer(0x0100_FFFF))))]), [1, 0]),
        ]
        for (label, delta, counts) in steps {
            let next = try delta.applied(to: current).board
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, rules)
            expectSameViolations(advanced.violations, reference.violations, label)
            expectSameCounts(advanced, reference, label)
            #expect(advanced.report().results == reference.report().results, "\(label)")
            #expect(advanced.report().results.map(\.violationCount) == counts, "\(label): \(advanced.report().results)")
            state = advanced; current = next
        }
    }
}
