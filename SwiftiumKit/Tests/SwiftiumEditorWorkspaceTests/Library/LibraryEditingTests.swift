import CoreGraphics
import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSession
import SwiftiumTestSupport
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import SwiftiumEditorWorkspace

private extension LibraryViewer {
    /// Clicks each point (ticks) with the current tool, ends a path still in progress, then waits until it is added.
    func placeByClicks(_ points: [ScenePoint]) async {
        for p in points { click(p) }
        if placing.inProgress { finishObject() }
        await editsApplied()
    }
}

@MainActor private func libraryWait(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !predicate(),ContinuousClock.now < deadline { try await Task.sleep(for:.milliseconds(10)) }
    #expect(predicate())
}
private func libraryFixture(_ schematic: Bool = false) throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    let url = folder.appendingPathComponent(schematic ? "Generated.SchLib" : "Generated.PcbLib")
    try (schematic ? LibraryFixture.schematic() : LibraryFixture.pcb()).write(to:url)
    return url
}
@MainActor private func libraryEditor(_ url: URL,store: DocumentStore,scopes: SecurityScopes = SecurityScopes()) async throws -> LibraryViewer {
    let project = try await ProjectSession.open(document:url)
    let reference = try #require(project.references.first)
    let tab = try #require(DocumentTab(project:project.url,reference:reference))
    let editor = LibraryViewer(tab:tab,pickedURL:url,store:store,scopes:scopes)
    await editor.waitUntilLoaded()
    try await libraryWait { editor.scene != nil || editor.error != nil }
    #expect(editor.error == nil)
    await project.close()
    return editor
}
@MainActor @Test(.isolatedSettings) func libraryPropertiesShareHistoryUndoToCleanSaveCloseAndReopen() async throws {
    let url = try libraryFixture(),store = DocumentStore()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let a = try await libraryEditor(url,store:store),b = try await libraryEditor(url,store:store)
    #expect(a.session === b.session)
    let id = try #require(a.item?.board?.tracks.ids.first(where: { _ in true }))
    a.select(.track(id)); a.beginProperties()
    a.draft?.fields["Width"] = "8"
    await a.applyDraft()
    #expect(a.draft == nil && a.editState?.undoCount == 1)
    try await libraryWait { b.item?.board?.tracks[id]?.width == 80_000 }
    await b.undo(); try await libraryWait { a.editState?.dirty == false }
    await a.redo(); #expect(await a.save())
    try await libraryWait { b.editState?.dirty == false }
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[a,b],askLibrary:{ _ in .cancel }) { _ in .cancel })
    let reopened = try await libraryEditor(url,store:store)
    let freshID = try #require(reopened.item?.board?.tracks.ids.first(where: { _ in true }))
    #expect(reopened.item?.board?.tracks[freshID]?.width == 80_000)
    reopened.select(.track(freshID)); await reopened.rotateSelection()
    #expect(reopened.editState?.dirty == true)
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[reopened],askLibrary:{ _ in .discard }) { _ in .cancel })
}
/// The viewer runs no capability preflight: the apply's writer check refuses with its reason and publishes nothing.
@MainActor @Test(.isolatedSettings) func libraryWriterRefusalPublishesNothing() async throws {
    let url = try libraryFixture(),store = DocumentStore()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let viewer = try await libraryEditor(url,store:store)
    let item = try #require(viewer.selectedItem), version = try #require(viewer.editState?.version)
    let id = try #require(viewer.item?.board?.tracks.ids.first(where: { _ in true }))
    var track = try #require(viewer.item?.board?.tracks[id]); track.width = 0
    #expect(await !viewer.perform([.replaceObject(item,.track(id),.track(track))],label:"Edit primitive"))
    #expect(viewer.error?.contains("Track width must be positive") == true, "\(viewer.error ?? "")")
    #expect(viewer.editState?.version == version && viewer.editState?.undoCount == 0 && viewer.editState?.dirty == false)
    #expect(viewer.item?.board?.tracks[id]?.width != 0)
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[viewer],askLibrary:{ _ in .discard }) { _ in .cancel })
}

