import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

/// Synchronize Sheet Entries and Ports: the differences, both directions, renames, the saved records and one undo step per sheet.
@Suite struct SheetSyncTests {
    /// Ticks of a point in 10 mil units.
    static func at(_ x: Int64, _ y: Int64) -> SchematicPoint { .init(x: x * 100_000, y: y * 100_000) }
    static func io(_ type: SchematicIOType) -> String? { type == .unspecified ? nil : String(type.rawValue) }

    /// A parent with a 2000 x 300 mil sheet symbol holding `entries` (left side, 100 mil apart), and a child with `ports`.
    static func sheets(entries: [(String, SchematicIOType)], ports: [(String, SchematicIOType)]) throws -> (parent: SchematicDocument, child: SchematicDocument, symbol: SchematicNodeID) {
        var parent = try SchematicDocument.newSheet(), child = try SchematicDocument.newSheet()
        let box = try Schematic.placing(.sheetSymbol, through: [at(100, 800), at(300, 770)], text: "U_Child", file: "Child.SchDoc")
        parent.schematic = try SchematicEdit.insert(box).apply(to: parent.schematic)
        let symbol = try #require(parent.schematic.drawingOrder.first { parent.schematic.nodes[$0]?.record == .sheetSymbol })
        let boxNode = parent.schematic.nodes[symbol]!
        for (i, (name, type)) in entries.enumerated() {
            var node = SchematicNode.altiumDefault(.sheetEntry)
            node.properties["NAME"] = name; node.properties["IOTYPE"] = io(type)
            try node.place(on: boxNode, side: .left, distance: Int64(i + 1) * 1_000_000); node.parent = symbol
            parent.schematic = try SchematicEdit.add(node).apply(to: parent.schematic)
        }
        for (i, (name, type)) in ports.enumerated() {
            var node = SchematicNode.altiumDefault(.port)
            guard case let .port(_, w, h, style) = node.content else { throw CommandError.invalidArgument("port") }
            node.content = .port(name: name, width: w, height: h, style: style); node.properties["IOTYPE"] = io(type)
            node.location = at(500, 600 - Int64(i) * 20)
            child.schematic = try SchematicEdit.add(node).apply(to: child.schematic)
        }
        return (parent, child, symbol)
    }
    static func reopened(_ document: SchematicDocument) throws -> SchematicDocument { try SchematicDocument(data: document.preservingData(document.schematic)) }

    @Test func differencesListUnmatchedEntriesPortsAndTypes() throws {
        let s = try Self.sheets(entries: [("A", .input), ("B", .output), ("C", .input)], ports: [("a", .input), ("B", .input), ("D", .output)])
        let rows = try SheetSync.differences(symbol: s.symbol, in: s.parent.schematic, child: s.child.schematic)
        #expect(rows.map(\.id) == ["B|B", "C|", "|D"])
        #expect(rows[0].entryType == .output && rows[0].portType == .input)
    }

    @Test func applyBothWaysSavesRecordsThatMatchAfterReopening() throws {
        let s = try Self.sheets(entries: [("A", .input), ("B", .output), ("C", .output)], ports: [("A", .input), ("B", .input), ("D", .output), ("E", .input)])
        let actions: [SheetSync.Action] = [.init(entry: "B", port: "B", toPort: false), .init(entry: "C", port: nil, toPort: true),
                                           .init(entry: nil, port: "D", toPort: false), .init(entry: nil, port: "E", toPort: false)]
        let edits = try SheetSync.edits(actions, symbol: s.symbol, in: s.parent.schematic, child: s.child.schematic)
        var parent = s.parent, child = s.child
        for edit in edits.parent { parent.schematic = try edit.apply(to: parent.schematic) }
        for edit in edits.child { child.schematic = try edit.apply(to: child.schematic) }
        parent = try Self.reopened(parent); child = try Self.reopened(child)
        let box = try #require(SchematicObjects(parent.schematic).sheetSymbols.first)
        #expect(try SheetSync.differences(symbol: box.id, in: parent.schematic, child: child.schematic).isEmpty)
        // D (output) on the right side, E on the left below C's neighbours; the box grew to hold E (100 mil below it).
        let d = try #require(box.entries.first { $0.name == "D" }), e = try #require(box.entries.first { $0.name == "E" })
        #expect(d.side == .right && d.distance == 1_000_000 && d.ioType == .output)
        #expect(e.side == .left && e.distance == 4_000_000 && e.ioType == .input && box.size.y == 5_000_000)
        #expect(box.entries.first { $0.name == "B" }?.ioType == .input)
        // C's new port: an output in the right-hand column, inside the sheet.
        let c = try #require(child.schematic.all(SchematicPort.init).first { $0.name == "C" })
        guard case let .sheet(width, _, _)? = child.schematic.drawingOrder.first.flatMap({ child.schematic.nodes[$0]?.content }) else { Issue.record("no sheet"); return }
        #expect(c.ioType == .output && c.otherEnd.x == width - 10_000_000)
    }

