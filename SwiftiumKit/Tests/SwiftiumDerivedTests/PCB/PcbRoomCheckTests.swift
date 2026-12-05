import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumDerived

// B3 rules U4: RoomDefinition (`KINDn`, `VXn`, `VYn`, `CXn`, `CYn`, `Rn`, `SAn`, `EAn`, `CONFINEMENTSTYLE`) on generated
// boards, rules from the real Rules6 keys. Rooms are 1000 mil squares from the origin unless said otherwise.
private let mil: Int64 = 10_000
private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF)
private let zero = " 0.00000000000000E+0000"

/// Line vertices as Altium saves a room (the first point again last).
private func outline(_ corners: [(Int64, Int64)]) -> [String: String] {
    var f: [String: String] = [:]
    for (i, c) in corners.enumerated() {
        f["KIND\(i)"] = "0"; f["VX\(i)"] = "\(c.0)mil"; f["VY\(i)"] = "\(c.1)mil"; f["CX\(i)"] = "0mil"; f["CY\(i)"] = "0mil"; f["R\(i)"] = "0mil"
        f["SA\(i)"] = zero; f["EA\(i)"] = zero
    }
    return f
}

private func square(_ x: Int64 = 0, _ size: Int64 = 1000) -> [String: String] { outline([(x, 0), (x + size, 0), (x + size, size), (x, size), (x, 0)]) }

/// A RoomDefinition rule: ConfineIn, the common keys Altium writes, `fields` over them (an empty value: the key left out).
private func room(_ name: String, priority: Int = 1, scope1: String = "All", _ fields: [String: String] = square()) -> PcbRules.Rule {
    var r = PcbRules.Rule(index: priority, kind: "RoomDefinition", category: .init(kind: "RoomDefinition"), name: name, enabled: true, priority: priority, comment: "",
                          scope1: scope1, scope2: "All", constraints: [], raw: [])
    let all = ["NAME": name, "LAYER": "TOP", "CONFINEMENTSTYLE": "ConfineIn", "LOCKCOMPONENTS": "FALSE", "FORMATCOPY": "TRUE"].merging(fields) { $1 }
    r.native = all.filter { !$0.value.isEmpty }.sorted { $0.key < $1.key }.map { .init(key: $0.key, value: $0.value, type: .text) }
    return r
}

/// A 20 mil square SMD pad centred at (x, y) mil.
private func pad(_ x: Int64, _ y: Int64, _ c: ComponentID?) -> Pad {
    let land = PadShape(shape: 2, sizeX: 20 * mil, sizeY: 20 * mil)
    return Pad(header: .init(layer: top, component: c), designator: "1", x: x * mil, y: y * mil, top: land, middle: land, bottom: land, holeSize: 0, rotation: 0, plated: false, stackMode: 0)
}

/// A 40 mil track centred at (x, y) mil.
private func wire(_ x: Int64, _ y: Int64, _ c: ComponentID?) -> Track {
    Track(header: .init(layer: top, component: c), startX: (x - 20) * mil, startY: y * mil, endX: (x + 20) * mil, endY: y * mil, width: 4 * mil)
}

/// Components U1, U2 ... at the given (x, y) mil, each with one pad there; component class Power holds U1.
private func board(_ at: [(Int64, Int64)]) -> Board {
    var b = Board()
    b.layers.append(BoardLayer(layer: top, name: "Top Layer", stackPosition: 0)); b.layers.append(BoardLayer(layer: bottom, name: "Bottom Layer", stackPosition: 1))
    for (i, p) in at.enumerated() {
        let c = b.components.append(Component(layer: top, x: p.0 * mil, y: p.1 * mil, rotation: 0, designator: "U\(i + 1)", pattern: "P"))
        b.pads.append(pad(p.0, p.1, c))
    }
    var classes = PcbClasses()
    classes.componentClasses = [.init(name: "Power", members: ["U1"])]
    b.classes = classes
    return b
}

private func check(_ board: Board, _ rules: PcbRules.Rule...) -> [PcbRuleCheck.Result] { PcbRuleCheck.run(board, scene: PCBScene(board), rules: rules).results }

