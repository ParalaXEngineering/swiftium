import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

// B3 rules U1: ViasUnderSMD and SMDToCorner on generated boards, rules from the real Rules6 keys (and §5.18
// §3.45 `ALLOWED` and §3.18 `DISTANCE`, a raw tick count).
private let mil: Int64 = 10_000
private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), multi = PcbLayer(0x0103_000F)
/// 7.874 mil, as Altium saves 0.2 mm.
private let minimum = "78740"

private func rule(_ name: String, kind: String, priority: Int = 1, scope1: String = "All", _ fields: [String: String]) -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: kind, category: .init(kind: kind), name: name, enabled: true, priority: priority, comment: "",
                          scope1: scope1, scope2: "All", constraints: [], raw: [])
    r.native = fields.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
    return r
}

private func vias(_ name: String = "Vias", priority: Int = 1, scope1: String = "All", allowed: String? = "FALSE") -> PcbRules.Rule {
    rule(name, kind: "ViasUnderSMD", priority: priority, scope1: scope1, allowed.map { ["ALLOWED": $0] } ?? ["NAME": name])
}

private func corner(_ name: String = "Corner", priority: Int = 1, scope1: String = "All", distance: String? = minimum) -> PcbRules.Rule {
    rule(name, kind: "SMDToCorner", priority: priority, scope1: scope1, distance.map { ["DISTANCE": $0] } ?? ["NAME": name])
}

/// A two-layer board with nets SIG and GND and components U1 and U2; `build` adds the copper.
private func board(_ build: (inout Board, NetID, NetID, ComponentID, ComponentID) -> Void) -> Board {
    var b = Board()
    b.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0)); b.layers.append(BoardLayer(layer: bottom, name: "Bottom Layer", stackPosition: 1))
    let sig = b.nets.append(Net(name: "SIG")), gnd = b.nets.append(Net(name: "GND"))
    let u1 = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "P"))
    let u2 = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U2", pattern: "P"))
    build(&b, sig, gnd, u1, u2)
    return b
}

/// A square SMD pad `size` mil wide on `layer` at (x, y) mil.
private func smd(_ x: Int64, _ y: Int64 = 0, size: Int64 = 20, net: NetID?, component: ComponentID?, layer: PcbLayer = top, designator: String = "3") -> Pad {
    let land = PadShape(shape: 2, sizeX: size * mil, sizeY: size * mil)
    return Pad(header: .init(layer: layer, net: net, component: component), designator: designator, x: x * mil, y: y * mil, top: land, middle: land, bottom: land,
               holeSize: 0, rotation: 0, plated: false, stackMode: 0)
}

/// A 20 mil through via with an 8 mil hole at (x, y) in ticks.
private func via(ticks x: Int64, _ y: Int64 = 0, net: NetID? = nil) -> Via {
    Via(header: .init(layer: multi, net: net), x: x, y: y, diameter: 20 * mil, holeSize: 8 * mil, startLayer: top, endLayer: bottom)
}

/// A 2 mil track on `layer` between two points in ticks.
private func wire(_ a: (Int64, Int64), _ b: (Int64, Int64), net: NetID?, layer: PcbLayer = top) -> Track {
    Track(header: .init(layer: layer, net: net), startX: a.0, startY: a.1, endX: b.0, endY: b.1, width: 2 * mil)
}

private func check(_ board: Board, _ rules: PcbRules.Rule...) -> [PcbRuleCheck.Result] {
    PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules).results
}

private func refs(_ v: PcbRuleCheck.Violation) -> [PrimitiveRef] { v.objects.compactMap { if case .primitive(_, let r) = $0 { r } else { nil } } }

