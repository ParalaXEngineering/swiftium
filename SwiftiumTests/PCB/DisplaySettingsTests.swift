import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif
@testable import SwiftiumDerived
import SwiftiumModel
import SwiftiumRender
import Testing
import SwiftiumEditor
import SwiftiumEditorPCB
@testable import SwiftiumApp

@MainActor @Test(.isolatedSettings) func pcbNetNameSettingTurnsCanvasLabelsOff() async throws {
    let defaults = EditorSettings.store
    defaults.removeObject(forKey: DisplaySettings.netNamesKey)
    #expect(DisplaySettings.netNames)
    var board = Board()
    let top = PcbLayer(0x0100_0001), net = board.nets.append(Net(name: "GND"))
    for i: Int64 in 0..<5 {
        board.tracks.append(Track(header: .init(layer: top, net: net), startX: i*200_000, startY: 0,
                                  endX: (i+1)*200_000, endY: 0, width: 200_000))
    }
    let scene = PCBScene(board), controls = CanvasControls()
    controls.netLabelSource = (1, PCBPicker(scene: scene, board: board, index: SpatialIndex(board)))
    let canvas = BoardCanvasView(scene: scene, controls: controls, revision: 1)
    defer { canvas.stop() }
    canvas.frame.size = .init(width: 400, height: 300)
    #if os(macOS)
    canvas.layout()
    #else
    canvas.layoutSubviews()
    #endif
    if let build = controls.retainedBuild { _ = try? await build.task.value }
    for _ in 0..<100 { await Task.yield() }
    canvas.refreshNetLabels(); await canvas.netLabelBuild?.value
    #expect(canvas.netLabelOverlay?.objects.count == 1)
    let builds = canvas.netLabelBuildCount
    let queries = canvas.netLabelCandidateQueryCount, buffers = canvas.netLabelBufferBuildCount
    for _ in 0..<20 { canvas.move(0.001, 0.001); canvas.refreshNetLabels(); await canvas.netLabelBuild?.value }
    #expect(canvas.netLabelBuildCount > builds)
    #expect(canvas.netLabelCandidateQueryCount == queries && canvas.netLabelBufferBuildCount == buffers)
    let pannedBuilds = canvas.netLabelBuildCount
    canvas.refreshNetLabels(); await canvas.netLabelBuild?.value
    #expect(canvas.netLabelBuildCount == pannedBuilds)
    defaults.set(false, forKey: DisplaySettings.netNamesKey)
    controls.netNamesEnabled = DisplaySettings.netNames
    canvas.update(controls); canvas.refreshNetLabels(); await canvas.netLabelBuild?.value
    #expect(!DisplaySettings.netNames && canvas.netLabelOverlay == nil)
    defaults.set(true, forKey: DisplaySettings.netNamesKey)
    controls.netNamesEnabled = DisplaySettings.netNames
    canvas.update(controls); canvas.refreshNetLabels(); await canvas.netLabelBuild?.value
    #expect(canvas.netLabelOverlay?.objects.count == 1 && canvas.netLabelBuildCount == pannedBuilds+1)
    controls.zoom = 0.01; canvas.update(controls); canvas.refreshNetLabels(); await canvas.netLabelBuild?.value
    #expect(canvas.netLabelOverlay == nil)
    controls.zoom = 1; canvas.update(controls); canvas.refreshNetLabels()
    let pending = canvas.netLabelBuild
    defaults.set(false, forKey: DisplaySettings.netNamesKey)
    controls.netNamesEnabled = DisplaySettings.netNames
    canvas.update(controls); canvas.refreshNetLabels(); await pending?.value
    #expect(canvas.netLabelOverlay == nil)
}

@MainActor @Test func pcbNetNamePlacementUsesTheActualViewport() async throws {
    var board = Board()
    let top = PcbLayer(0x0100_0001), net = board.nets.append(Net(name: "GND"))
    board.tracks.append(Track(header: .init(layer: top, net: net), startX: 0, startY: 400_000,
                              endX: 300_000, endY: 400_000, width: 40_000))
    board.tracks.append(Track(header: .init(layer: top, net: net), startX: 300_000, startY: 400_000,
                              endX: 300_000, endY: 800_000, width: 40_000))
    let scene = PCBScene(board), controls = CanvasControls()
    controls.netNamesEnabled = true; controls.currentLayer = top
    controls.netLabelSource = (1, PCBPicker(scene: scene, board: board, index: SpatialIndex(board)))
    var view = PCBViewState(ticksPerPixel: 1_000)
    view.currentLayer = top
    controls.retainedCamera = (scene.document, view, controls.fit, controls.zoom, controls.focus)
    let canvas = BoardCanvasView(scene: scene, controls: controls, revision: 1)
    defer { canvas.stop() }
    canvas.frame.size = .init(width: 1_000, height: 1_000)
    #if os(macOS)
    canvas.layout()
    #else
    canvas.layoutSubviews()
    #endif
    try #require(canvas.viewportReady)
    let unit = canvas.world(.init(x: 1, y: 0)).x - canvas.world(.zero).x
    canvas.zoom(by: unit/1_000, at: .init(x: 500, y: 500))
    if let build = controls.retainedBuild { _ = try? await build.task.value }
    for _ in 0..<100 { await Task.yield() }
    canvas.refreshNetLabels(); await canvas.netLabelBuild?.value
    let labels = try #require(canvas.netLabelOverlay?.objects)
    #expect(labels.count == 1)
    let label = try #require(labels.first)
    #expect(label.identity == .pcb(.init(.tracks, 0)))
    let a = canvas.world(.zero), b = canvas.world(.init(x: 1_000, y: 1_000)), box = SceneHit.bounds(label.geometry)
    #expect(abs(a.x+500_000) < 0.01 && abs(a.y-500_000) < 0.01)
    #expect(box.minX >= a.x && box.maxX <= b.x && box.minY >= b.y && box.maxY <= a.y)
}

