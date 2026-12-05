import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Synchronization
import Testing
import SwiftiumEditorWorkspace
import SwiftiumEditorSchematic

/// Sheet A: R2 pin 1 on a power port.
private func sheetA(power: String = "VCC") -> String {
    "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=3\n|RECORD=31\n|RECORD=1|UNIQUEID=AAAAAAAA\n"
        + "|RECORD=34|OWNERINDEX=1|TEXT=R2\n|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1\n"
        + "|RECORD=17|TEXT=\(power)|LOCATION.X=10|LOCATION.Y=0\n"
}

/// A project: Top places Ch twice (channels CH1, CH2), sheet A, an Output Job.
@MainActor private func openFixture() async throws -> (BoardViewModel, BoardViewModel.OpenProject, URL) {
    let folder = try writeFixture()
    let model = BoardViewModel()
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    let opened = try #require(model.projects.first)
    #expect(await until { model.projects.first?.compiled != nil })
    return (model, opened, folder)
}

private func writeFixture() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n"
    func symbol(_ uid: String, _ name: String, owner: Int) -> String {
        "|RECORD=15|UNIQUEID=\(uid)\n|RECORD=32|OWNERINDEX=\(owner)|TEXT=\(name)\n|RECORD=33|OWNERINDEX=\(owner)|TEXT=Ch.SchDoc\n"
    }
    try binarySchematic(header + symbol("SSSSSSS1", "CH1", owner: 1) + symbol("SSSSSSS2", "CH2", owner: 4)).write(to: folder.appending(path: "Top.SchDoc"))
    try Data((header + "|RECORD=1|UNIQUEID=RRRRRRRR\n|RECORD=34|OWNERINDEX=1|TEXT=R1\n").utf8).write(to: folder.appending(path: "Ch.SchDoc"))
    try binarySchematic(sheetA()).write(to: folder.appending(path: "A.SchDoc"))
    try Data("[OutputGroup1]\nName=Fab\n".utf8).write(to: folder.appending(path: "J.OutJob"))
    try Data(("[Design]\n" + ["Top.SchDoc", "Ch.SchDoc", "A.SchDoc", "J.OutJob"].enumerated()
        .map { "[Document\($0 + 1)]\nDocumentPath=\($1)\n" }.joined()).utf8).write(to: folder.appending(path: "P.PrjPcb"))
    return folder
}

@MainActor private func until(_ done: () -> Bool) async -> Bool {
    for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(25)) }
    return done()
}

private func tab(_ name: String, of project: BoardViewModel.OpenProject) throws -> DocumentTab {
    try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.file == name })
}

private func texts(_ scene: PCBScene?) -> Set<String> {
    Set(scene?.objects.compactMap { if case let .text(t) = $0.geometry { t.text } else { nil } } ?? [])
}

private struct ReplaceSheet: Command {
    let text: String
    func apply(to document: SchematicDocument) throws(CommandError) -> SchematicDocument {
        do { return try schematicEdit(document, showing: text) } catch { throw .refused(reason: "\(error)") }
    }
}

/// An edit of a sheet (as a command or an external client would make it) reaches the open tab and the compiled project
/// by itself: the app subscribes to the project session's publications.
@MainActor @Test(.isolatedSettings) func anEditReachesTheOpenSheetTab() async throws {
    let (model, project, folder) = try await openFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let sheet = try tab("A.SchDoc", of: project)
    model.open(sheet)
    let viewer = try #require(model.viewers[sheet])
    #expect(await until { texts(viewer.scene).contains("VCC") })
    let revision = viewer.revision

    let session = try await project.session.schematic(at: sheet.path)
    try await session.apply(Transaction("rename", base: await session.current.token, commands: [ReplaceSheet(text: sheetA(power: "VDD"))]))
    #expect(await until { texts(viewer.scene).contains("VDD") && model.projects[0].compiled?.net(ofPin: "R2.1")?.name == "VDD" })
    #expect(!texts(viewer.scene).contains("VCC") && viewer.revision > revision)
}

/// An edit keeps the tab's selection (its IDs name the same records); a sheet replaced wholesale (reparsed, slots
/// reassigned: read again from disk, never a transaction) drops it, as its IDs would name other records now.
@MainActor @Test(.isolatedSettings) func anEditKeepsTheSelectionAndAReparsedSheetDropsIt() async throws {
    let (model, project, folder) = try await openFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let sheet = try tab("A.SchDoc", of: project)
    model.open(sheet)
    let viewer = try #require(model.viewers[sheet])
    #expect(await until { texts(viewer.scene).contains("VCC") })
    let part = try #require(viewer.schematic?.nodes.ids.first { viewer.schematic?.nodes[$0]?.record == .component })
    viewer.select(part)
    #expect(viewer.selection == [part])
    let session = try await project.session.schematic(at: sheet.path)
    try await session.apply(Transaction("rename", base: await session.current.token, commands: [ReplaceSheet(text: sheetA(power: "VDD"))]))
    #expect(await until { texts(viewer.scene).contains("VDD") })
    #expect(viewer.selection == [part])
    let reparsed = try SchematicDocument(data: binarySchematic(sheetA(power: "VDD"))).schematic
    #expect(SheetViewer.reconciled([part], from: viewer.schematic, to: reparsed).isEmpty)
}

