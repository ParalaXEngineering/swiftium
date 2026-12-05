import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumSession

@Suite struct InteractionTests {
    private let context = LibraryPropertyContext(unit: .mil, locale: Locale(identifier: "en_US_POSIX"))
    private func folder() throws -> URL {
        let folder = Corpus.package.appending(path: ".build/i2-session/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    @Test func handlesReshapeVerticesCornersRadiiAndRejectInvalidHandles() throws {
        var line = SchematicNode.altiumDefault(.line)
        line.location = .init(); line.content = .path([.init(), .init(x: 1_000_000)], closed: false)
        #expect(LibraryHandles.points(.node(line)) == [.init(x: 0, y: 0), .init(x: 1_000_000, y: 0)])
        let moved = try #require(LibraryHandles.moved(.node(line), handle: 0, to: .init(y: 1_000_000)))
        guard case let .node(node) = moved else { Issue.record("Expected node"); return }
        #expect(node.location == .init(y: 1_000_000))
        #expect(LibraryHandles.points(moved)[0] == .init(x: 0, y: 1_000_000))
        #expect(LibraryHandles.moved(.node(line), handle: -1, to: .init()) == nil)
        #expect(LibraryInteraction.handle([99], of: .node(line), to: .init()) == nil)
        var box = SchematicNode.altiumDefault(.roundRectangle)
        box.location = .init(); box.content = .rectangle(.init(x: 2_000_000, y: 2_000_000))
        box[coordinate: "CORNERXRADIUS"] = 0; box[coordinate: "CORNERYRADIUS"] = 0
        let hit = try #require(LibraryHandles.hit(.node(box), at: .init(x: 0, y: 2_000_000), reach: 1, stacking: 1))
        #expect(hit.stacked == [3, 4, 5])
        #expect(LibraryInteraction.handle(hit.stacked, of: .node(box), to: .init(x: 1_000_000, y: 2_000_000)) == 4)
        #expect(LibraryHandles.hit(.node(box), at: .init(x: 9_000_000, y: 0), reach: 1) == nil)
        let rounded = try #require(LibraryHandles.moved(.node(box), handle: 4, to: .init(x: 9_000_000)))
        #expect(LibraryHandles.points(rounded)[4].x == 1_000_000)
        var ellipse = SchematicNode.altiumDefault(.ellipse)
        ellipse.location = .init(); ellipse.content = .ellipse(radiusX: 1_000_000, radiusY: 0)
        #expect(LibraryHandles.points(.node(ellipse)).count == 2)
        #expect(LibraryHandles.moved(.node(ellipse), handle: 0, to: .init()) == nil)
        #expect(LibraryHandles.points(.node(.altiumDefault(.pin))).isEmpty)
    }
    @Test func sheetSelectionReturnsPathVerticesAndOwnerBoxes() throws {
        let sheet = try SchematicDocument(data: schematicFixture([
            "|RECORD=31", "|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=0|X2=100|Y2=0",
            "|RECORD=14|LOCATION.X=200|LOCATION.Y=0|CORNER.X=300|CORNER.Y=100"
        ])).schematic
        let wire = sheet.drawingOrder[1], box = sheet.drawingOrder[2]
        let scene = SchematicSceneBuilder.build(sheet)
        let selected = SheetInteraction.selection([wire, box], in: sheet, scene: scene, editing: true)
        #expect(!selected.shapes.isEmpty && selected.boxes.count == 1 && selected.handles?.count == 2)
        let corners = SheetInteraction.selection([box], in: sheet, scene: scene, editing: true)
        #expect(corners.handles?.count == 4)
        #expect(SheetInteraction.selection([box], in: sheet, scene: scene, editing: false).handles == nil)
    }
    @Test(arguments: [(15, 16, SchematicRecord.sheetSymbol), (215, 216, .harnessConnector)])
    func shrinkingABoxPullsItsEntriesInside(box: Int, entry: Int, record: SchematicRecord) throws {
        // A 1000 mil box at (1000, 5000) mil; left, right, top and bottom entries 800, 300, 900 and 200 mil along their sides.
        let entries = [(0, 8), (1, 3), (2, 9), (3, 2)].map { "|RECORD=\(entry)|OWNERINDEX=1|SIDE=\($0.0)|DISTANCEFROMTOP=\($0.1)|NAME=E\($0.0)" }
        let document = try SchematicDocument(data: schematicFixture(["|RECORD=31", "|RECORD=\(box)|LOCATION.X=100|LOCATION.Y=500|XSIZE=100|YSIZE=100"] + entries))
        let sheet = document.schematic, id = sheet.drawingOrder[1], node = sheet.nodes[id]!
        // The bottom-right handle to 500 mil in from the top left: the box is now 500 by 500 mil.
        let edits = try SheetInteraction.drag([id], from: .init(), to: .init(x: 15_000_000, y: 45_000_000), detached: true, handle: (1, node), in: sheet)
        var after = sheet
        for edit in edits { after = try edit.apply(to: after) }
        func distances(_ s: Schematic) -> [Int64] {
            let id = s.drawingOrder[1], objects = SchematicObjects(s)
            return (record == .sheetSymbol ? objects.sheetSymbol(id)?.entries : objects.harnessConnector(id)?.entries)?.map(\.distance) ?? []
        }
        #expect(distances(sheet) == [8, 3, 9, 2].map { $0 * 1_000_000 })
        #expect(distances(after) == [5, 3, 5, 2].map { $0 * 1_000_000 })
        #expect(edits.count == 3) // the box and the two entries beyond it
        // Growing moves nothing.
        let grown = try SheetInteraction.drag([id], from: .init(), to: .init(x: 30_000_000, y: 30_000_000), detached: true, handle: (1, node), in: sheet)
        #expect(grown.count == 1)
        // The preserving writer keeps untouched records and the reader sees the clamped fields.
        let reopened = try SchematicDocument(data: document.preservingData(after))
        #expect(distances(reopened.schematic) == [5, 3, 5, 2].map { $0 * 1_000_000 })
        #expect(reopened.schematic.nodes[reopened.schematic.drawingOrder[3]]?.properties == sheet.nodes[sheet.drawingOrder[3]]?.properties)
    }
    @Test func dragCommandsKeepConnectedAndDetachedVertexSemantics() throws {
        let sheet = try SchematicDocument(data: schematicFixture([
            "|RECORD=31", "|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=0|X2=100|Y2=0"
        ])).schematic
        let id = sheet.drawingOrder[1], node = sheet.nodes[id]!, end = SchematicPoint(y: 1_000_000)
        let connected = try SheetInteraction.drag([id], from: .init(), to: end, detached: false, handle: (0, node))
        guard case let .dragVertex(vertexID, vertex, dx, dy) = connected.first else { Issue.record("Expected connected vertex drag"); return }
        #expect(vertexID == id && vertex == 0 && dx == 0 && dy == 1_000_000)
        let detached = try SheetInteraction.drag([id], from: .init(), to: end, detached: true, handle: (0, node))
        guard case let .replace(replaced, value, _) = detached.first else { Issue.record("Expected detached reshape"); return }
        #expect(replaced == id && LibraryHandles.points(.node(value))[0].y == 1_000_000)
        guard case .drag = try SheetInteraction.drag([id], from: .init(), to: end, detached: false).first else { Issue.record("Expected drag"); return }
        guard case .move = try SheetInteraction.drag([id], from: .init(), to: end, detached: true).first else { Issue.record("Expected move"); return }
        #expect(try SheetInteraction.drag([id], from: end, to: end, detached: false).isEmpty)
        #expect(throws: CommandError.self) { try SheetInteraction.drag([id], from: .init(x: .min), to: .init(x: .max), detached: false) }
        #expect(throws: CommandError.self) { try SheetInteraction.drag([id], from: .init(), to: end, detached: false, handle: (99, node)) }
        let prepared = try SheetDrag(sheet, [id], vertex: 0)
        guard case .preparedDrag = SheetInteraction.prepared(connected, drag: prepared).first else { Issue.record("Expected prepared drag"); return }
    }
    @Test func libraryDragIsOneTransactionAndUndoRestoresBytes() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Library.PcbLib"), bytes = LibraryFixture.pcb()
        try bytes.write(to: file)
        let store = DocumentStore(), owner = DocumentStore.Owner.make(), editor = try await store.library(at: file, for: owner)
        let current = await editor.current, itemID = current.document.order[0], item = current.document.items[itemID]!
        let track = try #require(item.board?.tracks.ids.first(where: { _ in true })), id = LibraryObjectID.track(track)
        let value = try #require(LibraryInteraction.primitive(id, in: item))
        let propertyContext = LibraryProperties.context(.mil, fonts: item.fonts, board: item.board)
        #expect(propertyContext.padLayers == item.board?.layerChoices(pad: true))
        #expect(propertyContext.layerName(.init(0x0100_0001)) == "Top Layer")
        #expect(Board.standardLayerName(.init(0x0102_0001)) == "Mechanical 1")
        let geometry = LibraryInteraction.selection([id], in: item, objects: try LibraryScene.build(item).objects, editing: true)
        #expect(geometry.shapes.count == 1 && geometry.handles.count == 2)
        #expect(LibraryInteraction.selection([id], in: item, objects: geometry.shapes, editing: false).handles.isEmpty)
        let row = item.board!.tracks[track]!
        let engine = TrackDrag([.init(.init(x: row.startX, y: row.startY), .init(x: row.endX, y: row.endY), layer: row.header.layer.rawValue)], anchors: [])
        let result = engine.drag(.segment(0), by: .init(y: 1_000_000), grid: 1)
        let trackEdits = try LibraryInteraction.tracks(result, item: itemID, board: item.board!, tracks: [track])
        #expect(!trackEdits.isEmpty)
        var invalid = result; invalid.removed = [99]
        #expect(throws: CommandError.self) { try LibraryInteraction.tracks(invalid, item: itemID, board: item.board!, tracks: [track]) }
        var dragged = current.document
        for edit in trackEdits { dragged = try edit.apply(to: dragged) }
        #expect(dragged.items[itemID]?.board?.tracks[track]?.startY == row.startY + 1_000_000)
        let edits = try LibraryInteraction.drag(itemID, objects: [id], from: .init(), to: .init(x: 1_000_000), handle: (0, value))
        _ = try await editor.apply(edits, base: current.token)
        #expect(await editor.state().undoCount == 1)
        #expect(await editor.current.document.items[itemID]?.board?.tracks[track]?.startX == 1_000_000)
        _ = try await editor.undo()
        let output = folder.appending(path: "Undo.PcbLib"); try await editor.save(to: output)
        #expect(try Data(contentsOf: output) == bytes)
        await store.releaseLibraryOwner(owner)
    }
    @Test func setPropertiesReportCommonMixedAndUnavailableKeys() throws {
        var a = SchematicNode.altiumDefault(.line)
        a.location = .init(); a.content = .path([.init(), .init(x: 1_000_000)], closed: false)
        var b = a; b.color = 0xFF
        let rows = LibraryProperties.fields([.init(.node(a)), .init(.node(b))], context)
        let color = try #require(rows.first { $0.key == "Color" })
        #expect(color.mixed && color.value == "mixed" && color.editable)
        let vertices = try #require(rows.first { $0.key == "Vertices" })
        #expect(!vertices.mixed && vertices.editable)
        let different = LibraryProperties.fields([.init(.node(a)), .init(.node(.altiumDefault(.label)))], context)
        #expect(different.first { $0.key == "Vertices" }?.editable == false)
        #expect(different.first { $0.key == "Vertices" }?.mixed == true)
        #expect(different.first { $0.key == "Length" }?.editable == false)
        #expect(LibraryProperties.fields([], context).isEmpty)
        let fixed = LibraryProperties.fields(.init(.node(a)), context, fixed: ["Vertices"])
        #expect(fixed.first { $0.key == "Vertices" }?.editable == false)
        let restricted = LibraryProperties.common([LibraryProperties.fields(.init(.node(a)), context), fixed])
        #expect(restricted.first { $0.key == "Vertices" }?.editable == false)
        #expect(restricted.first { $0.key == "Vertices" }?.mixed == false)
        let header = PrimitiveHeader(layer: .init(0x0100_0001))
        let first = Track(header: header, startX: 0, startY: 0, endX: 1_000_000, endY: 0, width: 100_000)
        var second = first; second.width += 1
        let precise = LibraryProperties.fields([.init(.track(first)), .init(.track(second))], context)
        #expect(precise.first { $0.key == "Width" }?.mixed == true)
        var text = SchematicNode.altiumDefault(.label); text.content = .text("mixed")
        #expect(LibraryProperties.fields([.init(.node(text)), .init(.node(text))], context).first { $0.key == "Text" }?.mixed == false)
    }
    @Test func numericPropertyDifferencesBelowDisplayPrecisionAreMixed() async throws {
        func check(_ a: LibraryObject, _ b: LibraryObject, key: String) throws {
            let first = try #require(LibraryProperties.fields(a, context).first { $0.key == key })
            let second = try #require(LibraryProperties.fields(b, context).first { $0.key == key })
            #expect(first.value == second.value)
            let rows = LibraryProperties.fields([a, b], context)
            #expect(rows.first { $0.key == key }?.mixed == true)
            #expect(LibraryProperties.fields([a, a], context).first { $0.key == key }?.mixed == false)
        }
        let header = PrimitiveHeader(layer: .init(0x0100_0001))
        let track = Track(header: header, startX: 0, startY: 0, endX: 1_000_000, endY: 0, width: 100_000)
        var longer = track; longer.endX += 1
        try check(.init(.track(track)), .init(.track(longer)), key: "Length")
        var path = SchematicNode.altiumDefault(.line)
        path.content = .path([.init(), .init(x: 1_000_000)], closed: false)
        var longerPath = path; longerPath.content = .path([.init(), .init(x: 1_000_001)], closed: false)
        try check(.init(.node(path)), .init(.node(longerPath)), key: "Length")
        let fill = Fill(header: header, x1: 0, y1: 0, x2: 1_000_000, y2: 1_000_000, rotation: 0)
        var larger = fill; larger.x2 += 1; larger.y2 += 1
        try check(.init(.fill(fill)), .init(.fill(larger)), key: "Width")
        try check(.init(.fill(fill)), .init(.fill(larger)), key: "Height")
        var pin = SchematicNode.altiumDefault(.pin)
        pin.properties["PINPROPAGATIONDELAY"] = "1.0000000E-009"
        var delayed = pin; delayed.properties["PINPROPAGATIONDELAY"] = "1.0000001E-009"
        try check(.init(.node(pin)), .init(.node(delayed)), key: "Propagation delay")
        delayed.properties["PINPROPAGATIONDELAY"] = "0.000000001"
        #expect(LibraryProperties.fields([.init(.node(pin)), .init(.node(delayed))], context).first { $0.key == "Propagation delay" }?.mixed == false)
        var component = SchematicNode.altiumDefault(.component)
        component.location = .init(x: 1_000_000, y: 1_000_000)
        var moved = component; moved.location.x += 1; moved.location.y += 1
        try check(.init(.node(component)), .init(.node(moved)), key: "X")
        try check(.init(.node(component)), .init(.node(moved)), key: "Y")
        let board = try await PcbLibrary(data: LibraryFixture.pcb(stackPads: true)).footprint(named: "Footprint").board
        var pad = try #require(board.pads.ids.first(where: { _ in true }).flatMap { board.pads[$0] })
        var stack = board.padStacks[Int(pad.stack!)]
        pad.stackMode = 2
        var largerPad = pad; largerPad.top.sizeX += 1; largerPad.bottom.sizeX += 1
        let before = LibraryObject(.pad(pad), stack: stack)
        stack.innerSizeX = stack.innerSizeX.map { $0 + 1 }
        let after = LibraryObject(.pad(largerPad), stack: stack)
        for key in ["Top layer", "Mid 1–29", "Bottom layer"] { try check(before, after, key: key) }
        var firstContext = context, secondContext = context
        firstContext.masks = Board().withMaskDefaults(solder: 40_000, paste: 0)
        secondContext.masks = Board().withMaskDefaults(solder: 40_001, paste: 0)
        pad.mask = nil
        let firstRows = LibraryProperties.fields(.init(.pad(pad)), firstContext), secondRows = LibraryProperties.fields(.init(.pad(pad)), secondContext)
        #expect(firstRows.first { $0.key == "Solder expansion" }?.value == secondRows.first { $0.key == "Solder expansion" }?.value)
        #expect(LibraryProperties.common([firstRows, secondRows]).first { $0.key == "Solder expansion" }?.mixed == true)
    }
    @Test(arguments: ["innerX", "innerY", "slot", "entryX", "entryY", "layerRadius", "entryRadius", "holeShape", "innerShape", "alternativeShape", "entryShape"])
    func rawPadStackRefusalsLeaveVersionHistoryAndFileUnchanged(field: String) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Library.PcbLib"), original = LibraryFixture.pcb(stackPads: true)
        try original.write(to: file)
        let store = DocumentStore(), owner = DocumentStore.Owner.make(), editor = try await store.library(at: file, for: owner)
        let before = await editor.current, item = before.document.order[0], board = try #require(before.document.items[item]?.board)
        let pad = try #require(board.pads.ids.first { _ in true }), row = board.pads[pad]!
        var stack = board.padStacks[Int(row.stack!)]
        switch field {
        case "innerX": stack.innerSizeX[0] = -1
        case "innerY": stack.innerSizeY[0] = -1
        case "slot": stack.slotLength = -1
        case "entryX": stack.entries[0].sizeX = -1
        case "entryY": stack.entries[0].sizeY = -1
        case "holeShape": stack.holeShape = 255
        case "innerShape": stack.innerShape[0] = 255
        case "alternativeShape": stack.alternativeShape[0] = 255
        case "entryShape": stack.entries[0].shape = 255
        case "layerRadius": stack.cornerRadius[0] = 101
        default: stack.entries[0].cornerRadius = 101
        }
        await #expect(throws: CommandError.self) { try await editor.apply([.replacePadStack(item, pad, stack)], base: before.token) }
        #expect(await editor.current.token == before.token)
        let state = await editor.state()
        #expect(state.undoCount == 0 && !state.dirty)
        try await editor.save()
        #expect(try Data(contentsOf: file) == original)
        #expect(try await PcbLibrary(contentsOf: file).footprint(named: "Footprint").board.pads.count == 2)
        await store.releaseLibraryOwner(owner)
    }
    @Test(.blocksAThread) func annotationRevokedDuringPreparationCannotPublishUnderANewController() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "P.PrjPcb"), file = folder.appending(path: "A.SchDoc")
        let original = schematicFixture(["|RECORD=31", "|RECORD=1|LIBREFERENCE=R|PARTCOUNT=2|CURRENTPARTID=1", "|RECORD=34|OWNERINDEX=1|TEXT=R?"])
        try original.write(to: file)
        let empty = try await ProjectFile.create(at: url)
        _ = try await ProjectFile.add(file, to: url, document: empty)
        let project = try await ProjectSession.open(url, store: DocumentStore()), editor = try await project.sheetEditor(at: file.path)
        let before = await editor.current, lease = try await project.acquireControl(client: "old annotation"), gate = Gate()
        let annotation = Task {
            try await project.annotate(as: lease, preparing: {
                gate.started.signal()
                await withCheckedContinuation { done in DispatchQueue.global().async { gate.open.wait(); done.resume() } }
            })
        }
        await gate.waitUntilPaused()
        await project.revokeControl()
        let next = try await project.acquireControl(client: "new annotation")
        gate.open.signal()
        await #expect(throws: CommandError.controlRevoked) { try await annotation.value }
        #expect(await editor.current.token == before.token)
        let state = await editor.state()
        #expect(state.undoCount == 0 && !state.dirty)
        #expect(try Data(contentsOf: file) == original)
        #expect(try await project.annotate(as: next).count == 1)
        try await project.releaseControl(next)
        await project.close()
    }
    @Test(.blocksAThread) func projectLeaseRevokedDuringFinalSheetValidationCannotPublish() async throws {
        let gate = Gate()
        let project = DocumentSession(false), lease = try await project.acquireControl(client: "annotation")
        let sheet = DocumentSession(Counter(), validate: { _, _ in gate.started.signal(); gate.open.wait() })
        let before = await sheet.current.token
        let publishing = Task { try await sheet.apply(Transaction("Annotate", base: before, commands: [Add(amount: 1)]), controlledBy: lease) }
        await gate.waitUntilPaused()
        await project.revokeControl()
        let next = try await project.acquireControl(client: "membership")
        gate.open.signal()
        await #expect(throws: CommandError.controlRevoked) { try await publishing.value }
        #expect(await sheet.current.token == before)
        #expect(await sheet.undoHistory.isEmpty)
        try await project.releaseControl(next)
    }
    @Test func projectLeaseRevocationDuringStagingLeavesTheFileIntact() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "P.PrjPcb"), initial = try await ProjectFile.create(at: url)
        let lease = try await ProjectFile.acquireControl(at: url, client: "membership")
        let next = try initial.addingDocument(path: "Sheet.SchDoc")
        await #expect(throws: CommandError.controlRevoked) {
            try await ProjectFile.write(next, to: url, expected: initial.originalData, as: lease) { await ProjectFile.revokeControl(at: url) }
        }
        #expect(try Data(contentsOf: url) == initial.originalData)
        // A failed automatic operation must release its temporary controller.
        await #expect(throws: (any Error).self) { try await ProjectFile.add(folder.appending(path: "Missing.SchDoc"), to: url, document: initial) }
        let again = try await ProjectFile.acquireControl(at: url, client: "after failure")
        try await ProjectFile.releaseControl(again, at: url)
    }
    @Test(.blocksAThread, arguments: [false, true]) func membershipRevokedAfterFinalAuthorizationCannotReplaceTheFile(fileOnly: Bool) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "P.PrjPcb"), initial = try await ProjectFile.create(at: url)
        let lease = try await ProjectFile.acquireControl(at: url, client: "old membership"), gate = Gate()
        let next = try initial.addingDocument(path: "Old.SchDoc")
        let writing = Task {
            try await SafeWrite.$backupDirectory.withValue(folder.appending(path: "Backup")) {
                try await SafeWrite.$checkpoint.withValue({ step, target in
                    guard target == url else { return }
                    if fileOnly && step == .createTemporary { throw POSIXError(.EACCES) }
                    // Full-suite load may delay revocation; keep publication paused until this test releases it.
                    if step == .replace { gate.started.signal(); gate.open.wait() }
                }) { try await ProjectFile.write(next, to: url, expected: initial.originalData, as: lease) }
            }
        }
        await gate.waitUntilPaused()
        await ProjectFile.revokeControl(at: url)
        let controller: ControlLease
        do { controller = try await ProjectFile.acquireControl(at: url, client: "new membership") }
        catch { gate.open.signal(); _ = await writing.result; throw error }
        gate.open.signal()
        await #expect(throws: CommandError.controlRevoked) { try await writing.value }
        #expect(try Data(contentsOf: url) == initial.originalData)
        #expect(try ProjectDocument(contentsOf: url).resolveDocuments(relativeTo: folder).isEmpty)
        let valid = try initial.addingDocument(path: "New.SchDoc")
        try await ProjectFile.write(valid, to: url, expected: initial.originalData, as: controller)
        #expect(try Data(contentsOf: url) == valid.originalData)
        try await ProjectFile.releaseControl(controller, at: url)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).allSatisfy { !$0.hasPrefix(".swiftium-") })
        if fileOnly { #expect(try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "Backup").path).isEmpty) }
    }
    @Test func projectLeaseExcludesAnnotationAndMembershipAcrossStoresAndAliases() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "P.PrjPcb"), file = folder.appending(path: "A.SchDoc"), alias = folder.appending(path: "Alias.PrjPcb")
        try schematicFixture(["|RECORD=31", "|RECORD=1|LIBREFERENCE=R|PARTCOUNT=2|CURRENTPARTID=1", "|RECORD=34|OWNERINDEX=1|TEXT=R?"]).write(to: file)
        let empty = try await ProjectFile.create(at: url), document = try await ProjectFile.add(file, to: url, document: empty)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: url)
        let first = try await ProjectSession.open(url, store: DocumentStore()), second = try await ProjectSession.open(alias, store: DocumentStore())
        let lease = try await first.acquireControl(client: "first annotate")
        await #expect(throws: CommandError.controlHeld(client: "first annotate")) { try await second.annotate() }
        await #expect(throws: CommandError.controlHeld(client: "first annotate")) { try await ProjectFile.remove(section: "Document1", from: alias, document: document) }
        await #expect(throws: CommandError.controlHeld(client: "first annotate")) { try await ProjectFile.add(file, to: url, document: document) }
        #expect(try await first.annotate(as: lease).count == 1)
        try await first.releaseControl(lease)
        let membership = try await ProjectFile.acquireControl(at: alias, client: "membership")
        await #expect(throws: CommandError.controlHeld(client: "membership")) { try await first.annotate() }
        let removed = try await ProjectFile.remove(section: "Document1", from: url, document: document, as: membership)
        #expect(removed.resolveDocuments(relativeTo: folder).isEmpty)
        await ProjectFile.revokeControl(at: url)
        await #expect(throws: CommandError.controlRevoked) { try await ProjectFile.add(file, to: url, document: removed, as: membership) }
        #expect(try ProjectDocument(contentsOf: url).resolveDocuments(relativeTo: folder).isEmpty)
        await first.close(); await second.close()
    }
}
