import SwiftUI
import Metal
import QuartzCore
import SwiftiumDerived
import SwiftiumModel
import SwiftiumRender
import SwiftiumSession
import SwiftiumEditor
import SwiftiumEditorPCB
#if os(macOS)
import AppKit
typealias PlatformView = NSView
#else
import UIKit
typealias PlatformView = UIView
#endif

/// The app part of `CanvasControls`: its Metal renderer build and frame-rate samples.
extension CanvasControls {
    /// `retainedRenderer`'s build, typed.
    var retainedBuild: RendererBuild? { retainedRenderer?.build as? RendererBuild }
    /// Frame-rate overlay samples; not observed, so recording a frame never invalidates SwiftUI (which would request another frame).
    var frames: FrameStats {
        if let frames = framesSlot as? FrameStats { return frames }
        let frames = FrameStats(); framesSlot = frames; return frames
    }
}

/// A scene's Metal renderer (buffers, glyph atlas) built on a background task, so showing a tab never builds it on the main
/// actor; the canvas installs it when done. Dropping the build (tab closed, newer scene revision) cancels it.
@MainActor final class RendererBuild {
    /// The renderer of the whole scene.
    let task: Task<MetalPCBRenderer, Error>
    /// A staged open's earlier renderers (`MetalPCBRenderer.openStages`), each patching the one before (`task` the last one);
    /// a canvas draws each as it is built, their pending layers drawing nothing. Dropped once `task`'s renderer is installed.
    private(set) var stages: [Task<MetalPCBRenderer, Error>]
    /// Set once a canvas installed `task`'s renderer, so a canvas shown again installs it in the same turn (no placeholder frame).
    var renderer: MetalPCBRenderer?
    /// `canvas.renderer`: open from the start of a scene build until a canvas installs its first renderer (a staged open's first stage).
    var span: Perf.Span?
    /// `PerfPhase` mark from the build's start to the canvas installing it (Debug timing tests only).
    var total: PerfPhase.Mark?
    /// `patching`: the renderer drawn, whose unchanged layer groups the build reuses (DF-225). `view`: a tab's first build, staged
    /// by what it shows.
    init(scene: PCBScene, patching previous: MetalPCBRenderer? = nil, view: PCBViewState? = nil) {
        span = Perf.begin("canvas.renderer")
        let layers = view.map { MetalPCBRenderer.openStages(of: scene, view: $0) } ?? []
        total = PerfPhase.begin("canvas.renderer.total")
        guard layers.count > 1 else {
            stages = []
            task = Task.detached(priority: .userInitiated) {
                let phase = PerfPhase.begin("canvas.renderer.init")
                let renderer = try MetalPCBRenderer(scene: scene, textPreparation: .interactive, patching: previous)
                phase.end(); return renderer
            }
            return
        }
        var tasks: [Task<MetalPCBRenderer, Error>] = []
        for only in layers {
            let before = tasks.last
            tasks.append(Task.detached(priority: .userInitiated) { try MetalPCBRenderer(scene: scene, textPreparation: .interactive, patching: try await before?.value, only: only) })
        }
        task = tasks.removeLast(); stages = tasks
    }
    init(task: Task<MetalPCBRenderer, Error>) { self.task = task; stages = [] }
    func dropStages() { stages = [] }
    deinit { task.cancel(); for stage in stages { stage.cancel() }; span?.end(discarded: true) }
}

/// Rendered frames over the last second, as the frame-rate overlay shows them. Rendering is on demand, so an idle canvas reads 0 fps.
@MainActor final class FrameStats {
    private var samples: [(time: CFTimeInterval, milliseconds: Double)] = []
    private var lastMilliseconds = 0.0
    private(set) var drawCalls = 0
    private(set) var backend = "Metal"

    /// One finished frame: its CPU + GPU (Metal) or whole render (Core Graphics) time and the draw calls it encoded.
    func record(milliseconds: Double, drawCalls: Int, backend: String) {
        let now = CACurrentMediaTime()
        samples.removeAll { now - $0.time > 1 }
        samples.append((now, milliseconds)); lastMilliseconds = milliseconds; self.drawCalls = drawCalls; self.backend = backend
    }

    /// Idle (no frame in the last second): 0 fps with the last frame's time.
    var summary: (fps: Int, average: Double, worst: Double, drawCalls: Int, backend: String) {
        let now = CACurrentMediaTime(), recent = samples.filter { now - $0.time <= 1 }.map(\.milliseconds)
        let last = lastMilliseconds
        return (recent.count, recent.isEmpty ? last : recent.reduce(0, +) / Double(recent.count), recent.max() ?? last, drawCalls, backend)
    }
}

/// An action's interval to the next presented frame (`key.frame`, `commit.frame`); a newer action or a 5 s timeout (no frame
/// drawn, nothing changed) ends it as discarded, so intervals never dangle. A frame ends it only if it was encoded after the action
/// began (`end(ifBegunBy:)`). A `held` span (an async commit) cannot be ended by any frame until `rearm()` releases it when the
/// commit returns; only frames encoded after that end it (one of the old scene encoded just after could still end it before the
/// scene rebuild lands). A frame of another canvas window still ends it, so profile with one board window. On iOS no
/// presented handler is hooked up, so spans there always end discarded.
@MainActor enum FrameSpan {
    private static var open: Perf.Span?
    private static var held = false
    /// Counts `begin`s; a frame encoded at generation `g` ends only a span begun at or before `g`.
    private(set) static var generation = 0
    static func begin(_ name: StaticString, held: Bool = false) {
        open?.end(discarded: true); open = Perf.begin(name); self.held = held; arm()
    }
    /// Releases a held span (a newer span is left alone), counts only frames encoded from now on for it, and restarts its 5 s timeout.
    static func rearm() { guard held else { return }; held = false; arm() }
    private static func arm() {
        guard open != nil else { return }
        generation += 1
        let mine = generation
        Task { try? await Task.sleep(for: .seconds(5)); if mine == generation { open?.end(discarded: true); open = nil } }
    }
    static func end(ifBegunBy encoded: Int) { guard !held, generation <= encoded else { return }; open?.end(); open = nil }
}

#if os(macOS)
struct MetalBoardCanvas: NSViewRepresentable {
    let scene: PCBScene?
    let controls: CanvasControls
    let revision: Int
    @Environment(\.canvasKey) private var canvasKey
    @Environment(\.canvasTrailingInset) private var trailingInset
    @AppStorage(DisplaySettings.paletteKey, store: EditorSettings.store) private var palette = PCBPalette.altium
    @AppStorage(DisplaySettings.netNamesKey, store: EditorSettings.store) private var netNames = true
    func makeNSView(context: Context) -> BoardCanvasView { controls.palette = palette; controls.trailingInset = Double(trailingInset); controls.netNamesEnabled = netNames; let view = BoardCanvasView(scene:scene,controls:controls,revision:revision); view.onKey = canvasKey; return view }
    func updateNSView(_ view: BoardCanvasView,context: Context) { view.onKey = canvasKey; controls.palette = palette; controls.trailingInset = Double(trailingInset); controls.netNamesEnabled = netNames; if let scene { view.show(scene,revision:revision) }; view.update(controls) }
    static func dismantleNSView(_ view: BoardCanvasView,coordinator: ()) { view.stop() }
}
#else
struct MetalBoardCanvas: UIViewRepresentable {
    let scene: PCBScene?
    let controls: CanvasControls
    let revision: Int
    @Environment(\.canvasKey) private var canvasKey
    @Environment(\.canvasTrailingInset) private var trailingInset
    @AppStorage(DisplaySettings.paletteKey, store: EditorSettings.store) private var palette = PCBPalette.altium
    @AppStorage(DisplaySettings.netNamesKey, store: EditorSettings.store) private var netNames = true
    func makeUIView(context: Context) -> BoardCanvasView { controls.palette = palette; controls.trailingInset = Double(trailingInset); controls.netNamesEnabled = netNames; let view = BoardCanvasView(scene:scene,controls:controls,revision:revision); view.onKey = canvasKey; return view }
    func updateUIView(_ view: BoardCanvasView,context: Context) { view.onKey = canvasKey; controls.palette = palette; controls.trailingInset = Double(trailingInset); controls.netNamesEnabled = netNames; if let scene { view.show(scene,revision:revision) }; view.update(controls) }
    static func dismantleUIView(_ view: BoardCanvasView,coordinator: ()) { view.stop() }
}
#endif

/// Quantized visible cells keep a sub-cell pan from rebuilding overlay buffers.
/// The visible grid: the snap spacing times a power of ten, the finest at least 8 points apart, so every line drawn is a
/// line of the snap grid from the origin (as Altium's); every tenth line is a major one, which shows the spacing at any zoom.
struct CanvasGridKey: Equatable {
    let minX,maxX,minY,maxY,step: Double
    init?(spacing: Double?,unit: Double,a: ScenePoint,b: ScenePoint) {
        guard let spacing,spacing > 0,spacing.isFinite,unit > 0,unit.isFinite else { return nil }
        var step = spacing
        while step < unit*8 && step.isFinite { step *= 10 }
        guard step.isFinite,[a.x,a.y,b.x,b.y].allSatisfy(\.isFinite) else { return nil }
        let x1 = floor(min(a.x,b.x)/step),x2 = ceil(max(a.x,b.x)/step),y1 = floor(min(a.y,b.y)/step),y2 = ceil(max(a.y,b.y)/step)
        guard x2-x1 < 1000,y2-y1 < 1000 else { return nil }
        minX = x1; maxX = x2; minY = y1; maxY = y2; self.step = step
    }
}

