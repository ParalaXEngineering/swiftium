import Foundation
import SwiftiumEditor
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import Testing

/// The Default Sheets page edits of a template tab.
@MainActor @Suite struct ProjectTemplateSheetsTests {
    private func fixture() async throws -> (root: URL, model: ProjectTemplateViewModel) {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), url = root.appending(path: "S.PrjTpl")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try ProjectTemplate.writeStarter(to: url)
        let model = ProjectTemplateViewModel(url: url, pickedURL: url, scopes: SecurityScopes())
        #expect(await model.load())
        return (root, model)
    }

    @Test func sheetEditsReloadAndRefusalsShowOnThePage() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.addSheet(name: "Power", kind: "block", size: nil, template: nil, content: nil)
        #expect(model.template?.schematic.sheets.map(\.name) == ["Top", "Power"] && model.sheetError == nil)
        await model.setSheetKind("Power", "cover")
        #expect(model.template?.schematic.sheets[1].kind == "cover")
        await model.addSheet(name: "power", kind: nil, size: nil, template: nil, content: nil)
        #expect(model.sheetError?.contains("already has a sheet") == true && model.template?.schematic.sheets.count == 2)
        await model.removeSheet("Top")
        #expect(model.sheetError != nil && model.template?.schematic.sheets.count == 2)
    }
}
