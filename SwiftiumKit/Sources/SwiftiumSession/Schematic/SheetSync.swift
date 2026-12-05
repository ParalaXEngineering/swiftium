import Foundation
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived

/// Altium's Design > Synchronize Sheet Entries and Ports (schematic-editing): a sheet symbol's entries against the ports of
/// its child sheet, matched by name (case ignored, as Altium's net names).
public enum SheetSync {
    /// One difference: an entry without a port, a port without an entry, or both with other I/O types (`IOTYPE`, nil: missing
    /// side or a value outside Altium's four).
    public struct Row: Sendable, Equatable, Identifiable {
        public var entry, port: String?
        public var entryType, portType: SchematicIOType?
        public var id: String { (entry ?? "") + "|" + (port ?? "") }
        public init(entry: String?, port: String?, entryType: SchematicIOType?, portType: SchematicIOType?) {
            self.entry = entry; self.port = port; self.entryType = entryType; self.portType = portType
        }
    }
    /// What Apply does with a row. `toPort` (Entry -> Port): add the missing port, or give the ports the entry's name and I/O
    /// type; else (Port -> Entry): add the missing entry, or give the entry the port's name and type. An action naming an
    /// unmatched entry and an unmatched port pairs them (a rename either way).
    public struct Action: Sendable, Equatable {
        public var entry, port: String?
        public var toPort: Bool
        public init(entry: String?, port: String?, toPort: Bool) { self.entry = entry; self.port = port; self.toPort = toPort }
    }

    /// The differences between symbol `symbol` of `parent` and the ports of `child`: entries first (symbol order), then ports.
    public static func differences(symbol: SchematicNodeID, in parent: Schematic, child: Schematic) throws(CommandError) -> [Row] {
        guard let box = SchematicObjects(parent).sheetSymbol(symbol) else { throw .invalidArgument("Missing sheet symbol") }
        let ports = Dictionary(grouping: child.all(SchematicPort.init), by: { $0.name.uppercased() })
        let entries = Set(box.entries.map { $0.name.uppercased() })
        var rows: [Row] = [], seen: Set<String> = []
        for e in box.entries where seen.insert(e.name.uppercased()).inserted {
            let p = ports[e.name.uppercased()]?.first
            if p == nil || p!.ioType != e.ioType { rows.append(.init(entry: e.name, port: p?.name, entryType: e.ioType, portType: p?.ioType)) }
        }
        for p in child.all(SchematicPort.init) where !entries.contains(p.name.uppercased()) && seen.insert(p.name.uppercased()).inserted {
            rows.append(.init(entry: nil, port: p.name, entryType: nil, portType: p.ioType))
        }
        return rows
    }

