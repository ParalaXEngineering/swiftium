import Foundation
import Observation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumModel
import SwiftiumSession

/// A board tab's editing (decision D5: a third controller beside `LibraryViewer` and `SheetViewer`, sharing values, not code):
/// rectangle select, the in-place move of free primitives and the connected drag of a free track's run or of a free via or pad
/// with its tracks. A move is previewed
/// off the main actor (`PreviewRunner`: the moved rows of a fork in `controls.editOverlay`, the originals masked by
/// `controls.hidden`, set together) and committed as one
/// `PcbEdit.delta` through the board's `PcbConstraintsModel`, whose undo and redo then undo it. The click select and extend
/// stay the viewer's `onPick`; Escape with no move stays its deselect. With a placement tool (3b: track, arc, via, pad, fill,
/// region, text) clicks add points instead and each finished object commits as one "Place" transaction (`click`, `finishObject`).
@MainActor @Observable public final class BoardEditController {
    /// The board's editing session (the window's `PcbConstraintsModel` of this board, shared with Properties and the Layer Stack
    /// and Rules tabs); nil: read only (an ASCII board, or not wired), so no move starts. Weak: a closed board's model goes.
    @ObservationIgnored public weak var constraints: PcbConstraintsModel?
    /// Why the last press on the selection could not move it, or why its move's commit was refused; the next press clears it.
    public var error: String? { didSet { if error != nil { errorRaises &+= 1 } } }
    /// Bumped on each non-nil `error`, so the status bar restarts its clear timer for a refusal raised again with the same text.
    public private(set) var errorRaises = 0
    /// The capsule's Multi-select (touch has no Shift): clicks and rectangles add to the selection.
    public var extendSelection = false
    /// The tab's snap grid step in ticks and Snap to Grid (owner Q5: 5 mil with Snap on, Altium's usual default; not read from
    /// the board file). A move snaps its grabbed point to it.
    public var grid = 5 * LengthUnit.mil.ticks { didSet { if showGrid { controls.grid = max(1, grid) } } }
    public var snap = true
    /// The layers the object snap looks at (Shift+E, the Grid and Snap dialog); starts from the preference, kept as it.
    public var snapScope = EditorSettings.snapScope() { didSet { EditorSettings.setSnapScope(snapScope, store: snapStore) } }
    /// The grid drawn on the canvas (off by default); the Grid and Snap dialog (⌘G).
    public var showGrid = false { didSet { controls.grid = showGrid ? max(1, grid) : nil } }
    public var editingGrid = false
    public let tab: DocumentTab
    /// The viewer's canvas controls (`install`).
    @ObservationIgnored public private(set) var controls = CanvasControls()
    /// The rotation step in degrees (Settings > PCB, DF-1480), read at each Space; tests set it.
    @ObservationIgnored public var rotationStep: () -> Double = { EditorSettings.rotationStep() }
    @ObservationIgnored private weak var viewer: PcbViewer?
    /// The move being dragged: the press point, the grabbed point (the pressed row's reference point, which snaps to the grid),
    /// what moves, the version it is on, the last offset and the turn about the grabbed point (Space, DF-1113).
    private struct Move {
        /// The selected rows as shown (an in-place move), a pressed free track end (its plain reshape: that end moves), or the
        /// pressed object's run (a connected drag: the window, built at the press so a refusal shows on the click; its grab: the
        /// pressed track's `.segment`, the joint at a pressed end's `.corner`, a via's or pad's or a selection's `.whole`; the grid
        /// its engine snaps to).
        /// `polygon`: one selected polygon moved whole (`vertex` and `edge` nil), its corner `vertex` dragged (pcb-copper C2a) or its
        /// straight `edge` moved parallel to itself (poly-handles P2), on `board`, its pour `pieces` found once at the press.
        /// `polygonInsert`: a new corner on straight `edge` of one selected polygon, dragged from the press (DF-1251).
        enum Rows {
            case selection([PrimitiveRef: LibraryPrimitive]), end(PrimitiveRef, Track, last: Bool), run(RouteGraph, grab: TrackDrag.Grab, grid: Double)
            case polygon(PolygonID, vertex: Int?, edge: Int? = nil, board: Board, pieces: Set<PrimitiveRef>)
            case polygonInsert(PolygonID, edge: Int, board: Board, pieces: Set<PrimitiveRef>)
        }
        var start, grab: ScenePoint; var rows: Rows; var base: VersionToken; var offset: (x: Int64, y: Int64) = (0, 0)
        /// The degrees everything moving turns about `pivot` (Space, one rotation step each, DF-1480, DF-1486), in [0, 360): a
        /// selection's free `rows` hold them turned (`unturned`: as pressed), its polygons turn in `delta`, its components in `turned`.
        var degrees = 0.0
        var unturned: [PrimitiveRef: LibraryPrimitive]?
        /// X and Y (U5): a selection's free `rows` and polygons mirrored left-right about `pivot` before the turn (as a paste, DF-1500).
        var mirrored = false
        /// A run carried whole and turned (DF-1195): its via and pad seeds turned by `degrees` about `pivot` once per press (the
        /// engine turns its tracks' carried points the same way, `RouteGraph.drag`).
        var carried: [PrimitiveRef: LibraryPrimitive]?
        /// The grabbed point on whole ticks: the one pivot of the turn (DF-1230).
        var pivot: SchematicPoint { SchematicPoint(x: Int64(grab.x.rounded()), y: Int64(grab.y.rounded())) }
        /// The pivot of the components' origins: nil (each about its own origin, as Properties Rotation) for one component moved
        /// alone, else `pivot`.
        var componentPivot: SchematicPoint? {
            if components.count == 1, polygons.isEmpty, case let .selection(r) = rows, r.isEmpty { return nil }
            return pivot
        }
        /// The offset puts the grabbed point on an object point (`objectSnap`): a connected drag passes it in whole ticks.
        var onObject = false
        /// The components a selection move carries (committed through `MoveComponent`) and their child rows (previewed only).
        var components: [ComponentID] = [], children: [PrimitiveRef: LibraryPrimitive] = [:]
        /// The carried components turned (Space, DF-1230): the shown board with them placed by `MoveComponent`'s rules about
        /// `componentPivot` (`BoardDelta.componentsTurned`); their `children` are read from it and the preview applies to it.
        var turned: Board?
        /// The polygons a selection move carries with its rows (each unpoured, as a polygon moved alone), on `board`.
        var polygons: [PolygonID] = [], board: Board?
        /// DF-1231: a component's designator or comment dragged alone (`rows` that text alone), committed as `PcbEdit.componentText`.
        var text: PrimitiveRef?
    }
    @ObservationIgnored private var move: Move?
    /// A committed move's base: its overlay stays until the viewer shows another version (whose scene draws the rows moved).
    @ObservationIgnored private var settling: VersionToken?
    /// The wait of a route finished before the rule oracle landed (`place(_:)`): `settling` is held by it until the build lands; a
    /// tool change releases it at once, a newer shown version drops the route with the stale message.
    @ObservationIgnored private var oracleWait: Task<Void, Never>?
    /// A Copy or Cut: the free rows as values (each net by name, a pad's stack with it; no live IDs), the board
    /// they came from and the anchor (the centre of their bounds, on the grid) that floats at the pointer on Paste; pcb-paste C1:
    /// the polygons as values with their record bytes (`PcbClipboard`).
    struct Copied: Sendable {
        var rows: [(row: LibraryPrimitive, net: String?, stack: PadStack?)]
        var source: DocumentID
        var anchor: SchematicPoint
        var polygons: [PcbClipboard.Polygon] = []
        /// pcb-paste C2.
        var components: [PcbClipboard.Component] = []
        /// DF-1500, while it floats: mirrored left-right (`mirrored`), then turned `degrees` counter-clockwise, about `anchor`, before
        /// the offset (`pasting`; X, Y, Space and Shift+Space set them, `turnPlacement`); and Paste Special's options.
        var degrees = 0.0, mirrored = false
        var options = PasteOptions()
        /// Paste Special's "Paste on current layer", resolved when it floats; nil: each keeps its layer.
        var layer: PcbLayer?
    }
    /// Paste Special's options (DF-1500); the defaults are plain Paste's.
    public struct PasteOptions: Sendable, Equatable {
        /// Off: the pasted copper is on no net.
        public var keepNets = true
        /// On: each pasted component keeps its copied designator (off: the next free one, as plain Paste).
        public var duplicateDesignators = false
        /// On: the free rows (not pads, vias) and polygons go to the current layer (off: each keeps its source layer, as Altium).
        public var currentLayer = false
        /// Not in the sheet, set by Paste Special only: each pasted component joins the user classes its source is a member of.
        public var joinsSourceClasses = false
        public init(keepNets: Bool = true, duplicateDesignators: Bool = false, currentLayer: Bool = false, joinsSourceClasses: Bool = false) {
            self.keepNets = keepNets; self.duplicateDesignators = duplicateDesignators
            self.currentLayer = currentLayer; self.joinsSourceClasses = joinsSourceClasses
        }
    }
    /// The Paste Special modal while open (Edit > Paste Special..., ⌥⌘V): its options.
    public struct PasteSpecial: Identifiable, Sendable {
        public let id = UUID()
        public var options = PasteOptions(joinsSourceClasses: true)
    }
    public var pasteSpecial: PasteSpecial?
    /// The board Copy/Cut/Paste clipboard, shared by every board window.
    static let clipboard = EditorClipboard<Copied>()
    /// B1891: the app's system pasteboard for other apps (Word, Pages, Mail; nil in tests and the CLI). Copy and Cut `write` one
    /// item of type identifiers to bytes: `render`'s picture of the copied objects (`clip`) on the view's side and layers with its
    /// palette and opacity (the app's vector PDF and PNG), built off the main actor. Paste inside Swiftium stays on `clipboard`.
    public struct Pasteboard {
        public var write: @MainActor ([String: Data]) -> Void
        public var render: @Sendable (PCBScene, PCBViewState, PCBPalette, Double) -> [String: Data]
        public init(write: @escaping @MainActor ([String: Data]) -> Void, render: @escaping @Sendable (PCBScene, PCBViewState, PCBPalette, Double) -> [String: Data]) {
            self.write = write; self.render = render
        }
    }
    public static var systemPasteboard: Pasteboard?
    /// The scene objects `selection` copies, every layer and text (a component's silkscreen too; `PCBPicker.objects(ownedBy:)`).
    nonisolated static func clip(_ selection: Set<ObjectRef>, picker: PCBPicker) -> PCBScene {
        var components = Set<UInt32>(), polygons = Set<UInt32>(), rows = Set<PrimitiveRef>()
        for object in selection where object.document == picker.board.document {
            switch object {
            case let .primitive(_, ref): rows.insert(ref)
            case let .component(id): components.insert(id.slot)
            case let .polygon(id): polygons.insert(id.slot)
            case .dimension, .schematic: break
            }
        }
        var scene = picker.scene
        scene.objects = picker.objects(ownedBy: components, polygons: polygons, rows: rows)
        return scene
    }
    /// Paste in Select: the copied rows floating at the pointer; a click places them, Esc or a right click drops them.
    @ObservationIgnored private var pasted: Copied? { didSet { controls.floating = pasted != nil } }
    @ObservationIgnored private var pasteTask: Task<Void, Never>?
    /// The shown version's net-name table for the paste preview: built once per version, reused while hovering (`pasteNetBuilds` counts the builds, tests).
    @ObservationIgnored private var pasteNets: (version: VersionToken, table: [String: NetID])?
    @ObservationIgnored public private(set) var pasteNetBuilds = 0
    /// The live check state of the shown version (`PcbViewer.refreshLiveCheck`), nil until its pass ends: a drag previews its
    /// violations against it.
    @ObservationIgnored var liveState: PcbDrc?
    /// A preview's input: the delta on the shown version, its live state and the committed ratsnest the preview redraws.
    struct Preview: Sendable { var delta: BoardDelta; var board: Board; var text: PCBTextContext; var live: PcbDrc?; var ratsnest: [PcbConnectivity.Line] }
    @ObservationIgnored private var runner: PreviewRunner<Preview, VersionToken, (objects: [PCBSceneObject], hidden: Set<SceneIdentity>, markers: [ViolationMarker], ratsnest: [PcbConnectivity.Line]?, outlines: [UInt32: [ShapeVertex]])>?
    /// The placement tool (3b): Select, or a tool whose clicks add points (`click`). A change drops the object in progress and any
    /// move; the Mac pointer shows the tool (`controls.show`).
    public var tool: PlacementTool = .select {
        didSet {
            guard tool != oldValue else { return }
            if let wait = oracleWait { wait.cancel(); oracleWait = nil; settling = nil; queuedClick = nil }
            pasteTask?.cancel(); cancelMove(); error = nil; pasted = nil; queuedPaste = nil; placing = PlacementSequence(tool); placingBase = nil; placingNet = nil; restoreDraftBase(); draft = nil
            controls.show(tool); pointer = tool == .select ? nil : controls.cursor.flatMap { placementSnap($0) }; clearPreview(); updatePreview()
            if tool == .track, let load = viewer?.board { _ = routeOracle(load) }   // usually landed before the first click
            if tool != .select { viewer?.focusViolation(nil) }   // drc-view: a placement tool ends the violation focus (its strip)
        }
    }
    /// The object being placed: its clicked points (`PlacementSequence`, the multi-click rules).
    public private(set) var placing = PlacementSequence(.select)
    /// The last row each tool placed in this session: the next object's template (width, via size; a route's last track and via).
    @ObservationIgnored private var templates: [PlacementTool: LibraryPrimitive] = [:]
    /// The tool's state when Tab's modal opened, for `cancelEditing` (the live preview applies the typed values to it).
    @ObservationIgnored private var draftBase: (tool: PlacementTool, template: LibraryPrimitive?, chosenWidth: Int64?, corner: RouteCorner, radius: Int64?, layer: PcbLayer?)?
    /// B1889: the floating paste as it was when Tab's modal opened on it (`editPaste`), for `cancelEditing`.
    @ObservationIgnored private var pasteDraftBase: Copied?
    /// Tab with a tool active (editor-ux F2): the footprint editor's properties modal (`LibraryEditBar`) on the tool's next object,
    /// its template (`toggleEditing`); Done makes it the template (`applyDraft`), Cancel and Esc drop it. Nil otherwise.
    public private(set) var draft: LibraryPrimitiveDraft?
    /// The width Tab set on the Track tool: the user's choice for the route in progress and the next ones, over the Width rule's
    /// preferred width. ponytail: kept for the tab's session and not clamped to the rule's min and max (DF-1233).
    @ObservationIgnored private var chosenWidth: Int64?
    /// The snapped pointer while a tool is active: the object in progress is drawn up to it.
    @ObservationIgnored private var pointer: SchematicPoint?
    /// The version the object in progress was started on (its first click) and the net under that click; a newly shown version drops it.
    @ObservationIgnored private var placingBase: VersionToken?
    @ObservationIgnored private var placingNet: NetID?
    /// The route head (3d, E2; the Track tool): its corner mode (Shift+Space cycles, `cycleCornerMode`) and leg order (Space,
    /// `turnPlacement`), kept across routes; the layer its first click was on, the layer switches (`switchLayer`: the run leaving
    /// the clicked point at that index goes on that layer, a via there) and the width of the track the first click landed on.
    public var cornerMode = RouteCorner.diagonal
    public var cornerSwapped = false
    /// The arc corners' radius in ticks (`,` and `.` change it, Tab sets it); nil = `BoardDelta.routing`'s default. Kept like `cornerMode`.
    public var arcRadius: Int64?
    @ObservationIgnored private var queuedClick: (ScenePoint, Double)?
    /// DF-1400: the click placing a floating paste while another commit settles, and a press held then (`beginMove`); both wait
    /// for `settled()`, Esc, a right click, a tool change or `loadFailed()` drop them.
    @ObservationIgnored private var queuedPaste: ScenePoint?
    @ObservationIgnored private var heldPress: (point: ScenePoint, unit: Double, latest: ScenePoint?)?
    @ObservationIgnored private var routeStart: PcbLayer?
    @ObservationIgnored private var routeSwitches: [Int: PcbLayer] = [:]
    @ObservationIgnored private var clickedWidth: Int64?
    /// The rule oracle of the shown version for the route's widths when the live check has not ended (Online DRC off, or still
    /// checking): asked once per version from the session (`PcbConstraintsModel.ruleOracle`, built off the main actor, DF-1119
    /// closed); nil until it lands, so the route uses the clicked or template width meanwhile.
    @ObservationIgnored private var routeOracle: (version: VersionToken, oracle: PcbRuleOracle?)?
    @ObservationIgnored private var routeOracleTask: Task<Void, Never>?

