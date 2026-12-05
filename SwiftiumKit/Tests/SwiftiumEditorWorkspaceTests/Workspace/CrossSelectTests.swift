import Foundation
import Observation
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorPCB
// Testable: the test clears a project's published snapshot to replay "picked before the compile", which no command does.
@testable import SwiftiumEditorWorkspace
import SwiftiumEditorSchematic

/// Writes the U1 project (A.SchDoc, B.SchDoc, P.PcbDoc, P.PrjPcb) into a new temporary folder.
func writeCrossSelectProject(bom: Bool = false) throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for (name, uid, part) in [("A", "U1AAAAAA", 1), ("B", "U1BBBBBB", 2)] {
        var records = ["|RECORD=31", "|RECORD=1|UNIQUEID=\(uid)|PARTCOUNT=3|CURRENTPARTID=\(part)|SOURCELIBRARYNAME=L.SchLib|DESIGNITEMID=DUAL", "|RECORD=34|OWNERINDEX=1|TEXT=U1"]
        if bom && name == "A" {
            records += ["|RECORD=1|UNIQUEID=R2AAAAAA|SOURCELIBRARYNAME=L.SchLib|DESIGNITEMID=R", "|RECORD=34|OWNERINDEX=3|TEXT=R2"]
        }
        let text = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=\(records.count - 1)\n" + records.joined(separator: "\n") + "\n"
        try Data(text.utf8).write(to: folder.appending(path: "\(name).SchDoc"))
    }
    func le(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    func props(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + Array(text.utf8) + [0] }
    let track = [UInt8(1), 0x0C, 0] + [UInt8](repeating: 0xFF, count: 10) + [100, 200, 300, 400, 50].flatMap(le)
    try Data(TestCFB([
        ("Board6/Data", props("|LAYER1NAME=Top")), ("Tracks6/Data", [4] + le(track.count) + track),
        ("Components6/Data", props("|LAYER=TOP|X=0mil|Y=0mil|PATTERN=SOIC|SOURCEDESIGNATOR=U1|UNIQUEID=PCBU1|SOURCEUNIQUEID=\\U1AAAAAA")
            + (bom ? props("|LAYER=TOP|X=100mil|Y=100mil|PATTERN=R|SOURCEDESIGNATOR=R2|UNIQUEID=PCBR2|SOURCEUNIQUEID=\\R2AAAAAA") : [])),
    ]).bytes).write(to: folder.appending(path: "P.PcbDoc"))
    try Data("""
        [Design]
        [Document1]
        DocumentPath=A.SchDoc
        [Document2]
        DocumentPath=B.SchDoc
        [Document3]
        DocumentPath=P.PcbDoc
        [ProjectVariant1]
        Description=Lite
        VariationCount=0

        """.utf8).write(to: folder.appending(path: "P.PrjPcb"))
    if bom {
        let project = folder.appending(path: "P.PrjPcb")
        var data = try Data(contentsOf: project)
        data.append(Data("[Document4]\nDocumentPath=P.BomDoc\n".utf8)); try data.write(to: project)
        try Data(("|RECORD=BOM|VERSION=2\n|RECORD=CatalogItem|UNIQUEID=L.SchLib\\DUAL\n"
            + "|RECORD=CatalogItem|UNIQUEID=L.SchLib\\R\n").utf8).write(to: folder.appending(path: "P.BomDoc"))
    }
    return folder
}

