import AltiumFormats
import Foundation
@testable import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

private let mil: Int64 = 10_000

/// A fresh parse of the same bytes as a new version: not a version of the tables (a reparse).
private struct Reparse: Command {
    let document: PcbDocument
    func apply(to _: PcbDocument) throws(CommandError) -> PcbDocument { document }
}

@Suite struct PcbLiveCheckTests {
    private func folder() -> URL { Corpus.package.appending(path: ".build/pcb-live-tests/" + UUID().uuidString) }

    #if DEBUG  // reads WorkCount, which counts only in Debug
    /// The live state advances on an edit, its undo and its redo without a full pass (no scene, a handful of lands); a rule edit
    /// and a reparse rebuild it (one scene).
    @Test func editUndoAndRedoAdvanceARuleEditAndAReparseRebuild() async throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbPrimitiveFixture.write(in: folder)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        let editor = try await project.pcbEditor(at: file.path)
        let opened = await editor.current, document = opened.document.board.document
        _ = try await project.pcbPicker(at: file.path)
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        let first = try #require(await editor.liveCheck())
        #expect(WorkCount.count(.scene, document) == 1 && first.landCount > 0 && first.rules.count == 1)
        func advance(_ label: String) async throws -> PcbDrc {
            WorkCount.reset(document)
            let state = try #require(await editor.liveCheck())
            #expect(WorkCount.count(.scene, document) == 0 && WorkCount.count(.index, document) == 0 && WorkCount.count(.drcLands, document) <= 2, "\(label): \(PerfBaseline.work(document))")
            return state
        }
        // Track(0) is free on GND: moved 50 mil up, its land is rebuilt, nothing else.
        let board = await editor.board(), id = TrackID(document, 0)!
        var moved = try #require(board.tracks[id]); moved.startY += 50 * mil; moved.endY += 50 * mil
        _ = try await editor.apply([PcbEdit.delta(BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(moved)]))], base: opened.token, label: "Move")
        let edited = try await advance("edit")
        #expect(edited.board.tracks[id] == moved && edited.landCount == first.landCount + 1, "a tombstone and a new land")
        _ = try await editor.undo()
        let undone = try await advance("undo")
        #expect(undone.board.tracks[id] == board.tracks[id])
        _ = try await editor.redo()
        let redone = try await advance("redo")
        #expect(redone.board.tracks[id] == moved)
        let freshRedo = PcbDrc(redone.board, scene: PCBScene(redone.board), rules: redone.rules, index: SpatialIndex(redone.board))
        #expect(Set(redone.violations.keys) == Set(freshRedo.violations.keys), "redo: \(Set(redone.violations.keys).symmetricDifference(freshRedo.violations.keys))")
        // A rule edit: the evaluator and the oracle depend on it, so the state is rebuilt in the background.
        let current = await editor.current
        let rule = PcbConstraintEdit.RuleRef(try #require(current.document.board.rules.rules.first { $0.kind == "Clearance" }))
        _ = try await editor.apply([PcbEdit.constraints([.ruleValue(rule: rule, key: "GAP", value: "12mil")])], base: current.token, label: "Gap")
        WorkCount.reset(document)
        let rebuilt = try #require(await editor.liveCheck())
        #expect(WorkCount.count(.scene, document) == 1 && rebuilt.landCount == first.landCount && rebuilt.oracle.clearance.first?.gap == 120_000)
        // A reparse: tables that are not versions of the last built state's.
        let bytes = try Data(contentsOf: file)
        let reparsed = try await PcbDocument(data: bytes, document: document, sourceURL: file)
        let token = await editor.current.token
        _ = try await editor.session.apply(Transaction("Reparse", base: token, commands: [Reparse(document: reparsed)]))
        WorkCount.reset(document)
        let again = try #require(await editor.liveCheck())
        #expect(WorkCount.count(.scene, document) == 1 && again.landCount == first.landCount)
        await project.close()
    }
    #endif

    /// DF-34 (drc-mask-silk A5): the live check's full pass (`wholeCopper()`) checks a plated barrel at a removed inner land as
    /// the batch does, and the pour engine sharing those lands leaves the barrel out. An added GND via (12 mil hole, 24 mil land)
    /// whose Mid-Layer 1 land is removed and a VCC track on Mid-Layer 1 8 mil from its barrel under the fixture's 10 mil rule.
    /// Live and batch Clearance violations are the same, the barrel pair among them.
    @Test func theFullPassChecksBarrelsAndThePourSkipsThem() async throws {
        let folder = folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = try PcbPrimitiveFixture.write(in: folder)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        let editor = try await project.pcbEditor(at: file.path)
        let opened = await editor.current, board = opened.document.board
        let gnd = try #require(NetID(board.document, 0)), vcc = try #require(NetID(board.document, 1))
        let mid1 = PcbLayer(0x0100_0002), viaRef = PrimitiveRef(.vias, UInt32(board.vias.slotCount)), trackRef = PrimitiveRef(.tracks, UInt32(board.tracks.slotCount))
        let via = Via(header: .init(layer: PcbLayer(0x0103_000F), net: gnd), x: 1000 * mil, y: 1000 * mil, diameter: 24 * mil, holeSize: 12 * mil,
                      startLayer: PcbLayer(0x0100_0001), endLayer: PcbLayer(0x0100_FFFF), removedLands: 1 << 1)
        let track = Track(header: .init(layer: mid1, net: vcc), startX: 950 * mil, startY: 1016 * mil, endX: 1050 * mil, endY: 1016 * mil, width: 4 * mil)
        // The writer refuses a via with removed lands, so the edited board comes in as a new document (the live check's first build).
        var edited = opened.document
        edited.board = try BoardDelta(added: [.init(.via(via)), .init(.track(track))]).applied(to: board).board
        _ = try await editor.session.apply(Transaction("Add", base: opened.token, commands: [Reparse(document: edited)]))
        let state = await editor.state(), now = state.board
        let live = try #require(await editor.liveCheck())
        let batch = PcbRuleCheck.run(now, scene: PCBScene(now), rules: now.rules.rules.filter(\.enabled), boardOutline: state.document.boardOutline())
        let clearance = try #require(batch.results.first)
        let liveKeys = Set(live.violations.keys.filter { $0.rule == 0 })
        #expect(liveKeys == Set(clearance.violations.map(\.key)), "\(liveKeys.symmetricDifference(clearance.violations.map(\.key)))")
        #expect(clearance.violations.contains { $0.layer == mid1 && Set([$0.key.a, $0.key.b]) == [viaRef, trackRef] }, "\(clearance.violations)")
        let engine = try #require(await editor.pourEngine(at: state.version))
        let fresh = PcbPour(now, copper: PcbCopper(now, scene: PCBScene(now, triangulates: false)), oracle: PcbRuleOracle(now, rules: now.rules.rules.filter(\.enabled)),
                            boardOutline: state.document.preview3DParameters().outline)
        #expect(engine.lands.count == fresh.lands.count && engine.lands.count == live.landCount - 1, "the barrel is in the live lands only")
        #expect(zip(engine.lands, fresh.lands).allSatisfy { $0.ref == $1.ref && $0.layer == $1.layer && $0.shapes == $1.shapes })
        await project.close()
    }

    /// The fixture's Clearance rule (position 0) and a 15 mil minimum Width rule (1: every 10 mil fixture track violates it), with
    /// `options` as the board's `Design Rule Checker Options6` record (nil: no stream) and `boardProps` in Board6.
    private func open(options: String?, rules extra: [String] = [], boardProps: String = "") async throws -> (ProjectSession, PcbEditingSession, URL) {
        let folder = folder()
        func props(_ text: String) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: (text.utf8.count + 1) >> (8 * $0)) } + Array(text.utf8) + [0] }
        let width = "|SELECTION=FALSE|RULEKIND=Width|NETSCOPE=AnyNet|LAYERKIND=SameLayer|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All|NAME=Width|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=WIDTHRUL|MINLIMIT=15mil|MAXLIMIT=20mil|PREFEREDWIDTH=15mil"
        let data = PcbPrimitiveFixture.board(streams: options.map { [("Design Rule Checker Options6/Data", props($0))] } ?? [], rules: [width] + extra, boardProps: boardProps)
        let file = try PcbPrimitiveFixture.write(in: folder, data: data)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        return (project, try await project.pcbEditor(at: file.path), folder)
    }

    /// drc-view U4 (C1): the live check reports only the online Rules To Check kinds (an empty list: none), Tools > Design Rule
    /// Check and `checkRules` only the batch ones (the others not checked, with the reason); the state keeps every enabled rule, so
    /// routing's Width (`oracle.width`) is unchanged, and the drag preview reports nothing either. Without the stream every rule
    /// is reported on both paths.
    @Test func rulesToCheckFilterWhatIsReportedNotTheOracle() async throws {
        let (project, editor, folder) = try await open(options: "|RECORD=DesignRuleCheckerOptions|RULESETTOCHECK=2,19,999|ONLINERULESETTOCHECK=|")
        defer { try? FileManager.default.removeItem(at: folder) }
        let live = try #require(await editor.liveCheck())
        #expect(live.rules.count == 2 && live.violations.values.contains { $0.key.rule == 1 } && live.reportedViolations.isEmpty, "\(live.violations.keys)")
        #expect(live.oracle.width(net: nil, layer: PcbLayer(0x0100_0001))?.low == Double(15 * mil), "routing keeps the Width rule")
        let board = live.board, id = TrackID(board.document, 0)!
        var moved = try #require(board.tracks[id]); moved.startY += 50 * mil; moved.endY += 50 * mil
        let delta = BoardDelta(changed: [PrimitiveRef(.tracks, 0): .track(moved)])
        var all = live; all.unreported = [:]
        #expect(live.preview(delta).isEmpty && all.preview(delta).contains { $0.key.rule == 1 })
        let off = PcbRuleCheck.Status.notChecked(reason: "off in the board's Rules To Check")
        let full = try #require(await editor.fullLiveCheck()).state
        let report = full.report().results
        #expect(report[0].status == off && report[1].violationCount > 0 && !full.reportedViolations.isEmpty && full.reportedViolations.allSatisfy { $0.key.rule == 1 }, "\(report)")
        let batch = await editor.session.checkRules()
        #expect(batch.results[0].status == off && batch.results[0].violationCount == 0 && batch.results[1].violationCount > 0, "\(batch.results)")
        #expect(await editor.session.checkRules([board.rules.rules[0]]).results[0].status != off, "a rule asked for is checked")
        await project.close()
        let (plain, plainEditor, plainFolder) = try await open(options: nil)
        defer { try? FileManager.default.removeItem(at: plainFolder) }
        let every = try #require(await plainEditor.liveCheck())
        #expect(every.unreported.isEmpty && every.reportedViolations.count == every.violations.count && every.violations.count > 0)
        #expect(await plainEditor.session.checkRules().results.allSatisfy { $0.status != off })
        await plain.close()
    }

    /// drc-view U4 (C5): Tools > Design Rule Check passes the board outline, so BoardOutlineClearance is checked in the app: the
    /// fixture's Track(0) (0 to 100 mil at y 0) crosses the right edge of a Board6 outline ending at x 50 mil.
    @Test func theFullCheckMeasuresTheBoardOutline() async throws {
        let boc = "|SELECTION=FALSE|RULEKIND=BoardOutlineClearance|NETSCOPE=AnyNet|LAYERKIND=SameLayer|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All|NAME=BOC|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=BOCRULE1|GAP=10mil"
        let (project, editor, folder) = try await open(options: nil, rules: [boc], boardProps: "|VX0=-500mil|VY0=-500mil|VX1=50mil|VY1=-500mil|VX2=50mil|VY2=500mil|VX3=-500mil|VY3=500mil")
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = try #require(await editor.fullLiveCheck()?.state.report().results.first { $0.kind == "BoardOutlineClearance" })
        #expect(result.status != .notChecked(reason: "no board outline") && result.violationCount > 0, "\(result)")
        await project.close()
    }
}