    public init(tab: DocumentTab) { self.tab = tab }

    /// Installs the canvas hooks of `viewer`, which owns this controller. With a tool active the click, Escape, right click and
    /// double click hooks are the placement's; in Select they stay the viewer's (`onPick`, `onDeselect`).
    func install(on viewer: PcbViewer) {
        self.viewer = viewer; controls = viewer.controls
        let pick = viewer.controls.onPick, deselect = viewer.controls.onDeselect
        viewer.controls.onPick = { [weak self] point, unit, extend in
            if let self, tool != .select { click(point, ticksPerPoint: unit); return [] }
            if let self, pasted != nil { placePaste(at: point); return [] }
            self?.pasteTask?.cancel()   // a Paste still waiting behind the queued Copy is dropped by a click
            return pick?(point, unit, extend) ?? []
        }
        viewer.controls.onDeselect = { [weak self] in
            self?.pasteTask?.cancel()
            if let self, tool != .select { escape() } else if let self, pasted != nil { dropPaste() } else { deselect?() }
        }
        viewer.controls.onRightClick = { [weak self] in self?.rightClick() }
        viewer.controls.onHover = { [weak self] point in self?.hover(point) }
        viewer.controls.onOpen = { [weak self] in if let self, tool != .select { finishObject(doubleClick: true) } }
        runner = PreviewRunner(current: { [weak viewer] in viewer?.board?.version }, work: { input in
            // Only the touched rows of a fork, and a drag's connectors: no full scene or spatial index build per sample.
            guard let fork = try? input.delta.applied(to: input.board.forked()) else { return nil }
            // A placed or moved region draws as its shape twin (the scene builder skips a region whose twin is live).
            func twins(_ refs: Set<PrimitiveRef>) -> [PrimitiveRef] { refs.filter { $0.kind == .regions }.map { PrimitiveRef(.shapeBasedRegions, $0.slot) } }
            let touched = input.delta.touched, drawn = touched.subtracting(input.delta.removed).union(fork.refs)
            // The violations the drag would add (Clearance, Width, Short-Circuit), against the live state of the same version, and
            // the ratsnest it would leave (the nets it changes redrawn, DF-1107 closed).
            let checked = input.live.map { $0.preview(input.delta, text: input.text, ratsnest: true) }
            let ratsnest = input.live.flatMap { live in checked?.ratsnest?.applied(to: input.ratsnest, graph: live.connectivity) }
            // pcb-copper C2a: an edited polygon previews as its empty outline (its pieces and drawn outline hidden); pcb-paste C1: so
            // does a pasted one (a slot live on the fork only).
            let pasted = input.delta.addedPolygons.isEmpty ? [] : (fork.board.polygons.slotsThatMayDiffer(from: input.board.polygons, growing: true) ?? [])
                .filter { fork.board.polygons.isLive($0) && !input.board.polygons.isLive($0) }.map { UInt32($0) }
            let polygons = input.delta.editedPolygons.sorted() + pasted
            return (PCBScene.objects(of: drawn.union(twins(drawn)), in: fork.board, text: input.text) + polygons.flatMap { PCBScene.unpouredObjects($0, in: fork.board) },
                    Set(touched.union(twins(touched)).map(SceneIdentity.pcb)).union(polygons.map(SceneIdentity.polygon)),
                    (checked?.violations ?? []).map { ViolationMarker($0) }, ratsnest, input.delta.changedPolygons.mapValues(\.outline))
        }, deliver: { [weak self] shown in self?.show(shown.objects, hiding: shown.hidden, markers: shown.markers, ratsnest: shown.ratsnest, outlines: shown.outlines) })
        let controls = viewer.controls
        controls.onRectangleBegin = { [weak self] point, unit in self?.rectangleBegins(at: point, unit: unit) ?? false }
        controls.onRectangle = { [weak self] bounds, enclosing, extend in self?.selectRectangle(bounds, enclosing: enclosing, extending: extend) }
        controls.onEditBegin = { [weak self] point, unit, _ in self?.beginMove(at: point, ticksPerPixel: unit) ?? false }
        controls.onEditChange = { [weak self] point in self?.drag(to: point) }
        controls.onEditEnd = { [weak self] point in self?.endMove(at: point) }
        controls.onEditCancel = { [weak self] in self?.cancelMove() }
        controls.onNudge = { [weak self] x, y in self?.nudge(x, y) ?? false }
        controls.canDelete = { [weak self] in self?.canDelete == true }
        controls.onDelete = { [weak self] in Task { await self?.deleteSelection() } }
        controls.canCopy = { [weak self] in self?.canCopy == true }
        controls.canPaste = { [weak self] in self?.canPaste == true }
        controls.onCopy = { [weak self] in self?.enqueueCopy(cut: false) }
        controls.onCut = { [weak self] in self?.enqueueCopy(cut: true) }
        controls.onPaste = { [weak self] in self?.pasteSelection() }
    }

    /// The shown layers' hidden sets, as `onPick` skips them.
    private func undrawn(_ viewer: PcbViewer) -> (hidden: Set<PcbLayer>, through: Set<PcbLayer>) {
        (viewer.controls.undrawn(viewer.layers), viewer.controls.undrawn(viewer.layers, multiLayer: true))
    }

    // MARK: Rectangle select

    /// A rectangle starts on empty canvas only, in Select.
    func rectangleBegins(at point: ScenePoint, unit: Double) -> Bool {
        guard tool == .select, pasted == nil, let viewer, !viewer.showing3D, move == nil, let picker = viewer.board?.picker else { return false }
        let (hidden, through) = undrawn(viewer)
        return picker.candidates(at: point, tolerance: unit * 3, hidden: hidden, multiLayerHidden: through).isEmpty
    }

    /// Selects what the rectangle encloses (left to right) or crosses (right to left) on the drawn layers, each object as a
    /// click selects it (a component's net-less child its component, a pour piece its polygon); `extending` adds to the selection.
    public func selectRectangle(_ bounds: SceneBounds, enclosing: Bool, extending: Bool) {
        guard let viewer, let picker = viewer.board?.picker else { return }
        let setup = PerfPhase.begin("board.rectangle.setup")
        let (hidden, through) = undrawn(viewer), board = picker.board, document = board.document
        // Once per rectangle: `primitiveTables` builds its list on each read. The three owner columns by kind, not the headers:
        // reading a header copies its five columns (pcb-perf P2: 170k rows of a whole-board rectangle).
        let headers = board.primitiveTables.map(\.table.header)
        let componentColumns = headers.map(\.component), netColumns = headers.map(\.net), polygonColumns = headers.map(\.polygon)
        func owner(_ ref: PrimitiveRef) -> ObjectRef? {
            let k = Int(ref.kind.rawValue), s = Int(ref.slot), component = componentColumns[k][s]
            if component != .max, ref.kind != .pads, netColumns[k][s] == .max { return ComponentID(document, component).map(ObjectRef.component) }
            let polygon = polygonColumns[k][s]
            if polygon != .max { return PolygonID(document, polygon).map(ObjectRef.polygon) }
            return .primitive(document, ref)
        }
        /// The component or polygon a row belongs to, pads and net copper included (`owner` leaves those to themselves).
        func group(_ ref: PrimitiveRef) -> ObjectRef? {
            let k = Int(ref.kind.rawValue), s = Int(ref.slot), component = componentColumns[k][s]
            if component != .max { return ComponentID(document, component).map(ObjectRef.component) }
            let polygon = polygonColumns[k][s]
            if polygon != .max { return PolygonID(document, polygon).map(ObjectRef.polygon) }
            return nil
        }
        setup.end()
        // Components and pours by whether every (enclosing) or any (crossing) object so far hits; primitives that own themselves
        // are listed once by the picker, so their own answer stands.
        var matches: [ObjectRef: Bool] = [:], primitives = Set<ObjectRef>()
        func fold(_ id: ObjectRef, _ hit: Bool) { matches[id] = enclosing ? (matches[id] ?? true) && hit : (matches[id] ?? false) || hit }
        let meeting = PerfPhase.begin("board.rectangle.meeting")
        // DF-971: by primitive, with the index boxes (one inside the rectangle needs no shape test), through the picker's buffers.
        let hits = picker.rectangleHits(bounds, enclosing: enclosing, hidden: hidden, multiLayerHidden: through)
        // pcb-perf P2: the selection's set built here, sized once (a whole-board rectangle's 154k primitives).
        primitives.reserveCapacity(hits.count)
        for (ref, hit) in hits {
            guard let id = owner(ref) else { continue }
            if case .primitive = id { if hit { primitives.insert(id) } } else { fold(id, hit) }
        }
        for (id, hit) in picker.unpouredPolygonHits(bounds, enclosing: enclosing, hidden: hidden) { fold(.polygon(id), hit) }
        meeting.end()
        if enclosing {
            // A component or pour also has objects away from the rectangle: pads, net copper, overlay and bodies, all on drawn
            // layers (no texts: a far designator never keeps a component out, as its highlight frames it). DF-811: the owners'
            // own scene objects from the picker's owner index, not a pass over the rows or the scene. An owner already out stays out.
            let pass = PerfPhase.begin("board.rectangle.owners")
            var components = Set<UInt32>(), polygons = Set<UInt32>()
            for case let (id, true) in matches { if case let .component(c) = id { components.insert(c.slot) } else if case let .polygon(p) = id { polygons.insert(p.slot) } }
            if !components.isEmpty || !polygons.isEmpty {
                for object in picker.objects(ownedBy: components, polygons: polygons, texts: false) {
                    guard let layer = object.layer.pcb, !(object.multiLayer ? through : hidden).contains(layer), let ref = object.identity.pcb,
                          let id = group(ref), matches[id] == true else { continue }
                    matches[id] = SceneHit.intersects(object, rectangle: bounds, enclosing: true)
                }
            }
            pass.end()
        }
        let select = PerfPhase.begin("board.rectangle.select")
        for case let (id, true) in matches { primitives.insert(id) }
        viewer.select(primitives, extending: extending || extendSelection)
        select.end()
    }

    // MARK: Move

    /// A press on a selected object starts a move when the whole selection may move; a press on a track, via or free pad off the
    /// selection starts a connected drag of its run (`RouteGraph`; a via or pad carries its tracks), as does a press on a
    /// selection of free tracks, vias and pads only (DF-1112: carried as one `.whole`, the copper connected outside it following;
    /// a mixed or locked selection keeps the in-place move). A press within the pick tolerance of a track end grabs that end: the
    /// joint where tracks meet (`.corner`), an anchored end its segment, a free end its plain reshape. The window builds at the
    /// press, so a refusal (the track cap, an anchor problem; locked, a component's, a pour piece, a keep-out) sets `error` on the
    /// click and the press is false (the canvas pans); a selection's refused window falls back to the in-place move.
    /// A press on a component's object (pads, copper, overlay, body, designator, comment) off the selection moves that component;
    /// on the selection, every component it holds (or whose object it holds) moves with its free rows (`selectionMove`), one
    /// "Move" through `MoveComponent`; a locked component refuses with its reason.
    /// Otherwise false (the press clicks), with the reason in `error` when the press was on the selection. With a placement tool
    /// active, false: the press clicks a point.
    /// ponytail: the window is built on every press on copper (one breadth-first walk, capped at `RouteGraph.maxTracks`).
    /// DF-1400: while a commit settles (a move, a placement, a Paste, a Delete or a Rotate, until its version shows) a press that
    /// would grab rows of the shown (older) version is held instead (true, no error): the drag samples meanwhile update its last
    /// point, and once the committed version shows (`settled()`) the move begins from the press on that version and jumps to the
    /// last point; a release first does nothing. A press that would not grab pans or starts a rectangle as at rest.
    func beginMove(at point: ScenePoint, ticksPerPixel: Double) -> Bool {
        cancelMove()
        guard tool == .select, pasted == nil else { return false }
        error = nil
        guard let viewer, constraints != nil, !viewer.showing3D, let load = viewer.board else { return false }
        guard settling != nil else { return grab(at: point, ticksPerPixel: ticksPerPixel, viewer: viewer, load: load) }
        // ponytail: the shown version is asked whether the press grabs (its window built once more); its move is dropped.
        let grabs = grab(at: point, ticksPerPixel: ticksPerPixel, viewer: viewer, load: load)
        move = nil; error = nil
        if grabs { heldPress = (point, ticksPerPixel, nil) }
        return grabs
    }

