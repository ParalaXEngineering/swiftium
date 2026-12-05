import MetalKit
import SwiftUI
import SwiftiumDerived
import SwiftiumModel
import SwiftiumRender
import SwiftiumEditor

struct Board3DCanvas: View {
    let source: PCB3DScene
    /// `source`'s stack rows already on the GPU (nil: uploaded from `source`).
    var stack: PCB3DStackBuffers? = nil
    /// Unique STEP models read so far; nil once the scene is finished.
    var progress: (loaded: Int, total: Int)? = nil
    /// The Layers panel's hidden layers; dielectric rows stay visible.
    var hiddenLayers: Set<PcbLayer> = []
    /// Project net highlight (see `PCB3DFrame`): per net slot colours and whether everything else is dimmed.
    var net: (colors: [SIMD4<Float>], dimmed: Bool) = ([], false)
    /// The selected variant's Not Fitted bodies (`PCB3DFrame.hiddenBodies`).
    var hiddenBodies: Set<UInt32> = []
    /// The tab's renderer host, kept across tab switches and 2D/3D toggles (nil: one per view).
    var host: Board3DRendererHost? = nil
    /// The PCB tab's Flip Board (`CanvasControls.flipped`, shared with 2D): the camera turns to that side, and orbiting under the
    /// board flips it; nil (a footprint) leaves the camera alone.
    var flipped: Binding<Bool>? = nil
    @State private var error: String?
    @Binding var view: PCB3DViewState
    @Binding var explode: Double
    @Binding var started: Bool
    /// DEBUG screenshots only: stack rows hidden by name, dielectrics included.
    @State private var debugHidden: Set<PcbLayer> = []
    @State private var previousDrag = CGSize.zero
    /// A pinch is in progress: the drag it also produces must not orbit.
    @State private var pinching = false
    /// The Flip Board turn in flight and the camera it started from (a new side retargets from there).
    @State private var turning: (task: Task<Void, Never>, from: PCB3DViewState)?

