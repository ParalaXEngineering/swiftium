import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorPCB

@Test func rejectsDamagedBoards() async throws {
    let (folder, board) = try pcbProject(Array("not a compound file".utf8))
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder)
    await #expect(throws: (any Error).self) { try await BoardLoad.load(board, project: project) }
}

@Test func loadsBoardAndWaitsForIndex() async throws {
    let (folder, board) = try pcbProject(oneTrackBoard())
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder)
    let loaded = try await BoardLoad.load(board, project: project)
    #expect(loaded.problems.total == 0 && loaded.scene.objects.count == 1 && loaded.has3D)
    let session = try await project.pcb(at: board.path), current = await session.current
    #expect(loaded.version == current.token && loaded.model.document == current.document.board.document)
    #expect(await session.current.document.board.tracks.count == 1)
    let hits = try await session.run(derived: LayerRectQuery(
        layer: PcbLayer(0x0100_0001), rect: BoundingBox(minX: 0, minY: 0, maxX: 500, maxY: 500)))
    #expect(hits.count == 1)
}

/// An ASCII board has no 3D view but its model reaches the tab: real layer names in the Layers panel, and picking.
@MainActor @Test func asciiBoardTabsShowTheirLayerNames() async throws {
    let text = "|RECORD=Board|KIND=Protel_Advanced_PCB|LAYER1NAME=Top Layer|LAYER32NAME=Bottom Layer|\n"
        + "|RECORD=Track|LAYER=TOP|X1=0mil|Y1=0mil|X2=100mil|Y2=0mil|WIDTH=10mil|\n"
    let (folder, _) = try pcbProject(Array(text.utf8))
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder)
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
    let viewer = PcbViewer(tab: tab, project: project)
    for _ in 0..<400 where viewer.isLoading { try? await Task.sleep(for: .milliseconds(25)) }
    #expect(viewer.error == nil && viewer.board?.has3D == false && viewer.model != nil)
    #expect(viewer.name(of: PcbLayer(0x0100_0001)) == "Top Layer")
}

/// Editor-ux I5: new Settings mask defaults reach an open board tab of the same version (its scene and inspected model).
@MainActor @Test func aBoardTabTakesNewMaskDefaults() async throws {
    let text = "|RECORD=Board|KIND=Protel_Advanced_PCB|\n|RECORD=Pad|LAYER=TOP|X=0mil|Y=0mil|XSIZE=50mil|YSIZE=50mil|SHAPE=ROUND|HOLESIZE=0mil|NAME=1|\n"
    let (folder, _) = try pcbProject(Array(text.utf8))
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder)
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
    let viewer = PcbViewer(tab: tab, project: project)
    for _ in 0..<400 where viewer.model == nil { try? await Task.sleep(for: .milliseconds(25)) }
    let version = viewer.board?.version
    await project.useMaskDefaults(solder: 100_000, paste: 0); viewer.load()
    for _ in 0..<400 where viewer.model?.maskRules.suffix(2).map(\.expansion) != [100_000, 0] { try? await Task.sleep(for: .milliseconds(25)) }
    #expect(viewer.model?.maskRules.suffix(2).map(\.expansion) == [100_000, 0] && viewer.board?.version == version)
    // The 50 mil pad's solder mask opening, the widest object: 70 mil.
    #expect(viewer.board?.scene.bounds.width == 700_000)
}