@Suite struct PcbSmdCheckTests {
    /// A 20 mil SMD pad at the origin: a via overlapping it (x 15 mil) and one touching it (x 20 mil) are violations, one 1 mil clear
    /// (x 21 mil) is not; keyed by pad and via, the pad listed first, at the via centre, worded with the pad's name and layer.
    @Test func viaUnderPad() throws {
        let b = board { b, sig, _, u1, _ in
            b.pads.append(smd(0, net: sig, component: u1))
            for x in [15, 20, 21] { b.vias.append(via(ticks: Int64(x) * mil)) }
        }
        #if DEBUG  // WorkCount counts only in Debug
        WorkCount.track(b.document)
        defer { WorkCount.untrack(b.document) }
        #endif
        let r = check(b, vias())[0]
        #expect(r.status == .checked && r.objectsTested == 1 && r.violationCount == 2, "\(r)")
        let found = Dictionary(uniqueKeysWithValues: r.violations.map { (refs($0)[1], $0) })
        #expect(found[PrimitiveRef(.vias, 2)] == nil)
        let v = try #require(found[PrimitiveRef(.vias, 0)])
        #expect(refs(v) == [PrimitiveRef(.pads, 0), PrimitiveRef(.vias, 0)] && v.layer == top && v.location.x == Double(15 * mil) && v.measured == 0)
        #expect(PcbRuleCheck.sentence(v, kind: "ViasUnderSMD") == "Via under SMD pad U1-3 on Top Layer")
        #expect(found[PrimitiveRef(.vias, 1)] != nil, "touching is a violation")
        #if DEBUG
        #expect(WorkCount.count(.drcSmd, b.document) == 1)
        #endif
    }

    /// ALLOWED TRUE: clean, still tested; absent: FALSE (Guess); unreadable: refused, shadowing the rule below; a through-hole pad
    /// and a pad on the other side are not tested or not under the via's land; a waiver of the pair waives it.
    @Test func allowedAndRefusals() {
        var b = board { b, sig, _, u1, _ in
            b.pads.append(smd(0, net: sig, component: u1)); b.vias.append(via(ticks: 15 * mil))
            b.pads.append(Pad(header: .init(layer: multi, net: sig), designator: "1", x: 100 * mil, y: 0, top: PadShape(shape: 1, sizeX: 20 * mil, sizeY: 20 * mil),
                              middle: PadShape(shape: 1, sizeX: 20 * mil, sizeY: 20 * mil), bottom: PadShape(shape: 1, sizeX: 20 * mil, sizeY: 20 * mil),
                              holeSize: 8 * mil, rotation: 0, plated: true, stackMode: 0))
            b.vias.append(via(ticks: 105 * mil))
        }
        let allowed = check(b, vias(allowed: "true"))[0]
        #expect(allowed.status == .checked && allowed.objectsTested == 1 && allowed.violationCount == 0, "\(allowed)")
        #expect(check(b, vias(allowed: nil))[0].violationCount == 1)
        let r = check(b, vias("Bad", allowed: "maybe"), vias("Next", priority: 2))
        #expect(r[0].status == .notChecked(reason: "ALLOWED MAYBE is unreadable") && r[0].violationCount == 0, "\(r[0])")
        guard case .partial(let why) = r[1].status else { Issue.record("shadowed rule is \(r[1].status)"); return }
        #expect(why.contains("the higher-priority rule Bad is not checked") && r[1].violationCount == 1, "\(r[1])")
        b.waivedViolations = [PCBWaivedViolation(rule: 1, objects: [.init(kind: "Pad", index: 0), .init(kind: "Via", index: 0)])]
        #expect(check(b, vias())[0].violationCount == 0)
    }

