import CoreGraphics
import Foundation
import Observation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditor

/// A schematic tab: parses and builds its scene off the main actor, keeps its own canvas controls (camera) and selection. A
/// binary sheet is edited in the library editor's shell (editor-ux H6, `CanvasEditor`) through the sheet's commands
/// (`SchematicEdit`, H2/H3) on the project's shared sheet session; every commit publishes and reloads the tab (the project
/// compiles in the background, editor-ux I1).
@MainActor @Observable public final class SheetViewer {
    @ObservationIgnored public var openChild: (@MainActor (SchematicNodeID, String) -> Void)?
    /// Whether ⌥ is held now (hover net highlight, I6): the app sets it on the Mac; nothing else holds ⌥ while hovering.
    @ObservationIgnored public var optionHeld: @MainActor () -> Bool = { false }
    public let tab: DocumentTab
    public let controls = CanvasControls()
    public let scopes: SecurityScopes
    public private(set) var schematic: Schematic?
    public private(set) var scene: SemanticScene? { didSet { pickIndex = nil } }
    /// Candidate index of `scene`, built by the first click that needs it (press, gesture start and pick share it).
    @ObservationIgnored private var pickIndex: SchematicPicker.Index?
    #if DEBUG
    @ObservationIgnored private(set) var pickIndexBuilds = 0
    #endif
    /// The published scene's key: a reload that finds the same scene publishes nothing (the canvas is not rebuilt).
    @ObservationIgnored private var sceneKey: String?
    /// Bumped on each published scene so the canvas is rebuilt; the retained camera survives (same document).
    public private(set) var revision = 0 { didSet { controls.sceneRevision = revision } }
    public private(set) var problems: [String] = []
    public var error: String? { didSet { if error != nil { errorRaises &+= 1 } } }
    /// Bumped on each non-nil `error` (the status bar's clear timer, `BoardViewModel.canvasErrorRaises`).
    public private(set) var errorRaises = 0
    /// B1878: the last failed save's banner; a reload (compile, version) clears only another error, so it stays until a save succeeds or it is dismissed.
    @ObservationIgnored private var saveFailure: String?
    /// DF-134: where a load or save refused by an interrupted save asks its choice (the window's prompt).
    @ObservationIgnored public var interruptedSave: InterruptedSavePrompt?
    /// The first load, or one for another variant (the canvas says so); a reload after an edit shows nothing (editor-ux I1).
    public private(set) var isLoading = false
    @ObservationIgnored private var variant: String?
    /// The sheet's history (`EditingState`) and unsaved edits, as of the last load: the iPad capsule's Undo and Redo, the close prompt.
    public private(set) var undoCount = 0
    public private(set) var redoCount = 0
    public private(set) var edited = false
    /// The sheet is being saved or closed (a close reserves it, editor-ux I2): no edit until that ends.
    public private(set) var reserved = false
    /// The sheet session this tab follows (every viewer hears a save from another window) and the newest state heard of it.
    @ObservationIgnored private var following: (editor: ObjectIdentifier, task: Task<Void, Never>)?
    @ObservationIgnored private var heard: (editor: ObjectIdentifier, sequence: UInt64)?
    /// The selected records (typed, of this sheet's document): selectable owners only (parts, ports, wires...).
    private var findRequest: (ids: Set<SchematicNodeID>, select: Bool, clear: Bool, zoom: Bool, mask: Bool)?
    private var findMask: Set<SchematicNodeID>?
    public func applyFindSimilar(_ ids: Set<SchematicNodeID>, select: Bool, clear: Bool, zoom: Bool, mask: Bool) {
        guard let sheet = schematic, scene != nil else { findRequest = (ids, select, clear, zoom, mask); return }
        findRequest = nil
        let ids = ids.filter { sheet.nodes.contains($0) }
        if select { pendingPartReveal = nil; selection = clear ? ids : selection.union(ids); onSelect?() }
        findMask = mask ? ids : nil; refreshFindMask()
        if zoom {
            let overlay = SheetInteraction.selection(ids, in: sheet, scene: scene!, editing: false)
            let bounds = SelectionOverlay(identity: .schematic(sheet.drawingOrder[0]), shapes: overlay.shapes, boxes: overlay.boxes, schematic: true).bounds
            if !bounds.isEmpty { controls.highlight = CGPath(rect: CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height), transform: nil); controls.focus += 1 }
        }
    }
    private func refreshFindMask() {
        guard let sheet = schematic else { return }
        controls.searchOverlayObjects = findMask.map { ids in scene?.objects.filter { object in
            object.identity.schematic.flatMap { SchematicPicker.owner(of: $0, in: sheet) }.map(ids.contains) == true
        } ?? [] }
        let paper = DisplaySettings.theme.paper
        controls.searchDim = SIMD4(paper.red, paper.green, paper.blue, 0.8)
        controls.netRevision += 1
    }
    public var selectionFilter: SelectionFilter {
        didSet {
            snapDefaults.set(selectionFilter.disabled.sorted(), forKey: EditorSettings.selectionFilterKey(tab.path))
            cancelGesture()
            if let sheet = schematic {
                let filtered = selection.filter { selectionFilter.allows(SelectionFilter.kind($0, in: sheet)) }
                if filtered != selection { selection = filtered; onSelect?() }
            }
        }
    }
    public var selectionKinds: [String] {
        guard let sheet = schematic else { return [] }
        return Set(sheet.drawingOrder.filter { sheet.nodes[$0]?.record != .sheet }.map { SelectionFilter.kind($0, in: sheet) }).sorted()
    }
    private func pickable(_ ids: [SchematicNodeID], in sheet: Schematic) -> [SchematicNodeID] {
        ids.filter { selectionFilter.allows(SelectionFilter.kind($0, in: sheet)) }
    }
    public var selection: Set<SchematicNodeID> = [] { didSet { if selection != oldValue { refreshHighlight() } } }
    /// The pick chooser's hovered row, lit with the selection.
    @ObservationIgnored private var pickPreview: SchematicNodeID? { didSet { if pickPreview != oldValue { refreshHighlight() } } }
    /// Called after the user changes the selection (click, Escape), not when cross-select mirrors one in.
    @ObservationIgnored public var onSelect: (@MainActor () -> Void)?
    /// Called after each published scene is installed, so the project's cross-selection is mirrored onto the new model.
    @ObservationIgnored public var onPublish: (@MainActor () -> Void)?
    /// The project's net highlight and colours (view state, set by BoardViewModel), resolved for this sheet on each change.
    public var netStyle = NetStyle() { didSet { resolveNets() } }
    /// The highlighted net's objects on this sheet (every instance), and their scene objects.
    @ObservationIgnored private var netObjects: Set<SchematicNodeID> = []
    @ObservationIgnored private var netIndices: [Int] = []
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    // Editing (editor-ux H6): the library editor's state, over the sheet.
    /// The sheet the shown scene was built from, what edits and previews apply to; nil until loaded.
    public private(set) var document: Schematic?
    /// An ASCII sheet (the writer saves none).
    public private(set) var isReadOnly = true
    /// Its version (a drag's and an edit mode draft's base), and the sheet session's newest one as last heard: they differ from
    /// a commit until its scene arrives, and a drag or draft on what is shown then is refused (editor-ux I1).
    @ObservationIgnored private var version = VersionToken(0)
    @ObservationIgnored private var latest = VersionToken(0)
    /// The sheet of `latest`: a placement adds to it (an entry finds the box placed just before, whose scene may not be drawn yet).
    @ObservationIgnored private var latestSheet: Schematic?
    @ObservationIgnored private var project: ProjectSession?
    @ObservationIgnored private var textContext = SchematicProjectContext()
    /// A new tool's object floats at once where the pointer is (I6).
    public var tool: PlacementTool = .select {
        didSet { if tool != oldValue { controls.measurement.cancel(); pasted = nil; placing = .init(tool); controls.snapMarker = nil; pointer = controls.cursor.flatMap { placementPoint($0) }; controls.show(tool); cancelGesture(); draft = nil; refreshHighlight() } }
    }
    /// An object being placed holds the project's compile, as a gesture (editor-ux I1).
    public private(set) var placing = PlacementSequence(.select) { didSet { holdCompiles(gesture != nil) } }
    /// The snap grid in 1/10000 mil: the sheet's own, else the Settings default (editor-ux G6). A change (G, the grid menu)
    /// draws the visible grid at it too, so the new spacing shows; the sheet's own visible grid is read after it on load.
    public var grid: Double { didSet { if grid != oldValue { visibleGrid = grid } } }
    public var visibleGrid: Double { didSet { controls.grid = showGrid ? max(1, visibleGrid) : nil } }
    private let defaultGrid: Double
    public var editingGrid = false
    public var editingSheet = false
    /// Receives Update from Library's change list for its review (the workspace opens `LibraryUpdateReview`, whose Apply runs
    /// `applyLibraryUpdate(_:skipping:)`); nil: the plan is dropped.
    @ObservationIgnored public var reviewLibraryUpdate: (@MainActor (LibraryUpdatePlan) -> Void)?
    public var setupVersion: VersionToken { version }
    public var templateProjectFolder: URL? { project?.url.deletingLastPathComponent() }
    public var snap = true
    public var snapStore: UserDefaults { snapDefaults }
    @ObservationIgnored private var snapDefaults: UserDefaults = EditorSettings.store
    public var showGrid = true { didSet { controls.grid = showGrid ? max(1, visibleGrid) : nil } }
    public var unit: LengthUnit { didSet { controls.measurementUnit = unit } }
    public var extendSelection = false { didSet { if extendSelection != oldValue { cancelGesture() } } }
    /// Edit mode (editor-ux F2, G5): every change of a field shows on the canvas at once.
    public var draft: LibraryPrimitiveDraft? {
        didSet {
            if draft !== oldValue {
                if let oldValue { closingDraftPreview = (oldValue.id, currentDraftPreview) }
                if draft != nil { closingDraftPreview = nil }
                refreshDraftPreview()
                draft?.onEdit = { [weak self] in self?.updatePreview() }
                updatePreview()
            }
            if draft == nil { propertiesTab = "General" }
        }
    }
    @ObservationIgnored private var draftBasePreview: [PCBSceneObject] = []
    @ObservationIgnored private var closingDraftPreview: (UUID, [PCBSceneObject])?
    /// The part Properties modal's first tab (the cluster's Info, Pins, Parameters and Variants); General again once it closes.
    @ObservationIgnored public private(set) var propertiesTab = "General"
    /// G4, G5: records the edit overlay shows instead, hidden on the canvas (`controls.hidden`, the scene and net overlay
    /// renderers' hide mask: no revision, no build); kept (`settling`) until the edit's scene is drawn.
    public private(set) var hidden: Set<SchematicNodeID> = [] { didSet { if hidden != oldValue { controls.hidden = Set(hidden.map(SceneIdentity.schematic)) } } }
    @ObservationIgnored private var settling = false
    /// An edit, Undo/Redo or save is queued or running (`queue`): the first of two to end does not clear it.
    public var isMutating: Bool { queue.isBusy }
    /// File > Save a Copy As… asks a name, then (`exporting`) a folder; Grant Save Folder… asks the folder only.
    public var exportNaming = false
    public var exportName = ""
    public var exporting = false
    public var choosingFolder = false
    /// Every edit, Undo/Redo and save in arrival order (placements in click order); a close drains it (`editsApplied`).
    /// Its work holds the tab until it ran, so a closed tab's edit still applies.
    @ObservationIgnored public let queue = EditQueue()
    @ObservationIgnored private var pointer: SchematicPoint?
    /// The Wire tool's electrical snap points of the newest sheet (`latest`), built off the main actor on its first query after
    /// each version (`hotspotBuild`); no electrical snap until they are ready.
    @ObservationIgnored fileprivate var hotspots: (version: VersionToken, points: [ScenePoint])?
    @ObservationIgnored private var hotspotBuild: (version: VersionToken, task: Task<Void, Never>)?
    private static let clipboardQueue = EditorClipboard<SchematicSelection>()
    public static var clipboard: SchematicSelection? { get { clipboardQueue.content } set { clipboardQueue.content = newValue } }
    /// DF-60: the app's system pasteboard for `SchematicSelection.pasteboardType` (nil in tests and the CLI: the clipboard
    /// stays in this process). `holdsSelection` is a type check only: enablement never reads another app's data. `write` puts
    /// one item of type identifiers to bytes: Swiftium's payload and `render`'s types for other apps (B1832: the app's PDF
    /// and PNG of the copied objects, `SheetInteraction.clip`), built off the main actor.
    public struct Pasteboard {
        public var write: @MainActor ([String: Data]) -> Void
        public var read: @MainActor () -> Data?
        public var holdsSelection: @MainActor () -> Bool
        public var changeCount: @MainActor () -> Int
        public var render: @Sendable (SemanticScene) -> [String: Data]
        public init(write: @escaping @MainActor ([String: Data]) -> Void, read: @escaping @MainActor () -> Data?, holdsSelection: @escaping @MainActor () -> Bool,
                    changeCount: @escaping @MainActor () -> Int, render: @escaping @Sendable (SemanticScene) -> [String: Data] = { _ in [:] }) {
            self.write = write; self.read = read; self.holdsSelection = holdsSelection; self.changeCount = changeCount; self.render = render
        }
    }
    public static var systemPasteboard: Pasteboard?
    /// The order of the one pasteboard item's types; the app's writer declares them so. B1890: PNG before PDF. A reader taking
    /// `NSImage(pasteboard:)` gets the item's first image type, and Chromium-based apps (OnlyOffice) rasterize that image at its
    /// point size: a PDF first came out at 72 dpi. The PNG carries no DPI, so its point size is its pixel size. An app asking
    /// for PDF by type still gets the vector page.
    public static let pasteboardOrder = [SchematicSelection.pasteboardType, "public.png", "com.adobe.pdf"]
    /// The pasteboard change count this process wrote or read last: a different one means another process copied.
    private static var pasteboardSeen: Int?
    @ObservationIgnored private var pasteTask: Task<Void, Never>?
    @ObservationIgnored public var sceneCheckpoint: (@MainActor () async -> Void)?
    @ObservationIgnored public var clipboardCheckpoint: (@MainActor () async -> Void)?
    public private(set) var pasted: SchematicSelection? { didSet { holdCompiles(false); if pasted == nil { pasteSheet = nil } } }
    /// B1887: while Tab's Properties draft edits the floating paste, the copy as a sheet of its own (`SchematicSelection.editingSheet`):
    /// the draft's records are there, and Apply edits that sheet and floats the result.
    @ObservationIgnored private var pasteSheet: Schematic?
    @ObservationIgnored private var pasteBase = VersionToken(0)
    @ObservationIgnored private var pasteLabel = "Paste"
    @ObservationIgnored private var duplicateGeneration = 0
    /// A completed Cut still accepts Paste while its canvas catches up.
    @ObservationIgnored private var cutVersion: VersionToken?
    @ObservationIgnored public var duplicateCheckpoint: (@MainActor () async -> Void)?

    /// What the next object of a tool starts from, at the origin: Space, X, Y and Tab change it (Altium keeps them).
    @ObservationIgnored private var templates: [PlacementTool: SchematicNode] = [:]
    @ObservationIgnored private var templateFonts: [PlacementTool: [SchematicFont]] = [:]
    @ObservationIgnored private var imageSource: SheetImage?
    /// Space and X while placing a part: quarter turns after a mirror.
    @ObservationIgnored private var partTurns = (turns: 0, mirrored: false) { didSet { prepareSymbol() } }
    /// The net class Tab gave a directive tool's next parameter set (P V M, P V F).
    @ObservationIgnored private var placementParameters: [PlacementTool: [SchematicNode]] = [:]
    /// A drag: the version grabbed, the snapped grab point, what moves, ⌥ (moved alone) and a handle of the one selected record.
    @ObservationIgnored private var gesture: (base: VersionToken, start: SchematicPoint, ids: [SchematicNodeID], detached: Bool, handle: (index: Int, node: SchematicNode)?)?
    @ObservationIgnored private var gestureEdits: [SchematicEdit] = []
    /// Quarter turns counterclockwise Space gave the dragged records during the drag, about the grab point (Altium).
    @ObservationIgnored private var gestureTurns = 0
    /// The drag's last snapped point: a pointer step that does not change it builds no preview (editor-ux I1).
    @ObservationIgnored private var gestureEnd: SchematicPoint?
    /// The drag's graph and independent commit safety map, prepared once on movement, and the compile hold.
    @ObservationIgnored public private(set) var prepared: Task<SheetDrag, any Error>?
    @ObservationIgnored private var preparedCommit: Task<SheetDrag, any Error>?
    @ObservationIgnored private var previewContext: Task<SheetPreview, Never>?
    @ObservationIgnored private var entryOwners: [SchematicNodeID] = []
    @ObservationIgnored public private(set) var compilesHeld: (held: Bool, task: Task<Void, Never>?) = (false, nil)
    /// The edit overlay build (`show`): one at a time off the main actor, the newest request next.
    private struct PreviewInput: Sendable {
        var edits: [SchematicEdit], floating: Floating?, drag: Task<SheetDrag, any Error>?, document: Schematic, keep: Set<SchematicNodeID>
        var context: SchematicProjectContext, prepared: Task<SheetPreview, Never>?, file: String, theme: SchematicTheme
    }
    /// A nil result (the preview failed) clears the overlay.
    @ObservationIgnored private lazy var runner = PreviewRunner<PreviewInput, VersionToken, (objects: [PCBSceneObject], touched: Set<SchematicNodeID>)?>(
        current: { [weak self] in self?.version },
        work: { input in
            let drag = try? await input.drag?.value, preview = await input.prepared?.value
            let placing = input.floating.flatMap { f in try? Self.placement(f.state, f.points, typed: f.typed, shaped: f.shaped)?.edits } ?? []
            let shown = try? Self.preview(input.edits + placing, of: input.document, drag: drag, keep: input.keep, context: input.context, file: input.file, theme: input.theme, prepared: preview)
            return .some(shown)
        },
        deliver: { [weak self] shown in
            guard let self else { return }
            if let shown {
                self.hidden = shown.touched; self.controls.editOverlay = shown.objects
                if self.gesture != nil { self.controls.selection = self.gestureOverlay(shown.objects) }
            } else { self.clearPreview() }
        })
    /// Placements sent, drawn in the edit overlay until the shown sheet has them (editor-ux I1); `version`: the sheet's once
    /// applied.
    @ObservationIgnored private var placed: [(id: Int, edits: [SchematicEdit], version: VersionToken?)] = []
    @ObservationIgnored private var placements = 0
    /// The net under the pointer with ⌥ held (Altium's live highlighting).
    @ObservationIgnored private var liveNet: String?
    /// The explicit choice remains fixed while placing, even when another library tab changes.
    @ObservationIgnored private var preparedSymbol: SchematicEdit?
    @ObservationIgnored public var symbol: PlacingPart? { didSet { prepareSymbol() } }

    public init(tab: DocumentTab, scopes: SecurityScopes = .shared, defaults: UserDefaults = EditorSettings.store) {
        self.tab = tab; self.scopes = scopes
        selectionFilter = EditorSettings.selectionFilter(tab.path, store: defaults)
        snapDefaults = defaults; snap = EditorSettings.snap(.grid, schematic: true, store: defaults)
        let unit = EditorSettings.unit(defaults); self.unit = unit
        defaultGrid = GridPresets.ticks(EditorSettings.grid(unit, defaults), unit); grid = defaultGrid; visibleGrid = defaultGrid
        controls.grid = grid
        controls.accessibilityHint = "Drag objects to move. On Mac, drag empty space to select; on iPad, long-press then drag to select. Scroll or right-drag to pan on Mac; pinch to zoom."
        controls.onPick = { [weak self] point, ticksPerPixel, extend in
            let span = Perf.begin("sheet.pick"); defer { span.end() }
            guard let self, draft == nil else { return [] } // edit mode pauses the canvas (editor-ux F2)
            if tool != .select || pasted != nil { click(point); return [] }
            let extend = extend || extendSelection
            guard let scene = self.scene, let sheet = self.schematic else { return [] }
            let spot = SchematicPicker.spot(scene, sheet: sheet, at: point, tolerance: ticksPerPixel * 4, index: index(of: scene), allowing: { selectionFilter.allows(SelectionFilter.kind($0, in: sheet)) })
            // A click off the highlighted net clears it; on one of its objects the highlight stays.
            if !self.netStyle.highlighted.isEmpty, !SceneHit.hitsAny(scene, self.netIndices, hidden: [], at: point, tolerance: ticksPerPixel * 4) {
                self.controls.onClearHighlight?()
            }
            // F5: the object whose ink is under the point, or the only one, selects directly (Shift or Command toggles it in the
            // selection); a near miss on several goes to the chooser, clearing the selection unless extending it. A double-click on
            // a spot of several lists them all (`spotChoices`).
            let rows = spot.doubleClickChooser.map { self.choice($0, in: scene, extending: extend) }
            self.controls.spotChoices = rows
            guard !spot.chooser.isEmpty else { self.select(spot.direct, extending: extend); return [] }
            if !extend { self.select(nil) }
            return rows
        }
        controls.onDeselect = { [weak self] in self?.escape() }
        controls.onRightClick = { [weak self] in self?.rightClick() }
        // The context menu's Update from Library (PF5), for selected parts under an idle Select tool.
        controls.libraryUpdate = { [weak self] in
            guard let self, tool == .select, canChangeSelection, let schematic, selection.contains(where: { schematic.nodes[$0]?.record == .component }) else { return nil }
            return { [weak self] in Task { await self?.updateSelectionFromLibrary() } }
        }
        controls.onHover = { [weak self] p in self?.hover(p) }
        controls.onRectangleBegin = { [weak self] p, unit in
            let span = Perf.begin("sheet.press"); defer { span.end() }
            guard let self, tool == .select, draft == nil, pasted == nil, let scene, let schematic else { return false }
            return SchematicPicker.candidates(scene, sheet: schematic, at: p, tolerance: unit * 3, index: index(of: scene), allowing: { selectionFilter.allows(SelectionFilter.kind($0, in: schematic)) }).isEmpty
        }
        controls.onRectangle = { [weak self] bounds, enclosing, extend in self?.selectRectangle(bounds, enclosing: enclosing, extending: extend) }
        controls.onSelectAll = { [weak self] in self?.selectAll() }
        controls.onOpen = { [weak self] in guard let self else { return }; if tool == .select {
            if selection.count == 1, let id = selection.first, let file = selectionInfo?.childSheet { openChild?(id, file) }
            else { beginProperties() }
        } else { finishObject(doubleClick: true) } }
        controls.canDelete = { [weak self] in self?.canChangeSelection == true }
        controls.canCopy = { [weak self] in self?.canCopy == true }
        controls.canPaste = { [weak self] in self?.canPaste == true }
        controls.onCopy = { [weak self] in self?.enqueueCopy() }
        controls.onCut = { [weak self] in self?.enqueueCopy(cut: true) }
        controls.onPaste = { [weak self] in self?.pasteSelection() }
        controls.onDelete = { [weak self] in Task { await self?.deleteSelection() } }
        controls.onEditBegin = { [weak self] p, t, detached in self?.beginGesture(p, tolerance: t * 4, detached: detached) ?? false }
        controls.onEditChange = { [weak self] p in self?.updateGesture(p) }
        controls.onEditEnd = { [weak self] p in self?.endGesture(p) }
        controls.onEditCancel = { [weak self] in self?.cancelGesture() }
    }
    isolated deinit { following?.task.cancel() }

    /// A chooser row (editor-ux B7, F5): the object's kind icon, its live highlight on the sheet while hovered and its thumbnail.
    private func choice(_ id: SchematicNodeID, in scene: SemanticScene, extending: Bool) -> PickChoice {
        let info = self.info(id), shown = revision
        var choice = PickChoice(title: [info?.kind, info?.title].compactMap { $0 }.joined(separator: " ")) { [weak self] in
            if self?.revision == shown { self?.select(id, extending: extending) }
        }
        choice.icon = info.map { objectKindSymbol($0.kind) }
        choice.highlight = { [weak self] on in if let self { pickPreview = on && revision == shown ? id : nil } }
        if let sheet = schematic {
            choice.thumbnail = PickChoice.sheetThumbnail(scene, paper: DisplaySettings.theme.paper) {
                Set(scene.objects.lazy.map(\.identity).filter { $0.schematic.flatMap { SchematicPicker.owner(of: $0, in: sheet) } == id })
            }
        }
        return choice
    }

    /// A user selection, reported for cross-select: replaces the selection (nil clears it), or with `extending` toggles one
    /// record in it (nil keeps it).
    public func select(_ id: SchematicNodeID?, extending: Bool = false) {
        pendingPartReveal = nil
        if !extending { selection = id.map { [$0] } ?? [] }
        else if let id { if selection.contains(id) { selection.remove(id) } else { selection.insert(id) } }
        else { return }
        onSelect?()
    }

    /// Edit > Select All (⌘A, editor-ux I6): every object drawn on the sheet; what an object owns (a part's designator, a sheet
    /// symbol's entries) goes with it, and stands for it when it is all its owner draws.
    public func selectAll() {
        guard draft == nil, let scene, let sheet = schematic else { return }
        func top(_ id: SchematicNodeID) -> SchematicNodeID? {
            guard let parent = sheet.nodes[id]?.parent, sheet.nodes[parent]?.record != .sheet else { return id }
            return SchematicPicker.owner(of: parent, in: sheet).flatMap(top)
        }
        selection = Set(pickable(scene.objects.compactMap { $0.identity.schematic.flatMap { SchematicPicker.owner(of: $0, in: sheet) }.flatMap(top) }, in: sheet))
        onSelect?()
    }

    public func selectRectangle(_ bounds: SceneBounds, enclosing: Bool, extending: Bool) {
        guard draft == nil, pasted == nil, tool == .select, let scene, let schematic else { return }
        let found = Set(pickable(Array(SchematicPicker.rectangle(scene, sheet: schematic, bounds: bounds, enclosing: enclosing)), in: schematic))
        cancelGesture()
        selection = extending || extendSelection ? selection.union(found) : found
        onSelect?()
    }

    /// Selects an object's nearest drawn selectable owner and frames it, now or once this sheet's scene arrives.
    public func reveal(_ id: SchematicNodeID) {
        pendingPartReveal = nil
        pendingReveal = scene == nil ? id : nil
        // A stale row (its object deleted since the compile) selects nothing.
        guard let sheet = schematic, let scene, sheet.nodes.contains(id) else { return }
        let drawn = Set(scene.objects.compactMap { $0.identity.schematic.flatMap { SchematicPicker.owner(of: $0, in: sheet) } })
        var target = SchematicPicker.owner(of: id, in: sheet) ?? id, seen: Set<SchematicNodeID> = []
        while !drawn.contains(target), seen.insert(target).inserted,
              let parent = sheet.nodes[target]?.parent, let owner = SchematicPicker.owner(of: parent, in: sheet) { target = owner }
        select(target); controls.focus += 1
    }
    /// A BOM line can span several parts; retain the request until its sheet has a scene.
    public func reveal(parts: [SchematicNodeID]) {
        pendingReveal = nil
        pendingPartReveal = scene == nil ? parts : nil
        guard let schematic, scene != nil else { return }
        mirror(parts.filter { schematic.nodes.contains($0) })
        controls.focus += 1
    }
    @ObservationIgnored private var pendingPartReveal: [SchematicNodeID]?
    @ObservationIgnored private var pendingReveal: SchematicNodeID?

    /// Cross-select: selects these parts (a PCB component's parts on this sheet); empty clears the selection.
    public func mirror(_ parts: [SchematicNodeID]) {
        if let pendingPartReveal, Set(pendingPartReveal) != Set(parts) { self.pendingPartReveal = nil }
        selection = Set(parts)
    }

    /// The selection carried into a new version: kept while the sheet is edited (its IDs name the same records), pruned of
    /// records that are gone, cleared when the sheet was replaced wholesale (reparsed: the same slots name other records).
    public nonisolated static func reconciled(_ selection: Set<SchematicNodeID>, from old: Schematic?, to new: Schematic) -> Set<SchematicNodeID> {
        guard let old, new.nodes.isVersion(of: old.nodes) else { return [] }
        return selection.filter { SchematicPicker.owner(of: $0, in: new) == $0 }
    }

    /// The selected parts, for cross-select.
    public var selectedParts: [SchematicNodeID] {
        selection.filter { schematic?.nodes[$0]?.record == .component }.sorted { $0.slot < $1.slot }
    }

    /// Loads the scene for a variant (nil is Base) from the project session's shared document (the tab's channel copy, when
    /// it has one); the base document is never modified. A variant that cannot be applied shows Base with an issue. Called
    /// again for each publication of the project; stale or cancelled work is discarded.
    public func load(from project: ProjectSession, variant name: String?) {
        cancelLoad()
        let run = generation, path = tab.path, copy = tab.copy?.path
        isLoading = scene == nil || name != variant; variant = name; if error != saveFailure { error = nil }
        self.project = project
        task = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let built = try await project.sheetScene(at: path, variant: name, copy: copy)
                let editor = try? await project.sheetEditor(at: path)
                let state = await editor?.state()
                try Task.checkCancellation()
                await self?.sceneCheckpoint?()
                try Task.checkCancellation()
                await self?.publish(run, built, editor.flatMap { e in state.map { (e, $0) } })
            } catch is CancellationError {
            } catch {
                await self?.fail(run, error)
            }
        }
    }

    /// A project-only edit keeps the current scene until the replacement compile publishes.
    public func rebind(to project: ProjectSession) {
        cancelLoad()
        self.project = project
        isLoading = scene == nil
        if scene == nil { load(from: project, variant: variant) }
    }

    private func cancelLoad() { task?.cancel(); task = nil; generation += 1 }
    public func cancel() { cancelLoad(); duplicateGeneration += 1; cutVersion = nil }

    /// Whether the last load was cancelled (tab closed or reloaded).
    public var isCancelled: Bool { task == nil }

    /// The compiled sheet instance this tab shows: its channel copy; nil for a sheet file (every copy, or the first).
    public var instance: Int? { tab.copy.flatMap { netStyle.compiled?.instance(copy: $0.path, sheet: tab.file) } }

    /// Frames the highlighted net (now, or when the scene arrives).
    public func showProbe() {
        select(nil); controls.focus += 1
    }

    /// Like the Net Probe tile: the highlighted net in its own colours with bolder lines over the rest faded toward the theme's
    /// sheet. Overridden nets and buses get an Altium-like halo in their colour under their wires, buses, junctions and bus entries
    /// (`SheetConnectivity.coloured`), those drawn on top unchanged.
    private func resolveNets() {
        let style = netStyle, sheet = tab.file, instance = instance
        // Altium's live highlighting (⌥ over a net, Mac) adds the net under the pointer.
        netObjects = Set(style.highlighted.union([liveNet].compactMap { $0 }).flatMap { style.compiled?.objects(ofNet: $0, onSheet: sheet, instance: instance) ?? [] })
        let objects = scene?.objects ?? []
        netIndices = netObjects.isEmpty ? [] : objects.indices.filter { objects[$0].identity.schematic.map(netObjects.contains) == true }
        var top = netObjects, halos: [PCBSceneObject] = []
        if let sheetRecords = schematic, !style.colors.isEmpty || !style.groupColors.isEmpty {
            let compiled = style.compiled
            let nets = style.colors.sorted(by: { $0.key < $1.key }).map { ($0.value, compiled?.objects(ofNet: $0.key, onSheet: sheet, instance: instance) ?? []) }
            let groups = style.groupColors.sorted(by: { $0.key < $1.key }).map { ($0.value, compiled?.objects(ofGroup: $0.key, onSheet: sheet, instance: instance) ?? []) }
            for (color, all) in nets + groups {
                let ids = SheetConnectivity.coloured(all, in: sheetRecords)
                top.formUnion(ids)
                for object in objects { if let id = object.identity.schematic, ids.contains(id), let halo = Self.halo(object, color) { halos.append(halo) } }
            }
        }
        // What moves or is edited is not drawn at its old place (G4), its highlight neither: the canvas hides both by identity
        // (`controls.hidden`), so the overlay stays whole and a hide never rebuilds it.
        controls.netOverlayObjects = halos + objects.filter { $0.identity.schematic.map(top.contains) == true }
        // The tile's minimum-width rule, a little heavier on the canvas so the net stands out at reading zoom too (3 px at 2x there).
        controls.netMinimumLineWidth = 2
        let paper = DisplaySettings.theme.paper
        controls.netDim = style.highlighted.isEmpty ? nil : SIMD4(paper.red, paper.green, paper.blue, SchematicTheme.highlightDim)
        controls.netRevision += 1
        refreshHighlight()
        #if DEBUG
        debugSelect()
        #endif
    }

    /// Halo half-width beyond the object, schematic units (25 mil).
    public static let haloMargin = 250_000.0

    /// A wide band in the override colour under a wire, bus or bus entry (tracks, widened) or a junction (a pad, grown). Opaque
    /// pale colour with Darken, so the band never hides what lies under it and overlapping segments do not add up.
    public static func halo(_ object: PCBSceneObject, _ color: SceneColor) -> PCBSceneObject? {
        var band = object
        band.color = SceneColor(red: color.red * 0.5 + 0.5, green: color.green * 0.5 + 0.5, blue: color.blue * 0.5 + 0.5)
        band.blendMode = .darken
        switch object.geometry {
        case let .track(a, b, width): band.geometry = .track(start: a, end: b, width: width + 2 * haloMargin)
        case let .pad(center, size, rotation, shape, corner): band.geometry = .pad(center: center, size: .init(x: size.x + 2 * haloMargin, y: size.y + 2 * haloMargin), rotation: rotation, shape: shape, cornerRadius: corner + haloMargin)
        default: return nil
        }
        return band
    }

    private func refreshHighlight() {
        controls.highlightNet = selection.isEmpty && !netIndices.isEmpty
        controls.selection = selectionOverlay()
        controls.highlight = controls.selection.map { $0.bounds }.flatMap { b in b.isEmpty ? nil : CGPath(rect: CGRect(x: b.minX, y: b.minY, width: b.width, height: b.height), transform: nil) }
            ?? netFrame()
    }

    /// The shared candidate index; `scene` is the current scene (the callers read it from `self`).
    private func index(of scene: SemanticScene) -> SchematicPicker.Index {
        if let pickIndex { return pickIndex }
        #if DEBUG
        pickIndexBuilds += 1
        #endif
        let built = SchematicPicker.Index(scene)
        pickIndex = built
        return built
    }

    private func publish(_ run: Int, _ built: ProjectSession.SheetScene, _ editing: (SheetEditingSession, SheetEditingState)?) {
        guard run == generation else { return }
        isLoading = false
        if let (editor, state) = editing { received(state, from: editor); follow(editor) } else { (undoCount, redoCount, edited, reserved) = (0, 0, false, false) }
        let state = editing?.1
        // A kept scene (no text reads a changed project value, DF-354) still brings the project's current values for previews.
        let old = textContext
        textContext = built.context
        guard built.key != sceneKey else {
            // The previews (an `=Custom` draft) resolve against the new values: drop the pending ones and show again.
            if (old.parameters, old.projectName, old.documentPath) != (built.context.parameters, built.context.projectName, built.context.documentPath) {
                clearPreview()
                if gesture != nil { show(gestureEdits) } else { updatePreview() }
            }
            return
        }
        let schematic = built.schematic, scene = built.scene
        // Preserve a tab's grid override until the document's grid options change (including undo and redo).
        let options = schematic.drawingOrder.first.flatMap { schematic.nodes[$0]?.properties } ?? [:]
        let previous = document.flatMap { sheet in sheet.drawingOrder.first.flatMap { sheet.nodes[$0]?.properties } } ?? [:]
        let first = document?.document != schematic.document
        if state != nil {
            func spacing(_ key: String) -> Double {
                let size = (Double(options[key] ?? "") ?? .nan) * 100_000 + (Double(options[key + "_FRAC"] ?? "0") ?? .nan)
                return size.isFinite && size > 0 && size <= GridPresets.limit ? size : defaultGrid
            }
            let snapChanged = first || ["SNAPGRIDSIZE", "SNAPGRIDSIZE_FRAC"].contains(where: { options[$0] != previous[$0] })
            if snapChanged { grid = spacing("SNAPGRIDSIZE") }
            // `grid`'s didSet moved the visible grid with it (a user change): the file's own visible grid wins over that.
            if snapChanged || ["VISIBLEGRIDSIZE", "VISIBLEGRIDSIZE_FRAC"].contains(where: { options[$0] != previous[$0] }) { visibleGrid = spacing("VISIBLEGRIDSIZE") }
            if first, options["SNAPGRIDON"] == nil, let saved = snapDefaults.object(forKey: EditorSettings.snapKey(.grid, schematic: true)) as? Bool { snap = saved }
            else if first || options["SNAPGRIDON"] != previous["SNAPGRIDON"] { snap = !["F", "FALSE"].contains(options["SNAPGRIDON"]?.uppercased() ?? "") }
            if first || options["VISIBLEGRIDON"] != previous["VISIBLEGRIDON"] { showGrid = !["F", "FALSE"].contains(options["VISIBLEGRIDON"]?.uppercased() ?? "") }
        }
        controls.measurement.cancel()
        sceneKey = built.key
        selection = Self.reconciled(selection, from: self.schematic, to: schematic)
        // One snapshot: what is drawn, what edits apply to and the version they are based on (editor-ux I1).
        self.schematic = schematic; self.scene = scene; inspectionObjects = built.objects; revision += 1
        refreshDraftPreview()
        // A reopened session counts its versions from 1 again: its sheet is another document.
        if state != nil, built.version != version || document?.document != schematic.document {
            // A gesture's graph and base belong to the version it grabbed.
            if gesture != nil { cancelGesture() }
            document = schematic; version = built.version
            previewContext = Task.detached(priority: .userInitiated) { SheetPreview(schematic) }
            // The overlay built on the previous version goes with it (the canvas keeps drawing it until it draws this scene,
            // never over this one: a placement would show twice), as a preview still being built (`show`): built again on this one.
            dropPlaced()
        }
        // Project parameters can change while the shared sheet version stays the same.
        let nets = controls.netRevision
        clearPreview()
        if gesture != nil { show(gestureEdits) } else { updatePreview() }
        problems = (built.issue.map { [$0] } ?? []) + built.problems + scene.issues.map(\.message)
        // Once per publish: clearing `hidden` resolves them already (each pass scans every scene object).
        if controls.netRevision == nets { resolveNets() }
        onPublish?()
        refreshFindMask()
        if let request = findRequest { applyFindSimilar(request.ids, select: request.select, clear: request.clear, zoom: request.zoom, mask: request.mask) }
        if let id = pendingReveal { reveal(id) }
        if let parts = pendingPartReveal { reveal(parts: parts) }
        // The committed edit's scene is drawn: the preview goes, the edited objects show again (G4).
        if settling { settle() }
    }

    #if DEBUG
    @ObservationIgnored private var debugSelected = false
    /// Screenshots: -select 'part:U6' (or netlabel:, power:, port:, sheet:, wire:<net>, bus:, busentry:, harness:, harnessentry:,
    /// signalharness:, designator:, and the other records the properties modal shows (note:, textframe:, polygon:, ...), by name or child file; '*' is the first,
    /// '**' every one of that kind, I3b) preselects an object, once the compiled project names wires and maps parts; a list ('("part:U6","power:*")') selects each.
    private func debugSelect() {
        let targets = DebugSelect.targets.compactMap { t in DebugSelect.kinds[t.kind].map { (record: $0, name: t.name) } }
        guard !debugSelected, selection.isEmpty, let sheet = schematic, !targets.isEmpty,
              targets.allSatisfy({ ($0.record != .wire && $0.record != .component) || netStyle.compiled != nil }) else { return }
        debugSelected = true
        let ids = targets.flatMap { target in
            let found = sheet.nodes.ids.lazy.filter { id in
                guard sheet.nodes[id]?.record == target.record, let info = self.info(id) else { return false }
                return target.name.hasPrefix("*") || info.title == target.name || info.childSheet?.caseInsensitiveCompare(target.name) == .orderedSame
            }
            return target.name == "**" ? Array(found) : Array(found.prefix(1))
        }
        guard !ids.isEmpty else { return }
        // As a click would, so a part cross-selects its PCB component.
        selection = Set(ids); onSelect?(); controls.focus += 1
    }
    #endif

    /// The highlighted net's shapes, for Zoom to Selection (the renderer draws the net itself).
    private func netFrame() -> CGPath? {
        guard selection.isEmpty, !netIndices.isEmpty, let scene else { return nil }
        let path = CGMutablePath()
        for i in netIndices { path.addPath(SceneHit.outline(scene.objects[i].geometry)) }
        return path.isEmpty ? nil : path
    }

    /// A dashed rectangle around everything each selected owner owns (a part's body and pins, a label's text) with handles; a
    /// wire, bus or harness line banded with a handle per vertex.
    /// ponytail: with lines selected the handles are their vertices only; several boxes share the handles of their union.
    private func selectionOverlay() -> SelectionOverlay? {
        // Not at the old place of what moves or is being edited (G4).
        let selection = (pickPreview.map { selection.union([$0]) } ?? selection).subtracting(hidden)
        guard let first = selection.min(by: { $0.slot < $1.slot }), let scene, let sheet = schematic else { return nil }
        var overlay = SelectionOverlay(identity: .schematic(first), schematic: true, color: DisplaySettings.selection(DisplaySettings.theme))
        // A chooser row's hover preview shows no edit handles (they are for the selection alone).
        let geometry = SheetInteraction.selection(selection, in: sheet, scene: scene, editing: tool == .select && pickPreview == nil)
        overlay.shapes = geometry.shapes; overlay.boxes = geometry.boxes; overlay.handles = geometry.handles
        return overlay.shapes.isEmpty && overlay.boxes.isEmpty ? nil : overlay
    }

    private func fail(_ run: Int, _ failure: any Error) {
        guard run == generation else { return }
        error = String(describing: failure); isLoading = false
        interruptedSave?.offer(failure) { [weak self] in if let self, let project { load(from: project, variant: variant) } }
    }

    @ObservationIgnored private var inspectionObjects: SchematicObjects?
    /// The selection bar's model: the selected record, or several summarised ("N objects").
    public var selectionInfo: ObjectInfo? {
        guard draft == nil, let sheet = schematic else { return nil }
        if selection.count == 1 { return selection.first.flatMap(info) }
        return ObjectInfo.schematicSelection(selection, in: sheet, sheetName: tab.name, objects: inspectionObjects, unit: unit)
    }

    /// The selection bar's model, its net facts from the compiled project for this tab's sheet copy.
    private func info(_ id: SchematicNodeID) -> ObjectInfo? {
        schematic.flatMap { ObjectInfo.schematic(id, in: $0, sheetName: tab.name, compiled: netStyle.compiled, file: tab.file, instance: instance, objects: inspectionObjects, unit: unit) }
    }
}