    var body: some View {
        VStack(alignment:.leading) {
            HStack {
                Button("Reset 3D") { view.reset(radius:source.radiusMillimetres); if flipped?.wrappedValue == true { view = view.flipped } }
                Button("−") { view.zoom(factor:1/1.5) }.accessibilityLabel("Zoom 3D out")
                Button("+") { view.zoom(factor:1.5) }.accessibilityLabel("Zoom 3D in")
                Button("←") { view.pan(dx:-view.distance/20,dy:0) }.accessibilityLabel("Pan 3D left")
                Button("→") { view.pan(dx:view.distance/20,dy:0) }.accessibilityLabel("Pan 3D right")
                Button("↑") { view.pan(dx:0,dy:view.distance/20) }.accessibilityLabel("Pan 3D up")
                Button("↓") { view.pan(dx:0,dy:-view.distance/20) }.accessibilityLabel("Pan 3D down")
                Text("Explode").font(.caption)
                Slider(value:$explode,in:0...1).frame(maxWidth:180)
                    .accessibilityLabel("Explode layer stack").accessibilityIdentifier("3d-explode")
            }
            if let error { Text(error).foregroundStyle(.red) }
            if let progress {
                ProgressView(value: Double(progress.loaded), total: Double(max(progress.total, 1))) {
                    Text("Loading 3D models…").font(.caption)
                } currentValueLabel: {
                    Text("\(progress.loaded) of \(progress.total) models").font(.caption).monospacedDigit()
                }
                .accessibilityIdentifier("3d-progress")
            }
            // The platform pinch (iPad recognizer, Mac trackpad) reports the fingers' centre: zoom about it and pan as it moves.
            Board3DMetalView(source:source,stack:stack,frame:frame,error:$error,host:host,onPinch:{ factor,from,to,size,active in
                pinching = active
                view.pinch(factor:factor,from:(from.x,from.y),to:(to.x,to.y),width:size.width,height:size.height)
            })
                .frame(minHeight:360)
                .accessibilityLabel("PCB 3D preview. Drag to orbit, pinch to zoom; pan, reset and explode controls above.")
                .highPriorityGesture(DragGesture().onChanged { value in
                    // A pinch's fingers also move the drag: they must not orbit.
                    if !pinching {
                        view.orbit(dx:Double(value.translation.width-previousDrag.width)*0.008,
                            dy:Double(value.translation.height-previousDrag.height)*0.008)
                    }
                    previousDrag = value.translation
                }.onEnded { _ in
                    previousDrag = .zero
                    if let flipped, flipped.wrappedValue != view.showsBottom { flipped.wrappedValue = view.showsBottom }
                })
            Text("Drag to orbit · pinch to zoom · board \(source.thicknessMillimetres.formatted(.number.precision(.fractionLength(3)))) mm · \(source.stack.count) stack rows · \(source.drillHoleCount) drill holes · \(source.bodyCount) bodies (\(source.models.count) STEP)")
                .font(.caption)
            DisclosureGroup("3D limitations (\(source.issues.count))") {
                ForEach(Array(source.issues.prefix(50).enumerated()),id:\.offset) { _,issue in Text(issue).font(.caption).textSelection(.enabled) }
            }
        }
        // Flip Board (toolbar, V B) turns the camera half a turn, animated; a flip the orbit made needs no turn.
        .onChange(of: flipped?.wrappedValue) { _, side in if let side { turn(to: side) } }
        // The Orthographic Top View command replaced the camera: a turn in flight would write its old target angles over it. End the
        // turn and take the requested side's form of the new projection.
        .onChange(of: view.orthographic) {
            guard let turning else { return }
            turning.task.cancel(); self.turning = nil
            if let side = flipped?.wrappedValue, side != view.showsBottom { view = view.flipped }
        }
        .onAppear {
            // The side 2D shows, whatever 3D showed before.
            defer { if let side = flipped?.wrappedValue, side != view.showsBottom { view = view.flipped } }
            guard !started else { return }
            started = true
            view.reset(radius:source.radiusMillimetres)
            #if DEBUG
            // Screenshots: -ortho3D YES (Orthographic Top View; the deferred flip turns it to the bottom preset), then -camera3D
            if EditorSettings.store.bool(forKey:"ortho3D") { view.topView(bottom:false) }
            // -camera3D 'orbitX,orbitY,zoom,panX,panY' (radians, factor, millimetres) after the reset; -explode3D 0...1.
            if let values = EditorSettings.store.string(forKey:"camera3D")?.split(separator:",").compactMap({ Double($0) }), values.count == 5 {
                view.orbit(dx:values[0],dy:values[1]); view.zoom(factor:values[2]); view.pan(dx:values[3],dy:values[4])
            }
            explode = min(1,max(0,EditorSettings.store.double(forKey:"explode3D")))
            // -hide3DRows '("Dielectric1")' also hides dielectric rows, to look at inner planes.
            let rows = Set(EditorSettings.store.stringArray(forKey:"hide3DRows") ?? [])
            debugHidden = Set(source.stack.filter { rows.contains($0.name) }.map(\.layer))
            #endif
        }
        // A turn in flight would keep writing the retained camera after the canvas is gone (and undo a later appear's side):
        // end it now on its requested side.
        .onDisappear {
            guard let turning else { return }
            turning.task.cancel(); self.turning = nil
            if let side = flipped?.wrappedValue { view = turning.from.showsBottom == side ? turning.from : turning.from.flipped }
        }
    }
}

extension Board3DCanvas {
    /// About a quarter second to `bottom`'s side (`PCB3DViewState.flipped`), yaw the short way round. A turn in flight is
    /// cancelled and retargeted from where it is, so rapid toggles always end on the requested side.
    private func turn(to bottom: Bool) {
        let base = turning?.from ?? view, wasTurning = turning != nil
        turning?.task.cancel(); turning = nil
        guard wasTurning || view.showsBottom != bottom else { return }
        let from = view, to = base.showsBottom == bottom ? base : base.flipped
        var yaw = (to.yaw - from.yaw).truncatingRemainder(dividingBy: 2 * .pi)
        if yaw > .pi { yaw -= 2 * .pi } else if yaw < -.pi { yaw += 2 * .pi }
        let task = Task {
            for step in 1...12 {
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled else { return }
                let t = Double(step) / 12
                view.yaw = from.yaw + yaw * t; view.elevation = from.elevation + (to.elevation - from.elevation) * t
            }
            // Exactly on the target side (an orthographic top or bottom preset is recognised by its elevation).
            view.yaw = to.yaw; view.elevation = to.elevation
            turning = nil
        }
        turning = (task, base)
    }
    private var frame: PCB3DFrame {
        var frame = PCB3DFrame(view:view,explode:explode,hiddenLayers:hiddenLayers.union(debugHidden))
        frame.netColors = net.colors; frame.dimmed = net.dimmed; frame.hiddenBodies = hiddenBodies
        return frame
    }
}