/// Closing a tab cancels its load; the closed tab's answer is never published, also into a reopened tab of the same file.
@MainActor @Test(.isolatedSettings) func closingATabCancelsItsLoad() async throws {
    let (model, project, folder) = try await openFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let sheet = try tab("Top.SchDoc", of: project), job = try tab("J.OutJob", of: project)
    model.open(sheet); model.open(job)
    let viewer = try #require(model.viewers[sheet])
    model.closeTab(sheet); model.closeTab(job)
    #expect(viewer.isCancelled && model.viewers[sheet] == nil)
    // The shared scene is built anyway (other tabs and Net Probe use it); the closed viewer and tab stay empty.
    _ = try await project.session.sheetScene(at: sheet.path, variant: nil)
    try await Task.sleep(for: .milliseconds(200))
    #expect(viewer.scene == nil && model.outputs[job] == nil)
    model.open(job)
    // This job has no [OutputJobFile]: the tab's load finishes with the reader's refusal.
    #expect(await until { model.outputs[job].map { $0.job != nil || $0.failure != nil } == true })
}

/// The navigator lists a channel sheet's copies; a copy tab draws its own physical designators, the file its logical ones,
/// and a Net Probe tile of a copy opens that copy.
@MainActor @Test(.isolatedSettings) func channelCopyTabsDrawTheirOwnDesignators() async throws {
    let (model, project, folder) = try await openFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = try tab("Ch.SchDoc", of: project)
    let copies = model.copyTabs(of: file, placedBy: "Top.SchDoc")
    #expect(copies.map(\.symbol) == ["CH1", "CH2"] && copies.map(\.tab.name) == ["Ch.SchDoc (A)", "Ch.SchDoc (B)"])
    #expect(model.copyTabs(of: try tab("A.SchDoc", of: project), placedBy: nil).isEmpty)
    let second = try #require(copies.last).tab
    model.open(file); model.open(second)
    let fileViewer = try #require(model.viewers[file]), copyViewer = try #require(model.viewers[second])
    #expect(await until { texts(copyViewer.scene).contains("R1_CH2") && texts(fileViewer.scene).contains("R1") })
    #expect(!texts(copyViewer.scene).contains("R1") && copyViewer.instance != nil)
    let instance = try #require(model.projects[0].compiled?.instance(copy: "\\SSSSSSS2", sheet: "Ch.SchDoc"))
    #expect(model.sheetTab(instance: instance, in: project.url) == second)
}

/// Closing the window (the view model goes away) cancels its subscriptions: the project session and everything it caches
/// are released, and its publication streams finish.
@MainActor @Test(.isolatedSettings) func closingTheWindowReleasesTheProjectSession() async throws {
    weak var released: ProjectSession?
    let ended = Mutex(false)
    do {
        let (model, project, folder) = try await openFixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        released = project.session
        let stream = await project.session.publications()
        Task.detached { for await _ in stream {}; ended.withLock { $0 = true } }
        let sheet = try tab("A.SchDoc", of: project)
        model.open(sheet)
        #expect(await until { model.viewers[sheet]?.scene != nil })
    }
    #expect(await until { released == nil && ended.withLock { $0 } })
}

/// The app follows a project from its opening: the subscription is registered before the project is shown, so no
/// publication between reading the session and subscribing is lost.
@MainActor @Test(.isolatedSettings) func theProjectIsFollowedFromItsOpening() async throws {
    let folder = try writeFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = BoardViewModel()
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    let session = try #require(model.projects.first).session
    #expect(await session.hasSubscribers)
}