    /// `beginMove` on the shown version.
    private func grab(at point: ScenePoint, ticksPerPixel: Double, viewer: PcbViewer, load: BoardLoad) -> Bool {
        let (hidden, through) = undrawn(viewer), selection = viewer.selection, tolerance = ticksPerPixel * 4
        let candidates = load.picker.candidates(at: point, tolerance: tolerance, hidden: hidden, multiLayerHidden: through)
        do throws(CommandError) {
            if let polygon = try Self.polygonMove(selection, at: point, reach: ticksPerPixel * 6, tolerance: tolerance, candidates: candidates, load: load) {
                if let refusal = Self.refusal(selection, in: load.model) { error = refusal; return false }
                move = polygon; return true
            }
        } catch { self.error = Self.reason(error); return false }
        // What a click there selects, or a selected primitive's own shape (a pour piece selected alone, which a click selects as its polygon).
        let primitives = selection.filter { if case .primitive = $0 { true } else { false } }
        // DF-1197: the one selected track's handles reach 6 px: an end handle grabs that end, the middle one its segment; the nearer
        // wins, an end a tie. Elsewhere (and for unselected tracks) the end grab keeps the pick tolerance.
        var endReach = tolerance, handled: ObjectRef?
        if let h = Self.trackHandles(selection, in: load.model) {
            let d = h.points.map { hypot($0.x - point.x, $0.y - point.y) }, reach = ticksPerPixel * 6
            if min(d[0], d[1]) <= reach, min(d[0], d[1]) <= d[2] { endReach = reach; handled = selection.first }
            else if d[2] <= reach { endReach = -1; handled = selection.first }
        }
        /// A connected drag of `graph` (the window of `seeds`) pressed on `ref`: a via or pad, or a selection, grabs the pressed
        /// row's reference point, which snaps to the grid as a move's grabbed point; a track its segment or the end pressed.
        func run(_ graph: RouteGraph, _ seeds: [PrimitiveRef], pressed ref: PrimitiveRef) -> Bool {
            let reference = Self.row(ref, in: load.model).map { Self.reference($0, near: point) } ?? point
            var grab = TrackDrag.Grab.whole(segments: [], anchors: []), grabbed = reference
            if seeds.count > 1 {
                let seeded = Set(seeds)
                grab = .whole(segments: Set(graph.tracks.indices.filter { seeded.contains(PrimitiveRef(.tracks, graph.tracks[$0].slot)) }),
                              anchors: Set(graph.anchors.indices.filter { seeded.contains(graph.anchors[$0]) }))
            } else if ref.kind != .tracks {
                grab = graph.whole(ref)
            } else {
                guard let i = graph.tracks.firstIndex(where: { $0.slot == ref.slot }), case let .track(t)? = Self.row(ref, in: load.model) else { return false }
                grab = .segment(i); grabbed = point
                if hypot(reference.x - point.x, reference.y - point.y) <= endReach {
                    // `reference` is the nearer end (the start on a tie).
                    let last = reference != ScenePoint(x: Double(t.startX), y: Double(t.startY))
                    guard let found = graph.engine.grab(end: last, of: i) else {
                        move = Move(start: point, grab: reference, rows: .end(ref, t, last: last), base: load.version); return true
                    }
                    grab = found; grabbed = reference
                }
            }
            move = Move(start: point, grab: grabbed, rows: .run(graph, grab: grab, grid: snap ? max(1, grid) : 1), base: load.version); return true
        }
        // The pressed object; a primitive's row gives the grabbed point.
        let pressed: ObjectRef
        if let hit = candidates.first(where: { selection.contains($0.object) })?.object ?? handled {
            if selection.count == 1, case let .component(c) = hit, let text = textMove(c, at: point, tolerance: tolerance, on: load) { move = text; return true }
            pressed = hit
            // A selection of free tracks, vias and pads only drags as a run; one that cannot drag (locked, a component's, a pour
            // piece, a keep-out, another kind) falls through to the in-place Move.
            let seeds = selection.compactMap { if case let .primitive(_, r) = $0 { r } else { nil } }.sorted()
            if case let .primitive(_, ref) = pressed, seeds.count == selection.count, seeds.allSatisfy({ Self.draggable($0, in: load.model) }) {
                if seeds.count == 1 {
                    do throws(RouteGraph.Refusal) { return run(try RouteGraph.window(load.picker, seeds: seeds), seeds, pressed: ref) } catch { self.error = error.reason; return false }
                }
                if let graph = try? RouteGraph.window(load.picker, seeds: seeds) { return run(graph, seeds, pressed: ref) }
            }
        } else if let hit = load.picker.shapes(of: primitives).first(where: { o in
            o.layer.pcb.map { !(o.multiLayer ? through : hidden).contains($0) } == true && SceneHit.hits(o, at: point, tolerance: tolerance)
        }), let ref = hit.identity.pcb {
            pressed = .primitive(load.model.document, ref)
        } else {
            // The seed is what a click there selects (the current layer's). A component's object (its pads, copper, overlay, body,
            // designator or comment) moves its component (D4); one that cannot drag names why (the window's refusal; a pour's
            // object, which a click selects as its polygon, likewise) and the canvas pans.
            let first = load.picker.candidates(at: point, tolerance: tolerance, hidden: hidden, multiLayerHidden: through,
                                               current: viewer.controls.currentLayer, layerName: viewer.name(of:)).first?.object
            if let first, let component = Self.component(of: first, in: load.model) {
                if case .component = first, let text = textMove(component, at: point, tolerance: tolerance, on: load) { move = text; return true }
                move = selectionMove([.component(component)], pressed: first, at: point, on: load); return move != nil
            }
            switch first {
            case let .primitive(_, ref)? where [.tracks, .vias, .pads].contains(ref.kind):
                do throws(RouteGraph.Refusal) { return run(try RouteGraph.window(load.picker, seeds: [ref]), [ref], pressed: ref) } catch { self.error = error.reason }
            case .polygon?: error = "This object is a piece of a polygon pour; select the polygon to move it."
            default: break
            }
            return false
        }
        move = selectionMove(selection, pressed: pressed, at: point, on: load)
        return move != nil
    }

    /// The in-place move of `selection` pressed on `pressed` at `point` (an arrow key: neither), or nil with the reason in `error`:
    /// its free rows as shown, and its components (selected, or owning a selected object) with every child row from the picker's
    /// owner index (no pass over the board). The grabbed point is a pressed free row's reference point, else the pressed
    /// component's origin.
    private func selectionMove(_ selection: Set<ObjectRef>, pressed: ObjectRef?, at point: ScenePoint, on load: BoardLoad) -> Move? {
        // Once per move: `primitiveTables` builds its list on each read.
        let board = load.model, tables = board.primitiveTables.map(\.table)
        var components = Set<ComponentID>(), free = Set<ObjectRef>()
        for object in selection { if let c = Self.component(of: object, in: board, tables: tables) { components.insert(c) } else { free.insert(object) } }
        if let refusal = Self.refusal(free, in: board) { error = refusal; return nil }
        let sorted = components.sorted { $0.slot < $1.slot }
        if let locked = Self.lockedRefusal(sorted, in: board) { error = locked; return nil }
        var rows: [PrimitiveRef: LibraryPrimitive] = [:], children: [PrimitiveRef: LibraryPrimitive] = [:]
        for case let .primitive(_, ref) in free { let m = Self.moving(ref, in: board); rows[m.ref] = m.row }
        for c in sorted {
            for ref in load.picker.rows(ownedBy: c.slot) where tables[Int(ref.kind.rawValue)].isLive(Int(ref.slot)) {
                let m = Self.moving(ref, in: board); if let row = m.row { children[m.ref] = row }
            }
        }
        var grab = point
        if case let .primitive(_, ref)? = pressed, let row = rows[ref] { grab = Self.reference(row, near: point) }
        else if let c = pressed.flatMap({ Self.component(of: $0, in: board) }), let row = board.components[c] { grab = ScenePoint(x: Double(row.x), y: Double(row.y)) }
        var move = Move(start: point, grab: grab, rows: .selection(rows), base: load.version, components: sorted, children: children)
        move.polygons = free.compactMap { if case let .polygon(id) = $0 { id } else { nil } }.sorted { $0.slot < $1.slot }
        if !move.polygons.isEmpty { move.board = board }
        return move
    }

    /// DF-1231: the drag of `component`'s designator or comment text under `point` (on a shown layer) alone, as Altium: the text
    /// moves, the component stays (its auto position goes Manual at the commit); nil when the press is elsewhere on the component.
    /// A locked component refuses with its reason (the press pans). The grabbed point is the text's anchor.
    private func textMove(_ component: ComponentID, at point: ScenePoint, tolerance: Double, on load: BoardLoad) -> Move? {
        guard let viewer else { return nil }
        let (hidden, through) = undrawn(viewer), document = load.model.document
        let texts = Set(load.picker.rows(ownedBy: component.slot).filter { ref in
            guard case let .text(t)? = Self.row(ref, in: load.model) else { return false }
            return t.isDesignator || t.isComment
        }.map { ObjectRef.primitive(document, $0) })
        guard !texts.isEmpty, let hit = load.picker.shapes(of: texts).first(where: { o in
            o.layer.pcb.map { !(o.multiLayer ? through : hidden).contains($0) } == true && SceneHit.hits(o, at: point, tolerance: tolerance)
        }), let ref = hit.identity.pcb, let row = Self.row(ref, in: load.model) else { return nil }
        if let locked = Self.lockedRefusal([component], in: load.model) { error = locked; return nil }
        var move = Move(start: point, grab: Self.reference(row, near: point), rows: .selection([ref: row]), base: load.version)
        move.text = ref
        return move
    }

    /// The selection moved by the pointer's offset from the press, previewed off the main actor (the newest offset wins). With
    /// The grabbed point lands on an object point within reach (`objectSnap`), else with Snap on on the grid (the offset is what
    /// puts it there); off, the offset is in whole ticks. A connected drag of a track's segment goes through an object point
    /// within reach of the pointer (the offset from the press's foot on its line, in whole ticks), else passes the pointer's
    /// offset in whole ticks: its engine snaps the segment's move across itself to the grid. A via or pad drag snaps its centre
    /// as a move does.
    func drag(to point: ScenePoint) {
        if heldPress != nil { heldPress?.latest = point; return }
        guard var move, let load = viewer?.board, load.version == move.base else { return }
        var grab = (x: move.grab.x.rounded(), y: move.grab.y.rounded())
        let query = ScenePoint(x: grab.x + point.x - move.start.x, y: grab.y + point.y - move.start.y)
        let object = objectSnap(query, move: move, load.picker)
        var segment = false
        if case let .run(graph, .segment(i), _) = move.rows {
            segment = true
            let s = graph.engine.segments[i], ax = Double(s.start.x), ay = Double(s.start.y), dx = Double(s.end.x) - ax, dy = Double(s.end.y) - ay
            if object != nil, dx * dx + dy * dy > 0 {
                let t = ((grab.x - ax) * dx + (grab.y - ay) * dy) / (dx * dx + dy * dy)
                grab = ((ax + t * dx).rounded(), (ay + t * dy).rounded())
            }
        }
        guard let target = object ?? snapped(query, grid: !segment) else { return }
        let offset = (x: target.x - Int64(grab.x), y: target.y - Int64(grab.y))
        guard offset != move.offset || (object != nil) != move.onObject else { return }
        move.offset = offset; move.onObject = object != nil; self.move = move
        runner?.want(Preview(delta: Self.delta(move), board: move.turned ?? load.model, text: load.scene.textContext, live: liveState, ratsnest: controls.ratsnest), version: move.base)
    }

    /// The release: the final offset as one "Move" (or "Drag") transaction on the version the move was dragged on. The preview
    /// stays until the viewer shows the version the commit made; a refusal clears it and shows the reason. A connected drag's
    /// connectors (added tracks) and the tracks it shrank away (removed) commit with it (`PcbEdit.delta`, 1f; on a board with
    /// `Connections6` records the stream is kept byte for byte: `savesConnections6Removals` is on).
    func endMove(at point: ScenePoint) {
        drag(to: point)
        guard let move, constraints != nil else { cancelMove(); return }
        self.move = nil; controls.snapMarker = nil
        commit(move)
    }

    /// `move` as one transaction on its base (a release or an arrow key); a refusal clears the preview, the queued arrow steps
    /// and shows the reason.
    private func commit(_ move: Move) {
        // Components commit through `MoveComponent` (exact ticks, its refusals), their children's preview rows left out.
        var free = move; free.children = [:]
        let delta = Self.delta(free)
        // poly-handles P2: an edge drag whose corners (pcb-arcs A2: or bulged arc centre) cannot be found refuses with the reason, not as a silent no-op.
        if delta.isEmpty, case let .polygon(id, _, edge?, board, _) = move.rows {
            do throws(CommandError) { _ = try BoardDelta.polygonEdgeMoved(id, edge: edge, by: move.offset.x, move.offset.y, in: board) }
            catch { self.error = Self.reason(error) }
        }
        guard let constraints, move.offset != (0, 0) || move.degrees != 0 || move.mirrored, !delta.isEmpty || !move.components.isEmpty else { clearPreview(); return }
        let label = if case .run = move.rows { "Drag" } else { "Move" }
        let edit: PcbEdit = if let text = move.text { .componentText(text, dx: move.offset.x, dy: move.offset.y) }
            else if move.components.isEmpty { .delta(delta) }
            else { .move(delta, components: move.components, dx: move.offset.x, dy: move.offset.y, degrees: move.degrees, about: move.componentPivot) }
        settling = move.base
        Task { [weak self] in
            let made = await constraints.commit(edit, base: move.base, label: label)
            guard let self else { return }
            if made == nil { error = constraints.error; queued = (0, 0) }
            guard settling == move.base else { return }
            if made == nil || viewer?.board?.version != move.base { settled() }
        }
    }

    /// A committed move's or placement's version is shown (or its commit failed): the preview goes (a tool's next object shows
    /// again) and queued arrow steps commit.
    private func settled() {
        settling = nil; clearPreview(); updatePreview()
        if let (p, unit) = queuedClick { queuedClick = nil; click(p, ticksPerPoint: unit) }
        if let p = queuedPaste { queuedPaste = nil; placePaste(at: p) }
        if let press = heldPress, beginMove(at: press.point, ticksPerPixel: press.unit), let latest = press.latest { drag(to: latest) }
        guard queued != (0, 0) else { return }
        let offset = queued; queued = (0, 0)
        // The queue belongs to the selection it was pressed on: a changed selection drops it.
        guard viewer?.selection == queuedSelection else { return }
        _ = nudge(by: offset)
    }

    // MARK: Arrow keys

    /// Arrow-key offsets (ticks) pressed while a commit settles; the version it shows commits them as one Move.
    @ObservationIgnored private var queued: (x: Int64, y: Int64) = (0, 0)
    @ObservationIgnored private var queuedSelection: Set<ObjectRef> = []

    /// An arrow key (`controls.onNudge`): the selection moves (`x`, `y`) grid steps (Up +Y; a flipped view mirrors X so the key
    /// keeps its screen direction) as one "Move", through the drag's refusals and commit. False (the key goes on) with nothing
    /// selected, during a move, in 3D or read only. Key repeat: a press while the last commit settles is queued and the shown
    /// version commits the queue as one Move, so no press moves from a stale board or is lost; a burst may make fewer undo steps.
    public func nudge(_ x: Int64, _ y: Int64) -> Bool {
        guard let viewer, constraints != nil, move == nil, !viewer.showing3D, !viewer.selection.isEmpty else { return false }
        let step = Int64(max(1, grid).rounded())
        return nudge(by: (x * step * (controls.flipped ? -1 : 1), y * step))
    }

    private func nudge(by offset: (x: Int64, y: Int64)) -> Bool {
        guard let viewer, let load = viewer.board else { return false }
        if settling != nil {
            if queued == (0, 0) || viewer.selection != queuedSelection { queued = (0, 0); queuedSelection = viewer.selection }
            queued.x += offset.x; queued.y += offset.y; return true
        }
        error = nil
        if viewer.selection.count == 1, case let .polygon(id)? = viewer.selection.first {
            if let refusal = Self.refusal(viewer.selection, in: load.model) { error = refusal; return true }
            let origin = ScenePoint(x: 0, y: 0)
            let rows = Move.Rows.polygon(id, vertex: nil, board: load.model, pieces: BoardDelta.pieces(ofPolygon: id.slot, in: load.model))
            commit(Move(start: origin, grab: origin, rows: rows, base: load.version, offset: offset)); return true
        }
        guard var move = selectionMove(viewer.selection, pressed: nil, at: ScenePoint(x: 0, y: 0), on: load) else { return true }
        move.offset = offset
        commit(move)
        return true
    }

    /// Escape (or a press released without a drag) during a move: nothing is committed and the rows show again where they were.
    /// The snap marker goes too.
    func cancelMove() {
        controls.snapMarker = nil; heldPress = nil
        guard move != nil else { return }
        move = nil; clearPreview()
    }

    /// DF-850: the object point (pad and via centres, track ends and middles, arc centres and ends, board outline vertices,
    /// component origins, by the Grid and Snap dialog's toggles) within
    /// `snapReach` screen points of `query`, else nil (the grid); `controls.snapMarker` shows it (nil on the grid). The moved rows'
    /// own points (a connected drag's: its window's tracks and carried seeds), those at the grabbed point and objects on no shown
    /// layer (DF-1113) are left out.
    /// ponytail: a connected drag leaves out its window's tracks, not their far pads.
    private func objectSnap(_ query: ScenePoint, move: Move, _ picker: PCBPicker) -> SchematicPoint? {
        var skip: Set<PrimitiveRef> = []
        switch move.rows {
        case let .selection(rows): skip = Set(rows.keys).union(move.children.keys)
        case let .end(ref, _, _): skip = [ref]
        case let .run(graph, grab, _):
            skip = Set(graph.tracks.map { PrimitiveRef(.tracks, $0.slot) })
            if case let .whole(_, anchors) = grab { skip.formUnion(anchors.map { graph.anchors[$0] }) }
        case let .polygon(_, _, _, _, pieces), let .polygonInsert(_, _, _, pieces): skip = pieces
        }
        return objectSnap(query, skipping: skip, grab: move.grab, picker)
    }