/// MTKView redrawn on demand: camera, explode, visibility and net changes only re-encode; scene snapshots only add STEP instances,
/// uploaded (and the renderer first built) off the main actor by the host.
/// Frames are drawn explicitly (`MTKView.draw()`), never through the platform's display pass: on macOS that pass is dirty-rect
/// driven, so the first frame never appeared and pointer moves redrew only the region under the cursor.
@MainActor struct Board3DMetalView {
    let source: PCB3DScene
    var stack: PCB3DStackBuffers? = nil
    let frame: PCB3DFrame
    @Binding var error: String?
    /// A host that outlives the view keeps its renderer (STEP geometry and pipelines) for the next view of the same scene.
    var host: Board3DRendererHost? = nil
    /// A pinch step: zoom factor, previous and current centre and the view size (points, top-left origin), and whether it goes on.
    var onPinch: (@MainActor (Double, CGPoint, CGPoint, CGSize, Bool) -> Void)? = nil

    func makeCoordinator() -> Board3DRendererHost { host ?? Board3DRendererHost() }
    func makeView(_ host: Board3DRendererHost) -> MTKView {
        let canvas = Board3DKeyView(frame:.zero,device:MTLCreateSystemDefaultDevice())
        canvas.colorPixelFormat = .bgra8Unorm
        canvas.depthStencilPixelFormat = MetalPCB3DRenderer.depthFormat
        canvas.clearDepth = 0
        canvas.clearColor = MTLClearColor(red:0.07,green:0.07,blue:0.07,alpha:1)
        canvas.sampleCount = canvas.device?.supportsTextureSampleCount(4) == true ? 4 : 1
        canvas.isPaused = true; canvas.enableSetNeedsDisplay = false
        canvas.delegate = host
        #if !os(macOS)
        let pinch = UIPinchGestureRecognizer(target:canvas,action:#selector(Board3DKeyView.pinched))
        pinch.delegate = canvas
        canvas.addGestureRecognizer(pinch)
        #endif
        return canvas
    }
    func update(_ canvas: MTKView, _ host: Board3DRendererHost) {
        host.frame = frame
        let error = $error
        host.report = { message in if error.wrappedValue != message { error.wrappedValue = message } }
        // After a failure, nothing is retried until the scene snapshot changes, or (once a renderer exists, so a frame can
        // fail) the frame: showing the failure updates this view, which must not loop into another attempt.
        let attempt = Board3DRendererHost.Attempt(models: source.models.count, meshes: source.meshes.count, rows: source.stack.count,
                                                  frame: host.renderer == nil ? nil : frame)
        guard host.begin(attempt) else { return }
        guard let device = canvas.device else { host.fail(PCBRenderError("Metal GPU unavailable in this process/environment."), update: true); return }
        host.show(.init(source: source, stack: stack, device: device, pixelFormat: canvas.colorPixelFormat, sampleCount: canvas.sampleCount), in: canvas)
        host.redraw(canvas)
    }
}

@MainActor final class Board3DRendererHost: NSObject, MTKViewDelegate {
    private(set) var renderer: MetalPCB3DRenderer?
    /// A scene snapshot to show and how its view draws.
    struct Request: Sendable {
        let source: PCB3DScene; let stack: PCB3DStackBuffers?; let device: MTLDevice
        let pixelFormat: MTLPixelFormat; let sampleCount: Int
        var counts: [Int] { [source.models.count, source.meshes.count, source.stack.count] }
    }
    private enum Built: Sendable { case renderer(MetalPCB3DRenderer), upload(PCB3DUpload) }
    /// The renderer build or snapshot upload running off the main actor, its install on the main actor (awaited by tests),
    /// the newest snapshot asked for meanwhile, and the snapshots (counts) in flight and installed.
    private var work: Task<Result<Built, Error>, Never>?
    private(set) var installing: Task<Void, Never>?
    private var next: Request?
    private var inFlight: [Int]?
    private(set) var installed: [Int]?
    private var generation = 0
    private weak var view: MTKView?
    var frame = PCB3DFrame(view:.init())
    /// Shows the failure (nil clears it), on the next main-actor turn (never during a view update).
    var report: (@MainActor (String?) -> Void)?
    /// What an update tries to show; a failure is kept for the attempt that failed.
    struct Attempt: Equatable { var models, meshes, rows: Int; var frame: PCB3DFrame? }
    private var attempt: Attempt?
    /// The one failure state: the message shown, the attempt it belongs to, and whether a build/snapshot update failed
    /// (kept until an update succeeds) rather than a frame (cleared by a drawn frame).
    private(set) var failure: (message: String, attempt: Attempt?, update: Bool)?
    private var pending = false
    /// Frames drawn (`MTKView.draw()` calls), for tests.
    private(set) var drawCount = 0
    /// Starts an update; false while the same attempt has already failed. A new attempt clears a shown failure.
    func begin(_ next: Attempt) -> Bool {
        if let failure, failure.attempt == next { return false }
        attempt = next
        clearFailure()
        return true
    }
    /// Cancels pending work and failures; the next scene is a new build even with the same counts. A replacement may
    /// keep drawing the previous renderer until its new one is ready.
    func reset(keepingRenderer: Bool = false) {
        generation += 1; work?.cancel(); work = nil; installing = nil; next = nil; inFlight = nil; installed = nil
        if !keepingRenderer { renderer = nil }
        attempt = nil; clearFailure()
    }
    isolated deinit { work?.cancel() }

