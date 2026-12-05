import CoreGraphics
import Foundation
import Observation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditor

extension LibraryViewer: CanvasEditor {}
@MainActor @Observable public final class LibraryViewer {
    public let tab: DocumentTab
    public let controls = CanvasControls()
    public let owner = DocumentStore.Owner.make()
    public let store: DocumentStore
    public let scopes: SecurityScopes
    public let pickedURL: URL
    @ObservationIgnored public let settings: LibrarySettingsModel?
    /// The app preferences (Settings > Editor, editor-ux G6): the starting unit and grid, the default mask expansions.
    public var snapStore: UserDefaults { defaults }
    @ObservationIgnored private let defaults: UserDefaults
    public private(set) var session: LibraryEditingSession?
    public private(set) var editState: LibraryEditingState?
    public private(set) var scene: PCBScene? { didSet { refreshFindMask() } }
    /// The item, part and display mode `scene` shows.
    private var sceneKey: SceneKey?
    private struct SceneKey: Equatable { var item: EditableLibraryItemID?; var part, mode: Int }
    /// The shell strip's "Loading library geometry…" (`BoardViewModel.loadingStatus`): the file, or a scene of another item, part or display mode than the one drawn; a
    /// rebuild of the drawn one (an edit, a redraw) keeps its drawing, and the edit overlay while `settling`, without it.
    public var showsLoading: Bool {
        isLoading || isSceneLoading && (scene == nil || sceneKey != SceneKey(item: selectedItem, part: part, mode: displayMode))
            || scene != nil && controls.error == nil && controls.installedRevision.map { $0 < keyRevision } == true
    }
    /// The revision of the first scene of `sceneKey`: until the canvas installs it, it still draws the previous item (no scene, as
    /// after a failed build, has nothing to wait for).
    private var keyRevision = 0
    #if DEBUG
    /// Scene builds started (not superseded within the same turn), for tests.
    @ObservationIgnored public private(set) var sceneBuildCount = 0
    #endif
    public private(set) var revision = 0 { didSet { controls.sceneRevision = revision } }
    public private(set) var problems: [String] = []
    public var error: String? { didSet { if error != nil { errorRaises &+= 1 } } }
    /// Bumped on each non-nil `error` (the status bar's clear timer, `BoardViewModel.canvasErrorRaises`).
    public private(set) var errorRaises = 0
    public private(set) var isLoading = true
    public private(set) var isSceneLoading = false
    /// An edit, placement, drag, Undo/Redo or save is queued or running (`queue`): the first of two to end does not clear it.
    public var isMutating: Bool { queue.isBusy }
    /// Every edit, placement, paste click, drag end, Undo/Redo, Apply and save in arrival order; a close drains it
    /// (`editsApplied`). Queued work re-checks the tab (`canPlace`: closed, reserved for a close, saving) when it runs.
    @ObservationIgnored public let queue = EditQueue()
    /// Lets regression tests hold Undo while a placement arrives.
    @ObservationIgnored public var historyCheckpoint: (@MainActor () async -> Void)?
    /// Lets regression tests delay scene publication during a cross-part reveal.
    @ObservationIgnored public var sceneCheckpoint: (@MainActor () async -> Void)?
    public private(set) var isClosed = false
    public private(set) var reservedClose = false
    public var selectedItem: EditableLibraryItemID? { didSet { if selectedItem != oldValue { pendingReveal = nil; clipboardGeneration += 1; pasted = nil; placing = .init(tool); designator = nil; cancelGesture(); draft = nil; selection = []; part = 1; displayMode = 0; if let selectedItem { selection = findSelections[selectedItem] ?? [] }; rebuildScene() } } }
    private var findSelections: [EditableLibraryItemID: Set<LibraryObjectID>] = [:]
    private var findMasks: [EditableLibraryItemID: Set<LibraryObjectID>] = [:]
    public func applyFindSimilar(_ matches: [EditableLibraryItemID: Set<LibraryObjectID>], select: Bool, clear: Bool, zoom: Bool, mask: Bool) {
        if select {
            if clear { findSelections = matches }
            else {
                if let selectedItem { findSelections[selectedItem, default: []].formUnion(selection) }
                for (id, objects) in matches { findSelections[id, default: []].formUnion(objects) }
            }
            if let item = selectedItem { selection = clear ? matches[item] ?? [] : selection.union(matches[item] ?? []) }
        }
        findMasks = mask ? matches : [:]; refreshFindMask()
        if zoom, let item, let selectedItem {
            let shapes = contentObjects().filter { LibraryScene.object($0.identity, in: item).map { matches[selectedItem]?.contains($0) == true } == true }
            var bounds = SceneBounds.empty
            for point in shapes.flatMap(\.geometry.boundsCorners) { bounds.include(point) }
            if !bounds.isEmpty { controls.highlight = CGPath(rect: CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height), transform: nil); controls.focus += 1 }
        }
    }
    private func refreshFindMask() {
        controls.searchOverlayObjects = selectedItem.flatMap { findMasks[$0] }.map { ids in
            guard let item else { return [] }
            return contentObjects().filter { LibraryScene.object($0.identity, in: item).map(ids.contains) == true }
        }
        let color = DisplaySettings.theme.paper
        let paper = isSchematic ? SIMD4<Float>(color.red, color.green, color.blue, 0.8) : SIMD4<Float>(0, 0, 0, 0.8)
        controls.searchDim = paper; controls.netRevision += 1
    }
    public var selection: Set<LibraryObjectID> = [] { didSet { refreshSelection() } }
    /// The pick chooser's hovered row, lit with the selection.
    @ObservationIgnored private var pickPreview: LibraryObjectID? { didSet { if pickPreview != oldValue { refreshSelection() } } }
    public var part = 1 { didSet { if part != oldValue { pendingReveal = nil; clipboardGeneration += 1; pasted = nil; placing = .init(tool); cancelGesture(); draft = nil; selection = []; rebuildScene() } } }
    public var displayMode = 0 { didSet { if displayMode != oldValue { pendingReveal = nil; clipboardGeneration += 1; pasted = nil; placing = .init(tool); cancelGesture(); draft = nil; selection = []; rebuildScene() } } }
    @ObservationIgnored private var pendingReveal: LibraryObjectID?
    /// A result in another part or display mode must frame against that scene, not the previous one.
    public func reveal(_ id: LibraryObjectID, in item: EditableLibraryItemID) {
        selectedItem = item
        if case let .node(nodeID) = id, let node = self.item?.schematic?.nodes[nodeID] {
            if node.part > 0 { part = node.part }
            displayMode = node.displayMode
        }
        pendingReveal = id
        revealSelection()
    }
    private func revealSelection() {
        guard !isSceneLoading, scene != nil, let id = pendingReveal else { return }
        pendingReveal = nil
        selection = [id]
        if controls.highlight != nil { controls.focus += 1 }
    }
    /// A new tool's object floats at once where the pointer is (I6).
    public var tool: PlacementTool = .select {
        didSet { if tool != oldValue { controls.measurement.cancel(); clipboardGeneration += 1; pasted = nil; placing = .init(tool); designator = nil; pointer = controls.cursor.flatMap { snapped($0) }; controls.show(tool); cancelGesture(); draft = nil; updateCanvasHint(); refreshSelection() } }
    }
    /// The object being placed (editor-ux D1): its clicked points.
    public private(set) var placing = PlacementSequence(.select)
    private static let clipboardQueue = EditorClipboard<LibrarySelection>()
    public static var clipboard: LibrarySelection? { get { clipboardQueue.content } set { clipboardQueue.content = newValue } }
    private var clipboardGeneration = 0
    private var pasteTask: Task<Void, Never>?
    private var pasted: LibrarySelection?
    private var pasteLabel = "Paste"
    public var canCopy: Bool { canChangeSelection && !isSceneLoading }
    public var canPaste: Bool { canPlace && draft == nil && componentDraft == nil && footprintDraft == nil && (Self.clipboard?.kind == editState?.library.kind || Self.clipboardQueue.operations > 0) }

    /// The snap grid step in 1/10000 mil, fractional for a metric step (0.05 mm); the presets are `GridPresets`.
    public var grid: Double { didSet { controls.grid = showGrid ? max(1,grid) : nil } }
    /// The grid editor (editor-ux F5, ⌘G).
    public var editingGrid = false
    public var footprintDraft: FootprintDraft?
    public var componentDraft: SchLibComponentDraft?
    public var snap: Bool
    public var extendSelection = false { didSet { if extendSelection != oldValue { cancelGesture() } } }
    public var showGrid = true { didSet { controls.grid = showGrid ? max(1,grid) : nil } }
    public var unit: LengthUnit { didSet { controls.measurementUnit = unit } }
    /// The locale of formatted and typed property values; tests pass a fixed one.
    public var locale: Locale = .current
    /// Edit mode (editor-ux F2); each change of a field shows on the canvas at once (G5, `updatePreview`).
    public var draft: LibraryPrimitiveDraft? { didSet { if draft !== oldValue { let phase = PerfPhase.begin("draft.didset"); defer { phase.end() }; if let oldValue { closingPreview = (oldValue.id, draftPreview(for: oldValue)) }; previewed = nil; oldValue?.onEdit = nil; draft?.onEdit = { [weak self] in self?.updatePreview() }; updatePreview() } } }
    @ObservationIgnored private var closingPreview: (id: UUID, overlay: [PCBSceneObject]?)?
    /// The draft `editOverlay` was last built for: whether its object as opened draws anything (decided once per draft), and
    /// whether the overlay is the draft as typed (false while a value does not parse: the canvas keeps the last preview, G5).
    private var previewed: (id: UUID, drawn: Bool, typed: Bool)?
    /// The properties modal's preview well (owner 2026-11-04, B126): only `presented`'s own drawing, never the original object,
    /// the dimension diagram or the last valid drawing in passing. The overlay built for it while it is the live draft (empty
    /// before it is built or while a value does not parse), else what it showed as it ended (the sheet animates out after Esc or
    /// Done, and the overlay is empty or already the committed scene's by then). nil: its object as opened draws nothing (a
    /// kind the scene does not draw) and its value parses, so the well shows the dimension diagram; an invalid value is an empty well.
    public func draftPreview(for presented: LibraryPrimitiveDraft) -> [PCBSceneObject]? {
        if draft !== presented, let closingPreview, closingPreview.id == presented.id { return closingPreview.overlay }
        guard let previewed, previewed.id == presented.id else { return [] }
        return !previewed.typed ? [] : previewed.drawn ? controls.editOverlay : nil
    }
    /// `draft`'s overlay built (`objects`), or nil when its value does not draw (the canvas keeps the last overlay).
    private func preview(_ draft: LibraryPrimitiveDraft, _ objects: [PCBSceneObject]?) {
        if let objects { controls.editOverlay = objects }
        let drawn = previewed.flatMap { $0.id == draft.id ? $0.drawn : nil } ?? objects.map { PropertyPreview.bounds($0) != nil } ?? true
        previewed = (draft.id, drawn, objects != nil)
    }
    /// Editor-ux G4, G5: what a move, a handle drag or edit mode shows in `editOverlay` instead, hidden on the canvas
    /// (`controls.hidden`, the renderer's hide mask: no scene revision, no build) so the old place is never drawn; kept
    /// (`settling`) until the committed edit's scene is built.
    public private(set) var hidden: Set<LibraryObjectID> = [] {
        didSet {
            guard hidden != oldValue else { return }
            controls.hidden = Set(hidden.map(Self.identity)); refreshSelection()
        }
    }
    /// The scene identity of a library object (`LibraryScene.object(_:in:)` the other way).
    static func identity(_ id: LibraryObjectID) -> SceneIdentity {
        switch id {
        case let .node(id): .schematic(id)
        case let .track(id): .pcb(.init(.tracks, id.slot))
        case let .arc(id): .pcb(.init(.arcs, id.slot))
        case let .pad(id): .pcb(.init(.pads, id.slot))
        case let .via(id): .pcb(.init(.vias, id.slot))
        case let .fill(id): .pcb(.init(.fills, id.slot))
        case let .region(id): .pcb(.init(.regions, id.slot))
        case let .text(id): .pcb(.init(.texts, id.slot))
        }
    }
    @ObservationIgnored private var settling = false
    /// File > Save a Copy As… asks a name, then (`exporting`) a folder; Grant Save Folder… asks the folder only.
    public var exportNaming = false
    public var exportName = ""
    public var exporting = false
    public var choosingFolder = false
    @ObservationIgnored private var loading: Task<Void,Never>?
    @ObservationIgnored private var subscription: Task<Void,Never>?
    @ObservationIgnored private var sceneTask: Task<Void,Never>?
    @ObservationIgnored private var sceneSpan: Perf.Span?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var gesture: (base: VersionToken,item: EditableLibraryItemID,start: SchematicPoint,rawStart: ScenePoint,objects: [LibraryObjectID])?
    @ObservationIgnored private var gestureEdits: [LibraryEdit] = []
    /// Space during a move drag (as on the sheet): quarter turns about the moved grab point; the last pointer re-runs the drag.
    /// X and Y (DF-72, U5): `gestureMirrored`, the selection mirrored left-right about that point before the turn (M R(a) = R(-a) M).
    @ObservationIgnored private var gestureTurns = 0
    @ObservationIgnored private var gestureMirrored = false
    @ObservationIgnored private var gesturePoint: ScenePoint?
    /// A handle drag (editor-ux D6): which handle of the selected object, and the object before the drag.
    /// The handle being dragged, of the object as it was; `stacked`: the handles on its spot, until the drag shows which one.
    @ObservationIgnored private var handle: (index: Int,value: LibraryPrimitive,stacked: [Int])?
    /// A connected track drag (editor-ux G3): the footprint's joint graph at grab, what was grabbed, the board objects it numbers,
    /// the pointer at grab (unsnapped: a dragged segment snaps its own offset).
    @ObservationIgnored private var trackDrag: (engine: TrackDrag,grab: TrackDrag.Grab,tracks: [TrackID],anchors: [LibraryObjectID],from: ScenePoint)?
    @ObservationIgnored private var pendingTrackDrag: (board: Board, from: ScenePoint, end: Bool?)?
    /// The snapped pointer while placing; the floating object follows it.
    @ObservationIgnored private var pointer: SchematicPoint?
    /// What the next object of a tool starts from: Space, X and Y and Tab's edit mode change it (Altium keeps them).
    @ObservationIgnored private var templates: [PlacementTool: LibraryPrimitive] = [:]
    /// The parameters Tab while placing a parameter-owning record set: each placed object owns a copy.
    @ObservationIgnored private var templateParameters: [PlacementTool: [SchematicNode]] = [:]
    @ObservationIgnored private var templateFonts: [PlacementTool: [SchematicFont]] = [:]
    /// D5: the next pin or pad designator; nil takes the item's highest plus one.
    @ObservationIgnored private var designator: String?
    public var item: EditableLibraryItem? { selectedItem.flatMap(content) }
    /// Items the tab parsed for display while the session still holds their stubs (the tab opens the library lazily): a stub's
    /// content never changes, and an edit loads the same parse into the session.
    private var loadedItems: [EditableLibraryItemID: EditableLibraryItem] = [:]
    @ObservationIgnored private var itemLoads: [EditableLibraryItemID: Task<EditableLibraryItem, any Error>] = [:]
    /// Item `id` with its content: nil while a stub has not loaded yet.
    private func content(_ id: EditableLibraryItemID) -> EditableLibraryItem? {
        guard let row = editState?.library.items[id] else { return nil }
        return row.isLoaded ? row : loadedItems[id]
    }
    /// The current version with the shown item's content (a stub the tab loaded): what drafts, previews and Find Similar read.
    public var library: EditableLibrary? {
        guard var model = editState?.library else { return nil }
        if let id = selectedItem, model.items[id]?.isLoaded == false, let item = loadedItems[id] { try? model.items.update(id, to: item) }
        return model
    }
    public var items: [(id: EditableLibraryItemID,value: EditableLibraryItem)] { editState.map { s in s.library.order.map { ($0,s.library.items[$0]!) } } ?? [] }
    public var isSchematic: Bool { editState?.library.kind == .schematic || tab.path.lowercased().hasSuffix(".schlib") }
    public var tools: [PlacementTool] {
        isSchematic ? [.select,.pin,.line,.polygon,.bezier,.arc,.ellipticalArc,.ellipse,.pie,.rectangle,.roundRectangle,.text,.textFrame,.parameter,.image]
            : [.select,.pad,.via,.track,.arc,.arcEdge,.circle,.fill,.region,.text]
    }
    public var selectionFilter: SelectionFilter {
        didSet {
            defaults.set(selectionFilter.disabled.sorted(), forKey: EditorSettings.selectionFilterKey(tab.path))
            cancelGesture()
            if let item { selection = selection.filter { selectionFilter.allows(SelectionFilter.kind($0, in: item)) } }
        }
    }
    /// The kinds of the items with content (a stub the tab has not loaded adds none).
    public var selectionKinds: [String] {
        items.map { ($0.id, content($0.id) ?? $0.value) }.reduce(into: Set<String>()) { kinds, row in
            if let sheet = row.1.schematic {
                for id in sheet.drawingOrder where sheet.nodes[id]?.record != .component { kinds.insert(SelectionFilter.kind(id, in: sheet)) }
            } else {
                for id in objectIDs(row.1) { kinds.insert(SelectionFilter.kind(id, in: row.1)) }
            }
        }.sorted()
    }
    private func pickable(_ id: LibraryObjectID, in item: EditableLibraryItem) -> Bool { selectionFilter.allows(SelectionFilter.kind(id, in: item)) }
    /// Drafts and drags start, and the menus enable Undo/Redo, only on a settled tab (they read what the queued edits change);
    /// calls that arrive anyway (`undo`, `perform`) are queued, not refused.
    public var canEdit: Bool { canPlace && !isMutating }
    /// Edits sent while another runs are queued: a click while placing, Delete, Rotate, Save... need only this,
    /// and queued work checks it again when it runs.
    private var canPlace: Bool { !isClosed && !reservedClose && editState?.saving == false && editState?.closing == false && item?.issue == nil }
    public var canUndo: Bool { (editState?.undoCount ?? 0) > 0 && canEdit && draft == nil && componentDraft == nil && footprintDraft == nil }
    public var canRedo: Bool { (editState?.redoCount ?? 0) > 0 && canEdit && draft == nil && componentDraft == nil && footprintDraft == nil }
    /// Also while an edit is queued: the save runs after it (`save` queues), so Cmd-S right after a click saves that placement.
    public var canSave: Bool { (editState?.dirty == true || queue.isBusy) && canSaveCopy }
    public var canSaveCopy: Bool { session != nil && !reservedClose }
    /// Delete and Rotate (queued behind a running edit).
    public var canChangeSelection: Bool { !selection.isEmpty && canPlace && draft == nil && componentDraft == nil && footprintDraft == nil }
    public var partCount: Int { max(1,(item?.schematic?.drawingOrder.first.flatMap { item?.schematic?.nodes[$0]?.properties["PARTCOUNT"] }.flatMap(Int.init) ?? 2)-1) }
    public var modeCount: Int { max(1,item?.schematic?.drawingOrder.first.flatMap { item?.schematic?.nodes[$0]?.properties["DISPLAYMODECOUNT"] }.flatMap(Int.init) ?? 1) }
    public var name: String { URL(filePath:tab.path).lastPathComponent }
    /// The navigator's item rows for its search field: all when `query` is empty or names the file, else the items it names.
    public func items(matching query: String) -> [(id: EditableLibraryItemID,value: EditableLibraryItem)] {
        query.isEmpty || name.localizedCaseInsensitiveContains(query) ? items : items.filter { $0.value.name.localizedCaseInsensitiveContains(query) }
    }
    /// Altium's part names: Part A, Part B, ...
    public static func partName(_ part: Int) -> String { LibraryProperties.partName(part) }
    /// Altium's display mode names: Normal, Alternate 1, ...
    public static func modeName(_ mode: Int) -> String { LibraryProperties.modeName(mode) }
    /// `defaults`: the app preferences the tab starts from (Settings > Editor, editor-ux G6).
    public init(tab: DocumentTab,project: ProjectSession? = nil,pickedURL: URL? = nil,store: DocumentStore = .shared,scopes: SecurityScopes = .shared,settings: LibrarySettingsModel? = nil,defaults: UserDefaults = EditorSettings.store,interruptedSave: InterruptedSavePrompt? = nil) {
        self.tab = tab; self.interruptedSave = interruptedSave; self.store = store; self.scopes = scopes; self.settings = settings; self.defaults = defaults; self.pickedURL = pickedURL ?? URL(filePath:tab.path)
        selectionFilter = EditorSettings.selectionFilter(tab.path, store: defaults)
        snap = EditorSettings.snap(.grid, schematic: tab.path.lowercased().hasSuffix(".schlib"), store: defaults)
        let unit = EditorSettings.unit(defaults); self.unit = unit; grid = GridPresets.ticks(EditorSettings.grid(unit,defaults),unit)
        scopes.share(covering:tab.path,for:owner)
        controls.accessibilityName = tab.path.lowercased().hasSuffix(".schlib") ? "Symbol canvas" : "Footprint canvas"
        updateCanvasHint()
        controls.grid = grid
        controls.onPick = { [weak self] p,t,extend in self?.pick(p,tolerance:t*4,extend:extend || (self?.extendSelection ?? false)) ?? [] }
        controls.onDeselect = { [weak self] in self?.escape() }
        controls.onRightClick = { [weak self] in self?.rightClick() }
        controls.onHover = { [weak self] p in self?.hover(p) }
        controls.onRectangleBegin = { [weak self] p, unit in
            guard let self, tool == .select, draft == nil, pasted == nil else { return false }
            return candidates(p, tolerance: unit * 3, all: true).isEmpty
        }
        controls.onRectangle = { [weak self] bounds, enclosing, extend in self?.selectRectangle(bounds, enclosing: enclosing, extending: extend) }
        controls.canCopy = { [weak self] in self?.canCopy == true }
        controls.canPaste = { [weak self] in self?.canPaste == true }
        controls.onCopy = { [weak self] in self?.enqueueCopy() }
        controls.onCut = { [weak self] in self?.enqueueCopy(cut: true) }
        controls.onPaste = { [weak self] in self?.pasteSelection() }
        controls.onSelectAll = { [weak self] in self?.selectAll() }
        controls.onOpen = { [weak self] in guard let self else { return }; if tool == .select { beginProperties() } else { finishObject(doubleClick:true) } }
        controls.canDelete = { [weak self] in self?.canChangeSelection == true }
        controls.onDelete = { [weak self] in Task { await self?.deleteSelection() } }
        controls.onEditBegin = { [weak self] p,t,detached in self?.beginGesture(p,tolerance:t*4,detached:detached) ?? false }
        controls.onEditChange = { [weak self] p in self?.updateGesture(p) }
        controls.onEditEnd = { [weak self] p in self?.endGesture(p) }
        controls.onEditCancel = { [weak self] in self?.cancelGesture() }
        controls.onPalette = { [weak self] in self?.refreshSelection() }
        load(project)
    }
    /// DF-134: where a load or save refused by an interrupted save asks its choice (the window's prompt).
    public let interruptedSave: InterruptedSavePrompt?
    private func load(_ project: ProjectSession?) {
        let owner = owner, url = pickedURL, tab = tab, store = store
        loading = Task { [weak self] in
            do {
                // Names only: an item parses when it is selected (`rebuildScene`).
                let session: LibraryEditingSession
                if let project { session = try await project.library(at:tab.path,for:owner,pickedURL:url,lazily:true) }
                else { session = try await store.library(at:url,for:owner,lazily:true) }
                let stream = await session.publications()
                let state = await session.state()
                guard let self,!isClosed,!Task.isCancelled else { return }
                self.session = session; receive(state); isLoading = false
                subscription = Task { [weak self] in for await state in stream { guard !Task.isCancelled else { return }; self?.receive(state) } }
            } catch {
                guard let self,!isClosed else { return }; self.error = String(describing:error); isLoading = false
                interruptedSave?.offer(error) { [weak self] in guard let self,!isClosed else { return }; self.error = nil; isLoading = true; load(project) }
            }
        }
    }
    isolated deinit {
        loading?.cancel(); subscription?.cancel(); sceneTask?.cancel()
        if !isClosed { let store = store,owner = owner,scopes = scopes; Task { await store.abandonLibrary(owner) { scopes.release(owner) } } }
    }
    private func receive(_ state: LibraryEditingState) {
        guard !isClosed,editState.map({ state.sequence >= $0.sequence }) ?? true else { return }
        let changed = editState?.version != state.version
        // A grid the file stores wins over the Settings default the tab started from (editor-ux G6).
        if editState == nil, let stored = state.library.snapGrid, stored > 0, stored <= GridPresets.limit { grid = stored }
        editState = state
        if selectedItem == nil || state.library.items[selectedItem!] == nil { selectedItem = state.library.order.first }
        part = min(max(1,part),partCount); displayMode = min(max(0,displayMode),modeCount-1)
        // The footprint editor starts on the library's own current layer (its view configuration), else Top Layer.
        if !isSchematic, controls.currentLayer == nil { controls.currentLayer = state.library.currentLayer ?? Self.topLayer }
        if changed { cancelGesture(); selection = selection.filter { primitive($0) != nil }; rebuildScene() }
    }
    /// Settings changed the schematic theme (Display) or, `pcb`, the default mask expansions (Editor).
    public func redraw(pcb: Bool = false) { if isSchematic != pcb { rebuildScene(); updatePreview() } }
    /// `item` as the canvas draws it: a footprint's pads in Rule mode take the Settings default where no rule applies (G2).
    public func drawn(_ item: EditableLibraryItem) -> EditableLibraryItem {
        var item = item
        item.board = item.board?.withMaskDefaults(solder:EditorSettings.solder(defaults),paste:EditorSettings.paste(defaults))
        return item
    }
    /// The committed edit's scene is built (or will not be): the preview goes, the edited objects show again.
    private func settle() { settling = false; updatePreview() }
    /// The drawn scene while it matches the item (none while one builds or a commit settles): a track grab reads it, not a rebuild.
    private var currentScene: PCBScene? { isSceneLoading || settling ? nil : scene }
    private func rebuildScene() {
        controls.measurement.cancel()
        sceneTask?.cancel(); generation += 1; board3D.reset()
        sceneSpan?.end(discarded: true); sceneSpan = nil
        if let id = selectedItem, editState?.library.items[id]?.isLoaded == false, loadedItems[id] == nil, let session {
            // A stub parses off the main actor first; a new selection supersedes it (`generation`).
            // One parse per item: a rebuild while it loads (the first state, a part reset) waits for the same one.
            isSceneLoading = true; let run = generation
            let load = itemLoads[id] ?? Task { [weak self] in
                defer { self?.itemLoads[id] = nil }
                let item = try await session.loadedItem(id); self?.loadedItems[id] = item; return item
            }
            itemLoads[id] = load
            sceneTask = Task { [weak self] in
                let result = await load.result
                guard let self, run == generation, !isClosed, !Task.isCancelled else { return }
                switch result {
                case .success:
                    // A reveal into this item (Find Similar) shows its object's part and mode, as for a loaded item.
                    let reveal = pendingReveal
                    if case let .node(nodeID)? = reveal, let node = item?.schematic?.nodes[nodeID] { if node.part > 0 { part = node.part }; displayMode = node.displayMode }
                    part = min(max(1,part),partCount); displayMode = min(max(0,displayMode),modeCount-1); pendingReveal = reveal; rebuildScene()
                case let .failure(error): isSceneLoading = false; self.error = String(describing:error); scene = nil; settle()
                }
            }
            return
        }
        guard let item = item.map(drawn) else { scene = nil; isSceneLoading = false; settle(); return }
        isSceneLoading = true; let span = Perf.begin("library.scene"); sceneSpan = span
        let run = generation,part = part,mode = displayMode,theme = DisplaySettings.theme,key = SceneKey(item: selectedItem, part: part, mode: mode)
        sceneTask = Task { [weak self] in
            // A rebuild later in the same turn (an item switch resets the part and mode too) supersedes this one before it builds.
            guard !Task.isCancelled else { return }
            #if DEBUG
            self?.sceneBuildCount += 1
            #endif
            let result = await Task.detached(priority:.userInitiated) { Result { try LibraryScene.build(item,part:part,displayMode:mode,theme:theme) } }.value
            await self?.sceneCheckpoint?()
            guard let self,run == generation,!isClosed,!Task.isCancelled else { return }
            isSceneLoading = false; span.end(); sceneSpan = nil
            switch result {
            case var .success(built):
                if built.bounds.isEmpty { built.bounds = .init(minX:-2_000_000,minY:-2_000_000,maxX:2_000_000,maxY:2_000_000) }
                let switched = sceneKey != key; scene = isSchematic ? Self.onPaper(built,theme.paper) : built; sceneKey = key
                problems = item.problems + built.issues.map(\.message).filter { message in !item.problems.contains { $0.contains(message) } }
                revision += 1; if switched { keyRevision = revision }; refreshSelection()
                revealSelection()
            case let .failure(error): self.error = String(describing:error); scene = nil
            }
            if settling { settle() }
        }
    }
    /// The symbol on its paper: a pad in the paper colour under everything, with an identity of its own (no node's: the canvas
    /// hides a moved node by identity, never the paper).
    public nonisolated static func onPaper(_ scene: PCBScene,_ paper: SceneColor) -> PCBScene {
        guard !scene.bounds.isEmpty, !scene.objects.isEmpty else { return scene }
        let b = scene.bounds,margin = max(b.width,b.height,1_000_000)
        var out = scene
        out.objects.insert(.init(identity:paperIdentity,layer:.schematic,geometry:.pad(center:b.center,size:.init(x:b.width+2*margin,y:b.height+2*margin),rotation:0,shape:2,cornerRadius:0),color:paper),at:0)
        return out
    }
    /// The paper object's identity: no library object maps to it (`LibraryScene.object(_:in:)` is nil).
    public nonisolated static let paperIdentity = SceneIdentity.dimension(-1)
    private func contentObjects() -> [PCBSceneObject] { isSchematic ? Array((scene?.objects ?? []).dropFirst()) : scene?.objects ?? [] }
    /// The shown part, mode and layers' objects (the component record draws nothing of its own).
    private func visibleObjects() -> [PCBSceneObject] { let view = controls.layerView; return contentObjects().filter(view.shows) }
    public static let topLayer = PcbLayer(0x0100_0001)
    /// The footprint in 3D (editor-ux F13), rebuilt for each shown version of it; symbols, an empty library and an unresolved
    /// item have none (2D shows, with the item's problem), and selecting a footprint again shows it in 3D.
    public var showing3D: Bool { get { wants3D && has3D } set { wants3D = newValue } }
    public var has3D: Bool { !isSchematic && item?.board != nil }
    private var wants3D = false
    public let board3D = Board3DBuild()
    public func build3D() async { await board3D.build { await self.input3D() } }
    public func input3D() async -> PCB3DInput? {
        guard !isSchematic,let id = selectedItem,let board = item.map(drawn)?.board,let session else { return nil }
        return await session.input3D(id,board:board)
    }
    /// The footprint layer rail: the shown footprint's layers, the layers footprints usually draw on and the current one, in
    /// painter order.
    public var railLayers: [PcbLayer] {
        let usual: [UInt32] = [0x0100_0001,0x0100_FFFF,0x0102_0001,0x0103_0006,0x0103_0007,0x0103_0008,0x0103_0009,0x0103_000A,0x0103_000B,0x0103_000D,0x0103_000F]
        return Set((scene?.layers.compactMap(\.pcb) ?? []) + usual.map(PcbLayer.init) + [controls.currentLayer].compactMap { $0 }).sorted { $0.rawValue < $1.rawValue }
    }
    /// What lies under `p`, topmost first. In a footprint (editor-ux B7) only what is on the current layer (a Multi-Layer pad
    /// too), else the topmost painted object alone, unless `all`.
    private func candidates(_ p: ScenePoint,tolerance: Double,all: Bool = false) -> [LibraryObjectID] {
        let found = ranked(p,tolerance:tolerance,all:all), exact = found.contains { $0.ink != nil }
        let hits = found.filter { !exact || $0.ink != nil }
        // F5: in a symbol, on ink, front-most first (a press grabs what the click selects).
        let ordered = (isSchematic && exact ? hits.sorted { $0.ink! > $1.ink! } : hits).map(\.item), ids = Set(ordered)
        // A record's own text (a pin's parameter, drawn on its pin) comes before its owner for a press (B1797).
        func owned(_ id: LibraryObjectID) -> Bool {
            guard case let .node(n) = id, let parent = item?.schematic?.nodes[n]?.parent else { return false }
            return ids.contains(.node(parent))
        }
        return ordered.filter(owned) + ordered.filter { !owned($0) }
    }
    /// Everything within `tolerance` in chooser order (current layer, smallest, topmost), with the paint order of its front-most
    /// part inked under the point (nil: on none of its ink).
    private func ranked(_ p: ScenePoint,tolerance: Double,all: Bool = false) -> [(item: LibraryObjectID, ink: Int?)] {
        guard let item,let scene else { return [] }
        let current = isSchematic || all ? nil : controls.currentLayer
        var rank: [PcbLayer: Int] = [:]
        for (i,layer) in scene.layers.enumerated() { if let layer = layer.pcb,rank[layer] == nil { rank[layer] = i } }
        var found: [(id: LibraryObjectID,current: Bool,paint: Int,area: Double,ink: Int?)] = []
        for (i,object) in visibleObjects().enumerated().reversed() where SceneHit.hits(object,at:p,tolerance:tolerance) {
            guard let id = LibraryScene.object(object.identity,in:item), pickable(id, in: item) else { continue }
            let on = current != nil && (object.layer.pcb == current || object.multiLayer), paint = (object.layer.pcb.flatMap { rank[$0] } ?? 0) << 32 | i
            let bounds = SceneHit.outline(object.geometry).boundingBoxOfPath, area = bounds.width * bounds.height, ink = SceneHit.hits(object, at:p, tolerance:0) ? paint : nil
            if let k = found.firstIndex(where: { $0.id == id }) { found[k].current = found[k].current || on; found[k].paint = max(found[k].paint,paint); found[k].area = min(found[k].area,area); found[k].ink = [found[k].ink, ink].compactMap { $0 }.max() }
            else { found.append((id,on,paint,area,ink)) }
        }
        found.sort { $0.area != $1.area ? $0.area < $1.area : $0.paint > $1.paint }
        guard current != nil else { return found.map { ($0.id, $0.ink) } }
        let preferred = found.filter(\.current)
        return (preferred.isEmpty ? found.max { $0.paint < $1.paint }.map { [$0] } ?? [] : preferred).map { ($0.id, $0.ink) }
    }
    public func select(_ id: LibraryObjectID?,extending: Bool = false) {
        cancelGesture(); draft = nil
        if extending,let id { if selection.contains(id) { selection.remove(id) } else { selection.insert(id) } }
        else { selection = id.map { [$0] } ?? [] }
    }
    /// Edit > Select All: what the canvas shows (other parts, display modes and hidden layers stay unselected).
    public func selectAll() {
        guard let item else { return }
        select(nil); selection = Set(visibleObjects().compactMap { LibraryScene.object($0.identity,in:item) }.filter { id in
            guard pickable(id, in: item) else { return false }
            if case let .node(n) = id { return item.schematic?.nodes[n]?.record != .component }
            return true
        })
    }
    public func selectRectangle(_ bounds: SceneBounds, enclosing: Bool, extending: Bool) {
        guard draft == nil, pasted == nil, tool == .select, let item else { return }
        var matches: [LibraryObjectID: Bool] = [:]
        for object in visibleObjects() {
            guard let id = LibraryScene.object(object.identity, in: item), pickable(id, in: item) else { continue }
            if case let .node(n) = id, item.schematic?.nodes[n]?.record == .component { continue }
            if case .text = object.geometry, SceneHit.outline(object.geometry).isEmpty { continue }
            let hit = SceneHit.intersects(object, rectangle: bounds, enclosing: enclosing)
            matches[id] = enclosing ? (matches[id] ?? true) && hit : (matches[id] ?? false) || hit
        }
        let found = Set(matches.filter(\.value).map(\.key))
        cancelGesture(); selection = extending || extendSelection ? selection.union(found) : found
    }
    #if DEBUG
    /// Screenshots (`-librarySelect Pad`): selects the first shown object of that kind (`LibraryProperties.kind`).
    /// `Pad*`: every shown pad (a multi-selection, I3b).
    public func debugSelect(kind: String) {
        guard let item else { return }
        let all = kind.hasSuffix("*"), kind = all ? String(kind.dropLast()) : kind
        let ids = visibleObjects().compactMap { LibraryScene.object($0.identity,in:item) }.filter { id in primitive(id).map { LibraryProperties.kind(.init($0)).caseInsensitiveCompare(kind) == .orderedSame } == true }
        if all { select(nil); selection = Set(ids) } else { select(ids.first) }
    }
    /// Screenshots (`-placeScript 'new Pads;tool Pad;click 0,0;hover 100,0'`): steps run in order, points in mil. `new <name>`
    /// adds an item and shows it, `tool <name>` (`PlacementTool` raw value) picks a tool, `click`/`hover x,y` click or move the pointer
    /// there, `end` ends the object (Done), `esc` is Esc, `tab` is Tab (edit mode, editor-ux F2), `focus` is Zoom to Selection,
    /// `wait <ms>` pauses, `select <kind>` selects the first shown object of that kind (as `-librarySelect`),
    /// `set <property>=<text>` types into an edit mode field and presses Return (fields it reveals can be set next), `drag dx,dy`
    /// grabs the selection (at a pin's or pad's point, else its middle) and moves it that far, held (G4), `release` lets it go,
    /// `press x,y` presses there (selecting the object under it, I6).
    public func debugPlace(_ script: String) async {
        var held: ScenePoint?
        for step in script.split(separator:";") {
            let words = step.split(separator:" ",maxSplits:1).map(String.init)
            let xy = words.count > 1 ? words[1].split(separator:",").compactMap { Double($0.trimmingCharacters(in:.whitespaces)) } : []
            let p = xy.count == 2 ? ScenePoint(x:xy[0]*10_000,y:xy[1]*10_000) : nil
            switch (words.first ?? "",p) {
            case ("new",_) where words.count > 1:
                await addItem(named:words[1])
                let deadline = ContinuousClock.now + .seconds(5)
                while scene == nil || isSceneLoading,ContinuousClock.now < deadline { try? await Task.sleep(for:.milliseconds(20)) }
            case ("tool",_) where words.count > 1: tool = PlacementTool(rawValue:words[1]) ?? tool
            case ("wait",_) where words.count > 1: try? await Task.sleep(for:.milliseconds(Int(words[1]) ?? 0)) // `wait <ms>`: a fixed pause
            case let ("click",p?): click(p); await editsApplied()
            case let ("hover",p?): controls.cursor = p; hover(p)
            case ("end",_): finishObject(); await editsApplied()
            case ("esc",_): escape(); await editsApplied()
            case ("tab",_): if draft != nil { await applyDraft() } else { toggleEditing() } // applied before the next step
            case ("focus",_): controls.focus += 1
            case let ("drag",p?):
                let at: ScenePoint? = switch selection.first.flatMap(primitive) {
                case let .node(n)?: .init(x:Double(n.location.x),y:Double(n.location.y))
                case let .pad(d)?: .init(x:Double(d.x),y:Double(d.y))
                default: controls.selection.map { $0.bounds.center }
                }
                if let at,beginGesture(at,tolerance:40_000) { held = .init(x:at.x+p.x,y:at.y+p.y); updateGesture(held!) }
            case ("release",_): if let held { endGesture(held) }; held = nil
            case let ("press",p?): // a press there (I6: selects what is under it), once the scene is built
                let deadline = ContinuousClock.now + .seconds(5)
                while isSceneLoading,ContinuousClock.now < deadline { try? await Task.sleep(for:.milliseconds(20)) }
                if beginGesture(p,tolerance:40_000) { held = p } else { error = "-placeScript press found nothing at \(step)" }
            case ("select",_) where words.count > 1:
                let deadline = ContinuousClock.now + .seconds(5)
                while isSceneLoading,ContinuousClock.now < deadline { try? await Task.sleep(for:.milliseconds(20)) }
                debugSelect(kind:words[1])
            case ("set",_) where words.count > 1 && words[1].contains("="):
                let kv = words[1].split(separator:"=",maxSplits:1).map(String.init); draft?.fields[kv[0]] = kv.count > 1 ? kv[1] : ""; draft?.refresh()
            default: error = "Unknown -placeScript step: \(step)"
            }
        }
    }
    #endif
    private func pick(_ p: ScenePoint,tolerance: Double,extend: Bool) -> [PickChoice] {
        guard draft == nil else { return [] } // edit mode pauses the canvas (editor-ux F2)
        if tool != .select || pasted != nil { click(p); return [] }
        guard !isSceneLoading else { return [] }
        // F5: the object whose ink is under the point (in a symbol the one painted front-most there, in a footprint the first in
        // chooser order), or the only one, selects at once; a near miss on several goes to the chooser. A double-click on a spot
        // of several lists them all (`spotChoices`).
        let found = ranked(p,tolerance:tolerance)
        let spot = isSchematic ? PickSpot(frontmost: found) : PickSpot(found.map { ($0.item, $0.ink != nil) })
        let rows = spot.doubleClickChooser.map { choice($0,extending:extend) }
        controls.spotChoices = rows
        guard !spot.chooser.isEmpty else { select(spot.direct,extending:extend); return [] }
        return rows
    }
    /// A chooser row (editor-ux F5): the object's kind icon, its live highlight while hovered and, in a symbol, its thumbnail.
    private func choice(_ id: LibraryObjectID,extending: Bool) -> PickChoice {
        let title = title(id), name = title.components(separatedBy:" · ")[0], shown = scene
        // "Pin 1" -> "Pin", "Round rectangle 4" -> "Round rectangle", "Pad A1" -> "Pad".
        let words = name.split(separator:" "), kind = words.count > 1 && words.last!.allSatisfy(\.isNumber) ? words.dropLast().joined(separator:" ") : String(words.first ?? "")
        var choice = PickChoice(title:title) { [weak self] in self?.select(id,extending:extending) }
        choice.icon = objectKindSymbol(kind)
        choice.highlight = { [weak self] on in if let self { pickPreview = on ? id : nil } }
        if isSchematic,let scene = shown,let item {
            choice.thumbnail = PickChoice.sheetThumbnail(scene,paper:DisplaySettings.theme.paper) {
                Set(scene.objects.lazy.map(\.identity).filter { LibraryScene.object($0,in:item) == id })
            }
        }
        return choice
    }
    private func refreshSelection() {
        guard let item,let scene else { controls.selection = nil; return }
        // Not at the old place of what moves or is being edited (G4).
        let shown = pickPreview.map { selection.union([$0]) } ?? selection
        let geometry = LibraryInteraction.selection(shown.subtracting(hidden),in:item,objects:contentObjects(),editing:tool == .select && shown.count == 1 && pickPreview == nil)
        let objects = geometry.shapes
        guard let identity = objects.first?.identity else { controls.selection = nil; controls.highlight = nil; return }
        let c = controls.palette.selection
        var overlay = SelectionOverlay(identity:identity,shapes:objects,schematic:isSchematic,
                                       color:isSchematic ? DisplaySettings.selection(DisplaySettings.theme) : SceneColor(red:c.x,green:c.y,blue:c.z))
        // Only working handles: the one selected object's with the Select tool (none for several, or while placing).
        overlay.handles = geometry.handles
        controls.selection = overlay
        let b = overlay.bounds
        controls.highlight = b.isEmpty ? nil : CGPath(rect:.init(x:b.minX,y:b.minY,width:b.width,height:b.height),transform:nil)
        _ = scene
    }
    public func title(_ object: LibraryObjectID) -> String {
        func snippet(_ text: String) -> String { String(text.replacingOccurrences(of:"\n",with:" ").prefix(48)) }
        switch object {
        case let .node(id):
            guard let node = item?.schematic?.nodes[id] else { return "Missing symbol primitive" }
            if let pin = SchematicPin(id,node) { return "Pin \(pin.designator) · \(snippet(pin.name))" }
            if let parameter = SchematicParameter(id,node) { return "Parameter · \(snippet(parameter.name))" }
            if case let .text(text) = node.content { return "Text · \(snippet(text))" }
            let kind: String
            switch node.record {
            case .line,.polyline: kind = "Line"
            case .arc: kind = "Arc"
            case .rectangle: kind = "Rectangle"
            case nil,.ieeeSymbol?: kind = "Preserved symbol primitive"
            default: kind = LibraryProperties.kind(.init(.node(node)))
            }
            return "\(kind) \(id.slot+1)"
        case let .pad(id): return "Pad \(item?.board?.pads[id]?.designator ?? String(id.slot+1))"
        case let .text(id): return "Text · \(snippet(item?.board?.texts[id]?.text ?? ""))"
        case let .track(id): return "Track \(id.slot+1)"
        case let .via(id): return "Via \(id.slot+1)"
        case let .arc(id): return "Arc \(id.slot+1)"
        case let .fill(id): return "Fill \(id.slot+1)"
        case let .region(id): return "Region \(id.slot+1)"
        }
    }
    private func objectIDs(_ item: EditableLibraryItem?) -> Set<LibraryObjectID> {
        guard let item else { return [] }
        // The implementation list is structure (B213: created with the first pin), never a selectable object.
        if let sheet = item.schematic { return Set(sheet.drawingOrder.filter { sheet.nodes[$0]?.record != .implementationList }.map(LibraryObjectID.node)) }
        guard let board = item.board else { return [] }
        return Set(board.tracks.ids.map(LibraryObjectID.track) + board.arcs.ids.map(LibraryObjectID.arc) + board.pads.ids.map(LibraryObjectID.pad) + board.vias.ids.map(LibraryObjectID.via) + board.fills.ids.map(LibraryObjectID.fill) + board.regions.ids.map(LibraryObjectID.region) + board.texts.ids.map(LibraryObjectID.text))
    }
    public func primitive(_ id: LibraryObjectID) -> LibraryPrimitive? {
        guard let item else { return nil }
        return LibraryInteraction.primitive(id, in: item)
    }

    private func updateCanvasHint() {
        controls.accessibilityHint = tool == .select ? "Select a primitive to inspect it; double-click it or press Tab to edit its properties. Drag primitives to move. Drag empty space to select on Mac; long-press then drag to select on iPad. Scroll to pan; pinch or use zoom controls to zoom." : "Click to place each point of the \(tool.rawValue.lowercased()); a right-click or a double click ends it, Escape stops placing. Tab edits its properties in the bar below. Scroll to pan; pinch or use zoom controls to zoom."
    }
    /// What property values depend on (editor-ux C1): the unit, footprint layer names and copper stack, the symbol's fonts, parts and modes.
    public var propertyContext: LibraryPropertyContext {
        LibraryProperties.context(unit,fonts:item?.fonts ?? [],partCount:partCount,modeCount:modeCount,board:item.map(drawn)?.board,editingSymbol:item?.schematic != nil,locale:locale)
    }
    /// A pad's per-layer stack.
    public func stack(_ id: LibraryObjectID) -> PadStack? {
        guard case let .pad(pad) = id,let board = item?.board,let index = board.pads[pad]?.stack.map(Int.init),index < board.padStacks.count else { return nil }
        return board.padStacks[index]
    }
    /// The bottom bar's object (editor-ux C3, F3), from the same schema as the edit mode; several selected objects as one, General
    /// led by their kinds counted ("2 Pad · 1 Track") in place of one kind.
    public var selectionInfo: ObjectInfo? {
        guard draft == nil else { return nil }
        if selection.count == 1, let id = selection.first, let value = primitive(id) { return LibraryProperties.info(.init(value, stack: stack(id)), title: title(id), propertyContext) }
        let typed = selection.contains { if case let .node(id) = $0 { item?.schematic?.nodes[id]?.record == .parameterSet } else { false } } ? item?.schematic.map(SchematicObjects.init) : nil
        return LibraryProperties.selectionInfo(selection.compactMap { id in primitive(id).map { value in
            let parameters: [SchematicNode]
            if case let .node(node) = id { parameters = (typed?.children(of: node) ?? []).compactMap { item?.schematic?.nodes[$0] }.filter { $0.record == .parameter } } else { parameters = [] }
            return .init(value, stack: stack(id), parameters: parameters)
        } }, propertyContext)
    }
    private var placementContext: LibraryPropertyContext {
        var context = propertyContext
        context.fonts = templateFonts[tool] ?? context.fonts
        return context
    }
    /// Tab while placing (editor-ux F2): edit mode on the object being placed as it would be added with the pointer as its next
    /// point; nothing clicked yet: a default one at the pointer (or the origin). Its values become the tool's template; the
    /// points the clicks set are shown read-only (`clicked`), its radius, angles and vertices can be typed (`typesShape`).
    public func beginInsertDraft() {
        guard canEdit,tool != .select,draft == nil,let state = editState,let item = selectedItem else { return }
        cancelGesture()
        do {
            guard let value = try makePrimitive(tool,draftPoints(pointer)).last else { return }
            draft = .init(base:state.version,item:item,object:nil,value:value,parameters:templateParameters[tool] ?? [],unit:unit,context:placementContext,fixed:LibraryPrimitiveDraft.clicked)
        } catch { self.error = String(describing:error) }
    }
    /// Edit mode on the one selected object (a double-click, Tab).
    public func beginProperties() {
        let span = Perf.begin("library.properties"); defer { span.end() }
        if canEdit, draft == nil, selection.count > 1, let state = editState, let itemID = selectedItem, let item = self.item {
            let ids = selection.sorted { String(describing: $0) < String(describing: $1) }
            do {
                let values = try ids.map { try LibraryInteraction.propertyObject($0, in: item) }
                cancelGesture(); draft = .init(base: state.version, item: itemID, objects: ids, values: values, libraryItem: item, unit: unit, context: propertyContext)
            } catch { self.error = String(describing: error) }
            return
        }
        guard canEdit,draft == nil,selection.count == 1,let id = selection.first,let value = primitive(id),let state = editState,let item = selectedItem else {
            if selection.count == 1,primitive(selection.first!) == nil { error = "This selection has no supported property editor. Fractional region contours are preserved." }
            return
        }
        let parameters: [SchematicNodeID]
        if case let .node(owner) = id, let sheet = self.item?.schematic {
            parameters = LibraryProperties.ownedParameters(owner, in: sheet)
        } else { parameters = [] }
        cancelGesture()
        let made = PerfPhase.begin("properties.draft-init")
        let created = LibraryPrimitiveDraft(base:state.version,item:item,object:id,value:value,stack:stack(id),parameters:parameters.compactMap { self.item?.schematic?.nodes[$0] },parameterIDs:parameters,unit:unit,context:propertyContext,libraryItem:self.item)
        made.end(); draft = created
    }
    /// One property of every selected object as the property schema gives it (nil when they do not all have it): the cluster's
    /// Type (pins) and Shape (pads) menus.
    public func sharedProperty(_ key: String) -> LibraryProperty? {
        guard let item, !selection.isEmpty, let objects = try? selection.map({ try LibraryInteraction.propertyObject($0, in: item) }) else { return nil }
        return (objects.count == 1 ? LibraryProperties.fields(objects[0], propertyContext) : LibraryProperties.shared(objects, propertyContext)).first { $0.key == key }
    }
    /// Sets one property of every selected object through the shared property API, as one undoable transaction.
    public func setProperty(_ key: String, _ value: String) async {
        guard canChangeSelection, !isSceneLoading else { return }
        await performOnSelection(label: "Edit primitive") { item, itemID, ids in
            try LibraryInteraction.properties(ids, item: itemID, in: item, fields: [key: value], context: self.propertyContext)
        }
    }
    /// A selection edit queued whole: `edits` reads the item (and the pivot, grid...) when it runs, after the edits sent before it,
    /// not at arrival, so it never rewrites an object with a stale value. The objects are the ones selected at arrival (an
    /// earlier queued insert changes the selection); nothing happens when one is gone or the tab moved on.
    private func performOnSelection(label: String, _ edits: @escaping (EditableLibraryItem, EditableLibraryItemID, [LibraryObjectID]) throws -> [LibraryEdit]) async {
        let ids = Array(selection), arrival = selectedItem
        await queue.enqueue { [self] in
            guard canPlace, draft == nil, componentDraft == nil, footprintDraft == nil, let item, let itemID = selectedItem, itemID == arrival, ids.allSatisfy(objectIDs(item).contains) else { return }
            do { let list = try edits(item, itemID, ids); if !list.isEmpty { _ = await commit(list, label: label) } }
            catch { self.error = String(describing: error) }
        }?.value
    }
    /// Tab, Edit > Properties… and the selection bar's cluster (editor-ux F2): edit mode for the one selected object or, while placing, the
    /// object being placed; in edit mode they apply it.
    public var canToggleEditing: Bool { draft != nil || canEdit && (tool != .select || !selection.isEmpty) && componentDraft == nil && footprintDraft == nil }
    public func toggleEditing() {
        if draft != nil { Task { await applyDraft() } } else if tool == .select { beginProperties() } else { beginInsertDraft() }
    }
    public func duplicateSelection() { enqueueCopy(duplicate: true) }
    public func copySelection(cut: Bool = false, duplicate: Bool = false) async {
        await enqueueCopy(cut: cut, duplicate: duplicate)?.value
    }
    @discardableResult private func enqueueCopy(cut: Bool = false, duplicate: Bool = false) -> Task<Void, Never>? {
        guard canCopy, let id = selectedItem, let session else { return nil }
        let objects = Array(selection), run = clipboardGeneration
        // On the edit queue at arrival (DF-1371): the copy reads, and a Cut deletes, what the edits sent before it left, and
        // an edit sent after a Cut runs after it. The shared clipboard is set in the static chain, in arrival order across tabs.
        var copied: LibrarySelection?
        let work = queue.enqueue { [self] in
            guard run == clipboardGeneration, canPlace, let state = editState else { return }
            do {
                let selection = try await session.selection(item: id, objects: objects)
                guard run == clipboardGeneration, editState?.version == state.version, selectedItem == id, canPlace else { return }
                if cut {
                    guard await commit([.delete(id, selection.objects.reversed())], base: state.version, label: "Cut") else { return }
                }
                copied = selection
            } catch { self.error = String(describing: error) }
        }
        return Self.clipboardQueue.enqueue { [self] in
            await work?.value
            guard let copied else { return }
            // Copy/Cut always set the clipboard (a committed Cut keeps its content); Duplicate pastes only on the same tab and item.
            if duplicate { if run == clipboardGeneration, selectedItem == id, canPlace { beginPaste(copied, label: "Duplicate") } } else { Self.clipboard = copied }
        }
    }
    public func clipboardApplied() async { await Self.clipboardQueue.applied(); await pasteTask?.value; await editsApplied() }
    public func pasteSelection() {
        guard canPaste else { return }
        let previous = Self.clipboardQueue.tail, run = clipboardGeneration, id = selectedItem
        pasteTask = Task { [self] in
            await previous?.value
            guard run == clipboardGeneration, selectedItem == id, canPlace, let copied = Self.clipboard, copied.kind == editState?.library.kind else { return }
            beginPaste(copied, label: "Paste")
        }
    }
    private func beginPaste(_ copied: LibrarySelection, label: String) {
        tool = .select; cancelGesture(); selection = []
        pasted = copied; pasteLabel = label
        pointer = controls.cursor.flatMap { snapped($0) }
        controls.show(.part); updatePreview()
    }
    /// Esc in edit mode: the edits are dropped and the canvas takes the keyboard again.
    public func cancelEditing() { draft = nil; controls.keyboardRequest += 1 }
    /// File chooser entry point; the session keeps validation and one-step undo shared with the CLI.
    @discardableResult public func replaceImage(nodeID: SchematicNodeID, from url: URL) async -> Bool {
        guard canPlace, let item = selectedItem else { return false }
        var done = false
        // Queued whole (the image loads in it), on the version the edits sent before it left: an Undo sent meanwhile runs after it.
        await queue.enqueue { [self] in
            let scoped = SecurityScopedAccess.platform.start(url)
            defer { if scoped { SecurityScopedAccess.platform.stop(url) } }
            do {
                let image = try await Task.detached { try SheetImage(contentsOf: url) }.value
                done = await commit([.replaceImage(item, nodeID, image)], label: "Replace image")
            } catch { self.error = String(describing: error) }
        }?.value
        return done
    }
    /// One undoable transaction, after the edits sent before it (`queue`). `base`: the version a draft or drag started from
    /// (another edit since refuses it); nil: the latest when it runs.
    @discardableResult public func perform(_ edits: [LibraryEdit],base: VersionToken? = nil,label: String) async -> Bool {
        var done = false
        await queue.enqueue { [self] in done = await commit(edits, base: base, label: label) }?.value
        return done
    }
    /// `perform`'s transaction, from work already on `queue` (calling `perform` there would wait for itself).
    private func commit(_ edits: [LibraryEdit],base: VersionToken? = nil,label: String) async -> Bool {
        guard canPlace,let session,let state = editState else { return false }
        do {
            // No capability preflight: apply runs the same checks (validation, writer check, assets) before publishing, and a
            // refusal publishes nothing.
            let oldObjects = objectIDs(item)
            _ = try await session.apply(edits,base:base ?? state.version,label:label)
            receive(await session.state())
            // An edit that changes nothing (Tab with no change) publishes no version, so no scene comes to settle a preview.
            if settling,editState?.version == state.version { settle() }
            // An inserted object, or a converted one (QM-U3: a new ID at the same drawing index), is selected.
            if edits.contains(where: { if case .insertObject = $0 { true } else if case .insertOwned = $0 { true } else if case .convertObject = $0 { true } else { false } }) {
                // Owned parameters are not selected with their owner.
                let added = objectIDs(item).subtracting(oldObjects)
                selection = added.filter { if case let .node(id) = $0, let parent = item?.schematic?.nodes[id]?.parent { !added.contains(.node(parent)) } else { true } }
            }
            error = nil; return true
        } catch { self.error = String(describing:error); return false }
    }
    /// Leaves edit mode applying every edit: a selected object's as one undoable transaction; while placing, the object being
    /// placed and the next ones take the values (Altium keeps them) and the placement resumes where it was, a typed footprint
    /// layer becoming the current one (where new objects go). The canvas then takes the keyboard again.
    public func applyDraft() async {
        guard let draft else { return }
        // A selected object's edits are queued whole behind a running edit (owner decision 1); a second Return finds the draft
        // already applied (identity check).
        if draft.object != nil { await queue.enqueue { [self] in if self.draft === draft { await apply(draft) } }?.value }
        else { await apply(draft) }
    }
    private func apply(_ draft: LibraryPrimitiveDraft) async {
        do {
            let value = try draft.value()
            if draft.object == nil {
                guard tool != .select else { self.draft = nil; return }
                templateFonts[tool] = try draft.committed().fonts
                templateParameters[tool] = try draft.parameters()
                templates[tool] = LibraryPlacement.rememberedTemplate(value, part: part, displayMode: displayMode); Self.designator(of:value).map { designator = $0 }
                if let layer = Self.layer(of:value) { controls.currentLayer = layer }
                if LibraryPrimitiveDraft.typesShape(draft) { placing = .init(tool); place([value]) }
                self.draft = nil; updatePreview()
            } else {
                // A refusal shows in the bar only, not also in the shell's banner. The live preview stays until the scene is built (G5).
                let edits = try draft.commands(); settling = true
                guard await commit(edits,base:draft.base,label:"Edit primitive") else { settle(); draft.error = error; error = nil; return }
                if draft.isMultiple { selection = Set(draft.objects) } else if let object = draft.object, !draft.converts { selection = [object] }
                self.draft = nil
            }
            controls.keyboardRequest += 1
        } catch { draft.error = String(describing:error) }
    }
    public func addItem(named name: String) async {
        guard let session,!reservedClose else { return }
        // Queued whole: the new item is drafted from the version the edits sent before it left.
        await queue.enqueue { [self] in
            guard let state = editState else { return }
            do {
                let item = try await session.newItemDraft(named:name)
                if await commit([.add(item)],base:state.version,label:"Add library item") { selectedItem = editState?.library.order.last }
            } catch { self.error = String(describing:error) }
        }?.value
    }
    public func beginFootprintProperties() {
        guard canEdit,draft == nil,componentDraft == nil,footprintDraft == nil,let selectedItem,let state = editState,let item,item.board != nil else { return }
        cancelGesture()
        do { footprintDraft = try .init(item:selectedItem,base:state.version,library:library ?? state.library,unit:unit,locale:locale) } catch { self.error = String(describing:error) }
    }
    public func beginComponentProperties() {
        guard canEdit,draft == nil,componentDraft == nil && footprintDraft == nil,let selectedItem,let state = editState,let item,(try? SchLibComponent(item)) != nil else { return }
        tool = .select; cancelGesture()
        do { componentDraft = try .init(item:selectedItem,base:state.version,library:library ?? state.library) } catch { self.error = String(describing:error) }
    }
    public func renameItem(_ name: String) async { if let id = selectedItem { _ = await perform([.rename(id,name)],label:"Rename library item") } }
    public func deleteItem() async { if let id = selectedItem { _ = await perform([.remove(id)],label:"Delete library item") } }
    /// Whether `id` is a record owned (at any depth) by a selected record.
    private func ownedBySelection(_ id: LibraryObjectID) -> Bool {
        guard case let .node(node) = id, let sheet = item?.schematic else { return false }
        var owner = sheet.nodes[node]?.parent
        while let o = owner { if selection.contains(.node(o)) { return true }; owner = sheet.nodes[o]?.parent }
        return false
    }
    private func includingOwnedDescendants(_ objects: Set<LibraryObjectID>) -> Set<LibraryObjectID> {
        guard let sheet = item?.schematic else { return objects }
        var result = objects,changed = true
        while changed {
            changed = false
            for id in sheet.drawingOrder { if let parent = sheet.nodes[id]?.parent,result.contains(.node(parent)),result.insert(.node(id)).inserted { changed = true } }
        }
        return result
    }
    public func deleteSelection() async {
        guard draft == nil else { return }
        // Queued whole: the owned descendants come from the sheet the earlier edits left; the objects are the arrival selection.
        let arrival = selection, arrivalItem = selectedItem
        await queue.enqueue { [self] in
            guard draft == nil, let itemID = selectedItem, itemID == arrivalItem else { return }
            let ids = includingOwnedDescendants(arrival)
            if let sheet = item?.schematic {
                func depth(_ id: LibraryObjectID) -> Int { guard case let .node(node) = id else { return 0 }; var n = sheet.nodes[node]?.parent,count = 0; while let p = n { count += 1; n = sheet.nodes[p]?.parent }; return count }
                let ordered = ids.sorted { let a = depth($0),b = depth($1); return a == b ? String(describing:$0) < String(describing:$1) : a > b }
                _ = await commit(ordered.map { .delete(itemID,[$0]) },label:"Delete primitives")
            } else { _ = await commit([.delete(itemID,Array(ids))],label:"Delete primitives") }
        }?.value
    }
    public func arrangeSelection(_ mode: SelectionArrangement) async {
        controls.measurement.cancel()
        guard canChangeSelection, !isSceneLoading else { return }
        await performOnSelection(label: mode.title) { item, itemID, ids in
            try LibraryInteraction.arrange(ids.sorted { String(describing: $0) < String(describing: $1) }, item: itemID, in: item, mode: mode, grid: self.grid, part: self.part, displayMode: self.displayMode)
        }
    }
    /// ponytail: a mirror carries no connected track (the track engine only moves and turns them).
    static let mirrorFollowersRefusal = "A mirror cannot carry the tracks connected to the selection yet; select them too, or drag with Option held."
    public func rotateSelection() async {
        if gesture != nil { turnPlacement(quarterTurns: 1); return }
        guard draft == nil, !isSceneLoading else { return }
        // The pivot is the selection's centre when the work runs (`controls.selection` follows each published version); an
        // earlier queued edit that changed the selection (an insert) leaves nothing to rotate here.
        let arrival = selection
        await queue.enqueue { [self] in
            // The previous edit's scene rebuild is on its way: its overlay holds the moved bounds.
            let deadline = ContinuousClock.now + .seconds(5)
            while isSceneLoading, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
            guard draft == nil, !isSceneLoading, !arrival.isEmpty, selection == arrival, let item = selectedItem, let b = controls.selection?.bounds, !b.isEmpty else { return }
            guard let pivot = snapped(b.center) else { error = "Selection coordinates exceed the drawing range."; return }
            _ = await commit([.rotate(item,Array(includingOwnedDescendants(selection)),quarterTurns:1,pivot:pivot)],label:"Rotate primitives")
        }?.value
    }
    public func undo() async { await history(redo:false) }
    public func redo() async { await history(redo:true) }
    private func history(redo: Bool) async {
        guard !isClosed,!reservedClose,let session else { return }
        if draft == nil { placing = .init(tool); cancelGesture() }
        // Queued, never dropped: objects clicked before the Undo are added first; one sent during an edit (a Cut, an Apply, a
        // save) runs after it, its draft and tab checks when it starts.
        await queue.enqueue { [self] in
            guard draft == nil,canPlace else { return }
            await historyCheckpoint?()
            do { if redo { _ = try await session.redo() } else { _ = try await session.undo() }; receive(await session.state()); error = nil } catch { self.error = String(describing:error) }
        }?.value
    }
    /// File > Save, after every edit and placement sent before it (`queue`).
    @discardableResult public func save(to destination: URL? = nil) async -> Bool {
        guard let session,!reservedClose,draft == nil,componentDraft == nil && footprintDraft == nil else { error = "Apply or Cancel the property draft before saving."; return false }
        cancelGesture()
        var saved = false
        await queue.enqueue { [self] in
            do { if let destination { try await session.save(to:destination) } else { try await session.save() }; receive(await session.state()); if destination == nil { await refreshBookmark() }; error = nil; saved = true }
            catch { self.error = "Save failed: \(error). Grant the containing Save Folder and retry, or export a new copy."; interruptedSave?.offer(error) }
        }?.value
        return saved
    }
    public func refreshBookmark() async { await settings?.refreshLibraryBookmark(pickedURL) }
    public func grantSaveFolder(_ picked: URL,persist: Bool = true) async {
        guard let session else { return }
        guard DocumentStore.locator(picked.path) == (await session.backingURL).deletingLastPathComponent().path else { error = "Choose the folder containing this library."; return }
        if SecurityScopedAccess.platform.start(picked) { scopes.hold(picked,for:owner,writable:true) }
        scopes.share(covering:tab.path,for:owner); if persist { await settings?.rememberLibrarySaveFolder(source:pickedURL,folder:picked) }; error = nil
    }
    public func setReservedClose(_ value: Bool) { reservedClose = value; if value { placing = .init(tool); cancelGesture() } }
    public func finishReservedClose() async {
        sceneSpan?.end(discarded: true); sceneSpan = nil
        isClosed = true; cancelGesture(); loading?.cancel(); subscription?.cancel(); sceneTask?.cancel(); generation += 1
        await loading?.value; await sceneTask?.value; scopes.release(owner)
    }
    /// The library, then the selected item's content (a stub parses first).
    public func waitUntilLoaded() async {
        await loading?.value
        if let id = selectedItem, let load = itemLoads[id] { _ = await load.result }
    }
    public func cancel() { sceneSpan?.end(discarded: true); sceneSpan = nil; cancelGesture(); loading?.cancel(); subscription?.cancel(); sceneTask?.cancel(); generation += 1 }
    /// Drags a handle of the one selected object (editor-ux D6, within `handleReach` view points of it, `tolerance` being 4),
    /// else the selection (Select tool); placing tools place by clicks (`click`). In a footprint the tracks stay connected
    /// (editor-ux G3): a selected track's end where tracks meet drags the corner, its end on a pad, via or arc or the lone track
    /// moves it across itself, anything else carries the tracks attached to it; `detached` (⌥, Altium's Move) moves only what
    /// is grabbed.
    public func beginGesture(_ p: ScenePoint,tolerance: Double,detached: Bool = false) -> Bool {
        guard tool == .select,pasted == nil,canEdit,!isSceneLoading,draft == nil,!extendSelection,let state = editState,let itemID = selectedItem else { return false }
        guard let point = snapped(p) else { error = "Drawing coordinates exceed the supported range."; return false }
        if selection.count == 1,let id = selection.first,let value = primitive(id) {
            if let near = LibraryHandles.hit(value,at:p,reach:tolerance/4*CanvasControls.handleReach,stacking:tolerance/4) {
                // Stacked handles are told apart by the first move (`updateGesture`).
                gesture = (state.version,itemID,point,p,[id]); gestureTurns = 0; gestureMirrored = false; gesturePoint = nil
                handle = (near.index,value,near.stacked)
                if !detached,case .track = id,let board = item?.board { pendingTrackDrag = (board,p,near.index == 1) }
                return true
            }
        }
        // A press on an unselected object selects it (the topmost there, current layer first) and drags it (editor-ux I6); empty canvas uses the platform selection or pan gesture.
        // A press on a selected object's own text (a pin's parameter) drags that text alone, as on a sheet (B1797).
        let top = candidates(p,tolerance:tolerance).first
        if !candidates(p,tolerance:tolerance,all:true).contains(where:selection.contains) || top.map({ !selection.contains($0) && ownedBySelection($0) }) == true {
            guard let hit = top else { return false }
            select(hit)
        }
        gesture = (state.version,itemID,point,p,Array(includingOwnedDescendants(selection))); gestureTurns = 0; gestureMirrored = false; gesturePoint = nil
        if !detached,let board = item?.board { pendingTrackDrag = (board,p,nil) }
        return true
    }
    /// A few screen points around enabled, stationary footprint anchors; otherwise use the grid.
    public func interactionSnap(_ p: ScenePoint, dragging: Bool = false) -> SchematicPoint? {
        controls.snapMarker = nil
        guard !isSchematic, let item, let board = item.board else { return snapped(p) }
        var excluded = dragging ? Set(gesture?.objects ?? []) : []
        if dragging { excluded.formUnion(hidden) }
        let visible = Set((visibleObjects() + (scene?.drillOnly ?? []).filter(controls.layerView.shows)).compactMap { LibraryScene.object($0.identity, in: item) })
        var query = p
        var anchor: ScenePoint?
        if dragging, let gesture, handle == nil {
            // Board order breaks overlap ties; a selection's Set order never chooses the capture anchor.
            let candidates = board.pads.ids.map { LibraryObjectID.pad($0) } + board.vias.ids.map { LibraryObjectID.via($0) }
            if let id = candidates.first(where: { id in
                gesture.objects.contains(id) && visibleObjects().contains { LibraryScene.object($0.identity, in: item) == id && SceneHit.hits($0, at: gesture.rawStart, tolerance: 0) }
            }), let value = primitive(id) {
                switch value { case let .pad(pad): anchor = .init(x: Double(pad.x), y: Double(pad.y)); case let .via(via): anchor = .init(x: Double(via.x), y: Double(via.y)); default: break }
            }
            if let anchor { query = .init(x: anchor.x + p.x - gesture.rawStart.x, y: anchor.y + p.y - gesture.rawStart.y) }
        }
        if dragging, let gesture {
            let origins = [ScenePoint(x: Double(gesture.start.x), y: Double(gesture.start.y))] + (anchor.map { [$0] } ?? [])
            for id in board.tracks.ids {
                guard let t = board.tracks[id] else { continue }
                if origins.contains(where: { q in hypot(Double(t.startX)-q.x, Double(t.startY)-q.y) <= 1 || hypot(Double(t.endX)-q.x, Double(t.endY)-q.y) <= 1 }) { excluded.insert(.track(id)) }
            }
            if let pending = pendingTrackDrag {
                let drag = TrackDrag.footprint(pending.board, scene: currentScene)
                let grab: TrackDrag.Grab
                if let end = pending.end, case let .track(t)? = selection.first, let i = drag.tracks.firstIndex(of: t), let found = drag.drag.grab(end: end, of: i) { grab = found }
                else if selection.count == 1, case let .track(t)? = selection.first, let i = drag.tracks.firstIndex(of: t) { grab = .segment(i) }
                else { grab = .whole(segments: Set(drag.tracks.indices.filter { selection.contains(.track(drag.tracks[$0])) }), anchors: Set(drag.anchors.indices.filter { selection.contains(drag.anchors[$0]) })) }
                guard let delta = snapped(.init(x: p.x - pending.from.x, y: p.y - pending.from.y), grid: false) else { return nil }
                let result = drag.drag.drag(grab, by: delta, grid: snap ? grid : 1)
                for i in Set(result.changed.keys).union(result.removed) { excluded.insert(.track(drag.tracks[i])) }
            }
            if let drag = trackDrag {
                guard let delta = snapped(.init(x: p.x - drag.from.x, y: p.y - drag.from.y), grid: false) else { return nil }
                let result = drag.engine.drag(drag.grab, by: delta, grid: snap ? grid : 1)
                for i in Set(result.changed.keys).union(result.removed) { excluded.insert(.track(drag.tracks[i])) }
            }
        }
        let targets: [PlacementSnap.Target] = [(PlacementSnap.Target.pads, EditorSettings.SnapTarget.pads), (.vias, .vias), (.vertices, .vertices), (.arcs, .arcs), (.midpoints, .midpoints)].compactMap {
            EditorSettings.snap($0.1, schematic: false, store: defaults) ? $0.0 : nil
        }
        var points = PlacementSnap.anchors(in: board, targets: targets, visible: visible, excluding: excluded)
        if dragging, let gesture {
            points.removeAll { q in hypot(q.x - Double(gesture.start.x), q.y - Double(gesture.start.y)) <= 1 || anchor.map { hypot(q.x - $0.x, q.y - $0.y) <= 1 } == true }
        }
        guard let target = ObjectSnap.nearest(points, to: query, ticksPerPoint: controls.ticksPerPoint) else { return snapped(p) }
        controls.snapMarker = target
        if let anchor, let gesture { return snapped(.init(x: Double(gesture.start.x) + target.x-anchor.x, y: Double(gesture.start.y) + target.y-anchor.y), grid: false) }
        return snapped(target, grid: false)
    }
    public func updateGesture(_ p: ScenePoint) {
        guard let g = gesture,let state = editState else { return }
        gesturePoint = p
        guard let end = interactionSnap(p, dragging: true) else { error = "Drawing coordinates exceed the supported range."; cancelGesture(); return }
        if let pending = pendingTrackDrag {
            guard end != g.start else { return }
            pendingTrackDrag = nil
            if let drag = LibraryInteraction.trackDrag(pending.board, scene: currentScene, objects: selection, end: pending.end) {
                if pending.end != nil { handle = nil }
                trackDrag = (drag.engine,drag.grab,drag.tracks,drag.anchors,pending.from)
            } else {
                // A free end has no connected graph grab; retain its ordinary handle reshape.
                updateGesture(p); return
            }
        }
        do {
            if var handle {
                if handle.stacked.count > 1,end != g.start {
                    // The stacked handle that follows the pointer best; a tie goes to the later (a radius before its corner).
                    handle.index = LibraryInteraction.handle(handle.stacked,of:handle.value,to:end)!; handle.stacked = [handle.index]; self.handle = handle
                }
                // The handle at the pointer, from the object before the drag; the object as it was when nothing changes.
                gestureEdits = try LibraryInteraction.drag(g.item,objects:g.objects,from:g.start,to:end,handle:(handle.index,handle.value))
            } else {
                // The selection moved, then mirrored (X, Y) and turned (Space) about the pointer, the grabbed point moved: mirror first.
                let turns = (gestureTurns % 4 + 4) % 4
                gestureEdits = try LibraryInteraction.drag(g.item,objects:g.objects,from:g.start,to:end)
                if gestureMirrored { gestureEdits.append(.mirror(g.item,g.objects,axis:end.x)) }
                if turns != 0 { gestureEdits.append(.rotate(g.item,g.objects,quarterTurns:turns,pivot:end)) }
                if let drag = trackDrag,let board = (library ?? state.library).items[g.item]?.board {
                    let offset = try LibraryInteraction.offset(from:g.start,to:end)
                    // G3: what moves whole but tracks (the engine places every track), then the tracks that move, go and join.
                    let whole: [LibraryObjectID]
                    if case .whole = drag.grab { whole = g.objects } else { whole = [] }
                    // A dragged segment snaps its own offset (the engine), from the pointer's.
                    var by = SchematicPoint(x:offset.x,y:offset.y)
                    let origin: ScenePoint?
                    switch drag.grab {
                    case .segment: origin = drag.from
                    case let .corner(point, _) where controls.snapMarker != nil: origin = .init(x: Double(point.x), y: Double(point.y))
                    case .corner, .whole: origin = nil
                    }
                    if let origin {
                        let target = controls.snapMarker ?? p
                        guard let raw = snapped(.init(x:target.x-origin.x,y:target.y-origin.y),grid:false) else { throw CommandError.invalidArgument("Move coordinate overflow") }; by = raw
                    }
                    // A whole grab turns with Space (U5): its carried tracks by the engine about the press (then the offset), the
                    // rest by `.rotate` about the pointer; a segment or corner drag does not turn.
                    let turn: (degrees: Double, about: SchematicPoint)? = if case .whole = drag.grab, turns != 0 { (Double(90 * turns), g.start) } else { nil }
                    let r = drag.engine.drag(drag.grab,by:by,grid:controls.snapMarker != nil ? 1 : (snap ? max(1,grid) : 1),turn:turn)
                    // A mirror keeps the rigid edits above when the drag reshapes no track outside the selection; else it is refused.
                    let carried = r.added.isEmpty && Set(r.changed.keys).union(r.removed).allSatisfy { g.objects.contains(.track(drag.tracks[$0])) }
                    if gestureMirrored, !carried { gestureMirrored = false; error = Self.mirrorFollowersRefusal }
                    if !gestureMirrored {
                        gestureEdits = try LibraryInteraction.tracks(r,item:g.item,board:board,tracks:drag.tracks,moving:whole,by:offset)
                        let rest = whole.filter { if case .track = $0 { false } else { true } }
                        if turn != nil, !rest.isEmpty { gestureEdits.append(.rotate(g.item,rest,quarterTurns:turns,pivot:end)) }
                    }
                }
            }
            // Once it moves, only the preview shows what moves or changes (G4); added tracks are previewed, not inserted (that
            // would take slots of the live tables).
            var touched = Set<LibraryObjectID>(),added: [LibraryPrimitive] = [],model = library ?? state.library
            for edit in gestureEdits {
                switch edit {
                case let .move(_,objects,_,_),let .rotate(_,objects,_,_),let .mirror(_,objects,_),let .delete(_,objects): touched.formUnion(objects)
                case let .replaceObject(_,object,_,_): touched.insert(object)
                case let .insertObject(_,value,_,_): added.append(value); continue
                default: break
                }
                model = try edit.apply(to:model)
            }
            // Back where it started, what moved before shows again and only the grabbed objects stay hidden.
            if !gestureEdits.isEmpty { hidden = touched } else if !hidden.isEmpty { hidden = Set(g.objects) }
            let item = drawn(model.items[g.item]!)
            controls.editOverlay = try previewObjects(touched.isEmpty ? Set(g.objects) : touched,in:item)
                + added.flatMap { try LibraryScene.preview($0,kind:model.kind,theme:DisplaySettings.theme,footprint:item.board).objects }
        } catch { self.error = String(describing:error); cancelGesture() }
    }
    public func endGesture(_ p: ScenePoint) {
        guard let g = gesture else { return }; updateGesture(p)
        let edits = gestureEdits,label = handle == nil ? "Move primitives" : "Edit primitive"
        guard !edits.isEmpty else { cancelGesture(); return }
        // The preview stays, the originals hidden, until the moved objects' scene is built (G4).
        controls.snapMarker = nil; settling = true; gesture = nil; gestureEdits = []; handle = nil; trackDrag = nil; pendingTrackDrag = nil
        // Joining tracks added by a track drag (G3) leave the selection as it was.
        let kept = selection
        queue.enqueue { [weak self] in
            guard let self else { return }
            if await commit(edits,base:g.base,label:label) { selection = kept.filter { primitive($0) != nil } } else { settle() }
        }
    }
    /// `ids`' objects in `item`'s scene, hole-only pads too (`PCBScene.drillOnly`): what the edit overlay draws of them.
    private func previewObjects(_ ids: Set<LibraryObjectID>,in item: EditableLibraryItem) throws -> [PCBSceneObject] {
        try LibraryScene.objects(ids,in:item,part:part,displayMode:displayMode,theme:DisplaySettings.theme)
    }
    /// Ends a selection drag; the overlay goes back to the object being placed, if any.
    public func cancelGesture() { controls.snapMarker = nil; gesture = nil; gestureEdits = []; handle = nil; trackDrag = nil; pendingTrackDrag = nil; updatePreview() }

    // MARK: Placement (editor-ux D1, D2, D5)

    /// A click (tap) while placing: the object's next point; the object is added once it has its points.
    public func click(_ p: ScenePoint) {
        if let copied = pasted {
            guard canPlace, let state = editState, let id = selectedItem, let point = interactionSnap(p) else { return }
            do {
                let grid = snap ? grid : 1, part = part, displayMode = displayMode
                let edits = try copied.placing(in: library ?? state.library, item: id, at: point, grid: grid, part: part, displayMode: displayMode)
                pasted = nil; controls.editOverlay = []; controls.show(.select)
                let label = pasteLabel
                queue.enqueue { [self] in
                    guard let current = editState else { return }
                    var edits = edits
                    // Edits queued before the click changed the item: the copy is placed on what they left (new slots).
                    if current.version != state.version {
                        do { edits = try copied.placing(in: library ?? current.library, item: id, at: point, grid: grid, part: part, displayMode: displayMode) }
                        catch { self.error = String(describing: error); return }
                    }
                    let old = objectIDs(item)
                    if await commit(edits, base: current.version, label: label) { selection = objectIDs(item).subtracting(old) }
                }
            } catch { self.error = String(describing: error) }
            return
        }
        guard tool != .select,canPlace,draft == nil else { return }
        guard let point = interactionSnap(p) else { error = "Drawing coordinates exceed the supported range."; return }
        pointer = point
        if let points = placing.click(point) { place(points) }
        updatePreview()
    }
    /// Done, a double click (tap) or a right-click: ends the object in progress, adding it when it has its points; not in edit
    /// mode (the canvas is paused, editor-ux F2).
    public func finishObject(doubleClick: Bool = false) { guard draft == nil else { return }; if let points = placing.end(clicked:doubleClick ? .now : nil) { place(points) }; updatePreview() }
    /// Esc (editor-ux F14): one press drops the object in progress unplaced, without asking, and returns to Select (the tool's
    /// change resets the placement); a complete Bezier finishes instead. It also clears the selection.
    /// In edit mode it only cancels the edits (F2).
    public func escape() {
        let phase = PerfPhase.begin("escape"); defer { phase.end() }
        findSelections = [:]; findMasks = [:]; controls.searchOverlayObjects = nil; controls.netRevision += 1
        if draft != nil { cancelEditing(); return }
        if tool == .bezier { finishObject() }
        clipboardGeneration += 1; pasted = nil; controls.editOverlay = []; controls.show(.select)
        cancelGesture(); selection = []; tool = .select
    }
    /// A right-click while placing ends the object in progress and keeps the tool; with none in progress it leaves the tool.
    public func rightClick() {
        if pasted != nil { escape(); return }
        guard tool != .select,draft == nil else { return }
        if placing.inProgress { finishObject() } else { tool = .select }
    }
    /// Space, X and Y act on a floating pin, pad or text: a quarter turn counterclockwise, or a flip; during a move drag (not a
    /// handle drag) on what moves (U5).
    public var canTurnPlacement: Bool { gesture != nil ? handle == nil : ![.select,.via].contains(tool) && placing.count == 1 && canPlace && draft == nil }
    /// Space (`quarterTurns` 1) and X/Y (`flip`, Y also two turns) while placing: the floating object and the next ones turn.
    /// During a move drag the moving selection turns and mirrors about the grabbed point, previewed at once and committed with the
    /// move as one step (as the board's floating paste, DF-1500: X toggles the mirror and negates the turn, Y is X and a half turn).
    public func turnPlacement(quarterTurns: Int = 0,flip: Bool = false) {
        guard canTurnPlacement else { return }
        if let g = gesture {
            // A refused mirror (a pad with a per-layer stack) shows its reason and the move goes on unmirrored.
            if flip, let state = editState {
                do throws(CommandError) { _ = try LibraryEdit.mirror(g.item, g.objects, axis: g.start.x).apply(to: library ?? state.library) }
                catch { self.error = if case let .refused(reason) = error { reason } else { String(describing: error) }; return }
            }
            // A segment or corner drag does not turn: a turn (Space, Y) would only wait to apply once a mirror is accepted.
            if let drag = trackDrag, quarterTurns != 0 { if case .whole = drag.grab {} else { return } }
            let before = (gestureTurns, gestureMirrored)
            if flip { gestureMirrored.toggle(); gestureTurns = quarterTurns - gestureTurns } else { gestureTurns += quarterTurns }
            gestureTurns = (gestureTurns % 4 + 4) % 4
            updateGesture(gesturePoint ?? g.rawStart)
            // A mirror refused by the drag (it reshapes tracks outside the selection) leaves the turns as they were too.
            if flip, !before.1, !gestureMirrored { (gestureTurns, gestureMirrored) = before; updateGesture(gesturePoint ?? g.rawStart) }
            return
        }
        templates[tool] = LibraryPlacement.transformedTemplate(templates[tool] ?? defaultPrimitive(tool), quarterTurns: quarterTurns, flip: flip)
        updatePreview()
    }
    /// The pointer moved over the canvas (nil: it left): the object being placed follows it.
    private func hover(_ p: ScenePoint?) {
        if p == nil { controls.snapMarker = nil }
        guard tool != .select || pasted != nil else { return }
        let point = p.flatMap { interactionSnap($0) }
        guard point != pointer else { return }
        pointer = point
        if let ended = placing.ended,ended.point != point { placing.ended = nil }
        updatePreview()
    }
    /// The edit-mode preview last built: a repeat call with the same draft, edits, document version, part, mode and display settings rebuilds nothing.
    @ObservationIgnored private var draftPreviewKey: [AnyHashable]?
    /// The canvas's edit overlay (a drag's is `updateGesture`'s): in edit mode the selected object as edited so far, in place of
    /// the original and outside the history (G5; a value that does not parse yet keeps the last preview); while placing, the
    /// object as it would be added with the pointer as its next point (a pin, pad or text floats at the pointer), with the edit
    /// mode's values so far.
    private func updatePreview() {
        if let draft, draft.object != nil, pasted == nil, gesture == nil, !settling {
            let key: [AnyHashable] = [ObjectIdentifier(draft), draft.edits, editState?.version, part, displayMode, DisplaySettings.theme, EditorSettings.solder(defaults), EditorSettings.paste(defaults)]
            guard key != draftPreviewKey else { return }
            draftPreviewKey = key
        } else { draftPreviewKey = nil }
        let span = Perf.begin("library.preview"); defer { span.end() }
        let phase = PerfPhase.begin("preview.update"); defer { phase.end() }
        if let copied = pasted, let state = editState, let id = selectedItem, let pointer {
            do {
                var library = self.library ?? state.library; library.items = library.items.forked()
                var target = library.items[id]!
                if var sheet = target.schematic { sheet.nodes = sheet.nodes.forked(); target.schematic = sheet }
                if var board = target.board {
                    board.tracks = board.tracks.forked(); board.arcs = board.arcs.forked(); board.pads = board.pads.forked()
                    board.vias = board.vias.forked(); board.fills = board.fills.forked(); board.regions = board.regions.forked(); board.texts = board.texts.forked()
                    target.board = board
                }
                try library.items.update(id, to: target)
                let old = objectIDs(target)
                let edits = try copied.placing(in: library, item: id, at: pointer, grid: snap ? grid : 1, part: part, displayMode: displayMode)
                let result = try edits.reduce(library) { try $1.apply(to: $0) }.items[id]!
                controls.editOverlay = try previewObjects(objectIDs(result).subtracting(old), in: result)
            } catch { controls.editOverlay = [] }
            return
        }
        controls.placementBox = placing.box(tool, pointer: pointer, paused: draft != nil)
        guard gesture == nil,!settling else { return }
        if let draft,let object = draft.object {
            // A conversion's new record takes a slot: staged on a fork, it is the one object the original's item lacks.
            let build = PerfPhase.begin("preview.draft-objects")
            // A pin previews with its parameters (B1797): a Visible toggle, an added row or an X/Y edit shows at once.
            let pin: SchematicNodeID? = if !draft.isMultiple, !draft.converts, case let .node(n) = object, draft.item.flatMap({ library?.items[$0] })?.schematic?.nodes[n]?.record == .pin { n } else { nil }
            func owned(_ item: EditableLibraryItem?) -> Set<LibraryObjectID> {
                guard let pin, let sheet = item?.schematic else { return [] }
                return Set(LibraryProperties.ownedParameters(pin, in: sheet).map(LibraryObjectID.node))
            }
            // An added parameter row takes a slot too: a pin also stages on a fork, so the live counter stays put.
            guard let shown = library,let base = draft.converts || pin != nil ? try? shown.forked() : shown,let model = try? draft.commands(includingParameters: pin != nil).reduce(base,{ try $1.apply(to:$0) }),
                  let id = draft.item,let item = model.items[id].map(drawn),
                  let objects = try? previewObjects(draft.isMultiple ? Set(draft.objects) : draft.converts ? objectIDs(item).subtracting(objectIDs(shown.items[id])) : owned(item).union([object]),in:item) else { preview(draft, nil); return }
            build.end(); let hide = PerfPhase.begin("preview.hide")
            hidden = draft.isMultiple ? Set(draft.objects) : owned(shown.items[id]).union([object]); preview(draft, objects)
            hide.end()
            return
        }
        hidden = []
        var points = placing.points
        if tool != .select,let pointer,placing.inProgress || placing.count == 1 { points.append(pointer) }
        // Edit mode while placing: the points its draft was made from (a click with the pointer still on it is not two).
        if draft != nil || tool == .bezier { points = (try? draftPoints(pointer)) ?? [] }
        guard !points.isEmpty,let kind = editState?.library.kind else { if !controls.editOverlay.isEmpty { controls.editOverlay = [] }; return }
        let fonts = (try? draft?.committed().fonts) ?? templateFonts[tool] ?? item?.fonts ?? [],theme = DisplaySettings.theme,footprint = item.map(drawn)?.board,typed = try? draft?.value()
        // A typed value that does not parse yet keeps the last preview on the canvas (the well shows none).
        guard draft == nil || typed != nil else { if let draft { preview(draft, nil) }; return }
        let shaped = draft.map(LibraryPrimitiveDraft.typesShape) == true ? typed.map { [$0] } : nil
        let objects = (shaped ?? (try? makePrimitive(tool,points,typed:typed)) ?? []).flatMap { primitive in
            let images: [String: Data]
            if case let .node(node) = primitive, node.record == .image, let image = imageSource { images = [node.properties["FILENAME"] ?? image.filename: image.bytes(for: node)] }
            else { images = [:] }
            return (try? LibraryScene.preview(primitive,kind:kind,fonts:fonts,part:part,displayMode:displayMode,theme:theme,footprint:footprint,images:images)).map { $0.objects + $0.drillOnly } ?? []
        }
        if let draft { preview(draft, objects) } else { controls.editOverlay = objects }
    }
    /// Adds a finished object as one undoable transaction, after those still being added.
    private func place(_ points: [SchematicPoint]) {
        do { place(try makePrimitive(tool,tool == .bezier ? PlacementSequence.smoothBezier(points) : points)) } catch { self.error = String(describing:error) }
    }
    private func place(_ primitives: [LibraryPrimitive]) {
        guard let itemID = selectedItem, !primitives.isEmpty else { return }
        let placed = primitives.lazy.compactMap(Self.designator).first
        if let placed { designator = PlacementSequence.incremented(placed) }
        let fonts = templateFonts[tool] ?? []
        let image = imageSource
        let owned = templateParameters[tool] ?? []
        var used = Set(item?.schematic.map { sheet in sheet.nodes.ids.compactMap { sheet.nodes[$0]?.uniqueID } } ?? [])
        let edits: [LibraryEdit] = primitives.map { primitive in
            if case let .node(node) = primitive, node.record == .image, let image { return .insertImage(itemID, node, bytes: image.bytes(for: node)) }
            if case let .node(node) = primitive, !owned.isEmpty, node.record.map(LibraryProperties.parameterOwners.contains) == true {
                // Each copy sits on its owner, in its part and display mode, with its own unique ID.
                let copies = owned.map { template -> SchematicNode in
                    var child = template; child.location = node.location; child.part = node.part; child.displayMode = node.displayMode
                    child.properties["UNIQUEID"] = SchematicNode.newUniqueID(avoiding: used); used.insert(child.uniqueID)
                    return child
                }
                return .insertOwned(itemID, node, owned: copies, fonts: fonts)
            }
            return .insertObject(itemID, primitive, fonts: fonts)
        }
        // Weak: a tab dropped before its turn adds nothing (a close drains the queue first).
        queue.enqueue { [weak self] in
            guard let self else { return }
            // Not added (closed, saving, refused): the next pin or pad takes its designator back.
            if !(await commit(edits,label:"Add primitive")),let placed,designator == PlacementSequence.incremented(placed) { designator = placed }
        }
    }
    /// Waits until every edit, placement and drag sent has been applied, including those sent meanwhile (a close, tests).
    public func editsApplied() async { await queue.drain() }
    private static func layer(of value: LibraryPrimitive) -> PcbLayer? { LibraryPlacement.layer(of: value) }
    private static func designator(of value: LibraryPrimitive) -> String? { LibraryPlacement.designator(of: value) }
    private var nextDesignator: String { LibraryPlacement.nextDesignator(in: item, remembered: designator) }
    @ObservationIgnored private var imageSource: SheetImage?
    public func prepareImage(_ source: SheetImage, embedded: Bool, keepAspect: Bool) {
        guard canEdit, isSchematic else { return }
        imageSource = source
        var node = source.template(embedded: embedded, keepAspect: keepAspect, uniqueName: true)
        node.part = LibraryPlacement.followView; node.displayMode = LibraryPlacement.followView
        templates[.image] = .node(node); tool = .image; controls.keyboardRequest += 1
    }
    private func defaultPrimitive(_ tool: PlacementTool) -> LibraryPrimitive {
        LibraryPlacement.defaultPrimitive(tool, schematic: isSchematic)
    }
    private func makePrimitive(_ tool: PlacementTool, _ points: [SchematicPoint], typed: LibraryPrimitive? = nil) throws -> [LibraryPrimitive] {
        try LibraryPlacement.primitives(tool, points: points, schematic: isSchematic, template: templates[tool], typed: typed,
                                        part: part, displayMode: displayMode, layer: controls.currentLayer, designator: nextDesignator, image: imageSource)
    }
}
