import CoreGraphics
import Foundation
import Observation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumEditor
import Synchronization

/// Read-only PCB tab: loads through the BoardLoad pipeline off the main actor and keeps its own canvas controls (camera, layers) and selection.
@MainActor @Observable public final class PcbViewer {
    public let tab: DocumentTab
    public let controls = CanvasControls()
    /// Rectangle select and the in-place move (`BoardEditController`), on this viewer's canvas hooks.
    public let editor: BoardEditController
    public private(set) var board: BoardLoad?
    /// The published board model, for picking and layer names.
    public private(set) var model: Board?
    public private(set) var layerNames: [PcbLayer: String] = [:]
    /// The board's own layer sets (editor-ux F11), decoded after the board shows (Board6 is read on demand).
    public private(set) var layerSets: [LayerSet] = []
    public private(set) var error: String?
    public private(set) var isLoading = true
    /// Bumped on each published board so the canvas is rebuilt; the retained camera survives (same document).
    public private(set) var revision = 0 { didSet { controls.sceneRevision = revision } }
    /// Chooser thumbnails of the shown board version; a new version brings a new cache.
    @ObservationIgnored private(set) var thumbnailCache = ThumbnailCache<ThumbnailKey>()
    struct ThumbnailKey: Hashable, Sendable { var object: ObjectRef; var layer: PcbLayer?; var palette: PCBPalette; var flipped: Bool; var pixels: Int }
    public var showing3D = false
    /// The 3D view of the version the 2D view shows.
    public let board3D = Board3DBuild()
    /// The net highlight for the 3D view: per board net slot colour (white highlight, overrides) and whether the rest is dimmed.
    public private(set) var net3D: (colors: [SIMD4<Float>], dimmed: Bool) = ([], false)
    /// The selected variant's Not Fitted bodies, hidden in 3D (the compiled project's fitting through its PCB link; main PCB
    /// only). 2D is the same in every variant, as in Altium.
    public private(set) var hiddenBodies3D: Set<UInt32> = []
    /// The selected objects (typed, of this board's document): primitives, whole components and polygon pours.
    public var selection: Set<ObjectRef> = [] {
        didSet {
            guard selection != oldValue else { return }
            if copperCycle?.shown != selection { endCopperCycle() }
            // Selected components dim the rest like the net highlight (Altium's dim/mask); other selections only tint.
            if Self.components(oldValue) != Self.components(selection) { let p = PerfPhase.begin("pcb.selection.overlay"); applyOverlay(); p.end() }
            let p = PerfPhase.begin("pcb.selection.highlight"); refreshHighlight(); p.end()
        }
    }
    /// Tab on selected copper (editor-ux B7): the selection it started from, the level shown (0 that selection, 1 the connected
    /// track run, 2 all touching copper), the uncertain contacts left out and the selection it set; any other change ends it.
    public private(set) var copperCycle: (seed: Set<ObjectRef>, level: Int, uncertain: Int, shown: Set<ObjectRef>)?
    @ObservationIgnored private var copperTask: Task<Void, Never>?
    /// The level the latest Tab asked for while its answer is pending: quick presses step from it, not from the level shown.
    @ObservationIgnored private var copperRequest: (seed: Set<ObjectRef>, level: Int)?
    /// The cycle's answers by level, for its seed on the shown version (any other selection or version ends the cycle and
    /// clears them), so Shift-Tab and cycling back reuse them.
    @ObservationIgnored private var copperResults: [Int: PCBCopperConnectivity.Result] = [:]
    private func endCopperCycle() { copperCycle = nil; copperRequest = nil; copperTask?.cancel(); copperResults = [:] }
    /// Show on board (rule editor): these objects in their layer colours and the rest dimmed, as for selected components.
    /// View state only, never saved; empty shows the board as usual.
    public var ruleHighlight: Set<ObjectRef> = [] { didSet { if ruleHighlight != oldValue { applyOverlay() } } }
    /// Show Vias on Board (Layer Stack Drills): the net highlight's colours and overrides give way, so only the vias stay lit;
    /// cleared with the highlight, which restores them.
    public var suppressesNetColors = false { didSet { if suppressesNetColors != oldValue { applyOverlay() } } }
    /// The pick chooser's hovered or keyed row (editor-ux B7): drawn like the selection without joining it; nil when it closes.
    @ObservationIgnored private var pickPreview: ObjectRef? { didSet { if pickPreview != oldValue { refreshHighlight() } } }
    /// What Zoom to Selection frames for the rule highlight or violation markers (Show on Board's first violation), without a selection or net.
    public var ruleFrame: CGRect? { didSet { if ruleFrame != oldValue { refreshHighlight() } } }
    /// Called after the user changes the selection (click, Escape), not when cross-select mirrors one in.
    @ObservationIgnored public var onSelect: (@MainActor () -> Void)?
    /// Cross-select from a schematic: the PCB component (unique ID, else designator) to select once the board is loaded.
    @ObservationIgnored private var mirrored: [BomTable.DesignSelection.Component]?
    /// The project's net highlight and colours (view state, set by BoardViewModel), resolved against this board on each change.
    public var netStyle = NetStyle() { didSet { resolveNets() } }
    /// The highlighted net's scene objects on every layer; drawing, framing and clicks filter by the shown layers.
    @ObservationIgnored private var netIndices: [Int] = []
    /// The highlighted and overridden nets' scene objects in their colours (the net part of the canvas overlay).
    @ObservationIgnored private var netObjectColors: [SceneIdentity: SceneColor] = [:]
    /// The same objects recoloured (images left out), found in the one scan of `resolveNets`: the canvas draws these as supplied.
    @ObservationIgnored private var netLitObjects: [PCBSceneObject] = []
    /// A probe tile's layer, shown alone once the board is loaded.
    @ObservationIgnored private var soloLayer: PcbLayer?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored public var input3DCheckpoint: (@MainActor () async -> Void)?
    /// Test seam of the board-ring load: awaited before its input is read; a throw fails that load.
    @ObservationIgnored public var ringsCheckpoint: (@MainActor () async throws -> Void)?
    /// Test seam of the board-ring load: awaited after the rings are computed, before the revision check and publication.
    @ObservationIgnored public var ringsPublishCheckpoint: (@MainActor () async -> Void)?
    public private(set) var project: ProjectSession

    /// Loads the tab's PCB through the project's shared document session.
    public init(tab: DocumentTab, project: ProjectSession) {
        self.project = project
        self.tab = tab
        editor = BoardEditController(tab: tab)
        // drc-view U2: a click on a single violation's bubble focuses it.
        controls.onFocusViolation = { [weak self] key in self?.focusViolation(key) }
        controls.onPick = { [weak self] point, ticksPerPixel, extend in
            let span = Perf.begin("pcb.pick"); defer { span.end() }
            guard let self, let picker = self.board?.picker else { return [] }
            let extend = extend || self.editor.extendSelection
            // What is on the current layer wins; the chooser lists only those (editor-ux B7).
            let hidden = self.controls.undrawn(self.layers), through = self.controls.undrawn(self.layers, multiLayer: true)
            let spot = PickSpot(picker.candidates(at: point, tolerance: ticksPerPixel * 4, hidden: hidden, multiLayerHidden: through,
                                                  current: self.controls.currentLayer, layerName: self.name(of:)).map { ($0, $0.exact) })
            // A click off the highlighted net clears it; on one of its primitives the highlight stays.
            if !self.netStyle.highlighted.isEmpty,
               !SceneHit.hitsAny(picker.scene, self.netIndices, hidden: hidden, multiLayerHidden: through, at: point, tolerance: ticksPerPixel * 4) {
                self.controls.onClearHighlight?()
            }
            // F5: the object whose ink is under the point (current layer first), or the only one, selects directly (Shift or
            // Command toggles it in the selection); a near miss on several goes to the chooser, clearing the selection unless
            // extending it. A double-click on a spot of several lists them all (`spotChoices`).
            // Rows name this board version's objects: once another is published (the canvas closes the chooser) they do nothing.
            let current = self.controls.currentLayer, palette = self.controls.palette, flipped = self.controls.flipped, shown = self.revision, draw = Self.thumbnails
            let cache = self.thumbnailCache
            let rows = spot.doubleClickChooser.map { c in
                var choice = PickChoice(title: c.title) { [weak self] in if self?.revision == shown { self?.select(c.object, extending: extend) } }
                choice.icon = objectKindSymbol(String(c.title.prefix { $0 != " " }))
                choice.highlight = { [weak self] on in if let self { pickPreview = on && revision == shown ? c.object : nil } }
                if let draw {
                    choice.thumbnail = {
                        let key = ThumbnailKey(object: c.object, layer: current, palette: palette, flipped: flipped, pixels: PickChoice.thumbnailPixels)
                        return await PickThumbnails.shared.render {
                            cache.image(for: key) { Self.thumbnail([c.object], picker: picker, current: current, palette: palette, flipped: flipped, pixels: PickChoice.thumbnailPixels, draw: draw) }
                        }
                    }
                }
                return choice
            }
            self.controls.spotChoices = rows
            guard !spot.chooser.isEmpty else { self.select(spot.direct?.object, extending: extend); return [] }
            if !extend { self.select(nil) }
            return rows
        }
        controls.onDeselect = { [weak self] in self?.select(nil) }
        editor.install(on: self)
        controls.onHiddenLayers = { [weak self] in if self?.netIndices.isEmpty == false { self?.refreshHighlight() } }
        controls.onOpacity = { [weak self] in if let self, !Self.components(self.selection).isEmpty || !self.ruleHighlight.isEmpty { self.applyOverlay() } }
        controls.onPalette = { [weak self] in self?.resolveNets(); self?.refreshBoardRings() }
        #if DEBUG
        // Screenshots: -show3D YES opens PCB tabs in 3D.
        showing3D = EditorSettings.store.bool(forKey: "show3D")
        #endif
        load()
    }

