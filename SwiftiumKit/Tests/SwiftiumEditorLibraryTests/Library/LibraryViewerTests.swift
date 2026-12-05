import Foundation
import Testing
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import SwiftiumEditor
import SwiftiumEditorLibrary

// Moved from the hosted `LibraryCanvasRefreshTests` (the Metal canvas check stays hosted), `LibraryClipboardTests` and
// `PlacementTests`.

@MainActor private func refreshWait(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    try #require(predicate())
}
@MainActor private func refreshEditor(_ bytes: Data, schematic: Bool = false) async throws -> (LibraryViewer, URL) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent(schematic ? "Generated.SchLib" : "Generated.PcbLib"); try bytes.write(to: url)
    let project = try await ProjectSession.open(document: url)
    let tab = try #require(project.references.first.flatMap { DocumentTab(project: project.url, reference: $0) })
    let editor = LibraryViewer(tab: tab, pickedURL: url, store: DocumentStore(), scopes: SecurityScopes())
    await editor.waitUntilLoaded()
    try await refreshWait { (editor.scene != nil && !editor.isSceneLoading) || editor.error != nil }
    #expect(editor.error == nil)
    await project.close()
    return (editor, url)
}
/// Holds scene publication while `held`; resuming lets every held build through.
@MainActor private final class SceneHold {
    var held = true
    private(set) var reached = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func pause() async {
        guard held else { return }
        reached += 1
        await withCheckedContinuation { waiting.append($0) }
    }
    func resume() { held = false; let pending = waiting; waiting = []; pending.forEach { $0.resume() } }
}

/// A rebuild of the drawn item after a commit keeps its drawing without "Loading library geometry…"; another item shows it.
@MainActor @Test func theLoadingOverlayShowsForAnotherItemOnlyNotForARebuildAfterACommit() async throws {
    let (editor, url) = try await refreshEditor(LibraryFixture.pcb(stackPads: true))
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    #expect(!editor.showsLoading)
    let hold = SceneHold(); editor.sceneCheckpoint = { await hold.pause() }
    defer { hold.resume(); editor.sceneCheckpoint = nil }

    let track = try #require(editor.item?.board?.tracks.ids.first(where: { _ in true }))
    editor.select(.track(track)); editor.beginProperties()
    editor.draft?.fields["Width"] = "8"
    await editor.applyDraft()
    try await refreshWait { hold.reached >= 1 }
    #expect(editor.isSceneLoading && !editor.showsLoading)
    hold.resume()
    try await refreshWait { !editor.isSceneLoading }

    await editor.addItem(named: "Added")
    try await refreshWait { editor.items.count == 2 && !editor.isSceneLoading }
    let other = try #require(editor.items.map(\.id).first { $0 != editor.selectedItem })
    // Stands in for a canvas that installed the drawn scene.
    editor.controls.installedRevision = editor.revision
    hold.held = true
    editor.selectedItem = other
    #expect(editor.isSceneLoading && editor.showsLoading)
    try await refreshWait { hold.reached >= 2 }
    #expect(editor.showsLoading)
    hold.resume()
    try await refreshWait { !editor.isSceneLoading }
    // Published, but the canvas still draws the previous item until it installs the new scene's renderer.
    #expect(editor.scene != nil && editor.showsLoading)
    editor.controls.installedRevision = editor.revision
    #expect(!editor.showsLoading)
}

/// A published scene the canvas has not installed yet, then a failed build: the error shows, not the loading overlay.
@MainActor @Test func aFailedSceneBuildAfterAnUninstalledOneLeavesNoLoadingOverlay() async throws {
    let (editor, url) = try await refreshEditor(LibraryFixture.schematic(), schematic: true)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    editor.controls.installedRevision = editor.revision
    editor.part = 2
    try await refreshWait { !editor.isSceneLoading }
    #expect(editor.scene != nil && editor.showsLoading)
    editor.part = 99 // outside the symbol's declared parts: the build fails
    try await refreshWait { !editor.isSceneLoading }
    #expect(editor.scene == nil && editor.error != nil && !editor.showsLoading)
}