/// Multi-part U1 (part A on A.SchDoc, part B on B.SchDoc) and its PCB footprint: mirrors on every sheet tab clear together,
/// probe focus clears like Escape, and a part picked before the compiled project exists cross-selects once it is published.
@MainActor @Test func crossSelectClearsEveryMirrorAndWaitsForCompilation() async throws {
    let folder = try writeCrossSelectProject()
    defer { try? FileManager.default.removeItem(at: folder) }
    func until(_ done: () -> Bool) async { for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(25)) } }

    let model = BoardViewModel()
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    let project = try #require(model.projects.first)
    await until { model.projects.first?.compiled != nil }
    let tabs = project.references.compactMap { DocumentTab(project: project.url, reference: $0) }
    for tab in tabs { model.open(tab) }
    let a = try #require(tabs.first { $0.name == "A.SchDoc" }.flatMap { model.viewers[$0] })
    let b = try #require(tabs.first { $0.name == "B.SchDoc" }.flatMap { model.viewers[$0] })
    let pcb = try #require(tabs.first { $0.kind == .pcb }.flatMap { model.pcbViewers[$0] })
    await until { a.scene != nil && b.scene != nil && pcb.model != nil }
    let compiled = try #require(model.projects[0].compiled)
    let partA = try #require(compiled.components.first { $0.designator == "U1A" }?.id)
    let partB = try #require(compiled.components.first { $0.designator == "U1B" }?.id)

    // PCB U1 selects both parts; Escape on sheet A clears the PCB and sheet B.
    let u1 = ObjectRef.component(try #require(pcb.model.flatMap { Array($0.components.ids).first }))
    pcb.select(u1)
    #expect(a.selection == [partA] && b.selection == [partB])
    a.select(nil)
    #expect(pcb.selection.isEmpty && b.selection.isEmpty)
    // Probe focus on a sheet clears like Escape.
    pcb.select(u1)
    b.showProbe()
    #expect(pcb.selection.isEmpty && a.selection.isEmpty)
    // Picked before the compiled project exists: cross-selected when the (re)compiled project is published.
    model.projects[0].snapshot = nil
    a.select(partA)
    #expect(pcb.selection.isEmpty)
    model.selectVariant("Lite", of: project.url)
    await until { !pcb.selection.isEmpty }
    #expect(pcb.selection == [u1] && a.selection == [partA])
}

