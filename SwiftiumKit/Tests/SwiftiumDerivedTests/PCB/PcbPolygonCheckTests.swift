import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

// B3 drc-run U2: the UnpouredPolygon kind on generated boards, rules from the real Rules6 keys.
private let mil: Int64 = 10_000
private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), plane = PcbLayer(0x0101_0001)

/// An UnpouredPolygon rule; `fields` are the ALLOW keys (RULEKIND is saved as Altium saves it, so the record has fields).
private func rule(_ name: String, priority: Int = 1, scope1: String = "All", _ fields: [String: String] = [:]) -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: "UnpouredPolygon", category: .init(kind: "UnpouredPolygon"), name: name, enabled: true, priority: priority,
                          comment: "", scope1: scope1, scope2: "All", constraints: [], raw: [])
    r.native = fields.merging(["RULEKIND": "UnpouredPolygon"]) { a, _ in a }.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
    return r
}

/// A board on Top, Bottom and an internal plane with nets GND and SIG (net class Power: GND).
private func board(_ build: (inout Board, NetID, NetID) -> Void) -> Board {
    var b = Board()
    for (i, layer) in [top, plane, bottom].enumerated() { b.layers.append(BoardLayer(layer: layer, name: "Layer \(i)", stackPosition: i)) }
    let gnd = b.nets.append(Net(name: "GND")), sig = b.nets.append(Net(name: "SIG"))
    _ = b.components.append(Component(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "P"))
    var classes = PcbClasses()
    classes.netClasses = [.init(name: "Power", members: ["GND"])]
    b.classes = classes
    build(&b, gnd, sig)
    return b
}

/// A 100 mil square polygon with its lower-left corner at (`x`, 0) mil; `stale`: its record marks the pour not current.
@discardableResult private func addPolygon(_ b: inout Board, x: Int64, layer: PcbLayer = top, net: NetID?, shelved: Bool = false, stale: Bool = true) -> PolygonID {
    let x0 = x * mil, x1 = (x + 100) * mil
    let outline = b.shapeOutlines.append([ShapeVertex(x: x0, y: 0), .init(x: x1, y: 0), .init(x: x1, y: 100 * mil), .init(x: x0, y: 100 * mil)])
    return b.polygons.append(Polygon(layer: layer, net: net, name: "P\(b.polygons.slotCount)", isSplitPlane: layer == plane, hatchStyle: "Solid", trackWidth: 0,
                                     shelved: shelved, outline: outline, pourStale: stale))
}

/// A saved pour piece of `polygon`: a 10 mil track across its middle.
private func piece(_ polygon: PolygonID, x: Int64, layer: PcbLayer = top, net: NetID?) -> Track {
    Track(header: .init(layer: layer, net: net, polygon: polygon), startX: (x + 10) * mil, startY: 50 * mil, endX: (x + 90) * mil, endY: 50 * mil, width: 10 * mil)
}

private func check(_ board: Board, _ rules: PcbRules.Rule...) -> [PcbRuleCheck.Result] {
    PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules).results
}

private func polygon(_ v: PcbRuleCheck.Violation) -> UInt32? { if case .polygon(let id) = v.objects.first { id.slot } else { nil } }

@Suite struct PcbPolygonCheckTests {
    /// A stale polygon is one violation in words, at its top-left corner, with or without saved pieces (via2's COPPERINVALIDATE
    /// one keeps its copper); a polygon with no piece and no stale mark is an empty pour and clean (TI's 4, Altium 26.1.1), as is a
    /// poured one.
    @Test func staleAndEmpty() throws {
        let stale = board { b, gnd, _ in addPolygon(&b, x: 0, net: gnd) }
        #if DEBUG  // WorkCount counts only in Debug
        WorkCount.track(stale.document)
        defer { WorkCount.untrack(stale.document) }
        #endif
        let r = check(stale, rule("Poly"))[0]
        #expect(r.status == .checked && r.objectsTested == 1 && r.violationCount == 1, "\(r)")
        let v = try #require(r.violations.first)
        #expect(polygon(v) == 0 && v.key.polygon == 0 && v.layer == top && v.location == ScenePoint(x: 0, y: Double(100 * mil)) && v.measured == 0 && v.required == 0)
        #expect(v.bounds == SceneBounds(minX: 0, minY: 0, maxX: Double(100 * mil), maxY: Double(100 * mil)))
        #expect(PcbRuleCheck.sentence(v, kind: "UnpouredPolygon") == "Polygon on Top Layer needs a repour")
        #if DEBUG
        #expect(WorkCount.count(.drcPolygons, stale.document) == 1)
        #endif
        let stalePoured = board { b, gnd, _ in let p = addPolygon(&b, x: 0, net: gnd); b.tracks.append(piece(p, x: 0, net: gnd)) }
        #expect(check(stalePoured, rule("Poly"))[0].violationCount == 1)
        for (label, poured) in [("empty", false), ("poured", true)] {
            let b = board { b, gnd, _ in let p = addPolygon(&b, x: 0, net: gnd, stale: false); if poured { b.tracks.append(piece(p, x: 0, net: gnd)) } }
            let clean = check(b, rule("Poly"))[0]
            #expect(clean.status == .checked && clean.objectsTested == 1 && clean.violationCount == 0, "\(label): \(clean)")
        }
    }