    /// A 6 mil pad at the origin, a track out to x 5 mil turning up there: one violation, measured 5 mil, at the corner, keyed by
    /// pad and track; a corner exactly at 7.874 mil is clean.
    @Test func cornerDistance() throws {
        for (x, count) in [(5 * mil, 1), (78740, 0), (78740 - 50, 1)] {
            let b = board { b, sig, _, u1, _ in
                b.pads.append(smd(0, size: 6, net: sig, component: u1))
                b.tracks.append(wire((0, 0), (x, 0), net: sig)); b.tracks.append(wire((x, 0), (x, 10 * mil), net: sig))
            }
            let r = check(b, corner())[0]
            #expect(r.status == .checked && r.objectsTested == 1 && r.violationCount == count, "\(x): \(r)")
            guard x == 5 * mil else { continue }
            let v = try #require(r.violations.first)
            #expect(refs(v) == [PrimitiveRef(.pads, 0), PrimitiveRef(.tracks, 0)] && v.measured == Double(5 * mil) && v.required == 78740 && v.location.x == Double(5 * mil))
            #expect(PcbRuleCheck.sentence(v, kind: "SMDToCorner") == "Corner 5 mil from SMD pad U1-3 is below the 7.874 mil minimum")
            // drc-view U3: the pad's centre to the corner.
            let c = try #require(v.closest)
            #expect(closestHolds(v) && c.a == ScenePoint(x: 0, y: 0) && c.b == ScenePoint(x: Double(5 * mil), y: 0), "\(c)")
        }
    }

    /// The chain walk: a collinear continuation walks on to the turn (6 mil); a via of the net at the turn leaves the layer (clean);
    /// three tracks meeting is a corner even with a collinear one; a chain ending straight is clean; an arc joining is a corner;
    /// another net's turning track does not stop the walk.
    @Test func chainWalk() {
        func run(_ build: (inout Board, NetID, NetID) -> Void) -> PcbRuleCheck.Result {
            check(board { b, sig, gnd, u1, _ in b.pads.append(smd(0, size: 6, net: sig, component: u1)); build(&b, sig, gnd) }, corner())[0]
        }
        let collinear = run { b, sig, _ in
            b.tracks.append(wire((0, 0), (4 * mil, 0), net: sig)); b.tracks.append(wire((4 * mil, 0), (6 * mil, 0), net: sig))
            b.tracks.append(wire((6 * mil, 0), (6 * mil, 10 * mil), net: sig))
        }
        #expect(collinear.violationCount == 1 && collinear.violations.first?.measured == Double(6 * mil), "\(collinear)")
        let throughVia = run { b, sig, _ in
            b.tracks.append(wire((0, 0), (5 * mil, 0), net: sig)); b.tracks.append(wire((5 * mil, 0), (5 * mil, 10 * mil), net: sig))
            b.vias.append(via(ticks: 5 * mil, net: sig))
        }
        #expect(throughVia.objectsTested == 1 && throughVia.violationCount == 0, "\(throughVia)")
        let three = run { b, sig, _ in
            b.tracks.append(wire((0, 0), (5 * mil, 0), net: sig)); b.tracks.append(wire((5 * mil, 0), (20 * mil, 0), net: sig))
            b.tracks.append(wire((5 * mil, 0), (5 * mil, 10 * mil), net: sig))
        }
        #expect(three.violationCount == 1 && three.violations.first?.measured == Double(5 * mil), "\(three)")
        let straight = run { b, sig, _ in b.tracks.append(wire((0, 0), (20 * mil, 0), net: sig)) }
        #expect(straight.violationCount == 0, "\(straight)")
        let arc = run { b, sig, _ in
            b.tracks.append(wire((0, 0), (5 * mil, 0), net: sig))
            b.arcs.append(Arc(header: .init(layer: top, net: sig), centerX: 5 * mil, centerY: 5 * mil, radius: 5 * mil, startAngle: 270, endAngle: 360, width: 2 * mil))
        }
        #expect(arc.violationCount == 1 && arc.violations.first?.measured == Double(5 * mil), "\(arc)")
        let otherNet = run { b, sig, gnd in b.tracks.append(wire((0, 0), (20 * mil, 0), net: sig)); b.tracks.append(wire((20 * mil, 0), (20 * mil, 10 * mil), net: gnd)) }
        #expect(otherNet.violationCount == 0, "\(otherNet)")
    }