/// A PCB component selected before its sheet's tab first loads is mirrored once the sheet's scene is installed (the selection
/// set at open time named no model yet and used to be pruned by the first publish).
@MainActor @Test func crossSelectionReachesASheetOpenedAfterThePCBSelection() async throws {
    let folder = try writeCrossSelectProject()
    defer { try? FileManager.default.removeItem(at: folder) }
    func until(_ done: () -> Bool) async { for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(25)) } }
    let model = BoardViewModel()
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    let project = try #require(model.projects.first)
    await until { model.projects.first?.compiled != nil }
    let tabs = project.references.compactMap { DocumentTab(project: project.url, reference: $0) }
    let pcbTab = try #require(tabs.first { $0.kind == .pcb }), sheetTab = try #require(tabs.first { $0.name == "A.SchDoc" })
    model.open(pcbTab)
    let pcb = try #require(model.pcbViewers[pcbTab])
    await until { pcb.model != nil }
    pcb.select(.component(try #require(pcb.model.flatMap { Array($0.components.ids).first })))
    model.open(sheetTab)
    let sheet = try #require(model.viewers[sheetTab])
    await until { sheet.scene != nil }
    let partA = try #require(model.projects[0].compiled?.components.first { $0.designator == "U1A" }?.id)
    #expect(sheet.selection == [partA])
}

/// DF-236: the cross-selection is per-click view state outside `projects`, so a PCB click must not invalidate readers of `projects`.
@MainActor @Test func aCrossSelectDoesNotInvalidateTheProjectsArray() async throws {
    let folder = try writeCrossSelectProject()
    defer { try? FileManager.default.removeItem(at: folder) }
    func until(_ done: () -> Bool) async { for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(25)) } }
    let model = BoardViewModel()
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    let project = try #require(model.projects.first)
    await until { model.projects.first?.compiled != nil }
    let tabs = project.references.compactMap { DocumentTab(project: project.url, reference: $0) }
    let pcbTab = try #require(tabs.first { $0.kind == .pcb }), sheetTab = try #require(tabs.first { $0.name == "A.SchDoc" })
    model.open(pcbTab); model.open(sheetTab)
    let pcb = try #require(model.pcbViewers[pcbTab]), sheet = try #require(model.viewers[sheetTab])
    await until { pcb.model != nil && sheet.scene != nil }
    let fired = Box()
    withObservationTracking { _ = model.projects } onChange: { fired.value = true }
    pcb.select(.component(try #require(pcb.model.flatMap { Array($0.components.ids).first })))
    #expect(model.crossSelections[project.url] != nil && !sheet.selection.isEmpty)
    #expect(!fired.value)
    // The sheet viewer's own pick callback (onSelect) with no net highlight active writes nothing to `projects` either.
    let partA = try #require(model.projects[0].compiled?.components.first { $0.designator == "U1A" }?.id)
    let sheetFired = Box()
    withObservationTracking { _ = model.projects } onChange: { sheetFired.value = true }
    sheet.select(partA)
    #expect(!sheet.selection.isEmpty && !sheetFired.value)
}

private final class Box: @unchecked Sendable { var value = false }

@MainActor @Test(.isolatedSettings) func bomAlternateRowsNavigateToChannelCopiesAndSheetLinks() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    var top = ["|RECORD=31"]
    for n in 1...2 {
        let owner = top.count
        top += ["|RECORD=15|UNIQUEID=CHAN000\(n)", "|RECORD=32|OWNERINDEX=\(owner)|TEXT=CH\(n)",
                "|RECORD=33|OWNERINDEX=\(owner)|TEXT=Ch.SchDoc"]
    }
    try schematicFixture(top).write(to: folder.appending(path: "Top.SchDoc"))
    try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|SOURCELIBRARYNAME=L.SchLib|DESIGNITEMID=R|LOCATION.X=100|LOCATION.Y=100",
        "|RECORD=34|OWNERINDEX=1|TEXT=R1|LOCATION.X=100|LOCATION.Y=100"]).write(to: folder.appending(path: "Ch.SchDoc"))
    let project = folder.appending(path: "P.PrjPcb")
    try Data(("[Design]\n" + ["Top.SchDoc", "Ch.SchDoc", "P.BomDoc", "P.PcbDoc"].enumerated().map {
        "[Document\($0.offset + 1)]\nDocumentPath=\($0.element)\n"
    }.joined() + "[ProjectVariant1]\nDescription=Alternate\nVariationCount=2\n" + (1...2).map {
        "Variation\($0)=Designator=R1|UniqueId=\\CHAN000\($0)\\PART0001|Kind=2|AltLibLink_DesignItemID=ALT|AltLibLink_SourceLibraryName=Custom.SchLib\n"
    }.joined()).utf8).write(to: project)
    try Data(("|RECORD=BOM|VERSION=2\n|RECORD=CatalogItem|UNIQUEID=L.SchLib\\R\n"
        + "|RECORD=CatalogItem|UNIQUEID=Custom.SchLib\\ALT\n").utf8).write(to: folder.appending(path: "P.BomDoc"))
    func props(_ text: String) -> [UInt8] {
        let count = text.utf8.count + 1
        return (0..<4).map { UInt8(truncatingIfNeeded: count >> (8 * $0)) } + Array(text.utf8) + [0]
    }
    try Data(TestCFB([
        ("Board6/Data", props("|LAYER1NAME=Top")),
        ("Components6/Data", (1...2).flatMap { props("|LAYER=TOP|X=\($0 * 100)mil|Y=100mil|PATTERN=R|SOURCEDESIGNATOR=R1_CH\($0)|UNIQUEID=PCBR000\($0)|SOURCEUNIQUEID=\\CHAN000\($0)\\PART0001") })
    ]).bytes).write(to: folder.appending(path: "P.PcbDoc"))
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
    await model.openProject(project)
    let opened = try #require(model.projects.first)
    let bom = try #require(opened.references.compactMap { DocumentTab(project: project, reference: $0) }.first { $0.kind == .bom })
    model.open(bom)
    func until(_ done: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(done(), sourceLocation: sourceLocation)
    }
    try await until {
        guard case .success(let table)?? = model.boms[bom] else { return false }
        return table.lines.last?.variantQuantities == [2]
    }
    let table = try #require(model.boms[bom].flatMap { try? $0?.get() })
    let alternate = try #require(table.lines.last)
    #expect(alternate.designators.isEmpty)
    // Show in Design reaches both channel copies of the alternate line (the Design Probe's sheet tiles).
    model.revealBOM([alternate.id], in: bom, action: .probe)
    await model.background.wait(for: "probe-open")
    try await until { model.probe != nil }
    #expect(model.probe?.probe.sheets == 2)
    model.probe = nil
    // Go to Design opens the first copy with its part selected and framed, and mirrors it on the PCB.
    model.revealBOM([alternate.id], in: bom, action: .go)
    let first = try #require(model.selectedTab)
    #expect(first.copy?.path == "\\CHAN0001")
    try await until { model.viewers[first]?.scene != nil }
    let compiled = try #require(model.projects[0].compiled)
    let sheets = model.bomSheetTabs(table.designSelection([alternate.id], in: compiled, firstOnly: true), in: project)
    #expect(model.viewers[first]?.selection == Set(sheets[0].parts))
    #expect(model.viewers[first]?.controls.focus == 1)
    #expect(model.crossSelections[model.projects[0].url]?.bom?.components.count == 1)
    #expect(await model.closeAll())
}

