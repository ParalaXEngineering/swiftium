import Foundation
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession

public struct OutputJobCreationTarget: Hashable {
    public let project: URL
    public let owner: DocumentStore.Owner
}

extension BoardViewModel {
    public var outputJobCreationTarget: OutputJobCreationTarget? {
        guard let project = activeProject, project.isBoardProject else { return nil }
        return .init(project: project.url, owner: project.session.owner)
    }
    public func createOutputJob(in folder: URL, named name: String, for target: OutputJobCreationTarget) async {
        func liveTarget() -> Bool { acceptsDocumentActions && projects.contains { $0.url == target.project && $0.session.owner == target.owner && !$0.isDocument } }
        guard !isLoading, liveTarget(), !Task.isCancelled else { error = "The target project is no longer open."; return }
        let filename = name.lowercased().hasSuffix(".outjob") ? name : name + ".OutJob"
        guard OutputJobText.isValidWindowsComponent(filename) else { error = "Choose a Windows-compatible output job filename."; return }
        isLoading = true; defer { isLoading = false }
        error = nil
        let file = folder.appending(path: filename), pending = DocumentStore.Owner.make()
        defer { projectScopes.release(pending) }
        if startAccess(folder) { projectScopes.hold(folder, for: pending, writable: true) }
        var created = false
        do {
            await beforeOpening?(file)
            guard liveTarget(), !Task.isCancelled else { throw CommandError.refused(reason: "The target project closed or creation was cancelled") }
            let names = projects.first { $0.url == target.project }?.session.variantNames
            _ = try await OutputJobFile.create(at: file, variantNames: names, store: store)
            created = true
            Self.saveBookmark(folder, for: file)
            guard liveTarget(), !Task.isCancelled else { throw CommandError.refused(reason: "The target project closed or creation was cancelled before attachment") }
            await changeProjectWhileLoading(target.project, adding: file)
            if let error { throw CommandError.refused(reason: error) }
            guard acceptsDocumentActions, let project = projects.first(where: { $0.url == target.project && !$0.isDocument }),
                  let reference = project.references.first(where: { $0.candidates.contains { DocumentStore.locator($0) == DocumentStore.locator(file.path) } }),
                  let tab = DocumentTab(project: project.url, reference: reference) else { throw CommandError.refused(reason: "The project closed before its new output job could be opened") }
            open(tab)
            outputs[tab]?.grantSettingsURL(folder)
        } catch {
            self.error = created ? "Created \(file.path), but could not finish attaching/opening it. The new file was kept: \(error)" : "Cannot create output job: \(error)"
        }
    }
}
