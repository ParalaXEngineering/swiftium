import CoreGraphics
import Foundation
import AltiumContainer
@testable import AltiumFormats
import SwiftiumDerived
import Testing
import SwiftiumModel
import SwiftiumRender
@testable import SwiftiumSession
import SwiftiumTestSupport
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorWorkspace

@MainActor private func propertiesEditor(_ bytes: Data = LibraryFixture.pcb(stackPads: true), defaults: UserDefaults = EditorSettings.store, schematic: Bool = false) async throws -> (LibraryViewer, URL) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent(schematic ? "Generated.SchLib" : "Generated.PcbLib"); try bytes.write(to: url)
    let project = try await ProjectSession.open(document: url)
    let tab = try #require(project.references.first.flatMap { DocumentTab(project: project.url, reference: $0) })
    let editor = LibraryViewer(tab: tab, pickedURL: url, store: DocumentStore(), scopes: SecurityScopes(), defaults: defaults)
    await editor.waitUntilLoaded()
    let deadline = ContinuousClock.now + .seconds(10)
    while editor.scene == nil, editor.error == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(editor.error == nil && editor.scene != nil)
    await project.close()
    return (editor, url)
}

@MainActor @Test(.isolatedSettings) func aDoubleClickEntersEditModeAndApplyCommitsOneUndoableTransaction() async throws {
    let (editor, url) = try await propertiesEditor(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let pads = try #require(editor.item?.board?.pads.ids).map { $0 }
    editor.select(.pad(pads[0])); editor.controls.onOpen?()
    let draft = try #require(editor.draft)
    #expect(draft.keys.contains("Hole shape") && draft.keys.contains("Corner radius") && draft.keys.contains("Solder expansion"))
    // A choice applies at once: a round hole has no slot length.
    draft.fields["Hole shape"] = "Round"; draft.refresh()
    #expect(!draft.keys.contains("Slot length"))
    draft.fields["Size X"] = "70"; draft.fields["Designator"] = "5"
    await editor.applyDraft()
    #expect(editor.draft == nil && editor.editState?.undoCount == 1 && editor.item?.board?.pads[pads[0]]?.designator == "5")
    let board = try #require(editor.item?.board), edited = try #require(board.pads[pads[0]]), other = try #require(board.pads[pads[1]])
    #expect(edited.top.sizeX == 700_000 && board.padStacks[Int(edited.stack!)].holeShape == 0)
    #expect(other.top.sizeX == 600_000 && board.padStacks[Int(other.stack!)].holeShape == 2)
    await editor.undo()
    #expect(editor.editState?.dirty == false && editor.item?.board?.pads[pads[0]]?.top.sizeX == 600_000)
    // A stale draft is refused once, in the bar (not also in the shell's banner).
    editor.controls.onOpen?()
    let stale = try #require(editor.draft), item = try #require(editor.selectedItem)
    #expect(await editor.perform([.move(item, [.pad(pads[1])], dx: 100_000, dy: 0)], label: "Move primitives"))
    stale.fields["Size X"] = "70"
    await editor.applyDraft()
    #expect(editor.draft === stale && stale.error != nil && editor.error == nil)
    editor.escape(); await editor.undo()
    #expect(await CatalogCloseCoordinator.prepare([], libraries: [editor]) { _ in .cancel })
}

/// Editor-ux G5: each edit shows on the canvas at once in place of the original, outside the history; Esc restores it, Tab commits
/// one transaction. While placing, the floating object takes the edits at once.
@MainActor @Test(.isolatedSettings) func editModeShowsEachEditLiveAndCommitsOneTransaction() async throws {
    let (editor, url) = try await propertiesEditor(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    editor.unit = .mil
    let track = try #require(editor.item?.board?.tracks.ids.first(where: { _ in true })), original = editor.item?.board?.tracks[track]
    func widths(_ objects: [PCBSceneObject]) -> Set<Double> { Set(objects.compactMap { if case let .track(_, _, w) = $0.geometry { w } else { nil } }) }
    func shown() -> Bool { editor.item.map { item in editor.scene?.objects.contains { LibraryScene.object($0.identity, in: item) == .track(track) && !editor.controls.hidden.contains($0.identity) } == true } == true }
    editor.select(.track(track)); editor.beginProperties()
    editor.draft?.fields["Width"] = "8"
    #expect(widths(editor.controls.editOverlay) == [80_000] && editor.hidden == [.track(track)] && !shown() && editor.controls.selection == nil)
    editor.draft?.fields["Width"] = "wide" // not a value: the last preview stays
    #expect(widths(editor.controls.editOverlay) == [80_000])
    editor.escape()
    #expect(editor.controls.editOverlay.isEmpty && editor.hidden.isEmpty && shown() && editor.item?.board?.tracks[track] == original && editor.editState?.undoCount == 0)
    // Tab with nothing changed publishes no version: nothing stays hidden, and the next edit mode previews again.
    editor.beginProperties(); await editor.applyDraft()
    #expect(editor.draft == nil && editor.hidden.isEmpty && editor.controls.editOverlay.isEmpty && editor.editState?.undoCount == 0)
    editor.beginProperties(); editor.draft?.fields["Width"] = "9"; editor.draft?.fields["Width"] = "12"
    // Tab again while that apply is in flight leaves its settlement alone: the original stays hidden while its scene is built.
    let first = Task { await editor.applyDraft() }
    for _ in 0..<10_000 where !editor.isMutating { await Task.yield() }
    await editor.applyDraft(); await first.value
    #expect(editor.draft == nil && (!editor.isSceneLoading || editor.hidden == [.track(track)] && !editor.controls.editOverlay.isEmpty))
    let deadline = ContinuousClock.now + .seconds(10)
    while editor.isSceneLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(editor.editState?.undoCount == 1 && editor.item?.board?.tracks[track]?.width == 120_000 && editor.hidden.isEmpty && editor.controls.editOverlay.isEmpty && shown())
    // Placing a track chain: both segments take the typed width at once; Esc goes back to the template.
    editor.tool = .track; editor.click(.init(x: 0, y: 0)); editor.click(.init(x: 1_000_000, y: 0)); editor.controls.onHover?(.init(x: 1_000_000, y: 1_000_000))
    let before = widths(editor.controls.editOverlay)
    editor.toggleEditing(); editor.draft?.fields["Width"] = "25"
    #expect(editor.controls.editOverlay.count == 2 && widths(editor.controls.editOverlay) == [250_000])
    editor.draft?.fields["Width"] = "wide" // not a value: the last preview stays, not the template's
    #expect(widths(editor.controls.editOverlay) == [250_000])
    editor.escape()
    #expect(widths(editor.controls.editOverlay) == before && before != [250_000] && editor.editState?.undoCount == 1)
}

/// Editor-ux G4, G5: a through-hole pad edited down to no copper keeps its hole in the preview (`PCBScene.drillOnly`), with the
/// original hidden there too; Esc shows the original again.
@MainActor @Test(.isolatedSettings) func aHoleOnlyPadPreviewKeepsItsHole() async throws {
    let (editor, url) = try await propertiesEditor(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let pad = try #require(editor.item?.board?.pads.ids.first(where: { editor.item?.board?.pads[$0]?.holeSize ?? 0 > 0 })), item = try #require(editor.item)
    func shown() -> Bool { editor.scene.map { ($0.objects + $0.drillOnly).contains { LibraryScene.object($0.identity, in: item) == .pad(pad) && !editor.controls.hidden.contains($0.identity) } } == true }
    editor.select(.pad(pad)); editor.beginProperties()
    let draft = try #require(editor.draft)
    for key in draft.keys where key.hasSuffix("ize X") || key.hasSuffix("ize Y") { draft.fields[key] = "0" }
    // The 0 x 0 land keeps its hole; its solder opening is land 0 + 2 x the rule expansion.
    let overlay = editor.controls.editOverlay
    #expect(editor.hidden == [.pad(pad)] && !shown() && overlay.contains { o in
        if case let .pad(_, size, _, _, _) = o.geometry { size.x == 0 && !o.holes.isEmpty } else { false } })
    #expect(overlay.allSatisfy { o in
        guard case let .pad(_, size, _, _, _) = o.geometry else { return false }
        return [0x0103000A, 0x0103000B].contains(o.layer.rawValue) ? o.holes.isEmpty : size.x == 0 && !o.holes.isEmpty })
    editor.escape()
    #expect(editor.hidden.isEmpty && shown() && editor.controls.editOverlay.isEmpty)
}