    /// DISTANCE missing, with a unit suffix (not a raw tick count) or negative refuses the rule and shadows the one below.
    @Test func cornerRefusals() {
        let b = board { b, sig, _, u1, _ in
            b.pads.append(smd(0, size: 6, net: sig, component: u1))
            b.tracks.append(wire((0, 0), (5 * mil, 0), net: sig)); b.tracks.append(wire((5 * mil, 0), (5 * mil, 10 * mil), net: sig))
        }
        for distance in [nil, "7.874mil", "-5"] {
            let r = check(b, corner("Bad", distance: distance), corner("Next", priority: 2))
            #expect(r[0].status == .notChecked(reason: "DISTANCE is missing, unreadable or negative"), "\(String(describing: distance)): \(r[0])")
            #expect(r[1].violationCount == 1 && r[1].status != .checked, "\(String(describing: distance)): \(r[1])")
        }
    }

    /// The first rule by priority whose scope 1 matches a pad governs it: InNet and InComponent at priority 1 before All decide both
    /// ways (strict above loose and loose above strict), for both kinds.
    @Test func scopes() {
        let b = board { b, sig, gnd, u1, u2 in
            b.pads.append(smd(0, net: sig, component: u1)); b.vias.append(via(ticks: 15 * mil))
            b.pads.append(smd(200, net: gnd, component: u2)); b.vias.append(via(ticks: 215 * mil))
            b.pads.append(smd(400, size: 6, net: sig, component: u1, designator: "4"))
            b.tracks.append(wire((400 * mil, 0), (405 * mil, 0), net: sig)); b.tracks.append(wire((405 * mil, 0), (405 * mil, 10 * mil), net: sig))
            b.pads.append(smd(600, size: 6, net: gnd, component: u2, designator: "4"))
            b.tracks.append(wire((600 * mil, 0), (605 * mil, 0), net: gnd)); b.tracks.append(wire((605 * mil, 0), (605 * mil, 10 * mil), net: gnd))
        }
        for scope in ["InNet('SIG')", "InComponent('U1')"] {
            // Strict first: the SIG / U1 pads break it, the others pass the loose rule.
            var r = check(b, vias("Strict", scope1: scope), vias("Loose", priority: 2, allowed: "TRUE"))
            #expect(r[0].objectsTested == 2 && r[0].violationCount == 1 && r[1].objectsTested == 2 && r[1].violationCount == 0, "\(scope): \(r)")
            #expect(r[0].violations.first.map(refs)?.first == PrimitiveRef(.pads, 0), "\(scope)")
            // Allowed first: the other pads break the All rule.
            r = check(b, vias("Allow", scope1: scope, allowed: "TRUE"), vias("All", priority: 2))
            #expect(r[0].violationCount == 0 && r[1].violationCount == 1 && r[1].violations.first.map(refs)?.first == PrimitiveRef(.pads, 1), "\(scope): \(r)")
            r = check(b, corner("Strict", scope1: scope), corner("Loose", priority: 2, distance: "10000"))
            #expect(r[0].objectsTested == 2 && r[0].violationCount == 1 && r[1].violationCount == 0, "\(scope): \(r)")
            r = check(b, corner("Loose", scope1: scope, distance: "10000"), corner("Strict", priority: 2))
            #expect(r[0].violationCount == 0 && r[1].violationCount == 1 && r[1].violations.first.map(refs)?.first == PrimitiveRef(.pads, 3), "\(scope): \(r)")
        }
    }

    /// Unary kinds say "Objects tested".
    @Test func unaryKinds() {
        #expect(PcbRuleCheck.unary("ViasUnderSMD") && PcbRuleCheck.unary("SMDToCorner") && PcbRuleCheck.unary("smdtocorner"))
    }

