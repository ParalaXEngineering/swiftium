import AltiumFormats
import Foundation
import Testing
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import SwiftiumEditor
import SwiftiumEditorSchematic
import SwiftiumEditorLibrary
import SwiftiumEditorWorkspace

/// Update from Library's review: the first component shows on open with every change checked; toggles, Select none / all, the
/// counts and the apply title follow; the symbol scenes build; Apply leaves the unchecked change as on the sheet (one undo step).
@MainActor @Test func theReviewAppliesOnlyTheCheckedChanges() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try LibraryFixture.schematicAlternate().write(to: folder.appending(path: "L.SchLib"))
    try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=AAAAAAAA|LIBREFERENCE=Alternate|SOURCELIBRARYNAME=L.SchLib|PARTCOUNT=2|CURRENTPARTID=1|COMPONENTDESCRIPTION=Old",
                          "|RECORD=34|OWNERINDEX=1|TEXT=C1", "|RECORD=41|OWNERINDEX=1|NAME=Capacitance|TEXT=100uF"]).write(to: folder.appending(path: "S.SchDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=S.SchDoc\n[Document2]\nDocumentPath=L.SchLib\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore())
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.path.hasSuffix("S.SchDoc") })
    let viewer = SheetViewer(tab: tab)
    viewer.load(from: project, variant: nil); await viewer.waitUntilLoaded()
    let sheet = try #require(viewer.schematic), part = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .component })
    viewer.select(part)
    let box = PlanBox()
    viewer.reviewLibraryUpdate = { box.plan = $0 }
    await viewer.updateSelectionFromLibrary()
    let review = LibraryUpdateReview(plan: try #require(box.plan), viewer: viewer)
    let component = try #require(review.component), ids = component.changes.map(\.id)
    #expect(review.selected == review.plan?.components.first?.id)
    #expect(ids.contains("description") && ids.contains("parameter:CAPACITANCE"))
    #expect(review.checked == ids.count && review.total == ids.count && review.applyTitle == "Apply \(ids.count) Changes" && review.skipping.isEmpty)
    review.toggle("description", of: component.id)
    #expect(!review.isChecked("description", of: component.id) && review.checked == ids.count - 1 && review.skipping == [component.id: ["description"]])
    review.checkAll(false)
    #expect(review.checked == 0 && review.applyTitle == "Update Drawings Only" && review.skipping == [component.id: Set(ids)])
    review.checkAll(true)
    #expect(review.checked == ids.count && review.skipping.isEmpty)
    review.toggle("description", of: component.id)
    for _ in 0..<500 where review.before == nil || review.after == nil { try await Task.sleep(for: .milliseconds(10)) }
    #expect(review.before != nil && review.after != nil)
    let editor = try await project.sheetEditor(at: tab.path)
    #expect(await !editor.state().dirty)
    await review.apply()
    await review.close()
    let updated = await editor.current.document.schematic
    let capacitance = updated.drawingOrder.compactMap { updated.nodes[$0] }.first { $0.parent == part && $0.record == .parameter && $0.properties["NAME"] == "Capacitance" }
    #expect(updated.nodes[part]?.properties["COMPONENTDESCRIPTION"] == "Old" && capacitance?.content == .text("120uF"))
    let steps = await editor.state().undoCount
    #expect(steps == 1 && viewer.error == nil)
    await project.close()
}

@MainActor private final class PlanBox { var plan: LibraryUpdatePlan? }

