import Foundation
import Testing
import AltiumFormats
import AltiumContainer
import SwiftiumModel
import SwiftiumDerived
import SwiftiumTestSupport
@testable import SwiftiumSession

@Test func nativeViaStacksWarnPreserveAndRefuseScalarDiameterChanges() async throws {
    let base = LibraryFixture.pcb(viaStack: true)
    let footprint = try await PcbLibrary(data: base).footprint(named: "Footprint")
    let baseID = try #require(footprint.board.vias.ids.first(where: { _ in true })), record = try #require(footprint.board.vias.source(of: baseID))
    var stream = footprint.source.streams[Int(record.stream)].bytes
    stream[record.range.lowerBound + 5 + 74] = 2
    let bytes = try CompoundFile(data: base).rebuilt(changing: ["Footprint/Data": stream])
    let archive = try await EditableLibraryArchive(data: bytes, kind: .pcb), model = archive.original, itemID = model.order[0]
    let item = try #require(model.items[itemID]), board = try #require(item.board), id = try #require(board.vias.ids.first(where: { _ in true }))
    let via = try #require(board.vias[id])
    #expect(via.nativeStackMode == 2 && item.issue == nil)
    #expect(item.problems.contains { $0.contains("Footprint/Data bytes") && $0.contains("uniform diameter") })
    #expect(try archive.preservingData(model) == bytes)
    let input = archive.input3D(itemID, board: board, parameters: .init(), item: item)
    #expect(input.parameters.issues.contains { $0.contains("Footprint/Data bytes") && $0.contains("uniform diameter") })
    #expect(PCB3DScene.bare(board: board, parameters: input.parameters).issues.filter { $0.contains("uniform diameter") }.count == 1)
    let diameter = try #require(LibraryProperties.fields(.init(.via(via)), .init(unit: .mil)).first { $0.key == "Diameter" })
    #expect(!diameter.editable && diameter.reason?.contains("Per-layer") == true)
    let oldJSON = try JSONEncoder().encode(Via.altiumDefault())
    #expect(try JSONDecoder().decode(Via.self, from: oldJSON).nativeStackMode == nil)
    for metadata in [false, true] {
        var changed = via
        if metadata { changed.nativeStackMode = nil } else { changed.diameter += 10_000 }
        let edited = try LibraryEdit.replaceObject(itemID, .via(id), .via(changed)).apply(to: model)
        #expect(throws: LibraryError.self) { try archive.preservingData(edited) }
    }
    let generated = try LibraryEdit.insertObject(itemID, .via(via)).apply(to: model)
    #expect(throws: LibraryError.self) { try archive.preservingData(generated) }
    let source = try archive.selectionSource(item: itemID, in: model, objects: [.via(id)])
    let copied = try LibrarySelection(library: model, item: itemID, objects: [.via(id)], source: source)
    let pasted = try copied.placing(in: model, item: itemID, at: .init(x: via.x, y: via.y), grid: 1).reduce(model) { try $1.apply(to: $0) }
    let saved = try archive.preservingData(pasted)
    try await archive.verify(saved, against: pasted)
    let reopened = try await PcbLibrary(data: saved).footprint(named: "Footprint")
    #expect(reopened.board.vias.count == 2 && reopened.board.vias.ids.allSatisfy { reopened.board.vias[$0]?.nativeStackMode == 2 })
    for savedID in reopened.board.vias.ids {
        let savedRecord = try #require(reopened.board.vias.source(of: savedID))
        #expect(Data(reopened.source.streams[Int(savedRecord.stream)].bytes[savedRecord.range]) == Data(stream[record.range]))
    }
    let clean = try await EditableLibraryArchive.newLibrary(kind: .pcb), target = clean.original, targetID = target.order[0]
    let crossItem = try copied.placing(in: target, item: targetID, at: .init(x: via.x, y: via.y), grid: 1).reduce(target) { try $1.apply(to: $0) }
    let targetItem = try #require(crossItem.items[targetID]), targetBoard = try #require(targetItem.board)
    #expect(targetItem.problems.isEmpty)
    #expect(try LibraryScene.build(targetItem).issues.filter { $0.message.contains("uniform diameter") }.count == 1)
    let liveInput = clean.input3D(targetID, board: targetBoard, parameters: .init(), item: targetItem)
    #expect(liveInput.parameters.issues.filter { $0.contains("uniform diameter") }.count == 1)
    #expect(PCB3DScene.bare(board: targetBoard, parameters: liveInput.parameters).issues.filter { $0.contains("uniform diameter") }.count == 1)
    let crossBytes = try clean.preservingData(crossItem)
    try await clean.verify(crossBytes, against: crossItem)
    let crossSaved = try await PcbLibrary(data: crossBytes).footprint(named: targetItem.name)
    let crossID = try #require(crossSaved.board.vias.ids.first(where: { _ in true }))
    let crossSource = try #require(crossSaved.board.vias.source(of: crossID))
    #expect(Data(crossSaved.source.streams[Int(crossSource.stream)].bytes[crossSource.range]) == Data(stream[record.range]))
    var shortRecord = Data(stream[record.range].prefix(105))
    shortRecord.replaceSubrange(1..<5, with: [100, 0, 0, 0])
    var shortStream = stream; shortStream.replaceSubrange(record.range, with: shortRecord)
    let shortBytes = try CompoundFile(data: base).rebuilt(changing: ["Footprint/Data": shortStream])
    let shortArchive = try await EditableLibraryArchive(data: shortBytes, kind: .pcb), shortModel = shortArchive.original, shortItem = shortModel.order[0]
    let shortBoard = try #require(shortModel.items[shortItem]?.board), shortID = try #require(shortBoard.vias.ids.first(where: { _ in true }))
    var shortVia = try #require(shortBoard.vias[shortID])
    #expect(shortVia.nativeStackMode == 2)
    #expect(try shortArchive.preservingData(shortModel) == shortBytes)
    shortVia.diameter += 10_000
    let shortEdit = try LibraryEdit.replaceObject(shortItem, .via(shortID), .via(shortVia)).apply(to: shortModel)
    #expect(throws: LibraryError.self) { try shortArchive.preservingData(shortEdit) }
    let pcbBytes = Data(TestCFB([("Board6/Data", [1, 0, 0, 0, 0]), ("Vias6/Data", Array(stream[record.range]))]).bytes)
    var pcb = try await PcbDocument(data: pcbBytes)
    #expect(pcb.problems.contains { $0.path == "Vias6/Data" && $0.reason.kind == "approximation" })
    #expect(pcb.input3D.parameters.issues.contains { $0.contains("Vias6/Data bytes") && $0.contains("uniform diameter") })
    #expect(try pcb.preservingData() == pcbBytes)
    let pcbID = try #require(pcb.board.vias.ids.first(where: { _ in true }))
    for metadata in [false, true] {
        var edited = pcb, changed = try #require(pcb.board.vias[pcbID])
        if metadata { changed.nativeStackMode = nil } else { changed.diameter += 10_000 }
        try edited.board.vias.update(pcbID, to: changed)
        #expect(throws: PcbWriteError.self) { try edited.preservingData() }
    }
    var moved = try #require(pcb.board.vias[pcbID]); moved.x += 10
    try pcb.board.vias.update(pcbID, to: moved)
    let movedPCB = try await PcbDocument(data: pcb.preservingData())
    #expect(movedPCB.board.vias.ids.allSatisfy { movedPCB.board.vias[$0]?.nativeStackMode == 2 })
}

