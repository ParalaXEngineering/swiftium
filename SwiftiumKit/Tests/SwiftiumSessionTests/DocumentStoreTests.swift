import SwiftiumDerived
import AltiumFormats
import Foundation
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

private func sheetText(_ uid: String, _ designator: String, power: String) -> String {
    "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=3\n|RECORD=31\n|RECORD=1|UNIQUEID=\(uid)\n"
        + "|RECORD=34|OWNERINDEX=1|TEXT=\(designator)\n|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1\n"
        + "|RECORD=17|TEXT=\(power)|LOCATION.X=10|LOCATION.Y=0\n"
}

private struct ReplaceSheet: Command {
    let text: String
    func apply(to document: SchematicDocument) throws(CommandError) -> SchematicDocument {
        do { return try schematicEdit(document, showing: text) } catch { throw .refused(reason: "\(error)") }
    }
}

/// `shared/S.SchDoc` (R9 on VCC) referenced by two projects: P1 by `..\shared\S.SchDoc`, P2 through a symlink beside it;
/// each project has a sheet of its own.
private func writeProjects() throws -> (root: URL, p1: URL, p2: URL, shared: URL) {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    for folder in ["shared", "p1", "p2"] { try FileManager.default.createDirectory(at: root.appending(path: folder), withIntermediateDirectories: true) }
    let shared = root.appending(path: "shared/S.SchDoc")
    try binarySchematic(sheetText("SSSSSSSS", "R9", power: "VCC")).write(to: shared)
    try binarySchematic(sheetText("AAAAAAAA", "R1", power: "VCC")).write(to: root.appending(path: "p1/A.SchDoc"))
    try binarySchematic(sheetText("BBBBBBBB", "R2", power: "VCC")).write(to: root.appending(path: "p2/B.SchDoc"))
    try FileManager.default.createSymbolicLink(at: root.appending(path: "p2/S.SchDoc"), withDestinationURL: shared)
    try Data("[Design]\nHierarchyMode=3\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=..\\shared\\S.SchDoc\n".utf8)
        .write(to: root.appending(path: "p1/P1.PrjPcb"))
    try Data("[Design]\nHierarchyMode=3\n[Document1]\nDocumentPath=B.SchDoc\n[Document2]\nDocumentPath=S.SchDoc\n".utf8)
        .write(to: root.appending(path: "p2/P2.PrjPcb"))
    return (root, root.appending(path: "p1/P1.PrjPcb"), root.appending(path: "p2/P2.PrjPcb"), shared)
}

/// The path a project names the shared sheet by.
private func sharedPath(_ project: ProjectSession) throws -> String {
    try #require(project.sheets.first { $0.lastPathComponent == "S.SchDoc" }).path
}

/// Two projects referencing one sheet (under two spellings: `..` and a symlink) share its session: an edit in one is
/// published by both and recompiles both.
@Test func twoProjectsReferencingASheetShareItsSession() async throws {
    let (root, p1URL, p2URL, _) = try writeProjects()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DocumentStore()
    let p1 = try await ProjectSession.open(p1URL, store: store), p2 = try await ProjectSession.open(p2URL, store: store)
    let path1 = try sharedPath(p1), path2 = try sharedPath(p2)
    #expect(path1 != path2)
    let session = try await p1.schematic(at: path1)
    #expect(try await p2.schematic(at: path2) === session)

    var publications1 = await p1.publications().makeAsyncIterator(), publications2 = await p2.publications().makeAsyncIterator()
    await p1.select(variant: nil); await p2.select(variant: nil)
    for case let .compiled(snapshot, _, _)? in [await publications1.next(), await publications2.next()] {
        #expect(snapshot.compiled.net(ofPin: "R9.1")?.name == "VCC")
    }
    let edit = try await session.apply(Transaction("rename", base: await session.current.token,
                                                   commands: [ReplaceSheet(text: sheetText("SSSSSSSS", "R9", power: "VDD"))]))
    func recompiled(_ publications: inout AsyncStream<ProjectSession.Publication>.Iterator, _ path: String) async {
        guard case let .version(changed, token)? = await publications.next() else { Issue.record("no version"); return }
        #expect(changed == path && token == edit.version)
        guard case let .compiled(snapshot, _, _)? = await publications.next() else { Issue.record("no recompile"); return }
        #expect(snapshot.compiled.net(ofPin: "R9.1")?.name == "VDD" && snapshot.compiled.timing.rebuiltSheets == 1)
    }
    await recompiled(&publications1, path1)
    await recompiled(&publications2, path2)
}

