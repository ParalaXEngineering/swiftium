import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import SwiftiumEditorWorkspace

@MainActor private func until(_ predicate: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(predicate())
}

private let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF), overlay = PcbLayer(0x0103_0006), mechanical = PcbLayer(0x0102_0001)
private let multi = PcbLayer(0x0103_000F)

extension LibraryViewer {
    /// Package twin of the helper in the hosted PlacementTests: clicks each point with the current tool, ends a path, waits for the add.
    fileprivate func placeByClicks(_ points: [ScenePoint]) async {
        for p in points { click(p) }
        if placing.inProgress { finishObject() }
        await editsApplied()
    }
}

@MainActor private func openFootprints(_ currentLayer: String?) async throws -> (BoardViewModel, URL, LibraryViewer) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent("Layers.PcbLib")
    try LibraryFixture.pcb(currentLayer: currentLayer).write(to: url)
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appendingPathComponent("libraries.json")))
    await model.openFile(url)
    let viewer = try #require(model.selectedTab.flatMap { model.libraryViewers[$0] })
    await viewer.waitUntilLoaded()
    try await until { viewer.scene != nil && !viewer.isSceneLoading }
    return (model, folder, viewer)
}

/// The layer commands come from the table: + and − through the letter keys, ⇧S cycles single layer mode, V B flips; a View
/// popup letter S is no Shift-S.
@MainActor @Test func layerCommandsRunFromTheTableAndKeys() async throws {
    let (model, folder, viewer) = try await openFootprints(nil)
    defer { try? FileManager.default.removeItem(at: folder) }
    let context = CommandContext(model: model), controls = viewer.controls
    let commands = EditorCommand.all.filter { $0.isAvailable(context) }
    #expect(["nextLayer", "previousLayer", "singleLayer", "flip", "layers"].allSatisfy { id in commands.contains { $0.id == id } })
    // No PcbLib view configuration: Top Layer, the first rail row.
    #expect(controls.currentLayer == top && viewer.railLayers.first == top && viewer.railLayers.contains(overlay))
    var letters = LetterSequence()
    func press(_ key: String) -> LetterSequence.Outcome { let (outcome, command) = letters.press(key, commands) { $0.isEnabled(context) }; command?.run(context); return outcome }
    #expect(press("+") == .ran("nextLayer") && controls.currentLayer == viewer.railLayers[1])
    #expect(press("-") == .ran("previousLayer") && controls.currentLayer == top)
    #expect(press("⇧S") == .ran("singleLayer") && controls.singleLayer == .hideOthers)
    #expect(controls.undrawn(viewer.railLayers) == Set(viewer.railLayers).subtracting([top, PCBViewState.multiLayer]))
    for mode in [SingleLayerMode.greyOthers, .monochromeOthers, .off] { _ = press("⇧S"); #expect(controls.singleLayer == mode) }
    #expect(press("V") == .opened("View") && press("S") == .ignored && controls.singleLayer == .off)
    _ = press("\u{1B}")
    #expect(press("V") == .opened("View") && press("B") == .ran("flip") && controls.flipped)
    // A symbol library has no layers.
    let sch = folder.appendingPathComponent("Symbols.SchLib")
    try LibraryFixture.schematic().write(to: sch)
    await model.openFile(sch)
    await model.selectedTab.flatMap { model.libraryViewers[$0] }?.waitUntilLoaded()
    #expect(context.layerRail == nil && !EditorCommand.all.contains { $0.id == "nextLayer" && $0.isAvailable(context) })
    #expect(await model.closeAll())
}

/// A PCB tab starts on the file's current layer when it has artwork there, else Top Layer (in the rail even without artwork).
@MainActor @Test func aBoardStartsOnItsFilesCurrentLayer() async throws {
    for (token, expected, artwork) in [("BOTTOM", bottom, true), ("MECHANICAL5", top, true), (nil, top, true), ("BOTTOM", top, false)] as [(String?, PcbLayer, Bool)] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("""
            |RECORD=Board|KIND=Protel_Advanced_PCB|LAYER1NAME=Top Layer|LAYER32NAME=Bottom Layer\(token.map { "|CFG2D.CURRENTLAYER=\($0)" } ?? "")|
            \(artwork ? "|RECORD=Track|LAYER=TOP|X1=0mil|Y1=0mil|X2=100mil|Y2=0mil|WIDTH=10mil|\n|RECORD=Track|LAYER=BOTTOM|X1=0mil|Y1=50mil|X2=100mil|Y2=50mil|WIDTH=10mil|"
                : "|RECORD=Track|LAYER=TOPOVERLAY|X1=0mil|Y1=0mil|X2=100mil|Y2=0mil|WIDTH=10mil|")

            """.utf8).write(to: folder.appending(path: "M.PcbDoc"))
        try Data("[Design]\n[Document1]\nDocumentPath=M.PcbDoc\n".utf8).write(to: folder.appending(path: "M.PrjPcb"))
        let model = BoardViewModel()
        await model.openProject(folder.appending(path: "M.PrjPcb"))
        let project = try #require(model.projects.first)
        model.open(try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first))
        let pcb = try #require(CommandContext(model: model).pcb)
        try await until { pcb.board != nil }
        #expect(pcb.controls.currentLayer == expected, "\(token ?? "none")")
        // Overlay artwork only: Top Layer stays current, with its rail row.
        #expect(CommandContext(model: model).layerRail?.layers == (artwork ? [top, bottom] : [top, PcbLayer(0x0103_0006)]))
    }
}

