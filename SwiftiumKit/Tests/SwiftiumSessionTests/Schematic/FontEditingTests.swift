import Foundation
import Testing
import AltiumContainer
@testable import AltiumFormats
import SwiftiumModel
import SwiftiumDerived
import SwiftiumTestSupport
@testable import SwiftiumSession

@Test func j7PlacementFontsSurviveUndoAndAnotherPlacement() async throws {
    let folder = Corpus.package.appending(path: ".build/j7-fonts-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let fonts: [SchematicFont] = [.init(), .init(name: "Courier New", size: 13, bold: true)]
    var text = SchematicNode.altiumDefault(.label); text.font = 2; text.content = .text("New font")
    let url = folder.appending(path: "S.SchDoc")
    try schematicFixture(["|RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Times New Roman"]).write(to: url)
    let store = DocumentStore(), project = try await ProjectSession.open(document: url, store: store)
    let session = try await project.sheetEditor(at: url.path)
    let before = await session.current.document.schematic
    let state = SheetPlacement.State(tool: .text, template: text, sheet: before, fonts: fonts)
    let placement = try #require(try SheetPlacement.placement(state, [.init(x: 1_000_000, y: 1_000_000)]))
    _ = try await session.apply(placement.edits, base: await session.current.token)
    #expect(await session.state().undoCount == 1)
    _ = try await session.undo()
    #expect(await session.current.document.schematic.hasSameContent(as: before))
    _ = try await session.apply(placement.edits, base: await session.current.token)
    try await session.save()
    let reopened = try SchematicDocument(contentsOf: url).schematic
    let node = try #require(reopened.drawingOrder.compactMap { reopened.nodes[$0] }.first { $0.record == .label })
    guard case let .sheet(_,_,table)? = reopened.nodes[reopened.drawingOrder[0]]?.content else { Issue.record("Missing sheet"); return }
    #expect(table.count == 2 && table[node.font - 1] == fonts[1])
    await project.close()

    let libraryURL = folder.appending(path: "L.SchLib"), archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
    try archive.container.data.write(to: libraryURL)
    let owner = DocumentStore.Owner.make(), library = try await store.library(at: libraryURL, for: owner)
    let original = await library.current.document, id = original.order[0]
    let edit = LibraryEdit.insertObject(id, .node(text), fonts: fonts)
    _ = try await library.apply([edit], base: await library.current.token)
    #expect(await library.state().undoCount == 1)
    _ = try await library.undo()
    #expect(await library.current.document.hasSameContent(as: original))
    _ = try await library.apply([edit], base: await library.current.token)
    try await library.save()
    let saved = try await EditableLibraryArchive(data: Data(contentsOf: libraryURL), kind: .schematic).original
    let item = try #require(saved.items[saved.order[0]]), sheet = try #require(item.schematic)
    let label = try #require(sheet.drawingOrder.compactMap { sheet.nodes[$0] }.first { $0.record == .label })
    #expect(item.fonts[label.font - 1] == fonts[1])
    await store.releaseLibraryOwner(owner)
}

@Test func j7NativeFontHeaderTokensStayExactWhenAppending() async throws {
    let url = Corpus.root.appending(path: "limesdr-usb-1v4/design/Libraries/LimeMicroAltiumLib_schLib.SchLib")
    guard FileManager.default.isReadableFile(atPath: url.path) else { try Test.cancel("Native font corpus missing") }
    let archive = try await EditableLibraryArchive(data: Data(contentsOf: url), kind: .schematic), header = try libraryStream(archive.container, "FileHeader")
    var model = archive.original
    let id = model.order[0], sheet = try #require(model.items[id]?.schematic)
    let object = try #require(sheet.drawingOrder.first { if case .text? = sheet.nodes[$0]?.content { true } else { false } })
    let table = model.items[id]!.fonts + [.init(name: "Courier New", size: 13.5, italic: true)]
    var node = sheet.nodes[object]!; node.font = table.count
    model = try LibraryEdit.replaceObject(id, .node(object), .node(node), fonts: table).apply(to: model)
    let bytes = try archive.preservingData(model), file = try CompoundFile(data: bytes)
    func tokens(_ data: Data) throws -> [Data] {
        var c = LibraryCursor(data)
        return try c.propblock().payload.split(separator: 124).filter { token in
            let key = String(decoding: token.prefix { $0 != 61 }, as: UTF8.self).uppercased()
            return key != "FONTIDCOUNT" && key.range(of: "^(FONTNAME|SIZE|BOLD|ITALIC|UNDERLINE|STRIKEOUT|ROTATION)[0-9]+$", options: .regularExpression) != nil
        }.map(Data.init)
    }
    let savedHeader = try libraryStream(file, "FileHeader"), oldTokens = try tokens(header)
    #expect(try tokens(savedHeader).prefix(oldTokens.count).elementsEqual(oldTokens))
    let count = table.count
    // Compare the appended entry with the native header's integer sizes and omitted false flags.
    let properties = try libraryProperties(savedHeader)
    #expect(properties["SIZE\(count)"] == "13.5000" && properties["ITALIC\(count)"] == "T")
    #expect(properties["BOLD\(count)"] == nil && properties["ROTATION\(count)"] == nil)
    let reopened = try await EditableLibraryArchive(data: bytes, kind: .schematic).original
    #expect(reopened.items[reopened.order[0]]?.fonts.last == table.last)
}

@Test func j7FontMappingUsesOnlyReferencedAdditionsAndRefusesInvalidIDs() throws {
    let original: [SchematicFont] = [.init()], chosen = SchematicFont(name: "Courier", size: 13.5)
    let source = original + [.init(name: "Unused"), chosen]
    var node = SchematicNode.altiumDefault(.pin); node.font = 3
    node.properties["NAME_CUSTOMFONTID"] = "3"; node.properties["DESIGNATOR_CUSTOMFONTID"] = "1"
    var table = original
    try node.remapFonts(from: source, into: &table)
    #expect(table == original + [chosen] && node.font == 2)
    #expect(node.properties["NAME_CUSTOMFONTID"] == "2" && node.properties["DESIGNATOR_CUSTOMFONTID"] == "1")
    var system = node; system.font = 0; system.properties["FONTID"] = "0"
    system.properties["NAME_CUSTOMFONTID"] = "0"; system.properties["TEXTFONTID"] = "0"
    let unchangedSystem = system, unchangedTable = table
    try system.remapFonts(from: source, into: &table)
    #expect(system == unchangedSystem && table == unchangedTable)
    for invalid in [Int.min, -1, 4] {
        var value = node; value.font = invalid
        #expect(throws: CommandError.self) { try value.remapFonts(from: source, into: &table) }
        value.font = 1; value.properties["NAME_CUSTOMFONTID"] = String(invalid)
        #expect(throws: CommandError.self) { try value.remapFonts(from: source, into: &table) }
    }
    var duplicate = node, repeated = [chosen, chosen]
    duplicate.font = 2; duplicate.properties["NAME_CUSTOMFONTID"] = "02"
    let unchanged = duplicate
    try duplicate.remapFonts(from: repeated, into: &repeated)
    #expect(duplicate == unchanged)
    let kept = ["FONTIDCOUNT": "1", "FONTNAME1": "Courier", "SIZE1": "13.5000", "BOLD1": "F", "ROTATION1": "0"]
    #expect(try libraryFontProperties([chosen], keeping: kept) == kept)
    #expect(throws: LibraryError.self) { try libraryFontProperties([.init(size: 13.55555)], keeping: [:]) }
}

@Test func j7SystemFontTextFrameEditsAndCopiesSaveAndReopen() async throws {
    let folder = Corpus.package.appending(path: ".build/j7-system-font-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "S.SchDoc")
    try schematicFixture(["|RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Times New Roman",
        "|RECORD=28|FONTID=0|TEXT=Before|LOCATION.X=100|LOCATION.Y=100|CORNER.X=300|CORNER.Y=200"
    ]).write(to: url)
    let project = try await ProjectSession.open(document: url, store: DocumentStore())
    let session = try await project.sheetEditor(at: url.path), before = await session.current
    let id = before.document.schematic.drawingOrder[1]
    var frame = try #require(before.document.schematic.nodes[id])
    #expect(frame.font == 0)
    frame.properties["TEXT"] = "After"
    let fonts: [SchematicFont] = [.init()]
    _ = try await session.apply([.replace(id, frame, fonts: fonts)], base: before.token)
    try await session.save()
    let edited = try SchematicDocument(contentsOf: url)
    #expect(edited.schematic.nodes[edited.schematic.drawingOrder[1]]?.properties["TEXT"] == "After")
    #expect(edited.schematic.nodes[edited.schematic.drawingOrder[1]]?.font == 0)
    let copied = try await session.state().copySelection([id])
    _ = try await session.apply([copied.placing(at: .init(x: 4_000_000, y: 1_000_000))], base: await session.current.token)
    #expect(await session.state().undoCount == 2)
    try await session.save()
    let reopened = try SchematicDocument(contentsOf: url).schematic
    let frames = reopened.drawingOrder.compactMap { reopened.nodes[$0] }.filter { $0.record == .textFrame }
    #expect(frames.count == 2 && frames.allSatisfy { $0.font == 0 && $0.properties["FONTID"] == "0" && $0.properties["TEXT"] == "After" })
    _ = try await session.undo()
    #expect(await session.current.document.schematic.nodes.count == 2)
    await project.close()
}

@Test func j7PartDesignatorTemplatesKeepTheirSourceFontIDs() async throws {
    let archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
    let item = try #require(archive.original.items[archive.original.order[0]])
    let chosen = SchematicFont(name: "Courier New", size: 13, bold: true)
    let fonts = item.fonts + [.init(name: "Unused"), chosen]
    var designator = SchematicNode.altiumDefault(.designator); designator.font = fonts.count
    let sheet = try SchematicDocument.newSheet().schematic
    let state = SheetPlacement.State(tool: .part, sheet: sheet, fonts: fonts, symbol: try .place(item, at: .init(), library: "L.SchLib"), designator: designator)
    let placement = try #require(try SheetPlacement.placement(state, [.init()]))
    #expect(placement.node?.font == fonts.count)
    let result = try placement.edits.reduce(sheet) { try $1.apply(to: $0) }
    guard case let .sheet(_,_,table)? = result.nodes[result.drawingOrder[0]]?.content else { Issue.record("Missing sheet"); return }
    #expect(table.contains(chosen) && !table.contains { $0.name == "Unused" })
    let placed = try #require(result.drawingOrder.compactMap { result.nodes[$0] }.first { $0.record == .designator })
    #expect(table[placed.font - 1] == chosen)
}

@Test func j7NewTextFramesInDifferentSymbolsUseTheirOwnAddedFonts() async throws {
    let archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
    var model = archive.original
    model = try LibraryEdit.add(archive.newItem(named: "Second", in: model)).apply(to: model)
    let names = ["Courier New", "Arial"]
    for (i, id) in model.order.enumerated() {
        let fonts = model.items[id]!.fonts + [.init(name: names[i], size: 13)]
        var node = SchematicNode.altiumDefault(.textFrame)
        node.content = .rectangle(.init(x: 2_000_000, y: 1_000_000)); node.font = fonts.count
        #expect(node.properties["FONTID"] == nil)
        model = try LibraryEdit.insertObject(id, .node(node), fonts: fonts).apply(to: model)
    }
    let bytes = try archive.preservingData(model)
    let saved = try await EditableLibraryArchive(data: bytes, kind: .schematic).original
    for (i, id) in saved.order.enumerated() {
        let item = try #require(saved.items[id]), sheet = try #require(item.schematic)
        let frame = try #require(sheet.drawingOrder.compactMap { sheet.nodes[$0] }.first { $0.record == .textFrame })
        #expect(item.fonts[frame.font - 1].name == names[i])
    }
}
