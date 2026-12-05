// Spatial index of one board version (Architecture 4): per layer, a packed R-tree over the
// bounding boxes of the primitives on that layer, built from the tables in one pass.
import SwiftiumModel

/// An axis-aligned box in ticks, edges included. A box with `min > max` is empty.
public struct BoundingBox: Hashable, Codable, Sendable {
    public var minX, minY, maxX, maxY: Int64

    public init(minX: Int64, minY: Int64, maxX: Int64, maxY: Int64) {
        self.minX = minX
        self.minY = minY
        self.maxX = maxX
        self.maxY = maxY
    }

    /// `x`, `y` grown by `reach` on every side.
    init(x: Int64, y: Int64, reach: Int64) {
        self.init(minX: x - reach, minY: y - reach, maxX: x + reach, maxY: y + reach)
    }

    public static let empty = BoundingBox(minX: .max, minY: .max, maxX: .min, maxY: .min)

    public var isEmpty: Bool { minX > maxX || minY > maxY }

    /// Whether the boxes share a point; an empty box meets nothing.
    @inline(__always)
    public func intersects(_ other: Self) -> Bool {
        max(minX, other.minX) <= min(maxX, other.maxX) && max(minY, other.minY) <= min(maxY, other.maxY)
    }

    @inline(__always)
    public mutating func formUnion(_ other: Self) {
        minX = min(minX, other.minX)
        minY = min(minY, other.minY)
        maxX = max(maxX, other.maxX)
        maxY = max(maxY, other.maxY)
    }

    @inline(__always)
    mutating func add(x: Int64, y: Int64, reach: Int64 = 0) { formUnion(BoundingBox(x: x, y: y, reach: reach)) }
}

/// The primitive tables of `Board`, in `Board.primitiveTables` order.
public enum PrimitiveKind: UInt8, CaseIterable, Comparable, Codable, Sendable {
    case tracks, arcs, pads, vias, fills, regions, shapeBasedRegions, texts, bodies

    /// The table name, as `Board.primitiveTables` and `swiftium dump --kind` spell it.
    public var name: String { Board.primitiveKindNames[Int(rawValue)] }

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    public init(from decoder: any Decoder) throws {
        let name = try String(from: decoder)
        guard let i = Board.primitiveKindNames.firstIndex(of: name) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "kind \(name)"))
        }
        self.init(rawValue: UInt8(i))!
    }

    public func encode(to encoder: any Encoder) throws { try name.encode(to: encoder) }
}

/// One primitive of the indexed board version: its table and slot (the slot of its typed ID).
public struct PrimitiveRef: Hashable, Comparable, Codable, Sendable, CustomStringConvertible {
    public var kind: PrimitiveKind
    public var slot: UInt32

    public init(_ kind: PrimitiveKind, _ slot: UInt32) {
        self.kind = kind
        self.slot = slot
    }

    public static func < (a: Self, b: Self) -> Bool { (a.kind, a.slot) < (b.kind, b.slot) }

    /// As the typed ID prints it: `Track(5)`.
    public var description: String {
        let type: Any.Type = switch kind {
        case .tracks: Track.self
        case .arcs: Arc.self
        case .pads: Pad.self
        case .vias: Via.self
        case .fills: Fill.self
        case .regions: Region.self
        case .shapeBasedRegions: ShapeBasedRegion.self
        case .texts: PcbText.self
        case .bodies: ComponentBody.self
        }
        return "\(type)(\(slot))"
    }
}

/// What changed in one primitive table between two versions of a board (`Board.changedSlots`), ascending slots.
struct SlotChanges: Sendable, Equatable {
    /// Live in both, row differs.
    var changed: [Int] = []
    /// Live only in the new version (an append, or an undone delete).
    var added: [Int] = []
    /// Live only in the old version (a delete, or an undone append).
    var removed: [Int] = []
    var isEmpty: Bool { changed.isEmpty && added.isEmpty && removed.isEmpty }
    var count: Int { changed.count + added.count + removed.count }
    /// Every live slot of the new version the change touches: the rows a builder reads again.
    var live: [Int] { changed + added }
}

extension Board {
    static let primitiveKindNames = [
        "tracks", "arcs", "pads", "vias", "fills", "regions", "shapeBasedRegions", "texts", "bodies",
    ]