private func component(_ v: PcbRuleCheck.Violation) -> UInt32? { if case .component(let id) = v.objects.first { id.slot } else { nil } }
private func components(_ r: PcbRuleCheck.Result) -> [UInt32] { r.violations.compactMap(component).sorted() }

@Suite struct PcbRoomCheckTests {
    /// U1 inside, U2 crossing the right edge, U3 fully outside, U4 touching the edge from inside, U5 touching it from outside.
    private static let edge: [(Int64, Int64)] = [(500, 500), (1000, 500), (1500, 500), (990, 500), (1010, 500)]

    /// ConfineIn: crossing and outside one each (touching from outside is outside), inside and touching from inside none; the
    /// violation names the component, is keyed by its pad on its side, at its extent's centre. CONFINEMENTSTYLE absent reads ConfineIn.
    @Test func confineIn() throws {
        let b = board(Self.edge)
        let r = check(b, room("Power_Room"))[0]
        #expect(r.status == .checked && r.objectsTested == 5 && components(r) == [1, 2, 4], "\(r)")
        let v = try #require(r.violations.first { component($0) == 2 })
        #expect(v.key.a == PrimitiveRef(.pads, 2) && v.key.b == nil && v.layer == top && v.measured == 0 && v.required == 0 && !v.slot, "\(v)")
        #expect(v.location == ScenePoint(x: Double(1500 * mil), y: Double(500 * mil)) && v.bounds.minX == Double(1490 * mil) && v.bounds.maxY == Double(510 * mil), "\(v.bounds)")
        #expect(PcbRuleCheck.sentence(v, kind: "RoomDefinition") == "Component U3 is outside room Power_Room")
        let absent = check(b, room("Default", square().merging(["CONFINEMENTSTYLE": ""]) { $1 }))[0]
        #expect(absent.status == .checked && components(absent) == [1, 2, 4], "\(absent)")
    }

    /// ConfineOut: inside, crossing and touching from inside one each; outside and touching from outside none.
    @Test func confineOut() throws {
        let r = check(board(Self.edge), room("Keepout_Room", square().merging(["CONFINEMENTSTYLE": "ConfineOut"]) { $1 }))[0]
        #expect(r.status == .checked && r.objectsTested == 5 && components(r) == [0, 1, 3], "\(r)")
        let v = try #require(r.violations.first { component($0) == 0 })
        #expect(v.slot && PcbRuleCheck.sentence(v, kind: "RoomDefinition") == "Component U1 is inside room Keepout_Room", "\(v)")
    }

    /// The right edge bulges out (an arc vertex from (1000, 0) to (1000, 1000) around (1000, 500), 270 to 90 degrees): a component in
    /// the bulge is inside, one in the box's cut corner outside.
    @Test func arcEdgedRoom() {
        var f = square()
        f.merge(["KIND2": "1", "CX2": "1000mil", "CY2": "500mil", "R2": "500mil", "SA2": " 2.70000000000000E+0002", "EA2": " 9.00000000000000E+0001"]) { $1 }
        let r = check(board([(1300, 500), (1450, 50), (500, 500)]), room("Round", f))[0]
        #expect(r.status == .checked && r.objectsTested == 3 && components(r) == [1], "\(r)")
    }

    /// Two rooms: the priority-1 one scoped to U1 (InComponent, then InComponentClass) over 0..1000, the priority-2 All one over
    /// 2000..3000. The first decides U1 both ways (inside its room: none; inside the other room only: a violation of the first).
    @Test func scopes() {
        for scope in ["InComponent('U1')", "InComponentClass('Power')"] {
            let inFirst = check(board([(500, 500), (500, 500)]), room("First", scope1: scope), room("Second", priority: 2, square(2000)))
            #expect(inFirst[0].objectsTested == 1 && inFirst[0].violationCount == 0 && inFirst[1].objectsTested == 1 && components(inFirst[1]) == [1], "\(scope): \(inFirst)")
            let inSecond = check(board([(2500, 500), (2500, 500)]), room("First", scope1: scope), room("Second", priority: 2, square(2000)))
            #expect(components(inSecond[0]) == [0] && inSecond[1].objectsTested == 1 && inSecond[1].violationCount == 0, "\(scope): \(inSecond)")
        }
    }

