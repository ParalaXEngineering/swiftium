import AltiumFormats
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumEditorLibrary
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorWorkspace

/// A real (unsaved) edit, so the session publishes a new version: an identical document publishes none (`PcbEditingSession`).
private struct TouchBoard: Command {
    func apply(to document: PcbDocument) throws(CommandError) -> PcbDocument {
        do { return try document.applying([.ruleComment(.init(index: 0, kind: "Clearance", name: "Plain"), "touched")]) }
        catch { throw .refused(reason: "\(error)") }
    }
}

@MainActor @Test func maskDefaultsRebuildThreeDWithoutResettingTheCamera() async throws {
    installTestBoard3DLoader()
    let (folder, _) = try pcbProject(Array(PCBViewerFixture.maskBoard()))
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder)
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
    let viewer = PcbViewer(tab: tab, project: project)
    await viewer.waitUntilLoaded()
    var captures = 0
    viewer.input3DCheckpoint = { captures += 1 }
    await viewer.build3D()
    try #require(viewer.board3D.scene != nil)
    let version = viewer.board?.version, revision = viewer.revision
    viewer.board3D.view.orbit(dx: 0.7, dy: 0.2); viewer.board3D.view.pan(dx: 3, dy: -2)
    viewer.board3D.explode = 0.6; viewer.board3D.cameraInitialized = true
    let camera = viewer.board3D.view
    await project.useMaskDefaults(solder: 80_000, paste: 0)
    viewer.load(); await viewer.waitUntilLoaded()
    #expect(viewer.board?.version == version && viewer.revision > revision)
    #expect(viewer.board3D.scene != nil && viewer.board3D.view == camera && viewer.board3D.cameraInitialized)
    await viewer.build3D()
    #expect(captures == 2 && viewer.board3D.scene != nil && viewer.board3D.error == nil)
    #expect(viewer.board3D.view == camera && viewer.board3D.explode == 0.6 && viewer.board3D.cameraInitialized)
    await project.close()
}

@MainActor private final class ThreeDInputGate {
    var entered = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        entered = true
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}

@MainActor @Test(.timeLimit(.minutes(3))) func suspendedThreeDInputCannotPublishAnOldMaskContext() async throws {
    installTestBoard3DLoader()
    let (folder, _) = try pcbProject(Array(PCBViewerFixture.maskBoard()))
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder)
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
    let viewer = PcbViewer(tab: tab, project: project), gate = ThreeDInputGate()
    await viewer.waitUntilLoaded()
    viewer.input3DCheckpoint = { await gate.wait() }
    let oldInput = Task { await viewer.build3D() }
    defer { oldInput.cancel(); gate.release() }
    for _ in 0..<400 where !gate.entered { try await Task.sleep(for: .milliseconds(25)) }
    try #require(gate.entered, "3D input did not reach the checkpoint")
    await project.useMaskDefaults(solder: 80_000, paste: 0)
    viewer.load(); await viewer.waitUntilLoaded()
    gate.release(); await oldInput.value
    #expect(viewer.board3D.scene == nil && viewer.board3D.error == nil)
    viewer.input3DCheckpoint = nil
    await viewer.build3D()
    #expect(viewer.board3D.scene != nil && viewer.board3D.error == nil)
    await project.close()
}

/// A PCB tab builds 3D only when asked, and only from the board version its 2D view shows: a newer version waits for the
/// tab's reload, so an obsolete build never publishes.
@MainActor @Test func threeDPreviewBuildsOnlyWhenRequestedFromTheShownVersion() async throws {
    installTestBoard3DLoader()
    func le(_ value:Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded:value >> (8*$0)) } }
    let text = "|VX0=0mil|VY0=0mil|KIND0=0|VX1=100mil|VY1=0mil|KIND1=0|VX2=100mil|VY2=100mil|KIND2=0|VX3=0mil|VY3=100mil|KIND3=0"
    let rule = "|RULEKIND=Clearance|NAME=Plain|COMMENT="
    let bytes = TestCFB([("Board6/Data",le(text.utf8.count+1)+Array(text.utf8)+[0]),
                         ("Rules6/Header",le(1)), ("Rules6/Data",[0,0]+le(rule.utf8.count+1)+Array(rule.utf8)+[0])]).bytes
    let (folder, board) = try pcbProject(bytes)
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder)
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
    let viewer = PcbViewer(tab: tab, project: project)
    func loaded() async { for _ in 0..<400 where viewer.isLoading { try? await Task.sleep(for: .milliseconds(25)) } }
    await loaded()
    #expect(viewer.error == nil && viewer.board != nil && viewer.board3D.scene == nil)

    let session = try await project.pcb(at: board.path)
    let shown = await session.current.token
    try await session.apply(Transaction("touch", base: shown, commands: [TouchBoard()]))
    #expect(await session.current.token != shown)
    await viewer.build3D()
    #expect(viewer.board3D.scene == nil)
    viewer.load()
    await loaded()
    let current = await session.current.token
    #expect(viewer.board?.version == current)
    await viewer.build3D()
    #expect(viewer.board3D.scene?.stack.isEmpty == false && viewer.board3D.scene?.meshes.isEmpty == true)
    #expect(abs((viewer.board3D.scene?.thicknessMillimetres ?? 0) - 1.6) < 1e-9)
    #expect(try Data(contentsOf: board) == Data(bytes))
}