@MainActor final class BoardCanvasView: PlatformView, @preconcurrency CAMetalDisplayLinkDelegate {
    private let metal = CAMetalLayer()
    /// The scene drawn; a newer revision replaces it once its renderer is built (`show`). An empty placeholder until the first.
    private(set) var scene: PCBScene
    private var revision: Int?
    private let controls: CanvasControls
    private(set) var renderer: MetalPCBRenderer?
    /// The renderer's build (the tab's retained one, or this canvas's own) and the wait for it; until the first is installed the
    /// layer shows the canvas background. nil until the canvas has a scene: no camera request is consumed, no click or key is taken.
    private var build: RendererBuild?
    private var waiting: Task<Void, Never>?
    /// The newest revision's build failure, shown until a later build installs: frames of the older renderer still drawn
    /// must not clear it.
    private(set) var buildError: String?
    private var stopped = false
    /// Presses, the rectangle, Escape and the iPad gestures; this view converts the events and performs its actions (`perform`).
    private var pointer = CanvasPointer()
    private var link: CAMetalDisplayLink?
    /// The camera, its viewport and the fit/zoom/focus requests applied (`CanvasCamera`).
    private var lens = CanvasCamera()
    private(set) var camera: PCBViewState { get { lens.view } set { lens.view = newValue } }
    var viewportReady: Bool { lens.ready }
    private var inFlight = 0
    private(set) var completedFrames = 0
    private var keyboardRevision = 0
    /// An overlay drawn above the board: its objects (the simulator's Core Graphics fallback draws them) and their Metal batch
    /// (`MetalOverlayBatch`), set only when they change: the selection's tint once per selection, its decorations and the
    /// guides on selection or zoom (never on pan), the edit overlay per edit revision, the grid per visible cells, the net
    /// labels (a renderer, vector text) per viewport, the rubber band per drag point. No renderer is built for any of them (editor rule: during a
    /// gesture only the overlay batches and the hide mask change).
    @MainActor private struct Overlay {
        private(set) var objects: [PCBSceneObject] = []
        private(set) var batch: MetalOverlayBatch?
        private var pending = false
        /// Stores the objects only: the batch encodes them in `flush`, which runs in the draw path (`MetalOverlayBatch.set` rule).
        mutating func set(_ objects: [PCBSceneObject], device: MTLDevice?) {
            self.objects = objects
            if device == nil { batch = nil }
            pending = device != nil
        }
        /// Objects set before the renderer (its device) was installed get their batch at the next flush.
        mutating func attach(_ device: MTLDevice) { if batch == nil, !objects.isEmpty { pending = true } }
        mutating func flush(device: MTLDevice?) {
            guard pending, let device else { return }
            pending = false
            if batch == nil { batch = MetalOverlayBatch(device: device) }
            batch?.set(objects)
        }
    }
    private var placementShown: SceneBounds?
    private var selectionTint = Overlay(), selectionDecorations = Overlay(), editGeometry = Overlay(), selectionGuides = Overlay()
    private var schematicEditGeometry = Overlay(), gridOverlay = Overlay(), rubberBand = Overlay(), liveOverlay = Overlay()
    /// The snap marker (`CanvasControls.snapMarker`) in its own overlay, set per marker or zoom change only: a hover or drag sample
    /// that moves it rebuilds neither the edit overlay nor the guides (pcb-snap N1). Nil key: set it again.
    private var snapMarkerOverlay = Overlay()
    private var snapMarkerKey: (point: ScenePoint?, guides: [ScenePoint], unit: Double, flash: Double)?
    /// The marker's radar pulse: the point it landed on and when; frames keep coming while it plays.
    private var snapFlash: (point: ScenePoint?, start: CFTimeInterval) = (nil, 0)
    private var snapFlashing = false
    private(set) var snapMarkerBuildCount = 0
    private var selectionKey: (revision: Int, unit: Double) = (-1, 0)
    /// drc-view U2: the live markers as Spotlight bubbles (`ViolationBubbles`, at most 22) in `liveOverlay`, clustered again only
    /// when the markers, the clue toggle, the focus, the zoom or the pan change, never on a frame without one.
    private var liveGuide: (markers: [ViolationMarker], rect: SceneBounds, unit: Double, document: DocumentID?, view: ViolationBubbles.View)?
    /// The focused violation's beacon in its own overlay, set per beacon or zoom change and per frame while its ripple plays.
    private var beaconOverlay = Overlay()
    private var beaconKey: (beacon: ViolationBeacon?, unit: Double, ripple: Double)?
    private var beaconFlash: (beacon: ViolationBeacon?, start: CFTimeInterval) = (nil, 0)
    private var beaconRippling = false
    static let beaconRippleSeconds = 0.6
    private var gridKey: CanvasGridKey?
    private var gridUnit = -1.0
    private var editRevision = -1
    /// The edit overlay and selection drawn, what the overlay shows instead (`hiddenShown`, the renderers' hide mask: set with
    /// the overlay, so a moved object never shows at both places nor at neither) and the revision of the scene drawn (G4,
    /// `CanvasControls.sceneRevision`).
    private(set) var editShown: [PCBSceneObject] = []
    private(set) var hiddenShown: Set<SceneIdentity> = []
    private(set) var selectionShown: SelectionOverlay?
    private(set) var drawnRevision: Int?
    private(set) var gridBuildCount = 0
    private(set) var selectionTintBuildCount = 0
    private(set) var selectionDecorationBuildCount = 0
    private(set) var editGeometryBuildCount = 0
    private(set) var liveGuideBuildCount = 0
    /// The scene objects in `controls.netColors`, recoloured, and their Metal renderer: rebuilt only when the net, the overrides
    /// or the scene change (`netRevision`); layer visibility applies when drawing.
    let netPublication = CanvasOverlayPublication<MetalPCBRenderer>()
    var netOverlay: PCBScene? { netPublication.overlay }
    private var textSubscriptions: [ObjectIdentifier: (renderer: MetalPCBRenderer, token: UUID)] = [:]
    private(set) var textReadyFrameRequests = 0
    /// The net labels drawn (nil without any) and their renderer, built off the main actor with the labels (they follow pan and
    /// zoom, never a gesture).
    private(set) var netLabelOverlay: PCBScene?
    private var netLabelRenderer: MetalPCBRenderer?
    private var netLabelCandidates: (bounds: SceneBounds, objects: [PCBSceneObject])?
    private(set) var netLabelCandidateQueryCount = 0
    private(set) var netLabelBufferBuildCount = 0
    private var netLabelBounds: SceneBounds?
    private var netLabelKey: (revision: Int, unit: Double, flipped: Bool, palette: PCBPalette, net: Int, layer: PcbLayer?)?
    private(set) var netLabelBuildCount = 0
    private(set) var netLabelBuild: Task<Void, Never>?
    private var netLabelGeneration = 0
    // Publish each running viewport; coalesce new pans into the next viewport instead of cancelling it.
    private var netLabelAgain = false
    private(set) var netLabelPublishedBounds: SceneBounds?
    private(set) var netLabelPublicationCount = 0
    #if targetEnvironment(simulator)
    /// The simulator cannot compile the Darken framebuffer-fetch pipeline; Core Graphics draws the same scene and camera instead.
    let fallback = CALayer()
    private var usesFallback = false
    /// The Core Graphics render in flight (off the main actor) and whether the camera changed meanwhile.
    private var fallbackRender: Task<Void, Never>?
    private var fallbackAgain = false
    #endif
    /// Altium canvas keys without a modifier (`EditorCommand.sequence` keys); true when consumed. A click first closes an
    /// open letter popup (the key Esc) and does nothing else.
    var onKey: (@MainActor (String, CGPoint?) -> Bool)?
    #if !os(macOS)
    /// A hardware key's canvas key, Shift kept: UIKit's charactersIgnoringModifiers drops Shift too (Shift-= is "+" only in
    /// `characters`).
    static func canvasKey(_ key: UIKey, delete: Bool) -> String? {
        let shift = key.modifierFlags.contains(.shift)
        return CanvasPointer.canvasKey(shift ? key.characters : key.charactersIgnoringModifiers,delete:delete,shift:shift)
    }
    #endif
    var rectangleEnclosing: Bool { pointer.rectangleEnclosing }
    private(set) var rectangleBounds: SceneBounds?