    @Test func aPairRenamesEitherWayAndAWrongDirectionIsRefused() throws {
        let s = try Self.sheets(entries: [("X", .input)], ports: [("Y", .output)])
        var child = s.child
        for edit in try SheetSync.edits([.init(entry: "X", port: "Y", toPort: true)], symbol: s.symbol, in: s.parent.schematic, child: s.child.schematic).child {
            child.schematic = try edit.apply(to: child.schematic)
        }
        #expect(try SheetSync.differences(symbol: s.symbol, in: s.parent.schematic, child: child.schematic).isEmpty)
        var parent = s.parent
        for edit in try SheetSync.edits([.init(entry: "X", port: "Y", toPort: false)], symbol: s.symbol, in: s.parent.schematic, child: s.child.schematic).parent {
            parent.schematic = try edit.apply(to: parent.schematic)
        }
        #expect(try SheetSync.differences(symbol: s.symbol, in: parent.schematic, child: s.child.schematic).isEmpty)
        #expect(throws: CommandError.self) { try SheetSync.edits([.init(entry: "X", port: nil, toPort: false)], symbol: s.symbol, in: s.parent.schematic, child: s.child.schematic) }
        #expect(throws: CommandError.self) { try SheetSync.edits([.init(entry: "Gone", port: nil, toPort: true)], symbol: s.symbol, in: s.parent.schematic, child: s.child.schematic) }
    }

    /// A port crossing the left column (starting left of it) counts; under the 1000 mil bottom margin the next column takes over.
    @Test func newPortsWrapToTheNextColumnAboveTheBottomMargin() throws {
        var s = try Self.sheets(entries: [("N1", .input), ("N2", .input)], ports: [("LOW", .input)])
        let low = try #require(s.child.schematic.all(SchematicPort.init).first)
        var node = try #require(s.child.schematic.nodes[low.id]); node.location = .init(x: 10_000_000 - low.width / 2, y: 11_000_000)
        s.child.schematic = try SchematicEdit.replace(low.id, node).apply(to: s.child.schematic)
        var child = s.child
        for edit in try SheetSync.edits([.init(entry: "N1", port: nil, toPort: true), .init(entry: "N2", port: nil, toPort: true)],
                                        symbol: s.symbol, in: s.parent.schematic, child: s.child.schematic).child {
            child.schematic = try edit.apply(to: child.schematic)
        }
        guard case let .sheet(_, height, _)? = child.schematic.drawingOrder.first.flatMap({ child.schematic.nodes[$0]?.content }) else { Issue.record("no sheet"); return }
        let ports = Dictionary(uniqueKeysWithValues: child.schematic.all(SchematicPort.init).map { ($0.name, $0.location) })
        let x = 10_000_000 + low.width + 10_000_000
        #expect(ports["N1"] == .init(x: x, y: height - 10_000_000) && ports["N2"] == .init(x: x, y: height - 12_000_000))
    }

    @Test func aPortPairedWithTwoEntriesIsRefused() throws {
        let s = try Self.sheets(entries: [("X", .input), ("Z", .input)], ports: [("Y", .input)])
        #expect(throws: CommandError.self) {
            try SheetSync.edits([.init(entry: "X", port: "Y", toPort: true), .init(entry: "Z", port: "y", toPort: true)], symbol: s.symbol, in: s.parent.schematic, child: s.child.schematic)
        }
    }

    @Test func theProjectAppliesOneUndoStepPerSheet() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "sheetsync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: folder) }
        let s = try Self.sheets(entries: [("C", .input)], ports: [("D", .output)])
        let url = folder.appending(path: "P.PrjPcb"), top = folder.appending(path: "Top.SchDoc"), sub = folder.appending(path: "Child.SchDoc")
        try s.parent.preservingData(s.parent.schematic).write(to: top); try s.child.preservingData(s.child.schematic).write(to: sub)
        var project = try await ProjectFile.create(at: url)
        project = try await ProjectFile.add(top, to: url, document: project); _ = try await ProjectFile.add(sub, to: url, document: project)
        let session = try await ProjectSession.open(url, store: DocumentStore())
        let symbol = try #require(SchematicObjects(await session.sheetEditor(at: top.path).current.document.schematic).sheetSymbols.first?.id)
        let plan = try await session.sheetSyncPlan(sheet: top.path, symbol: symbol, child: sub.path)
        #expect(plan.rows.map(\.id) == ["C|", "|D"])
        try await session.synchronizeSheet(plan, [.init(entry: "C", port: nil, toPort: true), .init(entry: nil, port: "D", toPort: false)])
        #expect(try await session.sheetSyncPlan(sheet: top.path, symbol: symbol, child: sub.path).rows.isEmpty)
        // A stale plan is refused.
        await #expect(throws: CommandError.self) { try await session.synchronizeSheet(plan, []) }
        for path in [top.path, sub.path] { _ = try await session.sheetEditor(at: path).undo() }
        #expect(try await session.sheetSyncPlan(sheet: top.path, symbol: symbol, child: sub.path).rows.map(\.id) == ["C|", "|D"])
        await session.close()
    }
}
