import SwiftiumModel

extension CompiledProject {
    /// Every placed unit of the physical references, framed per sheet instance and PCB side.
    public func probe(parts references: [String]) -> NetProbe? {
        let requested = Set(references.map { $0.uppercased() })
        let selected = components.indices.filter { requested.contains(components[$0].reference.uppercased()) }
        let parts = selected.map { components[$0] }
        let linked = Set(parts.compactMap(\.pcbUniqueID).filter { !$0.isEmpty })
        let allLinked = Set(components.compactMap(\.pcbUniqueID).filter { !$0.isEmpty })
        let fallback = requested.subtracting(parts.filter { $0.pcbUniqueID?.isEmpty == false }.map { $0.reference.uppercased() })
        // Unlinked PCB components: by the parts `unlinkedParts` matches them to when a schematic part is requested; a name
        // no schematic part has (a PCB-only probe) by the component's physical name.
        let board = pcb?.components ?? []
        let unlinked = unlinkedParts(board.map { ($0.uniqueID, $0.sourceDesignator, $0.designator) })
        let pcbOnly = requested.subtracting(components.map { $0.reference.uppercased() })
        let boardParts = zip(board, unlinked).filter { c, matched in
            linked.contains(c.uniqueID) || (!allLinked.contains(c.uniqueID)
                && (pcbOnly.contains(c.designator.uppercased()) || matched.contains { fallback.contains(components[$0].reference.uppercased()) }))
        }.map(\.0)
        let designators = Array(Set(parts.map(\.reference) + boardParts.filter { !linked.contains($0.uniqueID) }.map(\.designator))).sorted(by: Self.natural)
        guard !designators.isEmpty else { return nil }
        func margin(_ box: BoundingBox) -> BoundingBox {
            guard !box.isEmpty else { return box }
            let x = (box.maxX - box.minX) / 10, y = (box.maxY - box.minY) / 10
            return .init(minX: box.minX - x, minY: box.minY - y, maxX: box.maxX + x, maxY: box.maxY + y)
        }
        var tiles: [NetProbe.Tile] = []
        for i in Set(parts.map(\.instance)).sorted() {
            let instance = instances[i], objects = probeSheets[graph.sheetOf[i]]
            let roots = parts.filter { $0.instance == i }.map(\.id)
            var ids = Set(roots), pending = roots
            while let id = pending.popLast() {
                for child in objects.children(of: id) where ids.insert(child).inserted { pending.append(child) }
            }
            // Reuse the drawing geometry, restricted to these parts; keep the sheet record for its font table.
            var sheet = objects.sheet
            sheet.drawingOrder = sheet.drawingOrder.filter { ids.contains($0) || sheet.nodes[$0]?.record == .sheet }
            let appearance = variant.map { name in
                SchematicVariantAppearance(name: name, notFittedUniqueIDs: Set(parts.filter { $0.instance == i && !$0.fitted }.compactMap { sheet.nodes[$0.id]?.uniqueID }),
                    alternateUniqueIDs: Set(parts.filter { $0.instance == i && $0.alternate != nil }.compactMap { sheet.nodes[$0.id]?.uniqueID }),
                    parameters: schematicVariantParameters(sheet: instance.sheet, copy: instance.path))
            }
            let scene = SchematicSceneBuilder.build(sheet, text: probeText[graph.sheetOf[i]], sourceName: instance.sheet,
                                                    variant: appearance,
                                                    designators: Dictionary(uniqueKeysWithValues: parts.filter { $0.instance == i }.map { ($0.id, $0.reference) }),
                                                    objects: objects, excludingSheet: true)
            var box = BoundingBox.empty
            for object in scene.objects {
                for p in object.geometry.boundsCorners(textAdvance: 0.62) {
                    box.formUnion(.init(minX: Int64(p.x.rounded(.down)), minY: Int64(p.y.rounded(.down)),
                                        maxX: Int64(p.x.rounded(.up)), maxY: Int64(p.y.rounded(.up))))
                }
            }
            if box.isEmpty { for id in roots { if let node = sheet.nodes[id] { box.add(x: node.location.x, y: node.location.y) } } }
            tiles.append(.init(kind: .sheet, id: "sheet:\(i)", title: instance.sheet + (instance.channel.map { " (\(Self.alpha($0)))" } ?? ""),
                               members: roots.count, bounds: margin(box), sheet: instance.sheet, instance: i,
                               copy: instance.channel == nil ? nil : instance.path, schematicObjects: ids.sorted { $0.slot < $1.slot }))
        }
        tiles.sort { $0.title == $1.title ? $0.instance! < $1.instance! : Self.natural($0.title, $1.title) }
        if let pcb {
            for (side, title) in [(PcbLayer(0x01000001), "Top side"), (PcbLayer(0x0100FFFF), "Bottom side")] {
                let placed = boardParts.filter { pcb.componentSide[$0.geometryKey] == side }
                guard !placed.isEmpty else { continue }
                var box = BoundingBox.empty
                for c in placed { box.formUnion(pcb.componentBounds[c.geometryKey] ?? .empty) }
                tiles.append(.init(kind: .layer, id: "layer:\(side.rawValue)", title: title, members: placed.count, bounds: margin(box), layer: side, side: side,
                                   pcbObjects: placed.flatMap { pcb.componentPrimitives[$0.geometryKey] ?? [] }))
            }
        }
        let title = designators.prefix(6).joined(separator: ", ") + (designators.count > 6 ? " +\(designators.count - 6)" : "")
        let aliases = [parts.map(\.comment), parts.map(\.footprint)].compactMap { values -> String? in
            guard let first = values.first, !first.isEmpty, values.allSatisfy({ $0 == first }) else { return nil }
            return first
        }
        let indices = Set(selected)
        return .init(net: title, key: "parts:" + designators.joined(separator: ","), pcbNets: [], aliases: aliases,
                     pins: nets.reduce(0) { $0 + $1.members.count { indices.contains($0.component) } }, tiles: tiles, components: designators,
                     comments: Array(Set(parts.map(\.comment) + boardParts.map(\.comment)).subtracting([""])).sorted(by: Self.natural),
                     footprints: Array(Set(parts.map(\.footprint) + boardParts.map(\.footprint)).subtracting([""])).sorted(by: Self.natural))
    }
}