/// B213: the first insert into a component without an implementation list creates the empty list, but selects only the new object.
@MainActor @Test func insertingIntoAListlessComponentSelectsOnlyTheNewObject() async throws {
    let (editor, url) = try await refreshEditor(LibraryFixture.schematic(), schematic: true)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let symbol = try #require(editor.selectedItem)
    let pin = SchematicNode(recordKind: SchematicRecord.pin.rawValue, content: .pin(length: 100_000, conglomerate: 24, name: "N", designator: "7"))
    #expect(await editor.perform([.insertObject(symbol, .node(pin))], label: "Insert"))
    let sheet = try #require(editor.item?.schematic)
    #expect(sheet.drawingOrder.contains { sheet.nodes[$0]?.record == .implementationList })
    let picked = editor.selection.compactMap { id -> SchematicRecord? in if case let .node(n) = id { sheet.nodes[n]?.record } else { nil } }
    #expect(picked == [.pin])
}

/// An item switch resets the part and display mode: one scene build, not one per reset.
@MainActor @Test func anItemSwitchBuildsItsSceneOnce() async throws {
    let (editor, url) = try await refreshEditor(LibraryFixture.schematic(), schematic: true)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let symbol = try #require(editor.selectedItem)
    await editor.addItem(named: "Added")
    try await refreshWait { editor.items.count == 2 && !editor.isSceneLoading }
    editor.selectedItem = symbol
    try await refreshWait { !editor.isSceneLoading }
    editor.part = 2; editor.displayMode = 1
    try await refreshWait { !editor.isSceneLoading }
    let other = try #require(editor.items.map(\.id).first { $0 != symbol })
    #if DEBUG
    let before = editor.sceneBuildCount
    #endif
    editor.selectedItem = other
    #expect(editor.part == 1 && editor.displayMode == 0)
    try await refreshWait { !editor.isSceneLoading }
    #if DEBUG
    #expect(editor.sceneBuildCount == before + 1 && editor.scene != nil)
    #else
    #expect(editor.scene != nil)
    #endif
}

@MainActor @Test func libraryClipboardNativeCommandsPreviewCancelPasteAndUndo() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("app-clipboard-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("Clipboard.PcbLib")
    try LibraryFixture.pcb().write(to: url)
    let project = try await ProjectSession.open(document: url)
    let tab = try #require(project.references.first.flatMap { DocumentTab(project: project.url, reference: $0) })
    let editor = LibraryViewer(tab: tab, pickedURL: url, store: DocumentStore(), scopes: SecurityScopes())
    await editor.waitUntilLoaded()
    let deadline = ContinuousClock.now + .seconds(10)
    while editor.scene == nil, editor.error == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    editor.grid = 1_000_000; editor.snap = true
    let board = try #require(editor.item?.board), source = try #require(board.tracks.ids.first(where: { _ in true }))
    editor.select(.track(source)); #expect(editor.controls.canCopy?() == true)
    editor.controls.onCopy?(); editor.controls.onPaste?()
    await editor.clipboardApplied()
    #expect(editor.editState?.undoCount == 0)
    editor.escape()
    #expect(editor.controls.editOverlay.isEmpty)
    editor.pasteSelection(); await editor.clipboardApplied()
    editor.controls.onHover?(.init(x: 3_000_000, y: 2_000_000))
    #expect(editor.tool == .select && !editor.controls.editOverlay.isEmpty)
    editor.controls.onRightClick?()
    #expect(editor.controls.editOverlay.isEmpty)
    #expect(editor.editState?.undoCount == 0 && editor.item?.board?.tracks.count == board.tracks.count)
    _ = editor.controls.onPick?(.init(x: 3_000_000, y: 2_000_000), 1, false)
    await editor.clipboardApplied()
    #expect(editor.editState?.undoCount == 0 && editor.item?.board?.tracks.count == board.tracks.count)
    editor.pasteSelection(); await editor.clipboardApplied()
    editor.controls.onHover?(.init(x: 3_000_000, y: 2_000_000))
    #expect(!editor.controls.editOverlay.isEmpty)
    #expect(editor.controls.onRectangleBegin?(.init(x: 9_000_000, y: 9_000_000), 1) == false)
    #expect(editor.controls.onEditBegin?(.init(x: 0, y: 0), 1, false) == false)
    #expect(editor.controls.onPick?(.init(x: 3_000_000, y: 2_000_000), 1, false).isEmpty == true)
    await editor.clipboardApplied()
    #expect(editor.error == nil)
    #expect(editor.item?.board?.tracks.count == board.tracks.count + 1)
    #expect(editor.editState?.undoCount == 1)
    let pasted = try #require(editor.selection.first)
    guard case let .track(id) = pasted else { Issue.record("Paste should select its new track"); return }
    #expect(id != source)
    #expect(editor.item?.board?.tracks[id]?.startX == 3_000_000)
    await editor.undo()
    #expect(editor.item?.board?.tracks.count == board.tracks.count)
    #expect(editor.editState?.dirty == false)
    while editor.isSceneLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    editor.select(.track(source)); editor.duplicateSelection(); await editor.clipboardApplied()
    #expect(editor.controls.onRectangleBegin?(.init(x: 9_000_000, y: 9_000_000), 1) == false)
    #expect(editor.controls.onEditBegin?(.init(x: 0, y: 0), 1, false) == false)
    #expect(editor.controls.onPick?(.init(x: 5_000_000, y: 2_000_000), 1, false).isEmpty == true)
    await editor.clipboardApplied()
    #expect(editor.error == nil)
    #expect(editor.item?.board?.tracks.count == board.tracks.count + 1)
    #expect(editor.editState?.undoCount == 1)
    await editor.undo()
    while editor.isSceneLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    editor.select(.track(source)); editor.duplicateSelection(); editor.escape()
    await editor.clipboardApplied()
    #expect(editor.controls.editOverlay.isEmpty && editor.item?.board?.tracks.count == board.tracks.count)
    editor.cancel(); await editor.store.releaseLibraryOwner(editor.owner)
    await project.close()
    LibraryViewer.clipboard = nil
}