/// The footprint editor's rail has the built-in sets too; a PCB tab gets its board's own sets from Board6.
@MainActor @Test func footprintAndBoardTabsHaveTheirLayerSets() async throws {
    let (model, folder, viewer) = try await openFootprints(nil)
    defer { try? FileManager.default.removeItem(at: folder) }
    let sets = LayerSet.builtIn(viewer.railLayers)
    #expect(sets.map(\.name) == ["All", "Signal", "Non-Signal", "Mechanical", "Top Side", "Bottom Side"])
    viewer.controls.currentLayer = mechanical
    sets[5].apply(viewer.railLayers, viewer.controls)
    #expect(viewer.controls.currentLayer == bottom && viewer.controls.hiddenLayers.contains(top))
    #expect(await model.closeAll())

    func props(_ text: String) -> [UInt8] {
        let count = text.utf8.count + 1
        return (0..<4).map { UInt8(truncatingIfNeeded: count >> ($0 * 8)) } + Array(text.utf8) + [0]
    }
    let board6 = "|LAYERSETSCOUNT=2|LAYERSET1NAME=&All Layers|LAYERSET1LAYERS=TopLayer,BottomLayer|LAYERSET1ACTIVELAYER.7=TOP|LAYERSET1ISLOCKED=TRUE"
        + "|LAYERSET2NAME=Top Placing|LAYERSET2LAYERS=TopOverlay,TopLayer|LAYERSET2ACTIVELAYER.7=TOPOVERLAY|LAYERSET2ISLOCKED=FALSE"
    let url = folder.appending(path: "Sets.PcbDoc")
    try Data(TestCFB([("Board6/Data", props(board6))]).bytes).write(to: url)
    let boards = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appendingPathComponent("libraries.json")))
    await boards.openFile(url)
    let pcb = try #require(CommandContext(model: boards).pcb)
    try await until { !pcb.layerSets.isEmpty }
    #expect(pcb.layerSets == [LayerSet(name: "Top Placing", layers: [overlay, top], current: overlay)])
    #expect(await boards.closeAll())
}