/// A part cross-selected on a copy tab keeps naming its copy when a recompile renumbers the copies (a channel inserted before
/// it): the copy is looked up by its path in the incoming compile. When the copy is gone, the selection clears; it never
/// moves to another copy.
@MainActor @Test(.isolatedSettings) func aCopyTabsCrossSelectionFollowsItsCopyAcrossARecompile() async throws {
    let (model, project, folder) = try await openFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let second = try #require(model.copyTabs(of: try tab("Ch.SchDoc", of: project), placedBy: "Top.SchDoc").last).tab
    model.open(second)
    let viewer = try #require(model.viewers[second])
    #expect(await until { viewer.scene != nil })
    let part = try #require(model.projects[0].compiled?.components.first { $0.designator == "R1_CH2" }?.id)
    viewer.select(part)
    #expect(model.crossSelections[model.projects[0].url]?.designator == "R1_CH2")

    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n"
    func symbol(_ uid: String, _ name: String, owner: Int) -> String {
        "|RECORD=15|UNIQUEID=\(uid)\n|RECORD=32|OWNERINDEX=\(owner)|TEXT=\(name)\n|RECORD=33|OWNERINDEX=\(owner)|TEXT=Ch.SchDoc\n"
    }
    let top = try await project.session.schematic(at: try #require(project.session.sheets.first).path)
    try await top.apply(Transaction("insert", base: await top.current.token, commands: [ReplaceSheet(text: header + symbol("SSSSSSS0", "CH0", owner: 1)
        + symbol("SSSSSSS1", "CH1", owner: 4) + symbol("SSSSSSS2", "CH2", owner: 7))]))
    #expect(await until { model.projects[0].compiled?.instances.count == 5 })
    #expect(model.crossSelections[model.projects[0].url]?.designator == "R1_CH2")
    try await top.apply(Transaction("remove", base: await top.current.token,
                                    commands: [ReplaceSheet(text: header + symbol("SSSSSSS0", "CH0", owner: 1) + symbol("SSSSSSS1", "CH1", owner: 4))]))
    #expect(await until { model.projects[0].compiled?.instances.count == 4 })
    #expect(model.crossSelections[model.projects[0].url] == nil)
}

/// A recompile that fails (sheet A read again from damaged bytes) is shown, not swallowed: the project keeps its last good
/// compile marked stale with the reason, and the next good compile clears it.
@MainActor @Test(.isolatedSettings) func aFailedRecompileKeepsTheLastGoodCompileMarkedStale() async throws {
    let (model, opened, folder) = try await openFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let good = try #require(model.projects.first?.snapshot?.id), a = try tab("A.SchDoc", of: opened).path
    await model.background.wait(for: "warm-up " + opened.url.path)
    await opened.session.evict(keeping: [])
    try #require(await opened.session.isOpen(a) == false)
    try Data("not a schematic".utf8).write(to: URL(filePath: a))
    _ = try? await opened.session.schematic(at: a)
    await opened.session.select(variant: nil)
    #expect(await until { model.projects.first?.compileFailure != nil })
    #expect(model.projects.first?.isStale == true && model.projects.first?.snapshot?.id == good)
    try binarySchematic(sheetA()).write(to: URL(filePath: a))
    await opened.session.select(variant: nil)
    #expect(await until { model.projects.first?.compileFailure == nil })
    #expect(model.projects.first?.snapshot?.id != good && model.projects.first?.isStale == false)
}

/// A sheet damaged on disk while evicted fails when its tab opens it again: the failure reaches the project (no forced
/// compile), which recompiles, publishes the failure and keeps the last good nets marked stale.
@MainActor @Test(.isolatedSettings) func aSheetDamagedWhileEvictedFailsTheCompileWhenItsTabOpens() async throws {
    let (model, opened, folder) = try await openFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let good = try #require(model.projects.first?.snapshot?.id), a = try tab("A.SchDoc", of: opened)
    await model.background.wait(for: "warm-up " + opened.url.path)
    await opened.session.evict(keeping: [])
    try #require(await opened.session.isOpen(a.path) == false)
    try Data("not a schematic".utf8).write(to: URL(filePath: a.path))
    model.open(a)
    #expect(await until { model.viewers[a]?.error != nil })
    #expect(await until { model.projects.first?.compileFailure?.contains("A.SchDoc") == true })
    #expect(model.projects.first?.isStale == true && model.projects.first?.snapshot?.id == good)
}

/// A sheet deleted while evicted fails when its tab opens it again: the failure reaches the project, which recompiles,
/// publishes the failure and keeps the last good nets marked stale.
@MainActor @Test(.isolatedSettings) func aSheetDeletedWhileEvictedFailsTheCompileWhenItsTabOpens() async throws {
    let (model, opened, folder) = try await openFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let good = try #require(model.projects.first?.snapshot?.id), a = try tab("A.SchDoc", of: opened)
    await model.background.wait(for: "warm-up " + opened.url.path)
    await opened.session.evict(keeping: [])
    try #require(await opened.session.isOpen(a.path) == false)
    try FileManager.default.removeItem(at: URL(filePath: a.path))
    model.open(a)
    #expect(await until { model.viewers[a]?.error != nil })
    #expect(await until { model.projects.first?.compileFailure?.contains("A.SchDoc") == true })
    #expect(model.projects.first?.isStale == true && model.projects.first?.snapshot?.id == good)
}

/// Linked images read again in place (access granted) keep a sheet tab's selection: the new version has the same tables.
@MainActor @Test(.isolatedSettings) func aLinkedImageRefreshKeepsTheSelection() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try Data((sheetA() + "|RECORD=30|LOCATION.X=100|LOCATION.Y=100|CORNER.X=300|CORNER.Y=300|FILENAME=Logo.png\n").utf8).write(to: folder.appending(path: "A.SchDoc"))
    try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n".utf8).write(to: folder.appending(path: "P.PrjPcb"))
    let project = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore())
    let path = try #require(project.sheets.first).path, before = try await project.sheetScene(at: path, variant: nil).schematic
    let part = try #require(before.nodes.ids.first { before.nodes[$0]?.record == .component })
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: folder.appending(path: "Logo.png"))
    await project.retryLinkedResources()
    let after = try await project.sheetScene(at: path, variant: nil).schematic
    #expect(after.imageAssets["Logo.png"] != nil && SheetViewer.reconciled([part], from: before, to: after) == [part])
}