@MainActor @Test(.isolatedSettings) func footprint3DUsesTheSameSettingsMaskRulesAsItsCanvas() async throws {
    let settings = TestSettings(), defaults = settings.defaults
    defaults.set(80_000, forKey: EditorSettings.solderKey)
    let (editor, url) = try await propertiesEditor(defaults: defaults)
    defer { withExtendedLifetime(settings) {}; try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let input = try #require(await editor.input3D())
    #expect(input.board.maskRules == editor.item.map(editor.drawn)?.board?.maskRules)
    #expect(input.board.maskRules.contains { !$0.paste && $0.priority == .max && $0.expansion == 80_000 })
    #expect(editor.item?.board?.maskRules.isEmpty == true)
    defaults.set(20_000, forKey: EditorSettings.solderKey); editor.redraw(pcb: true)
    let updated = try #require(await editor.input3D())
    #expect(updated.board.maskRules.contains { !$0.paste && $0.priority == .max && $0.expansion == 20_000 })
    #expect(await CatalogCloseCoordinator.prepare([], libraries: [editor]) { _ in .discard })
}

@MainActor @Test(.isolatedSettings) func gridSnapPreferencesPersistAndFootprintPlacementUsesEnabledCentres() async throws {
    let settings = TestSettings(), defaults = settings.defaults
    let (editor, url) = try await propertiesEditor(defaults: defaults)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let board = try #require(editor.item?.board), id = try #require(board.pads.ids.first(where: { _ in true })), pad = try #require(board.pads[id])
    editor.controls.ticksPerPoint = 100
    editor.grid = 100_000
    let query = ScenePoint(x: Double(pad.x)+300, y: Double(pad.y)+200)
    defaults.set(false, forKey: EditorSettings.snapKey(.vertices, schematic: false))
    defaults.set(false, forKey: EditorSettings.snapKey(.arcs, schematic: false))
    defaults.set(false, forKey: EditorSettings.snapKey(.vias, schematic: false))
    defaults.set(false, forKey: EditorSettings.snapKey(.midpoints, schematic: false))
    #expect(editor.interactionSnap(query) == SchematicPoint(x: pad.x, y: pad.y))
    #expect(editor.controls.snapMarker == ScenePoint(x: Double(pad.x), y: Double(pad.y)))
    defaults.set(false, forKey: EditorSettings.snapKey(.pads, schematic: false))
    #expect(editor.interactionSnap(query) == editor.snapped(query))
    #expect(editor.controls.snapMarker == nil)
    for target in EditorSettings.SnapTarget.allCases {
        defaults.set(false, forKey: EditorSettings.snapKey(target, schematic: true))
        #expect(!EditorSettings.snap(target, schematic: true, store: defaults))
    }
    EditorSettings.setSnap(.grid, enabled: false, schematic: false, store: defaults)
    editor.snap = false
    let (second, secondURL) = try await propertiesEditor(defaults: defaults)
    defer { try? FileManager.default.removeItem(at: secondURL.deletingLastPathComponent()) }
    #expect(!second.snap && !EditorSettings.snap(.pads, schematic: false, store: second.snapStore))
    defaults.set(true, forKey: EditorSettings.snapKey(.pads, schematic: false))
    editor.tool = .pad
    editor.click(query)
    let deadline = ContinuousClock.now + .seconds(10)
    while editor.editState?.undoCount == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(editor.item?.board?.pads.count == board.pads.count + 1)
    #expect(editor.item?.board?.pads.ids.compactMap { editor.item?.board?.pads[$0] }.filter { $0.x == pad.x && $0.y == pad.y }.count == 2)
}

@MainActor @Test(.isolatedSettings) func footprintHandleDragSnapsToPadCentreAndCommitsOnce() async throws {
    let settings = TestSettings(), defaults = settings.defaults
    let (editor, url) = try await propertiesEditor(defaults: defaults)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let board = try #require(editor.item?.board), trackID = try #require(board.tracks.ids.first(where: { _ in true })), track = try #require(board.tracks[trackID])
    let padID = try #require(board.pads.ids.first(where: { board.pads[$0]?.x != 0 })), pad = try #require(board.pads[padID])
    for target in [EditorSettings.SnapTarget.vertices, .vias, .arcs] { defaults.set(false, forKey: EditorSettings.snapKey(target, schematic: false)) }
    #expect(editor.snapped(.init(x: Double(track.endX), y: Double(track.endY)), grid: true) != SchematicPoint(x: pad.x, y: pad.y))
    editor.controls.ticksPerPoint = 100; editor.select(.track(trackID))
    #expect(editor.beginGesture(.init(x: Double(track.endX), y: Double(track.endY)), tolerance: 400, detached: true))
    let point = ScenePoint(x: Double(pad.x)+200, y: Double(pad.y)+200)
    editor.updateGesture(point)
    #expect(editor.controls.snapMarker == ScenePoint(x: Double(pad.x), y: Double(pad.y)))
    editor.endGesture(point)
    let deadline = ContinuousClock.now + .seconds(10)
    while editor.editState?.undoCount == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(editor.item?.board?.tracks[trackID]?.endX == pad.x && editor.item?.board?.tracks[trackID]?.endY == pad.y)
    #expect(editor.editState?.undoCount == 1 && editor.controls.snapMarker == nil)
    #expect(await editor.save())
    let (reopened, reopenedURL) = try await propertiesEditor(try Data(contentsOf: url), defaults: defaults)
    defer { try? FileManager.default.removeItem(at: reopenedURL.deletingLastPathComponent()) }
    #expect(reopened.item?.board?.tracks.ids.compactMap { reopened.item?.board?.tracks[$0] }.contains { $0.endX == pad.x && $0.endY == pad.y } == true)
    await editor.undo()
    #expect(editor.item?.board?.tracks[trackID] == track)
}

@MainActor @Test(.isolatedSettings) func footprintOffGridSegmentCaptureUsesRawGrabAndMatchesMarker() async throws {
    let settings = TestSettings(), defaults = settings.defaults
    let (editor, url) = try await propertiesEditor(defaults: defaults)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let item = try #require(editor.selectedItem), board = try #require(editor.item?.board)
    let trackID = try #require(board.tracks.ids.first(where: { _ in true })), padID = try #require(board.pads.ids.first(where: { _ in true }))
    var track = try #require(board.tracks[trackID]), pad = try #require(board.pads[padID])
    track.startX = 0; track.endX = 1_000_000; track.startY = 25_000; track.endY = 25_000; track.width = 1_000
    pad.x = 500_000; pad.y = 250_000
    #expect(await editor.perform([.replaceObject(item, .track(trackID), .track(track)), .replaceObject(item, .pad(padID), .pad(pad))], label: "Off-grid fixture"))
    let deadline = ContinuousClock.now + .seconds(10)
    while editor.isSceneLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    for target in [EditorSettings.SnapTarget.vertices, .vias, .arcs] { defaults.set(false, forKey: EditorSettings.snapKey(target, schematic: false)) }
    defaults.set(true, forKey: EditorSettings.snapKey(.pads, schematic: false))
    editor.grid = 100_000; editor.snap = true; editor.controls.ticksPerPoint = 100
    editor.select(.track(trackID))
    #expect(editor.beginGesture(.init(x: 500_000, y: 25_000), tolerance: 400))
    let target = ScenePoint(x: 500_000, y: 250_000)
    editor.updateGesture(target)
    #expect(editor.controls.snapMarker == target)
    let undoCount = editor.editState?.undoCount
    editor.endGesture(target)
    let committed = ContinuousClock.now + .seconds(10)
    while editor.editState?.undoCount == undoCount, ContinuousClock.now < committed { try await Task.sleep(for: .milliseconds(10)) }
    #expect(editor.item?.board?.tracks[trackID]?.startY == 250_000)
    #expect(editor.item?.board?.tracks[trackID]?.endY == 250_000)
    await editor.undo()
    #expect(editor.item?.board?.tracks[trackID] == track)
}

@MainActor @Test(.isolatedSettings) func footprintOffGridThreeTrackCornerMatchesSnapMarkerAndUndoes() async throws {
    let settings = TestSettings(), defaults = settings.defaults
    let (editor, url) = try await propertiesEditor(LibraryFixture.pcb(), defaults: defaults)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let item = try #require(editor.selectedItem), board = try #require(editor.item?.board)
    let trackID = try #require(board.tracks.ids.first(where: { _ in true }))
    var track = try #require(board.tracks[trackID])
    track.startX = 25_000; track.startY = 25_000; track.endX = 1_025_000; track.endY = 25_000; track.width = 1_000
    var left = track, up = track
    left.endX = -975_000; up.endX = 25_000; up.endY = 1_025_000
    let shape = PadShape(shape: 1, sizeX: 1_000, sizeY: 1_000)
    let pad = Pad(header: track.header, designator: "Target", x: 250_000, y: 250_000, top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: false, stackMode: 0)
    #expect(await editor.perform([.replaceObject(item, .track(trackID), .track(track)), .insertObject(item, .track(left)), .insertObject(item, .track(up)), .insertObject(item, .pad(pad))], label: "Off-grid joint fixture"))
    let deadline = ContinuousClock.now + .seconds(10)
    while editor.isSceneLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    let original = try #require(editor.item?.board)
    let graph = TrackDrag.footprint(original)
    let selectedIndex = try #require(graph.tracks.firstIndex(of: trackID))
    guard case let .corner(point, _)? = graph.drag.grab(end: false, of: selectedIndex) else {
        Issue.record("The off-grid joint must exercise a corner grab.")
        return
    }
    #expect(point == SchematicPoint(x: 25_000, y: 25_000))
    for target in [EditorSettings.SnapTarget.vertices, .vias, .arcs] { defaults.set(false, forKey: EditorSettings.snapKey(target, schematic: false)) }
    defaults.set(true, forKey: EditorSettings.snapKey(.pads, schematic: false))
    editor.grid = 100_000; editor.snap = true; editor.controls.ticksPerPoint = 100
    editor.select(.track(trackID))
    #expect(editor.beginGesture(.init(x: 25_000, y: 25_000), tolerance: 400))
    let target = ScenePoint(x: 250_000, y: 250_000)
    editor.updateGesture(target)
    #expect(editor.controls.snapMarker == target)
    let preview = editor.controls.editOverlay.filter {
        if case let .track(start, end, _) = $0.geometry { return start == target || end == target }
        return false
    }
    #expect(preview.count == 3)
    let undoCount = editor.editState?.undoCount
    editor.endGesture(target)
    let committed = ContinuousClock.now + .seconds(10)
    while editor.editState?.undoCount == undoCount, ContinuousClock.now < committed { try await Task.sleep(for: .milliseconds(10)) }
    let moved = try #require(editor.item?.board)
    #expect(moved.tracks.ids.compactMap { moved.tracks[$0] }.filter { ($0.startX == 250_000 && $0.startY == 250_000) || ($0.endX == 250_000 && $0.endY == 250_000) }.count == 3)
    #expect(editor.editState?.undoCount == undoCount.map { $0 + 1 })
    await editor.undo()
    #expect(editor.item?.board?.tracks.ids.elementsEqual(original.tracks.ids) == true)
    for id in original.tracks.ids { #expect(editor.item?.board?.tracks[id] == original.tracks[id]) }
    defaults.set(false, forKey: EditorSettings.snapKey(.pads, schematic: false))
    let reloaded = ContinuousClock.now + .seconds(10)
    while editor.isSceneLoading, ContinuousClock.now < reloaded { try await Task.sleep(for: .milliseconds(10)) }
    editor.select(.track(trackID))
    #expect(editor.beginGesture(.init(x: 25_000, y: 25_000), tolerance: 400))
    editor.updateGesture(target)
    #expect(editor.controls.snapMarker == nil)
    let gridJoint = ScenePoint(x: 325_000, y: 325_000)
    #expect(editor.controls.editOverlay.filter {
        if case let .track(start, end, _) = $0.geometry { return start == gridJoint || end == gridJoint }
        return false
    }.count == 3)
    editor.cancelGesture()
}

