import AltiumFormats
import SwiftiumEditor
import SwiftiumEditorPCB
import SwiftiumEditorLibrary
import Foundation
import MetalKit
import SwiftiumDerived
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import SwiftiumTestSupport
import SwiftUI
import Testing
import SwiftiumEditorWorkspace
import SwiftiumEditor
@testable import SwiftiumApp

@MainActor @Test func threeDCanvasRedrawsOnDemandWithTheCurrentFrame() async throws {
    let outline = [ShapeVertex(x:0,y:0),.init(x:1_000_000,y:0),.init(x:1_000_000,y:1_000_000),.init(x:0,y:1_000_000)]
    let scene = PCB3DScene.build(board:Board(),parameters:.init(outline:outline,thicknessTicks:600_000))
    try GPUCoverage.requireMetal(MetalPCB3DRenderer.isAvailable)
    var state = PCB3DViewState(); state.reset(radius:scene.radiusMillimetres)
    let host = Board3DRendererHost()
    func view(_ frame: PCB3DFrame) -> Board3DMetalView { Board3DMetalView(source:scene,frame:frame,error:.constant(nil)) }
    let canvas = view(.init(view:state)).makeView(host)
    // Paused and drawn explicitly (never through the dirty-rect display pass).
    #expect(canvas.isPaused && !canvas.enableSetNeedsDisplay && canvas.depthStencilPixelFormat == .depth32Float && canvas.clearDepth == 0)
    view(.init(view:state)).update(canvas,host)
    // Built off the main actor, then installed.
    #expect(host.renderer == nil)
    await host.installing?.value
    let renderer = try #require(host.renderer)
    #expect(!renderer.builtOnMainThread)
    let original = MetalPCB3DRenderer.viewProjection(host.frame.view,width:400,height:300)
    // Orbit, zoom, pan and explode reach the frame without replacing the renderer (no mesh rebuild).
    state.orbit(dx:0.4,dy:0.2); state.zoom(factor:1.5); state.pan(dx:2,dy:3)
    view(.init(view:state,explode:0.5)).update(canvas,host)
    #expect(host.renderer === renderer && host.frame.explode == 0.5)
    #expect(MetalPCB3DRenderer.viewProjection(host.frame.view,width:400,height:300) != original)
    state.reset(radius:scene.radiusMillimetres)
    view(.init(view:state)).update(canvas,host)
    #expect(MetalPCB3DRenderer.viewProjection(host.frame.view,width:400,height:300) == original)
    // Those updates came at zero drawable size: nothing drawn. A resize draws one frame, a burst of updates one more, idle none.
    func settle() async throws { try await Task.sleep(for:.milliseconds(50)) }
    try await settle()
    #expect(host.drawCount == 0)
    canvas.frame = CGRect(x:0,y:0,width:200,height:150); canvas.drawableSize = CGSize(width:400,height:300)
    host.mtkView(canvas,drawableSizeWillChange:canvas.drawableSize)
    try await settle()
    #expect(host.drawCount == 1)
    for explode in [0.1, 0.2, 0.3] { view(.init(view:state,explode:explode)).update(canvas,host) }
    try await settle()
    #expect(host.drawCount == 2)
    try await settle()
    #expect(host.drawCount == 2)
    // A view shown again with the tab's host (tab switch, 2D then 3D) keeps that renderer: no rebuild.
    let again = Board3DMetalView(source:scene,frame:.init(view:state),error:.constant(nil),host:host)
    let shown = again.makeView(again.makeCoordinator())
    again.update(shown,again.makeCoordinator())
    #expect(again.makeCoordinator() === host && host.renderer === renderer)
}