/// A free document (a lone file opened on its own) and a project referencing it share one session; closing one owner
/// keeps the session for the others, and the last owner's close drops it.
@Test func aFreeDocumentAndAProjectShareASessionThatOutlivesEitherOwner() async throws {
    let (root, p1URL, p2URL, shared) = try writeProjects()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DocumentStore()
    let p1 = try await ProjectSession.open(p1URL, store: store), free = try await ProjectSession.open(document: shared, store: store)
    let session = try await free.schematic(at: shared.path)
    #expect(try await p1.schematic(at: try sharedPath(p1)) === session)

    await free.close()
    let kept = try await p1.schematic(at: try sharedPath(p1))
    #expect(await store.isOpen(shared.path) && kept === session)
    let p2 = try await ProjectSession.open(p2URL, store: store)
    #expect(try await p2.schematic(at: try sharedPath(p2)) === session)
    await p1.close()
    #expect(await store.isOpen(shared.path))
    await p2.close()
    #expect(!(await store.isOpen(shared.path)))
}

/// An eviction pass releases only the evicting owner's hold: a document goes once no owner holds it (shown in a tab, or
/// asked for since that owner's last pass).
@Test func aSharedDocumentIsEvictedOnlyWhenNoOwnerHoldsIt() async throws {
    let (root, p1URL, p2URL, shared) = try writeProjects()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DocumentStore()
    let p1 = try await ProjectSession.open(p1URL, store: store), p2 = try await ProjectSession.open(p2URL, store: store)
    let path1 = try sharedPath(p1), path2 = try sharedPath(p2), own = try #require(p1.sheets.first).path
    _ = try await p1.compiled()
    let session = try await p2.schematic(at: path2)
    await p1.evict(keeping: [])
    let ownOpen = await p1.isOpen(own)
    #expect(await store.isOpen(shared.path) && !ownOpen)   // P2 holds the shared sheet; P1's own sheet goes
    await p2.evict(keeping: [path2])
    #expect(await store.isOpen(shared.path))                              // shown in a P2 tab
    await p2.evict(keeping: [])
    let retired = await session.isRetired
    #expect(!(await store.isOpen(shared.path)) && retired)
    // P1 compiles from what the eviction kept, without opening it again.
    let compiled = try await p1.compiled(), reopened = await p1.isOpen(path1)
    #expect(compiled.net(ofPin: "R9.1")?.name == "VCC" && !reopened)
}

/// A project compiling from what an eviction kept (never opening the sheet) becomes one of its owners: closing the project
/// that opened it keeps the entry, and a later edit reaches and recompiles the kept-value project.
@Test func compilingFromKeptValuesRegistersTheOwner() async throws {
    let (root, p1URL, p2URL, shared) = try writeProjects()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DocumentStore()
    let p1 = try await ProjectSession.open(p1URL, store: store), p2 = try await ProjectSession.open(p2URL, store: store)
    _ = try await p1.compiled()
    await p1.evict(keeping: [])
    #expect(await store.ownerCount(shared.path) == 1)
    _ = try await p2.compiled()                                   // S from what P1's eviction kept
    let opened = await store.isOpen(shared.path), owners = await store.ownerCount(shared.path)
    #expect(!opened && owners == 2)
    await p1.close()
    #expect(await store.ownerCount(shared.path) == 1)
    var publications = await p2.publications().makeAsyncIterator()
    await p2.select(variant: nil)
    guard case let .compiled(kept, _, _)? = await publications.next() else { Issue.record("no compile"); return }
    let reopened = await store.isOpen(shared.path)
    #expect(kept.compiled.net(ofPin: "R9.1")?.name == "VCC" && !reopened)
    // A third project edits S: P2 publishes the version and recompiles.
    let p3 = try await ProjectSession.open(document: shared, store: store)
    let session = try await p3.schematic(at: shared.path)
    try await session.apply(Transaction("rename", base: await session.current.token,
                                        commands: [ReplaceSheet(text: sheetText("SSSSSSSS", "R9", power: "VDD"))]))
    guard case .version? = await publications.next(), case let .compiled(edited, _, _)? = await publications.next() else {
        Issue.record("the edit did not reach P2"); return
    }
    #expect(edited.compiled.net(ofPin: "R9.1")?.name == "VDD")
}

