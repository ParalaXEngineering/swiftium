import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditorLibrary
import SwiftiumEditorSchematic

extension BoardViewModel {
    public func refreshSharedProject(_ project: URL, editor: ProjectParameterEditingSession) async {
        while !Task.isCancelled {
            guard projects.contains(where: { $0.url == project }) else { return }
            if isLoading || preparingClose {
                do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
                continue
            }
            let previous = projects.first(where: { $0.url == project })?.session
            let state = await editor.state()
            await beforeProjectRefresh?()
            let matches = if let previous { await editor.matchesProject(previous) } else { false }
            let current = await editor.isCurrentProjectVersion(state.version)
            if isLoading || preparingClose { continue }
            guard !Task.isCancelled, projectParameterEditors[project] === editor else { return }
            guard projects.first(where: { $0.url == project })?.session === previous else { continue }
            guard current else { return }
            variantHistory[project] = .init(dirty: state.dirty, undoCount: state.undoCount, redoCount: state.redoCount)
            guard acceptsDocumentActions, let old = projects.first(where: { $0.url == project }),
                  !matches else { return }
            let affected = tabs.filter { $0.project == project }
            // A variant-only publication leaves the sheets alone: an open part Properties modal follows it (Q10).
            let variantsOnly = old.session.changesOnlyVariants(state.document)
            if affected.contains(where: { viewers[$0].map { $0.draft != nil && !variantsOnly || $0.editingSheet || $0.isMutating || $0.reserved } ?? false }) ||
                affected.contains(where: { libraryViewers[$0].map { $0.draft != nil || $0.componentDraft != nil || $0.footprintDraft != nil || $0.isMutating || $0.reservedClose } ?? false }) {
                do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
                continue
            }
            isLoading = true
            await changeProjectWhileLoading(project, updating: {
                try await ProjectSession.open(project, document: state.document, store: old.session.store)
            }, keepingDrafts: variantsOnly)
            isLoading = false
            if error != nil { return }
            // A second publication can arrive while the replacement is opening.
        }
    }
    public func askProjectClose(_ url: URL) async -> CatalogCloseCoordinator.Decision {
        closePrompt?.finish(.cancel)
        return await withCheckedContinuation { closePrompt = CatalogClosePrompt(name: url.lastPathComponent, continuation: $0) }
    }
    public var variantProject: URL? {
        guard let tab = selectedTab, tab.kind == .variants else { return nil }
        return tab.project
    }
    public func refreshVariantHistory(_ project: URL) async {
        guard let editor = await projectParameterEditor(for: project) else { return }
        let state = await editor.state()
        variantHistory[project] = .init(dirty: state.dirty, undoCount: state.undoCount, redoCount: state.redoCount)
    }
    @discardableResult public func editVariant(_ edit: VariantEdit?, project: URL, history: Bool? = nil, base: VersionToken? = nil) async -> Bool {
        guard !isLoading, acceptsDocumentActions, let old = projects.first(where: { $0.url == project }),
              let editor = await projectParameterEditor(for: project) else { return false }
        isLoading = true; error = nil
        defer { isLoading = false }
        await changeProjectWhileLoading(project, updating: {
            if let history { if history { _ = try await editor.redo() } else { _ = try await editor.undo() } }
            else if let edit {
                let token = await editor.current.token
                _ = try await editor.editVariant(edit, base: base ?? token, project: old.session)
            }
            return try await ProjectSession.open(project, document: await editor.current.document, store: old.session.store)
        }, keepingDrafts: true)
        await refreshVariantHistory(project)
        return error == nil
    }
    @discardableResult public func saveVariants(_ project: URL) async -> Bool {
        guard !isLoading, let editor = await projectParameterEditor(for: project) else { return false }
        do { try await editor.save(); await refreshVariantHistory(project); return true }
        catch { self.error = "Cannot save variants: \(error)"; interruptedSave.offer(error); return false }
    }
    /// `done`: the edit's outcome (false when it failed or was refused), for a caller showing its own errors.
    public func chooseAlternate(project: URL, variant: String, component: VariantMatrix.Component, done: @escaping (Bool) -> Void = { _ in }) {
        guard acceptsDocumentActions, !isLoading, partPicker == nil, let tab = selectedTab else { return }
        let picker = PartPicker(tab: tab, scopes: projectScopes, store: store)
        picker.choose = { [weak self] part in
            guard let self else { return }
            do {
                let alternate = try VariantAlternate(part)
                Task { done(await self.editVariant(.alternate(variant, designator: component.reference, path: component.uniqueID, part: alternate), project: project)) }
            } catch { self.error = "Cannot choose alternate: \(error)"; done(false) }
        }
        partPicker = picker
    }
    /// Sheet copies resolve through their exact compiled component; ambiguous repeated sheets open the manager for selection.
    public func selectedVariantComponent() -> VariantMatrix.Component? {
        guard let tab = selectedTab, let viewer = viewers[tab], viewer.selectedParts.count == 1,
              let project = projects.first(where: { $0.url == tab.project }), let compiled = project.compiled,
              let matrix = project.variantMatrix else { return nil }
        let parts = compiled.components.filter { $0.id == viewer.selectedParts[0] && (viewer.instance == nil || $0.instance == viewer.instance) }
        guard parts.count == 1 else { return nil }
        return matrix.components.first { $0.uniqueID == parts[0].uniqueIDPath }
    }
}

extension BoardViewModel {
    /// Q10: the part Properties modal's Variants tab data: the selected part's project row, when its project has variants.
    /// A variant operation's failure for a modal to show itself, taken from the window's error (which shows behind it);
    /// nil when it succeeded.
    public func takeVariantFailure(_ succeeded: Bool) -> String? {
        guard !succeeded else { return nil }
        defer { error = nil }
        return error ?? "The variant change was not applied. Try again."
    }
    public func partVariants() -> (project: URL, matrix: VariantMatrix, component: VariantMatrix.Component)? {
        guard let tab = selectedTab, let project = projects.first(where: { $0.url == tab.project && $0.isBoardProject }),
              let matrix = project.variantMatrix, !matrix.variants.isEmpty, let component = selectedVariantComponent() else { return nil }
        return (tab.project, matrix, component)
    }
}