/// A 3D view that cannot be built shows one failure and does not retry (no update/draw loop) until its input changes;
/// a valid snapshot then builds and clears it.
@MainActor @Test func aFailed3DViewReportsOnceAndRetriesOnNewInput() async throws {
    try GPUCoverage.requireMetal(MetalPCB3DRenderer.isAvailable)
    let outline = [ShapeVertex(x:0,y:0),.init(x:1_000_000,y:0),.init(x:1_000_000,y:1_000_000),.init(x:0,y:1_000_000)]
    let good = PCB3DScene.build(board:Board(),parameters:.init(outline:outline,thicknessTicks:600_000))
    var bad = good
    bad.meshes.append(PCB3DMesh(vertices:[SIMD3(.nan,0,0),SIMD3(1,0,0),SIMD3(0,1,0)],indices:[0,1,2],color:SceneColor(red:1,green:1,blue:1),name:"bad"))
    final class Shown { var value: String?; var sets = 0 }
    let shown = Shown(), host = Board3DRendererHost()
    let binding = Binding<String?>(get: { shown.value }, set: { shown.value = $0; shown.sets += 1 })
    func view(_ scene: PCB3DScene) -> Board3DMetalView { Board3DMetalView(source:scene,frame:.init(view:.init()),error:binding,host:host) }
    let canvas = view(bad).makeView(host)
    for _ in 0..<3 { view(bad).update(canvas,host) }
    await host.installing?.value
    try await Task.sleep(for:.milliseconds(50))
    #expect(host.renderer == nil && shown.sets == 1 && shown.value?.hasPrefix("3D view failed") == true)
    view(good).update(canvas,host)
    await host.installing?.value
    try await Task.sleep(for:.milliseconds(50))
    #expect(host.renderer != nil && shown.value == nil && host.failure == nil)
}

/// A failure is retried for a rebuilt scene (same counts) and, once a renderer exists, for a new frame (camera), not for
/// the update that only shows it.
@MainActor @Test func a3DFailureIsRetriedForARebuiltSceneOrANewFrame() async throws {
    try GPUCoverage.requireMetal(MetalPCB3DRenderer.isAvailable)
    let outline = [ShapeVertex(x:0,y:0),.init(x:1_000_000,y:0),.init(x:1_000_000,y:1_000_000),.init(x:0,y:1_000_000)]
    let good = PCB3DScene.build(board:Board(),parameters:.init(outline:outline,thicknessTicks:600_000))
    var bad = good
    bad.meshes.append(PCB3DMesh(vertices:[SIMD3(.nan,0,0),SIMD3(1,0,0),SIMD3(0,1,0)],indices:[0,1,2],color:SceneColor(red:1,green:1,blue:1),name:"bad"))
    final class Shown { var value: String?; var sets = 0 }
    let shown = Shown(), host = Board3DRendererHost()
    let binding = Binding<String?>(get: { shown.value }, set: { shown.value = $0; shown.sets += 1 })
    func view(_ scene: PCB3DScene, _ frame: PCB3DFrame = .init(view:.init())) -> Board3DMetalView { Board3DMetalView(source:scene,frame:frame,error:binding,host:host) }
    let canvas = view(bad).makeView(host)
    view(bad).update(canvas,host)
    await host.installing?.value
    try await Task.sleep(for:.milliseconds(50))
    host.reset()
    view(bad).update(canvas,host)
    await host.installing?.value
    try await Task.sleep(for:.milliseconds(50))
    #expect(shown.sets == 3 && shown.value?.hasPrefix("3D view failed") == true)
    // A frame failure: the same frame stays blocked, a camera change retries and clears it.
    host.reset()
    view(good).update(canvas,host)
    await host.installing?.value
    host.fail(PCBRenderError("frame"))
    view(good).update(canvas,host)
    #expect(host.failure != nil)
    var moved = PCB3DViewState(); moved.orbit(dx:0.3,dy:0)
    view(good,.init(view:moved)).update(canvas,host)
    try await Task.sleep(for:.milliseconds(50))
    #expect(host.renderer != nil && host.failure == nil && shown.value == nil)
    // A drawn frame clears a frame failure, not a snapshot update failure (it shows the older, incomplete scene).
    canvas.frame = CGRect(x:0,y:0,width:200,height:150); canvas.drawableSize = CGSize(width:400,height:300)
    host.fail(PCBRenderError("frame"))
    host.draw(in:canvas)
    #expect(host.failure == nil)
    host.fail(PCBRenderError("upload"), update: true)
    host.draw(in:canvas)
    try await Task.sleep(for:.milliseconds(50))
    #expect(host.failure?.update == true && shown.value?.hasSuffix("upload") == true)
}

