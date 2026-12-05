import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditor
import SwiftiumSession
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorPCB

/// Phase 5: PCB multi-selection resolves through the shared probe queries (moved from the hosted DesignProbeTests).
@Suite struct PcbViewerDesignTargetTests {
    /// R1 on a sheet with pin 1 on net Signal; the board adds a PCB-only component J1, Signal copper, a PCB-only net Other, a
    /// net-less free track and R1's net-less silk.
    private func board() throws -> (Board, CompiledProject, r1: ComponentID, j1: ComponentID) {
        let sheet = try SchematicDocument(data: schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001", "|RECORD=34|OWNERINDEX=1|TEXT=R1",
            "|RECORD=2|OWNERINDEX=1|LOCATION.X=100|LOCATION.Y=100|PINLENGTH=100|DESIGNATOR=1|NAME=IO",
            "|RECORD=25|TEXT=Signal|LOCATION.X=100|LOCATION.Y=100"])).schematic
        var board = Board()
        let top = PcbLayer(0x0100_0001), silk = PcbLayer(0x0103_0006)
        board.layers.append(.init(layer: top, name: "Top Layer", stackPosition: 0))
        let r1 = board.components.append(.init(layer: top, x: 0, y: 0, rotation: 0, designator: "R1", pattern: "R"))
        let j1 = board.components.append(.init(layer: top, x: 0, y: 0, rotation: 0, designator: "J1", pattern: "J"))
        let signal = board.nets.append(.init(name: "Signal")), other = board.nets.append(.init(name: "Other"))
        for header in [PrimitiveHeader(layer: top, net: signal), .init(layer: top, net: signal), .init(layer: top, net: other), .init(layer: top), .init(layer: silk, component: r1)] {
            board.tracks.append(.init(header: header, startX: 0, startY: 0, endX: 1_000_000, endY: 0, width: 100_000))
        }
        let compiled = CompiledProject(sheets: [("A.SchDoc", SheetConnectivity(sheet))], options: .init(), pcb: PCBSide(board: board))
        return (board, compiled, r1, j1)
    }

    @Test func multiSelectionResolvesComponentsOrNetsElseSaysWhy() throws {
        let (compiledBoard, compiled, r1, j1) = try board()
        // The board edited after that compile (a stale snapshot): X9 is new.
        var board = compiledBoard
        let x9 = board.components.append(.init(layer: PcbLayer(0x0100_0001), x: 0, y: 0, rotation: 0, designator: "X9", pattern: "X"))
        try #require(compiled.hasNet(named: "Signal") && !compiled.hasNet(named: "Other"))
        func track(_ i: UInt32) -> ObjectRef { .primitive(board.document, PrimitiveRef(.tracks, i)) }
        func target(_ objects: ObjectRef...) -> PcbViewer.DesignTarget { PcbViewer.designTarget(Set(objects), in: board, compiled: compiled) }
        // Same kind: components (a net-less primitive by its owner), or net objects.
        #expect(target(.component(r1), track(4)) == .parts(["R1"]))
        #expect(target(.component(r1), .component(j1)) == .parts(["J1", "R1"]))
        #expect(target(track(0), track(1)) == .nets(["Signal"]))
        #expect(target(track(2)) == .nets(["Other"]))
        // Unsupported: a mix, a free net-less primitive, a part the compile does not place, a PCB-only net among several.
        #expect(target(.component(r1), track(0)) == .unavailable("Select only components or only net objects."))
        #expect(target(.component(r1), track(3)) == .unavailable("A selected object has no net and no component."))
        #expect(target(.component(r1), .component(x9)) == .unavailable("X9 is not in the compiled design."))
        #expect(target(track(0), track(2)) == .unavailable("Net Other is not in the compiled design."))
        // Stale: a part newer than the compile (above), an object gone from the board, or one of another document.
        #expect(target(track(0), track(9)) == .unavailable("The selection changed; select it again."))
        #expect(target(.primitive(DocumentID(), PrimitiveRef(.tracks, 0))) == .unavailable("The selection changed; select it again."))
        #expect(target() == .unavailable("Nothing is selected."))
    }
}

/// A board tab opens on the file's last view: its hidden layers (`TOGGLELAYERS`, legacy 32 Bottom Layer off) among the board's and its
/// viewport (`VP.*`) for the first fit; a reload keeps the user's layers.
@MainActor @Test func aBoardTabOpensOnTheFilesLastView() async throws {
    let toggles = String(repeating: "1", count: 31) + "0" + String(repeating: "1", count: 50)
    let text = "|RECORD=Board|KIND=Protel_Advanced_PCB|LAYER1NAME=Top Layer|LAYER32NAME=Bottom Layer|TOGGLELAYERS=\(toggles)"
        + "|VP.LX=-500000|VP.LY=-200000|VP.HX=1500000|VP.HY=200000|\n"
        + "|RECORD=Track|LAYER=TOP|X1=0mil|Y1=0mil|X2=100mil|Y2=0mil|WIDTH=10mil|\n"
        + "|RECORD=Track|LAYER=BOTTOM|X1=0mil|Y1=10mil|X2=100mil|Y2=10mil|WIDTH=10mil|\n"
    let (folder, _) = try pcbProject(Array(text.utf8))
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder)
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
    let viewer = PcbViewer(tab: tab, project: project)
    for _ in 0..<400 where viewer.model == nil { try? await Task.sleep(for: .milliseconds(25)) }
    #expect(viewer.controls.hiddenLayers == [PcbLayer(0x0100_FFFF)])
    #expect(viewer.controls.fileViewport == SceneBounds(minX: -500_000, minY: -200_000, maxX: 1_500_000, maxY: 200_000))
    viewer.controls.hiddenLayers = []
    await project.useMaskDefaults(solder: 100_000, paste: 0); viewer.load()
    for _ in 0..<400 where viewer.model?.maskRules.suffix(2).map(\.expansion) != [100_000, 0] { try? await Task.sleep(for: .milliseconds(25)) }
    #expect(viewer.model?.maskRules.suffix(2).map(\.expansion) == [100_000, 0] && viewer.controls.hiddenLayers.isEmpty)
}

