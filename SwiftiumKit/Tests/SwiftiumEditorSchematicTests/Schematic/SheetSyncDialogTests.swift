import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumEditorSchematic
import SwiftiumSession
import Testing

/// The dialog's row rules: directions, pairs hiding their port row.
@MainActor @Suite struct SheetSyncDialogTests {
    @Test func directionsAndPairs() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "syncdialog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: folder) }
        let project = try await ProjectFile.create(at: folder.appending(path: "P.PrjPcb"))
        _ = project
        let session = try await ProjectSession.open(folder.appending(path: "P.PrjPcb"), store: DocumentStore())
        let dialog = SheetSyncDialog(session: session, sheet: folder.appending(path: "A.SchDoc").path, symbol: SchematicNodeID(DocumentID(), 0)!, child: folder.appending(path: "A.SchDoc").path)
        await dialog.refresh()
        #expect(dialog.plan == nil && dialog.message != nil, "a symbol naming its own sheet is refused")
        let both = SheetSync.Row(entry: "B", port: "B", entryType: .output, portType: .input), entry = SheetSync.Row(entry: "C", port: nil, entryType: .input, portType: nil)
        #expect(dialog.hasBothDirections(both) && dialog.direction(both) && !dialog.hasBothDirections(entry) && dialog.direction(entry))
        dialog.pairs[entry.id] = "D"; dialog.toPort[entry.id] = false
        #expect(dialog.hasBothDirections(entry) && !dialog.direction(entry))
        await session.close()
    }

    /// A port paired with one row is not offered to another; a failed Apply on a stale list refreshes it and keeps the reason.
    @Test func pairedPortsAndAStaleApply() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "syncdialog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: folder) }
        var parent = try SchematicDocument.newSheet(), child = try SchematicDocument.newSheet()
        parent.schematic = try SchematicEdit.insert(try Schematic.placing(.sheetSymbol, through: [.init(x: 10_000_000, y: 80_000_000), .init(x: 30_000_000, y: 77_000_000)],
                                                                          text: "U_Child", file: "Child.SchDoc")).apply(to: parent.schematic)
        let symbol = try #require(parent.schematic.drawingOrder.first { parent.schematic.nodes[$0]?.record == .sheetSymbol })
        for (i, name) in ["C", "F"].enumerated() {
            var node = SchematicNode.altiumDefault(.sheetEntry); node.properties["NAME"] = name
            try node.place(on: parent.schematic.nodes[symbol]!, side: .left, distance: Int64(i + 1) * 1_000_000); node.parent = symbol
            parent.schematic = try SchematicEdit.add(node).apply(to: parent.schematic)
        }
        for (i, name) in ["D", "E"].enumerated() {
            var node = SchematicNode.altiumDefault(.port)
            guard case let .port(_, w, h, style) = node.content else { throw CommandError.invalidArgument("port") }
            node.content = .port(name: name, width: w, height: h, style: style); node.location = .init(x: 50_000_000, y: 60_000_000 - Int64(i) * 2_000_000)
            child.schematic = try SchematicEdit.add(node).apply(to: child.schematic)
        }
        let url = folder.appending(path: "P.PrjPcb"), top = folder.appending(path: "Top.SchDoc"), sub = folder.appending(path: "Child.SchDoc")
        try parent.preservingData(parent.schematic).write(to: top); try child.preservingData(child.schematic).write(to: sub)
        var project = try await ProjectFile.create(at: url)
        project = try await ProjectFile.add(top, to: url, document: project); _ = try await ProjectFile.add(sub, to: url, document: project)
        let session = try await ProjectSession.open(url, store: DocumentStore())
        let symbolID = try #require(SchematicObjects(await session.sheetEditor(at: top.path).current.document.schematic).sheetSymbols.first?.id)
        let dialog = SheetSyncDialog(session: session, sheet: top.path, symbol: symbolID, child: sub.path)
        await dialog.refresh()
        let rows = try #require(dialog.plan?.rows)
        let c = try #require(rows.first { $0.entry == "C" }), f = try #require(rows.first { $0.entry == "F" })
        dialog.pairs[c.id] = "D"
        #expect(dialog.unmatchedPorts(for: c) == ["D", "E"] && dialog.unmatchedPorts(for: f) == ["E"])
        // Another change to the child sheet makes the list stale: Apply refuses, the list is fresh again, the reason shown.
        try await session.synchronizeSheet(try #require(dialog.plan), [.init(entry: nil, port: "E", toPort: false)])
        #expect(await dialog.apply() == false)
        #expect(dialog.plan != nil && dialog.plan?.rows.contains { $0.port == "E" } == false && dialog.message?.contains(SheetSyncPlan.staleRefusal) == true)
        await session.close()
    }
}
