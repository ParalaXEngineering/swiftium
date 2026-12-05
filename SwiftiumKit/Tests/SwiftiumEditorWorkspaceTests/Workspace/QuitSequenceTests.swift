import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import SwiftiumEditorSchematic
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// The quit sequence (`BoardViewModel.prepareQuit`, which the Mac app's `CatalogWindows.prepareQuit` calls). Each test owns a
/// `QuitState`, so these never refuse the parallel tests' closes (DF-244).
#if os(macOS)
@MainActor private func wait(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + .seconds(30)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    try #require(condition(), sourceLocation: sourceLocation)
}

@MainActor @Suite struct QuitSequenceTests {
    /// B39: quit counts its boards inside the close's reservation, like a window close: held there, a window it does not
    /// close is refused; the board that window keeps is not asked by the quit, then asked by that window's own close.
    @Test(.isolatedSettings) func quitCountsBoardsInsideItsReservation() async throws {
        let (quitting, folder, _, _, board) = try await openBoard()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (other, _, _, _, kept) = try await openBoard(folder: folder, store: quitting.store)
        // `other` has its own state: the refusal under test is the reservation's, not the quit flag's.
        let state = QuitState(); quitting.quitState = state; other.quitState = QuitState()
        let file = folder.appending(path: "B.PcbDoc"), original = try Data(contentsOf: file)
        let ref = try #require(layer(board, "Core").flatMap(PcbConstraintEdit.LayerRef.init))
        #expect(await board.apply([.layerMaterial(ref, "FR-4 HTg")], label: "Material"))
        try await wait { kept.dirty }
        let gate = CloseGate(); quitting.boardsCounted = { await gate.arrive() }
        defer { gate.release() }
        let quit = Task { await BoardViewModel.prepareQuit([quitting], store: quitting.store, state: state, warnOrphanedWork: {}) }
        try await wait { gate.arrivals == 1 }
        #expect(await !other.closeAll())
        #expect(other.error?.contains("closing in another window") == true && kept.dirty)
        gate.release()
        #expect(await quit.value && quitting.closePrompt == nil)
        let closing = Task { await other.closeAll() }
        try await wait { other.closePrompt != nil }
        other.closePrompt?.finish(.discard); other.closePrompt = nil
        #expect(await closing.value)
        let saved = try Data(contentsOf: file)
        #expect(saved == original)
    }

    /// A close refused because a file or project is loading says why instead of doing nothing.
    @Test(.isolatedSettings) func closeRefusedWhileLoadingSaysWhy() async throws {
        let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
        model.isLoading = true
        #expect(await !model.prepareCatalogClose())
        #expect(model.error == "Wait for the current file or project update to finish, then close.")
    }

    /// DF-244: only the models sharing the active quit state refuse document actions and catalog closes; the state resets after each quit.
    @Test(.isolatedSettings) func quitStateGuardsOnlyItsModels() async throws {
        let store = DocumentStore(), state = QuitState()
        let quitting = BoardViewModel(scopes: SecurityScopes(), store: store), other = BoardViewModel(scopes: SecurityScopes(), store: store)
        quitting.quitState = state; other.quitState = QuitState()
        #expect(quitting.quitState === state && quitting.acceptsDocumentActions && other.acceptsDocumentActions)
        state.active = true
        #expect(!quitting.acceptsDocumentActions && other.acceptsDocumentActions)
        #expect(await !quitting.prepareCatalogClose())
        #expect(await BoardViewModel.prepareQuit([quitting], store: store, state: state, warnOrphanedWork: {}) == false)
        state.active = false
        #expect(quitting.acceptsDocumentActions)
        #expect(await BoardViewModel.prepareQuit([quitting], store: store, state: state, warnOrphanedWork: {}))
        #expect(!state.active && quitting.acceptsDocumentActions)
    }

