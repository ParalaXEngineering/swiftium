import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

// B3 drc-lengths A3: the DiffPairsRouting kind on generated boards, rules from the real Rules6 keys.
private let mil: Int64 = 10_000
private let top = PcbLayer(0x0100_0001), mid = PcbLayer(0x0100_0002)
private typealias Key = PcbRuleCheck.Violation.Key

private func rule(_ name: String, kind: String = "DiffPairsRouting", priority: Int = 1, scope1: String = "All", _ fields: [String: String]) -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: kind, category: .init(kind: kind), name: name, enabled: true, priority: priority, comment: "",
                          scope1: scope1, scope2: "All", constraints: [], raw: [])
    r.native = fields.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
    return r
}

/// DiffPairsRouting keys as Altium writes them: the gap range, its preferred value, the uncoupled maximum, per-layer widths (and gaps).
private func pair(gap: (String, String) = ("5mil", "15mil"), uncoupled: String = "500mil", widths: [String: (String, String)] = ["TOPLAYER": ("5mil", "15mil")],
                  gaps: [String: (String, String)] = [:]) -> [String: String] {
    var f = ["MINLIMIT": gap.0, "MAXLIMIT": gap.1, "MOSTFREQGAP": gap.0, "MAXUNCOUPLEDLENGTH": uncoupled, "IMPEDANCEPROFILEDRIVEN": "FALSE"]
    for (cu, w) in widths { f[cu + "_MINWIDTH"] = w.0; f[cu + "_PREFWIDTH"] = w.0; f[cu + "_MAXWIDTH"] = w.1 }
    for (cu, g) in gaps { f[cu + "_MINGAP"] = g.0; f[cu + "_PREFGAP"] = g.0; f[cu + "_MAXGAP"] = g.1 }
    return f
}

/// A track in mil, 10 mil wide by default.
private func wire(_ x1: Int64, _ y1: Int64, _ x2: Int64, _ y2: Int64, net: NetID?, width: Int64 = 10, layer: PcbLayer = top) -> Track {
    Track(header: .init(layer: layer, flags: 0x000C, net: net), startX: x1 * mil, startY: y1 * mil, endX: x2 * mil, endY: y2 * mil, width: width * mil)
}

private func arc(_ x: Int64, _ y: Int64, radius: Int64, net: NetID?, width: Int64 = 10) -> Arc {
    Arc(header: .init(layer: top, net: net), centerX: x * mil, centerY: y * mil, radius: radius * mil, startAngle: 0, endAngle: 90, width: width * mil)
}

/// A board with `nets` (slot = position), saved pairs (name, positive, negative) and pair classes; `build` adds the rows.
private func board(_ nets: [String] = ["USB_P", "USB_N", "E"], pairs: [(String, String, String)] = [("USB", "USB_P", "USB_N")], pairClasses: [String: [String]] = [:],
                   _ build: (inout Board, [NetID?]) -> Void) -> Board {
    var b = Board()
    b.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0))
    b.layers.append(BoardLayer(layer: mid, name: "Mid-Layer 1", stackPosition: 1))
    let ids = nets.map { b.nets.append(Net(name: $0)) }
    var c = PcbClasses()
    c.differentialPairs = pairs.map { .init(name: $0.0, positiveNet: $0.1, negativeNet: $0.2) }
    c.differentialPairClasses = pairClasses.sorted { $0.key < $1.key }.map { .init(name: $0.key, members: $0.value) }
    b.classes = c
    build(&b, ids)
    return b
}

private func check(_ board: Board, _ rules: PcbRules.Rule...) -> [PcbRuleCheck.Result] {
    PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules).results
}

private func sentences(_ r: PcbRuleCheck.Result) -> [String] { r.violations.map { PcbRuleCheck.sentence($0, kind: r.kind) }.sorted() }

