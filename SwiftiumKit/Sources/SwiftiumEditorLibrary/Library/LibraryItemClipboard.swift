import Observation
import SwiftiumSession
import SwiftiumModel

@MainActor @Observable private final class LibraryItemClipboard {
    static let shared = LibraryItemClipboard()
    var value: LibraryItemCopy?
    var pending: Task<LibraryItemCopy,any Error>?
    var pendingKind: EditableLibrary.Kind?
    var generation = 0
}

extension LibraryViewer {
    public var canPasteLibraryItem: Bool {
        let clipboard = LibraryItemClipboard.shared
        return canEdit && (clipboard.pendingKind ?? clipboard.value?.libraryKind) == editState?.library.kind
    }

    public func copyLibraryItem() async {
        guard let session,let selectedItem else { return }
        let clipboard = LibraryItemClipboard.shared
        clipboard.generation += 1
        let generation = clipboard.generation, task = Task { try await session.copyItem(selectedItem) }
        clipboard.pending = task; clipboard.pendingKind = editState?.library.kind
        defer { if clipboard.generation == generation { clipboard.pending = nil; clipboard.pendingKind = nil } }
        do { let value = try await task.value; if clipboard.generation == generation { clipboard.value = value } }
        catch { self.error = String(describing:error) }
    }

    public func pasteLibraryItem() async {
        guard let session,let state = editState,canPasteLibraryItem else { return }
        do {
            let clipboard = LibraryItemClipboard.shared
            let copy: LibraryItemCopy
            if let pending = clipboard.pending { copy = try await pending.value }
            else if let value = clipboard.value { copy = value }
            else { return }
            let value = try await session.copiedItemDraft(copy)
            if await perform([.add(value)],base:state.version,label:"Paste library item") { selectedItem = editState?.library.order.last }
        } catch { self.error = String(describing:error) }
    }

    public func duplicateLibraryItem() async {
        guard let session,let state = editState,let selectedItem,canEdit else { return }
        do {
            let copy = try await session.copyItem(selectedItem)
            let value = try await session.copiedItemDraft(copy)
            if await perform([.add(value)],base:state.version,label:"Duplicate library item") { self.selectedItem = editState?.library.order.last }
        } catch { self.error = String(describing:error) }
    }
}