@MainActor @Test(.isolatedSettings) func canceledLibraryPlacementPreviewsDoNotConsumeLiveSlotsOrHistory() async throws {
    let url = try libraryFixture(),store = DocumentStore()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url,store:store)
    let before = try #require(editor.item?.board?.tracks.slotCount)
    // A first point with the next one previewed, then Esc: nothing placed, back to Select (editor-ux F14).
    for _ in 0..<250 {
        editor.tool = .track
        editor.click(.init(x:0,y:0)); editor.controls.onHover?(.init(x:1_000_000,y:500_000))
        #expect(!editor.controls.editOverlay.isEmpty)
        editor.escape(); editor.controls.onHover?(nil)
    }
    await editor.editsApplied()
    #expect(editor.item?.board?.tracks.slotCount == before && editor.tool == .select)
    #expect(editor.editState?.dirty == false && editor.editState?.undoCount == 0 && editor.controls.editOverlay.isEmpty)
    editor.tool = .track
    editor.click(.init(x:.infinity,y:0))
    #expect(!editor.placing.inProgress && editor.error != nil)
    editor.click(.init(x:0,y:0)); editor.controls.onHover?(.init(x:Double.greatestFiniteMagnitude,y:0)); editor.escape()
    await editor.editsApplied()
    #expect(editor.editState?.dirty == false && editor.controls.editOverlay.isEmpty)
    let item = try #require(editor.selectedItem)
    let primitive = LibraryPrimitive.track(.init(header:.init(layer:PcbLayer(0x01000001)),startX:0,startY:0,endX:1_000_000,endY:0,width:60_000))
    #expect(await editor.perform([.insertObject(item,primitive)],label:"Add track"))
    #expect(editor.item?.board?.tracks.ids.map(\.slot).max() == UInt32(before))
    #expect(editor.editState?.undoCount == 1)
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[editor],askLibrary:{ _ in .discard }) { _ in .cancel })
}
@MainActor @Test(.isolatedSettings) func libraryMoveDragCommitsOnceAndCancelLeavesOriginal() async throws {
    let url = try libraryFixture(),store = DocumentStore()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url,store:store)
    let id = try #require(editor.item?.board?.tracks.ids.first(where: { _ in true })),track = try #require(editor.item?.board?.tracks[id])
    editor.select(.track(id)); editor.snap = false
    let start = ScenePoint(x:Double(track.startX),y:Double(track.startY))
    #expect(editor.beginGesture(start,tolerance:100))
    for i in 1...20 { editor.updateGesture(.init(x:start.x+Double(i*1000),y:start.y)) }
    editor.cancelGesture()
    #expect(editor.editState?.dirty == false && editor.item?.board?.tracks[id] == track)
    #expect(editor.beginGesture(start,tolerance:100)); editor.endGesture(.init(x:start.x+100_000,y:start.y))
    try await libraryWait { editor.editState?.undoCount == 1 }
    #expect(editor.item?.board?.tracks[id]?.startX == track.startX+100_000)
    await editor.undo(); #expect(editor.editState?.dirty == false)
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[editor]) { _ in .cancel })
}
@MainActor @Test(.isolatedSettings) func librarySharedCornerHandleChamfersInOneUndoableGesture() async throws {
    let url = try libraryFixture(),store = DocumentStore()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url,store:store),item = try #require(editor.selectedItem)
    let id = try #require(editor.item?.board?.tracks.ids.first(where: { _ in true }))
    var first = try #require(editor.item?.board?.tracks[id])
    (first.startX,first.startY,first.endX,first.endY) = (20_000_000,0,21_000_000,0)
    var second = first; (second.startX,second.startY,second.endX,second.endY) = (21_000_000,0,21_000_000,1_000_000)
    #expect(await editor.perform([.replaceObject(item,.track(id),.track(first)),.insertObject(item,.track(second))],label:"Corner fixture"))
    #expect(await editor.save())
    try await libraryWait { !editor.isSceneLoading && editor.item?.board?.tracks.count == 2 }
    let before = try #require(editor.item?.board),undoCount = try #require(editor.editState?.undoCount)
    editor.select(.track(id)); editor.snap = false
    let start = ScenePoint(x:21_000_000,y:0),end = ScenePoint(x:20_800_000,y:300_000)
    #expect(editor.beginGesture(start,tolerance:100))
    editor.updateGesture(end)
    #expect(editor.item?.board?.tracks.count == 2 && editor.editState?.dirty == false)
    #expect(editor.controls.editOverlay.count == 3)
    editor.cancelGesture()
    #expect(editor.editState?.undoCount == undoCount)
    #expect(editor.beginGesture(start,tolerance:100)); editor.endGesture(end)
    try await libraryWait { editor.editState?.undoCount == undoCount+1 && editor.item?.board?.tracks.count == 3 && !editor.isSceneLoading }
    let board = try #require(editor.item?.board),tracks = board.tracks.ids.compactMap { board.tracks[$0] }
    #expect(tracks.count == 3 && board.tracks[id]?.endX == 20_500_000 && board.tracks[id]?.endY == 0)
    #expect(tracks.contains { $0.startX == 21_000_000 && $0.startY == 500_000 && $0.endX == 21_000_000 && $0.endY == 1_000_000 })
    #expect(tracks.contains { $0.startX == 20_500_000 && $0.startY == 0 && $0.endX == 21_000_000 && $0.endY == 500_000 && $0.width == first.width && $0.header == first.header })
    await editor.undo()
    #expect(editor.editState?.dirty == false && editor.editState?.undoCount == undoCount)
    #expect(editor.item?.board?.tracks.ids.compactMap { editor.item?.board?.tracks[$0] } == before.tracks.ids.compactMap { before.tracks[$0] })
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[editor]) { _ in .cancel })
}
/// U5: a mirror (X) refused because a connected track outside the selection would reshape leaves the Space turn as it was.
@MainActor @Test(.isolatedSettings) func libraryRefusedMirrorKeepsTheTurnOfAFollowedTrackDrag() async throws {
    let url = try libraryFixture(),store = DocumentStore()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url,store:store),item = try #require(editor.selectedItem)
    let id = try #require(editor.item?.board?.tracks.ids.first(where: { _ in true }))
    let text = try #require(editor.item?.board?.texts.ids.first(where: { _ in true }))
    var first = try #require(editor.item?.board?.tracks[id])
    (first.startX,first.startY,first.endX,first.endY) = (20_000_000,0,21_000_000,0)
    var second = first; (second.startX,second.startY,second.endX,second.endY) = (21_000_000,0,21_000_000,1_000_000)
    #expect(await editor.perform([.replaceObject(item,.track(id),.track(first)),.insertObject(item,.track(second))],label:"Fixture"))
    #expect(await editor.save())
    try await libraryWait { !editor.isSceneLoading && editor.item?.board?.tracks.count == 2 }
    editor.snap = false
    let start = ScenePoint(x:20_500_000,y:0),end = ScenePoint(x:20_500_000,y:300_000)
    func drag(refusedMirror: Bool) async throws -> [[Int64]] {
        editor.selection = [.track(id),.text(text)] // two objects: a whole grab (a lone track drags as a segment, which does not turn)
        #expect(editor.beginGesture(start,tolerance:100)); editor.updateGesture(end)
        editor.turnPlacement(quarterTurns:1)
        if refusedMirror { editor.turnPlacement(flip:true); #expect(editor.error?.contains("A mirror cannot carry") == true) }
        let count = try #require(editor.editState?.undoCount)
        editor.endGesture(end)
        try await libraryWait { editor.editState?.undoCount == count + 1 && !editor.isSceneLoading }
        let board = try #require(editor.item?.board)
        return board.tracks.ids.compactMap { board.tracks[$0] }.map { [Int64($0.startX),Int64($0.startY),Int64($0.endX),Int64($0.endY)] }
    }
    let turned = try await drag(refusedMirror: false)
    await editor.undo()
    try await libraryWait { !editor.isSceneLoading && editor.editState?.undoCount == 1 }
    let refused = try await drag(refusedMirror: true); #expect(refused == turned, "\(turned) \(refused)")
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[editor],askLibrary:{ _ in .discard }) { _ in .cancel })
}
/// A press selects the smallest exact hit and drags it; empty canvas grabs nothing.
@MainActor @Test(.isolatedSettings) func libraryPressOnAnUnselectedObjectSelectsAndDragsIt() async throws {
    let url = try libraryFixture(),store = DocumentStore()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url,store:store)
    let id = try #require(editor.item?.board?.tracks.ids.first(where: { _ in true })), track = try #require(editor.item?.board?.tracks[id])
    editor.snap = false
    let middle = ScenePoint(x:Double(track.endX),y:Double(track.endY))
    // The text overlaps the track, both inked there (editor-ux F5): the smaller track at once; a double-click lists both, it first.
    let choices = editor.controls.onPick?(middle,25,false) ?? []
    #expect(choices.isEmpty && editor.selection == [.track(id)] && editor.controls.spotChoices.count == 2 && editor.controls.spotChoices.first?.title.contains("Track") == true)
    editor.select(nil)
    #expect(!editor.beginGesture(.init(x:middle.x+1e8,y:middle.y),tolerance:100) && editor.selection.isEmpty)
    let text = try #require(editor.item?.board?.texts.ids.first(where: { _ in true })), originalText = try #require(editor.item?.board?.texts[text])
    #expect(editor.beginGesture(middle,tolerance:100) && editor.selection == [.track(id)])
    editor.endGesture(.init(x:middle.x+100_000,y:middle.y))
    try await libraryWait { editor.editState?.undoCount == 1 }
    #expect(editor.item?.board?.tracks[id]?.startX == track.startX+100_000 && editor.item?.board?.tracks[id]?.endX == track.endX+100_000)
    #expect(editor.item?.board?.texts[text] == originalText)
    await editor.undo(); #expect(editor.editState?.dirty == false && editor.item?.board?.tracks[id] == track)
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[editor]) { _ in .cancel })
}
@MainActor @Test(.isolatedSettings) func libraryPinDeletionIncludesOwnedParameterAndUndoRestoresBoth() async throws {
    let url = try libraryFixture(true),store = DocumentStore()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url,store:store)
    let sheet = try #require(editor.item?.schematic)
    let pin = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .pin })
    let child = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.parent == pin })
    editor.selection = [.node(pin),.node(child)]
    await editor.deleteSelection()
    #expect(editor.item?.schematic?.nodes[pin] == nil && editor.item?.schematic?.nodes[child] == nil)
    #expect(editor.editState?.undoCount == 1)
    await editor.undo()
    #expect(editor.item?.schematic?.nodes[pin] != nil && editor.item?.schematic?.nodes[child] != nil && editor.editState?.dirty == false)
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[editor]) { _ in .cancel })
}
@MainActor @Test(.isolatedSettings) func mixedCatalogLibraryCloseCancelKeepsAllWorkAndGrants() async throws {
    let url = try libraryFixture(),catalogURL = try CatalogFixture.make(),store = DocumentStore(),scopes = SecurityScopes()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()); try? FileManager.default.removeItem(at:catalogURL.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url,store:store,scopes:scopes)
    scopes.hold(url,for:editor.owner)
    let catalog = CatalogViewModel(url:catalogURL,store:store,scopes:scopes)
    await catalog.load(); try await libraryWait { !catalog.isSearching }
    catalog.selection = catalog.page?.rows.first?.record.key
    try await libraryWait { catalog.selected != nil }; await catalog.deleteSelected()
    editor.select(.track(try #require(editor.item?.board?.tracks.ids.first(where: { _ in true })))); await editor.rotateSelection()
    // The catalog delete is already committed: only the library asks.
    var askedCatalog = false
    // The catalog delete is committed: only the library is asked.
    let approved = await CatalogCloseCoordinator.prepare([catalog],libraries:[editor],askLibrary:{ _ in .cancel }) { _ in askedCatalog = true; return .discard }
    #expect(!approved && !askedCatalog && catalog.editState?.dirty == false && editor.editState?.dirty == true)
    #expect(!editor.isClosed && !catalog.isClosed && scopes.owners(of:url).contains(editor.owner))
    #expect(await CatalogCloseCoordinator.prepare([catalog],libraries:[editor],askLibrary:{ _ in .discard }) { _ in .discard })
    #expect(scopes.owners(of:url).isEmpty)
}
/// Editor-ux I2: a binary sheet with a wire, in its own folder, and an edit moving the wire through a project's sheet session.
private func sheetFixture() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    let url = folder.appendingPathComponent("A.SchDoc")
    try binarySchematic("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0\n|RECORD=31\n|RECORD=27|LOCATIONCOUNT=2|X1=10|Y1=0|X2=30|Y2=0\n").write(to:url)
    return url
}
private func editSheet(_ project: ProjectSession,_ url: URL) async throws {
    let editor = try await project.sheetEditor(at:url.path),current = await editor.current,sheet = current.document.schematic
    let wire = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .wire })
    _ = try await editor.apply([.move([wire],dx:0,dy:100_000)],base:current.token)
}
/// I2: sheets join the collect-decisions-first close; Discard for the sheet then Cancel for the library discards nothing.
@MainActor @Test(.isolatedSettings) func mixedSheetLibraryCloseCancelKeepsSheetEdits() async throws {
    let url = try libraryFixture(),sheet = try sheetFixture(),store = DocumentStore()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()); try? FileManager.default.removeItem(at:sheet.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url,store:store)
    editor.select(.track(try #require(editor.item?.board?.tracks.ids.first(where: { _ in true })))); await editor.rotateSelection()
    let project = try await ProjectSession.open(document:sheet,store:store)
    try await editSheet(project,sheet)
    #expect(!(await CatalogCloseCoordinator.prepare([],libraries:[editor],sheets:[project],askLibrary:{ _ in .cancel },askSheet:{ _ in .discard }) { _ in .cancel }))
    let state = try await project.sheetEditor(at:sheet.path).state()
    #expect(state.dirty && state.undoCount == 1 && !state.closing && editor.editState?.dirty == true)
    try await editSheet(project,sheet)
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[editor],sheets:[project],askLibrary:{ _ in .discard },askSheet:{ _ in .discard }) { _ in .cancel })
}
/// I2: Quit reserves every closing sheet, clean ones too, before the first prompt: an edit while another sheet is asked is refused,
/// on an evicted sheet too (read again, it would have no reserved session) and on one never opened before (left unasked).
@MainActor @Test(.isolatedSettings) func quitReservesEverySheetBeforeAnyPrompt() async throws {
    let a = try sheetFixture(),b = try sheetFixture(),c = try sheetFixture(),d = try sheetFixture(),store = DocumentStore()
    defer { for url in [a,b,c,d] { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) } }
    let first = try await ProjectSession.open(document:a,store:store),second = try await ProjectSession.open(document:b,store:store)
    let third = try await ProjectSession.open(document:c,store:store),fourth = try await ProjectSession.open(document:d,store:store)
    _ = try await first.sheetEditor(at:a.path)
    _ = try await third.sheetEditor(at:c.path); await third.evict(keeping:[])
    try await editSheet(second,b)
    var asked: [String] = [],refused = 0
    #expect(await CatalogCloseCoordinator.prepare([],sheets:[first,second,third,fourth],askSheet:{ path in
        asked.append(path)
        for (project,url) in [(first,a),(third,c),(fourth,d)] { do { try await editSheet(project,url) } catch { refused += 1 } }
        return .discard
    }) { _ in .cancel })
    #expect(asked == [DocumentStore.locator(b.path)] && refused == 3)
    #expect(!(await store.hasOrphanedEditingWork()))
}
/// I2: a library that failed to load leaves no mark on its file: an edited sheet behind a `Bad.SchLib` alias is still asked.
@MainActor @Test(.isolatedSettings) func aFailedLibraryAliasKeepsItsSheetAsked() async throws {
    let sheet = try sheetFixture(),store = DocumentStore(),bad = sheet.deletingLastPathComponent().appendingPathComponent("Bad.SchLib")
    defer { try? FileManager.default.removeItem(at:sheet.deletingLastPathComponent()) }
    try FileManager.default.createSymbolicLink(at:bad,withDestinationURL:sheet)
    let viewing = try await ProjectSession.open(document:bad)
    let reference = try #require(viewing.references.first),tab = try #require(DocumentTab(project:viewing.url,reference:reference))
    let failed = LibraryViewer(tab:tab,pickedURL:bad,store:store)
    await failed.waitUntilLoaded(); try await libraryWait { failed.error != nil }; await viewing.close()
    let project = try await ProjectSession.open(document:sheet,store:store)
    try await editSheet(project,sheet)
    var asked: [String] = []
    #expect(!(await CatalogCloseCoordinator.prepare([],libraries:[failed],sheets:[project],askSheet:{ asked.append($0); return .cancel }) { _ in .cancel }))
    let state = try await project.sheetEditor(at:sheet.path).state()
    #expect(asked == [DocumentStore.locator(sheet.path)] && state.dirty && state.undoCount == 1 && !state.closing)
}
/// I2: a sheet is told by the path its owner asked for, not its locator: a symlink `A.SchDoc` to `payload.bin` is asked too.
@MainActor @Test(.isolatedSettings) func aSymlinkedSheetIsAskedOnClose() async throws {
    let target = try sheetFixture(),folder = target.deletingLastPathComponent(),store = DocumentStore()
    defer { try? FileManager.default.removeItem(at:folder) }
    let payload = folder.appendingPathComponent("payload.bin"),link = folder.appendingPathComponent("B.SchDoc")
    try FileManager.default.moveItem(at:target,to:payload)
    try FileManager.default.createSymbolicLink(at:link,withDestinationURL:payload)
    let project = try await ProjectSession.open(document:link,store:store)
    try await editSheet(project,link)
    var asked: [String] = []
    #expect(!(await CatalogCloseCoordinator.prepare([],sheets:[project],askSheet:{ asked.append($0); return .cancel }) { _ in .cancel }))
    let state = try await project.sheetEditor(at:link.path).state()
    #expect(asked == [DocumentStore.locator(link.path)] && state.dirty && state.undoCount == 1 && !state.closing)
    #expect(await CatalogCloseCoordinator.prepare([],sheets:[project],askSheet:{ _ in .discard }) { _ in .cancel })
}
/// I2: every Save runs before any Discard: a sheet Save refused (changed on disk) stops the close before the other sheet's
/// Discard, keeps both histories and the file on disk, and releases the reservations.
@MainActor @Test(.isolatedSettings) func aFailedSheetSaveStopsTheCloseBeforeAnyDiscard() async throws {
    let a = try sheetFixture(),b = try sheetFixture(),store = DocumentStore()
    defer { for url in [a,b] { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) } }
    let first = try await ProjectSession.open(document:a,store:store),second = try await ProjectSession.open(document:b,store:store)
    try await editSheet(first,a); try await editSheet(second,b)
    let external = Data("changed elsewhere".utf8),original = try Data(contentsOf:b)
    try external.write(to:a)
    var failed: String?
    #expect(!(await CatalogCloseCoordinator.prepare([],sheets:[first,second],askSheet:{ $0 == DocumentStore.locator(a.path) ? .save : .discard },
                                                     sheetError:{ path,_ in failed = path }) { _ in .cancel }))
    let (onDiskA,onDiskB) = try (Data(contentsOf:a),Data(contentsOf:b))
    #expect(failed == DocumentStore.locator(a.path) && onDiskA == external && onDiskB == original)
    for (project,url) in [(first,a),(second,b)] {
        let state = try await project.sheetEditor(at:url.path).state()
        #expect(state.dirty && state.undoCount == 1 && !state.closing)
    }
    #expect(await CatalogCloseCoordinator.prepare([],sheets:[first,second],askSheet:{ _ in .discard }) { _ in .cancel })
}
/// I2: a sheet two windows share is never left without a presenter: while window A's close asks, window B's close is refused,
/// and once A closed B asks for the sheet.
@MainActor @Test(.isolatedSettings) func aSharedSheetStaysWithTheLastWindowThatCloses() async throws {
    let url = try libraryFixture(),sheet = try sheetFixture(),store = DocumentStore()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()); try? FileManager.default.removeItem(at:sheet.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url,store:store)
    editor.select(.track(try #require(editor.item?.board?.tracks.ids.first(where: { _ in true })))); await editor.rotateSelection()
    let a = try await ProjectSession.open(document:sheet,store:store),b = try await ProjectSession.open(document:sheet,store:store)
    try await editSheet(a,sheet)
    _ = try await b.sheetEditor(at:sheet.path)
    var nested: Bool?,asked: [String] = []
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[editor],sheets:[a],askLibrary:{ _ in
        nested = await CatalogCloseCoordinator.prepare([],sheets:[b],askSheet:{ asked.append($0); return .discard }) { _ in .cancel }
        return .discard
    },askSheet:{ asked.append($0); return .cancel }) { _ in .cancel })
    let orphaned = await store.hasOrphanedEditingWork()
    #expect(nested == false && asked.isEmpty && !orphaned)
    #expect(await CatalogCloseCoordinator.prepare([],sheets:[b],askSheet:{ asked.append($0); return .discard }) { _ in .cancel })
    #expect(asked == [DocumentStore.locator(sheet.path)])
}
@MainActor @Test(.isolatedSettings) func sharedLibraryTabCloseHasNoHiddenProjectOwnerAndPromptsOnlyLastViewer() async throws {
    let url = try libraryFixture(),store = DocumentStore()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let a = try await libraryEditor(url,store:store),b = try await libraryEditor(url,store:store)
    a.select(.track(try #require(a.item?.board?.tracks.ids.first(where: { _ in true })))); await a.rotateSelection()
    var prompts = 0
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[a],askLibrary:{ _ in prompts += 1; return .cancel }) { _ in .cancel })
    #expect(prompts == 0 && a.isClosed)
    #expect(!(await CatalogCloseCoordinator.prepare([],libraries:[b],askLibrary:{ _ in prompts += 1; return .cancel }) { _ in .cancel }))
    #expect(prompts == 1 && !b.isClosed)
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[b],askLibrary:{ _ in .discard }) { _ in .cancel })
}
@MainActor @Test(.isolatedSettings) func disappearedLibrarySceneRetainsActualScopesUntilRecoveryClose() async throws {
    let url = try libraryFixture(),store = DocumentStore(),scopes = SecurityScopes()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    var editor: LibraryViewer? = try await libraryEditor(url,store:store,scopes:scopes)
    let owner = try #require(editor?.owner)
    scopes.hold(url,for:owner)
    editor?.select(.track(try #require(editor?.item?.board?.tracks.ids.first(where: { _ in true })))); await editor?.rotateSelection()
    weak let weakEditor = editor
    editor = nil
    try await libraryWait { weakEditor == nil }
    var orphan = await store.hasOrphanedEditingWork()
    for _ in 0..<50 where !orphan { try await Task.sleep(for:.milliseconds(10)); orphan = await store.hasOrphanedEditingWork() }
    #expect(orphan && scopes.owners(of:url).contains(owner))
    let recovered = try await libraryEditor(url,store:store,scopes:scopes)
    #expect(recovered.editState?.dirty == true)
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[recovered],askLibrary:{ _ in .discard }) { _ in .cancel })
    #expect(scopes.owners(of:url).isEmpty)
}
@MainActor @Test(.isolatedSettings) func editableLibrarySaveFolderRegistrationPreservesEnabledAndRelinkClearsOldFolder() async throws {
    let url = try libraryFixture(),root = url.deletingLastPathComponent(),config = root.appendingPathComponent("libraries.json")
    defer { try? FileManager.default.removeItem(at:root) }
    let registry = try LibraryRegistry(url:config)
    let entry = try #require(try await registry.add([url],enabled:false).first)
    try await registry.setLocation(entry.id,role:.catalogFolder,url:root)
    let other = root.appendingPathComponent("other",isDirectory:true)
    try FileManager.default.createDirectory(at:other,withIntermediateDirectories:true)
    let moved = other.appendingPathComponent(url.lastPathComponent); try LibraryFixture.pcb().write(to:moved)
    try await registry.setLocation(entry.id,role:.source,url:moved)
    let current = try #require(await registry.libraries().first)
    #expect(current.id == entry.id && !current.enabled && current.locations[.catalogFolder] == nil)
}
@MainActor @Test(.isolatedSettings) func libraryExistingItemAddRenameDeleteAndStaleDraftUseSharedCommands() async throws {
    let url = try libraryFixture(),store = DocumentStore()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let a = try await libraryEditor(url,store:store),b = try await libraryEditor(url,store:store)
    await a.addItem(named:"Added")
    let added = try #require(a.selectedItem)
    #expect(a.item?.name == "Added")
    await a.renameItem("Renamed")
    try await libraryWait { b.editState?.library.items[added]?.name == "Renamed" }
    await a.deleteItem(); #expect(a.editState?.library.items[added] == nil)
    await a.undo(); #expect(a.editState?.library.items[added]?.name == "Renamed")
    let first = try #require(b.item?.board?.tracks.ids.first(where: { _ in true }))
    b.select(.track(first)); b.beginProperties(); b.draft?.fields["Width"] = "9"
    await a.renameItem("Changed elsewhere")
    await b.applyDraft()
    #expect(b.draft != nil && b.draft?.error != nil)
    b.draft = nil
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[a,b],askLibrary:{ _ in .discard }) { _ in .cancel })
}
@MainActor @Test(.isolatedSettings) func libraryAllCanvasToolsCommitTypedPrimitivesAndUndoToClean() async throws {
    for schematic in [false,true] {
        let url = try libraryFixture(schematic),store = DocumentStore()
        defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
        let editor = try await libraryEditor(url,store:store)
        let tools = editor.tools.filter { $0 != .select }
        for (index,tool) in tools.enumerated() {
            try await libraryWait { !editor.isSceneLoading }
            if tool == .image { editor.prepareImage(try SheetImage(data: libraryImageFixture(), filename: "Logo.bmp"), embedded: true, keepAspect: true) }
            else { editor.tool = tool }
            let x = Double(index+1)*2_000_000
            await editor.placeByClicks(Array([.init(x:x,y:0),.init(x:x+1_000_000,y:500_000),.init(x:x,y:1_000_000),.init(x:x+1_000_000,y:1_000_000),.init(x:x-1_000_000,y:0)].prefix(PlacementSequence(tool).count ?? 5)))
            #expect(editor.editState?.undoCount == index+1 && editor.error == nil,"\(tool): \(editor.error ?? "")")
        }
        #expect(editor.editState?.undoCount == tools.count)
        for _ in tools { await editor.undo() }
        #expect(editor.editState?.dirty == false)
        #expect(await CatalogCloseCoordinator.prepare([],libraries:[editor]) { _ in .cancel })
    }
}
/// New symbol objects take Altium's default colours under either display theme, in the model and in the saved file.
@MainActor @Test(.isolatedSettings) func placedSymbolObjectsSaveAltiumDefaultColoursUnderEveryTheme() async throws {
    let defaults = EditorSettings.store
    defer { defaults.removeObject(forKey:DisplaySettings.themeKey) }
    for theme in SchematicTheme.allCases {
        defaults.set(theme.rawValue,forKey:DisplaySettings.themeKey)
        let url = try libraryFixture(true),store = DocumentStore()
        defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
        let editor = try await libraryEditor(url,store:store),before = Set(try #require(editor.item?.schematic).nodes.ids)
        let tools = editor.tools.filter { $0 != .select }
        for (index,tool) in tools.enumerated() {
            try await libraryWait { !editor.isSceneLoading }
            if tool == .image { editor.prepareImage(try SheetImage(data: libraryImageFixture(), filename: "Logo.bmp"), embedded: true, keepAspect: true) }
            else { editor.tool = tool }
            let x = Double(index+1)*2_000_000
            await editor.placeByClicks(Array([.init(x:x,y:0),.init(x:x+1_000_000,y:500_000),.init(x:x,y:1_000_000),.init(x:x+1_000_000,y:1_000_000),.init(x:x-1_000_000,y:0)].prefix(PlacementSequence(tool).count ?? 5)))
        }
        func expected(_ node: SchematicNode) -> (UInt32,UInt32) {
            (SchematicTheme.altiumDefaults[.init(node.recordKind,"COLOR")] ?? 0,SchematicTheme.altiumDefaults[.init(node.recordKind,"AREACOLOR")] ?? 0)
        }
        let sheet = try #require(editor.item?.schematic),added = sheet.nodes.ids.filter { !before.contains($0) }.compactMap { sheet.nodes[$0] }.filter { $0.record != .implementationList }  // B213: the first placement adds the empty implementation list
        #expect(added.count == tools.count && added.allSatisfy { $0.color != 0 || [.pin,.textFrame,.image].contains($0.record) })
        for node in added { #expect((node.color,node.areaColor) == expected(node),"\(theme) \(node.recordKind)") }
        #expect(added.first { $0.record == .rectangle }?.solid == true)
        #expect(await editor.save())
        #expect(await CatalogCloseCoordinator.prepare([],libraries:[editor]) { _ in .cancel })
        let reopened = try await libraryEditor(url,store:store),nodes = try #require(reopened.item?.schematic).nodes
        for node in added {
            let match = nodes.ids.compactMap { nodes[$0] }.first { $0.recordKind == node.recordKind && $0.location == node.location }
            #expect(match.map { ($0.color,$0.areaColor) == expected(node) } == true,"\(theme) saved \(node.recordKind)")
        }
        #expect(await CatalogCloseCoordinator.prepare([],libraries:[reopened]) { _ in .cancel })
    }
}
@MainActor private final class LibrarySceneGate {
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
@MainActor @Test(.isolatedSettings) func librarySaveConflictKeepsDirtyEditorOpenAndSourceUnchanged() async throws {
    let url = try libraryFixture(),store = DocumentStore()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url,store:store)
    let gate = LibrarySceneGate(); editor.sceneCheckpoint = { await gate.pause() }
    defer { gate.resume(); editor.sceneCheckpoint = nil }
    editor.select(.track(try #require(editor.item?.board?.tracks.ids.first(where: { _ in true })))); await editor.rotateSelection()
    try await libraryWait { gate.reached }
    let external = LibraryFixture.pcb(opaqueDependency:true)
    try external.write(to:url)
    #expect(!(await CatalogCloseCoordinator.prepare([],libraries:[editor],askLibrary:{ _ in .save }) { _ in .cancel }))
    #expect(!editor.isClosed && editor.editState?.dirty == true && editor.error != nil)
    let conflict = try #require(editor.error)
    gate.resume()
    try await libraryWait { !editor.isSceneLoading }
    #expect(editor.scene != nil && editor.error == conflict)
    #expect(!editor.isClosed && editor.editState?.dirty == true)
    #expect(try Data(contentsOf:url) == external)
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[editor],askLibrary:{ _ in .discard }) { _ in .cancel })
}
@MainActor @Test(.isolatedSettings) func symbolPartAndDisplayModeAreViewStateAndCancelPrimitiveDraft() async throws {
    let url = try libraryFixture(true),store = DocumentStore()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url,store:store)
    let baseline = try #require(editor.editState?.library),sheet = try #require(editor.item?.schematic)
    let id = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .pin })
    editor.select(.node(id)); editor.beginProperties(); #expect(editor.draft != nil)
    editor.part = 2; editor.displayMode = 1
    #expect(editor.draft == nil && editor.selection.isEmpty && editor.editState?.dirty == false)
    #expect(editor.editState?.library.hasSameContent(as:baseline) == true)
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[editor]) { _ in .cancel })
}