    /// A shelved polygon is one violation (with or without pieces) unless ALLOWSHELVED; stale and shelved is one, the shelved one.
    @Test func shelved() throws {
        let b = board { b, gnd, _ in
            let p = addPolygon(&b, x: 0, net: gnd, shelved: true); b.tracks.append(piece(p, x: 0, net: gnd))
            addPolygon(&b, x: 200, net: gnd, shelved: true)
        }
        let r = check(b, rule("Poly"))[0]
        #expect(r.objectsTested == 2 && r.violationCount == 2, "\(r)")
        #expect(r.violations.allSatisfy { PcbRuleCheck.sentence($0, kind: "UnpouredPolygon") == "Polygon on Top Layer is shelved" }, "\(r.violations)")
        #expect(Set(r.violations.map(\.key)).count == 2)
        let allowed = check(b, rule("Poly", ["ALLOWSHELVED": "TRUE"]))[0]
        #expect(allowed.status == .checked && allowed.objectsTested == 2 && allowed.violationCount == 0, "\(allowed)")
        // Shelved and stale, shelving allowed: the modified test does not apply to a shelved polygon.
        #expect(check(b, rule("Poly", ["ALLOWSHELVED": "TRUE", "ALLOWUNPOURED": "FALSE"]))[0].violationCount == 0)
    }

    /// ALLOWUNPOURED TRUE and ALLOWMODIFIED TRUE each allow the stale polygon; FALSE and absent do not.
    @Test func allowances() {
        let b = board { b, gnd, _ in addPolygon(&b, x: 0, net: gnd) }
        for (fields, count) in [(["ALLOWUNPOURED": "TRUE"], 0), (["ALLOWMODIFIED": "TRUE"], 0), (["ALLOWUNPOURED": "FALSE", "ALLOWMODIFIED": "FALSE"], 1), ([:], 1),
                                (["ALLOWUNPOURED": "true"], 0)] {
            let r = check(b, rule("Poly", fields))[0]
            #expect(r.status == .checked && r.objectsTested == 1 && r.violationCount == count, "\(fields): \(r)")
        }
    }

    /// Internal plane (split plane) polygons pour no copper: not governed, not counted.
    @Test func planePolygonsAreNotGoverned() {
        let b = board { b, gnd, _ in addPolygon(&b, x: 0, layer: plane, net: gnd); addPolygon(&b, x: 200, layer: bottom, net: gnd) }
        let r = check(b, rule("Poly"))[0]
        #expect(r.objectsTested == 1 && r.violationCount == 1 && r.violations.first?.layer == bottom, "\(r)")
        #expect(r.violations.first.map { PcbRuleCheck.sentence($0, kind: "UnpouredPolygon") } == "Polygon on Bottom Layer needs a repour")
    }

    /// The first rule by priority whose scope matches a polygon governs it: an allowing InNet / InNetClass rule at priority 1 before
    /// a strict All at 2; a strict InNet('SIG') before an allowing All.
    @Test func scopes() {
        let b = board { b, gnd, sig in addPolygon(&b, x: 0, net: gnd); addPolygon(&b, x: 200, net: sig) }
        for scope in ["InNet('GND')", "InNetClass('Power')"] {
            let r = check(b, rule("Allow", priority: 1, scope1: scope, ["ALLOWUNPOURED": "TRUE"]), rule("Strict", priority: 2))
            #expect(r[0].objectsTested == 1 && r[0].violationCount == 0 && r[1].objectsTested == 1 && r[1].violationCount == 1, "\(scope): \(r)")
            #expect(r[1].violations.first.flatMap(polygon) == 1, "\(scope)")
        }
        let r = check(b, rule("Strict", priority: 1, scope1: "InNet('SIG')"), rule("Allow", priority: 2, ["ALLOWUNPOURED": "TRUE"]))
        #expect(r[0].objectsTested == 1 && r[0].violations.first.flatMap(polygon) == 1 && r[1].objectsTested == 1 && r[1].violationCount == 0, "\(r)")
        // A polygon is no component's: InComponent governs none.
        let none = check(b, rule("Comp", priority: 1, scope1: "InComponent('U1')"), rule("All", priority: 2))
        #expect(none[0].objectsTested == 0 && none[1].objectsTested == 2 && none[1].violationCount == 2, "\(none)")
    }

