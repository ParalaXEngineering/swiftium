import Foundation
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel

/// A copied sheet selection owns its source blocks and fonts, independently of the source session.
public struct SchematicSelection: Sendable {
    public private(set) var fragment: Schematic
    public let fonts: [SchematicFont]
    public let anchor: SchematicPoint

    public init(document: SchematicDocument, ids: [SchematicNodeID]) throws(CommandError) {
        guard document.problems.isEmpty else { throw .refused(reason: "The sheet holds damaged or unsupported records that cannot be copied") }
        let source = document.templateSchematic
        let selected = Set(try source.selection(ids, deleting: true))
        var fragment = Schematic(), map: [SchematicNodeID:SchematicNodeID] = [:]
        for id in source.drawingOrder where selected.contains(id) {
            let node = source.nodes[id]!
            guard (node.properties["OBJECTDEFINITIONID"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw .refused(reason: "A custom object definition cannot be copied to a sheet yet") }
            let added = fragment.nodes.append(node); map[id] = added
            fragment.drawingOrder.append(added); fragment.copiedRecords[added] = source.copiedRecords[id]
        }
        for id in source.drawingOrder where selected.contains(id) {
            var node = source.nodes[id]!
            // A sheet or harness entry copied without its symbol carries its point (pasted on a symbol there, `Schematic.insert`).
            if node.record == .sheetEntry || node.record == .harnessEntry, let owner = node.parent, map[owner] == nil, let box = source.nodes[owner], let entry = SchematicEntry(id, node, on: box) { node.location = entry.location }
            node.parent = node.parent.flatMap { map[$0] }
            // A copy has no source sheet's identity/z-order counter; absent counters are native too.
            if let index = Int(node.properties["INDEXINSHEET"] ?? ""), index >= 0 { node.properties["INDEXINSHEET"] = nil }
            if node.record == .designator, node.parent.flatMap({ fragment.nodes[$0]?.record }) == .component, case let .text(text) = node.content {
                var prefix = Substring(text)
                while let last = prefix.last, last.isNumber || last == "?" { prefix.removeLast() }
                node.content = .text(prefix + "?")
            }
            try fragment.nodes.update(map[id]!, to: node)
        }
        for id in fragment.drawingOrder {
            guard let node = fragment.nodes[id], node.record == .image, let name = node.properties["FILENAME"] else { continue }
            guard let bytes = source.imageAssets[name] else { throw .refused(reason: "Copied image bytes are unavailable") }
            fragment.imageAssets[name] = bytes; fragment.copiedImageBlocks[name] = source.copiedImageBlocks[name]
        }
        guard let first = fragment.drawingOrder.first, let node = fragment.nodes[first] else { throw .invalidArgument("Nothing selected") }
        if case let .path(points, _) = node.content { anchor = points.first ?? node.location } else { anchor = node.location }
        self.fragment = fragment
        if let root = source.drawingOrder.first, case let .sheet(_, _, table)? = source.nodes[root]?.content { fonts = table } else { fonts = [] }
    }

    /// Snap the anchor, retaining all relative geometry. The insert command remaps owners, fonts and unique IDs.
    public func placing(at point: SchematicPoint, grid: Double = 1_000_000) throws(CommandError) -> SchematicEdit {
        guard grid.isFinite, grid >= 1, grid <= 100_000_000 else { throw .invalidArgument("Invalid snap grid") }
        func snap(_ value: Int64) throws(CommandError) -> Int64 {
            let snapped = (Double(value) / grid).rounded() * grid
            guard snapped.isFinite, abs(snapped) < 1e15 else { throw .invalidArgument("Drawing extent overflow") }
            return Int64(snapped.rounded())
        }
        let point = try SchematicPoint(x: snap(point.x), y: snap(point.y))
        let dx = point.x.subtractingReportingOverflow(anchor.x), dy = point.y.subtractingReportingOverflow(anchor.y)
        guard !dx.overflow, !dy.overflow else { throw .invalidArgument("Drawing extent overflow") }
        var moved = fragment; moved.nodes = fragment.nodes.forked()
        let roots = fragment.drawingOrder.filter { fragment.nodes[$0]?.parent == nil }
        try moved.transform(roots, .move(dx: dx.partialValue, dy: dy.partialValue))
        return .insert(moved, fonts: fonts)
    }

    /// The selection turned about its anchor while its paste floats (Space `quarterTurns` 1, Shift+Space -1; X `flip`, Y a flip
    /// and two turns), mirror first as a part's placement. Refused as a rotation of the records is: a sheet symbol, a harness
    /// connector or an entry copied without its box.
    public func turned(quarterTurns: Int = 0, flip: Bool = false) throws(CommandError) -> SchematicSelection {
        var copy = self
        copy.fragment.nodes = fragment.nodes.forked()
        let roots = fragment.drawingOrder.filter { fragment.nodes[$0]?.parent == nil }
        if flip { try copy.fragment.transform(roots, .mirror(axis: anchor.x)) }
        if quarterTurns % 4 != 0 { try copy.fragment.transform(roots, .rotate(quarterTurns: quarterTurns, pivot: anchor)) }
        return copy
    }
}

extension SchematicSelection {
    /// B1887: Tab while the paste floats: the copy as a sheet of its own (a blank sheet's root first, its font table the copy's),
    /// for the Properties modal, and the copy's top records there in drawing order. `init(editing:anchor:)` takes it back.
    public func editingSheet() throws -> (sheet: Schematic, roots: [SchematicNodeID]) {
        let blank = try SchematicDocument.newSheet().schematic
        guard let blankRoot = blank.drawingOrder.first, var root = blank.nodes[blankRoot],
              case let .sheet(width, height, _) = root.content else { throw CommandError.invalidArgument("Missing sheet") }
        root.content = .sheet(width: width, height: height, fonts: fonts)
        var sheet = fragment; sheet.nodes = fragment.nodes.forked()
        sheet.drawingOrder.insert(sheet.nodes.append(root), at: 0)
        return (sheet, fragment.drawingOrder.filter { fragment.nodes[$0]?.parent == nil })
    }

