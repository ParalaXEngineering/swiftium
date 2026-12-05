import Foundation
import SwiftiumModel

extension CompiledProject {
    /// Draw arbitrary sheet objects, including non-electrical artwork, in every instance of their owning document.
    public func probe(objects selected: Set<SchematicNodeID>, componentReferences: Set<String>? = nil, excludingComponents: Bool = false, inInstances: [Int: Set<SchematicNodeID>]? = nil) throws -> NetProbe {
        var tiles: [NetProbe.Tile] = [], selectedReferences = Set<String>()
        let references = componentReferences.map { Set($0.map { $0.uppercased() }) }
        for i in instances.indices {
            try Task.checkCancellation()
            let instance = instances[i], objects = probeSheets[graph.sheetOf[i]]
            let parts = components.filter { $0.instance == i }
            let eligible = references.map { names in Set(parts.filter { excludingComponents != names.contains($0.reference.uppercased()) }.map(\.id)) }
            let candidates = inInstances?[i] ?? (inInstances == nil ? selected : [])
            let roots = candidates.filter { objects.sheet.nodes[$0] != nil && (eligible?.contains($0) ?? true) }
            selectedReferences.formUnion(parts.filter { roots.contains($0.id) }.map(\.reference))
            guard !roots.isEmpty else { continue }
            var ids = roots, pending = Array(roots)
            while let id = pending.popLast() {
                for child in objects.children(of: id) where ids.insert(child).inserted { pending.append(child) }
            }
            var sheet = objects.sheet
            sheet.drawingOrder = sheet.drawingOrder.filter { ids.contains($0) || sheet.nodes[$0]?.record == .sheet }
            let appearance = variant.map { name in
                SchematicVariantAppearance(name: name,
                    notFittedUniqueIDs: Set(parts.filter { !$0.fitted }.compactMap { sheet.nodes[$0.id]?.uniqueID }),
                    alternateUniqueIDs: Set(parts.filter { $0.alternate != nil }.compactMap { sheet.nodes[$0.id]?.uniqueID }),
                    parameters: schematicVariantParameters(sheet: instance.sheet, copy: instance.path))
            }
            let scene = SchematicSceneBuilder.build(sheet, text: probeText[graph.sheetOf[i]], sourceName: instance.sheet,
                variant: appearance, designators: Dictionary(uniqueKeysWithValues: parts.map { ($0.id, $0.reference) }),
                objects: objects, excludingSheet: true)
            var bounds = BoundingBox.empty
            for object in scene.objects {
                for p in object.geometry.boundsCorners(textAdvance: 0.62) {
                    bounds.formUnion(.init(minX: Int64(p.x.rounded(.down)), minY: Int64(p.y.rounded(.down)),
                        maxX: Int64(p.x.rounded(.up)), maxY: Int64(p.y.rounded(.up))))
                }
            }
            if bounds.isEmpty {
                for id in roots { if let node = sheet.nodes[id] { bounds.add(x: node.location.x, y: node.location.y) } }
            }
            tiles.append(.init(kind: .sheet, id: "sheet:\(i)", title: instance.sheet + (instance.channel.map { " (\(Self.alpha($0)))" } ?? ""),
                members: roots.count, bounds: bounds, sheet: instance.sheet, instance: i,
                copy: instance.channel == nil ? nil : instance.path, schematicObjects: ids.sorted { $0.slot < $1.slot }))
        }
        let partProbe = selectedReferences.isEmpty ? nil : probe(parts: Array(selectedReferences))
        if let partProbe { tiles += partProbe.tiles.filter { $0.kind == .layer } }
        var identityParts = selected.map { "object:" + String(describing: $0) }.sorted()
        identityParts += (references?.sorted() ?? []).map { "component:" + $0 }
        identityParts.append("excluding:" + String(excludingComponents))
        for instance in inInstances?.keys.sorted() ?? [] {
            identityParts.append("instance:" + String(instance))
            identityParts += (inInstances?[instance] ?? []).map { "member:" + String(describing: $0) }.sorted()
        }
        let identity = identityParts.map { "\($0.utf8.count):\($0)" }.joined()
        return .init(net: componentReferences == nil ? "Matching objects" : partProbe?.net ?? "Matching parts", key: "objects:" + identity,
            pcbNets: [], aliases: [], pins: componentReferences == nil ? 0 : partProbe?.pins ?? 0, tiles: tiles,
            components: componentReferences == nil ? [] : partProbe?.components ?? [],
            comments: componentReferences == nil ? [] : partProbe?.comments ?? [], footprints: componentReferences == nil ? [] : partProbe?.footprints ?? [])
    }
}