    /// An ALLOW key other than TRUE or FALSE refuses the rule, which shadows the rules below; a saved waiver of a polygon
    /// (`Polygon`, Likely; `Poly` too) marks its violation waived.
    @Test func refusalsAndWaivers() {
        var b = board { b, gnd, _ in addPolygon(&b, x: 0, net: gnd) }
        let r = check(b, rule("Bad", priority: 1, ["ALLOWSHELVED": "MAYBE"]), rule("Next", priority: 2))
        #expect(r[0].status == .notChecked(reason: "ALLOWSHELVED MAYBE is unreadable") && r[0].violationCount == 0, "\(r[0])")
        guard case .partial(let why) = r[1].status else { Issue.record("shadowed rule is \(r[1].status)"); return }
        #expect(why.contains("the higher-priority rule Bad is not checked") && r[1].violationCount == 1, "\(r[1])")
        b.waivedViolations = [PCBWaivedViolation(rule: 1, objects: [.init(kind: "Polygon", index: 0)])]
        let waived = check(b, rule("Poly"))[0]
        #expect(waived.status == .checked && waived.violationCount == 0 && waived.waivedCount == 1 && waived.waived.first?.waived == true, "\(waived)")
        b.waivedViolations = [PCBWaivedViolation(rule: 1, objects: [.init(kind: "Poly", index: 0)])]
        #expect(check(b, rule("Poly"))[0].waivedCount == 1)
    }

    /// Unary: "Objects tested"; the rule editor's Test lists the kind.
    @Test func unaryKind() {
        #expect(PcbRuleCheck.unary("UnpouredPolygon") && PcbRuleCheck.unary("unpouredpolygon"))
    }

