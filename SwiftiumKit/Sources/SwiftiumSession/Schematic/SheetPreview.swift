import Foundation
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived

/// Immutable indexes prepared once for a displayed sheet version. Pointer steps fork only their changed table pages.
public struct SheetPreview: Sendable {
    let sheet: Schematic
    let wiring: Wiring
    let uniqueIDs: Set<String>
    let additional: SchematicNodeID?
    let objects: SchematicObjects
    let contacts: SchematicContacts
    private let positions: [SchematicNodeID: Int], ends: [SchematicNodeID: Int], depths: [SchematicNodeID: Int]

    public init(_ sheet: Schematic) {
        self.sheet = sheet
        var positions: [SchematicNodeID: Int] = [:], ends: [SchematicNodeID: Int] = [:], depths: [SchematicNodeID: Int] = [:], open: [SchematicNodeID] = []
        for (i, id) in sheet.drawingOrder.enumerated() {
            var owners = Set<SchematicNodeID>(), parent = sheet.nodes[id]?.parent
            while let p = parent, owners.insert(p).inserted { parent = sheet.nodes[p]?.parent }
            while let last = open.last, !owners.contains(last) { ends[open.removeLast()] = i }
            positions[id] = i; depths[id] = owners.count; open.append(id)
        }
        for id in open { ends[id] = sheet.drawingOrder.count }
        self.positions = positions; self.ends = ends; self.depths = depths
        wiring = Wiring(sheet)
        uniqueIDs = Set(sheet.nodes.ids.compactMap { sheet.nodes[$0]?.properties["UNIQUEID"] })
        additional = sheet.drawingOrder.first { sheet.nodes[$0].map { SchematicDocument.additionalKinds.contains($0.recordKind) } == true }
        let objects = SchematicObjects(sheet)
        self.objects = objects; contacts = SchematicContacts(sheet, objects: objects)
    }

    /// Uses the command's wiring rules without transactions, writer checks, compilation or a sheet-wide record diff.
    public func build(_ edits: [SchematicEdit], drag: SheetDrag? = nil, keep: Set<SchematicNodeID> = [],
                      context: SchematicProjectContext = .init(), sourceName: String? = nil, theme: SchematicTheme = .altium) throws -> (objects: [PCBSceneObject], touched: Set<SchematicNodeID>) {
        guard let root = sheet.drawingOrder.first, !edits.isEmpty || !keep.isEmpty else { return ([], []) }
        var next = sheet; next.nodes = sheet.nodes.forked()
        var touched = Set<SchematicNodeID>(), typed = objects
        let insertions = SheetWireInsertions()
        switch (edits.first, drag) {
        case let (.drag(_, dx, dy)?, drag?), let (.dragVertex(_, _, dx, dy)?, drag?):
            let step = try drag.apply(to: next, by: .init(x: dx, y: dy), insertions: insertions); next = step.sheet; touched = step.touched; typed = drag.objects
            // A turn Space gave during the drag, on the dragged sheet (it changes no owners).
            for edit in edits.dropFirst() {
                let turn = try edit.apply(to: next, preview: updating(to: next, touched: touched), insertions: insertions)
                touched.formUnion(turn.touched); next = turn.sheet
            }
        default:
            var context = self
            for (index, edit) in edits.enumerated() {
                let step = try edit.apply(to: next, preview: context, insertions: insertions)
                touched.formUnion(step.touched)
                if index < edits.count - 1 { context = context.updating(to: step.sheet, touched: step.touched) }
                next = step.sheet
            }
            typed = objects.updating(to: next, touched: touched)
        }
        let changed = touched.filter { sheet.nodes.contains($0) }
        var drawn = touched.union(keep).filter { next.nodes.contains($0) }
        var entries = Set<SchematicNodeID>(), ports = false
        for id in drawn {
            switch next.nodes[id]?.record {
            case .sheetSymbol?, .harnessConnector?:
                entries.formUnion(typed.children(of: id).filter { [.sheetEntry, .harnessEntry].contains(next.nodes[$0]?.record) })
            case .port?: ports = true
            default: break
            }
        }
        drawn.formUnion(entries); drawn.remove(root)
        // New roots go before Additional records or at the end; new owned records follow their owner's contiguous subtree.
        // At the same boundary, an inner owner's insertion precedes an outer one's, then allocation order keeps each fragment whole.
        func rank(_ id: SchematicNodeID) -> [Int] {
            if let anchor = insertions.after[id] { return rank(anchor) + [Int(id.slot)] }
            if let position = positions[id] { return [position * 2] }
            var top = id, parent = next.nodes[id]?.parent
            while let p = parent, positions[p] == nil { top = p; parent = next.nodes[p]?.parent }
            if let p = parent, p != root { return [(ends[p] ?? positions[p] ?? positions.count) * 2 - 1, -((depths[p] ?? 0) + 1), Int(id.slot)] }
            if next.nodes[top].map({ SchematicDocument.additionalKinds.contains($0.recordKind) }) == true { return [positions.count * 2 - 1, 1, Int(id.slot)] }
            return [(additional.flatMap { positions[$0] } ?? positions.count) * 2 - 1, 0, Int(id.slot)]
        }
        var cut = next
        let indexedOrder = edits.allSatisfy { edit in
            switch edit {
            case .template, .size, .parameters, .convert: false
            case let .replace(id, node, _): node.parent == sheet.nodes[id]?.parent && node.recordKind == sheet.nodes[id]?.recordKind
            default: true
            }
        }
        // Dense overlays scan the authoritative order instead of allocating and sorting a rank array for every drawn record.
        let sparseOrder = indexedOrder && drawn.count <= next.drawingOrder.count / 8
        cut.drawingOrder = [root] + (sparseOrder ? drawn.map { ($0, rank($0)) }.sorted { $0.1.lexicographicallyPrecedes($1.1) }.map(\.0) : next.drawingOrder.dropFirst().filter(drawn.contains))
        let connectionGeometry = ports ? contacts.updating(to: next, touched: touched, objects: typed.over(next)) : nil
        let scene = SchematicSceneBuilder.build(cut, text: context.text, sourceName: sourceName, variant: context.variant, designators: context.designators,
                                                theme: theme, objects: typed, excludingSheet: true, contacts: connectionGeometry)
        return (scene.objects.filter { $0.identity.schematic.map(drawn.contains) == true }, changed.union(entries).union(keep).subtracting([root]))
    }