    /// The slots of each primitive kind whose rows differ from `old`'s (kinds without any change left out), comparing only the
    /// slots written since the versions parted (`Table.slotsThatMayDiffer`, in both directions: the new version may have fewer
    /// slots, as an undo of an append publishes the older snapshot). Nil only when a table is not a version of `old`'s (a
    /// reparse). Counts the rows compared (`WorkCount.rowCompares`).
    func changedSlots(from old: Board) -> [PrimitiveKind: SlotChanges]? {
        func changes<S: RowStorage>(_ a: Table<S>, _ b: Table<S>) -> SlotChanges? where S.Row: Equatable {
            guard let candidates = b.slotCount >= a.slotCount ? b.slotsThatMayDiffer(from: a, growing: true) : a.slotsThatMayDiffer(from: b, growing: true) else { return nil }
            WorkCount.record(.rowCompares, b.document, count: candidates.count)
            var slots = SlotChanges()
            for s in candidates {
                switch (a.isLive(s), b.isLive(s)) {
                case (true, true): if a.columns.row(at: s, document: a.document) != b.columns.row(at: s, document: b.document) { slots.changed.append(s) }
                case (false, true): slots.added.append(s)
                case (true, false): slots.removed.append(s)
                case (false, false): break
                }
            }
            return slots
        }
        var result: [PrimitiveKind: SlotChanges] = [:]
        for (kind, slots) in [(PrimitiveKind.tracks, changes(old.tracks, tracks)), (.arcs, changes(old.arcs, arcs)), (.pads, changes(old.pads, pads)),
                              (.vias, changes(old.vias, vias)), (.fills, changes(old.fills, fills)), (.regions, changes(old.regions, regions)),
                              (.shapeBasedRegions, changes(old.shapeBasedRegions, shapeBasedRegions)), (.texts, changes(old.texts, texts)),
                              (.bodies, changes(old.bodies, bodies))] {
            guard let slots else { return nil }
            if !slots.isEmpty { result[kind] = slots }
        }
        return result
    }

    /// `old`'s pad stacks, or as many with the changed ones used by no pad but `pads` (changed slots of the same live slots):
    /// a pad's Properties edit stores its own stack (`PcbProperties.store`), which only that pad's objects, openings and index
    /// box read, so they are rebuilt with the pad. A grown list (DF-751: a pad appended with its own stack) is one whose appended
    /// stacks count as changed: only `pads` (where the appended pads are) may use them; a shrunk one (its undo) names no stack
    /// a pad of this version uses beyond its end.
    func samePadStacks(as old: Board, apartFrom pads: [Int]) -> Bool {
        var changed = Set((min(old.padStacks.count, padStacks.count)..<padStacks.count).map(UInt32.init))
        // Through the buffers, `while`: Debug iterates ranges and arrays through generic witnesses.
        old.padStacks.withUnsafeBufferPointer { a in padStacks.withUnsafeBufferPointer { b in
            guard a.baseAddress != b.baseAddress else { return }
            var i = -1
            while i + 1 < min(a.count, b.count) { i += 1; if a[i] != b[i] { changed.insert(UInt32(i)) } }
        } }
        guard !changed.isEmpty else { return true }
        // The other pads' rows are `old`'s: none of them may use a changed stack.
        let own = Set(pads), pageSize = Column<UInt32?>.pageSize
        var shared = false
        for (p, page) in self.pads.columns.stack.pages.enumerated() where !shared {
            page.withUnsafeBufferPointer { stacks in
                var j = -1
                while j + 1 < stacks.count, !shared {
                    j += 1
                    if let s = stacks[j], changed.contains(s), !own.contains(p * pageSize + j),
                       self.pads.isLive(p * pageSize + j) { shared = true }   // dead gap slots keep a stack index
                }
            }
        }
        return !shared
    }

    func table(_ kind: PrimitiveKind) -> any PrimitiveTable {
        switch kind {
        case .tracks: tracks
        case .arcs: arcs
        case .pads: pads
        case .vias: vias
        case .fills: fills
        case .regions: regions
        case .shapeBasedRegions: shapeBasedRegions
        case .texts: texts
        case .bodies: bodies
        }
    }
}