    /// The same for any query: `skip`'s rows and the points at `grab` are left out. DF-1330: with no object point within reach and
    /// the axis guides on, an object point inside the guide window whose x (or y) is within `snapReach` of the query's locks that
    /// coordinate of the grid point (both when one aligns in x and another in y); `controls.snapGuides` draws a line from each
    /// aligned point to the result, no marker. One index query either way (the guide window's, which holds the reach's).
    private func objectSnap(_ query: ScenePoint, skipping skip: Set<PrimitiveRef>, grab: ScenePoint?, _ picker: PCBPicker) -> SchematicPoint? {
        let targets: [(EditorSettings.SnapTarget, PCBPicker.SnapSource)] = [(.pads, .pad), (.vias, .via), (.vertices, .trackEnd), (.arcs, .arc),
                                                                            (.midpoints, .trackMiddle), (.outline, .outline), (.origins, .origin)]
        let sources = Set(targets.filter { EditorSettings.snap($0.0, schematic: false, store: snapStore) }.map(\.1))
        guard !sources.isEmpty, snapScope != .off else { controls.snapMarker = nil; return nil }
        var (hidden, through) = viewer.map(undrawn) ?? ([], [])
        // Current Layer: every other layer counts as hidden (a via or through pad stays: it spans the current layer).
        if snapScope == .currentLayer, let current = controls.currentLayer, let viewer {
            let others = Set(viewer.layers.filter { $0 != current })
            hidden.formUnion(others); through.formUnion(others)
        }
        #if DEBUG
        snapQueries += 1
        #endif
        let tpp = controls.ticksPerPoint, reach = tpp * Self.snapReach, axis = EditorSettings.snap(.axis, schematic: false, store: snapStore)
        // ponytail: a bounded guide window (`guideReach` view points, at most `guideCap` ticks); Altium aligns with the whole
        // view. Upgrade path: a per-view axis index.
        let window = axis ? max(reach, min(tpp * Self.guideReach, Self.guideCap)) : reach
        let points = picker.snapPoints(near: query, reach: window, hidden: hidden, multiLayerHidden: through, sources: sources, skipping: skip,
                                       outline: viewer?.boardOutline ?? []).map(\.point).filter { p in grab.map { hypot(p.x - $0.x, p.y - $0.y) > 1 } ?? true }
        if let point = ObjectSnap.nearest(points, to: query, ticksPerPoint: tpp, reach: Self.snapReach).flatMap({ snapped($0, grid: false) }) {
            showSnap(ScenePoint(x: Double(point.x), y: Double(point.y)), guides: [])
            return point
        }
        // A primitive meeting the window may have points outside it: the guides take those inside.
        func aligned(_ k: KeyPath<ScenePoint, Double>) -> ScenePoint? {
            guard axis else { return nil }
            return points.filter { abs($0.x - query.x) <= window && abs($0.y - query.y) <= window && abs($0[keyPath: k] - query[keyPath: k]) <= reach }
                .min { abs($0[keyPath: k] - query[keyPath: k]) < abs($1[keyPath: k] - query[keyPath: k]) }
        }
        let x = aligned(\.x), y = aligned(\.y)
        guard x != nil || y != nil, var point = snapped(query) else { showSnap(nil, guides: []); return nil }
        if let x { point.x = Int64(x.x.rounded()) }
        if let y { point.y = Int64(y.y.rounded()) }
        let to = ScenePoint(x: Double(point.x), y: Double(point.y))
        showSnap(nil, guides: [x, y].compactMap { $0 }.flatMap { [$0, to] })
        return point
    }

    /// The marker and guides, each set only when it changes (a nil marker clears the guides first).
    private func showSnap(_ marker: ScenePoint?, guides: [ScenePoint]) {
        if controls.snapMarker != marker { controls.snapMarker = marker }
        if controls.snapGuides != guides { controls.snapGuides = guides }
    }

    /// The object snap's reach in screen points (Altium's hotspot snap; 5 felt like the grid only, pcb-snap N1).
    static let snapReach = 8.0
    /// The axis guides' window half-side in screen points, and its cap in ticks (300 mil: a zoomed-out view queries no more).
    static let guideReach = 120.0, guideCap = 3_000_000.0
    #if DEBUG
    /// Object snap index queries (`PCBPicker.snapPoints`), one per hover, click or drag sample at most (perf: `pcb-snap-hover`).
    @ObservationIgnored public private(set) var snapQueries = 0
    #endif

    /// The viewer shows a new version: a committed move's or placement's preview gives way to its scene, and a move dragged (or an
    /// object started) on an older version (any edit, undo or redo, another window) ends.
    func published() {
        guard let version = viewer?.board?.version else { return }
        if let settling, settling != version {
            if let wait = oracleWait { wait.cancel(); oracleWait = nil; error = PcbConstraintsModel.placedBoard }
            settled()
        }
        if let move, move.base != version { self.move = nil; controls.snapMarker = nil; clearPreview() }
        if let placingBase, placingBase != version { dropObject() }
        if pasted != nil { updatePreview() }
    }

    /// The viewer's load failed (the commit's new version did not load): no scene will replace the preview, so it ends and the
    /// next press may move again.
    func loadFailed() {
        oracleWait?.cancel(); oracleWait = nil
        settling = nil; move = nil; heldPress = nil; queued = (0, 0); queuedClick = nil; queuedPaste = nil; placingBase = nil; placingNet = nil; routeStart = nil; routeSwitches = [:]; placing = PlacementSequence(tool)
        controls.snapMarker = nil; clearPreview()
    }

    // MARK: Placement (3b, batch E1a)

    /// A click (tap) with a tool active (`controls.onPick` while `tool != .select`): the object's next point, snapped as a move
    /// snaps (object points, then the grid); the object commits once it has its points (`PlacementSequence.click`). The first
    /// click fixes the version the object is on and the net under it (`BoardDelta.net`, through the picker's index).
    public func click(_ p: ScenePoint, ticksPerPoint: Double) {
        // A click while a commit settles is kept (the last one) and applied once the committed version shows (DF-1116).
        if tool != .select, settling != nil { queuedClick = (p, ticksPerPoint); return }
        guard tool != .select, constraints != nil, settling == nil, let load = viewer?.board, let layer = controls.currentLayer else { return }
        error = nil
        guard let point = placementSnap(p) else { error = "Drawing coordinates exceed the supported range."; return }
        if !placing.inProgress {
            placingBase = load.version
            let copper = BoardDelta.copper(under: point, layer: layer, board: load.model, index: load.picker.index, tolerance: ticksPerPoint * 4)
            placingNet = copper.net; clickedWidth = copper.width; routeStart = layer; routeSwitches = [:]
        }
        pointer = point
        if let points = placing.click(point) { place(points) } else { updatePreview() }
    }

    /// Done, a double click or a right click: ends the object in progress, placing it when it has its points. With nothing in
    /// progress (a double click's open after a via or pad click, a tap-tap that already ended a chain) it only refreshes the
    /// preview, as `LibraryViewer` does, so the just-committed object stays shown until its version does.
    public func finishObject(doubleClick: Bool) {
        guard tool != .select else { return }
        guard placing.inProgress else { updatePreview(); return }
        if let points = placing.end(clicked: doubleClick ? .now : nil) { place(points) } else { dropObject() }
    }

    /// Escape with a tool active: drops the object in progress; a second Escape (nothing in progress) returns to Select.
    public func escape() {
        if placing.inProgress { dropObject() } else { tool = .select }
    }

    /// A right click while placing ends the object in progress (as Done) and keeps the tool; with none in progress it leaves the tool.
    func rightClick() {
        pasteTask?.cancel()
        if pasted != nil { dropPaste(); return }
        guard tool != .select else { return }
        if placing.inProgress { finishObject(doubleClick: false) } else { tool = .select }
    }

    /// The pointer moved: the object in progress (or a floating via, or pasted rows) follows it.
    func hover(_ p: ScenePoint?) {
        guard tool != .select || pasted != nil else { return }
        if p == nil { controls.snapMarker = nil }
        let point = p.flatMap { placementSnap($0) }
        guard point != pointer else { return }
        pointer = point
        if let ended = placing.ended, ended.point != point { placing.ended = nil }
        updatePreview()
    }

    /// Nothing in progress any more; the tool stays for the next object.
    private func dropObject() {
        placing = PlacementSequence(tool); placingBase = nil; placingNet = nil; routeStart = nil; routeSwitches = [:]; clickedWidth = nil
        controls.snapMarker = nil; clearPreview(); updatePreview()
    }

    // MARK: Route head (3d, batch E2)

    /// `+` and `-` while a track head is active (`EditorCommand` nextLayer and previousLayer call it first): the current layer
    /// moves to the next or previous signal layer of the board's copper stack, the run ends at the last click on the old layer
    /// with a via there and goes on from it on the new one (`BoardDelta.routing`). False (the layer rail cycles as usual) with no
    /// head in progress, off the signal layers or on a one-signal-layer board.
    public func switchLayer(by step: Int) -> Bool {
        guard tool == .track, placing.inProgress, let load = viewer?.board, let current = controls.currentLayer else { return false }
        let signal = load.model.copperLayers.filter { $0.rawValue >> 16 == 0x0100 }
        guard signal.count > 1, let i = signal.firstIndex(of: current) else { return false }
        let next = signal[((i + step) % signal.count + signal.count) % signal.count], at = placing.points.count - 1
        controls.currentLayer = next
        // Back on the layer the run reached this point on: no via.
        let reached = at == 0 ? routeStart : routeLayers(count: at).last
        routeSwitches[at] = reached == next ? nil : next
        updatePreview()
        return true
    }

    /// Shift+Space: the next corner mode (45, 45 with arc, 90, 90 with arc); the head in progress redraws.
    public func cycleCornerMode() { cornerMode = cornerMode.next; updatePreview() }
    /// Shift+E: the next object snap scope (DF-1330), kept as a preference; `routeStatus` names it unless All Layers.
    public func cycleSnapScope() { snapScope = snapScope.next }

    /// `,` and `.` apply: the Track tool in an arc corner mode.
    public var canSizeArc: Bool { tool == .track && cornerMode.hasArc }
    /// `.` (`step` 1) and `,` (-1): the arc radius one step larger or smaller from the radius the head shows now (the set one, else
    /// `BoardDelta.routing`'s default for the current width), at least 1 mil; the head redraws. ponytail: a fixed 5 mil step.
    public func sizeArc(by step: Int64) {
        guard canSizeArc else { return }
        var width: Int64 = 60_000
        if let load = viewer?.board, let layer = controls.currentLayer { width = routeWidth(layer, net: placingNet, on: load) }
        arcRadius = max(10_000, (arcRadius ?? max(2 * width, 100_000)) + step * 50_000)
        updatePreview()
    }

    /// Backspace applies: the Track tool with a placed vertex after the start point.
    public var canUndoVertex: Bool { tool == .track && placing.points.count > 1 }
    /// Backspace (Altium): the last placed vertex goes (nothing is committed before the route ends, so no board edit is undone);
    /// the head redraws from the new last point to the cursor, keeping corner mode and width. The start point stays.
    public func undoVertex() {
        guard canUndoVertex else { return }
        placing.removeLast()
        // The run leaving the removed point and its layer switch go with it.
        routeSwitches = routeSwitches.filter { $0.key < placing.points.count }
        // The layer rail follows the layer the head now leaves the last point on (DF-1447).
        if let layer = routeLayers(count: placing.points.count).last { controls.currentLayer = layer }
        updatePreview()
    }

    /// The Track tool's corner mode and leg order for the status line (nil with another tool; DF-1118).
    public var routeStatus: String? {
        let scope = snapScope == .allLayers ? nil : "Snap objects: " + snapScope.title
        guard tool == .track else { return scope }
        var corner = (cornerMode.isDiagonal ? "45 degrees" : "90 degrees") + (cornerMode.hasArc ? ", arc corners" : "")
        if cornerMode.hasArc, let arcRadius { corner += " " + PropertyFormat.length(arcRadius, unit) }
        return "Route: \(corner)\(cornerSwapped ? ", legs swapped" : "")" + (widthNote.map { " | " + $0 } ?? "") + (scope.map { " | " + $0 } ?? "")
    }

    /// The layer of the run leaving each of the first `count` clicked (or pointed) points: the first click's, changed at each switch.
    private func routeLayers(count: Int) -> [PcbLayer] {
        var layer = routeStart ?? controls.currentLayer ?? LibraryPlacement.topLayer, layers: [PcbLayer] = []
        for i in 0..<count { if let switched = routeSwitches[i] { layer = switched }; layers.append(layer) }
        return layers
    }

    /// The route over `points` (`BoardDelta.routing`): corners by `cornerMode` and `cornerSwapped`, the layers by the switches, each
    /// run's width `routeWidth`, the via from the Via tool's template.
    private func routeDelta(_ points: [SchematicPoint], on load: BoardLoad, net: NetID?) throws(CommandError) -> BoardDelta {
        var points = points, layers = routeLayers(count: points.count)
        // A switch right after the first click: the via sits at the start (a zero-length first run on the clicked layer).
        if let start = routeStart, routeSwitches[0] != nil { points.insert(points[0], at: 0); layers.insert(start, at: 0) }
        return try BoardDelta.routing(points: points, layers: layers, corner: cornerMode, swapped: cornerSwapped, radius: arcRadius,
                                      width: { routeWidth($0, net: net, on: load) },
                                      via: templates[.via], stack: load.model.copperLayers, net: net)
    }

    /// A route run's width on `layer`: Tab's choice (`chosenWidth`), else the governing Width rule's preferred width, else the
    /// clicked track's, else the Track template's (`BoardDelta.routeWidth`).
    private func routeWidth(_ layer: PcbLayer, net: NetID?, on load: BoardLoad) -> Int64 {
        let oracle = liveState?.oracle ?? routeOracle(load)
        if let chosenWidth {
            // The user's width is held to the governing Width rule's min and max (none known yet: as typed); the status says so.
            guard let rule = oracle?.width(net: net, layer: layer) else { return chosenWidth }
            let held = min(max(Double(chosenWidth), rule.low), rule.high).rounded()
            let note = held == Double(chosenWidth) ? nil
                : "Width \(PropertyFormat.length(chosenWidth, unit)) clamped to the rule's \(Double(chosenWidth) > rule.high ? "maximum" : "minimum") \(PropertyFormat.length(Int64(held), unit))"
            if widthNote != note { widthNote = note }
            return Int64(held)
        }
        let template: Int64 = if case let .track(t)? = templates[.track] { t.width } else if case let .track(t) = BoardDelta.placementTemplate(.track) { t.width } else { 60_000 }
        if widthNote != nil { widthNote = nil }
        return BoardDelta.routeWidth(net: net, layer: layer, oracle: oracle, clicked: clickedWidth, template: template)
    }
    /// The warning that Tab's width was clamped to the rule's limits (shown with `routeStatus`); nil when it was not.
    public private(set) var widthNote: String?

    /// The shown version's oracle once its background build landed; the first ask of a version starts it (the head redraws then).
    private func routeOracle(_ load: BoardLoad) -> PcbRuleOracle? {
        if let routeOracle, routeOracle.version == load.version { return routeOracle.oracle }
        let version = load.version
        routeOracle = (version, nil); routeOracleTask?.cancel()
        guard let constraints else { return nil }
        routeOracleTask = Task { [weak self] in
            guard let built = await constraints.ruleOracle(), built.version == version, !Task.isCancelled,
                  let self, routeOracle?.version == version else { return }
            routeOracle = (version, built.oracle)
            updatePreview()
        }
        return nil
    }

    /// Waits for the route oracle being built (tests).
    public func routeOracleBuilt() async { await routeOracleTask?.value }

    /// `p` on an object point within reach, else on the grid (with Snap on), else whole ticks; nil out of the drawing range.
    private func placementSnap(_ p: ScenePoint) -> SchematicPoint? {
        if let picker = viewer?.board?.picker, let point = objectSnap(p, skipping: [], grab: nil, picker) { return point }
        controls.snapMarker = nil
        return snapped(p)
    }