@MainActor @Test(.isolatedSettings) func libraryCloseReservationRevealsTheLeasedBlockingLibrary() async throws {
    let firstURL = try libraryFixture(),secondURL = try libraryFixture(),store = DocumentStore()
    defer {
        try? FileManager.default.removeItem(at:firstURL.deletingLastPathComponent())
        try? FileManager.default.removeItem(at:secondURL.deletingLastPathComponent())
    }
    let first = try await libraryEditor(firstURL,store:store),second = try await libraryEditor(secondURL,store:store)
    first.select(.track(try #require(first.item?.board?.tracks.ids.first(where: { _ in true })))); await first.rotateSelection()
    let session = try #require(second.session),lease = try await session.acquireControl(client:"close regression")
    var revealed: [LibraryViewer] = []
    #expect(!(await CatalogCloseCoordinator.prepare([],libraries:[first,second],revealLibrary:{ revealed.append($0) },askLibrary:{ _ in .discard }) { _ in .cancel }))
    #expect(revealed.last === second && !first.isClosed && !second.isClosed && first.editState?.dirty == true)
    try await session.releaseControl(lease)
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[first,second],askLibrary:{ _ in .discard }) { _ in .cancel })
}

@MainActor @Test(.isolatedSettings) func changingLibraryGridSpacingKeepsHiddenGridHidden() async throws {
    let url = try libraryFixture(),store = DocumentStore()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url,store:store)
    editor.showGrid = false; editor.grid = 500_000
    #expect(editor.controls.grid == nil)
    editor.showGrid = true
    #expect(editor.controls.grid == 500_000)
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[editor]) { _ in .cancel })
}

