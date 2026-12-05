import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

// B3 rules U2: AcuteAngle on generated boards, rules from the real Rules6 keys (`MINIMUM` a Delphi
// exponent real in degrees, `CHECKTRACKSONLY` TRUE/FALSE).
private let mil: Int64 = 10_000
private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF)
/// 100 mil arms, so a drawn angle is within 0.0001 degree of the asked one after tick rounding.
private let arm = 100 * mil

private func rule(_ name: String, kind: String = "AcuteAngle", priority: Int = 1, scope1: String = "All", _ fields: [String: String]) -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: kind, category: .init(kind: kind), name: name, enabled: true, priority: priority, comment: "",
                          scope1: scope1, scope2: "All", constraints: [], raw: [])
    r.native = fields.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
    return r
}

/// An AcuteAngle rule as Altium saves it (`MINIMUM= 5.00000000000000E+0001`).
private func acute(_ name: String = "Acute", priority: Int = 1, scope1: String = "All", minimum: String? = " 5.00000000000000E+0001", tracksOnly: String? = "FALSE") -> PcbRules.Rule {
    var fields: [String: String] = ["NAME": name]
    fields["MINIMUM"] = minimum; fields["CHECKTRACKSONLY"] = tracksOnly
    return rule(name, priority: priority, scope1: scope1, fields)
}

/// A two-layer board with nets SIG and GND (net class Power: SIG); `build` adds the copper.
private func board(_ build: (inout Board, NetID, NetID) -> Void) -> Board {
    var b = Board()
    b.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0)); b.layers.append(BoardLayer(layer: bottom, name: "Bottom Layer", stackPosition: 1))
    let sig = b.nets.append(Net(name: "SIG")), gnd = b.nets.append(Net(name: "GND"))
    var classes = PcbClasses()
    classes.netClasses = [.init(name: "Power", members: ["SIG"])]
    b.classes = classes
    build(&b, sig, gnd)
    return b
}

/// A 2 mil track on `layer` between two points in ticks.
private func wire(_ a: (Int64, Int64), _ b: (Int64, Int64), net: NetID?, layer: PcbLayer = top) -> Track {
    Track(header: .init(layer: layer, net: net), startX: a.0, startY: a.1, endX: b.0, endY: b.1, width: 2 * mil)
}

/// The far end of an arm leaving `o` at `degrees`.
private func toward(_ degrees: Double, from o: (Int64, Int64) = (0, 0)) -> (Int64, Int64) {
    let r = degrees * .pi / 180
    return (o.0 + Int64((Double(arm) * cos(r)).rounded()), o.1 + Int64((Double(arm) * sin(r)).rounded()))
}

/// Two tracks of `net` sharing `o`: one along +x, one at `degrees` from it.
private func corner(_ degrees: Double, at o: (Int64, Int64) = (0, 0), net: NetID?, layer: PcbLayer = top) -> [Track] {
    [wire(o, (o.0 + arm, o.1), net: net, layer: layer), wire(o, toward(degrees, from: o), net: net, layer: layer)]
}

private func check(_ board: Board, _ rules: PcbRules.Rule...) -> [PcbRuleCheck.Result] {
    PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules).results
}

private func refs(_ v: PcbRuleCheck.Violation) -> [PrimitiveRef] { v.objects.compactMap { if case .primitive(_, let r) = $0 { r } else { nil } } }

