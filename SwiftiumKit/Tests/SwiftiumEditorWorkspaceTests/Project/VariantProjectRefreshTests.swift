import CoreGraphics
import AltiumFormats
import SwiftiumEditor
import SwiftiumEditorLibrary
import Dispatch
import SwiftiumEditorWorkspace
import SwiftiumEditorSchematic
import SwiftiumEditorPCB
import Synchronization
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorSchematic

@MainActor private final class VariantCompileGate {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private(set) var reached = false
    func pause() async {
        guard !released else { return }
        reached = true
        await withCheckedContinuation { waiting.append($0) }
    }
    func resume() { released = true; let pending = waiting; waiting = []; pending.forEach { $0.resume() } }
}

/// Model-driven hosted checks run on Mac and iPad without the deferred accessibility discovery harness.
@MainActor @Suite(.serialized) struct VariantProjectRefreshTests {
    private func fixture(count: Int = 1, pcbData: Data? = nil) async throws -> (BoardViewModel, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "qb3-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try writeVariantEditorFixture(in: folder, count: count)
        let file = folder.appending(path: "P.PrjPcb"), pcb = folder.appending(path: "B.PcbDoc"), library = folder.appending(path: "L.SchLib")
        try (pcbData ?? PCBViewerFixture.board()).write(to: pcb)
        try LibraryFixture.schematic(unknown: false).write(to: library)
        let project = try await ProjectSession.open(file, store: DocumentStore())
        let document = try await ProjectFile.add(pcb, to: file, document: project.document)
        _ = try await ProjectFile.add(library, to: file, document: document)
        await project.close()
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        await model.openProject(file)
        for reference in try #require(model.projects.first).references {
            if let tab = DocumentTab(project: file, reference: reference) { model.open(tab) }
        }
        model.selectVariant("Lite", of: file)
        model.open(DocumentTab(variantsOf: file))
        try await wait {
            model.projects.first?.compiled?.variant == "Lite" && model.projects.first?.variantMatrix != nil &&
                model.viewers.values.allSatisfy { $0.scene != nil && !$0.isLoading } &&
                model.pcbViewers.values.allSatisfy { $0.board != nil && !$0.isLoading } &&
                model.libraryViewers.values.allSatisfy { !$0.isLoading }
        }
        return (model, file)
    }
    private func wait(_ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(done())
    }

    @Test(.isolatedSettings) func variantEditsAndHistoryKeepViewersCameraAndManagerThroughCompile() async throws {
        let (model, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let sheet = try #require(model.viewers.values.first), pcb = try #require(model.pcbViewers.values.first)
        let library = try #require(model.libraryViewers.values.first)
        let row = try #require(model.projects[0].variantMatrix?.components.first)
        let part = try #require(sheet.schematic?.nodes.ids.first { sheet.schematic?.nodes[$0]?.record == .component })
        sheet.select(part)
        let document = try #require(pcb.model?.document)
        let camera = PCBViewState(center: .init(x: 3_000_000, y: 4_000_000), ticksPerPixel: 12_345, flipped: true)
        pcb.controls.retainedCamera = (document, camera, 7, 2.5, 4)
        let pcbRevision = pcb.revision
        let order = [KeyPathComparator(\VariantMatrix.Component.comment, comparator: .localizedStandard, order: .reverse)]
        model.variantViewStates[file] = .init(selection: row.id, filter: "R1", differencesOnly: true, order: order, scrollAnchor: row.id, initialized: true)
        let original = model.projects[0].session
        let canonicalSheet = try await original.sheetEditor(at: sheet.tab.path), canonicalPCB = try await original.pcb(at: pcb.tab.path)

        func change(_ edit: VariantEdit?, history: Bool? = nil, expected: VariantMatrix.Fitting) async throws {
            let gate = VariantCompileGate()
            model.beforeProjectCompile = { await gate.pause() }
            defer { gate.resume(); model.beforeProjectCompile = nil }
            let snapshot = model.projects[0].snapshot?.id, matrix = model.projects[0].variantMatrix, sheetRevision = sheet.revision
            try #require(await model.editVariant(edit, project: file, history: history))
            try await wait { gate.reached }
            // Saving is finished; the prior matrix and scene remain usable during the delayed compile.
            #expect(!model.isLoading)
            #expect(model.projects[0].snapshot?.id == snapshot && model.projects[0].variantMatrix == matrix)
            #expect(sheet.revision == sheetRevision && sheet.scene != nil)
            let session = model.projects[0].session
            #expect(session !== original && pcb.project === session)
            #expect(try await session.sheetEditor(at: sheet.tab.path) === canonicalSheet)
            #expect(try await session.pcb(at: pcb.tab.path) === canonicalPCB)
            gate.resume()
            try await wait { model.projects[0].snapshot?.id != snapshot && sheet.revision > sheetRevision }
            #expect(model.projects[0].variantMatrix?.components.first?.fitting.first == expected)
            #expect(ObjectIdentifier(try #require(model.viewers[sheet.tab])) == ObjectIdentifier(sheet))
            #expect(ObjectIdentifier(try #require(model.pcbViewers[pcb.tab])) == ObjectIdentifier(pcb))
            #expect(model.libraryViewers[library.tab] === library)
            #expect(pcb.revision == pcbRevision && !pcb.isLoading)
            #expect(pcb.controls.retainedCamera?.document == document)
            #expect(pcb.controls.retainedCamera?.view.center == camera.center)
            #expect(pcb.controls.retainedCamera?.view.ticksPerPixel == camera.ticksPerPixel)
            #expect(pcb.controls.retainedCamera?.view.flipped == true)
            #expect(pcb.controls.retainedCamera?.zoom == 2.5 && pcb.controls.retainedCamera?.fit == 7 && pcb.controls.retainedCamera?.focus == 4)
            #expect(sheet.selection == [part])
            let state = try #require(model.variantViewStates[file])
            #expect(state.selection == row.id && state.filter == "R1" && state.differencesOnly && state.order == order && state.scrollAnchor == row.id)
            #expect(state.rows(try #require(model.projects[0].variantMatrix)).contains { $0.id == row.id })
            #expect(model.projects[0].selectedVariant == "Lite")
        }
        try await change(.fit("Lite", designator: row.reference, path: row.uniqueID), expected: .fitted)
        try await change(.unfit("Lite", designator: row.reference, path: row.uniqueID), expected: .notFitted)
        try await change(nil, history: false, expected: .fitted)
        try await change(nil, history: true, expected: .notFitted)
        #expect(await model.saveVariants(file))
        #expect(await model.closeAll())
    }

    @Test(.isolatedSettings) func savedBoardHighlightRetainsVariantBodiesAndProjectColorsAndClears() async throws {
        func le(_ n: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: n >> ($0 * 8)) } }
        func props(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + Array(text.utf8) + [0] }
        var header: [UInt8] = [57, 12, 0] + [UInt8](repeating: 255, count: 10) + [UInt8](repeating: 0, count: 5)
        header[7] = 0; header[8] = 0
        let points: [Double] = [0, 0, 100_000, 0, 100_000, 100_000]
        let body = header + props("|V7_LAYER=MECHANICAL1|OVERALLHEIGHT=100mil") + le(3)
            + points.flatMap { value in (0..<8).map { UInt8(truncatingIfNeeded: value.bitPattern >> ($0 * 8)) } }
        let data = Data(TestCFB([("Board6/Data", props("|LAYER1NAME=Top|LAYER57NAME=Mechanical1")),
                                 ("Components6/Data", props("|LAYER=TOP|SOURCEDESIGNATOR=R1|UNIQUEID=ABCDEFGH")),
                                 ("ComponentBodies6/Data", [12] + le(body.count) + body)]).bytes)
        let (model, file) = try await fixture(pcbData: data)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let pcb = try #require(model.pcbViewers.values.first)
        let row = try #require(model.projects[0].variantMatrix?.components.first)
        try #require(await model.editVariant(.unfit("Lite", designator: row.reference, path: row.uniqueID), project: file))
        try await wait { model.projects[0].variantMatrix?.components.first?.fitting.first == .notFitted && !pcb.hiddenBodies3D.isEmpty }
        let hidden = pcb.hiddenBodies3D, color = SceneColor(red: 1, green: 0, blue: 0)
        model.setColor(color, forNet: "CUSTOM", in: file)
        model.highlight(net: "PREVIOUS", in: file)
        model.highlight(nets: ["RAW"], onPCB: pcb.tab)
        #expect(pcb.hiddenBodies3D == hidden && pcb.netStyle.compiled?.variant == "Lite" && pcb.netStyle.compiledBoard)
        #expect(pcb.netStyle.colors.values.contains(color) && pcb.netStyle.rawPCBHighlight)
        pcb.controls.onClearHighlight?()
        #expect(pcb.netStyle.highlighted.isEmpty && model.projects[0].highlightedNets.isEmpty)
        #expect(pcb.hiddenBodies3D == hidden && pcb.netStyle.colors.values.contains(color))
        try #require(await model.saveVariants(file))
        #expect(await model.closeAll())
    }


    @Test(.isolatedSettings) func first3DOpenAfterParameterSavePublishesBeforeSTEPFinishes() async throws {
        installTestBoard3DLoader()
        let (model, file) = try await fixture()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let pcb = try #require(model.pcbViewers.values.first)
        #expect(pcb.board3D.scene == nil)
        let editor = try #require(await model.projectParameterEditor(for: file)), revision = pcb.revision
        try #require(await model.saveProjectParameters(file, editor: editor, rows: [.init(name: "Revision", value: "First")], base: await editor.current.token))
        try await wait { pcb.revision > revision && !pcb.isLoading }
        #expect(pcb.board3D.scene == nil)
        let source = try await pcb.project.input3D(at: pcb.tab.path).input
        var parameters = source.parameters
        parameters.bodies[0] = .init(modelType: 1, modelID: "delayed")
        let requested = Mutex(false), release = DispatchSemaphore(value: 0)
        let input = PCB3DInput(board: source.board, parameters: parameters, stepPayload: .success { _ in
            requested.withLock { $0 = true }; release.wait(); return Data()
        })
        let building = Task { await pcb.board3D.build { input } }
        defer { release.signal() }
        // A blocked STEP read keeps the early board and its model count observable.
        try await wait { requested.withLock { $0 } && pcb.board3D.scene != nil && pcb.board3D.progress?.total == 1 }
        #expect(pcb.board3D.progress?.loaded == 0 && pcb.board3D.error == nil)
        release.signal(); await building.value
        #expect(pcb.board3D.scene != nil && pcb.board3D.progress == nil && pcb.board3D.error == nil)
        #expect(await model.closeAll())
    }
}

extension VariantProjectRefreshTests {
}
