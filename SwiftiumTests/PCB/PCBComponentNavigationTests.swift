import AltiumFormats
import SwiftiumEditorWorkspace
import SwiftiumEditor
import SwiftiumEditorLibrary
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import SwiftUI
import Testing
import SwiftiumEditorPCB
import SwiftiumEditorSchematic
@testable import SwiftiumApp

@MainActor @Suite struct PCBComponentNavigationTests {
    private func until(_ done: () -> Bool) async throws {
        for _ in 0..<600 where !done() { try await Task.sleep(for: .milliseconds(20)) }
        try #require(done())
    }
    private func fixture(boards: Int = 1, repeated: Bool = false, duplicate: Bool = false, notFitted: Bool = false, copper: Bool = true, unlinkedSecondBoard: Bool = false) async throws -> (BoardViewModel, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let names: [String]
        if repeated {
            names = ["Top.SchDoc", "M.SchDoc"]
            try schematicFixture(["|RECORD=31", "|RECORD=15|UNIQUEID=REPEATSS", "|RECORD=32|OWNERINDEX=1|TEXT=Repeat(M,1,2)",
                "|RECORD=33|OWNERINDEX=1|TEXT=M.SchDoc"]).write(to: folder.appending(path: names[0]))
            try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|PARTCOUNT=2|CURRENTPARTID=1|LIBREFERENCE=R",
                "|RECORD=34|OWNERINDEX=1|TEXT=R1", "|RECORD=13|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|CORNER.X=100|CORNER.Y=100"])
                .write(to: folder.appending(path: names[1]))
        } else {
            names = ["A.SchDoc", "B.SchDoc"]
            for (name, uid, part) in [(names[0], "UNITAAAA", 1), (names[1], "UNITBBBB", 2)] {
                try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=\(uid)|PARTCOUNT=3|CURRENTPARTID=\(part)|LIBREFERENCE=Dual",
                    "|RECORD=34|OWNERINDEX=1|TEXT=U1", "|RECORD=13|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|CORNER.X=100|CORNER.Y=100"])
                    .write(to: folder.appending(path: name))
            }
        }
        var text = "[Design]\n" + (repeated ? "HierarchyMode=2\nChannelDesignatorFormatString=$ChannelIndex$Component\n" : "")
        text += names.enumerated().map { "[Document\($0.offset + 1)]\nDocumentPath=\($0.element)\n" }.joined()
        let file = folder.appending(path: "P.PrjPcb"); try Data(text.utf8).write(to: file)
        let initial = try await ProjectSession.open(file, store: DocumentStore()), snapshot = try await initial.snapshot()
        let first = snapshot.compiled.components[0], second = snapshot.compiled.components[1]
        let paths = repeated ? [first.uniqueIDPath, second.uniqueIDPath] : [first.uniqueIDPath, "\\STALE", ""]
        await initial.close()
        func le(_ value: Int, _ bytes: Int = 4) -> [UInt8] { (0..<bytes).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }
        func props(_ value: String) -> [UInt8] { le(value.utf8.count + 1) + Array(value.utf8) + [0] }
        func track(_ owner: Int) -> [UInt8] {
            let header = [UInt8(1)] + le(12, 2) + le(65535, 2) + le(65535, 2) + le(owner, 2) + le(-1)
            let payload = header + [owner * 2_000_000, 0, owner * 2_000_000 + 1_000_000, 0, 100_000].flatMap { le($0) }
            return [4] + le(payload.count) + payload
        }
        for board in 1...boards {
            let components = paths.enumerated().flatMap { index, path in
                props("|LAYER=TOP|X=\(index * 200)mil|Y=0mil|PATTERN=SOIC|SOURCEDESIGNATOR=\(repeated ? "R1" : "U1")|UNIQUEID=\(repeated ? "PCB\(index)" : "SAMEID")|SOURCEUNIQUEID=\(unlinkedSecondBoard && board == 2 ? (index == 0 ? "" : index == 2 ? "\\STALE-EMPTY" : path) : path)")
            }
            try Data(TestCFB([("Board6/Data", props("|LAYER1NAME=Top")), ("Components6/Data", components),
                ("Tracks6/Data", copper ? paths.indices.flatMap(track) : [])]).bytes).write(to: folder.appending(path: "Board\(board).PcbDoc"))
            text += "[Document\(names.count + board)]\nDocumentPath=Board\(board).PcbDoc\n"
        }
        if duplicate { text += "[Document\(names.count + boards + 1)]\nDocumentPath=Board1.PcbDoc\n" }
        try Data(text.utf8).write(to: file)
        if notFitted {
            let document = try ProjectDocument(contentsOf: file).creatingVariant("Lite")
            try document.originalData.write(to: file)
            let editor = ProjectParameterEditingSession.openProject(at: file, document: document)
            for part in [first, second] {
                _ = try await editor.editVariant(.unfit("Lite", designator: part.reference, path: part.uniqueIDPath), base: await editor.current.token)
            }
            try await editor.save()
        }
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        await model.openProject(file)
        try await until { model.projects.first?.snapshot != nil }
        if notFitted { model.selectVariant("Lite", of: file); try await until { model.projects.first?.compiled?.variant == "Lite" } }
        return (model, folder)
    }
    private func select(_ model: BoardViewModel, reference: String, secondUnit: Bool = false) async throws -> SheetViewer {
        let project = try #require(model.projects.first), compiled = try #require(project.compiled)
        let parts = compiled.components.filter { $0.reference == reference }
        let part = try #require(secondUnit ? parts.last : parts.first)
        let input = try #require(project.snapshot?.sheets.first { $0.document == part.id.document })
        var tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.path == input.path })
        if let copy = SheetCopy(compiled.instances[part.instance]) { tab = DocumentTab(copy: copy, of: tab) }
        model.open(tab)
        let viewer = try #require(model.viewers[tab]); await viewer.waitUntilLoaded(); viewer.select(part.id)
        return viewer
    }
    @Test(.hostedWindow, .enabled(if: shotsEnabled)) func navigationAndPCBPropertiesLightDarkScreenshots() async throws {
        let (model, folder) = try await fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try await select(model, reference: "U1", secondUnit: true)
        for (scheme, name) in [(ColorScheme.light, "light"), (.dark, "dark")] {
            try await shot(EditorShell(model: model), size: .init(width: 1180, height: 820), name: "navigation-part-\(name)", scheme: scheme)
        }
        model.showSelectedPartInPCB(); await model.pcbNavigationTask?.value
        for (scheme, name) in [(ColorScheme.light, "light"), (.dark, "dark")] {
            try await shot(EditorShell(model: model), size: .init(width: 1180, height: 820), name: "navigation-pcb-\(name)", scheme: scheme)
        }
        #expect(await model.closeAll())
    }

    @Test(.hostedWindow, .enabled(if: shotsEnabled)) func boardChooserGeneratedScreenshot() async throws {
        let (model, folder) = try await fixture(boards: 2)
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try await select(model, reference: "U1")
        model.showSelectedPartInPCB(); await model.pcbNavigationTask?.value
        let request = try #require(model.pcbNavigation)
        try await shot(PCBComponentChooser(request: request, model: model), size: .init(width: 620, height: 540), name: "pcb-destination-choice")
        model.pcbNavigation = nil; #expect(await model.closeAll())
    }
}