@MainActor @Test func pcbNetNamePanRevealsPreviouslyOffscreenTrack() async throws {
    var board = Board()
    let top = PcbLayer(0x0100_0001), net = board.nets.append(Net(name: "GND"))
    board.tracks.append(Track(header: .init(layer: top, net: net), startX: 550_000, startY: -100_000,
                              endX: 650_000, endY: -100_000, width: 40_000))
    let scene = PCBScene(board), controls = CanvasControls()
    controls.netNamesEnabled = true; controls.currentLayer = top
    controls.netLabelSource = (1, PCBPicker(scene: scene, board: board, index: SpatialIndex(board)))
    var view = PCBViewState(ticksPerPixel: 1_000)
    view.currentLayer = top
    controls.retainedCamera = (scene.document, view, controls.fit, controls.zoom, controls.focus)
    let canvas = BoardCanvasView(scene: scene, controls: controls, revision: 1)
    defer { canvas.stop() }
    canvas.frame.size = .init(width: 1_000, height: 1_000)
    #if os(macOS)
    canvas.layout()
    #else
    canvas.layoutSubviews()
    #endif
    try #require(canvas.viewportReady)
    let unit = canvas.world(.init(x: 1, y: 0)).x - canvas.world(.zero).x
    canvas.zoom(by: unit/1_000, at: .init(x: 500, y: 500))
    if let build = controls.retainedBuild { _ = try? await build.task.value }
    for _ in 0..<100 { await Task.yield() }
    canvas.refreshNetLabels(); await canvas.netLabelBuild?.value
    #expect(canvas.netLabelOverlay == nil)
    let queries = canvas.netLabelCandidateQueryCount
    // Pan 200 points: the track enters the view while still inside the original padded candidate bounds.
    canvas.move(-200, 0); canvas.refreshNetLabels(); await canvas.netLabelBuild?.value
    #expect(canvas.netLabelCandidateQueryCount == queries)
    #expect(canvas.netLabelOverlay?.objects.map(\.identity) == [.pcb(.init(.tracks, 0))])
    let builds = canvas.netLabelBuildCount
    canvas.refreshNetLabels(); await canvas.netLabelBuild?.value
    #expect(canvas.netLabelBuildCount == builds)
}

@MainActor @Test func rapidNetLabelPansPublishThenBuildTheLatestViewport() async throws {
    var board = Board()
    let top = PcbLayer(0x0100_0001), net = board.nets.append(Net(name: "GND"))
    board.tracks.append(Track(header: .init(layer: top, net: net), startX: -1_000_000, startY: 0,
                              endX: 1_000_000, endY: 0, width: 200_000))
    let scene = PCBScene(board), controls = CanvasControls()
    controls.netNamesEnabled = true; controls.currentLayer = top
    controls.netLabelSource = (1, PCBPicker(scene: scene, board: board, index: SpatialIndex(board)))
    let canvas = BoardCanvasView(scene: scene, controls: controls, revision: 1)
    defer { canvas.stop() }
    canvas.frame.size = .init(width: 400, height: 300)
    #if os(macOS)
    canvas.layout()
    #else
    canvas.layoutSubviews()
    #endif
    if let build = controls.retainedBuild { _ = try? await build.task.value }
    for _ in 0..<100 { await Task.yield() }
    await canvas.netLabelBuild?.value
    let published = canvas.netLabelPublicationCount
    canvas.move(1, 0); canvas.refreshNetLabels()
    let first = try #require(canvas.netLabelBuild)
    for _ in 0..<50 { canvas.move(1, 0); canvas.refreshNetLabels() }
    #expect(canvas.netLabelBuild == first && !first.isCancelled)
    await first.value
    #expect(canvas.netLabelPublicationCount > published)
    // Keep requesting new viewports without awaiting any individual derivation.
    let intermediate = canvas.netLabelPublicationCount
    for _ in 0..<100 {
        canvas.move(0.1, 0); canvas.refreshNetLabels()
        try await Task.sleep(for: .milliseconds(1))
    }
    #expect(canvas.netLabelPublicationCount > intermediate)
    for _ in 0..<500 where canvas.netLabelBuild != nil { try await Task.sleep(for: .milliseconds(1)) }
    let a = canvas.world(.zero), b = canvas.world(.init(x: 400, y: 300))
    #expect(canvas.netLabelPublishedBounds == SceneBounds(minX: min(a.x,b.x), minY: min(a.y,b.y), maxX: max(a.x,b.x), maxY: max(a.y,b.y)))
    #expect(canvas.netLabelBuild == nil)
}
