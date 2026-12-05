import CoreGraphics
import Metal
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import SwiftiumEditorSchematic
import SwiftiumEditorWorkspace
import SwiftiumSession
#if os(macOS)
import AppKit
#else
import SwiftUI
import UIKit
#endif
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumRender
import SwiftiumTestSupport
import Testing
@testable import SwiftiumApp

@MainActor private final class CanvasOverlayGate {
    private(set) var entered = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?
    func pause() async {
        entered = true
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
}
@MainActor private func canvasUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    try #require(condition())
}
@MainActor private func overlayScene(offset: Double = 0) -> PCBScene {
    let object = PCBSceneObject(identity: .pcb(.init(.tracks, 0)), layer: .pcb(.init(0x0100_0001)),
        geometry: .track(start: .init(x: offset, y: 0), end: .init(x: offset + 400_000, y: 400_000), width: 10_000))
    return PCBScene(objects: [object], semanticLayers: [object.layer], bounds: .init(minX: offset, minY: 0, maxX: offset + 400_000, maxY: 400_000), document: DocumentID())
}

@MainActor @Test(.timeLimit(.minutes(3))) func canvasGlyphReadinessTokensSurviveRemountAndRejectStopAndReplacementCallbacks() async throws {
    #if targetEnvironment(simulator)
    try Test.cancel("Simulator uses Core Graphics; native interactive Metal canvas lifecycle remains a separate check")
    #else
    try GPUCoverage.requireMetal(MetalPCBRenderer.isAvailable)
    let document = DocumentID()
    let objects = (0..<3).map { index in
        PCBSceneObject(identity: .schematic(SchematicNodeID(document, UInt32(index))!), layer: .schematic,
            geometry: .text(.init(anchor: .init(x: Double(index) * 10_000_000, y: 0), height: 1_000_000, strokeWidth: 0,
                rotation: 0, mirrored: false, kind: 1, font: "Arial", text: "B8", justification: 0)), color: .init(red: 0, green: 0, blue: 0))
    }
    let scene = PCBScene(objects: objects, semanticLayers: [.schematic], bounds: .init(minX: 0, minY: 0, maxX: 22_000_000, maxY: 1_000_000), document: document)
    let controls = CanvasControls(), old = BoardCanvasView(scene: scene, controls: controls, revision: 1)
    defer { old.stop() }
    try await canvasUntil { old.drawnRevision == 1 }
    let renderer = try #require(old.renderer)
    #expect(renderer.textPreparation == .interactive)
    func draw(_ x: Double) throws {
        let target = try renderer.makeTarget(width: 200, height: 150)
        let frame = try renderer.draw(to: target, view: .init(center: .init(x: x, y: 0), ticksPerPixel: 20_000))
        frame.commandBuffer.commit(); frame.commandBuffer.waitUntilCompleted()
    }
    let first = CanvasOverlayGate(); defer { first.release() }
    renderer.glyphPreparationCheckpoint = { await first.pause() }
    try draw(0); try await canvasUntil { first.entered }
    let remounted = BoardCanvasView(scene: scene, controls: controls, revision: 1)
    defer { remounted.stop() }
    #expect(remounted.renderer === renderer && renderer.textObserverCount == 2)
    old.stop()
    #expect(renderer.textObserverCount == 1)
    first.release(); try await canvasUntil { remounted.textReadyFrameRequests == 1 }
    #expect(old.textReadyFrameRequests == 0)
    try draw(0)
    #expect(renderer.lastVectorTexts == 1 && renderer.glyphWorkerStartCount == 1)
    let stopped = CanvasOverlayGate(); defer { stopped.release() }
    renderer.glyphPreparationCheckpoint = { await stopped.pause() }
    try draw(10_000_000); try await canvasUntil { stopped.entered }
    let beforeStop = remounted.textReadyFrameRequests
    remounted.stop(); stopped.release()
    try await canvasUntil { renderer.glyphCompletionCount == 2 }
    #expect(renderer.textObserverCount == 0 && remounted.textReadyFrameRequests == beforeStop)
    let replacement = BoardCanvasView(scene: scene, controls: controls, revision: 1)
    defer { replacement.stop() }
    let replacing = CanvasOverlayGate(); defer { replacing.release() }
    renderer.glyphPreparationCheckpoint = { await replacing.pause() }
    try draw(20_000_000); try await canvasUntil { replacing.entered }
    let next = overlayScene()
    controls.sceneRevision = 2; replacement.show(next, revision: 2)
    try await canvasUntil { replacement.drawnRevision == 2 }
    let beforeReplacement = replacement.textReadyFrameRequests
    replacing.release(); try await canvasUntil { renderer.glyphCompletionCount == 3 }
    #expect(renderer.textObserverCount == 0 && replacement.textReadyFrameRequests == beforeReplacement)
    #endif
}

/// Wiring only (the publication's rules are in SwiftiumEditorPCBTests): the view feeds it its scene revision, cancels it on `stop()`.
@MainActor @Test(.timeLimit(.minutes(3))) func canvasPublishesNetOverlayThroughThePublicationAndStopCancelsIt() async throws {
    #if !targetEnvironment(simulator)
    try GPUCoverage.requireMetal(MetalPCBRenderer.isAvailable)
    #endif
    let scene = overlayScene(), controls = CanvasControls(), canvas = BoardCanvasView(scene: scene, controls: controls, revision: 1)
    defer { canvas.stop() }
    try await canvasUntil { canvas.drawnRevision == 1 }
    let id = scene.objects[0].identity, red = SceneColor(red: 1, green: 0, blue: 0), dim = SIMD4<Float>(0, 0, 0, 0.4)
    controls.netColors = [id: red]; controls.netDim = dim; controls.netRevision += 1; canvas.update(controls)
    try await canvasUntil { canvas.netPublication.publicationCount == 1 }
    #expect(canvas.netOverlay?.objects.first?.color == red && canvas.netPublication.dim == dim)
    let gate = CanvasOverlayGate(); defer { gate.release() }
    canvas.netPublication.checkpoint = { await gate.pause() }
    controls.netColors = [id: SceneColor(red: 0, green: 0, blue: 1)]; controls.netRevision += 1; canvas.update(controls)
    try await canvasUntil { gate.entered }
    let stopped = try #require(canvas.netPublication.build)
    canvas.stop(); gate.release(); await stopped.value
    #expect(canvas.netOverlay?.objects.first?.color == red && canvas.netPublication.publicationCount == 1)
}