    func beginRectangle(_ point: CGPoint, extending: Bool) -> Bool {
        pointer.beginRectangle(point, extending: extending, measuring: controls.measurement.active) { rectangleBegins($0) }
    }
    func updateRectangle(_ point: CGPoint) { perform(pointer.updateRectangle(point)) }
    func endRectangle(_ point: CGPoint) { perform(pointer.endRectangle(point)) }
    func cancelRectangle() { perform(pointer.cancelRectangle()) }
    private func rectangleBegins(_ point: CGPoint) -> Bool { controls.onRectangleBegin?(world(point), camera.ticksPerPixel * metal.contentsScale) == true }
    private func editBegins(_ point: CGPoint, detached: Bool) -> Bool {
        controls.onEditBegin?(world(point), camera.ticksPerPixel * metal.contentsScale, detached) ?? false
    }
    /// Performs `pointer`'s actions in order.
    private func perform(_ actions: [CanvasPointer.Action]) {
        for action in actions {
            switch action {
            case let .pan(delta): move(delta.x, delta.y)
            case let .band(start, point, enclosing): drawBand(from: start, to: point, enclosing: enclosing)
            case let .rectangle(enclosing, extending): if let rectangleBounds { controls.onRectangle?(rectangleBounds, enclosing, extending) }
            case .clearBand:
                rectangleBounds = nil
                if !rubberBand.objects.isEmpty { rubberBand.set([], device: renderer?.device); requestFrame() }
            case let .editChange(point): controls.onEditChange?(world(point))
            case let .editEnd(point): controls.onEditEnd?(world(point))
            case .editCancel: controls.onEditCancel?()
            case let .hover(point): hover(point)
            case let .pick(point, extend): pick(point, extend: extend)
            case let .probe(point): probe(point)
            case .open: open()
            case .cancelMeasurement: controls.measurement.cancel(); requestFrame()
            case .deselect: controls.onDeselect?()
            case let .panRecognizer(enabled):
                #if os(macOS)
                _ = enabled
                #else
                panRecognizer?.isEnabled = enabled
                #endif
            }
        }
    }
    /// The rubber band: a one-point outline and a faint fill in the world rectangle, pixel-sized objects in their own batch.
    private func drawBand(from start: CGPoint, to point: CGPoint, enclosing: Bool) {
        let a = world(start), b = world(point)
        let box = SceneBounds(minX: min(a.x, b.x), minY: min(a.y, b.y), maxX: max(a.x, b.x), maxY: max(a.y, b.y))
        rectangleBounds = box
        let line = enclosing ? SceneColor(red: 0.1, green: 0.4, blue: 1) : SceneColor(red: 0, green: 0.7, blue: 0.25)
        let fill = SceneColor(red: line.red, green: line.green, blue: line.blue, alpha: 0.12), identity = SceneIdentity.schematic(.init(scene.document, 0)!)
        let corners = [ScenePoint(x: box.minX, y: box.minY), .init(x: box.maxX, y: box.minY), .init(x: box.maxX, y: box.maxY), .init(x: box.minX, y: box.maxY)]
        var objects = [PCBSceneObject(identity: identity, layer: .schematic, geometry: .polygon(contours: [corners], mesh: .init(vertices: corners, indices: [0, 1, 2, 0, 2, 3])), color: fill)]
        for (p, q) in zip(corners, corners.dropFirst() + [corners[0]]) {
            var edge = PCBSceneObject(identity: identity, layer: .schematic, geometry: .track(start: p, end: q, width: overlayScale), color: line)
            edge.pixelSized = true; objects.append(edge)
        }
        rubberBand.set(objects, device: renderer?.device)
        requestFrame()
    }
    /// Device pixels per view point for pixel-sized overlay objects (the Core Graphics fallback draws at point resolution).
    private var overlayScale: Double {
        #if targetEnvironment(simulator)
        if usesFallback { return 1 }
        #endif
        return Double(metal.contentsScale)
    }
    #if !os(macOS)
    private weak var panRecognizer: UIPanGestureRecognizer?
    /// Long-press menus lift this point-sized view instead of the whole canvas.
    private let menuAnchor = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    #endif
    #if os(macOS)
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    /// The click that brings the app or window back works fully (as Altium): without this AppKit swallows it, so a drag pans
    /// (a scroll or right drag needs no click) but the canvas has no focus and zoom keys and the chord do nothing (I5).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// A right press takes the keyboard as a left one does (AppKit only focuses a view on the left press), never from a text field.
    private func takeKeyboard() { if let window, window.firstResponder !== self, !(window.firstResponder is NSText) { window.makeFirstResponder(self) } }
    /// No scene yet: every click, drag, wheel and pinch goes past the canvas.
    override func hitTest(_ point: NSPoint) -> NSView? { build == nil ? nil : super.hitTest(point) }
    /// Takes the keyboard on appearing (a tab shown, the 3D view it replaces, editor-ux F13), from the navigator's list too so
    /// ⌘A, Delete and the letter keys reach the editor (I6); never from a text field.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if controls.automaticallyFocusesKeyboard, let window, !(window.firstResponder is NSText) { window.makeFirstResponder(self) }
        if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor); self.flagsMonitor = nil }
        // ⌥ pressed or released with the pointer at rest, whoever holds the keyboard (a search field too): the viewer reads the
        // pointer again through the current camera (the sheet's live net highlight, I6).
        if let number = window?.windowNumber, !stopped {
            flagsMonitor = NSEvent.addLocalMonitorForEvents(matching:.flagsChanged) { [weak self] event in
                if event.windowNumber == number { MainActor.assumeIsolated { self?.modifiersChanged() } }
                return event
            }
        }
    }
    private var flagsMonitor: Any?
    func modifiersChanged() {
        let p = window.map { convert($0.mouseLocationOutsideOfEventStream,from:nil) }.flatMap { bounds.contains($0) && lens.drawable ? world($0) : nil }
        guard p != nil || controls.cursor != nil else { return }
        controls.cursor = p; controls.hoverTicksPerPoint = camera.ticksPerPixel * metal.contentsScale; controls.onHover?(p)
    }
    #endif
    /// `revision` identifies the scene within its tab (`CanvasControls.retainedRenderer`); nil builds a renderer of its own. No
    /// `scene` (a document tab still opening): the background until `show` brings the first.
    init(scene: PCBScene?, controls: CanvasControls, revision: Int? = nil) {
        self.scene = scene ?? PCBScene(objects: [], layers: [], bounds: .init(minX: 0, minY: 0, maxX: 0, maxY: 0), document: DocumentID()); self.controls = controls
        keyboardRevision = controls.keyboardRequest
        super.init(frame: .zero)
        controls.onCanvasCancel = { [weak self] in self?.cancelGesture() }
        #if os(macOS)
        wantsLayer = true; layer = metal
        setAccessibilityElement(true); setAccessibilityLabel(controls.accessibilityName); setAccessibilityHelp(controls.accessibilityHint ?? "Drag or scroll to pan. Pinch to zoom. Layer and view controls are above the canvas.")
        #else
        layer.addSublayer(metal)
        isAccessibilityElement = true; accessibilityLabel = controls.accessibilityName; accessibilityHint = controls.accessibilityHint ?? "Drag to pan and pinch to zoom. Layer and view controls are above the canvas."
        let pan = UIPanGestureRecognizer(target:self,action:#selector(pan(_:))); panRecognizer = pan; addGestureRecognizer(pan)
        let rectangle = UILongPressGestureRecognizer(target: self, action: #selector(rectangle(_:)))
        rectangle.delegate = self; rectangle.minimumPressDuration = 0.4; addGestureRecognizer(rectangle)
        addGestureRecognizer(UIPinchGestureRecognizer(target:self,action:#selector(pinch(_:))))
        // The single tap selects at once and the double tap then opens the selection: they recognize together (no failure
        // requirement, so no delay), else the first tap's recognition would fail the double tap.
        let single = UITapGestureRecognizer(target:self,action:#selector(tap(_:))), double = UITapGestureRecognizer(target:self,action:#selector(open(_:)))
        double.numberOfTapsRequired = 2; single.delegate = self; double.delegate = self
        addGestureRecognizer(single); addGestureRecognizer(double)
        addGestureRecognizer(UIHoverGestureRecognizer(target:self,action:#selector(hovered(_:))))
        addInteraction(UIContextMenuInteraction(delegate: self))
        menuAnchor.isUserInteractionEnabled = false; addSubview(menuAnchor)
        #endif
        metal.pixelFormat = .bgra8Unorm; metal.framebufferOnly = true
        showBackground()
        if let scene { start(scene, revision: revision) }
    }
    /// The canvas's first scene, at `init` or when it was mounted empty: the tab's retained build or a staged one, the tab's camera.
    private func start(_ scene: PCBScene, revision: Int?) {
        self.scene = scene; self.revision = revision
        var reusing = false
        let started: RendererBuild
        if let revision, let kept = controls.retainedRenderer, kept.revision == revision, let reused = controls.retainedBuild { started = reused; reusing = true; Perf.event("canvas.renderer.reused") }
        else if let revision, let prepared = controls.preparedRenderers[revision] as? RendererBuild { started = prepared; controls.retainedRenderer = (revision, prepared); Perf.event("canvas.renderer.reused") }
        else if let revision {
            // A tab's board shows early: its visible copper first, then the overlays, the other layers, the hidden ones.
            var shown = PCBViewState(); shown.hiddenLayers = controls.hiddenLayers; shown.currentLayer = controls.currentLayer; shown.singleLayer = controls.singleLayer
            started = RendererBuild(scene: scene, view: shown)
            controls.retainedRenderer = (revision, started)
        } else { started = RendererBuild(scene: scene) }
        build = started
        lens.restore(controls, document: scene.document)
        controls.drawnRevision = -1
        // A tab shown again reuses the build of the revision it showed: no -1 turn before that revision is published again (one
        // body less per tab switch; the simulator's fallback publishes it a turn later).
        if !(reusing && controls.installedRevision == revision) { publishInstalled(-1) }
        wait(for: started, scene: scene)
    }
    /// Editor-ux F7: a newer revision of the scene (an edit) is shown once its renderer is built; until then the canvas keeps
    /// drawing the scene it has, never the bare background (a new canvas per revision flashed the palette's background, black).
    func show(_ scene: PCBScene, revision: Int) {
        guard !stopped else { return }
        guard let build else { start(scene, revision: revision); return }
        guard revision != self.revision else { return }
        let phase = PerfPhase.begin("canvas.show"); defer { phase.end() }
        if self.revision != nil { dismissChooser() }
        self.revision = revision
        let next: RendererBuild
        if let kept = controls.retainedRenderer, kept.revision == revision, let reused = controls.retainedBuild { next = reused; Perf.event("canvas.renderer.reused") }
        else if let prepared = controls.preparedRenderers[revision] as? RendererBuild { next = prepared; controls.retainedRenderer = (revision, next); Perf.event("canvas.renderer.reused") }
        else { next = RendererBuild(scene: scene, patching: renderer); controls.retainedRenderer = (revision, next) }
        // A staged open still building: the newer build patches the stage drawn and builds its pending layers.
        if build !== next, !build.stages.isEmpty, build.renderer == nil { build.task.cancel(); for stage in build.stages { stage.cancel() } }
        #if targetEnvironment(simulator)
        // Core Graphics keeps the last image until the new scene's is drawn.
        if usesFallback { next.span?.end(discarded: true); next.span = nil; next.total?.end(); next.total = nil; waiting?.cancel(); adopt(scene); self.build = next; drawnRevision = revision; publishInstalled(revision); selectionKey = (-1, 0); editRevision = -1; snapMarkerKey = nil; netLabelBounds = nil; rebuildNetOverlay(replacingScene: true); requestFrame(); return }
        #endif
        wait(for: next, scene: scene)
    }
    /// Installs `build`'s renderer with `scene` when it is done (at once when it is); a newer wait supersedes this one.
    private func wait(for build: RendererBuild, scene: PCBScene) {
        waiting?.cancel()
        if let renderer = build.renderer { install(renderer, of: build, scene: scene); return }
        // The task handles only: waiting must not keep the build alive once its tab drops it.
        let task = build.task, stages = build.stages
        waiting = Task { [weak self, weak build] in
            do {
                for stage in stages {
                    let renderer = try await stage.value
                    guard !Task.isCancelled, let build else { return }
                    self?.install(renderer, of: build, scene: scene, last: false)
                }
                let renderer = try await task.value
                guard !Task.isCancelled, let build else { return }
                self?.install(renderer, of: build, scene: scene)
            }
            catch is CancellationError {}
            catch { if !Task.isCancelled { build?.span?.end(discarded: true); build?.span = nil; self?.useFallback(or: error, scene: scene) } }
        }
    }
    /// Starts drawing with the built renderer (display link, first frame), or replaces the scene and renderer drawn; overlays get
    /// their renderers on its GPU. A staged open's earlier stages (not `last`) are drawn the same way, never retained as the build's.
    private func install(_ renderer: MetalPCBRenderer, of build: RendererBuild, scene: PCBScene, last: Bool = true) {
        guard !stopped else { return }
        build.span?.end(); build.span = nil; build.total?.end(); build.total = nil
        let phase = PerfPhase.begin("canvas.install"); defer { phase.end() }
        if last { build.renderer = renderer; build.dropStages() }
        self.build = build; adopt(scene); drawnRevision = revision; publishInstalled(revision)
        let first = self.renderer == nil
        self.renderer = renderer
        if buildError != nil { buildError = nil; controls.error = nil }
        if first {
            metal.device = renderer.device
            let displayLink = CAMetalDisplayLink(metalLayer:metal)
            displayLink.delegate = self; displayLink.preferredFrameRateRange = CAFrameRateRange(minimum:30,maximum:120,preferred:120)
            displayLink.add(to:.main,forMode:.common); displayLink.isPaused = true
            link = displayLink
        }
        // The new renderer hides what the overlay drawn shows instead (G4); the overlays themselves are set again for its device.
        renderer.hidden = hiddenShown
        rubberBand.attach(renderer.device); liveOverlay.attach(renderer.device)
        // Keys reset first: the net overlay rebuild may draw a fallback frame at once, whose refreshSelection must see them (DF-228).
        selectionKey = (-1, 0); editRevision = -1; gridKey = nil; snapMarkerKey = nil
        netLabelBounds = nil; rebuildNetOverlay(replacingScene: true)
        updateTextSubscriptions()
        requestFrame()
    }
    /// The scene drawn from now on. Another document's (a canvas kept across items, `DocumentCanvas.keepsCanvas`) takes its
    /// retained camera or a fresh fit, as a new canvas would.
    private func adopt(_ scene: PCBScene) {
        let another = scene.document != self.scene.document
        self.scene = scene
        guard another else { return }
        lens = CanvasCamera(); _ = lens.layout(width: bounds.width, height: bounds.height)
        lens.restore(controls, document: scene.document)
        lens.refit(controls, scene: scene, size: metal.drawableSize, scale: Double(metal.contentsScale))
    }
    /// `CanvasControls.installedRevision`, observed, is written after the view update that may have installed (make/update), never during it.
    private func publishInstalled(_ value: Int?) {
        Task { @MainActor [weak controls = self.controls] in if let controls, controls.installedRevision != value { controls.installedRevision = value } }
    }
    private func useFallback(or error: Error, scene: PCBScene) {
        guard !stopped else { return }
        #if targetEnvironment(simulator)
        drawnRevision = revision; publishInstalled(revision) // the fallback draws it
        adopt(scene)
        if !usesFallback { usesFallback = true; link?.invalidate(); link = nil; fallback.contentsGravity = .resize; layer.addSublayer(fallback) }
        selectionKey = (-1, 0); editRevision = -1; snapMarkerKey = nil; netLabelBounds = nil; rebuildNetOverlay(replacingScene: true); requestFrame()
        #else
        buildError = String(describing:error); controls.error = buildError
        #endif
    }
    #if targetEnvironment(simulator)
    /// ponytail: a point-resolution CG render per camera change, off the main actor, one at a time (the latest camera next);
    /// fine for the simulator, real devices keep Metal.
    private func drawFallback() {
        guard fallbackRender == nil else { fallbackAgain = true; return }
        var view = camera; view.ticksPerPixel *= metal.contentsScale
        var style = canvasStyle()
        refreshNetLabels(); refreshSelection()
        // The hide mask (G4): the scene and the net overlay without what the edit overlay shows instead.
        func unhidden(_ scene: PCBScene?) -> PCBScene? {
            guard var scene, !hiddenShown.isEmpty else { return scene }
            scene.objects.removeAll { hiddenShown.contains($0.identity) }; scene.drillOnly.removeAll { hiddenShown.contains($0.identity) }
            return scene
        }
        let scene = unhidden(self.scene)!, frame = (view, style), width = Int(bounds.width), height = Int(bounds.height), dim = netPublication.dim, overlay = unhidden(netOverlay)
        let selections = selectionScenes
        let minimum = netPublication.minimumLineWidth, start = CACurrentMediaTime(), shown = camera, drawn = drawnRevision
        let phase = PerfPhase.begin("canvas.fallback")
        fallbackRender = Task { [weak self] in
            let image = await Task.detached(priority: .userInitiated) {
                Result { try CoreGraphicsPCBRenderer.image(scene:scene,view:frame.0,width:width,height:height,style:frame.1,dim:dim,overlay:overlay,
                                                           overlayMinimumLineWidth:minimum,selectionScenes:selections) }
            }.value
            guard let self, !stopped else { return }
            fallbackRender = nil
            switch image {
            case let .success(image):
                fallback.frame = bounds; fallback.contents = image
                phase.end()
                controls.frames.record(milliseconds: (CACurrentMediaTime()-start)*1000, drawCalls: scene.objects.count, backend: "Core Graphics (simulator)")
                rendered(shown, revision: drawn)
            case let .failure(error): controls.error = String(describing:error)
            }
            if fallbackAgain { fallbackAgain = false; drawFallback() }
        }
    }
    #endif
    required init?(coder: NSCoder) { fatalError("Use init(scene:controls:revision:)") }
    private func cancelGesture() { perform(pointer.cancel()) }
    func measureShortcut() { _ = onKey?("⌃M", nil) }
    /// An arrow key (Mac `keyDown`, iPad `pressesBegan`; `x`, `y` in -1...1, Up +1): the selection moves one grid step, Shift 10
    /// (`controls.onNudge`). False (the key goes on) while measuring, during a rectangle or an editing drag, or when nothing moves.
    func arrowKey(_ x: Int64, _ y: Int64, shift: Bool) -> Bool {
        guard !controls.measurement.active, !pointer.gesturing else { return false }
        let steps: Int64 = shift ? 10 : 1
        return controls.onNudge?(x * steps, y * steps) == true
    }
    func stop() {
        cancelRectangle(); perform(pointer.cancelEdit())
        stopped = true; netLabelBuild?.cancel(); netPublication.cancel(); waiting?.cancel(); link?.invalidate(); link = nil
        for entry in textSubscriptions.values { entry.renderer.removeTextPreparationObserver(id: entry.token) }
        textSubscriptions = [:]
        #if os(macOS)
        if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor); self.flagsMonitor = nil }
        #endif
        #if targetEnvironment(simulator)
        fallbackRender?.cancel()
        #endif
    }
    #if os(macOS)
    override func layout() { super.layout(); resize() }
    #else
    override func layoutSubviews() { super.layoutSubviews(); resize() }
    #endif
    private func resize() {
        #if os(macOS)
        let scale = window?.backingScaleFactor ?? 2
        #else
        let scale = window?.screen.scale ?? 2
        #endif
        guard lens.layout(width: bounds.width, height: bounds.height) else { link?.isPaused = true; return }
        metal.frame = bounds; metal.contentsScale = scale
        metal.drawableSize = CGSize(width:max(1,bounds.width*scale),height:max(1,bounds.height*scale))
        if build != nil { lens.refit(controls, scene: scene, size: metal.drawableSize, scale: Double(metal.contentsScale)) }
        requestFrame()
    }
    /// Recolours the net highlight's scene objects (images keep their own appearance) in painter order for both render paths;
    /// each PCB layer paints its colours separately. The schematic viewer supplies its overlay objects instead.
    private func rebuildNetOverlay(replacingScene: Bool = false) {
        guard build != nil else { return }
        let drawn = drawnRevision, sourceRenderer = renderer, sourceBuild = build
        var prepare: (@Sendable (PCBScene) -> sending MetalPCBRenderer?)?
        if let device = renderer?.device {
            prepare = { overlay in try? MetalPCBRenderer(scene: overlay, device: device, objectColors: true, textPreparation: .interactive) }
        }
        netPublication.rebuild(controls, scene: scene, drawn: drawnRevision ?? revision ?? .max, replacingScene: replacingScene,
            prepare: prepare,
            isCurrent: { [weak self] in
                guard let self else { return false }
                return !stopped && drawnRevision == drawn && controls.sceneRevision <= (drawnRevision ?? revision ?? .max) && build === sourceBuild && renderer === sourceRenderer
            },
            changed: { [weak self] frame in self?.updateTextSubscriptions(); if frame { self?.requestFrame() } })
    }
    /// Sets the overlays for the camera about to be drawn: the tint when the selection changed, the decorations and guides
    /// when it or the zoom changed (their dashes, bands and labels keep zoom-dependent positions: a zoom costs one batch set),
    /// the edit overlay and the hide mask per edit revision, the grid per visible cells.
    func refreshSelection() {
        let unit = camera.ticksPerPixel*metal.contentsScale, revision = controls.selectionRevision, scale = overlayScale, device = renderer?.device
        controls.ticksPerPoint = unit
        // Published only when the rounded value changes (pinch, wheel, menu zoom, focus).
        let fit = controls.fitTicks, percent = fit > 0 ? Int((fit / camera.ticksPerPixel * 100).rounded()) : nil
        if controls.zoomPercent != percent { controls.zoomPercent = percent }
        let grid = CanvasGridKey(spacing:controls.grid,unit:unit,a:world(.zero),b:world(.init(x:bounds.width,y:bounds.height)))
        // The selection and edit overlay drawn wait for the scene of the editor's newest revision; a failed build keeps the older
        // scene drawn (Mac, devices), so they keep its overlays too (G4).
        let editReady = controls.sceneRevision <= drawnRevision ?? .max
        let selectionChanged = editReady && selectionKey.revision != revision
        let editChanged = editReady && editRevision != controls.editRevision
        let overlayChanged = selectionChanged || editChanged || selectionKey.unit != unit
        let gridChanged = gridKey != grid || gridUnit != unit
        let marker = controls.snapMarker, now = CACurrentMediaTime()
        if marker != snapFlash.point { snapFlash = (marker, now) }
        let elapsed = now - snapFlash.start
        snapFlashing = marker != nil && elapsed < Self.snapFlashSeconds
        let flash = snapFlashing ? elapsed : -1
        let guides = controls.snapGuides
        let markerChanged = snapMarkerKey.map { $0.point != marker || $0.guides != guides || $0.flash != flash || ($0.unit != unit && (marker != nil || !guides.isEmpty)) } ?? true
        if markerChanged {
            snapMarkerKey = (marker, guides, unit, flash); snapMarkerBuildCount += 1
            let identity = SceneIdentity.schematic(.init(scene.document, 0)!)
            snapMarkerOverlay.set((marker.map { Self.snapMarker($0, flash: flash, identity: identity, unit: unit, scale: scale) } ?? [])
                                  + Self.snapGuides(guides, identity: identity, scale: scale), device: device)
        }
        // drc-view U2: the bubbles of the markers in view (clues on, nothing focused), per view or marker change; the beacon.
        let beacon = controls.beacon, a = world(.zero), b = world(.init(x: bounds.width, y: bounds.height))
        let rect = SceneBounds(minX: min(a.x, b.x), minY: min(a.y, b.y), maxX: max(a.x, b.x), maxY: max(a.y, b.y))
        let live = controls.showsRuleClues && beacon == nil ? controls.liveMarkers : []
        if liveGuide.map({ $0.markers != live || $0.rect != rect || $0.unit != unit || $0.document != scene.document }) ?? true {
            let view = ViolationBubbles.cluster(live, in: rect, unit: unit)
            liveGuide = (live, rect, unit, scene.document, view)
            liveOverlay.set(ViolationBubbles.objects(view, in: rect, total: live.count, document: scene.document, unit: unit), device: device); liveGuideBuildCount += 1
        }
        if beacon?.location != beaconFlash.beacon?.location || beacon?.kind != beaconFlash.beacon?.kind { beaconFlash = (beacon, now) }
        let rippleAge = now - beaconFlash.start
        beaconRippling = beacon != nil && rippleAge < Self.beaconRippleSeconds
        let ripple = beaconRippling ? rippleAge / Self.beaconRippleSeconds : -1
        if beaconKey.map({ $0.beacon != beacon || $0.unit != unit || $0.ripple != ripple }) ?? true {
            beaconKey = (beacon, unit, ripple)
            beaconOverlay.set(beacon.map { ViolationBubbles.beacon($0, ripple: ripple, document: scene.document, unit: unit) } ?? [], device: device)
        }
        guard selectionChanged || overlayChanged || gridChanged else { return }
        // Counts overlay and grid sets that pass the guard (tint, decorations, grid), not frames (DF-228).
        let span = Perf.begin("canvas.selection"); defer { span.end() }
        if selectionChanged { selectionShown = controls.selection; selectionTint.set(selectionShown?.tinted ?? [], device: device); selectionTintBuildCount += 1 }
        if gridChanged { gridOverlay.set(gridObjects(grid, unit: unit, scale: scale), device: device); gridBuildCount += 1 }
        if editChanged {
            editShown = controls.editOverlay; placementShown = controls.placementBox; editRevision = controls.editRevision
            editGeometry.set(editShown.filter { $0.layer != .schematic }, device: device)
            schematicEditGeometry.set(editShown.filter { $0.layer == .schematic }, device: device); editGeometryBuildCount += 1
            // The hide mask changes with the overlay (G4), on the scene renderer and the net overlay's.
            hiddenShown = controls.hidden; renderer?.hidden = hiddenShown; netPublication.prepared?.hidden = hiddenShown
        }
        if overlayChanged {
            var guide: [PCBSceneObject] = []
            if let box = placementShown {
                guide = SelectionOverlay(identity: .schematic(.init(scene.document, 0)!), boxes: [box], handles: [], schematic: true,
                                         color: DisplaySettings.selection(DisplaySettings.theme)).decorations(unit: unit, scale: scale)
            }
            guide += controls.measurementObjects(document: scene.document, unit: unit, scale: scale)
            guide += ViolationMarker.ratsnestObjects(controls.previewRatsnest ?? controls.ratsnest, document: scene.document, scale: scale)
            // The live markers are the bubbles in `liveOverlay` (drc-view U2, set above); a drag's preview and Show on Board stay rings.
            guide += ViolationMarker.objects(controls.previewMarkers, document: scene.document, unit: unit, scale: scale)
            guide += ViolationMarker.objects(controls.violationMarkers, document: scene.document, unit: unit, scale: scale)
            guide += ViolationMarker.repourBadges(controls.repourBadges, document: scene.document, unit: unit)
            selectionDecorations.set(selectionShown?.decorations(unit: unit, scale: scale) ?? [], device: device)
            selectionGuides.set(guide, device: device)
            selectionDecorationBuildCount += 1
        }
        gridKey = grid; gridUnit = unit; selectionKey = (selectionChanged ? revision : selectionKey.revision,unit)
    }
    /// The overlays in paint order: native edit layers precede schematic handles; edits on the schematic layer keep their
    /// original object order; the rubber band above all.
    private var overlays: [Overlay] {
        [gridOverlay, selectionTint, editGeometry, selectionDecorations, schematicEditGeometry, liveOverlay, beaconOverlay, selectionGuides, snapMarkerOverlay, rubberBand]
    }
    /// The batches to draw, set here (the draw path, after the in-flight guard, once per frame: the ring rule of `MetalOverlayBatch`).
    /// The net labels paint after the grid (`MetalPCBRenderer.draw(labelsAfter:)`).
    var overlayBatches: [MetalOverlayBatch] {
        let device = renderer?.device
        gridOverlay.flush(device: device); selectionTint.flush(device: device); editGeometry.flush(device: device)
        selectionDecorations.flush(device: device); schematicEditGeometry.flush(device: device); liveOverlay.flush(device: device); beaconOverlay.flush(device: device); selectionGuides.flush(device: device)
        snapMarkerOverlay.flush(device: device); rubberBand.flush(device: device)
        return overlays.compactMap { $0.objects.isEmpty ? nil : $0.batch }
    }
    /// The overlays as scenes, for the Core Graphics fallback.
    var selectionScenes: [PCBScene] {
        let all = overlays.compactMap { $0.objects.isEmpty ? nil : overlayScene($0.objects) }
        guard let netLabelOverlay else { return all }
        return (gridOverlay.objects.isEmpty ? [] : [all[0]]) + [netLabelOverlay] + all.dropFirst(gridOverlay.objects.isEmpty ? 0 : 1)
    }
    private func overlayScene(_ objects: [PCBSceneObject]) -> PCBScene {
        PCBScene(objects: objects, semanticLayers: overlayLayers(objects), bounds: scene.bounds, document: scene.document)
    }
    /// Text readiness (vector glyphs prepared off the main actor) of the scene, net overlay and net label renderers; the overlay
    /// batches draw atlas glyphs only, nothing to wait for.
    private func updateTextSubscriptions() {
        guard !stopped else { return }
        #if targetEnvironment(simulator)
        if usesFallback {
            for entry in textSubscriptions.values { entry.renderer.removeTextPreparationObserver(id: entry.token) }
            textSubscriptions = [:]; return
        }
        #endif
        var current: [MetalPCBRenderer] = []
        if let renderer { current.append(renderer) }
        if let netRenderer = netPublication.prepared { current.append(netRenderer) }
        if let netLabelRenderer { current.append(netLabelRenderer) }
        let ids = Set(current.map(ObjectIdentifier.init))
        for (id, entry) in textSubscriptions where !ids.contains(id) {
            entry.renderer.removeTextPreparationObserver(id: entry.token); textSubscriptions[id] = nil
        }
        for renderer in current {
            let id = ObjectIdentifier(renderer)
            guard textSubscriptions[id] == nil else { continue }
            let token = UUID()
            textSubscriptions[id] = (renderer, token)
            renderer.observeTextPreparation(id: token, owner: self) { [weak self] in
                guard let self, !stopped, textSubscriptions[id]?.token == token else { return }
                textReadyFrameRequests += 1; requestFrame()
            }
        }
    }
    /// The scene's layers plus the schematic one and any an overlay object draws on that the scene has none of yet (the first
    /// track being placed in an empty footprint).
    private func overlayLayers(_ objects: [PCBSceneObject]) -> [SceneLayer] {
        var layers = scene.layers
        for layer in [.schematic] + objects.map(\.layer) where !layers.contains(layer) { layers.append(layer) }
        return layers
    }
    /// Cache padded candidates, but derive placement for each actual viewport; unchanged labels retain their buffers.
    func refreshNetLabels() {
        let unit = camera.ticksPerPixel*metal.contentsScale
        guard viewportReady, controls.netNamesEnabled, unit > 0, unit <= PCBNetLabels.maximumTicksPerPoint,
              let source = controls.netLabelSource, source.revision == (drawnRevision ?? revision) else {
            netLabelGeneration &+= 1; netLabelBuild?.cancel(); netLabelBuild = nil; netLabelAgain = false
            netLabelOverlay = nil; netLabelRenderer = nil; netLabelBounds = nil; netLabelCandidates = nil
            return
        }
        let a = world(.zero), b = world(.init(x: bounds.width, y: bounds.height))
        let visible = SceneBounds(minX: min(a.x,b.x), minY: min(a.y,b.y), maxX: max(a.x,b.x), maxY: max(a.y,b.y))
        // ponytail: labels enter at power-of-two zoom bands, retaining the 7-point minimum within each band.
        let band = min(PCBNetLabels.maximumTicksPerPoint, pow(2, ceil(log2(unit))))
        let unchanged = netLabelKey.map { $0.revision == source.revision && $0.unit == band && $0.flipped == camera.flipped &&
            $0.palette == controls.palette && $0.net == controls.netRevision && $0.layer == camera.currentLayer } ?? false
        if unchanged, netLabelBounds == visible { return }
        if unchanged, netLabelBuild != nil { netLabelAgain = true; return }
        if !unchanged {
            netLabelGeneration &+= 1; netLabelBuild?.cancel(); netLabelBuild = nil; netLabelAgain = false
            netLabelOverlay = nil; netLabelRenderer = nil; netLabelCandidates = nil
        }
        let x = visible.width*0.35, y = visible.height*0.35
        let area = SceneBounds(minX: visible.minX-x, minY: visible.minY-y, maxX: visible.maxX+x, maxY: visible.maxY+y)
        netLabelBounds = visible; netLabelKey = (source.revision, band, camera.flipped, controls.palette, controls.netRevision, camera.currentLayer)
        netLabelBuildCount += 1; netLabelGeneration &+= 1
        let generation = netLabelGeneration, palette = controls.palette, colors = controls.netColors, flipped = camera.flipped, current = camera.currentLayer
        let cached = netLabelCandidates.flatMap { cache -> [PCBSceneObject]? in
            let box = cache.bounds
            return box.minX <= visible.minX && box.maxX >= visible.maxX && box.minY <= visible.minY && box.maxY >= visible.maxY ? cache.objects : nil
        }
        if cached == nil { netLabelCandidateQueryCount += 1 }
        let previous = netLabelOverlay?.objects ?? []
        let device = renderer?.device, scene = scene
        netLabelBuild = Task.detached(priority: .userInitiated) { [weak self] in
            let candidates = cached ?? source.picker.netLabelCandidates(in: area, currentLayer: current)
            let objects = source.picker.netLabels(in: visible, ticksPerPoint: band, currentLayer: current, candidateObjects: candidates).map { label in
                var label = label
                let copper = colors[label.identity]?.rgba ?? SIMD4(palette.color(for: label.multiLayer ? PCBViewState.multiLayer : label.layer.pcb!), 1)
                let light = copper.x*0.2126 + copper.y*0.7152 + copper.z*0.0722 > 0.45
                label.color = .init(red: light ? 0 : 1, green: light ? 0 : 1, blue: light ? 0 : 1)
                if case var .text(text) = label.geometry { text.mirrored = flipped; label.geometry = .text(text) }
                return label
            }
            guard !Task.isCancelled else { return }
            let sameLabels = objects.count == previous.count && zip(objects, previous).allSatisfy { a, b in
                guard a.identity == b.identity, a.color == b.color, case let .text(x) = a.geometry, case let .text(y) = b.geometry else { return false }
                return x == y
            }
            let overlay = objects.isEmpty ? nil : PCBScene(objects: objects, semanticLayers: scene.layers, bounds: scene.bounds, document: scene.document)
            let built = sameLabels ? nil : overlay.flatMap { overlay in device.flatMap { try? MetalPCBRenderer(scene: overlay, device: $0, objectColors: true, textPreparation: .interactive) } }
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, !stopped, netLabelGeneration == generation else { return }
                if cached == nil { netLabelCandidates = (area, candidates) }
                // Unchanged labels keep their renderer and buffers.
                if !sameLabels { netLabelOverlay = overlay; netLabelRenderer = built; netLabelBufferBuildCount += 1 }
                netLabelPublishedBounds = visible; netLabelPublicationCount += 1
                netLabelBuild = nil
                updateTextSubscriptions()
                requestFrame()
                if netLabelAgain { netLabelAgain = false; refreshNetLabels() }
            }
        }
    }
    func update(_ value: CanvasControls) {
        #if os(macOS)
        setAccessibilityHelp(value.accessibilityHint ?? "Drag or scroll to pan. Pinch to zoom. Layer and view controls are above the canvas.")
        #else
        accessibilityHint = value.accessibilityHint ?? "Drag to pan and pinch to zoom. Layer and view controls are above the canvas."
        #endif
        if build != nil { lens.refit(value, scene: scene, size: metal.drawableSize, scale: Double(metal.contentsScale)) }
        if keyboardRevision != value.keyboardRequest {
            keyboardRevision = value.keyboardRequest
            #if os(macOS)
            window?.makeFirstResponder(self)
            #else
            // After this update: a focused text field leaving in the same update (the library edit bar applied) otherwise hands
            // the first responder back and forth without end.
            Task { @MainActor [weak self] in self?.becomeFirstResponder() }
            #endif
        }
        _ = (value.highlight, value.selectionRevision,value.editRevision,value.snapMarker,value.snapGuides) // read so SwiftUI observation redraws on selection changes
        if netPublication.revision != value.netRevision { rebuildNetOverlay() }
        lens.apply(value)
        _ = value.grid; _ = value.editOverlay // editor overlays participate in observation
        #if os(macOS)
        if (shownTool.placing, shownTool.glyph) != (value.placing, value.glyph) {
            shownTool = (value.placing, value.glyph, value.placing ? Self.cursor(glyph: value.glyph) : nil)
            // At once when the pointer is over the canvas (a letter key picked the tool), else on entering it (`cursorUpdate`).
            if let window, bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) { (shownTool.cursor ?? .arrow).set() }
        }
        #endif
        _ = value.netNamesEnabled
        _ = value.opacity // read so SwiftUI observation redraws on opacity changes
        _ = value.boardRings // and when the realistic palette's board rings arrive
        showBackground()
        requestFrame()
    }
    /// The canvas look: a schematic sheet or a PCB board (its rings loaded) sits on a grey canvas, the Altium palettes' board area filling
    /// with the palette's own background; PCB library editors (no rings) keep the palette's background. Exports never take this.
    private func canvasStyle() -> PCBRenderStyle {
        var style = PCBRenderStyle(palette: controls.palette); style.opacity = controls.opacity; style.board = controls.boardRings
        if scene.layers.contains(.schematic) || style.board != nil {
            style.background = PCBPalette.canvasGrey
            style.boardFill = controls.palette.background
        }
        return style
    }
    /// The layer's colour until the first frame (and between frames) is the palette's background.
    private func showBackground() {
        let bg = canvasStyle().background
        metal.backgroundColor = CGColor(red: CGFloat(bg.x), green: CGFloat(bg.y), blue: CGFloat(bg.z), alpha: 1)
    }
    /// The snap marker: a soft sky-blue #7FB8E8 ring of 14 view points. For `snapFlashSeconds` after it lands on a new point
    /// (`flash` seconds ago, negative: none) a copy of the ring grows outward and fades once (radar bounce); the base ring stays still.
    private static func snapMarker(_ p: ScenePoint, flash: Double, identity: SceneIdentity, unit: Double, scale: Double) -> [PCBSceneObject] {
        func ring(_ radius: Double, _ alpha: Float) -> PCBSceneObject {
            var r = PCBSceneObject(identity: identity, layer: .schematic, geometry: .arc(center: p, radius: radius * scale, startAngle: 0, endAngle: 360, width: 1.2 * scale),
                                   color: SceneColor(red: 0.498, green: 0.722, blue: 0.910, alpha: alpha))
            r.pixelSized = true; return r
        }
        guard flash >= 0 else { return [ring(14, 0.85)] }
        let t = min(flash / snapFlashSeconds, 1), ease = 1 - (1 - t) * (1 - t)
        return [ring(14, 0.85), ring(14 + 12 * ease, Float(0.6 * (1 - t)))]
    }
    /// How long the radar pulse runs.
    static let snapFlashSeconds = 0.35
    /// The object axis guides (DF-1330, `CanvasControls.snapGuides` pairs): a thin solid line in the marker's sky blue from each
    /// aligned object point to the snapped pointer point.
    private static func snapGuides(_ guides: [ScenePoint], identity: SceneIdentity, scale: Double) -> [PCBSceneObject] {
        stride(from: 0, to: guides.count - 1, by: 2).map { i in
            var line = PCBSceneObject(identity: identity, layer: .schematic, geometry: .track(start: guides[i], end: guides[i + 1], width: 1 * scale),
                                      color: SceneColor(red: 0.498, green: 0.722, blue: 0.910, alpha: 0.7))
            line.pixelSized = true; return line
        }
    }
    fileprivate func requestFrame() {
        guard lens.drawable else { return }
        #if DEBUG
        if let (point, click) = controls.debugPick {
            controls.debugPick = nil
            camera.center = point; camera.ticksPerPixel = 4_000
            // A run loop timer, not a Task: a plain event-style entry, as a click would be.
            if click { Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { guard let self else { return }; self.pick(CGPoint(x: self.bounds.midX, y: self.bounds.midY), extend: false) }
            } }
        }
        #endif
        lens.retain(controls, document: scene.document)
        #if targetEnvironment(simulator)
        if usesFallback { drawFallback(); return }
        #endif
        link?.isPaused = false
    }
    func metalDisplayLink(_ link: CAMetalDisplayLink,needsUpdate update: CAMetalDisplayLink.Update) {
        guard lens.drawable, let renderer else { link.isPaused=true;return }
        guard inFlight < 3 else { return }
        do {
            let style=canvasStyle()
            // The selection is encoded in the same frame as the board, with this frame's camera; a rebuilt net overlay takes the hide mask.
            refreshNetLabels(); refreshSelection()
            netPublication.prepared?.hidden = hiddenShown
            let batches = overlayBatches
            let frame=try renderer.draw(to:update.drawable.texture,view:camera,style:style,drawable:update.drawable,dim:netPublication.dim,overlay:netPublication.prepared,
                                       overlayMinimumLineWidth:netPublication.minimumLineWidth*metal.contentsScale,
                                       overlays: batches, labels: netLabelRenderer, labelsAfter: gridOverlay.objects.isEmpty ? 0 : 1)
            inFlight += 1
            let renderedView = camera, cpuMilliseconds = frame.cpuEncodeMilliseconds, drawCalls = renderer.lastDrawCalls, drawn = drawnRevision
            frame.commandBuffer.addCompletedHandler { [weak self] command in
                let duration=(command.gpuEndTime-command.gpuStartTime)*1000
                let success=command.status == .completed
                let failure = command.error?.localizedDescription
                Task { @MainActor [weak self] in
                    guard let self else {return};self.inFlight -= 1
                    if !success { self.controls.error = failure ?? "GPU frame failed." }
                    else {
                        // Only on change: an unconditional write would invalidate the canvas view and request a frame every frame.
                        if self.controls.error != self.buildError { self.controls.error = self.buildError }
                        self.controls.frames.record(milliseconds: cpuMilliseconds + max(0, duration), drawCalls: drawCalls, backend: "Metal")
                        self.rendered(renderedView, revision: drawn)
                    }
                }
            }
            #if os(macOS)
            let encodedAt = FrameSpan.generation
            update.drawable.addPresentedHandler { _ in Task { @MainActor in FrameSpan.end(ifBegunBy: encodedAt) } }
            #endif
            frame.commandBuffer.commit()
            link.isPaused = !snapFlashing && !beaconRippling
        } catch {
            // The simulator falls back to Core Graphics and keeps the link running.
            #if targetEnvironment(simulator)
            useFallback(or: error, scene: scene)
            #else
            let message = String(describing:error)
            if controls.error != message { controls.error = message }
            link.isPaused=true
            #endif
        }
    }
    /// A finished frame of `view` and scene `revision` (reported drawn): counted and described in the accessibility value (the UI
    /// tests wait on it), Metal or the simulator's Core Graphics fallback.
    private func rendered(_ view: PCBViewState, revision: Int?) {
        if let revision { controls.drawnRevision = revision }
        completedFrames += 1
        let value = "Rendered frame \(completedFrames); \(scene.objects.count) objects; center \(view.center.x),\(view.center.y); scale \(view.ticksPerPixel); hidden \(view.hiddenLayers.count)"
        #if os(macOS)
        setAccessibilityValue(value)
        #else
        accessibilityValue = value
        #endif
    }
    private func pick(_ point: CGPoint, extend: Bool) {
        guard lens.drawable else { return }
        #if !os(macOS)
        // The double tap's second single tap, recognized after the double tap opened the chooser.
        if chooser?.presentingViewController != nil { return }
        #endif
        controls.spotChoices = []; pendingChooser = nil; spotPoint = point
        if controls.measurement.active {
            controls.measure(world(point), ticksPerPoint: camera.ticksPerPixel * metal.contentsScale); requestFrame(); return
        }
        // drc-view U2: a click on a bubble (Select only) wins over the objects under it: a single focuses its violation, a group
        // zooms 3x centred on the bubble (mockup `zoomOn`).
        if !controls.placing, !controls.floating, let bubbles = liveGuide?.view.bubbles,
           let bubble = ViolationBubbles.hit(bubbles, at: world(point), unit: camera.ticksPerPixel * metal.contentsScale) {
            if bubble.count == 1, let key = bubble.key { controls.onFocusViolation?(key) } else {
                let s = metal.contentsScale, px = camera.screenPoint(at: bubble.center, width: metal.drawableSize.width, height: metal.drawableSize.height)
                zoom(by: 3, at: CGPoint(x: px.x / s, y: px.y / s))
            }
            return
        }
        guard let onPick = controls.onPick else { return }
        let s = metal.contentsScale
        let choices = onPick(camera.worldPoint(at:.init(x:point.x*s,y:point.y*s),width:metal.drawableSize.width,height:metal.drawableSize.height),camera.ticksPerPixel*s,extend)
        #if DEBUG
        // Screenshots: -pickChoice <title prefix> chooses that entry instead of opening the chooser.
        if let prefix = EditorSettings.store.string(forKey: "pickChoice"), let choice = (controls.spotChoices.isEmpty ? choices : controls.spotChoices).first(where: { $0.title.hasPrefix(prefix) }) { choice.select(); return }
        #endif
        guard choices.count > 1 else { return }
        // Editor-ux F5: after the double-click interval, so the first click of a double-click opens no chooser of its own.
        pendingChooser = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.doubleClickInterval))
            guard !Task.isCancelled, let self else { return }
            pendingChooser = nil; choose(choices, at: point)
        }
    }
    /// A double-click (double tap): on a spot of several objects the chooser lists them all (its rows only select, editor-ux F5),
    /// else the viewer opens the selection (`onOpen`).
    private func open() {
        pendingChooser = nil
        if controls.spotChoices.count > 1, let spotPoint { choose(controls.spotChoices, at: spotPoint) } else { controls.onOpen?() }
    }
    /// The chooser of a near-miss click, waiting out the double-click interval (replacing or clearing it cancels it: any new
    /// press, pan or zoom does, so it never opens mid-drag or over a moved view); the click's view point.
    private var pendingChooser: Task<Void, Never>? { willSet { pendingChooser?.cancel() } }
    private var spotPoint: CGPoint?
    #if os(macOS)
    private static var doubleClickInterval: Double { NSEvent.doubleClickInterval }
    #else
    private static let doubleClickInterval = 0.35
    #endif
    #if os(macOS)
    private weak var chooser: NSPopover?
    private var chooserHighlight: (@MainActor (Bool) -> Void)?
    /// Altium's pick chooser (editor-ux B7): a popover at the click with `PickChooser`'s rows (thumbnail, name, net/layer).
    /// The hovered or keyed row is lit on the board; Return or a click picks it; Escape or a click elsewhere picks nothing.
    /// Not an NSMenu: its popUp tracking loop stalls Tasks (thumbnails) and Metal frames, so nothing would update live.
    private func choose(_ list: [PickChoice], at point: CGPoint) {
        chooserHighlight = list.first?.highlight
        let popover = NSPopover(); popover.behavior = .transient; popover.delegate = self
        popover.contentSize = NSSize(width: 320, height: min(CGFloat(list.count), 6.5) * PickChooser.rowHeight + 8)
        popover.contentViewController = NSHostingController(rootView: PickChooser(choices: list, close: { [weak popover] in popover?.performClose(nil) }))
        // B1791: an empty rect anchors at the view's bounds (the canvas edge); a small one at the click puts it under the cursor.
        popover.show(relativeTo: NSRect(x: point.x - 1, y: point.y - 1, width: 2, height: 2), of: self, preferredEdge: .maxY)
        popover.contentViewController?.view.window?.makeKey()
        chooser = popover
    }
    /// A newer scene (board version, edit) closes the chooser: its rows name the old one.
    fileprivate func dismissChooser() { pendingChooser = nil; controls.spotChoices = []; chooser?.close() }
    fileprivate func chooserClosed() { chooserHighlight?(false); chooserHighlight = nil; requestFrame() }
    #else
    /// The pick chooser as a popover anchored at the tap (`PickChooser`); tapping outside chooses nothing.
    private func choose(_ list: [PickChoice], at point: CGPoint) {
        let host = UIHostingController(rootView: PickChooser(choices: list, close: {}))
        host.rootView = PickChooser(choices: list, close: { [weak host] in host?.dismiss(animated: true) })
        host.modalPresentationStyle = .popover
        host.preferredContentSize = CGSize(width: 320, height: min(CGFloat(list.count), 6.5) * PickChooser.rowHeight + 8)
        host.popoverPresentationController?.sourceView = self
        host.popoverPresentationController?.sourceRect = CGRect(origin: point, size: .zero)
        var top = window?.rootViewController
        while let next = top?.presentedViewController { top = next }
        top?.present(host, animated: true)
        chooser = host
    }
    private weak var chooser: UIViewController?
    /// A newer scene (board version, edit) closes the chooser: its rows name the old one.
    private func dismissChooser() { pendingChooser = nil; controls.spotChoices = []; if chooser?.presentingViewController != nil { chooser?.dismiss(animated: true) } }
    #endif
    /// The net under a view point, from the tab's net lookup.
    private func net(at point: CGPoint) -> String? {
        guard lens.drawable, let netAt = controls.netAt else { return nil }
        let s = metal.contentsScale
        return netAt(camera.worldPoint(at:.init(x:point.x*s,y:point.y*s),width:metal.drawableSize.width,height:metal.drawableSize.height),camera.ticksPerPixel*s*4)
    }
    private func probe(_ point: CGPoint) { if let name = net(at: point) { controls.onProbe?(name) } }
    func move(_ x:Double,_ y:Double) { pendingChooser = nil; lens.move(x, y, scale: metal.contentsScale); requestFrame() }
    /// Wheel and two-finger scrolling pan; magnification and zoom commands retain anchored zoom.
    func scroll(by delta: CGPoint, zooming: Bool = false, precise: Bool = true, at point: CGPoint = .zero) {
        let scale = precise ? 1.0 : 12.0
        if zooming { zoom(by: exp(Double(delta.y) * scale * 0.01), at: point); return }
        let delta = CGPoint(x: delta.x * scale, y: delta.y * scale)
        perform(pointer.interrupt()); move(delta.x, delta.y)
    }
    /// Zooms by `factor` keeping the world point under `point` (view points) in place: the pointer or the pinch centre (I6).
    func zoom(by factor: Double, at point: CGPoint) {
        pendingChooser = nil; perform(pointer.interrupt())
        lens.zoom(by: factor, at: point, scale: metal.contentsScale, size: metal.drawableSize); requestFrame()
    }
    func world(_ point: CGPoint) -> ScenePoint { lens.world(point, scale: metal.contentsScale, size: metal.drawableSize) }
    /// Half-point grid lines over the visible cells, pixel-sized (`scale` device pixels per point); every tenth from the origin
    /// a darker point-wide major line.
    private func gridObjects(_ key: CanvasGridKey?, unit: Double, scale: Double) -> [PCBSceneObject] {
        guard let key else { return [] }
        let step = key.step,minX = key.minX*step,maxX = key.maxX*step,minY = key.minY*step,maxY = key.maxY*step
        let identity = scene.objects.first?.identity ?? .pcb(.init(.tracks,0))
        let minor = SceneColor(red:0.5,green:0.5,blue:0.5,alpha:0.18), major = SceneColor(red:0.5,green:0.5,blue:0.5,alpha:0.4)
        var objects: [PCBSceneObject] = []
        func line(_ a: ScenePoint, _ b: ScenePoint, _ index: Double) {
            let isMajor = index.truncatingRemainder(dividingBy: 10) == 0
            var line = PCBSceneObject(identity: identity, layer: .schematic, geometry: .track(start: a, end: b, width: (isMajor ? 1 : 0.5) * scale), color: isMajor ? major : minor)
            line.pixelSized = true; objects.append(line)
        }
        for i in stride(from:key.minX,through:key.maxX,by:1) { line(.init(x:i*step,y:minY), .init(x:i*step,y:maxY), i) }
        for i in stride(from:key.minY,through:key.maxY,by:1) { line(.init(x:minX,y:i*step), .init(x:maxX,y:i*step), i) }
        return objects
    }
    /// The native Mac adapter and generated tests exercise this same pointer path.
    func pointerDown(_ point: CGPoint,allowEditing: Bool = true,detached: Bool = false,extending: Bool = false) {
        perform(pointer.down(point, allowEditing: allowEditing, detached: detached, extending: extending, measuring: controls.measurement.active,
                             beginEdit: { editBegins($0, detached: $1) }, beginRectangle: { pressRectangleBegins($0) }))
    }
    /// The Mac press may begin a rectangle; the iPad's is the long press.
    private func pressRectangleBegins(_ point: CGPoint) -> Bool {
        #if os(macOS)
        rectangleBegins(point)
        #else
        false
        #endif
    }
    func pointerDragged(_ point: CGPoint,delta: CGPoint) { hover(point); perform(pointer.drag(point, delta: delta)) }
    /// `opening`: the second click of a double-click, which opens what the first selected.
    func pointerUp(_ point: CGPoint,extend: Bool = false,probing: Bool = false,opening: Bool = false) {
        perform(pointer.up(point, extend: extend, probing: probing, opening: opening, measuring: controls.measurement.active))
    }
    /// The cursor readout; only on a change in the pointer's world point (an unchanged write would still be observed).
    func hover(_ point: CGPoint?) {
        let p = point.flatMap { lens.drawable ? world($0) : nil }
        if controls.measurement.active, let p {
            controls.measurement.hover(p, anchors: controls.measurementAnchors, ticksPerPoint: camera.ticksPerPixel * metal.contentsScale)
            requestFrame()
        }
        if controls.cursor != p { controls.cursor = p; if !controls.measurement.active { controls.hoverTicksPerPoint = camera.ticksPerPixel * metal.contentsScale; controls.onHover?(p) } }
    }
    #if os(macOS)
    override func mouseDown(with event:NSEvent) {
        pendingChooser = nil // a new press (a double-click's second lists the spot through `open`)
        if rightHeld {
            chordLeftHeld = true; rightZoomAnchor = convert(event.locationInWindow, from: nil)
            rightZoomPrevious = rightZoomAnchor; rightDown = nil
            return
        }
        perform(pointer.press(convert(event.locationInWindow,from:nil), modifiers: .init(event.modifierFlags), measuring: controls.measurement.active,
                              closePopup: { onKey?("\u{1B}",nil) == true }, beginEdit: { editBegins($0, detached: $1) }, beginRectangle: { rectangleBegins($0) }))
    }
    override func keyDown(with event: NSEvent) {
        guard build != nil else { super.keyDown(with: event); return }
        if event.modifierFlags.intersection([.command, .control, .option]) == .control, event.charactersIgnoringModifiers?.lowercased() == "m" {
            measureShortcut(); return
        }
        if event.keyCode == 53 { cancelOperation(nil); return }
        let arrow: (Int64, Int64)? = switch event.specialKey {
        case .upArrow?: (0, 1); case .downArrow?: (0, -1); case .leftArrow?: (-1, 0); case .rightArrow?: (1, 0); default: nil
        }
        if let arrow, event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
           arrowKey(arrow.0, arrow.1, shift: event.modifierFlags.contains(.shift)) { return }
        let pointer = window.map { convert($0.mouseLocationOutsideOfEventStream,from:nil) }.flatMap { bounds.contains($0) ? $0 : nil }
        guard event.modifierFlags.isDisjoint(with:[.command,.control,.option]),
              let key = CanvasPointer.canvasKey(event.charactersIgnoringModifiers,delete:[51,117].contains(event.keyCode),shift:event.modifierFlags.contains(.shift)),
              onKey?(key,pointer) == true else { super.keyDown(with:event); return }
    }
    override func cancelOperation(_ sender: Any?) {
        guard build != nil else { return }
        perform(pointer.escape(measuring: controls.measurement.active) { onKey?("\u{1B}",nil) == true })
    }
    override func selectAll(_ sender: Any?) { controls.onSelectAll?() }
    @objc func delete(_ sender: Any?) { controls.onDelete?() }
    @objc func copy(_ sender: Any?) { controls.onCopy?() }
    @objc func cut(_ sender: Any?) { controls.onCut?() }
    @objc func paste(_ sender: Any?) { controls.onPaste?() }
    override func mouseUp(with event:NSEvent) {
        if chordLeftHeld { chordLeftHeld = false; rightZoomAnchor = nil; rightZoomPrevious = nil; return }
        perform(pointer.release(convert(event.locationInWindow,from:nil), modifiers: .init(event.modifierFlags), clicks: event.clickCount, measuring: controls.measurement.active))
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if trackingAreas.isEmpty { addTrackingArea(NSTrackingArea(rect:.zero,options:[.mouseMoved,.mouseEnteredAndExited,.cursorUpdate,.activeInKeyWindow,.inVisibleRect],owner:self)) }
    }
    override func mouseMoved(with event: NSEvent) { hover(convert(event.locationInWindow,from:nil)) }
    /// The pointer while a tool places (I6): the crosshair, with the tool's glyph at its lower right (`CanvasControls.glyph`).
    private var shownTool: (placing: Bool, glyph: String?, cursor: NSCursor?) = (false, nil, nil)
    override func cursorUpdate(with event: NSEvent) { (shownTool.cursor ?? .arrow).set() }
    static func cursor(glyph: String?) -> NSCursor {
        let cross = NSCursor.crosshair, size = cross.image.size
        guard let glyph, let icon = NSImage(named: glyph) ?? NSImage(systemSymbolName: glyph, accessibilityDescription: nil) else { return cross }
        // ponytail: a fixed 14 point glyph on a white chip, legible on the dark and the light canvases alike.
        // Drawn from the bottom left: the crosshair at the top left (its hot spot kept), the chip below its right.
        let image = NSImage(size: .init(width: size.width + 16, height: size.height + 16), flipped: false) { _ in
            cross.image.draw(in: .init(origin: .init(x: 0, y: 16), size: size))
            let chip = NSRect(x: size.width - 1, y: 0, width: 17, height: 17)
            NSColor.white.setFill(); NSBezierPath(roundedRect: chip, xRadius: 3, yRadius: 3).fill()
            icon.draw(in: chip.insetBy(dx: 1.5, dy: 1.5))
            return true
        }
        return NSCursor(image: image, hotSpot: cross.hotSpot)
    }
    override func mouseExited(with event: NSEvent) { hover(nil) }
    override func mouseDragged(with event:NSEvent) {
        if chordLeftHeld {
            dragRightZoom(to: convert(event.locationInWindow, from: nil)); return
        }
        pointerDragged(convert(event.locationInWindow,from:nil),delta:.init(x:event.deltaX,y:event.deltaY))
    }
    override func rightMouseDragged(with event:NSEvent) {
        if chordLeftHeld { dragRightZoom(to: convert(event.locationInWindow, from: nil)); return }
        cancelRectangle(); perform(pointer.cancelEdit()); move(event.deltaX,event.deltaY)
        if let down = rightDown,CanvasPointer.isPan(from:down,to:convert(event.locationInWindow,from:nil)) { rightDown = nil }
    }
    /// The right press, cleared once a drag crosses the click slop (a pan, even if it returns).
    private var rightDown: CGPoint?
    private var rightHeld = false
    private var chordLeftHeld = false
    private var rightZoomAnchor: CGPoint?
    private var rightZoomPrevious: CGPoint?
    private func dragRightZoom(to point: CGPoint) {
        guard rightHeld, let anchor = rightZoomAnchor, let previous = rightZoomPrevious else { return }
        rightZoomPrevious = point
        // This flipped canvas increases downwards; keep the initial chord point fixed.
        zoom(by: exp(Double(previous.y-point.y)*0.01), at: anchor)
    }
    override func rightMouseDown(with event: NSEvent) { pendingChooser = nil; takeKeyboard(); rightHeld = true; perform(pointer.interrupt(press: true)); rightDown = convert(event.locationInWindow,from:nil) }
    /// A right-click (a press without a drag past the click slop; a drag pans).
    override func rightMouseUp(with event: NSEvent) {
        defer { rightDown = nil; rightHeld = false; rightZoomAnchor = nil; rightZoomPrevious = nil }
        guard let down = rightDown,!CanvasPointer.isPan(from:down,to:convert(event.locationInWindow,from:nil)) else { return }
        let show = controls.designProbe?(), update = controls.libraryUpdate?(), library = controls.libraryShow?()
        if show != nil || update != nil || library != nil {
            designAction = show; updateAction = update; libraryAction = library
            let menu = NSMenu()
            func add(_ title: String, _ action: Selector, _ symbol: String) {
                let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
                item.target = self; item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil); menu.addItem(item)
            }
            if update != nil { add("Update from Library", #selector(updateFromLibrary(_:)), "arrow.triangle.2.circlepath") }
            if show != nil { add("Show in Design…", #selector(showInDesign(_:)), "rectangle.3.group") }
            if library != nil { add("Show in Library", #selector(showInLibrary(_:)), "books.vertical") }
            menu.popUp(positioning: nil, at: convert(event.locationInWindow, from: nil), in: self)
        } else { controls.onRightClick?() }
    }
    private var designAction: (@MainActor () -> Void)?
    private var updateAction: (@MainActor () -> Void)?, libraryAction: (@MainActor () -> Void)?
    @objc private func showInDesign(_ item: NSMenuItem) { let run = designAction; clearMenuActions(); run?() }
    @objc private func updateFromLibrary(_ item: NSMenuItem) { let run = updateAction; clearMenuActions(); run?() }
    @objc private func showInLibrary(_ item: NSMenuItem) { let run = libraryAction; clearMenuActions(); run?() }
    private func clearMenuActions() { designAction = nil; updateAction = nil; libraryAction = nil }
    override func scrollWheel(with event:NSEvent) {
        scroll(by: .init(x: event.scrollingDeltaX, y: event.scrollingDeltaY),
               zooming: !event.modifierFlags.isDisjoint(with: [.command, .control]),
               precise: event.hasPreciseScrollingDeltas, at: convert(event.locationInWindow, from: nil))
    }
    override func magnify(with event:NSEvent) { perform(pointer.cancelEdit()); zoom(by:max(0.1,1+Double(event.magnification)),at:convert(event.locationInWindow,from:nil)) }
    #else
    @objc private func rectangle(_ gesture: UILongPressGestureRecognizer) {
        guard let phase = CanvasPointer.Phase(gesture.state) else { return }
        perform(pointer.longPress(phase, at: gesture.location(in: self), modifiers: .init(gesture.modifierFlags), measuring: controls.measurement.active) { rectangleBegins($0) })
    }
    @objc private func pan(_ gesture:UIPanGestureRecognizer) {
        if let phase = CanvasPointer.Phase(gesture.state) {
            perform(pointer.pan(phase, at: gesture.location(in:self), translation: gesture.translation(in:self), touches: gesture.numberOfTouches,
                                modifiers: .init(gesture.modifierFlags), measuring: controls.measurement.active) { editBegins($0, detached: $1) })
        }
        gesture.setTranslation(.zero,in:self)
    }
    override var canBecomeFirstResponder: Bool { true }
    /// No scene yet: every touch, pointer and gesture goes past the canvas.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { build == nil ? nil : super.hitTest(point, with: event) }
    override func didMoveToWindow() { super.didMoveToWindow(); if window != nil && controls.automaticallyFocusesKeyboard { becomeFirstResponder() } }
    /// Hardware keyboard: the same canvas keys as the Mac; Esc also cancels and deselects.
    override func pressesBegan(_ presses: Set<UIPress>,with event: UIPressesEvent?) {
        guard build != nil else { super.pressesBegan(presses,with:event); return }
        if let key = presses.first?.key, key.modifierFlags == .command, key.charactersIgnoringModifiers.lowercased() == "f", let find = controls.onFind {
            find(); return
        }
        if let key = presses.first?.key, key.modifierFlags == .control, key.charactersIgnoringModifiers.lowercased() == "m" {
            measureShortcut(); return
        }
        guard let key = presses.first?.key,key.modifierFlags.isDisjoint(with:[.command,.control,.alternate]) else { super.pressesBegan(presses,with:event); return }
        if key.keyCode == .keyboardEscape {
            perform(pointer.escape(measuring: controls.measurement.active) { onKey?("\u{1B}",nil) == true })
            return
        }
        let arrow: (Int64, Int64)? = switch key.keyCode {
        case .keyboardUpArrow: (0, 1); case .keyboardDownArrow: (0, -1); case .keyboardLeftArrow: (-1, 0); case .keyboardRightArrow: (1, 0); default: nil
        }
        if let arrow, arrowKey(arrow.0, arrow.1, shift: key.modifierFlags.contains(.shift)) { return }
        guard let c = Self.canvasKey(key,delete:[.keyboardDeleteOrBackspace,.keyboardDeleteForward].contains(key.keyCode)),
              onKey?(c,nil) == true else { super.pressesBegan(presses,with:event); return }
    }
    override func selectAll(_ sender: Any?) { controls.onSelectAll?() }
    override func delete(_ sender: Any?) { controls.onDelete?() }
    override func copy(_ sender: Any?) { controls.onCopy?() }
    override func cut(_ sender: Any?) { controls.onCut?() }
    override func paste(_ sender: Any?) { controls.onPaste?() }
    override func canPerformAction(_ action: Selector,withSender sender: Any?) -> Bool {
        guard build != nil else { return false }
        return switch action {
        case #selector(selectAll(_:)): controls.onSelectAll != nil
        case #selector(delete(_:)): controls.canDelete?() == true
        case #selector(copy(_:)), #selector(cut(_:)): controls.canCopy?() == true
        case #selector(paste(_:)): controls.canPaste?() == true
        default: super.canPerformAction(action,withSender:sender)
        }
    }
    @objc private func tap(_ gesture:UITapGestureRecognizer) {
        becomeFirstResponder()
        perform(pointer.tap(gesture.location(in:self), modifiers: .init(gesture.modifierFlags)) { onKey?("\u{1B}",nil) == true })
    }
    @objc private func open(_ gesture:UITapGestureRecognizer) { perform(pointer.doubleTap(modifiers: .init(gesture.modifierFlags), measuring: controls.measurement.active)) }
    /// Touch has no hover: while a tool places, its object shows where the finger lands, before the tap places it (I6).
    override func touchesBegan(_ touches: Set<UITouch>,with event: UIEvent?) {
        super.touchesBegan(touches,with:event)
        pendingChooser = nil // a new touch (a double tap's second lists the spot through `open`)
        if controls.placing,let touch = touches.first,touch.type != .indirectPointer { hover(touch.location(in:self)) }
    }
    @objc private func hovered(_ gesture:UIHoverGestureRecognizer) { hover([.began,.changed].contains(gesture.state) ? gesture.location(in:self) : nil) }
    @objc private func pinch(_ gesture:UIPinchGestureRecognizer) { cancelRectangle(); panRecognizer?.isEnabled = true; perform(pointer.cancelEdit()); zoom(by:max(0.1,gesture.scale),at:gesture.location(in:self)); gesture.scale=1 }

    #endif
}

#if os(macOS)
extension CanvasPointer.Modifiers {
    init(_ flags: NSEvent.ModifierFlags) {
        self = []
        if flags.contains(.shift) { insert(.shift) }
        if flags.contains(.command) { insert(.command) }
        if flags.contains(.option) { insert(.option) }
    }
}
#else
extension CanvasPointer.Modifiers {
    init(_ flags: UIKeyModifierFlags) {
        self = []
        if flags.contains(.shift) { insert(.shift) }
        if flags.contains(.command) { insert(.command) }
        if flags.contains(.alternate) { insert(.option) }
    }
}
extension CanvasPointer.Phase {
    /// nil for the states a canvas gesture ignores.
    init?(_ state: UIGestureRecognizer.State) {
        switch state {
        case .began: self = .began
        case .changed: self = .changed
        case .ended: self = .ended
        case .cancelled, .failed: self = .cancelled
        default: return nil
        }
    }
}
#endif

#if os(macOS)
extension BoardCanvasView: NSPopoverDelegate {
    func popoverDidClose(_ notification: Notification) { chooserClosed() }
}

extension BoardCanvasView: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard build != nil else { return false }
        return switch item.action {
        case #selector(selectAll(_:))?: controls.onSelectAll != nil
        case #selector(delete(_:))?: controls.canDelete?() == true
        case #selector(copy(_:))?, #selector(cut(_:))?: controls.canCopy?() == true
        case #selector(paste(_:))?: controls.canPaste?() == true
        default: true
        }
    }
}
#endif

#if os(iOS)
extension BoardCanvasView: UIGestureRecognizerDelegate {
    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard gesture is UILongPressGestureRecognizer else { return true }
        return controls.onRectangleBegin?(world(gesture.location(in: self)), camera.ticksPerPixel * metal.contentsScale) == true
    }
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        gesture is UITapGestureRecognizer && other is UITapGestureRecognizer
            || gesture is UILongPressGestureRecognizer && other is UIPinchGestureRecognizer
            || gesture is UIPinchGestureRecognizer && other is UILongPressGestureRecognizer
    }
}