@Test func libraryClipboardCopiesAcrossItemsWithFreshHandlesAndOneUndo() async throws {
    let archive = try await EditableLibraryArchive(data: LibraryFixture.pcb(), kind: .pcb)
    let directory = Corpus.package.appendingPathComponent(".build/library-clipboard-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("Fixture.PcbLib")
    try archive.container.data.write(to: url)
    let store = DocumentStore(), owner = DocumentStore.Owner.make(), session = try await store.library(at: url, for: owner)
    let initial = await session.current, sourceID = initial.document.order[0]
    let sourceBoard = initial.document.items[sourceID]!.board!, trackID = Array(sourceBoard.tracks.ids)[0]
    let copied = try await session.selection(item: sourceID, objects: [.track(trackID)])
    let draft = try await session.newItemDraft(named: "Other")
    _ = try await session.apply([.add(draft)], base: initial.token, label: "Add item")
    let before = await session.current, targetID = before.document.order.last!
    let edits = try copied.placing(in: before.document, item: targetID, at: .init(x: 3_000_000, y: 2_000_000))
    _ = try await session.apply(edits, base: before.token, label: "Paste")
    let after = await session.current, target = after.document.items[targetID]!.board!
    let added = try #require(target.tracks.ids.first(where: { _ in true }))
    #expect(added.document != trackID.document)
    #expect(target.tracks[added]?.startX == 3_000_000 && target.tracks[added]?.startY == 2_000_000)
    #expect(after.document.items[sourceID] == initial.document.items[sourceID])
    #expect(await session.state().undoCount == 2)
    try await session.save()
    let reopened = try await PcbLibrary(contentsOf: url).footprint(named: "Other")
    #expect(reopened.board.tracks.count == 1)
    #expect(reopened.board.tracks[Array(reopened.board.tracks.ids)[0]]?.startX == 3_000_000)
    _ = try await session.undo()
    #expect(await session.current.document.hasSameContent(as: before.document))
    await store.releaseLibraryOwner(owner)
}

@Test func libraryClipboardRefusesKindsAndOverflowWithoutChangingSource() async throws {
    let archive = try await EditableLibraryArchive(data: LibraryFixture.pcb(), kind: .pcb)
    let model = archive.original, id = model.order[0], board = model.items[id]!.board!
    let copied = try LibrarySelection(library: model, item: id, objects: [.track(Array(board.tracks.ids)[0])], source: archive.selectionSource(item: id, in: model))
    let symbol = try await EditableLibraryArchive.newLibrary(kind: .schematic)
    #expect(throws: CommandError.self) { try copied.placing(in: symbol.original, item: symbol.original.order[0], at: .init()) }
    #expect(throws: CommandError.self) { try copied.placing(in: model, item: id, at: .init(x: .max, y: 0)) }
    #expect(throws: CommandError.self) { try copied.placing(in: model, item: id, at: .init(), grid: .nan) }
    #expect(model.hasSameContent(as: archive.original))
}

@Test func libraryClipboardRetainsSymbolOwnersFontsAndFreshIdentity() async throws {
    let archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
    var model = archive.original
    let id = model.order[0]
    var item = model.items[id]!, sheet = item.schematic!
    var node = SchematicNode(recordKind: SchematicRecord.label.rawValue)
    node.parent = sheet.drawingOrder.first; node.location = .init(x: 1_000_000, y: 0)
    node.content = .text("Copied"); node.properties["UNIQUEID"] = "ABCDEFGH"
    let old = sheet.nodes.append(node); sheet.drawingOrder.append(old); item.schematic = sheet
    try model.items.update(id, to: item)
    let copied = try LibrarySelection(library: model, item: id, objects: [.node(old)])
    let result = try copied.placing(in: model, item: id, at: .init(x: 2_000_000, y: 0)).reduce(model) { try $1.apply(to: $0) }
    let pasted = result.items[id]!.schematic!, new = pasted.drawingOrder.first { $0 != old && pasted.nodes[$0]?.record == .label }!
    #expect(new != old && pasted.nodes[new]?.parent == pasted.drawingOrder.first)
    #expect(pasted.nodes[new]?.location.x == 2_000_000)
    #expect(pasted.nodes[new]?.properties["UNIQUEID"] != "ABCDEFGH")
}

@Test func libraryClipboardPreservesImportedTrackTemplateBytes() async throws {
    let archive = try await EditableLibraryArchive(data: LibraryFixture.pcb(), kind: .pcb)
    let model = archive.original, id = model.order[0], source = model.items[id]!.board!, old = Array(source.tracks.ids)[0]
    let enriched = try archive.selectionSource(item: id, in: model)
    let snapshot = try LibrarySelection(library: model, item: id, objects: [.track(old)], source: enriched)
    let result = try snapshot.placing(in: model, item: id, at: .init(x: 4_000_000, y: 2_000_000)).reduce(model) { try $1.apply(to: $0) }
    let bytes = try archive.preservingData(result)
    try await archive.verify(bytes, against: result)
    let saved = try await PcbLibrary(data: bytes).footprint(named: model.items[id]!.name)
    let new = try #require(saved.board.tracks.ids.first { $0.slot != 0 })
    let reference = try #require(enriched.copiedPrimitives[.track(old)]).bytes
    let record = try #require(saved.board.tracks.source(of: new))
    let actual = Data(saved.source.streams[Int(record.stream)].bytes[record.range])
    #expect(actual.count == reference.count)
    #expect(actual.prefix(18) == reference.prefix(18))
    #expect(actual.dropFirst(38) == reference.dropFirst(38))
    #expect(saved.board.tracks[new]?.startX == 4_000_000)
}

@Test func libraryClipboardRefusesUnmappedCustomGeometryBeforeInsertion() async throws {
    let archive = try await EditableLibraryArchive(data: LibraryFixture.pcb(), kind: .pcb)
    let model = archive.original, id = model.order[0], board = model.items[id]!.board!, track = Array(board.tracks.ids)[0]
    var item = try archive.selectionSource(item: id, in: model)
    item.copiedPrimitives[.track(track)]?.auxiliary["CustomMaskShapes"] = Data()
    let copied = try LibrarySelection(library: model, item: id, objects: [.track(track)], source: item)
    #expect(throws: CommandError.self) { try copied.placing(in: model, item: id, at: .init(x: 5_000_000, y: 5_000_000)) }
    #expect(model.hasSameContent(as: archive.original))
}

@Test func libraryClipboardCopiesSymbolLineWithoutTouchingOpaquePinSideData() async throws {
    let archive = try await EditableLibraryArchive(data: LibraryFixture.schematic(), kind: .schematic)
    let model = archive.original, id = model.order[0], sheet = model.items[id]!.schematic!
    let line = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .line })
    let object = LibraryObjectID.node(line)
    let source = try archive.selectionSource(item: id, in: model, objects: [object])
    let copied = try LibrarySelection(library: model, item: id, objects: [object], source: source)
    let result = try copied.placing(in: model, item: id, at: .init(x: 3_000_000, y: 0)).reduce(model) { try $1.apply(to: $0) }
    let bytes = try archive.preservingData(result)
    try await archive.verify(bytes, against: result)
    let saved = try SchematicLibrary(data: bytes).symbol(named: "Symbol", preservingRoot: true)
    let added = try #require(saved.schematic.drawingOrder.last { saved.schematic.nodes[$0]?.record == .line }), node = try #require(saved.schematic.nodes[added])
    #expect(node.record == .line && node.properties["UNKNOWN_LINE"] == "keep")
    let original = try CompoundFile(data: LibraryFixture.schematic()), output = try CompoundFile(data: bytes)
    for path in ["Symbol/PinWideText", "Symbol/PinPackageLength", "Symbol/PinFrac", "Symbol/PinTextData"] {
        let before = try #require(original.stream(path)), after = try #require(output.stream(path))
        #expect(Data(original.bytes(of: before)) == Data(output.bytes(of: after)))
    }
}