/// Bounding boxes of primitives from their decoded fields: never smaller than the object,
/// sometimes larger (exact geometry comes with the scene builder, P3.1).
public enum PrimitiveBounds {
    /// The box of each slot of `kind`'s table; the columns are read once, not per call.
    public static func reader(_ kind: PrimitiveKind, of board: Board) -> (Int) -> BoundingBox {
        switch kind {
        case .tracks:
            let c = board.tracks.columns
            return { s in
                let half = (c.width[s] + 1) / 2
                return BoundingBox(
                    minX: min(c.startX[s], c.endX[s]) - half, minY: min(c.startY[s], c.endY[s]) - half,
                    maxX: max(c.startX[s], c.endX[s]) + half, maxY: max(c.startY[s], c.endY[s]) + half)
            }
        case .arcs:
            // ponytail: the whole circle; clip to the swept angles if selection needs it.
            let c = board.arcs.columns
            return { s in BoundingBox(x: c.centerX[s], y: c.centerY[s], reach: c.radius[s] + (c.width[s] + 1) / 2) }
        case .pads:
            // A full size as reach covers any rotation (half the diagonal is at most 0.71 of it).
            // Per pad stack: the largest size it holds and the largest pad offset (|x| + |y|).
            let stacks = board.padStacks.map { s in
                let sizes = [s.slotLength] + s.innerSizeX + s.innerSizeY + s.entries.flatMap { [$0.sizeX, $0.sizeY] }
                return (size: sizes.max()!, offset: zip(s.offsetX, s.offsetY).map { abs($0) + abs($1) }.max() ?? 0)
            }
            let c = board.pads.columns
            return { s in
                let (top, middle, bottom) = (c.top[s], c.middle[s], c.bottom[s])
                var size = max(c.holeSize[s], top.sizeX, top.sizeY, middle.sizeX, middle.sizeY, bottom.sizeX, bottom.sizeY)
                var offset: Int64 = 0
                if let stack = c.stack[s] {
                    size = max(size, stacks[Int(stack)].size)
                    offset = stacks[Int(stack)].offset
                }
                return BoundingBox(x: c.x[s], y: c.y[s], reach: size + offset)
            }
        case .vias:
            let c = board.vias.columns
            return { s in BoundingBox(x: c.x[s], y: c.y[s], reach: (max(c.diameter[s], c.holeSize[s]) + 1) / 2) }
        case .fills:
            let c = board.fills.columns
            return { s in
                var box = BoundingBox.empty
                box.add(x: c.x1[s], y: c.y1[s])
                box.add(x: c.x2[s], y: c.y2[s])
                guard c.rotation[s].truncatingRemainder(dividingBy: 360) != 0 else { return box }
                // Rotated about the centre: the circle through the corners.
                let (w, h) = (Double(box.maxX - box.minX), Double(box.maxY - box.minY))
                let reach = Int64(((w * w + h * h).squareRoot() / 2).rounded(.up)) + 1
                return BoundingBox(
                    x: box.minX + (box.maxX - box.minX) / 2, y: box.minY + (box.maxY - box.minY) / 2, reach: reach)
            }
        case .regions:
            let (pool, contours) = (board.contours, board.regions.columns.contours)
            return { s in contourBounds(pool[contours[s].lowerBound]) }
        case .shapeBasedRegions:
            let (pool, outlines) = (board.shapeOutlines, board.shapeBasedRegions.columns.outline)
            return { s in
                var box = BoundingBox.empty
                for v in pool[outlines[s]] {
                    box.add(x: v.x, y: v.y)
                    if v.isArc { box.add(x: v.centerX, y: v.centerY, reach: v.radius) }
                }
                return box
            }
        case .texts:
            // ponytail: no glyph extents yet; one height per byte plus one around the anchor
            // in every direction. Replace with the laid-out text box when glyphs exist (P3).
            let c = board.texts.columns
            return { s in
                BoundingBox(x: c.x[s], y: c.y[s], reach: c.height[s] * Int64(c.text[s].utf8.count + 1) + c.strokeWidth[s])
            }
        case .bodies:
            let (pool, contours) = (board.contours, board.bodies.columns.contours)
            return { s in contourBounds(pool[contours[s].lowerBound]) }
        }
    }

    /// Fractional coordinates rounded outwards.
    private static func contourBounds(_ points: ArraySlice<ContourPoint>) -> BoundingBox {
        var box = BoundingBox.empty
        for p in points {
            box.minX = min(box.minX, p.x.whole)
            box.minY = min(box.minY, p.y.whole)
            box.maxX = max(box.maxX, p.x.fraction == 0 ? p.x.whole : p.x.whole + 1)
            box.maxY = max(box.maxY, p.y.fraction == 0 ? p.y.whole : p.y.whole + 1)
        }
        return box
    }
}

