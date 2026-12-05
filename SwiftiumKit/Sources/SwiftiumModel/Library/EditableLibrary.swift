import Foundation

public typealias EditableLibraryItemID = ID<EditableLibraryItem>

/// One complete item, including records outside the displayed part or display mode.
public struct EditableLibraryItem: Sendable, Equatable {
    public var name: String
    public var description: String
    public var height: Int64 = 0
    public var stepBodies: [UInt32:FootprintSTEPBody] = [:]
    public var storage: String
    public var issue: String?
    public var storageIsPresent: Bool
    public var problems: [String]
    public var schematic: Schematic?
    public var board: Board?
    public var fonts: [SchematicFont]
    public var copiedPrimitives: [LibraryObjectID:CopiedLibraryPrimitive] = [:]
    /// Required native embedded font records per copied PCB text, with their count header.
    public var copiedPCBFonts: [LibraryObjectID:Data] = [:]
    /// False for a lazily opened library's stub (`EditableLibraryArchive(loading: .names)`): its directory entry only (name,
    /// description, storage, a directory issue), no symbol or footprint until it is parsed on demand. Edits refuse a stub.
    public var isLoaded = true
    public init(name: String, description: String = "", storage: String, schematic: Schematic? = nil, board: Board? = nil, fonts: [SchematicFont] = [], issue: String? = nil, storageIsPresent: Bool = true, problems: [String] = []) {
        self.name = name; self.description = description; self.storage = storage; self.issue = issue; self.storageIsPresent = storageIsPresent; self.problems = problems
        self.schematic = schematic; self.board = board; self.fonts = fonts
    }
    public static func == (a: Self, b: Self) -> Bool {
        guard a.name == b.name, a.description == b.description, a.height == b.height, a.stepBodies == b.stepBodies, a.storage == b.storage, a.fonts == b.fonts, a.issue == b.issue, a.storageIsPresent == b.storageIsPresent, a.problems == b.problems, a.copiedPrimitives == b.copiedPrimitives, a.copiedPCBFonts == b.copiedPCBFonts, a.isLoaded == b.isLoaded else { return false }
        switch (a.schematic, b.schematic, a.board, b.board) {
        case let (a?, b?, nil, nil): return a.hasSameContent(as: b)
        case let (nil, nil, a?, b?): return a.hasSameContent(as: b)
        case (nil,nil,nil,nil): return true
        default: return false
        }
    }
}
public struct EditableLibraryItemColumns: RowStorage {
    public private(set) var rows = Column<EditableLibraryItem>()
    public init() {}
    public func row(at slot: Int, document: DocumentID) -> EditableLibraryItem { rows[slot] }
    // Item equality compares content, but a staging fork must also replace its runtime slot counters.
    public mutating func store(_ row: EditableLibraryItem, at slot: Int, document: DocumentID) { rows.store(row, at: slot, replacingEqual: true) }
}
public struct EditableLibrary: Sendable {
    public enum Kind: String, Codable, Sendable { case schematic, pcb }
    public let document: DocumentID
    public let kind: Kind
    public var items: Table<EditableLibraryItemColumns>
    public var order: [EditableLibraryItemID] = []
    /// PcbLib view state, not content: the layer the file was last edited on (`CFG2D.CURRENTLAYER`).
    public var currentLayer: PcbLayer?
    /// View state too: the snap grid the file stores, in 1/10000 mil (editor-ux G6: it wins over the Settings default).
    public var snapGrid: Double?
    public init(kind: Kind, document: DocumentID = DocumentID()) {
        self.document = document; self.kind = kind; items = Table(document: document)
    }
    /// Throwaway staging with private slot counters; replay against the live version keeps the same IDs.
    public func forked() throws(CommandError) -> Self {
        var copy = self; copy.items = items.forked()
        for id in order {
            var item = items[id]!
            if var sheet = item.schematic { sheet.nodes = sheet.nodes.forked(); item.schematic = sheet }
            if let board = item.board { item.board = board.forked() }
            try copy.items.update(id, to: item)
        }
        return copy
    }
    public func hasSameContent(as other: Self) -> Bool {
        kind == other.kind && document == other.document && order == other.order && sameRows(items, other.items)
    }
    public func validate(unchangedFrom old: Self? = nil) throws(CommandError) {
        guard Set(order).count == order.count, Set(order) == Set(items.ids) else { throw .invalidArgument("Library item order is incomplete") }
        var names: Set<String> = [], storages: Set<String> = []
        for id in order {
            let item = items[id]!
            guard !item.name.isEmpty, !item.name.contains("\0"), names.insert(item.name.uppercased()).inserted,
                  !item.storage.isEmpty, item.storage.utf16.count <= 31,
                  !item.storage.contains(where: { "/\\:!".contains($0) || $0.asciiValue.map { $0 < 32 } == true }),
                  storages.insert(item.storage.uppercased()).inserted else { throw .invalidArgument("Invalid or duplicate library item name/storage") }
            if let oldItem = old?.items[id],item == oldItem { continue }
            switch (kind, item.schematic, item.board) {
            case let (.schematic, sheet?, nil):
                let ids = Set(sheet.nodes.ids)
                guard Set(sheet.drawingOrder) == ids, Set(sheet.drawingOrder).count == sheet.drawingOrder.count,
                      sheet.drawingOrder.first.flatMap({ sheet.nodes[$0]?.recordKind }) == 1 else { throw .invalidArgument("Symbol requires one ordered component root") }
                for nodeID in sheet.nodes.ids {
                    let node = sheet.nodes[nodeID]!
                    if let parent = node.parent, !ids.contains(parent) { throw .invalidArgument("Dangling symbol owner") }
                    var seen: Set<SchematicNodeID> = [nodeID], next = node.parent
                    while let current = next {
                        guard seen.insert(current).inserted else { throw .invalidArgument("Symbol ownership cycle") }
                        next = sheet.nodes[current]?.parent
                    }
                }
            case let (.pcb, nil, board?):
                guard item.stepBodies.keys.allSatisfy({ slot in ComponentBodyID(board.document,slot).map { board.bodies[$0] != nil } ?? false }) else { throw .invalidArgument("STEP metadata has no footprint body") }
                for body in item.stepBodies.values { try body.placement.validate() }
                if item.height != old?.items[id]?.height {
                    guard item.height >= 0,item.height <= Int64(Int32.max) else { throw .invalidArgument("Invalid footprint height") }
                }
            case (_,nil,nil) where item.issue != nil || !item.isLoaded: break
            default: throw .invalidArgument("Library geometry kind mismatch")
            }
        }
    }
    public func changedItems(comparedTo next: Self) -> Set<EditableLibraryItemID> {
        var changed: Set<EditableLibraryItemID> = []
        for slot in 0..<max(items.slotCount,next.items.slotCount) where !items.sharesContentPage(slot/4096,with:next.items) {
            let id = EditableLibraryItemID(document,UInt32(slot))!
            if items[id] != next.items[id] { changed.insert(id) }
        }
        return changed
    }
    public func changes(to next: Self) -> ChangeSet {
        var result = ChangeSet(categories: ["library"])
        for id in Set(items.ids).union(next.items.ids).sorted(by: { $0.slot < $1.slot }) {
            let a = items[id], b = next.items[id]
            if a == b { continue }
            let object = ChangeSet.Object(document: id.document, kind: "libraryItem", slot: id.slot)
            if a == nil { result.added.append(object) }
            else if b == nil { result.removed.append(object) }
            else if a != b { result.changed.append(object) }
            if let a, let b {
                if let x = a.schematic, let y = b.schematic { result.merge(x.changes(to: y)) }
                if let x = a.board, let y = b.board { result.merge(x.changes(to: y)) }
            } else if let sheet = a?.schematic ?? b?.schematic {
                let objects = sheet.nodes.ids.map { ChangeSet.Object(document: sheet.document, kind: "schematicNode", slot: $0.slot) }
                if a == nil { result.added += objects } else { result.removed += objects }
            } else if let board = a?.board ?? b?.board {
                let empty = Board(document: board.document)
                result.merge(a == nil ? empty.changes(to: board) : board.changes(to: empty))
            }
        }
        return result
    }
}

