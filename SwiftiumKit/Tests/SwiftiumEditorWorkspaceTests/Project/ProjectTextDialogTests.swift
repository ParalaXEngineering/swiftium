import CoreGraphics
import SwiftiumEditorWorkspace
import Foundation
import SwiftiumEditor
import Testing
import SwiftUI
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import SwiftiumEditorPCB
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorSchematic

@MainActor private func projectTextReady(_ done: () -> Bool) async -> Bool {
    for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(25)) }
    return done()
}

@MainActor @Suite struct ProjectTextDialogTests {
    @Test func selectionBarPropertiesEditsSheetSymbol() async throws {
        let (folder, model) = try await fixture(childSymbol: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tab = try #require(model.selectedTab), viewer = try #require(model.viewers[tab])
        // Q13: the bar's cluster has the sheet symbol's Properties and Open Sheet.
        let sheet = try #require(viewer.schematic), context = CommandContext(model: model)
        #expect(!EditorCommand.cluster(context).contains { $0.id == "properties" })
        let symbol = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .sheetSymbol })
        viewer.select(symbol)
        #expect(EditorCommand.cluster(context).map(\.id) == ["find-similar", "properties", "openSheet", "rotate", "delete"])
        try #require(EditorCommand.cluster(context).first { $0.id == "properties" }).run(context)
        #expect(viewer.draft?.object == .node(symbol))
        #expect(model.selectedTab == tab && model.tabs.count == 1)
        viewer.escape()
        try #require(EditorCommand.cluster(context).first { $0.id == "openSheet" }).run(context)
        #expect(model.selectedTab?.file == "B.SchDoc")
        #expect(await model.closeAll())
    }

    @Test func openingSheetSymbolOpensItsChildTab() async throws {
        let (folder, model) = try await fixture(childSymbol: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let tab = try #require(model.selectedTab), viewer = try #require(model.viewers[tab])
        let sheet = try #require(viewer.schematic)
        let symbol = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .sheetSymbol })
        viewer.select(symbol); viewer.controls.onOpen?()
        #expect(model.selectedTab?.file == "B.SchDoc")
        #expect(model.tabs.count == 2)
        model.open(tab)
        let part = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .component })
        viewer.select(part); viewer.controls.onOpen?()
        #expect(model.selectedTab == tab && viewer.draft != nil)
        viewer.escape()
        #expect(await model.closeAll())
    }


    @Test func parameterManagerIsAbsentFromCommandsAndSheetCluster() async throws {
        let (folder, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(!EditorCommand.all.contains { $0.id == "parameter-manager" })
        #expect(EditorCommand.cluster(CommandContext(model: model)).map(\.id) == ["sheetProperties", "annotate"])
        #expect(await model.closeAll())
    }

    @Test func textDialogsRefuseStalePreviewAndActiveSheetDraft() async throws {
        let (folder, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = try #require(model.projects.first), tab = try #require(model.selectedTab), viewer = try #require(model.viewers[tab])
        model.findInProject(replacing: true)
        let dialog = try #require(model.projectFind)
        dialog.text = "Signal"; dialog.replacement = "Ready"; await dialog.refresh()
        viewer.tool = .wire; model.applyProjectFind(dialog)
        #expect(await projectTextReady { dialog.message?.contains("Finish the sheet tool") == true })
        viewer.tool = .select
        let editor = try await project.session.sheetEditor(at: tab.path), version = await editor.current
        let id = try #require(version.document.schematic.nodes.ids.first { version.document.schematic.nodes[$0]?.record == .label })
        var node = version.document.schematic.nodes[id]!; node.content = .text("Changed")
        _ = try await editor.apply([.replace(id, node)], base: version.token)
        model.applyProjectFind(dialog)
        #expect(await projectTextReady { dialog.message?.contains("Sheets changed") == true })
        #expect(!dialog.canApply)
        model.projectFind = nil; _ = try await editor.undo()
        #expect(await model.closeAll())
    }


    @Test func findMenuScopesSelectsAndRevealsAndReplaceUndoes() async throws {
        let (folder, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let context = CommandContext(model: model), project = try #require(model.projects.first)
        let find = try #require(EditorCommand.all.first { $0.id == "project-find" })
        let replace = try #require(EditorCommand.all.first { $0.id == "project-replace" })
        #expect(find.section == .edit && find.info.shortcut?.key == "f")
        #expect(replace.section == .edit && replace.info.shortcut?.modifiers == [.command, .shift])
        #expect(find.isEnabled(context) && replace.isEnabled(context))
        find.run(context)
        let search = try #require(model.projectFind)
        search.text = "Signal"; search.kinds = [.text]; await search.refresh()
        #expect(search.matches.count == 2)
        search.currentSheet = true
        #expect(search.matches.isEmpty)
        await search.refresh(); #expect(search.matches.count == 1)
        search.currentSheet = false; await search.refresh()
        let match = try #require(search.matches.last)
        model.reveal(match, in: project.url); model.projectFind = nil
        #expect(model.selectedTab?.path == match.path)
        #expect(await projectTextReady { model.viewers[model.selectedTab!]?.selection.contains(match.id) == true })
        replace.run(context)
        let dialog = try #require(model.projectFind)
        dialog.text = "Signal"; dialog.replacement = "Ready"; dialog.kinds = [.text]; await dialog.refresh()
        #expect(dialog.canApply && dialog.plan?.changes.count == 2)
        for url in project.session.sheets { #expect(try await project.session.sheetEditor(at: url.path).state().undoCount == 0) }
        model.applyProjectFind(dialog)
        #expect(await projectTextReady { dialog.message?.contains("Replacement applied") == true })
        #expect(try await project.session.find(.init(text: "Ready")).count == 2)
        model.projectFind = nil
        for url in project.session.sheets {
            let editor = try await project.session.sheetEditor(at: url.path)
            #expect(await editor.state().undoCount == 1); _ = try await editor.undo()
        }
        #expect(await model.closeAll())
    }

    private func fixture(revealParameters: Bool = false, childSymbol: Bool = false) async throws -> (URL, BoardViewModel) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, designator) in [("A", "U1"), ("B", "U2")] {
            var records = ["|RECORD=31", "|RECORD=1|UNIQUEID=PART000\(name)|LIBREFERENCE=Test|PARTCOUNT=2|CURRENTPARTID=1",
                "|RECORD=34|OWNERINDEX=1|TEXT=\(designator)", "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=Original", "|RECORD=4|TEXT=Signal"]
            if childSymbol && name == "A" {
                records += ["|RECORD=15|UNIQUEID=CHILDAAA|LOCATION.X=100|LOCATION.Y=100|XSIZE=200|YSIZE=200",
                    "|RECORD=32|OWNERINDEX=5|TEXT=Child", "|RECORD=33|OWNERINDEX=5|TEXT=B.SchDoc"]
            }
            if revealParameters {
                records += ["|RECORD=14|OWNERINDEX=1|OWNERPARTID=1|LOCATION.X=100|LOCATION.Y=100|CORNER.X=120|CORNER.Y=120",
                    "|RECORD=41|OWNERINDEX=1|NAME=Hidden|TEXT=Hidden|ISHIDDEN=T",
                    "|RECORD=2|OWNERINDEX=1|OWNERPARTID=1|LOCATION.X=100|LOCATION.Y=110|PINLENGTH=10|DESIGNATOR=1",
                    "|RECORD=41|OWNERINDEX=7|NAME=PinHidden|TEXT=PinHidden|ISHIDDEN=T"]
            }
            try schematicFixture(records)
                .write(to: folder.appending(path: name + ".SchDoc"))
        }
        let url = folder.appending(path: "P.PrjPcb")
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n".utf8).write(to: url)
        let model = BoardViewModel(); await model.openProject(url)
        let project = try #require(model.projects.first)
        model.open(try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first))
        #expect(await projectTextReady { model.viewers[model.selectedTab!]?.scene != nil })
        return (folder, model)
    }
}