@MainActor @Test func boardRingsLoadOnlyForTheRealisticPalette() async throws {
    installTestBoard3DLoader()
    let (folder, _) = try pcbProject(Array(PCBViewerFixture.maskBoard()))
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder)
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
    let viewer = PcbViewer(tab: tab, project: project)
    await viewer.waitUntilLoaded()
    #expect(viewer.controls.palette == .altium && viewer.controls.boardRings == nil)
    viewer.controls.palette = .realistic
    await viewer.loadBoardRings()
    #expect(viewer.controls.boardRings?.first?.count ?? 0 >= 3)
    await project.close()
}

private struct RingsFailure: Error {}

/// Waits (up to 10 s) for a condition on the main actor.
@MainActor private func settle(_ done: () -> Bool) async {
    for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(25)) }
}

@MainActor private func ringsViewer() async throws -> (PcbViewer, ProjectSession, URL) {
    installTestBoard3DLoader()
    let (folder, _) = try pcbProject(Array(PCBViewerFixture.maskBoard()))
    let project = try await ProjectSession.open(folder)
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
    let viewer = PcbViewer(tab: tab, project: project)
    await viewer.waitUntilLoaded()
    // Every palette loads the rings (the canvas fills the board area); the tests start from a viewer that has them and a new revision.
    await settle { viewer.ringsAreCurrent }
    return (viewer, project, folder)
}
/// A new board version (mask defaults), loaded: the viewer asks for the rings of the new revision.
@MainActor private func newRevision(_ viewer: PcbViewer, _ project: ProjectSession) async {
    await project.useMaskDefaults(solder: 90_000, paste: 0)
    viewer.ringsInputSalt += 1   // stands for an outline edit
    viewer.load(); await viewer.waitUntilLoaded()
}

/// A new board version drops the rings of the old one and loads them again; an answer for the old version is dropped.
@MainActor @Test(.timeLimit(.minutes(3))) func boardRingsFollowTheShownRevision() async throws {
    let (viewer, project, folder) = try await ringsViewer()
    defer { try? FileManager.default.removeItem(at: folder) }
    // The old load is held AFTER its rings are computed (past the input guard, not yet cancelled-checked by the final publication);
    // the new revision's load is held at its start so nothing else can publish rings meanwhile.
    let publishGate = ThreeDInputGate(), newLoadGate = ThreeDInputGate()
    var starts = 0, publishCalls = 0, oldPastGate = false
    viewer.ringsCheckpoint = { starts += 1; if starts >= 2 { await newLoadGate.wait() } }
    viewer.ringsPublishCheckpoint = { publishCalls += 1; if publishCalls == 1 { await publishGate.wait(); oldPastGate = true } }
    await newRevision(viewer, project)
    await settle { publishGate.entered }
    try #require(publishGate.entered, "the first ring load did not reach publication")
    await project.useMaskDefaults(solder: 80_000, paste: 0)
    viewer.ringsInputSalt += 1
    viewer.load(); await viewer.waitUntilLoaded()
    await settle { newLoadGate.entered }
    try #require(newLoadGate.entered, "the ring load of the new revision did not start")
    publishGate.release()
    await settle { oldPastGate }
    // The rest of the old load after the seam is synchronous on the main actor: a few yields let it finish.
    for _ in 0..<10 { await Task.yield() }
    #expect(oldPastGate && !viewer.ringsAreCurrent, "an answer for the older revision must be dropped")
    newLoadGate.release()
    await settle { viewer.ringsAreCurrent }
    #expect(viewer.controls.boardRings?.first?.count ?? 0 >= 3 && starts == 2)
    await project.close()
}

/// An edit that leaves the outline alone neither clears the rings nor loads them again.
@MainActor @Test(.timeLimit(.minutes(3))) func editWithoutOutlineChangeKeepsTheRings() async throws {
    let (viewer, project, folder) = try await ringsViewer()
    defer { try? FileManager.default.removeItem(at: folder) }
    var calls = 0
    viewer.ringsCheckpoint = { calls += 1 }
    let rings = viewer.controls.boardRings
    await project.useMaskDefaults(solder: 90_000, paste: 0)
    viewer.load(); await viewer.waitUntilLoaded()
    try? await Task.sleep(for: .milliseconds(200))
    #expect(calls == 0 && viewer.ringsAreCurrent && viewer.controls.boardRings == rings)
    await project.close()
}