@MainActor @Test(.isolatedSettings) func libraryPropertyDraftPreservesUntouchedAngleBits() async throws {
    let url = try libraryFixture(),store = DocumentStore()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url,store:store)
    let base = try #require(editor.editState?.version),item = try #require(editor.selectedItem)
    let h = PrimitiveHeader(layer:PcbLayer(0x01000001)),shape = PadShape(shape:2,sizeX:100_000,sizeY:200_000)
    let angle = 1.0/3.0,end = 33.69006752597979
    var node = SchematicNode(recordKind:SchematicRecord.arc.rawValue,content:.arc(radiusX:100_000,radiusY:100_000,start:angle,end:end)); node.part = 1
    let values: [LibraryPrimitive] = [
        .pad(.init(header:h,designator:"1",x:0,y:0,top:shape,middle:shape,bottom:shape,holeSize:0,rotation:angle,plated:true,stackMode:0)),
        .text(.init(header:h,x:0,y:0,height:100_000,strokeWidth:10_000,rotation:end,mirrored:false,kind:1,font:"Arial",text:"Text")),
        .fill(.init(header:h,x1:0,y1:0,x2:100_000,y2:200_000,rotation:angle)),
        .arc(.init(header:h,centerX:0,centerY:0,radius:100_000,startAngle:angle,endAngle:end,width:10_000)),.node(node)
    ]
    func angles(_ value: LibraryPrimitive) -> [Double] {
        switch value {
        case let .pad(r): [r.rotation]
        case let .text(r): [r.rotation]
        case let .fill(r): [r.rotation]
        case let .arc(r): [r.startAngle,r.endAngle]
        case let .node(n): if case let .arc(_,_,a,b) = n.content { [a,b] } else { [] }
        default: []
        }
    }
    for value in values {
        let draft = LibraryPrimitiveDraft(base:base,item:item,object:nil,value:value,unit:.mil)
        draft.fields["X"] = "1"
        #expect(try angles(draft.value()).map(\.bitPattern) == angles(value).map(\.bitPattern))
    }
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[editor]) { _ in .cancel })
}

@MainActor @Test(.isolatedSettings) func libraryDocumentShortcutsDoNothingWhilePropertiesAreDrafted() async throws {
    let url = try libraryFixture(),store = DocumentStore()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url,store:store)
    editor.select(.track(try #require(editor.item?.board?.tracks.ids.first(where: { _ in true })))); await editor.rotateSelection()
    try await libraryWait { !editor.isSceneLoading }
    editor.beginProperties(); let draft = try #require(editor.draft),version = try #require(editor.editState?.version)
    draft.fields["Width"] = "8"
    await editor.undo(); await editor.redo(); await editor.rotateSelection(); await editor.deleteSelection()
    #expect(editor.draft === draft && editor.editState?.version == version && editor.editState?.undoCount == 1)
    await editor.applyDraft()
    #expect(editor.draft == nil && editor.editState?.undoCount == 2)
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[editor],askLibrary:{ _ in .discard }) { _ in .cancel })
}

@MainActor @Test(.isolatedSettings) func accessibleLibraryInsertionDraftAllocatesOnlyWhenApplied() async throws {
    let url = try libraryFixture(),store = DocumentStore()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url,store:store)
    let before = try #require(editor.item?.board?.tracks.slotCount)
    editor.tool = .track
    #expect(editor.controls.accessibilityHint?.contains("Click to place each point of the track") == true)
    for _ in 0..<100 { editor.beginInsertDraft(); #expect(editor.draft?.object == nil); editor.draft = nil }
    #expect(editor.item?.board?.tracks.slotCount == before && editor.editState?.dirty == false)
    // Applied, the draft is the tool's template (editor-ux F2): the track is added by its clicks.
    editor.beginInsertDraft(); editor.draft?.fields["Width"] = "8"; await editor.applyDraft()
    #expect(editor.draft == nil && editor.editState?.undoCount == 0 && editor.item?.board?.tracks.slotCount == before)
    editor.click(.init(x:0,y:0)); editor.click(.init(x:1_000_000,y:0)); editor.controls.onRightClick?(); await editor.editsApplied()
    #expect(editor.editState?.undoCount == 1 && editor.item?.board?.tracks.ids.map(\.slot).max() == UInt32(before))
    await editor.undo(); #expect(editor.editState?.dirty == false)
    editor.tool = .select
    #expect(editor.controls.accessibilityHint?.contains("Drag primitives to move") == true)
    #expect(editor.controls.accessibilityHint?.contains("Drag empty space to select on Mac") == true)
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[editor]) { _ in .cancel })
}

