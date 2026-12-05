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

/// The board's project with its Layer Stack tab open, its editor loaded.
/// `folder` and `store`: another window of an opened project.
@MainActor func openBoard(_ bytes: [UInt8] = EditableBoard.bytes, folder: URL? = nil, store: DocumentStore = DocumentStore()) async throws -> (model: BoardViewModel, folder: URL, pcb: DocumentTab, tab: DocumentTab, board: PcbConstraintsModel) {
    let folder = try folder ?? pcbProject(bytes).folder
    let url = folder.appending(path: "P.PrjPcb")
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: store)
    await model.openProject(url)
    let pcb = try #require(model.projects.first?.references.compactMap { DocumentTab(project: url, reference: $0) }.first { $0.kind == .pcb })
    let tab = DocumentTab(stackupOf: pcb)
    model.open(tab)
    let board = try #require(model.pcbConstraints(for: tab))
    try await until { board.editor != nil && board.stackup != nil }
    return (model, folder, pcb, tab, board)
}

/// Closes the window, discarding unsaved board edits (a dirty board's close asks).
@MainActor private func closeDiscarding(_ model: BoardViewModel) async -> Bool {
    let answering = Task { while !Task.isCancelled { model.closePrompt?.finish(.discard); model.closePrompt = nil; try? await Task.sleep(for: .milliseconds(20)) } }
    defer { answering.cancel() }
    return await model.closeAll()
}

