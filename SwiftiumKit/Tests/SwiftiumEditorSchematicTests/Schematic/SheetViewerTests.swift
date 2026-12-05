import Foundation
import Testing
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
@testable import SwiftiumEditorSchematic

// Moved from the hosted `SheetEditingTests` and `SheetSelectionTests` (its PCB half stays there).

/// Altium's 90 degree wiring mode: a corner between clicks that differ in both axes, horizontal first; straight runs stay.
@MainActor @Test func wireClicksTurnRightAngledCorners() {
    let points = [SchematicPoint(x: 0, y: 0), .init(x: 10, y: 5), .init(x: 10, y: 9), .init(x: 10, y: 9)]
    #expect(SheetViewer.orthogonal(points) == [.init(x: 0, y: 0), .init(x: 10, y: 0), .init(x: 10, y: 5), .init(x: 10, y: 9)])
}

/// A new version keeps the selection while the document is edited (its IDs name the same objects), drops what is gone, and
/// clears it when the document was replaced wholesale (a reparse reuses slots for other objects).
@Test func selectionsSurviveEditsAndClearOnReplacement() throws {
    var sheet = Schematic()
    let part = sheet.nodes.append(SchematicNode(recordKind: 1, properties: [:])), label = sheet.nodes.append(SchematicNode(recordKind: 25, properties: [:]))
    var edited = sheet
    try edited.nodes.remove(label)
    #expect(SheetViewer.reconciled([part, label], from: sheet, to: edited) == [part])
    var reparsed = Schematic(document: sheet.document)
    for kind in [1, 25] { reparsed.nodes.append(SchematicNode(recordKind: kind, properties: [:])) }
    #expect(SheetViewer.reconciled([part], from: sheet, to: reparsed).isEmpty)
}

#if DEBUG  // reads pickIndexBuilds, which exists only in Debug
/// DF-213: the press check, the gesture start and the pick of one click share one candidate index per scene.
@MainActor @Test func aClickBuildsTheCandidateIndexOncePerScene() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "S.SchDoc")
    try schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=A"]).write(to: file)
    let project = try await ProjectSession.open(document: file, store: DocumentStore())
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
    let viewer = SheetViewer(tab: tab)
    viewer.load(from: project, variant: nil); await viewer.waitUntilLoaded()
    #expect(viewer.scene != nil && viewer.pickIndexBuilds == 0)
    let p = ScenePoint(x: 100_000, y: 100_000)
    _ = viewer.controls.onRectangleBegin?(p, 10_000)
    _ = viewer.controls.onPick?(p, 1_000, false)
    _ = viewer.controls.onPick?(p, 2_000, false)
    #expect(viewer.pickIndexBuilds == 1)
    // A new scene drops it; the next click builds the index again.
    try schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=A", "|RECORD=25|TEXT=B"]).write(to: file)
    await project.close()
    let reopened = try await ProjectSession.open(document: file, store: DocumentStore())
    viewer.load(from: reopened, variant: nil); await viewer.waitUntilLoaded()
    _ = viewer.controls.onPick?(p, 1_000, false)
    #expect(viewer.pickIndexBuilds == 2)
    await reopened.close()
}
#endif

/// DF-59: the net hover reaches 4 view points at any zoom, never under 5 mil.
@Test func theHoverReachFollowsTheZoom() {
    #expect(SheetViewer.hoverReach(ticksPerPoint: 0) == 50_000)
    #expect(SheetViewer.hoverReach(ticksPerPoint: 1_000) == 50_000)
    #expect(SheetViewer.hoverReach(ticksPerPoint: 100_000) == 400_000)
}

/// PF5 preview: Update from Library hands the change list to its review and changes nothing; dropping it keeps the sheet; the
/// apply is one undo step.
@MainActor @Test func updateFromLibraryWaitsForTheReview() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try LibraryFixture.schematic(unknown: false).write(to: folder.appending(path: "L.SchLib"))
    try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=AAAAAAAA|LIBREFERENCE=Symbol|SOURCELIBRARYNAME=L.SchLib|PARTCOUNT=3|CURRENTPARTID=1",
                          "|RECORD=34|OWNERINDEX=1|TEXT=U1"]).write(to: folder.appending(path: "S.SchDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=S.SchDoc\n[Document2]\nDocumentPath=L.SchLib\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore())
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.path.hasSuffix("S.SchDoc") })
    let viewer = SheetViewer(tab: tab)
    viewer.load(from: project, variant: nil); await viewer.waitUntilLoaded()
    let sheet = try #require(viewer.schematic), part = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .component })
    viewer.select(part)
    let editor = try await project.sheetEditor(at: tab.path), before = await editor.current.token
    var reviewed: LibraryUpdatePlan?
    viewer.reviewLibraryUpdate = { reviewed = $0 }
    await viewer.updateSelectionFromLibrary()
    let plan = try #require(reviewed)
    #expect(plan.changed && !plan.components.isEmpty && viewer.error == nil)
    reviewed = nil
    let unchanged = await editor.current.token == before, clean = await !editor.state().dirty
    #expect(unchanged && clean)
    await viewer.applyLibraryUpdate(plan)
    let dirty = await editor.state().dirty
    #expect(dirty)
    // Updated, the part has no listed change: the list still goes to the review (it is lossy) and the apply still applies.
    viewer.select(part)
    await viewer.updateSelectionFromLibrary()
    let again = try #require(reviewed)
    #expect(!again.changed)
    let updated = await editor.current.token
    await viewer.applyLibraryUpdate(again)
    let applied = await editor.current.token != updated
    #expect(viewer.error == nil && applied)
    _ = try await editor.undo(); _ = try await editor.undo()
    #expect(await !editor.state().dirty)
    await project.close()
}

/// B1878: a reload (compile, version) landing after a failed save keeps "Save failed"; it clears any other error, and the
/// next successful save clears the banner.
@MainActor @Test func aReloadKeepsTheSaveFailure() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "S.SchDoc")
    try schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=A"]).write(to: file)
    let project = try await ProjectSession.open(document: file, store: DocumentStore())
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
    let viewer = SheetViewer(tab: tab)
    viewer.load(from: project, variant: nil); await viewer.waitUntilLoaded()
    #expect(await viewer.perform([.size(.a3)], label: "Change size"))
    let destination = URL(filePath: DocumentStore.locator(file.path))
    await SafeWrite.$checkpoint.withValue({ at, target in if target == destination && at == .write { throw POSIXError(.EIO) } }) {
        #expect(await !viewer.save())
    }
    #expect(viewer.error?.hasPrefix("Save failed") == true)
    viewer.load(from: project, variant: nil); await viewer.waitUntilLoaded()
    #expect(viewer.error?.hasPrefix("Save failed") == true)
    #expect(await viewer.save())
    #expect(viewer.error == nil)
    viewer.error = "Another error."
    viewer.load(from: project, variant: nil); await viewer.waitUntilLoaded()
    #expect(viewer.error == nil)
    await project.close()
}
