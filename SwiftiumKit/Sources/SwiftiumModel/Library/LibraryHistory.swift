import Foundation

extension EditableLibrary {
    /// Conservative retained-page estimate, including changed item indexes, row strings and outline chunks.
    /// Immutable archive bytes and the saved baseline are outside the undo budget.
    public func historyCost(comparedTo next: Self) -> Int {
        var cost = 0
        func add(_ bytes: Int) { let sum = cost.addingReportingOverflow(bytes); cost = sum.overflow ? .max : sum.partialValue }
        func table<S:RowStorage>(_ a: Table<S>,_ b: Table<S>) where S.Row: Equatable { add(tableHistoryCost(a,b)) }
        func pool<P: Hashable & Sendable>(_ a: PointPool<P>,_ b: PointPool<P>) {
            for i in a.chunks.indices {
                let same = b.chunks.indices.contains(i) && a.chunks[i].withUnsafeBufferPointer { x in b.chunks[i].withUnsafeBufferPointer { y in x.baseAddress == y.baseAddress && x.count == y.count } }
                if !same { add(a.chunks[i].count*MemoryLayout<P>.stride) }
            }
            if a.count != b.count { add(a.count*MemoryLayout<UInt32>.stride*3) }
        }
        table(items,next.items)
        for id in Set(items.ids).intersection(next.items.ids) {
            let a = items[id]!,b = next.items[id]!
            if a == b { continue }
            for (slot,body) in a.stepBodies where b.stepBodies[slot]?.step != body.step { add(body.step?.count ?? 0) }
            for (id,template) in a.copiedPrimitives where b.copiedPrimitives[id] != template { add(template.bytes.count); for bytes in template.auxiliary.values { add(bytes.count) } }
            if let a = a.schematic,let b = b.schematic { add(a.historyCost(comparedTo:b)) }
            if let a = a.board,let b = b.board {
                table(a.tracks,b.tracks); table(a.arcs,b.arcs); table(a.pads,b.pads); table(a.vias,b.vias); table(a.fills,b.fills); table(a.regions,b.regions); table(a.shapeBasedRegions,b.shapeBasedRegions); table(a.texts,b.texts); table(a.bodies,b.bodies)
                pool(a.contours,b.contours); pool(a.shapeOutlines,b.shapeOutlines)
                if a.padStacks != b.padStacks { add(a.padStacks.count*4096) }
            }
        }
        // Removing an item retains all of its geometry in the old snapshot.
        for id in items.ids where next.items[id] == nil {
            let item = items[id]!
            for body in item.stepBodies.values { add(body.step?.count ?? 0) }
            for template in item.copiedPrimitives.values { add(template.bytes.count); for bytes in template.auxiliary.values { add(bytes.count) } }
            if let s = item.schematic { add(s.historyCost(comparedTo:Schematic(document:s.document))) }
            if let b = item.board {
                table(b.tracks,Table(document:b.document)); table(b.arcs,Table(document:b.document)); table(b.pads,Table(document:b.document)); table(b.vias,Table(document:b.document)); table(b.fills,Table(document:b.document)); table(b.regions,Table(document:b.document)); table(b.shapeBasedRegions,Table(document:b.document)); table(b.texts,Table(document:b.document)); table(b.bodies,Table(document:b.document))
                pool(b.contours,ContourPool()); pool(b.shapeOutlines,ShapeOutlinePool())
                add(b.padStacks.count*4096)
            }
        }
        return cost
    }
}

extension Schematic {
    /// The same estimate for one sheet: its changed node pages and a changed drawing order.
    public func historyCost(comparedTo next: Self) -> Int {
        let sum = tableHistoryCost(nodes,next.nodes).addingReportingOverflow(drawingOrder == next.drawingOrder ? 0 : drawingOrder.count*MemoryLayout<SchematicNodeID>.stride)
        var cost = sum.overflow ? Int.max : sum.partialValue
        for (id,bytes) in copiedRecords where next.copiedRecords[id] != bytes { let sum = cost.addingReportingOverflow(bytes.count); cost = sum.overflow ? .max : sum.partialValue }
        for (name,bytes) in copiedImageBlocks where next.copiedImageBlocks[name] != bytes { let sum = cost.addingReportingOverflow(bytes.count); cost = sum.overflow ? .max : sum.partialValue }
        for (name,bytes) in imageAssets where next.imageAssets[name] != bytes { let sum = cost.addingReportingOverflow(bytes.count); cost = sum.overflow ? .max : sum.partialValue }
        return cost
    }
}

/// Retained bytes of the pages of `a` whose rows differ from `b`, with each live row's strings and path points.
private func tableHistoryCost<S:RowStorage>(_ a: Table<S>,_ b: Table<S>) -> Int where S.Row: Equatable {
    var cost = 0
    func add(_ bytes: Int) { let sum = cost.addingReportingOverflow(bytes); cost = sum.overflow ? .max : sum.partialValue }
    let limit = max(a.slotCount,b.slotCount)
    var pages: Set<Int> = []
    for slot in b.slotsThatMayDiffer(from: a, growing: true) ?? (0..<limit).filter({ !a.sharesContentPage($0/4096,with:b) }) {
        let id = ID<S.Row>(a.document,UInt32(slot))!
        if a[id] != b[id] { pages.insert(slot/4096) }
    }
    for page in pages {
        let rows = min(4096,max(0,a.slotCount-page*4096))
        add(rows*(MemoryLayout<S.Row>.stride+MemoryLayout<SourceRecord>.stride+1)+a.slotVersionBytes(ofPage:page)+b.slotVersionBytes(ofPage:page))
        for slot in page*4096..<min(a.slotCount,(page+1)*4096) where a.isLive(slot) {
            let row = a[ID(a.document,UInt32(slot))!]!
            if let node = row as? SchematicNode {
                add(node.properties.reduce(0) { $0+$1.key.utf8.count+$1.value.utf8.count+96 })
                switch node.content { case let .path(points,_): add(points.count*MemoryLayout<SchematicPoint>.stride); case let .text(s): add(s.utf8.count); default: break }
            }
            if let text = row as? PcbText { add(text.text.utf8.count+text.font.utf8.count) }
            if let pad = row as? Pad { add(pad.designator.utf8.count) }
        }
    }
    return cost
}