/// Every live primitive of a board version by stored layer, for bulk "objects on layer L
/// meeting rect R" queries. A value; build it off the document actor after publication.
/// Objects are filed under their header layer: multi-layer pads and vias are on Multi-Layer.
public struct SpatialIndex: Sendable {
    public let document: DocumentID
    /// One layer's packed tree and the changes since it was packed (`init(patching:)`): `removed` filters its leaves, `added`
    /// is scanned linearly; a changed box or layer is a removal plus an addition. `count` is the live entries.
    /// ponytail: linear overlay scan, the layer repacked past `repackAt` entries; a dynamic R-tree only if profiles ask.
    private struct Layer: Sendable {
        var tree: PackedRTree
        var removed: Set<PrimitiveRef> = []
        var added: [(box: BoundingBox, ref: PrimitiveRef)] = []
        var count: Int
    }
    static let repackAt = 1024, patchLimit = 4096
    private var trees: [PcbLayer: Layer]
    /// The copper stack in order (`Board.copperLayers`) and, for the Multi-Layer pads and vias, the stack positions their copper
    /// reaches (bit i = `copper[i]`), as the scene builder puts them on each layer (`forEachCopper`).
    private let copper: [PcbLayer]
    private var copperMasks: [PrimitiveRef: UInt64]
    /// The layers the masked entries are filed under (Multi-Layer, unless a via's header names another).
    private var maskedLayers: Set<PcbLayer>

    public init(_ board: Board) {
        WorkCount.record(.index, board.document)
        var bucketOf: [PcbLayer: Int] = [:]
        var buckets: [(layer: PcbLayer, boxes: [BoundingBox], refs: [PrimitiveRef])] = []
        let copper = board.copperLayers
        var masks: [PrimitiveRef: UInt64] = [:], maskedLayers = Set<PcbLayer>()
        for kind in PrimitiveKind.allCases {
            let table = board.table(kind)
            let layers = table.header.layer, bounds = PrimitiveBounds.reader(kind, of: board)
            var last: (layer: PcbLayer, bucket: Int)?
            for s in 0..<table.slotCount where table.isLive(s) {
                let layer = layers[s]
                if layer != last?.layer {
                    let bucket = bucketOf[layer] ?? buckets.count
                    if bucket == buckets.count {
                        bucketOf[layer] = bucket
                        buckets.append((layer, [], []))
                    }
                    last = (layer, bucket)
                }
                let ref = PrimitiveRef(kind, UInt32(s))
                buckets[last!.bucket].boxes.append(bounds(s))
                buckets[last!.bucket].refs.append(ref)
                if let mask = Self.copperMask(kind, s, of: board, copper: copper) { masks[ref] = mask; maskedLayers.insert(layer) }
            }
        }
        document = board.document
        trees = Dictionary(uniqueKeysWithValues: buckets.map { ($0.layer, Layer(tree: PackedRTree($0.boxes, $0.refs), count: $0.refs.count)) })
        self.copper = copper; copperMasks = masks; self.maskedLayers = maskedLayers
    }

