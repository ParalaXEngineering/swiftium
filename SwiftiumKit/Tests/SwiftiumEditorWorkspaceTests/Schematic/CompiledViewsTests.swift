import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorWorkspace
import SwiftiumEditorSchematic

/// Ch, placed twice by Top (channels CH1, CH2, hierarchical): R1 pin 1 on a `label` net label. Variant Lite leaves R1 out
/// of the second copy only (a hierarchical path); the BomDoc has R1's catalog item.
private func channelSheet(label: String) -> String {
    "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=4\n|RECORD=31\n"
        + "|RECORD=1|UNIQUEID=RRRRRRRR|SOURCELIBRARYNAME=Lib.SchLib|DESIGNITEMID=R1K\n|RECORD=34|OWNERINDEX=1|TEXT=R1\n"
        + "|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1\n|RECORD=25|TEXT=\(label)|LOCATION.X=10|LOCATION.Y=0\n"
}

private func writeChannels() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n"
    func symbol(_ uid: String, _ name: String, owner: Int) -> String {
        "|RECORD=15|UNIQUEID=\(uid)\n|RECORD=32|OWNERINDEX=\(owner)|TEXT=\(name)\n|RECORD=33|OWNERINDEX=\(owner)|TEXT=Ch.SchDoc\n"
    }
    try binarySchematic(header + symbol("SSSSSSS1", "CH1", owner: 1) + symbol("SSSSSSS2", "CH2", owner: 4)).write(to: folder.appending(path: "Top.SchDoc"))
    try binarySchematic(channelSheet(label: "CLK")).write(to: folder.appending(path: "Ch.SchDoc"))
    try Data("|RECORD=BOM|VERSION=2\n|RECORD=CatalogItem|UNIQUEID=Lib.SchLib\\R1K|DESIGNITEMID=R1K\n".utf8).write(to: folder.appending(path: "U.BomDoc"))
    try Data(("[Design]\nHierarchyMode=2\n" + ["Top.SchDoc", "Ch.SchDoc", "U.BomDoc"].enumerated().map { "[Document\($0 + 1)]\nDocumentPath=\($1)\n" }.joined()
              + "[ProjectVariant1]\nDescription=Lite\nVariationCount=1\nVariation1=Designator=R1|UniqueId=\\SSSSSSS2\\RRRRRRRR|Kind=1\n").utf8)
        .write(to: folder.appending(path: "P.PrjPcb"))
    return folder
}

@MainActor private func until(_ done: () -> Bool) async -> Bool {
    for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(25)) }
    return done()
}

private struct ReplaceSheet: Command {
    let text: String
    func apply(to document: SchematicDocument) throws(CommandError) -> SchematicDocument {
        do { return try schematicEdit(document, showing: text) } catch { throw .refused(reason: "\(error)") }
    }
}

/// Navigator nets, the Variants tab, the BOM join and the selection bar read the published compiled project, per channel
/// copy, and follow it after an edit.
@MainActor @Test func netsVariantsBomAndSelectionFollowTheCompiledProject() async throws {
    let folder = try writeChannels()
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = BoardViewModel()
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    let project = try #require(model.projects.first)
    #expect(await until { model.projects[0].compiled != nil && model.projects[0].variantMatrix != nil })

    // Variants: one row per copy with its physical designator; Lite's Not Fitted count is per copy (1, not 0 or 2).
    let matrix = try #require(model.projects[0].variantMatrix)
    #expect(matrix.components.map(\.designator) == ["R1_CH1", "R1_CH2"] && matrix.components.map(\.fitting) == [[.fitted], [.notFitted]])
    #expect(matrix.variants.map(\.notFitted) == [1])
    #expect(model.projects[0].compiled?.netList.named.map(\.name) == ["CLK_CH1", "CLK_CH2"])

    // BOM: designators and quantities per copy and variant.
    let bomTab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.kind == .bom })
    model.open(bomTab)
    #expect(await until { if case .success(let t)?? = model.boms[bomTab] { t.totalQuantity == 2 } else { false } })
    guard case .success(let bom)?? = model.boms[bomTab] else { Issue.record("BOM not loaded"); return }
    #expect(bom.lines.first?.designators == ["R1_CH1", "R1_CH2"] && bom.lines.first?.variantQuantities == [1])

    // Selection bar on the second copy: the part's physical designator and pin net, the label's net, as compiled.
    let file = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.file == "Ch.SchDoc" })
    let copy = try #require(model.copyTabs(of: file, placedBy: "Top.SchDoc").last).tab
    model.open(copy)
    let viewer = try #require(model.viewers[copy])
    #expect(await until { viewer.scene != nil && viewer.instance != nil })
    let sheet = try #require(viewer.schematic)
    let part = try #require(SchematicObjects(sheet).components.first?.id), label = try #require(sheet.all(SchematicNetLabel.init).first?.id)
    viewer.select(part)
    #expect(viewer.selectionInfo?.title == "R1_CH2" && viewer.selectionInfo?.properties.contains(.init("Pin 1", "CLK_CH2")) == true)
    viewer.select(label)
    #expect(viewer.selectionInfo?.properties.contains { $0.name == "Net" && $0.value == "CLK_CH2" } == true)

    // An edit recompiles; the navigator's nets follow.
    let session = try await project.session.schematic(at: file.path)
    try await session.apply(Transaction("rename", base: await session.current.token, commands: [ReplaceSheet(text: channelSheet(label: "SCK"))]))
    #expect(await until { model.projects[0].compiled?.netList.named.map(\.name) == ["SCK_CH1", "SCK_CH2"] })
    #expect(model.projects[0].variantMatrix?.variants.map(\.notFitted) == [1])
}