@MainActor @Test func twoDCanvasWaitsForLayoutThenFitsAndKeepsItsCameraAcrossRemount() {
    let scene = PCBScene(objects:[],layers:[],bounds:.init(minX:10_000_000,minY:20_000_000,maxX:50_000_000,maxY:60_000_000),document:DocumentID())
    let controls = CanvasControls()
    func layout(_ canvas: BoardCanvasView, _ size: CGSize) {
        canvas.frame.size = size
        #if os(macOS)
        canvas.layout()
        #else
        canvas.layoutSubviews()
        #endif
    }
    let original = BoardCanvasView(scene:scene,controls:controls)
    defer { original.stop() }
    original.update(controls)
    #expect(!original.viewportReady && controls.retainedCamera == nil)
    layout(original,.init(width:400,height:360))
    let fitted = original.camera.ticksPerPixel
    #expect(original.viewportReady && fitted > 1_000)
    controls.zoom *= 1.5
    original.update(controls)
    #expect(original.camera.ticksPerPixel == fitted/1.5)
    let saved = original.camera
    original.stop()
    let returned = BoardCanvasView(scene:scene,controls:controls)
    defer { returned.stop() }
    returned.update(controls)
    layout(returned,.init(width:400,height:360))
    #expect(returned.camera.center == saved.center && returned.camera.ticksPerPixel == saved.ticksPerPixel)
    controls.fit += 1; controls.zoom = 1
    returned.update(controls)
    #expect(returned.camera.ticksPerPixel == fitted)
}

/// A document tab's canvas mounted before its scene builds nothing, keeps the pending Fit for the real scene and takes no input;
/// the first scene, at the same revision, goes through on the same view.
@MainActor @Test func aCanvasMountedEmptyBuildsNothingThenFitsAndDrawsItsFirstScene() async throws {
    #if !targetEnvironment(simulator)
    try GPUCoverage.requireMetal(MetalPCBRenderer.isAvailable)
    #endif
    let controls = CanvasControls(), canvas = BoardCanvasView(scene: nil, controls: controls, revision: 0)
    defer { canvas.stop() }
    controls.onSelectAll = {}
    canvas.frame.size = .init(width: 400, height: 360)
    func taken() -> Bool {
        #if os(macOS)
        canvas.layout()
        return canvas.hitTest(.init(x: 10, y: 10)) === canvas
        #else
        canvas.layoutSubviews()
        return canvas.hitTest(.init(x: 10, y: 10), with: nil) === canvas && canvas.canPerformAction(#selector(UIResponder.selectAll(_:)), withSender: nil)
        #endif
    }
    #expect(!taken())
    canvas.update(controls)
    #expect(canvas.viewportReady && controls.retainedRenderer == nil && controls.retainedCamera == nil && controls.fitTicks == 0 && controls.drawnRevision == nil)
    let scene = overlayScene()
    canvas.show(scene, revision: 0); canvas.update(controls)
    #expect(controls.retainedRenderer?.revision == 0 && controls.fitTicks > 0 && canvas.camera.ticksPerPixel == controls.fitTicks && controls.retainedCamera?.document == scene.document)
    #expect(taken())
    try await canvasUntil { canvas.drawnRevision == 0 }
    #if targetEnvironment(simulator)
    try await canvasUntil { canvas.completedFrames > 0 }
    #else
    #expect(canvas.renderer != nil)
    #endif
}

#if os(iOS)
/// One canvas instance from an opening tab to its first scene; a later document, or no scene after one, mounts a new canvas.
@MainActor @Test func aDocumentCanvasKeepsOneCanvasFromOpenToItsFirstScene() async throws {
    let controls = CanvasControls()
    func document(_ scene: PCBScene?) -> DocumentCanvas { DocumentCanvas(scene: scene, revision: scene == nil ? 0 : 1, controls: controls, error: nil, progress: nil, opensEmpty: true) }
    func find(_ view: UIView) -> BoardCanvasView? { view as? BoardCanvasView ?? view.subviews.compactMap { find($0) }.first }
    let foreground = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive })
    let host = UIHostingController(rootView: document(nil)), window = UIWindow(windowScene: foreground)
    window.frame = .init(x: 0, y: 0, width: 400, height: 300); window.rootViewController = host; window.isHidden = false
    defer { window.isHidden = true }
    func canvas() -> BoardCanvasView? { window.layoutIfNeeded(); host.view.layoutIfNeeded(); return find(host.view) }
    try await canvasUntil { canvas() != nil }
    let opened = try #require(canvas())
    let scene = overlayScene()
    host.rootView = document(scene)
    try await canvasUntil { canvas().map { $0 === opened && $0.scene.document == scene.document } == true }
    let other = overlayScene(offset: 1_000)
    host.rootView = document(other)
    try await canvasUntil { canvas().map { $0 !== opened && $0.scene.document == other.document } == true }
    let shown = try #require(canvas())
    host.rootView = document(nil)
    try await canvasUntil { canvas().map { $0 !== shown && $0.renderer == nil && $0.scene.objects.isEmpty } == true }
}
#endif