@Suite struct PcbDiffPairCheckTests {
    /// Top 5..7 mil: a 4 mil P track and a 4 mil arc break the minimum, 5 and 7 are clean, 8 breaks the maximum; a Mid-Layer 1
    /// track (no keys for that layer) is checked against 15 mil (uTCA_MCH_PCB3, Altium 26: rules without width keys report the
    /// pair tracks against 0.381 mm). No tolerance, as Width.
    @Test func widthPerLayer() throws {
        let b = board { b, n in
            for (i, w) in [Int64(4), 5, 7, 8].enumerated() { b.tracks.append(wire(0, Int64(i) * 1000, 100, Int64(i) * 1000, net: n[0], width: w)) }
            b.tracks.append(wire(0, 5000, 100, 5000, net: n[0], width: 1, layer: mid))
            b.arcs.append(arc(0, 8000, radius: 100, net: n[0], width: 4))
        }
        let r = check(b, rule("Pair", pair(uncoupled: "100000mil", widths: ["TOPLAYER": ("5mil", "7mil")])))[0]
        #expect(r.status == .checked && r.objectsTested == 1 && r.violationCount == 4, "\(r)")
        #expect(sentences(r) == ["Differential pair USB arc width 4 mil on Top Layer is below the 5 mil minimum",
                                 "Differential pair USB track width 1 mil on Mid-Layer 1 is below the 15 mil minimum",
                                 "Differential pair USB track width 4 mil on Top Layer is below the 5 mil minimum",
                                 "Differential pair USB track width 8 mil on Top Layer is above the 7 mil maximum"], "\(sentences(r))")
        // No width key at all: a 15 mil track is clean, a 16 mil one breaks the 15 mil maximum.
        let unsaved = board { b, n in b.tracks.append(wire(0, 0, 100, 0, net: n[0], width: 15)); b.tracks.append(wire(0, 500, 100, 500, net: n[1], width: 16)) }
        #expect(sentences(check(unsaved, rule("Pair", pair(widths: [:])))[0]) == ["Differential pair USB track width 16 mil on Top Layer is above the 15 mil maximum"])
        let v = try #require(r.violations.first { $0.key == Key(rule: 0, layer: top, PrimitiveRef(.tracks, 0)) })
        #expect(v.measured == Double(4 * mil) && v.required == Double(5 * mil) && v.location == ScenePoint(x: Double(50 * mil), y: 0) && v.designator == "USB")
        // drc-view U3: the track's two sides across its middle.
        let sides = try #require(v.closest)
        #expect(closestHolds(v) && sides == .init(ScenePoint(x: Double(50 * mil), y: Double(-2 * mil)), ScenePoint(x: Double(50 * mil), y: Double(2 * mil))), "\(sides)")
    }

    /// Neither gap nor uncoupled length is reported (Altium 26: every report heads the kind "Uncoupled Length using the Gap
    /// Constraints" and reports widths only; Urukul's coupled rows below its 0.15 mm minimum gap, LimeSDR's pairs above its 0.2 mm
    /// MAXUNCOUPLEDLENGTH: 0). Parallel tracks and concentric arcs 3 mil apart under a 4 mil minimum gap (MIDLAYER1_MINGAP 6
    /// on Mid-Layer 1), the P net running on alone for 5000 mil under a 1 mil maximum, a pair never coupled: all clean.
    @Test func gapAndUncoupledNotReported() throws {
        let close = board { b, n in
            b.tracks.append(wire(0, 0, 1000, 0, net: n[0])); b.tracks.append(wire(0, 13, 1000, 13, net: n[1]))
            b.tracks.append(wire(0, 0, 1000, 0, net: n[0], layer: mid)); b.tracks.append(wire(0, 15, 1000, 15, net: n[1], layer: mid))
            b.arcs.append(arc(0, 3000, radius: 1000, net: n[0])); b.arcs.append(arc(0, 3000, radius: 1013, net: n[1]))
        }
        let widths = ["TOPLAYER": ("5mil", "15mil"), "MIDLAYER1": ("5mil", "15mil")]
        let gaps = check(close, rule("Pair", pair(gap: ("4mil", "20mil"), widths: widths, gaps: ["MIDLAYER1": ("6mil", "20mil")])))[0]
        #expect(gaps.status == .checked && gaps.objectsTested == 1 && gaps.violationCount == 0, "\(gaps)")
        let tail = board { b, n in
            b.tracks.append(wire(0, 0, 1000, 0, net: n[0])); b.tracks.append(wire(1000, 0, 6000, 0, net: n[0]))
            b.tracks.append(wire(0, 20, 1000, 20, net: n[1]))
        }
        #expect(check(tail, rule("Pair", pair(uncoupled: "1mil")))[0].violationCount == 0)
        let apart = board { b, n in b.arcs.append(arc(0, 0, radius: 1000, net: n[0])); b.arcs.append(arc(5000, 5000, radius: 1020, net: n[1])) }
        let r = check(apart, rule("Pair", pair(uncoupled: "0mil")))[0]
        #expect(r.status == .checked && r.objectsTested == 1 && r.violationCount == 0, "\(r)")
    }

    /// OpenRex model (Altium 26.1.1, and: all 2,232 and 1,359 pair tracks of its two
    /// InDifferentialPairClass rules reported against the All rule's 15 mil): a track takes the widths of the first rule whose
    /// scope holds its net with the pair keywords read as False, the violation stays under the pair's rule. InNetClass, InNet
    /// and All hold the track: their own widths.
    @Test func widthsFromTheTrackRule() throws {
        let b = board(["USB_P", "USB_N"], pairClasses: ["Fast": ["USB"]]) { b, n in
            b.tracks.append(wire(0, 0, 1000, 0, net: n[0], width: 4)); b.tracks.append(wire(0, 20, 1000, 20, net: n[1], width: 4))
        }
        var c = b.classes
        c.netClasses = [.init(name: "FastNets", members: ["USB_P", "USB_N"])]
        var classed = b
        classed.classes = c
        let all = rule("All", priority: 2, pair(widths: ["TOPLAYER": ("15mil", "15mil")]))
        for scope in ["InDifferentialPairClass('Fast')", "InDifferentialPair('USB')", "InAnyDifferentialPair"] {
            let r = check(b, rule("Fast", priority: 1, scope1: scope, pair(widths: ["TOPLAYER": ("4mil", "4mil")])), all)
            #expect(r[0].objectsTested == 1 && r[0].violationCount == 2 && r[1].objectsTested == 0 && r[1].violationCount == 0, "\(scope): \(r)")
            #expect(r[0].violations.allSatisfy { $0.required == Double(15 * mil) && $0.measured == Double(4 * mil) && $0.rule == "Fast" }, "\(scope): \(r[0])")
        }
        for (board, scope) in [(classed, "InNetClass('FastNets')"), (b, "InNet('USB_P') or InNet('USB_N')"), (b, "All")] {
            let r = check(board, rule("Fast", priority: 1, scope1: scope, pair(widths: ["TOPLAYER": ("4mil", "4mil")])), all)
            #expect(r[0].objectsTested == 1 && r[0].violationCount == 0, "\(scope): \(r)")
        }
        // A pair keyword or'ed with a net keyword: the net part still holds the track.
        let mixed = check(b, rule("Fast", priority: 1, scope1: "InDifferentialPairClass('Fast') or InNet('USB_N')", pair(widths: ["TOPLAYER": ("4mil", "4mil")])), all)[0]
        #expect(mixed.violations.map(\.key.a) == [PrimitiveRef(.tracks, 0)], "\(mixed)")
        // No rule holds the track: the pair's rule widths.
        let alone = check(b, rule("Fast", priority: 1, scope1: "InDifferentialPairClass('Fast')", pair(widths: ["TOPLAYER": ("5mil", "6mil")])))[0]
        #expect(alone.violationCount == 2 && alone.violations.allSatisfy { $0.required == Double(5 * mil) }, "\(alone)")
    }

    /// Altium 26.1.1 (complete run): LimeSDR's six DiffPairsRouting rules 0 open each, checked (the 21 uncoupled
    /// lengths the whole-route measure found are not reported). Skipped without the corpus.
    @Test func altiumCompare() async throws {
        let url = Corpus.root.appendingPathComponent("limesdr-usb-1v4/design/PCB/LimeSDR-USB_1v4.PcbDoc")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let board = try await PcbDocument(data: try Data(contentsOf: url, options: .alwaysMapped)).board
        let rules = board.rules.rules.filter { $0.enabled && PcbRuleOracle.diffPairKinds.contains($0.kind) }
        let results = PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules).results
        #expect(results.count == 6 && results.allSatisfy { $0.status == .checked && $0.violationCount == 0 }, "\(results.map { "\($0.rule) \($0.status) \($0.violationCount)" })")
        #expect(results.reduce(0) { $0 + $1.objectsTested } == 28, "\(results.map(\.objectsTested))")
    }

    /// InDifferentialPair('USB') at priority 1 governs USB before All; InDifferentialPairClass the same; InNet on one net of the
    /// pair does not govern it (Guess), All then governs both pairs.
    @Test func scopes() {
        let b = board(["USB_P", "USB_N", "LVDS_P", "LVDS_N"], pairs: [("USB", "USB_P", "USB_N"), ("LVDS", "LVDS_P", "LVDS_N")], pairClasses: ["Fast": ["USB"]]) { b, n in
            b.tracks.append(wire(0, 0, 1000, 0, net: n[0])); b.tracks.append(wire(0, 20, 1000, 20, net: n[1]))
            b.tracks.append(wire(0, 1000, 1000, 1000, net: n[2])); b.tracks.append(wire(0, 1020, 1000, 1020, net: n[3]))
        }
        let all = rule("All", priority: 2, pair())
        for scope in ["InDifferentialPair('USB')", "InDifferentialPairClass('Fast')"] {
            // Its tracks take the All rule's 5..15 mil widths (`widthsFromTheTrackRule`), not Wide's 20..30: clean.
            let r = check(b, rule("Wide", priority: 1, scope1: scope, pair(widths: ["TOPLAYER": ("20mil", "30mil")])), all)
            #expect(r[0].status == .checked && r[0].objectsTested == 1 && r[0].violationCount == 0, "\(scope): \(r[0])")
            #expect(r[1].objectsTested == 1 && r[1].violationCount == 0, "\(scope): \(r[1])")
        }
        let n = check(b, rule("Net", priority: 1, scope1: "InNet('USB_P')", pair(widths: ["TOPLAYER": ("20mil", "30mil")])), all)
        #expect(n[0].objectsTested == 0 && n[0].violationCount == 0 && n[1].objectsTested == 2, "\(n)")
    }

    /// Refused rules are not checked (and shadow the lower ones); profile widths, substack keys, a pair naming a missing net and a
    /// net waiver naming no violation is read and waives nothing; a track waiver marks its violation waived.
    @Test func refusalsAndPartial() {
        let b = board { b, n in b.tracks.append(wire(0, 0, 1000, 0, net: n[0], width: 4)); b.tracks.append(wire(0, 20, 1000, 20, net: n[1])) }
        func with(_ changes: [String: String?]) -> [String: String] { var f = pair(); for (k, v) in changes { f[k] = v }; return f }
        let cases: [(String, [String: String], String)] = [
            ("no saved fields", [:], "the rule's saved fields are not available (ASCII PcbDoc)"),
            ("min above max", with(["MINLIMIT": "10mil", "MAXLIMIT": "5mil"]), "MINLIMIT is above MAXLIMIT"),
            ("missing", with(["MINLIMIT": nil]), "MINLIMIT is missing, unreadable or negative"),
            ("unreadable", with(["MAXUNCOUPLEDLENGTH": "long"]), "MAXUNCOUPLEDLENGTH is missing, unreadable or negative"),
            ("negative", with(["MAXLIMIT": "-1mil"]), "MAXLIMIT is missing, unreadable or negative"),
            ("layer key", with(["TOPLAYER_MINGAP": "x"]), "TOPLAYER_MINGAP is unreadable or negative"),
            ("layer width", with(["TOPLAYER_MINWIDTH": "8mil", "TOPLAYER_MAXWIDTH": "6mil"]), "TOPLAYER_MINWIDTH is above TOPLAYER_MAXWIDTH"),
            ("layer gap", with(["TOPLAYER_MINGAP": "20mil", "TOPLAYER_MAXGAP": "10mil"]), "the minimum gap is above the maximum gap on TOPLAYER"),
        ]
        for (label, fields, reason) in cases {
            let r = check(b, rule("Bad", fields), rule("Next", priority: 2, pair()))
            #expect(r[0].status == .notChecked(reason: reason) && r[0].violationCount == 0, "\(label): \(r[0])")
            #expect(r[1].status == .partial(reason: "the higher-priority rule Bad is not checked") && r[1].violationCount == 1, "\(label): \(r[1])")
        }
        guard case .notChecked(let why) = check(b, rule("Bad", scope1: "InNet(", pair()))[0].status else { Issue.record("invalid scope checked"); return }
        #expect(why.hasPrefix("scope 1 is invalid"), "\(why)")
        let profile = check(b, rule("P", with(["IMPEDANCEPROFILEDRIVEN": "TRUE", "TOPLAYER_{0A1B2C3D-0000-1111-2222-333344445555}_MINWIDTH": "5mil"])))[0]
        #expect(profile.status == .partial(reason: "substack widths are not resolved: the layer keys without a substack are used; impedance-profile widths are not resolved: the saved limits are used")
                && profile.violationCount == 1, "\(profile)")
        var gone = board(pairs: [("USB", "USB_P", "USB_N"), ("GONE", "X_P", "USB_N")]) { b, n in b.tracks.append(wire(0, 0, 1000, 0, net: n[0], width: 4)); b.tracks.append(wire(0, 20, 1000, 20, net: n[1])) }
        let m = check(gone, rule("M", pair()))[0]
        #expect(m.status == .partial(reason: "1 differential pairs name a net the board lacks: they are not tested") && m.objectsTested == 1 && m.violationCount == 1, "\(m)")
        gone.waivedViolations = [PCBWaivedViolation(rule: 1, objects: [.init(kind: "Net", index: 0)]), PCBWaivedViolation(rule: 1, objects: [.init(kind: "Track", index: 0)])]
        let w = check(gone, rule("W", pair()))[0]
        #expect(w.violationCount == 0 && w.waivedCount == 1 && w.status == .partial(reason: "1 differential pairs name a net the board lacks: they are not tested"), "\(w)")
    }

    /// B324 stays: a Width rule never checks a pair net's tracks (only the other net's); DiffPairsRouting reports them.
    @Test func widthExemptionStays() {
        let b = board { b, n in
            b.tracks.append(wire(0, 0, 1000, 0, net: n[0])); b.tracks.append(wire(0, 20, 1000, 20, net: n[1])); b.tracks.append(wire(0, 500, 1000, 500, net: n[2]))
        }
        let r = check(b, rule("W", kind: "Width", ["MINLIMIT": "15mil", "MAXLIMIT": "20mil"]), rule("D", priority: 2, pair(widths: ["TOPLAYER": ("15mil", "20mil")])))
        #expect(r[0].objectsTested == 1 && r[0].violations.map(\.key.a) == [PrimitiveRef(.tracks, 2)], "\(r[0])")
        #expect(r[1].objectsTested == 1 && r[1].violations.map(\.key.a).sorted() == [PrimitiveRef(.tracks, 0), PrimitiveRef(.tracks, 1)], "\(r[1])")
    }

    /// Live: a P track moved away (gap gone, uncoupled up), widened, an N track removed, another net's track moved onto the N net
    /// next to a P track: advanced equals a fresh run (violations, counts, sentences, routes); each preview equals its entries.
    @Test func advancedAndPreviewEqualAFreshRun() throws {
        let rules = [rule("Pair", pair(gap: ("8mil", "15mil"), widths: ["TOPLAYER": ("8mil", "12mil")]))]
        let board = board { b, n in
            b.tracks.append(wire(0, 0, 1000, 0, net: n[0])); b.tracks.append(wire(0, 20, 1000, 20, net: n[1]))
            b.tracks.append(wire(1000, 0, 1300, 0, net: n[0])); b.tracks.append(wire(0, 500, 1000, 500, net: n[2]))
        }
        func id(_ slot: UInt32) -> NetID? { NetID(board.document, slot) }
        var state = fresh(board, rules)
        #expect(state.report().results[0].objectsTested == 1 && state.violations.isEmpty, "\(state.report().results[0])")
        let steps: [(String, BoardDelta)] = [
            ("move a P track away", BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(wire(0, -500, 1000, -500, net: id(0)))])),
            ("widen a P track", BoardDelta(changed: [PrimitiveRef(.tracks, 2): .track(wire(1000, 0, 1300, 0, net: id(0), width: 14))])),
            ("remove the N track", BoardDelta(removed: [PrimitiveRef(.tracks, 1)])),
            ("move a track onto the N net", BoardDelta(changed: [PrimitiveRef(.tracks, 3): .track(wire(1000, 15, 1300, 15, net: id(1)))])),
        ]
        var current = board
        for (label, delta) in steps {
            let preview = state.preview(delta)
            let next = try delta.applied(to: current).board
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, rules)
            expectSameViolations(advanced.violations, reference.violations, label)
            expectSameCounts(advanced, reference, label)
            #expect(advanced.netRoutes == reference.netRoutes && advanced.diffPairs.pairs == reference.diffPairs.pairs, "\(label)")
            #expect(advanced.report().results.map(sentences) == reference.report().results.map(sentences), "\(label)")
            expectSameViolations(Dictionary(uniqueKeysWithValues: preview.map { ($0.key, $0) }), reference.violations, "preview: \(label)")
            state = advanced; current = next
        }
        // The widened 14 mil P track (its 3 mil gap to the moved N track is not reported).
        #expect(state.report().results.map(sentences) == [["Differential pair USB track width 14 mil on Top Layer is above the 12 mil maximum"]],
                "\(state.report().results.map(sentences))")
    }

    /// Unary kinds say "Objects tested".
    @Test func unaryKind() {
        #expect(PcbRuleCheck.unary("DiffPairsRouting") && PcbRuleCheck.unary("DifferentialPairsRouting") && PcbRuleCheck.unary("diffpairsrouting"))
    }

    /// Corpus smoke: every corpus board with an enabled DiffPairsRouting rule runs them without a crash; pairs governed, rows and
    /// violations printed, never asserted; a one-track live advance timed on the board with the most pair rows.
    @Test func corpusSmoke() async throws {
        let files = Corpus.files().filter { $0.pathExtension.lowercased() == "pcbdoc" && !$0.path.contains("PXB00") }
            .filter { (try? FileHandle(forReadingFrom: $0).read(upToCount: 4)) == Data([0xD0, 0xCF, 0x11, 0xE0]) }
        var ran = 0, largest: (rows: Int, board: Board, rules: [PcbRules.Rule], name: String)?
        for url in files {
            let data = try Data(contentsOf: url, options: .alwaysMapped)
            guard data.range(of: Data("RULEKIND=DiffPairsRouting".utf8)) != nil else { continue }
            let board = try await PcbDocument(data: data).board
            let rules = board.rules.rules.filter { $0.enabled && PcbRuleOracle.diffPairKinds.contains($0.kind) }
            guard !rules.isEmpty else { continue }
            ran += 1
            let state = PcbDrc(board, scene: PCBScene(board), rules: rules, connectivity: false)
            let rows = state.diffPairs.pairs.reduce(0) { $0 + (state.netRoutes[$1.positive]?.rows.count ?? 0) + (state.netRoutes[$1.negative]?.rows.count ?? 0) }
            print("diff pairs \(url.lastPathComponent): \(rules.count) rules, \(board.classes.differentialPairs.count) pairs saved, \(state.diffPairs.pairs.count { $0.rule != nil }) governed, \(rows) rows; \(state.violations.count) width violations")
            for r in state.report().results { print("  \(r.rule) \(r.status): \(r.objectsTested) pairs, \(r.violationCount) violations, first: \(r.violations.first.map { PcbRuleCheck.sentence($0, kind: r.kind) } ?? "none")") }
            if rows > (largest?.rows ?? 0) { largest = (rows, board, rules, url.lastPathComponent) }
        }
        print("diff pairs corpus: \(ran) boards with an enabled DiffPairsRouting rule")
        guard let largest else { return }
        let (board, rules, name) = (largest.board, largest.rules, largest.name)
        let state = PcbDrc(board, scene: PCBScene(board), rules: rules, index: SpatialIndex(board), connectivity: false)
        guard let p = state.diffPairs.pairs.first(where: { $0.rule != nil && state.netRoutes[$0.positive]?.rows.contains { $0.kind == .tracks } == true }),
              let ref = state.netRoutes[p.positive]?.rows.filter({ $0.kind == .tracks }).min() else { return }
        var t = board.tracks.columns.row(at: Int(ref.slot), document: board.document)
        t.startX += 10_000; t.endX += 10_000
        let next = try BoardDelta(changed: [ref: .track(t)]).applied(to: board).board, index = SpatialIndex(next)
        let clock = ContinuousClock(), start = clock.now
        let advanced = state.advanced(to: next, index: index)
        print("diff pairs live advance \(name) (pair \(p.name)): \(clock.now - start), \(advanced == nil ? "rebuilt" : "advanced")")
    }
}