/// A failed snapshot upload is retried by a new attempt (camera change) instead of being skipped as already shown, and a
/// newer snapshot queued behind a failing one installs and clears that failure.
@MainActor @Test func a3DFailedUploadIsRetriedAndANewerSuccessClearsIt() async throws {
    try GPUCoverage.requireMetal(MetalPCB3DRenderer.isAvailable)
    let outline = [ShapeVertex(x:0,y:0),.init(x:1_000_000,y:0),.init(x:1_000_000,y:1_000_000),.init(x:0,y:1_000_000)]
    let good = PCB3DScene.build(board:Board(),parameters:.init(outline:outline,thicknessTicks:600_000))
    func mesh(_ x: Double) -> PCB3DMesh { PCB3DMesh(vertices:[SIMD3(x,0,0),SIMD3(1,0,0),SIMD3(0,1,0)],indices:[0,1,2],color:SceneColor(red:1,green:1,blue:1),name:"m") }
    var bad = good; bad.meshes.append(mesh(.nan))
    var newer = good; newer.meshes += [mesh(0), mesh(0)]
    let host = Board3DRendererHost()
    func view(_ scene: PCB3DScene, _ frame: PCB3DFrame = .init(view:.init())) -> Board3DMetalView { Board3DMetalView(source:scene,frame:frame,error:.constant(nil),host:host) }
    func settle() async { while let task = host.installing { await task.value } }
    let canvas = view(good).makeView(host)
    view(good).update(canvas,host); await settle()
    let renderer = try #require(host.renderer)
    view(bad).update(canvas,host); await settle()
    #expect(host.failure?.update == true && host.renderer === renderer && host.installed?[1] == good.meshes.count)
    // A camera change retries the failed snapshot: it fails again rather than leaving its models silently missing.
    var moved = PCB3DViewState(); moved.orbit(dx:0.3,dy:0)
    view(bad,.init(view:moved)).update(canvas,host)
    #expect(host.installing != nil)
    await settle()
    #expect(host.failure?.update == true)
    // Overlapping requests: the bad snapshot in flight, a newer good one queued behind it.
    moved.orbit(dx:0.3,dy:0)
    view(bad,.init(view:moved)).update(canvas,host)
    view(newer,.init(view:moved)).update(canvas,host)
    await settle()
    #expect(host.failure == nil && host.installed?[1] == newer.meshes.count && host.renderer === renderer)
}