// MARK: Editing (editor-ux H6)

extension SheetViewer: CanvasEditor {
    public var isSchematic: Bool { true }
    /// ASCII sheets stay read only (the writer refuses them).
    public var isEditable: Bool { document != nil && !isReadOnly }
    /// Altium's SchDoc Place menu; Part opens the chooser even before libraries are configured.
    public var tools: [PlacementTool] {
        [.select, .bus, .busEntry, .wire, .netLabel, .powerPort, .port, .offSheet, .sheetSymbol, .sheetEntry, .signalHarness, .harnessConnector, .harnessEntry,
         .noERC, .differentialPair, .blanket, .parameterSet, .text, .textFrame, .note, .arc, .ellipticalArc, .ellipse, .pie, .line, .rectangle, .roundRectangle,
         .polygon, .bezier, .image, .part]
    }
    public var canEdit: Bool { isEditable && !isMutating && !reserved }
    public var canSaveCopy: Bool { canEdit }
    public var canUndo: Bool { undoCount > 0 && canEdit && draft == nil }
    public var canRedo: Bool { redoCount > 0 && canEdit && draft == nil }
    public var canSave: Bool { edited && canEdit && draft == nil }
    public var canChangeSelection: Bool { !selection.isEmpty && canEdit && draft == nil && pasted == nil }
    public var canCopy: Bool { canChangeSelection && isCurrent }
    public var canPaste: Bool {
        isEditable && !reserved && draft == nil && (canEdit && (isCurrent || cutVersion == latest) || Self.clipboardQueue.operations > 0)
            && (Self.clipboard != nil || Self.clipboardQueue.operations > 0 || Self.systemPasteboard?.holdsSelection() == true)
    }
    public var canToggleEditing: Bool { draft != nil || canEdit && (pasted != nil || (tool == .select ? !selection.isEmpty : tool != .part || symbol != nil)) }
    /// Space, X and Y turn or flip a one-click object (a part, label, port...) while it floats.
    public var canTurnPlacement: Bool { (tool.floats || pasted != nil) && canEdit && draft == nil }

