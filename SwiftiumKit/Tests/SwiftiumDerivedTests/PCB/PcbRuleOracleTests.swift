import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

private func rule(_ kind: String, _ name: String, priority: Int, scope1: String = "All", scope2: String = "All", _ fields: [String: String]) -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: kind, category: .init(kind: kind), name: name, enabled: true, priority: priority, comment: "",
                          scope1: scope1, scope2: scope2, constraints: [], raw: [])
    r.native = fields.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
    return r
}

/// Competing Clearance rules (pads of a footprint ignored, net A any-net, a 0 Track-Track cell and a Via-Track cell) and Width rules
/// (net A with a Top Layer key, then all) on `copperFixtureBoard`.
private let fixtureRules = [
    rule("Clearance", "Pads", priority: 1, scope1: "IsPad", ["GAP": "30mil", "IGNOREPADTOPADCLEARANCEINFOOTPRINT": "TRUE"]),
    rule("Clearance", "NetA", priority: 2, scope1: "InNet('A')", ["GAP": "25mil", "NETSCOPE": "AnyNet"]),
    rule("Clearance", "Rest", priority: 3, ["GAP": "12mil", "OBJECTCLEARANCES": "ClearanceObj_Track-ClearanceObj_Track:0;ClearanceObj_Via-ClearanceObj_Track:120000"]),
    rule("Width", "WidthA", priority: 1, scope1: "InNet('A')", ["MINLIMIT": "12mil", "MAXLIMIT": "50mil", "TOPLAYER_MINWIDTH": "11mil", "CHECKCONNECTEDCOPPER": "FALSE"]),
    rule("Width", "WidthAll", priority: 2, ["MINLIMIT": "9mil", "MAXLIMIT": "9.5mil", "CHECKCONNECTEDCOPPER": "FALSE"]),
]

@Suite struct PcbRuleOracleTests {
    /// `required(a, b)` gives each reported violation's rule and gap, and Width's `width(net:layer:)` each free track's.
    private func checkViolations(_ board: Board, _ scene: PCBScene, _ rules: [PcbRules.Rule], _ report: PcbRuleCheck.Report, _ name: String) {
        let oracle = PcbRuleOracle(board, rules: rules), byRef = Dictionary(grouping: PcbCopper(board, scene: scene, barrels: true).lands, by: \.ref)
        func land(_ object: ObjectRef, _ layer: PcbLayer) -> PcbCopper.Land? {
            guard case .primitive(_, let ref) = object else { return nil }
            return byRef[ref]?.first { $0.layer == layer }
        }
        for (i, result) in report.results.enumerated() {
            for v in result.violations {
                if result.kind.caseInsensitiveCompare("Clearance") == .orderedSame {
                    guard let a = land(v.objects[0], v.layer), let b = land(v.objects[1], v.layer) else { Issue.record("\(name) \(v.objects)"); continue }
                    #expect(oracle.required(a, b) == .gap(rule: i, ticks: v.required), "\(name) \(result.rule) \(v.objects)")
                } else if case .primitive(_, let ref) = v.objects[0], ref.kind == .tracks, board.tracks.header.component[Int(ref.slot)] == .max {
                    guard let w = oracle.width(net: NetID(board.document, board.tracks.header.net[Int(ref.slot)]), layer: v.layer), w.exact else { continue }
                    #expect(w.rule == i && v.required == (v.measured < w.low ? w.low : w.high), "\(name) \(result.rule) \(ref)")
                }
            }
        }
    }

