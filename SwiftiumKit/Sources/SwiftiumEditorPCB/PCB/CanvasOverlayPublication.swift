import Foundation
import SwiftiumDerived
import SwiftiumEditor

/// The canvas's net highlight or search overlay (the Metal view keeps one, `Prepared` its renderer): the scene objects in
/// `CanvasControls.netColors` recoloured (images keep their own appearance), or the supplied overlay objects, built off the main
/// actor and published latest-wins. An overlay waits for the base scene it belongs to (`CanvasControls.sceneRevision`); a newer
/// request, a replaced base scene or `stop` rejects a build still running.
@MainActor public final class CanvasOverlayPublication<Prepared> {
    public private(set) var overlay: PCBScene?
    public private(set) var prepared: Prepared?
    public private(set) var dim: SIMD4<Float>?
    public private(set) var minimumLineWidth = 0.0
    /// The `CanvasControls.netRevision` built (or being built).
    public private(set) var revision = -1
    public private(set) var build: Task<Void, Never>?
    public private(set) var publicationCount = 0
    /// Awaited by a build before it publishes (tests hold a build there).
    public var checkpoint: (@MainActor () async -> Void)?
    private var generation = 0
    public init() {}

    /// Rebuilds for `controls` over `scene`, the base scene drawn at `drawn` (`CanvasControls.sceneRevision`): at once when the
    /// overlay is empty, else off the main actor. `replacingScene` clears the overlay drawn first. `prepare` (nil without a GPU)
    /// prepares a built overlay, nil on failure (the build is dropped); `isCurrent` rejects a publication whose base no longer
    /// is drawn. `changed` follows each change of what is shown (`true`: draw a frame).
    public func rebuild(_ controls: CanvasControls, scene: PCBScene, drawn: Int, replacingScene: Bool,
                        prepare: (@Sendable (PCBScene) -> sending Prepared?)?, isCurrent: @escaping @MainActor () -> Bool,
                        changed: @escaping @MainActor (Bool) -> Void) {
        let ready = controls.sceneRevision <= drawn
        guard replacingScene || ready else { return }
        cancel()
        if replacingScene { overlay = nil; prepared = nil; dim = nil; minimumLineWidth = 0; changed(false) }
        guard ready else { return }
        revision = controls.netRevision
        let colors = controls.netColors, supplied = controls.searchOverlayObjects ?? controls.netOverlayObjects
        let dim = controls.overlayDim, minimum = controls.netMinimumLineWidth
        if supplied?.isEmpty == true || supplied == nil && colors.isEmpty {
            overlay = nil; prepared = nil; self.dim = dim; minimumLineWidth = minimum
            changed(true); return
        }
        let generation = generation, net = revision, checkpoint = checkpoint
        build = Task.detached(priority: .userInitiated) { [weak self] in
            var objects = supplied ?? []
            if supplied == nil {
                for object in scene.objects {
                    guard !Task.isCancelled else { return }
                    guard let color = colors[object.identity] else { continue }
                    if case .image = object.geometry { continue }
                    var recoloured = object; recoloured.color = color
                    objects.append(recoloured)
                }
            }
            guard !Task.isCancelled else { return }
            let overlay = objects.isEmpty ? nil : PCBScene(objects: objects, semanticLayers: scene.layers, bounds: scene.bounds, document: scene.document)
            let prepared = overlay.flatMap { overlay in prepare.flatMap { $0(overlay) } }
            guard overlay == nil || prepare == nil || prepared != nil else { return }
            await checkpoint?()
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.generation == generation, revision == net, controls.netRevision == net, isCurrent() else { return }
                self.overlay = overlay; self.prepared = prepared; self.dim = dim; minimumLineWidth = minimum
                build = nil; publicationCount += 1
                changed(true)
            }
        }
    }
    /// Rejects the build running (stop, and before each rebuild).
    public func cancel() { generation &+= 1; build?.cancel(); build = nil }
}
