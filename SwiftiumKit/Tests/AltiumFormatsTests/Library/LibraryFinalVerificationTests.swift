import Foundation
import Testing
import AltiumContainer
import SwiftiumModel
import SwiftiumTestSupport
@testable import AltiumFormats

private func finalRoot(_ file: CompoundFile,_ edits: [String:String?]) throws -> Data {
    let data = try libraryStream(file,"Symbol/Data")
    var cursor = LibraryCursor(data); let first = try cursor.propblock()
    let root = try libraryEditedBlock(Data(data[first.range]),edits)
    return try file.rebuilt(changing:["Symbol/Data":root+data.dropFirst(first.range.upperBound)])
}
@Test func libraryEditingVerifierChecksActualRootDescriptionAndPreservesUneditedMetadata() async throws {
    let original = try CompoundFile(data:LibraryFixture.schematic())
    for rootDescription: String? in [nil,"Inconsistent original root"] {
        let header = try libraryEditedBlock(libraryStream(original,"FileHeader"),["COMPDESCR0":"Original header description"])
        let source = try CompoundFile(data:finalRoot(CompoundFile(data:original.rebuilt(changing:["FileHeader":header])),["COMPONENTDESCRIPTION":rootDescription]))
        let archive = try await EditableLibraryArchive(data:source.data,kind:.schematic),model = archive.original,id = model.order[0]
        let renamed = try LibraryEdit.rename(id,"Renamed symbol").apply(to:model),saved = try CompoundFile(data:archive.preservingData(renamed))
        try await archive.verify(saved.data,against:renamed)
        var cursor = LibraryCursor(try libraryStream(saved,"Symbol/Data")); let actual = SchematicDocument.properties(try cursor.propblock().payload)
        #expect(actual["COMPONENTDESCRIPTION"] == rootDescription)
        var item = model.items[id]!; item.description = "Intended changed description"
        let changed = try LibraryEdit.replace(id,item).apply(to:model),correct = try CompoundFile(data:archive.preservingData(changed))
        try await archive.verify(correct.data,against:changed)
        let wrong = try finalRoot(correct,["COMPONENTDESCRIPTION":"Wrong staged root value"])
        await #expect(throws:LibraryError.self) { try await archive.verify(wrong,against:changed) }
        let missing = try finalRoot(correct,["COMPONENTDESCRIPTION":nil])
        await #expect(throws:LibraryError.self) { try await archive.verify(missing,against:changed) }
    }
}
@Test func libraryEditingArchiveOwnsAnExplicitCopyOfMappedInputBeforeExternalShrink() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    defer { try? FileManager.default.removeItem(at:directory) }
    let original = try CompoundFile(data:LibraryFixture.pcb()).rebuilt(changing:["LargeUnknown":Data(repeating:0xAB,count:2*1024*1024)]),url = directory.appending(path:"Mapped.PcbLib")
    try original.write(to:url)
    let mapped = try Data(contentsOf:url,options:.alwaysMapped),archive = try await EditableLibraryArchive(data:mapped,kind:.pcb)
    let writer = try FileHandle(forWritingTo:url); defer { try? writer.close() }
    try writer.truncate(atOffset:512); try writer.seek(toOffset:0); try writer.write(contentsOf:Data(repeating:0xCD,count:512))
    #expect(archive.container.data == original)
    let model = archive.original,id = model.order[0],track = Array(model.items[id]!.board!.tracks.ids)[0]
    let changed = try LibraryEdit.move(id,[.track(track)],dx:7,dy:11).apply(to:model),bytes = try archive.preservingData(changed)
    try await archive.verify(bytes,against:changed)
    #expect(try libraryStream(CompoundFile(data:bytes),"LargeUnknown") == Data(repeating:0xAB,count:2*1024*1024))
}
@Test func libraryEditingVerifierRejectsTamperedGuidUidAndEpiReferencesKindsAndOpaqueContent() async throws {
    let archive = try await EditableLibraryArchive(data:LibraryFixture.pcb(),kind:.pcb),model = archive.original,id = model.order[0]
    var item = model.items[id]!,board = item.board!
    let contours = board.contours.append(outline:[ContourPoint(x:0,y:0),.init(x:100,y:0),.init(x:0,y:100)])
    board.regions.append(.init(header:.init(layer:PcbLayer(0x01000001)),kind:0,contours:contours,layerByte:1)); item.board = board
    let changed = try LibraryEdit.replace(id,item).apply(to:model),good = try CompoundFile(data:archive.preservingData(changed))
    try await archive.verify(good.data,against:changed)
    let guidPath = "Footprint/PrimitiveGuids/Data",guids = try libraryStream(good,guidPath)
    #expect(guids.withUnsafeBytes { $0.loadUnaligned(fromByteOffset:guids.count-24,as:UInt32.self).littleEndian } == 89)
    for mode in ["region-kind","index","uuid","count"] {
        var bytes = guids,changes: [String:Data?] = [:]
        if mode == "region-kind" { bytes.replaceSubrange(bytes.count-24..<bytes.count-20,with:libraryLE(UInt32(11))) }
        if mode == "index" { bytes.replaceSubrange(28..<32,with:libraryLE(UInt32(99))) }
        if mode == "uuid" { bytes[bytes.count-1] ^= 1 }
        changes[guidPath] = bytes
        if mode == "count" { changes["Footprint/PrimitiveGuids/Header"] = libraryLE(UInt32(99)) }
        let bad = try good.rebuilt(changing:changes)
        await #expect(throws:LibraryError.self) { try await archive.verify(bad,against:changed) }
    }
    for family in ["UniqueIDPrimitiveInformation","ExtendedPrimitiveInformation"] {
        let path = "Footprint/"+family+"/Data",source = try libraryStream(good,path)
        for edits in [["PRIMITIVEINDEX":"0"],["PRIMITIVEOBJECTID":"Pad"],["OPAQUE":"changed","EXTRA":"changed"]] {
            let bytes = try libraryEditedBlock(source,edits.mapValues { Optional($0) }),bad = try good.rebuilt(changing:[path:bytes])
            await #expect(throws:LibraryError.self) { try await archive.verify(bad,against:changed) }
        }
    }
}
@Test func libraryEditingVerifierIndependentlyChecksInlineAndHeaderDataNeighbors() async throws {
    for nested in [false,true] {
        let original = try CompoundFile(data:LibraryFixture.pcb()),storage = "Footprint/CustomShapes"
        let a = try libraryPropertiesBlock(["PRIMITIVEINDEX":"1","PRIMITIVEOBJECTID":"Text","OPAQUE":"first"])
        let b = try libraryPropertiesBlock(["PRIMITIVEINDEX":"1","PRIMITIVEOBJECTID":"Text","OPAQUE":"untouched neighbor"])
        let changes: [String:Data?] = nested ? [storage+"/Header":libraryLE(UInt32(2)),storage+"/Data":a+b] : [storage:libraryLE(UInt32(2))+a+b]
        let archive = try await EditableLibraryArchive(data:original.rebuilt(changing:changes),kind:.pcb),model = archive.original,id = model.order[0],track = Array(model.items[id]!.board!.tracks.ids)[0]
        let changed = try LibraryEdit.delete(id,[.track(track)]).apply(to:model),good = try CompoundFile(data:archive.preservingData(changed))
        try await archive.verify(good.data,against:changed)
        let path = nested ? storage+"/Data" : storage,table = try LibraryPcbAuxiliary(good,path:path)
        #expect(table.properties.allSatisfy { $0["PRIMITIVEINDEX"] == "0" })
        var modified = table.data
        let neighbor = try libraryEditedBlock(Data(modified[table.records[1]]),["OPAQUE":"silently changed neighbor"])
        modified.replaceSubrange(table.records[1],with:neighbor)
        let bad = try good.rebuilt(changing:[path:modified])
        await #expect(throws:LibraryError.self) { try await archive.verify(bad,against:changed) }
        var wrongCount = try libraryStream(good,path),countChange: [String:Data?]
        if nested { countChange = [storage+"/Header":libraryLE(UInt32(3))] }
        else { wrongCount.replaceSubrange(0..<4,with:libraryLE(UInt32(3))); countChange = [path:wrongCount] }
        let badCount = try good.rebuilt(changing:countChange)
        await #expect(throws:LibraryError.self) { try await archive.verify(badCount,against:changed) }
    }
}
@Test func libraryEditingVerifierChecksCompressedPinMetadataIndicesCountsAndPayloads() async throws {
    let archive = try await EditableLibraryArchive(data:LibraryFixture.schematic(),kind:.schematic),model = archive.original,id = model.order[0],sheet = model.items[id]!.schematic!
    let changed = try LibraryEdit.delete(id,[.node(sheet.drawingOrder[3])]).apply(to:model),good = try CompoundFile(data:archive.preservingData(changed))
    try await archive.verify(good.data,against:changed)
    for family in ["PinTextData","PinPackageLength"] {
        let path = "Symbol/"+family,(header,entries) = try libraryPinSideEntries(libraryStream(good,path)),entry = try #require(entries.first)
        let wrongIndex = header+(try libraryPinSideBlock(index:0,compressed:entry.compressed))
        await #expect(throws:LibraryError.self) { try await archive.verify(good.rebuilt(changing:[path:wrongIndex]),against:changed) }
        let wrongPayload = header+(try libraryPinSideBlock(index:entry.index,compressed:libraryDeflate(Data([9,8,7,6]))))
        await #expect(throws:LibraryError.self) { try await archive.verify(good.rebuilt(changing:[path:wrongPayload]),against:changed) }
        let wrongCount = try libraryEditedBlock(header,["WEIGHT":"2"])+entry.raw
        await #expect(throws:LibraryError.self) { try await archive.verify(good.rebuilt(changing:[path:wrongCount]),against:changed) }
    }
    // A real binary-pin deletion reindexes the preserved compressed metadata to the surviving identity.
    let withoutParameter = try LibraryEdit.delete(id,[.node(sheet.drawingOrder[4])]).apply(to:model)
    let withoutPin = try LibraryEdit.delete(id,[.node(sheet.drawingOrder[1])]).apply(to:withoutParameter)
    try await archive.verify(archive.preservingData(withoutPin),against:withoutPin)
}
