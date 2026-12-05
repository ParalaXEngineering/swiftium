import Foundation
import SwiftiumDerived
import SwiftiumModel

/// What the Layer Stack view (`StackupEditor`) edits through: a board's `PcbConstraintsModel` (one transaction per field, undo)
/// or a standalone `.stackup` file's `StackupFileEditor` (one write per field).
@MainActor public protocol StackupEditing: AnyObject {
    /// Why the stack is read-only; nil when editable.
    var stackRefusal: String? { get }
    /// Read-only rows, by `ID` GUID.
    var layerRefusals: [String: String] { get }
    /// The last refusal or failure.
    var error: String? { get set }
    /// What the last successful edit left the user to know (an Add Layer that left impedance lines unsolved); the view's banner.
    var notice: String? { get set }
    var selectedVia: String? { get set }
    var viaGroups: [ViaGroup]? { get }
    var layerWork: String? { get }
    var addRequest: PcbConstraintsModel.AddLayerRequest? { get set }
    var deleteRequest: PcbConstraintsModel.DeleteLayerRequest? { get set }
    /// Add Profile's sheet or Remove Profile's confirmation (`StackupProfiles.swift`).
    var profileRequest: StackupProfileRequest? { get set }
    func confirmDelete(_ request: PcbConstraintsModel.DeleteLayerRequest) async -> Bool
    /// The Add Layer sheet's add: the new copper layer's row once it is shown, nil when refused (the reason in `error`).
    func addStackLayer(_ layer: PcbLayerStack.Layer, below: Bool, plane: Bool, name: String?) async -> PcbLayerStack.Layer.ID?
    func canCancelAddLayer(adding: Bool) -> Bool
    func requestVia(_ name: String)
    /// One committed field; false when refused (the reason in `error`), so the field shows the saved value again.
    @discardableResult func apply(_ edits: [PcbConstraintEdit], label: String) async -> Bool
}

extension PcbConstraintsModel: StackupEditing {
    public func addStackLayer(_ layer: PcbLayerStack.Layer, below: Bool, plane: Bool, name: String?) async -> PcbLayerStack.Layer.ID? {
        notice = nil
        let shown = (try? stackup?.get())?.stack
        guard let guid = await addLayer(layer, below: below, plane: plane, name: name) else { return nil }
        let added = (try? stackup?.get())?.stack.layers.first { $0.guid == guid }
        notice = added.flatMap { shown?.addLayerNotice(anchor: layer, below: below, newLayer: $0.name) }
        return added?.id
    }
}

/// A standalone `.stackup` file's Layer Stack editing (the template Stackups page): each committed field, added or deleted
/// layer is one write of the file through `write` (`StackupFile.edit` with the folder access it needs), in commit order; `stack`
/// is the file as last read, `select` moves the page's layer selection. No undo; a file has no via types.
@MainActor @Observable public final class StackupFileEditor: StackupEditing {
    public let stackRefusal: String?
    public var error: String?
    public var notice: String?
    public var selectedVia: String?
    public var addRequest: PcbConstraintsModel.AddLayerRequest?
    public var deleteRequest: PcbConstraintsModel.DeleteLayerRequest?
    public var profileRequest: StackupProfileRequest?
    public var layerRefusals: [String: String] { [:] }
    public var viaGroups: [ViaGroup]? { [] }
    public var layerWork: String? { nil }
    /// Writes the edits; nil, or the refusal.
    @ObservationIgnored private let write: @MainActor ([PcbConstraintEdit]) async -> String?
    @ObservationIgnored private var queue: Task<String?, Never>?
    @ObservationIgnored private let stack: @MainActor () -> PcbLayerStack?
    @ObservationIgnored private let select: @MainActor (PcbLayerStack.Layer.ID?) -> Void

    public init(stackRefusal: String?, stack: @escaping @MainActor () -> PcbLayerStack? = { nil }, select: @escaping @MainActor (PcbLayerStack.Layer.ID?) -> Void = { _ in },
                write: @escaping @MainActor ([PcbConstraintEdit]) async -> String?) {
        self.stackRefusal = stackRefusal; self.stack = stack; self.select = select; self.write = write
    }

    public func addStackLayer(_ layer: PcbLayerStack.Layer, below: Bool, plane: Bool, name: String?) async -> PcbLayerStack.Layer.ID? {
        guard let ref = PcbConstraintEdit.LayerRef(layer) else { error = "This layer has no saved identity to edit."; return nil }
        let before = Set(stack()?.layers.compactMap(\.guid) ?? [])
        notice = nil
        let shown = stack()
        guard await apply([.addLayer(of: ref, below: below, plane: plane, name: name)], label: "Add Layer") else { return nil }
        let added = stack()?.layers.first { $0.kind.isCopper && $0.guid.map { !before.contains($0) } == true }
        notice = added.flatMap { shown?.addLayerNotice(anchor: layer, below: below, newLayer: $0.name) }
        return added?.id
    }
    public func canCancelAddLayer(adding: Bool) -> Bool { !adding }
    /// Deletes the requested layer and the dielectric below it (one write); the selection falls to its surviving copper neighbour.
    public func confirmDelete(_ request: PcbConstraintsModel.DeleteLayerRequest) async -> Bool {
        guard let shown = stack(), let layer = shown.layers.first(where: request.layer.matches), let ref = PcbConstraintEdit.LayerRef(layer) else {
            error = "The layer is no longer in the stack."; return false
        }
        let kept = StackupLayerFacts(stack: shown).selection(of: layer.id)
        guard await apply([.removeLayer(ref)], label: "Delete Layer") else { return false }
        select(stack().flatMap { new in StackupLayerFacts(stack: new).carried(kept).flatMap { StackupLayerFacts(stack: new).row(of: $0) } })
        return true
    }
    /// Move Up / Move Down (one write); the selection follows the moved layer (rows are positions).
    public func moveLayer(_ layer: PcbLayerStack.Layer, up: Bool) async -> Bool {
        guard let ref = PcbConstraintEdit.LayerRef(layer) else { error = "This layer has no saved identity to edit."; return false }
        guard await apply([.moveLayer(ref, up: up)], label: up ? "Move Layer Up" : "Move Layer Down") else { return false }
        select(stack()?.layers.first { $0.guid == layer.guid }?.id)
        return true
    }

    @discardableResult public func apply(_ edits: [PcbConstraintEdit], label: String) async -> Bool {
        let previous = queue, write = write
        let task = Task { _ = await previous?.value; return await write(edits) }
        queue = task
        error = await task.value
        return error == nil
    }
    public func requestVia(_ name: String) {}
}