@Suite struct PcbAcuteAngleCheckTests {
    /// MINIMUM 50 (a Delphi real): a 30 degree joint is one violation keyed by both tracks, at the shared point, measured and
    /// required in degrees; exactly 50, 90 and a collinear continuation are clean. Both tracks are tested.
    @Test func jointAngles() throws {
        for (degrees, count) in [(30.0, 1), (50, 0), (49.9, 1), (90, 0), (180, 0)] {
            let b = board { b, sig, _ in for t in corner(degrees, net: sig) { b.tracks.append(t) } }
            #if DEBUG  // WorkCount counts only in Debug
            WorkCount.track(b.document)
            defer { WorkCount.untrack(b.document) }
            #endif
            let r = check(b, acute())[0]
            #expect(r.status == .checked && r.objectsTested == 2 && r.violationCount == count, "\(degrees): \(r)")
            #if DEBUG
            #expect(WorkCount.count(.drcAngles, b.document) == 4)
            #endif
            guard degrees == 30 else { continue }
            let v = try #require(r.violations.first)
            #expect(refs(v) == [PrimitiveRef(.tracks, 0), PrimitiveRef(.tracks, 1)] && v.layer == top && v.location.x == 0 && v.location.y == 0)
            #expect(abs(v.measured - 30) < 0.001 && v.required == 50, "\(v)")
            #expect(PcbRuleCheck.sentence(v, kind: "AcuteAngle") == "Track corner of 30 degrees on Top Layer is below the 50 degree minimum")
        }
    }

    /// MINIMUM in plain or exponent notation; MINIMUMANGLE (S1 spelling) only when MINIMUM is absent (Guess); CHECKTRACKSONLY in any
    /// case.
    @Test func keys() {
        let b = board { b, sig, _ in for t in corner(30, net: sig) { b.tracks.append(t) } }
        #expect(check(b, acute(minimum: "40"))[0].violationCount == 1)
        #expect(check(b, acute(minimum: "2.0E+0001"))[0].violationCount == 0)
        #expect(check(b, rule("S1", ["MINIMUMANGLE": "4.00000000000000E+0001"]))[0].violationCount == 1)
        #expect(check(b, rule("Both", ["MINIMUM": "20", "MINIMUMANGLE": "40"]))[0].violationCount == 0)
        let lower = check(b, acute(tracksOnly: "true"))[0]
        #expect(lower.status == .checked && lower.violationCount == 1, "\(lower)")
    }

    /// A missing, unreadable or out-of-range MINIMUM and an unreadable CHECKTRACKSONLY refuse the rule and shadow the one below.
    @Test func refusals() {
        let b = board { b, sig, _ in for t in corner(30, net: sig) { b.tracks.append(t) } }
        for (bad, reason) in [(acute("Bad", minimum: nil), "MINIMUM is missing, unreadable or outside 0 to 180 degrees"), (acute("Bad", minimum: "fifty"), "MINIMUM is missing, unreadable or outside 0 to 180 degrees"),
                              (acute("Bad", minimum: "200"), "MINIMUM is missing, unreadable or outside 0 to 180 degrees"), (acute("Bad", minimum: "-5"), "MINIMUM is missing, unreadable or outside 0 to 180 degrees"),
                              (acute("Bad", tracksOnly: "maybe"), "CHECKTRACKSONLY MAYBE is unreadable")] {
            let r = check(b, bad, acute("Next", priority: 2))
            #expect(r[0].status == .notChecked(reason: reason) && r[0].violationCount == 0, "\(r[0])")
            guard case .partial(let why) = r[1].status else { Issue.record("shadowed rule is \(r[1].status)"); continue }
            #expect(why.contains("the higher-priority rule Bad is not checked") && r[1].violationCount == 1, "\(r[1])")
        }
    }

    /// An arc end joined to a track end, the arc taken by its tangent there (30 degrees): checked with CHECKTRACKSONLY FALSE, skipped
    /// (and the arc not tested) with TRUE.
    @Test func arcJoints() {
        let b = board { b, sig, _ in
            // Centre (0, 50 mil), from 270 degrees: it starts at the origin heading +x.
            b.arcs.append(Arc(header: .init(layer: top, net: sig), centerX: 0, centerY: 50 * mil, radius: 50 * mil, startAngle: 270, endAngle: 360, width: 2 * mil))
            b.tracks.append(wire((0, 0), toward(30), net: sig))
        }
        let all = check(b, acute())[0]
        #expect(all.objectsTested == 2 && all.violationCount == 1 && all.violations.first.map { abs($0.measured - 30) < 0.001 } == true, "\(all)")
        let tracks = check(b, acute(tracksOnly: "TRUE"))[0]
        #expect(tracks.objectsTested == 1 && tracks.violationCount == 0, "\(tracks)")
    }