    /// The properties modal's preview well: the drafted records and what they own (a part's pins, graphics and parameters) as
    /// the sheet draws them, the edit overlay in place of what it redraws. The overlay alone lacks an unchanged part's children.
    public var draftPreview: [PCBSceneObject] { currentDraftPreview }
    /// nil (the dimension diagram) while it draws nothing. ponytail: a sheet's well keeps this transient fallback (its overlay
    /// is built off the main actor); the library's is decided once per draft (`LibraryViewer.draftPreview(for:)`).
    public func draftPreview(for presented: LibraryPrimitiveDraft) -> [PCBSceneObject]? {
        let objects = if draft !== presented, let closing = closingDraftPreview, closing.0 == presented.id { closing.1 } else { currentDraftPreview }
        return PropertyPreview.bounds(objects) == nil ? nil : objects
    }
    private var currentDraftPreview: [PCBSceneObject] {
        draftBasePreview.filter { $0.identity.schematic.map { !hidden.contains($0) } ?? false } + controls.editOverlay
    }
    private func refreshDraftPreview() {
        guard let draft, let sheet = schematic, let scene else { draftBasePreview = []; return }
        var ids = Set((draft.isMultiple ? draft.objects : [draft.object].compactMap { $0 }).compactMap { if case let .node(id) = $0 { id } else { nil } })
        var pending = Array(ids)
        let objects = inspectionObjects ?? SchematicObjects(sheet)
        while let id = pending.popLast() {
            for child in objects.children(of: id) where ids.insert(child).inserted { pending.append(child) }
        }
        draftBasePreview = scene.objects.filter { $0.identity.schematic.map(ids.contains) ?? false }
    }