    /// No vertex, an unreadable VX, an unknown CONFINEMENTSTYLE, too few points and arcs off their vertices refuse the rule with a
    /// reason; a refused rule shadows the rules below it.
    @Test func refusals() {
        let b = board([(1500, 500)])
        var none = square()
        for k in Array(none.keys) { none[k] = "" }
        #expect(check(b, room("None", none))[0].status == .notChecked(reason: "no room outline (VX0)"))
        #expect(check(b, room("BadVX", square().merging(["VX1": "abc"]) { $1 }))[0].status == .notChecked(reason: "VX1 abc is unreadable"))
        #expect(check(b, room("NoVY", square().merging(["VY1": ""]) { $1 }))[0].status == .notChecked(reason: "VY1 (missing) is unreadable"))
        #expect(check(b, room("Style", square().merging(["CONFINEMENTSTYLE": "ConfineSide"]) { $1 }))[0].status == .notChecked(reason: "CONFINEMENTSTYLE ConfineSide is unreadable"))
        #expect(check(b, room("Line", outline([(0, 0), (1000, 0), (0, 0)])))[0].status == .notChecked(reason: "the room outline has fewer than 3 distinct points"))
        #expect(check(b, room("Arc", square().merging(["KIND2": "1", "CX2": "0mil", "R2": "10mil"]) { $1 }))[0].status == .notChecked(reason: "the room outline's arcs do not join its vertices"))
        let shadowed = check(b, room("BadVX", square().merging(["VX1": "abc"]) { $1 }), room("All", priority: 2))
        #expect(shadowed[1].status == .partial(reason: "the higher-priority rule BadVX is not checked") && shadowed[1].violationCount == 1, "\(shadowed[1])")
    }

    /// A saved waiver of the component (`Component`, Components6 slot, Likely) waives its violation; one naming a pad names no
    /// room violation's objects: the violation stays open.
    @Test func waiver() {
        var b = board([(1500, 500)])
        b.waivedViolations = [PCBWaivedViolation(rule: 1, objects: [.init(kind: "Pad", index: 0)])]
        let r = check(b, room("Power_Room"))[0]
        #expect(r.status == .checked && r.violationCount == 1 && r.waivedCount == 0, "\(r)")
        b.waivedViolations = [PCBWaivedViolation(rule: 1, objects: [.init(kind: "Component", index: 0)])]
        let w = check(b, room("Power_Room"))[0]
        #expect(w.status == .checked && w.violationCount == 0 && w.waivedCount == 1, "\(w)")
    }

    /// RoomDefinition says "Objects tested".
    @Test func unaryKind() {
        #expect(PcbRuleCheck.unary("RoomDefinition") && PcbRuleCheck.unary("roomdefinition"))
    }

    /// WorkCount `drcRooms`: the components a full pass reads, only with a RoomDefinition rule.
    @Test func workCount() {
        #if DEBUG
        let b = board(Self.edge)
        WorkCount.track(b.document); defer { WorkCount.untrack(b.document) }
        _ = check(b, room("Power_Room"))
        #expect(WorkCount.count(.drcRooms, b.document) == 5)
        WorkCount.reset(b.document)
        _ = check(b, PcbRules.Rule(index: 1, kind: "Clearance", category: .init(kind: "Clearance"), name: "C", enabled: true, priority: 1, comment: "",
                                   scope1: "All", scope2: "All", constraints: [], raw: []))
        #expect(WorkCount.count(.drcRooms, b.document) == 0)
        #endif
    }