    /// The finished object as one "Place Track|Arc|Via|Pad|Fill|Region|Text" transaction on the version its first click was on (a
    /// board changed meanwhile is refused with `PcbConstraintsModel.placedBoard`). The preview shows it until the viewer shows the
    /// version the commit made; a refusal clears it and shows the reason. The row placed is the tool's next template (width, via
    /// size, text string).
    private func place(_ points: [SchematicPoint]) {
        guard let constraints, let load = viewer?.board, let layer = controls.currentLayer else { dropObject(); return }
        let base = placingBase ?? load.version, net = placingNet
        placingBase = nil; placingNet = nil; controls.snapMarker = nil
        // A route finished before the rule oracle landed waits for it (clicks queue as in a commit), so it commits the Width
        // rule's preferred width; a build that gave nothing keeps the clicked or template width.
        if tool == .track, liveState?.oracle == nil {
            _ = routeOracle(load)
            if routeOracle?.oracle == nil, let task = routeOracleTask {
                settling = base
                oracleWait = Task { [weak self] in
                    await task.value
                    guard let self, !Task.isCancelled, settling == base else { return }
                    settling = nil; oracleWait = nil
                    place(points, on: load, layer: layer, base: base, net: net, constraints)
                    if settling == nil { settled() }   // refused or empty: release the queued click
                }
                return
            }
        }
        place(points, on: load, layer: layer, base: base, net: net, constraints)
    }

    private func place(_ points: [SchematicPoint], on load: BoardLoad, layer: PcbLayer, base: VersionToken, net: NetID?, _ constraints: PcbConstraintsModel) {
        do {
            let delta = tool == .track ? try routeDelta(points, on: load, net: net) : try BoardDelta.placing(tool, points: points, layer: layer, template: templates[tool], net: net)
            guard !delta.isEmpty else { dropObject(); return }
            // A route's last track and its via become the Track and Via tools' templates.
            for row in delta.added.map(\.row) {
                switch row { case .track: templates[.track] = row; case .via: templates[.via] = row; case .arc where tool == .track: break; default: templates[tool] = row }
            }
            runner?.want(Preview(delta: delta, board: load.model, text: load.scene.textContext, live: liveState, ratsnest: controls.ratsnest), version: base)
            settling = base
            let label = "Place \(tool.rawValue)"
            Task { [weak self] in
                let made = await constraints.commit(delta, base: base, label: label, stale: PcbConstraintsModel.placedBoard)
                guard let self else { return }
                if made == nil { error = constraints.error }
                guard settling == base else { return }
                if made == nil || viewer?.board?.version != base { settled() }
            }
        } catch { self.error = String(describing: error); clearPreview() }
    }

    /// The object in progress up to the pointer (a floating via at it), as rows of a fork on the preview runner: no live slot
    /// consumed, no scene or index build (`install`'s work).
    private func updatePreview() {
        if let pasted {
            guard settling == nil, let load = viewer?.board, let pointer else { return }
            if pasteNets?.version != load.version { pasteNetBuilds += 1; pasteNets = (load.version, Self.netTable(load.model)) }
            runner?.want(Preview(delta: (try? Self.pasting(pasted, at: pointer, on: load.model, nets: pasteNets?.table, naming: false)) ?? BoardDelta(), board: load.model, text: load.scene.textContext, live: liveState, ratsnest: controls.ratsnest), version: load.version)
            return
        }
        guard tool != .select, settling == nil, let load = viewer?.board, let layer = controls.currentLayer else { return }
        var points = placing.points
        if let pointer, placing.inProgress || placing.count == 1, pointer != points.last { points.append(pointer) }
        guard points.count >= min(2, placing.minimum),
              let delta = try? tool == .track ? routeDelta(points, on: load, net: placingNet) : BoardDelta.placing(tool, points: points, layer: layer, template: templates[tool], net: placingNet),
              !delta.isEmpty else { if !controls.editOverlay.isEmpty { clearPreview() }; return }
        // The violations the object would add (DF-1115 closed: as the drag, against the shown version's live state; only its rows' neighbours).
        runner?.want(Preview(delta: delta, board: load.model, text: load.scene.textContext, live: liveState, ratsnest: controls.ratsnest), version: load.version)
    }

    /// Waits for the preview being built (tests).
    public func previewed() async { await runner?.idle() }

    private static func delta(_ move: Move) -> BoardDelta {
        switch move.rows {
        case let .selection(rows):
            // The rows are turned already (`turnPlacement`); a component's children are previewed translated (a turned one's read
            // from `move.turned`, the board the preview applies to).
            var delta = BoardDelta(changed: rows.mapValues { BoardDelta.moved($0, by: move.offset.x, move.offset.y) }
                .merging(move.children.mapValues { BoardDelta.moved($0, by: move.offset.x, move.offset.y) }) { a, _ in a })
            if let board = move.board {
                for id in move.polygons {
                    guard let stored = try? BoardDelta.polygon(id, in: board).outline, case let outline = move.mirrored ? BoardDelta.mirrored(stored, about: move.pivot) : stored,
                          let moved = try? BoardDelta.polygonReshaped(id, outline: BoardDelta.translated(BoardDelta.turned(outline, degrees: move.degrees, about: move.pivot), by: move.offset.x, move.offset.y), in: board)
                    else { continue }
                    delta.removed.formUnion(moved.removed); delta.changedPolygons.merge(moved.changedPolygons) { a, _ in a }
                }
            }
            return delta
        case var .end(ref, t, last):
            if last { t.endX += move.offset.x; t.endY += move.offset.y } else { t.startX += move.offset.x; t.startY += move.offset.y }
            return BoardDelta(changed: [ref: .track(t)])
        case let .run(graph, grab, grid):
            return graph.drag(grab, by: SchematicPoint(x: move.offset.x, y: move.offset.y), grid: move.onObject ? 1 : grid,
                              turn: move.carried.map { (degrees: move.degrees, pivot: move.pivot, carried: $0) })
        case let .polygon(id, vertex, edge, board, pieces):
            // The grabbed point is the corner (a vertex drag), the edge's midpoint (an edge drag: only the offset across it counts)
            // or the press (a move): the offset carries it.
            if let edge { return (try? BoardDelta.polygonEdgeMoved(id, edge: edge, by: move.offset.x, move.offset.y, in: board, pieces: pieces)) ?? BoardDelta() }
            if let vertex {
                let to = SchematicPoint(x: Int64(move.grab.x.rounded()) + move.offset.x, y: Int64(move.grab.y.rounded()) + move.offset.y)
                return (try? BoardDelta.polygonVertexMoved(id, vertex: vertex, to: to, in: board, pieces: pieces)) ?? BoardDelta()
            }
            if move.degrees != 0, let outline = try? BoardDelta.polygon(id, in: board).outline,
               let moved = try? BoardDelta.polygonReshaped(id, outline: BoardDelta.translated(BoardDelta.turned(outline, degrees: move.degrees, about: move.pivot), by: move.offset.x, move.offset.y), in: board, pieces: pieces) { return moved }
            return (try? BoardDelta.polygonMoved(id, by: move.offset.x, move.offset.y, in: board, pieces: pieces)) ?? BoardDelta()
        case let .polygonInsert(id, edge, board, pieces):
            // pcb-arcs A1: an arc edge splits at the press (the grab), then the new corner follows the pointer.
            let press = SchematicPoint(x: Int64(move.grab.x.rounded()), y: Int64(move.grab.y.rounded()))
            let at = SchematicPoint(x: press.x + move.offset.x, y: press.y + move.offset.y)
            return (try? BoardDelta.polygonVertexInserted(id, edge: edge, at: at, press: press, in: board, pieces: pieces)) ?? BoardDelta()
        }
    }

    /// pcb-copper C2a: a press on the one selected polygon (`refusal` lets it move) starts its move, or a vertex drag within `reach`
    /// of one of its corners (the vertex handles), else an edge drag within `reach` of an edge's midpoint (poly-handles P2,
    /// `BoardDelta.polygonEdgeHandles`: corners win; pcb-arcs A2: an arc edge's arc midpoint, a bulge drag), else (DF-1251, Altium's edge break) a new corner dragged from a press within
    /// `tolerance` of an edge (pcb-arcs A1: an arc edge too, split at the press); nil when the selection is not one polygon or
    /// the press is elsewhere.
    private static func polygonMove(_ selection: Set<ObjectRef>, at point: ScenePoint, reach: Double, tolerance: Double, candidates: [PCBPicker.Candidate], load: BoardLoad) throws(CommandError) -> Move? {
        guard selection.count == 1, case let .polygon(id)? = selection.first, let (_, outline) = try? BoardDelta.polygon(id, in: load.model) else { return nil }
        func nearest(_ points: [ScenePoint]) -> Int? {
            points.indices.min { hypot(points[$0].x - point.x, points[$0].y - point.y) < hypot(points[$1].x - point.x, points[$1].y - point.y) }
                .flatMap { hypot(points[$0].x - point.x, points[$0].y - point.y) <= reach ? $0 : nil }
        }
        let corners = BoardDelta.polygonCorners(outline).map { ScenePoint(x: Double($0.x), y: Double($0.y)) }, edges = BoardDelta.polygonEdgeHandles(outline)
        let vertex = nearest(corners), edge = vertex == nil ? nearest(edges.map(\.point)) : nil
        if vertex == nil, edge == nil, let k = pressedEdge(Array(BoardDelta.polygonCorners(outline)), at: point, tolerance: tolerance) {
            return Move(start: point, grab: point, rows: .polygonInsert(id, edge: k, board: load.model, pieces: BoardDelta.pieces(ofPolygon: id.slot, in: load.model)), base: load.version)
        }
        guard vertex != nil || edge != nil || candidates.contains(where: { $0.object == .polygon(id) }) else { return nil }
        let grab = vertex.map { corners[$0] } ?? edge.map { edges[$0].point } ?? point
        return Move(start: point, grab: grab, rows: .polygon(id, vertex: vertex, edge: edge.map { edges[$0].edge }, board: load.model, pieces: BoardDelta.pieces(ofPolygon: id.slot, in: load.model)), base: load.version)
    }

    /// The edge of `corners` (edge k: corner k to k + 1, wrapping; an arc vertex's edge its arc) nearest `point` within `tolerance`.
    nonisolated static func pressedEdge(_ corners: [ShapeVertex], at point: ScenePoint, tolerance: Double) -> Int? {
        let n = corners.count
        guard n >= 3 else { return nil }
        func turn(_ degrees: Double) -> Double { (degrees.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) }
        let distances = corners.indices.map { k -> Double in
            let a = corners[k], b = corners[(k + 1) % n]
            if a.isArc {
                let (cx, cy) = (Double(a.centerX), Double(a.centerY)), sweep = turn(a.endAngle - a.startAngle)
                guard sweep == 0 || turn(atan2(point.y - cy, point.x - cx) * 180 / .pi - a.startAngle) <= sweep else { return .infinity }
                return abs(hypot(point.x - cx, point.y - cy) - Double(a.radius))
            }
            let (ax, ay, dx, dy) = (Double(a.x), Double(a.y), Double(b.x - a.x), Double(b.y - a.y)), length2 = dx * dx + dy * dy
            let t = length2 > 0 ? min(1, max(0, ((point.x - ax) * dx + (point.y - ay) * dy) / length2)) : 0
            return hypot(point.x - ax - t * dx, point.y - ay - t * dy)
        }
        return distances.indices.min { distances[$0] < distances[$1] }.flatMap { distances[$0] <= tolerance ? $0 : nil }
    }

    /// A command error's sentence.
    nonisolated static func reason(_ error: CommandError) -> String {
        switch error {
        case let .invalidArgument(reason), let .refused(reason): reason
        default: String(describing: error)
        }
    }

    private func show(_ objects: [PCBSceneObject], hiding hidden: Set<SceneIdentity>, markers: [ViolationMarker], ratsnest: [PcbConnectivity.Line]?, outlines: [UInt32: [ShapeVertex]]) {
        guard let viewer else { return }
        viewer.previewOutlines = outlines
        viewer.controls.hidden = hidden; viewer.controls.editOverlay = objects; viewer.controls.previewMarkers = markers
        viewer.controls.previewRatsnest = ratsnest
        viewer.refreshHighlight()
    }

    private func clearPreview() {
        runner?.cancel()
        guard let viewer else { return }
        viewer.previewOutlines = [:]
        if !viewer.controls.hidden.isEmpty { viewer.controls.hidden = [] }
        if !viewer.controls.editOverlay.isEmpty { viewer.controls.editOverlay = [] }
        viewer.controls.previewMarkers = []; viewer.controls.previewRatsnest = nil
        viewer.refreshHighlight()
    }

    /// Why `selection` cannot move on the canvas (until 1f brings the full set); nil when it holds only free, unlocked tracks,
    /// arcs, pads, vias, fills, texts and regions (`moving`) of `board`; `locked` false lets locked rows through (Copy).
    nonisolated static func refusal(_ selection: Set<ObjectRef>, in board: Board, locked: Bool = true) -> String? {
        for object in selection.sorted(by: { $0.description < $1.description }) {
            switch object {
            case .component: return "Components move with Move Component; the canvas moves free tracks, arcs, pads, vias, fills and texts."
            case let .polygon(id):
                // pcb-copper C2a: a polygon moves (`BoardDelta.polygonMoved`), alone or with the rest of the selection; its pieces go with the edit ("unpour").
                guard id.document == board.document, let row = board.polygons[id] else { return "The selection changed; select it again." }
                if row.isSplitPlane { return "Split planes cannot be edited on the canvas yet." }
                if row.locked { return "Locked objects cannot be moved; unlock them in Properties first." }
            case .dimension: return "Dimensions cannot be moved on the canvas yet."
            case .schematic: return "The selection changed; select it again."
            case let .primitive(document, selected):
                let ref = moving(selected, in: board).ref
                let table = board.primitiveTables[Int(ref.kind.rawValue)].table, h = table.header, s = Int(ref.slot)
                guard document == board.document, table.isLive(s) else {
                    return selected.kind == .shapeBasedRegions && document == board.document ? "This shape-based region has no Regions6 row; it cannot be moved." : "The selection changed; select it again."
                }
                if ref.kind == .bodies || h.component[s] != .max { return "This object belongs to a component; move the component instead." }
                if h.polygon[s] != .max { return "This object is a piece of a polygon pour; it moves with its polygon." }
                if locked, h.flags[s] & 0x0004 == 0 { return "Locked objects cannot be moved; unlock them in Properties first." }
            }
        }
        return nil
    }

    nonisolated static let changedSelection = "The selection changed; select it again."

    /// A move's and Rotate's refusal of `components` (in order) when one is locked, naming the first.
    nonisolated static func lockedRefusal(_ components: [ComponentID], in board: Board) -> String? {
        components.lazy.compactMap { board.components[$0] }.first(where: \.locked).map { "\($0.designator) is locked; unlock it in Properties first." }
    }

    /// Delete's and Cut's removal of `selection` from `board`: its free rows (a region as its Regions6 row), each polygon with
    /// its pour pieces, each dimension and each component with every row it owns (DF-1232; their saves wait for
    /// `savesDimensionRemovals` and `savesComponentRemovals`; a locked component refuses at commit, `BoardDelta.refusal`), a row
    /// gone by then with `changedSelection` (the writer refuses the rest). Cut copies first, which refuses a dimension (`freeRows`)
    /// and a component in a union (`PcbClipboard.components`).
    nonisolated static func removal(_ selection: Set<ObjectRef>, in board: Board) throws(CommandError) -> BoardDelta {
        var removed = Set<PrimitiveRef>(), polygons = Set<UInt32>(), dimensions = Set<UInt32>(), components: [ComponentID] = []
        for object in selection {
            switch object {
            case let .primitive(document, selected) where document == board.document:
                let ref = moving(selected, in: board).ref
                guard board.primitiveTables[Int(ref.kind.rawValue)].table.isLive(Int(ref.slot)) else { throw .refused(reason: changedSelection) }
                removed.insert(ref)
            case let .component(id):
                guard id.document == board.document, board.components[id] != nil else { throw .refused(reason: changedSelection) }
                components.append(id)
            case let .polygon(id):
                guard id.document == board.document, let moved = try? BoardDelta.polygonRemoved(id, in: board) else { throw .refused(reason: changedSelection) }
                removed.formUnion(moved.removed); polygons.insert(id.slot)
            case let .dimension(id):
                guard id.document == board.document, board.isDimensionLive(id.slot) else { throw .refused(reason: changedSelection) }
                dimensions.insert(id.slot)
            default: throw .refused(reason: changedSelection)
            }
        }
        let owned = try BoardDelta.componentsRemoved(components, in: board)
        return BoardDelta(removed: removed.union(owned.removed), removedPolygons: polygons, removedDimensions: dimensions, removedComponents: owned.removedComponents)
    }