    /// Live: piece edits (one added to the empty pour, moved, the stale polygon's removed, one moved to the stale polygon) never
    /// move the verdict: the advanced state equals a fresh run and `preview` adds nothing. Polygon row edits (shelve, layer,
    /// removal) rebuild the state (`advanced` answers nil) and a fresh run gives the expected violations.
    @Test func advancedAndPreviewEqualAFreshRun() throws {
        let rules = [rule("Poly")]
        var p0: PolygonID!, p1: PolygonID!, gnd: NetID!
        let board = board { b, g, _ in
            gnd = g; p0 = addPolygon(&b, x: 0, net: g); p1 = addPolygon(&b, x: 200, layer: bottom, net: g, stale: false)
            b.tracks.append(piece(p0, x: 0, net: g))
        }
        var state = fresh(board, rules)
        #expect(Set(state.violations.keys.compactMap(\.polygon)) == [0], "\(state.violations.keys)")
        var moved = piece(p1, x: 200, layer: bottom, net: gnd); moved.startY = 20 * mil; moved.endY = 20 * mil
        var reowned = moved; reowned.header = .init(layer: top, net: gnd, polygon: p0); reowned.startX = 10 * mil; reowned.endX = 90 * mil
        let steps: [(String, BoardDelta, Set<UInt32>)] = [
            ("a piece added to the empty pour", BoardDelta(added: [.init(.track(piece(p1, x: 200, layer: bottom, net: gnd)))]), [0]),
            ("the piece moved", BoardDelta(changed: [PrimitiveRef(.tracks, 1): .track(moved)]), [0]),
            ("the stale polygon's piece removed", BoardDelta(removed: [PrimitiveRef(.tracks, 0)]), [0]),
            ("the piece moved to the stale polygon", BoardDelta(changed: [PrimitiveRef(.tracks, 1): .track(reowned)]), [0]),
        ]
        var current = board
        for (label, delta, expected) in steps {
            let before = state.violations, preview = state.preview(delta)
            let next = try delta.applied(to: current).board
            let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)"), reference = fresh(next, rules)
            expectSameViolations(advanced.violations, reference.violations, label)
            expectSameCounts(advanced, reference, label)
            #expect(Set(advanced.violations.keys.compactMap(\.polygon)) == expected, "\(label): \(advanced.violations.keys)")
            let added = advanced.violations.filter { before[$0.key] != $0.value }
            #expect(added.isEmpty && preview.isEmpty, "\(label): \(added) \(preview)")
            state = advanced; current = next
        }
        // Polygon rows: shelve the empty pour, move the stale polygon to Bottom, remove the stale polygon with its piece.
        func change(_ id: PolygonID, _ edit: (inout Polygon) -> Void) throws -> BoardDelta {
            let saved = try BoardDelta.polygon(id, in: current)
            var row = saved.row
            edit(&row)
            return BoardDelta(changedPolygons: [id.slot: .init(row, outline: saved.outline)])
        }
        let rows: [(String, BoardDelta, Set<UInt32>)] = [
            ("shelve the empty pour", try change(p1) { $0.shelved = true }, [0, 1]),
            ("the stale polygon to Bottom", try change(p0) { $0.layer = bottom }, [0, 1]),
            ("remove the stale polygon", try BoardDelta.polygonRemoved(p0, in: current), [1]),
        ]
        for (label, delta, expected) in rows {
            let next = try delta.applied(to: current).board
            #expect(state.advanced(to: next, index: SpatialIndex(next)) == nil, "\(label): a polygon row change rebuilds")
            state = fresh(next, rules); current = next
            #expect(Set(state.violations.keys.compactMap(\.polygon)) == expected, "\(label): \(state.violations.keys)")
        }
        #expect(state.violations.values.first?.layer == bottom && state.violations.values.first?.slot == true)
    }

    /// Corpus: TI PROC181E1 (Altium 26.1.1 Modified Polygon 0): its 4 signal-layer polygons without pieces store no
    /// pour state key, so they are empty pours: no violation of its rule, no unpoured copper reason. via2 (thesourcerer8): the one
    /// polygon its saved `TModifiedPolygonViolation` names (PRIM1INDEX 1) stores COPPERINVALIDATE=TRUE and reads stale.
    @Test func corpusEmptyPoursAndStaleRecord() async throws {
        let ti = Corpus.root.appending(path: "ti-tmds62levm/design/PROC181E1-1_BRD_11_3.pcbdoc")
        let via2 = Corpus.root.appending(path: "fixtures/design/thesourcerer8_altium2kicad/via2.PcbDoc")
        guard FileManager.default.fileExists(atPath: ti.path), FileManager.default.fileExists(atPath: via2.path) else { try Test.cancel("corpus missing under \(Corpus.root.path)") }
        let board = try await PcbDocument(data: Data(contentsOf: ti, options: .alwaysMapped)).board
        let rules = board.rules.rules.filter { $0.enabled && $0.kind == "UnpouredPolygon" }
        let scene = PCBScene(board)
        let r = try #require(PcbRuleCheck.run(board, scene: scene, rules: rules).results.first)
        #expect(r.status == .checked && r.objectsTested == 274 && r.violationCount == 0, "\(r)")
        #expect(PcbCopper(board, scene: scene).unpoured == 0)
        let stale = try await PcbDocument(data: Data(contentsOf: via2)).board.polygons.columns.pourStale
        #expect(stale[0] == false && stale[1] == true)
    }

    /// Corpus smoke: binary PcbDocs with an UnpouredPolygon rule run without a crash; the counts are printed, never asserted.
    @Test func corpusSmoke() async throws {
        let files = Corpus.files(keys: [.fileSizeKey])
            .filter { $0.pathExtension.lowercased() == "pcbdoc" }
            .filter { (try? FileHandle(forReadingFrom: $0).read(upToCount: 4)) == Data([0xD0, 0xCF, 0x11, 0xE0]) }
            .sorted { ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        var ran = 0
        for url in files where ran < 3 {
            let board = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped)).board
            let rules = board.rules.rules.filter { $0.enabled && $0.kind == "UnpouredPolygon" }
            guard !rules.isEmpty, board.polygons.slotCount > 0 else { continue }
            ran += 1
            let report = PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules)
            print("unpoured polygons \(url.lastPathComponent): " + report.results.map { "\($0.rule) \($0.status): \($0.objectsTested) tested, \($0.violationCount) violations" }.joined(separator: "; "))
            print("  first: \(report.results.first?.violations.first.map { PcbRuleCheck.sentence($0, kind: "UnpouredPolygon") } ?? "none")")
        }
        if ran == 0 { try Test.cancel("no binary PcbDoc with polygons and an UnpouredPolygon rule under \(Corpus.root.path)") }
    }
}