    /// `board`'s index from `previous`, the index of `old`, an earlier version: the changed rows' boxes, the added and removed rows
    /// and the layer changes go into the layers' overlays (a layer is repacked past `repackAt` entries), so every query meets the
    /// same primitives as a full build's (their order within a query may differ). Nil, for a full build, when the boards are of
    /// another document or not versions of each other (a reparse), a pad stack other than the changed pads' own, the copper stack
    /// changed, a contour or shape outline both pools hold differs (appended ones, an edit's, are fine: `sharesPrefix`), or more
    /// than `patchLimit` rows changed.
    public init?(patching previous: SpatialIndex, from old: Board, to board: Board) {
        guard previous.document == board.document, old.document == board.document,
              board.contours.sharesPrefix(with: old.contours), board.shapeOutlines.sharesPrefix(with: old.shapeOutlines),
              let changed = board.changedSlots(from: old), changed.values.reduce(0, { $0 + $1.count }) <= Self.patchLimit,
              board.samePadStacks(as: old, apartFrom: changed[.pads]?.live ?? []), old.copperLayers == board.copperLayers else { return nil }
        self = previous
        for (kind, slots) in changed {
            let oldLayers = old.table(kind).header.layer, layers = board.table(kind).header.layer
            let oldBox = PrimitiveBounds.reader(kind, of: old), box = PrimitiveBounds.reader(kind, of: board)
            for s in slots.removed { remove(PrimitiveRef(kind, UInt32(s)), on: oldLayers[s]) }
            for s in slots.added { add(PrimitiveRef(kind, UInt32(s)), box(s), on: layers[s], mask: Self.copperMask(kind, s, of: board, copper: copper)) }
            for s in slots.changed {
                let ref = PrimitiveRef(kind, UInt32(s)), mask = Self.copperMask(kind, s, of: board, copper: copper)
                if oldLayers[s] != layers[s] || oldBox(s) != box(s) { remove(ref, on: oldLayers[s]); add(ref, box(s), on: layers[s], mask: mask) }
                else if let mask { copperMasks[ref] = mask; maskedLayers.insert(layers[s]) } else { copperMasks.removeValue(forKey: ref) }
            }
        }
        for (layer, l) in trees where l.removed.count + l.added.count > Self.repackAt {
            var boxes: [BoundingBox] = [], refs: [PrimitiveRef] = []
            l.tree.forEachLeaf { box, ref in if !l.removed.contains(ref) { boxes.append(box); refs.append(ref) } }
            for (box, ref) in l.added { boxes.append(box); refs.append(ref) }
            trees[layer] = Layer(tree: PackedRTree(boxes, refs), count: refs.count)
        }
    }

    private mutating func remove(_ ref: PrimitiveRef, on layer: PcbLayer) {
        copperMasks.removeValue(forKey: ref)
        guard var l = trees[layer] else { return }
        if let i = l.added.firstIndex(where: { $0.ref == ref }) { l.added.remove(at: i) } else { l.removed.insert(ref) }
        l.count -= 1
        trees[layer] = l
    }

    /// A ref in `removed` filed again (an undone delete) keeps its stale leaf filtered and is found in `added`.
    private mutating func add(_ ref: PrimitiveRef, _ box: BoundingBox, on layer: PcbLayer, mask: UInt64?) {
        var l = trees[layer] ?? Layer(tree: PackedRTree([], []), count: 0)
        l.added.append((box, ref)); l.count += 1
        trees[layer] = l
        if let mask { copperMasks[ref] = mask; maskedLayers.insert(layer) }
    }

