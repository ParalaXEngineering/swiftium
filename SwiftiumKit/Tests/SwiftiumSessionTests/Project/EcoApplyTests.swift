import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// ECO apply (eco-sync-plan E2) on a corpus project copy (never SWIFTIUM_CORPUS itself): the board changed on the board side,
/// saved, then the schematic compare's lines applied as one delta, one transaction, one undo step.
@Suite(.serialized) struct EcoApplyTests {
    static let ti = "ti-tmds62levm/design/PROC181E1-1_SCH_With_Design_Updates..Notes_V1.0.PrjPcb"

    /// The project folder of `path` copied into a new temp folder; the copied PrjPcb.
    static func copy(_ path: String) throws -> URL {
        let url = Corpus.root.appending(path: path)
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("\(path) unavailable (SWIFTIUM_CORPUS)") }
        let folder = url.deletingLastPathComponent()
        let dir = FileManager.default.temporaryDirectory.appending(path: "eco-apply-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: folder, to: dir.appending(path: folder.lastPathComponent))
        return dir.appending(path: folder.lastPathComponent).appending(path: url.lastPathComponent)
    }

    static func name(_ b: Board, _ slot: UInt32) -> String? { b.nets.isLive(Int(slot)) ? b.nets[NetID(b.document, slot)!]!.name : nil }
    static func key(_ c: EcoChange) -> String { "\(c.kind.rawValue) \(c.subject)" }
    /// The kinds the mutation and its reversal apply on ti.
    static let appliedKinds: [EcoChange.Kind] = [.pinNet, .designator, .comment, .parameter, .relink, .netRenamed, .netRemoved, .netAdded]

    /// About 50 board-side changes the schematic compare then reverses: pad 1 of ten two-pad parts moved onto its pad 2's net,
    /// five designators, three comments, five parameters, one relink (same length), twelve renames, four removals, two spare nets.
    static func mutation(_ b: Board) -> [EcoChange] {
        let p = b.pads.columns
        var padsOf: [UInt32: [String: UInt32]] = [:], padCount: [UInt32: Int] = [:]
        for s in 0..<b.pads.slotCount where b.pads.isLive(s) {
            let net = p.header.net[s]
            if net != .max { padCount[net, default: 0] += 1 }
            if p.header.component[s] != .max { padsOf[p.header.component[s], default: [:]][p.designator[s]] = net }
        }
        func designator(_ id: ComponentID) -> String { b.components[id]!.designator }
        let parts = b.components.ids.filter { !b.components[$0]!.sourceUniqueID.isEmpty }.sorted { CompiledProject.natural(designator($0), designator($1)) }
        let twoPad = parts.filter { id in
            guard let pads = padsOf[id.slot], pads.count == 2, let a = pads["1"], let c = pads["2"] else { return false }
            return a != c && a != .max && c != .max
        }
        var lines: [EcoChange] = [], used = Set<UInt32>()
        for id in twoPad.prefix(10) {
            let pads = padsOf[id.slot]!
            used.formUnion([pads["1"]!, pads["2"]!])
            lines.append(.init(.pinNet, designator(id) + ".1", after: name(b, pads["2"]!)!))
        }
        let rest = Array(twoPad.dropFirst(10))
        for id in rest.prefix(5) { lines.append(.init(.designator, designator(id), after: designator(id) + "X")) }
        for id in rest.dropFirst(5).prefix(3) { lines.append(.init(.comment, designator(id), after: "ECO comment")) }
        let withParameters = parts.filter { !(b.componentParameters[$0.slot] ?? [:]).isEmpty && !rest.prefix(8).contains($0) && !twoPad.prefix(10).contains($0) }
        for id in withParameters.prefix(5) {
            let (name, value) = b.componentParameters[id.slot]!.min { $0.key < $1.key }!
            lines.append(.init(.parameter, designator(id) + " " + name, after: value + "_ECO"))
        }
        if let id = withParameters.dropFirst(5).first {
            var u = b.components[id]!.sourceUniqueID
            let last = u.removeLast()
            lines.append(.init(.relink, designator(id), after: u + (last == "A" ? "B" : "A")))
        }
        let nets = b.nets.ids.filter { !used.contains($0.slot) && (2...20).contains(padCount[$0.slot] ?? 0) }.map { b.nets[$0]!.name }.sorted(by: CompiledProject.natural)
        for n in nets.prefix(12) { lines.append(.init(.netRenamed, n, before: n, after: n + "_M")) }
        for n in nets.dropFirst(12).prefix(4) { lines.append(.init(.netRemoved, n, before: n)) }
        return lines + [.init(.netAdded, "ECO_SPARE_1", after: "ECO_SPARE_1"), .init(.netAdded, "ECO_SPARE_2", after: "ECO_SPARE_2")]
    }

