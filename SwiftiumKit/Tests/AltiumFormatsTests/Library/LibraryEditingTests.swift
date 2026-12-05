import Foundation
import Testing
import AltiumContainer
import SwiftiumModel
import SwiftiumTestSupport
@testable import AltiumFormats

@Test func libraryEditingUnchangedSavesAreExactAndItemsKeepIdentity() async throws {
    for (kind,data) in [(EditableLibrary.Kind.schematic,LibraryFixture.schematic()),(.pcb,LibraryFixture.pcb())] {
        let archive = try await EditableLibraryArchive(data:data,kind:kind), model = archive.original
        #expect(try archive.preservingData(model) == data)
        let first = try #require(model.order.first)
        var copy = model; var item = copy.items[first]!; item.description = "changed"; try copy.items.update(first,to:item)
        #expect(copy.items.isVersion(of:model.items)); #expect(model.items[first]!.description != "changed")
        #expect(copy.order == model.order)
        try await archive.verify(archive.preservingData(copy),against:copy)
    }
}
@Test func libraryEditingSymbolPinsFractionsOwnersAndOpaqueDataSurvive() async throws {
    let archive = try await EditableLibraryArchive(data:LibraryFixture.schematic(),kind:.schematic)
    let original = archive.original, id = original.order[0], sheet = original.items[id]!.schematic!, pin = Array(sheet.nodes.ids)[1]
    guard case let .component(part,mode,_) = sheet.nodes[sheet.drawingOrder[0]]!.content else { Issue.record("No root"); return }
    #expect(part == 2); #expect(mode == 1)
    let edited = try LibraryEdit.move(id,[.node(pin)],dx:77,dy:-123).apply(to:original)
    let bytes = try archive.preservingData(edited); try await archive.verify(bytes,against:edited)
    let reopened = try SchematicLibrary(data:bytes).symbol(named:"Symbol",preservingRoot:true), reopenedPin = reopened.schematic.nodes[Array(reopened.schematic.nodes.ids)[1]]!
    #expect(reopenedPin.location.x == sheet.nodes[pin]!.location.x+77)
    #expect(reopenedPin.location.y == sheet.nodes[pin]!.location.y-123)
    if case let .pin(_,_,name,_) = reopenedPin.content { #expect(name == "α") }
    let saved = try CompoundFile(data:bytes)
    #expect(try libraryStream(saved,"FutureRoot") == libraryStream(archive.container,"FutureRoot"))
    #expect(try libraryStream(saved,"Symbol/PinTextData") == libraryStream(archive.container,"Symbol/PinTextData"))
    #expect(try libraryStream(saved,"Symbol/PinPackageLength") == libraryStream(archive.container,"Symbol/PinPackageLength"))
    let node = reopened.schematic.nodes[Array(reopened.schematic.nodes.ids).last!]!
    #expect(node.recordKind == 999); #expect(node.properties["MYSTERY"] == "retained")
    let changes = original.changes(to:edited)
    #expect(changes.changed.contains { $0.kind == "schematicNode" && $0.slot == pin.slot }); #expect(changes.oldBounds != nil); #expect(changes.newBounds != nil)
}
@Test func libraryEditingSymbolStructuralIndicesAndKnownSideStreamsRemap() async throws {
    let archive = try await EditableLibraryArchive(data:LibraryFixture.schematic(),kind:.schematic), model = archive.original
    let id = model.order[0], sheet = model.items[id]!.schematic!, ids = Array(sheet.nodes.ids)
    let edited = try LibraryEdit.delete(id,[.node(ids[2])]).apply(to:model)
    let bytes = try archive.preservingData(edited); try await archive.verify(bytes,against:edited)
    let saved = try CompoundFile(data:bytes)
    let (_,textEntries) = try libraryPinSideEntries(libraryStream(saved,"Symbol/PinTextData"))
    #expect(textEntries.isEmpty)
    let symbol = try SchematicLibrary(data:bytes).symbol(named:"Symbol",preservingRoot:true)
    let order = symbol.schematic.drawingOrder, parameter = symbol.schematic.nodes[order[3]]!
    #expect(parameter.parent == order[1])
    #expect(try libraryProperties(libraryStream(saved,"FileHeader"))["WEIGHT"] == "6")
    // Undo never reuses the slot allocated by an abandoned version.
    var added = model, item = added.items[id]!, addedSheet = item.schematic!
    var node = SchematicNode(recordKind:41,content:.text("Value")); node.parent = addedSheet.drawingOrder[0]
    let first = addedSheet.nodes.append(node); addedSheet.drawingOrder.append(first); item.schematic = addedSheet; try added.items.update(id,to:item)
    var afterUndo = model, other = afterUndo.items[id]!, otherSheet = other.schematic!
    let second = otherSheet.nodes.append(node); otherSheet.drawingOrder.append(second); other.schematic = otherSheet; try afterUndo.items.update(id,to:other)
    #expect(second.slot > first.slot)
    try await archive.verify(archive.preservingData(afterUndo),against:afterUndo)
}
@Test func libraryEditingPcbVariableTextWideIdentityAndMetadataArePreserved() async throws {
    let archive = try await EditableLibraryArchive(data:LibraryFixture.pcb(),kind:.pcb), model = archive.original
    let id = model.order[0]; var item = model.items[id]!, board = item.board!
    let textID = Array(board.texts.ids)[0]; var text = board.texts[textID]!
    text.text = "Long α Unicode text"; text.height = 2345; try board.texts.update(textID,to:text); item.board = board
    let edited = try LibraryEdit.replace(id,item).apply(to:model), bytes = try archive.preservingData(edited)
    try await archive.verify(bytes,against:edited)
    let saved = try CompoundFile(data:bytes)
    #expect(try libraryProperties(libraryStream(saved,"Footprint/WideStrings"))["ENCODEDTEXT7"] == text.text.utf16.map(String.init).joined(separator:","))
    for path in ["FutureRoot","Footprint/PrimitiveGuids/Data","Footprint/UniqueIDPrimitiveInformation/Data","Footprint/ExtendedPrimitiveInformation/Data"] { #expect(try libraryStream(saved,path) == libraryStream(archive.container,path)) }
}
@Test func libraryEditingPcbStructuralOrdinalTablesAreRemapped() async throws {
    let archive = try await EditableLibraryArchive(data:LibraryFixture.pcb(),kind:.pcb), model = archive.original
    let id = model.order[0], board = model.items[id]!.board!, trackID = Array(board.tracks.ids)[0]
    let edited = try LibraryEdit.delete(id,[.track(trackID)]).apply(to:model), bytes = try archive.preservingData(edited)
    try await archive.verify(bytes,against:edited)
    let saved = try CompoundFile(data:bytes)
    #expect(try libraryStream(saved,"Footprint/Header") == libraryLE(UInt32(1)))
    let uid = try libraryProperties(libraryStream(saved,"Footprint/UniqueIDPrimitiveInformation/Data"))
    #expect(uid["PRIMITIVEINDEX"] == "0"); #expect(uid["EXTRA"] == "keep")
    let guids = try libraryStream(saved,"Footprint/PrimitiveGuids/Data")
    #expect(guids.count == 48); #expect(guids.withUnsafeBytes { $0.loadUnaligned(fromByteOffset:28,as:UInt32.self).littleEndian } == 0)
    #expect(try libraryProperties(libraryStream(saved,"Footprint/WideStrings"))["ENCODEDTEXT7"] == "65")
}
@Test func libraryEditingPcbAddAllSupportedPrimitivesAndNewItem() async throws {
    let archive = try await EditableLibraryArchive(data:LibraryFixture.pcb(),kind:.pcb), model = archive.original
    let id = model.order[0]; var item = model.items[id]!, b = item.board!
    let h = PrimitiveHeader(layer:PcbLayer(0x01000001))
    _ = b.tracks.append(.init(header:h,startX:100,startY:200,endX:300,endY:400,width:25))
    _ = b.arcs.append(.init(header:h,centerX:1,centerY:2,radius:500,startAngle:15,endAngle:220,width:20))
    let shape = PadShape(shape:2,sizeX:1000,sizeY:2000)
    _ = b.pads.append(.init(header:h,designator:"PAD123",x:100,y:200,top:shape,middle:shape,bottom:shape,holeSize:0,rotation:90,plated:true,stackMode:0))
    _ = b.fills.append(.init(header:h,x1:1,y1:3,x2:5,y2:7,rotation:45))
    let contour = b.contours.append(outline:[ContourPoint(x:0,y:0),.init(x:100,y:0),.init(x:0,y:100)])
    _ = b.regions.append(.init(header:h,kind:0,contours:contour,layerByte:1))
    item.board = b; let edited = try LibraryEdit.replace(id,item).apply(to:model)
    try await archive.verify(archive.preservingData(edited),against:edited)
    let new = try archive.newItem(named:"New item with spaces",in:edited)
    let expanded = try LibraryEdit.add(new).apply(to:edited)
    try await archive.verify(archive.preservingData(expanded),against:expanded)
    let renamed = try LibraryEdit.rename(id,"Renamed footprint").apply(to:expanded)
    try await archive.verify(archive.preservingData(renamed),against:renamed)
    let removed = try LibraryEdit.remove(id).apply(to:renamed)
    try await archive.verify(archive.preservingData(removed),against:removed)
}
/// A pad designator the PcbLib writer cannot store refuses with its own texts (kept through the shared codec, C5).
@Test func libraryEditingPadDesignatorRefusalTexts() async throws {
    let archive = try await EditableLibraryArchive(data:LibraryFixture.pcb(),kind:.pcb), model = archive.original
    let id = model.order[0]
    let shape = PadShape(shape:2,sizeX:1000,sizeY:2000)
    for (designator,text) in [("\u{65E5}","PCB string requires at most 255 Windows-1252 bytes"),(String(repeating:"A",count:256),"PCB string requires at most 255 Windows-1252 bytes"),("A\u{0}B","PCB Pascal string framing/value")] {
        var item = model.items[id]!, b = item.board!
        _ = b.pads.append(.init(header:PrimitiveHeader(layer:PcbLayer(0x01000001)),designator:designator,x:100,y:200,top:shape,middle:shape,bottom:shape,holeSize:0,rotation:90,plated:true,stackMode:0))
        item.board = b
        let edited = try LibraryEdit.replace(id,item).apply(to:model)
        let error = #expect(throws:LibraryError.self) { try archive.preservingData(edited) }
        guard case let .unsupported(reason)? = error else { Issue.record("\(designator.count): \(String(describing:error))"); continue }
        #expect(reason == text)
    }
}
@Test func libraryEditingRefusesUnknownStructuralDependencyButAllowsUnrelatedMove() async throws {
    let archive = try await EditableLibraryArchive(data:LibraryFixture.pcb(opaqueDependency:true),kind:.pcb), model = archive.original
    let id = model.order[0], track = Array(model.items[id]!.board!.tracks.ids)[0]
    let moved = try LibraryEdit.move(id,[.track(track)],dx:1,dy:2).apply(to:model)
    try await archive.verify(archive.preservingData(moved),against:moved)
    let removed = try LibraryEdit.delete(id,[.track(track)]).apply(to:model)
    #expect(throws:LibraryError.self) { try archive.preservingData(removed) }
}

@Test func libraryEditingNewSymbolAndTypedPinElectricalEditRoundtrip() async throws {
    let archive = try await EditableLibraryArchive(data:LibraryFixture.schematic(),kind:.schematic),model = archive.original
    let id = model.order[0],pin = Array(model.items[id]!.schematic!.nodes.ids)[1]
    var node = model.items[id]!.schematic!.nodes[pin]!
    try node.setPinElectricalType(.output); try node.setPinDescription("Changed description")
    let edited = try LibraryEdit.replaceObject(id,.node(pin),.node(node)).apply(to:model)
    try await archive.verify(archive.preservingData(edited),against:edited)
    let created = try LibraryEdit.add(archive.newItem(named:"New symbol",in:edited)).apply(to:edited)
    let newID = created.order.last!
    var label = SchematicNode(recordKind:SchematicRecord.label.rawValue,content:.text("Value")); label.location = .init(x:123,y:456)
    let withText = try LibraryEdit.insertObject(newID,.node(label)).apply(to:created)
    try await archive.verify(archive.preservingData(withText),against:withText)
}
@Test func libraryEditingRefusesContentOfAnotherRecordKind() async throws {
    let archive = try await EditableLibraryArchive(data:LibraryFixture.schematic(),kind:.schematic),model = archive.original,id = model.order[0]
    let nodes = model.items[id]!.schematic!.nodes, parameter = nodes.ids.first { nodes[$0]!.recordKind == 41 }!
    var node = nodes[parameter]!; node.content = .power(name:"VCC",style:0)
    let edited = try LibraryEdit.replaceObject(id,.node(parameter),.node(node)).apply(to:model)
    #expect(throws:LibraryError.self) { try archive.preservingData(edited) }
}
@Test func libraryEditingExactFractionalRegionRotationAndNoOpKeepContent() async throws {
    let archive = try await EditableLibraryArchive(data:LibraryFixture.pcb(),kind:.pcb),model = archive.original,id = model.order[0]
    var item = model.items[id]!,board = item.board!
    let x = try #require(FractionalCoord(exactly:1.25)),y = try #require(FractionalCoord(exactly:2.5))
    let range = board.contours.append(outline:[ContourPoint(x:x,y:y),.init(x:10,y:0),.init(x:0,y:10)])
    let region = board.regions.append(.init(header:.init(layer:PcbLayer(0x01000001)),kind:0,contours:range,layerByte:1))
    item.board = board; let added = try LibraryEdit.replace(id,item).apply(to:model)
    let noOp = try LibraryEdit.move(id,[.region(region)],dx:0,dy:0).apply(to:added)
    #expect(noOp.hasSameContent(as:added)); #expect(noOp.items[id]!.board!.contours.count == board.contours.count)
    let rotated = try LibraryEdit.rotate(id,[.region(region)],quarterTurns:1,pivot:.init()).apply(to:added)
    let result = rotated.items[id]!.board!,point = result.contours[result.regions[region]!.contours.lowerBound].first!
    #expect(point.x.doubleValue == -2.5); #expect(point.y.doubleValue == 1.25)
    try await archive.verify(archive.preservingData(rotated),against:rotated)
    let changes = added.changes(to:rotated)
    #expect(changes.oldBounds?.minX ?? 1 <= 1); #expect(changes.newBounds?.minX ?? 1 <= -3)
}

/// DF-136: a footprint region moved to Mechanical 17 rewrites its layer byte (72, as Altium saves Mechanical 17+) and its
/// `V7_LAYER` token (the property block and record grown), every other byte of the stream kept; moved back, the stream is the
/// opened one; a layer no byte names is refused.
@Test func libraryEditingRegionLayerChangeRewritesOnlyItsLayer() async throws {
    let archive = try await EditableLibraryArchive(data:LibraryFixture.pcb(fractionalRegions:true),kind:.pcb),model = archive.original,id = model.order[0]
    let region = Array(model.items[id]!.board!.regions.ids)[0], mech17 = PcbLayer(0x0102_0011)
    func relayered(_ layer: PcbLayer,_ from: EditableLibrary) throws -> EditableLibrary {
        // As `Library.replace` does: another layer drops the stored byte.
        var item = from.items[id]!,board = item.board!,row = board.regions[region]!
        row.header.layer = layer; row.layerByte = nil; try board.regions.update(region,to:row); item.board = board
        return try LibraryEdit.replace(id,item).apply(to:from)
    }
    let source = Data(try libraryStream(archive.container,"Footprint/Data"))
    let at = try #require(source.range(of:Data("V7_LAYER=TOP".utf8))).lowerBound - 27
    #expect(source[at] == 11)
    let length = source.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset:at+1,as:UInt32.self).littleEndian) }
    var record = Data(source[at..<at+5+length])
    record.replaceSubrange(27+9..<27+12,with:Data("MECHANICAL17".utf8)); record[5] = 72
    record.replaceSubrange(1..<5,with:libraryLE(UInt32(length+9)))
    let properties = record.withUnsafeBytes { $0.loadUnaligned(fromByteOffset:23,as:UInt32.self).littleEndian }
    record.replaceSubrange(23..<27,with:libraryLE(properties+9))
    let moved = try relayered(mech17,model), bytes = try archive.preservingData(moved)
    try await archive.verify(bytes,against:moved)
    let saved = try CompoundFile(data:bytes)
    #expect(try libraryStream(saved,"Footprint/Data") == Data(source[..<at])+record+Data(source[(at+5+length)...]))
    let library = try await EditableLibraryArchive(data:bytes,kind:.pcb).original, regions = try #require(library.items[library.order[0]]?.board?.regions)
    #expect(regions.ids.map { regions[$0]!.header.layer } == [mech17,PcbLayer(0x0100_0001)] && regions.ids.map { regions[$0]!.layerByte } == [72,1])
    let back = try relayered(PcbLayer(0x0100_0001),moved)
    #expect(try libraryStream(CompoundFile(data:archive.preservingData(back)),"Footprint/Data") == source)
    let error = #expect(throws:LibraryError.self) { try archive.preservingData(relayered(PcbLayer(0x0100_0020),model)) }
    guard case let .unsupported(reason)? = error else { Issue.record("\(String(describing:error))"); return }
    #expect(reason == "Region layer has no saved layer byte")
    // A cutout (KIND 1) refuses a layer change.
    var cutout = model.items[id]!, cutBoard = cutout.board!, cutRow = cutBoard.regions[region]!
    cutRow.kind = 1; cutRow.header.layer = mech17; cutRow.layerByte = nil; try cutBoard.regions.update(region,to:cutRow); cutout.board = cutBoard
    let cutError = #expect(throws:LibraryError.self) { try archive.preservingData(LibraryEdit.replace(id,cutout).apply(to:model)) }
    guard case let .unsupported(cutReason)? = cutError else { Issue.record("\(String(describing:cutError))"); return }
    #expect(cutReason == "Only a plain region (not a cutout) can change layer")
}

