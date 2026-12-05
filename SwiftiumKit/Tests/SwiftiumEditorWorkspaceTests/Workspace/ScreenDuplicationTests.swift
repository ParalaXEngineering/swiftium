import AltiumFormats
import Foundation
import SwiftiumEditor
import Testing
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import SwiftiumEditorWorkspace

// Editor-ux Rules: every fact once on screen.

/// The window and navigation title names the project, never the tab (the tab strip does); a free document its folder.
@MainActor @Test func theWindowTitleNamesTheProjectNotTheTab() async throws {
    let (folder, _) = try pcbProject(oneTrackBoard())
    defer { try? FileManager.default.removeItem(at: folder) }
    try LibraryFixture.pcb().write(to: folder.appending(path: "Lone.PcbLib"))
    let model = BoardViewModel()
    #expect(model.windowTitle == "Swiftium")
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    #expect(model.windowTitle == "P")
    let reference = try #require(model.projects.last?.references.first)
    model.open(try #require(DocumentTab(project: folder.appending(path: "P.PrjPcb"), reference: reference)))
    #expect(model.selectedTab?.name == "B.PcbDoc" && model.windowTitle == "P")
    await model.openDocument(folder.appending(path: "Lone.PcbLib"))
    #expect(model.selectedTab?.name == "Lone.PcbLib" && model.windowTitle == folder.lastPathComponent)
}

/// A lone library and a project without schematics have no Nets section.
@MainActor @Test func theNetsSectionNeedsASchematic() async throws {
    let (folder, _) = try pcbProject(oneTrackBoard())
    defer { try? FileManager.default.removeItem(at: folder) }
    try LibraryFixture.schematic().write(to: folder.appending(path: "Lone.SchLib"))
    let model = BoardViewModel()
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    #expect(model.projects.last?.showsNets == false)
    await model.openDocument(folder.appending(path: "Lone.SchLib"))
    #expect(model.projects.last?.isDocument == true && model.projects.last?.showsNets == false)
}

/// A port keeps human-readable facts once; compact presentation omits source keys.
@MainActor @Test func aPortShowsItsFormattedAndRawFactsOnce() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=18|LOCATION.X=100|LOCATION.Y=100|NAME=TX|IOTYPE=1|WIDTH=50|STYLE=1|ALIGNMENT=2|ORIENTATION=1
    """
    let sheet = try SchematicDocument(data: Data(input.utf8)).schematic
    let port = try #require(sheet.nodes.ids.first { sheet.nodes[$0]?.record == .port })
    let full = try #require(ObjectInfo.schematic(port, in: sheet, sheetName: "A.SchDoc", locale: Locale(identifier: "en_US_POSIX")))
    #expect(full.properties.contains { $0.name == "Style" && $0.value == "Left" })
    let info = SelectionBarFacts.shown(LibraryProperties.compact(full),
                                  onScreen: ["A.SchDoc"])
    #expect(info.title == "TX" && info.subtitle == "Output")
    #expect(info.properties.map(\.name) == ["Width", "Height"])
    #expect(info.parameters.isEmpty)
    #expect(Set(full.properties.map(\.name)).count == full.properties.count)
    #expect(!full.properties.contains { ["ALIGNMENT", "STYLE", "NAME", "IOTYPE"].contains($0.name) })
}