    /// The copper stack positions (bit i = `copper[i]`) a via's or a Multi-Layer pad's copper reaches, the rule the scene builder
    /// (`PCBSceneBuilder.build`, part 1) uses to put one object of them on each layer: a via's span minus its removed inner
    /// lands (nil span: nothing drawn), a pad's stack minus removed layers, hole-only and invalid shapes. Nil for other entries.
    static func copperMask(_ kind: PrimitiveKind, _ s: Int, of board: Board, copper: [PcbLayer]) -> UInt64? {
        let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF)
        var mask: UInt64 = 0
        switch kind {
        case .vias:
            let r = board.vias.columns.row(at: s, document: board.document)
            guard let start = copper.firstIndex(of: r.startLayer), let end = copper.firstIndex(of: r.endLayer), r.diameter > 0 else { return 0 }
            for i in min(start, end)...max(start, end) where i < 64 {
                if copper[i] != top, copper[i] != bottom, r.landRemoved(on: copper[i]) == true { continue }
                mask |= 1 << UInt64(i)
            }
        case .pads where board.pads.columns.header.layer[s].rawValue == 0x0103_000F:
            let r = board.pads.columns.row(at: s, document: board.document)
            let stack = r.stack.flatMap { Int($0) < board.padStacks.count ? board.padStacks[Int($0)] : nil }
            for (i, layer) in copper.enumerated() where i < 64 && padDrawn(r, stack: stack, on: layer) { mask |= 1 << UInt64(i) }
        default: return nil
        }
        return mask
    }

    /// Whether the scene builder draws pad `r` on `layer` (`PCBSceneBuilder.build`, part 1, the same tests in the same order): its
    /// rotation is a display angle, its stack keeps the layer, the land there is not hole-only and its shape is one it draws.
    static func padDrawn(_ r: Pad, stack: PadStack?, on layer: PcbLayer) -> Bool {
        let top = PcbLayer(0x0100_0001), bottom = PcbLayer(0x0100_FFFF)
        guard SceneAngle.rotation(r.rotation) != nil else { return false }
        let isCopper = layer.rawValue >> 16 == 0x0100 || layer.rawValue >> 16 == 0x0101
        let slot = layer == bottom ? 31 : layer == top || !isCopper ? 0 : max(0, Int(layer.rawValue & 0xFFFF) - 1)
        guard let (shape, _) = resolvedPadShape(r, stack: stack, slot: slot, layer: layer, top: top, bottom: bottom) else { return false }
        if r.holeSize > 0, shape.sizeX == 0 && shape.sizeY == 0 || !r.plated && shape.sizeX <= 0 && shape.sizeY <= 0 { return false }
        return [1, 2, 3, 9].contains(shape.shape) && shape.sizeX > 0 && shape.sizeY > 0
    }

    /// Layers holding at least one primitive, by id.
    public var layers: [PcbLayer] { trees.filter { $0.value.count > 0 }.keys.sorted { $0.rawValue < $1.rawValue } }

    /// Whether no scene object of an entry filed under `layer` is drawn when the layers of `hidden` are hidden and Multi-Layer
    /// objects on the layers of `multiLayerHidden` too. The scene builder draws an entry's objects on its own layer, except a
    /// Multi-Layer pad's or a via's copper (`copperMask`): Multi-Layer objects on the copper stack, or its hole alone on its layer.
    public func undrawn(_ layer: PcbLayer, hidden: Set<PcbLayer>, multiLayerHidden: Set<PcbLayer>) -> Bool {
        guard hidden.contains(layer) else { return false }
        // Solder and paste openings (0x01030008...0B) carry their pad's, via's or primitive's identity: a copper tree's entries
        // also draw on the openings' layers (top: 08, 0A; bottom: 09, 0B; a masked tree, a via filed under Top or Bottom
        // included, or any other copper tree: all four).
        // ponytail: a ShapeBasedRegions6 twin that does not match its Regions6 record takes its opening from the Regions6 layer
        // but is filed under its own header; on a non-copper header its tree may be skipped while that opening is drawn (rare).
        let all: [UInt32] = [0x01030008, 0x01030009, 0x0103000A, 0x0103000B]
        let openings: [UInt32] = maskedLayers.contains(layer) ? all : layer.rawValue == 0x01000001 ? [0x01030008, 0x0103000A]
            : layer.rawValue == 0x0100FFFF ? [0x01030009, 0x0103000B] : copper.contains(layer) ? all : []
        guard openings.allSatisfy({ hidden.contains(PcbLayer($0)) }) else { return false }
        return !maskedLayers.contains(layer) || multiLayerHidden.contains(layer) && copper.allSatisfy(multiLayerHidden.contains)
    }

    /// Calls `body` with every primitive on `layer` whose bounding box meets `rect`, in no
    /// particular order.
    public func forEach(on layer: PcbLayer, intersecting rect: BoundingBox, _ body: (PrimitiveRef) -> Void) {
        forEachBox(on: layer, intersecting: rect) { body($1) }
    }

    /// `forEach(on:intersecting:)` with each primitive's index box.
    public func forEachBox(on layer: PcbLayer, intersecting rect: BoundingBox, _ body: (BoundingBox, PrimitiveRef) -> Void) {
        guard let l = trees[layer] else { return }
        if l.removed.isEmpty { l.tree.forEachBox(intersecting: rect, body) } else { l.tree.forEachBox(intersecting: rect) { if !l.removed.contains($1) { body($0, $1) } } }
        for (box, ref) in l.added where box.intersects(rect) { body(box, ref) }
    }

    /// Copper on `layer`: the entries filed under it plus the Multi-Layer pads and vias whose copper reaches it (via span minus
    /// removed lands, pad stack minus removed layers), the rule the scene builder uses to put them on each layer (`copperMask`).
    /// A masked entry counts by its copper alone, wherever it is filed; on a layer outside the stack only the plain entries.
    public func forEachCopper(on layer: PcbLayer, intersecting rect: BoundingBox, _ body: (PrimitiveRef) -> Void) {
        let bit = copper.firstIndex(of: layer).flatMap { $0 < 64 ? UInt64(1) << UInt64($0) : nil }
        forEach(on: layer, intersecting: rect) { ref in
            guard let mask = copperMasks[ref] else { body(ref); return }
            if let bit, mask & bit != 0 { body(ref) }
        }
        guard let bit else { return }
        for filed in maskedLayers where filed != layer {
            forEach(on: filed, intersecting: rect) { ref in if let mask = copperMasks[ref], mask & bit != 0 { body(ref) } }
        }
    }

    /// Every via and Multi-Layer pad (the masked entries) near `rect`, whatever layers its copper reaches: the owners of the
    /// rule check's plated barrels at removed lands (`PcbCopper.barrels`).
    func forEachMasked(intersecting rect: BoundingBox, _ body: (PrimitiveRef) -> Void) {
        for filed in maskedLayers { forEach(on: filed, intersecting: rect) { if copperMasks[$0] != nil { body($0) } } }
    }
}