private func libraryEditingBinaryPin(_ file: CompoundFile,index: Int = 0) throws -> [String:String] {
    var cursor = LibraryCursor(try libraryStream(file,"Symbol/Data")), found = 0
    while cursor.offset < cursor.data.count {
        let record = try cursor.propblock()
        if record.flag == 1 {
            if found == index { return try SchematicLibrary.pin(record.payload) }
            found += 1
        }
    }
    throw LibraryError.missingItem("Generated pin")
}
private func libraryEditingWidePinFixture(_ name: String,additional: String = "") throws -> Data {
    let file = try CompoundFile(data:LibraryFixture.schematic())
    let original = try libraryStream(file,"Symbol/PinWideText"), (header,_) = try libraryPinSideEntries(original)
    let text = ("|NAME="+name+"|DESIG=1|EXTRA=keep"+additional).data(using:.utf16LittleEndian)!
    let payload = libraryLE(UInt32(text.count))+text
    return try file.rebuilt(changing:["Symbol/PinWideText":header+libraryPinSideBlock(index:0,compressed:libraryDeflate(payload))])
}
@Test func libraryEditingPinMetadataOnlyReplaysUneditedBinaryFieldsAndFractions() async throws {
    let archive = try await EditableLibraryArchive(data:LibraryFixture.schematic(),kind:.schematic),model = archive.original,id = model.order[0]
    let pin = model.items[id]!.schematic!.drawingOrder[1]
    var node = model.items[id]!.schematic!.nodes[pin]!
    try node.setPinElectricalType(.output); try node.setPinDescription("Description only")
    let edited = try LibraryEdit.replaceObject(id,.node(pin),.node(node)).apply(to:model)
    let bytes = try archive.preservingData(edited); try await archive.verify(bytes,against:edited)
    let saved = try CompoundFile(data:bytes), before = try libraryEditingBinaryPin(archive.container),after = try libraryEditingBinaryPin(saved)
    for key in before.keys where key != "ELECTRICAL" && key != "DESCRIPTION" { #expect(after[key] == before[key]) }
    #expect(after["ELECTRICAL"] == "2"); #expect(after["DESCRIPTION"] == "Description only")
    #expect(after["LOCATION.X"] == "-5"); #expect(after["NAME"] == "A")
    #expect(try libraryStream(saved,"Symbol/PinFrac") == libraryStream(archive.container,"Symbol/PinFrac"))
    #expect(try libraryStream(saved,"Symbol/PinWideText") == libraryStream(archive.container,"Symbol/PinWideText"))
}
@Test func libraryEditingPinCoordinatePairsNormalizeTogetherAndRetainUneditedAxes() async throws {
    let archive = try await EditableLibraryArchive(data:LibraryFixture.schematic(),kind:.schematic),model = archive.original,id = model.order[0]
    let pin = model.items[id]!.schematic!.drawingOrder[1]
    for (dx,dy) in [(Int64(1),Int64(0)),(500000,-400000)] {
        let edited = try LibraryEdit.move(id,[.node(pin)],dx:dx,dy:dy).apply(to:model)
        let bytes = try archive.preservingData(edited); try await archive.verify(bytes,against:edited)
        let saved = try CompoundFile(data:bytes),raw = try libraryEditingBinaryPin(saved)
        let (_,entries) = try libraryPinSideEntries(libraryStream(saved,"Symbol/PinFrac"))
        let fraction = try LibraryCompression.inflate(try #require(entries.first).compressed)
        let values = stride(from:0,to:12,by:4).map { offset in fraction.withUnsafeBytes { $0.loadUnaligned(fromByteOffset:offset,as:Int32.self).littleEndian } }
        let location = edited.items[id]!.schematic!.nodes[pin]!.location
        #expect(Int64(raw["LOCATION.X"]!)! * 100000 + Int64(values[0]) == location.x)
        #expect(Int64(raw["LOCATION.Y"]!)! * 100000 + Int64(values[1]) == location.y)
        if dy == 0 { #expect(raw["LOCATION.Y"] == "2"); #expect(values[1] == -250) }
        #expect(raw["PINLENGTH"] == "10"); #expect(values[2] == 300)
    }
}
@Test func libraryEditingMovingLongUnicodePinReplaysBinaryFallbackAndWideBytes() async throws {
    let name = String(repeating:"α",count:600),data = try libraryEditingWidePinFixture(name)
    let archive = try await EditableLibraryArchive(data:data,kind:.schematic),model = archive.original,id = model.order[0]
    let pin = model.items[id]!.schematic!.drawingOrder[1]
    let moved = try LibraryEdit.move(id,[.node(pin)],dx:77,dy:0).apply(to:model)
    let bytes = try archive.preservingData(moved); try await archive.verify(bytes,against:moved)
    let saved = try CompoundFile(data:bytes)
    #expect(try libraryEditingBinaryPin(saved)["NAME"] == "A")
    #expect(try libraryStream(saved,"Symbol/PinWideText") == libraryStream(archive.container,"Symbol/PinWideText"))
    let symbol = try SchematicLibrary(data:bytes).symbol(named:"Symbol",preservingRoot:true)
    if case let .pin(_,_,actual,_) = symbol.schematic.nodes[symbol.schematic.drawingOrder[1]]!.content { #expect(actual == name) } else { Issue.record("Missing pin") }
}
@Test func libraryEditingUnsupportedPinWideAliasesRefuseTheAffectedFieldOnly() async throws {
    let data = try libraryEditingWidePinFixture("α",additional:"|DESC=wide description")
    let archive = try await EditableLibraryArchive(data:data,kind:.schematic),model = archive.original,id = model.order[0],pin = model.items[id]!.schematic!.drawingOrder[1]
    var node = model.items[id]!.schematic!.nodes[pin]!
    try node.setPinDescription("Changed")
    let edited = try LibraryEdit.replaceObject(id,.node(pin),.node(node)).apply(to:model)
    #expect(throws:LibraryError.self) { try archive.preservingData(edited) }
    let moved = try LibraryEdit.move(id,[.node(pin)],dx:1,dy:0).apply(to:model)
    try await archive.verify(archive.preservingData(moved),against:moved)
}
@Test func libraryEditingNewBinaryPinDefaultsHaveExplicitRoundtripSemantics() async throws {
    let archive = try await EditableLibraryArchive(data:LibraryFixture.schematic(),kind:.schematic),model = archive.original,id = model.order[0]
    let pin = SchematicNode(recordKind:SchematicRecord.pin.rawValue,content:.pin(length:1000030,conglomerate:24,name:"New α",designator:"3"))
    let added = try LibraryEdit.insertObject(id,.node(pin)).apply(to:model)
    try await archive.verify(archive.preservingData(added),against:added)
}

@Test func libraryEditingOpaqueBinaryPinsAndTextPinsKeepAuxiliaryIndices() async throws {
    let original = try CompoundFile(data:LibraryFixture.schematic())
    var cursor = LibraryCursor(try libraryStream(original,"Symbol/Data")),blocks: [Data] = []
    while cursor.offset < cursor.data.count { let block = try cursor.propblock(); blocks.append(Data(cursor.data[block.range])) }
    let opaque = try libraryBlock(libraryLE(UInt32(99)),flag:1)
    let textPin = try libraryPropertiesBlock(["RECORD":"2","OWNERINDEX":"0","OWNERPARTID":"1","NAME":"Text pin","DESIGNATOR":"T","PINLENGTH":"10"])
    blocks[4] = try libraryEditedBlock(blocks[4],["OWNERINDEX":"2"])
    let data = blocks[0]+opaque+blocks[1]+textPin+blocks[2]+opaque+blocks[3]+blocks[4]+blocks[5]
    var changes: [String:Data?] = ["Symbol/Data":data]
    for family in ["PinFrac","PinWideText","PinTextData","PinPackageLength"] {
        let path = "Symbol/"+family,(header,entries) = try libraryPinSideEntries(libraryStream(original,path))
        var bytes = header
        for entry in entries { bytes += try libraryPinSideBlock(index:entry.index+1,compressed:entry.compressed) }
        changes[path] = bytes
    }
    let archive = try await EditableLibraryArchive(data:original.rebuilt(changing:changes),kind:.schematic),model = archive.original,id = model.order[0]
    let sheet = model.items[id]!.schematic!,line = sheet.drawingOrder[6]
    let moved = try LibraryEdit.move(id,[.node(line)],dx:100,dy:200).apply(to:model)
    let inserted = try LibraryEdit.insertObject(id,.node(.init(recordKind:SchematicRecord.label.rawValue,content:.text("Added")))).apply(to:moved)
    let bytes = try archive.preservingData(inserted); try await archive.verify(bytes,against:inserted)
    let saved = try CompoundFile(data:bytes)
    for family in ["PinFrac","PinWideText","PinTextData","PinPackageLength"] { #expect(try libraryStream(saved,"Symbol/"+family) == libraryStream(archive.container,"Symbol/"+family)) }
    let side = try SchematicLibrary.pinSideStream(libraryStream(saved,"Symbol/PinTextData"))
    #expect(side.first?.0 == 2)
}
@Test func libraryEditingAdditionalDependenciesRefuseOnlyStructuralSymbolChanges() async throws {
    for path in ["Symbol/Additional","Symbol/UnknownOwnedData","LibAdditional","Alias/Redirection"] {
        let source = try CompoundFile(data:LibraryFixture.schematic()).rebuilt(changing:[path:Data([1,2,3])])
        let archive = try await EditableLibraryArchive(data:source,kind:.schematic),model = archive.original,id = model.order[0],line = model.items[id]!.schematic!.drawingOrder[3]
        let moved = try LibraryEdit.move(id,[.node(line)],dx:1,dy:2).apply(to:model)
        try await archive.verify(archive.preservingData(moved),against:moved)
        let added = try LibraryEdit.insertObject(id,.node(.init(recordKind:SchematicRecord.label.rawValue,content:.text("Added")))).apply(to:model)
        #expect(throws:LibraryError.self) { try archive.preservingData(added) }
    }
}
@Test func libraryEditingImagesAndOpaqueRecordsDoNotBlockUnrelatedEdits() async throws {
    let file = try CompoundFile(data:LibraryFixture.schematic())
    let image = try libraryPropertiesBlock(["RECORD":"30","OWNERINDEX":"0","LOCATION.X":"0","LOCATION.Y":"0","CORNER.X":"10","CORNER.Y":"20","FILENAME":"unread-image.bmp","MYSTERY_IMAGE":"keep"])
    let data = try file.rebuilt(changing:["Symbol/Data":libraryStream(file,"Symbol/Data")+image])
    let archive = try await EditableLibraryArchive(data:data,kind:.schematic),model = archive.original,id = model.order[0]
    let renamed = try LibraryEdit.rename(id,"Image symbol renamed").apply(to:model)
    try await archive.verify(archive.preservingData(renamed),against:renamed)
    let inserted = try LibraryEdit.insertObject(id,.node(.init(recordKind:SchematicRecord.label.rawValue,content:.text("Added")))).apply(to:renamed)
    try await archive.verify(archive.preservingData(inserted),against:inserted)
}
@Test func libraryEditingPcbMetadataReplacesEditedTwins() async throws {
    let file = try CompoundFile(data:LibraryFixture.pcb())
    let parameters = try libraryEditedBlock(libraryStream(file,"Footprint/Parameters"),["UNICODE":"EXISTS","UNICODE__PATTERN":"70,111,111,116,112,114,105,110,116","UNICODE__DESCRIPTION":"102,105,120,116,117,114,101"])
    let data = try file.rebuilt(changing:["Library/ComponentParamsTOC":nil,"Footprint/Parameters":parameters])
    let archive = try await EditableLibraryArchive(data:data,kind:.pcb),model = archive.original,id = model.order[0]
    var item = model.items[id]!; item.description = "α supported"
    let wide = try LibraryEdit.replace(id,item).apply(to:model)
    let wideBytes = try archive.preservingData(wide); try await archive.verify(wideBytes,against:wide)
    #expect(try PcbLibrary(data:wideBytes).items[0].description == "α supported")
    #expect(String(decoding:try libraryStream(CompoundFile(data:wideBytes),"Footprint/Parameters"),as:UTF8.self).contains("|DESCRIPTION=? supported|UNICODE__DESCRIPTION=945,"))
    let renamed = try LibraryEdit.rename(id,"Renamed ANSI").apply(to:model)
    let bytes = try archive.preservingData(renamed); try await archive.verify(bytes,against:renamed)
    let saved = try CompoundFile(data:bytes),raw = String(decoding:try libraryStream(saved,"Renamed ANSI/Parameters"),as:UTF8.self)
    #expect(!raw.contains("UNICODE__PATTERN")); #expect(raw.contains("UNICODE__DESCRIPTION"))
}
@Test func libraryEditingLibrarySnapshotsKeepOnlyOwnedStreamBuffers() async throws {
    let sch = try await EditableLibraryArchive(data:LibraryFixture.schematic(),kind:.schematic)
    #expect(sch.original.order.compactMap(sch.parsed.symbol).allSatisfy { $0.streams.count == 1 && $0.streams[0].path == "Symbol/Data" })
    let pcb = try await EditableLibraryArchive(data:LibraryFixture.pcb(),kind:.pcb),footprint = try #require(pcb.parsed.footprint(pcb.original.order[0]))
    #expect(!footprint.source.streams.contains { $0.path == "FutureRoot" || $0.path == "FileHeader" })
    let aliases = footprint.source.streams.filter { $0.path == "Footprint/Data" }
    #expect(aliases.count == 2)
    #expect(aliases[0].bytes.withUnsafeBytes { x in aliases[1].bytes.withUnsafeBytes { y in x.baseAddress == y.baseAddress } })
    #expect(try libraryStream(pcb.container,"FutureRoot") == Data([9,8,7,6]))
    var damaged = Array(LibraryFixture.pcb())
    var found = false
    for index in 0..<pcb.container.entries.count {
        let offset = TestCFB.entryOffset(index,in:damaged)
        let name = String(data:Data(damaged[offset..<offset+64]),encoding:.utf16LittleEndian)?.split(separator:"\0").first
        if name == "FutureRoot" { TestCFB.put(TestCFB.endOfChain,at:offset+116,in:&damaged); found = true; break }
    }
    #expect(found)
    let broken = try await PcbLibrary(data:Data(damaged)).footprint(named:"Footprint")
    #expect(broken.problems.contains { $0.path == "FutureRoot" && $0.reason.kind == "damagedStream" })
    #expect(!broken.source.streams.contains { $0.path == "FutureRoot" })
}

@Test func libraryEditingPcbOwnedSideTablesRespectBothFramingsAndTypedOverrides() async throws {
    let base = try await EditableLibraryArchive(data:LibraryFixture.pcb(),kind:.pcb),model = base.original,id = model.order[0]
    let shape = PadShape(shape:2,sizeX:1000,sizeY:2000)
    let pad = Pad(header:.init(layer:PcbLayer(0x01000001)),designator:"1",x:0,y:0,top:shape,middle:shape,bottom:shape,holeSize:0,rotation:0,plated:true,stackMode:0,mask:.init())
    let added = try LibraryEdit.insertObject(id,.pad(pad)).apply(to:model)
    let baseline = try CompoundFile(data:base.preservingData(added))
    for family in ["CustomShapes","CustomMaskShapes","CornerRadiusChamfer","ExtendedPrimitiveInformation"] {
        for nested in [false,true] {
            let storage = "Footprint/"+family,entry = try libraryPropertiesBlock(["PRIMITIVEINDEX":"2","PRIMITIVEOBJECTID":"Pad","TYPE":"Mask","OPAQUE":"keep"])
            var file = baseline
            var body = Data(),count: UInt32 = 1
            if let stream = file.stream(storage+"/Data") { body = Data(file.bytes(of:stream)); count += 1; file = try CompoundFile(data:file.rebuilt(changing:[storage:nil])) }
            body += entry
            let changes: [String:Data?] = nested ? [storage+"/Header":libraryLE(count),storage+"/Data":body] : [storage:libraryLE(count)+body]
            let archive = try await EditableLibraryArchive(data:file.rebuilt(changing:changes),kind:.pcb),current = archive.original,itemID = current.order[0]
            var item = current.items[itemID]!,board = item.board!,padID = Array(board.pads.ids)[0],row = board.pads[padID]!
            if family == "CustomShapes" || family == "CornerRadiusChamfer" { row.top.sizeX += 10 }
            else { row.mask!.solder = 123; #expect(!board.maskIssues.isEmpty) }
            try board.pads.update(padID,to:row); item.board = board
            let unsafe = try LibraryEdit.replace(itemID,item).apply(to:current)
            #expect(throws:LibraryError.self) { try archive.preservingData(unsafe) }
            row = current.items[itemID]!.board!.pads[padID]!; row.designator = "Renamed pad"
            let renamed = try LibraryEdit.replaceObject(itemID,.pad(padID),.pad(row)).apply(to:current)
            try await archive.verify(archive.preservingData(renamed),against:renamed)
            let track = Array(current.items[itemID]!.board!.tracks.ids)[0]
            let removed = try LibraryEdit.delete(itemID,[.track(track)]).apply(to:current),saved = try CompoundFile(data:archive.preservingData(removed))
            try await archive.verify(saved.data,against:removed)
            let table = try LibraryPcbAuxiliary(saved,path:nested ? storage+"/Data" : storage)
            #expect(table.properties.last?["PRIMITIVEINDEX"] == "1"); #expect(table.properties.last?["OPAQUE"] == "keep")
            #expect((table.headerPath != nil) == nested)
        }
    }
}
@Test func libraryEditingGeneratedGuidsHaveWindowsUUIDLayoutAndReservedRandomUids() throws {
    let document = DocumentID(),registry = LibraryGeneratedIdentities(),other = LibraryGeneratedIdentities()
    let guid = registry.guid(document:document,kind:2,slot:1,existing:[])
    #expect(guid.count == 16); #expect(guid[7]>>4 == 4); #expect(guid[8]&0xC0 == 0x80)
    #expect(registry.guid(document:document,kind:2,slot:1,existing:[]) == guid)
    #expect(registry.guid(document:document,kind:2,slot:2,existing:[]) != guid)
    #expect(other.guid(document:document,kind:2,slot:1,existing:[]) != guid)
    let uid = registry.uid(document:document,kind:2,slot:1,existing:["ABCDEFGH"])
    #expect(uid.count == 8 && uid.utf8.allSatisfy { (65...90).contains($0) }); #expect(uid != "ABCDEFGH")
    #expect(registry.uid(document:document,kind:2,slot:1,existing:[]) == uid)
    #expect(registry.uid(document:document,kind:2,slot:2,existing:[]) != uid)
}
/// Editor-ux F6 review: the fixture with its pins' side streams replaced by `streams` (a side stream's entries, by pin index).
private func sideFixture(_ streams: [String:[(Int,Data)]]) async throws -> EditableLibraryArchive {
    var changes: [String:Data?] = [:]
    for (kind,entries) in streams {
        changes["Symbol/"+kind] = try entries.reduce(libraryPropertiesBlock(["HEADER":kind,"WEIGHT":String(entries.count)])) { try $0+libraryPinSideBlock(index:$1.0,compressed:libraryDeflate($1.1)) }
    }
    return try await EditableLibraryArchive(data:CompoundFile(data:LibraryFixture.schematic()).rebuilt(changing:changes),kind:.schematic)
}
private func unicodeEntry(_ text: String) -> Data { let bytes = text.data(using:.utf16LittleEndian)!; return libraryLE(UInt32(bytes.count))+bytes }
/// Editing one pin's custom text keeps another pin's opaque PinTextData entry (an unknown flag bit) as stored bytes.
@Test func libraryEditingPinTextKeepsAnotherPinsOpaqueEntry() async throws {
    let archive = try await sideFixture(["PinTextData":[(0,Data([0x10,1,0,0,0,0,0,0])),(1,Data([0x20,0]))]])
    let model = archive.original, id = model.order[0], pin = model.items[id]!.schematic!.drawingOrder[1]
    var node = model.items[id]!.schematic!.nodes[pin]!
    #expect(node.properties["NAME_CUSTOMCOLOR"] == "0")
    node.properties["NAME_CUSTOMCOLOR"] = "255"
    let edited = try LibraryEdit.replaceObject(id,.node(pin),.node(node)).apply(to:model)
    let bytes = try archive.preservingData(edited); try await archive.verify(bytes,against:edited)
    let before = try libraryPinSideEntries(libraryStream(archive.container,"Symbol/PinTextData")).1, after = try libraryPinSideEntries(libraryStream(CompoundFile(data:bytes),"Symbol/PinTextData")).1
    #expect(after.map(\.index) == [0,1] && after[1].raw == before[1].raw && after[0].raw != before[0].raw)
}
/// An opaque PinTextData entry before a valid one: the valid pin's custom text still loads and edits, the opaque bytes stay.
@Test func libraryEditingPinTextLoadsPastAnOpaqueEntry() async throws {
    let archive = try await sideFixture(["PinTextData":[(0,Data([0x20,0])),(1,Data([0x10,1,0,0,0,0,0,0]))]])
    let model = archive.original, id = model.order[0], pin = model.items[id]!.schematic!.drawingOrder[2]
    var node = model.items[id]!.schematic!.nodes[pin]!
    #expect(node.properties["NAME_CUSTOMCOLOR"] == "0")
    node.properties["NAME_CUSTOMCOLOR"] = "255"
    let edited = try LibraryEdit.replaceObject(id,.node(pin),.node(node)).apply(to:model)
    let bytes = try archive.preservingData(edited); try await archive.verify(bytes,against:edited)
    let before = try libraryPinSideEntries(libraryStream(archive.container,"Symbol/PinTextData")).1, after = try libraryPinSideEntries(libraryStream(CompoundFile(data:bytes),"Symbol/PinTextData")).1
    #expect(after.map(\.index) == [0,1] && after[0].raw == before[0].raw && after[1].raw != before[1].raw)
}
/// A fraction-only package length edit rewrites only that value: the stored key spelling, the token order, an unknown token and
/// untouched duplicate tokens stay, and the new fraction is appended.
@Test(arguments: ["|PinPackageLength=7|EXTRA=keep","|PinPackageLength=6|PinPackageLength=7|EXTRA=keep"])
func libraryEditingPinUnicodeEntryRewritesOnlyTheChangedValue(_ stored: String) async throws {
    let archive = try await sideFixture(["PinPackageLength":[(1,unicodeEntry(stored))]])
    let model = archive.original, id = model.order[0], pin = model.items[id]!.schematic!.drawingOrder[2]
    var node = model.items[id]!.schematic!.nodes[pin]!
    #expect(node.properties["PINPACKAGELENGTH"] == (stored.contains("=6|") ? "6" : "7"))   // the first duplicate wins (B1747)
    node.properties["PINPACKAGELENGTH_FRAC"] = "50000"
    let edited = try LibraryEdit.replaceObject(id,.node(pin),.node(node)).apply(to:model)
    let bytes = try archive.preservingData(edited); try await archive.verify(bytes,against:edited)
    let entry = try #require(SchematicLibrary.pinSideStream(libraryStream(CompoundFile(data:bytes),"Symbol/PinPackageLength")).first)
    #expect(entry.0 == 1 && entry.1 == unicodeEntry(stored+"|PINPACKAGELENGTH_FRAC=50000"))
}
/// Line style write rules, on the saved keys: a dashed line carries both keys; dash-dot is only in LINESTYLEEXT.
@Test func libraryEditingLineStylesFollowTheWriteRules() async throws {
    var archive = try await EditableLibraryArchive(data:LibraryFixture.schematic(),kind:.schematic)
    for (style,keys) in [(1,"|LINESTYLE=1|LINESTYLEEXT=1"),(3,"|LINESTYLEEXT=3")] {
        let model = archive.original, id = model.order[0], line = model.items[id]!.schematic!.drawingOrder[3]
        var node = model.items[id]!.schematic!.nodes[line]!; node.lineStyle = style
        let edited = try LibraryEdit.replaceObject(id,.node(line),.node(node)).apply(to:model)
        let bytes = try archive.preservingData(edited); try await archive.verify(bytes,against:edited)
        let reopened = try await EditableLibraryArchive(data:bytes,kind:.schematic)
        var cursor = LibraryCursor(try libraryStream(reopened.container,"Symbol/Data")), records: [Data] = []
        while cursor.offset < cursor.data.count { records.append(try cursor.propblock().payload) }
        let saved = SchematicDocument.properties(records[3]), styles = saved.filter { $0.key.hasPrefix("LINESTYLE") }
        #expect(styles.keys.sorted().map { "|\($0)=\(styles[$0]!)" }.joined() == keys)
        archive = reopened
    }
}

/// Editor-ux G1 offers enabled Mechanical 17+: such a record saves layer byte 72 (Mechanical 16) and the layer in its V7 field,
/// new or moved; a record too short for the field grows to hold it, keeping its bytes.
@Test func libraryEditingMechanical17AndAboveSaveTheirV7Layer() async throws {
    let archive = try await EditableLibraryArchive(data:LibraryFixture.pcb(),kind:.pcb), model = archive.original
    let id = model.order[0]; var item = model.items[id]!, b = item.board!
    let top = PcbLayer(0x0100_0001), mech1 = PcbLayer(0x0102_0001), mech20 = PcbLayer(0x0102_0014), mech21 = PcbLayer(0x0102_0015)
    let old = try #require(b.tracks.ids.first(where: { _ in true }))
    _ = b.tracks.append(.init(header:.init(layer:mech20),startX:100,startY:200,endX:300,endY:400,width:25))
    _ = b.tracks.append(.init(header:.init(layer:top),startX:100,startY:200,endX:300,endY:400,width:25))
    item.board = b; let edited = try LibraryEdit.replace(id,item).apply(to:model)
    let saved = try archive.preservingData(edited)
    try await archive.verify(saved,against:edited)
    let reopened = try await EditableLibraryArchive(data:saved,kind:.pcb), again = reopened.original
    let againID = again.order[0]; var moved = try #require(again.items[againID]?.board)
    func track(_ layer: PcbLayer) throws -> TrackID { try #require(moved.tracks.ids.first { moved.tracks[$0]!.header.layer == layer && moved.tracks[$0]!.width == 25 }) }
    for (track,layer) in [(try track(mech20),mech1),(try track(top),mech21)] { var t = moved.tracks[track]!; t.header.layer = layer; try moved.tracks.update(track,to:t) }
    var next = again.items[againID]!; next.board = moved; let swapped = try LibraryEdit.replace(againID,next).apply(to:again)
    try await reopened.verify(reopened.preservingData(swapped),against:swapped)
    var short = model.items[id]!.board!, legacy = short.tracks[old]!; legacy.header.layer = mech20; try short.tracks.update(old,to:legacy)
    item.board = short; let grown = try LibraryEdit.replace(id,item).apply(to:model), bytes = try archive.preservingData(grown)
    try await archive.verify(bytes,against:grown)
    let upgraded = try await EditableLibraryArchive(data:bytes,kind:.pcb).original
    let grownBoard = try #require(upgraded.items[upgraded.order[0]]?.board)
    #expect(grownBoard.tracks.ids.compactMap { grownBoard.tracks[$0] }.contains { $0.width == 50 && $0.header.layer == mech20 })
}

/// A 226-byte text (no V7 field, its string block next) moves to Bottom or Mechanical 20 without touching the string block.
@Test func libraryEditingA226ByteTextKeepsItsStringBlock() async throws {
    let archive = try await EditableLibraryArchive(data:LibraryFixture.pcb(textLength:226),kind:.pcb), model = archive.original
    let id = model.order[0]
    for layer in [PcbLayer(0x0100_FFFF),PcbLayer(0x0102_0014)] {
        var item = model.items[id]!, b = item.board!, text = try #require(b.texts.ids.first(where: { _ in true }))
        var row = b.texts[text]!; row.header.layer = layer; try b.texts.update(text,to:row); item.board = b
        let edited = try LibraryEdit.replace(id,item).apply(to:model), bytes = try archive.preservingData(edited)
        try await archive.verify(bytes,against:edited)
        let saved = try await EditableLibraryArchive(data:bytes,kind:.pcb).original, board = try #require(saved.items[saved.order[0]]?.board)
        let again = try #require(board.texts.ids.first(where: { _ in true }).flatMap { board.texts[$0] })
        #expect(again.header.layer == layer && again.text == row.text)
    }
}

/// Editor-ux I5: a text's `shortRecord` comes from its saved record (under 226 bytes): a scripted edit (JSON, which does not
/// carry it) keeps the flag, so the short record saves, reopens short and keeps its other bytes; a new text has a full record.
@Test func aScriptedTextEditKeepsItsShortRecordFlag() async throws {
    let archive = try await EditableLibraryArchive(data:LibraryFixture.pcb(textLength:200),kind:.pcb), model = archive.original
    let id = model.order[0], b = model.items[id]!.board!, text = try #require(b.texts.ids.first(where: { _ in true }))
    var row = b.texts[text]!; #expect(row.shortRecord)
    row.x += 500; row.shortRecord = false; let json = try JSONDecoder().decode(LibraryPrimitive.self,from:JSONEncoder().encode(LibraryPrimitive.text(row)))
    let edited = try LibraryEdit.replaceObject(id,.text(text),json).apply(to:model), bytes = try archive.preservingData(edited)
    try await archive.verify(bytes,against:edited)
    let saved = try await EditableLibraryArchive(data:bytes,kind:.pcb).original, board = try #require(saved.items[saved.order[0]]?.board), again = try #require(board.texts.ids.first(where: { _ in true }).flatMap { board.texts[$0] })
    row.shortRecord = true; #expect(edited.items[id]!.board!.texts[text] == row && again == row)
    // Only the X field (record offset 13, after its type and length) changed.
    func record(_ data: Data) throws -> [UInt8] {
        let d = [UInt8](try libraryStream(CompoundFile(data:data),"Footprint/Data")), at = try #require(d.indices.first { d[$0] == 5 && d[($0+1)...].starts(with:[200,0,0,0]) })
        return Array(d[at..<at+205])
    }
    let (before,after) = (try record(LibraryFixture.pcb(textLength:200)),try record(bytes))
    #expect(before.indices.filter { before[$0] != after[$0] }.allSatisfy { (18..<22).contains($0) })
    let added = try LibraryEdit.insertObject(id,.text(row)).apply(to:model).items[id]!.board!.texts
    #expect(added.count == 2 && added.ids.compactMap { added[$0] }.map(\.shortRecord) == [true,false])
}

/// Editor-ux G6: a library's stored snap grid (PcbLib `SNAPGRIDSIZE` ticks, SchLib `SnapGridSize` + `_Frac` in 10 mil) opens the
/// tab; a library without one leaves the Settings default.
@Test func libraryArchivesReadTheirStoredSnapGrid() async throws {
    #expect(try await EditableLibraryArchive(data:LibraryFixture.pcb(snapGrid:"9842.519685"),kind:.pcb).original.snapGrid == 9842.519685)
    #expect(try await EditableLibraryArchive(data:LibraryFixture.pcb(),kind:.pcb).original.snapGrid == nil)
    #expect(try await EditableLibraryArchive(data:LibraryFixture.schematic(header:"|SNAPGRIDSIZE=5|SNAPGRIDSIZE_FRAC=50"),kind:.schematic).original.snapGrid == 500_050)
    #expect(try await EditableLibraryArchive(data:LibraryFixture.schematic(),kind:.schematic).original.snapGrid == nil)
}

@Test func libraryPinParameterEditsKeepNativeSchemaAndExactUneditedBytes() async throws {
    let archive = try await EditableLibraryArchive(data: LibraryFixture.schematic(), kind: .schematic)
    let original = archive.original, itemID = original.order[0], item = try #require(original.items[itemID])
    let sheet = try #require(item.schematic)
    let id = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .parameter })
    var parameter = try #require(sheet.nodes[id]); let pin = try #require(parameter.parent)
    #expect(sheet.nodes[pin]?.record == .pin)
    parameter.content = .text("edited"); parameter.properties["TEXT"] = "edited"
    let edited = try LibraryEdit.replaceObject(itemID, .node(id), .node(parameter)).apply(to: original)
    let bytes = try archive.preservingData(edited)
    try await archive.verify(bytes, against: edited)
    let reopened = try SchematicLibrary(data: bytes).symbol(named: item.name, preservingRoot: true).schematic
    let savedParameter = try #require(reopened.drawingOrder.first { reopened.nodes[$0]?.record == .parameter })
    #expect(reopened.nodes[savedParameter]?.content == .text("edited"))
    #expect(reopened.nodes[savedParameter]?.parent.flatMap { reopened.nodes[$0]?.record } == .pin)
    func blocks(_ file: CompoundFile, _ path: String) throws -> [Data] {
        let data = try libraryStream(file, path); var cursor = LibraryCursor(data), result: [Data] = []
        while cursor.offset < data.count { let block = try cursor.propblock(); result.append(Data(data[block.range])) }
        return result
    }
    let before = try blocks(archive.container, item.storage + "/Data"), after = try blocks(CompoundFile(data: bytes), item.storage + "/Data")
    #expect(before.count == after.count)
    for i in before.indices {
        if i == sheet.drawingOrder.firstIndex(of: id) { #expect(after[i] == (try libraryEditedBlock(before[i], ["TEXT": "edited"]))) }
        else { #expect(after[i] == before[i]) }
    }
    let nativeURL = Corpus.root.appending(path: "einsy-rambo/design/libraries/murata-filter.SCHLIB")
    guard FileManager.default.fileExists(atPath: nativeURL.path) else { try Test.cancel("Native parameter-schema corpus missing") }
    let native = try CompoundFile(data: Data(contentsOf: nativeURL))
    var nativeParameters: [Data] = []
    for stream in native.streams where stream.path.hasSuffix("/Data") {
        for block in try blocks(native, stream.path) where block[3] == 0 {
            if try libraryProperties(block)["RECORD"] == "41" { nativeParameters.append(block) }
        }
    }
    let required: Set<String> = ["RECORD", "NAME", "TEXT"]
    let observed = try #require(nativeParameters.first { required.isSubset(of: Set((try? libraryProperties($0).keys.map { $0 }) ?? [])) })
    let emitted = after[try #require(sheet.drawingOrder.firstIndex(of: id))]
    #expect(emitted[3] == observed[3] && emitted.last == observed.last)
    #expect(required.isSubset(of: Set(try libraryProperties(observed).keys)))
    #expect(required.isSubset(of: Set(try libraryProperties(emitted).keys)))
    // Native root parameters can omit OWNERINDEX; a pin parameter must name its pin explicitly.
    #expect(try libraryProperties(emitted)["OWNERINDEX"] == String(try #require(sheet.drawingOrder.firstIndex(of: pin))))
}
@Test func libraryIndexInSheetIsOmittedAtZeroAndUntouchedRecordsKeepTheirBytes() async throws {
    func blocks(_ file: CompoundFile, _ path: String) throws -> [Data] {
        let data = try libraryStream(file, path); var cursor = LibraryCursor(data), result: [Data] = []
        while cursor.offset < data.count { let block = try cursor.propblock(); result.append(Data(data[block.range])) }
        return result
    }
    let archive = try await EditableLibraryArchive(data: LibraryFixture.schematic(), kind: .schematic)
    var model = try LibraryEdit.add(archive.newItem(named: "New symbol", in: archive.original)).apply(to: archive.original)
    let newID = model.order.last!
    for text in ["First", "Second"] { model = try LibraryEdit.insertObject(newID, .node(.init(recordKind: SchematicRecord.label.rawValue, content: .text(text)))).apply(to: model) }
    let bytes = try archive.preservingData(model); try await archive.verify(bytes, against: model)
    let records = try blocks(CompoundFile(data: bytes), model.items[newID]!.storage + "/Data").map(libraryProperties)
    #expect(records[1]["INDEXINSHEET"] == nil); #expect(records[2]["INDEXINSHEET"] == "1")
    // a structural edit of a native symbol leaves a record whose index is 0 byte-identical.
    let url = Corpus.root.appending(path: "einsy-rambo/design/libraries/murata-filter.SCHLIB")
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("murata-filter.SCHLIB corpus missing") }
    let native = try await EditableLibraryArchive(data: Data(contentsOf: url), kind: .schematic)
    let id = try #require(native.original.order.first { native.original.items[$0]!.name == "NFM3DC" }), storage = native.original.items[id]!.storage
    let edited = try LibraryEdit.insertObject(id, .node(.init(recordKind: SchematicRecord.label.rawValue, content: .text("Added")))).apply(to: native.original)
    let saved = try native.preservingData(edited); try await native.verify(saved, against: edited)
    let before = try blocks(native.container, storage + "/Data"), after = try blocks(CompoundFile(data: saved), storage + "/Data")
    // The new record goes before the trailing implementation tree (B213): everything before it keeps its bytes; the tree behind it
    // keeps its properties except the owner/sheet indices its shifted position changes.
    let at = try #require(before.indices.first { after[$0] != before[$0] })
    #expect(after.count == before.count + 1); #expect(try libraryProperties(after[at])["TEXT"] == "Added")
    #expect(Array(after.prefix(at)) == Array(before.prefix(at)))
    for i in at..<before.count {
        if before[i][3] == 1 { #expect(after[i + 1] == before[i]); continue }
        let skipped: Set<String> = ["OWNERINDEX", "INDEXINSHEET"]
        #expect(try libraryProperties(before[i]).filter { !skipped.contains($0.key) } == libraryProperties(after[i + 1]).filter { !skipped.contains($0.key) })
    }
}
@Test func libraryRenamedAndNewFootprintsTakeTheirNamesStorage() async throws {
    func sectionKeys(_ bytes: Data) throws -> [(String, String)] {
        var cursor = LibraryCursor(try libraryStream(CompoundFile(data: bytes), "SectionKeys")), result: [(String, String)] = []
        for _ in 0..<(try cursor.u32()) { result.append((try cursor.nameBlock(), try cursor.nameBlock())) }
        return result
    }
    let created = try await EditableLibraryArchive.newLibrary(kind: .pcb)
    #expect(try sectionKeys(created.container.data).isEmpty)   // no identity entry for PCBComponent_1
    let archive = try await EditableLibraryArchive(data: LibraryFixture.pcb(), kind: .pcb), id = archive.original.order[0]
    let renamed = try LibraryEdit.rename(id, "Renamed footprint").apply(to: archive.original)
    let bytes = try archive.preservingData(renamed); try await archive.verify(bytes, against: renamed)
    let saved = try CompoundFile(data: bytes)
    #expect(try PcbLibrary(data: bytes).items.map(\.storage) == ["Renamed footprint"])
    #expect(!saved.entries.contains { $0.path.hasPrefix("Footprint") }); #expect(try sectionKeys(bytes).isEmpty)
    for leaf in ["Header", "WideStrings", "PrimitiveGuids/Data", "UniqueIDPrimitiveInformation/Data"] {
        #expect(try libraryStream(saved, "Renamed footprint/" + leaf) == libraryStream(archive.container, "Footprint/" + leaf))
    }
    // A new item renamed before saving moves too; a long name is truncated and mapped; a short name whose storage survives is refused.
    let long = "A footprint name longer than 31 units"
    var model = try LibraryEdit.add(archive.newItem(named: "Draft", in: renamed)).apply(to: renamed)
    model = try LibraryEdit.rename(model.order[1], long).apply(to: model)
    let mixed = try archive.preservingData(model); try await archive.verify(mixed, against: model)
    let truncated = String(long.prefix(31))
    #expect(try PcbLibrary(data: mixed).items.map(\.storage) == ["Renamed footprint", truncated])
    #expect(try sectionKeys(mixed).map { "\($0.0)>\($0.1)" } == ["\(long)>\(truncated)"])
    #expect(throws: LibraryError.self) { try archive.preservingData(LibraryEdit.rename(id, "FutureRoot").apply(to: archive.original)) }
    // Verification compares the SectionKeys table and the moved opaque streams before moving storages back.
    let dropped = try CompoundFile(data: mixed).rebuilt(changing: ["SectionKeys": Data([0, 0, 0, 0])])
    await #expect(throws: LibraryError.self) { try await archive.verify(dropped, against: model) }
    let opaque = try await EditableLibraryArchive(data: LibraryFixture.pcb(opaqueDependency: true), kind: .pcb)
    let moved = try LibraryEdit.rename(opaque.original.order[0], "Moved").apply(to: opaque.original)
    let movedBytes = try opaque.preservingData(moved); try await opaque.verify(movedBytes, against: moved)
    #expect(try libraryStream(CompoundFile(data: movedBytes), "Moved/UnrecognisedGeometry") == Data([1, 2, 3]))
    let altered = try CompoundFile(data: movedBytes).rebuilt(changing: ["Moved/UnrecognisedGeometry": Data([1, 2, 4])])
    await #expect(throws: LibraryError.self) { try await opaque.verify(altered, against: moved) }
    let parameters = try libraryEditedBlock(libraryStream(CompoundFile(data: movedBytes), "Moved/Parameters"), ["UNKNOWN_PARAMETER": nil] as [String: String?])
    let stripped = try CompoundFile(data: movedBytes).rebuilt(changing: ["Moved/Parameters": parameters])
    await #expect(throws: LibraryError.self) { try await opaque.verify(stripped, against: moved) }
    let generated = try LibraryEdit.rename(created.original.order[0], "Generated").apply(to: created.original)
    let generatedBytes = try created.preservingData(generated); try await created.verify(generatedBytes, against: generated)
    let withoutGUID = try libraryEditedBlock(libraryStream(CompoundFile(data: generatedBytes), "Generated/Parameters"), ["ITEMGUID": nil] as [String: String?])
    await #expect(throws: LibraryError.self) { try await created.verify(CompoundFile(data: generatedBytes).rebuilt(changing: ["Generated/Parameters": withoutGUID]), against: generated) }
}
@Test func libraryFootprintStoragesFreedByDeletesAndSwapsAreReused() async throws {
    let base = try await EditableLibraryArchive(data: LibraryFixture.pcb(), kind: .pcb)
    let two = try LibraryEdit.add(base.newItem(named: "Other", in: base.original)).apply(to: base.original)
    let archive = try await EditableLibraryArchive(data: base.preservingData(two), kind: .pcb)
    let (a, b) = (archive.original.order[0], archive.original.order[1])
    func save(_ model: EditableLibrary) async throws -> Data { let bytes = try archive.preservingData(model); try await archive.verify(bytes, against: model); return bytes }
    let reused = try await save(LibraryEdit.rename(a, "Other").apply(to: LibraryEdit.remove(b).apply(to: archive.original)))
    #expect(try PcbLibrary(data: reused).items.map(\.storage) == ["Other"])
    #expect(try libraryStream(CompoundFile(data: reused), "Other/WideStrings") == libraryStream(archive.container, "Footprint/WideStrings"))
    var swap = try LibraryEdit.rename(a, "Temporary").apply(to: archive.original)
    swap = try LibraryEdit.rename(a, "Other").apply(to: LibraryEdit.rename(b, "Footprint").apply(to: swap))
    let swapped = try await save(swap)
    #expect(try PcbLibrary(data: swapped).items.map(\.storage) == ["Other", "Footprint"])
    let file = try CompoundFile(data: swapped)
    #expect(try libraryStream(file, "Other/WideStrings") == libraryStream(archive.container, "Footprint/WideStrings"))
    #expect(try libraryStream(file, "Footprint/Header") == libraryStream(archive.container, "Other/Header"))
}

/// DF-75: a masked track reshaped while the edit adds a track derived from it (`insertObject(like:)`, its copied template
/// registered) saves: the reshaped track keeps its entry, the derived one owns a clone at its own index, a new track not derived
/// from it owns none, the text keeps its entry; untouched records and streams stay byte-identical.
@Test func libraryMaskedTrackReshapeClonesItsSideTableEntryToDerivedTracks() async throws {
    let data = LibraryFixture.pcb(maskedTrack: true), archive = try await EditableLibraryArchive(data: data, kind: .pcb), model = archive.original
    let id = model.order[0], trackID = Array(model.items[id]!.board!.tracks.ids)[0]
    var item = model.items[id]!
    item.copiedPrimitives[.track(trackID)] = try #require(archive.selectionSource(item: id, in: model, objects: [.track(trackID)]).copiedPrimitives[.track(trackID)])
    var reshaped = item.board!.tracks[trackID]!; (reshaped.endX, reshaped.endY) = (500_000, 0)
    var piece = reshaped; (piece.startX, piece.startY, piece.endX, piece.endY) = (500_000, 0, 500_000, 500_000)
    var plain = piece; plain.startX = 900_000
    var edited = model
    for edit in [LibraryEdit.replace(id, item), .replaceObject(id, .track(trackID), .track(reshaped)),
                 .insertObject(id, .track(piece), like: trackID), .insertObject(id, .track(plain))] { edited = try edit.apply(to: edited) }
    let tracks = Array(edited.items[id]!.board!.tracks.ids)
    #expect(tracks.count == 3 && edited.items[id]!.copiedPrimitives[.track(tracks[1])] == item.copiedPrimitives[.track(trackID)])
    #expect(edited.items[id]!.copiedPrimitives[.track(tracks[2])] == nil)
    // An undo snapshot of the edit retains both templates (the source's and the derived track's).
    let template = item.copiedPrimitives[.track(trackID)]!
    #expect(edited.historyCost(comparedTo: model) >= 2 * (template.bytes.count + template.auxiliary.values.map(\.count).reduce(0, +)))
    let bytes = try archive.preservingData(edited); try await archive.verify(bytes, against: edited)
    let saved = try CompoundFile(data: bytes), original = try CompoundFile(data: data)
    let path = "Footprint/ExtendedPrimitiveInformation/Data"
    let before = try LibraryPcbAuxiliary(original, path: path), after = try LibraryPcbAuxiliary(saved, path: path)
    // Records: 0 the reshaped track, 1 the text, 2 the derived track, 3 the plain one.
    #expect(after.properties.map { $0["PRIMITIVEINDEX"] } == ["0", "1", "2"])
    #expect(after.data[after.records[0]] == before.data[before.records[0]] && after.data[after.records[1]] == before.data[before.records[1]])
    var clone = after.properties[2]; clone["PRIMITIVEINDEX"] = "0"
    #expect(clone == before.properties[0] && clone["SOLDERMASKEXPANSION_MANUAL"] == "4mil")
    let changed: Set<String> = ["Footprint/Data", "Footprint/Header", path, "Footprint/ExtendedPrimitiveInformation/Header",
                                "Footprint/PrimitiveGuids/Data", "Footprint/PrimitiveGuids/Header"]
    #expect(Set(saved.streams.map(\.path)) == Set(original.streams.map(\.path)))
    for stream in original.streams where !changed.contains(stream.path) {
        #expect(try libraryStream(saved, stream.path) == libraryStream(original, stream.path), "\(stream.path)")
    }
    let reopened = try await PcbLibrary(data: bytes).footprint(named: "Footprint"), old = try await PcbLibrary(data: data).footprint(named: "Footprint")
    #expect(reopened.board.tracks.ids.compactMap { reopened.board.tracks[$0] } == tracks.compactMap { edited.items[id]!.board!.tracks[$0] })
    func text(_ footprint: PcbLibraryFootprint) -> Data {
        let source = footprint.board.texts.source(of: Array(footprint.board.texts.ids)[0])!
        return footprint.source.streams[Int(source.stream)].bytes.withUnsafeBytes { Data($0[source.range]) }
    }
    #expect(text(reopened) == text(old))
}

/// Footprint text outside Windows-1252: plain values with `?` for the rest plus `UNICODE__` twins in Parameters,
/// the plain name in `Library/Data`, the Data head and the storage; Windows-1252 text keeps the bytes the writer gave it before.
@Test func libraryFootprintNamesOutsideWindows1252SaveWithUnicodeTwins() async throws {
    let name = "R\u{E9}sistance-\u{3A9}", description = "C\u{E2}ble \u{3A9}", ansi = "R\u{E9}sistance"
    func charlist(_ s: String) -> String { s.utf16.map(String.init).joined(separator: ",") }
    func stream(_ bytes: Data, _ path: String) throws -> Data { try libraryStream(CompoundFile(data: bytes), path) }
    func save(_ archive: EditableLibraryArchive, _ model: EditableLibrary) async throws -> Data {
        let bytes = try archive.preservingData(model); try await archive.verify(bytes, against: model); return bytes
    }
    let archive = try await EditableLibraryArchive(data: LibraryFixture.pcb(), kind: .pcb), id = archive.original.order[0]
    // Created.
    var item = try archive.newItem(named: name, in: archive.original); item.description = description
    let created = try await save(archive, LibraryEdit.add(item).apply(to: archive.original))
    let library = try PcbLibrary(data: created), footprint = try #require(library.items.last)
    #expect(footprint.name == name && footprint.description == description && footprint.storage == "R\u{E9}sistance-_")
    #expect(try await library.footprint(named: name).name == name)
    let parameters = try stream(created, "R\u{E9}sistance-_/Parameters")
    #expect(parameters.range(of: Data("|PATTERN=R".utf8) + [0xE9] + Data("sistance-?|".utf8)) != nil)
    #expect(parameters.range(of: Data("|DESCRIPTION=C".utf8) + [0xE2] + Data("ble ?|".utf8)) != nil)
    #expect(parameters.range(of: Data("|UNICODE=EXISTS|UNICODE__PATTERN=\(charlist(name))|UNICODE__DESCRIPTION=\(charlist(description))\0".utf8)) != nil)
    let plainBlock = Data([13, 0, 0, 0, 12, 0x52, 0xE9]) + Data("sistance-?".utf8)
    #expect(try stream(created, "Library/Data").range(of: plainBlock) != nil)
    #expect(try stream(created, "R\u{E9}sistance-_/Data").prefix(17) == plainBlock)
    // A created Windows-1252 name and description: the Parameters the writer built before (no twin).
    var plain = try archive.newItem(named: ansi, in: archive.original); plain.description = "C\u{E2}ble"
    let plainBytes = try await save(archive, LibraryEdit.add(plain).apply(to: archive.original))
    #expect(try stream(plainBytes, ansi + "/Parameters") == libraryCreationProperties([("PATTERN", ansi), ("HEIGHT", footprintMils(plain.height) + "mil"), ("DESCRIPTION", "C\u{E2}ble"), ("ITEMGUID", ""), ("REVISIONGUID", "")]))
    // Renamed to it, saved, reopened and renamed back: the streams of a direct Windows-1252 rename, byte for byte.
    let direct = try await save(archive, LibraryEdit.rename(id, ansi).apply(to: archive.original))
    #expect(try stream(direct, ansi + "/Parameters") == libraryEditedBlock(stream(LibraryFixture.pcb(), "Footprint/Parameters"), ["PATTERN": ansi, "UNICODE__PATTERN": nil, "UNICODE": nil] as [String: String?]))
    let wide = try await save(archive, LibraryEdit.rename(id, name).apply(to: archive.original))
    #expect(try PcbLibrary(data: wide).items.map(\.name) == [name])
    #expect(String(decoding: try stream(wide, "R\u{E9}sistance-_/Parameters"), as: UTF8.self).contains("|UNICODE=EXISTS|UNICODE__PATTERN=\(charlist(name))"))
    let reopened = try await EditableLibraryArchive(data: wide, kind: .pcb)
    let back = try await save(reopened, LibraryEdit.rename(reopened.original.order[0], ansi).apply(to: reopened.original))
    for path in ["Library/Data", "SectionKeys", "Library/ComponentParamsTOC/Data"] + ["Parameters", "Data", "Header", "WideStrings"].map({ ansi + "/" + $0 }) {
        #expect(try stream(back, path) == stream(direct, path), "\(path)")
    }
    // Two names spelled alike in Windows-1252 would resolve to one storage: refused.
    var model = try LibraryEdit.add(archive.newItem(named: "R\u{3A9}1", in: archive.original)).apply(to: archive.original)
    model = try LibraryEdit.add(archive.newItem(named: "R\u{3A3}1", in: model)).apply(to: model)
    do { _ = try archive.preservingData(model); Issue.record("Colliding plain names saved") } catch { #expect("\(error)".contains("both save as") && "\(error)".contains("R?1")) }
    // The IntLib compiler finds the footprint by its Unicode name (DF-17).
    func prop(_ text: String) -> Data { let bytes = Data(text.utf8) + [0]; return libraryLE(UInt32(bytes.count)) + bytes }
    let records = ["|RECORD=1|LIBREFERENCE=R1|PARTCOUNT=2", "|RECORD=2|OWNERINDEX=0|OWNERPARTID=1", "|RECORD=2|OWNERINDEX=0|OWNERPARTID=1|OWNERPARTDISPLAYMODE=1",
                   "|RECORD=44", "|RECORD=45|OWNERINDEX=3|%UTF8%MODELNAME=\(name)|MODELTYPE=PCBLIB|ISCURRENT=T"]
    let sch = try CompoundFile.creating(streams: ["FileHeader": prop("|HEADER=Protel for Windows - Schematic Library Editor Binary File Version 5.0|COMPCOUNT=1|LIBREF0=R1|PARTCOUNT0=2"),
                                                  "R1/Data": records.reduce(Data()) { $0 + prop($1) }])
    let output = try IntegratedLibraryCompiler.compile(schematicLibraries: [.init(data: sch, path: "A.SchLib")], pcbLibraries: [.init(data: created, path: "B.PcbLib")])
    #expect(!output.problems.contains { $0.contains("is in no PcbLib") }, "\(output.problems)")
    #expect(output.library.components.first?.models.map(\.name) == [name])
}
