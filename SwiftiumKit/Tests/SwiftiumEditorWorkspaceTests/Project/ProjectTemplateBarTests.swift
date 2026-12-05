import Foundation
import SwiftiumEditor
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import Testing

/// A template tab's selection bar: each page's selected item as `ObjectInfo` and its cluster (`barCommands`).
@MainActor @Suite struct ProjectTemplateBarTests {
    private func fixture() async throws -> (root: URL, model: ProjectTemplateViewModel) {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString), url = root.appending(path: "S.PrjTpl")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try ProjectTemplate.writeStarter(to: url)
        let model = ProjectTemplateViewModel(url: url, pickedURL: url, scopes: SecurityScopes())
        #expect(await model.load())
        return (root, model)
    }

    @Test func sheetsBarNamesTheCreatedFileAndOffersTheSheetActions() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await model.addSheet(name: "Power", kind: nil, size: nil, template: nil, content: nil)
        await model.addSheet(name: "COVER", kind: "cover", size: nil, template: nil, content: nil)
        model.page = .sheets
        #expect(model.sheetFileNames == ["[0] Top", "[1] Power", "[A] COVER"])
        // The root: no Kind, no Remove; Move Up and Move Down disabled.
        let rootIDs = model.barCommands.map(\.id)
        #expect(model.selectionInfo?.title == "[0] Top" && !rootIDs.contains("template-sheet-kind") && !rootIDs.contains("template-sheet-remove"))
        #expect(model.barCommands.filter { $0.id.hasPrefix("template-sheet-move") }.allSatisfy { !$0.isEnabled(nil) })
        model.sheetSelection = 1
        let info = try #require(model.selectionInfo)
        #expect(info.kind == "Default sheet" && info.title == "[1] Power" && info.properties.first == .init("Created as", "[1] Power.SchDoc"))
        #expect(info.parameters.contains(.init("Sheets", "3")))
        let commands = model.barCommands
        #expect(commands.map(\.id) == ["template-sheet-rename", "template-sheet-kind", "template-sheet-size", "template-sheet-template",
                                       "template-sheet-content", "template-sheet-move-up", "template-sheet-move-down", "template-sheet-remove"])
        // Rename asks the page for its field; the Kind menu checks the sheet's kind.
        commands[0].run(nil)
        #expect(model.barRequest == .renameSheet(1))
        #expect(commands[1].items?.filter { $0.isOn?(nil) == true }.map(\.title) == ["None"])
    }

    @Test func outputsHasNoAction() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        model.page = .outputs
        #expect(model.barCommands.isEmpty)
    }

    @Test func nothingSelectedShowsThePageFactsNotNoSelection() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        model.page = .library
        #expect(model.libraryRows.isEmpty)
        let library = try #require(model.selectionInfo)
        #expect(library.kind == "Template page" && library.title == "Library" && library.subtitle == "0 links" && library.parameters.contains(.init("Links", "0")))
        model.page = .sheets
        model.sheetSelection = 99
        let sheets = try #require(model.selectionInfo)
        #expect(sheets.title == "Default Sheets" && sheets.parameters.contains { $0.name == "Sheets" })
        model.page = .sheetTemplate
        #expect(model.sheetTemplateReport != nil || model.selectionInfo?.subtitle == "No sheet template")
    }

    @Test func homeBarShowsTheTemplateAndItsUnits() async throws {
        let (root, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let info = try #require(model.selectionInfo)
        #expect(info.kind == "Project template" && info.title == model.name && info.properties.last == .init("Units", "mm"))
        let units = try #require(model.barCommands.first)
        #expect(units.id == "template-units" && units.items?.map { $0.isOn?(nil) } == [true, false])
    }
}