    /// Shows a snapshot: builds the renderer, or uploads the snapshot's new envelopes and STEP instances, on a background task,
    /// then installs it on the main actor and redraws (the view shows its clear colour until the first one). One at a time;
    /// snapshots arriving meanwhile coalesce into the newest. The snapshot installed, queued or in flight again does nothing;
    /// one whose upload failed is none of these, so asking again (a new attempt, such as a camera change) retries it.
    func show(_ request: Request, in view: MTKView) {
        self.view = view
        guard request.counts != (next?.counts ?? inFlight ?? installed) else { return }
        next = request
        if installing == nil { start() }
    }
    private func start() {
        guard let request = next else { return }
        next = nil; inFlight = request.counts
        let previous = installed == nil ? nil : renderer?.upload, generation = generation
        let work = Task.detached(priority: .userInitiated) { () -> Result<Built, Error> in
            Result {
                if let previous { return .upload(try MetalPCB3DRenderer.prepare(request.source, after: previous, device: request.device)) }
                return .renderer(try MetalPCB3DRenderer(scene: request.source, stack: request.stack, device: request.device,
                                                        pixelFormat: request.pixelFormat, sampleCount: request.sampleCount))
            }
        }
        self.work = work
        installing = Task { [weak self] in
            let result = await work.value
            guard let self, generation == self.generation else { return }
            self.work = nil; installing = nil; inFlight = nil
            switch result {
            case let .success(built):
                if case let .renderer(value) = built { renderer = value }
                if case let .upload(upload) = built { renderer?.apply(upload) }
                // The newest snapshot is on screen: an older build or upload failure no longer holds.
                installed = request.counts
                if failure?.update == true { clearFailure() }
            case let .failure(error): if !(error is CancellationError) { fail(error, update: true) }
            }
            if next != nil { start() } else if let view { redraw(view) }
        }
    }
    private func clearFailure() {
        guard failure != nil else { return }
        failure = nil
        let report = report
        Task { @MainActor in report?(nil) }
    }
    func fail(_ error: Error, update: Bool = false) {
        let message = "3D view failed: \(error)"
        guard failure == nil else { return }
        // With a renderer (a frame or snapshot update failed) the failure belongs to the current frame too; a build, to the scene only.
        failure = (message, attempt.map { var failed = $0; failed.frame = renderer == nil ? nil : frame; return failed }, update)
        let report = report
        Task { @MainActor in report?(message) }
    }
    /// One full frame on the next main-actor turn, however many changes arrive before it (a drag sends many).
    func redraw(_ view: MTKView) {
        guard !pending else { return }
        pending = true
        Task { @MainActor [weak self, weak view] in
            self?.pending = false
            guard let self, let view, view.drawableSize.width > 0, view.drawableSize.height > 0 else { return }
            self.drawCount += 1
            view.draw()
        }
    }
    /// The first layout and every resize: the view was empty (zero size at creation) or stale.
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { redraw(view) }
    func draw(in view: MTKView) {
        guard let renderer, let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable else { return }
        let size = view.drawableSize
        // A drawn frame clears only a frame failure: after a failed snapshot update it shows the older, incomplete scene.
        do { try renderer.render(pass,drawable:drawable,frame:frame,width:size.width,height:size.height); if failure?.update == false { clearFailure() } }
        catch { fail(error) }
    }
}

#if os(macOS)
extension Board3DMetalView: NSViewRepresentable {
    func makeNSView(context: Context) -> MTKView { makeView(context.coordinator) }
    func updateNSView(_ canvas: MTKView,context: Context) {
        (canvas as? Board3DKeyView)?.onKey = context.environment.canvasKey; (canvas as? Board3DKeyView)?.onPinch = onPinch
        update(canvas,context.coordinator)
    }
}
#else
extension Board3DMetalView: UIViewRepresentable {
    func makeUIView(context: Context) -> MTKView { makeView(context.coordinator) }
    func updateUIView(_ canvas: MTKView,context: Context) {
        (canvas as? Board3DKeyView)?.onKey = context.environment.canvasKey; (canvas as? Board3DKeyView)?.onPinch = onPinch
        update(canvas,context.coordinator)
    }
}
#endif

/// The 3D canvas takes the keyboard as the 2D one does, for Altium's canvas keys without a modifier (`EditorCommand.sequence`:
/// 2 goes back to 2D, editor-ux F13). On appearing it takes the keyboard from the 2D canvas it replaces, or from the window.
final class Board3DKeyView: MTKView {
    var onKey: (@MainActor (String, CGPoint?) -> Bool)?
    var onPinch: (@MainActor (Double, CGPoint, CGPoint, CGSize, Bool) -> Void)?
    #if os(macOS)
    /// Trackpad pinch: zooms about the pointer, which is the centre on a trackpad.
    override func magnify(with event: NSEvent) {
        let p = convert(event.locationInWindow,from:nil), at = CGPoint(x:p.x,y:bounds.height-p.y)
        onPinch?(1+event.magnification,at,at,bounds.size,!(event.phase == .ended || event.phase == .cancelled))
    }
    override var acceptsFirstResponder: Bool { true }
    /// The click that brings the window back works fully, as on the 2D canvas (I5).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window, window.firstResponder === window || window.firstResponder is BoardCanvasView { window.makeFirstResponder(self) }
    }
    override func keyDown(with event: NSEvent) {
        // Esc closes an open letter popup (shown over the 3D view too).
        if event.keyCode == 53, onKey?("\u{1B}",nil) == true { return }
        guard event.modifierFlags.isDisjoint(with:[.command,.control,.option]),
              let key = CanvasPointer.canvasKey(event.charactersIgnoringModifiers,delete:false,shift:event.modifierFlags.contains(.shift)),
              onKey?(key,nil) == true else { super.keyDown(with:event); return }
    }
    #else
    private var pinchScale = 1.0, pinchCentre = CGPoint.zero
    /// Two-finger pinch: each change zooms by the scale step about the previous centre and pans to the current one.
    @objc func pinched(_ pinch: UIPinchGestureRecognizer) {
        let centre = pinch.location(in:self)
        switch pinch.state {
        case .began: pinchScale = 1; pinchCentre = centre; onPinch?(1,centre,centre,bounds.size,true)
        case .changed: onPinch?(pinch.scale/pinchScale,pinchCentre,centre,bounds.size,true); pinchScale = pinch.scale; pinchCentre = centre
        default: onPinch?(1,pinchCentre,pinchCentre,bounds.size,false)
        }
    }
    override var canBecomeFirstResponder: Bool { true }
    override func didMoveToWindow() { super.didMoveToWindow(); if window != nil { becomeFirstResponder() } }
    override func pressesBegan(_ presses: Set<UIPress>,with event: UIPressesEvent?) {
        guard let key = presses.first?.key,key.modifierFlags.isDisjoint(with:[.command,.control,.alternate]),
              let c = key.keyCode == .keyboardEscape ? "\u{1B}" : BoardCanvasView.canvasKey(key,delete:false),onKey?(c,nil) == true else { super.pressesBegan(presses,with:event); return }
    }
    #endif
}