/// Define Board Shape changes the Board6 outline: the rings load again and follow the new outline (no salt).
@MainActor @Test(.timeLimit(.minutes(3))) func aBoardShapeEditReloadsTheRings() async throws {
    let (viewer, project, folder) = try await ringsViewer()
    defer { try? FileManager.default.removeItem(at: folder) }
    let rings = viewer.controls.boardRings
    let session = try await project.pcb(at: viewer.tab.path)
    let triangle = [(0, 0), (10_000_000, 0), (0, 10_000_000), (0, 0)].map { ShapeVertex(x: Int64($0.0), y: Int64($0.1)) }
    try await session.apply(Transaction("Board shape", base: await session.current.token, commands: [PcbEdit.boardShape(triangle)]))
    viewer.load(); await viewer.waitUntilLoaded()
    await settle { viewer.ringsAreCurrent && viewer.controls.boardRings != rings }
    #expect(viewer.ringsAreCurrent && viewer.controls.boardRings != rings && viewer.controls.boardRings?.first?.count ?? 0 >= 3)
    await project.close()
}

/// A failed load leaves no rings and the next request retries; a request absorbed by a load that then fails is replayed once.
@MainActor @Test(.timeLimit(.minutes(3))) func failedBoardRingsLoadIsRetried() async throws {
    let (viewer, project, folder) = try await ringsViewer()
    defer { try? FileManager.default.removeItem(at: folder) }
    var calls = 0
    viewer.ringsCheckpoint = { calls += 1; if calls == 1 { throw RingsFailure() } }
    await newRevision(viewer, project)
    await settle { calls >= 1 }
    try? await Task.sleep(for: .milliseconds(200))
    #expect(calls == 1 && !viewer.ringsAreCurrent)
    // The next request (palette away and back) loads them.
    viewer.controls.palette = .altium; try? await Task.sleep(for: .milliseconds(100))
    viewer.controls.palette = .realistic
    await settle { viewer.ringsAreCurrent }
    #expect(calls == 2 && viewer.ringsAreCurrent)
    await project.close()
}

@MainActor @Test(.timeLimit(.minutes(3))) func requestAbsorbedByAFailingRingsLoadReplaysOnce() async throws {
    let (viewer, project, folder) = try await ringsViewer()
    defer { try? FileManager.default.removeItem(at: folder) }
    let gate = ThreeDInputGate()
    var calls = 0
    viewer.ringsCheckpoint = { calls += 1; if calls == 1 { await gate.wait(); throw RingsFailure() } }
    await newRevision(viewer, project)
    await settle { gate.entered }
    try #require(gate.entered, "the ring load did not start")
    viewer.controls.palette = .altium; viewer.controls.palette = .realistic
    await settle { viewer.ringsAbsorbedRequests >= 1 }
    try #require(viewer.ringsAbsorbedRequests >= 1, "the request was not absorbed")
    #expect(calls == 1, "the request is absorbed while the load is in flight")
    gate.release()
    await settle { viewer.ringsAreCurrent }
    #expect(calls == 2 && viewer.ringsAreCurrent)
    await project.close()
}

@MainActor @Test(.timeLimit(.minutes(3))) func permanentlyFailingRingsLoadDoesNotLoop() async throws {
    let (viewer, project, folder) = try await ringsViewer()
    defer { try? FileManager.default.removeItem(at: folder) }
    let gate = ThreeDInputGate()
    var calls = 0
    viewer.ringsCheckpoint = { calls += 1; if calls == 1 { await gate.wait() }; throw RingsFailure() }
    await newRevision(viewer, project)
    await settle { gate.entered }
    viewer.controls.palette = .altium; viewer.controls.palette = .realistic
    await settle { viewer.ringsAbsorbedRequests >= 1 }
    try #require(viewer.ringsAbsorbedRequests >= 1, "the request was not absorbed")
    gate.release()
    await settle { calls >= 2 }
    for _ in 0..<40 { await Task.yield() }
    try? await Task.sleep(for: .milliseconds(200))
    #expect(calls == 2 && !viewer.ringsAreCurrent, "one replay per absorbed request, then it stops")
    await project.close()
}

/// Closing the viewer while a request is absorbed must not replay the load after the in-flight one fails.
@MainActor @Test(.timeLimit(.minutes(3))) func closingTheViewerDropsAnAbsorbedRingsRequest() async throws {
    let (viewer, project, folder) = try await ringsViewer()
    defer { try? FileManager.default.removeItem(at: folder) }
    let gate = ThreeDInputGate()
    var calls = 0
    viewer.ringsCheckpoint = { calls += 1; if calls == 1 { await gate.wait() }; throw RingsFailure() }
    await newRevision(viewer, project)
    await settle { gate.entered }
    viewer.controls.palette = .altium; viewer.controls.palette = .realistic
    await settle { viewer.ringsAbsorbedRequests >= 1 }
    try #require(viewer.ringsAbsorbedRequests >= 1, "the request was not absorbed")
    viewer.cancel()
    gate.release()
    for _ in 0..<40 { await Task.yield() }
    try? await Task.sleep(for: .milliseconds(300))
    #expect(calls == 1 && !viewer.ringsAreCurrent, "a closed viewer must not replay the load")
    await project.close()
}
