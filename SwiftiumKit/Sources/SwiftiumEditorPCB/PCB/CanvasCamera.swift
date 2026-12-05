import CoreGraphics
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel

/// The board canvas's camera (the Metal view forwards to it): the view drawn and the `CanvasControls` fit, zoom and focus
/// requests applied. `scale` converts view points to drawable pixels (the layer's contents scale); `size` is the drawable's pixel
/// size.
public struct CanvasCamera: Sendable {
    public var view = PCBViewState()
    /// A laid-out viewport (finite, nonzero bounds): nothing fits or draws before.
    public private(set) var ready = false
    /// The `CanvasControls.fit` applied; -1 before the first fit.
    public private(set) var fitRevision = -1
    public private(set) var zoomSetting = 1.0
    public private(set) var focusRevision = 0
    public init() {}

    /// Laid out and fitted: frames draw, clicks pick, the pointer is read.
    public var drawable: Bool { ready && fitRevision >= 0 }

    /// A canvas of the same document shown again (tab switch, 2D after 3D) takes up its tab's camera.
    @MainActor public mutating func restore(_ controls: CanvasControls, document: DocumentID) {
        guard let saved = controls.retainedCamera, saved.document == document else { return }
        view = saved.view; fitRevision = saved.fit; zoomSetting = saved.zoom; focusRevision = saved.focus
    }
    /// Kept for the tab once drawable (each frame request).
    @MainActor public func retain(_ controls: CanvasControls, document: DocumentID) {
        guard drawable else { return }
        controls.retainedCamera = (document, view, fitRevision, zoomSetting, focusRevision)
    }
    /// The view's bounds in points; returns `ready`.
    public mutating func layout(width: Double, height: Double) -> Bool {
        ready = width.isFinite && height.isFinite && width > 0 && height > 0
        return ready
    }
    /// A pending Fit or Zoom to Selection (layout, view update).
    /// Fit and focus frame the area left of the layer rail (`CanvasControls.trailingInset`, in points; `scale` makes it pixels).
    @MainActor public mutating func refit(_ controls: CanvasControls, scene: PCBScene, size: CGSize, scale: Double) {
        // A whole-item preview (`fitAll`) whose view still is its fit follows a resize (the rail's panes settle after the first layout), else it sits off-centre.
        let resized = controls.fitAll && fitRevision == controls.fit && fitted.map { $0.size != size && $0.center == view.center && $0.ticks == view.ticksPerPixel } == true
        if fitRevision != controls.fit || resized { fit(controls, scene: scene, size: size, scale: scale) }
        if focusRevision != controls.focus { focus(controls, size: size, scale: scale) }
    }
    @MainActor private mutating func fit(_ controls: CanvasControls, scene: PCBScene, size: CGSize, scale: Double) {
        guard ready else { return }
        let right = min(controls.trailingInset * scale, max(0, size.width - 1)), visible = max(1, size.width - right)
        let electrical = scene.electricalBounds
        // The tab's first fit frames the file's last view (whole, at its aspect), later Fit commands the board.
        let saved = controls.fit == 0 ? controls.fileViewport : nil
        let b = saved ?? (controls.fitAll || electrical.isEmpty ? scene.bounds : electrical)
        guard b.center.x.isFinite, b.center.y.isFinite, b.width.isFinite, b.height.isFinite else {
            controls.error = "Cannot fit nonfinite scene bounds."; return
        }
        let ticks = max(1, max(b.width/visible, b.height/max(1, size.height))*(saved == nil ? 1.12 : 1))
        // The content sits in the middle of the visible area, so the view's centre is right/2 pixels right of it on screen.
        view = PCBViewState(center: .init(x: b.center.x + right/2*ticks*(controls.flipped ? -1 : 1), y: b.center.y), ticksPerPixel: ticks)
        view.flipped = controls.flipped; view.hiddenLayers = controls.hiddenLayers; view.currentLayer = controls.currentLayer; view.singleLayer = controls.singleLayer
        fitRevision = controls.fit; zoomSetting = controls.zoom; controls.fitTicks = view.ticksPerPixel
        fitted = (size, view.center, view.ticksPerPixel)
    }
    /// The size and the view of the last fit (an untouched view is refitted on resize).
    private var fitted: (size: CGSize, center: ScenePoint, ticks: Double)?
    /// Centers the highlighted selection at about half of the viewport, never zooming in past 1500 mil (1.5 × 10^7 ticks, PCB and
    /// schematic alike) across the shorter side, so a small object (net label, pad) keeps its surroundings in view.
    @MainActor private mutating func focus(_ controls: CanvasControls, size: CGSize, scale: Double) {
        guard drawable else { return }
        let right = min(controls.trailingInset * scale, max(0, size.width - 1)), visible = max(1, size.width - right)
        focusRevision = controls.focus
        guard let box = controls.highlight?.boundingBoxOfPath, !box.isNull else { return }
        // A probed net fills most of the view; a selection about half of it.
        let fit = Double(max(box.width/visible, box.height/size.height)) * (controls.highlightNet ? 1.15 : 2)
        view.ticksPerPixel = max(1, fit, 15_000_000/Double(max(1, min(visible, size.height))))
        view.center = .init(x: box.midX + right/2*view.ticksPerPixel*(controls.flipped ? -1 : 1), y: box.midY)
    }
    /// The zoom setting and the layer state (view update).
    @MainActor public mutating func apply(_ controls: CanvasControls) {
        if fitRevision >= 0, zoomSetting != controls.zoom { view.ticksPerPixel *= zoomSetting/controls.zoom; zoomSetting = controls.zoom }
        view.flipped = controls.flipped; view.hiddenLayers = controls.hiddenLayers; view.currentLayer = controls.currentLayer; view.singleLayer = controls.singleLayer
    }
    /// The world point at a view point.
    public func world(_ point: CGPoint, scale: Double, size: CGSize) -> ScenePoint {
        view.worldPoint(at: .init(x: point.x*scale, y: point.y*scale), width: size.width, height: size.height)
    }
    /// Pans by a view-point delta.
    public mutating func move(_ x: Double, _ y: Double, scale: Double) {
        view.center.x -= x*scale*view.ticksPerPixel*(view.flipped ? -1 : 1)
        view.center.y += y*scale*view.ticksPerPixel
    }
    /// Zooms by `factor` keeping the world point under `point` (view points) in place: the pointer or the pinch centre (I6).
    public mutating func zoom(by factor: Double, at point: CGPoint, scale: Double, size: CGSize) {
        view.zoom(factor: factor, at: .init(x: point.x*scale, y: point.y*scale), width: size.width, height: size.height)
    }
}
