import AltiumFormats
import CoreGraphics
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorLibrary
@testable import SwiftiumEditorPCB
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

@MainActor private func until(_ ready: () -> Bool, seconds: Int = 30, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    try #require(ready(), sourceLocation: sourceLocation)
}

/// The board's project with its Constraint Manager tab open and its editor loaded.
@MainActor private func openRules() async throws -> (model: BoardViewModel, folder: URL, tab: DocumentTab, board: PcbConstraintsModel) {
    let (folder, _) = try pcbProject(RuleEditorBoard.bytes)
    let url = folder.appending(path: "P.PrjPcb")
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
    await model.openProject(url)
    let pcb = try #require(model.projects.first?.references.compactMap { DocumentTab(project: url, reference: $0) }.first { $0.kind == .pcb })
    let tab = DocumentTab(rulesOf: pcb)
    model.open(tab)
    let board = try #require(model.pcbConstraints(for: tab))
    try await until { board.editor != nil && board.constraints != nil }
    return (model, folder, tab, board)
}

@MainActor private func entry(_ board: PcbConstraintsModel, _ name: String) throws -> PcbConstraintView.RuleEntry {
    try #require(try board.constraints?.get().index.entries.values.first { $0.rule.name == name })
}

@MainActor private func closeDiscarding(_ model: BoardViewModel) async -> Bool {
    let answering = Task { while !Task.isCancelled { model.closePrompt?.finish(.discard); model.closePrompt = nil; try? await Task.sleep(for: .milliseconds(20)) } }
    defer { answering.cancel() }
    return await model.closeAll()
}

@MainActor @Suite struct BoardViewModelRuleEditorTests {
    /// The draft accumulates name, Enabled, priority, scopes, a value and a matrix cell; OK applies them as one transaction
    /// (one Undo restores the rule), and the rename is the last edit.
    @Test(.isolatedSettings) func draftAppliesAsOneTransaction() async throws {
        let (model, folder, _, board) = try await openRules()
        defer { try? FileManager.default.removeItem(at: folder) }
        let saved = try entry(board, "USB_Power_Clearance").rule
        var draft = RuleDraft(saved)
        #expect(draft.edits.isEmpty)
        draft.name = "USB_Clearance"; draft.enabled = false; draft.priority = 1
        draft.scope2 = RuleQueryText.inserting("InNet('VBAT')", into: draft.scope2, term: nil, caret: nil, op: .or).text
        let gap = try #require(saved.native.first { $0.key == "GAP" })
        draft.set(gap, "10mil")
        let cell = try #require(draft.matrix?.cells.first { $0.first == "Via" && $0.second == "SMDPad" })
        draft.set(cell, ticks: 72_000)
        #expect(draft.edits.count == 6)
        guard case .ruleName? = draft.edits.last else { Issue.record("The rename must come last"); return }
        // Values back to saved drop out of the draft.
        var undone = draft; undone.set(gap, gap.value); undone.set(cell, ticks: cell.ticks)
        #expect(undone.edits.count == 4)

        board.ruleDraft = draft
        #expect(await board.commit(draft))
        #expect(board.ruleDraft == nil)
        try await until { (try? entry(board, "USB_Clearance")) != nil }
        let edited = try entry(board, "USB_Clearance").rule
        #expect(!edited.enabled && edited.priority == 1 && edited.scope2 == "InNetClass('Power') or InNet('VBUS') or InNet('VBAT')")
        #expect(edited.native.first { $0.key == "GAP" }?.value == "10mil" && edited.native.first { $0.key == "GENERICCLEARANCE" }?.value == "10mil")
        #expect(PcbClearanceMatrix(edited.native.first { $0.key == "OBJECTCLEARANCES" }?.value ?? "").cells.contains { $0.first == "Via" && $0.second == "SMDPad" && $0.ticks == 72_000 })
        #expect(try entry(board, "Clearance_HV").rule.priority == 2)
        await board.undo()
        try await until { (try? entry(board, "USB_Power_Clearance")) != nil }
        #expect(try entry(board, "USB_Power_Clearance").rule == saved && !board.canUndo)
        #expect(await closeDiscarding(model))
    }

