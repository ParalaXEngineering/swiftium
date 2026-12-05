import Foundation
import Testing
import AltiumContainer
import SwiftiumModel
import SwiftiumTestSupport
@testable import AltiumFormats

/// The saved footprint's vias with their raw records (type byte, length, block).
private func vias(_ data: Data,_ name: String = "Footprint") async throws -> [(Via,Data)] {
    let footprint = try await PcbLibrary(data:data).footprint(named:name), table = footprint.board.vias
    return table.ids.map { id in
        let source = table.source(of:id)!
        return (table[id]!,footprint.source.streams[Int(source.stream)].bytes.withUnsafeBytes { Data($0[source.range]) })
    }
}
private func u32(_ data: Data,_ at: Int) -> UInt32 { data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset:at,as:UInt32.self).littleEndian } }
/// Every stream, by path.
private func streams(_ data: Data) throws -> [String:Data] {
    let file = try CompoundFile(data:data)
    return Dictionary(uniqueKeysWithValues:try file.streams.map { ($0.path,try libraryStream(file,$0.path)) })
}

@Test func libraryViaUntouchedRecordsStayByteIdentical() async throws {
    let data = LibraryFixture.pcb(via:true), archive = try await EditableLibraryArchive(data:data,kind:.pcb), model = archive.original
    #expect(try archive.preservingData(model) == data)
    let id = model.order[0], board = model.items[id]!.board!
    #expect(board.vias.count == 1)
    let moved = try LibraryEdit.move(id,[.track(Array(board.tracks.ids)[0])],dx:5,dy:5).apply(to:model), bytes = try archive.preservingData(moved)
    try await archive.verify(bytes,against:moved)
    #expect(try await vias(bytes).map(\.1) == vias(data).map(\.1))
}

@Test func libraryViaEditsReopenEqualAndChangeOnlyTheirFields() async throws {
    let data = LibraryFixture.pcb(via:true), archive = try await EditableLibraryArchive(data:data,kind:.pcb), model = archive.original
    let id = model.order[0], viaID = Array(model.items[id]!.board!.vias.ids)[0]
    var via = model.items[id]!.board!.vias[viaID]!
    via.diameter = 600_000; via.holeSize = 300_000; via.endLayer = PcbLayer(0x0100_0002); via.header.flags |= 0x20
    via.mask!.solderMode = 2; via.mask!.solder = 25_000; via.mask!.bottomSolder = 30_000
    var edited = try LibraryEdit.replaceObject(id,.via(viaID),.via(via)).apply(to:model)
    edited = try LibraryEdit.rotate(id,[.via(viaID)],quarterTurns:1,pivot:.init()).apply(to:edited)
    let bytes = try archive.preservingData(edited); try await archive.verify(bytes,against:edited)
    let saved = try await vias(bytes), old = try await vias(data)[0].1
    #expect(saved.count == 1); #expect(saved[0].0 == edited.items[id]!.board!.vias[viaID]!)
    #expect(saved[0].0.x == 500_000 && saved[0].0.y == 1_000_000)
    // Position, land, hole, span, flags, front/back mask and the 32 per-layer lands; the template GUIDs and cache bytes stay.
    let allowed = Set([1,2]+Array(13..<29)+[30]+Array(54..<58)+[66]+Array(75..<203)+Array(242..<246)), raw = saved[0].1
    #expect(raw.count == old.count)
    #expect((5..<raw.count).allSatisfy { raw[$0] == old[$0] || allowed.contains($0-5) })
    #expect((0..<32).allSatisfy { u32(raw,5+75+4*$0) == 600_000 })
}