    /// The edits of `actions`, one list per sheet (each one undo step). A new entry goes on the symbol's left side (right for an
    /// output), 100 mil below the lowest entry there; the symbol grows down when it is too short (refused with entries on its
    /// bottom side). A new port goes in a column 1000 mil inside the child sheet's left edge (right edge for an output), 200 mil
    /// below the lowest port crossing that column; under the 1000 mil bottom margin the next column inwards takes it. A port
    /// named by two actions is refused. I/O types are copied as stored.
    public static func edits(_ actions: [Action], symbol: SchematicNodeID, in parent: Schematic, child: Schematic) throws(CommandError)
        -> (parent: [SchematicEdit], child: [SchematicEdit]) {
        guard let box = SchematicObjects(parent).sheetSymbol(symbol), var boxNode = parent.nodes[symbol], case let .rectangle(corner) = boxNode.content else {
            throw .invalidArgument("Missing sheet symbol")
        }
        let entries = Dictionary(grouping: box.entries, by: { $0.name.uppercased() })
        let ports = Dictionary(grouping: child.all(SchematicPort.init), by: { $0.name.uppercased() })
        func output(_ node: SchematicNode) -> Bool { node.properties["IOTYPE"] == String(SchematicIOType.output.rawValue) }
        var parentEdits: [SchematicEdit] = [], childEdits: [SchematicEdit] = []
        var newEntries: [(node: SchematicNode, side: SchematicSide, distance: Int64)] = []
        var lowest: [SchematicSide: Int64] = [:]
        for e in box.entries { if let side = e.side { lowest[side] = max(lowest[side] ?? 0, e.distance) } }
        let template = SchematicNode.altiumDefault(.port)
        guard case let .sheet(width, height, _)? = child.drawingOrder.first.flatMap({ child.nodes[$0]?.content }), case let .port(_, portWidth, portHeight, style) = template.content else {
            throw .invalidArgument("Missing sheet record")
        }
        // A column's next free y: 200 mil below the lowest port whose span crosses the column's span.
        let allPorts = child.all(SchematicPort.init), margin: Int64 = 10_000_000
        func top(_ x: Int64) -> Int64 {
            let used = allPorts.filter { min($0.location.x, $0.otherEnd.x) <= x + portWidth && x <= max($0.location.x, $0.otherEnd.x) }.map(\.location.y)
            return min(height - margin, (used.min() ?? .max) - 2_000_000)
        }
        var column: [Bool: (x: Int64, y: Int64)] = [:]
        for right in [false, true] {
            let x = right ? width - margin - portWidth : margin
            column[right] = (x, top(x))
        }
        // Below the bottom margin, the next column inwards (1000 mil apart) from its own top.
        // ponytail: 100 columns at most, then the port goes where it falls; a full sheet is not looked for.
        func place(_ right: Bool) -> SchematicPoint {
            var c = column[right]!
            for _ in 0..<100 where c.y < margin {
                c.x += right ? -(portWidth + margin) : portWidth + margin
                c.y = top(c.x)
            }
            column[right] = (c.x, c.y - 2_000_000)
            return .init(x: c.x, y: c.y)
        }
        var named: Set<String> = []
        for action in actions {
            let e = action.entry.flatMap { entries[$0.uppercased()]?.first }, ps = action.port.flatMap { ports[$0.uppercased()] } ?? []
            if action.entry != nil && e == nil || action.port != nil && ps.isEmpty {
                throw .refused(reason: "\(action.entry ?? action.port ?? "") is no longer on the sheets; refresh the list")
            }
            if let port = action.port, !named.insert(port.uppercased()).inserted {
                throw .refused(reason: "Port \(port) is paired with two entries; pair it with one")
            }
            switch (e, ps.first) {
            case let (e?, nil):
                guard action.toPort else { throw .refused(reason: "Entry \(e.name) has no port to take its name from") }
                let source = parent.nodes[e.id]!
                var node = template, right = output(source)
                node.content = .port(name: e.name, width: portWidth, height: portHeight, style: style)
                node.properties["IOTYPE"] = source.properties["IOTYPE"]
                node.location = place(right)
                childEdits.append(.add(node))
            case let (nil, p?):
                guard !action.toPort else { throw .refused(reason: "Port \(p.name) has no entry to take its name from") }
                var node = SchematicNode.altiumDefault(.sheetEntry)
                node.properties["NAME"] = p.name; node.properties["IOTYPE"] = child.nodes[p.id]!.properties["IOTYPE"]
                let side: SchematicSide = output(node) ? .right : .left, distance = (lowest[side] ?? 0) + 1_000_000
                lowest[side] = distance; node.parent = symbol
                newEntries.append((node, side, distance))
            case let (e?, p?):
                if action.toPort {
                    for p in ps {
                        var node = child.nodes[p.id]!
                        node.content = .port(name: e.name, width: p.width, height: p.height, style: p.style)
                        node.properties["IOTYPE"] = parent.nodes[e.id]!.properties["IOTYPE"]
                        childEdits.append(.replace(p.id, node))
                    }
                } else {
                    var node = parent.nodes[e.id]!
                    node.properties["NAME"] = p.name; node.properties["IOTYPE"] = child.nodes[p.id]!.properties["IOTYPE"]
                    parentEdits.append(.replace(e.id, node))
                }
            case (nil, nil): throw .invalidArgument("An action names an entry or a port")
            }
        }
        // Left and right entries measure from the top; the box needs 100 mil below the lowest.
        let needed = newEntries.map(\.distance).max().map { $0 + 1_000_000 } ?? 0
        if needed > box.size.y {
            if box.entries.contains(where: { $0.side == .bottom }) {
                throw .refused(reason: "The sheet symbol is too short for the new entries and has entries on its bottom side; make it taller first")
            }
            boxNode.content = .rectangle(.init(x: corner.x, y: box.location.y - needed))
            parentEdits.insert(.replace(symbol, boxNode), at: 0)
        }
        for var new in newEntries {
            try new.node.place(on: boxNode, side: new.side, distance: new.distance)
            parentEdits.append(.add(new.node))
        }
        return (parentEdits, childEdits)
    }
}