#if !os(macOS)
// The pinch runs alongside SwiftUI's orbit drag, which `pinching` silences (as the 2D canvas, MetalBoardCanvas.swift:1310).
extension Board3DKeyView: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
#endif

/// A PCB or footprint tab's 3D view with its building and failure states (`Board3DBuild`).
struct Board3DPane: View {
    @Bindable var build: Board3DBuild
    let hiddenLayers: Set<PcbLayer>
    var net: (colors: [SIMD4<Float>], dimmed: Bool) = ([], false)
    var hiddenBodies: Set<UInt32> = []
    var flipped: Binding<Bool>? = nil
    var body: some View {
        Group {
            if let scene = build.scene {
                Board3DCanvas(source: scene, stack: build.stack, progress: build.progress, hiddenLayers: hiddenLayers, net: net,
                              hiddenBodies: hiddenBodies, host: build.host, flipped: flipped, view: $build.view, explode: $build.explode, started: $build.cameraInitialized)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { build.canvasSize = $0 }.padding()
            } else if let error = build.error {
                ContentUnavailableView("3D Unavailable", systemImage: "exclamationmark.triangle", description: Text(error))
            } else {
                ProgressView("Building 3D view…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) {
            if build.scene != nil, let error = build.error { Text(error).foregroundStyle(.red).padding().clearOfRail() }
        }
        .modifier(LetterPopupOverlay())
        #if os(iOS)
        .overlay(alignment: .bottom) { CommandCapsule().clearOfRail() }
        #endif
    }
}
