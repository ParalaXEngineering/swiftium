import CoreGraphics
import Foundation
import Observation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

@MainActor @Observable public final class CanvasControls {
    public init() {}
    /// How far (view points) from a handle a press still takes it: a fingertip on iPad.
    #if os(iOS)
    public static let handleReach = 22.0
    #else
    public static let handleReach = 5.0
    #endif
    public var automaticallyFocusesKeyboard = true
    @ObservationIgnored public var retainedCamera: (document: DocumentID, view: PCBViewState, fit: Int, zoom: Double, focus: Int)?
    /// The tab's Metal renderer build of its current scene (by the viewer's revision), started off the main actor by the
    /// tab's first canvas: a canvas shown again (tab switch, 2D after 3D) reuses it. Released (a build in flight cancelled)
    /// with the tab or for a newer revision. The build is the app's `RendererBuild` (Metal), opaque here; the app reads it typed.
    @ObservationIgnored public var retainedRenderer: (revision: Int, build: AnyObject)?
    /// Renderer builds started ahead by scene revision (the template canvas's items): showing one of these revisions installs
    /// its build instead of starting one.
    @ObservationIgnored public var preparedRenderers: [Int: AnyObject] = [:]
    /// What `editOverlay` draws instead (editor-ux G4): the canvas sets it on the scene renderer as its hide mask, with the
    /// overlay, so hiding never rebuilds a scene or a renderer. Replaces the viewers' `shownScene`.
    public var hidden: Set<SceneIdentity> = [] { didSet { if hidden != oldValue { editRevision &+= 1 } } }
    @ObservationIgnored private var mounted: (document: DocumentID?, canvas: Int) = (nil, 0)
    /// A document tab's canvas instance (`DocumentCanvas`, `.id`) for what it shows (nil: no scene): the first document after no
    /// scene adopts the canvas mounted empty; another document, or no scene after one, mounts a new canvas. Called from `body`.
    public func canvasMount(for document: DocumentID?) -> Int {
        if mounted.document != document {
            if mounted.document != nil { mounted.canvas += 1 }
            mounted.document = document
        }
        return mounted.canvas
    }
    public var fit = 0
    /// The file's last 2D view (scene ticks), which the first fit frames (`fit` 0); Fit commands frame the board.
    @ObservationIgnored public var fileViewport: SceneBounds?
    public var fitAll = false
    public var zoom = 1.0
    public var flipped = false
    public var hiddenLayers: Set<PcbLayer> = [] { didSet { if hiddenLayers != oldValue { onHiddenLayers?() } } }
    /// The PCB viewer reframes its net highlight on the shown layers (membership and the overlay do not depend on them).
    @ObservationIgnored public var onHiddenLayers: (@MainActor () -> Void)?
    /// PCB and footprint tabs (editor-ux B5): drawn above the other layers, picked first, where new footprint objects go; nil on
    /// sheets and symbols.
    public var currentLayer: PcbLayer? { didSet { if currentLayer != oldValue { onHiddenLayers?() } } }
    public var singleLayer = SingleLayerMode.off { didSet { if singleLayer != oldValue { onHiddenLayers?() } } }
    /// iPad: the layer rail shows full names and its footer (the capsule's Layers button); the Mac widens it under the pointer.
    public var railExpanded = false
    public var opacity = 0.75 { didSet { if opacity != oldValue { onOpacity?() } } }
    /// The PCB viewer redraws a selected component's overlay, which carries the layer opacity in its colours.
    @ObservationIgnored public var onOpacity: (@MainActor () -> Void)?
    /// Settings > Display, set by the canvas from the app's preferences; the PCB viewer then recolours its overlay (after the
    /// view update that set it).
    @ObservationIgnored public var palette = DisplaySettings.palette {
        didSet { if palette != oldValue { Task { @MainActor [weak self] in self?.onPalette?() } } }
    }
    @ObservationIgnored public var onPalette: (@MainActor () -> Void)?
    /// The board's area (`PCB3DScene.boardRings`) the realistic palette composes substrate and mask on; nil for the Altium palettes
    /// and until the PCB viewer has loaded it. Observed: the canvas redraws when it arrives.
    public var boardRings: [[ScenePoint]]?
    public var measurement = CanvasMeasurement() { didSet { editRevision &+= 1 } }
    public var measurementUnit = LengthUnit.mil { didSet { editRevision &+= 1 } }
    /// Show on Board (rule editor): the violations marked over the board, drawn with the guides.
    public var violationMarkers: [ViolationMarker] = [] { didSet { editRevision &+= 1 } }
    /// The live check's violations of the shown version (`PcbViewer`), by key; a stale pour's are filtered out.
    public var liveMarkers: [ViolationMarker] = [] { didSet { if liveMarkers != oldValue { editRevision &+= 1 } } }
    /// The status bar's clue toggle (drc-view): off, the live markers are not drawn (the ratsnest and a focused violation's
    /// lit objects stay). Persisted in `EditorSettings.store`, shown by default.
    public var showsRuleClues = EditorSettings.store.object(forKey: CanvasControls.rulesCluesKey) as? Bool ?? true {
        didSet { if showsRuleClues != oldValue { editRevision &+= 1; EditorSettings.store.set(showsRuleClues, forKey: Self.rulesCluesKey) } }
    }
    public static let rulesCluesKey = "showsRuleClues"
    /// drc-view U2: the focused violation's beacon (`PcbViewer.focusViolation`), drawn with the clues on or off; while it is set
    /// the canvas draws no bubble.
    public var beacon: ViolationBeacon? { didSet { if beacon != oldValue { editRevision &+= 1 } } }
    /// A click on a single violation's bubble: the viewer focuses that violation (a group's click zooms in on the canvas).
    @ObservationIgnored public var onFocusViolation: (@MainActor (PcbRuleCheck.Violation.Key) -> Void)?
    /// The violations a drag would add (`PcbDrc.preview` on the drag pause); empty when no drag runs.
    public var previewMarkers: [ViolationMarker] = [] { didSet { if previewMarkers != oldValue { editRevision &+= 1 } } }
    /// The live check's ratsnest: the missing connections of its broken nets (a stale net draws none).
    public var ratsnest: [PcbConnectivity.Line] = [] { didSet { if ratsnest != oldValue { editRevision &+= 1 } } }
    /// The ratsnest a drag or placement would leave (`ratsnest` with the nets it changes redrawn, `PcbConnectivity.Change`);
    /// nil when no preview runs or it is above the preview bounds. The canvas draws it instead of `ratsnest`.
    public var previewRatsnest: [PcbConnectivity.Line]? { didSet { if previewRatsnest != oldValue { editRevision &+= 1 } } }
    /// The board's pours that need a repour (DF-820): a "Needs repour" pill at each one's outline corner, drawn with the guides.
    public var repourBadges: [ScenePoint] = [] { didSet { if repourBadges != oldValue { editRevision &+= 1 } } }
    @ObservationIgnored public var measurementAnchors: [ScenePoint] = []
    @ObservationIgnored public var onCanvasCancel: (@MainActor () -> Void)?
    public func cancelGesture() { onEditCancel?(); onCanvasCancel?() }
    public func measure(_ point: ScenePoint, ticksPerPoint: Double) {
        measurement.click(point, anchors: measurementAnchors, ticksPerPoint: ticksPerPoint)
    }
    /// The measured line, one point wide (pixel-sized, `scale` device pixels per point), and its label 12 points above the
    /// middle (text is not pixel-sized: a zoom sets the guides again).
    public func measurementObjects(document: DocumentID, unit: Double, scale: Double = 1) -> [PCBSceneObject] {
        guard let start = measurement.start, let end = measurement.end else { return [] }
        let identity = SceneIdentity.schematic(.init(document, 0)!), color = DisplaySettings.selection(DisplaySettings.theme)
        let label = SceneText(anchor: .init(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2 + unit * 12), height: unit * 12, strokeWidth: 0,
                              rotation: 0, mirrored: false, kind: 1, font: "Arial", text: measurement.text(measurementUnit), justification: 1)
        var line = PCBSceneObject(identity: identity, layer: .schematic, geometry: .track(start: start, end: end, width: scale), color: color)
        line.pixelSized = true
        return [line, .init(identity: identity, layer: .schematic, geometry: .text(label), color: color)]
    }
    public var error: String?
    /// A press that may start a drag: world point, world units per view point and whether ⌥ moves only what is grabbed (G3).
    @ObservationIgnored public var onEditBegin: (@MainActor (ScenePoint,Double,Bool) -> Bool)?
    @ObservationIgnored public var onEditChange: (@MainActor (ScenePoint) -> Void)?
    @ObservationIgnored public var onEditEnd: (@MainActor (ScenePoint) -> Void)?
    @ObservationIgnored public var onEditCancel: (@MainActor () -> Void)?
    /// Empty-canvas selection gesture, shared by sheet and library editors.
    @ObservationIgnored public var onRectangleBegin: (@MainActor (ScenePoint, Double) -> Bool)?
    @ObservationIgnored public var onRectangle: (@MainActor (SceneBounds, Bool, Bool) -> Void)?
    public var accessibilityName = "PCB canvas"
    public var accessibilityHint: String?
    public var grid: Double?
    public var editOverlay: [PCBSceneObject] = [] { didSet { editRevision &+= 1 } }
    @ObservationIgnored public var ticksPerPoint = 1.0
    /// The drawn zoom against the fitted view (the canvas status pill); nil before the first fit.
    public var zoomPercent: Int?
    /// The fitted view's scale, kept with the retained camera when the canvas is rebuilt (100 % fits the document).
    @ObservationIgnored public var fitTicks = 0.0
    /// The width in points at the canvas's right edge covered by the layer rail; fit and focus frame the area left of it.
    @ObservationIgnored public var trailingInset = 0.0
    /// The object point the pointer snaps to (footprint editor, board): the canvas draws it in its own small overlay, so a change
    /// costs no edit overlay or guide rebuild (no `editRevision` bump; the canvas observes it).
    public var snapMarker: ScenePoint? {
        didSet {
            #if DEBUG
            if snapMarker != oldValue { snapMarkerSets += 1 }
            #endif
            // Every place that clears the marker clears the guides too.
            if snapMarker == nil, !snapGuides.isEmpty { snapGuides = [] }
        }
    }
    /// DF-1330: the board's object axis guides, pairs (aligned object point, snapped pointer point), one per locked axis; drawn
    /// in the snap marker's overlay. Set after `snapMarker` (a nil marker clears them).
    public var snapGuides: [ScenePoint] = []
    #if DEBUG
    /// Changes of `snapMarker`, each one marker overlay set on the canvas (perf: `pcb-snap-hover`).
    @ObservationIgnored public private(set) var snapMarkerSets = 0
    #endif
    public var placementBox: SceneBounds? { didSet { if placementBox != oldValue { editRevision &+= 1 } } }
    public private(set) var editRevision = 0
    /// The library editor's newest scene revision (editor-ux G4): the canvas keeps drawing the edit overlay it has until it draws
    /// that scene, so a moved object never shows at both places, nor at neither, while the scene that hides it (or has it moved) is built.
    @ObservationIgnored public var sceneRevision = 0
    /// The scene revision of the last frame the canvas finished drawing (-1: a canvas shows the tab but drew nothing yet; nil: no
    /// canvas ever showed it, as in tests): a sheet takes gestures and drafts only on what is drawn (editor-ux I1).
    @ObservationIgnored public var drawnRevision: Int?
    /// Observed, set once per installed scene (not per frame), after the view update: the revision whose renderer the canvas installed (-1: none yet; nil:
    /// no canvas, as in tests). The library editor keeps "Loading library geometry…" until another item's scene is installed.
    public var installedRevision: Int?
    /// Tap/click without drag: world point, world units per view point (for hit tolerance) and whether Shift or Command extends
    /// the selection. The viewer selects a single object under the point itself (or clears the selection) and returns the
    /// choices when several are there, which the canvas lists.
    @ObservationIgnored public var onPick: (@MainActor (ScenePoint, Double, Bool) -> [PickChoice])?
    /// Every object at the last click's spot when it held two or more (editor-ux F5), as rows that only select: a double-click
    /// there lists them in the chooser instead of calling `onOpen`. The viewer sets it in `onPick`; the canvas clears it first.
    @ObservationIgnored public var spotChoices: [PickChoice] = []
    #if DEBUG
    /// Screenshots: centres this world point and clicks it (PCB `-pick`), or only centres it (`-centre`), once the canvas is shown.
    @ObservationIgnored public var debugPick: (point: ScenePoint, click: Bool)?
    #endif
    /// A double-click (double tap) on an object: the library editor edits its properties in the bar (editor-ux F2).
    @ObservationIgnored public var onOpen: (@MainActor () -> Void)?
    /// The pointer's world point over the canvas (Mac, iPad pointer, a drag), for the bottom bar's cursor X/Y; nil outside.
    public var cursor: ScenePoint?
    /// Each change of `cursor`: the library editor's object being placed follows the pointer (editor-ux D1).
    @ObservationIgnored public var onHover: (@MainActor (ScenePoint?) -> Void)?
    /// World units per view point at the last `onHover` (the view scale; 0 before a canvas sets it), for a hover's reach.
    @ObservationIgnored public var hoverTicksPerPoint = 0.0
    /// A tool other than Select (I6): the Mac pointer is a crosshair, with `glyph` (an icon name) beside it for a tool whose object
    /// does not float under the pointer; a touch shows the floating object where it lands (iPad).
    public private(set) var placing = false
    public private(set) var glyph: String?
    /// A paste floats in Select (the board controller keeps it): a click places it, so a bubble click must not take it.
    public var floating = false
    public func show(placing: Bool, glyph: String?) { self.placing = placing; self.glyph = glyph }
    public func show(_ tool: PlacementTool) {
        show(placing: tool != .select, glyph: tool != .select && !tool.floats ? CommandInfo.icon(for: tool) : nil)
    }
    /// Mac: a right-click without a drag; the library editor ends the object being placed, a second one leaves the tool.
    @ObservationIgnored public var onRightClick: (@MainActor () -> Void)?
    /// Escape on the focused canvas.
    @ObservationIgnored public var onDeselect: (@MainActor () -> Void)?
    /// The system's Edit > Select All and Delete while the canvas has the keyboard.
    @ObservationIgnored public var onSelectAll: (@MainActor () -> Void)?
    @ObservationIgnored public var onDelete: (@MainActor () -> Void)?
    /// An arrow key on the canvas: the selection moves (x, y) grid steps (Up is +1 y, Shift 10 steps); true when the key was
    /// taken (moved, queued or refused with a reason), false to let it go on.
    @ObservationIgnored public var onNudge: (@MainActor (Int64, Int64) -> Bool)?
    @ObservationIgnored public var canDelete: (@MainActor () -> Bool)?
    @ObservationIgnored public var onCopy: (@MainActor () -> Void)?
    @ObservationIgnored public var onCut: (@MainActor () -> Void)?
    @ObservationIgnored public var onPaste: (@MainActor () -> Void)?
    @ObservationIgnored public var canCopy: (@MainActor () -> Bool)?
    @ObservationIgnored public var canPaste: (@MainActor () -> Bool)?
    /// What Zoom to Selection frames (the selection, else the highlighted net); setting it redraws.
    public var highlight: CGPath?
    /// The selection, drawn in the canvas's render pass. Set before `highlight`.
    @ObservationIgnored public var selection: SelectionOverlay? { didSet { selectionRevision &+= 1 } }
    /// Observed: a new selection with the same bounds as the last (an equal `highlight`) must still redraw.
    public private(set) var selectionRevision = 0
    /// The highlight is the highlighted net, which the renderer draws (`netColors`): `highlight` only frames it. Set before `highlight`.
    @ObservationIgnored public var highlightNet = false
    /// Net highlight and colour overrides (project view state): these scene objects are painted again on top in their colour,
    /// and `netDim` (straight RGBA) fades everything else first (Altium's mask mode). Set both before bumping `netRevision`.
    @ObservationIgnored public var netColors: [SceneIdentity: SceneColor] = [:]
    @ObservationIgnored public var netDim: SIMD4<Float>?
    /// Schematic: the overlay objects themselves (override halos, then the nets in their own colours), used instead of `netColors`.
    @ObservationIgnored public var netOverlayObjects: [PCBSceneObject]?
    @ObservationIgnored public var searchOverlayObjects: [PCBSceneObject]?
    @ObservationIgnored public var searchDim: SIMD4<Float>?
    public var overlayDim: SIMD4<Float>? { searchOverlayObjects == nil ? netDim : searchDim }
    /// Overlay tracks and arcs at least this many points wide (the schematic's bolder highlighted net); 0 keeps true widths.
    @ObservationIgnored public var netMinimumLineWidth = 0.0
    public var netRevision = 0
    @ObservationIgnored public var netLabelSource: (revision: Int, picker: PCBPicker)?
    public var netNamesEnabled = DisplaySettings.netNames
    /// A canvas click off the highlighted net clears it.
    @ObservationIgnored public var onClearHighlight: (@MainActor () -> Void)?
    /// Bumped to frame the highlighted selection.
    @ObservationIgnored public var onFind: (@MainActor () -> Void)?
    public var focus = 0
    /// Bumped to give the canvas the keyboard (the toolbar's letter popup).
    public var keyboardRequest = 0
    /// Net Probe: the net under a world point (with a tolerance in world units), for Option-click and the long-press menu.
    @ObservationIgnored public var netAt: (@MainActor (ScenePoint, Double) -> String?)?
    /// Net Probe: opens the probe of a net.
    @ObservationIgnored public var onProbe: (@MainActor (String) -> Void)?
    /// Show in Design… for the current selection (the context menu), nil when it has nothing to show.
    @ObservationIgnored public var designProbe: (@MainActor () -> (@MainActor () -> Void)?)?
    /// Show in Library for the selected part or PCB component (the context menu), nil when it has none.
    @ObservationIgnored public var libraryShow: (@MainActor () -> (@MainActor () -> Void)?)?
    /// Update from Library for the selected parts (the sheet context menu, PF5), nil when the selection has none.
    @ObservationIgnored public var libraryUpdate: (@MainActor () -> (@MainActor () -> Void)?)?
    /// The layer state the canvas draws (its camera's): hidden layers, current layer and single layer mode.
    public var layerView: PCBViewState {
        var view = PCBViewState(flipped: flipped, hiddenLayers: hiddenLayers); view.currentLayer = currentLayer; view.singleLayer = singleLayer
        return view
    }
    /// Those of `layers` the canvas does not draw (hidden, or left out by single layer mode), which picking skips too; with
    /// `multiLayer`, those it draws no Multi-Layer object on.
    public func undrawn(_ layers: [PcbLayer], multiLayer: Bool = false) -> Set<PcbLayer> {
        let view = layerView; return Set(layers.filter { !(multiLayer ? view.showsMultiLayer(on: $0) : view.shows($0)) })
    }
    /// + and −: the next (`step` 1) or previous (−1) layer of `layers`, in rail order, that is not hidden, wrapping around.
    public func cycleLayer(_ layers: [PcbLayer], by step: Int) {
        let n = layers.count, start = currentLayer.flatMap(layers.firstIndex) ?? (step > 0 ? n - 1 : 0)
        guard n > 0 else { return }
        for k in 1...n {
            let layer = layers[((start + k * step) % n + n) % n]
            if !hiddenLayers.contains(layer) { currentLayer = layer; return }
        }
    }
    /// The app's frame-rate overlay samples (`frames`, created on first use); not observed, so recording a frame never
    /// invalidates SwiftUI (which would request another frame).
    @ObservationIgnored public var framesSlot: AnyObject?
}
