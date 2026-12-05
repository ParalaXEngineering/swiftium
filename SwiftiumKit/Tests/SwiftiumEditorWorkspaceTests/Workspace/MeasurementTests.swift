import Foundation
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorSchematic
import SwiftiumEditorWorkspace

@MainActor @Suite struct MeasurementTests {
    private func library(_ schematic: Bool = false) async throws -> (BoardViewModel, LibraryViewer, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: schematic ? "Measure.SchLib" : "Measure.PcbLib")
        try (schematic ? LibraryFixture.schematic() : LibraryFixture.pcb(stackPads: true)).write(to: file)
        let model = BoardViewModel()
        await model.openFile(file)
        let tab = try #require(model.selectedTab), viewer = try #require(model.libraryViewers[tab])
        await viewer.waitUntilLoaded()
        try await ready(viewer)
        return (model, viewer, folder)
    }
    private func ready(_ viewer: LibraryViewer) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while viewer.isSceneLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!viewer.isSceneLoading && viewer.scene != nil)
    }
    @Test func alignmentAndMeasurementLettersReachRegistryCommands() {
        let commands = EditorCommand.all
        var letters = LetterSequence()
        for (mode, letter) in zip(SelectionArrangement.allCases, ["L", "R", "T", "B", "C", "D", "H", "V", "G"]) {
            #expect(letters.press("A", commands) { _ in true }.0 == .opened("Align"))
            #expect(letters.press(letter, commands) { _ in true }.0 == .ran("arrange." + mode.rawValue))
        }
        #expect(letters.press("R", commands) { _ in true }.0 == .opened("Reports"))
        #expect(letters.press("M", commands) { _ in true }.0 == .ran("measure"))
        #expect(commands.first { $0.id == "measure" }?.info.shortcut?.modifiers == .control)
    }
    @Test(.isolatedSettings) func measurementCancelsAcrossLibraryItemPartModeAndVersionChanges() async throws {
        for schematic in [false, true] {
            let (model, viewer, folder) = try await library(schematic)
            defer { try? FileManager.default.removeItem(at: folder) }
            let context = CommandContext(model: model), measure = try #require(EditorCommand.all.first { $0.id == "measure" })
            let original = try #require(viewer.selectedItem)
            await viewer.addItem(named: "Empty")
            let empty = try #require(viewer.selectedItem)
            viewer.selectedItem = original; try await ready(viewer)
            measure.run(context)
            #expect(viewer.controls.measurement.active && !viewer.controls.measurementAnchors.isEmpty)
            viewer.selectedItem = empty
            #expect(!viewer.controls.measurement.active)
            try await ready(viewer); measure.run(context)
            #expect(viewer.controls.measurement.active && viewer.controls.measurementAnchors.isEmpty)
            viewer.selectedItem = original; try await ready(viewer)
            if schematic {
                measure.run(context); viewer.part = 2
                #expect(!viewer.controls.measurement.active)
                try await ready(viewer); measure.run(context); viewer.displayMode = 1
                #expect(!viewer.controls.measurement.active)
                try await ready(viewer)
            }
            measure.run(context)
            await viewer.renameItem("Renamed")
            #expect(!viewer.controls.measurement.active)
            while viewer.canUndo { await viewer.undo() }
            #expect(await model.closeAll())
        }
    }

}

extension MeasurementTests {
    @Test(.isolatedSettings) func asciiSheetMeasureAndQShareSheetUnits() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Ascii.SchDoc")
        let bytes = Data("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=0|X2=100|Y2=0\n".utf8)
        try bytes.write(to: file)
        let model = BoardViewModel(store: DocumentStore())
        await model.openFile(file)
        let viewer = try #require(model.selectedTab.flatMap { model.viewers[$0] })
        let deadline = ContinuousClock.now + .seconds(10)
        while viewer.isLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!viewer.isEditable)
        viewer.unit = .mm
        let context = CommandContext(model: model)
        #expect(context.editor == nil)
        try #require(EditorCommand.all.first { $0.id == "measure" }).run(context)
        #expect(viewer.controls.measurement.active && viewer.controls.measurementUnit == .mm && viewer.unit == .mm)
        try #require(EditorCommand.all.first { $0.id == "units" }).run(context)
        #expect(viewer.controls.measurementUnit == .mil && viewer.unit == .mil)
        #expect(try Data(contentsOf: file) == bytes)
        #expect(await model.closeAll())
    }
}
