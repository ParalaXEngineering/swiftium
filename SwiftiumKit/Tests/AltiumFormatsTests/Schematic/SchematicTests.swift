import Foundation
import Testing
import AltiumContainer
import SwiftiumModel
import SwiftiumTestSupport
@testable import AltiumFormats

@Test func schematicCoordinatesOwnershipUnicodeAndOpaqueSource() throws {
    let data = schematicFixture([
        "|RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial",
        "|RECORD=1|CURRENTPARTID=2|LIBREFERENCE=IC",
        "|RECORD=13|OWNERINDEX=1|OWNERPARTID=2|LOCATION.X=-2|LOCATION.X_FRAC=100001|CORNER.X=3|MYSTERY=raw",
        "|RECORD=41|OWNERINDEX=1|ISHIDDEN=T|TEXT=ANSI|%UTF8%TEXT=résumé",
        "|RECORD=999|OWNERINDEX=0|ODD=kept"
    ])
    let doc = try SchematicDocument(data:data), ids = Array(doc.schematic.nodes.ids)
    #expect(doc.originalData == data && doc.preservingData() == data)
    #expect(doc.streams.first(where:{$0.path == "Mystery"})?.data == Data([1,4,9,16]))
    #expect(ids.count == 5)
    #expect(doc.schematic.nodes[ids[2]]?.location.x == -99999)
    #expect(doc.schematic.nodes[ids[2]]?.parent == ids[1])
    #expect(doc.schematic.nodes[ids[3]]?.content == .text("résumé"))
    #expect(doc.schematic.nodes[ids[4]]?.properties["ODD"] == "kept")
    #expect(doc.problems.isEmpty)
}
/// B1747: a duplicate key keeps its first value; the `%UTF8%` twin beats its ANSI key in either order;
/// an edit of a duplicated key replaces every occurrence, so the saved record reads the new value.
@Test func schematicDuplicateKeyFirstWinsAndEditsReplaceBoth() throws {
    func p(_ s: String) -> [String:String] { SchematicDocument.properties(Data(s.utf8)) }
    #expect(p("|TEXT=AMQIO04A|TEXT=AMQIO04B|")["TEXT"] == "AMQIO04A")
    #expect(p("|TEXT=A|%UTF8%TEXT=é|TEXT=B|")["TEXT"] == "é")
    #expect(p("|%UTF8%TEXT=é|TEXT=A|%UTF8%TEXT=è|")["TEXT"] == "é")
    let document = try SchematicDocument(data:schematicFixture(["|RECORD=31", "|RECORD=4|TEXT=AMQIO04A|TEXT=AMQIO04B"]))
    let id = Array(document.schematic.nodes.ids)[1]
    #expect(document.schematic.nodes[id]?.content == .text("AMQIO04A"))
    var sheet = document.schematic, label = sheet.nodes[id]!
    label.content = .text("C"); try sheet.nodes.update(id,to:label)
    let saved = try document.preservingData(sheet), reopened = try SchematicDocument(data:saved)
    #expect(reopened.schematic.nodes[Array(reopened.schematic.nodes.ids)[1]]?.content == .text("C") && reopened.problems.isEmpty)
    let file = try CompoundFile(data:saved), main = file.bytes(of:file.stream("FileHeader")!)
    #expect(main.range(of:Data("AMQIO04".utf8)) == nil)
}
@Test func schematicASCIIContinuesAndRestartsAdditionalIndices() throws {
    let text = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2
    |RECORD=31
    |RECORD=4|TEXT=Long|>
    label
    |HEADER=Icon storage
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2
    |RECORD=215|LOCATION.X=50|XSIZE=30|YSIZE=20
    |RECORD=217|OWNERINDEXADDITIONALLIST=T|TEXT=Harness
    """
    let data = Data(text.utf8), doc = try SchematicDocument(data:data), ids = Array(doc.schematic.nodes.ids)
    #expect(doc.originalData == data && doc.isASCII)
    #expect(doc.schematic.nodes[ids[1]]?.content == .text("Longlabel"))
    #expect(doc.schematic.nodes[ids[3]]?.parent == ids[2])
}
@Test func schematicRejectsDamageAndBoundsOwnerCycles() throws {
    #expect(throws:SchematicError.self) { try SchematicDocument(data:Data("garbage".utf8)) }
    let doc = try SchematicDocument(data:schematicFixture([
        "|RECORD=31", "|RECORD=4|OWNERINDEX=2|TEXT=A", "|RECORD=4|OWNERINDEX=1|TEXT=B",
        "|RECORD=27|LOCATIONCOUNT=2147483647", "|RECORD=13|LOCATION.X=9223372036854775807"
    ]))
    #expect(doc.problems.count >= 3)
    let ids = Array(doc.schematic.nodes.ids)
    #expect(doc.schematic.nodes[ids[1]]?.parent == nil)
    #expect(doc.schematic.nodes[ids[3]]?.content == .unsupported)
    #expect(doc.schematic.nodes[ids[4]]?.content == .unsupported)
}
@Test func typedSchematicPinHotspotElectricalTypeAndParameterOwnership() throws {
    let data = schematicFixture([
        "|RECORD=31",
        "|RECORD=1|CURRENTPARTID=2|PARTCOUNT=3|UNIQUEID=ABC|LIBREFERENCE=IC",
        "|RECORD=34|OWNERINDEX=1|NAME=Designator|TEXT=U6",
        "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT==Value",
        "|RECORD=41|OWNERINDEX=1|NAME=Value|TEXT=STM32",
        "|RECORD=2|OWNERINDEX=1|LOCATION.X=10|LOCATION.Y=20|PINLENGTH=3|PINCONGLOMERATE=57|ELECTRICAL=7|NAME=VDD|DESIGNATOR=5",
        "|RECORD=41|OWNERINDEX=5|NAME=PinParam|TEXT=x|ISHIDDEN=T",
        "|RECORD=41|NAME=Rev|TEXT=B"
    ])
    let sheet = try SchematicDocument(data: data).schematic, typed = SchematicObjects(sheet), ids = Array(sheet.nodes.ids)
    let pin = try #require(sheet.all(SchematicPin.init).first)
    #expect(pin.owner == ids[1] && pin.orientation == 1 && !pin.hidden && pin.electrical == .power && pin.designator == "5")
    #expect(pin.location == .init(x: 1_000_000, y: 2_000_000) && pin.hotspot == .init(x: 1_000_000, y: 2_300_000))
    let part = try #require(typed.component(ids[1]))
    #expect(part.designator == "U6B" && part.reference == "U6" && part.comment == "STM32" && part.uniqueID == "ABC")
    #expect(part.parameters.map(\.name) == ["Comment", "Value"])
    #expect(typed.parameters(of: pin.id).map { [$0.name, $0.value] } == [["PinParam", "x"]] && typed.parameters(of: pin.id)[0].hidden)
    #expect(typed.parameters(of: ids[0]).map(\.name) == ["Rev"])
    #expect(typed.resolve("=Rev", owner: pin.id) == "B" && typed.resolve("=Missing", owner: pin.id) == nil)
}

/// Retrying linked images (access changed) charges the images already loaded against the 64 MiB input budget: five 16 MiB
/// images load four, and retries never load the fifth.
@Test func linkedImageRetriesStayWithinTheInputBudget() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let image = Data(count: 16 * 1024 * 1024)
    for i in 0..<5 { try image.write(to: folder.appending(path: "I\(i).png")) }
    let records = (0..<5).map { "|RECORD=30|LOCATION.X=\($0 * 100)|LOCATION.Y=0|CORNER.X=\($0 * 100 + 50)|CORNER.Y=50|FILENAME=I\($0).png" }
    let text = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=6\n|RECORD=31\n" + records.joined(separator: "\n") + "\n"
    let source = folder.appending(path: "S.SchDoc")
    var document = try SchematicDocument(data: Data(text.utf8), sourceURL: source)
    func retained(_ d: SchematicDocument) -> Int { d.schematic.imageAssets.values.reduce(0) { $0 + $1.count } }
    #expect(document.schematic.imageAssets.count == 4 && retained(document) == 64 * 1024 * 1024)
    for _ in 0..<2 {
        document = document.reloadingLinkedImages(sourceURL: source)
        #expect(retained(document) <= 64 * 1024 * 1024 && document.schematic.imageAssets.count == 4)
        #expect(document.schematic.imageProblems.count == 1)
    }
}

/// H1 (E2.5): removing, appending and editing records renumbers OWNERINDEX in both lists and WEIGHT; other streams are kept.
@Test func schematicWriterRenumbersOwnersAcrossBothLists() throws {
    let data = schematicFixture([
        "|RECORD=31",
        "|RECORD=4|TEXT=gone",
        "|RECORD=1|LIBREFERENCE=IC",
        "|RECORD=41|OWNERINDEX=2|NAME=Value|TEXT=1k",
        "|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=0|X2=10|Y2=0|UNKNOWN=kept"
    ],additional:[
        "|RECORD=215|LOCATION.X=50|XSIZE=30|YSIZE=20",
        "|RECORD=216|OWNERINDEXADDITIONALLIST=T|NAME=A",
        "|RECORD=215|LOCATION.X=90|XSIZE=30|YSIZE=20",
        "|RECORD=216|OWNERINDEXADDITIONALLIST=T|OWNERINDEX=2|NAME=B"
    ])
    let document = try SchematicDocument(data:data), ids = Array(document.schematic.nodes.ids)
    #expect(try document.preservingData(document.schematic) == data)
    var sheet = document.schematic
    for id in [ids[1],ids[5],ids[6]] { try sheet.nodes.remove(id); sheet.drawingOrder.removeAll { $0 == id } }
    var wire = sheet.nodes[ids[4]]!; wire.content = .path([.init(),.init(x:2_000_000,y:0)],closed:false); try sheet.nodes.update(ids[4],to:wire)
    var label = SchematicNode(recordKind:41,content:.text("5%"),properties:["NAME":"Tolerance"]); label.parent = ids[2]
    var harness = SchematicNode(recordKind:218,content:.path([.init(),.init(x:100_000,y:0)],closed:false)); harness.parent = ids[0]
    var entry = SchematicNode(recordKind:216,properties:["NAME":"C"]); entry.parent = ids[7]
    let (l,h,e) = (sheet.nodes.append(label),sheet.nodes.append(harness),sheet.nodes.append(entry))
    var split = sheet; split.drawingOrder += [l,h,e]   // the parameter after an unrelated wire, the entry after the harness
    #expect(throws:LibraryError.self) { try document.preservingData(split) }
    sheet.drawingOrder.insert(l,at:sheet.drawingOrder.firstIndex(of:ids[3])!+1); sheet.drawingOrder.insert(e,at:sheet.drawingOrder.firstIndex(of:ids[8])!+1); sheet.drawingOrder.append(h)
    let saved = try document.preservingData(sheet), reopened = try SchematicDocument(data:saved), file = try CompoundFile(data:saved)
    let r = Array(reopened.schematic.nodes.ids), nodes = r.map { reopened.schematic.nodes[$0]! }
    #expect(nodes.map(\.recordKind) == [31,1,41,41,27,215,216,216,218])
    #expect(nodes[2].parent == r[1] && nodes[3].parent == r[1] && nodes[3].content == .text("5%"))
    #expect(nodes[6].parent == r[5] && nodes[7].parent == r[5] && nodes[8].parent == r[0])
    #expect(nodes[4].content == wire.content && nodes[4].properties["UNKNOWN"] == "kept")
    // Kept tokens stay as stored; only the edited ones move to the end.
    let main = file.bytes(of:file.stream("FileHeader")!)
    for record in ["|RECORD=1|LIBREFERENCE=IC","|RECORD=41|NAME=Value|TEXT=1k|OWNERINDEX=1","|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=0|Y2=0|UNKNOWN=kept|X2=20"] { #expect(main.range(of:Data(schBlock(record))) != nil, "\(record)") }
    #expect(reopened.problems.isEmpty && file.bytes(of:file.stream("Mystery")!) == Data([1,4,9,16]))
    #expect(Set(file.streams.map(\.path)) == ["FileHeader","Additional","Storage","Mystery"])
    let headers = ["FileHeader","Additional"].map { name in reopened.streams.first { $0.path == name }! }.map { SchematicDocument.properties(Data($0.data[$0.records[0]].dropFirst(4))) }
    #expect(headers.map { $0["WEIGHT"] } == ["5","4"])
}
/// A first Additional record creates the stream; a label goes under a template; ASCII sheets, removed owners, a new
/// record with no owner (I4: `OWNERINDEX=-1` would drop it) and a removed sheet record are refused.
@Test func schematicWriterAddsAdditionalAndRefusesUnsafeSaves() throws {
    let document = try SchematicDocument(data:schematicFixture(["|RECORD=31","|RECORD=1","|RECORD=41|OWNERINDEX=1|TEXT=x","|RECORD=39"])), ids = Array(document.schematic.nodes.ids)
    var sheet = document.schematic, blanket = SchematicNode(recordKind:225,content:.path([.init(),.init(x:100_000,y:100_000)],closed:true))
    var ownerless = sheet; ownerless.drawingOrder.append(ownerless.nodes.append(blanket))
    #expect(throws:LibraryError.self) { try document.preservingData(ownerless) }
    blanket.parent = ids[0]; sheet.drawingOrder.append(sheet.nodes.append(blanket))
    var label = SchematicNode(recordKind:4,content:.text("T")); label.parent = ids[3]; sheet.drawingOrder.insert(sheet.nodes.append(label),at:4)
    let reopened = try SchematicDocument(data:document.preservingData(sheet)), r = Array(reopened.schematic.nodes.ids)
    #expect(reopened.streams.first { $0.path == "Additional" }?.records.count == 2 && reopened.problems.isEmpty)
    #expect(reopened.schematic.nodes[r[4]]?.recordKind == 4 && reopened.schematic.nodes[r[4]]?.parent == r[3])
    var orphan = document.schematic; try orphan.nodes.remove(ids[1]); orphan.drawingOrder.removeAll { $0 == ids[1] }
    #expect(throws:LibraryError.self) { try document.preservingData(orphan) }
    var headless = document.schematic; try headless.nodes.remove(ids[0]); headless.drawingOrder.removeFirst()
    #expect(throws:LibraryError.self) { try document.preservingData(headless) }
    let ascii = try SchematicDocument(data:Data("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=1\n|RECORD=31\n".utf8))
    #expect(throws:LibraryError.self) { try ascii.preservingData(ascii.schematic) }
}
/// Every corpus binary SchDoc: an unchanged save is byte-identical (through the encoder too), and removing the first
/// childless record after the sheet, moving the first sheet symbol, power port, port, wire, junction and bus entry and
/// adding a junction before the Additional records saves, renumbers and re-decodes to the edit (checked inside the save);
/// the junction after them is refused (the file reads FileHeader records first, editor-ux I4).
@Test func everyCorpusBinarySchematicSavesUnchangedAndStructurally() throws {
    let files = Corpus.files()
    var count = 0
    for url in files where url.pathExtension.lowercased() == "schdoc" {
        let data = try Data(contentsOf:url)
        guard ContainerKind(identifying:data.prefix(8)) == .cfb else { continue }
        let document = try SchematicDocument(data:data)
        #expect(try document.preservingData(document.schematic) == data && document.encodedStreams(document.schematic).changes.isEmpty, "\(url.path)")
        var sheet = document.schematic
        let owners = Set(sheet.nodes.ids.compactMap { sheet.nodes[$0]!.parent })
        if let leaf = sheet.drawingOrder.dropFirst().first(where: { !owners.contains($0) }) { try sheet.nodes.remove(leaf); sheet.drawingOrder.removeAll { $0 == leaf } }
        for kind in [15,17,18,27,29,37] {
            guard let id = sheet.drawingOrder.first(where: { sheet.nodes[$0]!.recordKind == kind }) else { continue }
            var node = sheet.nodes[id]!; node.location.x += 100_000
            switch node.content {
            case let .path(points,closed): node.content = .path(points.map { .init(x:$0.x+100_000,y:$0.y) },closed:closed)
            case let .rectangle(corner): node.content = .rectangle(.init(x:corner.x+200_000,y:corner.y))
            case let .port(name,width,height,style): node.content = .port(name:name,width:width+100_000,height:height,style:style)
            default: break
            }
            try sheet.nodes.update(id,to:node)
        }
        var junction = SchematicNode(recordKind:29,content:.junction(size:0)); junction.location = .init(x:100_000,y:100_000); junction.parent = sheet.nodes.ids.first { sheet.nodes[$0]!.recordKind == 31 }
        let additional = sheet.drawingOrder.firstIndex { SchematicDocument.additionalKinds.contains(sheet.nodes[$0]!.recordKind) }
        sheet.drawingOrder.insert(sheet.nodes.append(junction),at:additional ?? sheet.drawingOrder.count)
        if let additional {
            var late = sheet; late.drawingOrder.append(late.drawingOrder.remove(at:additional))
            #expect(throws:LibraryError.self,"\(url.path)") { try document.preservingData(late) }
        }
        do {
            let reopened = try SchematicDocument(data:document.preservingData(sheet))
            #expect(reopened.schematic.nodes.count == sheet.nodes.count, "\(url.path)")
        } catch { Issue.record("\(url.path): \(error)") }
        if !url.path.hasPrefix(Corpus.privateBoards.resolvingSymlinksInPath().path) { count += 1 }
    }
    guard count > 0 else { try Test.cancel("Schematic corpus missing") }
    // The manifest boards of the reduced corpus (2026-10-28). The private board's sheets are checked but not counted: the owner's live
    // board gains sheets while testing (TEST.SchDoc, 2026-11-14).
    #expect(count == 191)
    print("SchDoc writer: \(count) binary corpus sheets unchanged byte-identical and structurally saved")
}
/// A child stored apart from its owner may move back under it, but never ahead of it.
@Test func schematicWriterRefusesAChildBeforeItsOwner() throws {
    let document = try SchematicDocument(data:schematicFixture(["|RECORD=31","|RECORD=1","|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=0|X2=10|Y2=0","|RECORD=41|OWNERINDEX=1|TEXT=x"])), ids = Array(document.schematic.nodes.ids)
    var early = document.schematic; early.drawingOrder = [ids[0],ids[3],ids[1],ids[2]]
    #expect(throws:LibraryError.self) { try document.preservingData(early) }
    var tidy = document.schematic; tidy.drawingOrder = [ids[0],ids[1],ids[3],ids[2]]
    let saved = try SchematicDocument(data:document.preservingData(tidy)).schematic.nodes, r = Array(saved.ids)
    #expect(saved[r[2]]?.recordKind == 41 && saved[r[2]]?.parent == r[1])
}
/// H2 review: owners that form a cycle across FileHeader and Additional are refused by the capability check, not on save.
@Test func schematicWriterRefusesAnOwnerCycleAcrossBothLists() throws {
    let document = try SchematicDocument(data:schematicFixture(["|RECORD=31","|RECORD=15|LOCATION.X=0|LOCATION.Y=100|XSIZE=50|YSIZE=20"],additional:["|RECORD=215|LOCATION.X=50|XSIZE=30|YSIZE=20"]))
    let ids = Array(document.schematic.nodes.ids)
    var sheet = document.schematic, symbol = sheet.nodes[ids[1]]!, connector = sheet.nodes[ids[2]]!
    symbol.parent = ids[2]; connector.parent = ids[1]
    try sheet.nodes.update(ids[1],to:symbol); try sheet.nodes.update(ids[2],to:connector)
    #expect(throws:LibraryError.self) { try document.checkWritable(sheet) }
}
/// The check of an edit of a checked version (`checkWritable(_:editing:)`, DF-353) refuses what the whole check refuses: a
/// record that cannot store its edit (checked alone), an owner cycle (a structure change: the whole check); it accepts the rest.
@Test func schematicWriterEditCheckAgreesWithTheWholeCheck() throws {
    let document = try SchematicDocument(data:schematicFixture(["|RECORD=31","|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=0|X2=10|Y2=0","|RECORD=15|LOCATION.X=0|LOCATION.Y=100|XSIZE=50|YSIZE=20"],
                                                                additional:["|RECORD=215|LOCATION.X=50|XSIZE=30|YSIZE=20"]))
    let ids = Array(document.schematic.nodes.ids)
    var previous = document.schematic, symbol = previous.nodes[ids[2]]!
    symbol.location.x += 100_000; try previous.nodes.update(ids[2],to:symbol)
    try document.checkWritable(previous)
    func edited(_ change: (inout Schematic) throws -> Void) rethrows -> Schematic { var sheet = previous; try change(&sheet); return sheet }
    let moved = try edited { var wire = $0.nodes[ids[1]]!; guard case let .path(p,c) = wire.content else { return }; wire.content = .path(p.map { .init(x:$0.x,y:$0.y+100_000) },closed:c); try $0.nodes.update(ids[1],to:wire) }
    let closed = try edited { var wire = $0.nodes[ids[1]]!; guard case let .path(p,_) = wire.content else { return }; wire.content = .path(p,closed:true); try $0.nodes.update(ids[1],to:wire) }
    let cycle = try edited { var s = $0.nodes[ids[2]]!, c = $0.nodes[ids[3]]!; s.parent = ids[3]; c.parent = ids[2]; try $0.nodes.update(ids[2],to:s); try $0.nodes.update(ids[3],to:c) }
    // Added records (the order checks run): a harness connector under the sheet; a wire after the Additional records and a
    // connector owning itself are refused.
    func added(_ source: SchematicNodeID, owner: ((SchematicNodeID) -> SchematicNodeID)? = nil) throws -> Schematic {
        try edited { var node = $0.nodes[source]!; node.parent = ids[0]; let id = $0.nodes.append(node); $0.drawingOrder.append(id)
            if let owner { node.parent = owner(id); try $0.nodes.update(id,to:node) } }
    }
    let connector = try added(ids[3]), wire = try added(ids[1]), selfOwned = try added(ids[3]) { $0 }
    #expect(moved.nodes[ids[1]] != previous.nodes[ids[1]] && closed.nodes[ids[1]] != previous.nodes[ids[1]])
    for sheet in [moved, connector] { try document.checkWritable(sheet); try document.checkWritable(sheet,editing:previous) }
    for sheet in [closed, cycle, wire, selfOwned] {
        #expect(throws:LibraryError.self) { try document.checkWritable(sheet) }
        #expect(throws:LibraryError.self) { try document.checkWritable(sheet,editing:previous) }
    }
}
/// Review of DF-353: an Additional stream without a complete record is refused by the whole check once a record is added to
/// it, so the edit check falls back to it; an insertion lengthening a kept record's stored owner index is encoded (the record
/// is not skipped) and both checks agree.
@Test func schematicWriterEditCheckFollowsTheWholeCheckOnEmptyStreamsAndShiftedOwners() throws {
    let header = "|HEADER=Protel for Windows - Schematic Capture Binary File Version 5.0"
    let empty = try SchematicDocument(data:Data(TestCFB([("FileHeader",([header+"|WEIGHT=1","|RECORD=31"]).flatMap(schBlock)),("Additional",[])]).bytes))
    let base = empty.schematic, ids = Array(base.nodes.ids)
    let withAdditional = try SchematicDocument(data:schematicFixture(["|RECORD=31"],additional:["|RECORD=215|LOCATION.X=50|XSIZE=30|YSIZE=20"]))
    var added = empty.schematic, connector = withAdditional.schematic.nodes[Array(withAdditional.schematic.nodes.ids)[1]]!
    connector.parent = ids[0]
    let id = added.nodes.append(connector); added.drawingOrder.append(id)
    let whole = (try? empty.checkWritable(added)) == nil, limited = (try? empty.checkWritable(added,editing:base)) == nil
    #expect(whole == limited)

    var records = ["|RECORD=31"] + Array(repeating:"|RECORD=29|LOCATION.X=1|LOCATION.Y=1",count:8)
    records += ["|RECORD=1|LIBREFERENCE=IC","|RECORD=41|OWNERINDEX=9|TEXT=x"]
    let document = try SchematicDocument(data:schematicFixture(records)), order = document.schematic.drawingOrder
    var inserted = document.schematic, junction = try #require(inserted.nodes[order[1]])
    let new = inserted.nodes.append(junction); junction.parent = order[0]; try inserted.nodes.update(new,to:junction)
    inserted.drawingOrder.insert(new,at:1)
    try document.checkWritable(inserted); try document.checkWritable(inserted,editing:document.schematic)

    // An owner that moves from index 0 (no OWNERINDEX stored) to 1 gains the token (a near-limit record would then not fit;
    // the test CFB cannot hold 16 MB, so this checks the two checks agree and the unchanged record is encoded without error).
    let extra = try SchematicDocument(data:schematicFixture(["|RECORD=31"],additional:["|RECORD=215|LOCATION.X=50|XSIZE=30|YSIZE=20","|RECORD=215|LOCATION.X=60|XSIZE=30|YSIZE=20"]))
    let all = Array(extra.schematic.nodes.ids)
    var shifted = extra.schematic, front = try #require(shifted.nodes[all[1]])
    front.parent = all[0]
    let newId = shifted.nodes.append(front); shifted.drawingOrder.insert(newId,at:shifted.drawingOrder.firstIndex(of:all[1])!)
    #expect(((try? extra.checkWritable(shifted)) == nil) == ((try? extra.checkWritable(shifted,editing:extra.schematic)) == nil))
}
/// DF-353 fix pass 2: the edit check reads what it needs of the source once and skips the records of the checked version an
/// insertion leaves as they were; on a version that already added a record it still refuses, with the whole check, a new
/// record splitting a part from its parameter, put before the sheet record or after the Additional ones, drawn twice, removed
/// but drawn, live but not drawn or under an owner that cannot own it, and passes a safe insertion (twice: facts built once).
@Test func schematicWriterEditCheckRefusesUnsafeInsertionsAsTheWholeCheck() throws {
    let document = try SchematicDocument(data:schematicFixture(["|RECORD=31","|RECORD=1|LIBREFERENCE=IC","|RECORD=41|OWNERINDEX=1|TEXT=x","|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=0|X2=10|Y2=0"],
                                                                additional:["|RECORD=215|LOCATION.X=50|XSIZE=30|YSIZE=20"]))
    let ids = Array(document.schematic.nodes.ids)
    var previous = document.schematic
    let earlier = previous.nodes.append(previous.nodes[ids[3]]!); previous.drawingOrder.insert(earlier,at:4)
    try document.checkWritable(previous); try document.checkWritable(previous,editing:document.schematic)
    /// `previous` with a copy of its wire owned by `owner`, drawn at `at` (none: not drawn; `twice`: drawn there twice).
    func inserted(at: Int?, owner: SchematicNodeID? = nil, twice: Bool = false, removed: Bool = false) throws -> Schematic {
        var sheet = previous, wire = sheet.nodes[ids[3]]!; wire.parent = owner ?? ids[0]
        let id = sheet.nodes.append(wire)
        if let at { sheet.drawingOrder.insert(contentsOf: twice ? [id,id] : [id],at:at) }
        if removed { try sheet.nodes.remove(id) }
        return sheet
    }
    let safe = try inserted(at:5)
    for _ in 0..<2 { try document.checkWritable(safe); try document.checkWritable(safe,editing:previous) }
    let unsafe = try [inserted(at:2), inserted(at:0), inserted(at:6), inserted(at:5,twice:true), inserted(at:5,removed:true),
                      inserted(at:nil), inserted(at:5,owner:ids[1])]
    for sheet in unsafe {
        #expect(throws:LibraryError.self) { try document.checkWritable(sheet) }
        #expect(throws:LibraryError.self) { try document.checkWritable(sheet,editing:previous) }
    }
}
/// H2 review: an owner past the table, from another document or removed is refused, as is any owner of the sheet record.
@Test func schematicWriterRefusesInvalidOwners() throws {
    let document = try SchematicDocument(data:schematicFixture(["|RECORD=31","|RECORD=1","|RECORD=41|OWNERINDEX=1|TEXT=x"],additional:["|RECORD=215|OWNERINDEX=-1|LOCATION.X=50|XSIZE=30|YSIZE=20"]))
    let ids = Array(document.schematic.nodes.ids), sheet = document.schematic
    func owned(_ id: SchematicNodeID,by parent: SchematicNodeID?) throws -> Schematic {
        var edited = sheet, node = edited.nodes[id]!; node.parent = parent; try edited.nodes.update(id,to:node); return edited
    }
    var removed = sheet; try removed.nodes.remove(ids[1]); removed.drawingOrder.removeAll { $0 == ids[1] }
    for edited in try [owned(ids[2],by:SchematicNodeID(sheet.document,999)), owned(ids[2],by:SchematicNodeID(DocumentID(),ids[2].slot)), removed, owned(ids[0],by:ids[3])] {
        #expect(throws:LibraryError.self) { try document.checkWritable(edited) }
    }
}
/// A changed coordinate writes its whole/_FRAC pair, also over an omitted default or a noncanonical stored pair.
@Test func schematicWriterWritesCoordinatePairs() throws {
    let document = try SchematicDocument(data:schematicFixture(["|RECORD=31","|RECORD=18|NAME=P|WIDTH=10","|RECORD=29|LOCATION.X=10|LOCATION.X_FRAC=150000"])), ids = Array(document.schematic.nodes.ids)
    var sheet = document.schematic, port = sheet.nodes[ids[1]]!, junction = sheet.nodes[ids[2]]!
    port.content = .port(name:"P",width:1_000_000,height:1_000_001,style:0); junction.location.x += 100_000
    try sheet.nodes.update(ids[1],to:port); try sheet.nodes.update(ids[2],to:junction)
    let saved = try SchematicDocument(data:document.preservingData(sheet)).schematic.nodes, r = Array(saved.ids)
    #expect(saved[r[1]]?.content == port.content && saved[r[2]]?.location.x == 1_250_000)
}