    /// Rotate's (`turning`, its polygons taken out first) and Copy's rows of `selection` by ref (a region as its Regions6 row), or
    /// the refusal: a component, polygon or dimension; what a move refuses (`refusal`, locked rows included); a copy's
    /// component row or pour piece; a row gone.
    nonisolated static func freeRows(_ selection: Set<ObjectRef>, in board: Board, turning: Bool) throws(CommandError) -> [PrimitiveRef: LibraryPrimitive] {
        if let reason = kindRefusal(selection, turning: turning) { throw .refused(reason: reason) }
        var rows: [PrimitiveRef: LibraryPrimitive] = [:]
        for object in selection.sorted(by: { $0.description < $1.description }) {
            switch object {
            case let .primitive(document, selected) where document == board.document:
                let (ref, row) = moving(selected, in: board)
                if let reason = refusal([object], in: board, locked: turning) { throw .refused(reason: reason) }
                guard let row else { throw .refused(reason: changedSelection) }
                rows[ref] = row
            default: throw .refused(reason: changedSelection)
            }
        }
        return rows
    }

    /// The refusal of a Rotate or Copy of `selection` holding a dimension, or a component for Rotate (first in ref order), checked
    /// before the drawn bounds too. Polygons rotate (pcb-rotate R2) and copy (pcb-paste C1; a split plane refuses in
    /// `PcbClipboard`); components copy (C2; a union member refuses in `PcbClipboard`).
    nonisolated static func kindRefusal(_ selection: Set<ObjectRef>, turning: Bool) -> String? {
        let verb = turning ? "rotated" : "copied"
        for object in selection.sorted(by: { $0.description < $1.description }) {
            switch object {
            case .component where turning: return "Components cannot be \(verb) on the canvas yet."
            case .dimension: return "Dimensions cannot be \(verb) on the canvas yet."
            default: continue
            }
        }
        return nil
    }

    /// Copy's value of `selection` on `state`'s board: its free rows (`freeRows`) in ref order, each without its net, which goes by
    /// name, and a pad's stack; its polygons and components in slot order (`PcbClipboard.polygons`, `PcbClipboard.components`).
    nonisolated static func copied(_ selection: Set<ObjectRef>, in state: PcbEditingState, anchor: SchematicPoint) throws(CommandError) -> Copied {
        let board = state.board
        let polygons = selection.compactMap { if case let .polygon(id) = $0 { id } else { nil } }.sorted { $0.slot < $1.slot }
        let components = selection.compactMap { if case let .component(id) = $0 { id } else { nil } }.sorted { $0.slot < $1.slot }
        let rows = try freeRows(selection.filter { switch $0 { case .polygon, .component: false; default: true } }, in: board, turning: false).sorted { $0.key < $1.key }.map { _, row in
            let (bare, net) = renetted(row, nil)
            let stack: PadStack? = if case let .pad(p) = row, let s = p.stack, Int(s) < board.padStacks.count { board.padStacks[Int(s)] } else { nil }
            return (row: bare, net: net.flatMap { board.nets[$0]?.name }, stack: stack)
        }
        return Copied(rows: rows, source: board.document, anchor: anchor, polygons: try PcbClipboard.polygons(polygons, in: state, gone: changedSelection),
                      components: try PcbClipboard.components(components, in: state, gone: changedSelection))
    }

    /// Paste's new rows on `board` with the copy's anchor at `point`: no `like` (the copy names no live ID), a pad with its own stack;
    /// each polygon translated with its next free name and pour order (`naming`: the commit; the hover keeps the copied ones, no
    /// table built per hover), no pour pieces (`PcbClipboard.added`); each component translated with its rows, its next free
    /// designator, a new UNIQUEID and its bodies placed at the commit (`naming`) only.
    /// ponytail: pasted copper keeps its net only when `board` has a net of that name, else it gets none; no net mapping prompt.
    /// DF-1500: the floating transform first, about the anchor (`Copied.degrees`, `mirrored`): free rows mirrored (`BoardDelta.mirrored`;
    /// a pad with a stack refuses) then turned (`turned`: a region off a quarter turn refuses), polygons and components as
    /// `PcbClipboard.added` places them (a mirror refuses a component). The hover and the commit
    /// run this one function, so the preview is the commit. Paste Special: Keep net names off pastes every row on no net,
    /// Duplicate designators keeps them, Paste on current layer puts the free rows and polygons on `Copied.layer`, and each pasted
    /// component joins the user classes its source is in at the commit (`naming`; `BoardDelta.classes`).
    nonisolated static func pasting(_ copied: Copied, at point: SchematicPoint, on board: Board, nets: [String: NetID]? = nil, naming: Bool = true) throws(CommandError) -> BoardDelta {
        let nets = copied.options.keepNets ? nets ?? netTable(board) : [:]
        let dx = point.x - copied.anchor.x, dy = point.y - copied.anchor.y, pivot = copied.anchor, d = copied.degrees
        if copied.mirrored, !copied.components.isEmpty { throw .refused(reason: PcbClipboard.componentMirrorRefusal) }
        var delta = BoardDelta(added: try copied.rows.map { r throws(CommandError) in
            var row = r.row
            if let layer = copied.layer { row = onLayer(row, layer) }
            row = try floating(row, stack: r.stack, copied, in: board)
            return BoardDelta.Added(renetted(BoardDelta.moved(row, by: dx, dy), r.net.flatMap { nets[$0] }).row, stack: r.stack)
        })
        delta.addedPolygons = PcbClipboard.added(copied.polygons, turned: d, mirrored: copied.mirrored, about: pivot, by: dx, dy, on: board, nets: nets, naming: naming)
        if let layer = copied.layer { for i in delta.addedPolygons.indices { delta.addedPolygons[i].row.layer = layer } }
        delta.addedComponents = try PcbClipboard.added(copied.components, turned: d, about: pivot, by: dx, dy, on: board, nets: nets, naming: naming,
                                                       renumber: !copied.options.duplicateDesignators)
        if naming, copied.options.joinsSourceClasses, !delta.addedComponents.isEmpty {
            // `addedComponents` follows `copied.components`; the source designators are on `board` (a component pastes on its own board only).
            var classes = board.classes, changed = false
            for i in classes.componentClasses.indices where !classes.componentClasses[i].builtIn {
                for (source, added) in zip(copied.components, delta.addedComponents)
                where classes.componentClasses[i].members.contains(source.row.designator) && !classes.componentClasses[i].members.contains(added.component.designator) {
                    classes.componentClasses[i].members.append(added.component.designator); changed = true
                }
            }
            if changed { delta.classes = classes }
        }
        return delta
    }
    /// A free row of `copied` as it floats (before the offset): mirrored left-right (`mirrored`) then turned `degrees` about the anchor.
    nonisolated static func floating(_ row: LibraryPrimitive, stack: PadStack?, _ copied: Copied, in board: Board) throws(CommandError) -> LibraryPrimitive {
        var row = row
        if copied.mirrored {
            if case .pad = row, stack != nil { throw .refused(reason: padMirrorRefusal) }
            row = BoardDelta.mirrored(row, about: copied.anchor)
        }
        return try turned(row, degrees: copied.degrees, about: copied.anchor, in: board)
    }
    /// `floating` undone: a row edited as it floats back in the copy's own frame (B1889; M and a quarter turn are exact).
    nonisolated static func unfloating(_ row: LibraryPrimitive, _ copied: Copied, in board: Board) throws(CommandError) -> LibraryPrimitive {
        let row = try turned(row, degrees: -copied.degrees, about: copied.anchor, in: board)
        return copied.mirrored ? BoardDelta.mirrored(row, about: copied.anchor) : row
    }
    /// ponytail: a pad's stack can hold offsets and shapes in its own frame that a mirror would have to flip.
    nonisolated static let padMirrorRefusal = "Pads with per-layer data cannot be mirrored on the canvas yet."

    /// The board's net IDs by name (`pasting` keeps a copy's net by name).
    nonisolated static func netTable(_ board: Board) -> [String: NetID] {
        Dictionary(board.nets.ids.compactMap { id in board.nets[id].map { ($0.name, id) } }, uniquingKeysWith: { a, _ in a })
    }

    /// `row` with `net`, and the net it had (a schematic node has none).
    nonisolated static func renetted(_ row: LibraryPrimitive, _ net: NetID?) -> (row: LibraryPrimitive, net: NetID?) {
        var old: NetID?
        func swap(_ h: inout PrimitiveHeader) { old = h.net; h.net = net }
        switch row {
        case var .track(r): swap(&r.header); return (.track(r), old)
        case var .arc(r): swap(&r.header); return (.arc(r), old)
        case var .pad(r): swap(&r.header); return (.pad(r), old)
        case var .via(r): swap(&r.header); return (.via(r), old)
        case var .fill(r): swap(&r.header); return (.fill(r), old)
        case var .text(r): swap(&r.header); return (.text(r), old)
        case .region(var h, let kind, let outline, let holes): swap(&h); return (.region(header: h, kind: kind, outline: outline, holes: holes), old)
        case .node: return (row, nil)
        }
    }

    /// The component a press on `object` moves (D4: its children are not edited on their own): a component of `board`, or the
    /// owner of a live child row (pads, copper, overlay, bodies, designator and comment texts); nil for anything else.
    /// `tables`: `board.primitiveTables`' tables when the caller asks for many objects (the list is built on each read).
    nonisolated static func component(of object: ObjectRef, in board: Board, tables: [any PrimitiveTable]? = nil) -> ComponentID? {
        switch object {
        case let .component(id): return id.document == board.document && board.components[id] != nil ? id : nil
        case let .primitive(document, ref):
            let table = (tables ?? board.primitiveTables.map(\.table))[Int(ref.kind.rawValue)], s = Int(ref.slot)
            guard document == board.document, table.isLive(s), table.header.component[s] != .max else { return nil }
            return ComponentID(document, table.header.component[s])
        default: return nil
        }
    }

    /// A track, via or pad a connected drag may seed: free (`refusal`) and not a keep-out (RouteGraph's filter).
    nonisolated static func draggable(_ ref: PrimitiveRef, in board: Board) -> Bool {
        [.tracks, .vias, .pads].contains(ref.kind) && refusal([.primitive(board.document, ref)], in: board) == nil
            && board.primitiveTables[Int(ref.kind.rawValue)].table.header.flags[Int(ref.slot)] & 0x0200 == 0
    }

    /// The ref and row a move translates for a selected primitive: a region (selected as its drawn shape twin, the same slot)
    /// moves as its Regions6 row, whose translation `BoardDelta.applied` carries to the twin (DF-1101).
    nonisolated static func moving(_ ref: PrimitiveRef, in board: Board) -> (ref: PrimitiveRef, row: LibraryPrimitive?) {
        guard ref.kind == .regions || ref.kind == .shapeBasedRegions else { return (ref, row(ref, in: board)) }
        let region = PrimitiveRef(.regions, ref.slot)
        return (region, BoardDelta.row(region, in: board))
    }

    /// The row of a track, arc, pad, via, fill or text.
    nonisolated static func row(_ ref: PrimitiveRef, in board: Board) -> LibraryPrimitive? {
        let d = board.document, s = ref.slot
        switch ref.kind {
        case .tracks: return TrackID(d, s).flatMap { board.tracks[$0] }.map(LibraryPrimitive.track)
        case .arcs: return ArcID(d, s).flatMap { board.arcs[$0] }.map(LibraryPrimitive.arc)
        case .pads: return PadID(d, s).flatMap { board.pads[$0] }.map(LibraryPrimitive.pad)
        case .vias: return ViaID(d, s).flatMap { board.vias[$0] }.map(LibraryPrimitive.via)
        case .fills: return FillID(d, s).flatMap { board.fills[$0] }.map(LibraryPrimitive.fill)
        case .texts: return TextID(d, s).flatMap { board.texts[$0] }.map(LibraryPrimitive.text)
        default: return nil
        }
    }

    /// DF-1197: the one selected track's handles, start, end and middle (arcs and several objects have none).
    nonisolated static func trackHandles(_ selection: Set<ObjectRef>, in board: Board) -> (ref: PrimitiveRef, points: [ScenePoint])? {
        guard selection.count == 1, case let .primitive(_, ref)? = selection.first, ref.kind == .tracks, case let .track(t)? = row(ref, in: board) else { return nil }
        let a = ScenePoint(x: Double(t.startX), y: Double(t.startY)), b = ScenePoint(x: Double(t.endX), y: Double(t.endY))
        return (ref, [a, b, ScenePoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)])
    }

    /// The point of `row` a move snaps to the grid: the track end nearer `press`, the centre of a pad, via or arc, a fill's
    /// first corner, a text's anchor. Object snap is `objectSnap`.
    nonisolated static func reference(_ row: LibraryPrimitive, near press: ScenePoint) -> ScenePoint {
        func p(_ x: Int64, _ y: Int64) -> ScenePoint { ScenePoint(x: Double(x), y: Double(y)) }
        switch row {
        case let .track(r):
            let a = p(r.startX, r.startY), b = p(r.endX, r.endY)
            return hypot(a.x - press.x, a.y - press.y) <= hypot(b.x - press.x, b.y - press.y) ? a : b
        case let .arc(r): return p(r.centerX, r.centerY)
        case let .pad(r): return p(r.x, r.y)
        case let .via(r): return p(r.x, r.y)
        case let .fill(r): return p(r.x1, r.y1)
        case let .text(r): return p(r.x, r.y)
        case .node, .region: return press
        }
    }
}