/// A generated project: `A.SchDoc` with C1 and C2 (`Alternate` of `L.SchLib`, description `Old`, Capacitance 100uF) and X1 without a
/// source library, `B.SchDoc` with C3 (`parts`: false, both sheets empty), the SchLib last.
@MainActor private func twoSheetProject(parts: Bool = true) async throws -> (folder: URL, model: BoardViewModel) {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try LibraryFixture.schematicAlternate().write(to: folder.appending(path: "L.SchLib"))
    func part(_ index: Int, _ designator: String) -> [String] {
        ["|RECORD=1|UNIQUEID=PART\(designator)|LIBREFERENCE=Alternate|SOURCELIBRARYNAME=L.SchLib|PARTCOUNT=2|CURRENTPARTID=1|COMPONENTDESCRIPTION=Old",
         "|RECORD=34|OWNERINDEX=\(index)|TEXT=\(designator)", "|RECORD=41|OWNERINDEX=\(index)|NAME=Capacitance|TEXT=100uF"]
    }
    let loose = ["|RECORD=1|UNIQUEID=PARTX1|LIBREFERENCE=Loose|PARTCOUNT=2|CURRENTPARTID=1", "|RECORD=34|OWNERINDEX=7|TEXT=X1"]
    try schematicFixture(["|RECORD=31"] + (parts ? part(1, "C1") + part(4, "C2") + loose : [])).write(to: folder.appending(path: "A.SchDoc"))
    try schematicFixture(["|RECORD=31"] + (parts ? part(1, "C3") : [])).write(to: folder.appending(path: "B.SchDoc"))
    let url = folder.appending(path: "P.PrjPcb")
    try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n[Document3]\nDocumentPath=L.SchLib\n".utf8).write(to: url)
    let model = BoardViewModel(); await model.openProject(url)
    for _ in 0..<1000 where model.projects.first?.compiled == nil { try await Task.sleep(for: .milliseconds(10)) }
    return (folder, model)
}

/// Design > Update All From Libraries: the review lists one component with its three parts on both sheets and X1 (no source) as
/// skipped; Apply updates both sheets, the open tab follows; each sheet's undo reverts only that sheet in one step.
@MainActor @Test(.isolatedSettings) func updateAllFromLibrariesReviewsAndUpdatesEverySheet() async throws {
    let (folder, model) = try await twoSheetProject()
    defer { try? FileManager.default.removeItem(at: folder) }
    let command = try #require(EditorCommand.all.first { $0.id == "updateAllFromLibraries" }), context = CommandContext(model: model)
    let project = try #require(model.projects.first)
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.path.hasSuffix("A.SchDoc") })
    model.open(tab)
    let viewer = try #require(model.viewers[tab]); await viewer.waitUntilLoaded()
    #expect(command.isAvailable(context) && command.isEnabled(context))
    command.run(context)
    let review = try #require(model.libraryUpdate)
    #expect(!command.isEnabled(context))
    #expect(review.state == .scanning && review.plan == nil)
    for _ in 0..<1000 where review.state == .scanning { try await Task.sleep(for: .milliseconds(10)) }
    let plan = try #require(review.plan)
    #expect(review.state == .review && plan.components.count == 1 && plan.skipped == ["A.SchDoc: X1: no source library is recorded."])
    let component = try #require(review.component)
    #expect(component.instances.count == 3 && Set(component.instances.map { URL(filePath: $0.sheet).lastPathComponent }) == ["A.SchDoc", "B.SchDoc"])
    await review.apply(); await review.close(); model.libraryUpdate = nil
    #expect(model.error == nil)
    let session = project.session
    let a = try await session.sheetEditor(at: folder.appending(path: "A.SchDoc").path), b = try await session.sheetEditor(at: folder.appending(path: "B.SchDoc").path)
    func capacitance(_ sheet: Schematic, _ designator: String) -> SchematicNode? {
        guard let id = SchematicObjects(sheet).components.first(where: { $0.designator == designator })?.id else { return nil }
        return sheet.drawingOrder.compactMap { sheet.nodes[$0] }.first { $0.parent == id && $0.record == .parameter && $0.properties["NAME"] == "Capacitance" }
    }
    let (sheetA, sheetB) = (await a.current.document.schematic, await b.current.document.schematic)
    #expect(["C1", "C2"].allSatisfy { capacitance(sheetA, $0)?.content == .text("120uF") } && capacitance(sheetB, "C3")?.content == .text("120uF"))
    #expect(SchematicObjects(sheetA).components.first { $0.designator == "X1" }?.libraryReference == "Loose")
    let (stepsA, stepsB) = (await a.state().undoCount, await b.state().undoCount)
    #expect(stepsA == 1 && stepsB == 1)
    for _ in 0..<500 where viewer.schematic.map({ capacitance($0, "C1")?.content }) != .text("120uF") { try await Task.sleep(for: .milliseconds(10)) }
    #expect(viewer.schematic.flatMap { capacitance($0, "C1") }?.content == .text("120uF"))
    // Everything is updated now: the next scan ends up to date and still lists the skipped part.
    command.run(context)
    let again = try #require(model.libraryUpdate)
    for _ in 0..<1000 where again.state == .scanning { try await Task.sleep(for: .milliseconds(10)) }
    #expect(again.state == .upToDate && again.plan?.skipped == ["A.SchDoc: X1: no source library is recorded."])
    model.libraryUpdate = nil
    _ = try await b.undo()
    let (undoneA, undoneB) = (await a.current.document.schematic, await b.current.document.schematic)
    #expect(capacitance(undoneB, "C3")?.content == .text("100uF") && capacitance(undoneA, "C1")?.content == .text("120uF"))
    _ = try await a.undo()
    #expect(capacitance(await a.current.document.schematic, "C2")?.content == .text("100uF"))
    #expect(await model.closeAll())
}

