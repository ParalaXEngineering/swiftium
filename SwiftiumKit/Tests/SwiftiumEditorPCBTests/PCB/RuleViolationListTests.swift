import CoreGraphics
import Foundation
@testable import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorPCB

/// drc-view U1: the Rule Violations list of the live check (`RuleViolationList`) and the viewer's focus, on the generated board
/// with a Width rule (15-20 mil: its 10 mil tracks break it) beside its Clearance rule, and a no-net track over Track(0).
@MainActor @Suite(.serialized) struct RuleViolationListTests {
    static let width = "|SELECTION=FALSE|RULEKIND=Width|NETSCOPE=AnyNet|LAYERKIND=SameLayer|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All|NAME=Width|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=WIDTHRUL|MINLIMIT=15mil|MAXLIMIT=20mil|PREFEREDWIDTH=15mil"

    @MainActor struct Fixture {
        let folder: URL, project: ProjectSession, viewer: PcbViewer, model: PcbConstraintsModel
        func close() async { model.cancel(); viewer.cancel(); await project.close(); try? FileManager.default.removeItem(at: folder) }
    }

    private func open() async throws -> Fixture {
        let data = PcbPrimitiveFixture.board(runs: [[0, 30_000, 1_000_000, 30_000]], headers: true, rules: [Self.width])
        let (folder, _) = try pcbProject(Array(data))
        let project = try await ProjectSession.open(folder)
        let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
        let viewer = PcbViewer(tab: tab, project: project), model = PcbConstraintsModel(path: tab.path)
        model.start(project); viewer.editor.constraints = model
        for _ in 0..<800 where viewer.board == nil || model.editor == nil { try await Task.sleep(for: .milliseconds(25)) }
        try #require(viewer.board != nil && model.editor != nil)
        await viewer.liveChecked()
        return Fixture(folder: folder, project: project, viewer: viewer, model: model)
    }

