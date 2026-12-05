import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

// B3 drc-lengths A2: the MatchedLengths kind on generated boards, rules from the real Rules6 keys.
private let mil: Int64 = 10_000
private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), multi = PcbLayer(0x0103_000F)

private func rule(_ name: String, kind: String = "MatchedLengths", priority: Int = 1, scope1: String = "All", _ fields: [String: String]) -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: kind, category: .init(kind: kind), name: name, enabled: true, priority: priority, comment: "",
                          scope1: scope1, scope2: "All", constraints: [], raw: [])
    r.native = fields.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
    return r
}

/// MatchedLengths keys as Altium writes them (USEDELAYUNITS and DELAYTOLERANCE only when delay units are on).
private func matched(_ tolerance: String? = "200mil", within: String = "FALSE", pairs: String = "TRUE", others: String = "TRUE", xSignals: String = "FALSE",
                     target: String? = nil) -> [String: String] {
    var f = ["CHECKNETSINDIFFPAIR": within, "CHECKDIFFPAIRVSDIFFPAIR": pairs, "CHECKOTHERS": others, "CHECKXSIGNALS": xSignals]
    f["TOLERANCE"] = tolerance; f["TARGETSOURCENAME"] = target
    return f
}

private let stack = PcbLayerStack(source: nil, layers: [
    .init(row: 0, name: "Top Layer", layerID: top.rawValue, kind: .signal, material: nil, thicknessTicks: 14_000, dielectricConstant: nil, componentPlacement: nil, copperOrientation: nil, raw: []),
    .init(row: 1, name: "Core", layerID: nil, kind: .core, material: nil, thicknessTicks: 600_000, dielectricConstant: 4.2, componentPlacement: nil, copperOrientation: nil, raw: []),
    .init(row: 2, name: "Bottom Layer", layerID: bottom.rawValue, kind: .signal, material: nil, thicknessTicks: 14_000, dielectricConstant: nil, componentPlacement: nil, copperOrientation: nil, raw: []),
], drillPairs: [], raw: [], issues: [])

/// A 10 mil track in mil.
private func wire(_ x1: Int64, _ y1: Int64, _ x2: Int64, _ y2: Int64, net: NetID?) -> Track {
    Track(header: .init(layer: top, flags: 0x000C, net: net), startX: x1 * mil, startY: y1 * mil, endX: x2 * mil, endY: y2 * mil, width: 10 * mil)
}

/// A two-layer board with `nets` in order (slot = position), net `i` routed by one straight track of `lengths[i]` mil at y = 100 i
/// (nil: a via only, no track); saved pairs (positive, negative) and net classes by name.
private func board(_ nets: [String], _ lengths: [Int64?], pairs: [(String, String)] = [], classes: [String: [String]] = [:]) -> Board {
    var b = Board()
    b.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0))
    b.layers.append(BoardLayer(layer: bottom, name: "Bottom Layer", stackPosition: 1))
    b.layerStack = stack
    let ids = nets.map { b.nets.append(Net(name: $0)) }
    var c = PcbClasses()
    c.differentialPairs = pairs.map { .init(name: $0.0 + "_PAIR", positiveNet: $0.0, negativeNet: $0.1) }
    c.netClasses = classes.sorted { $0.key < $1.key }.map { .init(name: $0.key, members: $0.value) }
    b.classes = c
    for (i, length) in lengths.enumerated() {
        let y = Int64(i) * 100
        if let length { b.tracks.append(wire(0, y, length, y, net: ids[i])) }
        else { b.vias.append(Via(header: .init(layer: multi, net: ids[i]), x: 0, y: y * mil, diameter: 20 * mil, holeSize: 8 * mil, startLayer: top, endLayer: bottom)) }
    }
    return b
}

private func check(_ board: Board, _ rules: PcbRules.Rule...) -> [PcbRuleCheck.Result] {
    PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules).results
}