@Test func libraryViaDiameterFollowsInTheStackTableAndOnlyMatchingLands() async throws {
    let data = LibraryFixture.pcb(viaStack:true), archive = try await EditableLibraryArchive(data:data,kind:.pcb), model = archive.original
    let id = model.order[0], viaID = Array(model.items[id]!.board!.vias.ids)[0]
    var via = model.items[id]!.board!.vias[viaID]!; via.diameter = 600_000
    let edited = try LibraryEdit.replaceObject(id,.via(viaID),.via(via)).apply(to:model)
    let bytes = try archive.preservingData(edited); try await archive.verify(bytes,against:edited)
    let raw = try await vias(bytes)[0].1, old = try await vias(data)[0].1
    // The land, the lands that held the old one and the stack entry's diameter; its layer id and the moved tail stay.
    #expect(raw.count == 5+330 && raw.count == old.count)
    #expect((5..<raw.count).allSatisfy { raw[$0] == old[$0] || (21..<25).contains($0-5) || (75..<203).contains($0-5) || (258..<262).contains($0-5) })
    #expect(u32(raw,5+21) == 600_000 && u32(raw,5+258) == 600_000 && u32(raw,5+254) == 0x0180_0004 && u32(raw,5+263) == 42)
    #expect(u32(raw,5+79) == 400_000 && (0..<32).filter { $0 != 1 }.allSatisfy { u32(raw,5+75+4*$0) == 600_000 })
}

@Test func libraryViaInsertSavesAltiumLayoutAndDeleteRestoresTheStreams() async throws {
    let data = LibraryFixture.pcb(), archive = try await EditableLibraryArchive(data:data,kind:.pcb), model = archive.original, id = model.order[0]
    let new = Via.altiumDefault(x:200_000,y:300_000)
    let inserted = try LibraryEdit.insertObject(id,.via(new)).apply(to:model), bytes = try archive.preservingData(inserted)
    try await archive.verify(bytes,against:inserted)
    let saved = try await vias(bytes)
    #expect(saved.count == 1); #expect(saved[0].0 == new)
    let raw = saved[0].1
    #expect(raw[0] == 3 && u32(raw,1) == 321 && raw[5] == 74 && u32(raw,5+203) == 0x0103_000F && u32(raw,5+254) == 42 && u32(raw,5+308) == 9 && raw[5+320] == 1)
    #expect(raw[5+29] == 1 && raw[5+30] == 32 && (0..<32).allSatisfy { u32(raw,5+75+4*$0) == 500_000 } && raw[(5+259)..<(5+291)].allSatisfy { $0 == 0 })
    let guids = try libraryStream(CompoundFile(data:bytes),"Footprint/PrimitiveGuids/Data")
    #expect(guids.count == 96 && u32(guids,72) == 3 && u32(guids,76) == 2)
    // Reopened, the saved via is an original record; deleting it gives every original stream back.
    let reopened = try await EditableLibraryArchive(data:bytes,kind:.pcb), again = reopened.original, item = again.order[0]
    #expect(try reopened.preservingData(again) == bytes)
    let deleted = try LibraryEdit.delete(item,[.via(Array(again.items[item]!.board!.vias.ids)[0])]).apply(to:again)
    let restored = try reopened.preservingData(deleted); try await reopened.verify(restored,against:deleted)
    #expect(try streams(restored) == streams(data))
    // Deleted before any save, it leaves nothing to write.
    #expect(try archive.preservingData(LibraryEdit.delete(id,[.via(Array(inserted.items[id]!.board!.vias.ids)[0])]).apply(to:inserted)) == data)
}

