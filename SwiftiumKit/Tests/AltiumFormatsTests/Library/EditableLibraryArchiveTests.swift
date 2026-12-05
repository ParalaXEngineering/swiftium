import Foundation
import Synchronization
import Testing
import AltiumContainer
import SwiftiumModel
import SwiftiumTestSupport
@testable import AltiumFormats

/// A three-footprint PcbLib and a two-symbol SchLib from the generated fixtures, saved once by the eager writer.
private func library(_ kind: EditableLibrary.Kind) async throws -> Data {
    let archive = try await EditableLibraryArchive(data: kind == .pcb ? LibraryFixture.pcb() : LibraryFixture.schematic(unknown: false), kind: kind)
    var model = archive.original
    for name in ["Second", "Third"] {
        model = try LibraryEdit.add(archive.newItem(named: name, in: model)).apply(to: model)
        if kind == .pcb {
            let track = Track(header: PrimitiveHeader(layer: PcbLayer(0x0100_0001)), startX: 0, startY: 0, endX: 1_000_000, endY: 0, width: 100_000)
            model = try LibraryEdit.insertObject(model.order.last!, .track(track)).apply(to: model)
        }
    }
    let bytes = try archive.preservingData(model)
    try await archive.verify(bytes, against: model)
    return bytes
}
private func streams(_ data: Data, under storage: String) throws -> [String: Data] {
    let file = try CompoundFile(data: data)
    return Dictionary(uniqueKeysWithValues: file.streams.filter { $0.path.hasPrefix(storage + "/") }.map { ($0.path, Data(file.bytes(of: $0))) })
}

@Test(arguments: [EditableLibrary.Kind.pcb, .schematic])
func aLazyOpenListsNamesParsesOnDemandAndSavesAsTheEagerOpen(kind: EditableLibrary.Kind) async throws {
    let bytes = try await library(kind)
    let eager = try await EditableLibraryArchive(data: bytes, kind: kind)
    let lazy = try await EditableLibraryArchive(data: bytes, kind: kind, loading: .names)
    let names = lazy.original.order.map { lazy.original.items[$0]!.name }
    #expect(names == eager.original.order.map { eager.original.items[$0]!.name } && names.count == 3)
    #expect(lazy.original.order.allSatisfy { lazy.original.items[$0]!.isLoaded == false && lazy.original.items[$0]!.schematic == nil && lazy.original.items[$0]!.board == nil })
    #expect(lazy.parsed.state.withLock { $0.isEmpty })
    // An untouched lazy library saves its bytes as read.
    #expect(try lazy.preservingData(lazy.original) == bytes)

    // One item parses once: a second load shares its identities.
    let first = lazy.original.order[0], second = lazy.original.order[1], third = lazy.original.order[2]
    let loaded = try await lazy.loadedItem(second), again = try await lazy.loadedItem(second)
    #expect(loaded.isLoaded && (loaded.board?.document ?? loaded.schematic?.document) == (again.board?.document ?? again.schematic?.document))
    #expect(lazy.parsed.state.withLock { Set($0.keys) } == [second])
    #expect(loaded.board?.tracks.count == eager.original.items[eager.original.order[1]]!.board?.tracks.count && loaded.schematic?.nodes.count == eager.original.items[eager.original.order[1]]!.schematic?.nodes.count)
    // A stub refuses edits (the session loads it first).
    #expect(throws: CommandError.self) { try LibraryEdit.rename(first, "Renamed").apply(to: lazy.original) }

    // Rename the first (loaded on demand), remove the third: the lazy writer saves the eager writer's bytes, and the stub left
    // (the second, loaded for display only, still a stub in the model) keeps its streams byte for byte.
    // IDs are qualified by each archive's document: the same edits by index.
    func edited(_ model: EditableLibrary) throws -> EditableLibrary {
        try LibraryEdit.remove(model.order[2]).apply(to: LibraryEdit.rename(model.order[0], "Renamed").apply(to: model))
    }
    let lazyModel = try edited(await lazy.loaded(lazy.original, items: [first, third]))
    let eagerModel = try edited(eager.original)
    #expect(lazyModel.items[second]?.isLoaded == false)
    let lazyBytes = try lazy.preservingData(lazyModel), eagerBytes = try eager.preservingData(eagerModel)
    try await lazy.verify(lazyBytes, against: lazyModel)
    #expect(lazyBytes == eagerBytes)
    let storage = lazy.original.items[second]!.storage
    #expect(try streams(lazyBytes, under: storage) == streams(bytes, under: storage))
    let reopened = try await EditableLibraryArchive(data: lazyBytes, kind: kind)
    #expect(reopened.original.order.map { reopened.original.items[$0]!.name } == ["Renamed", names[1]])
}