    /// No joint: another net, another layer, a track ending in the middle of another (a T, ponytail limit), a zero-length track.
    @Test func noJoint() {
        let cases: [(String, (inout Board, NetID, NetID) -> Void)] = [
            ("other net", { b, sig, gnd in b.tracks.append(wire((0, 0), (arm, 0), net: sig)); b.tracks.append(wire((0, 0), toward(30), net: gnd)) }),
            ("other layer", { b, sig, _ in b.tracks.append(wire((0, 0), (arm, 0), net: sig)); b.tracks.append(wire((0, 0), toward(30), net: sig, layer: bottom)) }),
            ("T", { b, sig, _ in b.tracks.append(wire((-arm, 0), (arm, 0), net: sig)); b.tracks.append(wire((0, 0), toward(30), net: sig)) }),
            ("zero length", { b, sig, _ in b.tracks.append(wire((0, 0), (arm, 0), net: sig)); b.tracks.append(wire((0, 0), (0, 0), net: sig)) }),
        ]
        for (label, build) in cases {
            let r = check(board(build), acute())[0]
            #expect(r.status == .checked && r.violationCount == 0, "\(label): \(r)")
        }
    }

    /// The first rule by priority whose scope 1 matches an object governs it: InNet and InNetClass at priority 1 before All decide
    /// both ways (strict above loose and loose above strict).
    @Test func scopes() {
        let b = board { b, sig, gnd in
            for t in corner(30, net: sig) + corner(30, at: (1000 * mil, 0), net: gnd) { b.tracks.append(t) }
        }
        for scope in ["InNet('SIG')", "InNetClass('Power')"] {
            var r = check(b, acute("Strict", scope1: scope), acute("Loose", priority: 2, minimum: "20"))
            #expect(r[0].objectsTested == 2 && r[0].violationCount == 1 && r[1].objectsTested == 2 && r[1].violationCount == 0, "\(scope): \(r)")
            #expect(r[0].violations.first.map(refs)?.first == PrimitiveRef(.tracks, 0), "\(scope)")
            r = check(b, acute("Loose", scope1: scope, minimum: "20"), acute("Strict", priority: 2))
            #expect(r[0].violationCount == 0 && r[1].violationCount == 1 && r[1].violations.first.map(refs)?.first == PrimitiveRef(.tracks, 2), "\(scope): \(r)")
        }
    }

    /// A waiver of the two tracks (either order) waives the joint.
    @Test func waiver() {
        var b = board { b, sig, _ in for t in corner(30, net: sig) { b.tracks.append(t) } }
        b.waivedViolations = [PCBWaivedViolation(rule: 1, objects: [.init(kind: "Track", index: 1), .init(kind: "Track", index: 0)])]
        let r = check(b, acute())[0]
        #expect(r.objectsTested == 2 && r.violationCount == 0, "\(r)")
    }

    /// Unary kind: "Objects tested".
    @Test func unaryKind() {
        #expect(PcbRuleCheck.unary("AcuteAngle") && PcbRuleCheck.unary("acuteangle"))
    }

