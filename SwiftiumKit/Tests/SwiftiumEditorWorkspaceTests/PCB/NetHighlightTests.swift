import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumEditorSchematic
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorWorkspace

private struct ReplaceText: Command {
    let text: String
    func apply(to document: SchematicDocument) throws(CommandError) -> SchematicDocument {
        do { return try schematicEdit(document, showing: text) } catch { throw .refused(reason: "\(error)") }
    }
}

/// A selected PCB component dims the rest like the net highlight: every primitive it owns (any layer) is painted again on top
/// in its layer colour, a free track is not; selecting a track or clearing restores the normal view.
@MainActor @Test func aSelectedComponentDimsTheRest() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try Data("""
        |RECORD=Board|KIND=Protel_Advanced_PCB|LAYER1NAME=Top Layer|LAYER32NAME=Bottom Layer|
        |RECORD=Component|ID=0|LAYER=TOP|X=0mil|Y=0mil|SOURCEDESIGNATOR=U1|UNIQUEID=PCBU1|
        |RECORD=Track|LAYER=TOP|COMPONENT=0|X1=0mil|Y1=0mil|X2=100mil|Y2=0mil|WIDTH=10mil|
        |RECORD=Track|LAYER=BOTTOM|COMPONENT=0|X1=0mil|Y1=50mil|X2=100mil|Y2=50mil|WIDTH=10mil|
        |RECORD=Track|LAYER=TOP|X1=0mil|Y1=500mil|X2=100mil|Y2=500mil|WIDTH=10mil|

        """.utf8).write(to: folder.appending(path: "D.PcbDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=D.PcbDoc\n".utf8).write(to: folder.appending(path: "D.PrjPcb"))
    let model = BoardViewModel()
    await model.openProject(folder.appending(path: "D.PrjPcb"))
    let project = try #require(model.projects.first)
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
    model.open(tab)
    let viewer = try #require(model.pcbViewers[tab])
    for _ in 0..<400 where viewer.model == nil { try? await Task.sleep(for: .milliseconds(25)) }
    #expect(viewer.controls.netDim == nil && viewer.controls.netColors.isEmpty)
    let u1 = ObjectRef.component(try #require(viewer.model.flatMap { Array($0.components.ids).first }))
    viewer.select(u1)
    #expect(viewer.controls.netDim != nil)
    #expect(Set(viewer.controls.netColors.keys) == [.pcb(PrimitiveRef(.tracks, 0)), .pcb(PrimitiveRef(.tracks, 1))])
    // The overlay follows the layer opacity slider.
    viewer.controls.opacity = 0.4
    #expect(viewer.controls.netColors.values.allSatisfy { abs($0.alpha - 0.4) < 1e-6 })
    viewer.select(.primitive(try #require(viewer.model?.document), PrimitiveRef(.tracks, 2)))
    #expect(viewer.controls.netDim == nil && viewer.controls.netColors.isEmpty)
    viewer.select(u1); viewer.select(nil)
    #expect(viewer.controls.netDim == nil && viewer.controls.netColors.isEmpty)
}

/// The 2D net highlight is the palette's highlight colour and follows a palette change; 3D keeps white.
@MainActor @Test func aHighlightedPCBNetFollowsThePalette() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try Data("""
        |RECORD=Board|KIND=Protel_Advanced_PCB|LAYER1NAME=Top Layer|LAYER32NAME=Bottom Layer|
        |RECORD=Net|ID=0|NAME=GND|
        |RECORD=Track|LAYER=TOP|NET=0|X1=0mil|Y1=0mil|X2=100mil|Y2=0mil|WIDTH=10mil|

        """.utf8).write(to: folder.appending(path: "D.PcbDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=D.PcbDoc\n".utf8).write(to: folder.appending(path: "D.PrjPcb"))
    let model = BoardViewModel()
    await model.openProject(folder.appending(path: "D.PrjPcb"))
    let project = try #require(model.projects.first)
    for _ in 0..<400 where model.projects.first?.compiled == nil { try? await Task.sleep(for: .milliseconds(25)) }
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
    model.open(tab)
    let viewer = try #require(model.pcbViewers[tab])
    for _ in 0..<400 where viewer.board == nil { try? await Task.sleep(for: .milliseconds(25)) }
    viewer.controls.palette = .altium
    viewer.netStyle = NetStyle(highlighted: ["GND"])
    let track = SceneIdentity.pcb(PrimitiveRef(.tracks, 0))
    #expect(viewer.controls.netColors[track] == SceneColor(red: 1, green: 1, blue: 1, alpha: 0.9))
    viewer.controls.palette = .altiumSoft
    let h = PCBPalette.altiumSoft.highlight, soft = SceneColor(red: h.x, green: h.y, blue: h.z, alpha: 0.9)
    for _ in 0..<400 where viewer.controls.netColors[track] != soft { try? await Task.sleep(for: .milliseconds(25)) }
    #expect(viewer.controls.netColors[track] == soft && viewer.controls.netDim == PCBPalette.altiumSoft.dim)
    #expect(viewer.net3D.colors.contains(SIMD4(1, 1, 1, 1)))
}

/// A recompile that reorders the nets (an edit adds a net sorting first): the highlight of one of two same-named local nets
/// and the open Net Probe follow that net, each recorded with the compile it was resolved in.
@MainActor @Test func highlightAndProbeFollowTheirNetAcrossARecompile() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    func sheet(_ parts: [(designator: String, uid: String, label: String)]) -> String {
        "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n" + parts.enumerated().map { i, p in
            "|RECORD=1|UNIQUEID=\(p.uid)\n|RECORD=34|OWNERINDEX=\(i * 4 + 1)|TEXT=\(p.designator)\n"
                + "|RECORD=2|OWNERINDEX=\(i * 4 + 1)|LOCATION.X=0|LOCATION.Y=\(i * 100)|PINLENGTH=10|DESIGNATOR=1\n|RECORD=25|TEXT=\(p.label)|LOCATION.X=10|LOCATION.Y=\(i * 100)\n"
        }.joined()
    }
    try binarySchematic(sheet([("R1", "AAAAAAAA", "D0")])).write(to: folder.appending(path: "A.SchDoc"))
    try binarySchematic(sheet([("R2", "BBBBBBBB", "D0")])).write(to: folder.appending(path: "B.SchDoc"))
    try Data("[Design]\nHierarchyMode=2\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    func until(_ done: () -> Bool) async { for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(25)) } }
    let model = BoardViewModel()
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    await until { model.projects.first?.snapshot != nil }
    let project = try #require(model.projects.first), first = try #require(project.snapshot)
    let k = try #require(first.compiled.nets.firstIndex { $0.members.map(\.key) == ["R2.1"] }), key = first.compiled.netKey(k)
    model.probe(net: key, in: project.url)
    await model.background.wait(for: "probe-open")
    model.highlight(net: key, in: project.url)
    let opened = try #require(model.probe)
    #expect(opened.compile == first.id && opened.probe.key == key && model.projects[0].highlightCompile == first.id)

    let session = try await project.session.schematic(at: try #require(project.session.sheets.first).path)
    try await session.apply(Transaction("add", base: await session.current.token,
                                        commands: [ReplaceText(text: sheet([("R3", "CCCCCCCC", "A0"), ("R1", "AAAAAAAA", "D0")]))]))
    await until { model.projects[0].snapshot?.id != first.id }
    let second = try #require(model.projects[0].snapshot)
    // The probe is queried again off the main actor; publish registers "probe-refresh" with the snapshot it sets.
    await until { model.probe?.compile == second.id }
    #expect(second.compiled.nets.firstIndex { $0.members.map(\.key) == ["R2.1"] } != k)
    #expect(model.projects[0].highlightedNets == [key] && model.projects[0].highlightCompile == second.id)
    let probed = try #require(model.probe)
    #expect(probed.id == opened.id && probed.compile == second.id && probed.probe.key == key)
    #expect(probed.probe.tiles.map(\.sheet) == ["B.SchDoc"] && probed.probe.pins == 1)
}

/// A net colour paints only the net's wires, junctions and bus entries on a sheet (no pin, label or port); a bus colour reaches the
/// schematic viewers' style and no PCB viewer's.
@MainActor @Test func aColourOverridePaintsOnlyLinesAndGroupColoursStaySchematic() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try binarySchematic("""
        |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2
        |RECORD=31
        |RECORD=1|UNIQUEID=AAAAAAAA
        |RECORD=34|OWNERINDEX=1|TEXT=R1
        |RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1
        |RECORD=27|LOCATIONCOUNT=2|X1=10|Y1=0|X2=100|Y2=0
        |RECORD=25|TEXT=SIG|LOCATION.X=50|LOCATION.Y=0
        |RECORD=26|LOCATIONCOUNT=2|X1=0|Y1=100|X2=100|Y2=100
        |RECORD=25|TEXT=D[0..1]|LOCATION.X=50|LOCATION.Y=100

        """).write(to: folder.appending(path: "A.SchDoc"))
    try Data("|RECORD=Board|KIND=Protel_Advanced_PCB|LAYER1NAME=Top Layer|\n".utf8).write(to: folder.appending(path: "D.PcbDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=D.PcbDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    func until(_ done: () -> Bool) async { for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(25)) } }
    let model = BoardViewModel()
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    await until { model.projects.first?.compiled != nil }
    let project = try #require(model.projects.first)
    let tabs = project.references.compactMap { DocumentTab(project: project.url, reference: $0) }
    let sheetTab = try #require(tabs.first { $0.kind == .schematic }), pcbTab = try #require(tabs.first { $0.kind == .pcb })
    model.open(sheetTab); model.open(pcbTab)
    let viewer = try #require(model.viewers[sheetTab]), pcb = try #require(model.pcbViewers[pcbTab])
    await until { viewer.scene != nil }
    let compiled = try #require(project.compiled)
    let wire = try #require(viewer.schematic?.nodes.ids.first { viewer.schematic?.nodes[$0]?.record == .wire })
    let key = try #require(compiled.netKey(at: wire, sheet: "A.SchDoc"))
    model.setColor(SceneColor(red: 1, green: 0, blue: 0), forNet: key, in: project.url)
    let records = viewer.controls.netOverlayObjects?.compactMap { $0.identity.schematic.flatMap { viewer.schematic?.nodes[$0]?.record } } ?? []
    #expect(!records.isEmpty && records.allSatisfy { [.wire, .junction, .bus, .busEntry].contains($0) })
    model.setColor(SceneColor(red: 0, green: 1, blue: 0), forGroup: "d[0..1]", in: project.url)
    #expect(viewer.netStyle.groupColors["D[0..1]"] == SceneColor(red: 0, green: 1, blue: 0) && pcb.netStyle.groupColors.isEmpty)
    #expect(model.groupColor("D[0..1]", in: project.url) != nil)
    let busIDs = viewer.controls.netOverlayObjects?.compactMap { $0.identity.schematic.flatMap { viewer.schematic?.nodes[$0]?.record } } ?? []
    #expect(busIDs.contains(.bus))
}