    private func updating(to next: Schematic, touched: Set<SchematicNodeID>) -> SheetPreview {
        var wiring = wiring, used = uniqueIDs
        for id in touched {
            wiring.read(id, sheet.nodes[id], in: sheet, removing: true)
            wiring.read(id, next.nodes[id], in: next)
            if let uid = next.nodes[id]?.properties["UNIQUEID"] { used.insert(uid) }
        }
        var boundary = additional
        if let id = boundary, !next.nodes.contains(id) {
            boundary = next.drawingOrder.first { next.nodes[$0].map { SchematicDocument.additionalKinds.contains($0.recordKind) } == true }
        } else if boundary == nil {
            boundary = touched.filter { next.nodes[$0].map { SchematicDocument.additionalKinds.contains($0.recordKind) } == true }.min { $0.slot < $1.slot }
        }
        return SheetPreview(sheet: next, wiring: wiring, uniqueIDs: used, additional: boundary, objects: objects, contacts: contacts, positions: positions, ends: ends, depths: depths)
    }

    private init(sheet: Schematic, wiring: Wiring, uniqueIDs: Set<String>, additional: SchematicNodeID?, objects: SchematicObjects, contacts: SchematicContacts, positions: [SchematicNodeID: Int], ends: [SchematicNodeID: Int], depths: [SchematicNodeID: Int]) {
        self.sheet = sheet; self.wiring = wiring; self.uniqueIDs = uniqueIDs; self.additional = additional; self.objects = objects; self.contacts = contacts
        self.positions = positions; self.ends = ends; self.depths = depths
    }
}

/// A synchronous preview's split-wire insertions, never shared between workers. Repeated splits splice before earlier copies.
final class SheetWireInsertions {
    private(set) var after: [SchematicNodeID: SchematicNodeID] = [:]
    private var next: [SchematicNodeID: SchematicNodeID] = [:]
    func insert(_ id: SchematicNodeID, after anchor: SchematicNodeID) {
        if let following = next[anchor] { after[following] = id; next[id] = following }
        after[id] = anchor; next[anchor] = id
    }
}
