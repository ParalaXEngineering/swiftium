import Foundation
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditor
import SwiftiumEditorLibrary

extension LibrarySettingsModel {
    /// A file pick grants source access for this open; opening alone never enables or registers a new library.
    public func openPickedDbLib(_ source: URL, in model: BoardViewModel) async {
        guard model.acceptsDocumentActions else { return }
        notice = nil
        let pending = DocumentStore.Owner.make()
        if SecurityScopedAccess.platform.start(source) { model.projectScopes.hold(source, for: pending) }
        defer { model.projectScopes.release(pending) }
        do {
            let registry = try await store()
            if let existing = await registry.library(at: source) {
                var refreshIssue: String?
                do { _ = try await registry.add([source]); await refresh() }
                catch { refreshIssue = "Saved source access could not be updated: \(error)" }
                await open(existing.id, in: model, freshSource: source)
                if let refreshIssue { model.error = model.error ?? refreshIssue }
            } else {
                let browser = await model.openCatalog(source)
                model.error = browser?.error
            }
        } catch {
            let issue = "Library settings could not be loaded: \(error)"
            let browser = await model.openCatalog(source, connectionIssue: issue)
            model.error = browser?.error ?? issue
        }
    }
    /// A pending owner holds every bookmark before file reads; each live editor adopts its dependencies before release.
    private func withLocations(_ id: UUID, scopes: SecurityScopes, freshSource: URL?, action: ([LibraryLocationRole: URL], String?, [String]) async throws -> Void) async throws {
        let registry = try await store(), owner = DocumentStore.Owner.make()
        defer { scopes.release(owner) }
        let captured = try await registry.resolveLocations(id), entry = captured.library
        var urls: [LibraryLocationRole: URL] = [:]
        var bindingIssue: String?
        var folderIssues: [String] = []
        for role in LibraryLocationRole.allCases where entry.locations[role] != nil {
            do {
                // A fresh source (a pick, or a navigator click's plain path) is tried first; an unreadable one falls back to the saved grant.
                let candidates = role == .source ? [freshSource, captured.urls[role]] : [captured.urls[role]]
                guard let url = candidates.compactMap({ $0 }).first(where: { url in
                    if startLocationAccess(url) { scopes.hold(url, for: owner, writable: role == .catalogFolder) }
                    return FileManager.default.isReadableFile(atPath: url.path)
                }) else { throw LibrarySettingsError.invalid("saved access needs relinking") }
                urls[role] = url
            } catch {
                if role == .source { throw LibrarySettingsError.invalid("Source library access is unavailable. Relink Source in Libraries or choose the source file again.") }
                if role == .catalog { bindingIssue = "Local SQLite access is unavailable. Relink Local SQLite in Libraries. The source tables and mappings remain readable." }
                else {
                    let editableLibrary = entry.kind == .schlib || entry.kind == .pcblib
                    folderIssues.append(role == .libraryRoot ? "Library folder access needs relinking. Records can still be viewed." : editableLibrary ? "Save folder access needs relinking. The library can still be viewed." : "Catalog save folder access needs relinking. Records can still be viewed.")
                }
            }
        }
        try await action(urls, bindingIssue, folderIssues)
    }
    public func open(_ id: UUID, in model: BoardViewModel, freshSource: URL? = nil) async {
        guard model.acceptsDocumentActions else { return }
        model.error = nil; notice = nil
        do {
            var diagnosis: String?
            try await withLocations(id, scopes: model.projectScopes, freshSource: freshSource) { urls, bindingIssue, folderIssues in
                guard let source = urls[.source] else { return }
                let previous = Set(model.catalogs.values.map(\.owner))
                let catalog: CatalogViewModel?
                if source.pathExtension.lowercased() == "dblib" { catalog = await model.openCatalog(source, backingCatalog: urls[.catalog], connectionIssue: bindingIssue) }
                else if ["sqlite", "intlib"].contains(source.pathExtension.lowercased()) { catalog = await model.openCatalog(source) }
                else {
                    await model.openFile(source); catalog = nil
                    if let folder = urls[.catalogFolder],let viewer = model.libraryViewers.values.first(where: { DocumentStore.locator($0.tab.path) == DocumentStore.locator(source.path) }) { await viewer.waitUntilLoaded(); await viewer.grantSaveFolder(folder,persist:false) }
                }
                if let catalog, catalog.session != nil, !previous.contains(catalog.owner) {
                    if let root = urls[.libraryRoot] { await catalog.grantRoot(root) }
                    if let folder = urls[.catalogFolder] { await catalog.grantCatalogFolder(folder) }
                }
                if !folderIssues.isEmpty {
                    let message = folderIssues.joined(separator: "\n")
                    let tab = DocumentTab(catalog: URL(filePath: DocumentStore.locator(source.path)), integrated: source.pathExtension.lowercased() == "intlib")
                    let requestingBrowser = catalog ?? model.catalogs[tab]
                    requestingBrowser?.operationError = [requestingBrowser?.operationError, message].compactMap { $0 }.joined(separator: "\n")
                    notice = message
                }
                let issues = [bindingIssue ?? catalog?.dbLibIssue ?? catalog?.error].compactMap { $0 } + folderIssues
                diagnosis = issues.isEmpty ? nil : issues.joined(separator: "\n")
            }
            error = diagnosis; model.error = diagnosis
        } catch {
            if !(error is CancellationError) { self.error = "\(error)"; model.error = self.error }
        }
    }
}
