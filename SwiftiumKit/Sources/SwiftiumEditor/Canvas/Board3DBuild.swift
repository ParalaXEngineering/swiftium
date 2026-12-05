import CoreGraphics
import Foundation
import Observation
import SwiftiumDerived
import SwiftiumModel

/// The renderer host of a tab's 3D view (the app's Metal one, `Board3DBuild.host`).
@MainActor public protocol Board3DHost: AnyObject {
    func reset(keepingRenderer: Bool)
}

/// A tab's 3D view (a PCB, or a footprint in the library editor, editor-ux F13): the bare board first, then progressively
/// populated snapshots, then the finished scene, with its stack on the GPU and its renderer kept while the tab lives.
@MainActor @Observable public final class Board3DBuild {
    /// A scene while it is populated: unique STEP models read so far and in total, and the GPU stack once it exists.
    public typealias Snapshot = (scene: PCB3DScene, loaded: Int, total: Int, stack: (any Sendable)?)
    /// Builds the scene of an input off the main actor, reporting each snapshot, and returns the finished scene with its GPU stack.
    public typealias Loader = @Sendable (PCB3DInput, @escaping @Sendable (Snapshot) -> Void) async throws -> (PCB3DScene, (any Sendable)?)
    /// The STEP and GPU loader, installed by the app at launch; without one every build reports an error.
    public static var loader: Loader?

    public private(set) var scene: PCB3DScene? { didSet { if scene == nil { hostSlot?.reset(keepingRenderer: false) } } }
    /// The 3D renderer host of `scene` (the app's `host`), kept so showing 3D again does not rebuild it; reset with the scene.
    @ObservationIgnored public var hostSlot: (any Board3DHost)?
    /// The stack rows on the GPU (the app's `stack`); `scene` then carries empty row meshes.
    public private(set) var stackSlot: (any Sendable)?
    /// Unique STEP models read so far while the scene is still being populated.
    public private(set) var progress: (loaded: Int, total: Int)?
    public private(set) var error: String?
    /// The input `scene` was built from (kept for the vector export, which re-renders it with the STEP models).
    @ObservationIgnored private var builtInput: PCB3DInput?
    public var view = PCB3DViewState()
    public var explode = 0.0
    /// The canvas size last laid out (view state for the vector export page's aspect).
    @ObservationIgnored public var canvasSize = CGSize.zero
    public var cameraInitialized = false
    @ObservationIgnored private var invalidated = false
    @ObservationIgnored private var generation = 0

    public init() {}

    /// The input of the finished scene shown; nil while it is loading, being replaced, or absent.
    public var finishedInput: PCB3DInput? { scene != nil && progress == nil && !invalidated ? builtInput : nil }

    /// Drops the scene (a new board version, memory pressure) and cancels a build in flight; the next 3D view builds again.
    public func reset() { cameraInitialized = false; invalidated = false; generation += 1; scene = nil; stackSlot = nil; builtInput = nil; progress = nil; error = nil }

    /// Rebuilds in place, keeping the shown scene and camera until the replacement is ready.
    public func invalidate() { generation += 1; invalidated = true; progress = nil; error = nil }

    /// Builds the scene once from `input` (nil: obsolete, nothing to build), publishing the bare board as soon as it exists and
    /// then each populated snapshot. A cancelled partial build stays visible until a later build replaces it.
    public func build(_ input: @MainActor () async throws -> PCB3DInput?) async {
        // A leftover partial (progress set) only comes from a cancelled build, so it restarts too.
        if scene != nil && (invalidated || progress != nil) {
            generation += 1
            let generation = generation, replacement = Board3DBuild()
            await replacement.build(input)
            guard generation == self.generation, !Task.isCancelled else { return }
            guard let scene = replacement.scene, replacement.error == nil else { error = replacement.error; return }
            hostSlot?.reset(keepingRenderer: true)
            self.scene = scene; builtInput = replacement.builtInput; stackSlot = replacement.stackSlot; progress = nil; error = nil; invalidated = false
            return
        }
        guard scene == nil || progress != nil, error == nil else { return }
        generation += 1
        scene = nil; stackSlot = nil; builtInput = nil; progress = nil; invalidated = false
        let generation = generation
        let source: PCB3DInput
        do {
            guard let value = try await input(), generation == self.generation else { return }
            source = value; builtInput = value
        } catch {
            if generation == self.generation, !(error is CancellationError) { self.error = "3D loading failed: \(error)" }
            return
        }
        guard let loader = Self.loader else { error = "3D loading failed: no 3D loader"; return }
        // Only the newest snapshot matters, so a busy main actor coalesces updates.
        let (updates, sink) = AsyncStream.makeStream(of: Snapshot.self, bufferingPolicy: .bufferingNewest(1))
        async let built = Self.load(source, loader, into: sink)
        for await update in updates where generation == self.generation {
            stackSlot = stackSlot ?? update.stack
            scene = update.scene
            progress = (update.loaded, update.total)
        }
        do {
            let (finished, stack) = try await built
            guard generation == self.generation else { return }
            stackSlot = stackSlot ?? stack
            scene = finished; progress = nil
        } catch {
            guard generation == self.generation else { return }
            if error is CancellationError { return }
            scene = nil; stackSlot = nil; progress = nil
            self.error = "3D loading failed: \(error)"
        }
    }

    nonisolated private static func load(_ input: PCB3DInput, _ loader: Loader, into sink: AsyncStream<Snapshot>.Continuation) async throws -> (PCB3DScene, (any Sendable)?) {
        defer { sink.finish() }
        return try await loader(input) { sink.yield($0) }
    }
}