/// The primitives on one layer of the index, sorted by ID.
public struct LayerRectQuery: Query {
    public var layer: PcbLayer
    public var rect: BoundingBox

    public init(layer: PcbLayer, rect: BoundingBox) {
        self.layer = layer
        self.rect = rect
    }

    public func run(on index: SpatialIndex) -> [PrimitiveRef] {
        var hits: [PrimitiveRef] = []
        index.forEach(on: layer, intersecting: rect) { hits.append($0) }
        return hits.sorted()
    }
}

/// A static R-tree packed bottom-up from boxes in Hilbert order of their centres: leaves
/// first, then each level of parents, `nodeSize` children per parent, the root last.
struct PackedRTree: Sendable {
    static let nodeSize = 16
    /// Every level's boxes; level `l` is `levelEnds[l - 1]..<levelEnds[l]` (level 0 from 0). Read by `PcbNarrowBatch`.
    private(set) var boxes: [BoundingBox] = []
    private(set) var refs: [PrimitiveRef] = []
    private(set) var levelEnds: [Int] = []

    init(_ leafBoxes: [BoundingBox], _ leafRefs: [PrimitiveRef]) {
        let n = leafBoxes.count
        guard n > 0 else { return }
        var extent = BoundingBox.empty
        for box in leafBoxes { extent.formUnion(box) }
        // Hilbert key of each centre on a 2^16 grid over the extent, the index in the low bits.
        let (x0, y0) = (Double(extent.minX), Double(extent.minY))
        let sx = 65535 / max(1, Double(extent.maxX) - x0), sy = 65535 / max(1, Double(extent.maxY) - y0)
        @inline(__always) func grid(_ low: Int64, _ high: Int64, _ origin: Double, _ scale: Double) -> UInt32 {
            UInt32(min(65535, max(0, ((Double(low) + Double(high)) / 2 - origin) * scale)))
        }
        // `while` loops over buffers: Debug iterates ranges and arrays through generic witnesses (seconds on large boards).
        var keys = [UInt64](repeating: 0, count: n)
        leafBoxes.withUnsafeBufferPointer { leafBoxes in keys.withUnsafeMutableBufferPointer { keys in
            var i = 0
            while i < n {
                let box = leafBoxes[i]
                keys[i] = UInt64(hilbert(grid(box.minX, box.maxX, x0, sx), grid(box.minY, box.maxY, y0, sy))) << 32 | UInt64(i)
                i += 1
            }
        } }
        radixSortByHighWord(&keys)
        boxes.reserveCapacity(n + n / (Self.nodeSize - 1) + 1)
        refs.reserveCapacity(n)
        keys.withUnsafeBufferPointer { keys in leafBoxes.withUnsafeBufferPointer { leafBoxes in leafRefs.withUnsafeBufferPointer { leafRefs in
            var k = 0
            while k < n {
                let i = Int(truncatingIfNeeded: keys[k] & 0xFFFF_FFFF)
                boxes.append(leafBoxes[i])
                refs.append(leafRefs[i])
                k += 1
            }
        } } }
        var start = 0
        levelEnds = [n]
        while levelEnds.last! - start > 1 {
            let end = levelEnds.last!
            for first in stride(from: start, to: end, by: Self.nodeSize) {
                var union = BoundingBox.empty
                for c in first..<min(first + Self.nodeSize, end) { union.formUnion(boxes[c]) }
                boxes.append(union)
            }
            start = end
            levelEnds.append(boxes.count)
        }
    }