/// Find Similar is a user selection: a previous PCB mirror must not return on the next scene publication.
@MainActor @Test(.isolatedSettings) func findSimilarSelectionClearsPCBMirrorsAndSurvivesSceneRebuilds() async throws {
    let folder = try writeCrossSelectProject()
    defer { try? FileManager.default.removeItem(at: folder) }
    for name in ["A", "B"] {
        let file = folder.appending(path: name + ".SchDoc")
        var data = try Data(contentsOf: file)
        data.append(Data("|RECORD=25|TEXT=First|LOCATION.X=100\n|RECORD=25|TEXT=Second|LOCATION.X=200\n".utf8))
        try data.write(to: file)
    }
    func ready(_ done: () -> Bool) async -> Bool {
        for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(25)) }
        return done()
    }
    let model = BoardViewModel(); await model.openProject(folder.appending(path: "P.PrjPcb"))
    #expect(await ready { model.projects.first?.compiled != nil })
    let project = try #require(model.projects.first), tabs = project.references.compactMap { DocumentTab(project: project.url, reference: $0) }
    for tab in tabs { model.open(tab) }
    let a = try #require(tabs.first { $0.name == "A.SchDoc" }.flatMap { model.viewers[$0] })
    let b = try #require(tabs.first { $0.name == "B.SchDoc" }.flatMap { model.viewers[$0] })
    let pcb = try #require(tabs.first { $0.kind == .pcb }.flatMap { model.pcbViewers[$0] })
    #expect(await ready { a.scene != nil && b.scene != nil && pcb.model != nil })
    pcb.select(.component(try #require(pcb.model?.components.ids.first { _ in true })))
    #expect(model.crossSelections[model.projects[0].url]?.fromPCB == true && !a.selection.isEmpty && !b.selection.isEmpty)
    let seed = try #require(FindSimilar.objects(in: a.schematic!, path: a.tab.path).first { $0.match.kind == "Net Label" })
    let dialog = FindSimilarDialog(tab: a.tab, seed: seed); model.findSimilar = dialog; dialog.scope = .project
    await model.runFindSimilar(dialog)
    #expect(await ready { a.selection.count == 2 && b.selection.count == 2 })
    #expect(model.crossSelections[model.projects[0].url] == nil && pcb.selection.isEmpty)
    let selectedA = a.selection, selectedB = b.selection, revisionA = a.revision, revisionB = b.revision
    await project.session.display(DisplaySettings.theme == .altium ? .swiftium : .altium)
    a.load(from: project.session, variant: nil); b.load(from: project.session, variant: nil)
    #expect(await ready { a.revision > revisionA && b.revision > revisionB })
    #expect(a.selection == selectedA && b.selection == selectedB)
    model.findSimilar = nil; #expect(await model.closeAll())
}
