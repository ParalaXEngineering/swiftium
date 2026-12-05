import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
import Testing
@testable import SwiftiumEditorPCB

@MainActor private final class Gate {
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
@MainActor private func until(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    try #require(condition())
}
private func overlayScene(offset: Double = 0) -> PCBScene {
    let object = PCBSceneObject(identity: .pcb(.init(.tracks, 0)), layer: .pcb(.init(0x0100_0001)),
        geometry: .track(start: .init(x: offset, y: 0), end: .init(x: offset + 400_000, y: 400_000), width: 10_000))
    return PCBScene(objects: [object], semanticLayers: [object.layer], bounds: .init(minX: offset, minY: 0, maxX: offset + 400_000, maxY: 400_000), document: DocumentID())
}
/// The publication as `BoardCanvasView` drives it; the overlay scene stands for its renderer.
@MainActor private final class Canvas {
    let controls = CanvasControls(), net = CanvasOverlayPublication<PCBScene>()
    private(set) var scene: PCBScene
    private(set) var drawn: Int
    private var stopped = false
    /// Shown with its first scene's renderer installed.
    init(_ scene: PCBScene, revision: Int = 1) { self.scene = scene; drawn = revision; rebuild(replacingScene: true) }
    func rebuild(replacingScene: Bool = false) {
        let drawn = drawn
        net.rebuild(controls, scene: scene, drawn: drawn, replacingScene: replacingScene, prepare: { $0 },
                    isCurrent: { [unowned self] in !stopped && self.drawn == drawn && controls.sceneRevision <= self.drawn }, changed: { _ in })
    }
    /// A view update.
    func update() { if net.revision != controls.netRevision { rebuild() } }
    /// A newer scene's renderer installed.
    func install(_ scene: PCBScene, revision: Int) { self.scene = scene; drawn = revision; rebuild(replacingScene: true) }
    func stop() { stopped = true; net.cancel() }
}

@MainActor @Suite struct CanvasOverlayPublicationTests {
    @Test(.timeLimit(.minutes(3))) func netOverlayPublishesCoherentLatestStateAndHonorsClearStopAndSearch() async throws {
        let scene = overlayScene(), canvas = Canvas(scene), controls = canvas.controls, net = canvas.net
        let id = scene.objects[0].identity, red = SceneColor(red: 1, green: 0, blue: 0), blue = SceneColor(red: 0, green: 0, blue: 1)
        let dimA = SIMD4<Float>(0, 0, 0, 0.4), dimB = SIMD4<Float>(1, 1, 1, 0.6)
        controls.netColors = [id: red]; controls.netDim = dimA; controls.netMinimumLineWidth = 2; controls.netRevision += 1
        canvas.update()
        try await until { net.publicationCount == 1 }
        let gate = Gate(); defer { gate.release() }
        net.checkpoint = { await gate.pause() }
        controls.netColors = [id: blue]; controls.netDim = dimB; controls.netMinimumLineWidth = 4; controls.netRevision += 1
        canvas.update(); try await until { gate.entered }
        let superseded = try #require(net.build)
        #expect(net.overlay?.objects.first?.color == red && net.dim == dimA && net.minimumLineWidth == 2)
        var search = scene.objects[0]; search.color = SelectionOverlay.green
        controls.searchOverlayObjects = [search]; controls.searchDim = dimB; controls.netMinimumLineWidth = 6; controls.netRevision += 1
        net.checkpoint = nil; canvas.update()
        try await until { net.publicationCount == 2 }
        gate.release(); await superseded.value
        #expect(net.overlay?.objects.first?.color == SelectionOverlay.green && net.dim == dimB && net.minimumLineWidth == 6)
        let clearing = Gate(); defer { clearing.release() }
        net.checkpoint = { await clearing.pause() }
        controls.searchOverlayObjects = nil; controls.netRevision += 1; canvas.update()
        try await until { clearing.entered }
        let cleared = try #require(net.build)
        controls.netColors = [:]; controls.netDim = nil; controls.netMinimumLineWidth = 0; controls.netRevision += 1; canvas.update()
        #expect(net.overlay == nil && net.dim == nil && net.minimumLineWidth == 0)
        clearing.release(); await cleared.value
        let stopping = Gate(); defer { stopping.release() }
        net.checkpoint = { await stopping.pause() }
        controls.netColors = [id: red]; controls.netDim = dimA; controls.netRevision += 1; canvas.update()
        try await until { stopping.entered }
        let stopped = try #require(net.build)
        canvas.stop(); stopping.release(); await stopped.value
        #expect(net.overlay == nil && net.dim == nil && net.publicationCount == 2)
    }

