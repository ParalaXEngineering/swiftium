import Foundation
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditorWorkspace

/// Pending purpose survives presentation dismissal until SwiftUI delivers completion or cancellation.
struct EditorFilePicker {
    var choosingFile = false
    var choosingSheetFolder = false
    /// A template tab whose Duplicate asks for the copy's parent folder.
    var duplicatingTemplate: DocumentTab?
    /// An IntLib tab whose Extract Sources asks for the new folder's parent.
    var extractingSources: DocumentTab?
    var creatingOutputJobFor: OutputJobCreationTarget?
    var choosingLibraryKind: EditableLibrary.Kind?
    var projectSaveTarget: URL?
    /// An Outputs tab asking for its project's output folder (Q8-ui).
    var outputFolderTarget: DocumentTab?
    var addingToProject: URL?
    var catalogAccessTarget: DocumentTab?
    var importedCatalogSaveFolder = false
    var importedCatalogTarget: DocumentTab?

    mutating func dismiss() { choosingFile = false }
    mutating func cancel() { self = EditorFilePicker() }
}