    @Test(.isolatedSettings) func quitPromptsForPendingVariants() async throws {
        for choice in ["save", "discard", "cancel"] { try await quitVariants(choice) }
    }
    private func quitVariants(_ choice: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let records = ["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|LIBREFERENCE=DUAL|PARTCOUNT=2|CURRENTPARTID=1|LOCATION.X=100|LOCATION.Y=100",
            "|RECORD=34|OWNERINDEX=1|TEXT=U1", "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=Base",
            "|RECORD=14|OWNERINDEX=1|LOCATION.X=100|LOCATION.Y=100|CORNER.X=200|CORNER.Y=200"]
        try schematicFixture(records).write(to: folder.appending(path: "S.SchDoc"))
        let file = folder.appending(path: "P.PrjPcb")
        try ProjectDocument.newProject().addingDocument(path: "S.SchDoc").creatingVariant("Lite").originalData.write(to: file)
        let store = DocumentStore(), model = BoardViewModel(scopes: SecurityScopes(), store: store), state = QuitState()
        model.quitState = state
        await model.openProject(file)
        #expect(await model.editVariant(.create("Pending"), project: file))
        let editor = try #require(await model.projectParameterEditor(for: file))
        let quit = Task { await BoardViewModel.prepareQuit([model], store: store, state: state, warnOrphanedWork: {}) }
        defer { model.closePrompt?.finish(.cancel); quit.cancel() }
        try await wait { model.closePrompt != nil }
        #expect(model.closePrompt?.name == "P.PrjPcb")
        model.closePrompt?.finish(choice == "save" ? .save : choice == "discard" ? .discard : .cancel)
        #expect(await quit.value == (choice != "cancel"))
        #expect(!state.active && model.acceptsDocumentActions)  // reset after a cancelled quit too
        #expect(try ProjectDocument(contentsOf: file).variantNames == (choice == "save" ? ["Lite", "Pending"] : ["Lite"]))
        if choice == "cancel" {
            #expect(await editor.state().dirty)
            #expect(model.projects.count == 1)
            #expect(await editor.state().undoCount == 1)
            _ = try await editor.discard()
            let document = await editor.current.document.originalData
            try await wait { !model.isLoading && model.projects[0].session.document.originalData == document }
            #expect(await model.closeAll())
        } else { #expect(model.projects.isEmpty); #expect(!(await editor.state().dirty)) }
    }

    @Test(.isolatedSettings) func placePartQuitAsksForDirtyProjectLibraryAfterSwitchAndPickerLoad() async throws {
        var warnings = 0
        for decision in [CatalogCloseCoordinator.Decision.cancel, .save, .discard] {
            let store = DocumentStore(), state = QuitState()
            let (model, viewer, folder) = try await pickerWindow(store: store)
            model.quitState = state
            defer { try? FileManager.default.removeItem(at: folder) }
            let project = try #require(model.projects.first)
            let session = try await project.session.library(at: folder.appending(path: "A.SchLib").path)
            let before = await session.current
            _ = try await session.apply([.rename(before.document.order[0], "Edited")], base: before.token)
            // Switch from the dirty library editor to the sheet before opening its chooser.
            let libraryTab = try #require(model.projects.first?.references.compactMap { DocumentTab(project: model.projects[0].url, reference: $0) }.first { $0.kind == .library })
            model.open(libraryTab)
            let libraryEditor = try #require(model.libraryViewers[libraryTab])
            await libraryEditor.waitUntilLoaded()
            try await pickerWait { !libraryEditor.isLoading && libraryEditor.scene != nil }
            model.selectedTab = viewer.tab
            model.choosePart(); let canceled = try #require(model.partPicker)
            let inFlight = Task { await canceled.load(model: model) }
            await Task.yield()
            model.cancelPartPicker(canceled)
            // Quit must also await an earlier dismissal whose load or ownership release is still running.
            model.choosePart(); let picker = try #require(model.partPicker)
            await picker.load(model: model)
            try await pickerWait { !picker.busy }
            var result: Bool?
            let quit = Task { result = await BoardViewModel.prepareQuit([model], store: store, state: state, warnOrphanedWork: { warnings += 1 }) }
            defer { model.closePrompt?.finish(.cancel); model.closePrompt = nil; quit.cancel() }
            try await pickerWait { model.closePrompt != nil }
            _ = try #require(model.closePrompt)
            #expect(model.partPicker == nil)
            model.closePrompt?.finish(decision); model.closePrompt = nil
            try await pickerWait { result != nil }
            let approved = try #require(result as Bool?)
            #expect(warnings == 0)
            inFlight.cancel()
            #expect(approved == (decision != .cancel))
            let saved = await session.state()
            if decision == .cancel {
                #expect(saved.dirty && !model.tabs.isEmpty)
                #expect(await CatalogCloseCoordinator.prepare([], libraries: Array(model.libraryViewers.values), sheets: model.projects.map(\.session), askLibrary: { _ in .discard }, askSheet: { _ in .discard }) { _ in .discard })
                #expect(await model.closeAll(prepared: true))
            } else {
                #expect(!saved.dirty && model.tabs.isEmpty)
                let reopened = try SchematicLibrary(data: Data(contentsOf: folder.appending(path: "A.SchLib")))
                #expect(reopened.items.first?.name == (decision == .save ? "Edited" : "First"))
            }
        }
        try await placePartQuitDetectsLibraryOrphanAfterOtherWindowCloses()
    }

    private func placePartQuitDetectsLibraryOrphanAfterOtherWindowCloses() async throws {
        var warnings = 0
        let store = DocumentStore(), state = QuitState()
        let (second, _, folder) = try await pickerWindow(project: false, store: store)
        second.quitState = state
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "A.SchLib")
        await second.librarySettings.add([url])
        let first = BoardViewModel(scopes: SecurityScopes(), librarySettings: second.librarySettings, store: store)
        await first.openDocument(url)
        let editor = try #require(first.libraryViewers.values.first)
        await editor.waitUntilLoaded()
        let session = try #require(editor.session), before = await session.current
        _ = try await session.apply([.rename(before.document.order[0], "Edited")], base: before.token)
        second.choosePart()
        let picker = try #require(second.partPicker)
        await picker.load(model: second)
        try await pickerWait { !picker.busy && picker.choice != nil }
        var closed: Bool?
        let close = Task { closed = await first.closeAll() }
        defer { first.closePrompt?.finish(.cancel); first.closePrompt = nil; close.cancel() }
        try await pickerWait { closed != nil }
        let didClose = try #require(closed as Bool?)
        #expect(didClose)
        #expect(!(await store.hasOrphanedEditingWork()))
        var result: Bool?
        let quit = Task { result = await BoardViewModel.prepareQuit([second], store: store, state: state, warnOrphanedWork: { warnings += 1 }) }
        defer { quit.cancel() }
        try await pickerWait { result != nil }
        let approved = try #require(result as Bool?)
        #expect(approved == false)
        #expect(warnings == 1 && second.partPicker == nil && !second.tabs.isEmpty)
        #expect(await store.hasOrphanedEditingWork())
        #expect(await session.state().dirty)
        _ = try await session.undo()
        #expect(await second.closeAll())
    }
}
#endif
