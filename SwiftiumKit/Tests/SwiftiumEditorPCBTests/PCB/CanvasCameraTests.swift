import CoreGraphics
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
import Testing
@testable import SwiftiumEditorPCB

/// The canvas's camera steps as `BoardCanvasView` takes them (scale 2 without a window: 400×360 points, 800×720 pixels).
@MainActor @Suite struct CanvasCameraTests {
    let size = CGSize(width: 800, height: 720)
    /// Shown: a canvas restores its tab's camera.
    func shown(_ scene: PCBScene, _ controls: CanvasControls) -> CanvasCamera {
        var camera = CanvasCamera(); camera.restore(controls, document: scene.document); return camera
    }
    /// Laid out: fits once ready, then requests a frame (which retains the camera).
    func layout(_ camera: inout CanvasCamera, _ width: Double, _ height: Double, _ scene: PCBScene, _ controls: CanvasControls) {
        guard camera.layout(width: width, height: height) else { return }
        camera.refit(controls, scene: scene, size: size, scale: 2); camera.retain(controls, document: scene.document)
    }
    /// A view update.
    func update(_ camera: inout CanvasCamera, _ scene: PCBScene, _ controls: CanvasControls) {
        camera.refit(controls, scene: scene, size: size, scale: 2); camera.apply(controls); camera.retain(controls, document: scene.document)
    }

    @Test func twoDCanvasWaitsForLayoutAndRestoresAfterThreeD() {
        let scene = PCBScene(objects:[],layers:[],bounds:.init(minX:10_000_000,minY:20_000_000,maxX:50_000_000,maxY:60_000_000),document:DocumentID())
        let controls = CanvasControls()
        controls.zoom = 1.5
        var original = shown(scene, controls)
        update(&original, scene, controls)
        #expect(!original.ready && controls.retainedCamera == nil)
        layout(&original, 400, 360, scene, controls)
        let fitted = original.view.ticksPerPixel
        #expect(original.ready && fitted > 1_000)
        controls.zoom *= 1.5
        update(&original, scene, controls)
        #expect(original.view.ticksPerPixel == fitted/1.5)
        let saved = original.view
        var returned = shown(scene, controls)
        update(&returned, scene, controls)
        #expect(!returned.ready)
        layout(&returned, 0, 0, scene, controls)
        #expect(!returned.ready)
        layout(&returned, 400, 360, scene, controls)
        #expect(returned.view.center == saved.center && returned.view.ticksPerPixel == saved.ticksPerPixel)
        controls.fit += 1; controls.zoom = 1
        update(&returned, scene, controls)
        #expect(returned.view.ticksPerPixel == fitted)
        let other = PCBScene(objects:[],layers:[],bounds:scene.bounds,document:DocumentID())
        let next = shown(other, controls)
        #expect(next.view.ticksPerPixel == 1 && !next.ready)
    }

    /// B1511: a whole-item preview resized after its first fit is fitted again at the new size, unless the user moved the view.
    @Test func untouchedPreviewRefitsOnResize() {
        let box = SceneBounds(minX:0,minY:0,maxX:40_000_000,maxY:40_000_000)
        let scene = PCBScene(objects:[],layers:[],bounds:box,document:DocumentID())
        let controls = CanvasControls(); controls.fitAll = true
        var camera = CanvasCamera(); _ = camera.layout(width: 400, height: 360)
        camera.refit(controls, scene: scene, size: CGSize(width: 800, height: 720), scale: 2)
        let first = camera.view.ticksPerPixel
        camera.refit(controls, scene: scene, size: CGSize(width: 400, height: 360), scale: 2)
        #expect(camera.view.ticksPerPixel == first*2 && camera.view.center == box.center)
        camera.move(30, 0, scale: 2)
        camera.refit(controls, scene: scene, size: CGSize(width: 800, height: 720), scale: 2)
        #expect(camera.view.ticksPerPixel == first*2 && camera.view.center != box.center)
    }

    /// The layer rail covers the canvas's right edge: Fit frames the board in the area left of it, flipped or not.
    @Test func fitFramesTheAreaLeftOfTheRail() {
        let box = SceneBounds(minX:10_000_000,minY:20_000_000,maxX:50_000_000,maxY:60_000_000)
        let scene = PCBScene(objects:[],layers:[],bounds:box,document:DocumentID())
        func fitted(_ inset: Double, flipped: Bool) -> PCBViewState {
            let controls = CanvasControls(); controls.trailingInset = inset; controls.flipped = flipped
            var camera = CanvasCamera(); layout(&camera, 400, 360, scene, controls); return camera.view
        }
        let plain = fitted(0, flipped: false)
        #expect(plain.center == box.center)
        for flipped in [false, true] {
            let view = fitted(96, flipped: flipped)   // 192 of 800 pixels
            #expect(view.ticksPerPixel > plain.ticksPerPixel)
            // The board's right edge lands at the visible area's right edge (608 px), the left edge at 608 - width/ticks.
            let sign = flipped ? -1.0 : 1.0
            let rightEdge = size.width/2 + sign*(box.maxX - view.center.x)/view.ticksPerPixel
            let leftEdge = size.width/2 + sign*(box.minX - view.center.x)/view.ticksPerPixel
            let mid = (rightEdge + leftEdge)/2
            #expect(abs(mid - (size.width - 192)/2) < 1e-6)
            #expect(min(leftEdge, rightEdge) >= 0 && max(leftEdge, rightEdge) <= size.width - 192)
        }
        // A window narrower than the rail: the board's centre stays on the canvas.
        let narrow = fitted(500, flipped: false)
        #expect(abs(size.width/2 + (box.center.x - narrow.center.x)/narrow.ticksPerPixel - 0.5) < 1e-6)
    }

    /// Editor-ux I6: pinch, trackpad and wheel zoom keep the world point under the pointer (pinch centre) where it is.
    @Test func zoomKeepsThePointUnderThePointer() {
        let scene = PCBScene(objects:[],layers:[],bounds:.init(minX:0,minY:0,maxX:40_000_000,maxY:40_000_000),document:DocumentID())
        var camera = CanvasCamera()
        layout(&camera, 400, 360, scene, CanvasControls())
        let pointer = CGPoint(x:60,y:300),under = camera.world(pointer,scale:2,size:size),scale = camera.view.ticksPerPixel
        camera.zoom(by:2,at:pointer,scale:2,size:size)
        #expect(camera.view.ticksPerPixel == scale/2)
        let after = camera.world(pointer,scale:2,size:size)
        #expect(abs(after.x-under.x) < 1e-6*scale && abs(after.y-under.y) < 1e-6*scale)
    }

    @Test func twoDCanvasDoesNotFitNonfiniteSceneBounds() {
        let controls = CanvasControls()
        let scene = PCBScene(objects:[],layers:[],bounds:.init(minX:0,minY:0,maxX:.infinity,maxY:100),document:DocumentID())
        var camera = CanvasCamera()
        layout(&camera, 400, 360, scene, controls)
        #expect(controls.retainedCamera == nil)
        #expect(controls.error == "Cannot fit nonfinite scene bounds.")
        #expect(camera.view.center.x.isFinite && camera.view.ticksPerPixel.isFinite)
    }
}
