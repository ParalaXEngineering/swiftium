import Foundation
import Observation
import SwiftiumSession
import SwiftiumEditor

/// Choose a template (template-workflow plan S1), New Project's sheet: the built-ins, the templates folder's templates and the
/// selection (the last-used template, else Swiftium Default). Row URLs are locators; `BoardViewModel.beginNewProject()` fills it.
@MainActor @Observable public final class TemplateChooser: Identifiable {
    public enum Folder: Equatable, Sendable { case none, found(URL), missing(String) }
    public var builtIns: [ProjectTemplateCatalog.Row] = []
    /// The templates folder's templates, plus the last-used template when it loads from elsewhere.
    public var mine: [ProjectTemplateCatalog.Row] = []
    public var folder: Folder = .none
    public var folderURL: URL? { if case .found(let url) = folder { url } else { nil } }
    /// The last-used template as its bookmark resolved (the grant Create Project opens it with).
    public var lastUsed: URL?
    public var selection: URL?
    public var busy = false
    public var error: String?
    public init() {}
    public var selected: ProjectTemplateCatalog.Row? { (builtIns + mine).first { $0.url == selection } }
    public func isLastUsed(_ row: ProjectTemplateCatalog.Row) -> Bool { lastUsed.map { DocumentStore.locator($0.path) == row.url.path } == true }
    public var canCreate: Bool { !busy && selected?.template != nil }
}

extension BoardViewModel {
    /// New Project (plan 2.1): writes missing built-ins, lists them and the templates folder, preselects the last-used template
    /// (else Swiftium Default) and shows Choose a template. Called again (folder changed), it refreshes the open sheet.
    public func beginNewProject() async {
        let chooser = templateChooser ?? TemplateChooser()
        templateChooser = chooser; chooser.error = nil
        let folder: URL?
        do { folder = try EditorSettings.folder(forKey: EditorSettings.templatesFolderKey); chooser.folder = folder.map { .found($0) } ?? .none }
        catch { folder = nil; chooser.folder = .missing(EditorSettings.folderPath(forKey: EditorSettings.templatesFolderKey) ?? "") }
        chooser.lastUsed = EditorSettings.store.data(forKey: Self.templateBookmarkKey).flatMap { try? SecurityScopedAccess.platform.resolve($0, quiet: true).url }
        let pending = DocumentStore.Owner.make()
        defer { projectScopes.release(pending) }
        for url in [folder, chooser.lastUsed].compactMap({ $0 }) where startAccess(url) { projectScopes.hold(url, for: pending) }
        let builtIns = builtInTemplates, lastUsed = chooser.lastUsed
        let (builtInRows, mine, failure, folderGone) = await Task.detached { () -> ([ProjectTemplateCatalog.Row], [ProjectTemplateCatalog.Row], String?, Bool) in
            func located(_ row: ProjectTemplateCatalog.Row) -> ProjectTemplateCatalog.Row { var row = row; row.url = URL(filePath: DocumentStore.locator(row.url.path)); return row }
            var failure: String?
            do { try await ProjectTemplate.ensureBuiltIns(in: builtIns) } catch { failure = "Cannot write the built-in templates: \(error.localizedDescription)" }
            let builtInRows = ProjectTemplateCatalog.builtIns(in: builtIns).map(located)
            var mine: [ProjectTemplateCatalog.Row] = [], folderGone = false
            if let folder { do { mine = try ProjectTemplateCatalog.templates(in: folder).map(located) } catch { folderGone = true } }
            if let lastUsed {
                let last = located(ProjectTemplateCatalog.row(lastUsed))
                if last.template != nil, !(builtInRows + mine).contains(where: { $0.url == last.url }) { mine.append(last) }
            }
            return (builtInRows, mine, failure, folderGone)
        }.value
        guard templateChooser === chooser else { return }
        chooser.builtIns = builtInRows; chooser.mine = mine
        if folderGone, let folder { chooser.folder = .missing(folder.path) }
        chooser.error = failure
        let rows = builtInRows + mine
        if !rows.contains(where: { $0.url == chooser.selection && $0.template != nil }) {
            chooser.selection = (rows.first { chooser.isLastUsed($0) && $0.template != nil } ?? builtInRows.first { $0.builtIn == .swiftiumDefault })?.url
        }
    }