/// Editor-ux B5/B7 in the footprint editor: the library's own current layer first; new objects go on the current layer (a
/// pad on a signal layer or Multi-Layer, else Top); a click picks what is on the current layer, the chooser only for overlaps there, else
/// the topmost painted object; Hide Others leaves the other layers out of picking.
@MainActor @Test func footprintObjectsGoOnTheCurrentLayerAndPickFirstThere() async throws {
    let (model, folder, viewer) = try await openFootprints("TOPOVERLAY")
    defer { try? FileManager.default.removeItem(at: folder) }
    let controls = viewer.controls
    #expect(controls.currentLayer == overlay)
    func track(on layer: PcbLayer, y: Double) async throws -> LibraryObjectID {
        controls.currentLayer = layer; viewer.tool = .track
        let count = viewer.editState?.undoCount ?? 0
        await viewer.placeByClicks([.init(x: 1_000_000, y: y), .init(x: 3_000_000, y: y)])
        try await until { viewer.editState?.undoCount == count + 1 && !viewer.isSceneLoading }
        let id = try #require(viewer.selection.first)
        guard case let .track(t) = id else { Issue.record("not a track"); return id }
        #expect(viewer.item?.board?.tracks[t]?.header.layer == layer)
        return id
    }
    let onOverlay = try await track(on: overlay, y: 1_000_000), onTop = try await track(on: top, y: 1_000_000)
    viewer.tool = .select
    func pick(_ layer: PcbLayer, y: Double = 1_000_000) -> [PickChoice] {
        controls.currentLayer = layer; viewer.select(nil)
        return controls.onPick?(.init(x: 2_000_000, y: y), 1_000, false) ?? []
    }
    #expect(pick(overlay).isEmpty && viewer.selection == [onOverlay])
    #expect(pick(top).isEmpty && viewer.selection == [onTop])
    // Nothing on Mechanical 1 there: the overlay paints above Top Layer, so it wins alone.
    #expect(pick(mechanical).isEmpty && viewer.selection == [onOverlay])
    controls.singleLayer = .hideOthers
    #expect(pick(mechanical).isEmpty && viewer.selection.isEmpty)
    controls.singleLayer = .off
    // Two Top tracks overlapping, clicked on their ink (editor-ux F5): one at once, no chooser; a double-click lists only them.
    let second = try await track(on: top, y: 1_000_000)
    viewer.tool = .select
    let choices = pick(top)
    #expect(choices.isEmpty && viewer.selection.isSubset(of: [onTop, second]) && viewer.selection.count == 1 && controls.spotChoices.count == 2)
    viewer.select(nil); controls.spotChoices.first?.select()
    #expect(viewer.selection.isSubset(of: [onTop, second]) && viewer.selection.count == 1)
    // Pads: on the current signal layer, on Top from a non-copper layer.
    for (layer, expected) in [(bottom, bottom), (overlay, top)] {
        controls.currentLayer = layer; viewer.tool = .pad
        let count = viewer.editState?.undoCount ?? 0
        await viewer.placeByClicks([.init(x: layer == bottom ? 5_000_000 : 7_000_000, y: 5_000_000)])
        try await until { viewer.editState?.undoCount == count + 1 }
        guard case let .pad(p)? = viewer.selection.first else { Issue.record("no pad"); continue }
        #expect(viewer.item?.board?.pads[p]?.header.layer == expected)
    }
    // Multi-Layer typed in edit mode: it becomes the current layer and the placed pad's (editor-ux I5).
    controls.currentLayer = top; viewer.tool = .pad; viewer.beginInsertDraft()
    viewer.draft?.fields["Layer"] = "Multi-Layer"; await viewer.applyDraft()
    let count = viewer.editState?.undoCount ?? 0
    await viewer.placeByClicks([.init(x: 9_000_000, y: 5_000_000)])
    try await until { viewer.editState?.undoCount == count + 1 }
    if case let .pad(p)? = viewer.selection.first { #expect(controls.currentLayer == multi && viewer.item?.board?.pads[p]?.header.layer == multi) } else { Issue.record("no pad") }
    viewer.tool = .select
    while viewer.canUndo { await viewer.undo() }
    #expect(await model.closeAll())
}