/// QM-U1 review: a typed radius below display precision (100.001 mil shows as 100 mil) still counts as typed.
@MainActor @Test func typesShapeSeesChangesBelowDisplayPrecision() throws {
    let arc = Arc(header: PrimitiveHeader(layer: LibraryPlacement.topLayer), centerX: 0, centerY: 0, radius: 1_000_000, startAngle: 0, endAngle: 90, width: 60_000)
    let draft = LibraryPrimitiveDraft(base: .init(0), item: nil, object: nil, value: .arc(arc), unit: .mil, fixed: LibraryPrimitiveDraft.clicked)
    #expect(!LibraryPrimitiveDraft.typesShape(draft))
    draft.fields["Radius"] = "100.001mil"
    #expect(draft.properties.first { $0.key == "Radius" }?.value == "100 mil" && LibraryPrimitiveDraft.typesShape(draft))
}

// Moved from the hosted LibraryPropertiesTests and FootprintAuthoringTests (DF-240): the viewer takes a locale, the tests pass en_US.
/// Editor-ux G6: a new tab starts with Settings > Editor's unit and that unit's grid. G1: a pad's Layer lists the signal layers and
/// Multi-Layer only. G2: a pad's solder mask in Rule mode shows the default expansion (a PcbLib has no rules).
@MainActor @Test func theLibrarySelectionBarShowsThePadSchemaInGroupsWithLayerNames() async throws {
    let (editor, url) = try await refreshEditor(LibraryFixture.pcb(stackPads: true)); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let pad = try #require(editor.item?.board?.pads.ids.first(where: { _ in true }))
    editor.locale = Locale(identifier: "en_US"); editor.select(.pad(pad)); editor.unit = .mm
    let info = try #require(editor.selectionInfo)
    #expect(info.kind == "Pad" && info.title == "1")
    // Editor-ux F3: no header column; the kind and the designator lead General.
    #expect(info.properties.prefix(3) == [.init("Kind", "Pad", group: "General"), .init("Designator", "1", group: "General"), .init("Layer", "Multi-Layer", group: "General")])
    #expect(info.properties.contains(.init("Solder expansion", "0.1016 mm", group: "Masks")))
    #expect(Set(info.properties.compactMap(\.group)) == ["General", "Size and Shape", "Hole", "Masks"])
    // No long decimals anywhere (the former %.17g text).
    #expect(info.properties.allSatisfy { !$0.value.contains("0000") })
    // Two pads: their kinds counted lead General, once.
    let other = try #require(editor.item?.board?.pads.ids.first { $0 != pad })
    editor.select(.pad(other), extending: true)
    let both = try #require(editor.selectionInfo)
    #expect(both.properties.first == .init("Selection", "2 Pad", group: "General") && !both.properties.contains { $0.name == "Kind" })
    #expect(await CatalogCloseCoordinator.prepare([], libraries: [editor]) { _ in .cancel })
}

