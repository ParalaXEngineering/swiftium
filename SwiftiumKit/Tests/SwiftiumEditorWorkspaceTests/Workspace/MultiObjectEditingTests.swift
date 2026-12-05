import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumTestSupport
import Testing
import SwiftiumEditorSchematic
import SwiftiumEditorWorkspace

@MainActor @Suite struct MultiObjectEditingTests {
    private func ready(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<400 where !condition() { try? await Task.sleep(for: .milliseconds(25)) }
        return condition()
    }
    @Test func labelsOnDifferentCompiledNetsShowMixedThroughDraftRefresh() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Nets.SchDoc")
        try schematicFixture(["|RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial",
            "|RECORD=27|LOCATIONCOUNT=2|X1=100|Y1=100|X2=200|Y2=100",
            "|RECORD=25|TEXT=A|LOCATION.X=100|LOCATION.Y=100|FONTID=1",
            "|RECORD=27|LOCATIONCOUNT=2|X1=300|Y1=100|X2=400|Y2=100",
            "|RECORD=25|TEXT=B|LOCATION.X=300|LOCATION.Y=100|FONTID=1"]).write(to: file)
        let model = BoardViewModel(); await model.openDocument(file)
        let viewer = try #require(model.selectedTab.flatMap { model.viewers[$0] })
        #expect(await ready { viewer.canEdit && viewer.isCurrent && viewer.netStyle.compiled != nil })
        let sheet = try #require(viewer.document)
        let ids = sheet.drawingOrder.filter { sheet.nodes[$0]?.record == .netLabel }
        var nets = Set<String>()
        for id in ids {
            viewer.select(id)
            nets.insert(try #require(viewer.selectionInfo?.properties.first { $0.name == "Net" }?.value))
        }
        #expect(nets == ["A", "B"])
        viewer.applyFindSimilar(Set(ids), select: true, clear: true, zoom: false, mask: false)
        viewer.beginProperties()
        let draft = try #require(viewer.draft)
        let net = try #require(draft.properties.first { $0.key == "Net" })
        #expect(net.mixed && !net.editable && draft.fields["Net"] == "")
        #expect(try draft.sheetCommands().isEmpty)
        draft.editFont("Font", component: "size", text: "18")
        #expect(draft.error == nil && draft.fontValues("Font").allSatisfy { $0.size == 18 })
        #expect(draft.properties.first { $0.key == "Net" }?.mixed == true)
        viewer.cancelEditing()
        #expect(viewer.undoCount == 0)
        #expect(await model.closeAll())
    }