/// Editor-ux F13: keys 2 and 3 (View > 2D and 3D Layout Mode, the commands' canvas keys) switch a PCB with 3D data and a footprint
/// library; in 3D the 2D canvas commands rest. The footprint's 3D view is built from the shown footprint: its body on a board.
@MainActor @Test func keysTwoAndThreeSwitchPCBAndFootprintTabsBetween2DAnd3D() async throws {
    #expect(CanvasPointer.canvasKey("3", delete: false) == "3" && CanvasPointer.canvasKey("2", delete: false) == "2")
    func press(_ key: String, _ context: CommandContext) -> LetterSequence.Outcome {
        var letters = LetterSequence()
        let (outcome, command) = letters.press(key, EditorCommand.all.filter { $0.isAvailable(context) }) { $0.isEnabled(context) }
        command?.run(context); return outcome
    }
    func le(_ value:Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded:value >> (8*$0)) } }
    let text = "|VX0=0mil|VY0=0mil|KIND0=0|VX1=100mil|VY1=0mil|KIND1=0|VX2=100mil|VY2=100mil|KIND2=0|VX3=0mil|VY3=100mil|KIND3=0"
    let (folder, _) = try pcbProject(TestCFB([("Board6/Data",le(text.utf8.count+1)+Array(text.utf8)+[0])]).bytes)
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appendingPathComponent("libraries.json")))
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    let project = try #require(model.projects.first)
    model.open(try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first))
    let context = CommandContext(model: model), pcb = try #require(context.pcb)
    for _ in 0..<400 where pcb.board == nil { try await Task.sleep(for: .milliseconds(25)) }
    #expect(press("3", context) == .ran("view3D") && pcb.showing3D && context.controls == nil)
    // Orthographic Top View (3D only): on, the preset of the side shown; off, perspective at the default angles, distance kept.
    let ortho = try #require(EditorCommand.all.first { $0.id == "ortho3D" })
    pcb.board3D.view.distance = 42
    #expect(ortho.isAvailable(context) && ortho.isOn?(context) == false && !ortho.isEnabled(context))   // the canvas has not set its camera yet
    pcb.board3D.cameraInitialized = true
    #expect(ortho.isEnabled(context))
    ortho.run(context)
    #expect(ortho.isOn?(context) == true && pcb.board3D.view.elevation == .pi/2 && pcb.board3D.view.distance == 42)
    ortho.run(context)
    #expect(ortho.isOn?(context) == false && pcb.board3D.view.yaw == PCB3DViewState().yaw && pcb.board3D.view.distance == 42)
    #expect(press("2", context) == .ran("view2D") && !pcb.showing3D && context.controls === pcb.controls)
    #expect(!ortho.isAvailable(context))

    let url = folder.appendingPathComponent("Bodies.PcbLib")
    try LibraryFixture.pcb(body: true).write(to: url)
    await model.openFile(url)
    let library = try #require(context.library)
    await library.waitUntilLoaded()
    for _ in 0..<400 where library.scene == nil || library.isSceneLoading { try await Task.sleep(for: .milliseconds(25)) }
    #expect(press("3", context) == .ran("view3D") && library.showing3D && context.controls == nil && context.view3D == true)
    await library.build3D()
    let scene = try #require(library.board3D.scene)
    #expect(scene.bodyCount == 1 && !scene.stack.isEmpty && abs(scene.thicknessMillimetres - 1.6) < 0.001)
    #expect(press("2", context) == .ran("view2D") && !library.showing3D && context.controls === library.controls)
    // Memory pressure frees a hidden footprint tab's 3D scene and renderer; showing it again builds anew.
    model.selectedTab = model.tabs.first
    await model.relieveMemoryPressure()
    #expect(library.board3D.scene == nil && library.board3D.host.renderer == nil)
    // A footprint library showing no footprint (the item gone) offers no 3D: 2D shows, with the item's state.
    library.showing3D = true
    library.selectedItem = nil
    #expect(!library.showing3D && !library.has3D)
    #expect(await model.closeAll())
}

/// The 3D canvas takes canvas keys as the 2D one does: Esc reaches the letter popup (V then Esc then 2 leaves 3D, the popup
/// shown over 3D too), Shift+2 is no 2.
@MainActor @Test func theThreeDCanvasForwardsEscAndKeepsShift() throws {
    let view = Board3DKeyView(frame: .zero, device: nil)
    var keys: [String] = []
    view.onKey = { key, _ in keys.append(key); return true }
    #if os(macOS)
    func press(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws {
        view.keyDown(with: try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                                       characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
    }
    try press("v", 9); try press("\u{1B}", 53); try press("2", 19, .shift); try press("2", 19)
    #expect(keys == ["V", "\u{1B}", "2"])
    #else
    // UIKit cannot make hardware key events; the 3D view reads them through the 2D view's `canvasKey(_ key: UIKey, delete:)`.
    #expect(CanvasPointer.canvasKey("2", delete: false, shift: true) == nil && keys.isEmpty)
    #endif
}

@MainActor @Test func a3DSceneReplacementKeepsTheOldRendererUntilReady() async throws {
    try GPUCoverage.requireMetal(MetalPCB3DRenderer.isAvailable)
    let scene = PCB3DScene.build(board: Board(), parameters: .init(thicknessTicks: 600_000))
    let host = Board3DRendererHost()
    var camera = PCB3DViewState(); camera.orbit(dx: 0.8, dy: 0.2); camera.pan(dx: 4, dy: -3)
    let frame = PCB3DFrame(view: camera, explode: 0.65)
    let view = Board3DMetalView(source: scene, frame: frame, error: .constant(nil), host: host)
    let canvas = view.makeView(host)
    view.update(canvas, host); await host.installing?.value
    let original = try #require(host.renderer)
    host.reset(keepingRenderer: true)
    #expect(host.renderer === original)
    // Same counts still require a new renderer: project text and stack artwork may have changed.
    view.update(canvas, host)
    #expect(host.renderer === original && host.installing != nil)
    await host.installing?.value
    #expect(host.renderer != nil && host.renderer !== original && host.failure == nil)
    #expect(host.frame == frame)
}
