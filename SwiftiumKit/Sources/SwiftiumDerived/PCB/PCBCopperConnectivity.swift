import Foundation
import SwiftiumModel

/// Altium's Tab Tab on selected copper (editor-ux B7): what physically connects to the selection, by geometric contact on each
/// copper layer and through the vias and Multi-Layer pads the scene draws on several layers (one identity), never by net name:
/// same-net copper that does not touch stays out, copper of another net that touches comes in. Contact is the fabrication land
/// check's (`PCBManufacturingConnectivity`: polygons exact, round edges as chords within 100 ticks), with arcs added here.
/// Internal planes (negative artwork) are not followed; a free Multi-Layer primitive touches copper on every copper layer and copper
/// text (stroke tracks, TrueType glyph outlines) is followed by its drawn shapes.
public enum PCBCopperConnectivity {
    public enum Level: Int, CaseIterable, Sendable {
        /// The seeds and the free tracks and arcs joined to them on their layer, transitively: end to end or at a T, never at
        /// an end on a pad or via (the run stops there). A pad, via, fill or region seed takes the routes touching it.
        case trackRun = 1
        /// Every copper object touching the seeds, transitively, across layers through vias and Multi-Layer pads.
        case copper = 2
    }
    public struct Result: Sendable, Equatable {
        /// The connected objects, the seeds' copper among them; a pour reached in full is one `.polygon`, else its pieces.
        public var objects: Set<ObjectRef>
        /// Objects only an uncertain contact reaches (a curved edge within the chord tolerance, an unsupported shape): left out.
        public var uncertain: Int
    }

    static let kinds: Set<PrimitiveKind> = [.tracks, .arcs, .pads, .vias, .fills, .regions, .shapeBasedRegions]
    /// Copper that is reached (not a seed): texts on a copper layer too.
    static let reachKinds = kinds.union([.texts])

    /// Whether Tab grows from this object: a live copper primitive (not a keep-out, not a shelved pour's piece) or an unshelved
    /// pour on a copper layer of the board.
    public static func isCopper(_ object: ObjectRef, in picker: PCBPicker) -> Bool {
        let board = picker.board
        switch object {
        case let .primitive(document, ref):
            guard document == board.document, kinds.contains(ref.kind) else { return false }
            let table = board.primitiveTables[Int(ref.kind.rawValue)].table, s = Int(ref.slot)
            return table.isLive(s) && table.header.flags[s] & 0x0200 == 0 && !shelved(table.header.polygon[s], board) && picker.copper.contains(table.header.layer[s])
        case let .polygon(id): return board.polygons[id].map { !$0.shelved && picker.copper.contains($0.layer) } == true
        case .component, .dimension, .schematic: return false
        }
    }
    /// A shelved pour's pieces are drawn but are no copper.
    static func shelved(_ polygon: UInt32, _ board: Board) -> Bool {
        polygon != .max && Int(polygon) < board.polygons.slotCount && board.polygons.columns.shelved[Int(polygon)]
    }