@MainActor @Test(.isolatedSettings) func freeLibraryTabCloseRemovesProjectAndReleasesItsScopes() async throws {
    let url = try libraryFixture(),scopes = SecurityScopes(),grant = DocumentStore.Owner.make()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let settings = LibrarySettingsModel(url:url.deletingLastPathComponent().appendingPathComponent("settings.json"))
    let model = BoardViewModel(scopes:scopes,librarySettings:settings)
    scopes.hold(url,for:grant)
    await model.openDocument(url)
    let editor = try #require(model.libraryViewers.values.first); await editor.waitUntilLoaded()
    scopes.release(grant)
    #expect(scopes.owners(of:url).contains(editor.owner))
    let close = try #require(model.closeTab(editor.tab)); await close.value
    try await libraryWait { model.projects.isEmpty && model.libraryViewers.isEmpty && scopes.owners(of:url).isEmpty }
    #expect(model.tabs.isEmpty && editor.isClosed)
}

@MainActor @Test(.isolatedSettings) func liveCatalogPreviewTracksOriginalEditorAndRejectsOutsideRootAndOverrideConflict() async throws {
    let url = try libraryFixture(),other = try libraryFixture()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()); try? FileManager.default.removeItem(at:other.deletingLastPathComponent()) }
    let resolver = try CatalogReferenceResolver(file:url)
    let listing = try await resolver.list(url),entry = try #require(listing.entries.first)
    let preview = CatalogPreviewViewer(); preview.load(entry,resolver:resolver)
    try await libraryWait { preview.scene != nil }
    let model = BoardViewModel(scopes:SecurityScopes(),librarySettings:LibrarySettingsModel(url:url.deletingLastPathComponent().appendingPathComponent("settings.json")))
    await model.editOriginalLibrary(entry)
    let editor = try #require(model.libraryViewers.values.first)
    #expect(editor.item?.name == entry.name)
    editor.select(.track(try #require(editor.item?.board?.tracks.ids.first(where: { _ in true })))); editor.beginProperties(); editor.draft?.fields["Width"] = "8"; await editor.applyDraft()
    func hasWidth(_ width: Double) -> Bool { preview.scene?.objects.contains { if case let .track(_,_,w) = $0.geometry { w == width } else { false } } == true }
    try await libraryWait { hasWidth(80_000) }
    await #expect(throws:CatalogError.self) { _ = try await resolver.preview(entry,parameters:["Name":"one","NAME":"two"]) }
    let outsideResolver = try CatalogReferenceResolver(file:other),outside = try #require(try await outsideResolver.list(other).entries.first)
    let owner = DocumentStore.Owner.make()
    _ = try await DocumentStore.shared.library(at:other,for:owner)
    await #expect(throws:CatalogError.self) { _ = try await resolver.preview(outside) }
    await DocumentStore.shared.releaseLibraryOwner(owner)
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[editor],askLibrary:{ _ in .discard }) { _ in .cancel })
    try await libraryWait { hasWidth(50) }
    await preview.close(); #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func registeredLibrarySaveFolderAndBookmarkSurviveAtomicSave() async throws {
    let url = try libraryFixture(),folder = url.deletingLastPathComponent(),config = folder.appendingPathComponent("settings.json")
    defer { try? FileManager.default.removeItem(at:folder) }
    let settings = LibrarySettingsModel(url:config),scopes = SecurityScopes()
    await settings.add([url]); let entry = try #require(settings.libraries.first?.library)
    let model = BoardViewModel(scopes:scopes,librarySettings:settings)
    await settings.open(entry.id,in:model)
    let editor = try #require(model.libraryViewers.values.first); await editor.waitUntilLoaded()
    await editor.grantSaveFolder(folder)
    #expect(settings.libraries.first?.library.locations[.catalogFolder] == folder.path)
    editor.select(.track(try #require(editor.item?.board?.tracks.ids.first(where: { _ in true })))); editor.beginProperties(); editor.draft?.fields["Width"] = "8"; await editor.applyDraft()
    #expect(await editor.save())
    let registry = try LibraryRegistry(url:config),restored = try #require(await registry.libraries().first)
    #expect(restored.id == entry.id && restored.enabled == entry.enabled)
    let source = try await registry.resolve(entry.id,role:.source),saveFolder = try await registry.resolve(entry.id,role:.catalogFolder)
    #expect(DocumentStore.locator(source.path) == DocumentStore.locator(url.path) && DocumentStore.locator(saveFolder.path) == DocumentStore.locator(folder.path))
    #expect(await model.closeAll())
}

@MainActor @Test(.isolatedSettings) func liveCatalogPreviewShowsRenameRemovalAndFinalSavedEntryFailures() async throws {
    let url = try libraryFixture(),store = DocumentStore.shared
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let resolver = try CatalogReferenceResolver(file:url),entry = try #require(try await resolver.list(url).entries.first)
    let preview = CatalogPreviewViewer(); preview.load(entry,resolver:resolver)
    try await libraryWait { preview.scene != nil }
    let editor = try await libraryEditor(url,store:store)
    await editor.renameItem("Renamed")
    try await libraryWait { preview.scene == nil && preview.error?.contains("renamed or removed") == true }
    #expect(preview.problems.isEmpty)
    await editor.renameItem(entry.name)
    try await libraryWait { preview.scene != nil && preview.error == nil }
    await editor.deleteItem()
    try await libraryWait { preview.scene == nil && preview.error?.contains("renamed or removed") == true }
    await editor.undo()
    try await libraryWait { preview.scene != nil && preview.error == nil }
    editor.select(.track(try #require(editor.item?.board?.tracks.ids.first(where: { _ in true })))); editor.beginProperties(); editor.draft?.fields["Width"] = "8"; await editor.applyDraft()
    #expect(await editor.save())
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[editor]) { _ in .cancel })
    try await libraryWait { preview.scene == nil && preview.error?.contains("stale/invalid library entry") == true }
    #expect(preview.problems.isEmpty)
    await preview.close()
}

@MainActor @Test(.isolatedSettings) func compilerOnlyDirtyLibraryWindowAndQuitAskBeforeReleasingEdits() async throws {
    let url = try libraryFixture(), store = DocumentStore()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let project = try await ProjectSession.open(document: url, store: store)
    let session = try await project.library(at: url.path)
    let before = await session.current, item = before.document.order[0]
    let track = Array(before.document.items[item]!.board!.tracks.ids)[0]
    _ = try await session.apply([.move(item, [.track(track)], dx: 10, dy: 20)], base: before.token)
    var asked: [String] = []
    #expect(!(await CatalogCloseCoordinator.prepare([], sheets: [project], askSheet: { path in asked.append(path); return .cancel }) { _ in .cancel }))
    let canceledState = await session.state()
    #expect(asked == [url.path] && canceledState.dirty)
    asked = []
    let secondWindow = try await ProjectSession.open(document: url, store: store)
    #expect(try await secondWindow.library(at: url.path) === session)
    #expect(await CatalogCloseCoordinator.prepare([], sheets: [project, secondWindow], askSheet: { path in asked.append(path); return .save }) { _ in .cancel })
    let savedState = await session.state()
    #expect(asked == [url.path] && !savedState.dirty)
    await project.close(); await secondWindow.close()
}

@MainActor @Test(.isolatedSettings) func ownerLibraryRectangleAddsAndEnclosesDrawnObjects() async throws {
    for schematic in [true, false] {
        let url = try libraryFixture(schematic), viewer = try await libraryEditor(url, store: DocumentStore())
        defer { viewer.cancel(); try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        viewer.selectAll()
        let all = viewer.selection
        #expect(!all.isEmpty)
        let bounds = try #require(viewer.controls.selection?.bounds)
        let enclosing = SceneBounds(minX: bounds.minX - 1, minY: bounds.minY - 1, maxX: bounds.maxX + 1, maxY: bounds.maxY + 1)
        viewer.select(nil)
        viewer.selectRectangle(enclosing, enclosing: true, extending: false)
        #expect(viewer.selection == all)
        viewer.selectRectangle(.init(minX: bounds.maxX + 1000, minY: bounds.maxY + 1000, maxX: bounds.maxX + 2000, maxY: bounds.maxY + 2000), enclosing: false, extending: true)
        #expect(viewer.selection == all)
        let info = try #require(viewer.selectionInfo)
        #expect(info.parameters.isEmpty && info.links.isEmpty)
        if !schematic {
            let item = try #require(viewer.selectedItem)
            let tracks = [Int64(0), 4_000].map { y in LibraryPrimitive.track(Track(header: .init(layer: PcbLayer(0x0100_0001)), startX: 20_000_000, startY: y, endX: 20_100_000, endY: y, width: 1_000)) }
            #expect(await viewer.perform(tracks.map { .insertObject(item, $0) }, label: "Close tracks"))
            try await libraryWait { !viewer.isSceneLoading }
            let choices = viewer.controls.onPick?(.init(x: 20_050_000, y: 0), 1_000, false)
            let lower = try #require(viewer.item?.board?.tracks.ids.first { viewer.item?.board?.tracks[$0]?.startX == 20_000_000 && viewer.item?.board?.tracks[$0]?.startY == 0 })
            #expect(choices?.isEmpty == true && viewer.selection == [.track(lower)])
            #expect(viewer.beginGesture(.init(x: 20_050_000, y: 0), tolerance: 4_000))
            #expect(viewer.controls.editOverlay.isEmpty)
            viewer.cancelGesture()
        }
    }
}

@MainActor @Test(.isolatedSettings) func ownerLibraryEnclosingIgnoresWhitespacePinName() async throws {
    let url = try libraryFixture(true), editor = try await libraryEditor(url, store: DocumentStore())
    defer { editor.cancel(); try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let item = try #require(editor.selectedItem), sheet = try #require(editor.item?.schematic)
    let commands = sheet.nodes.ids.compactMap { id -> LibraryEdit? in
        guard var node = sheet.nodes[id], case let .pin(length, flags, _, designator) = node.content else { return nil }
        node.content = .pin(length: length, conglomerate: flags, name: "   ", designator: designator)
        return .replaceObject(item, .node(id), .node(node))
    }
    try #require(!commands.isEmpty)
    #expect(await editor.perform(commands, label: "Whitespace pin names"))
    try await libraryWait { !editor.isSceneLoading }
    editor.selectAll()
    let all = editor.selection
    #expect(!all.isEmpty)
    var bounds = CGRect.null
    let scene = try #require(editor.scene), current = try #require(editor.item)
    try #require(scene.objects.contains { object in
        guard let id = object.identity.schematic, current.schematic?.nodes[id]?.record == .pin,
              all.contains(.node(id)), case let .text(text) = object.geometry, text.text == "   " else { return false }
        return SceneHit.outline(object.geometry).isEmpty
    })
    for object in scene.objects where LibraryScene.object(object.identity, in: current).map(all.contains) == true {
        let path = SceneHit.outline(object.geometry)
        if !path.isEmpty { bounds = bounds.union(path.boundingBoxOfPath) }
    }
    #expect(!bounds.isNull)
    editor.selectRectangle(.init(minX: bounds.minX - 1, minY: bounds.minY - 1, maxX: bounds.maxX + 1, maxY: bounds.maxY + 1), enclosing: true, extending: false)
    #expect(editor.selection == all)
}

/// QM-U4: Component Properties publishes once on Done (properties, units, parameters with visibility, footprint links in one
/// undo step); Cancel keeps nothing; an open draft blocks undo, save and close; a stale draft is refused.
@MainActor @Test(.isolatedSettings) func schLibComponentDialogCommitsOnceOnDoneAndProtectsDrafts() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:folder) }
    let url = folder.appending(path:"New.SchLib")
    try await LibraryFile.create(at:url)
    let store = DocumentStore(),viewer = try await libraryEditor(url,store:store)
    viewer.beginComponentProperties()
    let draft = try #require(viewer.componentDraft)
    draft.properties.libraryReference = "Authored"; draft.properties.designItemID = "D-1"; draft.properties.designator = "U"
    draft.addUnit()
    #expect(draft.snapshot.unitCount == 2 && viewer.partCount == 1 && viewer.editState?.undoCount == 0)
    draft.moveUnitUp(2); draft.removeUnit(2)
    draft.addParameter()
    #expect(draft.parameters.map(\.name) == ["Parameter"] && draft.parameters[0].visible == false)
    draft.parameters[0].name = "MPN"; draft.parameters[0].value = "First"; draft.parameters[0].visible = true
    draft.addParameter()
    #expect(draft.parameters.map(\.name) == ["MPN","Parameter"])
    draft.removeParameter(try #require(draft.selectedParameter))
    draft.addFootprint()
    draft.footprints[0].value.name = "Package"; draft.footprints[0].value.library = "Parts.PcbLib"
    let version = try #require(viewer.editState?.version)
    #expect(!viewer.canUndo && !viewer.canRedo)
    #expect(await !viewer.save())
    #expect(await !CatalogCloseCoordinator.prepare([],libraries:[viewer],askLibrary:{ _ in .discard }) { _ in .discard })
    #expect(viewer.componentDraft === draft && viewer.editState?.version == version)
    #expect(await draft.commit(viewer:viewer))
    #expect(draft.error == nil && viewer.componentDraft == nil && viewer.editState?.undoCount == 1)
    var snapshot = try SchLibComponent(try #require(viewer.item))
    let parameter = try #require(snapshot.parameters.first?.slot), footprint = try #require(snapshot.footprints.first?.slot)
    func parameterHidden() throws -> Bool? {
        let sheet = try #require(viewer.item?.schematic)
        return SchematicNodeID(sheet.document,parameter).flatMap { sheet.nodes[$0]?.hidden }
    }
    #expect(viewer.item?.name == "Authored" && snapshot.properties.designator == "U?" && snapshot.properties.designItemID == "D-1" && snapshot.unitCount == 1)
    #expect(snapshot.parameters.map(\.name) == ["MPN"] && snapshot.parameters.first?.value == "First")
    #expect(try parameterHidden() == false)
    #expect(snapshot.footprints.count == 1 && snapshot.footprints.first?.value.name == "Package" && snapshot.footprints.first?.value.library == "Parts.PcbLib")

    // Cancel: staged units and removals and typed values are dropped.
    viewer.beginComponentProperties()
    let cancelled = try #require(viewer.componentDraft)
    cancelled.addUnit(); cancelled.removeParameter(parameter); cancelled.removeFootprint(footprint); cancelled.properties.comment = "Dropped"
    viewer.componentDraft = nil
    snapshot = try SchLibComponent(try #require(viewer.item))
    #expect(viewer.editState?.undoCount == 1 && viewer.partCount == 1 && snapshot.parameters.count == 1 && snapshot.footprints.count == 1 && snapshot.properties.comment != "Dropped")

    // Visibility alone is a record replacement, still one step.
    viewer.beginComponentProperties()
    let hiding = try #require(viewer.componentDraft)
    #expect(hiding.parameters.first?.visible == true)
    hiding.parameters[0].visible = false
    #expect(await hiding.commit(viewer:viewer))
    #expect(try parameterHidden() == true && viewer.editState?.undoCount == 2)
    await viewer.undo()
    #expect(try parameterHidden() == false)

    // A closed draft publishes nothing.
    let closed = try #require(viewer.editState?.version)
    #expect(await !draft.commit(viewer:viewer))
    #expect(viewer.editState?.version == closed)

    viewer.beginComponentProperties()
    let stale = try #require(viewer.componentDraft),session = try #require(viewer.session),item = try #require(viewer.selectedItem)
    _ = try await session.apply([.component(item,.addUnit)],base:stale.base)
    stale.properties.comment = "Stale"
    #expect(await !stale.commit(viewer:viewer))
    #expect(stale.error != nil && viewer.componentDraft === stale)
    viewer.componentDraft = nil
    await viewer.undo()
    #expect(viewer.partCount == 1)
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[viewer],askLibrary:{ _ in .discard }) { _ in .discard })
}