    /// File chooser entry point; the session keeps validation and one-step undo shared with the CLI.
    @discardableResult public func replaceImage(nodeID: SchematicNodeID, from url: URL) async -> Bool {
        guard canEdit else { return false }
        let base = version
        var done = false
        // Queued whole (the image loads in it): an Undo sent meanwhile runs after the replacement.
        await queue.enqueue { [self] in
            let scoped = SecurityScopedAccess.platform.start(url)
            defer { if scoped { SecurityScopedAccess.platform.stop(url) } }
            do {
                let image = try await Task.detached { try SheetImage(contentsOf: url) }.value
                done = await commit([.replaceImage(nodeID, image)], base: base, label: "Replace image")
            } catch { self.error = String(describing: error) }
        }?.value
        return done
    }
    /// One undoable transaction of the sheet's commands on the project's shared sheet session, after the edits sent before it;
    /// the publication then reloads the tab. `base`: the version a draft or drag started from (another window's edit since
    /// refuses it); nil: the latest (a placement adds only).
    @discardableResult public func perform(_ edits: [SchematicEdit], base: VersionToken? = nil, label: String) async -> Bool {
        var done = false
        await queue.enqueue { [self] in done = await commit(edits, base: base, label: label) }?.value
        return done
    }
    /// `perform`'s transaction, from work already on `queue` (calling `perform` there would wait for itself).
    private func commit(_ edits: [SchematicEdit], base: VersionToken? = nil, label: String) async -> Bool {
        guard isEditable, let project else { return false }
        do {
            let editor = try await project.sheetEditor(at: tab.path), current = await editor.current.token
            _ = try await editor.apply(edits, base: base ?? current, label: label)
            let state = await editor.state(); received(state, from: editor)
            // An edit that changes nothing publishes no version, so no scene comes to settle a preview.
            if settling, state.version == current { settle() }
            error = nil; return true
        } catch { self.error = readableError(String(describing: error)); return false }
    }
    /// The sheet session's state: its newest version, history and unsaved edits (its sheet arrives with its scene, `publish`).
    /// States of one session may arrive out of order (a publication after a later read): an older one is ignored.
    private func received(_ state: SheetEditingState, from editor: SheetEditingSession) {
        let id = ObjectIdentifier(editor)
        guard heard.map({ $0.editor != id || state.sequence >= $0.sequence }) ?? true else { return }
        heard = (id, state.sequence)
        if latest != state.version || latestSheet?.document != state.sheet.document {
            let sheet = state.sheet
            entryOwners = sheet.drawingOrder.filter { [.sheetSymbol, .harnessConnector].contains(sheet.nodes[$0]?.record) }
        }
        if latest != state.version { cutVersion = nil }
        isReadOnly = state.isReadOnly; latest = state.version; latestSheet = state.sheet; (undoCount, redoCount, edited) = (state.undoCount, state.redoCount, state.dirty)
        reserved = state.closing || state.saving
    }
    /// Saves and close reservations publish no version: the tab hears the session's states (cross-cutting review 5).
    private func follow(_ editor: SheetEditingSession) {
        guard following?.editor != ObjectIdentifier(editor) else { return }
        following?.task.cancel()
        following = (ObjectIdentifier(editor), Task { [weak self] in
            let states = await editor.publications()
            self?.received(await editor.state(), from: editor)
            for await state in states { self?.received(state, from: editor) }
        })
    }
    /// Whether the shown scene is the sheet's newest version and the canvas finished a frame of it (nil: no canvas ever showed
    /// this tab, as in tests): a drag or a property draft starts only then, never on geometry the user does not see yet (editor-ux I1).
    public var isCurrent: Bool { version == latest && controls.drawnRevision.map { $0 >= revision } != false }