    /// The copper connected to `seed`'s copper objects at `level`, on `picker`'s board version. Pure; run it off the main actor.
    /// Stops early (partial) when the task is cancelled; callers check cancellation after.
    /// ponytail: exact contact tests per reached land against its unreached neighbours, each a linear pass over both shapes' edges
    /// then all pairs of the edges near the other shape (the app caches answers per Tab cycle); bucket a pour's edges if huge
    /// pours against many neighbours still feel slow.
    public static func connected(from seed: Set<ObjectRef>, level: Level, in picker: PCBPicker) -> Result {
        let board = picker.board, scene = picker.scene, document = board.document
        let headers = PrimitiveKind.allCases.map { board.primitiveTables[Int($0.rawValue)].table.header }
        func polygon(_ ref: PrimitiveRef) -> UInt32 { headers[Int(ref.kind.rawValue)].polygon[Int(ref.slot)] }
        func copper(_ i: Int) -> Bool {
            let o = scene.objects[i]
            guard let ref = o.identity.pcb, reachKinds.contains(ref.kind), let layer = o.layer.pcb, picker.copper.contains(layer) else { return false }
            return headers[Int(ref.kind.rawValue)].flags[Int(ref.slot)] & 0x0200 == 0 && !shelved(polygon(ref), board)
        }
        // Each pour's drawn copper pieces: a seed pour grows from all of them, and one reached in full is reported whole.
        var pieces: [UInt32: Set<PrimitiveRef>] = [:]
        for i in scene.objects.indices where copper(i) {
            let ref = scene.objects[i].identity.pcb!
            if polygon(ref) != .max { pieces[polygon(ref), default: []].insert(ref) }
        }
        // Only a plated barrel (vias, plated pads) joins a primitive's lands on different layers; a non-plated pad's lands are
        // separate copper, each reached on its own layer.
        func bridges(_ ref: PrimitiveRef) -> Bool { ref.kind == .vias || ref.kind == .pads && board.pads.columns.plated[Int(ref.slot)] }
        // A free Multi-Layer primitive (one scene object, vias and pads are drawn per layer) lies on every copper layer.
        let multi = SceneLayer.pcb(PCBViewState.multiLayer), stack = picker.copper.subtracting([PCBViewState.multiLayer]).map(SceneLayer.pcb)
        func layers(_ l: SceneLayer) -> [SceneLayer] { l == multi ? stack : [l] }
        var reached = Set<PrimitiveRef>(), queue: [Int] = [], queued = Set<Int>()
        /// The primitive, by its land `land` (nil: a seed, every land).
        func add(_ ref: PrimitiveRef, land: Int? = nil) {
            reached.insert(ref)
            let lands = land.flatMap { bridges(ref) ? nil : [$0] } ?? picker.objects(of: ref).map(Int.init)
            for i in lands where copper(i) && queued.insert(i).inserted { queue.append(i) }
        }
        for object in seed where isCopper(object, in: picker) {
            if case let .primitive(_, ref) = object { add(ref) }
            if case let .polygon(id) = object { pieces[id.slot]?.forEach { add($0) } }
        }
        // A TrueType text is several pieces of copper (its glyphs): a text land is reached glyph by glyph (`active`), and grows
        // from the glyphs reached since it was last processed (`pending`; nil: a seed, every glyph), each tested on its own.
        var shapes: [Int: PCBManufacturingConnectivity.Shape?] = [:], glyphs: [Int: [PCBManufacturingConnectivity.Shape]] = [:], active: [Int: Set<Int>] = [:]
        var pending: [Int: Set<Int>] = [:]
        func isText(_ i: Int) -> Bool { if case .text = scene.objects[i].geometry { return true } else { return false } }
        func shape(_ i: Int) -> PCBManufacturingConnectivity.Shape? {
            if let cached = shapes[i] { return cached }
            let made = Self.shape(scene.objects[i])
            shapes[i] = made; return made
        }
        // Both shapes' chord error (100 ticks each).
        let tolerance = 200.0
        func near(_ b: SceneBounds, by r: Double, _ body: (PrimitiveRef) -> Void) {
            let rect = BoundingBox(minX: Int64((b.minX - r).rounded(.down)), minY: Int64((b.minY - r).rounded(.down)),
                                   maxX: Int64((b.maxX + r).rounded(.up)), maxY: Int64((b.maxY + r).rounded(.up)))
            // Every index layer: vias and Multi-Layer pads are filed under Multi-Layer, drawn on each copper layer they span.
            for layer in picker.index.layers { picker.index.forEach(on: layer, intersecting: rect, body) }
        }
        func routed(_ ref: PrimitiveRef) -> Bool { (ref.kind == .tracks || ref.kind == .arcs) && polygon(ref) == .max }
        /// A track's or arc's ends, each with half its width.
        func ends(_ o: PCBSceneObject) -> [(ScenePoint, Double)] {
            switch o.geometry {
            case let .track(a, b, w): return [(a, w / 2), (b, w / 2)]
            case let .arc(c, r, s, e, w): return [s, e].map { (ScenePoint(x: c.x + r * cos($0 * .pi / 180), y: c.y + r * sin($0 * .pi / 180)), w / 2) }
            default: return []
            }
        }
        /// An end on a pad or via (its drill too: a track ends at a through-hole pad's centre) ends the run there.
        func anchored(_ p: ScenePoint, on layer: SceneLayer) -> Bool {
            var found = false
            near(.init(minX: p.x, minY: p.y, maxX: p.x, maxY: p.y), by: picker.slack + 1) { ref in
                guard !found, ref.kind == .pads || ref.kind == .vias else { return }
                found = picker.objects(of: ref).contains { k in
                    var o = scene.objects[Int(k)]; o.holes = []
                    return (layer == multi || o.layer == layer) && copper(Int(k)) && SceneHit.hits(o, at: p, tolerance: 0)
                }
            }
            return found
        }
        /// Level 1 between routes: a free end of one on the other (end to end, or a T), so routes meeting in a pad stay apart.
        func joins(_ i: Int, _ j: Int) -> Bool {
            [(i, j), (j, i)].contains { x, y in
                ends(scene.objects[x]).contains { p, half in SceneHit.hits(scene.objects[y], at: p, tolerance: half) && !anchored(p, on: scene.objects[x].layer) }
            }
        }
        // The candidate lands not reached yet, per scene layer in a uniform grid of the median land size (a land spanning more
        // than 64 cells sits in its layer's `large` list). A land leaves its cells once reached, so dense copper is enumerated
        // near-linearly: only lands not reached yet are tested again by later neighbours.
        // ponytail: `large` is scanned for every reached land; bin it by size if boards with many large pieces feel slow.
        struct Cell: Hashable { var layer: SceneLayer, x: Int, y: Int }
        var boxes = [SceneBounds](repeating: .empty, count: scene.objects.count), pool: [Int] = []
        for j in scene.objects.indices where copper(j) && (level == .copper || routed(scene.objects[j].identity.pcb!)) {
            boxes[j] = SceneHit.bounds(scene.objects[j].geometry)
            if !boxes[j].isEmpty { pool.append(j) }
        }
        let sizes = pool.map { max(boxes[$0].width, boxes[$0].height) }.sorted()
        let size = max(sizes.isEmpty ? 0 : sizes[sizes.count / 2], 10 * tolerance)
        func cells(_ b: SceneBounds) -> (x: ClosedRange<Int>, y: ClosedRange<Int>) {
            (Int((b.minX / size).rounded(.down))...Int((b.maxX / size).rounded(.down)), Int((b.minY / size).rounded(.down))...Int((b.maxY / size).rounded(.down)))
        }
        var grid: [Cell: [Int]] = [:], large: [SceneLayer: [Int]] = [:]
        for j in pool {
            let r = cells(boxes[j]), layer = scene.objects[j].layer
            for layer in layers(layer) {
                if r.x.count * r.y.count > 64 { large[layer, default: []].append(j); continue }
                for x in r.x { for y in r.y { grid[Cell(layer: layer, x: x, y: y), default: []].append(j) } }
            }
        }
        var uncertain = Set<PrimitiveRef>(), head = 0, pass = 0, seen = [Int](repeating: -1, count: scene.objects.count), cancelled = false
        /// A text's glyph shapes, outlined once (cancellation is checked around the outlining).
        func glyphList(_ j: Int) -> [PCBManufacturingConnectivity.Shape] {
            if let g = glyphs[j] { return g }
            if cancelled || Task.isCancelled { cancelled = true; return [] }
            let g = Self.glyphShapes(scene.objects[j])
            if Task.isCancelled { cancelled = true; return [] }
            glyphs[j] = g; return g
        }
        /// Whether any of `ps` touches `q` (nil: undecided).
        func contact(_ ps: [PCBManufacturingConnectivity.Shape], _ q: PCBManufacturingConnectivity.Shape) -> Bool? {
            var maybe = false
            for p in ps {
                switch PCBManufacturingConnectivity.touches(p, q) {
                case true?: return true
                case nil: maybe = true
                case false?: break
                }
            }
            return maybe ? nil : false
        }
        while head < queue.count, !cancelled {
            let i = queue[head]; head += 1; pass += 1
            let object = scene.objects[i], b = SceneHit.bounds(object.geometry), run = level == .trackRun && routed(object.identity.pcb!)
            guard !b.isEmpty else { continue }
            // The shapes `i` grows from: a text's newly reached glyphs, each on its own (merged rings would read an overlap as a hole).
            var srcs: [PCBManufacturingConnectivity.Shape]?, sb = SceneBounds.empty
            if !run {
                if isText(i) {
                    let g = glyphList(i)
                    if !g.isEmpty { srcs = (pending[i] ?? Set(g.indices)).sorted().map { g[$0] } }
                    pending[i] = []
                } else { srcs = shape(i).map { [$0] } }
                for s in srcs ?? [] { sb.include(s.bounds) }
            }
            /// Tests one pooled land against `i`; false drops it from the pool (reached).
            func keep(_ j: Int) -> Bool {
                let text = isText(j)
                if queued.contains(j), !text { return false }
                if cancelled || Task.isCancelled { cancelled = true; return true }
                guard seen[j] != pass else { return true }
                seen[j] = pass
                let c = boxes[j], ref = scene.objects[j].identity.pcb!
                guard c.minX <= b.maxX + tolerance, b.minX <= c.maxX + tolerance, c.minY <= b.maxY + tolerance, b.minY <= c.maxY + tolerance else { return true }
                if run {
                    if joins(i, j) { add(ref, land: j) }
                } else if text {
                    guard let ps = srcs else { uncertain.insert(ref); return true }
                    let gl = glyphList(j)
                    var fresh = Set<Int>(), maybe = false
                    for (g, q) in gl.enumerated() where active[j]?.contains(g) != true {
                        if Task.isCancelled { cancelled = true; return true }
                        let c = q.bounds
                        guard c.minX <= sb.maxX + tolerance, sb.minX <= c.maxX + tolerance, c.minY <= sb.maxY + tolerance, sb.minY <= c.maxY + tolerance else { continue }
                        switch contact(ps, q) {
                        case true?: fresh.insert(g)
                        case nil: maybe = true
                        case false?: break
                        }
                    }
                    if !fresh.isEmpty {
                        let again = queued.contains(j)
                        active[j, default: []].formUnion(fresh)
                        // An unprocessed seed (pending nil) still grows from every glyph.
                        if pending[j] != nil || !again { pending[j, default: []].formUnion(fresh) }
                        add(ref, land: j)
                        if again { queue.append(j) }
                    } else if maybe { uncertain.insert(ref) }
                    return active[j]?.count != gl.count
                } else if let ps = srcs, let q = shape(j) {
                    switch contact(ps, q) {
                    case true?: add(ref, land: j)
                    case nil: uncertain.insert(ref)
                    case false?: break
                    }
                } else { uncertain.insert(ref) }
                return !queued.contains(j)
            }
            let r = cells(.init(minX: b.minX - tolerance, minY: b.minY - tolerance, maxX: b.maxX + tolerance, maxY: b.maxY + tolerance))
            // A query wider than the occupied cells walks those instead.
            let on = layers(object.layer)
            let keys = r.x.count * r.y.count * on.count <= grid.count
                ? on.flatMap { l in r.x.flatMap { x in r.y.map { Cell(layer: l, x: x, y: $0) } } }
                : grid.keys.filter { on.contains($0.layer) && r.x.contains($0.x) && r.y.contains($0.y) }
            for key in keys where !cancelled { grid[key]?.removeAll { !keep($0) } }
            for l in on { large[l]?.removeAll { !keep($0) } }
        }
        var objects = Set<ObjectRef>(), byPolygon: [UInt32: Set<PrimitiveRef>] = [:]
        for ref in reached {
            if polygon(ref) != .max { byPolygon[polygon(ref), default: []].insert(ref) } else { objects.insert(.primitive(document, ref)) }
        }
        for (slot, refs) in byPolygon {
            if refs == pieces[slot], let id = PolygonID(document, slot) { objects.insert(.polygon(id)) }
            else { objects.formUnion(refs.map { .primitive(document, $0) }) }
        }
        return Result(objects: objects, uncertain: uncertain.subtracting(reached).count)
    }