    /// Live: U1 (a pad and a track) moved out of the room and back with its component row (a rebuild), its rows alone moved out
    /// (an advance), one pad moved across the edge, U2 removed: an advanced state equals a fresh run (violations, objects tested)
    /// and every step's preview equals the fresh run's room entries for the component it moves.
    @Test func advancedAndPreviewEqualAFreshRun() throws {
        let rules = [room("Power_Room")]
        var current = board([(500, 500), (1500, 500)])
        let u1 = ComponentID(current.document, 0)
        current.tracks.append(wire(500, 500, u1))
        var state = fresh(current, rules)
        #expect(components(state.report().results[0]) == [1])
        func moved(_ x: Int64, _ y: Int64, component: Bool) -> BoardDelta {
            var delta = BoardDelta(changed: [PrimitiveRef(.pads, 0): .pad(pad(x, y, u1)), PrimitiveRef(.tracks, 0): .track(wire(x, y, u1))])
            if component {
                var row = current.components.columns.row(at: 0, document: current.document)
                row.x = x * mil; row.y = y * mil
                delta.changedComponents = [0: row]
            }
            return delta
        }
        let steps: [(String, () -> BoardDelta, UInt32, Bool)] = [
            ("move U1 out", { moved(1500, 200, component: true) }, 0, false),
            ("and back", { moved(500, 500, component: true) }, 0, false),
            ("move U1's rows out", { moved(3500, 500, component: false) }, 0, true),
            ("and back", { moved(500, 500, component: false) }, 0, true),
            ("move one pad across the edge", { BoardDelta(changed: [PrimitiveRef(.pads, 0): .pad(pad(1000, 500, u1))]) }, 0, true),
            ("remove U2", { BoardDelta(removed: [PrimitiveRef(.pads, 1)], removedComponents: [1]) }, 1, false),
        ]
        for (label, make, slot, advances) in steps {
            let delta = make(), next = try delta.applied(to: current).board, reference = fresh(next, rules)
            let preview = state.preview(delta).filter { component($0) == slot }
            let expected = reference.violations.filter { component($0.value) == slot }
            expectSameViolations(Dictionary(uniqueKeysWithValues: preview.map { ($0.key, $0) }), expected, "preview: \(label)")
            let advanced = state.advanced(to: next, index: SpatialIndex(next))
            #expect((advanced != nil) == advances, "\(label)")
            if let advanced {
                expectSameViolations(advanced.violations, reference.violations, label)
                expectSameCounts(advanced, reference, label)
            }
            state = advanced ?? reference; current = next
        }
        #expect(components(state.report().results[0]) == [0] && state.report().results[0].objectsTested == 1, "U1 across the edge, U2 gone")
    }

    /// Live, body rows: U1 crossing the edge gets a body (its stand-in moves to it), the body alone changes (no delta: advanced
    /// only), the body is removed, then U1's pad moves; alone and with a Height rule (whose advance shares the placement rows): each
    /// advanced state equals a fresh run and each delta's preview equals the fresh run's entries.
    @Test func bodyDeltasEqualAFreshRun() throws {
        var height = PcbRules.Rule(index: 2, kind: "Height", category: .init(kind: "Height"), name: "Height", enabled: true, priority: 1, comment: "",
                                   scope1: "All", scope2: "All", constraints: [], raw: [])
        height.native = [("MAXHEIGHT", "100mil"), ("MINHEIGHT", "0mil"), ("PREFHEIGHT", "50mil")].map { .init(key: $0.0, value: $0.1, type: .text) }
        let mech = PcbLayer(0x0102_000D)
        for rules in [[room("Power_Room")], [room("Power_Room"), height]] {
            var current = board([(1000, 500)])
            let u1 = ComponentID(current.document, 0)
            var state = fresh(current, rules)
            var gain = BoardDelta()
            gain.addedBodies = [PlacedBody(row: ComponentBody(header: .init(layer: mech, component: u1), contours: 0..<0, standoffHeight: 0, overallHeight: 50 * mil),
                                           outline: [(990, 490), (1010, 490), (1010, 510), (990, 510)].map { ContourPoint(x: $0.0 * mil, y: $0.1 * mil) }, record: Data(), model: nil)]
            let steps: [(String, (Board) throws -> (Board, BoardDelta?))] = [
                ("give U1 a body", { b in (try gain.applied(to: b).board, gain) }),
                ("change only the body", { b in
                    var n = b, row = b.bodies.columns.row(at: 0, document: b.document)
                    row.overallHeight = 60 * mil
                    try n.bodies.update(ComponentBodyID(n.document, 0)!, to: row)
                    return (n, nil)
                }),
                ("remove the body", { b in let d = BoardDelta(removed: [PrimitiveRef(.bodies, 0)]); return (try d.applied(to: b).board, d) }),
                ("then move U1's pad", { b in let d = BoardDelta(changed: [PrimitiveRef(.pads, 0): .pad(pad(1000, 400, u1))]); return (try d.applied(to: b).board, d) }),
            ]
            for (label, make) in steps {
                let (next, delta) = try make(current), reference = fresh(next, rules), label = "\(label), \(rules.count) rules"
                if let delta {
                    let preview = state.preview(delta)
                    if delta.addedBodies.isEmpty {
                        expectSameViolations(Dictionary(uniqueKeysWithValues: preview.map { ($0.key, $0) }), reference.violations, "preview: \(label)")
                    } else {
                        // An added row has a private slot on the preview's fork: the same entry keyed by a body, at the same place.
                        let v = try #require(reference.violations.values.first)
                        #expect(preview.count == 1 && preview.allSatisfy { $0.key.a.kind == .bodies && $0.location == v.location && $0.objects == v.objects }, "preview: \(label): \(preview)")
                    }
                }
                let advanced = try #require(state.advanced(to: next, index: SpatialIndex(next)), "\(label)")
                expectSameViolations(advanced.violations, reference.violations, label)
                expectSameCounts(advanced, reference, label)
                #expect(reference.violations.count == 1, "\(label): \(reference.violations)")
                state = advanced; current = next
            }
        }
    }