@Test func libraryClipboardCopiesNativePadStackWithIndependentDestinationStack() async throws {
    let archive = try await EditableLibraryArchive(data: LibraryFixture.pcb(stackPads: true), kind: .pcb)
    let model = archive.original, id = model.order[0], board = model.items[id]!.board!, pad = Array(board.pads.ids)[0]
    let source = try archive.selectionSource(item: id, in: model, objects: [.pad(pad)])
    let copied = try LibrarySelection(library: model, item: id, objects: [.pad(pad)], source: source)
    let result = try copied.placing(in: model, item: id, at: .init(x: 3_000_000, y: 0)).reduce(model) { try $1.apply(to: $0) }
    let target = result.items[id]!.board!, new = try #require(target.pads.ids.first { !board.pads.contains($0) })
    let oldStack = try #require(board.pads[pad]?.stack), newStack = try #require(target.pads[new]?.stack)
    #expect(newStack != oldStack)
    #expect(board.padStacks[Int(oldStack)] == target.padStacks[Int(newStack)])
    let bytes = try archive.preservingData(result)
    try await archive.verify(bytes, against: result)
    let saved = try await PcbLibrary(data: bytes).footprint(named: "Footprint")
    #expect(saved.board.pads.count == 3)
    #expect(saved.board.pads[Array(saved.board.pads.ids).last!]?.x == 3_000_000)
}