    /// Live: moving a via onto and off a pad, extending a chain into a corner, a via landing on and leaving the corner, moving and
    /// removing the pad, a turn two tracks down the chain, moving a middle track (the corner moves) and removing it keep the advanced
    /// state equal to a fresh run (violations, objects tested); every preview entry is the fresh run's and every entry the advance
    /// adds or changes is previewed. DISTANCE 50 mil, so a corner down the chain is a violation.
    @Test func advancedAndPreviewEqualAFreshRun() throws {
        let rules = [rule("Clr", kind: "Clearance", ["GAP": "1mil"]), vias(), corner(distance: "500000")]
        var current = board { b, sig, gnd, u1, u2 in
            b.pads.append(smd(0, size: 6, net: sig, component: u1)); b.tracks.append(wire((0, 0), (5 * mil, 0), net: sig))
            b.pads.append(smd(200, net: gnd, component: u2)); b.vias.append(via(ticks: 300 * mil, net: gnd))
        }
        let sig = try #require(NetID(current.document, 0)), gnd = try #require(NetID(current.document, 1))
        var state = fresh(current, rules)
        #expect(state.report().results[1].objectsTested == 2 && state.report().results[2].objectsTested == 2 && state.report().results[2].violationCount == 0)
        let steps: [(String, BoardDelta)] = [
            ("via onto the pad", BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(via(ticks: 210 * mil, net: gnd))])),
            ("via off the pad", BoardDelta(changed: [PrimitiveRef(.vias, 0): .via(via(ticks: 300 * mil, net: gnd))])),
            ("turn at the chain end", BoardDelta(added: [.init(.track(wire((5 * mil, 0), (5 * mil, 10 * mil), net: sig)))])),
            ("via at the corner", BoardDelta(added: [.init(.via(via(ticks: 5 * mil, net: sig)))])),
            ("via leaves the corner", BoardDelta(removed: [PrimitiveRef(.vias, 1)])),
            ("straighten the turn", BoardDelta(changed: [PrimitiveRef(.tracks, 1): .track(wire((5 * mil, 0), (20 * mil, 0), net: sig))])),
            ("move the pad onto the via", BoardDelta(changed: [PrimitiveRef(.pads, 1): .pad(smd(300, net: gnd, component: ComponentID(current.document, 1)))])),
            ("remove the pad", BoardDelta(removed: [PrimitiveRef(.pads, 1)])),
            ("a turn two tracks down", BoardDelta(added: [.init(.track(wire((20 * mil, 0), (30 * mil, 0), net: sig))), .init(.track(wire((30 * mil, 0), (30 * mil, 10 * mil), net: sig)))])),
            ("move a middle track: the corner moves", BoardDelta(changed: [PrimitiveRef(.tracks, 2): .track(wire((20 * mil, 0), (20 * mil, 10 * mil), net: sig))])),
            ("remove the turning track", BoardDelta(removed: [PrimitiveRef(.tracks, 2)])),
        ]
        var seen = Set<Int>()
        for (label, delta) in steps {
            let before = state.violations, preview = state.preview(delta)
            let next = try delta.applied(to: current).board
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, rules)
            expectSameViolations(advanced.violations, reference.violations, label)
            expectSameCounts(advanced, reference, label)
            let previewed = Dictionary(preview.filter { $0.key.rule > 0 }.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
            expectSameViolations(previewed, reference.violations.filter { previewed[$0.key] != nil }, "preview: \(label)")
            let added = advanced.violations.filter { before[$0.key] != $0.value && $0.key.rule > 0 }
            expectSameViolations(previewed.filter { added[$0.key] != nil }, added, "preview covers the advance: \(label)")
            if label.hasPrefix("move a middle track") { #expect(advanced.violations.values.contains { $0.key.rule == 2 && abs($0.measured - Double(20 * mil)) < 1 }, "the corner moved to 20 mil") }
            seen.formUnion(advanced.violations.keys.map(\.rule))
            state = advanced; current = next
        }
        #expect(seen.isSuperset(of: [1, 2]), "both kinds were met: \(seen)")
    }

    /// Corpus perf (Urukul, SMDToCorner 78740, 3671 SMD pads): a track of the net with the most SMD pads, ending at one, moved 1 mil;
    /// the preview and the advance under the board's SMD rules (Debug ms printed, interactive target 200 ms), the advance equal to
    /// a fresh run, the pads re-decided printed.
    @Test(.timeLimit(.minutes(4))) func cornerDragOnUrukul() async throws {
        let url = Corpus.root.appending(path: "urukul/design/PCB/Urukul.PcbDoc")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Urukul missing: \(url.path)") }
        let board = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped)).board
        let rules = board.rules.rules.filter { $0.enabled && PcbRuleOracle.smdKinds.contains($0.kind) }
        let p = board.pads, t = board.tracks
        var smdPads: [UInt32: [Int]] = [:]
        for s in 0..<p.slotCount where p.isLive(s) && p.columns.holeSize[s] == 0 && p.header.net[s] != .max { smdPads[p.header.net[s], default: []].append(s) }
        let (net, pads) = try #require(smdPads.max { $0.value.count < $1.value.count || $0.value.count == $1.value.count && $0.key > $1.key })
        let at = Set(pads.map { SIMD2(p.columns.x[$0], p.columns.y[$0]) })
        let s = try #require((0..<t.slotCount).first { s in
            t.isLive(s) && t.header.net[s] == net && t.header.polygon[s] == .max && (at.contains(SIMD2(t.columns.startX[s], t.columns.startY[s])) || at.contains(SIMD2(t.columns.endX[s], t.columns.endY[s])))
        })
        var row = t.columns.row(at: s, document: board.document); row.startX += mil; row.endX += mil
        let ref = PrimitiveRef(.tracks, UInt32(s)), delta = BoardDelta(changed: [ref: .track(row)])
        let state = fresh(board, rules), next = try delta.applied(to: board).board, index = SpatialIndex(next), clock = ContinuousClock()
        var start = clock.now
        _ = state.preview(delta)
        let preview = clock.now - start
        start = clock.now
        let advanced = try #require(state.advanced(to: next, index: index))
        let advance = clock.now - start
        expectSameViolations(advanced.violations, fresh(next, rules).violations, "Urukul")
        let touched = state.smdTouched(stale: [ref], in: board, fresh: [ref], in: next, index: index).count
        print(PerfBaseline.line("pcb-smd-corner-drag-preview", .interactive, preview) + " net-smd-pads=\(pads.count) re-decided=\(touched)")
        print(PerfBaseline.line("pcb-smd-corner-drag-advance", .interactive, advance))
    }

    /// Corpus smoke: the binary PcbDocs saving a ViasUnderSMD or SMDToCorner rule run without a crash; counts printed, never asserted.
    @Test func corpusSmoke() async throws {
        let marks = PcbRuleOracle.smdKinds.map { Data("RULEKIND=\($0)".utf8) }
        var ran = 0
        for url in Corpus.files().filter({ $0.pathExtension.lowercased() == "pcbdoc" }) {
            guard let data = try? Data(contentsOf: url, options: .alwaysMapped), data.starts(with: [0xD0, 0xCF, 0x11, 0xE0]), marks.contains(where: { data.range(of: $0) != nil }) else { continue }
            let board = try await PcbDocument(data: data).board
            let rules = board.rules.rules.filter { $0.enabled && PcbRuleOracle.smdKinds.contains($0.kind) }
            guard !rules.isEmpty else { print("smd \(url.lastPathComponent): no enabled rule"); continue }
            let start = Date()
            let report = PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules)
            print("smd \(url.lastPathComponent) (\(Int(Date().timeIntervalSince(start) * 1000)) ms): " + zip(rules, report.results).map { r, x in
                "\(r.name) \(r.kind) \(r.native.filter { ["ALLOWED", "DISTANCE"].contains($0.key) }.map { "\($0.key)=\($0.value)" }) \(x.status): \(x.objectsTested) tested, \(x.violationCount) violations; first: \(x.violations.first.map { PcbRuleCheck.sentence($0, kind: x.kind) } ?? "none")"
            }.joined(separator: "; "))
            ran += 1
        }
        if ran == 0 { try Test.cancel("no binary PcbDoc with an SMD rule under \(Corpus.root.path)") }
    }
}