    @Test func groupsCountsOrderAndTheStatusBarTotal() async throws {
        let b = try await open(); defer { Task { await b.close() } }
        let list = b.viewer.violationList
        #expect(list.total == b.viewer.controls.liveMarkers.count && b.viewer.liveCheck == .done(violations: list.total))
        #expect(list.groups.count >= 2, "\(list.groups.map(\.name))")
        #expect(zip(list.groups, list.groups.dropFirst()).allSatisfy { $0.rows.count >= $1.rows.count }, "largest group first")
        for g in list.groups { #expect(zip(g.rows, g.rows.dropFirst()).allSatisfy { !RuleViolationList.precedes($1, $0) }, "rows by shortfall") }
        let width = try #require(list.groups.first { $0.kind == "Width" })
        #expect(width.name == "Width" && width.kindTitle == ConstraintFacts.kindTitle("Width") && width.priority == 1 && width.scope == "All <-> All")
        let row = try #require(width.rows.first)
        // The worst Width row: a track or arc under the 15 mil minimum (the generated board's narrowest is an 8 mil arc).
        #expect(row.value(.mil).hasSuffix(" < 15 mil") && (row.subLine.hasPrefix("Track") || row.subLine.hasPrefix("Arc")), "\(row.value(.mil)) \(row.subLine)")
        // The constraint cell is the rule's own summary (`PcbRules.Rule.summary`).
        #expect(width.constraint.contains(" · ") && !width.constraint.contains("; "), "\(width.constraint)")
        #expect(!row.objectsLine.isEmpty && row.location(.mm).hasPrefix("X ") && row.location(.mm).hasSuffix(" mm"))
        #expect(list.nets.contains("GND") && list.objectKinds.contains("Track"))
    }

    @Test func searchFiltersNavigationAndReport() async throws {
        let b = try await open(); defer { Task { await b.close() } }
        let list = b.viewer.violationList
        #expect(list.filtered(.init()) == list.groups)
        let gnd = list.filtered(.init(query: "gnd"))
        #expect(!gnd.isEmpty && gnd.allSatisfy { $0.rows.allSatisfy { $0.objects.contains { $0.net == "GND" } || $0.haystack.contains("gnd") } })
        #expect(list.filtered(.init(net: "GND")).flatMap(\.rows).allSatisfy { $0.objects.contains { $0.net == "GND" } })
        #expect(list.filtered(.init(objectKind: "Via")).flatMap(\.rows).allSatisfy { $0.objects.contains { $0.kind == "Via" } })
        #expect(list.filtered(.init(query: "no such thing")).isEmpty)
        let layer = try #require(list.layers.first)
        #expect(list.filtered(.init(layer: layer)).flatMap(\.rows).allSatisfy { $0.layer == layer })
        // Navigation: groups in order, rows in order; wraps both ways; no focus starts at an end.
        let rows = RuleViolationList.navigation(list.groups)
        #expect(rows.map(\.id) == list.groups.flatMap { $0.rows.map(\.id) } && rows.count == list.total)
        #expect(RuleViolationList.step(rows, from: nil, by: 1)?.id == rows.first?.id && RuleViolationList.step(rows, from: nil, by: -1)?.id == rows.last?.id)
        #expect(RuleViolationList.step(rows, from: rows.last?.id, by: 1)?.id == rows.first?.id)
        #expect(RuleViolationList.step(rows, from: rows.first?.id, by: -1)?.id == rows.last?.id)
        #expect(RuleViolationList.step([], from: nil, by: 1) == nil)
        // The report: a header and one tab-separated line per filtered row.
        let report = RuleViolationList.report(gnd, unit: .mm).split(separator: "\n")
        #expect(report.first == "Rule\tRule name\tObjects\tLayer\tValue\tLocation" && report.count == gnd.flatMap(\.rows).count + 1)
        #expect(report.dropFirst().allSatisfy { $0.split(separator: "\t", omittingEmptySubsequences: false).count == 6 })
        // The viewer's filter narrows Next; its Copy Report hands the filtered text to the installed writer.
        var copied: String?
        PcbViewer.copyText = { copied = $0 }; defer { PcbViewer.copyText = nil }
        b.viewer.violationFilter = .init(query: "gnd")
        #expect(b.viewer.shownViolations == gnd)
        #expect(b.viewer.copyViolationReport() == gnd.flatMap(\.rows).count && copied == RuleViolationList.report(gnd, unit: b.viewer.editor.unit))
        b.viewer.stepViolation(1)
        #expect(b.viewer.focusedViolation == gnd.first?.rows.first?.id)
    }

    @Test func focusLightsFramesClearsShowOnBoardAndFollowsNewVersions() async throws {
        let b = try await open(); defer { Task { await b.close() } }
        let viewer = b.viewer, list = viewer.violationList
        let row = try #require(list.groups.first?.rows.first)
        viewer.controls.violationMarkers = [ViolationMarker(location: .init(x: 0, y: 0))]
        b.model.shownRule = .init(rule: "Test", pane: "1 violation")
        viewer.focusViolation(row.id)
        #expect(viewer.focusedViolation == row.id && viewer.focusedRow == row)
        #expect(viewer.ruleHighlight == Set(row.violation.objects) && viewer.controls.violationMarkers.isEmpty && b.model.shownRule == nil)
        let frame = try #require(viewer.ruleFrame)
        #expect(frame.width >= PcbViewer.focusMinimum.width - 1 && frame.height >= PcbViewer.focusMinimum.height - 1)
        // drc-view U2: the canvas beacon follows the focus (kind, location, closest points, the objects' labels, the rule name).
        let beacon = try #require(viewer.controls.beacon)
        #expect(beacon.kind == row.kind && beacon.location == row.violation.location && beacon.closest == row.violation.closest
                && beacon.labels == row.objects.map(\.text) && beacon.detail.hasSuffix(list.group(of: row.id)?.name ?? "?"), "\(beacon)")
        // Next and Previous wrap over the list.
        viewer.stepViolation(-1)
        #expect(viewer.focusedViolation == RuleViolationList.navigation(list.groups).last?.id)
        viewer.stepViolation(1)
        #expect(viewer.focusedViolation == row.id)
        // A new version (same violations): the focus stays.
        viewer.runDesignRuleCheck(); await viewer.liveChecked()
        #expect(viewer.focusedViolation == row.id && viewer.ruleHighlight == Set(row.violation.objects))
        // Online DRC off empties the list: the focus clears with its highlight and frame.
        viewer.liveCheckEnabled = false
        #expect(viewer.focusedViolation == nil && viewer.ruleHighlight.isEmpty && viewer.ruleFrame == nil && viewer.violationList.total == 0)
        #expect(viewer.controls.beacon == nil)
    }