    /// `WithinRoom` reads the board's saved rooms: a pad by its centre (the edge counts as inside), a track by its widened ends (one
    /// crossing the edge is not within), a component by its primitives; names take wildcards; an absent room matches nothing; a
    /// room whose outline is unreadable leaves the objects outside the readable rooms unknown.
    @Test func withinRoomScope() {
        var b = board([(500, 500), (1000, 500), (1500, 500)])
        b.tracks.append(wire(150, 500, nil)); b.tracks.append(wire(1000, 300, nil))
        b.rules = PcbRules(rules: [room("R"), room("Bad", priority: 2, square().merging(["VX1": "abc"]) { $1 })], issues: [])
        let e = PcbQueryEvaluator(b)
        for text in ["WithinRoom('R')", "WithinRoom('r*')", "WithinRoom('Nope', 'R')"] {
            let m = e.match(text)
            #expect(m.status == .exact && m.primitiveCount == 3 && m.componentCount == 2, "\(text): \(m.status) \(m.primitiveCount) \(m.componentCount)")
            #expect(m.matchedPrimitives == Set([PrimitiveRef(.pads, 0), PrimitiveRef(.pads, 1), PrimitiveRef(.tracks, 0)].map { ObjectRef.primitive(b.document, $0) }), "\(text)")
        }
        #expect(e.match("WithinRoom('Nope')").status == .exact && e.match("WithinRoom('Nope')").primitiveCount == 0)
        #expect(e.match("WithinRoom('Bad')").status == .partial(unsupported: ["WithinRoom"]))
    }

    /// TI PROC181E1's shape: a room rule `WithinRoom('R')`, `OnLayer('Top Layer')` at 2 mil over an All, All rule at
    /// 8 mil. Pad pairs 5 mil apart inside the room, across its edge (one pad inside is enough) and outside: only the outside pair
    /// breaks the All rule, and the room rule is exact (WithinRoom was unknown, so every pair fell to the All rule).
    @Test func roomScopedClearanceGovernsItsPairs() {
        var b = board([(500, 500), (525, 500), (990, 500), (1015, 500), (1500, 500), (1525, 500)])
        b.rules = PcbRules(rules: [room("R")], issues: [])
        func clearance(_ name: String, _ priority: Int, _ scope1: String, _ scope2: String, _ gap: String) -> PcbRules.Rule {
            var r = PcbRules.Rule(index: priority, kind: "Clearance", category: .init(kind: "Clearance"), name: name, enabled: true, priority: priority, comment: "",
                                  scope1: scope1, scope2: scope2, constraints: [], raw: [])
            r.native = [.init(key: "GAP", value: gap, type: .text)]
            return r
        }
        let results = check(b, clearance("Room", 1, "WithinRoom('R')", "OnLayer('Top Layer')", "2mil"), clearance("Default", 2, "All", "All", "8mil"))
        #expect(results[0].status == .checked && results[0].violationCount == 0, "\(results[0])")
        #expect(results[1].status == .checked && results[1].violationCount == 1, "\(results[1])")
        #expect(results[1].violations.first.map { Set([$0.key.a, $0.key.b]) } == [PrimitiveRef(.pads, 4), PrimitiveRef(.pads, 5)], "\(results[1].violations)")
    }