private func sentences(_ r: PcbRuleCheck.Result) -> [String] { r.violations.map { PcbRuleCheck.sentence($0, kind: "MatchedLengths") }.sorted() }

@Suite struct PcbMatchedLengthsTests {
    /// TOLERANCE 200 mil over D0 1500, D1 1300, D2 1299: D2 is one violation (sentence, measured, required), D1 at the limit none,
    /// D3 (a via, no track) is not a member. An absent TOLERANCE is 1000 mil.
    @Test func matchedGroup() throws {
        let b = board(["D0", "D1", "D2", "D3"], [1500, 1300, 1299, nil])
        let r = check(b, rule("Match", matched()))[0]
        #expect(r.status == .checked && r.objectsTested == 3 && r.violationCount == 1, "\(r)")
        let v = try #require(r.violations.first)
        #expect(v.key == PcbRuleCheck.Violation.Key(rule: 0, layer: multi, net: 2) && v.measured == Double(1299 * mil) && v.required == Double(1300 * mil))
        #expect(PcbRuleCheck.sentence(v, kind: "MatchedLengths") == "Net D2 length 1299 mil is 201 mil shorter than D0 (1500 mil), beyond the 200 mil tolerance")
        #expect(v.objects == [.primitive(b.document, PrimitiveRef(.tracks, 2))] && v.location == ScenePoint(x: Double(1299 * mil / 2), y: Double(200 * mil)))
        #expect(PcbDrc(b, scene: PCBScene(b), rules: [rule("Match", matched())]).matchedGroups == [[0, 1, 2]])
        #expect(check(board(["D0", "D1"], [1500, 500]), rule("Default", matched(nil)))[0].violationCount == 0)
        #expect(check(board(["D0", "D1"], [1500, 499]), rule("Default", matched(nil)))[0].violations.map(\.key.net) == [1])
    }

    /// TARGETSOURCENAME D1 (1300 mil): D0 1500 and D2 1100 (200 away) are clean, D0 1501 is one violation (longer); a name that is
    /// no group net makes the rule partial and the longest member the target.
    @Test func matchedTarget() throws {
        let names = ["D0", "D1", "D2"]
        #expect(check(board(names, [1500, 1300, 1100]), rule("T", matched(target: "D1")))[0].violationCount == 0)
        let r = check(board(names, [1501, 1300, 1100]), rule("T", matched(target: "d1")))[0]
        let v = try #require(r.violations.first)
        #expect(r.status == .checked && r.violationCount == 1 && v.key.net == 0 && v.required == Double(1500 * mil), "\(r)")
        #expect(PcbRuleCheck.sentence(v, kind: "MatchedLengths") == "Net D0 length 1501 mil is 201 mil longer than D1 (1300 mil), beyond the 200 mil tolerance")
        let u = check(board(names, [1500, 1300, 1100]), rule("T", matched(target: "NOPE")))[0]
        #expect(u.status == .partial(reason: "the target NOPE is not a routed net of the group: the longest member is the target") && u.violations.map(\.key.net) == [2], "\(u)")
    }