@MainActor func stack(_ board: PcbConstraintsModel) throws -> PcbLayerStack { try #require(try board.stackup?.get()).stack }
@MainActor func layer(_ board: PcbConstraintsModel, _ name: String) -> PcbLayerStack.Layer? { (try? stack(board))?.layers.first { $0.name == name } }

/// Holds the first arrival until released; later ones pass and are counted.
@MainActor final class CloseGate {
    private(set) var arrivals = 0
    private var released = false
    private var waiting: CheckedContinuation<Void, Never>?
    func arrive() async {
        arrivals += 1
        guard arrivals == 1, !released else { return }
        await withCheckedContinuation { waiting = $0 }
    }
    func release() { released = true; waiting?.resume(); waiting = nil }
}

/// The shell's Constraint Manager state for the cluster.
@Observable @MainActor private final class RulesSelection {
    let shell = ShellState()
    var state: ConstraintsState { get { shell.constraints } set { shell.constraints = newValue } }
    func context(_ model: BoardViewModel) -> CommandContext { CommandContext(model: model, shell: shell) }
}

private let enUS = Locale(identifier: "en_US")

@MainActor @Suite struct BoardViewModelPcbEditingTests {
    /// DF-812: on a board tab the window's banner shows the canvas controller's refusal; dismissing it clears it.
    @Test(.isolatedSettings) func canvasErrorShowsAndClearsTheBoardControllersRefusal() async throws {
        let (model, folder, pcb, _, _) = try await openBoard()
        defer { try? FileManager.default.removeItem(at: folder) }
        model.open(pcb)
        let viewer = try #require(model.pcbViewers[pcb])
        #expect(model.canvasError == nil)
        viewer.editor.error = "Locked objects cannot be moved; unlock them in Properties first."
        #expect(model.canvasError == viewer.editor.error)
        model.canvasError = nil
        #expect(viewer.editor.error == nil && model.canvasError == nil)
        #expect(await closeDiscarding(model))
    }

    /// DF-187: Tab ("properties") with a placement tool active opens the tool's properties though copper is selected (the copper
    /// cycle, the same "\t" listed first, is off while placing); the placing cluster offers it to touch; Select gives the cycle back.
    @Test(.isolatedSettings) func tabWithAToolIsTheToolsPropertiesNotTheCopperCycle() async throws {
        let (model, folder, pcb, _, _) = try await openBoard(Array(PcbPrimitiveFixture.board(headers: true)))
        defer { try? FileManager.default.removeItem(at: folder) }
        model.open(pcb)
        let viewer = try #require(model.pcbViewers[pcb])
        try await until { viewer.board != nil && viewer.editor.canEdit }
        viewer.select([.primitive(try #require(viewer.model).document, PrimitiveRef(.tracks, 0))], extending: false)
        let context = CommandContext(model: model)
        let copper = try #require(EditorCommand.command("connectedCopper")), properties = try #require(EditorCommand.command("properties"))
        #expect(copper.isAvailable(context) && context.placingBoard == nil)
        viewer.editor.tool = .via
        #expect(!copper.isAvailable(context) && properties.isAvailable(context) && properties.isEnabled(context))
        // A via does not turn (Space is the Track tool's), so the placing cluster is Properties alone.
        #expect(EditorCommand.cluster(context).map(\.id) == ["properties"] && EditorCommand.cluster(context).last?.isEnabled(context) == true)
        properties.run(context)
        #expect(viewer.editor.draft != nil)
        properties.run(context)
        try await until { viewer.editor.draft == nil }
        #expect(viewer.editor.tool == .via)
        viewer.editor.tool = .select
        #expect(copper.isAvailable(context) && context.placingBoard == nil)
        #expect(await closeDiscarding(model))
    }

    /// Pour R2d: Tools > Polygon Pours > Repour Selected / Repour All on a PCB tab only; Repour Selected is enabled by a selected
    /// pour, Repour All by any live pour.
    @Test(.isolatedSettings) func repourCommandsFollowTheTabAndTheSelection() async throws {
        let simple = Corpus.root.appending(path: "fixtures/design/pluots_altium/pcbdoc/simple.PcbDoc")
        guard FileManager.default.fileExists(atPath: simple.path) else { try Test.cancel("simple.PcbDoc absent under SWIFTIUM_CORPUS") }
        let (model, folder, pcb, tab, board) = try await openBoard(Array(try Data(contentsOf: simple)))
        defer { try? FileManager.default.removeItem(at: folder) }
        model.open(pcb)
        let viewer = try #require(model.pcbViewers[pcb])
        try await until { viewer.board != nil }
        let context = CommandContext(model: model)
        let selected = try #require(EditorCommand.command("repourSelected")), all = try #require(EditorCommand.command("repourAll"))
        #expect(CommandCatalog["repourSelected"]?.sequence == "TGR" && CommandCatalog["repourAll"]?.sequence == "TGA")
        #expect(selected.isAvailable(context) && !selected.isEnabled(context), "nothing selected")
        #expect(all.isAvailable(context) && all.isEnabled(context))
        #expect(EditorCommand.canvasRepour(context)?.id == "repourAll", "the canvas control: no pour selected")
        let pour = try #require(board.board.flatMap { Array($0.polygons.ids).first })
        viewer.select([.polygon(pour)], extending: false)
        #expect(selected.isEnabled(context))
        #expect(EditorCommand.canvasRepour(context)?.id == "repourSelected", "the canvas control: a pour selected")
        model.open(tab)
        #expect(!selected.isAvailable(context) && !all.isAvailable(context) && EditorCommand.canvasRepour(context) == nil, "the Layer Stack tab")
        #expect(await closeDiscarding(model))
    }

    /// DF-1109: Tools > Design Rule Check (sequence TD) is available on a board tab with an editing session only.
    @Test(.isolatedSettings) func designRuleCheckFollowsTheTab() async throws {
        let (model, folder, pcb, tab, _) = try await openBoard(Array(PcbPrimitiveFixture.board(headers: true)))
        defer { try? FileManager.default.removeItem(at: folder) }
        model.open(pcb)
        let viewer = try #require(model.pcbViewers[pcb])
        try await until { viewer.board != nil && viewer.editor.canEdit }
        let context = CommandContext(model: model)
        let check = try #require(EditorCommand.command("designRuleCheck")), entry = try #require(CommandCatalog["designRuleCheck"])
        #expect(entry.title == "Design Rule Check" && entry.sequence == "TD" && entry.section == .tools)
        #expect(check.isAvailable(context) && check.isEnabled(context))
        model.open(tab)
        #expect(!check.isAvailable(context), "the Layer Stack tab")
        #expect(await closeDiscarding(model))
    }

    /// The status bar's tool hint on a board: nothing at rest; the Track tool's keys; a via has no Space.
    @Test(.isolatedSettings) func theStatusBarHintListsTheKeysOfTheActiveBoardTool() async throws {
        let (model, folder, pcb, _, _) = try await openBoard(Array(PcbPrimitiveFixture.board(headers: true)))
        defer { try? FileManager.default.removeItem(at: folder) }
        model.open(pcb)
        let viewer = try #require(model.pcbViewers[pcb])
        try await until { viewer.board != nil && viewer.editor.canEdit }
        let context = CommandContext(model: model)
        #expect(toolHint(context) == nil)
        viewer.editor.tool = .track
        #expect(toolHint(context) == "Space swap legs · Tab properties · Shift+Space corner mode · + next layer · - previous layer · Esc cancel")
        // An arc corner mode adds `. ,`; pressing them through the command table changes the radius.
        viewer.editor.cycleCornerMode()
        #expect(viewer.editor.cornerMode.hasArc)
        #expect(toolHint(context) == "Space swap legs · Tab properties · . , arc radius · Shift+Space corner mode · + next layer · - previous layer · Esc cancel")
        func press(_ key: String) {
            var letters = LetterSequence()
            letters.press(key, EditorCommand.all.filter { $0.isAvailable(context) }) { $0.isEnabled(context) }.1?.run(context)
        }
        press("."); let larger = viewer.editor.arcRadius
        press(","); press(",")
        #expect(larger != nil && viewer.editor.arcRadius.map { $0 < larger! } == true, "'.' enlarges, ',' reduces the arc radius")
        // Backspace undoes a placed route vertex: listed only once a vertex follows the start point.
        let controls = viewer.controls
        _ = controls.onPick?(ScenePoint(x: 6_000_000, y: 6_000_000), 1_000, false)
        #expect(!(toolHint(context) ?? "").contains("Backspace"), "only the start point is placed")
        _ = controls.onPick?(ScenePoint(x: 7_000_000, y: 6_000_000), 1_000, false)
        #expect(toolHint(context) == "Space swap legs · Tab properties · Backspace undo vertex · . , arc radius · Shift+Space corner mode · + next layer · - previous layer · Esc cancel")
        press("\u{7F}")
        #expect(viewer.editor.placing.points.count == 1, "Backspace through the command table removed the vertex")
        viewer.editor.tool = .via
        #expect(toolHint(context) == "Tab properties · Esc cancel")
        viewer.editor.tool = .select
        #expect(toolHint(context) == nil)
        #expect(await closeDiscarding(model))
    }

    /// Profile target and Solve Width: the estimate follows each version, the solved width meets the target, and the inputs
    /// are then marked changed in this session.
    @Test(.isolatedSettings) func estimatesFollowEditsAndSolveWidthMeetsTheTarget() async throws {
        let (model, folder, _, _, board) = try await openBoard()
        defer { try? FileManager.default.removeItem(at: folder) }
        try await until { !board.estimates.isEmpty }
        // The single-ended profile (S50, renamed by a target edit) on Top.
        func top() -> PcbImpedanceEstimate? { board.estimates.first { !$0.differential && $0.layer == "Top Layer" } }
        let before = try #require(top())
        #expect(before.impedance != nil && before.method != nil && before.effectivePermittivity != nil && !before.inputsChanged)
        let solved = try PcbConstraintsModel.solvedWidth(try stack(board), profile: 0, layer: EditableBoard.top)
        await board.solveWidth(profile: 0, layer: EditableBoard.top)
        try await until { try! stack(board).impedanceProfiles[0].solutions.first { $0.layer?.rawValue == EditableBoard.top }?.widthTicks == solved }
        try await until { top()?.inputsChanged == true }
        #expect(abs(try #require(top()?.impedance) - 50) < 0.05, "\(String(describing: top()))")
        let ref = try #require(PcbConstraintEdit.ProfileRef(try stack(board).impedanceProfiles[0]))
        #expect(await board.apply([.profileTarget(ref, "55")], label: "Target"))
        try await until { (try? stack(board))?.impedanceProfiles[0].targetOhms == 55 }
        #expect(top()?.target == 55)
        #expect(await closeDiscarding(model))
    }

    /// The By Rule cluster duplicates, moves and deletes the selected rule, one transaction each.
    @Test(.isolatedSettings) func ruleClusterDuplicatesMovesAndDeletes() async throws {
        let (model, folder, pcb, _, board) = try await openBoard()
        defer { try? FileManager.default.removeItem(at: folder) }
        let rules = DocumentTab(rulesOf: pcb)
        model.open(rules)
        try await until { board.constraints != nil }
        let selection = RulesSelection(), context = selection.context(model)
        func entry(_ name: String) -> PcbRules.Rule? { (try? board.constraints?.get())?.index.entries.values.first { $0.rule.name == name }?.rule }
        selection.state.show(rule: try #require(entry("Width_1")).id)
        let ids = EditorCommand.cluster(context).map(\.id)
        #expect(ids.suffix(4) == ["rule.duplicate", "rule.delete", "rule.up", "rule.down"])
        #expect(EditorCommand.cluster(context).first { $0.id == "rule.down" }?.isEnabled(context) == false)
        try #require(EditorCommand.command("rule.duplicate")).run(context)
        try await until { entry("Width_1_1") != nil }
        try await until { selection.state.rule == entry("Width_1_1")?.id }
        #expect(entry("Width_1_1")?.priority == 3)
        try #require(EditorCommand.command("rule.up")).run(context)
        try await until { entry("Width_1_1")?.priority == 2 && entry("Width_1")?.priority == 3 }
        try #require(EditorCommand.command("rule.delete")).run(context)
        try await until { entry("Width_1_1") == nil }
        #expect(selection.state.rule == nil && entry("Width_1")?.priority == 2 && board.canUndo)
        #expect(await closeDiscarding(model))
    }

    /// Closing a dirty board's last tab asks Save / Discard / Cancel: Cancel keeps it, Discard returns to the saved bytes. A
    /// window close asks a dirty board with the other editors.
    @Test(.isolatedSettings) func dirtyBoardCloseAsksAndWindowCloseIncludesIt() async throws {
        let (model, folder, _, tab, board) = try await openBoard()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "B.PcbDoc"), original = try Data(contentsOf: file)
        let ref = try #require(layer(board, "Core").flatMap(PcbConstraintEdit.LayerRef.init))
        #expect(await board.apply([.layerMaterial(ref, "FR-4 HTg")], label: "Material"))
        try await until { board.dirty }
        model.closeTab(tab)
        try await until { model.closePrompt != nil }
        #expect(model.closePrompt?.name == "B.PcbDoc")
        model.closePrompt?.finish(.cancel); model.closePrompt = nil
        try await until { !board.closing }
        #expect(model.tabs.contains(tab) && board.dirty)
        // The window close asks the board too; Cancel stops it.
        let closing = Task { await model.prepareCatalogClose() }
        try await until { model.closePrompt != nil }
        model.closePrompt?.finish(.cancel); model.closePrompt = nil
        #expect(await !closing.value && model.tabs.contains(tab))
        model.closeTab(tab)
        try await until { model.closePrompt != nil }
        model.closePrompt?.finish(.discard); model.closePrompt = nil
        try await until { !model.tabs.contains(tab) }
        let saved = try Data(contentsOf: file)
        #expect(model.pcbConstraints(for: tab) == nil && saved == original)
        let editor = try await #require(model.projects.first?.session).pcbEditor(at: file.path)
        #expect(await !editor.state().dirty)
        #expect(await closeDiscarding(model))
    }

    /// B39: every edit queued when a tab, window or project close starts lands before Save / Discard / Cancel, also one
    /// waiting behind another; an edit sent once the close began is refused with the reason, its rule dialog draft kept for
    /// after a Cancel. (Quit runs the window close's preparation.)
    @Test(.isolatedSettings, arguments: ["tab", "window", "project"]) func closeLandsQueuedEditsAndRefusesLaterOnesKeepingTheDraft(close: String) async throws {
        let (model, folder, _, tab, board) = try await openBoard()
        defer { try? FileManager.default.removeItem(at: folder) }
        let ref = try #require(layer(board, "Core").flatMap(PcbConstraintEdit.LayerRef.init))
        let gate = CloseGate(); board.beforeEdit = { await gate.arrive() }
        defer { gate.release() }
        let first = Task { await board.apply([.layerMaterial(ref, "FR-4 HTg")], label: "Material") }
        try await until { gate.arrivals == 1 }
        // The second edit is queued behind the held first one when the close starts.
        let second = Task { await board.apply([.layerDielectricConstant(ref, "4.6")], label: "Dk") }
        try await until { gate.arrivals == 2 }
        let project = try #require(model.projects.first?.url)
        let closing: Task<Void, Never>
        if close == "tab" { closing = try #require(model.closeTab(tab)) }
        else if close == "window" { closing = Task { _ = await model.closeAll() } }
        else { closing = Task { await model.closeProject(project) } }
        try await until { board.closing }
        gate.release()
        try await until { model.closePrompt != nil }
        let landed = (await first.value, await second.value)
        #expect(landed == (true, true))
        #expect(layer(board, "Core")?.material == "FR-4 HTg" && layer(board, "Core")?.dielectricConstant == 4.6 && board.dirty)
        let rule = try #require(board.board?.rules.rules.first { $0.name == "Clearance" })
        var draft = RuleDraft(rule); draft.comment = "late"
        #expect(await !board.commit(draft))
        #expect(board.ruleDraft == draft && board.error?.contains("closing") == true)
        model.closePrompt?.finish(.cancel); model.closePrompt = nil
        await closing.value
        #expect(model.tabs.contains(tab) && !board.closing)
        #expect(await board.commit(try #require(board.ruleDraft)))
        #expect(board.board?.rules.rules.first { $0.name == "Clearance" }?.comment == "late")
        board.beforeEdit = nil
        #expect(await closeDiscarding(model))
    }

    /// B39: two windows holding a dirty board close at once. The close that counted its boards first leaves without asking
    /// (the other window holds the board); the other is refused until that close ends, then asks as the last owner.
    @Test(.isolatedSettings) func simultaneousWindowClosesLeaveTheDecisionToTheLastOwner() async throws {
        let (first, folder, _, _, board) = try await openBoard()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (second, _, _, _, other) = try await openBoard(folder: folder, store: first.store)
        let file = folder.appending(path: "B.PcbDoc"), original = try Data(contentsOf: file)
        let ref = try #require(layer(board, "Core").flatMap(PcbConstraintEdit.LayerRef.init))
        #expect(await board.apply([.layerMaterial(ref, "FR-4 HTg")], label: "Material"))
        try await until { other.dirty }
        let gate = CloseGate(); first.boardsCounted = { await gate.arrive() }
        defer { gate.release() }
        let closingFirst = Task { await first.closeAll() }
        try await until { gate.arrivals == 1 }
        #expect(await !second.closeAll())
        #expect(second.error?.contains("closing in another window") == true && other.dirty && !other.closing)
        gate.release()
        #expect(await closingFirst.value)
        #expect(first.closePrompt == nil)
        let retry = Task { await second.closeAll() }
        try await until { second.closePrompt != nil }
        #expect(second.closePrompt?.name == "B.PcbDoc")
        second.closePrompt?.finish(.discard); second.closePrompt = nil
        #expect(await retry.value)
        let saved = try Data(contentsOf: file)
        #expect(saved == original)
    }

    /// DF-29: an edit applied in the window that stays, after the other window's close counted its boards, is not lost: that
    /// close leaves without asking (the staying window holds the board), the edit is shown and dirty, and its close asks.
    @Test(.isolatedSettings) func editAfterAnotherWindowsReservationSurvivesItsClose() async throws {
        let (first, folder, _, _, _) = try await openBoard()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (second, _, _, _, other) = try await openBoard(folder: folder, store: first.store)
        let file = folder.appending(path: "B.PcbDoc"), original = try Data(contentsOf: file)
        let ref = try #require(layer(other, "Core").flatMap(PcbConstraintEdit.LayerRef.init))
        let gate = CloseGate(); first.boardsCounted = { await gate.arrive() }
        defer { gate.release() }
        let closingFirst = Task { await first.closeAll() }
        try await until { gate.arrivals == 1 }
        #expect(await other.apply([.layerMaterial(ref, "FR-4 HTg")], label: "Material") && other.dirty && !other.closing)
        gate.release()
        #expect(await closingFirst.value && first.closePrompt == nil)
        #expect(other.dirty && layer(other, "Core")?.material == "FR-4 HTg")
        let closing = Task { await second.closeAll() }
        try await until { second.closePrompt != nil }
        second.closePrompt?.finish(.discard); second.closePrompt = nil
        #expect(await closing.value)
        #expect(try Data(contentsOf: file) == original)
    }

    /// B39: a window close that cannot snapshot unsaved work stops before its decisions, so its project still owns the board
    /// (the snapshot used to fail after the decisions had released the project: it could not read the board again).
    @Test(.isolatedSettings) func failedSnapshotStopsTheWindowCloseWithItsProjectStillOwningTheBoard() async throws {
        let (folder, _) = try pcbProject(EditableBoard.bytes)
        defer { try? FileManager.default.removeItem(at: folder) }
        // A file where the recovery folder should be: every snapshot of unsaved work fails.
        let blocked = folder.appending(path: "Recovery")
        try Data().write(to: blocked)
        let store = DocumentStore(recovery: RecoveryStore(directory: blocked, delay: .seconds(3600)))
        let (first, _, _, tab, board) = try await openBoard(folder: folder, store: store)
        let (second, _, _, _, other) = try await openBoard(folder: folder, store: store)
        let ref = try #require(layer(board, "Core").flatMap(PcbConstraintEdit.LayerRef.init))
        #expect(await board.apply([.layerMaterial(ref, "FR-4 HTg")], label: "Material"))
        try await until { other.dirty }
        #expect(await !first.closeAll())
        #expect(first.error?.contains("Cannot snapshot unsaved work") == true && first.tabs.contains(tab) && !board.closing)
        let project = try #require(first.projects.first?.session)
        let editor = try await project.pcbEditor(at: tab.path)
        let dirty = await editor.state().dirty
        #expect(editor === board.editor && dirty)
        #expect(await board.apply([.layerDielectricConstant(ref, "4.6")], label: "Dk"))
        try await until { layer(other, "Core")?.dielectricConstant == 4.6 }
        try FileManager.default.removeItem(at: blocked)
        #expect(await closeDiscarding(first))
        #expect(await closeDiscarding(second))
    }

    /// B39: a board the closing window decides as its last owner is reserved: another window opening it meanwhile waits for
    /// the decision, then gets the saved bytes again after Discard, or the shared edited session after Cancel.
    @Test(.isolatedSettings, arguments: ["discard", "cancel"]) func openingABoardWaitsForTheLastOwnersDecision(decision: String) async throws {
        let (model, folder, _, _, board) = try await openBoard()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "B.PcbDoc")
        let ref = try #require(layer(board, "Core").flatMap(PcbConstraintEdit.LayerRef.init))
        #expect(await board.apply([.layerMaterial(ref, "FR-4 HTg")], label: "Material"))
        let gate = CloseGate(); model.boardsCounted = { await gate.arrive() }
        defer { gate.release() }
        let closing = Task { await model.closeAll() }
        try await until { gate.arrivals == 1 }
        // Another window opens the board while the close holds it.
        var other: ProjectSession?, opened: PcbEditingSession?
        let opening = Task {
            let session = try await ProjectSession.open(document: file, store: model.store)
            other = session
            opened = try await session.pcbEditor(at: file.path)
        }
        defer { opening.cancel() }
        try await Task.sleep(for: .milliseconds(300))
        gate.release()
        try await until { model.closePrompt != nil }
        try await Task.sleep(for: .milliseconds(300))
        #expect(opened == nil)
        model.closePrompt?.finish(decision == "discard" ? .discard : .cancel); model.closePrompt = nil
        #expect(await closing.value == (decision == "discard"))
        try await opening.value
        let editor = try #require(opened), state = await editor.state()
        let material = state.board.layerStack.layers.first { $0.name == "Core" }?.material
        if decision == "discard" {
            #expect(!state.dirty && material == "FR-4" && editor !== board.editor)
        } else {
            #expect(state.dirty && material == "FR-4 HTg" && editor === board.editor)
            #expect(await closeDiscarding(model))
        }
        await other?.close()
    }

    /// B39: a lone PcbDoc open in two windows, its last tab closed in both at once: likewise one close leaves without asking,
    /// the other is refused until it ends, then asks.
    @Test(.isolatedSettings) func simultaneousLoneBoardTabClosesLeaveTheDecisionToTheLastOwner() async throws {
        let (folder, file) = try pcbProject(EditableBoard.bytes)
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = try Data(contentsOf: file), store = DocumentStore()
        func open() async throws -> (BoardViewModel, DocumentTab, PcbConstraintsModel) {
            let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: store)
            await model.openDocument(file)
            let tab = try #require(model.tabs.first { $0.kind == .pcb })
            let board = try #require(model.pcbConstraints(for: tab))
            try await until { board.editor != nil && board.stackup != nil }
            return (model, tab, board)
        }
        let (first, tab, board) = try await open(), (second, otherTab, other) = try await open()
        let ref = try #require(layer(board, "Core").flatMap(PcbConstraintEdit.LayerRef.init))
        #expect(await board.apply([.layerMaterial(ref, "FR-4 HTg")], label: "Material"))
        try await until { other.dirty }
        let gate = CloseGate(); first.boardsCounted = { await gate.arrive() }
        defer { gate.release() }
        let closingFirst = try #require(first.closeTab(tab))
        try await until { gate.arrivals == 1 }
        await second.closeTab(otherTab)?.value
        #expect(second.tabs.contains(otherTab) && second.error?.contains("closing in another window") == true && other.dirty)
        gate.release()
        await closingFirst.value
        #expect(first.closePrompt == nil && !first.tabs.contains(tab))
        let retry = try #require(second.closeTab(otherTab))
        try await until { second.closePrompt != nil }
        second.closePrompt?.finish(.discard); second.closePrompt = nil
        await retry.value
        let saved = try Data(contentsOf: file)
        #expect(!second.tabs.contains(otherTab) && saved == original)
    }

    /// B39: while another window holds the board, closing its tab here asks nothing and leaves the edit and its history
    /// there; that window, now the last owner, asks Save / Discard / Cancel when it closes its tab.
    @Test(.isolatedSettings) func sharedBoardAsksOnlyWhenTheLastOwnerCloses() async throws {
        let (first, folder, _, tab, board) = try await openBoard()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (second, _, _, _, other) = try await openBoard(folder: folder, store: first.store)
        let file = folder.appending(path: "B.PcbDoc"), original = try Data(contentsOf: file)
        let ref = try #require(layer(board, "Core").flatMap(PcbConstraintEdit.LayerRef.init))
        #expect(await board.apply([.layerMaterial(ref, "FR-4 HTg")], label: "Material"))
        try await until { other.dirty && layer(other, "Core")?.material == "FR-4 HTg" }
        await first.closeTab(tab)?.value
        #expect(first.closePrompt == nil && !first.tabs.contains(tab))
        #expect(other.dirty && other.canUndo && layer(other, "Core")?.material == "FR-4 HTg")
        // The first window's project still references the board until it closes; then the second window is its last owner.
        #expect(await first.closeAll())
        let closing = try #require(second.closeTab(tab))
        try await until { second.closePrompt != nil }
        second.closePrompt?.finish(.cancel); second.closePrompt = nil
        await closing.value
        #expect(second.tabs.contains(tab) && other.dirty)
        let discarding = try #require(second.closeTab(tab))
        try await until { second.closePrompt != nil }
        second.closePrompt?.finish(.discard); second.closePrompt = nil
        await discarding.value
        let saved = try Data(contentsOf: file)
        #expect(!second.tabs.contains(tab) && saved == original)
        #expect(await closeDiscarding(second))
    }

    /// `-stackupVia` lands with the grouping: a request before the via types are counted applies when they are, one after at once.
    @Test(.isolatedSettings) func viaRequestWaitsForTheGrouping() async throws {
        let (model, folder, _, _, board) = try await openBoard(EditableBoard.drillBytes)
        defer { try? FileManager.default.removeItem(at: folder) }
        let early = board.viaGroups == nil
        board.requestVia("Buried")
        try await until { board.viaGroups != nil && board.stackup != nil }
        let rows = DrillTable(stack: try #require(try board.stackup?.get()).stack, groups: try #require(board.viaGroups), rules: [], unit: .mil).rows
        #expect(board.selectedVia == rows.first { $0.kind == .buried }?.id, "requested \(early ? "before" : "after") grouping")
        board.requestVia("L1 – L2")
        #expect(board.selectedVia == rows.first { $0.kind == .blind }?.id)
        #expect(await closeDiscarding(model))
    }

    /// The Impedances cluster: Solve Width / Gap, Next Layer and Rules, disabled with their reasons; Layers has none.
    @Test(.isolatedSettings) func impedanceClusterSolvesAndMoves() async throws {
        let (model, folder, _, tab, board) = try await openBoard()
        defer { try? FileManager.default.removeItem(at: folder) }
        let content = try #require(try board.stackup?.get())
        let top = content.stack.layers.first { $0.layerID == EditableBoard.top }?.id, pwr = content.stack.layers.first { $0.layerID == EditableBoard.pwr }?.id
        let shell = ShellState()
        shell.stackPage = .impedances; board.selectLayer(top)
        let context = CommandContext(model: model, shell: shell)
        model.selectStackupProfile(0, in: tab)
        let cluster = EditorCommand.cluster(context)
        #expect(cluster.map(\.id) == ["stack.solveWidth", "stack.solveGap", "stack.nextLayer", "profile.constraints", "stack.addProfile", "stack.removeProfile"])
        #expect(cluster.map(\.label) == ["Solve W", "Solve S", "Next Layer", "Rules", "Add Profile", "Remove Profile"])
        func command(_ id: String) throws -> EditorCommand { try #require(cluster.first { $0.id == id }) }
        #expect(try command("stack.solveWidth").isEnabled(context))
        #expect(try !command("stack.solveGap").isEnabled(context) && command("stack.solveGap").reason?(context) == "Only a differential profile has a pair gap.")
        #expect(try !command("profile.constraints").isEnabled(context) && command("profile.constraints").reason?(context) == "No rule is driven by this profile.")
        try command("stack.nextLayer").run(context)
        #expect(board.selectedLayer == pwr)
        #expect(context.stackInfo?.title == "S50 · L3")
        shell.stackPage = .layers
        #expect(EditorCommand.cluster(context).map(\.id) == ["stack.addAbove", "stack.addBelow", "stack.deleteLayer", "stack.moveUp", "stack.moveDown", "stack.symmetry"] && context.stackInfo?.kind == "Layer")
        #expect(await closeDiscarding(model))
    }

    /// Sol round 3: the confirmation names the layer by identity: open Delete for Mid-Layer 1, another edit adds a layer above
    /// it (rows move), confirm: Mid-Layer 1 is the layer deleted and its surviving neighbour below is selected.
    @Test(.isolatedSettings) func deleteConfirmationFollowsTheLayer() async throws {
        let (model, folder, _, _, board) = try await openBoard(Array(StackFixture().data))
        defer { try? FileManager.default.removeItem(at: folder) }
        func layer(_ name: String) throws -> PcbLayerStack.Layer { try #require(try stack(board).layers.first { $0.name == name }) }
        board.selectLayer(try layer("Mid-Layer 1").id)
        let context = CommandContext(model: model, shell: ShellState())
        try #require(EditorCommand.cluster(context).first { $0.id == "stack.deleteLayer" }).run(context)
        let request = try #require(board.deleteRequest)
        _ = try #require(await board.addLayer(try layer("Mid-Layer 1"), below: false, plane: false, name: "Moved"))
        #expect(await board.confirmDelete(request))
        let copper = try stack(board).layers.filter(\.kind.isCopper).map(\.name)
        #expect(copper == ["Top Layer", "Moved", "Internal Plane 1", "Bottom Layer"])
        #expect(try stack(board).layers.first { $0.id == board.selectedLayer }?.name == "Internal Plane 1")
        #expect(await closeDiscarding(model))
    }

    /// Move Layer Down from the cluster: Mid-Layer 1 swaps with Internal Plane 1 in one transaction, the
    /// selection stays on it; one undo gives the source stack back; the outer layers refuse.
    @Test(.isolatedSettings) func moveLayerIsOneUndoStep() async throws {
        let (model, folder, _, _, board) = try await openBoard(Array(StackFixture().data))
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = try stack(board)
        func layer(_ name: String) throws -> PcbLayerStack.Layer { try #require(try stack(board).layers.first { $0.name == name }) }
        let shell = ShellState()
        shell.stackPage = .layers
        let context = CommandContext(model: model, shell: shell)
        board.selectLayer(try layer("Top Layer").id)
        func command(_ id: String) throws -> EditorCommand { try #require(EditorCommand.cluster(context).first { $0.id == id }) }
        #expect(try command("stack.moveUp").reason?(context) == "The top layer cannot move up.")
        #expect(try command("stack.moveDown").reason?(context) == "The top and bottom layers keep their places.")
        board.selectLayer(try layer("Mid-Layer 1").id)
        #expect(try command("stack.moveUp").reason?(context) == "The top and bottom layers keep their places." && command("stack.moveDown").isEnabled(context))
        #expect(await board.moveLayer(try layer("Mid-Layer 1"), up: false), "\(board.error ?? "")")
        #expect(try stack(board).layers.filter(\.kind.isCopper).map(\.name) == ["Top Layer", "Internal Plane 1", "Mid-Layer 1", "Bottom Layer"])
        #expect(try stack(board).layers.first { $0.id == board.selectedLayer }?.name == "Mid-Layer 1" && board.dirty)
        await board.undo()
        #expect(try stack(board) == original && !board.dirty)
        #expect(await closeDiscarding(model))
    }

    /// Add Layer between a line and its reference succeeds (DF-205); the model's notice names the unsolved line.
    @Test(.isolatedSettings) func addLayerAcrossAnImpedanceLineSetsTheNotice() async throws {
        // S50 on Top, referenced to Mid-Layer 1 (V9 rows only; the add is across it).
        let fixture = StackFixture()
        let v9 = "|V9_IMPEDANCEPROFILE0_ID={P}|V9_IMPEDANCEPROFILE0_NAME=S50|V9_IMPEDANCEPROFILE0_IMPEDANCE=50|V9_TRACEIMPEDANCE0_PROFILE_ID={P}"
            + "|V9_TRACEIMPEDANCE0_LAYER_V7ID=\(StackFixture.top)|V9_TRACEIMPEDANCE0_REF_TOP_V7ID=16973824|V9_TRACEIMPEDANCE0_REF_BOT_V7ID=\(StackFixture.mid(1))"
            + "|V9_TRACEIMPEDANCE0_TRACE_WIDTH=5mil|V9_TRACEIMPEDANCE0_CALC_IMPEDANCE=49.9"
        let (model, folder, _, _, board) = try await openBoard(Array(fixture.data(fixture.boardText + v9)))
        defer { try? FileManager.default.removeItem(at: folder) }
        let top = try #require(try stack(board).layers.first { $0.kind.isCopper })
        _ = try #require(await board.addStackLayer(top, below: true, plane: false, name: "Inner"), "\(board.error ?? "")")
        let notice = try #require(board.notice)
        #expect(notice.contains("on \(top.name): width kept, reference skips the new layer Inner; the line is unsolved."), "\(notice)")
        let solved = try stack(board).impedanceProfiles[0].solutions.first { $0.layer?.rawValue == EditableBoard.top }?.impedance
        #expect(board.error == nil && solved == nil)
        #expect(await closeDiscarding(model))
    }

    /// Sol round 2, case 1: a signal above Mid-Layer 1, then PWR2 below it, PWR2 selected; undo PWR2 leaves Internal Plane 1
    /// selected (its copper neighbour below), and undoing the first add keeps Internal Plane 1 rather than a moved row (Bottom).
    @Test(.isolatedSettings) func layerSelectionFallsToTheNeighbourOnUndo() async throws {
        let (model, folder, _, _, board) = try await openBoard(Array(StackFixture().data))
        defer { try? FileManager.default.removeItem(at: folder) }
        func layer(_ name: String) throws -> PcbLayerStack.Layer { try #require(try stack(board).layers.first { $0.name == name }) }
        func selected() -> String? { (try? stack(board))?.layers.first { $0.id == board.selectedLayer }?.name }
        _ = try #require(await board.addLayer(try layer("Mid-Layer 1"), below: false, plane: false, name: nil))
        let pwr2 = try #require(await board.addLayer(try layer("Mid-Layer 1"), below: true, plane: true, name: "PWR2"))
        board.selectLayer(try #require(try stack(board).layers.first { $0.guid == pwr2 }).id)
        #expect(selected() == "PWR2")
        await board.undo()
        #expect(selected() == "Internal Plane 1")
        await board.undo()
        #expect(selected() == "Internal Plane 1" && !board.dirty)
        #expect(await closeDiscarding(model))
    }

    /// Sol round 2, case 2: the selection lives with the board, not the view: add below Mid-Layer 1, select Internal Plane 1,
    /// switch to the PCB tab, undo, return: Internal Plane 1 is still selected.
    @Test(.isolatedSettings) func layerSelectionSurvivesATabSwitchAndUndo() async throws {
        let (model, folder, pcb, tab, board) = try await openBoard(Array(StackFixture().data))
        defer { try? FileManager.default.removeItem(at: folder) }
        let mid = try #require(try stack(board).layers.first { $0.name == "Mid-Layer 1" })
        _ = try #require(await board.addLayer(mid, below: true, plane: false, name: "S2"))
        board.selectLayer(try #require(try stack(board).layers.first { $0.name == "Internal Plane 1" }).id)
        model.open(pcb)
        await board.undo()
        model.open(tab)
        let plane = try #require(try stack(board).layers.first { $0.name == "Internal Plane 1" })
        #expect(board.selectedLayer == plane.id && !board.dirty)
        #expect(await closeDiscarding(model))
    }

    /// A refused delete (a track on the layer) is shown with the writer's reason and changes nothing.
    @Test(.isolatedSettings) func deleteRefusalNamesWhatUsesTheLayer() async throws {
        let fixture = StackFixture()
        // One Tracks6 record on Mid-Layer 1 (legacy layer 2).
        let track = [UInt8(4)] + [45, 0, 0, 0] + [2, 0x0C, 0] + [UInt8](repeating: 0xFF, count: 6) + [UInt8](repeating: 0, count: 36)
        let (model, folder, _, _, board) = try await openBoard(Array(fixture.data(fixture.boardText, streams: [("Tracks6/Data", track)])))
        defer { try? FileManager.default.removeItem(at: folder) }
        let mid = try #require(try stack(board).layers.first { $0.name == "Mid-Layer 1" })
        #expect(await board.deleteLayer(mid) == false)
        #expect(board.error?.contains("track") == true, "\(board.error ?? "nil")")
        let kept = try stack(board).layers.contains { $0.name == "Mid-Layer 1" }
        #expect(!board.dirty && kept)
        #expect(await closeDiscarding(model))
    }

    /// A thickness typed in mm on a mil editor is one transaction; Undo, Redo and Save run through the shared command table,
    /// and the saved file reopens with the edit.
    @Test(.isolatedSettings) func layerEditSaveUndoRedoThroughTheCommandTable() async throws {
        let (model, folder, pcb, tab, board) = try await openBoard()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(board.stackRefusal == nil)
        #expect(model.pcbConstraints(for: pcb) === board && model.pcbConstraints(for: DocumentTab(rulesOf: pcb)) === board)
        let core = try #require(layer(board, "Core")), ref = try #require(PcbConstraintEdit.LayerRef(core))
        let layers = try stack(board)
        #expect(StackupField.edits(core, .thickness, layers) && !StackupField.edits(core, .weight, layers))
        let edit = try #require(StackupField.edit(.thickness, ref, "1.2 mm", unit: .mil))
        #expect(edit == .layerThickness(ref, "47.2441mil"))
        #expect(await board.apply([edit], label: "Layer Thickness"))
        try await until { layer(board, "Core")?.thicknessTicks == 472_441 }
        #expect(board.dirty && board.canUndo && model.stackups[tab].flatMap { $0 } != nil)

        let context = CommandContext(model: model)
        func run(_ id: String) throws { try #require(EditorCommand.command(id)).run(context) }
        #expect(try #require(EditorCommand.command("save")).isEnabled(context))
        try run("undo")
        try await until { layer(board, "Core")?.thicknessTicks == 400_000 && !board.dirty }
        try run("redo")
        try await until { layer(board, "Core")?.thicknessTicks == 472_441 && board.dirty }
        try run("save")
        try await until { !board.dirty }
        #expect(await closeDiscarding(model))
        let reopened = try await ProjectSession.open(document: folder.appending(path: "B.PcbDoc"), store: DocumentStore())
        #expect(try await reopened.board(at: folder.appending(path: "B.PcbDoc").path).layerStack.layers.first { $0.name == "Core" }?.thicknessTicks == 472_441)
        await reopened.close()
    }

    /// A value the writer refuses applies nothing and shows its reason in the window's banner; text that is not a number never
    /// reaches the writer.
    @Test(.isolatedSettings) func refusedEditsShowTheWritersReason() async throws {
        let (model, folder, _, _, board) = try await openBoard()
        defer { try? FileManager.default.removeItem(at: folder) }
        let core = try #require(layer(board, "Core")), ref = try #require(PcbConstraintEdit.LayerRef(core))
        #expect(StackupField.edit(.dk, ref, "abc", unit: .mil) == nil && StackupField.edit(.thickness, ref, "thick", unit: .mil) == nil)
        #expect(await !board.apply([.layerDielectricConstant(ref, "0.5")], label: "Dk"))
        #expect(board.error?.contains("at least 1") == true && !board.dirty)
        #expect(model.canvasError == board.error)
        let top = try #require(layer(board, "Top Layer").flatMap(PcbConstraintEdit.LayerRef.init))
        #expect(await !board.apply([.layerName(top, "gnd")], label: "Name"))
        #expect(board.error?.contains("already has this name") == true && !board.dirty)
        // Paste-like rows and copper have no Dk; the material of a dielectric is editable.
        let layers = try stack(board), copper = try #require(layer(board, "Top Layer"))
        #expect(!StackupField.edits(copper, .dk, layers) && StackupField.edits(core, .material, layers))
        #expect(await closeDiscarding(model))
    }

    /// A field's Return then focus loss commits once; each finished commit (accepted, refused, or text the writer normalises)
    /// settles with the board already showing the live value, which the field then shows.
    @Test(.isolatedSettings) func fieldCommitsOnceAndSettlesOnTheLiveValue() async throws {
        let (model, folder, _, _, board) = try await openBoard()
        defer { try? FileManager.default.removeItem(at: folder) }
        let ref = try #require(layer(board, "Core").flatMap(PcbConstraintEdit.LayerRef.init))
        func shown(_ field: StackupField) throws -> String { StackupField.text(try #require(layer(board, "Core")), field, try stack(board), unit: .mil) }
        var commits = 0
        func commit(_ field: StackupField) -> (String) async -> Bool {
            { typed in
                commits += 1
                guard let edit = StackupField.edit(field, ref, typed, unit: .mil) else { return false }
                return await board.apply([edit], label: "Layer \(field.rawValue)")
            }
        }
        let thickness = ConstraintDraft(), before = try shown(.thickness)
        thickness.text = "1.2 mm"
        let sent = try #require(thickness.send(before, commit(.thickness)))
        #expect(thickness.send(before, commit(.thickness)) == nil, "focus loss after Return sends nothing more")
        await sent.value
        #expect(commits == 1 && thickness.text == nil && thickness.sent == nil)
        #expect(layer(board, "Core")?.thicknessTicks == 472_441 && board.dirty)
        let after = try shown(.thickness)
        #expect(after != before)
        // Text the writer normalises: committed, then the field settles on the shown value.
        thickness.text = "47.24410 mil"
        await thickness.send(after, commit(.thickness))?.value
        let normalised = try shown(.thickness)
        #expect(commits == 2 && thickness.text == nil && normalised == after)
        // A refusal settles too; the board still shows its value.
        let dk = ConstraintDraft(), saved = try shown(.dk)
        dk.text = "0.5"
        await dk.send(saved, commit(.dk))?.value
        let kept = try shown(.dk)
        #expect(commits == 3 && dk.text == nil && board.error?.contains("at least 1") == true && kept == saved)
        #expect(await closeDiscarding(model))
    }

    @Test(.isolatedSettings) func undoIfCurrentLeavesAnEditOnAStaleVersion() async throws {
        let (model, folder, _, _, board) = try await openBoard()
        defer { try? FileManager.default.removeItem(at: folder) }
        let ref = try #require(layer(board, "Core").flatMap(PcbConstraintEdit.LayerRef.init))
        func thickness() -> Int64? { layer(board, "Core")?.thicknessTicks ?? nil }
        let original = thickness()
        func edit(_ typed: String) async -> Bool {
            guard let edit = StackupField.edit(.thickness, ref, typed, unit: .mil) else { return false }
            return await board.apply([edit], label: "Layer thickness")
        }
        #expect(await edit("40 mil"))
        let stale = try #require(board.shownVersion)
        #expect(await edit("45 mil"))
        let edited = thickness()
        #expect(await board.undo(ifCurrent: stale) == false && thickness() == edited, "a stale version leaves the edit")
        let current = try #require(board.shownVersion)
        #expect(await board.undo(ifCurrent: current) && thickness() != edited)
        #expect(original != nil)
        #expect(await closeDiscarding(model))
    }

    /// PE8: the Drills page reads the generated board's vias: three types by span, the saved drill pairs they use, the uncovered
    /// buried type, saved back-drill data; the selection bar shows the chosen type and Show Vias on Board lights its vias.
    @Test(.isolatedSettings) func drillsPageGroupsTheBoardsVias() async throws {
        let (model, folder, pcb, tab, board) = try await openBoard(EditableBoard.drillBytes)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await until { board.viaGroups != nil }
        let content = try #require(try board.stackup?.get()), groups = try #require(board.viaGroups)
        let table = DrillTable(stack: content.stack, groups: groups, rules: content.drillRules, unit: .mil, locale: enUS)
        #expect(table.rows.map(\.kind) == [.through, .blind, .buried])
        #expect(table.rows.map(\.span) == ["L1 – L4", "L1 – L2", "L2 – L3"])
        #expect(table.rows.map(\.group.count) == [6, 3, 2])
        #expect(table.rows.map(\.pair) == ["L1 – L4", "L1 – L2", nil] && table.rows.map(\.uncovered) == [false, false, true])
        #expect(table.pairs.map(\.span) == ["L1 – L4", "L1 – L2", "L3 – L4"] && table.pairs.map(\.types) == [1, 1, 0])
        #expect(DrillTable.usedBy(table.rows[0].group) == "6 vias · GND, VCC, …" && DrillTable.usedBy(table.rows[1].group) == "3 vias · USB_P, USB_N")
        #expect(table.rows[0].hole == DrillTable.display(120_000, .mil, locale: enUS) && table.rows[0].pad == DrillTable.display(240_000, .mil, locale: enUS))
        #expect(table.backDrill == ["Rule BackDrill_HS"])
        // Top copper to Bottom copper: 4 × 1.4 + 5 + 40 + 5 mil = 55.6 mil over a 12 mil hole.
        #expect(table.aspectRatio(table.rows[0].group) == "4.6 : 1")
        // The bar and its cluster: Show Vias on Board, which lights the type's vias on the PCB tab with the bar naming it.
        model.open(DocumentTab(pcbOf: tab)); model.open(tab)
        let shell = ShellState()
        shell.stackPage = .drills
        let context = CommandContext(model: model, shell: shell)
        #expect(EditorCommand.cluster(context).map(\.id) == ["stack.showVias"])
        #expect(context.stackInfo?.title == "Through via · L1 – L4")
        board.selectedVia = table.rows[2].id
        #expect(context.stackInfo?.title == "Buried via · L2 – L3" && context.stackInfo?.properties.first { $0.name == "Drill pair" }?.value == "No saved drill pair")
        // The PCB tab in 3D switches to 2D (the 3D view draws no highlight), net colours give way until Clear.
        let viewer = try #require(model.pcbViewers[DocumentTab(pcbOf: tab)])
        viewer.showing3D = true
        try #require(EditorCommand.cluster(context).first).run(context)
        #expect(board.shownRule == .init(rule: "Buried via · L2 – L3", pane: "2 vias · switched to 2D", stack: true))
        #expect(viewer.ruleHighlight == Set(table.rows[2].group.vias) && !viewer.showing3D && viewer.suppressesNetColors)
        // Every type is drawn (the board's copper stack holds its span ends), and the loaded scene holds the lit vias.
        #expect(table.rows.allSatisfy { $0.group.drawn && $0.showRefusal == nil })
        await viewer.waitUntilLoaded()
        let drawn = Set(try #require(viewer.board?.scene).objects.compactMap { $0.identity.pcb }.filter { $0.kind == .vias })
        let lit = Set(table.rows[2].group.vias.compactMap { if case let .primitive(_, ref) = $0 { ref } else { nil } })
        #expect(lit.count == 2 && lit.isSubset(of: drawn), "drawn \(drawn.count) vias")
        model.clearRuleMatches(on: DocumentTab(pcbOf: tab))
        #expect(viewer.ruleHighlight.isEmpty && !viewer.suppressesNetColors)
        _ = pcb
        #expect(await closeDiscarding(model))
    }

    /// The dialog edits a rule's saved keys under their decoded labels, keys alone where values are ambiguous.
    @Test(.isolatedSettings) func ruleDialogEditsPrimaryKeysByLabel() async throws {
        let (model, folder, _, _, board) = try await openBoard()
        defer { try? FileManager.default.removeItem(at: folder) }
        let rules = try #require(board.board?.rules.rules)
        let width = RuleDialogFacts(rule: try #require(rules.first { $0.name == "Width" }), unit: .mm, locale: enUS)
        #expect(width.primary.map(\.label) == ["Min", "Max", "Preferred"])
        #expect(width.primary.map(\.field.key) == ["MINLIMIT", "MAXLIMIT", "PREFEREDWIDTH"])
        #expect(width.shown(width.primary[0].field) == "0.127 mm" && width.native("0.3 mm", for: width.primary[0].field) == "11.811mil")
        // Equal values: which decoded label is which key is not known, so each shows its key.
        let equal = RuleDialogFacts(rule: try #require(rules.first { $0.name == "Width_1" }), unit: .mil)
        #expect(equal.primary.map(\.label) == ["MINLIMIT", "MAXLIMIT", "PREFEREDWIDTH"])
        let clearance = RuleDialogFacts(rule: try #require(rules.first { $0.name == "Clearance" }), unit: .mil)
        #expect(clearance.primary.map(\.label).contains("Gap"))
        let gap = try #require(clearance.primary.first { $0.field.key == "GAP" })
        #expect(await board.apply([.ruleValue(rule: .init(clearance.rule), key: "GAP", value: try #require(clearance.native("12", for: gap.field)))], label: "Gap"))
        try await until { board.board?.rules.rules.first { $0.name == "Clearance" }?.native.first { $0.key == "GAP" }?.value == "12mil" }
        #expect(await closeDiscarding(model))
    }

    /// PE6 from the Layers cluster on a generated stack (`StackFixture`): disabled reasons, Add Layer Below as a named plane and
    /// Above with the default name, each one transaction (undo / redo), and deleting the added layer; the request texts.
    @Test(.isolatedSettings) func addAndDeleteLayerFromTheCluster() async throws {
        let (model, folder, _, _, board) = try await openBoard(Array(StackFixture().data))
        defer { try? FileManager.default.removeItem(at: folder) }
        func layer(_ name: String) throws -> PcbLayerStack.Layer { try #require(try stack(board).layers.first { $0.name == name }) }
        func copper() throws -> [String] { try stack(board).layers.filter(\.kind.isCopper).map(\.name) }
        let shell = ShellState()
        board.selectLayer(try layer("Top Layer").id)
        let context = CommandContext(model: model, shell: shell)
        func command(_ id: String) throws -> EditorCommand { try #require(EditorCommand.cluster(context).first { $0.id == id }) }
        #expect(EditorCommand.cluster(context).map(\.label) == ["Add Above", "Add Below", "Delete", "Move Up", "Move Down", "Symmetry"])
        // The fixture's XML saves the lock on an asymmetric stack: shown checked, turning it off allowed.
        #expect(try command("stack.symmetry").isOn?(context) == true && command("stack.symmetry").isEnabled(context))
        #expect(try !command("stack.addAbove").isEnabled(context) && command("stack.addAbove").reason?(context) == "Nothing can be added above the top layer.")
        #expect(try command("stack.addBelow").isEnabled(context))
        #expect(try command("stack.deleteLayer").reason?(context) == "The top and bottom layers cannot be deleted.")
        board.selectLayer(try layer("Dielectric 1").id)
        #expect(try command("stack.addBelow").reason?(context) == "Select a copper layer." && command("stack.deleteLayer").reason?(context) == "Select a copper layer.")
        // Add Layer Below Mid-Layer 1: the sheet's request, then a plane named PWR2 between Mid-Layer 1 and Internal Plane 1.
        board.selectLayer(try layer("Mid-Layer 1").id)
        try command("stack.addBelow").run(context)
        let request = try #require(board.addRequest)
        #expect(request.below && request.title == "Add Layer Below L2 · Mid-Layer 1" && request.signal && request.plane)
        // The board keeps the selection by saved identity through every new version (row ids are positions). Internal Plane 1
        // is selected; its old row id names another row after the add.
        let planeID = try layer("Internal Plane 1").id
        board.selectLayer(planeID)
        func selected() -> String? { (try? stack(board))?.layers.first { $0.id == board.selectedLayer }?.name }
        // Cancel is refused while the add runs (the sheet's guard reads the board's work as well as its own state).
        #expect(!board.canCancelAddLayer(adding: true) && board.canCancelAddLayer(adding: false))
        let adding = Task { await board.addLayer(request.layer, below: true, plane: true, name: "PWR2") }
        await Task.yield()
        #expect(board.layerWork != nil && !board.canCancelAddLayer(adding: false))
        let pwr2 = try #require(await adding.value)
        #expect(board.canCancelAddLayer(adding: false))
        let staleRow = try stack(board).layers.first { $0.id == planeID }?.name
        #expect(selected() == "Internal Plane 1" && board.selectedLayer != planeID && staleRow != "Internal Plane 1")
        #expect(try layer("PWR2").guid == pwr2 && layer("PWR2").kind == .plane && board.dirty && board.canUndo)
        #expect(try copper() == ["Top Layer", "Mid-Layer 1", "PWR2", "Internal Plane 1", "Bottom Layer"])
        // Above Mid-Layer 1, a signal layer with Altium's default name.
        let mid2 = try #require(await board.addLayer(try layer("Mid-Layer 1"), below: false, plane: false, name: nil))
        #expect(try copper() == ["Top Layer", "Layer 1", "Mid-Layer 1", "PWR2", "Internal Plane 1", "Bottom Layer"])
        #expect(try stack(board).layers.first { $0.guid == mid2 }?.name == "Layer 1")
        #expect(selected() == "Internal Plane 1")
        await board.undo()
        #expect(try copper().count == 5 && selected() == "Internal Plane 1")
        await board.redo()
        #expect(try copper().count == 6 && selected() == "Internal Plane 1")
        // PWR2 selected: undoing Layer 1 (the later add) keeps it; undoing PWR2 leaves its copper neighbour below selected.
        board.selectLayer(try layer("PWR2").id)
        await board.undo()
        #expect(try copper().count == 5 && selected() == "PWR2")
        await board.undo()
        #expect(try copper() == ["Top Layer", "Mid-Layer 1", "Internal Plane 1", "Bottom Layer"] && !board.dirty && selected() == "Internal Plane 1")
        await board.redo()
        #expect(selected() == "Internal Plane 1")
        // Delete the added plane: the confirmation names it and its dielectric; the neighbour below is selected after.
        board.selectLayer(try layer("PWR2").id)
        try command("stack.deleteLayer").run(context)
        let facts = StackupLayerFacts(stack: try stack(board)), below = try #require(facts.dielectricBelow(try layer("PWR2")))
        #expect(board.deleteRequest?.message == "Delete L3 · PWR2 and \(below.name) below it? Undo restores them.")
        #expect(await board.confirmDelete(try #require(board.deleteRequest)))
        #expect(try copper() == ["Top Layer", "Mid-Layer 1", "Internal Plane 1", "Bottom Layer"])
        #expect(selected() == "Internal Plane 1")
        #expect(await closeDiscarding(model))
    }
}