@Test func libraryClipboardBinaryPinKeepsSyntheticFontAndMapsCustomFontsAcrossLibraries() async throws {
    let url = Corpus.root.appending(path: "einsy-rambo/design/libraries/murata-filter.SCHLIB")
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Native binary pin library unavailable") }
    let original = try Data(contentsOf: url)
    let archive = try await EditableLibraryArchive(data: original, kind: .schematic)
    let sourceID = try #require(archive.original.order.first { id in
        archive.original.items[id]?.schematic?.drawingOrder.contains { archive.original.items[id]?.schematic?.nodes[$0]?.record == .pin } == true
    })
    let sourceSheet = try #require(archive.original.items[sourceID]?.schematic)
    let pin = try #require(sourceSheet.drawingOrder.first { sourceSheet.nodes[$0]?.record == .pin })
    var source = try archive.selectionSource(item: sourceID, in: archive.original, objects: [.node(pin)])
    let raw = try #require(source.copiedPrimitives[.node(pin)]?.bytes)
    #expect(raw[3] == 1)
    var sheet = try #require(source.schematic), node = try #require(sheet.nodes[pin])
    let sourceFont = SchematicFont(name: "Courier New", size: 13)
    source.fonts = [sourceFont]
    for name in ["NAME", "DESIGNATOR"] {
        node.properties["PIN\(name)_POSITIONCONGLOMERATE"] = "16"
        node.properties["\(name)_CUSTOMFONTID"] = "1"
        node.properties["\(name)_CUSTOMCOLOR"] = "255"
    }
    try sheet.nodes.update(pin, to: node); source.schematic = sheet
    let copied = try LibrarySelection(library: archive.original, item: sourceID, objects: [.node(pin)], source: source)
    for face in ["Times New Roman", "Arial"] {
        let targetArchive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
        var target = targetArchive.original
        let id = target.order[0]
        var item = target.items[id]!
        item.fonts = [SchematicFont(name: face)]
        try target.items.update(id, to: item)
        let result = try copied.placing(in: target, item: id, at: node.location, grid: 1,
                                        part: node.part, displayMode: node.displayMode).reduce(target) { try $1.apply(to: $0) }
        let pastedSheet = try #require(result.items[id]?.schematic), added = try #require(pastedSheet.drawingOrder.last { pastedSheet.nodes[$0]?.record == .pin })
        #expect(pastedSheet.nodes[added]?.font == node.font)
        #expect(pastedSheet.nodes[added]?.properties["NAME_CUSTOMFONTID"] == "2")
        #expect(pastedSheet.nodes[added]?.properties["DESIGNATOR_CUSTOMFONTID"] == "2")
        let bytes = try targetArchive.preservingData(result)
        try await targetArchive.verify(bytes, against: result)
        let reopened = try SchematicLibrary(data: bytes).symbol(named: item.name, preservingRoot: true)
        let savedID = try #require(reopened.schematic.drawingOrder.last { reopened.schematic.nodes[$0]?.record == .pin }), saved = try #require(reopened.schematic.nodes[savedID])
        #expect(saved.record == .pin && saved.font == node.font)
        for key in ["NAME_CUSTOMFONTID", "DESIGNATOR_CUSTOMFONTID"] {
            let font = try #require(saved.properties[key].flatMap(Int.init))
            #expect(reopened.fonts[font - 1] == sourceFont)
        }
        let record = try #require(reopened.schematic.nodes.source(of: savedID))
        #expect(Data(reopened.streams[Int(record.stream)].data[record.range]) == raw)
    }
    #expect(try Data(contentsOf: url) == original)
}