    @Test func mixedTextReturnedToMixedValueIsNotAnEditAndKeepsEveryLabel() throws {
        let sheet = try SchematicDocument(data: schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=A|LOCATION.X=100", "|RECORD=25|TEXT=B|LOCATION.X=200"])).schematic
        let ids = Array(sheet.drawingOrder.dropFirst())
        let draft = LibraryPrimitiveDraft(base: .init(1), item: nil, objects: ids.map(LibraryObjectID.node), values: try ids.map { try SheetInteraction.propertyObject($0, in: sheet) }, sheet: sheet, unit: .mil, context: .init(unit: .mil))
        #expect(draft.properties.first { $0.key == "Text" }?.mixed == true && draft.fields["Text"] == "")
        draft.edit("Text", "x")
        #expect(try draft.sheetCommands().count == 2)
        draft.edit("Text", "")
        #expect(try draft.sheetCommands().isEmpty)
        draft.refresh()
        #expect(draft.error == nil && draft.properties.first { $0.key == "Text" }?.mixed == true)
        #expect(try draft.sheetCommands().isEmpty)
    }

    @Test func mixedTextClearedAfterRefreshRestoresEachOriginal() throws {
        let sheet = try SchematicDocument(data: schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=A|LOCATION.X=100", "|RECORD=25|TEXT=B|LOCATION.X=200"])).schematic
        let ids = Array(sheet.drawingOrder.dropFirst())
        let draft = LibraryPrimitiveDraft(base: .init(1), item: nil, objects: ids.map(LibraryObjectID.node), values: try ids.map { try SheetInteraction.propertyObject($0, in: sheet) }, sheet: sheet, unit: .mil, context: .init(unit: .mil))
        draft.edit("Text", "x")
        draft.refresh()
        #expect(draft.properties.first { $0.key == "Text" }?.mixed == false)
        draft.edit("Text", "")
        #expect(draft.error == nil && draft.properties.first { $0.key == "Text" }?.mixed == true)
        #expect(try draft.sheetCommands().isEmpty)
    }

    @Test func mixedTextClearedAfterRefreshRebuildsPreviewAndKeepsInvalidPendingOfAnotherField() throws {
        let sheet = try SchematicDocument(data: schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=A|LOCATION.X=100", "|RECORD=25|TEXT=B|LOCATION.X=200"])).schematic
        let ids = Array(sheet.drawingOrder.dropFirst())
        let draft = LibraryPrimitiveDraft(base: .init(1), item: nil, objects: ids.map(LibraryObjectID.node), values: try ids.map { try SheetInteraction.propertyObject($0, in: sheet) }, sheet: sheet, unit: .mil, context: .init(unit: .mil))
        draft.edit("Text", "x")
        draft.refresh()
        var last: [String] = []
        draft.onEdit = { last = draft.values("Text") }
        draft.edit("Y", "not a number")
        draft.edit("Text", "")
        #expect(draft.error == nil && last == ["A", "B"] && draft.values("Text") == ["A", "B"])
        #expect(draft.fields["Y"] == "not a number")
        #expect(throws: (any Error).self) { try draft.sheetCommands() }
    }

    @Test func mixedTextClearedAfterRefreshKeepsPendingEditOfAnotherField() throws {
        let sheet = try SchematicDocument(data: schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=A|LOCATION.X=100", "|RECORD=25|TEXT=B|LOCATION.X=200"])).schematic
        let ids = Array(sheet.drawingOrder.dropFirst())
        let draft = LibraryPrimitiveDraft(base: .init(1), item: nil, objects: ids.map(LibraryObjectID.node), values: try ids.map { try SheetInteraction.propertyObject($0, in: sheet) }, sheet: sheet, unit: .mil, context: .init(unit: .mil))
        let before = draft.values("Y")
        draft.edit("Text", "x")
        draft.refresh()
        draft.edit("Y", "500")
        draft.edit("Text", "")
        #expect(draft.error == nil && draft.values("Text") == ["A", "B"])
        let after = draft.values("Y")
        #expect(Set(after).count == 1 && after != before)
    }

    @Test func wiresOnlyFilterRestrictsRectanglePickAndSelectAllAndPersistsPerEditor() async throws {
        let settings = TestSettings()
        await EditorSettings.$testStore.withValue(settings) {
            await checkWireFilter(settings.defaults)
        }
    }

    private func checkWireFilter(_ defaults: UserDefaults) async {
        do {
            let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = folder.appending(path: "S.SchDoc")
            try schematicFixture(["|RECORD=31", "|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=0|X2=100|Y2=0", "|RECORD=25|TEXT=A|LOCATION.X=200|LOCATION.Y=100"])
                .write(to: file)
            let model = BoardViewModel(); await model.openDocument(file)
            let viewer = try #require(model.selectedTab.flatMap { model.viewers[$0] })
            #expect(await ready { viewer.scene != nil })
            let sheet = try #require(viewer.schematic), wire = sheet.drawingOrder[1]
            #expect(viewer.selectionKinds.contains("Net Label") && viewer.selectionKinds.contains("Wire"))
            viewer.selectionFilter.disabled = Set(viewer.selectionKinds.filter { $0 != "Wire" })
            viewer.controls.onRectangle?(SceneBounds(minX: -1_000_000, minY: -1_000_000, maxX: 40_000_000, maxY: 40_000_000), false, false)
            #expect(viewer.selection == [wire])
            viewer.selectAll(); #expect(viewer.selection == [wire])
            _ = viewer.controls.onPick?(.init(x: 20_000_000, y: 10_000_000), 1_000, false)
            #expect(viewer.selection.isEmpty)
            let restored = SheetViewer(tab: viewer.tab, defaults: defaults)
            #expect(restored.selectionFilter == viewer.selectionFilter)
            let otherTab = DocumentTab(project: viewer.tab.project, reference: .init(section: "Document1", path: "Other.SchDoc", kind: "schdoc", status: .found, candidates: [folder.appending(path: "Other.SchDoc").path], issue: nil))
            if let otherTab { #expect(SheetViewer(tab: otherTab, defaults: defaults).selectionFilter.disabled.isEmpty) }
            #expect(await model.closeAll())
        } catch { Issue.record(error) }
    }

    @Test(arguments: [true, false]) func librarySetDraftsAndKindFiltersUseExistingCommands(schematic: Bool) async throws {
        let settings = TestSettings()
        try await EditorSettings.$testStore.withValue(settings) {
            let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = folder.appending(path: schematic ? "L.SchLib" : "L.PcbLib")
            try (schematic ? LibraryFixture.schematic() : LibraryFixture.pcb(stackPads: true)).write(to: file)
            let model = BoardViewModel(); await model.openDocument(file)
            let viewer = try #require(model.selectedTab.flatMap { model.libraryViewers[$0] })
            await viewer.waitUntilLoaded()
            #expect(await ready { viewer.scene != nil && !viewer.isSceneLoading })
            let item = try #require(viewer.item)
            viewer.selectAll()
            let kind = schematic ? "Pin" : "Pad"
            viewer.selectionFilter.disabled = Set(viewer.selectionKinds.filter { $0 != kind })
            viewer.selectRectangle(.init(minX: -100_000_000, minY: -100_000_000, maxX: 100_000_000, maxY: 100_000_000), enclosing: false, extending: false)
            #expect(!viewer.selection.isEmpty && viewer.selection.allSatisfy { SelectionFilter.kind($0, in: item) == kind })
            viewer.selectionFilter.disabled = []
            if schematic {
                let sheet = try #require(item.schematic)
                viewer.selection = Set(sheet.drawingOrder.filter { id in
                    guard let node = sheet.nodes[id] else { return false }
                    return [.pin, .line].contains(node.record) && node.part == viewer.part && node.displayMode == viewer.displayMode
                }.map(LibraryObjectID.node))
            } else { viewer.selection = Set(item.board!.pads.ids.map(LibraryObjectID.pad)) }
            #expect(viewer.selection.count == 2)
            viewer.beginProperties()
            let draft = try #require(viewer.draft)
            #expect(draft.isMultiple)
            draft.fields[schematic ? "Color" : "Size X"] = schematic ? "#123456" : "70 mil"
            await viewer.applyDraft()
            #expect(await ready { viewer.draft == nil && viewer.editState?.undoCount == 1 && !viewer.isSceneLoading })
            #expect(viewer.selection.count == 2)
            await viewer.undo()
            #expect(await ready { viewer.editState?.undoCount == 0 && !viewer.isSceneLoading })
            #expect(await model.closeAll())
        }
    }
}