    private func prepareSymbol() { preparedSymbol = try? symbol?.prepared(quarterTurns: partTurns.turns, mirrored: partTurns.mirrored) }
    /// Place Part: the part tool keeps placing copies until Esc or a right-click (Altium).
    public func place(_ choice: PlacingPart) {
        symbol = choice; templates[.part] = nil; templateFonts[.part] = nil; partTurns = (0, false)
        if tool == .part { tool = .select }
        tool = .part; controls.keyboardRequest += 1
    }
    public func undo() async { await history(redo: false) }
    public func redo() async { await history(redo: true) }
    private func history(redo: Bool) async {
        // An open draft (also one being applied) drops the Undo: Apply's placement queues behind it, so it would undo the previous
        // transaction first and place after, with no placement reset (DF-1370).
        guard let project, draft == nil else { return }
        pasted = nil; controls.show(tool); placing = .init(tool); cancelGesture()
        // Queued, never dropped: one sent during an edit (a Cut) runs after it.
        await queue.enqueue { [self] in
            guard draft == nil, isEditable, !reserved else { return } // `canEdit` without the queue's own busy state
            do {
                let editor = try await project.sheetEditor(at: tab.path)
                if redo { _ = try await editor.redo() } else { _ = try await editor.undo() }
                received(await editor.state(), from: editor); error = nil
            } catch { self.error = String(describing: error) }
        }?.value
    }

    /// File > Save: the preserving SchDoc writer, in place (editor-ux H1); a folder the app cannot write asks for its grant.
    @discardableResult public func save(to destination: URL? = nil) async -> Bool {
        guard let project, draft == nil else { error = "Apply or Cancel the property draft before saving."; return false }
        cancelGesture()
        var saved = false
        await queue.enqueue { [self] in
            do {
                let editor = try await project.sheetEditor(at: tab.path)
                if let destination { try await editor.save(to: destination) } else { try await editor.save() }
                received(await editor.state(), from: editor); error = nil; saveFailure = nil; saved = true
            } catch {
                let failure = "Save failed: \(error). Grant the containing Save Folder and retry, or save a copy."
                self.error = failure; saveFailure = failure; interruptedSave?.offer(error)
            }
        }?.value
        return saved
    }
    /// The sheet's folder, held writable for its project (the save stages its copy there).
    public func grantSaveFolder(_ picked: URL) {
        guard let project else { return }
        guard DocumentStore.locator(picked.path) == URL(filePath: DocumentStore.locator(tab.path)).deletingLastPathComponent().path else { error = "Choose the folder containing this sheet."; return }
        if SecurityScopedAccess.platform.start(picked) { scopes.hold(picked, for: project.owner, writable: true) }
        error = nil
    }

    /// Update from Library (PF5): the change list of the selected parts (`ProjectSession.updateFromLibraryPlan`), computed after
    /// the edits sent before it, handed to `reviewLibraryUpdate`, even with no listed change (the list is lossy: the update still
    /// rebuilds the drawing). A refusal says why.
    public func updateSelectionFromLibrary() async {
        guard canChangeSelection, let project, let sheet = schematic else { return }
        let ids = selection.filter { sheet.nodes[$0]?.record == .component }.sorted { $0.slot < $1.slot }
        guard !ids.isEmpty else { return }
        await queue.enqueue { [self] in
            guard isEditable, !reserved else { return }
            do {
                let plan = try await project.updateFromLibraryPlan(sheet: tab.path, components: ids)
                error = nil; reviewLibraryUpdate?(plan)
            } catch { self.error = readableError(String(describing: error)) }
        }?.value
    }
    /// The reviewed `plan` applied, one undoable transaction per sheet (`ProjectSession.updateFromLibrary(_:skipping:as:)`; `skipping`:
    /// per component id the unchecked change ids); a sheet changed since the plan refuses it. Other open sheet tabs follow their
    /// session's publications (`follow`). Pins that moved, went or came show in the banner.
    public func applyLibraryUpdate(_ plan: LibraryUpdatePlan, skipping: [String: Set<String>] = [:]) async {
        guard let project else { return }
        await queue.enqueue { [self] in
            guard isEditable, !reserved else { return }
            do {
                _ = try await project.updateFromLibrary(plan, skipping: skipping)
                let editor = try await project.sheetEditor(at: tab.path)
                received(await editor.state(), from: editor)
                // ponytail: notes share the error banner (no info banner on the sheet canvas yet).
                error = plan.notes.isEmpty ? nil : "Updated from library: " + plan.notes.joined(separator: "; ") + ". Wires at the old pin ends stay."
            } catch { self.error = readableError(String(describing: error)) }
        }?.value
    }
    public func deleteSelection() async {
        guard canChangeSelection else { return }
        let ids = selection.sorted { $0.slot < $1.slot }
        if await perform([.delete(ids)], label: "Delete") { selection = [] }
    }
    public func clipboardApplied() async { await Self.clipboardQueue.applied(); await pasteTask?.value }
    /// Copy reads the checked visible version. Cut publishes one delete only after the whole fragment can be carried.
    public func copySelection(cut: Bool = false, duplicate: Bool = false) async {
        await enqueueCopy(cut: cut, duplicate: duplicate)?.value
    }
    @discardableResult private func enqueueCopy(cut: Bool = false, duplicate: Bool = false) -> Task<Void, Never>? {
        guard canCopy, let project else { return nil }
        let ids = selection.sorted { $0.slot < $1.slot }, base = version, run = duplicateGeneration, drawn = scene, sheet = schematic
        return Self.clipboardQueue.enqueue { [self] in
            await clipboardCheckpoint?()
            guard run == duplicateGeneration, canEdit else { return }
            do {
                let editor = try await project.sheetEditor(at: tab.path), state = await editor.state()
                if duplicate {
                    await duplicateCheckpoint?()
                    guard run == duplicateGeneration else { return }
                }
                guard state.version == base else { throw CommandError.refused(reason: "The sheet changed; wait for its canvas before copying") }
                let copied = try state.copySelection(ids)
                var trial = state.sheet; trial.nodes = trial.nodes.forked()
                _ = try copied.placing(at: copied.anchor, grid: 1).apply(to: trial)
                if cut {
                    guard await perform([.delete(ids)], base: base, label: "Cut") else { return }
                    cutVersion = latest
                    selection = []
                }
                if duplicate {
                    guard run == duplicateGeneration else { return }
                    beginPaste(copied, label: "Duplicate")
                } else { Self.clipboard = copied; await Self.publish(copied, drawn: drawn.flatMap { d in sheet.map { (ids, $0, d) } }) }
            } catch { self.error = String(describing: error) }
        }
    }
    /// Copy and Cut also put the selection on the system pasteboard, encoded off the main actor inside the clipboard queue (a
    /// Paste queued after sees it). A selection the payload cannot carry stays in this process; its drawing (`drawn`: the
    /// copied ids on the shown sheet and scene) still goes to other apps.
    private static func publish(_ copied: SchematicSelection, drawn: ([SchematicNodeID], Schematic, SemanticScene)?) async {
        guard let board = systemPasteboard else { return }
        let render = board.render
        let items = await Task.detached { () -> [String: Data] in
            var items = drawn.map { render(SheetInteraction.clip($0.0, in: $0.1, scene: $0.2)) } ?? [:]
            items[SchematicSelection.pasteboardType] = try? copied.pasteboardData()
            return items
        }.value
        if !items.isEmpty { board.write(items) }
        pasteboardSeen = board.changeCount()
    }
    /// Another process's copy on the system pasteboard (a change count this process did not write), decoded off the main actor.
    private static func pasteboardSelection() async throws -> SchematicSelection? {
        guard let board = systemPasteboard else { return nil }
        let count = board.changeCount()
        guard count != pasteboardSeen, let data = board.read() else { return nil }
        let selection = try await Task.detached(operation: { try SchematicSelection(pasteboardData: data) }).value
        clipboard = selection; pasteboardSeen = count
        return selection
    }
    public func pasteSelection() {
        guard canPaste else { return }
        if canEdit && isCurrent { error = nil }
        let run = duplicateGeneration
        var copied: SchematicSelection?
        let capture = Self.clipboardQueue.enqueue { [self] in
            do { copied = try await Self.pasteboardSelection() ?? Self.clipboard }
            catch { self.error = "The copied records cannot be pasted: " + String(describing: error) }
        }
        let previous = pasteTask
        pasteTask = Task { [self] in
            await capture.value
            await previous?.value
            // Cut publishes before its replacement canvas arrives; reloads keep this request, Esc and close cancel it.
            let deadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < deadline && run == duplicateGeneration && isEditable && !reserved && draft == nil && !isCancelled && error == nil && (!canEdit || !isCurrent) {
                try? await Task.sleep(for: .milliseconds(10))
            }
            guard run == duplicateGeneration, !isCancelled, isEditable, !reserved, draft == nil, error == nil else { return }
            guard canEdit, isCurrent else { error = "Paste timed out waiting for the current sheet canvas. Try Paste again once it is drawn."; return }
            guard let copied else { return }
            beginPaste(copied, label: "Paste")
        }
    }
    private func beginPaste(_ copied: SchematicSelection, label: String) {
        tool = .select; cancelGesture(); selection = []
        pasteBase = version; pasteLabel = label; pointer = controls.cursor.flatMap { snapped($0) }
        pasted = copied; controls.show(.part); updatePreview()
    }