public func sameRows<S: RowStorage>(_ a: Table<S>, _ b: Table<S>) -> Bool where S.Row: Equatable {
    guard a.document == b.document,a.count == b.count else { return false }
    if a.sharesContent(with:b) { return true }
    for page in 0..<((max(a.slotCount,b.slotCount)+4095)/4096) where !a.sharesContentPage(page,with:b) {
        for slot in page*4096..<min(max(a.slotCount,b.slotCount),(page+1)*4096) {
            let id = ID<S.Row>(a.document,UInt32(slot))!
            if a[id] != b[id] { return false }
        }
    }
    return true
}

extension ChangeSet {
    public mutating func merge(_ other: Self) {
        added += other.added; removed += other.removed; changed += other.changed
        oldBounds = Self.union(oldBounds, other.oldBounds); newBounds = Self.union(newBounds, other.newBounds)
        categories = Array(Set(categories + other.categories)).sorted()
    }
    public static func union(_ a: Bounds?, _ b: Bounds?) -> Bounds? {
        guard let a else { return b }; guard let b else { return a }
        return .init(minX: min(a.minX,b.minX), minY: min(a.minY,b.minY), maxX: max(a.maxX,b.maxX), maxY: max(a.maxY,b.maxY))
    }
}
extension Schematic {
    public func hasSameContent(as other: Self) -> Bool {
        sameRows(nodes, other.nodes) && drawingOrder == other.drawingOrder && imageAssets == other.imageAssets && imageProblems == other.imageProblems
    }
    public func changes(to next: Self) -> ChangeSet {
        var result = ChangeSet(categories: ["geometry", "schematic"])
        geometryDiff(nodes, next.nodes, kind: "schematicNode", into: &result)
        return result
    }
}
extension Board {
    public func hasSameContent(as other: Self) -> Bool {
        guard sameRows(tracks,other.tracks), sameRows(arcs,other.arcs), sameRows(pads,other.pads), sameRows(vias,other.vias), sameRows(fills,other.fills) else { return false }
        guard sameRows(regions,other.regions), sameRows(shapeBasedRegions,other.shapeBasedRegions), sameRows(texts,other.texts), sameRows(bodies,other.bodies) else { return false }
        guard sameRows(components,other.components), sameRows(nets,other.nets), sameRows(layers,other.layers), sameRows(polygons,other.polygons), padStacks == other.padStacks else { return false }
        guard contours.count == other.contours.count, shapeOutlines.count == other.shapeOutlines.count else { return false }
        guard (0..<UInt32(contours.count)).allSatisfy({ contours[$0] == other.contours[$0] }), (0..<UInt32(shapeOutlines.count)).allSatisfy({ shapeOutlines[$0] == other.shapeOutlines[$0] }) else { return false }
        return planeRules == other.planeRules && maskRules == other.maskRules && planeIssues == other.planeIssues && maskIssues == other.maskIssues && layerStack == other.layerStack && rules == other.rules && classes == other.classes
    }
    public func changes(to next: Self) -> ChangeSet {
        var result = ChangeSet(categories: ["geometry", "pcb"])
        geometryDiff(tracks,next.tracks,kind:"track",into:&result); geometryDiff(arcs,next.arcs,kind:"arc",into:&result)
        geometryDiff(pads,next.pads,kind:"pad",into:&result); geometryDiff(vias,next.vias,kind:"via",into:&result)
        geometryDiff(fills,next.fills,kind:"fill",into:&result); geometryDiff(texts,next.texts,kind:"text",into:&result)
        geometryDiff(regions,next.regions,kind:"region",into:&result); geometryDiff(shapeBasedRegions,next.shapeBasedRegions,kind:"shapeRegion",into:&result)
        geometryDiff(bodies,next.bodies,kind:"body",into:&result); geometryDiff(components,next.components,kind:"component",into:&result)
        geometryDiff(nets,next.nets,kind:"net",into:&result); geometryDiff(layers,next.layers,kind:"layer",into:&result)
        geometryDiff(polygons,next.polygons,kind:"polygon",into:&result)
        func outlineBounds(_ board: Board,_ range: Range<UInt32>) -> ChangeSet.Bounds? {
            guard range.upperBound <= UInt32(board.contours.count) else { return nil }
            return bounds(range.flatMap { board.contours[$0].map { ($0.x.doubleValue,$0.y.doubleValue) } })
        }
        func sameContours(_ x: Range<UInt32>,_ y: Range<UInt32>) -> Bool {
            guard x.upperBound <= UInt32(contours.count),y.upperBound <= UInt32(next.contours.count) else { return false }
            return x.map { Array(contours[$0]) } == y.map { Array(next.contours[$0]) }
        }
        func shapeBounds(_ board: Board,_ index: UInt32) -> ChangeSet.Bounds? {
            guard index < UInt32(board.shapeOutlines.count) else { return nil }
            var points: [(Double,Double)] = []
            for v in board.shapeOutlines[index] {
                points.append((Double(v.x),Double(v.y)))
                if v.isArc { let r = Double(v.radius); points += [(Double(v.centerX)-r,Double(v.centerY)-r),(Double(v.centerX)+r,Double(v.centerY)+r)] }
            }
            return bounds(points)
        }
        for id in Set(regions.ids).union(next.regions.ids) {
            let a = regions[id],b = next.regions[id]
            let poolsDiffer = a.flatMap { a in b.map { !sameContours(a.contours,$0.contours) } } ?? false
            if a != b || poolsDiffer {
                if let a { result.oldBounds = ChangeSet.union(result.oldBounds,outlineBounds(self,a.contours)) }
                if let b { result.newBounds = ChangeSet.union(result.newBounds,outlineBounds(next,b.contours)) }
                if a == b,poolsDiffer { result.changed.append(.init(document:document,kind:"region",slot:id.slot)) }
            }
        }
        // A pad whose stack changed in place (`LibraryEdit.replacePadStack` on an unshared stack) keeps an equal row.
        for id in padStacks == next.padStacks ? [] : Array(pads.ids) {
            guard let a = pads[id], let b = next.pads[id], a == b, let i = a.stack.map(Int.init), i < padStacks.count, i < next.padStacks.count, padStacks[i] != next.padStacks[i] else { continue }
            result.changed.append(.init(document:document,kind:"pad",slot:id.slot))
            result.oldBounds = ChangeSet.union(result.oldBounds,geometryBounds(a)); result.newBounds = ChangeSet.union(result.newBounds,geometryBounds(b))
        }
        for id in Set(bodies.ids).union(next.bodies.ids) {
            let a = bodies[id],b = next.bodies[id]
            let poolsDiffer = a.flatMap { a in b.map { !sameContours(a.contours,$0.contours) } } ?? false
            if a != b || poolsDiffer {
                if let a { result.oldBounds = ChangeSet.union(result.oldBounds,outlineBounds(self,a.contours)) }
                if let b { result.newBounds = ChangeSet.union(result.newBounds,outlineBounds(next,b.contours)) }
                if a == b,poolsDiffer { result.changed.append(.init(document:document,kind:"body",slot:id.slot)) }
            }
        }
        for id in Set(shapeBasedRegions.ids).union(next.shapeBasedRegions.ids) {
            let a = shapeBasedRegions[id],b = next.shapeBasedRegions[id]
            let poolsDiffer = a.flatMap { a in b.map { b in
                guard a.outline < UInt32(shapeOutlines.count),b.outline < UInt32(next.shapeOutlines.count) else { return true }
                return shapeOutlines[a.outline] != next.shapeOutlines[b.outline] || !sameContours(a.holes,b.holes)
            } } ?? false
            if a != b || poolsDiffer {
                if let a { result.oldBounds = ChangeSet.union(result.oldBounds,ChangeSet.union(shapeBounds(self,a.outline),outlineBounds(self,a.holes))) }
                if let b { result.newBounds = ChangeSet.union(result.newBounds,ChangeSet.union(shapeBounds(next,b.outline),outlineBounds(next,b.holes))) }
                if a == b,poolsDiffer { result.changed.append(.init(document:document,kind:"shapeRegion",slot:id.slot)) }
            }
        }
        for id in Set(polygons.ids).union(next.polygons.ids) {
            let a = polygons[id],b = next.polygons[id]
            let poolsDiffer = a.flatMap { a in b.map { b in a.outline < UInt32(shapeOutlines.count) && b.outline < UInt32(next.shapeOutlines.count) && shapeOutlines[a.outline] != next.shapeOutlines[b.outline] } } ?? false
            if a != b || poolsDiffer {
                if let a { result.oldBounds = ChangeSet.union(result.oldBounds,shapeBounds(self,a.outline)) }
                if let b { result.newBounds = ChangeSet.union(result.newBounds,shapeBounds(next,b.outline)) }
                if a == b,poolsDiffer { result.changed.append(.init(document:document,kind:"polygon",slot:id.slot)) }
            }
        }
        return result
    }
}
private func geometryDiff<S: RowStorage>(_ a: Table<S>, _ b: Table<S>, kind: String, into result: inout ChangeSet) where S.Row: Equatable {
    if a.document != b.document {
        for id in a.ids {
            result.removed.append(.init(document: a.document, kind: kind, slot: id.slot))
            result.oldBounds = ChangeSet.union(result.oldBounds, geometryBounds(a[id]))
        }
        for id in b.ids {
            result.added.append(.init(document: b.document, kind: kind, slot: id.slot))
            result.newBounds = ChangeSet.union(result.newBounds, geometryBounds(b[id]))
        }
        return
    }
    // Only the slots whose last writes differ (`slotsThatMayDiffer`); every other one holds the same row in both.
    for slot in b.slotsThatMayDiffer(from: a, growing: true) ?? (0..<max(a.slotCount,b.slotCount)).filter({ !a.sharesContentPage($0/4096,with:b) }) {
        let id = ID<S.Row>(a.document,UInt32(slot))!

        let old = a[id], new = b[id]
        if old == nil && new == nil { continue }
        let object = ChangeSet.Object(document: a.document, kind: kind, slot: id.slot)
        if old == nil { result.added.append(object) } else if new == nil { result.removed.append(object) } else if old != new { result.changed.append(object) }
        if old != new {
            result.oldBounds = ChangeSet.union(result.oldBounds, geometryBounds(old))
            result.newBounds = ChangeSet.union(result.newBounds, geometryBounds(new))
        }
    }
}
private func geometryBounds<T>(_ row: T?) -> ChangeSet.Bounds? {
    guard let row else { return nil }
    var points: [(Double,Double)] = []
    func box(_ x: Int64,_ y: Int64,_ radius: Double) {
        let radius = max(0,radius)
        points += [(Double(x)-radius,Double(y)-radius),(Double(x)+radius,Double(y)+radius)]
    }
    switch row {
    case let r as Track:
        box(r.startX,r.startY,Double(r.width)/2); box(r.endX,r.endY,Double(r.width)/2)
    case let r as Arc: box(r.centerX,r.centerY,Double(r.radius)+Double(r.width)/2)
    case let r as Pad:
        let sizes = [r.top,r.middle,r.bottom]
        box(r.x,r.y,sizes.map { hypot(Double($0.sizeX),Double($0.sizeY))/2 }.max() ?? 0)
    case let r as Via: box(r.x,r.y,Double(r.diameter)/2)
    case let r as Fill:
        let cx = Double(r.x1)/2 + Double(r.x2)/2, cy = Double(r.y1)/2 + Double(r.y2)/2
        let radius = hypot(Double(r.x2)-Double(r.x1),Double(r.y2)-Double(r.y1))/2
        points = [(cx-radius,cy-radius),(cx+radius,cy+radius)]
    case let r as PcbText: box(r.x,r.y,Double(r.height)*Double(r.text.utf16.count+2)*2+Double(r.strokeWidth))
    case let r as Component: points = [(Double(r.x),Double(r.y))]
    case let r as SchematicNode:
        box(r.location.x,r.location.y,1_000_000)
        switch r.content {
        case let .path(p,_): for p in p { box(p.x,p.y,1_000_000) }
        case let .rectangle(p), let .image(p): box(p.x,p.y,1_000_000)
        case let .ellipse(x,y), let .arc(x,y,_,_): box(r.location.x,r.location.y,Double(max(x,y))+1_000_000)
        case let .pin(length,_,_,_): box(r.location.x,r.location.y,Double(length)+1_000_000)
        case let .text(text): box(r.location.x,r.location.y,Double(text.utf16.count+2)*1_000_000_000)
        default: break
        }
    default: return nil
    }
    return bounds(points)
}
private func bounds(_ points: [(Double,Double)]) -> ChangeSet.Bounds? {
    guard !points.isEmpty else { return nil }
    func limit(_ value: Double,_ rounding: FloatingPointRoundingRule) -> Int64 {
        if value <= Double(Int64.min) { return .min }
        if value >= Double(Int64.max) { return .max }
        return Int64(value.rounded(rounding))
    }
    return .init(minX:limit(points.map(\.0).min()! - 1,.down),minY:limit(points.map(\.1).min()! - 1,.down),maxX:limit(points.map(\.0).max()! + 1,.up),maxY:limit(points.map(\.1).max()! + 1,.up))
}
