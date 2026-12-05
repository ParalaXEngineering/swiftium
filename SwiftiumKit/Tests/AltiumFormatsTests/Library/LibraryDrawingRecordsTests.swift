import Foundation
import Testing
import AltiumContainer
import SwiftiumModel
import SwiftiumTestSupport
@testable import AltiumFormats

/// editor-ux D3: Bezier, pie, round rectangle and text frame records are written, and stored ones survive edits around them.
@Test func newDrawingRecordsSaveReopenAndRotate() async throws {
    let archive = try await EditableLibraryArchive(data:LibraryFixture.schematic(),kind:.schematic), model = archive.original, id = model.order[0]
    func node(_ record: SchematicRecord,_ content: SchematicContent,_ properties: [String:String] = [:]) -> SchematicNode {
        var n = SchematicNode(recordKind:record.rawValue,content:content,properties:properties); n.location = .init(x:100_000,y:200_000); n.solid = record != .bezier; return n
    }
    let bezier = node(.bezier,.path([.init(),.init(x:100_000,y:300_000),.init(x:400_000,y:300_000),.init(x:500_000,y:0)],closed:false))
    let pie = node(.pie,.arc(radiusX:300_000,radiusY:300_000,start:30,end:150))
    var round = node(.roundRectangle,.rectangle(.init(x:900_000,y:600_000))); round[coordinate:"CORNERXRADIUS"] = 200_000; round[coordinate:"CORNERYRADIUS"] = 50_000
    let frame = node(.textFrame,.rectangle(.init(x:800_000,y:700_000)),["TEXT":"Line one~1Line two","WORDWRAP":"T","CLIPTORECT":"T","ALIGNMENT":"1","TEXTMARGIN_FRAC":"5"])
    var edited = model
    for n in [bezier,pie,round,frame] { edited = try LibraryEdit.insertObject(id,.node(n)).apply(to:edited) }
    let bytes = try archive.preservingData(edited); try await archive.verify(bytes,against:edited)
    let reopened = try await EditableLibraryArchive(data:bytes,kind:.schematic).original, sheet = try #require(reopened.items[reopened.order[0]]?.schematic)
    let nodes = sheet.drawingOrder.compactMap { sheet.nodes[$0] }
    func saved(_ record: SchematicRecord) throws -> SchematicNode { try #require(nodes.first { $0.record == record }) }
    #expect(try saved(.bezier).content == bezier.content)
    #expect(try saved(.pie).content == pie.content && saved(.pie).solid)
    let r = try saved(.roundRectangle)
    #expect(r.content == round.content && r[coordinate:"CORNERXRADIUS"] == 200_000 && r[coordinate:"CORNERYRADIUS"] == 50_000 && r.properties["CORNERXRADIUS_FRAC"] == nil)
    let f = try saved(.textFrame)
    #expect(f.content == frame.content && f.properties["TEXT"] == "Line one~1Line two" && f.properties["WORDWRAP"] == "T" && f.properties["TEXTMARGIN_FRAC"] == "5")
    // A quarter turn keeps the boxes bottom-left to top-right and swaps the round rectangle's radii.
    let item = try #require(edited.items[id]?.schematic), ids = item.drawingOrder.filter { [.roundRectangle,.textFrame].contains(item.nodes[$0]?.record) }
    let turned = try LibraryEdit.rotate(id,ids.map(LibraryObjectID.node),quarterTurns:1,pivot:.init()).apply(to:edited)
    try await archive.verify(archive.preservingData(turned),against:turned)
    let after = try #require(turned.items[id]?.schematic)
    let rr = try #require(ids.compactMap { after.nodes[$0] }.first { $0.record == .roundRectangle })
    #expect(rr.location == .init(x:-600_000,y:100_000) && rr.content == .rectangle(.init(x:-200_000,y:900_000)))
    #expect(rr[coordinate:"CORNERXRADIUS"] == 50_000 && rr[coordinate:"CORNERYRADIUS"] == 200_000)
}

@Test func storedDrawingRecordsKeepTheirBytesThroughOtherEdits() async throws {
    let file = try CompoundFile(data:LibraryFixture.schematic())
    var extra = Data()
    for p in [["RECORD":"5","OWNERINDEX":"0","LOCATIONCOUNT":"4","X1":"0","Y1":"0","X2":"1","Y2":"3","X3":"4","Y3":"3","X4":"5","Y4":"0","Mystery":"keep"],
              ["RECORD":"9","OWNERINDEX":"0","LOCATION.X":"10","LOCATION.Y":"10","RADIUS":"3","STARTANGLE":"90","ENDANGLE":"270","ISSOLID":"T"],
              ["RECORD":"10","OWNERINDEX":"0","LOCATION.X":"0","LOCATION.Y":"0","CORNER.X":"9","CORNER.Y":"6","CORNERXRADIUS":"2","CORNERYRADIUS":"1"],
              ["RECORD":"28","OWNERINDEX":"0","LOCATION.X":"0","LOCATION.Y":"10","CORNER.X":"20","CORNER.Y":"20","TEXT":"Frame","WORDWRAP":"T"]] {
        extra += try libraryPropertiesBlock(p)
    }
    let data = try file.rebuilt(changing:["Symbol/Data":libraryStream(file,"Symbol/Data")+extra])
    let archive = try await EditableLibraryArchive(data:data,kind:.schematic),model = archive.original,id = model.order[0]
    #expect(try archive.preservingData(model) == data)
    let sheet = try #require(model.items[id]?.schematic), line = sheet.drawingOrder[3]
    let moved = try LibraryEdit.move(id,[.node(line)],dx:100_000,dy:0).apply(to:model)
    let bytes = try archive.preservingData(moved); try await archive.verify(bytes,against:moved)
    #expect(try libraryStream(CompoundFile(data:bytes),"Symbol/Data").suffix(extra.count) == extra)
    // An insertion renumbers them; every stored key stays.
    let inserted = try LibraryEdit.insertObject(id,.node(.init(recordKind:SchematicRecord.label.rawValue,content:.text("Added")))).apply(to:model)
    let saved = try archive.preservingData(inserted); try await archive.verify(saved,against:inserted)
    #expect(String(decoding:try libraryStream(CompoundFile(data:saved),"Symbol/Data"),as:UTF8.self).contains("Mystery=keep"))
    // They can now be deleted.
    let drawn = sheet.drawingOrder.filter { [.bezier,.pie,.roundRectangle,.textFrame].contains(sheet.nodes[$0]?.record) }
    #expect(drawn.count == 4)
    let deleted = try LibraryEdit.delete(id,drawn.map(LibraryObjectID.node)).apply(to:model)
    try await archive.verify(archive.preservingData(deleted),against:deleted)
}