    /// The rows of the copper tables naming net `slot`.
    static func copper(_ b: Board, _ slot: UInt32) -> [PrimitiveRef] {
        [PrimitiveKind.tracks, .arcs, .vias, .fills, .pads].flatMap { kind in
            let table = b.primitiveTables[Int(kind.rawValue)].table
            return (0..<table.slotCount).filter { table.isLive($0) && table.header.net[$0] == slot }.map { PrimitiveRef(kind, UInt32($0)) }
        }
    }

    @Test func tiMutatedCopyAppliesInOneUndoStep() async throws {
        let prj = try Self.copy(Self.ti)
        defer { try? FileManager.default.removeItem(at: prj.deletingLastPathComponent().deletingLastPathComponent()) }
        try await PcbDocument.$savesEcoChanges.withValue(true) {
            // 1. The board side: the mutation through the same planner, saved in place on the copy.
            do {
                let project = try await ProjectSession.open(prj, store: DocumentStore())
                let editor = try await project.pcbEditor(at: try #require(project.mainPCB?.path))
                let current = await editor.current
                let lines = Self.mutation(current.document.board)
                var (planned, delta) = EcoApply.plan(EcoDiff(changes: lines), current.document)
                for line in planned where line.reason != nil { print("mutation refused: \(Self.key(line)): \(line.reason!)") }
                let applied = EcoPlan(lines: planned, delta: delta, pcb: "", version: current.token).applied
                print("mutation applied: \(applied.sorted { $0.key < $1.key })")
                for kind in Self.appliedKinds { #expect(applied[kind, default: 0] > 0, "\(kind)") }
                // A net class member dropped (the planner only adds members), one no other line touches.
                let netLines = Set(lines.filter { [.netRenamed, .netRemoved].contains($0.kind) }.map { $0.subject.uppercased() })
                var classes = delta.classes ?? current.document.board.classes
                if let i = classes.netClasses.firstIndex(where: { !$0.builtIn && $0.members.count >= 2 && !netLines.contains($0.members.last!.uppercased()) }) {
                    print("mutation: \(classes.netClasses[i].name) drops \(classes.netClasses[i].members.removeLast())")
                    delta.classes = classes
                }
                _ = try await editor.apply([.delta(delta)], base: current.token, label: "Mutate")
                try await editor.save()
                await project.close()
            }
            // 2. The schematic compare on the mutated copy: evaluate, apply, compare again.
            let project = try await ProjectSession.open(prj, store: DocumentStore())
            let path = try #require(project.mainPCB?.path), mutated = try Data(contentsOf: URL(filePath: path))
            let editor = try await project.pcbEditor(at: path)
            let before = await editor.current.document.board
            // The popup evaluates on the cached compile (as `eco-diff.background` times it).
            _ = try await project.ecoDiff()
            #if DEBUG
            for id in [project.compileDocument, before.document] { WorkCount.track(id) }
            #endif
            let clock = ContinuousClock(), start = clock.now
            let plan = try await project.ecoEvaluate()
            let evaluated = start.duration(to: clock.now)
            #if DEBUG
            // DF-1435: evaluate runs no writer check (`PcbDocument.ecoCheck`); the apply's commit runs the one.
            func work() -> [String: Int] { PerfBaseline.work(project.compileDocument).merging(PerfBaseline.work(before.document, prefix: "board.")) { $0 + $1 } }
            PerfBaseline.check("eco-evaluate", .background, evaluated, work())
            #endif
            for line in plan.problems { print("problem: \(Self.key(line)): \(line.reason!)") }
            print("applied: \(plan.applied.sorted { $0.key < $1.key }), \(plan.lines.count) lines")
            for kind in Self.appliedKinds { #expect(plan.applied[kind, default: 0] > 0, "\(kind)") }
            // DF-1434: ti stores two parameter groups per component (a System variant one and the default one): its parameter lines apply.
            for line in plan.lines where line.kind == .parameter { #expect(line.reason == nil, "\(Self.key(line)): \(line.reason ?? "")") }
            try await Self.gateOff(prj, gateOn: plan)
            let applyStart = clock.now
            // The commit check passes what evaluate passed here (an `EcoReplanned` would fail the test).
            let result = try await project.ecoApply(plan)
            let applied = applyStart.duration(to: clock.now)
            print("ECO-TIMING evaluate \(evaluated) apply \(applied)")
            #expect(result.version != plan.version)
            #if DEBUG
            // Timed: evaluate + apply (the apply runs in the popup's background tier behind its spinner).
            PerfBaseline.check("eco-apply", .background, evaluated + applied, work())
            #endif
            // D3: a removed net's copper is no-net; a renamed net keeps its copper (pads may move by pin lines).
            let after = await editor.current.document.board
            for slot in plan.delta.removedNets {
                #expect(!after.nets.isLive(Int(slot)))
                for ref in Self.copper(before, slot) { #expect(after.primitiveTables[Int(ref.kind.rawValue)].table.header.net[Int(ref.slot)] == .max, "\(ref)") }
            }
            for (slot, name) in plan.delta.renamedNets {
                #expect(Self.name(after, slot) == name)
                #expect(Self.copper(before, slot).filter { $0.kind != .pads } == Self.copper(after, slot).filter { $0.kind != .pads })
            }
            // D2: what stays is what the plan could not apply.
            let problems = Set(plan.problems.map(Self.key))
            #expect(Set(try await project.ecoDiff().changes.filter { !$0.kind.isInfo }.map(Self.key)) == problems)
            // D1: one undo restores the board as opened, byte for byte on save.
            _ = try await editor.undo()
            let undone = await editor.current.document
            #expect(try await PcbConstraintArchive(document: undone.board.document).savedData(undone) == mutated)
            _ = try await editor.redo()
            try await editor.save()
            await project.close()
            // Saved and reopened: the same.
            let reopened = try await ProjectSession.open(prj, store: DocumentStore())
            #expect(Set(try await reopened.ecoDiff().changes.filter { !$0.kind.isInfo }.map(Self.key)) == problems)
            await reopened.close()
        }
    }

    /// Finding e2cv-1: an ECO adding nets with pins on them and removing none, after an earlier evaluate (each check takes the added
    /// nets' slots from the document counter, so the committed nets land past dead slots): saved and reopened, every pin is on
    /// its added net by name. On a fixture and on the ti board (read from the corpus, never written).
    @Test func addedNetPinsSaveByNameAfterAnEarlierEvaluate() async throws {
        try await Self.addedNetPins(PcbPrimitiveFixture.board(nets: ["GND|UNIQUEID=AAAAAAAA", "VCC|UNIQUEID=BBBBBBBB"], streams: [("Nets6/Header", [2, 0, 0, 0])],
                                                              clean: true, headers: true), count: 1)
        let url = Corpus.root.appending(path: "ti-tmds62levm/design/PROC181E1-1_BRD_11_3.pcbdoc")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("ti board unavailable (SWIFTIUM_CORPUS)") }
        try await Self.addedNetPins(try Data(contentsOf: url), count: 2)
    }

    /// `count` nets added, pad of the first `count` uniquely named components moved onto them (one line each), planned twice, applied,
    /// saved through the session's save check, reopened.
    static func addedNetPins(_ data: Data, count: Int) async throws {
        let document = try await PcbDocument.$savesEcoChanges.withValue(true) { try await PcbDocument(data: data) }
        let b = document.board, p = b.pads.columns
        let designators = Dictionary(grouping: b.components.ids, by: { b.components[$0]!.designator })
        var pins: [(component: UInt32, pad: String, line: String)] = [], seen = Set<UInt32>()
        for s in 0..<b.pads.slotCount where b.pads.isLive(s) && pins.count < count {
            let c = p.header.component[s]
            guard c != .max, !p.designator[s].isEmpty, let name = b.components[ComponentID(b.document, c)!]?.designator, designators[name]?.count == 1,
                  seen.insert(c).inserted else { continue }
            pins.append((c, p.designator[s], name + "." + p.designator[s]))
        }
        try #require(pins.count == count)
        let lines = pins.indices.map { EcoChange(.netAdded, "ECO_ADD_\($0)", after: "ECO_ADD_\($0)") } + pins.enumerated().map { EcoChange(.pinNet, $1.line, after: "ECO_ADD_\($0)") }
        _ = EcoApply.plan(EcoDiff(changes: lines), document)
        let (planned, delta) = EcoApply.plan(EcoDiff(changes: lines), document)
        for line in planned { #expect(line.reason == nil, "\(key(line)): \(line.reason ?? "")") }
        let next = try PcbEdit.delta(delta).apply(to: document)
        let saved = try await PcbConstraintArchive(document: next.board.document).savedData(next)
        let r = try await PcbDocument(data: saved).board, q = r.pads.columns
        for (i, pin) in pins.enumerated() {
            let slots = (0..<r.pads.slotCount).filter { r.pads.isLive($0) && q.header.component[$0] == pin.component && q.designator[$0] == pin.pad }
            #expect(!slots.isEmpty && slots.allSatisfy { name(r, q.header.net[$0]) == "ECO_ADD_\(i)" }, "\(pin.line)")
        }
    }

    /// B1924: a refusing group's units are retried halved: two refusing units among 16 cost 14 checks (not 16 one by one), the
    /// other 14 are kept in order, the two get their reason.
    @Test func refusingGroupIsRetriedByHalves() {
        var calls = 0, kept: [Int] = [], refused: [[Int]] = []
        let units = (0..<16).map { [$0] }
        for part in [units[..<8], units[8...]] {
            EcoApply.halving(part, { unit in
                calls += 1
                if unit.contains(3) || unit.contains(11) { return "no" }
                kept += unit; return nil
            }) { unit, why in refused.append(unit); #expect(why == "no") }
        }
        #expect(kept == (0..<16).filter { $0 != 3 && $0 != 11 })
        #expect(refused == [[3], [11]])
        #expect(calls == 14)
    }

    /// DF-1435, F2: evaluate (no writer check) passes a net removal only the commit check refuses: VCC's free fill holds a NaN
    /// rotation, which the record encoder refuses once the removal makes the fill no-net (`ecoCheck` runs no encoder). The apply
    /// commits nothing and throws `EcoReplanned`: the line is a problem with the writer's reason, the re-plan's delta is empty.
    /// The writer-checked evaluate refuses it at once. (A `Connections6` line of the removed net is pre-screened since DF-1432.)
    @Test func applyReplansWhatOnlyTheCommitCheckRefuses() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "eco-replan-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Unencodable.PcbDoc")
        try PcbPrimitiveFixture.board(streams: [("Nets6/Header", [2, 0, 0, 0])], clean: true, headers: true, fillRotation: .nan).write(to: file)
        try await PcbDocument.$savesEcoChanges.withValue(true) {
            let project = try await ProjectSession.open(document: file, store: DocumentStore())
            let editor = try await project.pcbEditor(at: file.path)
            let current = await editor.current
            let lines = [EcoChange(.netRemoved, "VCC", before: "VCC")]
            let (evaluated, delta) = EcoApply.plan(EcoDiff(changes: lines), current.document, writerCheck: false)
            #expect(evaluated[0].reason == nil && delta.removedNets == [1], "\(evaluated[0].reason ?? "applied")")
            let checked = EcoApply.plan(EcoDiff(changes: lines), current.document).lines
            #expect(checked[0].reason != nil)
            do {
                _ = try await project.ecoApply(EcoPlan(lines: evaluated, delta: delta, pcb: file.path, version: current.token))
                Issue.record("the commit check passed")
            } catch let replanned as EcoReplanned {
                #expect(replanned.plan.problems.map(\.reason) == checked.map(\.reason) && replanned.plan.delta.isEmpty)
                #expect(replanned.plan.version == current.token && !replanned.reason.isEmpty, "\(replanned.reason) / \(checked[0].reason ?? "")")
            }
            #expect(await editor.current.token == current.token)
            await project.close()
        }
    }

    /// Owner decision 2026-11-20: a pad whose designator matches no schematic pin gets a pin-net line to "" (no net). A component
    /// pad's line applies (pad net changes are not gated), the pad saves and reopens no-net, gate on and off.
    @Test func pinNetToNoNetAppliesGateOnAndOff() async throws {
        let data = PcbPrimitiveFixture.board(headers: true)
        for gate in [true, false] {
            let document = try await PcbDocument.$savesEcoChanges.withValue(gate) { try await PcbDocument(data: data) }
            let b = document.board, p = b.pads.columns
            let s = try #require((0..<b.pads.slotCount).first { b.pads.isLive($0) && p.designator[$0] == "1" && p.header.component[$0] != .max })
            #expect(p.header.net[s] != .max)
            let (planned, delta) = EcoApply.plan(EcoDiff(changes: [.init(.pinNet, "U1.1", before: Self.name(b, p.header.net[s]) ?? "", after: "")]), document, writerCheck: false)
            #expect(planned[0].reason == nil, "gate \(gate): \(planned[0].reason ?? "")")
            let next = try PcbEdit.delta(delta).apply(to: document)
            #expect(next.board.pads.columns.header.net[s] == .max, "gate \(gate)")
            let saved = try await PcbConstraintArchive(document: next.board.document).savedData(next)
            #expect(try await PcbDocument(data: saved).board.pads.columns.header.net[s] == .max, "gate \(gate)")
        }
    }

    /// D4, gate off (a second session on the mutated copy): every gated line the gate-on plan applies comes back with
    /// `ecoChangeRefusal`, the delta holds no gated edit, ungated lines (designators, comments, pads on kept nets) still pass.
    static func gateOff(_ prj: URL, gateOn: EcoPlan) async throws {
        try await PcbDocument.$savesEcoChanges.withValue(false) {
            let project = try await ProjectSession.open(prj, store: DocumentStore())
            let plan = try await project.ecoEvaluate()
            let on = Dictionary(gateOn.lines.map { (key($0), $0) }, uniquingKeysWith: { a, _ in a })
            let gated: Set<EcoChange.Kind> = [.netAdded, .netRemoved, .netRenamed, .parameter, .netClass, .componentClass]
            for line in plan.lines where gated.contains(line.kind) && on[key(line)]?.reason == nil && !line.kind.isInfo {
                #expect(line.reason == PcbDocument.ecoChangeRefusal, "\(key(line)): \(line.reason ?? "applied")")
            }
            let d = plan.delta
            #expect(d.addedNets.isEmpty && d.removedNets.isEmpty && d.renamedNets.isEmpty && d.componentParameters.isEmpty && d.classes == nil)
            for kind in [EcoChange.Kind.designator, .comment] { #expect(plan.applied[kind] == gateOn.applied[kind], "\(kind)") }
            #expect(plan.applied[.pinNet, default: 0] > 0)
            await project.close()
        }
    }

    /// The pad-net ECO path (`BoardDelta.isEcoFieldChange`, `ecoFields` deltas only): a component pad's net change passes
    /// `refusal`; the same change in a plain delta, any other field change of that pad, and a designator text change beside its
    /// text, still refuse.
    @Test func padNetPathIsNarrow() async throws {
        let url = Corpus.root.appending(path: "ti-tmds62levm/design").appending(path: "PROC181E1-1_BRD_11_3.pcbdoc")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("ti board unavailable (SWIFTIUM_CORPUS)") }
        let document = try await PcbDocument(data: try Data(contentsOf: url)), b = document.board
        let p = b.pads.columns
        let s = try #require((0..<b.pads.slotCount).first { b.pads.isLive($0) && p.header.component[$0] != .max && p.header.net[$0] != .max })
        let other = try #require(b.nets.ids.first { $0.slot != p.header.net[s] })
        let ref = PrimitiveRef(.pads, UInt32(s))
        guard case var .pad(pad)? = BoardDelta.row(ref, in: b) else { Issue.record("no pad row"); return }
        pad.header.net = other
        func eco(_ changed: [PrimitiveRef: LibraryPrimitive]) -> BoardDelta { var d = BoardDelta(changed: changed); d.ecoFields = true; return d }
        #expect(eco([ref: .pad(pad)]).refusal(in: document) == nil)
        // Outside the ECO apply (a plain `PcbEdit.delta`), the same re-net still refuses.
        #expect(BoardDelta(changed: [ref: .pad(pad)]).refusal(in: document)?.contains("belongs to a component") == true)
        pad.x += 1
        #expect(eco([ref: .pad(pad)]).refusal(in: document)?.contains("belongs to a component") == true)
        let t = b.texts.columns
        let text = PrimitiveRef(.texts, UInt32(try #require((0..<b.texts.slotCount).first { b.texts.isLive($0) && t.isDesignator[$0] && t.header.component[$0] != .max })))
        guard case var .text(row)? = BoardDelta.row(text, in: b) else { Issue.record("no text row"); return }
        row.text += "X"
        #expect(eco([text: .text(row)]).refusal(in: document) == nil)
        row.height += 1
        #expect(eco([text: .text(row)]).refusal(in: document)?.contains("belongs to a component") == true)
    }

    /// DF-1550: a pad re-net carries the free track and via on it to the new net, in the ECO's one undo step; a
    /// chain that also reaches another pad keeping the old net stays whole, with a note on the line; so does one reaching a pad
    /// whose shape cannot be built (the scene draws no land for it: an uncertain contact).
    @Test func padRenetCarriesItsCopper() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "eco-copper-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Copper.PcbDoc")
        try PcbPrimitiveFixture.board(clean: true, headers: true, maskEntry: false).write(to: file)
        try await PcbDocument.$savesEcoChanges.withValue(true) {
            let project = try await ProjectSession.open(document: file, store: DocumentStore())
            let editor = try await project.pcbEditor(at: file.path)
            let b = await editor.current.document.board, h = b.tracks.columns.header, p = b.pads.columns
            let gnd = try #require(b.nets.ids.first { b.nets[$0]!.name == "GND" }), vcc = try #require(b.nets.ids.first { b.nets[$0]!.name == "VCC" })
            let pad1 = try #require((0..<b.pads.slotCount).first { b.pads.isLive($0) && p.designator[$0] == "1" && p.header.component[$0] != .max })
            let pad2 = PrimitiveRef(.pads, UInt32(try #require((0..<b.pads.slotCount).first { b.pads.isLive($0) && p.designator[$0] == "2" && p.header.component[$0] == .max })))
            let free = (0..<b.tracks.slotCount).filter { b.tracks.isLive($0) && h.component[$0] == .max && h.polygon[$0] == .max && h.net[$0] == .max && h.flags[$0] & 0x04 != 0 }  // 0x04 clear: locked
            try #require(free.count >= 2)
            let t1 = PrimitiveRef(.tracks, UInt32(free[0])), t2 = PrimitiveRef(.tracks, UInt32(free[1]))
            let via = PrimitiveRef(.vias, UInt32(try #require((0..<b.vias.slotCount).first { b.vias.isLive($0) && b.vias.columns.header.net[$0] == .max })))
            // Pad U1.1 (TH, 1000, 4000 kticks) - track - via at (1000, 6000) on GND; `shared`: a second track from the via to free pad 2, on GND too;
            // `broken`: pad 2's shape is unsupported (kind 7).
            func setup(shared: Bool, broken: Bool) throws -> BoardDelta {
                var d = BoardDelta()
                func track(_ ref: PrimitiveRef, _ ends: [Int64]) throws {
                    guard case var .track(t)? = BoardDelta.row(ref, in: b) else { throw CommandError.invalidArgument("no track") }
                    (t.startX, t.startY, t.endX, t.endY) = (ends[0], ends[1], ends[2], ends[3]); t.header.net = gnd; t.header.layer = PcbLayer(0x0100_0001)
                    d.changed[ref] = .track(t)
                }
                try track(t1, [1_000_000, 4_000_000, 1_000_000, 6_000_000])
                guard case var .via(v)? = BoardDelta.row(via, in: b) else { throw CommandError.invalidArgument("no via") }
                (v.x, v.y) = (1_000_000, 6_000_000); v.header.net = gnd
                d.changed[via] = .via(v)
                if shared {
                    try track(t2, [1_000_000, 6_000_000, 2_000_000, 4_000_000])
                    guard case var .pad(q)? = BoardDelta.row(pad2, in: b) else { throw CommandError.invalidArgument("no pad") }
                    q.header.net = gnd
                    if broken { (q.top.shape, q.middle.shape, q.bottom.shape) = (7, 7, 7) }
                    d.changed[pad2] = .pad(q)
                }
                return d
            }
            let line = EcoChange(.pinNet, "U1.1", before: "GND", after: "VCC")
            func net(_ board: Board, _ ref: PrimitiveRef) -> UInt32 { board.primitiveTables[Int(ref.kind.rawValue)].table.header.net[Int(ref.slot)] }
            for (shared, broken) in [(false, false), (true, false), (true, true)] {
                let opened = await editor.current.token
                _ = try await editor.apply([.delta(try setup(shared: shared, broken: broken))], base: opened, label: "Setup")
                let current = await editor.current
                let (planned, delta) = EcoApply.plan(EcoDiff(changes: [line]), current.document, writerCheck: false)
                #expect(planned[0].reason == nil, "\(planned[0].reason ?? "")")
                let result = try await project.ecoApply(EcoPlan(lines: planned, delta: delta, pcb: file.path, version: current.token))
                let after = await editor.current.document.board
                #expect(net(after, PrimitiveRef(.pads, UInt32(pad1))) == vcc.slot)
                let chain = [t1, via] + (shared ? [t2] : [])
                for ref in chain { #expect(net(after, ref) == (shared ? gnd.slot : vcc.slot), "shared \(shared): \(ref)") }
                let note = broken ? "uncertain contact with pad 2" : "they also reach pad 2 on GND"
                if shared { #expect(planned[0].note?.contains(note) == true, "\(planned[0].note ?? "no note")") } else { #expect(planned[0].note == nil) }
                // One undo step: the pad and its copper back on GND.
                #expect(result.version != current.token)
                _ = try await editor.undo()
                let undone = await editor.current.document.board
                for ref in chain + [PrimitiveRef(.pads, UInt32(pad1))] { #expect(net(undone, ref) == gnd.slot, "undo, shared \(shared): \(ref)") }
                _ = try await editor.undo()
            }
            await project.close()
        }
    }

}