/// QM-U4: Footprint Properties publishes once on Done (properties, placement, staged link and removal in one undo step);
/// Cancel keeps nothing; numbers parse in the draft's locale; a stale draft is refused.
@MainActor @Test func footprintPropertyDraftCommitsOnceOnDoneAndCancelKeepsNothing() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("app-footprint-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("Parts.PcbLib")
    try LibraryFixture.pcb(body: true).write(to: url)
    let project = try await ProjectSession.open(document: url)
    let tab = try #require(project.references.first.flatMap { DocumentTab(project: project.url, reference: $0) })
    let store = DocumentStore(), editor = LibraryViewer(tab: tab, pickedURL: url, store: store, scopes: SecurityScopes())
    editor.locale = Locale(identifier: "en_US")
    await editor.waitUntilLoaded()
    let deadline = ContinuousClock.now + .seconds(10)
    while editor.scene == nil, editor.error == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    editor.unit = .mil
    editor.beginFootprintProperties()
    let draft = try #require(editor.footprintDraft)
    #expect(draft.bodySlot == 0 && draft.placements[0] != nil)
    draft.name = "Authored"; draft.description = "Native properties"; draft.height = "125"
    draft.placements[0]?.x = "100"; draft.placements[0]?.y = "200"; draft.placements[0]?.standoff = "10"; draft.placements[0]?.rotation = "90°"
    #expect(editor.editState?.undoCount == 0 && editor.item?.name != "Authored")
    #expect(await draft.commit(viewer: editor))
    #expect(draft.error == nil && editor.footprintDraft == nil)
    #expect(editor.item?.name == "Authored" && editor.item?.description == "Native properties" && editor.item?.height == 1_250_000)
    #expect(editor.item?.stepBodies[0]?.placement == FootprintBodyPlacement(x: 1_000_000, y: 2_000_000, standoff: 100_000, rotation: 90))
    #expect(editor.editState?.undoCount == 1)
    let session = try #require(editor.session), itemID = try #require(editor.selectedItem), board = try #require(editor.item?.board)
    let input = await session.input3D(itemID, board: board)
    #expect(input.parameters.bodies[0]?.placement?.xTicks == 1_000_000)

    // Cancel: a staged removal and a typed name are dropped.
    editor.beginFootprintProperties()
    let cancelled = try #require(editor.footprintDraft)
    cancelled.removeBody(0); cancelled.name = "Dropped"
    #expect(cancelled.bodies.isEmpty && editor.item?.board?.bodies.count == 1)
    editor.footprintDraft = nil
    #expect(editor.item?.name == "Authored" && editor.item?.board?.bodies.count == 1 && editor.editState?.undoCount == 1)

    // French locale, mm: remove the body and link a new one placed at 2,54 mm turned 12,5°, all in one step.
    let state = try #require(editor.editState)
    let french = try FootprintDraft(item: itemID, base: state.version, library: state.library, unit: .mm, locale: Locale(identifier: "fr_FR"))
    editor.footprintDraft = french
    #expect(french.height == "3,175 mm")
    french.removeBody(0)
    let step = Data("ISO-10303-21;\nHEADER;\nENDSEC;\nDATA;\nENDSEC;\nEND-ISO-10303-21;\n".utf8)
    french.link(.linkSTEP(.init(modelID: "{" + UUID().uuidString + "}", name: "Empty.step", step: step)))
    let key = try #require(french.bodySlot)
    #expect(french.error == nil && french.bodies.count == 1)
    french.placements[key]?.x = "2,54"; french.placements[key]?.rotationZ = "12,5"
    #expect(await french.commit(viewer: editor))
    let linked = try #require(editor.item?.stepBodies.first { $0.value.name == "Empty.step" })
    #expect(editor.item?.board?.bodies.count == 1 && editor.item?.stepBodies[0] == nil && editor.item?.stepBodies.count == 1)
    #expect(linked.value.placement.x == 1_000_000 && linked.value.placement.rotationZ == 12.5)
    #expect(editor.editState?.undoCount == 2)
    await editor.undo()
    #expect(editor.item?.stepBodies[0] != nil && editor.item?.stepBodies[linked.key] == nil && editor.item?.board?.bodies.count == 1)

    // A typed value that does not parse keeps the draft open with its reason; nothing is published.
    editor.beginFootprintProperties()
    let invalid = try #require(editor.footprintDraft)
    invalid.placements[0]?.rotation = "quarter"
    #expect(await !invalid.commit(viewer: editor))
    #expect(invalid.error != nil && editor.footprintDraft === invalid && editor.editState?.undoCount == 1)
    editor.footprintDraft = nil

    // QM-U4 review: values finer than the shown text survive a Done that edits nothing else (0.0001 mil, 5 decimals of a degree).
    editor.beginFootprintProperties()
    let fine = try #require(editor.footprintDraft)
    fine.height = "100.0001"; fine.placements[0]?.x = "100.0001"; fine.placements[0]?.rotationY = "12.34567"
    #expect(await fine.commit(viewer: editor))
    let exact = try #require(editor.item)
    #expect(exact.height == 1_000_001 && exact.stepBodies[0]?.placement.x == 1_000_001 && exact.stepBodies[0]?.placement.rotationY == 12.34567)
    editor.beginFootprintProperties()
    let untouched = try #require(editor.footprintDraft)
    #expect(untouched.height == "100 mil" && untouched.placements[0]?.x == "100 mil" && untouched.placements[0]?.rotationY == "12.346")
    #expect(try untouched.edits().isEmpty)
    untouched.description = "Edited"
    #expect(await untouched.commit(viewer: editor))
    #expect(editor.item?.height == 1_000_001 && editor.item?.stepBodies[0]?.placement == exact.stepBodies[0]?.placement && editor.editState?.undoCount == 3)

    // QM-U4 review: a refused Done (the cleared name) may consume slots; the corrected Done still links the model as typed.
    editor.beginFootprintProperties()
    let refused = try #require(editor.footprintDraft)
    refused.link(.linkSTEP(.init(modelID: "{" + UUID().uuidString + "}", name: "Second.step", step: step)))
    let second = try #require(refused.bodySlot)
    refused.placements[second]?.x = "50"; refused.name = ""
    #expect(await !refused.commit(viewer: editor))
    #expect(refused.error != nil && editor.footprintDraft === refused && editor.editState?.undoCount == 3)
    refused.name = "Authored"
    #expect(await refused.commit(viewer: editor))
    #expect(refused.error == nil && editor.footprintDraft == nil)
    #expect(editor.item?.stepBodies.first { $0.value.name == "Second.step" }?.value.placement.x == 500_000 && editor.editState?.undoCount == 4)

    editor.beginFootprintProperties()
    let stale = try #require(editor.footprintDraft), current = await session.current
    _ = try await session.apply([.rename(itemID, "External")], base: current.token)
    stale.name = "Stale overwrite"
    #expect(await !stale.commit(viewer: editor))
    #expect(stale.error != nil)
    #expect(await session.current.document.items[itemID]?.name == "External")
    editor.footprintDraft = nil; editor.cancel()
    await store.releaseLibraryOwner(editor.owner)
    await project.close()
}