    /// A saved pair USB_P 1500 / USB_N 1489 under TOLERANCE 10 with CHECKNETSINDIFFPAIR: USB_N one violation, 1490 none, without
    /// the flag none. A pair is one member of its longer net's length against the other nets (CHECKDIFFPAIRVSDIFFPAIR); CHECKOTHERS
    /// FALSE leaves the other nets out.
    @Test func matchedPairs() throws {
        let usb = [("USB_P", "USB_N")], names = ["USB_P", "USB_N"]
        let r = check(board(names, [1500, 1489], pairs: usb), rule("Pair", matched("10mil", within: "TRUE")))[0]
        #expect(r.objectsTested == 2 && r.violations.map(\.key.net) == [1] && r.violations.first?.required == Double(1490 * mil), "\(r)")
        #expect(sentences(r) == ["Net USB_N length 1489 mil differs from its pair net USB_P (1500 mil) by more than the 10 mil tolerance"])
        #expect(check(board(names, [1500, 1490], pairs: usb), rule("Pair", matched("10mil", within: "TRUE")))[0].violationCount == 0)
        #expect(check(board(names, [1500, 1489], pairs: usb), rule("Pair", matched("10mil")))[0].violationCount == 0)
        // Members A 1600, B 1450 and the pair (max 1500) under 100 mil: B breaks it, the pair is at the limit.
        let mixed = ["USB_P", "USB_N", "A", "B"]
        let m = check(board(mixed, [1500, 1400, 1600, 1450], pairs: usb), rule("Mix", matched("100mil")))[0]
        #expect(m.objectsTested == 4 && m.violations.map(\.key.net) == [3], "\(m)")
        // The pair at 1499 breaks it too, named by its shorter net USB_N (1400 mil).
        let p = check(board(mixed, [1499, 1400, 1600, 1450], pairs: usb), rule("Mix", matched("100mil")))[0]
        #expect(Set(p.violations.map(\.key.net)) == [1, 3] && p.violations.first { $0.key.net == 1 }?.measured == Double(1400 * mil), "\(p)")
        #expect(sentences(p).contains("Net USB_N length 1400 mil is 200 mil shorter than A (1600 mil), beyond the 100 mil tolerance"), "\(sentences(p))")
        // CHECKDIFFPAIRVSDIFFPAIR FALSE: the pair is no member; B alone breaks it.
        #expect(check(board(mixed, [1000, 1000, 1600, 1450], pairs: usb), rule("NoPairs", matched("100mil", pairs: "FALSE")))[0].violations.map(\.key.net) == [3])
        // CHECKOTHERS FALSE: two pairs, USB (1500) the target; LVDS (1300) breaks it, the short net A is left out.
        let two = ["USB_P", "USB_N", "A", "LVDS_P", "LVDS_N"], pairs = [("USB_P", "USB_N"), ("LVDS_P", "LVDS_N")]
        let o = check(board(two, [1500, 1450, 100, 1300, 1250], pairs: pairs), rule("Pairs", matched("100mil", others: "FALSE")))[0]
        #expect(o.objectsTested == 5 && o.violations.map(\.key.net) == [4], "\(o)")
        // Both comparisons fail for USB_N (group: 400 short of A; pair: 100 off USB_P): the larger shortfall is kept.
        let both = check(board(mixed, [1200, 1100, 1500, 1500], pairs: usb), rule("Both", matched("10mil", within: "TRUE")))[0]
        #expect(both.violations.first { $0.key.net == 1 }?.required == Double(1490 * mil), "\(both)")
    }

    /// Highest priority wins (owner decision 2026-11-26): the InNetClass group holds D0, D1 and D2, the lower InNet rule over D0
    /// and D2 gets no net; a refused rule (or one with unknown scope matches) makes the rule below it partial with the reason.
    @Test func matchedRulesPriority() {
        let b = board(["D0", "D1", "D2"], [1500, 1300, 1000], classes: ["Fast": ["D0", "D1", "D2"]])
        let r = check(b, rule("Class", priority: 1, scope1: "InNetClass('Fast')", matched()), rule("Nets", priority: 2, scope1: "InNet('D0') or InNet('D2')", matched("400mil")))
        #expect(r[0].status == .checked && r[0].objectsTested == 3 && r[0].violations.map(\.key.net) == [2], "\(r[0])")
        #expect(r[1].status == .checked && r[1].objectsTested == 0 && r[1].violationCount == 0, "\(r[1])")
        for (bad, why) in [(rule("Bad", priority: 1, matched("long")), "the higher-priority rule Bad is not checked"),
                           (rule("Bad", priority: 1, scope1: "InxSignal('D0')", matched()), "the higher-priority rule Bad has unknown scope matches")] {
            let s = check(b, bad, rule("Next", priority: 2, matched()))
            guard case .partial(let reason) = s[1].status else { Issue.record("\(why): shadowed rule is \(s[1].status)"); continue }
            #expect(reason.contains(why) && s[1].objectsTested == 3 && s[1].violationCount == 1, "\(why): \(s)")
        }
    }