    /// The copy as `editingSheet()`'s sheet holds it after the Properties edits (its root and font table dropped back out); the
    /// anchor stays the one the copy floats by, so it stays under the pointer.
    public init(editing sheet: Schematic, anchor: SchematicPoint) throws(CommandError) {
        var sheet = sheet
        guard let root = sheet.drawingOrder.first, case let .sheet(_, _, table)? = sheet.nodes[root]?.content, sheet.drawingOrder.count > 1 else {
            throw .invalidArgument("Nothing selected")
        }
        sheet.drawingOrder.removeFirst(); try sheet.nodes.remove(root); sheet.copiedRecords[root] = nil
        fragment = sheet; fonts = table; self.anchor = anchor
    }

    /// Swiftium's own system pasteboard type (no Altium interop): Copy in one Swiftium process pastes in another.
    public static let pasteboardType = "engineering.paralax.swiftium.schematic-selection"

    /// Marks the sheet symbol or harness connector `pasteboardData()` adds under each lone entry (its value: the entry's index).
    static let carrierKey = "SWIFTIUMENTRYCARRIER"

    /// A blank SchDoc holding the selection at its anchor, written like a saved file (images, fonts and copied raw records).
    /// B1833: a sheet or harness entry copied without its symbol rides on a carrier box of its own (`carrierKey`, dropped by
    /// `init(pasteboardData:)`) whose left edge goes through the entry's point, so the decoded entry carries the same point.
    public func pasteboardData() throws -> Data {
        let blank = try SchematicDocument.newSheet()
        var sheet = blank.schematic, rest = fragment
        let lone = fragment.drawingOrder.filter { fragment.nodes[$0].map { $0.parent == nil && Schematic.entries.contains($0.record ?? .sheet) } == true }
        if !lone.isEmpty {
            rest.nodes = fragment.nodes.forked()
            for id in lone { try rest.nodes.remove(id); rest.copiedRecords[id] = nil }
            rest.drawingOrder.removeAll { lone.contains($0) }
        }
        func carry() throws {
            for (index, id) in lone.enumerated() {
                var entry = fragment.nodes[id]!, box = SchematicNode.altiumDefault(entry.record == .sheetEntry ? .sheetSymbol : .harnessConnector)
                let p = entry.location
                try box.place(through: [.init(x: p.x, y: p.y &+ 1_000_000), .init(x: p.x &+ 1_000_000, y: p.y &- 1_000_000)])
                box.properties[Self.carrierKey] = String(index)
                var one = Schematic(); one.drawingOrder = [one.nodes.append(box)]
                try sheet.insert(one, fonts: fonts)
                let carrier = sheet.drawingOrder.last { sheet.nodes[$0]?.properties[Self.carrierKey] == String(index) }!
                entry.location = .init(); try entry.place(on: sheet.nodes[carrier]!, at: p)
                one = Schematic(); let added = one.nodes.append(entry); one.drawingOrder = [added]; one.copiedRecords[added] = fragment.copiedRecords[id]
                try sheet.insert(one, under: carrier, fonts: fonts)
            }
        }
        // The first drawn record stays first: it is the decoded selection's anchor.
        if lone.first == fragment.drawingOrder.first { try carry() }
        if !rest.drawingOrder.isEmpty { sheet = try SchematicEdit.insert(rest, fonts: fonts).apply(to: sheet) }
        if lone.first != fragment.drawingOrder.first { try carry() }
        return try blank.preservingData(sheet)
    }

    /// The selection of every record of a `pasteboardData()` SchDoc but its sheet and entry carriers, in drawing order.
    public init(pasteboardData data: Data) throws {
        let document = try SchematicDocument(data: data), sheet = document.schematic
        try self.init(document: document, ids: sheet.drawingOrder.dropFirst().filter { sheet.nodes[$0]?.properties[Self.carrierKey] == nil })
    }
}

extension EditingState where Document == SchematicDocument {
    public func copySelection(_ ids: [SchematicNodeID]) throws(CommandError) -> SchematicSelection {
        try .init(document: document, ids: ids)
    }
}