    /// Loads the board's current version (again after each publication of a new one): the 2D board is replaced in place
    /// (camera, layers and selection kept), and a 3D view built from an older version is replaced when ready.
    public func load() {
        cancelBoardLoad()
        let run = generation, url = URL(filePath: tab.path), project = project
        isLoading = true
        task = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let loaded = try await BoardLoad.load(url, project: project)
                try Task.checkCancellation()
                await self?.publish(run, loaded)
            } catch is CancellationError {
            } catch {
                await self?.fail(run, error)
            }
        }
    }

    #if DEBUG
    /// -pcbClicks: each point (mil, board coordinates) through the canvas click's pick handler once the board is loaded, `repeat` rounds, `delay` ms apart.
    /// A multi-object hit opens no chooser (the hook does not emulate it).
    public func debugClicks(_ spec: String, repeat rounds: Int, delay: Int) async {
        for _ in 0..<600 where board == nil || isLoading { try? await Task.sleep(for: .milliseconds(50)) }
        let points = spec.split(separator: ";").compactMap { s -> ScenePoint? in
            let xy = s.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            return xy.count == 2 ? ScenePoint(x: xy[0] * 10_000, y: xy[1] * 10_000) : nil
        }
        for _ in 0..<max(rounds, 1) {
            for point in points {
                _ = controls.onPick?(point, controls.ticksPerPoint > 1 ? controls.ticksPerPoint : 5_000, false)
                try? await Task.sleep(for: .milliseconds(delay))
            }
        }
    }
    #endif

    /// Project-only edits retain the board and camera; only changed text parameters need a new scene.
    public func rebind(to project: ProjectSession) {
        let needsScene = board == nil || isLoading || self.project.parameters != project.parameters
        cancelBoardLoad()
        self.project = project
        isLoading = false
        if needsScene { load() }
    }

    /// A user selection, reported for cross-select: replaces the selection (nil clears it), or with `extending` toggles one
    /// object in it (nil keeps it).
    public func select(_ object: ObjectRef?, extending: Bool = false) {
        let span = Perf.begin("pcb.select"); defer { span.end() }
        mirrored = nil
        if !extending { selection = object.map { [$0] } ?? [] }
        else if let object { if selection.contains(object) { selection.remove(object) } else { selection.insert(object) } }
        else { return }
        onSelect?()
    }

    /// A rectangle's objects, reported for cross-select: replaces the selection, or with `extending` adds them to it.
    public func select(_ objects: Set<ObjectRef>, extending: Bool) {
        mirrored = nil
        selection = extending ? selection.union(objects) : objects
        onSelect?()
    }

    /// Whether Tab cycles connected copper rather than opening Properties: the 2D view's selection holds copper or a pour, in
    /// Select (with a placement tool active Tab is the tool's properties, `BoardEditController.toggleEditing`).
    public var tabCyclesCopper: Bool {
        guard !showing3D, editor.tool == .select, let picker = board?.picker else { return false }
        return selection.contains { PCBCopperConnectivity.isCopper($0, in: picker) }
    }

    /// Tab (`step` 1) or Shift-Tab (-1): the next or previous level from the cycle's seed, by the shared session query off the
    /// main actor; an answer for another board version, or once the selection changed meanwhile, is dropped.
    public func cycleCopper(by step: Int) {
        guard let picker = board?.picker else { return }
        // The seed is the selection's copper (a component or other object selected with it is left behind).
        let seed = copperRequest?.seed ?? copperCycle?.seed ?? selection.filter { PCBCopperConnectivity.isCopper($0, in: picker) }, before = selection
        let level = ((copperRequest?.level ?? copperCycle?.level ?? 0) + step + 3) % 3
        copperTask?.cancel(); copperRequest = nil
        guard let depth = PCBCopperConnectivity.Level(rawValue: level) else {
            copperCycle = (seed, 0, 0, seed); selection = seed; onSelect?(); return
        }
        if let found = copperResults[level] { showCopper(found, seed: seed, level: level, step: step); return }
        copperRequest = (seed, level)
        let project = project, path = tab.path
        copperTask = Task { [weak self] in
            guard let found = try? await project.connectedCopper(at: path, from: seed, level: depth), !Task.isCancelled,
                  let self, board?.version == found.version, selection == before else { return }
            showCopper(found.value, seed: seed, level: level, step: step)
        }
    }

    private func showCopper(_ found: PCBCopperConnectivity.Result, seed: Set<ObjectRef>, level: Int, step: Int) {
        let shown = found.objects.union(seed), same = shown == (copperCycle?.shown ?? seed)
        copperRequest = nil; copperCycle = (seed, level, found.uncertain, shown); copperResults[level] = found
        // A level that selects what is already shown is skipped: Tab goes on to the next one (Shift-Tab the previous).
        if same { cycleCopper(by: step); return }
        selection = shown; onSelect?()
    }

    /// Cross-select: selects the PCB component matching a schematic part's (unique ID first, then designator), now or once the
    /// board is loaded; nil clears the selection.
    public func mirror(_ component: (uniqueID: String?, designator: String)?) {
        mirror(components: component.map { [.init(uniqueID: $0.uniqueID, designator: $0.designator)] } ?? [])
    }

    public func mirror(components: [BomTable.DesignSelection.Component]) {
        mirrored = components
        guard let model else { if components.isEmpty { selection = [] }; return }
        mirrored = nil
        let c = model.components.columns, live = Array(model.components.ids)
        selection = Set(components.compactMap { key in
            let match = key.uniqueID.flatMap { id in id.isEmpty ? nil : live.first { c.uniqueID[Int($0.slot)] == id } }
                ?? live.first { c.designator[Int($0.slot)].caseInsensitiveCompare(key.designator) == .orderedSame }
            return match.map { ObjectRef.component($0) }
        })
    }

    /// The selected component as cross-select names it (its unique ID and designator), when the selection holds exactly one.
    public var selectedComponent: (uniqueID: String?, designator: String)? {
        let components = Self.components(selection)
        guard components.count == 1, let slot = components.first, let model else { return nil }
        let c = model.components.columns
        return (c.uniqueID[Int(slot)].isEmpty ? nil : c.uniqueID[Int(slot)], c.designator[Int(slot)])
    }

    /// What Show in Design opens for a PCB selection: the components' physical references, or the nets of net objects
    /// (copper, pads, vias, polygons), as the shared probe queries name them in `compiled`; else why not.
    public enum DesignTarget: Equatable { case parts([String]), nets([String]), unavailable(String) }

    /// Every selected object must resolve in the compile: a component by its unique ID (else designator), a net object by its
    /// net, a net-less primitive by its owning component. Components and nets together, a free net-less primitive, an object
    /// gone from `board` or one the compile does not know (a stale or other board) disable it with the reason.
    public nonisolated static func designTarget(_ selection: Set<ObjectRef>, in board: Board, compiled: CompiledProject) -> DesignTarget {
        guard !selection.isEmpty else { return .unavailable("Nothing is selected.") }
        let c = board.components.columns, none = UInt32.max
        let byID = Dictionary(compiled.components.compactMap { part in part.pcbUniqueID.flatMap { $0.isEmpty ? nil : ($0, part.reference) } }, uniquingKeysWith: { a, _ in a })
        let known = Set(compiled.components.map { $0.reference.uppercased() } + (compiled.pcb?.components.map { $0.designator.uppercased() } ?? []))
        func part(_ slot: UInt32) -> String? {
            let id = c.uniqueID[Int(slot)], designator = c.designator[Int(slot)]
            return byID[id] ?? (known.contains(designator.uppercased()) ? designator : nil)
        }
        var parts: [String] = [], nets: [String] = []
        for object in selection {
            var net = none, component = none
            switch object {
            case let .component(id):
                guard board.components.contains(id) else { return .unavailable("The selection changed; select it again.") }
                component = id.slot
            case let .polygon(id):
                guard board.polygons.contains(id) else { return .unavailable("The selection changed; select it again.") }
                net = board.polygons.columns.net[Int(id.slot)]
            case let .primitive(document, ref):
                let table = board.primitiveTables[Int(ref.kind.rawValue)].table
                guard document == board.document, table.isLive(Int(ref.slot)) else { return .unavailable("The selection changed; select it again.") }
                net = table.header.net[Int(ref.slot)]; component = table.header.component[Int(ref.slot)]
            case .dimension: break // no net, no component
            case .schematic: return .unavailable("The selection changed; select it again.")
            }
            if net != none, Int(net) < board.nets.columns.name.count { nets.append(board.nets.columns.name[Int(net)]); continue }
            guard component != none else { return .unavailable("A selected object has no net and no component.") }
            guard let reference = part(component) else { return .unavailable("\(c.designator[Int(component)]) is not in the compiled design.") }
            parts.append(reference)
        }
        if !parts.isEmpty && !nets.isEmpty { return .unavailable("Select only components or only net objects.") }
        if !parts.isEmpty { return .parts(Array(Set(parts)).sorted(by: CompiledProject.natural)) }
        let names = Array(Set(nets)).sorted(by: CompiledProject.natural)
        // One net probes as Probe Net does (a PCB-only net too); several merge only compiled nets, so each must be one.
        let missing = names.count == 1 ? names.filter { compiled.netName($0) == nil } : names.filter { !compiled.hasNet(named: $0) }
        if let first = missing.first { return .unavailable("Net \(first) is not in the compiled design.") }
        return .nets(names)
    }

    /// Shows only a probe tile's copper layer and frames the highlighted net on it (now, or when the board arrives).
    public func showProbe(on layer: PcbLayer) {
        select(nil); soloLayer = layer; focusProbeLayer(); controls.focus += 1
    }

    /// Only the probed layer shown, and current (the layer rail's Show All restores the rest).
    private func focusProbeLayer() {
        guard let layer = soloLayer, board != nil else { return }
        soloLayer = nil
        controls.hiddenLayers = PCBViewState.hiddenLayers(showingOnly: [layer], of: layers, copper: model?.copperLayers ?? []); controls.currentLayer = layer
    }

    /// Highlighted net in the palette's highlight colour (white in 3D), overridden nets in their colour, the rest faded toward the
    /// background while a net is highlighted.
    /// Matched by PCB net name on this board's scene objects, so every PCB of the project resolves, the main one or not.
    private func resolveNets() {
        let style = netStyle
        func names(_ net: String) -> Set<String> { style.compiled?.pcbNetNames(net, compiledBoard: style.compiledBoard) ?? [net.uppercased()] }
        let highlighted = style.rawPCBHighlight ? Set(style.highlighted.map { $0.uppercased() }) : Set(style.highlighted.flatMap(names))
        let overrides = style.colors.map { (names($0.key), $0.value) }
        var netColor: [NetID: SceneColor] = [:], highlightNets = Set<NetID>(), lit = Set<NetID>()
        if let model, highlighted.count + overrides.count > 0 {
            for id in model.nets.ids {
                guard let name = model.nets[id]?.name.uppercased() else { continue }
                if highlighted.contains(name) { highlightNets.insert(id); lit.insert(id); netColor[id] = SceneColor(red: 1, green: 1, blue: 1, alpha: 0.9) }
                for (names, color) in overrides where names.contains(name) { netColor[id] = color; lit.remove(id) }
            }
        }
        var colors3D = [SIMD4<Float>](repeating: .zero, count: (netColor.keys.map(\.slot).max().map { Int($0) + 1 }) ?? 0)
        for (net, color) in netColor { colors3D[Int(net.slot)] = SIMD4(color.red, color.green, color.blue, 1) }
        net3D = (colors3D, !style.highlighted.isEmpty)
        let h = controls.palette.highlight
        for net in lit { netColor[net] = SceneColor(red: h.x, green: h.y, blue: h.z, alpha: 0.9) }
        let hidden = style.compiledBoard ? model.flatMap { style.compiled?.notFittedBodies(on: $0) } ?? [] : []
        if hidden != hiddenBodies3D { hiddenBodies3D = hidden }
        var colors: [SceneIdentity: SceneColor] = [:]
        netIndices = []
        var litObjects: [PCBSceneObject] = []
        if !netColor.isEmpty, let scene = board?.scene {
            // One plain loop over the buffer: Debug runs Range/enumerated through generic witnesses (805k objects).
            scene.objects.withUnsafeBufferPointer { objects in
                var i = 0
                while i < objects.count {
                    if let net = objects[i].net, let color = netColor[net] {
                        colors[objects[i].identity] = color
                        if highlightNets.contains(net) { netIndices.append(i) }
                        if case .image = objects[i].geometry {} else { var o = objects[i]; o.color = color; litObjects.append(o) }
                    }
                    i += 1
                }
            }
        }
        netLitObjects = litObjects
        netObjectColors = colors
        applyOverlay()
        refreshHighlight()
    }

    /// The selection carried into a new version: kept while the board is edited (its IDs name the same objects), pruned of
    /// objects that are gone. A board replaced by its reparse (a rebasing save, same document: the kept records in slot order,
    /// then the appended ones, so slots 0..n-1 in record order) maps each object by its live ordinal in its table, when that
    /// table's live count is unchanged (else the object is dropped); a mapped object is kept only when it is the same object (same row but for renumbered IDs; component designator and position; polygon name and layer; dimension record), else it is dropped, as undo across a save publishes another lineage. Another document clears.
    public nonisolated static func reconciled(_ selection: Set<ObjectRef>, from old: Board?, to new: Board) -> Set<ObjectRef> {
        guard let old else { return [] }
        guard new.isVersion(of: old) else { return rebased(selection, from: old, to: new) }
        return selection.filter { object in
            switch object {
            case let .primitive(document, ref): document == new.document && new.primitiveTables[Int(ref.kind.rawValue)].table.isLive(Int(ref.slot))
            case let .component(id): new.components.contains(id)
            case let .polygon(id): new.polygons.contains(id)
            case let .dimension(id): id.document == new.document && new.isDimensionLive(id.slot)
            case .schematic: false
            }
        }
    }

    private nonisolated static func rebased(_ selection: Set<ObjectRef>, from old: Board, to new: Board) -> Set<ObjectRef> {
        guard old.document == new.document else { return [] }
        let oldTables = old.primitiveTables, newTables = new.primitiveTables
        // Old live slot -> new live slot at the same ordinal, per table with selected objects (empty when the counts differ).
        // ponytail: one O(n) pass per such table per rebase; a sorted slot array + binary search if a 1M-row table matters.
        var maps: [String: [UInt32: UInt32]] = [:]
        func slot(_ key: String, _ slot: UInt32, _ oldCount: Int, _ oldLive: (Int) -> Bool, _ newCount: Int, _ newLive: (Int) -> Bool) -> UInt32? {
            if maps[key] == nil {
                let a = (0..<oldCount).filter(oldLive), b = (0..<newCount).filter(newLive)
                maps[key] = a.count == b.count ? Dictionary(uniqueKeysWithValues: zip(a, b).map { (UInt32($0), UInt32($1)) }) : [:]
            }
            return maps[key]?[slot]
        }
        // The same object: the row equal but for the net, polygon and component IDs (a structural save renumbers them), and for the
        // pool indices (stack, contours, outline) a reparse renumbers: those compare by content, as `PcbDocument.samePrimitives`.
        func same<S: RowStorage>(_ o: Table<S>, _ a: UInt32, _ n: Table<S>, _ b: UInt32, pools: (inout S.Row) -> Void = { _ in }, content: (S.Row, S.Row) -> Bool = { _, _ in true }) -> Bool where S.Row: PrimitiveRow & Hashable {
            func row(_ t: Table<S>, _ s: UInt32) -> S.Row { t.columns.row(at: Int(s), document: t.document) }
            let x = row(o, a), y = row(n, b)
            func key(_ r: S.Row) -> S.Row { var r = r; r.header.net = nil; r.header.polygon = nil; r.header.component = nil; pools(&r); return r }
            return key(x) == key(y) && content(x, y)
        }
        func points(_ r: Range<UInt32>, _ board: Board) -> [[ContourPoint]]? { r.upperBound <= UInt32(board.contours.count) ? r.map { Array(board.contours[$0]) } : nil }
        // A row not read from a file has no layer byte: equal to the reopened one.
        func bytes(_ a: UInt8?, _ b: UInt8?) -> Bool { a == nil || b == nil || a == b }
        func stack(_ p: Pad, _ board: Board) -> PadStack? { p.stack.flatMap { board.padStacks.indices.contains(Int($0)) ? board.padStacks[Int($0)] : nil } }
        func samePrimitive(_ k: Int, _ a: UInt32, _ b: UInt32) -> Bool {
            switch k {
            case 0: same(old.tracks, a, new.tracks, b)
            case 1: same(old.arcs, a, new.arcs, b)
            case 2: same(old.pads, a, new.pads, b, pools: { $0.stack = nil }) { stack($0, old) == stack($1, new) }
            case 3: same(old.vias, a, new.vias, b)
            case 4: same(old.fills, a, new.fills, b)
            case 5: same(old.regions, a, new.regions, b, pools: { $0.contours = 0..<0; $0.layerByte = nil }) {
                bytes($0.layerByte, $1.layerByte) && points($0.contours, old) != nil && points($0.contours, old) == points($1.contours, new)
            }
            case 6: same(old.shapeBasedRegions, a, new.shapeBasedRegions, b, pools: { $0.outline = 0; $0.holes = 0..<0; $0.layerByte = nil }) { r, q in
                bytes(r.layerByte, q.layerByte) && points(r.holes, old) != nil && points(r.holes, old) == points(q.holes, new)
                    && r.outline < UInt32(old.shapeOutlines.count) && q.outline < UInt32(new.shapeOutlines.count) && old.shapeOutlines[r.outline] == new.shapeOutlines[q.outline]
            }
            case 7: same(old.texts, a, new.texts, b)
            default: same(old.bodies, a, new.bodies, b, pools: { $0.contours = 0..<0; $0.layerByte = nil }) {
                bytes($0.layerByte, $1.layerByte) && points($0.contours, old) != nil && points($0.contours, old) == points($1.contours, new)
            }
            }
        }
        return Set(selection.compactMap { object -> ObjectRef? in
            switch object {
            case let .primitive(document, ref):
                let k = Int(ref.kind.rawValue), o = oldTables[k].table, n = newTables[k].table
                guard document == new.document, let s = slot("p\(k)", ref.slot, o.slotCount, o.isLive, n.slotCount, n.isLive), samePrimitive(k, ref.slot, s) else { return nil }
                return .primitive(document, PrimitiveRef(ref.kind, s))
            case let .component(id):
                guard id.document == new.document, let s = slot("c", id.slot, old.components.slotCount, old.components.isLive, new.components.slotCount, new.components.isLive),
                      let mapped = ComponentID(new.document, s), let c = old.components[id], let d = new.components[mapped],
                      c.designator == d.designator, c.x == d.x, c.y == d.y else { return nil }
                return .component(mapped)
            case let .polygon(id):
                guard id.document == new.document, let s = slot("g", id.slot, old.polygons.slotCount, old.polygons.isLive, new.polygons.slotCount, new.polygons.isLive),
                      let mapped = PolygonID(new.document, s), let p = old.polygons[id], let q = new.polygons[mapped],
                      p.name == q.name, p.layer == q.layer else { return nil }
                return .polygon(mapped)
            case let .dimension(id):
                guard id.document == new.document, let s = slot("d", id.slot, old.dimensionRecords.count, { old.isDimensionLive(UInt32($0)) }, new.dimensionRecords.count, { new.isDimensionLive(UInt32($0)) }),
                      let mapped = DimensionID(new.document, s), old.dimensionRecords[Int(id.slot)] == new.dimensionRecords[Int(s)] else { return nil }
                return .dimension(mapped)
            case .schematic: return nil
            }
        })
    }

    /// The selected components' board slots.
    private static func components(_ selection: Set<ObjectRef>) -> Set<UInt32> {
        Set(selection.compactMap { if case let .component(id) = $0 { id.slot } else { nil } })
    }

    /// The canvas overlay: with a highlighted net or selected components everything else is faded toward the background
    /// (Altium's dim/mask), then the net is painted again in its colours and the components (every primitive they own, on
    /// every layer) in their own layer colours. Colour overrides alone dim nothing.
    private func applyOverlay() {
        var colors = suppressesNetColors ? [:] : netObjectColors
        let components = Self.components(selection).union(Self.components(ruleHighlight))
        let primitives = Set(ruleHighlight.compactMap { if case let .primitive(_, ref) = $0 { ref } else { nil } })
        if !components.isEmpty || !primitives.isEmpty, let picker = board?.picker {
            // DF-811: only the owned and highlighted rows' objects (the picker's owner index), not a pass over the scene.
            // DF-971: the palette read once and each layer's colour once, not per object (1,585 components' objects).
            let palette = controls.palette, opacity = controls.opacity
            var shades: [PcbLayer: SceneColor] = [:]
            // DF-971: each row's first object only (the colour is per row, the first object's layer), not its every object.
            let owned = picker.objects(ownedBy: components, rows: primitives, first: true)
            for object in owned where colors[object.identity] == nil {
                guard let layer = object.layer.pcb else { continue }
                // Through-hole pads and vias in the Multi-Layer colour, as the board draws them.
                let drawn = object.multiLayer ? PCBViewState.multiLayer : layer
                if shades[drawn] == nil { let c = palette.color(for: drawn, opacity: opacity); shades[drawn] = SceneColor(red: c.x, green: c.y, blue: c.z, alpha: c.w) }
                colors[object.identity] = shades[drawn]
            }
        }
        controls.netColors = colors
        // Net-only overlay: the objects found by `resolveNets` are drawn as supplied (no rescan of the scene).
        controls.netOverlayObjects = components.isEmpty && primitives.isEmpty && !suppressesNetColors && !netLitObjects.isEmpty ? netLitObjects : nil
        controls.netDim = (netStyle.highlighted.isEmpty || suppressesNetColors) && components.isEmpty && primitives.isEmpty ? nil : controls.palette.dim
        controls.netRevision += 1
    }

    func refreshHighlight() {
        controls.highlightNet = selection.isEmpty && !netIndices.isEmpty
        controls.selection = selectionOverlay()
        controls.highlight = controls.selection.map { $0.bounds }.flatMap { b in b.isEmpty ? nil : CGPath(rect: CGRect(x: b.minX, y: b.minY, width: b.width, height: b.height), transform: nil) }
            ?? ruleFrame.map { CGPath(rect: $0, transform: nil) } ?? netFrame()
    }

    public func waitUntilLoaded() async {
        while let task {
            let run = generation; await task.value
            if generation == run { return }
        }
    }
    /// Cancels the load (tab closed, or a newer version to load). ponytail: the shared document session and its derived scene
    /// are not cancelled (other tabs and Net Probe share them); the closed tab's answer is discarded.
    /// A reload keeps the ring load (same-revision reloads publish nothing new); closing the viewer drops it and any absorbed replay.
    private func cancelBoardLoad() { task?.cancel(); task = nil; generation += 1 }
    public func cancel() {
        cancelBoardLoad()
        ringsTask?.cancel(); ringsTask = nil; ringsAbsorbed = false; ringsLoading = 0
        liveTask?.cancel(); liveTask = nil
    }

    /// The Show on Board markers whose objects are all rows (`BoardEditController.row`) unchanged from `old` to `new`; a marker of
    /// a component, polygon or region, or with no objects, goes. Row equality, not the live state's keys: Show on Board marks a
    /// rule draft's Test, which the live state (the saved rules) does not hold. Live markers are replaced by key from the new
    /// version's live state (`refreshLiveCheck`).
    nonisolated static func kept(_ markers: [ViolationMarker], from old: Board, to new: Board) -> [ViolationMarker] {
        markers.filter { marker in
            !marker.objects.isEmpty && marker.objects.allSatisfy { object in
                guard case let .primitive(document, ref) = object, document == new.document,
                      let row = BoardEditController.row(ref, in: old) else { return false }
                return BoardEditController.row(ref, in: new) == row
            }
        }
    }

    /// DF-820: the badges of the pours that need a repour, for the shown version (none without an editing session).
    /// ponytail: the pours come from the session's current version; a newer one's list is set again on its own publish.
    private func refreshRepourBadges(_ loaded: BoardLoad) {
        guard let constraints = editor.constraints else { controls.repourBadges = []; return }
        Task { [weak self] in
            let pours = await constraints.repourPours()
            guard let self, board?.version == loaded.version else { return }
            controls.repourBadges = PcbConstraintsModel.repourCorners(pours, in: loaded.model)
        }
    }

    /// The live rule check of the shown version (batch D, like Altium's Online DRC): off without an editing session, checking
    /// while the state of the shown version builds (the first pass starts when the tab opens, in the background), then the
    /// number of violations it marks.
    public enum LiveCheck: Equatable, Sendable { case off, checking, done(violations: Int) }
    public private(set) var liveCheck = LiveCheck.off
    /// The board tab's status text for the live check: "Checking rules..." while it builds, the marked count when there are
    /// any, "No rule violations" at 0 after a manual run (Tools > Design Rule Check, DF-1109), nil otherwise.
    public var liveCheckText: String? { Self.liveCheckText(liveCheck, ranManually: ranCheckManually) }
    static func liveCheckText(_ state: LiveCheck, ranManually: Bool) -> String? {
        switch state {
        case .off: nil
        case .done(violations: 0): ranManually ? "No rule violations" : nil
        case .checking: "Checking rules..."
        case let .done(n): "\(n.formatted()) rule violation\(n == 1 ? "" : "s")"
        }
    }
    /// A manual run showed this version's result: zero shows as text until the next version publishes.
    public private(set) var ranCheckManually = false
    /// Tools > Design Rule Check: a full pass of the shown version, also with Online DRC off (the markers then stay until the
    /// next publish clears them).
    public func runDesignRuleCheck() {
        guard let loaded = board else { return }
        ranCheckManually = true
        refreshLiveCheck(loaded, full: true)
    }
    @ObservationIgnored private var liveTask: Task<Void, Never>?
    /// The board's Online DRC switch, on by default. Off: no live check runs and the live markers and status clear; back on:
    /// the shown version is checked at once.
    public var liveCheckEnabled = true {
        didSet { if liveCheckEnabled != oldValue, let loaded = board { refreshLiveCheck(loaded) } }
    }
    /// Waits for the live check of the shown version (tests and perf phases).
    public func liveChecked() async { while let task = liveTask { await task.value; if liveTask == task { return } } }

    /// The live check of `loaded`, off the main actor: the session's state (advanced from the last one, or its full pass), the
    /// markers by key without a stale pour's (Q2) and the broken nets' ratsnest built on a detached task, then shown when the
    /// tab still shows that version; a state of another version is dropped (latest wins: the next publish asks again).
    private func refreshLiveCheck(_ loaded: BoardLoad, full: Bool = false) {
        liveTask?.cancel(); liveTask = nil
        editor.liveState = nil
        guard liveCheckEnabled || full, let constraints = editor.constraints else {
            liveCheck = .off; controls.liveMarkers = []; controls.ratsnest = []; showViolations(RuleViolationList()); return
        }
        liveCheck = .checking
        let names = layerNames
        liveTask = Task { [weak self] in
            guard let (version, state) = await (full ? constraints.fullCheck() : constraints.liveCheck()), version == loaded.version, !Task.isCancelled else { return }
            let pours = Set(await constraints.repourPours())
            let shown = await Task.detached(priority: .utility) {
                let c = state.connectivity
                // drc-view U4: the Rules To Check list of the state (online, or the batch one after Tools > Design Rule Check).
                let live = ViolationMarker.liveViolations(state.reportedViolations, on: state.board, hiding: pours)
                // drc-view: the sidebar's list from the same violations as the markers, once per published state, with the
                // waived ones behind its Show filter (drc-final W1; never marked on the canvas).
                let list = RuleViolationList(live, waived: state.reportedWaived, rules: state.rules, board: state.board) { layer in
                    names[layer].flatMap { $0.isEmpty ? nil : $0 } ?? String(format: "Layer 0x%08X", layer.rawValue)
                }
                let rules = state.rules
                return (markers: live.map { ViolationMarker($0, kind: rules.indices.contains($0.key.rule) ? rules[$0.key.rule].kind : "") }, ratsnest: c.brokenRatsnest(), list: list)
            }.value
            guard let self, !Task.isCancelled, board?.version == version else { return }
            controls.liveMarkers = shown.markers; controls.ratsnest = shown.ratsnest; editor.liveState = state
            liveCheck = .done(violations: shown.markers.count); checkedAt = Date()
            showViolations(shown.list)
        }
    }

    // MARK: - Rule Violations (drc-view U1)

    /// The sidebar's list of the shown version's live violations (empty while none is published).
    public private(set) var violationList = RuleViolationList()
    /// The sidebar's search and filter chips; `shownViolations` follows them.
    public var violationFilter = RuleViolationList.Filter() { didSet { if violationFilter != oldValue { shownViolations = violationList.filtered(violationFilter) } } }
    /// `violationList` narrowed by `violationFilter`: the sidebar's groups and the navigation order of Previous and Next.
    public private(set) var shownViolations: [RuleViolationList.Group] = []
    /// The Rule Violations sidebar (View > Rule Violations, the status bar's count capsule): view state, hidden by default.
    /// Hiding it by any path leaves the violation mode (`leaveViolationMode`), so the board is never left dimmed.
    public var showsViolations = false { didSet { if !showsViolations { focusViolation(nil) } } }
    /// When the last live check of the shown version finished ("Checked 2 min ago").
    public private(set) var checkedAt: Date?
    /// The focused violation (the strip's, lit on the canvas); lane U2 draws its beacon from `focusedRow`.
    public private(set) var focusedViolation: RuleViolationList.Key?
    public var focusedRow: RuleViolationList.Row? { focusedViolation.flatMap(violationList.row) }
    /// The strip's short confirmation (Copy Report); cleared when the focus changes.
    public private(set) var violationNote: String?
    /// The app's pasteboard writer, installed at launch (Editor targets import no AppKit/UIKit).
    public static var copyText: (@MainActor (String) -> Void)?
    /// The smallest window a focus frames, so a tiny gap is readable: 3 mm by 2 mm (mockup `focusBox`).
    nonisolated static let focusMinimum = (width: 3 * 10_000 / 0.0254, height: 2 * 10_000 / 0.0254)

    /// A new list: a focus whose key is still listed stays (its objects lit again), else it clears.
    private func showViolations(_ list: RuleViolationList) {
        violationList = list; shownViolations = list.filtered(violationFilter)
        guard let key = focusedViolation else { return }
        if let row = list.row(key) { ruleHighlight = Set(row.violation.objects); showBeacon() } else { focusViolation(nil) }
    }

    /// drc-view U2: the canvas beacon of the focused violation (`controls.beacon`), nil without one. The pill gives a gap's
    /// "measured unit · min required" and "short by x · rule name", else the row's value and the rule name.
    /// ponytail: texts in the unit of the focus time; a unit toggle while focused shows at the next focus or published state.
    private func showBeacon() {
        guard let row = focusedRow else { controls.beacon = nil; return }
        let v = row.violation, unit = editor.unit, name = violationList.group(of: v.key)?.name ?? v.rule
        func number(_ ticks: Double) -> String { PropertyFormat.number(ticks / unit.ticks, digits: unit == .mm ? 3 : 2) }
        let gap = v.closest != nil && v.required > 0, over = v.measured > v.required
        controls.beacon = ViolationBeacon(
            location: v.location, closest: v.closest, kind: row.kind,
            value: gap ? "\(number(v.measured)) \(unit.rawValue) · \(over ? "max" : "min") \(number(v.required))" : row.value(unit),
            detail: gap ? "\(over ? "over" : "short") by \(number(abs(v.required - v.measured))) · \(name)" : name,
            labels: row.objects.map(\.text))
    }

    /// Focuses `key` (a sidebar row, Previous/Next): its objects lit, the rest dimmed, framed (at least `focusMinimum`); ends a
    /// rule editor Show on Board session on this tab. Nil or an unlisted key clears the focus and the highlight and frame.
    public func focusViolation(_ key: RuleViolationList.Key?) {
        violationNote = nil
        guard let key, let row = violationList.row(key) else {
            if focusedViolation != nil { focusedViolation = nil; ruleHighlight = []; ruleFrame = nil; controls.beacon = nil }
            return
        }
        controls.violationMarkers = []; suppressesNetColors = false; editor.constraints?.shownRule = nil
        selection = []
        focusedViolation = key
        ruleHighlight = Set(row.violation.objects)
        showBeacon()
        zoomToFocusedViolation()
    }

    /// Exit Rule Violations: no focus, highlight, frame, beacon or strip, and the sidebar closed; reopening it shows the list
    /// without a focused violation.
    public func leaveViolationMode() {
        focusViolation(nil)
        showsViolations = false
    }

    /// Zoom to It: frames the focused violation's bounds, grown to `focusMinimum` around their centre.
    public func zoomToFocusedViolation() {
        guard let row = focusedRow else { return }
        let b = row.violation.bounds
        let (cx, cy) = b.isEmpty ? (row.violation.location.x, row.violation.location.y) : ((b.minX + b.maxX) / 2, (b.minY + b.maxY) / 2)
        let w = max(b.isEmpty ? 0 : b.maxX - b.minX, Self.focusMinimum.width), h = max(b.isEmpty ? 0 : b.maxY - b.minY, Self.focusMinimum.height)
        ruleFrame = CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
        controls.focus += 1
    }

    /// Previous (-1) and Next (+1) over the filtered list, wrapping.
    public func stepViolation(_ delta: Int) {
        if let row = RuleViolationList.step(RuleViolationList.navigation(shownViolations), from: focusedViolation, by: delta) { focusViolation(row.id) }
    }

    /// Copy Report: the filtered list as TSV to the pasteboard; returns the row count (also the strip's note).
    @discardableResult public func copyViolationReport() -> Int {
        let n = shownViolations.reduce(0) { $0 + $1.rows.count }
        Self.copyText?(RuleViolationList.report(shownViolations, unit: editor.unit))
        violationNote = "Copied \(n.formatted()) row\(n == 1 ? "" : "s") (tab-separated)."
        return n
    }

    /// drc-final W2: the edits of Waive (a listed open violation: the record `PcbDrc.waiver(for:author:at:)` saves) or Unwaive
    /// (a waived one: removing the saved records that waive it, `PcbDrc.waivers(of:)`) of `key` (nil: the focused violation),
    /// on the shown version's live state. Nil on a read-only board, before that state is published, or when no record form
    /// names the violation's objects.
    public func waiverEdits(_ key: RuleViolationList.Key? = nil) -> [PcbConstraintEdit]? {
        guard editor.canEdit, let state = editor.liveState, let v = (key ?? focusedViolation).flatMap(violationList.row)?.violation else { return nil }
        return state.waiverEdits(v, author: NSFullUserName())
    }

    /// Whether Waive and Unwaive can run at all (an editable board with a published live state): the sidebar rows' menu reads
    /// it instead of building each row's edit.
    public var canEditWaivers: Bool { editor.canEdit && editor.liveState != nil }

    /// The strip's Waiver cell: "None", or "Waived" with the saved record's author and day when it has them.
    public func waiverText(_ v: PcbRuleCheck.Violation) -> String {
        guard v.waived else { return "None" }
        let w = editor.liveState?.waivers(of: v).first
        return ["Waived", w?.author, w?.createdAt.map { String($0.prefix(10)) }].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")
    }

    /// Waive or Unwaive `key` (nil: the focused violation; the strip's action, the sidebar row's menu): one undoable edit on the
    /// shown version (`PcbEdit.constraints`), saved with the board; the next live check lists the violation as waived or open
    /// again (the focus stays: waived rows stay in the list). The strip's note says which, or the refusal.
    public func toggleWaiver(_ key: RuleViolationList.Key? = nil) {
        guard let edits = waiverEdits(key), let constraints = editor.constraints, let version = board?.version else {
            if canEditWaivers { violationNote = "No saved waiver form names this violation's objects." }
            return
        }
        let waiving = edits.contains { if case .waive = $0 { true } else { false } }
        Task { [weak self] in
            let made = await constraints.commit(.constraints(edits), base: version, label: waiving ? "Waive Violation" : "Unwaive Violation",
                                                stale: "The board changed meanwhile; the violation was not \(waiving ? "waived" : "unwaived"). Try again on the current board.")
            self?.violationNote = made == nil ? constraints.error : waiving ? "Waived." : "Waiver removed."
        }
    }

    private func publish(_ run: Int, _ loaded: BoardLoad) {
        guard run == generation else { return }
        isLoading = false
        let first = board == nil
        if let old = board {
            // Text context also changes when project parameters or the print date change.
            let textChanged = old.scene.textContext != loaded.scene.textContext
            guard old.version != loaded.version || old.model.maskRules != loaded.model.maskRules || textChanged else { return }
            board3D.invalidate()
            // A marker points at a place on one version: it stays while its objects' rows are unchanged (B plan conflict 8).
            if old.version != loaded.version, !controls.violationMarkers.isEmpty {
                let kept = Self.kept(controls.violationMarkers, from: old.model, to: loaded.model)
                if kept.count != controls.violationMarkers.count { controls.violationMarkers = kept }
                if kept.isEmpty { ruleFrame = nil; suppressesNetColors = false }
            }
        }
        let model = loaded.model
        // Tab's levels and the chooser's highlighted row belong to the version they were computed on.
        endCopperCycle(); pickPreview = nil
        selection = Self.reconciled(selection, from: self.model, to: model)
        controls.measurement.cancel()
        board = loaded; self.model = model; isLoading = false; revision += 1; thumbnailCache = ThumbnailCache()
        editor.published(); refreshRepourBadges(loaded); ranCheckManually = false; refreshLiveCheck(loaded)
        controls.netLabelSource = (revision, loaded.picker)
        refreshBoardRings()
        for id in model.layers.ids { let row = model.layers[id]!; if layerNames[row.layer] == nil { layerNames[row.layer] = row.name } }
        // The first board's current layer: the file's (its view configuration) when it has artwork, else Top Layer.
        if controls.currentLayer == nil { controls.currentLayer = model.currentLayer.flatMap { layers.contains($0) ? $0 : nil } ?? Self.topLayer }
        if first {
            // The file's last view: its hidden layers among the board's (never all of them), and its viewport when it is a real
            // rectangle overlapping the scene (the canvas's first fit).
            // The file's snap grid (Board6 SNAPGRIDSIZE) is the tab's start grid when usable, else the 5 mil default; an edit stays the tab's.
            if let stored = model.snapGridSize, stored > 0, stored <= GridPresets.limit { editor.grid = stored }
            let hidden = model.hiddenLayers.map { $0.intersection(layers) } ?? []
            if hidden.count < layers.count { controls.hiddenLayers = hidden }
            let b = loaded.scene.bounds
            controls.fileViewport = model.viewport.map { SceneBounds(minX: Double($0.minX), minY: Double($0.minY), maxX: Double($0.maxX), maxY: Double($0.maxY)) }
                .flatMap { $0.width > 0 && $0.height > 0 && $0.minX < b.maxX && $0.maxX > b.minX && $0.minY < b.maxY && $0.maxY > b.minY ? $0 : nil }
        }
        focusProbeLayer(); resolveNets()
        Task { [weak self] in
            let sets = await Task.detached { LayerSet.file(model.layerStack.layerSets) }.value
            guard let self, run == generation else { return }
            layerSets = sets
        }
        if let mirrored { mirror(components: mirrored) }
        #if DEBUG
        // Screenshots: -hideLayers '("L1","Top Overlay")' hides layers by name (2D and 3D).
        if let names = EditorSettings.store.stringArray(forKey: "hideLayers") {
            controls.hiddenLayers = Set(layerNames.filter { names.contains($0.value) }.map(\.key))
        }
        // Screenshots: -currentLayer 'Bottom Layer' makes that layer current; -singleLayerMode 1, 2 or 3 hides, greys or
        // monochromes the others.
        if let name = EditorSettings.store.string(forKey: "currentLayer"), let layer = layerNames.first(where: { $0.value == name })?.key { controls.currentLayer = layer }
        if let mode = SingleLayerMode(rawValue: EditorSettings.store.integer(forKey: "singleLayerMode")), mode != .off { controls.singleLayer = mode }
        // Screenshots: -select 'part:U6' selects that component, 'track:<net>' the first track of that net ('*': the first net),
        // 'arc:', 'via:' or 'fill:<net>' the first free one of that net ('*': of any), 'pad:U6' the first pad of that component
        // ('*': the first live pad), 'text:<text>' the first free or non-designator text of that content ('*': the first one that is
        // not a component designator or comment), 'via:#3' Via(3), 'track:#3' Track(3) and 'region:#3' Region(3) (any state), 'region:*' the
        // first free region (its Regions6 row), 'dimension:<n>' the Dimensions6 record at slot n; a list ('("part:U6","part:U7")') selects them all.
        if selection.isEmpty {
            var picked = Set<ObjectRef>()
            for (kind, name) in DebugSelect.targets {
                if kind == "part", let id = model.components.ids.first(where: { name == "*" || model.components[$0]?.designator == name }) { picked.insert(.component(id)) }
                if kind == "track", name.hasPrefix("#"), let s = Int(name.dropFirst()), s >= 0, s < model.tracks.slotCount, model.tracks.isLive(s) { picked.insert(.primitive(model.document, PrimitiveRef(.tracks, UInt32(s)))) }
                else if kind == "track", let net = model.nets.ids.first(where: { name == "*" || model.nets[$0]?.name == name }) {
                    let table = model.primitiveTables[Int(PrimitiveKind.tracks.rawValue)].table
                    if let s = (0..<table.slotCount).first(where: { table.isLive($0) && table.header.net[$0] == net.slot }) {
                        picked.insert(.primitive(model.document, PrimitiveRef(.tracks, UInt32(s))))
                    }
                }
                if kind == "dimension", let s = Int(name.dropFirst(name.hasPrefix("#") ? 1 : 0)), s >= 0, model.isDimensionLive(UInt32(s)), let id = DimensionID(model.document, UInt32(s)) { picked.insert(.dimension(id)) }
                if kind == "pad" {
                    let owner = name == "*" ? nil : model.components.ids.first { model.components[$0]?.designator == name }?.slot
                    if name == "*" || owner != nil, let s = (0..<model.pads.slotCount).first(where: { model.pads.isLive($0) && (owner == nil || model.pads.columns.header.component[$0] == owner) }) {
                        picked.insert(.primitive(model.document, PrimitiveRef(.pads, UInt32(s))))
                    }
                }
                if kind == "text", let s = (0..<model.texts.slotCount).first(where: {
                    let t = model.texts.columns
                    return model.texts.isLive($0) && !t.isDesignator[$0] && !t.isComment[$0] && (name == "*" || t.text[$0] == name)
                }) { picked.insert(.primitive(model.document, PrimitiveRef(.texts, UInt32(s)))) }
                // Arcs, vias, fills and regions: the first free one (no polygon or component), of that net unless '*'.
                if let primitive = ["via": PrimitiveKind.vias, "region": .regions][kind], name.hasPrefix("#") {
                    let table = model.primitiveTables[Int(primitive.rawValue)].table
                    if let s = Int(name.dropFirst()), s >= 0, s < table.slotCount, table.isLive(s) { picked.insert(.primitive(model.document, PrimitiveRef(primitive, UInt32(s)))) }
                }
                else if let primitive = ["arc": PrimitiveKind.arcs, "via": .vias, "fill": .fills, "region": .regions][kind] {
                    let net = name == "*" ? nil : model.nets.ids.first { model.nets[$0]?.name == name }?.slot, h = model.primitiveTables[Int(primitive.rawValue)].table
                    if name == "*" || net != nil, let s = (0..<h.slotCount).first(where: {
                        h.isLive($0) && h.header.polygon[$0] == .max && h.header.component[$0] == .max && (net == nil || h.header.net[$0] == net)
                    }) { picked.insert(.primitive(model.document, PrimitiveRef(primitive, UInt32(s)))) }
                }
            }
            if !picked.isEmpty { selection = picked; onSelect?(); controls.focus += 1 }
        }
        // -pick 'U6-1' centres that pad and clicks it (the chooser opens; -pickChoice <title prefix> chooses an entry); -centre
        // 'U6-1' only centres it, zoomed in.
        let click = EditorSettings.store.string(forKey: "pick") != nil
        if let target = EditorSettings.store.string(forKey: "pick") ?? EditorSettings.store.string(forKey: "centre"), let dash = target.lastIndex(of: "-") {
            let designator = target[..<dash], pad = target[target.index(after: dash)...], pads = model.pads.columns
            if let s = (0..<model.pads.slotCount).first(where: { s in
                let c = pads.header.component[s]
                return model.pads.isLive(s) && pads.designator[s] == pad && c != .max && model.components.columns.designator[Int(c)] == designator
            }) { controls.debugPick = (ScenePoint(x: Double(pads.x[s]), y: Double(pads.y[s])), click) }
        }
        #endif
    }

    private func fail(_ run: Int, _ failure: any Error) {
        guard run == generation else { return }
        error = String(describing: failure); isLoading = false; editor.loadFailed()
        interruptedSave?.offer(failure) { [weak self] in self?.load() }
    }
    /// DF-134: where a load refused by an interrupted save asks its choice (the window's prompt).
    @ObservationIgnored public var interruptedSave: InterruptedSavePrompt?

    /// The board's 2D layers in painter order, Top Layer among them even without artwork (the fallback current layer).
    public var layers: [PcbLayer] {
        guard let drawn = board?.scene.layers.compactMap(\.pcb) else { return [] }
        return drawn.contains(Self.topLayer) ? drawn : ([Self.topLayer] + drawn).sorted { $0.rawValue < $1.rawValue }
    }
    public static let topLayer = PcbLayer(0x0100_0001)

    /// The layer rail's list: the 2D layers, plus in 3D the stack rows without 2D artwork (solid masks, planes); dielectrics stay.
    public var panelLayers: [PcbLayer] {
        guard showing3D, let stack = board3D.scene?.stack else { return layers }
        let shown = Set(layers)
        return layers + stack.filter { $0.kind != .dielectric && $0.kind != .prepreg && !shown.contains($0.layer) }.map(\.layer)
    }

    public func name(of layer: PcbLayer) -> String {
        layerNames[layer].flatMap { $0.isEmpty ? nil : $0 } ?? board3D.scene?.stack.first { $0.layer == layer }?.name
            ?? String(format: "Layer 0x%08X", layer.rawValue)
    }

    public var problems: [String] {
        guard let board else { return error.map { [$0] } ?? [] }
        let stats = board.problems
        let more = stats.total > stats.first.count ? ["\(stats.total - stats.first.count) more import problems"] : []
        return stats.first + more + board.scene.issues.map(\.message).filter { message in !stats.first.contains { $0.contains(message) } } + (board3D.error.map { [$0] } ?? [])
    }

    /// Releases the 2D and 3D renderers (GPU buffers, glyph atlas, STEP geometry) of the hidden tab; shown again, it rebuilds
    /// them off the main actor from the scenes it keeps.
    public func releaseRenderers() { controls.retainedRenderer = nil; board3D.hostSlot?.reset(keepingRenderer: false) }

    /// Memory pressure on the hidden tab: the 3D scene goes too (CPU meshes, GPU stack); the next 3D view builds it again.
    public func release3D() { board3D.reset() }

    /// Builds the 3D view once (`Board3DBuild`), only from the board version the 2D view shows: a newer one is being loaded (its
    /// publication rebuilds 3D), and a version published later resets the build, so an obsolete one never publishes.
    public func build3D() async {
        guard !isLoading, board?.has3D == true else { return }
        await board3D.build { [self] in
            let current = try await project.input3D(at: tab.path)
            await input3DCheckpoint?()
            // The same incarnation too: a document read again starts at version 1 again.
            guard current.version == board?.version, current.input.board.document == model?.document,
                  current.input.board.maskRules == model?.maskRules,
                  // A kept 2D scene (DF-354) shows the same text with the project's parameters: its texts read none that differ.
                  let shown = board?.scene, shown.textContext.agrees(with: .init(parameters: current.input.parameters.textParameters,
                      boardName: current.input.parameters.boardName, now: shown.textContext.now), over: shown.textReads) else { return nil }
            return current.input
        }
    }

    /// Board rings of the shown version, loaded only while the palette is realistic (the 2D canvas composes substrate and mask on
    /// them); a newer version refreshes them, and an answer for another version is dropped.
    /// `ringsRevision`: the version `controls.boardRings` belong to (0: none, so a failed load is retried); `ringsLoading`: the one in flight.
    @ObservationIgnored private var ringsRevision = 0
    @ObservationIgnored private var ringsLoading = 0
    @ObservationIgnored private var ringsTask: Task<Void, Never>?
    /// A request that arrived while the load of its own version was in flight: replayed once if that load ends without rings (DF-487).
    @ObservationIgnored private var ringsAbsorbed = false
    /// Count of requests absorbed so far (tests wait on it before releasing the in-flight load).
    @ObservationIgnored public private(set) var ringsAbsorbedRequests = 0
    /// What the rings are built from that an edit can change (the board-cutout regions and the Board6 outline, Define Board Shape)
    /// and the version it was taken on: an edit that leaves it equal keeps the rings and reloads nothing.
    // ponytail: a shape-based cutout is hashed by its row, not its outline points; hash those when one becomes editable in place.
    @ObservationIgnored private var ringsInput: Int?
    @ObservationIgnored private var ringsLoadedInput: Int?
    /// Test seams: added to the input as if the outline had changed; the rings shown are those of the shown version's input.
    @ObservationIgnored public var ringsInputSalt = 0
    public var ringsAreCurrent: Bool { controls.boardRings != nil && ringsLoadedInput == ringsInput }
    private static func ringsInput(_ board: Board, outline: [ShapeVertex]?) -> Int {
        var h = Hasher()
        h.combine(outline)
        let r = board.regions
        for s in board.boardCutoutRegions.sorted() where r.isLive(Int(s)) {
            h.combine(s); for c in r.columns.contours[Int(s)] { for p in board.contours[c] { h.combine(p) } }
        }
        let sr = board.shapeBasedRegions
        for s in board.boardCutoutShapeRegions.sorted() where sr.isLive(Int(s)) { h.combine(s); h.combine(sr.columns.outline[Int(s)]); h.combine(sr.columns.holes[Int(s)]) }
        return h.finalize()
    }
    private func refreshBoardRings() {
        guard board?.has3D == true else { controls.boardRings = nil; boardOutline = []; ringsRevision = 0; ringsLoadedInput = nil; return }
        let input = model.map { Self.ringsInput($0, outline: board?.boardOutlineEdit) &+ ringsInputSalt }
        // The old rings stay shown until the new ones land; an unchanged outline keeps them for the new revision.
        if controls.boardRings != nil, ringsLoadedInput == input { ringsRevision = revision; return }
        ringsInput = input
        guard ringsRevision != revision else { return }
        guard ringsLoading != revision else { ringsAbsorbed = true; ringsAbsorbedRequests += 1; return }
        let shown = revision
        ringsLoading = shown
        ringsAbsorbed = false
        ringsTask?.cancel()
        ringsTask = Task {
            await loadBoardRings()
            if ringsLoading == shown { ringsLoading = 0 }
            // One replay per absorbed request (the flag is cleared before it starts), so a permanent failure does not loop.
            if !Task.isCancelled, ringsAbsorbed { ringsAbsorbed = false; refreshBoardRings() }
        }
    }
    /// The rings of the shown version into `controls.boardRings` (the viewer's task awaits it; tests too).
    public func loadBoardRings() async {
        let shown = revision
        do { try await ringsCheckpoint?() } catch { return }
        guard let current = try? await project.input3D(at: tab.path), !Task.isCancelled, shown == revision, current.version == board?.version else { return }
        let parameters = current.input.parameters
        let rings = await Task.detached { PCB3DScene.boardRings(parameters) }.value
        await ringsPublishCheckpoint?()
        if shown == revision { controls.boardRings = rings; boardOutline = parameters.outline; ringsRevision = shown; ringsLoadedInput = ringsInput }
    }
    /// The Board6 outline the rings were made from: the board edit controller's outline snap points (DF-1330); empty on an ASCII board.
    @ObservationIgnored public private(set) var boardOutline: [ShapeVertex] = []

    /// The selection bar's model: the selected object, or several summarised ("N objects"). Built once per board revision,
    /// selection, Tab level and 3D stack names (`name(of:)` falls back to them): the shell, menus, cluster and command availability read it many times per render.
    public var selectionInfo: ObjectInfo? {
        let key = InfoKey(revision: revision, selection: selection, level: copperCycle?.level, uncertain: copperCycle?.uncertain, stack3D: board3D.scene?.stack.map(\.name))
        if let cached = infoCache, cached.key == key { return cached.info }
        let info = buildSelectionInfo()
        infoCache = (key, info)
        return info
    }
    private struct InfoKey: Equatable { var revision: Int; var selection: Set<ObjectRef>; var level: Int?; var uncertain: Int?; var stack3D: [String]? }
    @ObservationIgnored private var infoCache: (key: InfoKey, info: ObjectInfo?)?
    /// pcb-arcs A2: the shown edit preview's polygon outlines by slot (`BoardEditController.show`), for the dragged polygon's handles.
    @ObservationIgnored var previewOutlines: [UInt32: [ShapeVertex]] = [:]

    private func buildSelectionInfo() -> ObjectInfo? {
        guard let picker = board?.picker else { return nil }
        var info = ObjectInfo.summary(selection.sorted { $0.description < $1.description }.compactMap { ObjectInfo.pcb($0, in: picker, layerName: name(of:)) })
        // Tab's level, first under the title: "Connected copper: 37 objects (2 uncertain contacts excluded)".
        if let cycle = copperCycle, cycle.level > 0 {
            let count = selection.count == 1 ? "1 object" : "\(selection.count) objects"
            info?.notes.insert((cycle.level == 1 ? "Connected track run: " : "Connected copper: ") + count
                               + (cycle.uncertain > 0 ? " (\(cycle.uncertain) uncertain contacts excluded)" : ""), at: 0)
        }
        return info
    }

    /// A component: its copper only (pads and copper-layer primitives, no text), framed; silkscreen, mechanical, mask, paste and
    /// far-away special strings stay out of the highlight, its frame and Zoom to Selection. A polygon: all its pieces. Anything
    /// else highlights its own shape on every layer it is drawn on. ponytail: several components share one frame (their union).
    private func selectionOverlay() -> SelectionOverlay? {
        guard let picker = board?.picker else { return nil }
        let shown = pickPreview.map { selection.union([$0]) } ?? selection
        var shapes = picker.shapes(of: shown)
        // A move's preview: the moved rows' shapes where the edit overlay draws them, not where the hidden originals were.
        if !controls.hidden.isEmpty { shapes = shapes.filter { !controls.hidden.contains($0.identity) } + controls.editOverlay }
        guard let first = shapes.first else { return nil }
        let c = controls.palette.selection
        var overlay = SelectionOverlay(identity: first.identity, shapes: shapes, color: SceneColor(red: c.x, green: c.y, blue: c.z))
        // pcb-copper C2a: the one selected polygon of an editing session shows its corners as handles (a press there drags that vertex);
        // while its move previews they follow the preview outline, so the dragged corner is seen landing on its snap.
        // poly-handles P2: the midpoints of its edges are handles too (a press there moves that edge; pcb-arcs A2: an arc edge's at
        // its arc's midpoint, a bulge drag). During a drag they come from the preview's outline (`previewOutlines`).
        func handles(_ outline: [ShapeVertex]) -> [ScenePoint] {
            BoardDelta.polygonCorners(outline).map { ScenePoint(x: Double($0.x), y: Double($0.y)) } + BoardDelta.polygonEdgeHandles(outline).map(\.point)
        }
        if editor.canEdit, selection.count == 1, case let .polygon(id)? = selection.first, let outline = try? BoardDelta.polygon(id, in: picker.board).outline {
            if controls.hidden.isEmpty { overlay.handles = handles(outline) }
            else if controls.hidden.contains(.polygon(id.slot)), let preview = previewOutlines[id.slot] { overlay.handles = handles(preview) }
        }
        // DF-1197: the one selected track shows a handle at each end and one in the middle (start, end, middle); a press there grabs the end
        // or drags the segment. ponytail: hidden during a drag (a connected drag's preview is many tracks); arcs and several objects: none.
        if editor.canEdit, !showing3D, controls.hidden.isEmpty, let handles = BoardEditController.trackHandles(selection, in: picker.board) { overlay.handles = handles.points }
        return overlay
    }

    /// A pick chooser row's thumbnail (editor-ux B7): the object lit over its dimmed layer, cropped to its bounds with a margin, as
    /// Net Probe tiles draw a net (a component's copper over the current layer, else the layer of its first shape). Off the main actor.
    nonisolated private static func thumbnail(_ objects: Set<ObjectRef>, picker: PCBPicker, current: PcbLayer?, palette: PCBPalette, flipped: Bool, pixels: Int, draw: Thumbnails) -> CGImage? {
        let component = objects.allSatisfy { if case .component = $0 { true } else { false } }
        let shapes = picker.shapes(of: objects)
        return draw(shapes, framed(shapes, picker: picker, current: current, all: component), current, palette, flipped, pixels, component)
    }
    /// `picker`'s scene cut to the objects a thumbnail framed on `shapes` can show (`NetProbeRenderer.thumbnail`: the tile layer,
    /// or every layer for component artwork `all`, within their bounds grown by a quarter each side, at least 1,000,000 ticks,
    /// square), from the spatial index: the draw then visits those, not every object of the board. Less `excluded`, plus `added`
    /// last (painter order).
    nonisolated static func framed(_ shapes: [PCBSceneObject], picker: PCBPicker, current: PcbLayer?, all: Bool = false,
                                   excluding excluded: Set<SceneIdentity> = [], adding added: [PCBSceneObject] = [], cut: FrameCut? = nil) -> PCBScene {
        var b = SceneBounds.empty
        for object in shapes { for p in object.geometry.boundsCorners { b.include(p) } }
        let layers = shapes.compactMap(\.layer.pcb), layer = current.flatMap { layers.contains($0) ? $0 : nil } ?? layers.first
        // The tile's half side is max(500,000, 0.75 of the larger extent) ticks, or half its pixels when that is more (1 tick each).
        let half = max(500_000, 0.75 * max(b.width, b.height)) + 1_000, c = b.center
        let rect = SceneBounds(minX: c.x - half, minY: c.y - half, maxX: c.x + half, maxY: c.y + half)
        var scene = picker.scene
        var objects: [PCBSceneObject] = []
        if !b.isEmpty, layer != nil {
            // A reused cut keeps its (doubled) rect: a later frame inside it draws the same objects the frame itself would show.
            if let cut {
                objects = cut.objects(meeting: rect, on: all ? nil : layer, picker: picker)
            } else {
                objects = picker.objects(meeting: rect, on: all ? nil : layer)
            }
        }
        scene.objects = objects.filter { !excluded.contains($0.identity) } + added
        return scene
    }
    /// The last spatial-index cut of a repeated preview (the Dimension sheet's keystrokes): cut once on a rect twice the frame's
    /// size, then reused while later frames lie inside it. ponytail: one entry; a frame outside it cuts again.
    final class FrameCut: Sendable {
        private struct Entry { var rect: SceneBounds; var layer: PcbLayer?; var objects: [PCBSceneObject] }
        private let entry = Mutex<Entry?>(nil)
        func objects(meeting rect: SceneBounds, on layer: PcbLayer?, picker: PCBPicker) -> [PCBSceneObject] {
            if let hit = entry.withLock({ e in e.flatMap { $0.layer == layer && $0.rect.minX <= rect.minX && $0.rect.minY <= rect.minY && $0.rect.maxX >= rect.maxX && $0.rect.maxY >= rect.maxY ? $0.objects : nil } }) { return hit }
            let c = rect.center, w = rect.width, h = rect.height
            let wide = SceneBounds(minX: c.x - w, minY: c.y - h, maxX: c.x + w, maxY: c.y + h)
            let objects = picker.objects(meeting: wide, on: layer)
            entry.withLock { $0 = Entry(rect: wide, layer: layer, objects: objects) }
            return objects
        }
    }
    /// Draws `shapes` lit in `scene` (current layer, palette, flipped, pixels, component artwork), off the main actor: the app's
    /// Net Probe renderer, installed at launch (`installThumbnails()`); without one there are no thumbnails or previews.
    public typealias Thumbnails = @Sendable ([PCBSceneObject], PCBScene, PcbLayer?, PCBPalette, Bool, Int, Bool) -> CGImage?
    public static var thumbnails: Thumbnails?

    /// The Properties sheet's preview well: the selection lit over its dimmed layer, as the pick chooser's thumbnails (rendered off the main actor).
    public func propertiesPreview() -> (@Sendable () async -> CGImage?)? {
        guard let draw = Self.thumbnails, let picker = board?.picker, !selection.isEmpty else { return nil }
        let objects = selection, current = controls.currentLayer, palette = controls.palette, flipped = controls.flipped
        return { await PickThumbnails.shared.render { Self.thumbnail(objects, picker: picker, current: current, palette: palette, flipped: flipped, pixels: 440, draw: draw) } }
    }

    /// The Properties sheet's preview of a draft (pcb-properties P2): the edited primitives drawn in place of the selection over
    /// the shown version, off the main actor. Each primitive is drawn by the footprint preview's scratch library
    /// (`LibraryScene.preview`), so no live ID is consumed and nothing is published.
    public func draftPreview() -> (@Sendable ([(ref: PrimitiveRef, value: LibraryPrimitive)]) async -> CGImage?)? {
        guard let draw = Self.thumbnails, let picker = board?.picker else { return nil }
        let current = controls.currentLayer, palette = controls.palette, flipped = controls.flipped
        return { edited in
            // `PerfPhase` marks: the render's `PERF-PHASE` steps in `PcbPropertiesPreviewTimingTests` (Debug only).
            let queued = PerfPhase.begin("preview.render.queue")
            return await PickThumbnails.shared.render {
                queued.end()
                var phase = PerfPhase.begin("preview.render.old")
                let document = picker.board.document
                // A region with a shape twin is drawn as the twin.
                let refs = edited.flatMap { $0.ref.kind == .regions ? [$0.ref, PrimitiveRef(.shapeBasedRegions, $0.ref.slot)] : [$0.ref] }
                let old = Set(picker.shapes(of: Set(refs.map { ObjectRef.primitive(document, $0) })).map(\.identity))
                phase.end(); phase = PerfPhase.begin("preview.render.primitives")
                var shapes: [PCBSceneObject] = []
                for (ref, value) in edited {
                    guard !Task.isCancelled, let drawn = try? LibraryScene.preview(Self.unreferenced(value), kind: .pcb, footprint: picker.board) else { return nil }
                    shapes += drawn.objects.map { var object = $0; object.identity = .pcb(ref); return object }
                }
                phase.end(); phase = PerfPhase.begin("preview.render.scene")
                let scene = Self.framed(shapes, picker: picker, current: current, excluding: old, adding: shapes)
                phase.end(); phase = PerfPhase.begin("preview.render.draw")
                defer { phase.end() }
                return draw(shapes, scene, current, palette, flipped, 440, false)
            }
        }
    }

    /// The Polygon Properties preview (pour-fields P4a): the draft's repoured pieces (`PcbPour.sceneObjects`) lit in place of the
    /// pour's stored copper over the shown version, or (nil pieces) the stored copper exactly as the opened image draws it; off the
    /// main actor, nothing published.
    public func pourPreview() -> (@Sendable (PolygonID, [PcbPour.Piece]?) async -> CGImage?)? {
        guard let draw = Self.thumbnails, let picker = board?.picker else { return nil }
        let current = controls.currentLayer, palette = controls.palette, flipped = controls.flipped
        return { id, pieces in
            await PickThumbnails.shared.render {
                guard let pieces else { return Self.thumbnail([.polygon(id)], picker: picker, current: current, palette: palette, flipped: flipped, pixels: 440, draw: draw) }
                let old = Set(picker.shapes(of: [.polygon(id)]).map(\.identity)), shapes = PcbPour.sceneObjects(id, pieces: pieces, on: picker.board)
                return draw(shapes, Self.framed(shapes, picker: picker, current: current, excluding: old, adding: shapes), current, palette, flipped, 440, false)
            }
        }
    }

    /// The Dimension Properties preview of a draft: the edited dimensions' scene objects (`PCBPicker.objects(of:)`, as the
    /// board scene draws them) lit over the shown version, off the main actor. They are drawn directly over the framed picker scene:
    /// no `PCBScene` patch is built, so no live ID is consumed and nothing is published.
    public func dimensionPreview() -> (@Sendable ([PCBDimension]) async -> CGImage?)? {
        guard let draw = Self.thumbnails, let picker = board?.picker else { return nil }
        let current = controls.currentLayer, palette = controls.palette, flipped = controls.flipped
        let cut = FrameCut()
        return { edited in
            let queued = PerfPhase.begin("preview.render.queue")
            return await PickThumbnails.shared.render {
                queued.end()
                var phase = PerfPhase.begin("preview.render.old")
                let document = picker.board.document
                let old = Set(picker.shapes(of: Set(edited.compactMap { DimensionID(document, $0.slot).map(ObjectRef.dimension) })).map(\.identity))
                phase.end(); phase = PerfPhase.begin("preview.render.primitives")
                let shapes = edited.flatMap(PCBPicker.objects(of:))
                phase.end(); phase = PerfPhase.begin("preview.render.scene")
                let scene = Self.framed(shapes, picker: picker, current: current, excluding: old, adding: shapes, cut: cut)
                phase.end(); phase = PerfPhase.begin("preview.render.draw")
                defer { phase.end() }
                return draw(shapes, scene, current, palette, flipped, 440, false)
            }
        }
    }

    /// The primitive without its board references (net, polygon, component), which a scratch library refuses; only the
    /// preview's copy, the edit keeps them.
    public nonisolated static func unreferenced(_ value: LibraryPrimitive) -> LibraryPrimitive {
        func clear(_ h: inout PrimitiveHeader) { h.net = nil; h.polygon = nil; h.component = nil }
        switch value {
        case var .track(r): clear(&r.header); return .track(r)
        case var .arc(r): clear(&r.header); return .arc(r)
        case var .via(r): clear(&r.header); return .via(r)
        case var .fill(r): clear(&r.header); return .fill(r)
        // ponytail: a pad's stack indexes the board's stacks, which the scratch library lacks: drawn by its top, middle and bottom shapes.
        case var .pad(r): clear(&r.header); r.stack = nil; return .pad(r)
        case var .text(r): clear(&r.header); return .text(r)
        case .region(var header, let kind, let outline, let holes): clear(&header); return .region(header: header, kind: kind, outline: outline, holes: holes)
        default: return value
        }
    }

    /// The highlighted net's shapes on the shown layers, for Zoom to Selection (the renderer draws the net itself).
    private func netFrame() -> CGPath? {
        guard selection.isEmpty, !netIndices.isEmpty, let scene = board?.scene else { return nil }
        let path = CGMutablePath(), view = controls.layerView
        for object in netIndices.lazy.map({ scene.objects[$0] }) where object.layer.pcb != nil && view.shows(object) {
            path.addPath(SceneHit.outline(object.geometry))
        }
        return path.isEmpty ? nil : path
    }
}