@MainActor @Test(.isolatedSettings) func schLibComponentMappingsRemainVisibleAfterRemovingTheirUnit() async throws {
    let url = try libraryFixture(true),store = DocumentStore()
    defer { try? FileManager.default.removeItem(at:url.deletingLastPathComponent()) }
    let viewer = try await libraryEditor(url,store:store)
    viewer.beginComponentProperties()
    let draft = try #require(viewer.componentDraft)
    draft.addFootprint()
    draft.footprints[0].value.name = "Package"; draft.footprints[0].mappings = [.init(pin:"2",pads:["B"])]
    #expect(await draft.commit(viewer:viewer))
    viewer.beginComponentProperties()
    let next = try #require(viewer.componentDraft)
    next.removeUnit(2)
    #expect(!next.snapshot.pins.contains("2") && next.mappingPins(next.footprints[0]).contains("2"))
    next.footprints[0].mappings = []
    #expect(await next.commit(viewer:viewer))
    #expect(next.error == nil)
    viewer.beginComponentProperties()
    let reopened = try #require(viewer.componentDraft)
    #expect(reopened.footprints[0].mappings.isEmpty && !reopened.mappingPins(reopened.footprints[0]).contains("2"))
    viewer.componentDraft = nil
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[viewer],askLibrary:{ _ in .discard }) { _ in .discard })
}

/// QM-U4 review: renames that depend on each other (Manufacturer -> MPN while MPN -> OrderCode) apply together, keeping each
/// parameter's record; a duplicate final name is refused with nothing published.
@MainActor @Test(.isolatedSettings) func schLibComponentDependentParameterRenamesApplyTogether() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:folder) }
    let url = folder.appending(path:"Renames.SchLib")
    try await LibraryFile.create(at:url)
    let store = DocumentStore(),viewer = try await libraryEditor(url,store:store)
    viewer.beginComponentProperties()
    let setup = try #require(viewer.componentDraft)
    for (name,value) in [("Manufacturer","TI"),("MPN","LM358DR")] {
        setup.addParameter(); setup.parameters[setup.parameters.count-1].name = name; setup.parameters[setup.parameters.count-1].value = value
    }
    #expect(await setup.commit(viewer:viewer))
    let before = try SchLibComponent(try #require(viewer.item)).parameters
    #expect(before.map(\.name) == ["Manufacturer","MPN"])
    viewer.beginComponentProperties()
    let draft = try #require(viewer.componentDraft)
    draft.parameters[0].name = "MPN"; draft.parameters[1].name = "MPN"
    #expect(await !draft.commit(viewer:viewer))
    #expect(draft.error != nil && viewer.editState?.undoCount == 1)
    draft.parameters[1].name = "OrderCode"; draft.parameters[1].visible = true
    #expect(await draft.commit(viewer:viewer))
    let after = try SchLibComponent(try #require(viewer.item)).parameters
    #expect(after.map(\.slot) == before.map(\.slot) && after.map(\.name) == ["MPN","OrderCode"] && after.map(\.value) == ["TI","LM358DR"])
    let sheet = try #require(viewer.item?.schematic)
    #expect(SchematicNodeID(sheet.document,before[1].slot).flatMap { sheet.nodes[$0]?.hidden } == false)
    #expect(viewer.editState?.undoCount == 2)
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[viewer],askLibrary:{ _ in .discard }) { _ in .discard })
}

@MainActor @Test(.isolatedSettings) func schLibSelectedUnitClampsAfterUndoAndSharedRemoval() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:folder) }
    let url = folder.appending(path:"Units.SchLib")
    try await LibraryFile.create(at:url)
    let store = DocumentStore(),viewer = try await libraryEditor(url,store:store)
    defer { viewer.cancel() }
    let item = try #require(viewer.selectedItem)
    #expect(await viewer.perform([.component(item,.addUnit)],label:"Add Unit B"))
    viewer.part = 2
    await viewer.undo()
    try await libraryWait { !viewer.isSceneLoading }
    #expect(viewer.part == 1 && viewer.partCount == 1 && viewer.scene != nil && viewer.error == nil)
    #expect(await viewer.perform([.component(item,.addUnit)],label:"Add Unit B"))
    viewer.part = 2
    let other = try await libraryEditor(url,store:store)
    defer { other.cancel() }
    #expect(await other.perform([.component(item,.removeUnit(2))],label:"Remove Unit B"))
    try await libraryWait { viewer.part == 1 && !viewer.isSceneLoading }
    #expect(viewer.partCount == 1 && viewer.scene != nil && viewer.error == nil)
}