    /// Space: a quarter turn counterclockwise about the selection's middle, on the grid.
    public func arrangeSelection(_ mode: SelectionArrangement) async {
        controls.measurement.cancel()
        guard canChangeSelection, isCurrent, let document else { return }
        do {
            let edits = try SheetInteraction.arrange(Array(selection), in: document, mode: mode, grid: grid, context: textContext, sourceName: tab.file)
            if !edits.isEmpty {
                let base = version
                await perform(edits, base: base, label: mode.title)
            }
        } catch { self.error = String(describing: error) }
    }
    /// During a drag (Altium), the dragged records turn about the grab point and the drag goes on; a handle drag ignores it.
    public func rotateSelection() async {
        if let g = gesture {
            guard g.handle == nil else { return }
            let end = gestureEnd ?? g.start
            gestureTurns += 1; gestureEnd = end; dragged(to: end); return
        }
        guard canChangeSelection, let b = controls.selection?.bounds, !b.isEmpty, let pivot = snapped(b.center, grid: true) else { return }
        let ids = selection.sorted { $0.slot < $1.slot }
        await perform([.rotate(ids, quarterTurns: 1, pivot: pivot)], label: "Rotate")
    }

    // Edit mode (F2, G5)

    /// What property values depend on: the unit and the sheet's font table.
    private var propertyContext: LibraryPropertyContext {
        propertyContext(selection.first)
    }
    private func propertyContext(_ id: SchematicNodeID?) -> LibraryPropertyContext {
        LibraryProperties.sheetContext(document, selected: id, info: id.flatMap(info), context: LibraryPrimitiveDraft.context(unit))
    }

    private var placementContext: LibraryPropertyContext {
        var context = propertyContext
        context.fonts = templateFonts[tool] ?? context.fonts
        return context
    }
    public func toggleEditing() {
        if draft != nil { Task { await applyDraft() }; return }
        guard canEdit else { return }
        cancelGesture()
        // B1887 (Altium): Tab while a paste floats edits the floating copy: one top record its own page, several the multi-object
        // page; Apply floats the edited copy on, Cancel the copy as it was.
        if let copied = pasted {
            do {
                let (sheet, roots) = try copied.editingSheet()
                let context: (SchematicNodeID?) -> LibraryPropertyContext = { [unit] in LibraryProperties.sheetContext(sheet, selected: $0, info: nil, context: LibraryPrimitiveDraft.context(unit)) }
                pasteSheet = sheet
                draft = try propertiesDraft(roots, in: sheet, context: context)
            } catch { self.error = String(describing: error) }
            return
        }
        if tool == .select {
            guard isCurrent, !selection.isEmpty, let sheet = document else { return }
            do { draft = try propertiesDraft(selection.sorted { $0.slot < $1.slot }, in: sheet) { self.propertyContext($0) } }
            catch { self.error = String(describing: error) }
            return
        }
        // The object being placed, at the pointer (nothing clicked yet: a default one there or at the origin); what the clicks
        // set stays read-only. A part's is its designator, in the symbol's fonts (the symbol brings the rest).
        do {
            let points = try draftPoints(pointer)
            if tool == .part {
                guard let s = symbol, let designator = try placement(.part, points)?.node else { return }
                draft = .init(base: version, item: nil, object: nil, value: .node(designator), unit: unit, context: LibraryPrimitiveDraft.context(unit, fonts: templateFonts[.part] ?? s.item.fonts),
                              fixed: LibraryPrimitiveDraft.clicked.union(["Orientation", "Justification", "Mirrored"]))
            } else {
                let node = try Self.root(state(tool), points)
                let parameters = (placementParameters[tool] ?? []).map { parameter in
                    var p = parameter; p.location = .init(x: p.location.x + node.location.x, y: p.location.y + node.location.y); return p
                }
                let object = LibraryObject(.node(node), parameters: parameters)
                // A port's width follows the pointer once its end is anchored.
                draft = .init(base: version, item: nil, object: nil, value: object.primitive, parameters: object.parameters, unit: unit, context: placementContext,
                              fixed: LibraryPrimitiveDraft.clicked.union(tool == .port && placing.inProgress ? ["Width"] : []))
            }
        } catch { self.error = String(describing: error) }
    }
    /// The Properties draft of `ids` of `sheet` (sorted): several share the multi-object page, one its own with what it owns.
    private func propertiesDraft(_ ids: [SchematicNodeID], in sheet: Schematic, context: (SchematicNodeID?) -> LibraryPropertyContext) throws -> LibraryPrimitiveDraft? {
        if ids.count > 1 {
            return .init(base: version, item: nil, objects: ids.map(LibraryObjectID.node), values: try ids.map { try SheetInteraction.propertyObject($0, in: sheet) }, sheet: sheet, unit: unit,
                         context: context(selection.first ?? ids[0]), contexts: ids.map { context($0) })
        }
        guard let id = ids.first, let node = sheet.nodes[id] else { return nil }
        return .init(base: version, item: nil, object: .node(id), value: .node(node), parameters: LibraryProperties.ownedParameters(id, in: sheet).compactMap { sheet.nodes[$0] },
                     children: LibraryProperties.children(id, in: sheet), unit: unit, context: context(id))
    }
    /// Owned parameters travel with every supported owner through its property draft.
    private func owned(_ id: SchematicNodeID) -> [SchematicNodeID] {
        guard let sheet = document else { return [] }
        return LibraryProperties.ownedParameters(id, in: sheet)
    }
    public func beginProperties() { if tool == .select, draft == nil { toggleEditing() } }
    public func beginProperties(tab: String) {
        guard tool == .select, draft == nil else { return }
        propertiesTab = tab; toggleEditing()
        if draft == nil { propertiesTab = "General" }
    }
    /// Done, Return or Tab: a selected record's edits as one transaction; while placing, the values become the
    /// tool's template and placement resumes. The canvas then takes the keyboard.
    public func applyDraft() async {
        guard let draft else { return }
        // Queued whole, behind a running edit: an Undo sent during the Apply runs after it, once the draft is gone;
        // a second Return finds the draft already applied.
        await queue.enqueue { [self] in if self.draft === draft { await apply(draft) } }?.value
    }
    private func apply(_ draft: LibraryPrimitiveDraft) async {
        do {
            if let copied = pasted, let sheet = pasteSheet {
                pasted = try editedPaste(draft, copied, in: sheet); pasteSheet = nil
                self.draft = nil; controls.keyboardRequest += 1; updatePreview()
                return
            }
            if case let .node(id)? = draft.object {
                let edits = try draftEdits(draft, id), index = document?.drawingOrder.firstIndex(of: id)
                if !edits.isEmpty {
                    settling = true
                    guard await commit(edits, base: draft.base, label: "Edit properties") else { settle(); draft.error = error; error = nil; return }
                }
                // QM-U3: a converted record keeps its drawing-order index under a new ID.
                if draft.converts, let index, let order = latestSheet?.drawingOrder, order.indices.contains(index) { selection = [order[index]] }
            } else if tool != .select {
                let committed = try draft.committed()
                guard case let .node(node) = committed.object.primitive else { return }
                templateFonts[tool] = committed.fonts
                templates[tool] = try SheetPlacement.rememberedTemplate(node, tool: tool)
                if draft.supportsParameters { placementParameters[tool] = try SheetPlacement.rememberedParameters(draft.parameters(), relativeTo: node.location) }
                // D6: a typed radius, angle or vertex is placed as typed now; the next object starts from the clicks.
                if LibraryPrimitiveDraft.typesShape(draft), let placed = try Self.placement(state(tool), draftPoints(pointer), typed: node, shaped: true) {
                    placing = .init(tool); place(placed.edits, label: "Place " + tool.rawValue)
                }
            }
            self.draft = nil; controls.keyboardRequest += 1
        } catch { draft.error = String(describing: error) }
    }
    /// A selected record's draft as one transaction's edits: the record, and a directive's parameters (the changed ones, a new
    /// net class); its preview shows the same.
    private func draftEdits(_ draft: LibraryPrimitiveDraft, _ id: SchematicNodeID, in pasteSheet: Schematic? = nil) throws -> [SchematicEdit] {
        if draft.isMultiple { return try draft.sheetCommands() }
        guard let sheet = pasteSheet ?? document else { throw CommandError.invalidArgument("Missing sheet") }
        var (value, fonts) = try draft.committed()
        // QM-U3: a kind change converts the record (graphics own no parameters).
        if draft.converts, case let .node(node) = value.primitive {
            return (try draft.moved().map { [.replace(id, $0, fonts: fonts)] } ?? []) + [.convert(id, node, fonts: fonts)]
        }
        value.parameters = try draft.parameters()
        return try SheetInteraction.propertyEdits(value, original: draft.original, id: id, in: sheet, fonts: fonts,
                                                   parameterIndices: draft.supportsParameters ? draft.parameterIndices : nil)
    }
    /// B1887: the floating copy with the draft's edits, applied to the copy's own sheet (`pasteSheet`), anchor kept.
    private func editedPaste(_ draft: LibraryPrimitiveDraft, _ copied: SchematicSelection, in sheet: Schematic) throws -> SchematicSelection {
        guard case let .node(id)? = draft.object else { return copied }
        let edited = try draftEdits(draft, id, in: sheet).reduce(sheet) { try $1.apply(to: $0) }
        return try SchematicSelection(editing: edited, anchor: copied.anchor)
    }
    public func cancelEditing() { draft = nil; pasteSheet = nil; controls.keyboardRequest += 1 }
    // Moving (G3, G4) and handles (D6)