    @Test(.timeLimit(.minutes(3))) func replacingBaseSceneClearsOldOverlayAndRejectsItsSuspendedBuild() async throws {
        let first = overlayScene(), second = overlayScene(offset: 8_000_000), canvas = Canvas(first), controls = canvas.controls, net = canvas.net
        controls.netOverlayObjects = first.objects; controls.netDim = .init(0, 0, 0, 0.4); controls.netRevision += 1; canvas.update()
        try await until { net.publicationCount == 1 }
        let old = Gate(), replacement = Gate()
        defer { old.release(); replacement.release() }
        net.checkpoint = { await old.pause() }
        controls.netRevision += 1; canvas.update(); try await until { old.entered }
        let superseded = try #require(net.build)
        controls.netOverlayObjects = second.objects; controls.netRevision += 1
        net.checkpoint = { await replacement.pause() }
        canvas.install(second, revision: 2)
        try await until { replacement.entered }
        #expect(net.overlay == nil && net.dim == nil)
        old.release(); await superseded.value
        #expect(net.overlay == nil && net.dim == nil)
        replacement.release(); try await until { net.publicationCount == 2 }
        #expect(net.overlay?.document == second.document && net.overlay?.bounds == second.bounds)
    }

    @Test func emptySearchMaskKeepsItsDimAndWidthOnInitialAndReplacementScenes() {
        let first = overlayScene(), second = overlayScene(offset: 8_000_000), controls = CanvasControls()
        let dim = SIMD4<Float>(0.1, 0.2, 0.3, 0.6), net = CanvasOverlayPublication<PCBScene>()
        controls.searchOverlayObjects = []; controls.searchDim = dim; controls.netOverlayObjects = first.objects; controls.netMinimumLineWidth = 4
        func install(_ scene: PCBScene, _ revision: Int) {
            net.rebuild(controls, scene: scene, drawn: revision, replacingScene: true, prepare: { $0 }, isCurrent: { true }, changed: { _ in })
        }
        install(first, 1)
        #expect(net.overlay == nil && net.dim == dim && net.minimumLineWidth == 4)
        controls.sceneRevision = 2; controls.netRevision += 1
        install(second, 2)
        #expect(net.overlay == nil && net.dim == dim && net.minimumLineWidth == 4)
    }

    @Test(.timeLimit(.minutes(3))) func futureOverlayWaitsForTheBaseSceneItBelongsTo() async throws {
        let first = overlayScene(), second = overlayScene(offset: 8_000_000), canvas = Canvas(first), controls = canvas.controls, net = canvas.net
        let dimA = SIMD4<Float>(0, 0, 0, 0.4), dimB = SIMD4<Float>(1, 1, 1, 0.6)
        controls.netOverlayObjects = first.objects; controls.netDim = dimA; controls.netRevision += 1; canvas.update()
        try await until { net.publicationCount == 1 }
        // Revision 2's renderer is still building: the scene drawn stays revision 1.
        controls.sceneRevision = 2; controls.netOverlayObjects = second.objects; controls.netDim = dimB; controls.netRevision += 1
        canvas.update()
        #expect(net.build == nil && canvas.drawn == 1)
        #expect(net.overlay?.document == first.document && net.dim == dimA && net.publicationCount == 1)
        canvas.install(second, revision: 2)
        try await until { canvas.drawn == 2 && net.publicationCount == 2 }
        #expect(net.overlay?.document == second.document && net.dim == dimB)
    }
}