#if DEBUG
/// The `pcb-large-drc-advance` scenario of `tools/perf-baseline.json`: the live check advanced for a 5-track move on the open TI
/// board (the tracks of a small net), after its full pass (setup, untimed). Counted per document by `WorkCount`: lands built for
/// the moved tracks only, no scene, no index. Corpus-gated: cancels when the board is absent.
@Suite struct PcbLargeDrcAdvanceWorkTests {
    @Test(.timeLimit(.minutes(8))) func largeDrcAdvance() async throws { try await HeavyTestGate.run { try await body() } }

    private func body() async throws {
        let source = Corpus.root.appending(path: "ti-tmds62levm/design/PROC181E1-1_BRD_11_3.pcbdoc")
        guard FileManager.default.fileExists(atPath: source.path) else { try Test.cancel("TI board missing: \(source.path)") }
        let folder = FileManager.default.temporaryDirectory.appending(path: "pcb-large-drc-advance-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "Board.PcbDoc")
        try FileManager.default.copyItem(at: source, to: file)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let project = try await ProjectSession.open(document: file, store: DocumentStore(recovery: recovery))
        let editor = try await project.pcbEditor(at: file.path)
        let opened = await editor.current, document = opened.document.board.document, board = opened.document.board
        _ = try await project.pcbPicker(at: file.path)
        let clock = ContinuousClock(), setup = clock.now
        let first = try #require(await editor.liveCheck())
        print("PERF-NOTE pcb-large-drc-advance full pass \(clock.now - setup), violations=\(first.violations.count) islands=\(first.connectivity.islandCount) broken=\(first.connectivity.brokenNets().count)")
        // Five free tracks of the net with the fewest tracks (at least five): a small island to re-flood.
        var byNet: [UInt32: [Int]] = [:]
        for s in 0..<board.tracks.slotCount where board.tracks.isLive(s) && board.tracks.header.component[s] == .max && board.tracks.header.polygon[s] == .max && board.tracks.header.net[s] != .max {
            byNet[board.tracks.header.net[s], default: []].append(s)
        }
        let slots = try #require(byNet.values.filter { $0.count >= 5 }.min { $0.count < $1.count || $0.count == $1.count && $0[0] < $1[0] }).prefix(5)
        var changed: [PrimitiveRef: LibraryPrimitive] = [:]
        for s in slots {
            var t = board.tracks.columns.row(at: s, document: document)
            t.startY += 5 * mil; t.endY += 5 * mil
            changed[PrimitiveRef(.tracks, UInt32(s))] = .track(t)
        }
        // DF-1107: one drag sample of the same move (violations and the ratsnest change, on a fork of the touched islands, DF-1185), untimed by the baseline.
        let sample = clock.now, preview = first.preview(BoardDelta(changed: changed), ratsnest: true), sampled = clock.now - sample
        print("PERF pcb-large-drag-preview \(sampled) violations=\(preview.violations.count) nodes=\(first.connectivity.nodeCount) "
              + (preview.ratsnest.map { "changed nets=\($0.nets.count) broken=\($0.broken.count) lines=\($0.lines.count)" } ?? "ratsnest above the preview bounds"))
        #expect(preview.ratsnest != nil || first.connectivity.nodeCount > PcbDrc.ratsnestPreviewNodes)
        _ = try await editor.apply([PcbEdit.delta(BoardDelta(changed: changed))], base: opened.token, label: "Move")
        WorkCount.track(document); defer { WorkCount.untrack(document) }
        WorkCount.reset(document)
        let start = clock.now
        let advanced = try #require(await editor.liveCheck())
        let elapsed = clock.now - start
        print("PERF-NOTE pcb-large-drc-advance violations=\(advanced.violations.count) lands=\(advanced.landCount) stale=\(advanced.connectivity.isStale)")
        PerfBaseline.check("pcb-large-drc-advance", .interactive, elapsed, PerfBaseline.work(document, prefix: "advance."))
        await project.close()
    }
}
#endif