@Test func aLazyFootprintEditSavesOnlyThatItemAndReadsBackEqual() async throws {
    let bytes = try await library(.pcb)
    let lazy = try await EditableLibraryArchive(data: bytes, kind: .pcb, loading: .names)
    let id = lazy.original.order[1], other = lazy.original.order[2]
    var model = try await lazy.loaded(lazy.original, items: [id])
    let board = model.items[id]!.board!, track = try #require(Array(board.tracks.ids).first)
    model = try LibraryEdit.move(id, [.track(track)], dx: 500_000, dy: 0).apply(to: model)
    let saved = try lazy.preservingData(model)
    try await lazy.verify(saved, against: model, only: lazy.original.changedItems(comparedTo: model))
    let storage = lazy.original.items[other]!.storage
    #expect(try streams(saved, under: storage) == streams(bytes, under: storage))
    let footprint = try await PcbLibrary(data: saved).footprint(named: "Second").board
    #expect(footprint.tracks.ids.compactMap { footprint.tracks[$0]?.startX } == [500_000])
}

@Test func aLazySaveThatChangesASharedImageChecksTheStubsLikeTheEagerOne() async throws {
    // Two symbols embed "shared.bmp"; the third has no image.
    let base = try await EditableLibraryArchive(data: library(.schematic), kind: .schematic)
    let old = Data([66, 77, 0, 1, 2, 3, 4]), new = Data([66, 77, 9, 9, 9, 9, 9])
    let record = try libraryPropertiesBlock(["RECORD": "30", "OWNERINDEX": "0", "OWNERPARTID": "1", "FILENAME": "shared.bmp", "EMBEDIMAGE": "T", "CORNER.X": "10", "CORNER.Y": "10"])
    var changes: [String: Data?] = ["Storage": try libraryCreationProperties([("HEADER", "Icon storage"), ("Weight", "1")]) + schematicImageBlock(name: "shared.bmp", bytes: old)]
    for id in base.original.order.prefix(2) { let path = base.original.items[id]!.storage + "/Data"; changes[path] = try libraryStream(base.container, path) + record }
    let bytes = try base.container.rebuilt(changing: changes)
    let eager = try await EditableLibraryArchive(data: bytes, kind: .schematic)
    let lazy = try await EditableLibraryArchive(data: bytes, kind: .schematic, loading: .names)
    let first = lazy.original.order[0]

    // Edit the first symbol's image: `rename` keeps the shared name (new bytes), else a fresh name.
    func edited(_ model: EditableLibrary, name: String) throws -> EditableLibrary {
        var model = model, item = model.items[model.order[0]]!, sheet = item.schematic!
        let id = sheet.drawingOrder.first { sheet.nodes[$0]?.record == .image }!
        var node = sheet.nodes[id]!; node.properties["FILENAME"] = name; try sheet.nodes.update(id, to: node)
        sheet.imageAssets = [name: new]; item.schematic = sheet
        try model.items.update(model.order[0], to: item)
        return model
    }
    func saved(_ archive: EditableLibraryArchive, _ model: @autoclosure () async throws -> EditableLibrary) async -> Result<Data, any Error> {
        do {
            let model = try await archive.loadedForImages(model()), bytes = try archive.preservingData(model)
            try await archive.verify(bytes, against: model); return .success(bytes)
        } catch { return .failure(error) }
    }
    for name in ["shared.bmp", "own.bmp"] {
        let eagerResult = await saved(eager, try edited(eager.original, name: name))
        let lazyResult = await saved(lazy, try edited(await lazy.loaded(lazy.original, items: [first]), name: name))
        switch (eagerResult, lazyResult) {
        case let (.success(a), .success(b)):
            #expect(a == b)
            let reopened = try await EditableLibraryArchive(data: b, kind: .schematic)
            #expect(try await reopened.loadedItem(reopened.original.order[1]).schematic?.embeddedImages == ["shared.bmp": old])
        case (.failure, .failure): break
        default: Issue.record("lazy and eager saves disagree for \(name): \(eagerResult) / \(lazyResult)")
        }
        if name == "shared.bmp" { #expect(throws: (any Error).self) { try eagerResult.get() } }
    }
}

/// B213 (native -I 2026-11-06): Altium drops the components stored after one whose Data stream ends with a binary pin.
/// A new item (shorter name, so first in the compound-file directory) gains a pin, then, reopened, a second one: its stream still
/// ends with the implementation list Altium keeps last. Our reader reopening the file proves nothing about Altium.
@Test func addedPinsNeverEndAComponentStream() async throws {
    let pin = SchematicNode(recordKind: SchematicRecord.pin.rawValue, content: .pin(length: 100_000, conglomerate: 24, name: "P", designator: "9"))
    var archive = try await EditableLibraryArchive(data: LibraryFixture.schematic(), kind: .schematic)
    var model = try LibraryEdit.add(archive.newItem(named: "AMQPins", in: archive.original)).apply(to: archive.original)
    for pass in 1...2 {
        let id = model.order.first { model.items[$0]!.name == "AMQPins" }!
        model = try LibraryEdit.insertObject(id, .node(pin)).apply(to: model)
        let sheet = model.items[id]!.schematic!
        #expect(sheet.drawingOrder.compactMap { sheet.nodes[$0]?.record } == [.component] + Array(repeating: .pin, count: pass) + [.implementationList])
        let bytes = try archive.preservingData(model)
        try await archive.verify(bytes, against: model)
        var cursor = LibraryCursor(try libraryStream(CompoundFile(data: bytes), "AMQPins/Data")), flags: [UInt8] = [], last = Data()
        while cursor.offset < cursor.data.count { let block = try cursor.propblock(); flags.append(block.flag); last = block.payload }
        #expect(flags == [0] + Array(repeating: 1, count: pass) + [0] && String(decoding: last, as: UTF8.self) == "|RECORD=44\0")
        archive = try await EditableLibraryArchive(data: bytes, kind: .schematic); model = archive.original
    }
}

/// B213: a component written without an implementation list (Swiftium before the fix) gets one when a pin is added.
@Test func aPinAddedToAComponentWithoutAListStillEndsWithTheList() async throws {
    let pin = SchematicNode(recordKind: SchematicRecord.pin.rawValue, content: .pin(length: 100_000, conglomerate: 24, name: "P", designator: "9"))
    let archive = try await EditableLibraryArchive(data: LibraryFixture.schematic(), kind: .schematic)
    var model = try LibraryEdit.add(archive.newItem(named: "AMQPins", in: archive.original)).apply(to: archive.original)
    let id = model.order.first { model.items[$0]!.name == "AMQPins" }!
    var item = model.items[id]!, bare = Schematic()
    bare.drawingOrder = [bare.nodes.append(item.schematic!.nodes[item.schematic!.drawingOrder[0]]!)]
    item.schematic = bare; try model.items.update(id, to: item)
    model = try LibraryEdit.insertObject(id, .node(pin)).apply(to: model)
    let sheet = model.items[id]!.schematic!
    #expect(sheet.drawingOrder.compactMap { sheet.nodes[$0]?.record } == [.component, .pin, .implementationList])
    try await archive.verify(archive.preservingData(model), against: model)
}

/// B213: with a populated implementation tree (list, footprint link, map definer, parameters) a new pin goes before the list and
/// every record's OWNERINDEX still resolves to the same parent kind after the shift.
@Test func aPinAddedBesideAPopulatedImplementationTreeKeepsEveryParentLink() async throws {
    let pin = SchematicNode(recordKind: SchematicRecord.pin.rawValue, content: .pin(length: 100_000, conglomerate: 24, name: "P", designator: "9"))
    let archive = try await EditableLibraryArchive.newLibrary(kind: .schematic), id = archive.original.order[0]
    var model = try LibraryEdit.insertObject(id, .node(pin)).apply(to: archive.original)
    var item = model.items[id]!, sheet = item.schematic!
    // implementationList (already last) > implementation > mapDefinerList + implementationParameters, mapDefiner under the implementation.
    let list = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .implementationList })
    func add(_ record: SchematicRecord, _ parent: SchematicNodeID, _ properties: [String: String] = [:]) -> SchematicNodeID {
        var node = SchematicNode(recordKind: record.rawValue, content: .container, properties: properties); node.part = -1; node.parent = parent
        let new = sheet.nodes.append(node); sheet.drawingOrder.append(new); return new
    }
    let link = ["MODELTYPE": "PCBLIB", "MODELNAME": "F", "DATAFILECOUNT": "1", "MODELDATAFILEKIND0": "PCBLib", "MODELDATAFILEENTITY0": "F"]
    let impl = add(.implementation, list, link), maps = add(.mapDefinerList, impl)
    let params = add(.implementationParameters, impl); _ = add(.mapDefiner, maps, ["DESINTF": "1", "DESIMPCOUNT": "1", "DESIMP0": "A"])
    // A parameter owned by the implementation parameters (RECORD=41 under 48 in corpus files) must stay behind its parent too.
    _ = add(.parameter, params, ["NAME": "Latency", "TEXT": "1ns"])
    item.schematic = sheet; try model.items.update(id, to: item)
    model = try LibraryEdit.insertObject(id, .node(pin)).apply(to: model)
    func shape(_ sheet: Schematic) -> [String] {
        sheet.drawingOrder.compactMap { sheet.nodes[$0] }.map { node in
            "\(node.record.map { "\($0)" } ?? "?")<-\(node.parent.flatMap { sheet.nodes[$0]?.record }.map { "\($0)" } ?? "-")"
        }
    }
    let expected = shape(model.items[id]!.schematic!)
    #expect(expected.filter { $0.hasPrefix("pin") }.count == 2 && expected.contains { $0.hasPrefix("mapDefiner<-mapDefinerList") })
    let firstTree = try #require(expected.firstIndex { $0.hasPrefix("implementationList") })
    #expect(expected[..<firstTree].filter { $0.hasPrefix("pin") }.count == 2)
    #expect(expected.contains { $0.hasPrefix("parameter<-implementationParameters") })
    func parentsPrecede(_ sheet: Schematic) -> Bool {
        sheet.drawingOrder.enumerated().allSatisfy { index, id in
            guard let parent = sheet.nodes[id]?.parent else { return true }
            return sheet.drawingOrder.firstIndex(of: parent).map { $0 < index } ?? false
        }
    }
    #expect(parentsPrecede(model.items[id]!.schematic!))
    let bytes = try archive.preservingData(model)
    try await archive.verify(bytes, against: model)
    let reopened = try await EditableLibraryArchive(data: bytes, kind: .schematic)
    let reopenedSheet = reopened.original.items[reopened.original.order[0]]!.schematic!
    #expect(shape(reopenedSheet) == expected && parentsPrecede(reopenedSheet))
}

