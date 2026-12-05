import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumSession

@Suite struct ArrangementTests {
    private func folder() throws -> URL {
        let folder = Corpus.package.appending(path: ".build/i4-tests/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    private var records: [String] { ["|RECORD=31",
        "|RECORD=14|LOCATION.X=0|LOCATION.Y=0|CORNER.X=100|CORNER.Y=100",
        "|RECORD=14|LOCATION.X=300|LOCATION.Y=200|CORNER.X=500|CORNER.Y=400",
        "|RECORD=14|LOCATION.X=1000|LOCATION.Y=800|CORNER.X=1100|CORNER.Y=900"] }

    @Test(arguments: SelectionArrangement.allCases) func selectionBoundsAndEqualGaps(_ mode: SelectionArrangement) throws {
        let boxes = [SceneBounds(minX: 0, minY: 0, maxX: 100, maxY: 100),
                     .init(minX: 300, minY: 200, maxX: 500, maxY: 400),
                     .init(minX: 1000, minY: 800, maxX: 1100, maxY: 900)]
        let offsets = try mode.offsets(bounds: boxes, origins: boxes.map { .init(x: $0.minX, y: $0.minY) }, grid: 1)
        let result = zip(boxes, offsets).map { b, d in SceneBounds(minX: b.minX + Double(d.x), minY: b.minY + Double(d.y), maxX: b.maxX + Double(d.x), maxY: b.maxY + Double(d.y)) }
        switch mode {
        case .left: #expect(result.allSatisfy { $0.minX == 0 })
        case .right: #expect(result.allSatisfy { $0.maxX == 1100 })
        case .top: #expect(result.allSatisfy { $0.maxY == 900 })
        case .bottom: #expect(result.allSatisfy { $0.minY == 0 })
        case .horizontalCenters: #expect(result.allSatisfy { $0.center.x == 550 })
        case .verticalCenters: #expect(result.allSatisfy { $0.center.y == 450 })
        case .horizontalGaps: #expect(result[1].minX - result[0].maxX == result[2].minX - result[1].maxX)
        case .verticalGaps: #expect(result[1].minY - result[0].maxY == result[2].minY - result[1].maxY)
        case .grid: #expect(offsets.allSatisfy { $0 == .init() })
        }
    }
    @Test(arguments: SelectionArrangement.allCases) func sheetArrangementOneUndoAndReopen(_ mode: SelectionArrangement) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "S.SchDoc"), bytes = schematicFixture(records)
        try bytes.write(to: url)
        let store = DocumentStore(), project = try await ProjectSession.open(document: url, store: store)
        let editor = try await project.sheetEditor(at: url.path), current = await editor.current
        let ids = Array(current.document.schematic.drawingOrder.dropFirst())
        let edits = try SheetInteraction.arrange(ids, in: current.document.schematic, mode: mode, grid: 1_000_000)
        _ = try await editor.apply(edits, base: current.token)
        let result = await editor.current.document.schematic
        for id in ids {
            let node = try #require(result.nodes[id])
            #expect(node.location.x % 1_000_000 == 0 && node.location.y % 1_000_000 == 0)
        }
        if !edits.isEmpty { #expect(await editor.state().undoCount == 1) }
        let output = folder.appending(path: "Changed.SchDoc"); try await editor.save(to: output)
        let reopened = try SchematicDocument(contentsOf: output).schematic
        #expect(reopened.drawingOrder.count == result.drawingOrder.count)
        #expect(reopened.drawingOrder.dropFirst().map { reopened.nodes[$0]!.location } == ids.map { result.nodes[$0]!.location })
        if !edits.isEmpty { _ = try await editor.undo() }
        let undo = folder.appending(path: "Undo.SchDoc"); try await editor.save(to: undo)
        #expect(try Data(contentsOf: undo) == bytes)
        await project.close()
    }
    @Test(arguments: [false, true], SelectionArrangement.allCases) func libraryModesUseOneUndoAndPreservingWriter(_ schematic: Bool, _ mode: SelectionArrangement) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: schematic ? "L.SchLib" : "L.PcbLib")
        try (schematic ? LibraryFixture.schematic() : LibraryFixture.pcb()).write(to: url)
        let store = DocumentStore(), owner = DocumentStore.Owner.make(), editor = try await store.library(at: url, for: owner)
        var current = await editor.current
        let itemID = current.document.order[0]
        // Three differently sized boxes make each alignment and gap mode observable.
        var additions: [LibraryEdit] = []
        for (i, xy) in [(0, 0), (3_000_000, 2_000_000), (10_000_000, 8_000_000)].enumerated() {
            let size: Int64 = i == 1 ? 2_000_000 : 1_000_000
            if schematic {
                var node = SchematicNode.altiumDefault(.rectangle)
                node.location = .init(x: Int64(xy.0), y: Int64(xy.1)); node.content = .rectangle(.init(x: Int64(xy.0) + size, y: Int64(xy.1) + size))
                additions.append(.insertObject(itemID, .node(node)))
            } else {
                additions.append(.insertObject(itemID, .fill(.init(header: .init(layer: .init(0x0100_0001)), x1: Int64(xy.0), y1: Int64(xy.1), x2: Int64(xy.0) + size, y2: Int64(xy.1) + size, rotation: 0))))
            }
        }
        _ = try await editor.apply(additions, base: current.token)
        current = await editor.current
        let item = current.document.items[itemID]!
        let ids: [LibraryObjectID]
        if let sheet = item.schematic { ids = sheet.drawingOrder.filter { sheet.nodes[$0]?.record == .rectangle }.suffix(3).map { .node($0) } }
        else { ids = Array(item.board!.fills.ids).suffix(3).map { .fill($0) } }
        let edits = try LibraryInteraction.arrange(ids, item: itemID, in: item, mode: mode, grid: 1_000_000)
        _ = try await editor.apply(edits, base: current.token)
        if !edits.isEmpty { #expect(await editor.state().undoCount == 2) }
        let changed = folder.appending(path: schematic ? "Changed.SchLib" : "Changed.PcbLib"); try await editor.save(to: changed)
        if schematic { #expect(try SchematicLibrary(data: Data(contentsOf: changed)).symbol(named: "Symbol", preservingRoot: true).schematic.drawingOrder.count == item.schematic?.drawingOrder.count) }
        else { #expect(try await PcbLibrary(contentsOf: changed).footprint(named: "Footprint").board.fills.count == item.board?.fills.count) }
        if !edits.isEmpty { _ = try await editor.undo() }
        let changes = await editor.current.document.changes(to: current.document)
        #expect(changes.added.isEmpty && changes.removed.isEmpty && changes.changed.isEmpty)
        await store.releaseLibraryOwner(owner)
    }
    @Test func pinnedWireRefusesFalseCentreAlignment() throws {
        let sheet = try SchematicDocument(data: schematicFixture(["|RECORD=31",
            "|RECORD=1|LIBREFERENCE=R|PARTCOUNT=2|CURRENTPARTID=1|LOCATION.X=100",
            "|RECORD=2|OWNERINDEX=1|OWNERPARTID=1|LOCATION.X=100|PINLENGTH=0|PINCONGLOMERATE=0|NAME=A|DESIGNATOR=1",
            "|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=0|X2=100|Y2=0",
            "|RECORD=14|LOCATION.X=400|LOCATION.Y=400|CORNER.X=500|CORNER.Y=500"])).schematic
        #expect(throws: CommandError.self) {
            try SheetInteraction.arrange([sheet.drawingOrder[3], sheet.drawingOrder[4]], in: sheet, mode: .horizontalCenters, grid: 1_000_000)
        }
    }
    @Test func sheetPartAlignmentDragsItsConnectedWire() throws {
        let sheet = try SchematicDocument(data: schematicFixture(["|RECORD=31",
            "|RECORD=1|LIBREFERENCE=R|PARTCOUNT=2|CURRENTPARTID=1|LOCATION.X=0|LOCATION.Y=0",
            "|RECORD=14|OWNERINDEX=1|OWNERPARTID=1|LOCATION.X=0|LOCATION.Y=0|CORNER.X=100|CORNER.Y=100",
            "|RECORD=2|OWNERINDEX=1|OWNERPARTID=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=100|PINCONGLOMERATE=0|NAME=A|DESIGNATOR=1",
            "|RECORD=27|LOCATIONCOUNT=2|X1=100|Y1=0|X2=600|Y2=0",
            "|RECORD=14|LOCATION.X=0|LOCATION.Y=500|CORNER.X=100|CORNER.Y=600"])).schematic
        let part = sheet.drawingOrder[1], pin = sheet.drawingOrder[3], wire = sheet.drawingOrder[4], box = sheet.drawingOrder[5]
        let edits = try SheetInteraction.arrange([part, box], in: sheet, mode: .top, grid: 1_000_000)
        var after = sheet
        for edit in edits { after = try edit.apply(to: after) }
        #expect((after.nodes[part]?.location.y ?? 0) > 0)
        #expect(after.nodes[part]!.location.y % 1_000_000 == 0)
        let hotspot = try #require(after.nodes[pin].flatMap { SchematicPin(pin, $0) }?.hotspot)
        guard case let .path(points, _)? = after.nodes[wire]?.content else { Issue.record("Wire lost"); return }
        #expect(points.contains(hotspot))
        #expect(points != { if case let .path(p, _) = sheet.nodes[wire]!.content { p } else { [] } }())
    }
    @Test func gridAlignmentDoesNotMoveConnectedSelectionTwice() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Connected.SchDoc")
        let bytes = schematicFixture(["|RECORD=31",
            "|RECORD=1|LIBREFERENCE=R|PARTCOUNT=2|CURRENTPARTID=1|LOCATION.X=2|LOCATION.X_FRAC=50000|LOCATION.Y=0",
            "|RECORD=14|OWNERINDEX=1|OWNERPARTID=1|LOCATION.X=2|LOCATION.X_FRAC=50000|LOCATION.Y=0|CORNER.X=12|CORNER.X_FRAC=50000|CORNER.Y=10",
            "|RECORD=2|OWNERINDEX=1|OWNERPARTID=1|LOCATION.X=2|LOCATION.X_FRAC=50000|LOCATION.Y=0|PINLENGTH=10|PINCONGLOMERATE=0|NAME=A|DESIGNATOR=1",
            "|RECORD=25|TEXT=NET|LOCATION.X=12|LOCATION.X_FRAC=50000|LOCATION.Y=0",
            "|RECORD=27|LOCATIONCOUNT=2|X1=12|X1_FRAC=50000|Y1=0|X2=62|X2_FRAC=50000|Y2=0"])
        try bytes.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.sheetEditor(at: file.path), current = await editor.current, sheet = current.document.schematic
        let part = sheet.drawingOrder[1], pin = sheet.drawingOrder[3], label = sheet.drawingOrder[4]
        let edits = try SheetInteraction.arrange([part, label], in: sheet, mode: .grid, grid: 1_000_000)
        _ = try await editor.apply(edits, base: current.token)
        let after = await editor.current.document.schematic
        #expect(after.nodes[part]?.location == .init())
        #expect(after.nodes[label]?.location == .init(x: 1_000_000, y: 0))
        #expect(after.nodes[label]?.location == SchematicPin(pin, after.nodes[pin]!)?.hotspot)
        let connectivity = SheetConnectivity(after)
        #expect(connectivity.groups.contains { group in
            group.pins.contains { connectivity.pins[$0].id == pin } && group.namers.contains { connectivity.namers[$0].id == label }
        })
        #expect(await editor.state().undoCount == 1)
        _ = try await editor.undo()
        let undo = folder.appending(path: "Undo.SchDoc"); try await editor.save(to: undo)
        #expect(try Data(contentsOf: undo) == bytes)
        await project.close()
    }
    @Test(arguments: [false, true]) func gridAlignmentKeepsWireLabelTargetRegardlessOfRecordOrder(_ labelFirst: Bool) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "WireLabel.SchDoc")
        let label = "|RECORD=25|TEXT=NET|LOCATION.X=32|LOCATION.X_FRAC=50000"
        let owner = labelFirst ? 2 : 1
        var records = ["|RECORD=31"]
        if labelFirst { records.append(label) }
        records += [
            "|RECORD=1|LIBREFERENCE=R|PARTCOUNT=2|CURRENTPARTID=1|LOCATION.X=2|LOCATION.X_FRAC=50000",
            "|RECORD=14|OWNERINDEX=\(owner)|OWNERPARTID=1|LOCATION.X=2|LOCATION.X_FRAC=50000|CORNER.X=12|CORNER.X_FRAC=50000|CORNER.Y=10",
            "|RECORD=2|OWNERINDEX=\(owner)|OWNERPARTID=1|LOCATION.X=2|LOCATION.X_FRAC=50000|PINLENGTH=10|PINCONGLOMERATE=0|NAME=A|DESIGNATOR=1",
            "|RECORD=27|LOCATIONCOUNT=2|X1=12|X1_FRAC=50000|Y1=0|X2=62|X2_FRAC=50000|Y2=0"]
        if !labelFirst { records.append(label) }
        let bytes = schematicFixture(records); try bytes.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.sheetEditor(at: file.path), current = await editor.current, sheet = current.document.schematic
        let part = sheet.drawingOrder[owner], labelID = sheet.drawingOrder[labelFirst ? 1 : 5], pin = sheet.drawingOrder[owner + 2]
        let edits = try SheetInteraction.arrange([labelID, part], in: sheet, mode: .grid, grid: 1_000_000)
        _ = try await editor.apply(edits, base: current.token)
        let after = await editor.current.document.schematic
        #expect(after.nodes[part]?.location == .init())
        #expect(after.nodes[labelID]?.location == .init(x: 3_000_000, y: 0))
        #expect(after.drawingOrder == sheet.drawingOrder)
        let connectivity = SheetConnectivity(after)
        #expect(connectivity.groups.contains { group in
            group.pins.contains { connectivity.pins[$0].id == pin } && group.namers.contains { connectivity.namers[$0].id == labelID }
        })
        #expect(await editor.state().undoCount == 1)
        _ = try await editor.undo()
        let undo = folder.appending(path: "Undo.SchDoc"); try await editor.save(to: undo)
        #expect(try Data(contentsOf: undo) == bytes)
        await project.close()
    }
    @Test(arguments: SelectionArrangement.allCases) func fractionalRegionArrangementPreservesContoursReopensAndUndoes(_ mode: SelectionArrangement) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Fractional.PcbLib"), bytes = LibraryFixture.pcb(fractionalRegions: true)
        try bytes.write(to: file)
        let store = DocumentStore(), owner = DocumentStore.Owner.make(), editor = try await store.library(at: file, for: owner)
        var current = await editor.current
        let itemID = current.document.order[0], regions = Array(current.document.items[itemID]!.board!.regions.ids)
        _ = try await editor.apply([
            .move(itemID, [.region(regions[0])], dx: 125_000, dy: -175_000),
            .move(itemID, [.region(regions[1])], dx: 3_125_000, dy: 2_175_000),
            .insertObject(itemID, .fill(.init(header: .init(layer: .init(0x0100_0001)), x1: 10_000_000, y1: 8_000_000, x2: 11_000_000, y2: 9_000_000, rotation: 0)))
        ], base: current.token)
        current = await editor.current
        let item = current.document.items[itemID]!, before = item.board!, fill = Array(before.fills.ids)[0]
        let ids = regions.map(LibraryObjectID.region) + [.fill(fill)]
        let baseline = folder.appending(path: "Before.PcbLib"); try await editor.save(to: baseline)
        let scene = try LibraryScene.build(item)
        let boxes = ids.map { id -> SceneBounds in
            var box = SceneBounds.empty
            for object in scene.objects where LibraryScene.object(object.identity, in: item) == id {
                for point in object.geometry.boundsCorners(textAdvance: 0.62) { box.include(point) }
            }
            return box
        }
        let origins = regions.map { id -> ScenePoint in
            let p = before.contours[before.regions[id]!.contours.lowerBound].first!
            return .init(x: p.x.doubleValue, y: p.y.doubleValue)
        } + [.init(x: 10_000_000, y: 8_000_000)]
        let offsets = try mode.offsets(bounds: boxes, origins: origins, grid: 1_000_000)
        #expect(offsets.contains { $0 != .init() })
        let edits = try LibraryInteraction.arrange(ids, item: itemID, in: item, mode: mode, grid: 1_000_000)
        _ = try await editor.apply(edits, base: current.token)
        #expect(await editor.state().undoCount == 2)
        let after = await editor.current.document.items[itemID]!.board!
        let output = folder.appending(path: "Changed.PcbLib"); try await editor.save(to: output)
        let reopened = try await PcbLibrary(contentsOf: output).footprint(named: "Footprint").board
        for (i, id) in regions.enumerated() {
            let old = before.regions[id]!, new = after.regions[id]!, saved = reopened.regions[Array(reopened.regions.ids)[i]]!
            #expect(old.header == new.header && old.kind == new.kind)
            for (oldContour, pair) in zip(old.contours, zip(new.contours, saved.contours)) {
                let original = before.contours[oldContour], moved = after.contours[pair.0]
                #expect(Array(moved) == Array(reopened.contours[pair.1]))
                for (a, b) in zip(original, moved) {
                    #expect(b.x.fixed == a.x.fixed + (Int128(offsets[i].x) << 64))
                    #expect(b.y.fixed == a.y.fixed + (Int128(offsets[i].y) << 64))
                }
            }
        }
        #expect(after.fills[fill]!.x1 == before.fills[fill]!.x1 + offsets[2].x)
        #expect(after.fills[fill]!.y1 == before.fills[fill]!.y1 + offsets[2].y)
        #expect(before.tracks.ids.allSatisfy { before.tracks[$0] == after.tracks[$0] })
        _ = try await editor.undo()
        #expect(await editor.state().undoCount == 1)
        let undo = folder.appending(path: "Undo.PcbLib"); try await editor.save(to: undo)
        #expect(try Data(contentsOf: undo) == Data(contentsOf: baseline))
        #expect(try Data(contentsOf: file) == bytes)
        await store.releaseLibraryOwner(owner)
    }
    @Test(arguments: [SelectionArrangement.right, .horizontalCenters, .horizontalGaps])
    func arrangementUsesResolvedSceneText(_ mode: SelectionArrangement) throws {
        let sheet = try SchematicDocument(data: schematicFixture(["|RECORD=31",
            "|RECORD=4|TEXT==DocumentName|LOCATION.X=0|LOCATION.Y=0",
            "|RECORD=4|TEXT==Title|LOCATION.X=1000|LOCATION.Y=200",
            "|RECORD=4|TEXT==VariantName|LOCATION.X=3000|LOCATION.Y=400"])).schematic
        let ids = Array(sheet.drawingOrder.dropFirst())
        let context = SchematicProjectContext(parameters: ["Title": "Project Title With Resolved Width"], variant: .init(name: "Assembly", notFittedUniqueIDs: []))
        let file = "Long Document Name.SchDoc"
        func boxes(_ value: Schematic) -> [SceneBounds] {
            let scene = SchematicSceneBuilder.build(value, text: context.text, sourceName: file, variant: context.variant)
            return ids.map { id in
                var box = SceneBounds.empty
                for object in scene.objects where object.identity.schematic == id {
                    for point in object.geometry.boundsCorners(textAdvance: 0.62) { box.include(point) }
                }
                return box
            }
        }
        let before = boxes(sheet)
        #expect(before.allSatisfy { !$0.isEmpty && $0.width > 0 })
        let offsets = try mode.offsets(bounds: before, origins: ids.map { .init(x: Double(sheet.nodes[$0]!.location.x), y: Double(sheet.nodes[$0]!.location.y)) }, grid: 1)
        var after = sheet
        for edit in try SheetInteraction.arrange(ids, in: sheet, mode: mode, grid: 1, context: context, sourceName: file) { after = try edit.apply(to: after) }
        for i in ids.indices {
            #expect(after.nodes[ids[i]]!.location.x == sheet.nodes[ids[i]]!.location.x + offsets[i].x)
        }
        let result = boxes(after)
        switch mode {
        case .right: #expect(result.allSatisfy { abs($0.maxX - result[0].maxX) <= 1 })
        case .horizontalCenters: #expect(result.allSatisfy { abs($0.center.x - result[0].center.x) <= 1 })
        default: #expect(abs((result[1].minX - result[0].maxX) - (result[2].minX - result[1].maxX)) <= 1)
        }
    }
    @Test func nativeArrangementRetainsRecordSchemaAndUntouchedBytes() async throws {
        let source = Corpus.root.appending(path: "openrex-v1i1/design/[03] - CPU - DDR3, DDR3 MEM.SchDoc")
        guard FileManager.default.fileExists(atPath: source.path) else { try Test.cancel("Native DDR3 sheet unavailable") }
        let bytes = try Data(contentsOf: source), folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Native.SchDoc"); try bytes.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.sheetEditor(at: file.path), current = await editor.current, document = current.document, sheet = document.schematic
        let ids = Array(sheet.drawingOrder.filter { sheet.nodes[$0]?.record == .label && sheet.nodes[$0]?.parent == sheet.drawingOrder.first }.prefix(3))
        #expect(ids.count == 3)
        let edits = try SheetInteraction.arrange(ids, in: sheet, mode: .left, grid: 1_000_000)
        _ = try await editor.apply(edits, base: current.token)
        let output = folder.appending(path: "Changed.SchDoc"); try await editor.save(to: output)
        let saved = try SchematicDocument(contentsOf: output)
        func raw(_ document: SchematicDocument, _ id: SchematicNodeID) -> Data {
            let ref = document.schematic.nodes.source(of: id)!
            return Data(document.streams[Int(ref.stream)].data[ref.range])
        }
        func retained(_ data: Data) -> [Data] {
            data.dropFirst(4).dropLast().split(separator: 124).map(Data.init).filter {
                let key = String(decoding: $0.prefix { $0 != 61 }, as: UTF8.self).uppercased()
                return !["LOCATION.X", "LOCATION.Y", "LOCATION.X_FRAC", "LOCATION.Y_FRAC", "CORNER.X", "CORNER.Y", "CORNER.X_FRAC", "CORNER.Y_FRAC"].contains(key)
            }
        }
        for (old, new) in zip(sheet.drawingOrder, saved.schematic.drawingOrder) {
            if ids.contains(old) { #expect(retained(raw(document, old)) == retained(raw(saved, new))) }
            else { #expect(raw(document, old) == raw(saved, new)) }
        }
        #expect(saved.schematic.drawingOrder.count == sheet.drawingOrder.count)
        _ = try await editor.undo()
        let undo = folder.appending(path: "Undo.SchDoc"); try await editor.save(to: undo)
        #expect(try Data(contentsOf: undo) == bytes && Data(contentsOf: source) == bytes)
        await project.close()
    }
    @Test func gridRoundsOriginsAndRejectsInvalidCoordinates() throws {
        let b = SceneBounds(minX: 125, minY: -175, maxX: 225, maxY: -75)
        #expect(try SelectionArrangement.grid.offsets(bounds: [b], origins: [.init(x: 125, y: -175)], grid: 100) == [.init(x: -25, y: -25)])
        #expect(throws: CommandError.self) { try SelectionArrangement.left.offsets(bounds: [], origins: [], grid: 0) }
        #expect(throws: CommandError.self) { try SelectionArrangement.grid.offsets(bounds: [b], origins: [.init(x: .infinity, y: 0)], grid: 100) }
    }
    @Test func symbolGridAlignmentMovesOwnedParametersOnceAndMeasuresVisiblePins() async throws {
        let archive = try await EditableLibraryArchive(data: LibraryFixture.schematic(), kind: .schematic)
        let library = archive.original, itemID = library.order[0], item = library.items[itemID]!, sheet = item.schematic!
        let pin = sheet.drawingOrder[1], parameter = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.parent == pin })
        let edits = try LibraryInteraction.arrange([.node(pin), .node(parameter)], item: itemID, in: item, mode: .grid, grid: 1_000_000)
        var result = library
        for edit in edits { result = try edit.apply(to: result) }
        let moved = result.items[itemID]!.schematic!
        let delta = try LibraryInteraction.offset(from: sheet.nodes[pin]!.location, to: moved.nodes[pin]!.location)
        #expect(delta != .init() && moved.nodes[pin]!.location.x % 1_000_000 == 0)
        var expected = sheet.nodes[parameter]!; try expected.transform(.move(dx: delta.x, dy: delta.y))
        #expect(moved.nodes[parameter] == expected)
        let first = CanvasMeasurement.anchors(item, part: 1), second = CanvasMeasurement.anchors(item, part: 2)
        let hotspot = try #require(SchematicPin(pin, sheet.nodes[pin]!)?.hotspot)
        let point = ScenePoint(x: Double(hotspot.x), y: Double(hotspot.y))
        #expect(first.contains(point) && !second.contains(point))
        var board = Board()
        _ = board.tracks.append(.init(header: .init(layer: .init(0x0100_0001)), startX: 100, startY: 200, endX: 300, endY: 400, width: 10))
        #expect(CanvasMeasurement.anchors(board) == [.init(x: 100, y: 200), .init(x: 300, y: 400)])
    }
    @Test func measurementsSnapAndRemainReadOnlyAcrossUnitsAndRestart() throws {
        var board = Board()
        let shape = PadShape(shape: 2, sizeX: 600_000, sizeY: 600_000)
        var pad = Pad(header: .init(layer: .init(0x0100_0001)), designator: "1", x: 0, y: 0, top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: false, stackMode: 0)
        _ = board.pads.append(pad); pad.x = 3_000_000; pad.y = 4_000_000; _ = board.pads.append(pad)
        let anchors = CanvasMeasurement.anchors(board)
        var measure = CanvasMeasurement(); measure.begin()
        measure.click(.init(x: 1, y: -1), anchors: anchors, ticksPerPoint: 1)
        measure.hover(.init(x: 2_999_999, y: 4_000_001), anchors: anchors, ticksPerPoint: 1)
        measure.click(.init(x: 3_000_001, y: 4_000_001), anchors: anchors, ticksPerPoint: 1)
        #expect(measure.complete && measure.distance == 5_000_000 && measure.dx == 3_000_000 && measure.dy == 4_000_000)
        #expect(measure.text(.mil, locale: Locale(identifier: "en_US_POSIX")) == "Distance 500 mil   dX 300 mil   dY 400 mil")
        #expect(measure.text(.mm, locale: Locale(identifier: "en_US_POSIX")) == "Distance 12.7 mm   dX 7.62 mm   dY 10.16 mm")
        measure.click(.init(x: 10, y: 20), anchors: anchors, ticksPerPoint: 1)
        #expect(!measure.complete && measure.start == .init(x: 10, y: 20) && measure.end == nil)
        measure.cancel(); #expect(measure == .init())
        pad.x += 1; #expect(board.pads.count == 2)
    }
}