    /// The matrix lists every documented type though the rule saves few cells; a zero cell and an absent (inherited) pair differ,
    /// only saved cells edit, and the edit changes nothing else in the saved value.
    @Test(.isolatedSettings) func sparseMatrixShowsEveryDocumentedType() async throws {
        let (model, folder, _, board) = try await openRules()
        defer { try? FileManager.default.removeItem(at: folder) }
        var rule = try entry(board, "USB_Power_Clearance").rule
        let i = try #require(rule.native.firstIndex { $0.key == "OBJECTCLEARANCES" })
        let text = "ClearanceObj_Track-ClearanceObj_Via:0;ClearanceObj_Arc-ClearanceObj_SplitBarrior:80000;odd"
        rule.native[i].value = text
        var draft = RuleDraft(rule)
        let matrix = try #require(draft.matrix)
        #expect(matrix.words(kind: rule.kind).prefix(10) == PcbClearanceMatrix.primitiveWords[...] && matrix.words(kind: rule.kind).contains("SplitBarrior"))
        let zero = try #require(matrix.cell("Via", "Track"))
        #expect(zero.ticks == 0 && draft.ticks(zero) == 0 && matrix.cell("Arc", "Hole") == nil)
        draft.set(try #require(matrix.cell("Arc", "SplitBarrior")), ticks: 90_000)
        #expect(draft.edits.count == 1)
        draft.set(try #require(matrix.cell("Arc", "SplitBarrior")), ticks: 80_000)
        #expect(draft.edits.isEmpty)
        #expect(await closeDiscarding(model))
    }

    /// A pending scalar edit stored under either twin is the inherited value; an opaque saved entry is not inherited.
    @Test(.isolatedSettings) func inheritedValueFollowsPendingScalarEdit() async throws {
        let (model, folder, _, board) = try await openRules()
        defer { try? FileManager.default.removeItem(at: folder) }
        var rule = try entry(board, "USB_Power_Clearance").rule
        rule.native.removeAll { $0.key == "GAP" || $0.key == "GENERICCLEARANCE" }
        rule.native.append(.init(key: "GAP", value: "10mil", type: .length))
        rule.native.append(.init(key: "GENERICCLEARANCE", value: "10mil", type: .length))
        let gap = try #require(rule.native.first { $0.key == "GAP" })
        var draft = RuleDraft(rule)
        #expect(draft.generalTicks == 100_000)
        draft.set(gap, "12mil")
        #expect(draft.generalTicks == 120_000)
        #expect(await closeDiscarding(model))
    }

    /// A rule another window changed after the editor opened is refused, not overwritten; the draft stays.
    @Test(.isolatedSettings) func staleDraftIsRefused() async throws {
        let (model, folder, _, board) = try await openRules()
        defer { try? FileManager.default.removeItem(at: folder) }
        let saved = try entry(board, "Clearance").rule
        var draft = RuleDraft(saved); draft.comment = "mine"
        #expect(await board.apply([.ruleComment(.init(saved), "theirs")], label: "Rule Comment"))
        #expect(await !board.commit(draft))
        #expect(board.error == PcbConstraintsModel.changedRule && board.ruleDraft == draft)
        #expect(try entry(board, "Clearance").rule.comment == "theirs")
        board.ruleDraft = nil
        #expect(await closeDiscarding(model))
    }

    /// A range group moved past its old bounds applies in an order the writer accepts at every step: up writes the maximum
    /// first, down the minimum first.
    @Test(.isolatedSettings) func rangeGroupsMoveInBothDirections() async throws {
        let (model, folder, _, board) = try await openRules()
        defer { try? FileManager.default.removeItem(at: folder) }
        for (name, typed, first) in [("Width_Power", ["MINLIMIT": "50mil", "PREFEREDWIDTH": "60mil", "MAXLIMIT": "80mil"], "MAXLIMIT"),
                                     ("Width", ["MINLIMIT": "2mil", "PREFEREDWIDTH": "3mil", "MAXLIMIT": "4mil"], "MINLIMIT")] {
            let rule = try entry(board, name).rule
            var draft = RuleDraft(rule)
            for (key, value) in typed { draft.set(try #require(rule.native.first { $0.key == key }), value) }
            let kind = try #require(PcbRuleSchema.kind("Width"))
            #expect(draft.valueKeys.first == first && draft.rangeErrors(kind).isEmpty)
            #expect(await board.commit(draft), "\(name): \(board.error ?? "")")
            try await until { (try? entry(board, name))?.rule.native.first { $0.key == "PREFEREDWIDTH" }?.value == typed["PREFEREDWIDTH"] }
        }
        #expect(await closeDiscarding(model))
    }

    /// OK or Cancel after Show (reached without Back to rule) clears the board's highlight and bar with the draft.
    @Test(.isolatedSettings) func finishingClearsTheShowHighlight() async throws {
        let (model, folder, tab, board) = try await openRules()
        defer { try? FileManager.default.removeItem(at: folder) }
        let rule = try entry(board, "Width_Power").rule
        let match = try #require(await board.matches(rule.scope1))
        board.ruleDraft = RuleDraft(rule); board.shownRule = .init(rule: rule.name, pane: "Objects")
        model.showRuleMatches(match.objects, of: tab)
        let pcb = DocumentTab(pcbOf: tab)
        #expect(model.pcbViewers[pcb]?.ruleHighlight.isEmpty == false)
        model.open(tab)
        model.endRuleEditing(of: tab)
        #expect(model.pcbViewers[pcb]?.ruleHighlight.isEmpty == true && board.shownRule == nil && board.ruleDraft == nil && !board.reopensRule)
        #expect(await closeDiscarding(model))
    }

    /// A refused draft (a negative clearance) changes nothing, keeps the draft and gives the writer's reason; Cancel drops it.
    @Test(.isolatedSettings) func refusalKeepsTheDraft() async throws {
        let (model, folder, _, board) = try await openRules()
        defer { try? FileManager.default.removeItem(at: folder) }
        let saved = try entry(board, "Clearance").rule
        var draft = RuleDraft(saved)
        draft.comment = "kept"
        draft.set(try #require(saved.native.first { $0.key == "GAP" }), "-2mil")
        #expect(await !board.commit(draft))
        #expect(board.ruleDraft == draft && board.error != nil && !board.canUndo)
        #expect(try entry(board, "Clearance").rule == saved)
        // Range groups out of order are caught before OK.
        let width = try entry(board, "Width").rule
        var narrow = RuleDraft(width)
        narrow.set(try #require(width.native.first { $0.key == "MINLIMIT" }), "30mil")
        #expect(narrow.rangeErrors(try #require(PcbRuleSchema.kind("Width"))).count == 1)
        board.ruleDraft = nil
        #expect(await closeDiscarding(model))
    }

    /// Show on board lights the pane's matches on the PCB tab with the bar; Back to rule clears them and reopens the editor on the
    /// draft; Clear only clears.
    @Test(.isolatedSettings) func showOnBoardBar() async throws {
        let (model, folder, tab, board) = try await openRules()
        defer { try? FileManager.default.removeItem(at: folder) }
        let rule = try entry(board, "USB_Power_Clearance").rule
        let match = try #require(await board.matches(rule.scope2))
        #expect(match.status == .exact && match.netNames == ["VBUS", "VBAT", "GND", "+3V3"] && !match.objects.isEmpty)
        #expect(RuleQueryText.summary(match).text == "4 nets · 10 primitives")
        var draft = RuleDraft(rule); draft.comment = "while showing"
        board.ruleDraft = draft; board.shownRule = .init(rule: rule.name, pane: "Second object")
        model.showRuleMatches(match.objects, of: tab)
        let pcb = DocumentTab(pcbOf: tab)
        #expect(model.selectedTab == pcb && model.pcbViewers[pcb]?.ruleHighlight == match.objects)
        model.backToRule(from: pcb)
        #expect(model.selectedTab == tab && model.pcbViewers[pcb]?.ruleHighlight.isEmpty == true)
        #expect(board.shownRule == nil && board.reopensRule && board.ruleDraft == draft)
        model.showRuleMatches(match.objects, of: tab)
        model.clearRuleMatches(on: pcb)
        #expect(model.pcbViewers[pcb]?.ruleHighlight.isEmpty == true && board.ruleDraft == draft)
        board.ruleDraft = nil
        #expect(await closeDiscarding(model))
    }

    /// Test on board's frame wins over a highlighted net's for Zoom to Selection, and Clear gives the net's back.
    @Test(.isolatedSettings) func ruleFrameWinsOverNetHighlight() async throws {
        let (model, folder, tab, _) = try await openRules()
        defer { try? FileManager.default.removeItem(at: folder) }
        let pcb = DocumentTab(pcbOf: tab)
        model.highlight(nets: ["VBUS"], onPCB: pcb)
        let viewer = try #require(model.pcbViewers[pcb])
        try await until { viewer.board != nil && viewer.controls.highlight != nil }
        let net = try #require(viewer.controls.highlight?.boundingBoxOfPath)
        let frame = SceneBounds(minX: 0, minY: 0, maxX: 500_000, maxY: 400_000)
        model.showRuleMatches([], of: tab, framing: frame)
        #expect(viewer.controls.highlight?.boundingBoxOfPath == CGRect(x: 0, y: 0, width: 500_000, height: 400_000))
        model.clearRuleMatches(on: pcb)
        #expect(viewer.controls.highlight?.boundingBoxOfPath == net)
        #expect(await closeDiscarding(model))
    }

    /// Test checks the draft as edited: its values reach every twin key and the matrix, and it competes by priority with the
    /// board's other enabled rules of its kind.
    @Test(.isolatedSettings) func draftRuleConversionAndCheck() async throws {
        let (model, folder, _, board) = try await openRules()
        defer { try? FileManager.default.removeItem(at: folder) }
        let saved = try entry(board, "USB_Power_Clearance").rule
        var draft = RuleDraft(saved)
        draft.scope1 = "All"; draft.scope2 = "All"; draft.enabled = false
        draft.set(try #require(saved.native.first { $0.key == "GAP" }), "300mil")
        let cell = try #require(draft.matrix?.cells.first { $0.first == "Track" && $0.second == "Track" })
        draft.set(cell, ticks: 3_000_000)
        let rule = draft.checkedRule()
        #expect(rule.scope2 == "All" && rule.priority == 2 && !rule.enabled && rule.index == saved.index)
        #expect(rule.native.first { $0.key == "GAP" }?.value == "300mil" && rule.native.first { $0.key == "GENERICCLEARANCE" }?.value == "300mil")
        #expect(PcbClearanceMatrix(rule.native.first { $0.key == "OBJECTCLEARANCES" }?.value ?? "").cells.first { $0.first == "Track" && $0.second == "Track" }?.ticks == 3_000_000)
        // Saved, the rule finds nothing; the 300 mil track-to-track draft (disabled, but tested) finds the close tracks.
        let before = try #require(await board.check(RuleDraft(saved))).result
        #expect(before.status == .checked && before.violationCount == 0 && before.pairsTested >= 0)
        let checked = try #require(await board.check(draft)), after = checked.result
        #expect(after.rule == saved.name && after.violationCount > 0 && !after.violations.isEmpty)
        #expect(try entry(board, "USB_Power_Clearance").rule == saved && !board.canUndo)
        // Show on Board: a marker per violation, nothing dimmed, net colours set aside, the first framed; Clear drops all.
        let tab = DocumentTab(rulesOf: DocumentTab(pcbOf: try #require(model.selectedTab)))
        model.showRuleViolations(after.violations.map { ViolationMarker(location: $0.location) }, of: tab, framing: after.violations.first?.bounds)
        let pcb = DocumentTab(pcbOf: tab), viewer = try #require(model.pcbViewers[pcb])
        #expect(viewer.controls.violationMarkers.count == after.violations.count && viewer.ruleHighlight.isEmpty && viewer.suppressesNetColors
                && viewer.ruleFrame != nil && model.selectedTab == pcb)
        model.clearRuleMatches(on: pcb)
        #expect(viewer.controls.violationMarkers.isEmpty && viewer.ruleFrame == nil && !viewer.suppressesNetColors)
        // A result is stale once the draft or the board moves on; Show on Board then keeps the modal.
        let state = RuleCheckState.done(after, tested: draft, version: checked.version)
        #expect(state.stale(draft, version: checked.version) == nil && board.shownVersion == checked.version)
        var edited = draft; edited.comment = "later"
        #expect(state.stale(edited, version: checked.version)?.contains("rule changed") == true)
        #expect(await board.apply([.ruleComment(.init(saved), "elsewhere")], label: "Rule Comment"))
        #expect(state.stale(draft, version: board.shownVersion)?.contains("board changed") == true)
        #expect(await closeDiscarding(model))
    }

    /// The results block never shows a bare count for a partial or unchecked result, and lists the backend's reasons.
    /// gui2 item 4: the board checks a tag's term alone (the pane's red tags): a value or a call missing its names is invalid,
    /// a membership is not.
    @Test(.isolatedSettings) func tagsAreCheckedByTheBoard() async throws {
        let (model, folder, _, board) = try await openRules()
        defer { try? FileManager.default.removeItem(at: folder) }
        for (text, chip) in [("Width", "Width and IsVia"), ("InNet()", "InNet() and IsVia")] {
            let tag = try #require(RuleQueryText.badges(chip, committed: chip.utf16.count - 5).first)
            #expect(tag.source == text)
            let status = try #require(await board.matches(tag.source)).status
            #expect(RuleQueryText.issue(tag, status)?.hasPrefix("Incomplete") == true, "\(text): \(status)")
        }
        let net = try #require(RuleQueryText.chips("InNet('VBUS')").first)
        #expect(RuleQueryText.issue(net, try #require(await board.matches(net.source)).status) == nil)
        #expect(await closeDiscarding(model))
    }

    /// Shift+C ("clearFilter"): the selection, a net highlight, the rule markers and the dim clear together; during a move or with a
    /// tool it does nothing. Escape (`onDeselect`) still clears only the selection.
    @Test(.isolatedSettings) func shiftCClearsSelectionHighlightAndRuleView() async throws {
        let (model, folder, _, _) = try await openRules()
        defer { try? FileManager.default.removeItem(at: folder) }
        let tab = DocumentTab(pcbOf: try #require(model.selectedTab))
        model.showRuleViolations([ViolationMarker(location: ScenePoint(x: 0, y: 0))], of: tab, framing: SceneBounds(minX: 0, minY: 0, maxX: 10, maxY: 10))
        let viewer = try #require(model.pcbViewers[tab])
        try await until { viewer.model != nil }
        let board = try #require(viewer.model)
        let object = try #require(ObjectRef("Track(0)", document: board.document))
        let clear = try #require(EditorCommand.command("clearFilter")), context = CommandContext(model: model)
        viewer.select(object); model.highlight(net: "VBUS", in: tab.project)
        #expect(viewer.ruleFrame != nil && viewer.suppressesNetColors && !viewer.controls.violationMarkers.isEmpty)
        viewer.editor.tool = .track
        #expect(!clear.isEnabled(context))
        viewer.editor.tool = .select
        viewer.controls.onDeselect?()
        #expect(viewer.selection.isEmpty && viewer.ruleFrame != nil && viewer.suppressesNetColors)
        viewer.select(object)
        #expect(clear.isEnabled(context))
        clear.run(context)
        #expect(viewer.selection.isEmpty && viewer.ruleFrame == nil && !viewer.suppressesNetColors && viewer.controls.violationMarkers.isEmpty
                && viewer.ruleHighlight.isEmpty && model.projects.allSatisfy { $0.highlightedNets.isEmpty })
        #expect(await closeDiscarding(model))
    }

    /// drc-view: Shift+C also ends a violation focus (its strip and beacon), on the generated board with a broken Width rule.
    @Test(.isolatedSettings) func shiftCEndsAViolationFocus() async throws {
        let width = "|SELECTION=FALSE|RULEKIND=Width|NETSCOPE=AnyNet|LAYERKIND=SameLayer|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All|NAME=Width|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=WIDTHRUL|MINLIMIT=15mil|MAXLIMIT=20mil|PREFEREDWIDTH=15mil"
        let (folder, _) = try pcbProject(Array(PcbPrimitiveFixture.board(runs: [[0, 30_000, 1_000_000, 30_000]], headers: true, rules: [width])))
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "P.PrjPcb")
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        await model.openProject(url)
        let tab = try #require(model.projects.first?.references.compactMap { DocumentTab(project: url, reference: $0) }.first { $0.kind == .pcb })
        model.open(tab)
        let viewer = try #require(model.pcbViewers[tab])
        try await until { viewer.board != nil && viewer.editor.constraints != nil }
        viewer.runDesignRuleCheck(); await viewer.liveChecked()
        let row = try #require(viewer.violationList.groups.first?.rows.first, "\(viewer.liveCheck)")
        viewer.focusViolation(row.id)
        let clear = try #require(EditorCommand.command("clearFilter")), context = CommandContext(model: model)
        #expect(viewer.focusedViolation == row.id && clear.isEnabled(context))
        clear.run(context)
        #expect(viewer.focusedViolation == nil && viewer.controls.beacon == nil && viewer.ruleHighlight.isEmpty)
        #expect(await closeDiscarding(model))
    }

    /// drc-final: Exit Rule Violations and closing the sidebar by any path leave the mode (no focus, highlight, frame, beacon).
    @Test(.isolatedSettings) func exitAndSidebarCloseLeaveViolationMode() async throws {
        let width = "|SELECTION=FALSE|RULEKIND=Width|NETSCOPE=AnyNet|LAYERKIND=SameLayer|SCOPE1EXPRESSION=All|SCOPE2EXPRESSION=All|NAME=Width|ENABLED=TRUE|PRIORITY=1|COMMENT=|UNIQUEID=WIDTHRUL|MINLIMIT=15mil|MAXLIMIT=20mil|PREFEREDWIDTH=15mil"
        let (folder, _) = try pcbProject(Array(PcbPrimitiveFixture.board(runs: [[0, 30_000, 1_000_000, 30_000]], headers: true, rules: [width])))
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "P.PrjPcb")
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        await model.openProject(url)
        let tab = try #require(model.projects.first?.references.compactMap { DocumentTab(project: url, reference: $0) }.first { $0.kind == .pcb })
        model.open(tab)
        let viewer = try #require(model.pcbViewers[tab])
        try await until { viewer.board != nil && viewer.editor.constraints != nil }
        viewer.runDesignRuleCheck(); await viewer.liveChecked()
        let row = try #require(viewer.violationList.groups.first?.rows.first, "\(viewer.liveCheck)")
        let exit = try #require(EditorCommand.command("drc.exit")), context = CommandContext(model: model)
        func left() -> Bool { viewer.focusedViolation == nil && viewer.controls.beacon == nil && viewer.ruleHighlight.isEmpty && viewer.ruleFrame == nil }
        viewer.showsViolations = true; viewer.focusViolation(row.id)
        #expect(exit.isAvailable(context) && !left())
        exit.run(context)
        #expect(left() && !viewer.showsViolations && !exit.isAvailable(context))
        viewer.showsViolations = true; viewer.focusViolation(row.id)
        viewer.showsViolations = false
        #expect(left())
        viewer.showsViolations = true
        #expect(viewer.focusedViolation == nil)
        #expect(await closeDiscarding(model))
    }

    /// A draft raised to first priority wins the pairs the saved first rule held, as it would once applied: the others move down.
    @Test(.isolatedSettings) func raisedDraftCompetesAtItsNewPriority() async throws {
        let (model, folder, _, board) = try await openRules()
        defer { try? FileManager.default.removeItem(at: folder) }
        let saved = try entry(board, "Clearance").rule
        var draft = RuleDraft(saved)
        draft.set(try #require(saved.native.first { $0.key == "GAP" }), "300mil")
        let last = try #require(await board.check(draft)).result
        draft.priority = 1
        let first = try #require(await board.check(draft)).result
        #expect(first.pairsTested > last.pairsTested && first.violationCount > last.violationCount)
        #expect(await closeDiscarding(model))
    }
}