/// DF-119: Done re-measures a body whose X/Y tilt changed (the stored body from the library's embedded model, a draft link from
/// its own bytes); untilted bodies are not read.
@MainActor @Test func footprintDraftDoneRemeasuresRetiltedBodies() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("app-footprint-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("Parts.PcbLib")
    try LibraryFixture.pcb(body: true).write(to: url)
    let project = try await ProjectSession.open(document: url)
    let tab = try #require(project.references.first.flatMap { DocumentTab(project: project.url, reference: $0) })
    let store = DocumentStore(), editor = LibraryViewer(tab: tab, pickedURL: url, store: store, scopes: SecurityScopes())
    editor.locale = Locale(identifier: "en_US")
    await editor.waitUntilLoaded()
    editor.unit = .mil
    var measured: [FootprintEdit] = []
    let rect: [Int64] = [0, 0, 100_000, 200_000]
    func outlining(_ edit: FootprintEdit, _ step: Data) -> FootprintEdit {
        measured.append(edit); #expect(step.starts(with: Data("ISO-10303-21;".utf8)))
        switch edit {
        case let .placement(slot, p, _): return .placement(slot, p, outlineRect: rect)
        case var .linkSTEP(body): body.outlineRect = rect; return .linkSTEP(body)
        default: return edit
        }
    }
    // Moving without a tilt change reads nothing.
    editor.beginFootprintProperties()
    let moved = try #require(editor.footprintDraft)
    moved.placements[0]?.x = "10"
    #expect(await moved.commit(viewer: editor, outlining: outlining))
    #expect(measured.isEmpty)
    // A tilt change re-measures: the contour is the measured rectangle at the placement.
    editor.beginFootprintProperties()
    let tilted = try #require(editor.footprintDraft)
    tilted.placements[0]?.rotationX = "90"
    let step = Data("ISO-10303-21;\nHEADER;\nENDSEC;\nDATA;\nENDSEC;\nEND-ISO-10303-21;\n".utf8)
    tilted.link(.linkSTEP(.init(modelID: "{" + UUID().uuidString + "}", name: "Linked.step", step: step, outlineRect: [-1, -1, 1, 1])))
    let key = try #require(tilted.bodySlot)
    tilted.placements[key]?.rotationY = "45"
    // A second Done while a measurement is pending is refused and does not measure or apply again.
    var refused: Bool?
    let done = await tilted.commit(viewer: editor) { edit, step in
        #expect(tilted.committing)
        if refused == nil { refused = await tilted.commit(viewer: editor, outlining: outlining) == false }
        return outlining(edit, step)
    }
    #expect(done)
    #expect(refused == true)
    #expect(!tilted.committing)
    #expect(measured.count == 2)
    let item = try #require(editor.item), board = try #require(item.board)
    for (slot, body) in item.stepBodies {
        let id = try #require(ComponentBodyID(board.document, slot)), row = try #require(board.bodies[id])
        let x = body.placement.x
        #expect(body.outlineRect == rect)
        #expect(Array(board.contours[row.contours.lowerBound]).map { [$0.x.whole, $0.y.whole] } == [[x, 0], [x + 100_000, 0], [x + 100_000, 200_000], [x, 200_000]])
    }
    editor.cancel()
    await store.releaseLibraryOwner(editor.owner)
    await project.close()
}