    /// Corpus TI PROC181E1 (Altium 26.1.1 batch DRC): the Clearance rules' open counts equal Altium's, 11 on
    /// Default_L1 (TOP), 8 on Default_L6 (BOTTOM), 1 on Default_L3 (L3-SIGNAL-1), none elsewhere.
    @Test func corpusTiClearanceMatchesAltium() async throws {
        let url = Corpus.root.appending(path: "ti-tmds62levm/design/PROC181E1-1_BRD_11_3.pcbdoc")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("\(url.path) absent") }
        let board = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped)).board
        let rules = board.rules.rules.filter { $0.enabled && $0.kind == "Clearance" }
        let report = PcbDrc(board, scene: PCBScene(board), rules: rules, connectivity: false).report(cap: .max)
        let open = Dictionary(uniqueKeysWithValues: report.results.map { ($0.rule, $0.violationCount) })
        #expect(open.filter { $0.value > 0 } == ["Default_L1": 11, "Default_L6": 8, "Default_L3": 1], "\(open.filter { $0.value > 0 })")
    }

    /// Corpus boards that save rooms (smoke: no crash, counts printed, never asserted).
    @Test func corpusSmoke() async throws {
        let named: Set = ["Urukul.PcbDoc", "PROC181E1-1_BRD_11_3.pcbdoc", "Fastino_Ground_Isolator.PcbDoc", "eDP_adapter_dvt1.PcbDoc", "vias.PcbDoc", "via2.PcbDoc"]
        var boards = 0
        for url in Corpus.files().filter({ named.contains($0.lastPathComponent) }) {
            let board = try await PcbDocument(data: Data(contentsOf: url, options: .alwaysMapped)).board
            let rules = board.rules.rules.filter { $0.enabled && PcbRuleOracle.roomKinds.contains($0.kind) }
            guard !rules.isEmpty else { print("rooms \(url.lastPathComponent): no enabled RoomDefinition rule"); continue }
            boards += 1
            #if DEBUG
            WorkCount.track(board.document)
            #endif
            let state = PcbDrc(board, scene: PCBScene(board), rules: rules, index: SpatialIndex(board), connectivity: false), report = state.report()
            #if DEBUG
            var work = "drcRooms \(WorkCount.count(.drcRooms, board.document))"
            WorkCount.untrack(board.document)
            #else
            var work = "work counts in Debug only"
            #endif
            if let s = (0..<board.pads.slotCount).first(where: { board.pads.isLive($0) && board.components.isLive(Int(board.pads.header.component[$0])) }) {
                var row = board.pads.columns.row(at: s, document: board.document)
                row.x += 10 * mil
                let clock = ContinuousClock.now
                _ = state.preview(BoardDelta(changed: [PrimitiveRef(.pads, UInt32(s)): .pad(row)]))
                work += ", pad-move preview \(ContinuousClock.now - clock)"
            }
            let line = report.results.map { "\($0.rule): \($0.status), \($0.objectsTested) tested, \($0.violationCount) violations" }
            print("rooms \(url.lastPathComponent): \(board.components.count) components, \(rules.count) rooms, \(work); " + line.joined(separator: "; "))
        }
        guard boards > 0 else { try Test.cancel("no corpus PcbDoc with a RoomDefinition rule under \(Corpus.root.path)") }
    }
}