@MainActor @Test(arguments: [false, true], [0, 1, 2]) func editGeometryRetainsNativeAndSchematicHandlePainterOrder(schematic: Bool, current: Int) async throws {
    #if !targetEnvironment(simulator)
    try GPUCoverage.requireMetal(MetalPCBRenderer.isAvailable)
    #endif
    let document = DocumentID(), layer: SceneLayer = schematic ? .schematic : .pcb(.init(0x0100_0001))
    let scene = PCBScene(objects: [], semanticLayers: [layer], bounds: .init(minX: -100_000, minY: -100_000, maxX: 100_000, maxY: 100_000), document: document)
    let controls = CanvasControls(), canvas = BoardCanvasView(scene: scene, controls: controls, revision: 0)
    defer { canvas.stop() }
    try await canvasUntil { canvas.drawnRevision == 0 }
    canvas.frame.size = .init(width: 100, height: 100)
    #if os(macOS)
    canvas.layout()
    #else
    canvas.layoutSubviews()
    #endif
    let identity = SceneIdentity.schematic(SchematicNodeID(document, 0)!)
    controls.selection = .init(identity: identity, handles: [.init(x: 0, y: 0), .init(x: 50_000, y: 0)], schematic: schematic)
    var view = PCBViewState(center: .init(x: 0, y: 0), ticksPerPixel: 2_000)
    view.currentLayer = current == 0 ? nil : PcbLayer(current == 1 ? 0x0100_0001 : 0x0100_0002)
    for mixed in [false, true] {
        controls.editOverlay = [.init(identity: identity, layer: layer, geometry: .pad(center: .init(x: 0, y: 0), size: .init(x: 160_000, y: 160_000), rotation: 0, shape: 2, cornerRadius: 0), color: .init(red: 1, green: 0, blue: 0))]
        if mixed {
            controls.editOverlay.append(.init(identity: identity, layer: .schematic, geometry: .pad(center: .init(x: 50_000, y: 0), size: .init(x: 30_000, y: 30_000), rotation: 0, shape: 2, cornerRadius: 0), color: .init(red: 0, green: 0, blue: 1)))
        }
        canvas.refreshSelection()
    #if targetEnvironment(simulator)
        let image = try CoreGraphicsPCBRenderer.image(scene: scene, view: view, width: 100, height: 100, dim: nil, overlay: nil, selectionScenes: canvas.selectionScenes)
        let read: (Int) throws -> [UInt8] = { x in
            var pixel = [UInt8](repeating: 0, count: 4)
            let context = try #require(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: .init(x: -CGFloat(x), y: -50, width: 100, height: 100))
            return pixel
        }
    #else
        let renderer = try #require(canvas.renderer)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 100, height: 100, mipmapped: false)
        descriptor.usage = [.renderTarget]; descriptor.storageMode = .shared
        let target = try #require(renderer.device.makeTexture(descriptor: descriptor))
        let frame = try renderer.draw(to: target, view: view, overlays: canvas.overlayBatches)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            frame.commandBuffer.addCompletedHandler { _ in continuation.resume() }
            frame.commandBuffer.commit()
        }
        try #require(frame.commandBuffer.status == .completed)
        let read: (Int) throws -> [UInt8] = { x in
            var pixel = [UInt8](repeating: 0, count: 4)
            target.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(x, 50, 1, 1), mipmapLevel: 0)
            pixel.swapAt(0, 2)
            return pixel
        }
    #endif
        let pixel = try read(50)
        if schematic { #expect(pixel[0] > 200 && pixel[1] < 40 && pixel[2] < 40) }
        else { #expect(pixel.prefix(3).allSatisfy { $0 < 40 }) }
        if mixed { let blue = try read(75); #expect(blue[2] > 200 && blue[0] < 40 && blue[1] < 40) }
    }
}

#if os(macOS)
/// Editor-ux I6: ⌥ pressed or released with the pointer at rest reads the pointer again through the current camera (the sheet's
/// live net highlight), also while a text field holds the keyboard.
@MainActor @Test func optionChangesReadThePointerWhereverTheKeyboardIs() throws {
    let mouse = NSEvent.mouseLocation,controls = CanvasControls()
    let window = NSWindow(contentRect:.init(x:mouse.x-200,y:mouse.y-150,width:400,height:300),styleMask:[.titled],backing:.buffered,defer:false)
    let field = NSTextField(frame:.init(x:0,y:0,width:100,height:20))
    let canvas = BoardCanvasView(scene:PCBScene(objects:[],layers:[],bounds:.init(minX:0,minY:0,maxX:100,maxY:100),document:DocumentID()),controls:controls)
    defer { canvas.stop() }
    canvas.frame = try #require(window.contentView).bounds
    window.contentView?.addSubview(field); #expect(window.makeFirstResponder(field))
    window.contentView?.addSubview(canvas); canvas.layout()
    #expect(window.firstResponder !== canvas)
    var read: [ScenePoint?] = []
    controls.cursor = .init(x:3,y:4); controls.onHover = { read.append($0) }
    canvas.zoom(by:2,at:.zero) // the camera moves after the pointer's last move (Fit, Zoom to Selection, a pan)
    let pointer = canvas.convert(window.mouseLocationOutsideOfEventStream,from:nil)
    try #require(canvas.bounds.contains(pointer))
    for flags in [NSEvent.ModifierFlags.option,[]] {
        NSApp.sendEvent(try #require(NSEvent.keyEvent(with:.flagsChanged,location:.zero,modifierFlags:flags,timestamp:0,windowNumber:window.windowNumber,
                                                      context:nil,characters:"",charactersIgnoringModifiers:"",isARepeat:false,keyCode:58)))
    }
    #expect(read == [canvas.world(pointer),canvas.world(pointer)])
}

/// Editor-ux I6: a canvas shown takes the keyboard from the navigator's list (⌘A reaches the editor), never from a text field;
/// a click on the shown document's row (the list takes the keyboard, the canvas stays) asks for it back.
@MainActor @Test func aShownCanvasTakesTheKeyboardFromAListNotAField() {
    let window = NSWindow(contentRect:.init(x:0,y:0,width:400,height:300),styleMask:[.titled],backing:.buffered,defer:true)
    let list = NSTableView(frame:.init(x:0,y:0,width:100,height:100)),field = NSTextField(frame:.init(x:0,y:200,width:100,height:20))
    window.contentView?.addSubview(list); window.contentView?.addSubview(field)
    func canvas(_ controls: CanvasControls = CanvasControls()) -> BoardCanvasView { BoardCanvasView(scene:PCBScene(objects:[],layers:[],bounds:.init(minX:0,minY:0,maxX:100,maxY:100),document:DocumentID()),controls:controls) }
    #expect(window.makeFirstResponder(list))
    let controls = CanvasControls(), shown = canvas(controls); defer { shown.stop() }
    window.contentView?.addSubview(shown)
    #expect(window.firstResponder === shown)
    var selectedAll = 0; controls.onSelectAll = { selectedAll += 1 }
    #expect(window.makeFirstResponder(list))
    controls.keyboardRequest += 1; shown.update(controls)
    #expect(window.firstResponder?.tryToPerform(#selector(NSResponder.selectAll(_:)),with:nil) == true && selectedAll == 1)
    #expect(window.makeFirstResponder(field))
    let other = canvas(); defer { other.stop() }
    window.contentView?.addSubview(other)
    #expect(window.firstResponder !== other)
}
@MainActor @Test func partPreviewPreservesResultListFirstResponderWhenRecreated() {
    let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
    final class Results: NSTableView { override var acceptsFirstResponder: Bool { true } }
    final class Rows: NSObject, NSTableViewDataSource {
        func numberOfRows(in tableView: NSTableView) -> Int { 1 }
        func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? { "Chosen symbol" }
    }
    let rows = Rows()
    let results = Results(frame: .init(x: 0, y: 0, width: 200, height: 400))
    results.addTableColumn(NSTableColumn(identifier: .init("symbol")))
    results.dataSource = rows; results.reloadData()
    window.contentView?.addSubview(results)
    window.isReleasedWhenClosed = false; window.orderFrontRegardless()
    defer { withExtendedLifetime(rows) {}; window.close() }
    #expect(window.makeFirstResponder(results))
    #expect(window.firstResponder === results)
    let controls = CanvasControls()
    controls.automaticallyFocusesKeyboard = false
    let scene = PCBScene(objects: [], layers: [], bounds: .init(minX: 0, minY: 0, maxX: 100, maxY: 100), document: DocumentID())
    let first = BoardCanvasView(scene: scene, controls: controls)
    window.contentView?.addSubview(first)
    #expect(window.firstResponder === results)
    first.stop(); first.removeFromSuperview()
    let replacement = BoardCanvasView(scene: scene, controls: controls)
    defer { replacement.stop() }
    window.contentView?.addSubview(replacement)
    #expect(window.firstResponder === results)
}
#endif