/// B213: a component an older Swiftium wrote as [component, list, pin] (pin after the list) gets a second pin: both pins move
/// before the list, the saved stream ends with RECORD=44 and the tree nodes keep their parent.
@Test func aPinStoredAfterTheListMovesBeforeItOnTheNextInsert() async throws {
    let pin = SchematicNode(recordKind: SchematicRecord.pin.rawValue, content: .pin(length: 100_000, conglomerate: 24, name: "P", designator: "9"))
    let archive = try await EditableLibraryArchive(data: LibraryFixture.schematic(), kind: .schematic)
    var model = try LibraryEdit.add(archive.newItem(named: "AMQPins", in: archive.original)).apply(to: archive.original)
    let id = model.order.first { model.items[$0]!.name == "AMQPins" }!
    var item = model.items[id]!, sheet = item.schematic!
    #expect(sheet.drawingOrder.compactMap { sheet.nodes[$0]?.record } == [.component, .implementationList])
    let root = sheet.drawingOrder[0]
    var old = pin; old.parent = root
    sheet.drawingOrder.append(sheet.nodes.append(old))
    item.schematic = sheet; try model.items.update(id, to: item)
    model = try LibraryEdit.insertObject(id, .node(pin)).apply(to: model)
    sheet = model.items[id]!.schematic!
    #expect(sheet.drawingOrder.compactMap { sheet.nodes[$0]?.record } == [.component, .pin, .pin, .implementationList])
    let list = sheet.drawingOrder.last!
    #expect(sheet.nodes[list]?.parent == root)
    let bytes = try archive.preservingData(model)
    try await archive.verify(bytes, against: model)
    var cursor = LibraryCursor(try libraryStream(CompoundFile(data: bytes), "AMQPins/Data")), last = Data()
    while cursor.offset < cursor.data.count { last = try cursor.propblock().payload }
    #expect(String(decoding: last, as: UTF8.self) == "|RECORD=44\0")
}