@MainActor @Test(.isolatedSettings) func footprintOffGridPadAndViaCaptureMatchesMarkerAndUndoes() async throws {
    for via in [false, true] {
        let settings = TestSettings(), defaults = settings.defaults
        let (editor, url) = try await propertiesEditor(defaults: defaults)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let item = try #require(editor.selectedItem), board = try #require(editor.item?.board)
        let padID = try #require(board.pads.ids.first(where: { _ in true }))
        var stationary = try #require(board.pads[padID]); stationary.x = 0; stationary.y = 250_000
        stationary.top = .init(shape: 2, sizeX: 100_000, sizeY: 100_000)
        stationary.middle = stationary.top; stationary.bottom = stationary.top; stationary.holeSize = 0
        #expect(await editor.perform([.replaceObject(item, .pad(padID), .pad(stationary))], label: "Stationary"))
        let moving: LibraryPrimitive
        if via { var v = Via.altiumDefault(); v.x = 0; v.y = 25_000; moving = .via(v) }
        else { var p = stationary; p.y = 25_000; p.stack = nil; p.holeSize = 0; moving = .pad(p) }
        #expect(await editor.perform([.insertObject(item, moving)], label: "Moving"))
        let deadline = ContinuousClock.now + .seconds(10)
        while editor.isSceneLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let updated = try #require(editor.item?.board)
        let id: LibraryObjectID = via ? .via(try #require(Array(updated.vias.ids).last)) : .pad(try #require(Array(updated.pads.ids).last))
        #expect(updated.copperLayers == [PcbLayer(0x0100_0001), PcbLayer(0x0100_FFFF)])
        func drawn(_ y: Double) -> Bool {
            editor.scene?.objects.contains { object in
                guard case let .via(v) = id, object.identity == .pcb(PrimitiveRef(.vias, v.slot)) else { return false }
                var bounds = SceneBounds.empty
                for point in object.geometry.boundsCorners { bounds.include(point) }
                return bounds.center.y == y
            } ?? false
        }
        if via { try #require(drawn(25_000)) }
        for target in [EditorSettings.SnapTarget.vertices, .vias, .arcs] { defaults.set(false, forKey: EditorSettings.snapKey(target, schematic: false)) }
        defaults.set(true, forKey: EditorSettings.snapKey(.pads, schematic: false))
        editor.grid = 100_000; editor.snap = true; editor.controls.ticksPerPoint = 100
        // Begin away from the centre handle: this is a whole-object drag.
        editor.select(nil)
        let grabX = via ? 200_000.0 : 10_000.0
        #expect(editor.beginGesture(.init(x: grabX, y: 25_000), tolerance: 400))
        #expect(editor.selection == [id])
        let pointer = ScenePoint(x: grabX, y: 250_000)
        editor.updateGesture(pointer)
        #expect(editor.controls.snapMarker == .init(x: 0, y: 250_000))
        let count = editor.editState?.undoCount
        editor.endGesture(pointer)
        let committed = ContinuousClock.now + .seconds(10)
        while editor.editState?.undoCount == count, ContinuousClock.now < committed { try await Task.sleep(for: .milliseconds(10)) }
        func y() -> Int64? { if case let .via(v) = id { editor.item?.board?.vias[v]?.y } else if case let .pad(p) = id { editor.item?.board?.pads[p]?.y } else { nil } }
        #expect(y() == 250_000)
        while editor.isSceneLoading, ContinuousClock.now < committed { try await Task.sleep(for: .milliseconds(10)) }
        if via { #expect(drawn(250_000)) }
        await editor.undo(); #expect(y() == 25_000)
        let undone = ContinuousClock.now + .seconds(10)
        while editor.isSceneLoading, ContinuousClock.now < undone { try await Task.sleep(for: .milliseconds(10)) }
        if via { #expect(drawn(25_000)) }
    }
}

@MainActor @Test(.isolatedSettings) func libraryPinParametersConfirmCancelUndoSaveAndReopen() async throws {
    let settings = TestSettings()
    let bytes = LibraryFixture.schematic()
    let (editor, url) = try await propertiesEditor(bytes, defaults: settings.defaults, schematic: true)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let sheet = try #require(editor.item?.schematic)
    let parameter = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.properties["NAME"] == "PinParameter" })
    let original = try #require(sheet.nodes[parameter]), pin = try #require(original.parent)
    let emptyPin = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .pin && $0 != pin })
    editor.select(.node(emptyPin)); editor.beginProperties()
    #expect(editor.draft?.supportsParameters == true && editor.draft?.parameterRows.isEmpty == true)
    editor.cancelEditing()
    editor.select(.node(pin)); editor.beginProperties()
    var draft = try #require(editor.draft)
    #expect(draft.supportsParameters && draft.parameterRows.map(\.name) == ["PinParameter"])
    draft.parameterRows[0].value = "cancelled"
    draft.parameterRows.append(.init(name: "Cancelled", value: "unused", visible: false))
    editor.cancelEditing()
    #expect(editor.item?.schematic?.nodes[parameter] == original && editor.editState?.undoCount == 0)
    editor.beginProperties(); draft = try #require(editor.draft)
    draft.parameterRows[0].value = "edited"; draft.parameterRows[0].visible = false
    draft.parameterRows.append(.init(name: "Added", value: "new", visible: true))
    await editor.applyDraft()
    #expect(editor.draft == nil && editor.error == nil && editor.editState?.undoCount == 1)
    #expect(editor.selection == [.node(pin)])
    #expect(editor.item?.schematic?.nodes[parameter]?.content == .text("edited"))
    #expect(editor.item?.schematic?.nodes[parameter]?.location == original.location)
    let addedID = try #require(editor.item?.schematic?.drawingOrder.first { editor.item?.schematic?.nodes[$0]?.properties["NAME"] == "Added" })
    #expect(Int(addedID.slot) == sheet.nodes.slotCount, "Cancelled and live parameter drafts consume no authoritative slots")
    let added = try #require(editor.item?.schematic?.nodes[addedID])
    #expect(added.uniqueID.count == 8 && added.uniqueID != original.uniqueID)
    #expect(editor.item?.schematic?.nodes[parameter]?.uniqueID == original.uniqueID)
    for (key, value) in original.properties where key != "TEXT" { #expect(editor.item?.schematic?.nodes[parameter]?.properties[key] == value) }
    #expect(await editor.save())
    let reopened = try await EditableLibraryArchive(data: Data(contentsOf: url), kind: .schematic).original
    let saved = try #require(reopened.items[reopened.order[0]]?.schematic)
    let savedPin = try #require(saved.drawingOrder.first { saved.nodes[$0]?.record == .pin })
    let rows = saved.drawingOrder.compactMap { saved.nodes[$0] }.filter { $0.parent == savedPin && $0.record == .parameter }
    #expect(rows.map { $0.properties["NAME"] ?? "" } == ["PinParameter", "Added"])
    #expect(rows.map(\.content) == [.text("edited"), .text("new")] && rows[0].hidden && !rows[1].hidden)
    #expect(rows[1].uniqueID == added.uniqueID && rows[0].uniqueID == original.uniqueID)
    // Observed native pin-parameter schema, with the generated fixture's owner and exact coordinates.
    let compound = try CompoundFile(data: Data(contentsOf: url))
    var cursor = LibraryCursor(try libraryStream(compound, "Symbol/Data"))
    var addedBlock: Data?
    while cursor.offset < cursor.data.count {
        let block = try cursor.propblock()
        if block.flag == 0, SchematicDocument.properties(block.payload)["NAME"] == "Added" {
            addedBlock = Data(cursor.data[block.range])
        }
    }
    let block = try #require(addedBlock)
    let ownerIndex = try #require(saved.drawingOrder.firstIndex(of: savedPin))
    let x = added.location.x, y = added.location.y
    let expected = Data("|RECORD=41|OWNERINDEX=\(ownerIndex)|OWNERPARTID=-1|LOCATION.X=\(x / 100_000)|LOCATION.X_FRAC=\(x % 100_000)|LOCATION.Y=\(y / 100_000)|LOCATION.Y_FRAC=\(y % 100_000)|COLOR=8388608|FONTID=1|TEXT=new|NAME=Added|UNIQUEID=\(added.uniqueID)\0".utf8)
    #expect(Data(block.dropFirst(4)) == expected)
    let framing = block.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
    #expect(framing == UInt32(expected.count))
    editor.beginProperties(); draft = try #require(editor.draft)
    draft.parameterRows.removeAll()
    await editor.applyDraft()
    #expect(editor.editState?.undoCount == 2)
    #expect(editor.item?.schematic?.drawingOrder.contains { editor.item?.schematic?.nodes[$0]?.parent == pin && editor.item?.schematic?.nodes[$0]?.record == .parameter } == false)
    #expect(await editor.save())
    let withoutParameters = try SchematicLibrary(data: Data(contentsOf: url)).symbol(named: "Symbol", preservingRoot: true).schematic
    #expect(!withoutParameters.drawingOrder.contains { withoutParameters.nodes[$0]?.record == .parameter })
    await editor.undo()
    #expect(editor.editState?.undoCount == 1 && editor.item?.schematic?.nodes[parameter]?.content == .text("edited"))
    await editor.undo()
    #expect(editor.item?.schematic?.nodes[parameter] == original && editor.editState?.undoCount == 0)
    #expect(await editor.save())
    #expect(try Data(contentsOf: url) == bytes)
}

/// Actual Add Parameter draft output uses the observed pin-owned schema.
@MainActor @Test(.isolatedSettings, arguments: [
    "einsy-rambo/design/libraries/3Delight.SCHLIB"
])
func libraryInsertedPinParametersMatchNativeOwnedSchema(_ path: String) async throws {
#if os(iOS)
    try Test.cancel("Native pin-owned parameter corpus requires the host checkout")
#else
    let url = Corpus.root.appending(path: path)
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Native pin-owned parameter corpus missing: \(path)") }
    let native = try CompoundFile(data: Data(contentsOf: url))
    func blocks(_ file: CompoundFile, _ path: String) throws -> [Data] {
        let data = try libraryStream(file, path); var cursor = LibraryCursor(data), result: [Data] = []
        while cursor.offset < data.count { let block = try cursor.propblock(); result.append(Data(data[block.range])) }
        return result
    }
    var observed: Data?
    for stream in native.streams where stream.path.hasSuffix("/Data") {
        let records = try blocks(native, stream.path)
        for block in records where block[3] == 0 {
            let p = try libraryProperties(block)
            guard p["RECORD"] == "41", let owner = p["OWNERINDEX"].flatMap(Int.init), records.indices.contains(owner) else { continue }
            let parent = records[owner]
            let isPin = try parent[3] == 1 || libraryProperties(parent)["RECORD"] == "2"
            guard isPin else { continue }
            // The second fixture also exercises the observed hidden parameter with a nonzero text anchor.
            if path.hasSuffix("NG2092.SchLib"), p["ISHIDDEN"] != "T" { continue }
            observed = block; break
        }
        if observed != nil { break }
    }
    let expected = try #require(observed)
    let nativeProperties = try libraryProperties(expected)
    let nativeParameter = try SchematicDocument.decode(kind: 41, p: nativeProperties)
    let fixture = try await EditableLibraryArchive(data: LibraryFixture.schematic(), kind: .schematic)
    let fixtureItem = fixture.original.order[0], fixtureSheet = try #require(fixture.original.items[fixtureItem]?.schematic)
    let fixturePin = try #require(fixtureSheet.drawingOrder.first { fixtureSheet.nodes[$0]?.record == .pin })
    var positioned = try #require(fixtureSheet.nodes[fixturePin]); positioned.location = nativeParameter.location
    let baseline = try fixture.preservingData(LibraryEdit.replaceObject(fixtureItem, .node(fixturePin), .node(positioned)).apply(to: fixture.original))
    let archive = try await EditableLibraryArchive(data: baseline, kind: .schematic)
    let original = archive.original, itemID = original.order[0], item = try #require(original.items[itemID]), sheet = try #require(item.schematic)
    let pin = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .pin })
    let owner = try #require(sheet.nodes[pin])
    let sessionURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".SchLib")
    let session = LibraryEditingSession(archive: archive, session: DocumentSession(original), url: sessionURL, backingURL: sessionURL, diskBytes: archive.container.data)
    let parameterIDs = LibraryProperties.ownedParameters(pin, in: sheet)
    let draft = LibraryPrimitiveDraft(base: await session.current.token, item: itemID, object: .node(pin), value: .node(owner),
        parameters: parameterIDs.compactMap { sheet.nodes[$0] }, parameterIDs: parameterIDs, unit: .mil, libraryItem: item)
    draft.parameterRows.append(.init(name: try #require(nativeProperties["NAME"]), value: try #require(nativeProperties["TEXT"]), visible: !nativeParameter.hidden))
    _ = try await session.apply(draft.commands(), base: draft.base, label: "Add Parameter")
    let inserted = await session.current.document
    // The implementation list stays the last record (B213); the new parameter is the last record before it.
    let insertedSheet = try #require(inserted.items[itemID]?.schematic)
    #expect(insertedSheet.nodes[insertedSheet.drawingOrder.last!]?.record == .implementationList)
    let parameter = try #require(insertedSheet.drawingOrder.last { insertedSheet.nodes[$0]?.record != .implementationList }.flatMap { insertedSheet.nodes[$0] })
    #expect(parameter.uniqueID.count == 8 && parameter.uniqueID.allSatisfy { $0.isASCII && $0.isUppercase })
    let bytes = try archive.preservingData(inserted)
    try await archive.verify(bytes, against: inserted)
    let before = try blocks(archive.container, item.storage + "/Data")
    let after = try blocks(CompoundFile(data: bytes), item.storage + "/Data")
    // The parameter, plus the empty implementation list the fixture component lacked (B213).
    #expect(after.count == before.count + 2)
    let emitted = try #require(after.last { try libraryProperties($0)["RECORD"] != "44" })
    func tokens(_ block: Data) -> [(String, Data)] {
        block.dropFirst(4).dropLast().split(separator: 124).compactMap { token in
            guard let equals = token.firstIndex(of: 61) else { return nil }
            return (String(decoding: token[..<equals], as: UTF8.self).uppercased(), Data(token[token.index(after: equals)...]))
        }
    }
    let nativeTokens = tokens(expected), emittedTokens = tokens(emitted)
    #expect(emittedTokens.map(\.0) == nativeTokens.map(\.0))
    if path.hasSuffix("3Delight.SCHLIB") {
        func keyBytes(_ block: Data) -> [Data] { block.dropFirst(4).dropLast().split(separator: 124).map { Data($0.prefix { $0 != 61 }) } }
        #expect(keyBytes(emitted) == keyBytes(expected))
    }
    let ownerIndex = String(try #require(sheet.drawingOrder.firstIndex(of: pin)))
    for (nativeToken, emittedToken) in zip(nativeTokens, emittedTokens) {
        let value = nativeToken.0 == "OWNERINDEX" ? Data(ownerIndex.utf8) : nativeToken.0 == "UNIQUEID" ? Data(parameter.uniqueID.utf8) : nativeToken.1
        #expect(emittedToken.1 == value)
    }
    #expect(emitted[3] == expected[3] && emitted.last == expected.last)
    for i in before.indices {
        if before[i][3] == 1 { #expect(after[i] == before[i]) }
        else {
            #expect(try libraryProperties(before[i])["OWNERINDEX"] == libraryProperties(after[i])["OWNERINDEX"])
            let old = tokens(before[i]).filter { !["INDEXINSHEET", "OWNERINDEX"].contains($0.0) }
            let new = tokens(after[i]).filter { !["INDEXINSHEET", "OWNERINDEX"].contains($0.0) }
            #expect(old.map(\.0) == new.map(\.0) && old.map(\.1) == new.map(\.1))
        }
    }
    let saved = try await EditableLibraryArchive(data: bytes, kind: .schematic).original
    let reopened = try #require(saved.items[saved.order[0]]?.schematic)
    let added = try #require(reopened.drawingOrder.last { reopened.nodes[$0]?.record != .implementationList }.flatMap { reopened.nodes[$0] })
    #expect(added.content == parameter.content && added.location == parameter.location && added.hidden == parameter.hidden)
    #expect(added.properties["NAME"] == parameter.properties["NAME"])
    #expect(added.parent.flatMap { reopened.nodes[$0]?.record } == .pin)
    _ = try await session.undo()
    #expect(await session.current.document.hasSameContent(as: original))
    #expect(try archive.preservingData(await session.current.document) == archive.container.data)
#endif
}

@MainActor @Test(.isolatedSettings) func footprintConnectedPadSmallNudgeIgnoresItsOwnTrackSnapAndUndoes() async throws {
    let settings = TestSettings(), defaults = settings.defaults
    let (editor, url) = try await propertiesEditor(defaults: defaults)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let item = try #require(editor.selectedItem), board = try #require(editor.item?.board)
    let padID = try #require(board.pads.ids.first(where: { _ in true })), pad = try #require(board.pads[padID])
    let trackID = try #require(board.tracks.ids.first(where: { _ in true }))
    var track = try #require(board.tracks[trackID])
    track.startX = pad.x; track.startY = pad.y; track.endX = pad.x + 1_000_000; track.endY = pad.y
    #expect(await editor.perform([.replaceObject(item, .track(trackID), .track(track))], label: "Connected fixture"))
    let loaded = ContinuousClock.now + .seconds(10)
    while editor.isSceneLoading, ContinuousClock.now < loaded { try await Task.sleep(for: .milliseconds(10)) }
    for target in EditorSettings.SnapTarget.allCases { EditorSettings.setSnap(target, enabled: target == .vertices, schematic: false, store: defaults) }
    editor.snap = false; editor.controls.ticksPerPoint = 100; editor.select(.pad(padID))
    let origin = ScenePoint(x: Double(pad.x), y: Double(pad.y)), moved = ScenePoint(x: Double(pad.x), y: Double(pad.y) + 200)
    #expect(editor.beginGesture(origin, tolerance: 400))
    editor.updateGesture(moved)
    #expect(editor.controls.snapMarker == nil)
    let before = editor.editState?.undoCount
    editor.endGesture(moved)
    let committed = ContinuousClock.now + .seconds(10)
    while editor.editState?.undoCount == before, ContinuousClock.now < committed { try await Task.sleep(for: .milliseconds(10)) }
    #expect(editor.item?.board?.pads[padID]?.y == pad.y + 200)
    #expect(editor.editState?.undoCount == (before ?? 0) + 1)
    await editor.undo()
    #expect(editor.item?.board?.pads[padID] == pad && editor.item?.board?.tracks[trackID] == track)
}

@MainActor @Test(.isolatedSettings) func footprintMultiselectionCaptureUsesPadUnderRawPointer() async throws {
    let settings = TestSettings(), defaults = settings.defaults
    let (editor, url) = try await propertiesEditor(LibraryFixture.pcb(stackPads: true, via: true), defaults: defaults)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let item = try #require(editor.selectedItem), board = try #require(editor.item?.board)
    let padID = try #require(board.pads.ids.first(where: { _ in true })), pad = try #require(board.pads[padID])
    let trackID = try #require(board.tracks.ids.first(where: { _ in true })), viaID = try #require(board.vias.ids.first(where: { _ in true }))
    var via = try #require(board.vias[viaID]); via.x = pad.x + 100_000; via.y = pad.y + 100_000
    #expect(await editor.perform([.replaceObject(item, .via(viaID), .via(via))], label: "Capture target"))
    let deadline = ContinuousClock.now + .seconds(10)
    while editor.isSceneLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    for target in EditorSettings.SnapTarget.allCases { EditorSettings.setSnap(target, enabled: target == .vias, schematic: false, store: defaults) }
    editor.snap = false; editor.controls.ticksPerPoint = 100
    let raw = ScenePoint(x: Double(pad.x) + 200, y: Double(pad.y)), pointer = ScenePoint(x: Double(via.x) + 200, y: Double(via.y))
    let selections: [Set<LibraryObjectID>] = [[.track(trackID), .pad(padID)], [.pad(padID), .track(trackID)]]
    for selection in selections {
        editor.selection = selection
        #expect(editor.beginGesture(raw, tolerance: 400))
        #expect(editor.interactionSnap(pointer, dragging: true) == SchematicPoint(x: via.x + 200, y: via.y))
        #expect(editor.controls.snapMarker == ScenePoint(x: Double(via.x), y: Double(via.y)))
        editor.cancelGesture()
    }
}

@MainActor @Test(.isolatedSettings) func inspectorRegionHoleTextAddsAndRemovesContoursThroughSaveReopen() async throws {
    let settings = TestSettings()
    let (editor, url) = try await propertiesEditor(defaults: settings.defaults)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let item = try #require(editor.selectedItem)
    let outline = [SchematicPoint(x: 0, y: 0), .init(x: 4_000_000, y: 0), .init(x: 4_000_000, y: 4_000_000), .init(x: 0, y: 4_000_000)]
    let firstHole = [SchematicPoint(x: 1_000_000, y: 1_000_000), .init(x: 1_500_000, y: 1_000_000), .init(x: 1_000_000, y: 1_500_000)]
    let secondHole = [SchematicPoint(x: 2_000_000, y: 2_000_000), .init(x: 2_500_000, y: 2_000_000), .init(x: 2_000_000, y: 2_500_000)]
    let header = PrimitiveHeader(layer: PcbLayer(0x0100_0001))
    #expect(await editor.perform([.insertObject(item, .region(header: header, kind: 0, outline: outline, holes: [firstHole]))], label: "Region fixture"))
    let id = try #require(editor.item?.board?.regions.ids.first(where: { _ in true }))
    editor.unit = .mil
    editor.select(.region(id)); editor.beginProperties()
    let draft = try #require(editor.draft)
    // The raw-text option binds directly to this existing multiline field, with one whole hole per line.
    let original = try #require(draft.fields["Holes"])
    draft.fields["Holes"] = original + "\n200, 200; 250, 200; 200, 250 mil"
    await editor.applyDraft()
    #expect(editor.draft == nil)
    #expect(await editor.save())
    let (added, addedURL) = try await propertiesEditor(try Data(contentsOf: url), defaults: settings.defaults)
    defer { try? FileManager.default.removeItem(at: addedURL.deletingLastPathComponent()) }
    let addedID = try #require(added.item?.board?.regions.ids.first(where: { _ in true }))
    guard case let .region(savedHeader, savedKind, savedOutline, savedHoles) = try #require(added.primitive(.region(addedID))) else { Issue.record("Expected region"); return }
    #expect(savedHeader.layer == header.layer && savedKind == 0 && savedOutline == outline)
    #expect(savedHoles == [firstHole, secondHole])

    added.select(.region(addedID)); added.beginProperties()
    let removal = try #require(added.draft)
    removal.fields["Holes"] = ""
    await added.applyDraft()
    #expect(added.draft == nil)
    #expect(await added.save())
    let (removed, removedURL) = try await propertiesEditor(try Data(contentsOf: addedURL), defaults: settings.defaults)
    defer { try? FileManager.default.removeItem(at: removedURL.deletingLastPathComponent()) }
    let removedID = try #require(removed.item?.board?.regions.ids.first(where: { _ in true }))
    guard case let .region(finalHeader, finalKind, finalOutline, finalHoles) = try #require(removed.primitive(.region(removedID))) else { Issue.record("Expected region"); return }
    #expect(finalHeader.layer == header.layer && finalKind == 0 && finalOutline == outline)
    #expect(finalHoles.isEmpty)
}

/// Editor-ux J5: every object kind's modal places each schema key once, on its board, in More or (read-only facts) in the
/// identity line: no field is lost, none shown twice.
@MainActor @Test(.isolatedSettings) func inspectorLayoutPlacesEveryKeyOnce() async throws {
    let (editor, url) = try await propertiesEditor(LibraryFixture.pcb(stackPads: true, via: true))
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let board = try #require(editor.item?.board)
    let records: [SchematicRecord] = [.component, .pin, .label, .line, .polyline, .polygon, .bezier, .arc, .ellipticalArc, .ellipse, .pie, .rectangle, .roundRectangle, .textFrame, .note, .image,
                                      .wire, .bus, .busEntry, .netLabel, .powerPort, .port, .junction, .noERC, .sheetSymbol, .sheetEntry, .harnessConnector, .harnessEntry, .signalHarness,
                                      .parameterSet, .blanket, .parameter, .designator]
    var objects = records.map { LibraryObject(.node($0 == .image ? SchematicNode(recordKind: SchematicRecord.image.rawValue, content: .image(corner: .init(x: 100_000, y: 100_000))) : .altiumDefault($0))) }
    var power = SchematicNode.altiumDefault(.powerPort); power.properties["ISCROSSSHEETCONNECTOR"] = "T"; objects.append(.init(.node(power)))
    objects += board.pads.ids.compactMap { board.pads[$0] }.map { LibraryObject(.pad($0), stack: $0.stack.flatMap { board.padStacks.indices.contains(Int($0)) ? board.padStacks[Int($0)] : nil }) }
    objects += board.tracks.ids.compactMap { board.tracks[$0] }.map { LibraryObject(.track($0)) } + board.arcs.ids.compactMap { board.arcs[$0] }.map { LibraryObject(.arc($0)) }
    objects += board.vias.ids.compactMap { board.vias[$0] }.map { LibraryObject(.via($0)) } + board.fills.ids.compactMap { board.fills[$0] }.map { LibraryObject(.fill($0)) }
    objects += board.texts.ids.compactMap { board.texts[$0] }.map { LibraryObject(.text($0)) }
    let top = PrimitiveHeader(layer: PcbLayer(0x0100_0001))
    objects += [LibraryObject(.arc(Arc(header: top, centerX: 0, centerY: 0, radius: 100_000, startAngle: 0, endAngle: 90, width: 10_000))),
                LibraryObject(.fill(Fill(header: top, x1: 0, y1: 0, x2: 100_000, y2: 50_000, rotation: 0))),
                LibraryObject(.region(header: top, kind: 0, outline: [.init(), .init(x: 100_000), .init(y: 100_000)], holes: []))]
    var context = LibraryPrimitiveDraft.context(.mil, fonts: [.init()]); context.partCount = 2; context.modeCount = 2
    var parts = context; parts.editingComponent = true
    var boards = Set<String>()
    for object in objects {
        let c = { if case let .node(n) = object.primitive, n.record == .component { parts } else { context } }()
        let properties = LibraryProperties.fields(object, c), name = InspectorLayout.board(object)
        let placed = InspectorLayout.resolve(name, properties).flatMap(\.rows).flatMap(\.keys)
        let summary = properties.filter { !$0.editable && InspectorLayout.summaryKeys.contains($0.key) }.map(\.key)
        #expect((placed + summary).sorted() == properties.filter { !InspectorLayout.hidden($0) }.map(\.key).sorted(), "\(name)")
        boards.insert(name)
    }
    #expect(boards.isSuperset(of: InspectorLayout.designed), "\(InspectorLayout.designed.subtracting(boards))")
    // I7: the Image board's rows over the editable image schema; the second corner is a Geometry row (QM a5); its part -1 has no Part control.
    let image = LibraryProperties.fields(objects[records.firstIndex(of: .image)!], context)
    #expect(InspectorLayout.resolve("Image", image).map { "\($0.title): " + $0.rows.map(\.label).joined(separator: ",") }
            == ["Source: File,Storage", "Geometry: Position,Size,Corner 2", "Border: Border,Width"])
}


@MainActor @Test(.isolatedSettings) func propertyModalPadGuideUsesDecodedStackAndSchemaShapeEdits() async throws {
    let (editor, url) = try await propertiesEditor()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let id = try #require(editor.item?.board?.pads.ids.first(where: { _ in true }))
    let pad = try #require(editor.item?.board?.pads[id])
    #expect(pad.top.shape == 1)
    editor.select(.pad(id)); editor.beginProperties()
    let draft = try #require(editor.draft)
    #expect(draft.original.stack?.alternativeShape.first == 9)
    var guide = PropertyDimensionGuide(draft.previewObject, draft.context)
    #expect(guide.shape == 9 && guide.rounded && guide.values["Shape"] == "Rounded Rectangle" && guide.values["Corner radius"] == "25%")
    draft.fields["Shape"] = "Rectangular"; draft.refresh()
    guide = PropertyDimensionGuide(draft.previewObject, draft.context)
    #expect(guide.shape == 2 && !guide.rounded)
    draft.fields["Shape"] = "Rounded Rectangle"; draft.refresh()
    draft.fields["Corner radius"] = "40%"; draft.refresh()
    guide = PropertyDimensionGuide(draft.previewObject, draft.context)
    #expect(guide.shape == 9 && guide.rounded && guide.values["Corner radius"] == "40%")
    editor.cancelEditing()
    #expect(editor.editState?.undoCount == 0)
}

@MainActor @Test(.isolatedSettings) func inspectorLengthTouchAndRevertPreservesExactTicksAndSavedBytes() async throws {
    let (editor, url) = try await propertiesEditor()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let item = try #require(editor.selectedItem), id = try #require(editor.item?.board?.pads.ids.first(where: { _ in true }))
    var pad = try #require(editor.item?.board?.pads[id]); pad.x = 101_230
    #expect(await editor.perform([.replaceObject(item, .pad(id), .pad(pad))], label: "Precise coordinate"))
    #expect(await editor.save())
    let bytes = try Data(contentsOf: url), undoCount = editor.editState?.undoCount
    for unit in LengthUnit.allCases {
        editor.unit = unit; editor.select(.pad(id)); editor.beginProperties()
        let draft = try #require(editor.draft), property = try #require(draft.properties.first { $0.key == "X" })
        let shown = draft.numericText(property)
        #expect(PropertyFormat.parseLength(shown, unit) != pad.x)
        draft.setNumericText(property, shown + "5")
        draft.setNumericText(property, shown)
        #expect(draft.fields["X"] == property.value)
        #expect(try draft.value() == .pad(pad))
        await editor.applyDraft()
        #expect(editor.draft == nil && editor.editState?.undoCount == undoCount && editor.editState?.dirty == false)
        #expect(editor.item?.board?.pads[id] == pad)
        #expect(await editor.save())
        #expect(try Data(contentsOf: url) == bytes)
    }
    let reopened = try await PcbLibrary(contentsOf: url).footprint(named: "Footprint").board
    #expect(reopened.pads.ids.contains { reopened.pads[$0]?.x == pad.x })
    // Explicit units still override the inspector unit.
    editor.unit = .mil; editor.beginProperties()
    let draft = try #require(editor.draft), property = try #require(draft.properties.first { $0.key == "X" })
    draft.setNumericText(property, "0.254 mm")
    guard case let .pad(edited) = try draft.value() else { Issue.record("Expected pad"); return }
    #expect(edited.x == 100_000)
    editor.cancelEditing()
}

/// B1797: a SchLib pin parameter behaves like a part parameter on a sheet: drawn when visible, hidden with the parameter or the
/// pin, dragged alone even with its pin selected (one undo step, saved at its new location), carried by a pin drag and by a pin
/// X/Y or orientation edit in Properties.
@MainActor @Test(.isolatedSettings) func libraryPinParameterShowsDragsAloneAndFollowsItsPin() async throws {
    let settings = TestSettings()
    let (editor, url) = try await propertiesEditor(LibraryFixture.schematic(), defaults: settings.defaults, schematic: true)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    func settle() async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while editor.isSceneLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    }
    func text() -> PCBSceneObject? { editor.scene?.objects.first { if case let .text(t) = $0.geometry { t.text == "ADDEDTEXT" } else { false } } }
    func drag(_ from: ScenePoint, by d: Double, tolerance: Double = 400) async throws {
        let count = editor.editState?.undoCount ?? 0, to = ScenePoint(x: from.x + d, y: from.y + d)
        #expect(editor.beginGesture(from, tolerance: tolerance))
        editor.updateGesture(to); editor.endGesture(to)
        let deadline = ContinuousClock.now + .seconds(10)
        while editor.editState?.undoCount == count, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try await settle()
        #expect(editor.editState?.undoCount == count + 1)
    }
    func edit(_ fields: [String: String]) async throws {
        editor.beginProperties(); let draft = try #require(editor.draft)
        for (key, value) in fields { draft.fields[key] = value }
        await editor.applyDraft(); try await settle()
        #expect(editor.draft == nil && editor.error == nil)
    }
    let sheet = try #require(editor.item?.schematic)
    let retained = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.properties["NAME"] == "PinParameter" })
    let pin = try #require(sheet.nodes[retained]?.parent)
    try await settle()
    editor.select(.node(pin)); editor.beginProperties()
    let draft = try #require(editor.draft)
    draft.parameterRows.append(.init(name: "Added", value: "ADDEDTEXT", visible: true))
    await editor.applyDraft(); try await settle()
    #expect(text() != nil && editor.selection == [.node(pin)])
    let added = try #require(editor.item?.schematic?.drawingOrder.first { editor.item?.schematic?.nodes[$0]?.properties["NAME"] == "Added" })
    func location(_ id: SchematicNodeID) -> SchematicPoint? { editor.item?.schematic?.nodes[id]?.location }
    let pinStart = try #require(location(pin))
    #expect(location(added) == pinStart, "Altium's new pin parameter sits on its pin")
    // The pin stays selected: a press near both the parameter and its pin (on neither) drags the parameter alone.
    editor.snap = false
    let object = try #require(text()), box = SceneHit.outline(object.geometry).boundingBoxOfPath, reach = 150_000.0
    let pinObjects = editor.scene?.objects.filter { $0.identity == .schematic(pin) } ?? []
    var inked: ScenePoint?
    for i in 0..<1600 where inked == nil {
        let q = ScenePoint(x: box.minX + box.width * Double(i % 40) / 40, y: box.minY - reach + (box.height + reach) * Double(i / 40) / 40)
        let near = { (o: PCBSceneObject) in !SceneHit.hits(o, at: q, tolerance: 0) && SceneHit.hits(o, at: q, tolerance: reach) }
        if near(object), pinObjects.contains(where: near), !pinObjects.contains(where: { SceneHit.hits($0, at: q, tolerance: 0) }) { inked = q }
    }
    try await drag(try #require(inked), by: 1_000_000, tolerance: reach)
    #expect(editor.selection == [.node(added)])
    var at = SchematicPoint(x: pinStart.x + 1_000_000, y: pinStart.y + 1_000_000)
    #expect(location(added) == at && location(pin) == pinStart && text() != nil)
    // A pin drag carries it (the pin's line, away from the moved text).
    editor.select(nil)
    try await drag(.init(x: Double(pinStart.x) + 500_000, y: Double(pinStart.y)), by: 500_000)
    #expect(editor.selection == [.node(pin)] && location(pin) == .init(x: pinStart.x + 500_000, y: pinStart.y + 500_000))
    at = .init(x: at.x + 500_000, y: at.y + 500_000)
    #expect(location(added) == at)
    // A pin X/Y edit in Properties moves it too; an orientation edit turns it about the pin.
    try await edit(["X": "100", "Y": "100"])
    let moved = try #require(location(pin)), dx = moved.x - pinStart.x - 500_000, dy = moved.y - pinStart.y - 500_000
    #expect(dx != 0 && dy != 0)
    at = .init(x: at.x + dx, y: at.y + dy)
    #expect(location(added) == at)
    try await edit(["Orientation": "90°"])
    #expect(location(pin) == moved && location(added) == .init(x: moved.x - (at.y - moved.y), y: moved.y + (at.x - moved.x)))
    // Hidden pin: its parameter is not drawn; shown again.
    try await edit(["Hidden": "Yes"])
    #expect(text() == nil)
    try await edit(["Hidden": "No"])
    #expect(text() != nil)
    // Hidden parameter: gone from the canvas while Properties is open (its overlay), then after Done.
    editor.select(.node(pin)); editor.beginProperties()
    let hide = try #require(editor.draft)
    func overlaid() -> Bool { editor.controls.editOverlay.contains { if case let .text(t) = $0.geometry { t.text == "ADDEDTEXT" } else { false } } }
    #expect(overlaid() && editor.hidden.contains(.node(added)))
    hide.parameterRows[hide.parameterRows.count - 1].visible = false
    #expect(!overlaid() && editor.hidden.contains(.node(added)))
    await editor.applyDraft(); try await settle()
    #expect(text() == nil)
    // Saved at its new location.
    let final = try #require(location(added))
    #expect(await editor.save())
    let reopened = try await EditableLibraryArchive(data: Data(contentsOf: url), kind: .schematic).original
    let saved = try #require(reopened.items[reopened.order[0]]?.schematic)
    #expect(saved.drawingOrder.compactMap { saved.nodes[$0] }.first { $0.properties["NAME"] == "Added" }?.location == final)
}