/// A read-only Synchronize Sheet Entries and Ports list. Its version tokens bind Apply to the sheets that supplied it.
public struct SheetSyncPlan: Sendable {
    public let rows: [SheetSync.Row]
    public let sheet, child: String
    public let symbol: SchematicNodeID
    let versions: [VersionToken]
    /// The refusal of a plan made on other versions of either sheet (the dialog refreshes on it).
    public static let staleRefusal = "The sheets changed since the list was prepared; refresh it before applying"
}

extension ProjectSession {
    /// The differences between `symbol` on sheet `sheet` and its child sheet `child` (`SheetSync.differences`).
    public func sheetSyncPlan(sheet: String, symbol: SchematicNodeID, child: String) async throws -> SheetSyncPlan {
        let (_, versions) = try await sheetSyncEditors(sheet: sheet, child: child)
        let rows = try SheetSync.differences(symbol: symbol, in: versions[0].document.schematic, child: versions[1].document.schematic)
        return .init(rows: rows, sheet: sheet, child: child, symbol: symbol, versions: [versions[0].token, versions[1].token])
    }

    /// Applies `actions` to the sheets of `plan`: one undo transaction per changed sheet (the parent first). Refused when either
    /// sheet changed since the plan, or when an edit is refused on either sheet (checked on both before anything applies).
    public func synchronizeSheet(_ plan: SheetSyncPlan, _ actions: [SheetSync.Action]) async throws {
        let (editors, versions) = try await sheetSyncEditors(sheet: plan.sheet, child: plan.child)
        guard versions.map(\.token) == plan.versions else {
            throw CommandError.refused(reason: SheetSyncPlan.staleRefusal)
        }
        let edits = try SheetSync.edits(actions, symbol: plan.symbol, in: versions[0].document.schematic, child: versions[1].document.schematic)
        let lists = [edits.parent, edits.child], paths = [plan.sheet, plan.child]
        for i in 0..<2 where !lists[i].isEmpty {
            if let reason = await editors[i].capability(lists[i], base: versions[i].token) {
                throw CommandError.refused(reason: "\(URL(filePath: paths[i]).lastPathComponent): \(reason)")
            }
        }
        for i in 0..<2 where !lists[i].isEmpty {
            do { _ = try await editors[i].apply(lists[i], base: versions[i].token, label: "Synchronize Sheet Entries and Ports") }
            catch where i == 1 && !lists[0].isEmpty {
                throw CommandError.refused(reason: "The parent sheet was synchronized, the child sheet was not (\(error)); undo the parent sheet's step or apply again")
            }
        }
    }

    private func sheetSyncEditors(sheet: String, child: String) async throws -> ([SheetEditingSession], [DocumentSession<SchematicDocument>.Version]) {
        guard DocumentStore.locator(sheet) != DocumentStore.locator(child) else {
            throw CommandError.refused(reason: "The sheet symbol names its own sheet")
        }
        var editors: [SheetEditingSession] = [], versions: [DocumentSession<SchematicDocument>.Version] = []
        for path in [sheet, child] {
            let editor = try await sheetEditor(at: path)
            if await editor.state().isReadOnly { throw CommandError.refused(reason: "\(URL(filePath: path).lastPathComponent) is read-only") }
            editors.append(editor); versions.append(await editor.current)
        }
        return (editors, versions)
    }
}
