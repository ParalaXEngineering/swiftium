import Foundation
import SwiftiumEditor
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorLibrary

@MainActor private func editingWait(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(predicate())
}
@MainActor private func editingBrowser(_ url: URL, store: DocumentStore) async throws -> CatalogViewModel {
    let browser = CatalogViewModel(url: url, store: store, scopes: SecurityScopes())
    await browser.load()
    try await editingWait { !browser.isSearching }
    browser.selection = browser.page?.rows.first?.record.key
    try await editingWait { browser.selected != nil }
    return browser
}
@MainActor @Test func catalogDraftIsOneTransactionAndOtherWindowReceivesEditAndUndo() async throws {
    let url = try CatalogFixture.make(), store = DocumentStore()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let a = try await editingBrowser(url, store: store), b = try await editingBrowser(url, store: store)
    a.beginDraft(); let draft = try #require(a.draft)
    draft.text[1] = "draft edit"; draft.nulls[1] = false
    await a.applyDraft()
    #expect(a.draft == nil)
    try await editingWait { b.selected?.record.cells[1] == .text("draft edit") }
    #expect(a.editState?.undoCount == 1)
    await b.undoEdit()
    try await editingWait { a.selected?.record.cells[1] != .text("draft edit") && b.selected?.record.cells[1] != .text("draft edit") }
    await a.redoEdit()
    try await editingWait { b.selected?.record.cells[1] == .text("draft edit") }
    #expect(await a.close()); #expect(await b.close())
}
@MainActor @Test func catalogStaleDraftAndInvalidIntRemainVisibleAndCancelChangesNothing() async throws {
    let url = try CatalogFixture.make(), store = DocumentStore()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let a = try await editingBrowser(url, store: store), b = try await editingBrowser(url, store: store)
    a.beginDraft(); let draft = try #require(a.draft)
    draft.text[8] = "2147483648"; draft.nulls[8] = false
    await a.applyDraft(); #expect(draft.error != nil)
    draft.text[8] = "7"
    b.beginDraft(); b.draft?.text[1] = "other window"; await b.applyDraft()
    await a.applyDraft(); #expect(draft.error != nil && a.draft != nil)
    a.draft = nil
    #expect(await a.close()); #expect(await b.close())
}
@MainActor @Test func catalogCloseWithCleanDraftIsBlockedAndCommittedEditsNeverPrompt() async throws {
    let url = try CatalogFixture.make(), store = DocumentStore()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = try await editingBrowser(url, store: store)
    browser.beginDraft()
    #expect(!(await CatalogCloseCoordinator.prepare([browser]) { _ in .discard }))
    #expect(browser.draft != nil && !browser.isClosed)
    browser.draft = nil; await browser.deleteSelected()
    var asked = 0
    #expect(await CatalogCloseCoordinator.prepare([browser]) { _ in asked += 1; return .cancel })
    #expect(asked == 0)
    #expect(await browser.close())
}
@MainActor @Test func catalogSharedCloseDetachesAndQuitNeverPromptsForCommittedEdits() async throws {
    let url = try CatalogFixture.make(), store = DocumentStore()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let a = try await editingBrowser(url, store: store), b = try await editingBrowser(url, store: store)
    await a.deleteSelected()
    var asked = 0
    #expect(await CatalogCloseCoordinator.prepare([a]) { _ in asked += 1; return .cancel })
    #expect(await a.close())
    #expect(await CatalogCloseCoordinator.prepare([b]) { _ in asked += 1; return .cancel })
    #expect(asked == 0)
    #expect(await b.close())
}
@MainActor @Test func catalogFolderGrantRejectsOtherFolderWithoutChangingGeometryRoot() async throws {
    let url = try CatalogFixture.make(), store = DocumentStore()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let browser = try await editingBrowser(url, store: store)
    await browser.grantCatalogFolder(url.deletingLastPathComponent().deletingLastPathComponent())
    #expect(!browser.catalogFolderGranted && browser.operationError != nil)
    await browser.grantCatalogFolder(url.deletingLastPathComponent())
    #expect(browser.catalogFolderGranted && browser.operationError == nil && browser.libraryRoot == nil)
    #expect(await browser.close())
}


private actor CatalogLoadPause {
    var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}
@MainActor @Test func cancellingCloseBatchWhileBrowserLoadsCompletesItsInitialLoad() async throws {
    let url = try CatalogFixture.make(), store = DocumentStore(), gate = CatalogLoadPause()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    await store.setCatalogLoadCheckpoint { await gate.wait() }
    let browser = CatalogViewModel(url: url, store: store, scopes: SecurityScopes())
    let load = Task { await browser.load() }
    while !(await gate.entered) { await Task.yield() }
    let preparing = Task { try await store.prepareCatalogClose(owners: [browser.owner]) }
    while !(await store.catalogIsClosing(browser.owner)) { await Task.yield() }
    await gate.release()
    let ticket = try await preparing.value
    await store.cancelCatalogClose(ticket)
    await load.value
    try await editingWait { !browser.isSearching }
    #expect(browser.session != nil && browser.summary?.counts == [3] && !browser.isClosed)
    #expect(await browser.close())
}
