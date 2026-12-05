import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumSession

/// Whether the app is quitting: the windows that quit together share one (`shared`); tests give their models a fresh one.
@MainActor public final class QuitState {
    public static let shared = QuitState()
    public init() {}
    public var active = false
}

extension BoardViewModel {
    /// The quit sequence over every window's model: returns whether the app may terminate. Mac app: `CatalogWindows.prepareQuit`.
    public static func prepareQuit(_ models: [BoardViewModel], store: DocumentStore, state: QuitState = .shared, warnOrphanedWork: () -> Void) async -> Bool {
        guard !state.active else { return false }
        guard !models.contains(where: { $0.preparingClose || $0.isLoading || !$0.acceptsDocumentActions }) else { return false }
        state.active = true; defer { state.active = false }
        for model in models { await model.releasePartPickers() }
        let orphanedCatalog = await store.hasOrphanedCatalogWork()
        let orphanedEdits = await store.hasOrphanedEditingWork()
        if orphanedCatalog || orphanedEdits {
            warnOrphanedWork()
            return false
        }
        for model in models { guard await model.settleSheets(model.projects.map(\.session)) else { return false } }
        // The fallible snapshot comes before the decisions, which release the windows' projects as owners (B39).
        do { try await store.snapshotUnsavedWork() } catch { models.first?.error = "Cannot snapshot unsaved work: \(error)"; models.first?.interruptedSave.offer(error); return false }
        let sessions = models.flatMap { $0.projects.map(\.session) }
        let catalogs = models.flatMap { Array($0.catalogs.values) }
        // Outputs tabs stop editing and land their queued edits before the decisions are collected (Q8-ui).
        for model in models { await model.freezeOutputs() }
        // Every window's sheets are reserved before the first prompt (editor-ux I2): none is edited while another is asked.
        guard await CatalogCloseCoordinator.prepare(catalogs,libraries:models.flatMap { Array($0.libraryViewers.values) },sheets:sessions,projects:await store.projectEditorsClosing(owners: Set(models.map(\.recoveryOwner))),boards: {
            let boards = await BoardViewModel.closingBoards(sessions)
            await models.first?.boardsCounted?()
            return boards
        },projectOwners:Set(models.map(\.recoveryOwner)),keepProjectReservations: true,askProject: { url in
            await (models.first { model in model.projects.contains { $0.url == url } || model.tabs.contains { $0.boardKey != nil && DocumentStore.locator($0.path) == DocumentStore.locator(url.path) } } ?? models.first)?.askEditorClose(url) ?? .cancel
        },reveal: { catalog in
            models.first { $0.catalogs.values.contains { $0 === catalog } }?.revealCatalog(catalog)
        }, revealLibrary: { editor in
            models.first { $0.libraryViewers.values.contains { $0 === editor } }?.revealLibrary(editor)
        }, askLibrary: { editor in
            guard let model = models.first(where: { $0.libraryViewers.values.contains { $0 === editor } }) else { return .cancel }
            return await model.askLibraryClose(editor)
        }, askSheet: { path in
            await (models.first { $0.hasSheet(path) } ?? models.first)?.askSheetClose(path) ?? .cancel
        }, sheetError: { path, message in
            (path.flatMap { p in models.first { $0.hasSheet(p) } } ?? models.first)?.showSheetError(path, message)
        }, failed: { error in
            models.first?.interruptedSave.offer(error)
        }, ask: { catalog in
            guard let model = models.first(where: { $0.catalogs.values.contains { $0 === catalog } }) else { return .cancel }
            return await model.askCatalogClose(catalog)
        }) else { for model in models { await model.freezeOutputs(nil, false) }; return false }
        for model in models {
            guard await model.closeAll(prepared: true) else {
                await store.cancelKeptProjectEditorCloses(owners: Set(models.map(\.recoveryOwner)))
                for model in models { await model.freezeOutputs(nil, false) }
                return false
            }
        }
        return true
    }
}