@MainActor @Test(.isolatedSettings) func wholeLibraryItemClipboardCopiesAcrossOpenLibrariesAndUndoes() async throws {
    let aURL = try libraryFixture(), bURL = try libraryFixture(), store = DocumentStore()
    defer {
        try? FileManager.default.removeItem(at:aURL.deletingLastPathComponent())
        try? FileManager.default.removeItem(at:bURL.deletingLastPathComponent())
    }
    let a = try await libraryEditor(aURL,store:store), b = try await libraryEditor(bURL,store:store)
    let initial = try #require(b.item?.board)
    await a.copyLibraryItem()
    #expect(b.canPasteLibraryItem)
    await b.pasteLibraryItem()
    #expect(b.error == nil)
    #expect(b.items.count == 2)
    #expect(b.item?.board?.document != initial.document)
    await b.duplicateLibraryItem()
    #expect(b.error == nil)
    #expect(b.items.count == 3)
    #expect(Set(b.items.map(\.value.name)).count == 3)
    await b.undo(); await b.undo()
    #expect(b.items.count == 1)
    #expect(b.editState?.dirty == false)
    #expect(a.items.count == 1)
    #expect(await CatalogCloseCoordinator.prepare([],libraries:[a,b],askLibrary:{ _ in .discard }) { _ in .cancel })
}

@MainActor @Test(.isolatedSettings) func j7LibraryPlacementDraftKeepsFontsAcrossUndo() async throws {
    let url = try libraryFixture(true), store = DocumentStore()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url, store: store)
    let before = try #require(editor.editState), beforeFonts = editor.item?.fonts
    editor.tool = .text; editor.beginInsertDraft()
    let draft = try #require(editor.draft)
    draft.fields["Font"] = "Courier New 13 Bold"
    await editor.applyDraft()
    #expect(editor.draft == nil && editor.editState?.undoCount == before.undoCount)
    for undo in [true, false] {
        await editor.placeByClicks([.init(x: 10_000_000, y: 10_000_000)])
        try await libraryWait { editor.editState?.undoCount == before.undoCount + 1 && !editor.isSceneLoading }
        let item = try #require(editor.item), sheet = try #require(item.schematic)
        let node = try #require(sheet.drawingOrder.compactMap { sheet.nodes[$0] }.last { $0.record == .label })
        #expect(item.fonts[node.font - 1] == .init(name: "Courier New", size: 13, bold: true))
        if undo {
            await editor.undo()
            try await libraryWait { editor.editState?.undoCount == before.undoCount && !editor.isSceneLoading }
            #expect(editor.item?.fonts == beforeFonts)
        }
    }
    #expect(await editor.save())
    let reopened = try SchematicLibrary(contentsOf: url).symbol(named: "Symbol", preservingRoot: true)
    let node = try #require(reopened.schematic.drawingOrder.compactMap { reopened.schematic.nodes[$0] }.last { $0.record == .label })
    #expect(reopened.fonts[node.font - 1] == .init(name: "Courier New", size: 13, bold: true))
    #expect(await CatalogCloseCoordinator.prepare([], libraries: [editor]) { _ in .cancel })
}

@MainActor @Test(.isolatedSettings) func libraryImageToolPlacesSavesAndReopens() async throws {
    let url = try libraryFixture(true), store = DocumentStore()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let bytes = libraryImageFixture()
    let editor = try await libraryEditor(url, store: store)
    editor.prepareImage(try SheetImage(data: bytes, filename: "Logo.bmp"), embedded: true, keepAspect: true)
    #expect(editor.tool == .image && editor.tools.contains(.image))
    editor.click(.init(x: 1_000_000, y: 1_000_000)); editor.click(.init(x: 3_000_000, y: 2_000_000))
    await editor.editsApplied()
    try await libraryWait { editor.item?.schematic?.embeddedImages["Logo.bmp"] == bytes }
    #expect(await editor.save())
    let id = try #require(editor.item?.schematic?.drawingOrder.first { editor.item?.schematic?.nodes[$0]?.record == .image })
    let original = try #require(editor.item?.schematic?.nodes[id]), order = editor.item?.schematic?.drawingOrder
    var replacement = bytes; replacement[54] = 255; replacement[56] = 0
    let replacementURL = url.deletingLastPathComponent().appending(path: "Replacement.bmp"); try replacement.write(to: replacementURL)
    #expect(await editor.replaceImage(nodeID: id, from: replacementURL))
    try await libraryWait { editor.item?.schematic?.embeddedImages["Replacement.bmp"] == replacement }
    #expect(editor.item?.schematic?.nodes[id]?.location == original.location && editor.item?.schematic?.nodes[id]?.content == original.content)
    #expect(editor.item?.schematic?.drawingOrder == order)
    #expect(await editor.save())
    let replaced = try SchematicLibrary(contentsOf: url).symbol(named: try #require(editor.item?.name))
    #expect(replaced.schematic.embeddedImages["Replacement.bmp"] == replacement)
    await editor.undo()
    try await libraryWait { editor.item?.schematic?.nodes[id] == original }
    #expect(await editor.save())
    #expect(await CatalogCloseCoordinator.prepare([], libraries: [editor], askLibrary: { _ in .cancel }) { _ in .cancel })
    let reopened = try await libraryEditor(url, store: DocumentStore())
    #expect(reopened.item?.schematic?.embeddedImages["Logo.bmp"] == bytes)
    #expect(reopened.scene?.objects.contains { if case .image = $0.geometry { true } else { false } } == true)
    #expect(await CatalogCloseCoordinator.prepare([], libraries: [reopened], askLibrary: { _ in .cancel }) { _ in .cancel })
}

private func libraryImageFixture() -> Data {
    var bytes = Data([0x42, 0x4D])
    func word<T: FixedWidthInteger>(_ value: T) { var value = value.littleEndian; withUnsafeBytes(of: &value) { bytes.append(contentsOf: $0) } }
    word(UInt32(58)); word(UInt32(0)); word(UInt32(54)); word(UInt32(40)); word(Int32(1)); word(Int32(1))
    word(UInt16(1)); word(UInt16(24)); word(UInt32(0)); word(UInt32(4))
    for _ in 0..<4 { word(UInt32(0)) }; bytes += Data([0, 0, 255, 0])
    return bytes
}

@MainActor @Test(.isolatedSettings, arguments: ["save", "discard", "cancel"], [false, true])
func libraryCloseDrainsQueuedPlacementAndDragBeforeDecisions(decision: String, drag: Bool) async throws {
    let url = try libraryFixture(), original = try Data(contentsOf: url)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url, store: DocumentStore())
    editor.snap = false
    if drag {
        let id = try #require(editor.item?.board?.tracks.ids.first(where: { _ in true })), track = try #require(editor.item?.board?.tracks[id])
        let start = ScenePoint(x: Double(track.endX), y: Double(track.endY))
        try #require(editor.beginGesture(start, tolerance: 100))
        editor.endGesture(.init(x: start.x + 100_000, y: start.y))
    } else {
        editor.tool = .track
        editor.click(.init(x: 10_000_000, y: 10_000_000)); editor.click(.init(x: 11_000_000, y: 10_000_000))
        editor.finishObject()
    }
    // Still on the main actor: the completed edit's queued task has not started yet, but the queue counts it.
    #expect(editor.isMutating && editor.editState?.undoCount == 0)
    var asked = false
    let closed = await CatalogCloseCoordinator.prepare([], libraries: [editor], askLibrary: { viewer in
        asked = true
        #expect(viewer.editState?.dirty == true && viewer.editState?.undoCount == 1)
        switch decision { case "save": return .save; case "discard": return .discard; default: return .cancel }
    }) { _ in .cancel }
    #expect(asked && closed == (decision != "cancel"))
    if decision == "save" { #expect(try Data(contentsOf: url) != original) }
    else { #expect(try Data(contentsOf: url) == original) }
    if decision == "cancel" {
        #expect(editor.editState?.dirty == true && editor.editState?.undoCount == 1)
        #expect(await CatalogCloseCoordinator.prepare([], libraries: [editor], askLibrary: { _ in .discard }) { _ in .cancel })
    }
}

/// A Delete sent while a placement runs is queued behind it, not dropped; Save sent right after a click waits for that
/// click's object (the saved file has it, the tab is clean after).
@MainActor @Test(.isolatedSettings) func libraryEditsQueueBehindARunningPlacementAndSaveWaitsForThem() async throws {
    let url = try libraryFixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url, store: DocumentStore())
    editor.snap = false
    let tracks = try #require(editor.item?.board?.tracks), track = try #require(tracks.ids.first(where: { _ in true }))
    let gate = LibrarySceneGate()
    editor.queue.beforeEach = { await gate.pause() }
    editor.tool = .pad; editor.click(.init(x: 0, y: 3_000_000))
    try await libraryWait { gate.reached }
    editor.tool = .select; editor.select(.track(track))
    let delete = Task { await editor.deleteSelection() }
    try await libraryWait { editor.queue.running == 2 }
    #expect(editor.isMutating && editor.editState?.undoCount == 0)
    editor.queue.beforeEach = nil; gate.resume()
    await delete.value
    #expect(editor.item?.board?.tracks[track] == nil && editor.editState?.undoCount == 2)
    editor.tool = .pad; editor.click(.init(x: 1_000_000, y: 3_000_000))
    #expect(await editor.save())
    #expect(editor.editState?.dirty == false && editor.editState?.undoCount == 3)
    #expect(await CatalogCloseCoordinator.prepare([], libraries: [editor], askLibrary: { _ in .cancel }) { _ in .cancel })
    let reopened = try await libraryEditor(url, store: DocumentStore())
    let pads = try #require(reopened.item?.board?.pads)
    #expect(Set(pads.ids.compactMap { pads[$0] }.filter { $0.y == 3_000_000 }.map(\.x)).isSuperset(of: [0, 1_000_000]))
    #expect(reopened.item?.board?.tracks.count == tracks.count - 1)
    #expect(await CatalogCloseCoordinator.prepare([], libraries: [reopened], askLibrary: { _ in .cancel }) { _ in .cancel })
}

/// A close drains the library queue: a paste click and an edit queued behind it both land before the close asks.
@MainActor @Test(.isolatedSettings) func libraryCloseWaitsForAPasteClickAndAQueuedEdit() async throws {
    let url = try libraryFixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url, store: DocumentStore())
    editor.snap = false
    try await libraryWait { !editor.isSceneLoading }
    let tracks = try #require(editor.item?.board?.tracks), item = try #require(editor.selectedItem)
    let track = try #require(tracks.ids.first(where: { _ in true }))
    // Duplicate (not Copy): paste mode without the shared clipboard.
    editor.select(.track(track)); editor.duplicateSelection(); await editor.clipboardApplied()
    let gate = LibrarySceneGate()
    editor.queue.beforeEach = { await gate.pause() }
    editor.click(.init(x: 5_000_000, y: 5_000_000))
    try await libraryWait { gate.reached }
    let edit = Task { await editor.perform([.delete(item, [.track(track)])], label: "Delete") }
    try await libraryWait { editor.queue.running == 2 }
    var asked = false
    let close = Task {
        await CatalogCloseCoordinator.prepare([], libraries: [editor], askLibrary: { viewer in
            asked = true
            #expect(viewer.editState?.undoCount == 2 && viewer.item?.board?.tracks.count == tracks.count)
            return .discard
        }) { _ in .cancel }
    }
    try await Task.sleep(for: .milliseconds(50))
    #expect(!asked)
    editor.queue.beforeEach = nil; gate.resume()
    #expect(await close.value && asked)
    #expect(await edit.value)
}

