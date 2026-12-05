import Foundation
import Observation
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession

@MainActor public enum CatalogCloseCoordinator {
    public enum Decision: Sendable { case save, discard, cancel }
    /// Collect decisions first. Cancel never discards or detaches any catalog. Completed
    /// saves can remain saved if another catalog later fails; destructive discard runs last.
    /// `sheets`: closing projects (editor-ux I2); their sheets no other owner keeps are reserved and asked by path (`askSheet`),
    /// `sheetError` reveals a sheet (nil: none in particular) and shows why the close stopped. `keepProjectReservations`: the
    /// caller releases the closing owners' editors next (window, quit, project close) and cancels the kept ones if it stops.
    /// `failed`: the error that stopped the saves (DF-134: an interrupted save is asked in the window's prompt).
    public static func prepare(_ catalogs: [CatalogViewModel], libraries: [LibraryViewer] = [], sheets: [ProjectSession] = [], projects: [any ProjectClosingEditor] = [], boards: () async -> [any ProjectClosingEditor] = { [] }, projectOwners: Set<DocumentStore.Owner> = [], keepProjectReservations: Bool = false, askProject: (URL) async -> Decision = { _ in .cancel }, reveal: (CatalogViewModel) -> Void = { _ in }, revealLibrary: (LibraryViewer) -> Void = { _ in }, askLibrary: (LibraryViewer) async -> Decision = { _ in .cancel }, askSheet: (String) async -> Decision = { _ in .cancel }, sheetError: (String?, String) -> Void = { _, _ in }, failed: (any Error) -> Void = { _ in }, ask: (CatalogViewModel) async -> Decision) async -> Bool {
        let active = catalogs.filter { !$0.isClosed },editors = libraries.filter { !$0.isClosed }
        guard let store = active.first?.store ?? editors.first?.store ?? sheets.first?.store else { return true }
        guard sheets.allSatisfy({ $0.store === store }) else { sheetError(nil, "These documents belong to different stores."); return false }
        // Every library edit queue, including work queued during the drain; once reserved below, queued work refuses.
        repeat { for editor in editors { await editor.editsApplied() } }
        while editors.contains(where: { $0.isMutating })
        for catalog in active {
            guard catalog.store === store,catalog.draft == nil else { reveal(catalog); catalog.operationError = "Apply or Cancel the record draft before closing."; return false }
            guard !catalog.confirmingDelete else { reveal(catalog); catalog.operationError = "Answer the delete confirmation before closing."; return false }
        }
        for editor in editors {
            guard editor.store === store,editor.draft == nil,editor.componentDraft == nil,editor.footprintDraft == nil,!editor.isLoading,!editor.isMutating else { revealLibrary(editor); editor.error = "Finish loading or Apply/Cancel the library draft before closing."; return false }
        }
        for catalog in active { catalog.setReservedClose(true) }
        for editor in editors { editor.setReservedClose(true) }
        defer { for catalog in active { catalog.setReservedClose(false) }; for editor in editors { editor.setReservedClose(false) } }
        let catalogTicket: CatalogCloseBatch
        do { catalogTicket = try await store.prepareCatalogClose(owners:Set(active.map(\.owner))) }
        catch {
            let blocking = (error as? CatalogCloseFailure).flatMap { failure in active.first { DocumentStore.locator(($0.backingCatalogURL ?? $0.url).path) == DocumentStore.locator(failure.url.path) } } ?? active.first
            if let catalog = blocking { reveal(catalog); catalog.operationError = String(describing:error) }; return false
        }
        let libraryTicket: LibraryCloseBatch
        do { libraryTicket = try await store.prepareLibraryClose(owners:Set(editors.map(\.owner)),sheetOwners:Set(sheets.map(\.owner))) }
        catch {
            await store.cancelCatalogClose(catalogTicket)
            let failed = (error as? LibraryCloseFailure)?.url.path
            if let editor = failed.flatMap({ path in editors.first { DocumentStore.locator($0.tab.path) == DocumentStore.locator(path) } }) ?? (sheets.isEmpty ? editors.first : nil) {
                revealLibrary(editor); editor.error = String(describing:error)
            } else { sheetError(failed, String(describing:error)) }
            return false
        }
        // Boards are counted once the batch keeps every one these projects reference from other closes, so the last owner's
        // close always asks (B39).
        let projects = projects + (await boards())
        var projectItems: [(any ProjectClosingEditor, UUID)] = []
        // Unbound DbLib tabs' mapping editors (L6b): the store reserves those only these tabs hold (the last holders, every
        // window) and keeps the others' holders fixed until commit or cancel.
        var dbLibTicket: DbLibCloseTicket?
        func cancel() async {
            if let dbLibTicket {
                await store.cancelDbLibClose(dbLibTicket)
                // The editor's publication reaches the tabs asynchronously: refresh now so a cancelled close leaves them editable at once.
                for catalog in active where catalog.isDbLib { await catalog.refreshDbLib() }
            }
            for (session, token) in projectItems { await store.cancelProjectEditorClose(session, token: token) }
            await store.cancelLibraryClose(libraryTicket); await store.cancelCatalogClose(catalogTicket)
        }
        do {
            var paths = Set<String>()
            for session in projects where paths.insert(session.backingURL.path).inserted {
                if let token = try await store.reserveProjectEditorClose(session, owners: projectOwners) { projectItems.append((session, token)) }
            }
        } catch { await cancel(); sheetError(nil, "Cannot close project: \(error)"); return false }
        do { dbLibTicket = try await store.reserveDbLibClose(owners: Set(active.map(\.owner))) }
        catch {
            await cancel()
            if let catalog = active.first(where: \.isDbLib) { reveal(catalog); catalog.operationError = "Cannot close: \(CatalogViewModel.dbLibReason(error))" }
            return false
        }
        // Each reserved editor is asked on a closing tab of its DbLib.
        let dbLibItems = (dbLibTicket?.items ?? []).compactMap { item in
            active.first { $0.isDbLib && $0.dbLibEditor === item.editor }.map { (catalog: $0, editor: item.editor, token: item.token) }
        }
        var projectDecisions: [(any ProjectClosingEditor, UUID, Decision)] = []
        for (session, token) in projectItems where await session.closeDirty {
            let decision = await askProject(session.url)
            guard decision != .cancel else { await cancel(); return false }
            projectDecisions.append((session, token, decision))
        }
        var libraryDecisions: [(LibraryViewer?,LibraryEditingSession,Decision)] = []
        var dbLibDecisions: [(catalog: CatalogViewModel, editor: DbLibEditingSession, token: UUID, decision: Decision)] = []
        var sheetDecisions: [(SheetCloseItem,Decision)] = []
        for item in libraryTicket.sheets where item.dirty {
            let decision = await askSheet(item.path)
            guard decision != .cancel else { await cancel(); return false }
            sheetDecisions.append((item,decision))
        }
        // Catalog records are committed by each edit: nothing to ask for them (the reservation waited for a commit in flight).
        for item in dbLibItems where await item.editor.closeDirty {
            reveal(item.catalog); let decision = await ask(item.catalog)
            guard decision != .cancel else { await cancel(); return false }
            dbLibDecisions.append((item.catalog, item.editor, item.token, decision))
        }
        for item in libraryTicket.items where item.state.dirty {
            let editor = editors.first(where: { $0.session === item.session })
            let decision: Decision
            if let editor { revealLibrary(editor); decision = await askLibrary(editor) }
            else { decision = await askSheet(item.session.url.path) }
            guard decision != .cancel else { await cancel(); return false }
            libraryDecisions.append((editor,item.session,decision))
        }
        do {
            try Task.checkCancellation()
            for (session, token, decision) in projectDecisions where decision == .save {
                do { try await session.saveClose(token) }
                catch { sheetError(session.url.path, "Cannot save project: \(error)"); throw error }
            }
            for item in dbLibDecisions where item.decision == .save {
                // Settings or another window may have bound a Local SQLite since the edits: Save refuses then (Discard still closes).
                if let refusal = await item.catalog.refreshDbLibBinding() { reveal(item.catalog); item.catalog.operationError = refusal; throw CommandError.refused(reason: refusal) }
                do { try await item.editor.saveClose(item.token); item.catalog.operationError = nil }
                catch { reveal(item.catalog); item.catalog.operationError = CatalogViewModel.dbLibSaveFailure(error); throw error }
            }
            for (editor,session,decision) in libraryDecisions where decision == .save {
                do { try await store.saveLibraryClose(libraryTicket,session:session); await editor?.refreshBookmark(); editor?.error = nil }
                catch {
                    if let editor { revealLibrary(editor); editor.error = "Save failed: \(error). Grant Save Folder and retry." }
                    else { let path = await session.url.path; sheetError(path, "Save failed: \(error). Grant Save Folder and retry.") }
                    throw error
                }
            }
            for (item,decision) in sheetDecisions where decision == .save {
                do { try await store.saveLibraryClose(libraryTicket,sheet:item.session) }
                catch { sheetError(item.path, "Save failed: \(URL(filePath:item.path).lastPathComponent): \(error). Grant the containing Save Folder and retry."); throw error }
            }
            try Task.checkCancellation()
            for (session, token, decision) in projectDecisions where decision == .discard { _ = try await session.discardClose(token) }
            // All affected sessions are reserved and every Save succeeded before any destructive Discard.
            for item in dbLibDecisions where item.decision == .discard { _ = try await item.editor.discardClose(item.token) }
            for (_,session,decision) in libraryDecisions where decision == .discard { try await store.discardLibraryClose(libraryTicket,session:session) }
            for (item,decision) in sheetDecisions where decision == .discard { try await store.discardLibraryClose(libraryTicket,sheet:item.session) }
            try await store.commitLibraryClose(libraryTicket)
            try await store.commitCatalogClose(catalogTicket)
            if let dbLibTicket { try await store.commitDbLibClose(dbLibTicket) }
        } catch { await cancel(); failed(error); return false }
        // A window or project close keeps its project and OutJob reservations until its owners release the editors (or the
        // close stops), so nothing edits them between these decisions and the release.
        for (session, token) in projectItems {
            if keepProjectReservations { await store.keepProjectEditorClose(session, token: token, owners: projectOwners) }
            else { await store.cancelProjectEditorClose(session, token: token) }
        }
        for catalog in active { await catalog.finishReservedClose() }
        for editor in editors { await editor.finishReservedClose() }
        return true
    }

}

@MainActor @Observable public final class CatalogClosePrompt: Identifiable {
    public let id = UUID()
    public let name: String
    public let detail: String
    private var continuation: CheckedContinuation<CatalogCloseCoordinator.Decision, Never>?
    public init(name: String, detail: String = "Save local changes before closing?", continuation: CheckedContinuation<CatalogCloseCoordinator.Decision, Never>) {
        self.name = name; self.detail = detail; self.continuation = continuation
    }
    isolated deinit { continuation?.resume(returning: .cancel) }
    public func finish(_ decision: CatalogCloseCoordinator.Decision) { continuation?.resume(returning: decision); continuation = nil }
}
