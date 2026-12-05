import AltiumFormats
import SwiftiumEditor
import SwiftiumEditorLibrary
import Foundation
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumApp
import SwiftiumEditorWorkspace

@Suite @MainActor struct ProjectEditingTests {

}


extension ProjectEditingTests {
}

extension ProjectEditingTests {
}

extension ProjectEditingTests {
}

extension ProjectEditingTests {
    @Test func cancelCreationPickerLeavesNextCatalogAndProjectGrantPurpose() {
        let project = URL(filePath: "/Project/Design.PrjPcb")
        let catalog = DocumentTab(catalog: URL(filePath: "/Libraries/catalog.sqlite"), integrated: false)
        for kind in [nil, EditableLibrary.Kind.schematic, .pcb] {
            var picker = EditorFilePicker()
            picker.choosingFile = true
            picker.choosingSheetFolder = kind == nil
            picker.choosingLibraryKind = kind
            // SwiftUI dismisses presentation before success; only its cancellation callback clears purpose.
            picker.dismiss()
            #expect(picker.choosingSheetFolder == (kind == nil) && picker.choosingLibraryKind == kind)
            picker.cancel()
            #expect(!picker.choosingFile && !picker.choosingSheetFolder && picker.choosingLibraryKind == nil)
            picker.choosingFile = true
            picker.catalogAccessTarget = catalog; picker.importedCatalogTarget = catalog; picker.importedCatalogSaveFolder = true
            picker.dismiss()
            #expect(!picker.choosingSheetFolder && picker.choosingLibraryKind == nil && picker.projectSaveTarget == nil && picker.addingToProject == nil)
            #expect(picker.importedCatalogTarget == catalog && picker.importedCatalogSaveFolder)
            picker.cancel()
            #expect(picker.catalogAccessTarget == nil && picker.importedCatalogTarget == nil && !picker.importedCatalogSaveFolder)
            let model = BoardViewModel()
            model.accessTarget = project; model.choosingAccess = true
            picker.dismiss(); model.choosingAccess = false
            #expect(!picker.choosingSheetFolder && picker.choosingLibraryKind == nil && picker.importedCatalogTarget == nil)
            #expect(model.accessTarget == project)
        }
    }
}


extension ProjectEditingTests {

}