    /// Every leaf (level 0) with its box, in tree order.
    func forEachLeaf(_ body: (BoundingBox, PrimitiveRef) -> Void) {
        var i = 0 // `while`: Debug iterates a range through generic witnesses
        while i < refs.count { body(boxes[i], refs[i]); i += 1 }
    }

    func forEach(intersecting rect: BoundingBox, _ body: (PrimitiveRef) -> Void) { forEachBox(intersecting: rect) { body($1) } }

    /// `forEach(intersecting:)` with each leaf's box, in descending leaf order (depth first, last child first).
    /// pcb-perf P2: a node inside `rect` lists its leaves (a contiguous run of level 0) without visiting its inner nodes, and the
    /// walk goes through buffers with `while` (Debug iterates ranges and arrays through generic witnesses): the TI board's
    /// whole-board rectangle meets 170k leaves.
    func forEachBox(intersecting rect: BoundingBox, _ body: (BoundingBox, PrimitiveRef) -> Void) {
        guard let top = levelEnds.indices.last else { return }
        boxes.withUnsafeBufferPointer { boxes in refs.withUnsafeBufferPointer { refs in levelEnds.withUnsafeBufferPointer { ends in
            func levelStart(_ level: Int) -> Int { level == 0 ? 0 : ends[level - 1] }
            var stack: [(node: Int, level: Int)] = [], root = levelStart(top)
            while root < ends[top] { stack.append((root, top)); root += 1 }
            while let (node, level) = stack.popLast() {
                let box = boxes[node]
                guard box.intersects(rect) else { continue }
                if level == 0 || rect.minX <= box.minX && box.maxX <= rect.maxX && rect.minY <= box.minY && box.maxY <= rect.maxY {
                    var span = 1, l = 0
                    while l < level { span *= Self.nodeSize; l += 1 }
                    let first = (node - levelStart(level)) * span
                    var leaf = min(first + span, ends[0])
                    // An empty leaf box meets nothing, even under a parent inside `rect`.
                    while leaf > first { leaf -= 1; if boxes[leaf].intersects(rect) { body(boxes[leaf], refs[leaf]) } }
                    continue
                }
                var child = levelStart(level - 1) + (node - levelStart(level)) * Self.nodeSize
                let end = min(child + Self.nodeSize, ends[level - 1])
                while child < end { stack.append((child, level - 1)); child += 1 }
            }
        } } }
    }
}

/// Distance of `(x, y)` (16-bit each) along the Hilbert curve that fills the 2^16 grid.
/// Branch-free: one quadrant step per bit, the rotation done with masks.
@inline(__always)
func hilbert(_ x: UInt32, _ y: UInt32) -> UInt32 {
    var (x, y, d) = (x, y, UInt32(0)), k: UInt32 = 16
    while k > 0 { // `while`: Debug iterates a stride through generic witnesses
        k -= 1
        let rx = x >> k & 1, ry = y >> k & 1
        d |= (3 * rx ^ ry) << (2 * k)
        // ry == 0: mirror when rx == 1, then swap x and y.
        let mirror = 0xFFFF & (0 &- (rx & ~ry & 1))
        x ^= mirror
        y ^= mirror
        let swap = (x ^ y) & (0 &- (~ry & 1))
        x ^= swap
        y ^= swap
    }
    return d
}

/// Sorts by the high 32 bits, keeping the order of equal ones: LSD radix, 8 bits per pass.
func radixSortByHighWord(_ keys: inout [UInt64]) {
    var other = [UInt64](repeating: 0, count: keys.count)
    // `while` loops over buffers: Debug iterates ranges and arrays through generic witnesses.
    for shift in [UInt64(32), 40, 48, 56] {
        var starts = [Int](repeating: 0, count: 257)
        keys.withUnsafeBufferPointer { keys in other.withUnsafeMutableBufferPointer { other in starts.withUnsafeMutableBufferPointer { starts in
            var i = 0
            while i < keys.count { starts[Int(truncatingIfNeeded: keys[i] >> shift & 0xFF) + 1] += 1; i += 1 }
            i = 1
            while i <= 256 { starts[i] += starts[i - 1]; i += 1 }
            i = 0
            while i < keys.count {
                let digit = Int(truncatingIfNeeded: keys[i] >> shift & 0xFF)
                other[starts[digit]] = keys[i]
                starts[digit] += 1
                i += 1
            }
        } } }
        swap(&keys, &other)
    }
}