    /// A focused violation that a real new version no longer has clears (with its beacon); a placement tool ends a focus.
    @Test func aFocusGoneFromANewVersionOrAToolClears() async throws {
        let b = try await open(); defer { Task { await b.close() } }
        let viewer = b.viewer, list = viewer.violationList
        // A two-object violation of the generated board's first track; dragging that track far away ends it.
        let row = try #require(list.groups.flatMap(\.rows).first { $0.violation.key.b != nil && ($0.violation.key.a.slot == 0 || $0.violation.key.b?.slot == 0) && $0.violation.key.a.kind == .tracks })
        let track = try #require(row.violation.objects.first { if case let .primitive(_, p) = $0 { p == PrimitiveRef(.tracks, 0) } else { false } })
        viewer.focusViolation(row.id)
        #expect(viewer.focusedViolation == row.id)
        viewer.select(track)
        #expect(viewer.controls.onEditBegin?(.init(x: 500_000, y: 0), 1_000, false) == true)
        viewer.controls.onEditEnd?(.init(x: 500_000, y: 9_000_000))
        for _ in 0..<400 where !b.model.canUndo { try await Task.sleep(for: .milliseconds(25)) }
        let version = viewer.board?.version
        viewer.load(); await viewer.waitUntilLoaded(); await viewer.liveChecked()
        #expect(viewer.board?.version != version && viewer.violationList.row(row.id) == nil, "the moved track left the violation")
        #expect(viewer.focusedViolation == nil && viewer.controls.beacon == nil && viewer.ruleHighlight.isEmpty)
        // A placement tool clears a focus.
        let other = try #require(viewer.violationList.groups.first?.rows.first)
        viewer.focusViolation(other.id)
        #expect(viewer.focusedViolation == other.id)
        viewer.editor.tool = .track
        #expect(viewer.focusedViolation == nil && viewer.controls.beacon == nil)
        viewer.editor.tool = .select
    }

    /// drc-final W1: waived rows (`PcbDrc.reportedWaived`) are listed behind the Show filter: the default shows open rows only,
    /// "Open and waived" both, "Waived only" the waived; `total` counts the open ones, `waivedCount` the others.
    @Test func showFilterAndWaivedCount() {
        let board = Board()
        func v(_ slot: UInt32, waived: Bool) -> PcbRuleCheck.Violation {
            var v = PcbRuleCheck.Violation(key: .init(rule: 0, layer: PcbLayer(0x0100_0001), PrimitiveRef(.tracks, slot)), rule: "W", objects: [.primitive(board.document, PrimitiveRef(.tracks, slot))],
                                           layer: PcbLayer(0x0100_0001), measured: 1, required: 2, location: .init(x: Double(slot), y: 0), bounds: .empty)
            v.waived = waived
            return v
        }
        let list = RuleViolationList([v(0, waived: false), v(1, waived: false)], waived: [v(2, waived: true)], rules: [], board: board) { _ in "Top" }
        func shown(_ show: RuleViolationList.Filter.Show) -> [UInt32] { list.filtered(.init(show: show)).flatMap(\.rows).map(\.violation.key.a.slot).sorted() }
        #expect(list.total == 2 && list.waivedCount == 1)
        #expect(shown(.open) == [0, 1] && shown(.all) == [0, 1, 2] && shown(.waived) == [2])
        #expect(!RuleViolationList.Filter(show: .all).isEmpty && RuleViolationList.Filter().isEmpty)
        #expect(RuleViolationList([v(0, waived: false)], rules: [], board: board) { _ in "Top" }.filtered(.init()).flatMap(\.rows).count == 1)
    }

    /// A keep-out is checked without its saved net, so its row names it "Keep-out Region", not by that net (LimeSDR's GND
    /// keep-outs against GND vias read "GND <-> GND").
    @Test func keepoutRowShowsNoNet() {
        var board = Board()
        let top = PcbLayer(0x0100_0001), gnd = board.nets.append(Net(name: "GND"))
        board.shapeBasedRegions.append(ShapeBasedRegion(header: .init(layer: top, flags: 0x020C, net: gnd), kind: 0, outline: 0, holes: 0..<0))
        board.vias.append(Via(header: .init(layer: PcbLayer(0x0103_000F), net: gnd), x: 0, y: 0, diameter: 10, holeSize: 4, startLayer: top, endLayer: PcbLayer(0x0100_FFFF)))
        let (region, via) = (PrimitiveRef(.shapeBasedRegions, 0), PrimitiveRef(.vias, 0))
        let v = PcbRuleCheck.Violation(key: .init(rule: 0, layer: top, via, region), rule: "C", objects: [.primitive(board.document, via), .primitive(board.document, region)],
                                       layer: top, measured: 0, required: 2, location: .init(x: 0, y: 0), bounds: .empty)
        let row = RuleViolationList([v], rules: [], board: board) { _ in "Top" }.groups.first?.rows.first
        #expect(row?.objectsLine == "GND <-> Keep-out Region" && row?.objects.map(\.net) == ["GND", nil], "\(String(describing: row?.objectsLine))")
    }

    /// The canvas clue toggle persists in the settings store, shown by default.
    @Test func clueTogglePersists() {
        EditorSettings.$testStore.withValue(TestSettings()) {
            #expect(CanvasControls().showsRuleClues)
            let controls = CanvasControls(), revision = controls.editRevision
            controls.showsRuleClues = false
            #expect(controls.editRevision != revision && EditorSettings.store.object(forKey: CanvasControls.rulesCluesKey) as? Bool == false && !CanvasControls().showsRuleClues)
        }
    }
}