    /// A refused rule is not checked: no saved fields, an unreadable or negative TOLERANCE or DELAYTOLERANCE, a flag neither TRUE nor
    /// FALSE, an invalid scope. Flags read in any case.
    @Test func matchedRefusals() {
        let b = board(["D0", "D1"], [1500, 1000])
        var delay = matched(); delay["USEDELAYUNITS"] = "TRUE"; delay["DELAYTOLERANCE"] = "-1"
        let cases: [(String, String, [String: String], String)] = [
            ("no saved fields", "All", [:], "the rule's saved fields are not available (ASCII PcbDoc)"),
            ("delay units", "All", delay, "DELAYTOLERANCE is unreadable or negative"),
            ("unreadable", "All", matched("long"), "TOLERANCE is unreadable or negative"),
            ("negative", "All", matched("-5mil"), "TOLERANCE is unreadable or negative"),
            ("bad flag", "All", matched(others: "YES"), "CHECKOTHERS is neither TRUE nor FALSE"),
        ]
        for (label, scope, fields, reason) in cases {
            let r = check(b, rule("Bad", scope1: scope, fields))[0]
            #expect(r.status == .notChecked(reason: reason) && r.violationCount == 0, "\(label): \(r)")
        }
        guard case .notChecked(let why) = check(b, rule("Bad", scope1: "InNet(", matched()))[0].status else { Issue.record("invalid scope checked"); return }
        #expect(why.hasPrefix("scope 1 is invalid"), "\(why)")
        #expect(check(b, rule("Lower", matched(within: "true", others: "true")))[0].violationCount == 1)
    }

    /// xSignal lengths are not computed: an InxSignal scope is partial (no net matches). CHECKXSIGNALS TRUE compares the scope's
    /// xSignals, not its nets: checked with none saved (LimeSDR), partial once the board saves one; within-pair stays on nets.
    @Test func matchedXSignal() {
        var b = board(["D0", "D1", "P", "N"], [1500, 1000, 1500, 1000], pairs: [("P", "N")])
        let x = check(b, rule("X", scope1: "InxSignal('D0')", matched()))[0]
        guard case .partial(let why) = x.status else { Issue.record("xSignal scope: \(x.status)"); return }
        #expect(why.contains("InxSignal") && x.objectsTested == 0 && x.violationCount == 0, "\(x)")
        #expect(check(b, rule("Nets", matched(xSignals: "FALSE")))[0].violationCount == 1)
        let n = check(b, rule("Group", matched(xSignals: "TRUE")))[0]
        #expect(n.status == .checked && n.violationCount == 0, "\(n)")
        #expect(check(b, rule("Within", matched(within: "TRUE", xSignals: "TRUE")))[0].violationCount == 1)
        b.classes.xSignals = [.init(name: "D0_PP1", pins: ["U1-1", "J1-1"])]
        let s = check(b, rule("Group", matched(xSignals: "TRUE")))[0]
        guard case .partial(let reason) = s.status else { Issue.record("saved xSignal: \(s.status)"); return }
        #expect(reason.contains("saves 1") && s.violationCount == 0, "\(s)")
    }

    /// Unary kinds say "Objects tested".
    @Test func unaryKind() {
        #expect(PcbRuleCheck.unary("MatchedLengths") && PcbRuleCheck.unary("matchedlengths"))
    }

