import Foundation
import Testing
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel
import SwiftiumTestSupport
@testable import SwiftiumSession

@Suite struct SheetPreviewTests {
    @Test func projectTextSurvivesMoveDragPropertyAndPlacementPreviews() throws {
        let sheet = try SchematicDocument(data: schematicFixture([
            "|RECORD=31", "|RECORD=41|OWNERINDEX=0|NAME=Title|TEXT=Sheet title",
            "|RECORD=41|OWNERINDEX=0|NAME=Revision|TEXT=*",
            "|RECORD=4|TEXT==Title|LOCATION.X=100", "|RECORD=4|TEXT==Revision|LOCATION.X=200",
            "|RECORD=4|TEXT==Custom|LOCATION.X=300", "|RECORD=28|TEXT==ProjectName|LOCATION.X=400|CORNER.X=500|CORNER.Y=100",
            "|RECORD=1|PARTCOUNT=2|CURRENTPARTID=1", "|RECORD=41|OWNERINDEX=7|NAME=Custom|TEXT=Part value",
            "|RECORD=4|OWNERINDEX=7|TEXT==Custom|LOCATION.X=600"
        ])).schematic
        let context = SchematicProjectContext(parameters: ["Title": "Project title", "Revision": "A", "Custom": "Project value", "ProjectName": "Test project"])
        let ids = [3, 4, 5, 6, 7].map { sheet.drawingOrder[$0] }, preview = SheetPreview(sheet)
        let drag = try SheetDrag(sheet, ids)
        var label = sheet.nodes[ids[2]]!; label.location.y += 1_000_000
        var placed = SchematicNode.altiumDefault(.label); placed.content = .text("=Custom")
        let cases: [([SchematicEdit], SheetDrag?)] = [([.move(ids, dx: 1_000_000, dy: 0)], nil),
            ([.drag(ids, dx: 1_000_000, dy: 0)], drag), ([.replace(ids[2], label)], nil), ([.add(placed)], nil)]
        for (edits, graph) in cases {
            let shown = try preview.build(edits, drag: graph, context: context)
            var next = sheet; next.nodes = sheet.nodes.forked()
            for edit in edits { next = try edit.apply(to: next) }
            let expected = SchematicSceneBuilder.build(next, text: context.text).objects.filter { $0.identity.schematic.map { shown.touched.contains($0) || !sheet.nodes.contains($0) } == true }
            #expect("\(shown.objects)" == "\(expected)")
            #expect(!shown.objects.contains { if case let .text(t) = $0.geometry { return t.text.hasPrefix("=") }; return false })
        }
        let moved = try preview.build(cases[0].0, context: context).objects.compactMap { if case let .text(t) = $0.geometry { t.text } else { nil } }
        for value in ["Sheet title", "A", "Project value", "Test project", "Part value"] { #expect(moved.contains(value)) }
    }
    private func sheet() throws -> Schematic {
        try SchematicDocument(data: schematicFixture([
            "|RECORD=31|FONTIDCOUNT=1|FONTNAME1=Arial|SIZE1=12",
            "|RECORD=41|OWNERINDEX=0|NAME=Title|TEXT=Original",
            "|RECORD=1|PARTCOUNT=2|CURRENTPARTID=1",
            "|RECORD=34|OWNERINDEX=2|TEXT=U1",
            "|RECORD=41|OWNERINDEX=2|NAME=Value|TEXT=Old",
            "|RECORD=4|OWNERINDEX=2|TEXT==Value|FONTID=1",
            "|RECORD=15|LOCATION.X=20|LOCATION.Y=20|XSIZE=20|YSIZE=20",
            "|RECORD=16|OWNERINDEX=6|NAME=Entry|SIDE=0|DISTANCEFROMTOP=5",
            "|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=0|X2=10|Y2=0",
            "|RECORD=18|NAME=P|LOCATION.X=10|LOCATION.Y=0|WIDTH=10|HEIGHT=2|STYLE=0|IOTYPE=1"
        ])).schematic
    }

    private func expectScene(_ edits: [SchematicEdit], on original: Schematic) throws {
        let preview = SheetPreview(original)
        let shown = try preview.build(edits, theme: .swiftium)
        var after = original; after.nodes = original.nodes.forked()
        for edit in edits { after = try edit.apply(to: after) }
        let changes = original.changes(to: after)
        var drawn = Set((changes.added + changes.changed).compactMap { SchematicNodeID(original.document, $0.slot) })
        let typed = SchematicObjects(after)
        for id in drawn where [.sheetSymbol, .harnessConnector].contains(after.nodes[id]?.record) {
            drawn.formUnion(typed.children(of: id).filter { [.sheetEntry, .harnessEntry].contains(after.nodes[$0]?.record) })
        }
        drawn.remove(original.drawingOrder[0])
        let expected = SchematicSceneBuilder.build(after, theme: .swiftium).objects.filter { $0.identity.schematic.map(drawn.contains) == true }
        #expect("\(shown.objects)" == "\(expected)")
        #expect(original.hasSameContent(as: preview.sheet))
    }

    @Test func propertyPlacementFontsValuesAndBoxEntriesMatchFullScene() throws {
        let sheet = try sheet(), order = sheet.drawingOrder
        var value = sheet.nodes[order[4]]!; value.content = .text("New")
        var text = sheet.nodes[order[5]]!; text.location.x += 10_000
        try expectScene([.replace(order[4], value), .replace(order[5], text)], on: sheet)
        var box = sheet.nodes[order[6]]!; box.location.x += 100_000
        try expectScene([.replace(order[6], box)], on: sheet)
        var port = sheet.nodes[order[9]]!; port.location.x += 1_000_000
        try expectScene([.replace(order[9], port)], on: sheet)
        let textID = order[5]
        var fragment = Schematic(), node = sheet.nodes[textID]!; node.parent = nil; node.font = 1
        fragment.drawingOrder = [fragment.nodes.append(node)]
        try expectScene([.insert(fragment, fonts: [.init(name: "Courier", size: 17)])], on: sheet)
    }

    @Test func insertedRootsAndOwnedRecordsKeepDrawingOrder() throws {
        let sheet = try SchematicDocument(data: schematicFixture(["|RECORD=31", "|RECORD=15|LOCATION.X=20|LOCATION.Y=20|XSIZE=20|YSIZE=20"])).schematic
        var label = SchematicNode.altiumDefault(.label); label.content = .text("New")
        var entry = SchematicNode.altiumDefault(.sheetEntry); entry.parent = sheet.drawingOrder[1]
        var harness = SchematicNode.altiumDefault(.harnessConnector)
        harness.content = .rectangle(.init(x: 1_000_000, y: -1_000_000))
        try expectScene([.add(label), .add(entry)], on: sheet)
        try expectScene([.add(harness), .add(label)], on: sheet)
        try expectScene([.add(label), .add(harness), .add(entry), .add(label)], on: sheet)
    }

    @Test func repeatedWireSplitsKeepTheirInsertedDrawingOrder() throws {
        let sheet = try SchematicDocument(data: schematicFixture([
            "|RECORD=31", "|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=0|X2=40|Y2=0", "|RECORD=4|TEXT=After wire"
        ])).schematic
        var first = SchematicNode.altiumDefault(.junction); first.location = .init(x: 2_000_000, y: 0)
        var second = first; second.location.x = 1_000_000
        try expectScene([.add(first), .add(second)], on: sheet)
    }

    @Test func cancelledPreviewsLeaveBytesAndAllocatorUntouched() throws {
        let document = try SchematicDocument(data: schematicFixture(["|RECORD=31", "|RECORD=4|TEXT=Stay"]))
        var sheet = document.schematic
        let preview = SheetPreview(sheet), nextSlot = sheet.nodes.slotCount
        for _ in 0..<20 { _ = try preview.build([.add(.altiumDefault(.netLabel))]) }
        let id = sheet.nodes.append(.altiumDefault(.netLabel))
        #expect(id.slot == UInt32(nextSlot))
        #expect(try document.preservingData(preview.sheet) == document.originalData)
    }

    @Test func contactsDropOldSegmentsAndKeepUntouchedOnes() throws {
        var sheet = try sheet()
        let id = sheet.drawingOrder[8], typed = SchematicObjects(sheet)
        let contacts = SchematicContacts(sheet, objects: typed)
        #expect(contacts.touches(.init(x: 500_000, y: 0)))
        var node = sheet.nodes[id]!; node.content = .path([.init(x: 0, y: 2_000_000), .init(x: 1_000_000, y: 2_000_000)], closed: false)
        try sheet.nodes.update(id, to: node)
        let updated = contacts.updating(to: sheet, touched: [id], objects: typed.over(sheet))
        #expect(!updated.touches(.init(x: 500_000, y: 0)))
        #expect(updated.touches(.init(x: 500_000, y: 2_000_000)))
        #expect(contacts.touches(.init(x: 500_000, y: 0)))
    }

    @Test func inactivePinsDoNotNormalizeUnrelatedWireJoints() throws {
        let sheet = try SchematicDocument(data: schematicFixture([
            "|RECORD=31", "|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=0|X2=50|Y2=0",
            "|RECORD=27|LOCATIONCOUNT=2|X1=50|Y1=0|X2=100|Y2=0"
        ])).schematic
        let fragment = try SchematicDocument(data: schematicFixture([
            "|RECORD=31", "|RECORD=1|PARTCOUNT=3|CURRENTPARTID=1",
            "|RECORD=2|OWNERINDEX=1|OWNERPARTID=1|LOCATION.X=90|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1",
            "|RECORD=2|OWNERINDEX=1|OWNERPARTID=2|LOCATION.X=40|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=2"
        ])).schematic
        var part = fragment
        let root = part.drawingOrder.removeFirst(); try part.nodes.remove(root)
        var component = part.nodes[part.drawingOrder[0]]!; component.parent = nil
        try part.nodes.update(part.drawingOrder[0], to: component)
        let edit = SchematicEdit.insert(part)
        let preview = try SheetPreview(sheet).build([edit])
        #expect(preview.touched.isDisjoint(with: sheet.drawingOrder))
        let committed = try edit.apply(to: sheet)
        for id in sheet.drawingOrder { #expect(committed.nodes[id] == sheet.nodes[id]) }
    }

    @Test func renderOnlyInsertionsDeferNativeIdentitiesUntilCommit() throws {
        let document = try SchematicDocument(data: schematicFixture([
            "|RECORD=31", "|RECORD=4|TEXT=Stay|UNIQUEID=AAAAAAAA"
        ]))
        let original = document.schematic, preview = SheetPreview(original)
        var part = try SchematicDocument(data: schematicFixture([
            "|RECORD=31", "|RECORD=1|PARTCOUNT=2|CURRENTPARTID=1|UNIQUEID=AAAAAAAA",
            "|RECORD=34|OWNERINDEX=1|TEXT=U1|UNIQUEID=BBBBBBBB",
            "|RECORD=2|OWNERINDEX=1|OWNERPARTID=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1|UNIQUEID=CCCCCCCC"
        ])).schematic
        let root = part.drawingOrder.removeFirst(); try part.nodes.remove(root)
        var component = part.nodes[part.drawingOrder[0]]!; component.parent = nil
        try part.nodes.update(part.drawingOrder[0], to: component)
        let edit = SchematicEdit.insert(part), nextSlot = original.nodes.slotCount
        let sourceIDs = Set(part.nodes.ids.compactMap { part.nodes[$0]?.properties["UNIQUEID"] })
        for _ in 0..<3 {
            var isolated = original; isolated.nodes = original.nodes.forked()
            let shown = try edit.apply(to: isolated, preview: preview).sheet
            #expect(Set(shown.nodes.ids.filter { Int($0.slot) >= nextSlot }.compactMap { shown.nodes[$0]?.properties["UNIQUEID"] }) == sourceIDs)
            _ = try preview.build([edit])
        }
        #expect(original.nodes.slotCount == nextSlot)
        #expect(try document.preservingData(preview.sheet) == document.originalData)
        try expectScene([edit], on: original)
        let committed = try edit.apply(to: original)
        let added = committed.drawingOrder.filter { Int($0.slot) >= nextSlot }
        let ids = added.compactMap { committed.nodes[$0]?.properties["UNIQUEID"] }
        #expect(ids.count == added.count && Set(ids).count == ids.count)
        #expect(Set(ids).isDisjoint(with: sourceIDs))
        #expect(ids.allSatisfy { $0.utf8.count == 8 && $0.utf8.allSatisfy { (65...90).contains($0) } })
        let reopened = try SchematicDocument(data: document.preservingData(committed)).schematic
        #expect(added.map { committed.nodes[$0]?.properties["UNIQUEID"] } == reopened.drawingOrder.suffix(added.count).map { reopened.nodes[$0]?.properties["UNIQUEID"] })
    }

    @Test func contactVisibilityFollowsTheShownPart() throws {
        var sheet = try SchematicDocument(data: schematicFixture([
            "|RECORD=31", "|RECORD=1|PARTCOUNT=3|CURRENTPARTID=1",
            "|RECORD=2|OWNERINDEX=1|OWNERPARTID=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1",
            "|RECORD=2|OWNERINDEX=1|OWNERPARTID=2|LOCATION.X=100|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=2"
        ])).schematic
        let typed = SchematicObjects(sheet), contacts = SchematicContacts(sheet, objects: typed), component = sheet.drawingOrder[1]
        let first = try #require(SchematicPin(sheet.drawingOrder[2], sheet.nodes[sheet.drawingOrder[2]]!)).hotspot
        let second = try #require(SchematicPin(sheet.drawingOrder[3], sheet.nodes[sheet.drawingOrder[3]]!)).hotspot
        #expect(contacts.touches(first) && !contacts.touches(second))
        var node = sheet.nodes[component]!; node.content = .component(currentPart: 2, displayMode: 0, reference: "")
        try sheet.nodes.update(component, to: node)
        let updated = contacts.updating(to: sheet, touched: [component], objects: typed.over(sheet))
        #expect(!updated.touches(first) && updated.touches(second))
    }

    @Test func unrelatedGeometryDoesNotEnterPreviewRecords() throws {
        let clock = ContinuousClock()
        for count in [0, 20_000] {
            var sheet = try sheet()
            var unrelated = SchematicNode.altiumDefault(.label); unrelated.content = .text("Unrelated")
            for _ in 0..<count { sheet.drawingOrder.append(sheet.nodes.append(unrelated)) }
            let id = sheet.drawingOrder[5]
            var node = sheet.nodes[id]!; node.content = .text("Changed")
            let preview = SheetPreview(sheet), start = clock.now
            let shown = try preview.build([.replace(id, node)])
            let d = clock.now - start
            let ms = Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
            print("J5 property with \(count) unrelated records: \(ms) ms")
            #expect(shown.touched == [id])
            #expect(shown.objects.allSatisfy { $0.identity.schematic == id })
            #if !DEBUG
            #expect(ms < 8.3)
            #endif
        }
    }

    @Test func indexedConnectivityRetainsFullSplitRefusals() throws {
        let sheet = try SchematicDocument(data: schematicFixture([
            "|RECORD=31", "|RECORD=25|TEXT=A|LOCATION.X=0|LOCATION.Y=0",
            "|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=0|X2=10|Y2=0",
            "|RECORD=25|TEXT=B|LOCATION.X=10|LOCATION.Y=0",
            "|RECORD=4|TEXT=Unrelated"
        ])).schematic
        let label = sheet.drawingOrder[4], bridge = sheet.drawingOrder[2]
        let drag = try SheetDrag(sheet, [label]).preparingCommit()
        let step = try drag.apply(to: sheet, by: .init(x: 0, y: 100_000))
        #expect((try? drag.kept(step.sheet, from: sheet)) != nil)
        #expect((try? drag.kept(step.sheet, from: sheet, indexed: false)) != nil)
        var split = sheet; try split.nodes.remove(bridge)
        #expect((try? drag.kept(split, from: sheet)) == nil)
        #expect((try? drag.kept(split, from: sheet, indexed: false)) == nil)
    }
}

@Suite struct PreparedSheetDragTests {
    @Test func staleForeignLeaseUndoAndSaveKeepTheSessionContracts() async throws {
        let bytes = schematicFixture([
            "|RECORD=31", "|RECORD=1|PARTCOUNT=2|CURRENTPARTID=1", "|RECORD=34|OWNERINDEX=1|TEXT=U1",
            "|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1",
            "|RECORD=27|LOCATIONCOUNT=2|X1=10|Y1=0|X2=30|Y2=0", "|RECORD=25|TEXT=N|LOCATION.X=30|LOCATION.Y=0"
        ])
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "S.SchDoc"); try bytes.write(to: url)
        let project = try await ProjectSession.open(document: url, store: DocumentStore()), editor = try await project.sheetEditor(at: url.path)
        let initial = await editor.current.document.schematic, part = initial.drawingOrder[1]
        let prepared = try SheetDrag(initial, [part]).preparingCommit()
        var reordered = initial; reordered.drawingOrder.swapAt(1, 2)
        #expect(throws: CommandError.self) { try SchematicEdit.preparedDrag(prepared, dx: 100_000, dy: 100_000).apply(to: reordered) }
        let lease = try await editor.acquireControl(client: "J5")
        await #expect(throws: (any Error).self) { try await editor.apply([.preparedDrag(prepared, dx: 100_000, dy: 100_000)], base: await editor.current.token) }
        try await editor.releaseControl(lease)
        _ = try await editor.apply([.preparedDrag(prepared, dx: 100_000, dy: 100_000)], base: await editor.current.token)
        let edited = await editor.current.document.schematic
        #expect(edited.nodes[part]?.location != initial.nodes[part]?.location)
        await #expect(throws: (any Error).self) { try await editor.apply([.preparedDrag(prepared, dx: 200_000, dy: 100_000)], base: await editor.current.token) }
        let foreign = try SchematicDocument(data: bytes).schematic
        let other = try SheetDrag(foreign, [foreign.drawingOrder[1]]).preparingCommit()
        await #expect(throws: (any Error).self) { try await editor.apply([.preparedDrag(other, dx: 100_000, dy: 100_000)], base: await editor.current.token) }
        #expect(await editor.current.document.schematic.hasSameContent(as: edited))
        _ = try await editor.undo()
        #expect(await !editor.state().dirty)
        let restored = await editor.current.document
        #expect(try restored.preservingData() == bytes)
        _ = try await editor.redo(); try await editor.save()
        let reopened = try SchematicDocument(contentsOf: url)
        #expect(reopened.schematic.nodes[reopened.schematic.drawingOrder[1]]?.location == edited.nodes[part]?.location)
        #expect(reopened.streams.first { $0.path == "Mystery" }?.data == Data([1, 4, 9, 16]))
        let connectivity = SheetConnectivity(reopened.schematic)
        #expect(connectivity.groups.contains { !$0.pins.isEmpty && !$0.namers.isEmpty })
        await project.close()
    }
}

extension SheetPreviewTests {
    @Test func touchedGroupConnectivityMatchesFullOracleForMovesSplitsAndMerges() throws {
        let sheet = try SchematicDocument(data: schematicFixture([
            "|RECORD=31", "|RECORD=1|PARTCOUNT=2|CURRENTPARTID=1", "|RECORD=34|OWNERINDEX=1|TEXT=U1",
            "|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1",
            "|RECORD=27|LOCATIONCOUNT=2|X1=10|Y1=0|X2=20|Y2=0",
            "|RECORD=27|LOCATIONCOUNT=2|X1=20|Y1=0|X2=30|Y2=0",
            "|RECORD=25|TEXT=N|LOCATION.X=30|LOCATION.Y=0",
            "|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=100|X2=30|Y2=100",
            "|RECORD=25|TEXT=OTHER|LOCATION.X=30|LOCATION.Y=100",
            "|RECORD=225|LOCATIONCOUNT=4|X1=-10|Y1=-10|X2=40|Y2=-10|X3=40|Y3=110|X4=-10|Y4=110",
            "|RECORD=43|LOCATION.X=-10|LOCATION.Y=50",
            "|RECORD=41|OWNERINDEX=10|NAME=ClassName|TEXT=TEST_CLASS"
        ])).schematic
        let directive = sheet.drawingOrder[10]
        #expect(SheetConnectivity(sheet, everyLine: true).groups.contains { $0.directives.contains(directive) })
        let part = sheet.drawingOrder[1], bridge = sheet.drawingOrder[4]
        let drag = try SheetDrag(sheet, [part]).preparingCommit()
        for delta in [SchematicPoint(), .init(x: 100_000, y: 0), .init(x: 0, y: 100_000)] {
            let step = try drag.apply(to: sheet, by: delta)
            #expect((try? drag.kept(step.sheet, from: sheet)) != nil)
            #expect((try? drag.kept(step.sheet, from: sheet, indexed: false)) != nil)
        }
        // Previously the incremental graph omitted an untouched destination bus, hiding its layer change.
        for point in [
            ["|RECORD=1|PARTCOUNT=2|CURRENTPARTID=1", "|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1"],
            ["|RECORD=17|TEXT=VCC|LOCATION.X=10|LOCATION.Y=0"]
        ] {
            for kind in [26, 27] { // Bus changes the point's layer; a wire is a legal merge.
                let isolated = try SchematicDocument(data: schematicFixture(["|RECORD=31"] + point + [
                    "|RECORD=\(kind)|LOCATIONCOUNT=2|X1=0|Y1=100|X2=30|Y2=100"
                ])).schematic
                let moving = isolated.drawingOrder[1]
                let prepared = try SheetDrag(isolated, [moving]).preparingCommit()
                for x in [Int64(0), 1_000_000, 3_000_000] { // Both endpoints and interior.
                    let step = try prepared.apply(to: isolated, by: .init(x: x - 1_000_000, y: 10_000_000))
                    let incremental = (try? prepared.kept(step.sheet, from: isolated)) != nil
                    let full = (try? prepared.kept(step.sheet, from: isolated, indexed: false)) != nil
                    #expect(incremental == full)
                    #expect(full == (kind == 27))
                }
            }
        }
        var split = sheet; try split.nodes.remove(bridge)
        #expect((try? drag.kept(split, from: sheet)) == nil)
        #expect((try? drag.kept(split, from: sheet, indexed: false)) == nil)
    }
}
