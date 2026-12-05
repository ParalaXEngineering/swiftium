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
@testable import SwiftiumApp

@MainActor private func projectTextReady(_ done: () -> Bool) async -> Bool {
    for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(25)) }
    return done()
}

@MainActor @Suite struct ProjectTextDialogTests {





    @Test(arguments: ["Hidden", "PinHidden", "Added"]) func hiddenParameterResultsSelectAndFrameTheDrawnComponent(_ name: String) async throws {
        let (folder, model) = try await fixture(revealParameters: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = try #require(model.projects.first), path = folder.appending(path: "B.SchDoc").path
        if name == "Added" {
            let table = try await project.session.parameterTable(), part = try #require(table.parts.first { $0.path == path })
            let plan = try await project.session.parameterPlan([.init(.add, parts: [part], name: name, value: name)], in: table)
            try await project.session.apply(plan)
        }
        let match = try #require(try await project.session.find(.init(text: name)).first { $0.path == path && $0.name == name })
        // B has no viewer yet: reveal must wait for its scene, then resolve the hidden match's owner.
        model.reveal(match, in: project.url)
        let tab = try #require(model.selectedTab), viewer = try #require(model.viewers[tab])
        #expect(tab.path == path)
        #expect(await projectTextReady { viewer.scene != nil && viewer.controls.highlight != nil })
        let sheet = try #require(viewer.schematic), component = try #require(sheet.nodes.ids.first { sheet.nodes[$0]?.record == .component })
        #expect(sheet.nodes[match.id]?.hidden == true)
        #expect(viewer.scene?.objects.contains { $0.identity.schematic == match.id } == false)
        #expect(viewer.selection == [component])
        let scene = try #require(viewer.scene), controls = viewer.controls, canvas = BoardCanvasView(scene: scene, controls: controls)
        defer { canvas.stop() }
        canvas.frame.size = .init(width: 800, height: 600)
        #if os(macOS)
        canvas.layout()
        #else
        canvas.layoutSubviews()
        #endif
        // Reveal again on a loaded sheet after moving away from the result.
        canvas.move(10_000, 10_000)
        let before = canvas.camera.center, focus = controls.focus
        model.reveal(match, in: project.url); canvas.update(controls)
        let bounds = try #require(controls.highlight?.boundingBoxOfPath)
        #expect(controls.focus == focus + 1 && viewer.selection == [component])
        #expect(canvas.camera.center != before)
        #expect(canvas.camera.center.x == bounds.midX && canvas.camera.center.y == bounds.midY)
        #expect(canvas.camera.ticksPerPixel.isFinite && canvas.camera.ticksPerPixel > 0)
        // Visible parameters keep their own selection and framing.
        let visible = try #require(try await project.session.find(.init(text: "Original")).first { $0.path == path })
        model.reveal(visible, in: project.url)
        #expect(viewer.selection == [visible.id] && controls.highlight != nil)
        if name == "Added" { _ = try await project.session.sheetEditor(at: path).undo() }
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