/// Close is terminal: a compile paused when its project closes resumes, finds its snapshots gone and fails instead of
/// registering the closed project again; later requests fail too.
@Test func aClosedProjectIsNeverRegisteredAgain() async throws {
    let (root, p1URL, _, shared) = try writeProjects()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DocumentStore()
    let p1 = try await ProjectSession.open(p1URL, store: store)
    await p1.onCheckpoint { point in if point == "compile" { await p1.close() } }
    await #expect(throws: (any Error).self) { try await p1.compiled() }
    let owners = await store.ownerCount(shared.path), open = await store.isOpen(shared.path)
    #expect(owners == 0 && !open)
    await #expect(throws: DocumentStore.OwnerClosed.self) { try await p1.schematic(at: try sharedPath(p1)) }
    #expect(await store.ownerCount(shared.path) == 0)
}

/// Holds a transaction's preparation until the test opens the gate.
private struct PausedSheet: Command {
    let gate: Gate
    func apply(to document: SchematicDocument) -> SchematicDocument { gate.started.signal(); gate.open.wait(); return touched(document) }
}

/// A sheet whose linked image P1 cannot read yet, shared with P2; then the image becomes readable (access granted).
private func sharedSheetWithMissingImage() async throws -> (root: URL, p1: ProjectSession, p2: ProjectSession, session: DocumentSession<SchematicDocument>) {
    let (root, p1URL, p2URL, shared) = try writeProjects()
    try binarySchematic(sheetText("SSSSSSSS", "R9", power: "VCC") + "|RECORD=30|LOCATION.X=100|LOCATION.Y=100|CORNER.X=300|CORNER.Y=300|FILENAME=Logo.png\n")
        .write(to: shared)
    let store = DocumentStore()
    let p1 = try await ProjectSession.open(p1URL, store: store), p2 = try await ProjectSession.open(p2URL, store: store)
    let session = try await p2.schematic(at: try sharedPath(p2))
    #expect(await session.current.document.schematic.imageProblems["Logo.png"] != nil)
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: root.appending(path: "shared/Logo.png"))
    return (root, p1, p2, session)
}

/// Linked images load only while parsing: once access changes, a sheet that could not read them reads them again in place,
/// through the session every owner shares: a new version with the same tables and object IDs (another owner's selection
/// stays valid, the session is not closed), heard by every owner as a version, its scene drawing the image.
@Test func retryingLinkedResourcesRefreshesTheSharedSessionInPlace() async throws {
    let (root, p1, p2, session) = try await sharedSheetWithMissingImage()
    defer { try? FileManager.default.removeItem(at: root) }
    let before = await session.current
    var publications = await p2.publications().makeAsyncIterator()
    await p1.retryLinkedResources()
    guard case let .version(path, token)? = await publications.next() else { Issue.record("P2 was not told"); return }
    let after = await session.current, retired = await session.isRetired
    #expect(path == (try sharedPath(p2)) && token == after.token && after.token != before.token && !retired)
    #expect(after.document.schematic.nodes.isVersion(of: before.document.schematic.nodes)
            && after.document.schematic.document == before.document.schematic.document)
    #expect(after.document.schematic.imageProblems.isEmpty && after.document.schematic.imageAssets["Logo.png"] != nil)
    #expect(try await p2.schematic(at: try sharedPath(p2)) === session)
    let scene = try await p1.sheetScene(at: try sharedPath(p1), variant: nil)
    #expect(scene.schematic.imageAssets["Logo.png"] != nil)
    // Not an edit: no history, and the session may still be retired (evicted and read again).
    #expect(await session.undoHistory.isEmpty)
    #expect(await session.retire())
}

/// A refresh never makes another owner's transaction in flight stale: it is skipped while one is prepared (the transaction
/// lands), and done by the next retry.
/// B1872: P2 (the session's only owner) is held to the end; dropped, its deinit's release evicted the session, and when that won
/// the race with the edit's commit the edit was refused as closed before its gate opened: the test waited forever.
@Test(.blocksAThread) func aRefreshWaitsForAnotherOwnersTransaction() async throws {
    let (root, p1, p2, session) = try await sharedSheetWithMissingImage()
    defer { try? FileManager.default.removeItem(at: root) }
    defer { withExtendedLifetime(p2) {} }
    let gate = Gate()
    let edit = Task { try await session.apply(Transaction("touch", base: await session.current.token, commands: [PausedSheet(gate: gate)])) }
    await gate.waitUntilPaused()
    await p1.retryLinkedResources()
    gate.open.signal()
    let landed = try await edit.value
    var current = await session.current
    #expect(current.token == landed.version && current.document.schematic.imageProblems["Logo.png"] != nil)
    await p1.retryLinkedResources()
    current = await session.current
    let history = await session.undoHistory.map(\.label)
    #expect(current.document.schematic.imageProblems.isEmpty && history == ["touch"])
}