    /// On the generated board the oracle recomputes the batch: every same-layer land pair it governs within its gap is one tested
    /// pair of that rule, every violation its rule and gap; and every free track or arc one tested object of `width`'s rule.
    @Test func oracleRecomputesTheBatch() throws {
        let board = copperFixtureBoard(), scene = PCBScene(board)
        let report = PcbRuleCheck.run(board, scene: scene, rules: fixtureRules, cap: .max)
        let oracle = PcbRuleOracle(board, rules: fixtureRules), lands = PcbCopper(board, scene: scene).lands
        #expect(oracle.clearance.map(\.rule) == [0, 1, 2] && oracle.widths.map(\.rule) == [3, 4] && oracle.refused.isEmpty)
        var tested = [Int](repeating: 0, count: fixtureRules.count), zero = 0
        let reach = try #require(oracle.clearance.map(\.reach).max())
        func near(_ a: PcbCopper.Land, _ b: PcbCopper.Land, _ gap: Double) -> Bool {
            let p = a.outline.bounds, q = b.outline.bounds
            return p.minX - gap <= q.maxX && q.minX <= p.maxX + gap && p.minY - gap <= q.maxY && q.minY <= p.maxY + gap
        }
        for (i, a) in lands.enumerated() {
            for b in lands[(i + 1)...] where a.layer == b.layer && a.ref != b.ref {
                func meets(_ k: PcbCopper.Land, _ o: PcbCopper.Land) -> Bool { k.bars.map { $0 & o.kind.bit != 0 && o.bars == nil } ?? true }
                guard meets(a, b), meets(b, a) else { continue }
                switch oracle.required(a, b) {
                case .gap(let r, let gap): if near(a, b, gap) { tested[r] += 1 }
                // The batch counts the pairs its search visits: within the largest reach.
                case .zeroCell(let r): #expect(r == 2); if near(a, b, reach) { zero += 1 }
                case .ignoredPads(let r): #expect(r == 0 && a.ref.kind == .pads && b.ref.kind == .pads)
                case .invalidCell, .ungoverned: break
                }
            }
        }
        #expect(tested[0..<3] == report.results[0..<3].map(\.pairsTested)[...] && tested[0] > 0 && tested[1] > 0 && zero > 0)
        if case .partial(let reason) = report.results[2].status { #expect(reason.contains("\(zero) pairs are not checked: their matrix cell is 0")) } else { Issue.record("Rest: \(report.results[2].status)") }
        checkViolations(board, scene, fixtureRules, report, "fixture")
        #expect(report.results[0..<2].allSatisfy { $0.violationCount > 0 })
        // Width: tracks and arcs on Top or Bottom that are not keep-outs, by `width(net:layer:)`.
        var objects = [Int](repeating: 0, count: fixtureRules.count)
        for (h, count) in [(board.tracks.header, board.tracks.slotCount), (board.arcs.header, board.arcs.slotCount)] {
            for s in 0..<count where h.flags[s] & 0x0200 == 0 {
                let w = try #require(oracle.width(net: NetID(board.document, h.net[s]), layer: h.layer[s]))
                #expect(w.exact)
                objects[w.rule] += 1
            }
        }
        #expect(objects[3...] == report.results[3...].map(\.objectsTested)[...] && objects[3] == 1 && report.results[3...].allSatisfy { $0.violationCount > 0 })
        // The Top Layer key: 11 mil there, the global 12 mil on Bottom.
        let a = NetID(board.document, 0)
        #expect(oracle.width(net: a, layer: PcbLayer(0x0100_0001))?.low == 110_000 && oracle.width(net: a, layer: PcbLayer(0x0100_FFFF))?.low == 120_000)
        #expect(oracle.width(net: nil, layer: PcbLayer(0x0100_0001))?.rule == 4 && oracle.width(net: a, layer: PcbLayer(0x0103_0006)) == nil)
    }

    /// A scope that reads a row is unknown for a hypothetical track, so `width` says the answer is not exact.
    @Test func rowScopesAreUnknownForHypotheticalTracks() {
        let board = copperFixtureBoard()
        let rules = [rule("Width", "Thin", priority: 1, scope1: "TrackWidth > 0", ["MINLIMIT": "1mil", "MAXLIMIT": "2mil"]), fixtureRules[4]]
        let w = PcbRuleOracle(board, rules: rules).width(net: nil, layer: PcbLayer(0x0100_0001))
        #expect(w?.rule == 1 && w?.exact == false)
    }

    /// Corpus boards: every Clearance violation the batch reports is the oracle's rule and gap for its two lands, every free
    /// track's Width violation `width(net:layer:)`'s rule and limit.
    @Test func corpusOracleAgreesWithTheBatch() async throws {
        let files = Corpus.files(keys: [.fileSizeKey])
            .filter { $0.pathExtension.lowercased() == "pcbdoc" }
            .filter { (try? FileHandle(forReadingFrom: $0).read(upToCount: 4)) == Data([0xD0, 0xCF, 0x11, 0xE0]) }
            .sorted { ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) < ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        var boards = 0
        for url in [files.count - 1, files.count / 2, files.count / 4, 0].filter(files.indices.contains).map({ files[$0] }) {
            let board = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped)).board
            let rules = board.rules.rules.filter { $0.enabled && ["Clearance", "Width"].contains($0.kind) }
            guard !rules.isEmpty else { continue }
            boards += 1
            let scene = PCBScene(board), report = PcbRuleCheck.run(board, scene: scene, rules: rules, cap: .max)
            checkViolations(board, scene, rules, report, url.lastPathComponent)
            print("oracle \(url.lastPathComponent): \(report.results.reduce(0) { $0 + $1.violationCount }) violations compared")
        }
        guard boards > 0 else { try Test.cancel("no binary PcbDoc with Clearance or Width rules under \(Corpus.root.path)") }
    }
}