/// The shell on a board tab (batch B): select, move, Undo, Redo and Save, the history being the board's one editing session
/// (`constraints`, as Properties and the Layer Stack and Rules tabs edit it), the tab's snap grid (DF-810) and the Place tools
/// of 3b (`tools`: Track, Arc, Via, Pad, Fill, Region, Text on an editable board) with Tab's draft of the tool's template. Delete, Rotate,
/// Copy, Cut and Paste on the edit queue (`canDelete`, `canRotate`). No image; arrange waits for 1f
/// (`canChangeSelection` false); Save a Copy and Grant Save Folder are not offered (the model saves in place only).
extension BoardEditController: CanvasEditor {
    public var selectionKinds: [String] { [] }
    public var selectionFilter: SelectionFilter { get { .init() } set {} }
    public func prepareImage(_ source: SheetImage, embedded: Bool, keepAspect: Bool) {}
    public var tools: [PlacementTool] { canEdit ? [.select] + BoardDelta.placementTools : [] }
    public var isSchematic: Bool { false }
    public func draftPreview(for presented: LibraryPrimitiveDraft) -> [PCBSceneObject]? { nil }
    /// The measurement unit, as View > Units sets it on a board.
    public var unit: LengthUnit { get { controls.measurementUnit } set { controls.measurementUnit = newValue } }
    /// Snap to Grid writes the PCB snap preference there (the library's), though a board tab always starts with Snap on.
    public var snapStore: UserDefaults { EditorSettings.store }
    public var isMutating: Bool { false }
    public var canEdit: Bool { constraints != nil }
    public var canUndo: Bool { constraints?.canUndo == true }
    public var canRedo: Bool { constraints?.canRedo == true }
    public var canSave: Bool { constraints?.dirty == true }
    public var canSaveCopy: Bool { false }
    public var exportNaming: Bool { get { false } set {} }
    public var exportName: String { get { "" } set {} }
    public var exporting: Bool { get { false } set {} }
    public var choosingFolder: Bool { get { false } set {} }
    public var canChangeSelection: Bool { false }
    /// Delete, Rotate, Copy and Cut need a selection on an editable board in Select, 2D, with no move or paste under way (an
    /// edit still running is no bar: they queue after it). Delete also during a polygon vertex drag or insert (DF-1251).
    public var canDelete: Bool { atRest || canEdit && draggingVertex }
    private var atRest: Bool {
        canEdit && tool == .select && move == nil && pasted == nil && viewer?.showing3D == false && viewer?.selection.isEmpty == false
    }
    /// A polygon corner being dragged or inserted: Delete removes it (Altium: hold the vertex, press Delete).
    private var draggingVertex: Bool {
        switch move?.rows {
        case .polygon(_, _?, nil, _, _)?, .polygonInsert?: true
        default: false
        }
    }
    public var canRotate: Bool { atRest }
    var canCopy: Bool { atRest }
    /// Paste: Select, 2D, an editable board, no move, and a copy made or one still queued in any board window.
    public var canPaste: Bool {
        canEdit && tool == .select && move == nil && viewer?.showing3D == false && (Self.clipboard.operations > 0 || Self.clipboard.content != nil)
    }
    /// Tab with a placement tool active (in Select the board's Tab stays the copper cycle or PCB Properties, `EditorCommand`).
    public var canToggleEditing: Bool { draft != nil || canEdit && (tool != .select || pasted != nil) }
    /// Shift+C (Clear) runs only at rest: the Select tool with no move or commit under way.
    public var canClearFilter: Bool { tool == .select && move == nil && settling == nil }
    /// Space with the Track tool: the route head's other leg first (Altium's corner direction); during an in-place move (DF-1113)
    /// or a connected drag carried whole (DF-1195), one rotation step of everything moving about the grabbed point (DF-1230); one
    /// component moved alone turns about its origin.
    public var canTurnPlacement: Bool {
        if pasted != nil { return true }   // DF-1500: Space, Shift+Space, X and Y turn and mirror a floating paste
        // ponytail: a designator or comment dragged alone does not turn (Altium's Space does; DF-1231).
        if move?.text != nil { return false }
        switch move?.rows {
        case .selection?, .run(_, .whole, _)?, .polygon(_, nil, nil, _, _)?: return true
        default: return tool == .track
        }
    }
    public func undo() async { await constraints?.undo() }
    public func redo() async { await constraints?.redo() }
    /// Saves in place (`destination` nil); a copy elsewhere is refused.
    public func save(to destination: URL?) async -> Bool {
        guard destination == nil, let constraints else { return false }
        return await constraints.save()
    }
    /// Delete (Edit > Delete, ⌫, ⌦): the selection taken now, its free rows removed as one "Delete" transaction (`removal`; the
    /// writer's refusals on the banner: pour pieces, component children, locked rows, a mask side table) built on the edit queue against the
    /// version the earlier edits left (sent while another edit runs, it lands after it); the selection clears once
    /// it is made. It holds `settling` until that version shows (DF-1400: a press meanwhile is held, `holdSettling`).
    /// DF-1251: during a polygon vertex drag the drag ends and that corner is removed as one "Delete" transaction on the drag's
    /// version (`BoardDelta.polygonVertexRemoved`'s refusal: below three corners; next to an arc it merges or straightens); during an insert the
    /// new corner goes with the drag (nothing is committed).
    public func deleteSelection() async {
        if draggingVertex, let move {
            cancelMove()
            guard case let .polygon(id, vertex?, _, board, pieces) = move.rows, let constraints else { return }
            error = nil
            do throws(CommandError) {
                let delta = try BoardDelta.polygonVertexRemoved(id, vertex: vertex, in: board, pieces: pieces)
                let base = holdSettling()
                let made = await constraints.commit(delta, base: move.base, label: "Delete") != nil
                if !made { error = constraints.error }
                releaseSettling(base, made: made)
            } catch { self.error = Self.reason(error) }
            return
        }
        guard canDelete, let constraints, let selection = viewer?.selection else { return }
        error = nil
        let base = holdSettling()
        let made = await constraints.commit(label: "Delete", { try Self.removal(selection, in: $0) }) != nil
        if !made { error = constraints.error } else if viewer?.selection == selection { viewer?.selection = [] }
        releaseSettling(base, made: made)
    }
    /// DF-1400: Delete and Rotate draw no preview but hold `settling` as a move's commit does, so a press, a paste click, a tool
    /// click or an arrow key until their version shows waits for it (`settled()`) instead of acting on the older rows. Nil: another
    /// commit already holds it (it is released when that one's version shows).
    private func holdSettling() -> VersionToken? {
        guard settling == nil, let base = viewer?.board?.version else { return nil }
        settling = base; return base
    }
    private func releaseSettling(_ base: VersionToken?, made: Bool) {
        guard let base, settling == base else { return }
        if !made || viewer?.board?.version != base { settled() }
    }
    public func arrangeSelection(_ mode: SelectionArrangement) async {}
    /// Rotate Selection (Space at rest, the "rotate" command): `rotateSelection(quarterTurns: 1)`.
    public func rotateSelection() async { await rotateSelection(quarterTurns: 1) }
    /// Rotate Selection by `quarterTurns` rotation steps counterclockwise (Space +1, Shift+Space at rest -1, the "routeCorner"
    /// command; the Settings "Rotation step", default 90 as Altium's) as one "Rotate" transaction built on the queue as Delete (rows and components read from
    /// the version the earlier edits left). One component selected alone turns about its origin (as Properties Rotation and its
    /// in-move turn, DF-1230); any other selection turns as one about the centre of its drawn bounds, on the grid with Snap on:
    /// its free rows by the in-move turn's transform and scope (`turned`; a region at a quarter turn only, DF-1195), each component's
    /// origin to its turned place and the component turned about it (`MoveComponent`, `PcbEdit.turn`), each polygon's outline
    /// turned with its pour pieces removed (pcb-rotate R2, `BoardDelta.polygonTurned`; the repour scheduler repours it). A locked
    /// component refuses with the move's sentence (`lockedRefusal`); a locked polygon or split plane as the move (`refusal`); a
    /// dimension with its reason (`freeRows`).
    public func rotateSelection(quarterTurns: Int) async {
        // DF-1480: each count is one rotation step (Preferences, default 90); a multiple of 90 is the exact quarter-turn path, any
        // other angle turns components, free rows and polygons (DF-1486) by `MoveComponent`'s rules (rounded to ticks).
        let degrees = BoardDelta.normalised(degrees: Double(quarterTurns) * rotationStep())
        guard canRotate, degrees != 0, let constraints, let selection = viewer?.selection else { return }
        let components = selection.compactMap { if case let .component(id) = $0 { id } else { nil } }.sorted { $0.slot < $1.slot }
        let polygons = selection.compactMap { if case let .polygon(id) = $0 { id } else { nil } }.sorted { $0.slot < $1.slot }
        let rest = selection.filter { switch $0 { case .component, .polygon: false; default: true } }
        if let reason = Self.kindRefusal(rest, turning: true) { error = reason; return }
        let alone = components.count == 1 && rest.isEmpty && polygons.isEmpty
        let centre = alone ? nil : selectionCentre
        guard alone || centre != nil else { error = Self.changedSelection; return }   // no drawn bounds yet
        error = nil
        let base = holdSettling()
        let made = await constraints.commit(label: "Rotate", edit: { board in
            let rows = try Self.freeRows(rest, in: board, turning: true)
            guard components.allSatisfy({ $0.document == board.document && board.components[$0] != nil }) else { throw CommandError.refused(reason: Self.changedSelection) }
            if let reason = Self.lockedRefusal(components, in: board) { throw CommandError.refused(reason: reason) }
            if let reason = Self.refusal(Set(polygons.map(ObjectRef.polygon)), in: board) { throw CommandError.refused(reason: reason) }
            // No rows when a component is alone (no centre).
            var delta = BoardDelta(changed: try Self.turned(rows, degrees: degrees, about: centre ?? .init(), in: board))
            for id in polygons {
                guard let turned = try? BoardDelta.polygonTurned(id, degrees: degrees, about: centre ?? .init(), in: board) else { throw CommandError.refused(reason: Self.changedSelection) }
                delta.removed.formUnion(turned.removed); delta.changedPolygons.merge(turned.changedPolygons) { a, _ in a }
            }
            return .turn(delta, components: components, about: centre, degrees: degrees)
        })
        if made == nil { error = constraints.error }
        releaseSettling(base, made: made != nil)
    }
    /// Copy (⌘C) and Cut (⌘X): the selection's free rows (`copied`) read on the edit queue (what the earlier edits left), in the
    /// board clipboard's chain so a Paste in any board window comes after it; Cut removes them in the same queued edit as one
    /// "Cut" transaction (Delete's `removal`) and the clipboard takes them only once it is made.
    private func enqueueCopy(cut: Bool) {
        guard canCopy, let constraints, let selection = viewer?.selection else { return }
        if let reason = Self.kindRefusal(selection, turning: false) { error = reason; return }
        guard let anchor = selectionCentre else { error = Self.changedSelection; return }   // no drawn bounds yet
        error = nil
        let drawn = viewer?.board.map { ($0.picker, controls.layerView, controls.palette, controls.opacity) }
        Self.clipboard.enqueue { [weak self] in
            var copied: Copied?
            if cut {
                let made = await constraints.commit(label: "Cut", state: { state in
                    copied = try Self.copied(selection, in: state, anchor: anchor)
                    let removal = try Self.removal(selection, in: state.board)
                    return removal.isEmpty ? nil : .delta(removal)
                })
                guard made != nil else { self?.error = constraints.error; return }
                if self?.viewer?.selection == selection { self?.viewer?.selection = [] }
            } else {
                let read = await constraints.run { editor in
                    copied = try Self.copied(selection, in: await editor.state(), anchor: anchor)
                }
                guard read else { self?.error = constraints.error; return }
            }
            Self.clipboard.content = copied
            // B1891: the shown version's drawing of the selection, for other apps, outside the chain (a Paste here does not wait
            // for a whole board's render); only the newest Copy's picture is written.
            guard let board = Self.systemPasteboard, let drawn else { return }
            Self.pictures += 1
            let render = board.render, picture = Self.pictures
            Self.picture = Task {
                let items = await Task.detached { render(Self.clip(selection, picker: drawn.0), drawn.1, drawn.2, drawn.3) }.value
                if picture == Self.pictures, !items.isEmpty { board.write(items) }
            }
        }
    }
    private static var pictures = 0
    /// The last Copy's picture write (tests wait for it).
    static var picture: Task<Void, Never>?
    /// Paste (⌘V): after the Copy and Cut queued in every board window, the clipboard's rows float at the pointer (their anchor
    /// at the snapped pointer, through the board's preview); a click places them (`placePaste`), Esc or a right click drops them.
    /// The tool stays Select.
    private func pasteSelection(_ options: PasteOptions = PasteOptions()) {
        guard canPaste else { return }
        let previous = Self.clipboard.tail
        pasteTask = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, let self, canPaste, var copied = Self.clipboard.content else { return }
            cancelMove(); viewer?.selection = []; error = nil; copied.options = options
            copied.layer = options.currentLayer ? controls.currentLayer : nil
            // C1, C2: a polygon or component clone keeps its source board's bytes (`PcbClipboard.pastable`).
            if !copied.polygons.isEmpty || !copied.components.isEmpty, copied.source != viewer?.board?.model.document {
                error = copied.components.isEmpty ? PcbClipboard.otherBoardRefusal : PcbClipboard.componentOtherBoardRefusal
                copied.polygons = []; copied.components = []
                if copied.rows.isEmpty { return }
            }
            pasted = copied; queuedPaste = nil; pointer = controls.cursor.flatMap { placementSnap($0) }; updatePreview()
        }
    }
    /// The click placing the floating rows: one "Paste" transaction (`pasting`, `BoardDelta(added:)`) built on the queue against
    /// the version the earlier edits left. As a placement, the preview stays until the viewer shows the version it made and a
    /// refusal clears it with the reason. DF-1400: a click while another commit settles is kept (the last one; the rows keep
    /// floating) and places them once that commit's version shows (`settled()`).
    private func placePaste(at p: ScenePoint) {
        if pasted != nil, settling != nil { queuedPaste = p; return }
        guard draft == nil, let copied = pasted, let constraints, settling == nil, let load = viewer?.board, let at = placementSnap(p) else { return }
        pasted = nil; pointer = nil; controls.snapMarker = nil
        let base = load.version
        runner?.want(Preview(delta: (try? Self.pasting(copied, at: at, on: load.model, nets: pasteNets?.version == base ? pasteNets?.table : nil, naming: false)) ?? BoardDelta(), board: load.model, text: load.scene.textContext, live: liveState, ratsnest: controls.ratsnest), version: base)
        settling = base
        Task { [weak self] in
            let made = await constraints.commit(label: "Paste") { try Self.pasting(copied, at: at, on: $0) }
            guard let self else { return }
            if made == nil { error = constraints.error }
            guard settling == base else { return }
            if made == nil || viewer?.board?.version != base { settled() }
        }
    }
    /// Paste Special (DF-1500): the modal with plain Paste's defaults; `donePasteSpecial`
    /// floats the clipboard as Paste does with the options chosen, `cancelPasteSpecial` pastes nothing.
    public func beginPasteSpecial() {
        guard canPaste else { return }
        pasteSpecial = PasteSpecial()
    }
    public func donePasteSpecial() {
        guard let options = pasteSpecial?.options else { return }
        pasteSpecial = nil; controls.keyboardRequest += 1
        pasteSelection(options)
    }
    public func cancelPasteSpecial() { pasteSpecial = nil; controls.keyboardRequest += 1 }
    /// Esc or a right click while pasting: the floating rows go.
    private func dropPaste() { pasted = nil; queuedPaste = nil; pointer = nil; controls.snapMarker = nil; clearPreview() }
    /// Waits for the queued Copy, Cut and Paste (tests).
    public func clipboardApplied() async { await Self.clipboard.applied(); await pasteTask?.value }
    /// The centre of the selection's drawn bounds, on the grid with Snap on: Rotate's pivot, Copy's anchor.
    private var selectionCentre: SchematicPoint? { controls.selection.flatMap { $0.bounds.isEmpty ? nil : snapped($0.bounds.center) } }
    /// Tab with a tool active (Altium: Tab pauses placement and edits the object being placed): the modal on the tool's next
    /// object, its template on the current layer (a track at the width the head routes at), the points and shape the clicks set
    /// read-only, and a route's layer too while it is in progress (`+` and `-` switch it). The object in progress and its preview
    /// stay. Tab again applies.
    public func toggleEditing() {
        if draft != nil { Task { await applyDraft() }; return }
        if let pasted { editPaste(pasted); return }
        guard canEdit, tool != .select, let load = viewer?.board, let layer = controls.currentLayer else { return }
        var value = Self.onLayer(templates[tool] ?? BoardDelta.placementTemplate(tool), layer)
        if case var .track(t) = value, tool == .track { t.width = routeWidth(layer, net: placingNet, on: load); value = .track(t) }
        var fixed = LibraryPrimitiveDraft.clicked.union(LibraryPrimitiveDraft.shape).union(["Length"])
        if tool == .fill { fixed.formUnion(["Width", "Height"]) }
        if tool == .track, placing.inProgress { fixed.insert("Layer") }
        // The Track tool also edits the route head's corner mode and arc radius (`applyDraft` reads them from the draft's fields).
        let extras: [LibraryProperty] = tool != .track ? [] : [
            .init(key: Self.cornerKey, group: "Routing", kind: .choice(Self.cornerNames), value: Self.cornerNames[RouteCorner.allCases.firstIndex(of: cornerMode)!]),
            .init(key: Self.radiusKey, group: "Routing", kind: .text, value: arcRadius.map { PropertyFormat.length($0, unit) } ?? "Auto"),
            .init(key: Self.fromRuleKey, group: "Routing", kind: .choice(["Yes", "No"]), value: chosenWidth == nil ? "Yes" : "No")]
        let opened = LibraryPrimitiveDraft(base: load.version, item: nil, object: nil, value: value, unit: unit,
                                           context: PcbProperties.context(load.model, unit: unit), fixed: fixed, extras: extras)
        draftBase = (tool, templates[tool], chosenWidth, cornerMode, arcRadius, controls.currentLayer)
        // Each typed value shows on the canvas at once (the library editor's edit mode, editor-ux G5): the values so far are applied
        // as Done would, `cancelEditing` puts the state back. ponytail: a value that does not parse yet keeps the last preview.
        opened.onEdit = { [weak self, weak opened] in
            guard let self, let opened, self.draft === opened else { return }
            _ = try? self.applyValues(opened); self.updatePreview()
        }
        draft = opened
    }
    /// B1889 (Altium: Tab pauses a paste and edits what floats): the Properties modal on the floating paste's free rows (one: its
    /// page; several: the shared page), shown as they float (Space, X, Y: `floating`), each typed value previewed on the floating
    /// copy; Done keeps the edits, Cancel puts the copy back, and the paste floats on either way. ponytail: a pasted component or
    /// polygon keeps its values (their pages edit board objects only): the modal says so; a paste of those alone refuses with the reason.
    private func editPaste(_ copied: Copied) {
        guard canEdit, let load = viewer?.board else { return }
        guard !copied.rows.isEmpty else { error = Self.pasteEditRefusal; return }
        let values: [LibraryObject]
        do throws(CommandError) { values = try copied.rows.map { r throws(CommandError) in LibraryObject(try Self.floating(r.row, stack: r.stack, copied, in: load.model), stack: r.stack) } }
        catch { self.error = Self.reason(error); return }
        let context = PcbProperties.context(load.model, unit: unit)
        let opened = values.count == 1
            ? LibraryPrimitiveDraft(base: load.version, item: nil, object: nil, value: values[0].primitive, stack: values[0].stack, unit: unit, context: context)
            : LibraryPrimitiveDraft(base: load.version, item: nil, objects: values.indices.map { Self.pasteObject(values[$0].primitive, slot: UInt32($0), in: copied.source) },
                                    values: values, unit: unit, context: context)
        opened.onEdit = { [weak self, weak opened] in
            guard let self, let opened, self.draft === opened, let base = self.pasteDraftBase, let board = self.viewer?.board?.model,
                  let next = try? Self.edited(base, opened, on: board) else { return }
            self.pasted = next; self.updatePreview()
        }
        if !copied.components.isEmpty || !copied.polygons.isEmpty { opened.error = Self.pasteEditNotice }
        error = nil; pasteDraftBase = copied; draft = opened
    }
    nonisolated static let pasteEditRefusal = "Tab edits a floating paste's tracks, arcs, pads, vias, fills, texts and regions; pasted components and polygons keep their values."
    /// The modal's line when the paste also holds components or polygons (L2).
    nonisolated static let pasteEditNotice = "Pasted components and polygons keep their values."
    /// A floating row's identity in the shared page (its index; no board object has it).
    nonisolated private static func pasteObject(_ row: LibraryPrimitive, slot: UInt32, in document: DocumentID) -> LibraryObjectID {
        switch row {
        case .node: .node(.init(document, slot)!)
        case .track: .track(.init(document, slot)!)
        case .arc: .arc(.init(document, slot)!)
        case .pad: .pad(.init(document, slot)!)
        case .via: .via(.init(document, slot)!)
        case .fill: .fill(.init(document, slot)!)
        case .text: .text(.init(document, slot)!)
        case .region: .region(.init(document, slot)!)
        }
    }
    /// `copied` with the draft's values on its free rows (B1889): the draft shows them as they float, so each changed row goes back
    /// through `unfloating` (the copy keeps one transform for its rows, components and polygons); an unchanged row stays as copied.
    static func edited(_ copied: Copied, _ draft: LibraryPrimitiveDraft, on board: Board) throws -> Copied {
        let objects = try draft.editedObjects()
        guard objects.count == copied.rows.count else { throw CommandError.invalidArgument("The floating paste changed") }
        var next = copied
        for (i, object) in objects.enumerated() {
            let r = copied.rows[i]
            guard try object.primitive != Self.floating(r.row, stack: r.stack, copied, in: board) || object.stack != r.stack else { continue }
            next.rows[i].row = try Self.unfloating(object.primitive, copied, in: board); next.rows[i].stack = object.stack
        }
        return next
    }
    private func restoreDraftBase() {
        pasteDraftBase = nil
        guard let b = draftBase else { return }
        templates[b.tool] = b.template; chosenWidth = b.chosenWidth; cornerMode = b.corner; arcRadius = b.radius; controls.currentLayer = b.layer
        draftBase = nil
    }
    private static let cornerKey = "Corner mode", radiusKey = "Arc radius", fromRuleKey = "Width from rule"
    private static let cornerNames = ["45 degrees", "45 degrees, arc", "90 degrees", "90 degrees, arc"]  // RouteCorner.allCases order
    /// Done (or Tab): the values become the tool's template, so the object in progress (a route head's width, a floating via's
    /// size) redraws with them and the next objects take them; a typed layer becomes the current one. A route's changed width is
    /// the user's choice (`chosenWidth`). Placing resumes with the tool still active.
    public func applyDraft() async {
        guard let draft else { return }
        if let base = pasteDraftBase {
            do {
                guard let load = viewer?.board else { return }
                let next = try Self.edited(base, draft, on: load.model)
                _ = try Self.pasting(next, at: next.anchor, on: load.model, nets: [:], naming: false)
                pasteDraftBase = nil; self.draft = nil
                if pasted != nil { pasted = next }
                updatePreview(); controls.keyboardRequest += 1
            } catch { draft.error = (error as? CommandError).map(Self.reason) ?? String(describing: error) }
            return
        }
        do {
            try applyValues(draft)
            draftBase = nil; self.draft = nil; updatePreview(); controls.keyboardRequest += 1
        } catch { draft.error = String(describing: error) }
    }
    /// The draft's values so far as the tool's state (Done, and each edit for the live preview, which `cancelEditing` undoes).
    @discardableResult private func applyValues(_ draft: LibraryPrimitiveDraft) throws -> LibraryPrimitive {
        let value = try draft.value()
        if case let .track(t) = value, case let .track(shown) = draft.original.primitive, tool == .track {
            // "Width from rule" changed by the user wins; left alone, a typed width is the user's choice (DF-1233).
            let started = (draftBase.map(\.chosenWidth) ?? chosenWidth) == nil ? "Yes" : "No", asked = draft.fields[Self.fromRuleKey] ?? started
            if asked != started { chosenWidth = asked == "Yes" ? nil : t.width } else if t.width != shown.width { chosenWidth = t.width }
        }
        if tool == .track {
            if let i = Self.cornerNames.firstIndex(of: draft.fields[Self.cornerKey] ?? "") { cornerMode = RouteCorner.allCases[i] }
            // Empty or "Auto" (or anything that is not a length of at least 1 mil): the default radius.
            arcRadius = (draft.fields[Self.radiusKey]).flatMap { PropertyFormat.parseLength($0, unit) }.flatMap { $0 >= 10_000 ? $0 : nil }
        }
        templates[tool] = value
        if let layer = LibraryPlacement.layer(of: value), layer != LibraryPlacement.layer(of: draft.original.primitive) { controls.currentLayer = layer }
        return value
    }
    /// Cancel or Esc in the modal: the live preview's values go and the canvas takes the keyboard again.
    public func cancelEditing() {
        if let base = pasteDraftBase, pasted != nil { pasted = base }
        restoreDraftBase(); draft = nil; updatePreview(); controls.keyboardRequest += 1
    }
    /// `row` on `layer` as placing puts it there (a via and a pad keep their own layers).
    nonisolated private static func onLayer(_ row: LibraryPrimitive, _ layer: PcbLayer) -> LibraryPrimitive {
        switch row {
        case var .track(r): r.header.layer = layer; return .track(r)
        case var .arc(r): r.header.layer = layer; return .arc(r)
        case var .fill(r): r.header.layer = layer; return .fill(r)
        case var .text(r): r.header.layer = layer; return .text(r)
        case .region(var header, let kind, let outline, let holes): header.layer = layer; return .region(header: header, kind: kind, outline: outline, holes: holes)
        default: return row
        }
    }
    public func beginProperties() {}
    public func replaceImage(nodeID: SchematicNodeID, from url: URL) async -> Bool { false }
    /// Space (`quarterTurns` 1) and Shift+Space (-1) during a move turn everything moving by one rotation step about the grabbed
    /// point, previewed at once (X and Y: `canFlipPlacement`, U5; DF-1230, DF-1486): the free rows (`turned`), each carried component's origin
    /// and the component turned as much about it (`BoardDelta.componentsTurned`, as its commit `PcbEdit.move` places it), the
    /// polygons' outlines (`delta`). One component moved alone turns about its origin. Each press turns the rows as pressed by the
    /// total, so a step of 45 twice is the exact quarter turn. With the Track tool any call swaps the route head's legs.
    /// DF-1500: while a paste floats, Space and Shift+Space turn it one step about its anchor, X (`flip`, 0) mirrors it left-right
    /// and Y (`flip`, 2) top-bottom: one transform kept on the floating copy (`Copied.degrees`, `mirrored`; M R(a) = R(-a) M, and
    /// Y is X then a half turn), checked on the shown board at once; a refusal (a component or arc-edged polygon mirrored, a region
    /// off a quarter turn) keeps the previous transform and shows the reason.
    /// U5: X and Y during an in-place move of a selection mirror its free rows (`BoardDelta.mirrored`, a region's rings and shape
    /// twin with it, arcs included, in `BoardDelta.applied`) and polygons the same way about the grabbed point, before the turn,
    /// committed with the move as one step; a selection with a component, and the other moves (a connected drag, one polygon or
    /// its corner), refuse with the reason.
    public var canFlipPlacement: Bool {
        if pasted != nil { return true }
        if case .selection? = move?.rows, move?.text == nil { return true }
        return false
    }
    nonisolated static let moveMirrorRefusal = "Only a selection moved in place mirrors; a connected drag or a polygon corner does not."
    nonisolated static let componentMoveMirrorRefusal = "Components are not mirrored on the canvas; flip a component to the other side instead."
    public func turnPlacement(quarterTurns: Int, flip: Bool) {
        if var next = pasted {
            if flip { next.mirrored.toggle(); next.degrees = BoardDelta.normalised(degrees: Double(90 * quarterTurns) - next.degrees) }
            else { next.degrees = BoardDelta.normalised(degrees: next.degrees + Double(quarterTurns) * rotationStep()) }
            guard let load = viewer?.board else { return }
            do throws(CommandError) { _ = try Self.pasting(next, at: next.anchor, on: load.model, nets: [:], naming: false) }
            catch { self.error = Self.reason(error); return }
            error = nil; pasted = next; updatePreview()
            return
        }
        if tool == .track { cornerSwapped.toggle(); updatePreview(); return }
        guard flip || quarterTurns != 0, canTurnPlacement, var move, let load = viewer?.board, load.version == move.base else { return }
        if flip {
            guard case let .selection(shown) = move.rows else { error = Self.moveMirrorRefusal; return }
            guard move.components.isEmpty else { error = Self.componentMoveMirrorRefusal; return }
            let degrees = BoardDelta.normalised(degrees: Double(90 * quarterTurns) - move.degrees), rows = move.unturned ?? shown
            do throws(CommandError) { move.rows = .selection(try Self.turned(rows, mirrored: !move.mirrored, degrees: degrees, about: move.pivot, in: load.model)) }
            catch { self.error = Self.reason(error); return }
            move.unturned = rows; move.mirrored.toggle(); move.degrees = degrees; self.move = move
            runner?.want(Preview(delta: Self.delta(move), board: load.model, text: load.scene.textContext, live: liveState, ratsnest: controls.ratsnest), version: move.base)
            return
        }
        if case let .run(graph, .whole, _) = move.rows {
            // DF-1195: a run carried whole (a via, a pad, a selection) turns about the grab; the copper connected outside follows
            // its turned ends as for a translation (`TrackDrag.drag`'s turn). Its seeds are turned here, once per press.
            let degrees = BoardDelta.normalised(degrees: move.degrees + Double(quarterTurns) * rotationStep())
            do throws(CommandError) { move.carried = degrees == 0 ? nil : try Self.turned(graph.carried, degrees: degrees, about: move.pivot, in: load.model) }
            catch { self.error = Self.reason(error); return }
            move.degrees = degrees; self.move = move
            runner?.want(Preview(delta: Self.delta(move), board: load.model, text: load.scene.textContext, live: liveState, ratsnest: controls.ratsnest), version: move.base)
            return
        }
        if case .polygon = move.rows {
            // A whole polygon dragged alone: its outline turns in `delta` about the grab (corner and edge drags do not turn).
            move.degrees = BoardDelta.normalised(degrees: move.degrees + Double(quarterTurns) * rotationStep()); self.move = move
            runner?.want(Preview(delta: Self.delta(move), board: load.model, text: load.scene.textContext, live: liveState, ratsnest: controls.ratsnest), version: move.base)
            return
        }
        guard case let .selection(shown) = move.rows else { return }
        let degrees = BoardDelta.normalised(degrees: move.degrees + Double(quarterTurns) * rotationStep()), rows = move.unturned ?? shown
        do throws(CommandError) {
            move.rows = .selection(try Self.turned(rows, mirrored: move.mirrored, degrees: degrees, about: move.pivot, in: load.model)); move.unturned = rows
            if !move.components.isEmpty {
                move.turned = degrees == 0 ? nil : try BoardDelta.componentsTurned(move.components, degrees: degrees, about: move.componentPivot, in: load.model)
                let board = move.turned ?? load.model
                move.children = Dictionary(uniqueKeysWithValues: move.children.keys.compactMap { r in Self.moving(r, in: board).row.map { (r, $0) } })
            }
        } catch { self.error = if case let .refused(reason) = error { reason } else { String(describing: error) }; return }
        move.degrees = degrees; self.move = move
        runner?.want(Preview(delta: Self.delta(move), board: move.turned ?? load.model, text: load.scene.textContext, live: liveState, ratsnest: controls.ratsnest), version: move.base)
    }

    /// Free `rows` turned `degrees` counter-clockwise about `pivot` (Space during a move, Rotate Selection): the exact quarter-turn
    /// path at a multiple of 90 (`BoardDelta.turned`), else `ComponentPlacement`'s rules rounded to ticks (`BoardDelta.rowTurned`).
    /// `mirrored` (U5, X during a move): each mirrored left-right about `pivot` first (`BoardDelta.mirrored`; a pad with a per-layer
    /// stack refuses, as a paste).
    nonisolated static func turned(_ rows: [PrimitiveRef: LibraryPrimitive], mirrored: Bool = false, degrees: Double, about pivot: SchematicPoint, in board: Board) throws(CommandError) -> [PrimitiveRef: LibraryPrimitive] {
        var turned = rows
        for (ref, row) in rows {
            var row = row
            if mirrored {
                if case let .pad(pad) = row, pad.stack != nil { throw .refused(reason: padMirrorRefusal) }
                row = BoardDelta.mirrored(row, about: pivot)
            }
            turned[ref] = try Self.turned(row, degrees: degrees, about: pivot, in: board)
        }
        return turned
    }
    /// One free row of `turned(_:degrees:about:in:)` (a floating paste's rows too, DF-1500).
    nonisolated static func turned(_ row: LibraryPrimitive, degrees: Double, about pivot: SchematicPoint, in board: Board) throws(CommandError) -> LibraryPrimitive {
        let d = BoardDelta.normalised(degrees: degrees)
        if d.truncatingRemainder(dividingBy: 90) == 0 { return BoardDelta.turned(row, Int(d / 90), about: pivot) }
        // ponytail: a region's shape twin holds whole ticks, so only a quarter turn turns it exactly.
        if case .region = row { throw .refused(reason: regionStepRefusal) }
        return try BoardDelta.rowTurned(row, degrees: d, about: pivot, in: board)
    }
    nonisolated static let regionStepRefusal = "Regions rotate only by a multiple of 90 degrees on the canvas yet; set the rotation step to 90 in Settings."
}