/// Stands in for the Metal canvas's update (`BoardCanvasView.show`), one per main-actor turn that changed what it reads: it
/// shows the tab's retained build of the viewer's revision, else starts a new build (an opaque object) and retains it.
@MainActor private final class CanvasUpdates {
    final class Build {}
    struct Update { let revision: Int; let build: Build; let new: Bool; let hidden: Bool; let overlay: Bool }
    let editor: LibraryViewer
    private(set) var updates: [Update] = []
    private var shown: Int?
    init(_ editor: LibraryViewer) { self.editor = editor; update(); observe() }
    private func observe() {
        withObservationTracking { _ = editor.revision; _ = editor.controls.hidden; _ = editor.controls.editOverlay } onChange: { [weak self] in
            Task { @MainActor in self?.update(); self?.observe() }
        }
    }
    private func update() {
        let revision = editor.revision
        guard revision != shown else { return }
        shown = revision
        let kept = editor.controls.retainedRenderer.flatMap { $0.revision == revision ? $0.build as? Build : nil }
        let build = kept ?? Build()
        if kept == nil { editor.controls.retainedRenderer = (revision, build) }
        updates.append(.init(revision: revision, build: build, new: kept == nil, hidden: !editor.hidden.isEmpty, overlay: !editor.controls.editOverlay.isEmpty))
    }
}