    /// `drcNetLengths` counts with only MatchedLengths rules given.
    @Test func workCount() {
        #if DEBUG  // WorkCount counts only in Debug
        let b = board(["D0", "D1", "D2"], [1500, 1300, nil])
        WorkCount.track(b.document)
        defer { WorkCount.untrack(b.document) }
        _ = check(b, rule("Match", matched()))
        #expect(WorkCount.count(.drcNetLengths, b.document) == 3)
        #endif
    }

    /// Live: lengthening the longest net (the target moves, other members newly break it), shortening a member, moving a track to
    /// a net outside the group and removing a pair net's last track keep the advanced state equal to a fresh run, and each
    /// preview equals the fresh run's entries (the Grp rule's group is touched at every step; the lower All rule holds only E).
    @Test func matchedAdvancedAndPreviewEqualAFreshRun() throws {
        let names = ["D0", "D1", "D2", "USB_P", "USB_N", "E"]
        let rules = [rule("Grp", scope1: "InNetClass('Grp')", matched(within: "TRUE")), rule("Rest", priority: 2, matched("10mil"))]
        let board = board(names, [1500, 1300, 1300, 1400, 1400, 500], pairs: [("USB_P", "USB_N")], classes: ["Grp": Array(names.prefix(5))])
        func id(_ slot: UInt32) -> NetID? { NetID(board.document, slot) }
        var state = fresh(board, rules)
        #expect(state.report().results[0].objectsTested == 5 && state.violations.isEmpty, "\(state.report().results[0])")
        let steps: [(String, BoardDelta)] = [
            ("lengthen the longest", BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(wire(0, 0, 1600, 0, net: id(0)))])),
            ("shorten a member", BoardDelta(changed: [PrimitiveRef(.tracks, 1): .track(wire(0, 100, 1000, 100, net: id(1)))])),
            ("move a track out of the group", BoardDelta(changed: [PrimitiveRef(.tracks, 2): .track(wire(0, 200, 1300, 200, net: id(5)))])),
            ("remove a pair net's last track", BoardDelta(removed: [PrimitiveRef(.tracks, 4)])),
        ]
        var current = board
        for (label, delta) in steps {
            let preview = state.preview(delta)
            let next = try delta.applied(to: current).board
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, rules)
            expectSameViolations(advanced.violations, reference.violations, label)
            expectSameCounts(advanced, reference, label)
            #expect(advanced.netRoutes == reference.netRoutes && advanced.matchedGroups == reference.matchedGroups, "\(label): \(advanced.matchedGroups) vs \(reference.matchedGroups)")
            #expect(advanced.report().results.map(sentences) == reference.report().results.map(sentences), "\(label)")
            expectSameViolations(Dictionary(uniqueKeysWithValues: preview.map { ($0.key, $0) }), reference.violations, "preview: \(label)")
            state = advanced; current = next
        }
        // D0 1600 is the target: D1 (1000) breaks it; D2 left; USB_P (1400) is an other net at the limit.
        #expect(state.violations.keys.map(\.net) == [1] && state.report().results[0].objectsTested == 3, "\(state.violations.keys)")
    }

    /// A layer stack thickness change rebuilds the state (via spans move) when a Length or MatchedLengths rule is given.
    @Test func stackChangeRebuilds() throws {
        let b = board(["D0", "D1"], [1500, nil])
        var next = b
        var layers = stack.layers
        layers[1] = .init(row: 1, name: "Core", layerID: nil, kind: .core, material: nil, thicknessTicks: 500_000, dielectricConstant: 4.2, componentPlacement: nil, copperOrientation: nil, raw: [])
        next.layerStack = PcbLayerStack(source: nil, layers: layers, drillPairs: [], raw: [], issues: [])
        let length = rule("Len", kind: "Length", ["MINLIMIT": "0mil", "MAXLIMIT": "1000mil", "USEDELAYUNITS": "FALSE"])
        for rules in [[length], [rule("Match", matched())]] {
            #expect(fresh(b, rules).advanced(to: next, index: SpatialIndex(next)) == nil, "\(rules[0].kind)")
        }
        #expect(fresh(b, [rule("W", kind: "Width", ["MINLIMIT": "1mil", "MAXLIMIT": "100mil"])]).advanced(to: next, index: SpatialIndex(next)) != nil)
    }

    /// Corpus smoke: every corpus board with a MatchedLengths rule runs its enabled ones without a crash; groups, members and
    /// violations printed, never asserted.
    @Test func corpusSmoke() async throws {
        let files = Corpus.files().filter { $0.pathExtension.lowercased() == "pcbdoc" && !$0.path.contains("PXB00") }
            .filter { (try? FileHandle(forReadingFrom: $0).read(upToCount: 4)) == Data([0xD0, 0xCF, 0x11, 0xE0]) }
        var ran = 0
        for url in files {
            let data = try Data(contentsOf: url, options: .alwaysMapped)
            guard data.range(of: Data("RULEKIND=MatchedLengths".utf8)) != nil else { continue }
            let board = try await PcbDocument(data: data).board
            let rules = board.rules.rules.filter { $0.enabled && PcbRuleOracle.matchedLengthKinds.contains($0.kind) }
            print("matched rules \(url.lastPathComponent): \(board.rules.rules.filter { PcbRuleOracle.matchedLengthKinds.contains($0.kind) }.count) saved, \(rules.count) enabled, \(board.classes.differentialPairs.count) pairs")
            guard !rules.isEmpty else { continue }
            ran += 1
            let state = PcbDrc(board, scene: PCBScene(board), rules: rules, connectivity: false)
            print("matched groups \(url.lastPathComponent): " + state.matchedGroups.map { g in "\(g.count) nets, \(g.filter { state.pairPartner[$0].map(g.contains) == true }.count / 2) pairs" }.joined(separator: "; "))
            print("matched \(url.lastPathComponent): " + state.report().results.map { r in "\(r.rule) \(r.status): \(r.objectsTested) tested, \(r.violationCount) violations, first: \(r.violations.first.map { PcbRuleCheck.sentence($0, kind: r.kind) } ?? "none")" }.joined(separator: "; "))
        }
        print("matched corpus: \(ran) boards with an enabled MatchedLengths rule")
    }

    /// Altium 26.1.1: LimeSDR's six rules (CHECKXSIGNALS, no xSignal saved) 0 each, checked; DM3370 reads its 36
    /// xSignals and 7 xSignal classes, DIFF_PAIR_INTRA waives Altium's five USB pairs, every rule 0 open (the xSignal ones
    /// partial: Altium's 4 xSignal violations are not computed). Skipped without the corpus.
    @Test func altiumCompare() async throws {
        for (path, xSignals) in [("limesdr-usb-1v4/design/PCB/LimeSDR-USB_1v4.PcbDoc", 0), ("oak-dm3370-rae/design/PCB/DM3370.PcbDoc", 36)] {
            let url = Corpus.root.appendingPathComponent(path)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let board = try await PcbDocument(data: try Data(contentsOf: url, options: .alwaysMapped)).board
            #expect(board.classes.xSignals.count == xSignals, "\(path)")
            let rules = board.rules.rules.filter { $0.enabled && PcbRuleOracle.matchedLengthKinds.contains($0.kind) }
            let results = PcbDrc(board, scene: PCBScene(board), rules: rules, connectivity: false).report().results
            #expect(results.count == (xSignals == 0 ? 6 : 13), "\(path)")
            for r in results {
                #expect(r.violationCount == 0 && (xSignals > 0 || r.status == .checked), "\(path) \(r.rule): \(r.status) \(r.violationCount)")
            }
            if let intra = results.first(where: { $0.rule == "DIFF_PAIR_INTRA" }) {
                #expect(intra.waivedCount == 5 && board.classes.xSignalClasses.count == 7, "\(intra.waivedCount) waived")
            }
        }
    }
}