/// A scan that refuses ends in `.failed`.
@MainActor @Test(.isolatedSettings) func scanningReviewEndsInFailed() async throws {
    let failed = LibraryUpdateReview { _, _ in }
    #expect(failed.state == .scanning)
    failed.fail("Nothing to update")
    #expect(failed.state == .failed("Nothing to update") && failed.plan == nil)
}

/// The command is disabled with no project and with a project whose sheets have no placed part.
@MainActor @Test(.isolatedSettings) func updateAllFromLibrariesNeedsPlacedParts() async throws {
    let command = try #require(EditorCommand.all.first { $0.id == "updateAllFromLibraries" })
    let empty = BoardViewModel()
    #expect(!command.isAvailable(CommandContext(model: empty)) && !command.isEnabled(CommandContext(model: empty)))
    let (folder, model) = try await twoSheetProject(parts: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    #expect(model.projects.first?.compiled != nil)
    #expect(command.isAvailable(CommandContext(model: model)) && !command.isEnabled(CommandContext(model: model)))
    #expect(await model.closeAll())
}

/// Show in Library through the model (the finding that a found row still showed "Cannot open"): a part of an installed Local
/// SQLite opens the catalog on the row's component page and leaves the error banner empty; a part whose row is gone opens it too
/// and says so in one line.
@MainActor @Test(.isolatedSettings) func showInLibraryOpensTheRowWithoutABannerAndNamesAGoneRow() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let catalog = try CatalogFixture.make(directory: folder.appending(path: "lib"))
    defer { try? FileManager.default.removeItem(at: folder) }
    var records = ["|RECORD=31"]
    for (designator, key) in [("U1", "DUP"), ("U2", "NOPE")] {
        let owner = records.count
        records += ["|RECORD=1|UNIQUEID=\(designator)AAAAAA|SOURCELIBRARYNAME=catalog.sqlite|LIBREFERENCE=CAP|DATABASETABLENAME=Parts|DESIGNITEMID=\(key)", "|RECORD=34|OWNERINDEX=\(owner)|TEXT=\(designator)"]
    }
    try schematicFixture(records).write(to: folder.appending(path: "S.SchDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=S.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let store = DocumentStore(), settings = LibrarySettingsModel(url: folder.appending(path: "libraries.json"))
    settings.catalogStore = store
    let entry = try await settings.configure(catalog)
    await settings.setEnabled(entry, true)
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: settings, store: store)
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    for _ in 0..<1000 where model.projects.first?.compiled == nil { try await Task.sleep(for: .milliseconds(10)) }
    let project = try #require(model.projects.first)
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.path.hasSuffix("S.SchDoc") })
    model.open(tab)
    let viewer = try #require(model.viewers[tab]); await viewer.waitUntilLoaded()
    let sheet = try #require(viewer.schematic)
    func show(_ designator: String) async throws {
        let part = try #require(SchematicObjects(sheet).components.first { $0.designator == designator }?.id)
        model.open(tab)  // the first call left the catalog tab selected
        viewer.select(part)
        #expect(model.canShowInLibrary)
        model.error = nil
        model.showInLibrary()
        await model.background.wait(for: "show-in-library")
    }
    try await show("U1")
    let opened = try #require(model.catalogs.values.first { !$0.isClosed })
    #expect(model.error == nil && opened.browserPage == .component && opened.selection != nil)
    try await show("U2")
    #expect(model.error == "Show in Library: NOPE is not in catalog.sqlite table Parts.")
    #expect(await model.closeAll())
}