/// Option-click (or the long-press menu's Probe Net) on channel B's copy tab probes channel B's net, not the first copy's;
/// on the sheet's file tab, which shows both copies, it probes the object's net in each copy.
@MainActor @Test func aCanvasProbeResolvesTheClickedChannelCopy() async throws {
    let folder = try writeChannels()
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = BoardViewModel()
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    let project = try #require(model.projects.first)
    #expect(await until { model.projects[0].compiled != nil })
    let file = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.file == "Ch.SchDoc" })
    let copyB = try #require(model.copyTabs(of: file, placedBy: "Top.SchDoc").last).tab
    func probe(on tab: DocumentTab) async throws -> NetProbe? {
        model.open(tab)
        let viewer = try #require(model.viewers[tab])
        #expect(await until { viewer.scene != nil })
        let label = try #require(viewer.scene?.objects.lazy.compactMap { if case let .text(t) = $0.geometry, t.text == "CLK" { t } else { nil } }.first)
        let point = ScenePoint(x: label.anchor.x + label.height * 0.3, y: label.anchor.y + label.height * 0.3)
        let name = try #require(viewer.controls.netAt?(point, label.height * 0.2))
        viewer.controls.onProbe?(name)
        await model.background.wait(for: "probe-open")
        defer { model.probe = nil }
        return model.probe?.probe
    }
    let b = try #require(try await probe(on: copyB))
    #expect(b.net == "CLK_CH2" && b.members.isEmpty)
    let both = try #require(try await probe(on: file))
    #expect(both.members.sorted() == ["CLK_CH1", "CLK_CH2"] && both.sheets == 2)
}

/// B3: Problems receives the shared pin-matrix finding, reveals its part, and follows an undoable No ERC marker.
@MainActor @Test func compiledPinConflictsRevealAndFollowNoERC() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "b3-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "A.SchDoc")
    try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001", "|RECORD=34|OWNERINDEX=1|TEXT=U1",
        "|RECORD=2|OWNERINDEX=1|DESIGNATOR=1|ELECTRICAL=2|LOCATION.X=90|LOCATION.Y=100|PINLENGTH=10",
        "|RECORD=1|UNIQUEID=PART0002", "|RECORD=34|OWNERINDEX=4|TEXT=U2",
        "|RECORD=2|OWNERINDEX=4|DESIGNATOR=1|ELECTRICAL=2|LOCATION.X=190|LOCATION.Y=100|PINLENGTH=10",
        "|RECORD=27|LOCATIONCOUNT=2|X1=100|Y1=100|X2=200|Y2=100"]).write(to: url)
    let model = BoardViewModel()
    await model.openDocument(url)
    let project = try #require(model.projects.first)
    #expect(await until { model.projects.first?.compiled != nil })
    let finding = try #require(model.projects.first?.compiled?.violations.first { $0.kind == "Nets containing multiple similar objects" })
    #expect(finding.severity == .error)
    model.reveal(finding, in: project.url)
    let viewer = try #require(model.viewers.values.first)
    #expect(await until { viewer.scene != nil && !viewer.selection.isEmpty })
    #expect(viewer.selectedParts.count == 1)
    let editor = try await project.session.sheetEditor(at: url.path)
    var marker = SchematicNode.altiumDefault(.noERC)
    marker.location = .init(x: 10_000_000, y: 10_000_000)
    _ = try await editor.apply([.add(marker)], base: await editor.current.token)
    #expect(await until { model.projects.first?.compiled?.violations.allSatisfy { $0.kind != "Nets containing multiple similar objects" } == true })
    _ = try await editor.undo()
    #expect(await until { model.projects.first?.compiled?.violations.contains { $0.kind == "Nets containing multiple similar objects" } == true })
    _ = try await editor.redo()
    #expect(await until { model.projects.first?.compiled?.violations.allSatisfy { $0.kind != "Nets containing multiple similar objects" } == true })
    _ = try await editor.discard()
    _ = await model.closeAll()
}