@Test func libraryViaRefusesNetsAndWhatAltiumCannotStore() async throws {
    let data = LibraryFixture.pcb(via:true), archive = try await EditableLibraryArchive(data:data,kind:.pcb), model = archive.original
    let id = model.order[0], viaID = Array(model.items[id]!.board!.vias.ids)[0], board = model.items[id]!.board!
    var net = Via.altiumDefault(); net.header.net = NetID(board.document,0)
    #expect(throws:CommandError.self) { try LibraryEdit.insertObject(id,.via(net)).apply(to:model) }
    #expect(throws:CommandError.self) { try LibraryEdit.replaceObject(id,.via(viaID),.via(net)).apply(to:model) }
    func refused(_ change: (inout Via) -> Void,new: Bool = false) throws {
        var via = new ? Via.altiumDefault() : board.vias[viaID]!; change(&via)
        let edited = try new ? LibraryEdit.insertObject(id,.via(via)).apply(to:model) : LibraryEdit.replaceObject(id,.via(viaID),.via(via)).apply(to:model)
        #expect(throws:LibraryError.self) { try archive.preservingData(edited) }
    }
    try refused { $0.header.layer = PcbLayer(0x0100_0001) }
    try refused { $0.holeSize = $0.diameter }
    try refused { $0.holeSize = 0 }
    try refused { ($0.startLayer,$0.endLayer) = ($0.endLayer,$0.startLayer) }
    try refused { $0.endLayer = $0.startLayer }
    try refused { $0.endLayer = PcbLayer(0x0103_0007) }
    try refused({ $0.mask = nil },new:true)
    try refused({ $0.mask!.linked = nil },new:true)
    // Per-layer lands (diameter stack mode @74) have no writer; a move still saves.
    var file = try CompoundFile(data:data), stream = try libraryStream(file,"Footprint/Data")
    stream[stream.count-326+5+74] = 2
    let perLayer = try file.rebuilt(changing:["Footprint/Data":stream]), layered = try await EditableLibraryArchive(data:perLayer,kind:.pcb)
    // Each archive is its own document: its own handles.
    func handles(_ archive: EditableLibraryArchive) -> (EditableLibraryItemID,ViaID) { let item = archive.original.order[0]; return (item,Array(archive.original.items[item]!.board!.vias.ids)[0]) }
    let (layeredItem,layeredVia) = handles(layered)
    var wide = layered.original.items[layeredItem]!.board!.vias[layeredVia]!; wide.diameter += 10_000
    #expect(throws:LibraryError.self) { try layered.preservingData(LibraryEdit.replaceObject(layeredItem,.via(layeredVia),.via(wide)).apply(to:layered.original)) }
    let moved = try LibraryEdit.move(layeredItem,[.via(layeredVia)],dx:10,dy:0).apply(to:layered.original)
    try await layered.verify(layered.preservingData(moved),against:moved)
    // A mask side-table override owns the via's mask and tenting.
    let block = Data("|PRIMITIVEINDEX=2|PRIMITIVEOBJECTID=Via|TYPE=Mask".utf8)+[0]
    file = try CompoundFile(data:data)
    let owned = try await EditableLibraryArchive(data:file.rebuilt(changing:["Footprint/ExtendedPrimitiveInformation/Data":libraryLE(UInt32(block.count))+block]),kind:.pcb)
    let (ownedItem,ownedVia) = handles(owned)
    var tented = owned.original.items[ownedItem]!.board!.vias[ownedVia]!; tented.header.flags |= 0x40
    #expect(throws:LibraryError.self) { try owned.preservingData(LibraryEdit.replaceObject(ownedItem,.via(ownedVia),.via(tented)).apply(to:owned.original)) }
    let shifted = try LibraryEdit.move(ownedItem,[.via(ownedVia)],dx:0,dy:10).apply(to:owned.original)
    try await owned.verify(owned.preservingData(shifted),against:shifted)
}

/// Every corpus PcbLib footprint with vias: unchanged it saves its own bytes; with its vias moved, each via record changes only in X.
@Test func libraryViaCorpusRecordsReencodeUnchanged() async throws {
    let files = Corpus.files(under: Corpus.root.resolvingSymlinksInPath())
    var checked = 0
    for url in files where url.pathExtension.lowercased() == "pcblib" {
        let data = try Data(contentsOf:url), archive = try await EditableLibraryArchive(data:data,kind:.pcb), model = archive.original
        let ids = model.order.filter { (model.items[$0]?.board?.vias.count ?? 0) > 0 }
        guard !ids.isEmpty else { continue }
        #expect(try archive.preservingData(model) == data,"\(url.lastPathComponent)")
        var moved = model
        for id in ids { moved = try LibraryEdit.move(id,Array(model.items[id]!.board!.vias.ids).map(LibraryObjectID.via),dx:10,dy:0).apply(to:moved) }
        let bytes = try archive.preservingData(moved); try await archive.verify(bytes,against:moved)
        for id in ids {
            let name = model.items[id]!.name
            for ((_,a),(_,b)) in zip(try await vias(data,name),try await vias(bytes,name)) {
                #expect(a.count == b.count && (0..<a.count).allSatisfy { a[$0] == b[$0] || (18..<22).contains($0) },"\(url.lastPathComponent) \(name)")
                checked += 1
            }
        }
    }
    guard checked > 0 else { try Test.cancel("Library via corpus unavailable or empty") }
    print("Corpus vias re-encoded: \(checked)")
}