    /// A TrueType text's glyphs, one shape each (counters as extra rings), chords within 100 ticks.
    static func glyphShapes(_ object: PCBSceneObject) -> [PCBManufacturingConnectivity.Shape] {
        guard case let .text(line) = object.geometry else { return [] }
        return line.glyphPolygons(tolerance: 100).compactMap { polygon in
            let rings = polygon.filter { $0.count >= 3 }
            guard !rings.isEmpty else { return nil }
            let ringBounds = rings.map { ring in var box = SceneBounds.empty; for p in ring { box.include(p) }; return box }
            var bounds = SceneBounds.empty
            for box in ringBounds { bounds.include(box) }
            return .init(rings: rings, error: 100, ringBounds: ringBounds, bounds: bounds)
        }
    }
    static func merged(_ parts: [PCBManufacturingConnectivity.Shape]) -> PCBManufacturingConnectivity.Shape? {
        guard var all = parts.first else { return nil }
        // One `rings` assignment: each rebuilds the kernel shape and its edge index.
        all.rings = parts.flatMap(\.rings)
        for part in parts.dropFirst() { all.ringBounds += part.ringBounds; all.bounds.include(part.bounds) }
        return all
    }

    /// The fabrication check's shape, and an arc's stroke (which it leaves undecided) as one ring, two for a full circle, with
    /// chords within 100 ticks of the true edges as its tracks have. A stroke wider than its diameter stays undecided.
    static func shape(_ object: PCBSceneObject) -> PCBManufacturingConnectivity.Shape? {
        if case .text = object.geometry { return merged(glyphShapes(object)) }
        guard case let .arc(c, radius, start, end, width) = object.geometry else { return PCBManufacturingConnectivity.shape(object) }
        let w = width / 2, sweep = end - start
        guard w > 0, radius > w, sweep >= 0, sweep <= 360 else { return nil }
        func points(_ center: ScenePoint, _ r: Double, from a: Double, through degrees: Double) -> [ScenePoint]? {
            let n = Int(ceil(abs(degrees) / (2 * acos(1 - min(100, r) / r) * 180 / .pi)))
            guard n <= 4096 else { return nil }
            return (0...max(1, n)).map { k in
                let t = (a + degrees * Double(k) / Double(max(1, n))) * .pi / 180
                return .init(x: center.x + r * cos(t), y: center.y + r * sin(t))
            }
        }
        func at(_ degrees: Double) -> ScenePoint { .init(x: c.x + radius * cos(degrees * .pi / 180), y: c.y + radius * sin(degrees * .pi / 180)) }
        let rings: [[ScenePoint]]
        if sweep == 360 {
            guard let outer = points(c, radius + w, from: 0, through: 360), let inner = points(c, radius - w, from: 0, through: 360) else { return nil }
            rings = [Array(outer.dropLast()), Array(inner.dropLast())]
        } else {
            // Outer edge along the sweep, the round end, the inner edge back, the round start.
            guard let outer = points(c, radius + w, from: start, through: sweep), let last = points(at(end), w, from: end, through: 180),
                  let inner = points(c, radius - w, from: end, through: -sweep), let first = points(at(start), w, from: start + 180, through: 180) else { return nil }
            rings = [outer + last + inner + first.dropLast()]
        }
        let ringBounds = rings.map { ring in var box = SceneBounds.empty; for p in ring { box.include(p) }; return box }
        var bounds = SceneBounds.empty
        for box in ringBounds { bounds.include(box) }
        return .init(rings: rings, error: 100, ringBounds: ringBounds, bounds: bounds)
    }
}