    /// S1's Choose Folder…, Change… and Locate…: the folder becomes the templates folder and the open sheet relists.
    public func setTemplatesFolder(_ folder: URL) async {
        do { try EditorSettings.setFolder(folder, forKey: EditorSettings.templatesFolderKey) }
        catch { templateChooser?.error = "Cannot remember the templates folder: \(error.localizedDescription)"; return }
        if templateChooser != nil { await beginNewProject() }
    }

    /// S1's Create Project: opens the selected template as its tab (leasing its grant and recording it as last used), then
    /// Create Project's dialog over it (`beginProjectCreation`). One that no longer loads stays in the sheet with its reason.
    public func createFromChooser() async {
        guard let chooser = templateChooser, chooser.canCreate, let row = chooser.selected else { return }
        chooser.busy = true; chooser.error = nil
        defer { chooser.busy = false }
        let tab = DocumentTab(template: row.url), wasOpen = templates[tab] != nil
        let pending = DocumentStore.Owner.make()
        defer { projectScopes.release(pending) }
        if case .found(let folder) = chooser.folder, startAccess(folder) { projectScopes.hold(folder, for: pending) }
        let picked = chooser.isLastUsed(row) ? chooser.lastUsed ?? row.url : row.url
        guard let shown = await openTemplate(picked), shown.template != nil else {
            chooser.error = templates[tab]?.error ?? "Cannot open \(row.name)."
            if !wasOpen, templates[tab] != nil { closeTab(tab) }
            return
        }
        shown.page = .home
        if templateChooser === chooser { templateChooser = nil }
        beginProjectCreation()
        projectCreation?.closesTemplate = !wasOpen
    }

    /// Create Project's Cancel, or Change… (then `beginNewProject()`): a template tab the chooser opened closes again.
    public func endProjectCreation() {
        guard let creation = projectCreation else { return }
        projectCreation = nil
        if creation.closesTemplate, let open = templates.first(where: { $0.value.url == creation.folder }), !open.value.hasUnsavedWork { closeTab(open.key) }
    }

    /// New Template (plan S2): copies a built-in into `folder` as `<name>.PrjTpl` and opens it on Home; with `remember` the
    /// folder becomes the templates folder. Returns why it refused, nil once created.
    public func newTemplate(name: String, from builtIn: ProjectTemplate.BuiltIn, in folder: URL, remember: Bool = true) async -> String? {
        if let issue = Self.templateNameIssue(name, in: folder) { return issue }
        let destination = folder.appending(path: name.trimmingCharacters(in: .whitespaces) + ".PrjTpl"), builtIns = builtInTemplates
        let pending = DocumentStore.Owner.make()
        defer { projectScopes.release(pending) }
        if startAccess(folder) { projectScopes.hold(folder, for: pending, writable: true) }
        do {
            try await Task.detached {
                try await ProjectTemplate.ensureBuiltIns(in: builtIns)
                try ProjectTemplate.duplicate(from: builtIns.appending(path: builtIn.folderName), to: destination)
            }.value
        } catch { return "Cannot create the template: \(error.localizedDescription)" }
        if remember { try? EditorSettings.setFolder(folder, forKey: EditorSettings.templatesFolderKey) }
        templateChooser = nil
        (await openTemplate(destination))?.page = .home
        return nil
    }

    /// Why `name` cannot be a new template in `folder` (empty, not a Windows-compatible file name, or taken there), nil when it can.
    public nonisolated static func templateNameIssue(_ name: String, in folder: URL) -> String? {
        let name = name.trimmingCharacters(in: .whitespaces)
        if name.isEmpty { return "Type a name." }
        do { try ProjectTemplate.checkName(name, "Template name") } catch { return "\(error)" }
        if FileManager.default.fileExists(atPath: folder.appending(path: name + ".PrjTpl").path) { return "\(name).PrjTpl already exists in this folder. Choose another name." }
        return nil
    }
}