@Test func libraryClipboardGeneratedBinaryPinKeepsSyntheticFont() async throws {
    let source = try await EditableLibraryArchive.newLibrary(kind: .schematic), destination = try await EditableLibraryArchive.newLibrary(kind: .schematic)
    var model = source.original
    let sourceID = model.order[0], targetID = destination.original.order[0]
    var item = model.items[sourceID]!
    item.fonts = [.init(name: "Arial")]
    try model.items.update(sourceID, to: item)
    var pin = SchematicNode.altiumDefault(.pin); pin.part = 1
    model = try LibraryEdit.insertObject(sourceID, .node(pin)).apply(to: model)
    let sheet = try #require(model.items[sourceID]?.schematic), pinID = try #require(sheet.drawingOrder.last { sheet.nodes[$0]?.record == .pin })
    let copied = try LibrarySelection(library: model, item: sourceID, objects: [.node(pinID)])
    let pasted = try copied.placing(in: destination.original, item: targetID, at: .init()).reduce(destination.original) { try $1.apply(to: $0) }
    let data = try destination.preservingData(pasted)
    try await destination.verify(data, against: pasted)
    let reopened = try SchematicLibrary(data: data).symbol(named: pasted.items[targetID]!.name, preservingRoot: true)
    #expect(reopened.schematic.all(SchematicPin.init).count == 1)
    #expect(reopened.schematic.drawingOrder.compactMap { reopened.schematic.nodes[$0] }.last { $0.record == .pin }?.font == 1)
}