/// Long-press (touch without a keyboard): a native menu with Probe Net for the net under the finger, Update from Library, Show in Design… and Show in Library for the selection.
extension BoardCanvasView: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        let name = net(at: location), show = controls.designProbe?(), update = controls.libraryUpdate?(), library = controls.libraryShow?()
        guard name != nil || show != nil || update != nil || library != nil else { return nil }
        menuAnchor.center = location
        return UIContextMenuConfiguration(actionProvider: { [weak self] _ in
            // A highlight key of a repeated net name carries its identity after U+001F; the menu shows the name.
            UIMenu(title: name.map { String($0.split(separator: "\u{1F}").first ?? Substring($0)) } ?? "",
                   children: (name.map { name in [UIAction(title: "Probe Net", image: UIImage(systemName: "scope")) { _ in self?.controls.onProbe?(name) }] } ?? [])
                + (update.map { update in [UIAction(title: "Update from Library", image: UIImage(systemName: "arrow.triangle.2.circlepath")) { _ in update() }] } ?? [])
                + (show.map { show in [UIAction(title: "Show in Design…", image: UIImage(systemName: "rectangle.3.group")) { _ in show() }] } ?? [])
                + (library.map { library in [UIAction(title: "Show in Library", image: UIImage(systemName: "books.vertical")) { _ in library() }] } ?? []))
        })
    }
    func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configuration: UIContextMenuConfiguration,
                                highlightPreviewForItemWithIdentifier identifier: any NSCopying) -> UITargetedPreview? {
        let parameters = UIPreviewParameters(); parameters.backgroundColor = .clear
        return UITargetedPreview(view: menuAnchor, parameters: parameters)
    }
}
#endif