/// Editor-ux F2, F7, G4, G5 (owner flash report 2026-11-03): Tab on a footprint pad, then Esc, shows the build of before Tab again
/// with no new build; Tab, an edit and Done go from the hidden scene with its preview straight to a new build of the committed
/// scene, never to a build of the scene before the edit, the preview staying until then.
/// B126: the Properties sheet animates out after Esc or Done; its well reads `draftPreview(for:)`, not the cleared overlay.
/// Owner 2026-11-04: while the draft is active the well holds only the draft's drawing, never the original pad's (hidden) drawing
/// nor the dimension diagram (nil); a value that does not parse empties it, while the canvas keeps its last preview (G5).
@MainActor @Test func propertiesWellKeepsTheDrawingAfterEscAndDone() async throws {
    let (editor, url) = try await refreshEditor(LibraryFixture.pcb(stackPads: true))
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let pad = try #require(editor.item?.board?.pads.ids.first(where: { _ in true })), item = try #require(editor.item)
    let original = try #require(PropertyPreview.bounds(editor.scene?.objects.filter { LibraryScene.object($0.identity, in: item) == .pad(pad) } ?? []))
    editor.select(.pad(pad))

    editor.toggleEditing()
    var draft = try #require(editor.draft)
    try await refreshWait { !editor.controls.editOverlay.isEmpty }
    var shown = editor.controls.editOverlay
    #expect(editor.draftPreview(for: draft) == shown)
    editor.cancelEditing()
    #expect(editor.controls.editOverlay.isEmpty)
    #expect(editor.draftPreview(for: draft) == shown)

    editor.toggleEditing()
    let next = try #require(editor.draft)
    try await refreshWait { !editor.controls.editOverlay.isEmpty }
    #expect(next !== draft && editor.draftPreview(for: next) == editor.controls.editOverlay)
    #expect(editor.draftPreview(for: draft) == shown)
    draft = next; editor.draft?.fields["X"] = "5"
    try await refreshWait { editor.controls.editOverlay.count == shown.count }
    shown = editor.controls.editOverlay
    let moved = try #require(editor.draftPreview(for: draft))
    #expect(moved == shown && PropertyPreview.bounds(moved) != original)
    editor.draft?.fields["X"] = "wide"
    #expect(editor.draftPreview(for: draft) == [] && editor.controls.editOverlay == shown)
    editor.draft?.fields["X"] = "5"
    #expect(editor.draftPreview(for: draft) == shown)
    await editor.applyDraft()
    #expect(editor.draft == nil && editor.draftPreview(for: draft) == shown)
    try await refreshWait { !editor.isSceneLoading && editor.hidden.isEmpty }
    #expect(editor.controls.editOverlay.isEmpty && editor.draftPreview(for: draft) == shown)
}

/// Tab hides the pad on the canvas (`controls.hidden`, the renderer's hide mask) and shows its preview with no new revision or
/// build; Esc shows it again the same way; Done goes straight to one build of the committed scene.
@MainActor @Test func padEditModeEscShowsThePreTabBuildAndDoneOnlyTheCommittedOne() async throws {
    let (editor, url) = try await refreshEditor(LibraryFixture.pcb(stackPads: true))
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let canvas = CanvasUpdates(editor)
    let pad = try #require(editor.item?.board?.pads.ids.first(where: { _ in true }))
    editor.select(.pad(pad))
    let before = try #require(canvas.updates.last?.build), opened = canvas.updates.count

    editor.toggleEditing()
    try await refreshWait { !editor.controls.hidden.isEmpty && !editor.controls.editOverlay.isEmpty }
    #expect(editor.controls.hidden == [.pcb(.init(.pads, pad.slot))] && canvas.updates.count == opened && editor.controls.retainedRenderer?.build === before)
    editor.cancelEditing()
    try await Task.sleep(for: .milliseconds(100))
    #expect(editor.controls.hidden.isEmpty && editor.controls.editOverlay.isEmpty && canvas.updates.count == opened && editor.controls.retainedRenderer?.build === before)

    editor.toggleEditing()
    try await refreshWait { !editor.controls.hidden.isEmpty && !editor.controls.editOverlay.isEmpty }
    editor.draft?.fields["X"] = "5"
    let old = Set(canvas.updates.map { ObjectIdentifier($0.build) }), applied = canvas.updates.count
    await editor.applyDraft()
    try await refreshWait { !editor.isSceneLoading && editor.hidden.isEmpty && editor.controls.hidden.isEmpty && canvas.updates.count > applied }
    try await Task.sleep(for: .milliseconds(100))
    #expect(editor.editState?.undoCount == 1)
    let done = Array(canvas.updates[applied...])
    // No build of a scene before the edit is shown again after Done; until the committed one, the preview stays.
    #expect(done.allSatisfy { !old.contains(ObjectIdentifier($0.build)) })
    #expect(done.last.map { $0.new && !$0.hidden && !$0.overlay } == true)
    #expect(done.dropLast().allSatisfy { $0.hidden && $0.overlay })
}