    /// Live: sharpening a joint by moving an end, a third track at the joint, a net change, a net change back, a layer change, a
    /// removal and an arc joining keep the advanced state equal to a fresh run (violations, objects tested); every preview entry is
    /// the fresh run's and every entry the advance adds or changes is previewed.
    @Test func advancedAndPreviewEqualAFreshRun() throws {
        let rules = [rule("Clr", kind: "Clearance", ["GAP": "1mil"]), acute()]
        var current = board { b, sig, gnd in
            b.tracks.append(wire((0, 0), (arm, 0), net: sig)); b.tracks.append(wire((0, 0), (0, arm), net: sig))
            b.tracks.append(wire((1000 * mil, 0), (1100 * mil, 0), net: gnd))
        }
        let sig = try #require(NetID(current.document, 0)), gnd = try #require(NetID(current.document, 1))
        var state = fresh(current, rules)
        #expect(state.report().results[1].objectsTested == 3 && state.report().results[1].violationCount == 0)
        let steps: [(String, BoardDelta)] = [
            ("sharpen by moving an end", BoardDelta(changed: [PrimitiveRef(.tracks, 1): .track(wire((0, 0), toward(30), net: sig))])),
            ("a third track at the joint", BoardDelta(added: [.init(.track(wire((0, 0), toward(60), net: sig)))])),
            ("change a net", BoardDelta(changed: [PrimitiveRef(.tracks, 1): .track(wire((0, 0), toward(30), net: gnd))])),
            ("change it back", BoardDelta(changed: [PrimitiveRef(.tracks, 1): .track(wire((0, 0), toward(30), net: sig))])),
            ("change a layer", BoardDelta(changed: [PrimitiveRef(.tracks, 3): .track(wire((0, 0), toward(60), net: sig, layer: bottom))])),
            ("remove a track", BoardDelta(removed: [PrimitiveRef(.tracks, 0)])),
            ("an arc joins", BoardDelta(added: [.init(.arc(Arc(header: .init(layer: top, net: sig), centerX: 0, centerY: 50 * mil, radius: 50 * mil, startAngle: 270, endAngle: 360, width: 2 * mil)))])),
            ("the joined end moves away", BoardDelta(changed: [PrimitiveRef(.tracks, 1): .track(wire((5 * mil, 0), toward(30), net: sig))])),
        ]
        var seen = 0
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
            seen = max(seen, advanced.violations.keys.count { $0.rule == 1 })
            state = advanced; current = next
        }
        #expect(seen >= 2, "a step had two joints in violation")
    }

    /// Corpus smoke: the binary PcbDocs saving an AcuteAngle rule run without a crash; counts printed, never asserted.
    @Test func corpusSmoke() async throws {
        let mark = Data("RULEKIND=AcuteAngle".utf8)
        var ran = 0
        for url in Corpus.files().filter({ $0.pathExtension.lowercased() == "pcbdoc" }) {
            guard let data = try? Data(contentsOf: url, options: .alwaysMapped), data.starts(with: [0xD0, 0xCF, 0x11, 0xE0]), data.range(of: mark) != nil else { continue }
            let board = try await PcbDocument(data: data).board
            let rules = board.rules.rules.filter { $0.enabled && PcbRuleOracle.acuteAngleKinds.contains($0.kind) }
            guard !rules.isEmpty else { print("acute \(url.lastPathComponent): no enabled rule"); continue }
            let start = Date()
            let report = PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules)
            print("acute \(url.lastPathComponent) (\(Int(Date().timeIntervalSince(start) * 1000)) ms): " + zip(rules, report.results).map { r, x in
                "\(r.name) \(r.native.filter { ["MINIMUM", "CHECKTRACKSONLY"].contains($0.key) }.map { "\($0.key)=\($0.value)" }) \(x.status): \(x.objectsTested) tested, \(x.violationCount) violations; first: \(x.violations.first.map { PcbRuleCheck.sentence($0, kind: x.kind) } ?? "none")"
            }.joined(separator: "; "))
            // Live: the first violation's first track moved 1 mil; preview and advance timed (Debug, target 200 ms), the advance equal
            // to a fresh run.
            if let v = report.results.flatMap(\.violations).first, case .primitive(_, let ref)? = v.objects.first, ref.kind == .tracks {
                var row = board.tracks.columns.row(at: Int(ref.slot), document: board.document); row.startX += mil; row.endX += mil
                let delta = BoardDelta(changed: [ref: .track(row)]), state = fresh(board, rules), next = try delta.applied(to: board).board, index = SpatialIndex(next), clock = ContinuousClock()
                var start = clock.now
                _ = state.preview(delta)
                let preview = clock.now - start
                start = clock.now
                let advanced = try #require(state.advanced(to: next, index: index))
                let advance = clock.now - start
                expectSameViolations(advanced.violations, fresh(next, rules).violations, url.lastPathComponent)
                print("acute \(url.lastPathComponent) track moved 1 mil: preview \(preview), advance \(advance)")
            }
            ran += 1
        }
        if ran == 0 { try Test.cancel("no binary PcbDoc with an AcuteAngle rule under \(Corpus.root.path)") }
    }
}
