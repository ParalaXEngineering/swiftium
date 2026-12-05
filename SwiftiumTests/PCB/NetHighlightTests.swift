import CoreGraphics
import Observation
import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorWorkspace
import SwiftiumEditorSchematic
@testable import SwiftiumApp

/// A two-sheet project: R1.1 on VCC (power port, wire), R1.2 on SIG (wire, net label); a Lite variant to reload with.
@MainActor @Test func netHighlightAndOverridesSurviveReloadAndClearOffNet() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let records = ["|RECORD=31", "|RECORD=1|UNIQUEID=AAAAAAAA", "|RECORD=34|OWNERINDEX=1|TEXT=R1",
                   "|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1",
                   "|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=100|PINLENGTH=10|DESIGNATOR=2",
                   "|RECORD=17|TEXT=VCC|LOCATION.X=50|LOCATION.Y=0", "|RECORD=27|LOCATIONCOUNT=2|X1=10|Y1=0|X2=50|Y2=0",
                   "|RECORD=27|LOCATIONCOUNT=2|X1=10|Y1=100|X2=50|Y2=100", "|RECORD=25|TEXT=SIG|LOCATION.X=10|LOCATION.Y=100"]
    let text = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=\(records.count - 1)\n" + records.joined(separator: "\n") + "\n"
    try Data(text.utf8).write(to: folder.appending(path: "A.SchDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[ProjectVariant1]\nDescription=Lite\nVariationCount=0\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    func until(_ done: () -> Bool) async { for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(25)) } }

    let model = BoardViewModel()
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    let project = try #require(model.projects.first)
    await until { model.projects.first?.compiled != nil }
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
    model.open(tab)
    let viewer = try #require(model.viewers[tab])
    await until { viewer.scene != nil }

    model.highlight(net: "vcc", in: project.url)
    // Keys are the net's name and its identity; compare the names.
    func name(_ key: String?) -> String? { key.map { String($0.split(separator: "\u{1F}").first ?? "") } }
    func colors() -> [String: SceneColor] { Dictionary(model.projects[0].netColors.map { (name($0.key)!, $0.value) }) { a, _ in a } }
    let red = SceneColor(red: 1, green: 0, blue: 0), blue = SceneColor(red: 0, green: 0, blue: 1)
    // Overrides are drawn as pale Darken halos under their nets; the nets keep their own colours.
    let paleRed = SceneColor(red: 1, green: 0.5, blue: 0.5), paleBlue = SceneColor(red: 0.5, green: 0.5, blue: 1)
    func halos() -> Set<SceneColor> { Set(viewer.controls.netOverlayObjects?.filter { $0.blendMode == .darken }.compactMap(\.color) ?? []) }
    model.setColor(red, forNet: "sig", in: project.url); model.setColor(blue, forNet: "VCC", in: project.url)
    #expect(name(model.projects[0].highlightedNet) == "VCC" && Set(colors().keys) == ["SIG", "VCC"])
    #expect(halos() == [paleRed, paleBlue] && viewer.controls.netDim != nil)
    model.setColor(nil, forNet: "SIG", in: project.url)
    #expect(colors() == ["VCC": blue] && halos() == [paleBlue])

    // A variant change reloads the sheet and recompiles: highlight and override stay, and a new canvas draws them.
    let revision = viewer.revision
    model.selectVariant("Lite", of: project.url)
    await until { viewer.revision > revision && model.projects[0].compiled?.variant == "Lite" }
    #expect(name(model.projects[0].highlightedNet) == "VCC" && viewer.controls.netDim != nil && halos() == [paleBlue])
    let canvas = BoardCanvasView(scene: try #require(viewer.scene), controls: viewer.controls)
    defer { canvas.stop() }
    canvas.update(viewer.controls)
    await until { canvas.netOverlay != nil }
    #expect(canvas.netOverlay?.objects.isEmpty == false)

    // A click on the net's wire keeps the highlight; one on empty canvas clears it (the override stays).
    _ = viewer.controls.onPick?(.init(x: 3_000_000, y: 0), 1_000, false)
    #expect(name(model.projects[0].highlightedNet) == "VCC")
    _ = viewer.controls.onPick?(.init(x: 3_000_000, y: 3_000_000), 1_000, false)
    #expect(model.projects[0].highlightedNet == nil && viewer.controls.netDim == nil && colors() == ["VCC": blue])
}
