import Foundation
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumSession

/// The Stackups page's Layer Stack editing (owner 2026-11-16): the selected `.stackup` in `StackupEditor` with a file backend.
extension ProjectTemplateViewModel {
    /// The editor of a row's file, one per file shown (the page's view and its bar's Add / Delete Layer share it): each committed
    /// field, added or deleted layer is one `StackupFile.edit` of it, then the tab reloads (row, summary). A rigid-flex file is read-only.
    public func stackupEditor(_ row: StackupRow) -> StackupFileEditor {
        let path = row.path
        if let shown = fileEditor, shown.path == path { return shown.editor }
        let editor = StackupFileEditor(stackRefusal: row.isFlex ? "Rigid-flex stackups (several substacks) are not editable." : nil,
                                       stack: { [weak self] in self?.stackupRows.first { $0.path == path }?.stack },
                                       select: { [weak self] in self?.stackupLayer = $0 }) { [weak self] edits in
            guard let self else { return "The template tab is closed" }
            return await editStackupFile(path, edits)
        }
        fileEditor = (path, editor)
        return editor
    }

    /// The Stackups page's Add Layer Above / Below, Delete Layer and Move Layer Up / Down for the Layers page's selected copper
    /// layer, as a board's Layer Stack cluster (`stack.addAbove`, ..., `stack.moveDown`): the sheet and the confirmation are the view's.
    func stackupLayerCommands(_ row: StackupRow) -> [EditorCommand] {
        guard let stack = row.stack else { return [] }
        let facts = StackupLayerFacts(stack: stack), editor = stackupEditor(row), readOnly = stackupBusy ? "Another edit is running" : editor.stackRefusal
        let onLayers: EditorCommand.Predicate = { $0?.shell?.stackPage == .layers }
        // Symmetry (DF-168): the file's symmetry lock, on refused while the stack is not symmetric.
        let symmetryRefusal = facts.symmetryRefusal(readOnly: readOnly)
        let symmetry = EditorCommand(CommandCatalog["stack.symmetry"]!, isAvailable: onLayers, isEnabled: { _ in symmetryRefusal == nil },
                                     isOn: { _ in stack.symmetricLock }, reason: { _ in symmetryRefusal }) { _ in
            Task { await editor.apply([.stackSymmetric(!stack.symmetricLock)], label: "Symmetry") }
        }
        guard let layer = stack.layers.first(where: { $0.id == stackupLayer }) else { return [symmetry] }
        func add(_ below: Bool) -> EditorCommand {
            let refusal = facts.addRefusal(layer, below: below, readOnly: readOnly)
            return EditorCommand(CommandCatalog[below ? "stack.addBelow" : "stack.addAbove"]!, isAvailable: onLayers, isEnabled: { _ in refusal == nil }, reason: { _ in refusal }) { _ in
                editor.addRequest = .init(layer: layer, below: below, title: "Add Layer \(below ? "Below" : "Above") \(facts.label(layer))",
                                          signal: facts.canAdd(plane: false), plane: facts.canAdd(plane: true))
            }
        }
        let refusal = facts.deleteRefusal(layer, readOnly: readOnly)
        let delete = EditorCommand(CommandCatalog["stack.deleteLayer"]!, isAvailable: onLayers, isEnabled: { _ in refusal == nil }, reason: { _ in refusal }) { _ in
            let dielectric = facts.dielectricBelow(layer).map { " and \($0.name) below it" } ?? ""
            editor.deleteRequest = .init(layer: StackupLayerFacts.Identity(layer), message: "Delete \(facts.label(layer))\(dielectric)? The file is written at once.")
        }
        // Move Layer Up / Down: one write; the selection follows the layer.
        func move(_ up: Bool) -> EditorCommand {
            let refusal = facts.moveRefusal(layer, up: up, readOnly: readOnly)
            return EditorCommand(CommandCatalog[up ? "stack.moveUp" : "stack.moveDown"]!, isAvailable: onLayers, isEnabled: { _ in refusal == nil }, reason: { _ in refusal }) { _ in
                Task { await editor.moveLayer(layer, up: up) }
            }
        }
        return [add(false), add(true), delete, move(true), move(false), symmetry]
    }

    /// The Stackups page's Add Profile and Remove Profile on the Impedances page, as a board's (`stack.addProfile`,
    /// `stack.removeProfile`): the sheet and the confirmation are the view's; one write each.
    func stackupProfileCommands(_ row: StackupRow) -> [EditorCommand] {
        guard let stack = row.stack else { return [] }
        let editor = stackupEditor(row), busy = stackupBusy ? "Another edit is running" : nil
        let onImpedances: EditorCommand.Predicate = { $0?.shell?.stackPage == .impedances }
        let profile = stack.impedanceProfiles.isEmpty ? nil : min(stackupProfile ?? 0, stack.impedanceProfiles.count - 1)
        let addRefusal = editor.addProfileRefusal(stack, readOnly: busy), removeRefusal = editor.removeProfileRefusal(stack, profile: profile, readOnly: busy)
        return [EditorCommand(CommandCatalog["stack.addProfile"]!, isAvailable: onImpedances, isEnabled: { _ in addRefusal == nil }, reason: { _ in addRefusal }) { _ in
                    editor.profileRequest = .add(UUID())
                },
                EditorCommand(CommandCatalog["stack.removeProfile"]!, isAvailable: onImpedances, isEnabled: { _ in removeRefusal == nil }, reason: { _ in removeRefusal }) { _ in
                    if let profile { editor.requestRemoveProfile(stack, profile: profile, undo: false) }
                }]
    }

    /// Writes `edits` to the stackup at `path` off the main actor while it leases the folder (closing the tab meanwhile cannot
    /// end the write), then reloads; nil, or the refusal (nothing written).
    func editStackupFile(_ path: String, _ edits: [PcbConstraintEdit]) async -> String? {
        guard !isClosed else { return "The template tab is closed" }
        guard !stackupBusy else { return "Another edit is running" }
        let url = url, lease = DocumentStore.Owner.make()
        scopes.share(covering: url.path, for: lease)
        defer { scopes.release(lease) }
        stackupBusy = true
        defer { stackupBusy = false }
        var refusal: String?
        do { _ = try await Task.detached { try await StackupFile.edit(url.appending(path: path), edits) }.value }
        catch { refusal = readableError(String(describing: error)) }
        await load()
        return refusal
    }
}