    /// A press with the Select tool: a handle of the one selected record (within `handleReach`), else the object under it
    /// (selected first) and the selection with it. A part, port or wire drags its wires along (Altium's drag); `detached` (⌥)
    /// moves only what is grabbed. A bus entry's ends reshape it with ⌥ only: without, it drags whole (along its bus, I3).
    public func beginGesture(_ p: ScenePoint, tolerance: Double, detached: Bool = false) -> Bool {
        let span = Perf.begin("sheet.press"); defer { span.end() }
        guard tool == .select, pasted == nil, canEdit, isCurrent, draft == nil, !extendSelection, let scene, let sheet = document, let point = snapped(p) else { return false }
        if selection.count == 1, let id = selection.first, selectionFilter.allows(SelectionFilter.kind(id, in: sheet)), let node = sheet.nodes[id], detached || node.record != .busEntry {
            if let hit = LibraryHandles.hit(.node(node),at:p,reach:tolerance/4*CanvasControls.handleReach) {
                begin((version, point, [id], detached, (hit.index, node))); return true
            }
        }
        let found = SchematicPicker.candidates(scene, sheet: sheet, at: p, tolerance: tolerance, index: index(of: scene), allowing: { selectionFilter.allows(SelectionFilter.kind($0, in: sheet)) })
        guard let hit = found.first(where: selection.contains) ?? found.first else { return false }
        if !selection.contains(hit) { select(hit) }
        begin((version, point, selection.sorted { $0.slot < $1.slot }, detached, nil)); return true
    }
    /// A press records only the grab; the first movement prepares one graph and holds compilation until the gesture ends.
    private func begin(_ g: (base: VersionToken, start: SchematicPoint, ids: [SchematicNodeID], detached: Bool, handle: (index: Int, node: SchematicNode)?)) {
        gesture = g; gestureEnd = nil; gestureTurns = 0
        prepared = nil; preparedCommit = nil
    }
    public func updateGesture(_ p: ScenePoint) {
        guard gesture != nil else { return }
        guard let end = snapped(p) else { cancelGesture(); return }
        guard end != gestureEnd else { return }
        gestureEnd = end; dragged(to: end)
    }
    /// The drag's edits to `end`, then Space's turns about it (the grab point moved): the drag keeps the wires on the pins as it
    /// moves them, the turn then leaves them as the idle Space rotate does (one transaction at release).
    /// ponytail: wires do not rubber-band to turned pins (`SheetDrag` moves by one offset); a turn-aware engine if Altium's is wanted.
    private func dragged(to end: SchematicPoint) {
        guard let g = gesture else { return }
        do {
            gestureEdits = try SheetInteraction.drag(g.ids, from: g.start, to: end, detached: g.detached, handle: g.handle, in: document)
            if g.handle == nil, gestureTurns % 4 != 0 { gestureEdits.append(.rotate(g.ids, quarterTurns: gestureTurns % 4, pivot: end)) }
        } catch { self.error = String(describing: error); cancelGesture(); return }
        if !gestureEdits.isEmpty, prepared == nil, let sheet = document {
            let vertex = g.handle.flatMap { h in [.wire, .bus, .signalHarness].contains(h.node.record) ? h.index : nil }
            if !g.detached, g.handle == nil || vertex != nil {
                // The first drag step's records (lone entries drag after it by their own slides, `SheetInteraction.drag`).
                let ids = if case let .drag(first, _, _)? = gestureEdits.first { first } else { g.ids }
                let graph = Task.detached(priority: .userInitiated) { try SheetDrag(sheet, ids, vertex: vertex) }
                prepared = graph
                // The exact electrical safety map is commit work, built beside the graph; previews need only the graph.
                let map = Task.detached(priority: .userInitiated) { SheetDrag.commitMap(sheet) }
                preparedCommit = Task.detached(priority: .userInitiated) { try await graph.value.preparingCommit(await map.value) }
            }
            holdCompiles(true)
        }
        show(gestureEdits)
    }
    public func endGesture(_ p: ScenePoint) {
        guard let g = gesture else { return }; updateGesture(p)
        let edits = gestureEdits, prepared = self.preparedCommit, label = g.handle == nil ? (g.detached ? "Move" : "Drag") : "Edit"
        gesture = nil; gestureEdits = []; self.prepared = nil; preparedCommit = nil; holdCompiles(false)
        guard !edits.isEmpty else { cancelGesture(); return }
        // The preview stays, the originals hidden, until the moved objects' scene is drawn (G4).
        settling = true
        queue.enqueue {
            var commands = edits
            if let prepared {
                do {
                    let drag = try await prepared.value
                    commands = SheetInteraction.prepared(edits, drag: drag)
                } catch { self.error = String(describing: error); self.settle(); return }
            }
            if await !self.commit(commands, base: g.base, label: label) { self.settle() }
        }
    }
    public func cancelGesture() {
        let moving = gesture != nil
        gesture = nil; gestureEdits = []; prepared = nil; preparedCommit = nil; holdCompiles(false); updatePreview()
        if moving { refreshHighlight() }
    }
    /// The selection over a drag's preview: boxes and line bands where the preview draws them, handles moved with the drag (a
    /// handle drag: the edited record's handles as edited).
    private func gestureOverlay(_ objects: [PCBSceneObject]) -> SelectionOverlay? {
        guard let g = gesture, let end = gestureEnd, let first = selection.min(by: { $0.slot < $1.slot }), let sheet = schematic else { return controls.selection }
        var overlay = SelectionOverlay(identity: .schematic(first), schematic: true, color: DisplaySettings.selection(DisplaySettings.theme))
        let geometry = SheetInteraction.selection(selection, in: sheet, objects: objects, editing: true)
        overlay.shapes = geometry.shapes; overlay.boxes = geometry.boxes
        if let h = g.handle {
            overlay.handles = LibraryHandles.moved(.node(h.node), handle: h.index, to: end).map(LibraryHandles.points) ?? geometry.handles
        } else {
            // Moved, then turned about the moved grab point as Space turned them (`SchematicTransform.rotate`).
            let dx = Double(end.x - g.start.x), dy = Double(end.y - g.start.y), px = Double(end.x), py = Double(end.y)
            overlay.handles = geometry.handles?.map { h in
                var (x, y) = (h.x + dx - px, h.y + dy - py)
                for _ in 0..<(gestureTurns % 4) { (x, y) = (-y, x) }
                return ScenePoint(x: px + x, y: py + y)
            }
        }
        return overlay.shapes.isEmpty && overlay.boxes.isEmpty ? controls.selection : overlay
    }
    private func settle() { settling = false; updatePreview(); refreshHighlight() }
    /// The project's compile held during a gesture or while an object is being placed, the holds and releases sent in order
    /// (editor-ux I1).
    private func holdCompiles(_ gesture: Bool) {
        let held = gesture || placing.inProgress || pasted != nil
        guard held != compilesHeld.held, let project else { return }
        let previous = compilesHeld.task
        compilesHeld = (held, Task { await previous?.value; await project.holdCompiles(held) })
    }

    /// `edits` on the canvas: what they add or change drawn at its new place, what they change or remove hidden. Built off the
    /// main actor (editor-ux I1), with the object being placed (`floating`): one at a time, the newest request next; each result
    /// is drawn, so a pointer that never rests still sees the preview follow it. A result is dropped after a clear, and when the
    /// sheet it was built on is no longer the shown one (a placement would show twice once its scene arrives).
    private func show(_ edits: [SchematicEdit], floating: Floating? = nil) {
        let gesture = gesture != nil, drag = gesture ? prepared : nil
        // The state is read when the build starts: what the gesture hid so far stays hidden (the results before this one are in).
        runner.want { [weak self] in
            guard let self, let document = self.document else { return nil }
            return (PreviewInput(edits: edits, floating: floating, drag: drag, document: document, keep: gesture ? self.hidden : [], context: self.textContext,
                                 prepared: self.previewContext, file: self.tab.file, theme: DisplaySettings.theme), self.version)
        }
    }
    /// No edit overlay; a preview still being built is dropped.
    private func clearPreview() {
        runner.cancel()
        hidden = []; if !controls.editOverlay.isEmpty { controls.editOverlay = [] }
    }
    /// Waits for the preview being built (tests, screenshots).
    public func previewed() async { await runner.idle() }
    /// The records `edits` add or change, as the sheet draws them (its drawing order cut to them), and the records they change
    /// or remove; `drag`: a drag's graph prepared at grab, which moves it (`SheetDrag`); `keep`: records the gesture hid so
    /// far, still drawn here (so the scene without them is built once per gesture, not per step).
    public nonisolated static func preview(_ edits: [SchematicEdit], of document: Schematic, drag: SheetDrag?, keep: Set<SchematicNodeID>, context: SchematicProjectContext = .init(), file: String,
                                    theme: SchematicTheme, prepared: SheetPreview? = nil) throws -> (objects: [PCBSceneObject], touched: Set<SchematicNodeID>) {
        try (prepared ?? SheetPreview(document)).build(edits, drag: drag, keep: keep, context: context, sourceName: file, theme: theme)
    }

    // Placement (D1)