/// A tab's first canvas builds its renderer off the main actor (showing it costs the main actor almost nothing; the layer shows
/// the background meanwhile) and installs it when done; a canvas shown again (tab switch, 2D after 3D) installs the tab's
/// renderer of the same scene revision at once; a newer revision builds and keeps its own. Prints the main-actor times
/// (simulator: the Metal build fails and Core Graphics draws).
@MainActor @Test func aCanvasBuildsOffTheMainActorAndIsReusedWhenShownAgain() async throws {
    let scene = PCBScene(Board.synthetic(SyntheticScale(primitives: 20_000, pourPoints: 3_200)))
    let controls = CanvasControls(), clock = ContinuousClock()
    var first: BoardCanvasView?, again: BoardCanvasView?
    let shown = clock.measure { first = BoardCanvasView(scene: scene, controls: controls, revision: 1) }
    #expect(first?.renderer == nil)
    let build = try #require(controls.retainedBuild)
    // Only an unavailable backend skips: no GPU, or the simulator, which cannot compile the Darken pipeline (Core Graphics draws).
    #if targetEnvironment(simulator)
    await #expect(throws: (any Error).self) { try await build.task.value }
    first?.stop()
    #else
    guard MetalPCBRenderer.isAvailable else { first?.stop(); return }
    let firstStage = build.stages.first, renderer = try await build.task.value
    // A staged open (copper first): its stages draw before the whole board, which the tab retains.
    if let stage = firstStage { #expect(try await stage.value.pendingGroups > 0 && renderer.pendingGroups == 0) }
    for _ in 0..<100 where first?.renderer !== renderer { await Task.yield() }
    #expect(first?.renderer === renderer && build.renderer === renderer && !renderer.builtOnMainThread)
    let reused = clock.measure { again = BoardCanvasView(scene: scene, controls: controls, revision: 1) }
    first?.stop(); again?.stop()
    print("Canvas of \(scene.objects.count) objects: main actor \(shown) first shown, \(reused) shown again")
    #expect(again?.renderer === renderer && shown < .milliseconds(16))
    do {
        let newer = BoardCanvasView(scene: scene, controls: controls, revision: 2)
        newer.stop()
        #expect(newer.renderer == nil && controls.retainedRenderer?.build !== build)
    }
    // Dropping a build (tab closed, newer revision) cancels it.
    var dropped: RendererBuild? = RendererBuild(scene: scene)
    let task = try #require(dropped?.task)
    dropped = nil
    #expect(task.isCancelled)
    #endif
}

@MainActor @Test func libraryGridSubcellPansReuseTintAndDecorationBuilds() async throws {
    #if !targetEnvironment(simulator)
    try GPUCoverage.requireMetal(MetalPCBRenderer.isAvailable)
    #endif
    let document = DocumentID(),identity = SceneIdentity.pcb(.init(.tracks,0))
    let object = PCBSceneObject(identity:identity,layer:.pcb(PcbLayer(0x01000001)),geometry:.track(start:.init(x:0,y:0),end:.init(x:400_000,y:400_000),width:10_000),color:.init(red:1,green:0,blue:0))
    let scene = PCBScene(objects:[object],semanticLayers:[.pcb(PcbLayer(0x01000001))],bounds:.init(minX:0,minY:0,maxX:400_000,maxY:400_000),document:document)
    let controls = CanvasControls(); controls.grid = 100_000
    controls.selection = .init(identity:identity,shapes:[object])
    let canvas = BoardCanvasView(scene:scene,controls:controls,revision:0)
    defer { canvas.stop() }
    try await canvasUntil { canvas.drawnRevision == 0 }
    canvas.frame.size = .init(width:400,height:360)
    #if os(macOS)
    canvas.layout()
    #else
    canvas.layoutSubviews()
    #endif
    canvas.refreshSelection()
    let tint = canvas.selectionTintBuildCount,decorations = canvas.selectionDecorationBuildCount,grid = canvas.gridBuildCount
    for _ in 0..<20 { canvas.move(0.001,0.001); canvas.refreshSelection() }
    #expect(canvas.selectionTintBuildCount == tint && canvas.selectionDecorationBuildCount == decorations && canvas.gridBuildCount == grid)
    for _ in 0..<20 { controls.editOverlay = [object]; canvas.refreshSelection() }
    #expect(canvas.selectionTintBuildCount == tint && canvas.gridBuildCount == grid && canvas.selectionDecorationBuildCount == decorations+20)
    canvas.move(100,0); canvas.refreshSelection()
    #expect(canvas.selectionTintBuildCount == tint && canvas.gridBuildCount == grid+1 && canvas.selectionDecorationBuildCount == decorations+20)
    let edits = canvas.editGeometryBuildCount, beforeZoom = canvas.selectionDecorationBuildCount
    for _ in 0..<10 { canvas.zoom(by: 1.02, at: .zero); canvas.refreshSelection() }
    #expect(canvas.editGeometryBuildCount == edits && canvas.selectionTintBuildCount == tint && canvas.selectionDecorationBuildCount == beforeZoom + 10)
    controls.editOverlay = [object, object]; canvas.refreshSelection(); canvas.refreshSelection()
    #expect(canvas.editGeometryBuildCount == edits + 1 && canvas.editShown.count == 2)
    // drc-view U2: the live markers' bubbles are clustered once per view or marker change, never on a refresh without one.
    controls.liveMarkers = (0..<100).map { ViolationMarker(location: .init(x: Double($0) * 1_000, y: 0)) }; canvas.refreshSelection()
    let live = canvas.liveGuideBuildCount
    for _ in 0..<10 { canvas.refreshSelection() }
    #expect(canvas.liveGuideBuildCount == live)
    for _ in 0..<3 { canvas.zoom(by: 1.02, at: .zero); canvas.refreshSelection() }
    canvas.move(10, 0); canvas.refreshSelection()
    controls.liveMarkers.append(ViolationMarker(location: .init(x: 0, y: 0))); canvas.refreshSelection(); canvas.refreshSelection()
    #expect(canvas.liveGuideBuildCount == live + 5)
}

/// Editor-ux F7: a newer revision of the shown scene (an edit, such as a moved pin) replaces it in the same canvas once its
/// renderer is built; until then the canvas keeps drawing the scene and renderer it has, never the bare background.
@MainActor @Test func aNewerRevisionKeepsTheShownSceneUntilItsRendererIsBuilt() async throws {
    let first = PCBScene(Board.synthetic(SyntheticScale(primitives: 200, pourPoints: 3_200)))
    var second = first; second.objects.removeLast()
    let controls = CanvasControls()
    let canvas = BoardCanvasView(scene: first, controls: controls, revision: 1)
    defer { canvas.stop() }
    canvas.frame.size = .init(width: 400, height: 300)
    #if os(macOS)
    canvas.layout()
    #else
    canvas.layoutSubviews()
    #endif
    canvas.update(controls)
    #expect(canvas.viewportReady)
    let build = try #require(controls.retainedBuild)
    #if targetEnvironment(simulator)
    // The Metal build fails and Core Graphics draws: its image stays shown until the new scene's is drawn.
    _ = try? await build.task.value
    for _ in 0..<2000 where canvas.completedFrames == 0 { try await Task.sleep(for: .milliseconds(5)) }
    let image = try #require(canvas.fallback.contents)
    let drawn = canvas.completedFrames
    canvas.show(second, revision: 2)
    #expect(canvas.fallback.contents.map { ($0 as AnyObject) === (image as AnyObject) } == true)
    for _ in 0..<2000 where canvas.completedFrames == drawn { try await Task.sleep(for: .milliseconds(5)) }
    #expect(canvas.scene.objects.count == second.objects.count && canvas.completedFrames > drawn)
    #expect(canvas.fallback.contents.map { ($0 as AnyObject) !== (image as AnyObject) } == true)
    #else
    guard MetalPCBRenderer.isAvailable else { return }
    let shown = try await build.task.value
    for _ in 0..<100 where canvas.renderer !== shown { await Task.yield() }
    #expect(canvas.renderer === shown)
    // A frame is drawn before the edit; the replacement build then runs while that renderer stays installed.
    for _ in 0..<2000 where canvas.completedFrames == 0 { try await Task.sleep(for: .milliseconds(5)) }
    #expect(canvas.completedFrames > 0)
    canvas.show(second, revision: 2)
    #expect(canvas.renderer === shown && canvas.scene.objects.count == first.objects.count)
    let next = try #require(controls.retainedBuild)
    #expect(next !== build)
    let built = try await next.task.value
    for _ in 0..<100 where canvas.renderer !== built { await Task.yield() }
    #expect(canvas.renderer === built && canvas.scene.objects.count == second.objects.count)
    // The same revision again (another SwiftUI update) changes nothing.
    canvas.show(second, revision: 2)
    #expect(canvas.renderer === built && controls.retainedRenderer?.build === next)
    // A newer revision whose build fails keeps the drawn renderer and shows the failure until a later build installs.
    struct Failed: Error {}
    let failing = RendererBuild(task: Task { throw Failed() })
    controls.retainedRenderer = (3, failing)
    canvas.show(first, revision: 3)
    for _ in 0..<100 where canvas.buildError == nil { await Task.yield() }
    #expect(canvas.renderer === built && canvas.buildError != nil && controls.error == canvas.buildError)
    // Frames of the older renderer neither clear it nor leave a GPU frame error over it.
    controls.error = "GPU frame failed."
    let framed = canvas.completedFrames
    canvas.update(controls)
    for _ in 0..<2000 where canvas.completedFrames == framed { try await Task.sleep(for: .milliseconds(5)) }
    #expect(canvas.completedFrames > framed && controls.error == canvas.buildError)
    canvas.show(first, revision: 4)
    let recovered = try await #require(controls.retainedBuild).task.value
    for _ in 0..<100 where canvas.renderer !== recovered { await Task.yield() }
    #expect(canvas.renderer === recovered && canvas.buildError == nil && controls.error == nil)
    #endif
}

/// A canvas kept across items (`DocumentCanvas.keepsCanvas`, the template pages' preview): another document's scene replaces the
/// drawn one in the same canvas once its renderer is built (never an empty frame), and the camera then frames that scene.
@MainActor @Test func anotherDocumentKeepsTheShownSceneUntilItsRendererIsBuiltThenFitsIt() async throws {
    let first = PCBScene(Board.synthetic(SyntheticScale(primitives: 200, pourPoints: 3_200)))
    let layer = PcbLayer(0x01000001), far = 500_000_000.0
    let track = PCBSceneObject(identity: .pcb(.init(.tracks, 0)), layer: .pcb(layer), geometry: .track(start: .init(x: far, y: far), end: .init(x: far + 400_000, y: far + 400_000), width: 10_000),
                               color: .init(red: 1, green: 0, blue: 0))
    let second = PCBScene(objects: [track], semanticLayers: [.pcb(layer)], bounds: .init(minX: far, minY: far, maxX: far + 400_000, maxY: far + 400_000), document: DocumentID())
    let controls = CanvasControls()
    let canvas = BoardCanvasView(scene: first, controls: controls, revision: 1)
    defer { canvas.stop() }
    canvas.frame.size = .init(width: 400, height: 300)
    #if os(macOS)
    canvas.layout()
    #else
    canvas.layoutSubviews()
    #endif
    canvas.update(controls)
    let build = try #require(controls.retainedBuild)
    #if targetEnvironment(simulator)
    // Core Graphics keeps the last image until the new scene's is drawn; the scene is replaced at once.
    _ = try? await build.task.value
    for _ in 0..<2000 where canvas.completedFrames == 0 { try await Task.sleep(for: .milliseconds(5)) }
    canvas.show(second, revision: 2)
    #else
    guard MetalPCBRenderer.isAvailable else { return }
    let shown = try await build.task.value
    for _ in 0..<100 where canvas.renderer !== shown { await Task.yield() }
    let before = canvas.camera
    canvas.show(second, revision: 2)
    canvas.update(controls)
    // Until the new renderer is built: the old scene, renderer and camera.
    #expect(canvas.renderer === shown && canvas.scene.document == first.document)
    #expect(canvas.camera.center == before.center && canvas.camera.ticksPerPixel == before.ticksPerPixel)
    let built = try await #require(controls.retainedBuild).task.value
    for _ in 0..<100 where canvas.renderer !== built { await Task.yield() }
    #expect(canvas.renderer === built)
    #endif
    #expect(canvas.scene.document == second.document)
    let center = canvas.camera.center
    #expect((far...far + 400_000).contains(center.x) && (far...far + 400_000).contains(center.y))
}

/// Editor-ux G4: the edit overlay drawn waits for the scene of the editor's newest revision (the one hiding the moved original, or
/// having it moved), and so does the selection (Esc restoring the original's tint at its old place): the original and its preview
/// never show together, nor neither. A build that fails keeps the older scene drawn, so the overlays stay those of that scene.
@MainActor @Test func theEditOverlayWaitsForItsScene() async throws {
    // Core Graphics on the simulator draws a newer scene at once: nothing to wait for.
    #if !targetEnvironment(simulator)
    guard MetalPCBRenderer.isAvailable else { return }
    let first = PCBScene(Board.synthetic(SyntheticScale(primitives: 200, pourPoints: 3_200)))
    let object = try #require(first.objects.first)
    let controls = CanvasControls()
    let canvas = BoardCanvasView(scene: first, controls: controls, revision: 1)
    defer { canvas.stop() }
    let built = try await #require(controls.retainedBuild).task.value
    for _ in 0..<100 where canvas.renderer !== built { await Task.yield() }
    controls.editOverlay = [object]; canvas.refreshSelection()
    #expect(canvas.editShown.count == 1)
    // The next scene's renderer is still being built: the overlay drawn stays the one of the scene drawn.
    let (gate, open) = AsyncStream<Void>.makeStream()
    let delayed = RendererBuild(task: Task.detached { for await _ in gate {}; return try MetalPCBRenderer(scene: first) })
    controls.retainedRenderer = (2, delayed); controls.sceneRevision = 2
    canvas.show(first, revision: 2); controls.editOverlay = [object, object]; controls.selection = SelectionOverlay(identity: object.identity, shapes: [object])
    canvas.refreshSelection()
    #expect(canvas.editShown.count == 1 && canvas.selectionShown == nil && canvas.renderer === built)
    open.finish()
    let next = try await delayed.task.value
    for _ in 0..<100 where canvas.renderer !== next { await Task.yield() }
    canvas.refreshSelection()
    #expect(canvas.renderer === next && canvas.editShown.count == 2 && canvas.selectionShown?.shapes.count == 1)
    // A failed build shows its error; the older scene stays drawn, and with it its overlays.
    struct Failed: Error {}
    controls.retainedRenderer = (3, RendererBuild(task: Task { throw Failed() })); controls.sceneRevision = 3
    canvas.show(first, revision: 3); controls.editOverlay = []; controls.selection = nil
    for _ in 0..<100 where canvas.buildError == nil { await Task.yield() }
    canvas.refreshSelection()
    #expect(canvas.buildError != nil && canvas.renderer === next && canvas.editShown.count == 2 && canvas.selectionShown != nil)
    // The next scene that installs brings them up to date.
    controls.retainedRenderer = nil; controls.sceneRevision = 4; canvas.show(first, revision: 4)
    let last = try await #require(controls.retainedBuild).task.value
    for _ in 0..<100 where canvas.renderer !== last { await Task.yield() }
    canvas.refreshSelection()
    #expect(canvas.buildError == nil && canvas.editShown.isEmpty && canvas.selectionShown == nil)
    #endif
}

@MainActor @Test func ownerRectangleUsesScreenDirectionAndCancelsWithoutSelecting() {
    let scene = PCBScene(objects: [], layers: [], bounds: .init(minX: 0, minY: 0, maxX: 100, maxY: 100), document: DocumentID())
    let controls = CanvasControls(), canvas = BoardCanvasView(scene: scene, controls: controls)
    defer { canvas.stop() }
    canvas.frame.size = .init(width: 400, height: 400)
    #if os(macOS)
    canvas.layout()
    #else
    canvas.layoutSubviews()
    #endif
    var results: [(SceneBounds, Bool, Bool)] = []
    controls.onRectangleBegin = { _, _ in true }
    controls.onRectangle = { results.append(($0, $1, $2)) }
    let center = canvas.camera.center
    #if os(macOS)
    canvas.pointerDown(.init(x: 20, y: 30), allowEditing: false, extending: true)
    canvas.pointerDragged(.init(x: 160, y: 180), delta: .init(x: 140, y: 150))
    canvas.pointerUp(.init(x: 160, y: 180), extend: true)
    #else
    // One-finger empty drag remains a pan; only the long-press adapter calls beginRectangle.
    canvas.pointerDown(.init(x: 20, y: 30), allowEditing: false)
    canvas.pointerDragged(.init(x: 160, y: 180), delta: .init(x: 140, y: 150))
    canvas.pointerUp(.init(x: 160, y: 180))
    #expect(results.isEmpty && canvas.camera.center != center)
    #expect(canvas.beginRectangle(.init(x: 20, y: 30), extending: true))
    canvas.endRectangle(.init(x: 160, y: 180))
    #endif
    #expect(results.count == 1 && results[0].1 && results[0].2)
    #if os(macOS)
    #expect(canvas.camera.center == center)
    #endif
    #expect(canvas.beginRectangle(.init(x: 200, y: 200), extending: false))
    canvas.updateRectangle(.init(x: 10, y: 100))
    #expect(!canvas.rectangleEnclosing)
    canvas.endRectangle(.init(x: 10, y: 100))
    #expect(results.count == 2 && !results[1].1 && !results[1].2)
    #expect(canvas.beginRectangle(.init(x: 20, y: 20), extending: false))
    canvas.updateRectangle(.init(x: 100, y: 100)); canvas.cancelRectangle()
    canvas.endRectangle(.init(x: 100, y: 100))
    #expect(results.count == 2 && canvas.rectangleBounds == nil)
    #expect(canvas.beginRectangle(.init(x: 20, y: 20), extending: false))
    canvas.zoom(by: 1.1, at: .init(x: 100, y: 100)); canvas.endRectangle(.init(x: 100, y: 100))
    #expect(results.count == 2)
    let beforeScroll = canvas.camera
    canvas.scroll(by: .init(x: 10, y: 15))
    #expect(canvas.camera.center != beforeScroll.center && canvas.camera.ticksPerPixel == beforeScroll.ticksPerPixel)
    let pointer = CGPoint(x: 80, y: 90), beforeZoom = canvas.world(pointer), scale = canvas.camera.ticksPerPixel
    canvas.scroll(by: .init(x: 0, y: 1), zooming: true, precise: false, at: pointer)
    #expect(canvas.camera.ticksPerPixel < scale)
    #expect(abs(canvas.world(pointer).x - beforeZoom.x) < 0.01 && abs(canvas.world(pointer).y - beforeZoom.y) < 0.01)
    let lineStart = canvas.camera.center
    canvas.scroll(by: .init(x: 1, y: 1), precise: false)
    let line = canvas.camera.center, preciseStart = line
    canvas.scroll(by: .init(x: 1, y: 1), precise: true)
    #expect(abs((line.x - lineStart.x) - 12 * (canvas.camera.center.x - preciseStart.x)) < 0.01)
}

#if os(macOS)
/// I5: the click that returns the app works fully, and a right press takes the keyboard (not from a text field).
@MainActor @Test func firstClickAfterAnAppSwitchWorksAndARightPressTakesTheKeyboard() throws {
    let canvas = BoardCanvasView(scene: PCBScene(objects: [], layers: [], bounds: .init(minX: 0, minY: 0, maxX: 1, maxY: 1), document: DocumentID()), controls: CanvasControls())
    let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
    window.contentView?.addSubview(canvas); defer { canvas.stop() }
    #expect(canvas.acceptsFirstMouse(for: nil))
    let field = NSTextField(); window.contentView?.addSubview(field); window.makeFirstResponder(field)
    let press = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    canvas.rightMouseDown(with: press)
    #expect(window.firstResponder !== canvas)
    window.makeFirstResponder(window)
    canvas.rightMouseDown(with: press)
    #expect(window.firstResponder === canvas)
}
@MainActor @Test func rightLeftChordZoomsWithoutEditingOrOpeningAMenu() throws {
    let controls = CanvasControls()
    let scene = PCBScene(objects: [], layers: [], bounds: .init(minX: 0, minY: 0, maxX: 1_000_000, maxY: 1_000_000), document: DocumentID())
    let canvas = BoardCanvasView(scene: scene, controls: controls)
    let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
    canvas.frame = .init(x: 0, y: 0, width: 400, height: 300)
    window.contentView?.addSubview(canvas); canvas.layout()
    defer { canvas.stop() }
    var menus = 0, picks = 0, edits = 0, rectangles = 0, keys = 0
    controls.onRightClick = { menus += 1 }
    controls.onPick = { _, _, _ in picks += 1; return [] }
    controls.onEditBegin = { _, _, _ in edits += 1; return false }
    controls.onRectangleBegin = { _, _ in rectangles += 1; return true }
    canvas.onKey = { _, _ in keys += 1; return false }
    func event(_ type: NSEvent.EventType, _ point: CGPoint, delta: CGPoint = .zero) throws -> NSEvent {
        let event = try #require(NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil), modifierFlags: [], timestamp: 0,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        guard delta != .zero else { return event }
        let cg = try #require(event.cgEvent)
        cg.setDoubleValueField(.mouseEventDeltaX, value: delta.x)
        cg.setDoubleValueField(.mouseEventDeltaY, value: delta.y)
        return try #require(NSEvent(cgEvent: cg))
    }
    let anchor = CGPoint(x: 120, y: 180), up = CGPoint(x: 140, y: 130)
    canvas.rightMouseDown(with: try event(.rightMouseDown, anchor))
    canvas.mouseDown(with: try event(.leftMouseDown, anchor))
    let world = canvas.world(anchor), scale = canvas.camera.ticksPerPixel
    canvas.mouseDragged(with: try event(.leftMouseDragged, up))
    #expect(canvas.camera.ticksPerPixel < scale)
    #expect(abs(canvas.world(anchor).x-world.x) < 0.001 && abs(canvas.world(anchor).y-world.y) < 0.001)
    // Both AppKit drag routes share the chord, including downward motion and horizontal-only motion.
    canvas.rightMouseDragged(with: try event(.rightMouseDragged, anchor))
    #expect(abs(canvas.camera.ticksPerPixel-scale) < 0.001)
    canvas.rightMouseDragged(with: try event(.rightMouseDragged, .init(x: 150, y: 180)))
    #expect(abs(canvas.camera.ticksPerPixel-scale) < 0.001)
    canvas.mouseUp(with: try event(.leftMouseUp, anchor))
    #expect(menus == 0 && picks == 0 && edits == 0 && rectangles == 0 && keys == 0)
    let beforePan = canvas.camera
    canvas.rightMouseDragged(with: try event(.rightMouseDragged, .init(x: 160, y: 180), delta: .init(x: 10, y: 0)))
    #expect(canvas.camera.center != beforePan.center && canvas.camera.ticksPerPixel == beforePan.ticksPerPixel)
    canvas.rightMouseUp(with: try event(.rightMouseUp, anchor))
    #expect(menus == 0)
    // Right-first release swallows the remaining left drag/up too.
    canvas.rightMouseDown(with: try event(.rightMouseDown, anchor))
    canvas.mouseDown(with: try event(.leftMouseDown, anchor))
    canvas.rightMouseUp(with: try event(.rightMouseUp, anchor))
    let ended = canvas.camera
    canvas.mouseDragged(with: try event(.leftMouseDragged, up))
    canvas.mouseUp(with: try event(.leftMouseUp, up))
    #expect(canvas.camera.center == ended.center && canvas.camera.ticksPerPixel == ended.ticksPerPixel)
    #expect(menus == 0 && picks == 0 && edits == 0 && rectangles == 0 && keys == 0)
    canvas.rightMouseDown(with: try event(.rightMouseDown, anchor))
    canvas.rightMouseUp(with: try event(.rightMouseUp, anchor))
    #expect(menus == 1)
    canvas.mouseDown(with: try event(.leftMouseDown, anchor))
    canvas.mouseUp(with: try event(.leftMouseUp, anchor))
    #expect(picks == 1 && edits == 1 && rectangles == 1 && keys == 1)
}
#endif

#if DEBUG
/// Editor rule (render report 6, `canvas-hide-drag`): a drag start (the hide mask and the edit overlay) and Escape change only
/// the overlay batches and the hide mask: no renderer is built for the scene or for any overlay, on a footprint and on a sheet.
/// The counts of both drags, merged by maximum, are checked against `tools/perf-baseline.json`.
@MainActor @Test func canvasHideDragBuildsNoRenderer() async throws {
    try GPUCoverage.requireMetal(MetalPCBRenderer.isAvailable)
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: folder) }
    var counts: [String: Int] = [:], elapsed = Duration.zero
    let clock = ContinuousClock()
    func collect(_ document: DocumentID) {
        for (name, count) in Perf.counts().merging(PerfBaseline.work(document)) { a, _ in a } { counts[name] = max(counts[name] ?? 0, count) }
    }
    // Footprint: a pad dragged, then Escape.
    let pcb = folder.appending(path: "Generated.PcbLib"); try LibraryFixture.pcb(stackPads: true).write(to: pcb)
    let project = try await ProjectSession.open(document: pcb)
    let tab = try #require(project.references.first.flatMap { DocumentTab(project: project.url, reference: $0) })
    let editor = LibraryViewer(tab: tab, pickedURL: pcb, store: DocumentStore(), scopes: SecurityScopes())
    await editor.waitUntilLoaded()
    try await canvasUntil { (editor.scene != nil && !editor.isSceneLoading) || editor.error != nil }
    await project.close()
    let board = try #require(editor.item?.board), pad = try #require(board.pads.ids.first { _ in true }), at = try #require(board.pads[pad])
    let canvas = BoardCanvasView(scene: try #require(editor.scene), controls: editor.controls, revision: editor.revision)
    defer { canvas.stop() }
    try await canvasUntil { canvas.drawnRevision == editor.revision }
    let build = editor.controls.retainedRenderer?.build, renderer = canvas.renderer
    editor.select(.pad(pad))
    WorkCount.track(board.document); defer { WorkCount.untrack(board.document) }
    Perf.resetCounts()
    var mark = clock.now
    #expect(editor.beginGesture(.init(x: Double(at.x), y: Double(at.y)), tolerance: 40_000))
    editor.updateGesture(.init(x: Double(at.x) + 500_000, y: Double(at.y)))
    canvas.refreshSelection()
    #expect(!editor.hidden.isEmpty && canvas.hiddenShown == editor.controls.hidden && !canvas.editShown.isEmpty && (canvas.renderer?.hidden ?? canvas.hiddenShown) == canvas.hiddenShown)
    // ponytail: the simulator fallback has no Metal renderer (`renderer` stays nil); it draws the scene filtered by `hiddenShown`, asserted above.
    editor.cancelGesture()
    canvas.refreshSelection()
    #expect(editor.hidden.isEmpty && canvas.hiddenShown.isEmpty && canvas.editShown.isEmpty && canvas.renderer?.hidden ?? [] == [])
    elapsed += clock.now - mark
    #expect(editor.controls.retainedRenderer?.build === build && canvas.renderer === renderer && editor.revision == canvas.drawnRevision)
    collect(board.document)
    // Sheet: a part dragged by its pin, then Escape.
    let sch = folder.appending(path: "A.SchDoc")
    try binarySchematic("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0\n|RECORD=31|SNAPGRIDSIZE=1|VISIBLEGRIDSIZE=1\n|RECORD=1|UNIQUEID=AAAAAAAA\n|RECORD=34|OWNERINDEX=1|TEXT=R1\n"
        + "|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1\n|RECORD=27|LOCATIONCOUNT=2|X1=10|Y1=0|X2=30|Y2=0\n").write(to: sch)
    let model = BoardViewModel()
    await model.openDocument(sch)
    let viewer = try #require(model.selectedTab.flatMap { model.viewers[$0] })
    try await canvasUntil { viewer.document != nil && viewer.scene != nil }
    let sheet = try #require(viewer.document).document
    let sheetCanvas = BoardCanvasView(scene: try #require(viewer.scene), controls: viewer.controls, revision: viewer.revision)
    defer { sheetCanvas.stop() }
    try await canvasUntil { sheetCanvas.drawnRevision == viewer.revision }
    // No window, so no frame reports the revision drawn (`controls.drawnRevision` stays -1); gestures need `isCurrent` (as SheetEditingTests).
    viewer.controls.drawnRevision = nil
    let sheetBuild = viewer.controls.retainedRenderer?.build, sheetRenderer = sheetCanvas.renderer
    WorkCount.track(sheet); defer { WorkCount.untrack(sheet) }
    Perf.resetCounts()
    mark = clock.now
    #expect(viewer.beginGesture(.init(x: 500_000, y: 0), tolerance: 40_000)) // the part's pin, as in SheetEditingTests
    viewer.updateGesture(.init(x: 500_000, y: 1_000_000)); await viewer.previewed()
    sheetCanvas.refreshSelection()
    #expect(!viewer.hidden.isEmpty && sheetCanvas.hiddenShown == viewer.controls.hidden && !sheetCanvas.editShown.isEmpty && (sheetCanvas.renderer?.hidden ?? sheetCanvas.hiddenShown) == sheetCanvas.hiddenShown)
    viewer.cancelGesture()
    sheetCanvas.refreshSelection()
    #expect(viewer.hidden.isEmpty && sheetCanvas.hiddenShown.isEmpty && sheetCanvas.editShown.isEmpty)
    elapsed += clock.now - mark
    #expect(viewer.controls.retainedRenderer?.build === sheetBuild && sheetCanvas.renderer === sheetRenderer && viewer.revision == sheetCanvas.drawnRevision)
    collect(sheet)
    PerfBaseline.check("canvas-hide-drag", .interactive, elapsed, counts)
    #expect(await model.closeAll())
}
#endif