/// An Undo sent while a Cut is on the library queue runs after it, not dropped.
@MainActor @Test(.isolatedSettings) func libraryUndoDuringACutRunsAfterIt() async throws {
    let url = try libraryFixture()
    defer { LibraryViewer.clipboard = nil; try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url, store: DocumentStore())
    try await libraryWait { !editor.isSceneLoading }
    let track = try #require(editor.item?.board?.tracks.ids.first(where: { _ in true }))
    let gate = LibrarySceneGate()
    editor.queue.beforeEach = { await gate.pause() }
    editor.select(.track(track)); editor.controls.onCut?()
    try await libraryWait { gate.reached && editor.isMutating }
    let undo = Task { await editor.undo() }
    try await libraryWait { editor.queue.running == 2 }
    editor.queue.beforeEach = nil; gate.resume()
    await editor.clipboardApplied(); await undo.value
    #expect(LibraryViewer.clipboard != nil && editor.editState?.undoCount == 0 && editor.editState?.redoCount == 1 && !editor.isMutating)
    #expect(editor.item?.board?.tracks[track] != nil)
    #expect(await CatalogCloseCoordinator.prepare([], libraries: [editor], askLibrary: { _ in .discard }) { _ in .cancel })
}

/// DF-1371 (1): Save is enabled while an edit is queued on a clean tab (the save drains the queue first).
@MainActor @Test(.isolatedSettings) func librarySaveIsEnabledWhileAnEditIsQueued() async throws {
    let url = try libraryFixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url, store: DocumentStore())
    try await libraryWait { !editor.isSceneLoading }
    let item = try #require(editor.selectedItem), track = try #require(editor.item?.board?.tracks.ids.first(where: { _ in true }))
    #expect(!editor.canSave)
    let gate = LibrarySceneGate()
    editor.queue.beforeEach = { await gate.pause() }
    let edit = Task { await editor.perform([.delete(item, [.track(track)])], label: "Delete") }
    try await libraryWait { gate.reached }
    #expect(editor.canSave)
    editor.queue.beforeEach = nil; gate.resume()
    #expect(await edit.value)
    #expect(await editor.save() && !editor.canSave)
}

/// DF-1371 (2): a Cut enters its tab's queue at arrival: it runs while another tab's clipboard operation is still pending.
@MainActor @Test(.isolatedSettings) func libraryCutRunsInArrivalOrderWhileAnotherTabsClipboardIsPending() async throws {
    let url = try libraryFixture(), otherURL = try libraryFixture()
    defer { LibraryViewer.clipboard = nil; try? FileManager.default.removeItem(at: url.deletingLastPathComponent()); try? FileManager.default.removeItem(at: otherURL.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url, store: DocumentStore()), other = try await libraryEditor(otherURL, store: DocumentStore())
    try await libraryWait { !editor.isSceneLoading && !other.isSceneLoading }
    let track = try #require(editor.item?.board?.tracks.ids.first(where: { _ in true }))
    let gate = LibrarySceneGate()
    other.queue.beforeEach = { await gate.pause() }
    other.select(.track(try #require(other.item?.board?.tracks.ids.first(where: { _ in true })))); other.controls.onCopy?()
    try await libraryWait { gate.reached }
    editor.select(.track(track)); editor.controls.onCut?()
    try await libraryWait { editor.item?.board?.tracks[track] == nil }
    other.queue.beforeEach = nil; gate.resume()
    await editor.clipboardApplied()
    #expect(LibraryViewer.clipboard != nil && editor.editState?.undoCount == 1)
}

/// DF-1371 fix: a Duplicate waiting in the clipboard chain behind another tab's operation starts no paste when its tab moved on.
@MainActor @Test(.isolatedSettings) func libraryDuplicateWaitingInTheClipboardChainDoesNotPasteAfterTheTabMovedOn() async throws {
    let url = try libraryFixture(), otherURL = try libraryFixture()
    defer { LibraryViewer.clipboard = nil; try? FileManager.default.removeItem(at: url.deletingLastPathComponent()); try? FileManager.default.removeItem(at: otherURL.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url, store: DocumentStore()), other = try await libraryEditor(otherURL, store: DocumentStore())
    try await libraryWait { !editor.isSceneLoading && !other.isSceneLoading }
    let track = try #require(editor.item?.board?.tracks.ids.first(where: { _ in true }))
    let gate = LibrarySceneGate()
    other.queue.beforeEach = { await gate.pause() }
    other.select(.track(try #require(other.item?.board?.tracks.ids.first(where: { _ in true })))); other.controls.onCopy?()
    try await libraryWait { gate.reached }
    editor.select(.track(track)); editor.duplicateSelection()
    editor.displayMode = 1 // the tab moved on (same bump as a tab switch, Esc or a tool change)
    other.queue.beforeEach = nil; gate.resume()
    await editor.clipboardApplied()
    // A pasted copy would be placed by this click (paste mode is private); no paste mode: no new edit.
    editor.click(.init(x: 5_000_000, y: 5_000_000)); await editor.editsApplied()
    #expect(editor.editState?.undoCount == 0)
}

/// A property change and a Rotate sent while a move is held read the object when they run: the move stays.
@MainActor @Test(.isolatedSettings) func librarySelectionEditsSentDuringAMoveReadTheMovedObject() async throws {
    let url = try libraryFixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url, store: DocumentStore())
    editor.snap = false
    try await libraryWait { !editor.isSceneLoading }
    let item = try #require(editor.selectedItem), track = try #require(editor.item?.board?.tracks.ids.first(where: { _ in true }))
    let before = try #require(editor.item?.board?.tracks[track])
    editor.select(.track(track))
    let gate = LibrarySceneGate()
    editor.queue.beforeEach = { await gate.pause() }
    let move = Task { await editor.perform([.move(item, [.track(track)], dx: 100_000, dy: 0)], label: "Move") }
    try await libraryWait { gate.reached }
    let property = Task { await editor.setProperty("Width", "12") }
    try await libraryWait { editor.queue.running == 2 }
    editor.queue.beforeEach = nil; gate.resume()
    _ = await move.value; await property.value
    let after = try #require(editor.item?.board?.tracks[track])
    #expect(after.startX == before.startX + 100_000, "moved \(before.startX) \(after.startX)")
    #expect(after.width != before.width, "width \(after.width) \(String(describing: editor.error))")
    #expect(editor.editState?.undoCount == 2, "undo \(String(describing: editor.editState?.undoCount))")
    // Rotate: the pivot is the selection's centre after the move.
    let gate2 = LibrarySceneGate()
    editor.queue.beforeEach = { await gate2.pause() }
    let move2 = Task { await editor.perform([.move(item, [.track(track)], dx: 1_000_000, dy: 0)], label: "Move") }
    try await libraryWait { gate2.reached }
    let rotate = Task { await editor.rotateSelection() }
    try await libraryWait { editor.queue.running == 2 }
    editor.queue.beforeEach = nil; gate2.resume()
    _ = await move2.value; await rotate.value
    let turned = try #require(editor.item?.board?.tracks[track])
    // A quarter turn keeps the segment's length and puts its centre where the moved one was.
    #expect(editor.editState?.undoCount == 4, "undo \(String(describing: editor.editState?.undoCount)) \(String(describing: editor.error))")
    #expect(turned.startX + turned.endX == after.startX + after.endX + 2_000_000, "turned \(turned.startX) \(turned.endX) after \(after.startX) \(after.endX)")
    #expect(await CatalogCloseCoordinator.prepare([], libraries: [editor], askLibrary: { _ in .discard }) { _ in .cancel })
}

/// Apply sent while an edit runs is queued behind it, not dropped; a second Apply finds the draft gone and does nothing.
@MainActor @Test(.isolatedSettings) func libraryApplyDuringARunningEditIsQueuedAndAppliesOnce() async throws {
    let url = try libraryFixture()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let editor = try await libraryEditor(url, store: DocumentStore())
    let item = try #require(editor.selectedItem), track = try #require(editor.item?.board?.tracks.ids.first(where: { _ in true }))
    editor.select(.track(track)); editor.beginProperties()
    editor.draft?.fields["Width"] = "8"
    let gate = LibrarySceneGate()
    editor.queue.beforeEach = { await gate.pause() }
    // Moves nothing, so the draft is not stale once it ran.
    let move = Task { await editor.perform([.move(item, [.track(track)], dx: 0, dy: 0)], label: "Move") }
    try await libraryWait { gate.reached }
    let first = Task { await editor.applyDraft() }, second = Task { await editor.applyDraft() }
    try await libraryWait { editor.queue.running == 3 }
    #expect(editor.draft != nil)
    editor.queue.beforeEach = nil; gate.resume()
    _ = await move.value; await first.value; await second.value
    #expect(editor.draft == nil && editor.error == nil && editor.item?.board?.tracks[track]?.width == 80_000 && editor.editState?.undoCount == 1)
    #expect(await CatalogCloseCoordinator.prepare([], libraries: [editor], askLibrary: { _ in .discard }) { _ in .cancel })
}