    /// A click while placing: the object's next point; it is added once it has its points.
    public func click(_ p: ScenePoint) {
        if let copied = pasted {
            guard canEdit, isCurrent, draft == nil, let point = snapped(p) else { return }
            do {
                let edit = try copied.placing(at: point, grid: snap ? max(1, grid) : 1), base = pasteBase, label = pasteLabel
                pasted = nil; controls.show(tool); pointer = point
                place([edit], base: base, label: label); updatePreview()
            } catch { self.error = String(describing: error) }
            return
        }
        // Taken while the last object is still being added (`queue`).
        guard tool != .select, isEditable, draft == nil else { return }
        let hit = electricalSnap(p)
        guard let point = hit ?? snapped(p) else { return }
        pointer = point
        if let points = placing.click(point) { place(points) }
        // Altium: a wire click on an electrical point other than its start ends the wire there, and the tool stops.
        else if hit != nil, tool == .wire, placing.points.count >= 2, point != placing.points.first, let points = placing.end(clicked: .now) {
            place(points); tool = .select
        }
        updatePreview()
    }
    /// The electrical point (pin, label, port, sheet entry, wire vertex, junction) within `snapReach` screen points of `p` while
    /// the Wire tool is on, shown by `controls.snapMarker`; else nil, the marker cleared. It wins over the grid.
    /// ponytail: vertices only, not a point along a wire segment (Altium's T); add it when a mid-segment end is wanted.
    private func electricalSnap(_ p: ScenePoint) -> SchematicPoint? {
        guard tool == .wire, pasted == nil, let sheet = latestSheet ?? document else { controls.snapMarker = nil; return nil }
        let version = latest
        if hotspots?.version != version, hotspotBuild?.version != version {
            hotspotBuild?.task.cancel()
            hotspotBuild = (version, Task { [weak self] in
                let points = await Task.detached(priority: .userInitiated) {
                    SheetConnectivity(sheet).hotspots.map { ScenePoint(x: Double($0.x), y: Double($0.y)) }
                }.value
                guard let self, !Task.isCancelled, self.latest == version else { return }
                self.hotspots = (version, points)
            })
        }
        let ready = hotspots?.version == version ? hotspots?.points ?? [] : []
        let target = ObjectSnap.nearest(ready, to: p, ticksPerPoint: controls.ticksPerPoint, reach: Self.snapReach)
        if controls.snapMarker != target { controls.snapMarker = target }
        return target.flatMap { snapped($0, grid: false) }
    }
    /// The electrical snap's reach in screen points (the board's, `BoardEditController.snapReach`).
    static let snapReach = 8.0
    private func placementPoint(_ p: ScenePoint) -> SchematicPoint? { electricalSnap(p) ?? snapped(p) }
    public func finishObject(doubleClick: Bool = false) {
        guard draft == nil else { return }
        if let points = placing.end(clicked: doubleClick ? .now : nil) { place(points) }
        updatePreview()
    }
    /// Esc (F14): edit mode cancels its edits; a complete Bezier finishes; else the object in progress goes.
    /// The tool and selection go too.
    public func escape() {
        findRequest = nil; findMask = nil; controls.searchOverlayObjects = nil; controls.netRevision += 1
        duplicateGeneration += 1; cutVersion = nil
        if draft != nil { cancelEditing(); return }
        if tool == .bezier { finishObject() }
        pasted = nil; controls.show(.select); cancelGesture(); tool = .select; select(nil)
    }
    public func rightClick() {
        if pasted != nil { escape(); return }
        guard tool != .select, draft == nil else { return }
        if placing.inProgress { finishObject() } else { tool = .select }
    }
    public func turnPlacement(quarterTurns: Int = 0, flip: Bool = false) {
        guard canTurnPlacement else { return }
        // A floating paste turns about its anchor (B1818); a refused turn (a sheet symbol) shows its reason and it floats on.
        if let copied = pasted {
            do { pasted = try copied.turned(quarterTurns: quarterTurns, flip: flip) } catch { self.error = if case let .refused(reason) = error { reason } else { String(describing: error) } }
        } else if tool == .part {
            partTurns = SheetPlacement.partTurns(partTurns.turns, mirrored: partTurns.mirrored, quarterTurns: quarterTurns, flip: flip)
        } else {
            if let node = try? SheetPlacement.transformedTemplate(template(tool), quarterTurns: quarterTurns, flip: flip) { templates[tool] = node }
        }
        updatePreview()
    }
    /// The net hover's reach: 4 view points (the click's), never under 5 mil.
    nonisolated static func hoverReach(ticksPerPoint: Double) -> Double { max(50_000, ticksPerPoint * 4) }
    /// The pointer moved (or ⌥ changed, I6): the object being placed follows it; with the Select tool and ⌥ held (Mac), its net is
    /// highlighted, cleared once ⌥ is released or a tool is taken.
    private func hover(_ p: ScenePoint?) {
        var net: String?
        if tool == .select, let p, optionHeld(), let scene, let compiled = netStyle.compiled {
            net = SchematicPicker.net(scene, at: p, tolerance: Self.hoverReach(ticksPerPoint: controls.hoverTicksPerPoint)) { compiled.netKey(at: $0, sheet: tab.file, instance: instance) }
        }
        if net != liveNet { liveNet = net; resolveNets() }
        guard tool != .select || pasted != nil else { return }
        if p == nil { controls.snapMarker = nil }
        let point = p.flatMap { placementPoint($0) }
        guard point != pointer else { return }
        pointer = point
        if let ended = placing.ended, ended.point != point { placing.ended = nil }
        updatePreview()
    }
    /// The edit overlay: in edit mode the record as edited so far in place of the original (G5); while placing, the object as
    /// it would be added with the pointer as its next point, with the edit mode's values so far.
    private func updatePreview() {
        controls.placementBox = placing.box(tool, pointer: pointer, paused: draft != nil)
        guard gesture == nil, !settling else { return }
        if let pasted {
            // Tab's draft shows on the floating copy as it is edited (a value that does not parse yet keeps the copy as it was).
            let shown = draft.flatMap { draft in pasteSheet.flatMap { try? editedPaste(draft, pasted, in: $0) } } ?? pasted
            if let edit = try? shown.placing(at: pointer ?? .init(), grid: snap ? max(1, grid) : 1) { show([edit]) }
            return
        }
        // A value that does not parse yet keeps the last preview.
        if let draft, case let .node(id)? = draft.object {
            if let edits = try? draftEdits(draft, id) {
                if edits.isEmpty { clearPreview() } else { show(edits) }
            }
            return
        }
        // Placements sent stay drawn until their scene is shown (editor-ux I1), with the object being placed. A placement that
        // merges with or splits existing wires hides their old shapes too.
        let edits = placed.flatMap { $0.edits }
        let object: Floating?
        do { object = tool == .select ? nil : try floating() } catch { return }
        guard !edits.isEmpty || object != nil else { clearPreview(); return }
        show(edits, floating: object)
    }
    /// The object being placed with the pointer as its next point: what its edits are made from (`placement`, off the main actor).
    private func floating() throws -> Floating? {
        var points = placing.points
        if let pointer, placing.inProgress || tool.floats { points.append(pointer) }
        let value = try draft?.value()
        let typed: SchematicNode? = if case let .node(n)? = value { n } else { nil }
        // Edit mode: the points its draft was made from (a click with the pointer still on it is not two; nothing clicked,
        // as on touch, the default object).
        if typed != nil || tool == .bezier { points = try draftPoints(pointer) }
        guard !points.isEmpty else { return nil }
        return (state(tool), points, typed, draft.map(LibraryPrimitiveDraft.typesShape) ?? false)
    }
    public typealias Floating = (state: ToolState, points: [SchematicPoint], typed: SchematicNode?, shaped: Bool)
    /// Adds a finished object as one transaction, after those still being added; a net label's next one counts on (Altium's
    /// auto-increment).
    private func place(_ points: [SchematicPoint]) {
        do {
            guard let (node, edits) = try placement(tool, tool == .bezier ? PlacementSequence.smoothBezier(points) : points), !edits.isEmpty else { return }
            if tool == .netLabel, let node, case let .text(text) = node.content {
                var next = template(tool); next.content = .text(text); templates[tool] = SheetPlacement.nextTemplate(next, tool: tool)
            }
            // A multi-part symbol places its next part on each click, Part A after the last (Altium). A part's designator typed with
            // Tab counts on too (R1, R2...; `U?` stays), a multi-part one only when the part wraps back to A (U1A, U1B, U2A).
            if tool == .part, let s = symbol {
                if s.partCount > 1 { symbol = s.next }
                if s.part >= s.partCount, let next = templates[.part] { templates[.part] = SheetPlacement.nextTemplate(next, tool: tool) }
            }
            place(edits, label: "Place " + tool.rawValue)
        } catch { self.error = String(describing: error) }
    }
    private func place(_ edits: [SchematicEdit], base: VersionToken? = nil, label: String) {
        let n = placements
        placements += 1; placed.append((n, edits, nil))
        queue.enqueue {
            let done = await self.commit(edits, base: base, label: label)
            if let i = self.placed.firstIndex(where: { $0.id == n }) { if done { self.placed[i].version = self.latest } else { self.placed.remove(at: i) } }
            self.dropPlaced(); self.updatePreview()
        }
    }
    /// Drops the applied placements the shown sheet has: all once it is the newest (a reopened session counts again); true
    /// when any went.
    @discardableResult private func dropPlaced() -> Bool {
        let count = placed.count
        placed.removeAll { p in p.version.map { $0.rawValue <= version.rawValue || version == latest } == true }
        return placed.count != count
    }

    public func prepareImage(_ source: SheetImage, embedded: Bool, keepAspect: Bool) {
        guard canEdit else { return }
        imageSource = source; templates[.image] = source.template(embedded: embedded, keepAspect: keepAspect, uniqueName: true)
        tool = .image; controls.keyboardRequest += 1
    }
    private func template(_ tool: PlacementTool) -> SchematicNode { SheetPlacement.template(tool, remembered: templates[tool]) }
    private nonisolated static func root(_ state: ToolState, _ points: [SchematicPoint], typed: SchematicNode? = nil) throws -> SchematicNode {
        try SheetPlacement.root(state, points, typed: typed)
    }
    private nonisolated static func placement(_ state: ToolState, _ points: [SchematicPoint], typed: SchematicNode? = nil) throws -> (node: SchematicNode?, edits: [SchematicEdit])? {
        try SheetPlacement.placement(state, points, typed: typed)
    }
    /// `shaped` (editor-ux D6): the typed record's radius, angles and vertices stand, not the ones `points` give (the placed
    /// fragment's root is the typed record).
    private nonisolated static func placement(_ state: ToolState, _ points: [SchematicPoint], typed: SchematicNode?, shaped: Bool) throws -> (node: SchematicNode?, edits: [SchematicEdit])? {
        let placed = try placement(state, points, typed: typed)
        guard shaped, var typed, let placed, placed.edits.count == 1, case .insert(var fragment, let fonts) = placed.edits[0], let root = fragment.drawingOrder.first else { return placed }
        typed.parent = nil
        try fragment.nodes.update(root, to: typed)
        return (typed, [.insert(fragment, fonts: fonts)])
    }
    private func placement(_ tool: PlacementTool, _ points: [SchematicPoint], typed: SchematicNode? = nil) throws -> (node: SchematicNode?, edits: [SchematicEdit])? {
        try Self.placement(state(tool), points, typed: typed)
    }
    public typealias ToolState = SheetPlacement.State
    private func state(_ tool: PlacementTool) -> ToolState {
        var parameters = placementParameters[tool] ?? []
        if let draft, draft.object == nil, draft.supportsParameters,
           case let .node(owner)? = try? draft.value(), let edited = try? draft.parameters() {
            if let remembered = try? SheetPlacement.rememberedParameters(edited, relativeTo: owner.location) { parameters = remembered }
        }
        return .init(tool: tool, template: template(tool), sheet: latestSheet ?? document, grid: grid, parameters: parameters, fonts: (try? draft?.committed().fonts) ?? templateFonts[tool] ?? [], entryOwners: entryOwners,
              symbol: tool == .part ? preparedSymbol : nil, designator: templates[.part], image: imageSource)
    }
    public nonisolated static func orthogonal(_ points: [SchematicPoint]) -> [SchematicPoint] { SheetPlacement.orthogonal(points) }
    public func waitUntilLoaded() async {
        while let task {
            let run = generation; await task.value
            if generation == run { return }
        }
    }
    /// Waits until every edit sent has been applied, including those sent meanwhile (a close, tests).
    public func editsApplied() async { await queue.drain() }

    #if DEBUG
    /// Screenshots (`-placeScript` on a sheet tab, after `-select`): `tool <Tool raw value>`, `click`/`hover x,y` (mil), `end`,
    /// `esc`, `zoom <factor>` (about the view centre, I6), `tab` (edit mode, or apply), `set <property>=<text>` (an edit mode field), `drag dx,dy` (grabs the selection at a part's
    /// pin end or the record's location and holds it moved, G4), `release`, `wait` (until the last edit's scene is drawn).
    public func debugPlace(_ script: String) async {
        var held: ScenePoint?
        for step in script.split(separator: ";") {
            let words = step.split(separator: " ", maxSplits: 1).map(String.init)
            let xy = words.count > 1 ? words[1].split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) } : []
            let p = xy.count == 2 ? ScenePoint(x: xy[0] * 10_000, y: xy[1] * 10_000) : nil
            switch (words.first ?? "", p) {
            case ("tool", _) where words.count > 1: tool = PlacementTool(rawValue: words[1]) ?? tool
            case let ("click", p?): click(p); await editsApplied()
            case let ("hover", p?): controls.cursor = p; hover(p)
            case ("end", _): finishObject(); await editsApplied()
            case ("esc", _): escape()
            case ("zoom", _) where words.count > 1: controls.zoom *= Double(words[1]) ?? 1
            case ("tab", _): if draft != nil { await applyDraft() } else { toggleEditing() }
            case ("set", _) where words.count > 1 && words[1].contains("="):
                let kv = words[1].split(separator: "=", maxSplits: 1).map(String.init); draft?.fields[kv[0]] = kv.count > 1 ? kv[1] : ""; draft?.refresh()
            case let ("drag", p?):
                // At a selected part's first pin end, else the record's location.
                let sheet = document, id = selection.first
                let pin = sheet.flatMap { s in s.drawingOrder.lazy.compactMap { c in s.nodes[c].flatMap { $0.parent == id ? SchematicPin(c, $0)?.hotspot : nil } }.first }
                if let q = pin ?? id.flatMap({ sheet?.nodes[$0]?.location }), case let at = ScenePoint(x: Double(q.x), y: Double(q.y)), beginGesture(at, tolerance: 40_000) { held = .init(x: at.x + p.x, y: at.y + p.y); updateGesture(held!) }
            case ("release", _): if let held { endGesture(held) }; held = nil; await editsApplied()
            case ("wait", _) where words.count > 1: try? await Task.sleep(for: .milliseconds(Int(words[1]) ?? 0)) // `wait <ms>`: a fixed pause
            case ("wait", _): await previewed(); for _ in 0..<200 where settling || isLoading || !isCurrent { try? await Task.sleep(for: .milliseconds(25)) }
            default: error = "Unknown -placeScript step: \(step)"
            }
            await previewed()
        }
    }
    #endif
}

extension CanvasEditor {
    /// The Image board's Choose (editor-ux I7): the modal's edits applied, the file replaced as its own undoable step, then
    /// the modal reopened on the image, showing the new file, once the sheet shows the replacement.
    public func chooseImage(_ id: SchematicNodeID, from url: URL) async {
        await applyDraft()
        guard draft == nil, await replaceImage(nodeID: id, from: url) else { return }
        if let sheet = self as? SheetViewer {
            let deadline = ContinuousClock.now + .seconds(5)
            while !sheet.isCurrent, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        }
        beginProperties()
    }
}