extension PCBCopperConnectivity {
    /// DF-1550 (ECO pad re-net): what of a pad's net follows the pad onto another net.
    public struct Island: Sendable, Equatable {
        /// The free tracks, arcs, vias and fills (no component, no pour) of the pad's net the pad reaches, transitively.
        public var copper: Set<PrimitiveRef> = []
        /// The other pads of the net that copper touches: the flood stops there.
        public var pads: Set<PrimitiveRef> = []
        /// The copper also touches copper of the net that is not followed (a pour, footprint copper, a region), a via of it
        /// passes an internal plane of the net, or a contact is uncertain: moving it would short.
        public var keeps = false
        /// What an uncertain contact joins (no shape on either side, or the touch test is unsure, or copper the scene could not
        /// draw lies within reach): `keeps` is set.
        public var uncertain: Set<PrimitiveRef> = []
        /// A land of the pad itself has no shape (or the pad draws none), or the flood was cancelled: nothing is checked,
        /// `keeps` is set.
        public var unread = false
    }

    /// The island of each pad slot of `pads` on its current net (no-net pads have none), by the fabrication check's contact
    /// (`shape`, `PCBManufacturingConnectivity.touches`) on each copper layer and through vias; an uncertain contact keeps the
    /// island (`Island.uncertain`), copper text is not read. Only the rows of those nets are built (`PCBSceneBuilder.build(only:)`),
    /// no full scene; each net's lands sit in a uniform grid of the median land size, as `connected`'s. Stops when the task is
    /// cancelled: the islands not done are `unread`.
    public static func islands(ofPads pads: [UInt32], in board: Board) -> [UInt32: Island] {
        let padNets = board.pads.columns.header.net
        let nets = Set(pads.map { padNets[Int($0)] }.filter { $0 != .max })
        guard !nets.isEmpty else { return [:] }
        let headers = PrimitiveKind.allCases.map { board.primitiveTables[Int($0.rawValue)].table.header }
        var only: [PrimitiveKind: [Int]] = [:]
        for kind in [PrimitiveKind.tracks, .arcs, .pads, .vias, .fills, .regions, .shapeBasedRegions] {
            let table = board.primitiveTables[Int(kind.rawValue)].table, h = table.header
            only[kind] = (0..<table.slotCount).filter { table.isLive($0) && h.flags[$0] & 0x0200 == 0 && nets.contains(h.net[$0]) }
        }
        let scene = PCBSceneBuilder.build(board, text: .init(), only: only), copperLayers = PCBPicker.copperLayers(board)
        func net(_ ref: PrimitiveRef) -> UInt32 { headers[Int(ref.kind.rawValue)].net[Int(ref.slot)] }
        var objectsOf: [PrimitiveRef: [Int]] = [:], pool: [Int] = []
        let boxes = scene.objects.map { SceneHit.bounds($0.geometry) }
        for (i, o) in scene.objects.enumerated() {
            guard let ref = o.identity.pcb, let layer = o.layer.pcb, copperLayers.contains(layer) else { continue }
            objectsOf[ref, default: []].append(i)
            if !boxes[i].isEmpty { pool.append(i) }
        }
        let tolerance = 200.0
        let sizes = pool.map { max(boxes[$0].width, boxes[$0].height) }.sorted()
        let size = max(sizes.isEmpty ? 0 : sizes[sizes.count / 2], 10 * tolerance)
        func cells(_ b: SceneBounds) -> (x: ClosedRange<Int>, y: ClosedRange<Int>) {
            (Int((b.minX / size).rounded(.down))...Int((b.maxX / size).rounded(.down)), Int((b.minY / size).rounded(.down))...Int((b.maxY / size).rounded(.down)))
        }
        struct Cell: Hashable { var net: UInt32, x: Int, y: Int }
        var grid: [Cell: [Int]] = [:], large: [UInt32: [Int]] = [:]
        for j in pool {
            let r = cells(boxes[j]), n = net(scene.objects[j].identity.pcb!)
            if r.x.count * r.y.count > 64 { large[n, default: []].append(j); continue }
            for x in r.x { for y in r.y { grid[Cell(net: n, x: x, y: y), default: []].append(j) } }
        }
        // Copper rows of those nets the scene does not draw (an unsupported pad shape, an invalid track, arc or via): within reach
        // by a box, a pad's from its largest size and offset; other kinds anywhere.
        // ponytail: a non-pad row's box is the whole board; give it its own box if such rows keep real islands.
        var undrawn: [UInt32: [(PrimitiveRef, SceneBounds)]] = [:]
        for issue in scene.issues {
            guard let ref = issue.object?.pcb, objectsOf[ref] == nil, [.tracks, .arcs, .vias, .pads, .fills].contains(ref.kind),
                  !undrawn[net(ref), default: []].contains(where: { $0.0 == ref }) else { continue }
            var b = SceneBounds(minX: -.infinity, minY: -.infinity, maxX: .infinity, maxY: .infinity)
            if ref.kind == .pads {
                let r = board.pads.columns.row(at: Int(ref.slot), document: board.document)
                let stack = r.stack.flatMap { Int($0) < board.padStacks.count ? board.padStacks[Int($0)] : nil }
                let shapes = [r.top, r.middle, r.bottom] + (stack?.entries.map { PadShape(shape: $0.shape, sizeX: $0.sizeX, sizeY: $0.sizeY) } ?? [])
                let diagonals = shapes.map { hypot(Double($0.sizeX), Double($0.sizeY)) } + zip(stack?.innerSizeX ?? [], stack?.innerSizeY ?? []).map { hypot(Double($0), Double($1)) }
                let shift = ((stack?.offsetX ?? []) + (stack?.offsetY ?? [])).map { Double(abs($0)) }.max() ?? 0
                let d = max(diagonals.max() ?? 0, Double(max(r.holeSize, stack?.slotLength ?? 0))) / 2 + shift * 2.squareRoot()
                b = .init(minX: Double(r.x) - d, minY: Double(r.y) - d, maxX: Double(r.x) + d, maxY: Double(r.y) + d)
            }
            undrawn[net(ref), default: []].append((ref, b))
        }
        func free(_ ref: PrimitiveRef) -> Bool {
            let h = headers[Int(ref.kind.rawValue)], s = Int(ref.slot)
            return [.tracks, .arcs, .vias, .fills].contains(ref.kind) && h.component[s] == .max && h.polygon[s] == .max
        }
        let planes = PcbDrc.Planes(board), multi = SceneLayer.pcb(PCBViewState.multiLayer)
        var shapes: [Int: PCBManufacturingConnectivity.Shape?] = [:]
        func shape(_ i: Int) -> PCBManufacturingConnectivity.Shape? {
            if let cached = shapes[i] { return cached }
            let made = Self.shape(scene.objects[i]); shapes[i] = made; return made
        }
        var result: [UInt32: Island] = [:], seen = [Int](repeating: -1, count: scene.objects.count), pass = 0, cancelled = false
        for slot in pads where result[slot] == nil {
            let seed = PrimitiveRef(.pads, slot), net = padNets[Int(slot)]
            guard net != .max, let netID = NetID(board.document, net) else { continue }
            var island = Island(), reached: Set<PrimitiveRef> = [seed], queue = objectsOf[seed] ?? [], head = 0
            if queue.isEmpty || queue.contains(where: { shape($0) == nil }) { island.unread = true; island.keeps = true }
            while head < queue.count, !cancelled {
                if Task.isCancelled { cancelled = true; break }
                let i = queue[head]; head += 1; pass += 1
                let a = shape(i), b = boxes[i], layer = scene.objects[i].layer, source = scene.objects[i].identity.pcb!
                func near(_ c: SceneBounds) -> Bool {
                    c.minX <= b.maxX + tolerance && b.minX <= c.maxX + tolerance && c.minY <= b.maxY + tolerance && b.minY <= c.maxY + tolerance
                }
                func test(_ j: Int) {
                    guard seen[j] != pass else { return }
                    seen[j] = pass
                    let o = scene.objects[j], ref = o.identity.pcb!
                    guard !reached.contains(ref), layer == o.layer || layer == multi || o.layer == multi, near(boxes[j]) else { return }
                    guard let a, let q = shape(j), let touch = PCBManufacturingConnectivity.touches(a, q) else {
                        island.keeps = true; island.uncertain.insert(a == nil ? source : ref); return
                    }
                    guard touch else { return }
                    reached.insert(ref)
                    if ref.kind == .pads { island.pads.insert(ref) }
                    else if free(ref) {
                        island.copper.insert(ref); queue += objectsOf[ref] ?? []
                        let c = boxes[j]
                        // ponytail: every plane of the net counts, whatever the via's span (a blind via is kept too).
                        if ref.kind == .vias, planes.positions.keys.contains(where: { planes.join($0, netID, ScenePoint(x: (c.minX + c.maxX) / 2, y: (c.minY + c.maxY) / 2)) != nil }) { island.keeps = true }
                    } else { island.keeps = true }
                }
                let r = cells(.init(minX: b.minX - tolerance, minY: b.minY - tolerance, maxX: b.maxX + tolerance, maxY: b.maxY + tolerance))
                // A query wider than the occupied cells walks those instead.
                let keys = r.x.count * r.y.count <= grid.count
                    ? r.x.flatMap { x in r.y.map { Cell(net: net, x: x, y: $0) } }
                    : grid.keys.filter { $0.net == net && r.x.contains($0.x) && r.y.contains($0.y) }
                for key in keys { for j in grid[key] ?? [] { test(j) } }
                for j in large[net] ?? [] { test(j) }
                for (ref, c) in undrawn[net] ?? [] where near(c) { island.keeps = true; island.uncertain.insert(ref) }
            }
            if cancelled { island.unread = true; island.keeps = true }
            result[slot] = island
        }
        return result
    }
}