/// Tab skips a level that selects what is already shown: a lone track's track run equals the track, so Tab goes on to the copper.
@MainActor @Test func tabSkipsALevelThatShowsTheSameSelection() async throws {
    let text = "|RECORD=Board|KIND=Protel_Advanced_PCB|LAYER1NAME=Top Layer|LAYER32NAME=Bottom Layer|\n"
        + "|RECORD=Track|LAYER=TOP|X1=0mil|Y1=0mil|X2=100mil|Y2=0mil|WIDTH=10mil|\n"
        + "|RECORD=Pad|LAYER=TOP|X=100mil|Y=0mil|XSIZE=50mil|YSIZE=50mil|SHAPE=ROUND|HOLESIZE=0mil|NAME=1|\n"
    let (folder, _) = try pcbProject(Array(text.utf8))
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = try await ProjectSession.open(folder)
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
    let viewer = PcbViewer(tab: tab, project: project)
    for _ in 0..<400 where viewer.model == nil || viewer.board?.picker == nil { try? await Task.sleep(for: .milliseconds(25)) }
    let document = try #require(viewer.model).document
    let track = ObjectRef.primitive(document, PrimitiveRef(.tracks, 0)), pad = ObjectRef.primitive(document, PrimitiveRef(.pads, 0))
    viewer.selection = [track]
    viewer.cycleCopper(by: 1)
    for _ in 0..<400 where viewer.copperCycle?.level != 2 { try? await Task.sleep(for: .milliseconds(25)) }
    #expect(viewer.copperCycle?.level == 2 && viewer.selection == [track, pad])
}

/// A viewer on a board of `records` (after the Board record), with its model and picker loaded.
@MainActor private func copperViewer(_ records: String, _ folder: inout URL?) async throws -> PcbViewer {
    let text = "|RECORD=Board|KIND=Protel_Advanced_PCB|LAYER1NAME=Top Layer|LAYER32NAME=Bottom Layer|\n" + records
    let (url, _) = try pcbProject(Array(text.utf8))
    folder = url
    let project = try await ProjectSession.open(url)
    let tab = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first)
    let viewer = PcbViewer(tab: tab, project: project)
    for _ in 0..<400 where viewer.model == nil || viewer.board?.picker == nil { try? await Task.sleep(for: .milliseconds(25)) }
    return viewer
}

/// Shift-Tab skips a level equal to the one just shown: two tracks joined end to end give the same set at levels 1 and 2, so
/// going back from the copper lands on the lone track.
@MainActor @Test func shiftTabSkipsALevelThatShowsTheSameSelection() async throws {
    var folder: URL?
    defer { folder.map { try? FileManager.default.removeItem(at: $0) } }
    let viewer = try await copperViewer("|RECORD=Track|LAYER=TOP|X1=0mil|Y1=0mil|X2=100mil|Y2=0mil|WIDTH=10mil|\n"
        + "|RECORD=Track|LAYER=TOP|X1=100mil|Y1=0mil|X2=200mil|Y2=0mil|WIDTH=10mil|\n", &folder)
    let document = try #require(viewer.model).document
    let first = ObjectRef.primitive(document, PrimitiveRef(.tracks, 0)), second = ObjectRef.primitive(document, PrimitiveRef(.tracks, 1))
    viewer.selection = [first]
    viewer.cycleCopper(by: -1)
    for _ in 0..<400 where viewer.copperCycle?.level != 2 { try? await Task.sleep(for: .milliseconds(25)) }
    #expect(viewer.copperCycle?.level == 2 && viewer.selection == [first, second])
    viewer.cycleCopper(by: -1)
    for _ in 0..<400 where viewer.copperCycle?.level != 0 { try? await Task.sleep(for: .milliseconds(25)) }
    #expect(viewer.copperCycle?.level == 0 && viewer.selection == [first])
}

/// All three levels equal (a lone track): Tab ends on level 0 with the selection kept, no endless cycle.
@MainActor @Test func tabOnALoneTrackSettlesOnTheSelection() async throws {
    var folder: URL?
    defer { folder.map { try? FileManager.default.removeItem(at: $0) } }
    let viewer = try await copperViewer("|RECORD=Track|LAYER=TOP|X1=0mil|Y1=0mil|X2=100mil|Y2=0mil|WIDTH=10mil|\n", &folder)
    let track = ObjectRef.primitive(try #require(viewer.model).document, PrimitiveRef(.tracks, 0))
    viewer.selection = [track]
    viewer.cycleCopper(by: 1)
    for _ in 0..<400 where viewer.copperCycle?.level != 0 { try? await Task.sleep(for: .milliseconds(25)) }
    #expect(viewer.copperCycle?.level == 0 && viewer.selection == [track])
}
