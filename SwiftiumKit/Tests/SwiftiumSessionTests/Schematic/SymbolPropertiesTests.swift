import Foundation
import Testing
import AltiumContainer
@testable import AltiumFormats
import SwiftiumModel
import SwiftiumTestSupport
@testable import SwiftiumSession

private let us = Locale(identifier: "en_US")

/// The fixture symbol (two binary pins with PinFrac, PinWideText, PinTextData and PinPackageLength entries, a line, a pin
/// parameter, an opaque record) with one object of every other editable kind, and a pin with custom text, package length and
/// symbol line width, added and saved: the base every edit starts from.
private func base() async throws -> Data {
    let archive = try await EditableLibraryArchive(data: LibraryFixture.schematic(), kind: .schematic)
    var model = archive.original
    let id = model.order[0]
    let contents: [(SchematicRecord, SchematicContent)] = [
        (.polyline, .path([.init(), .init(x: 100_000), .init(y: 100_000)], closed: false)), (.polygon, .path([.init(), .init(x: 100_000), .init(y: 100_000)], closed: true)),
        (.bezier, .path([.init(), .init(x: 100_000), .init(y: 100_000), .init(x: 200_000)], closed: false)), (.rectangle, .rectangle(.init(x: 100_000, y: 100_000))),
        (.roundRectangle, .rectangle(.init(x: 100_000, y: 100_000))), (.arc, .arc(radiusX: 100_000, radiusY: 100_000, start: 0, end: 90)),
        (.ellipticalArc, .arc(radiusX: 100_000, radiusY: 50_000, start: 0, end: 90)), (.pie, .arc(radiusX: 100_000, radiusY: 100_000, start: 0, end: 90)),
        (.ellipse, .ellipse(radiusX: 100_000, radiusY: 50_000)), (.label, .text("Text")), (.parameter, .text("Value")), (.designator, .text("U?")),
        (.textFrame, .rectangle(.init(x: 100_000, y: 100_000))),
        (.pin, .pin(length: 300_000, conglomerate: 0x18, name: "EN", designator: "3")),
    ]
    for (record, content) in contents {
        var node = SchematicNode(recordKind: record.rawValue, content: content)
        node.part = 1
        if record == .pin {
            node.properties = ["PINNAME_POSITIONCONGLOMERATE": "21", "NAME_CUSTOMPOSITION_MARGIN": "5", "NAME_CUSTOMPOSITION_MARGIN_FRAC": "0", "NAME_CUSTOMFONTID": "1",
                               "NAME_CUSTOMCOLOR": "255", "PINDESIGNATOR_POSITIONCONGLOMERATE": "0", "PINPACKAGELENGTH": "7", "SYMBOL_LINEWIDTH": "1"]
        }
        model = try LibraryEdit.insertObject(id, .node(node)).apply(to: model)
    }
    let bytes = try archive.preservingData(model)
    try await archive.verify(bytes, against: model)
    return bytes
}

/// A value other than `field`'s for its kind.
private func other(_ field: LibraryProperty) -> String {
    switch field.kind {
    case .flag: field.value == "Yes" ? "No" : "Yes"
    case let .choice(options): options.first { $0 != field.value } ?? field.value
    case .color: "#123456"
    case .length: "123.45 mil"
    case .angle: "33°"
    // The fixture's one font: a new combination is appended to the table (its own test).
    case .font: field.value
    case .points: field.value.filter { $0 == ";" }.count == 1 ? "5, 5; 20, 10 mil" : "0, 0; 10, 0; 10, 10; 20, 10 mil"
    default: field.key == "Propagation delay" ? "12.5 ps" : field.value + "Z"
    }
}

private func records(_ data: Data) throws -> [Data] {
    var cursor = LibraryCursor(data), blocks: [Data] = []
    while cursor.offset < data.count { blocks.append(Data(data[try cursor.propblock().range])) }
    return blocks
}

/// Editor-ux F6: every editable field of every symbol object kind (pins with their custom name and designator settings turned on
/// too) is edited through the schema, saved and reopened with the value shown before saving; the other records' bytes, the other
/// pins' side-stream entries and the other streams stay as they were.
@Test func everySymbolFieldSavesReopensAndLeavesTheRestUntouched() async throws {
    let data = try await base(), archive = try await EditableLibraryArchive(data: data, kind: .schematic)
    let model = archive.original, id = model.order[0], sheet = try #require(model.items[id]?.schematic)
    let context = LibraryPropertyContext(unit: .mil, locale: us, fonts: model.items[id]!.fonts, partCount: 2, modeCount: 2, editingSymbol: true)
    let source = try CompoundFile(data: data), sourceRecords = try records(libraryStream(source, "Symbol/Data"))
    let pins = sheet.drawingOrder.filter { sheet.nodes[$0]?.record == .pin }
    var checked = 0
    for (position, nodeID) in sheet.drawingOrder.enumerated() {
        guard let node = sheet.nodes[nodeID], LibraryProperties.fields(.init(.node(node)), context).contains(where: \.editable) else { continue }
        var starts = [LibraryObject(.node(node))]
        if node.record == .pin {
            var custom = starts[0]
            for key in ["Name custom position", "Name custom font", "Designator custom position", "Designator custom font"] { try LibraryProperties.set(key, "Yes", in: &custom, context) }
            starts.append(custom)
        }
        for start in starts {
            for field in LibraryProperties.fields(start, context) where field.editable {
                var edited = start
                try LibraryProperties.set(field.key, other(field), in: &edited, context)
                let label = "\(LibraryProperties.kind(start)) \(field.key)"
                let model2 = try LibraryEdit.replaceObject(id, .node(nodeID), edited.primitive).apply(to: model)
                let bytes = try archive.preservingData(model2)
                try await archive.verify(bytes, against: model2)
                let reopened = try await EditableLibraryArchive(data: bytes, kind: .schematic).original
                let savedSheet = try #require(reopened.items[reopened.order[0]]?.schematic), saved = try #require(savedSheet.nodes[savedSheet.drawingOrder[position]])
                let expected = LibraryProperties.fields(edited, context).map { [$0.key, $0.value] }
                #expect(LibraryProperties.fields(.init(.node(saved)), context).map { [$0.key, $0.value] } == expected, "\(label)")
                // Untouched elsewhere: the other records, streams and pins' side entries.
                let file = try CompoundFile(data: bytes), savedRecords = try records(libraryStream(file, "Symbol/Data"))
                #expect(savedRecords.count == sourceRecords.count, "\(label)")
                for i in sourceRecords.indices where i != position { #expect(savedRecords[i] == sourceRecords[i], "\(label) record \(i)") }
                for stream in source.streams where stream.path != "Symbol/Data" {
                    let before = Data(source.bytes(of: stream)), after = try libraryStream(file, stream.path)
                    if stream.path == "FileHeader", nodeID == sheet.drawingOrder.first, ["Library reference","Description"].contains(field.key) {
                        var a = try libraryProperties(before),b = try libraryProperties(after)
                        #expect(b["LIBREF0"] == model2.items[id]?.name)
                        #expect((b["COMPDESCR0"] ?? "") == model2.items[id]?.description)
                        for key in ["LIBREF0","COMPDESCR0"] { a[key] = nil; b[key] = nil }
                        #expect(a == b, "\(label) preserves unrelated header properties")
                        continue
                    }
                    guard stream.path.hasPrefix("Symbol/Pin"), before != after else { #expect(before == after, "\(label) \(stream.path)"); continue }
                    let index = pins.firstIndex(of: nodeID)
                    let old = try libraryPinSideEntries(before).1.filter { $0.index != index }, new = try libraryPinSideEntries(after).1.filter { $0.index != index }
                    #expect(old.map(\.raw) == new.map(\.raw), "\(label) \(stream.path)")
                }
                checked += 1
            }
        }
    }
    #expect(checked > 150)
}

/// The fields Altium's pin Properties panel has, with the side-stream values of the fixture's pins (PinTextData custom position,
/// the added pin's custom font, package length and symbol line width), and the new streams a first value creates.
@Test func pinFieldsReadAndCreateTheirSideStreams() async throws {
    let data = try await base(), archive = try await EditableLibraryArchive(data: data, kind: .schematic)
    let model = archive.original, id = model.order[0], sheet = try #require(model.items[id]?.schematic)
    let context = LibraryPropertyContext(unit: .mil, locale: us, fonts: model.items[id]!.fonts, partCount: 2, modeCount: 2, editingSymbol: true)
    let pins = sheet.drawingOrder.filter { sheet.nodes[$0]?.record == .pin }
    func fields(_ pin: SchematicNodeID) -> [String: LibraryProperty] {
        Dictionary(uniqueKeysWithValues: LibraryProperties.fields(.init(.node(sheet.nodes[pin]!)), context).map { ($0.key, $0) })
    }
    let second = fields(pins[1]), added = fields(pins[2])
    #expect(Set(second.values.map(\.group)) == ["General", "Symbols", "Location", "Name Font", "Designator Font"])
    #expect(second["Name custom position"]?.value == "Yes" && second["Name margin"]?.value == "0 mil" && second["Name orientation"]?.value == "0°")
    #expect(second["Name relative to"]?.value == "Pin" && second["Designator custom position"]?.value == "No" && second["Designator margin"] == nil)
    #expect(added["Name margin"]?.value == "50 mil" && added["Name orientation"]?.value == "90°" && added["Name font"]?.value == "Arial 12" && added["Name color"]?.value == "#FF0000")
    #expect(added["Package length"]?.value == "70 mil" && added["Symbol line width"]?.value == "Small" && added["Propagation delay"]?.value == "0 ps")
    // The writer keeps a custom text position as stored: such a pin's orientation is read-only, with the reason.
    #expect(second["Orientation"]?.editable == false && second["Orientation"]?.reason != nil && second["X"]?.editable == true && second["X"]?.reason == nil)
    #expect(second["Electrical type"]?.value == "Passive" && second["Inside"]?.value == "No Symbol" && second["Part swap ID"]?.value == "")
    // A first propagation delay and symbol line width create their streams; the part swap ID keeps the pin sequence separator.
    var object = LibraryObject(.node(sheet.nodes[pins[0]]!))
    try LibraryProperties.set(["Propagation delay": "1.5 ns", "Symbol line width": "Small", "Part swap ID": "2", "Pin swap ID": "1"], in: &object, context)
    let edited = try LibraryEdit.replaceObject(id, .node(pins[0]), object.primitive).apply(to: model)
    let bytes = try archive.preservingData(edited)
    try await archive.verify(bytes, against: edited)
    let file = try CompoundFile(data: bytes)
    #expect(file.stream("Symbol/PinPropagationDelay") != nil && file.stream("Symbol/PinSymbolLineWidth") != nil)
    let symbol = try SchematicLibrary(data: bytes).symbol(named: "Symbol", preservingRoot: true).schematic
    let pin = try #require(symbol.nodes[symbol.drawingOrder[sheet.drawingOrder.firstIndex(of: pins[0])!]])
    #expect(pin.properties["PINPROPAGATIONDELAY"] == "1.500000E-009" && pin.properties["SYMBOL_LINEWIDTH"] == "1")
    #expect(pin.properties["SWAPIDPART"] == "2|&|" && pin.properties["SWAPIDGROUP"] == "1")
}

/// A pin whose custom name position is turned off can be rotated, in the same edit or a later one; the writer decides from the
/// resulting text settings, not the stored ones (with the position still custom it refuses).
@Test func aPinRotatesOnceItsCustomTextPositionIsOff() async throws {
    let data = try await base(), archive = try await EditableLibraryArchive(data: data, kind: .schematic)
    let model = archive.original, id = model.order[0], sheet = try #require(model.items[id]?.schematic)
    let context = LibraryPropertyContext(unit: .mil, locale: us, fonts: model.items[id]!.fonts, partCount: 2, modeCount: 2, editingSymbol: true)
    let pin = sheet.drawingOrder.filter { sheet.nodes[$0]?.record == .pin }[1]
    /// One transaction: the fields in turn, each through the schema the previous one left.
    func edit(_ model: EditableLibrary, _ fields: [(String, String)]) throws -> EditableLibrary {
        var object = LibraryObject(.node(model.items[id]!.schematic!.nodes[pin]!))
        for (key, value) in fields { try LibraryProperties.set(key, value, in: &object, context) }
        return try LibraryEdit.replaceObject(id, .node(pin), object.primitive).apply(to: model)
    }
    var rotated = sheet.nodes[pin]!
    if case let .pin(length, flags, name, designator) = rotated.content { rotated.content = .pin(length: length, conglomerate: flags ^ 1, name: name, designator: designator) }
    #expect(throws: LibraryError.self) { try archive.preservingData(LibraryEdit.replaceObject(id, .node(pin), .node(rotated)).apply(to: model)) }
    for edited in [try edit(model, [("Name custom position", "No"), ("Orientation", "90°")]), try edit(edit(model, [("Name custom position", "No")]), [("Orientation", "90°")])] {
        let bytes = try archive.preservingData(edited)
        try await archive.verify(bytes, against: edited)
    }
}

/// Turning a custom name position off clears its rotation and component reference too (only valid with 0x01):
/// the saved PinTextData flags keep only the custom font. The encoder refuses those bits without a custom position.
@Test func customPositionOffClearsRotationAndReference() async throws {
    let data = try await base(), archive = try await EditableLibraryArchive(data: data, kind: .schematic)
    let model = archive.original, id = model.order[0], sheet = try #require(model.items[id]?.schematic)
    let context = LibraryPropertyContext(unit: .mil, locale: us, fonts: model.items[id]!.fonts, partCount: 2, modeCount: 2, editingSymbol: true)
    let pins = sheet.drawingOrder.filter { sheet.nodes[$0]?.record == .pin }
    #expect(sheet.nodes[pins[2]]?.properties["PINNAME_POSITIONCONGLOMERATE"] == "21")
    for fields in [[("Name custom position", "No")], [("Name relative to", "Component"), ("Name custom position", "No")]] {
        var object = LibraryObject(.node(sheet.nodes[pins[2]]!))
        for (key, value) in fields { try LibraryProperties.set(key, value, in: &object, context) }
        let edited = try LibraryEdit.replaceObject(id, .node(pins[2]), object.primitive).apply(to: model)
        let bytes = try archive.preservingData(edited)
        try await archive.verify(bytes, against: edited)
        let entry = try #require(SchematicLibrary.pinSideStream(libraryStream(CompoundFile(data: bytes), "Symbol/PinTextData")).first { $0.0 == 2 })
        #expect(entry.1.first == 0x10)
    }
    #expect(throws: LibraryError.self) { try SchematicLibrary.pinTextPayload(["PINNAME_POSITIONCONGLOMERATE": "4"]) }
}

@Test func delaysAndAltiumFloatsFormat() {
    #expect(PropertyFormat.exponent(1.5e-9) == "1.500000E-009" && PropertyFormat.exponent(0) == "0.000000E+000")
    #expect(PropertyFormat.parseDelay("12.5", locale: us) == 12.5e-12 && PropertyFormat.parseDelay("2ns", locale: us) == 2e-9 && PropertyFormat.parseDelay("fast", locale: us) == nil)
    #expect(PropertyFormat.delay("1.500000E-009", locale: us) == "1500 ps" && PropertyFormat.delay("", locale: us) == "0 ps")
}

/// A schema edit is one undoable transaction: undo returns the symbol to its saved state.
@Test func aSymbolFieldEditUndoesToClean() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: "Fixture.SchLib"); try await base().write(to: url)
    let store = DocumentStore(), owner = DocumentStore.Owner.make(), session = try await store.library(at: url, for: owner), current = await session.current
    let item = current.document.order[0], sheet = try #require(current.document.items[item]?.schematic)
    let pin = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .pin })
    let context = LibraryPropertyContext(unit: .mil, locale: us, fonts: current.document.items[item]!.fonts)
    var object = LibraryObject(.node(sheet.nodes[pin]!))
    try LibraryProperties.set(["Package length": "20", "Name custom position": "Yes"], in: &object, context)
    _ = try await session.apply([.replaceObject(item, .node(pin), object.primitive)], base: current.token)
    #expect(await session.state().dirty)
    _ = try await session.undo()
    #expect(await !session.state().dirty)
    #expect(await session.current.document.items[item]?.schematic?.nodes[pin] == sheet.nodes[pin])
    await store.releaseLibraryOwner(owner)
}

/// Editor-ux J5: a font combination the symbol's table lacks is appended to the item's fonts on Apply; the SchLib saves and
/// reopens with the text in that font.
@Test func aNewFontCombinationIsAppendedToTheSymbolTableAndReopens() async throws {
    let data = try await base(), archive = try await EditableLibraryArchive(data: data, kind: .schematic)
    var model = archive.original
    let id = model.order[0], sheet = try #require(model.items[id]?.schematic)
    let textID = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .label })
    let context = LibraryPropertyContext(unit: .mil, locale: us, fonts: model.items[id]!.fonts)
    var object = LibraryObject(.node(sheet.nodes[textID]!))
    try LibraryProperties.set("Font", "Courier New 13 Bold Italic", in: &object, context)
    model = try LibraryEdit.replaceObject(id, .node(textID), object.primitive, fonts: context.fonts + context.added.fonts).apply(to: model)
    let bytes = try archive.preservingData(model)
    func fontTokens(_ data: Data) throws -> [Data] {
        let c = try CompoundFile(data: data)
        var cursor = LibraryCursor(try libraryStream(c, "FileHeader"))
        return try cursor.propblock().payload.split(separator: 124).filter { token in
            let key = String(decoding: token.prefix { $0 != 61 }, as: UTF8.self).uppercased()
            return ["FONTNAME1", "SIZE1", "BOLD1", "ITALIC1", "UNDERLINE1", "STRIKEOUT1", "ROTATION1"].contains(key)
        }.map(Data.init)
    }
    #expect(try fontTokens(data) == fontTokens(bytes))
    let header = try libraryProperties(libraryStream(CompoundFile(data: bytes), "FileHeader"))
    #expect(header["SIZE2"] == "13" && header["BOLD2"] == "T" && header["ITALIC2"] == "T")
    #expect(header["UNDERLINE2"] == nil && header["STRIKEOUT2"] == nil && header["ROTATION2"] == nil)
    let reopened = try await EditableLibraryArchive(data: bytes, kind: .schematic).original
    let saved = try #require(reopened.items[reopened.order[0]]), savedSheet = try #require(saved.schematic)
    let text = try #require(savedSheet.drawingOrder.compactMap { savedSheet.nodes[$0] }.first { $0.record == .label })
    #expect(saved.fonts.count == 2 && saved.fonts[text.font - 1] == .init(name: "Courier New", size: 13, bold: true, italic: true))
}

/// PinFunctionData: the defined functions of a pin are read into its keys and shown read-only as
/// "Functions"; the stream is saved byte-identical, also after an edit of another object. (Text built here, not the evidence file.)
@Test func pinDefinedFunctionsAreReadShownAndKeptByteIdentical() async throws {
    let text = "|PINDEFINEDFUNCTIONSCOUNT=2|PINDEFINEDFUNCTION1=AMQ_F1|PINDEFINEDFUNCTION2=AMQ_F2".data(using: .utf16LittleEndian)!
    let stream = try libraryPropertiesBlock(["HEADER": "PinFunctionData", "WEIGHT": "1"])
        + libraryPinSideBlock(index: 0, compressed: libraryDeflate(libraryLE(UInt32(text.count)) + text))
    let original = try CompoundFile(data: LibraryFixture.schematic()).rebuilt(changing: ["Symbol/PinFunctionData": stream])
    let archive = try await EditableLibraryArchive(data: original, kind: .schematic)
    let model = archive.original, id = model.order[0], sheet = try #require(model.items[id]?.schematic)
    let pins = sheet.drawingOrder.filter { sheet.nodes[$0]?.record == .pin }
    #expect(sheet.nodes[pins[0]]?.properties["PINDEFINEDFUNCTIONSCOUNT"] == "2" && sheet.nodes[pins[1]]?.properties["PINDEFINEDFUNCTIONSCOUNT"] == nil)
    let context = LibraryPropertyContext(unit: .mil, locale: us, fonts: model.items[id]!.fonts, partCount: 2, modeCount: 2, editingSymbol: true)
    func functions(_ pin: SchematicNodeID) -> LibraryProperty? { LibraryProperties.fields(.init(.node(sheet.nodes[pin]!)), context).first { $0.key == "Functions" } }
    #expect(functions(pins[0])?.value == "AMQ_F1, AMQ_F2" && functions(pins[0])?.editable == false && functions(pins[1]) == nil)
    let line = sheet.drawingOrder[3]
    let moved = try LibraryEdit.move(id, [.node(line)], dx: 100, dy: 200).apply(to: model)
    let bytes = try archive.preservingData(moved); try await archive.verify(bytes, against: moved)
    #expect(try libraryStream(CompoundFile(data: bytes), "Symbol/PinFunctionData") == libraryStream(archive.container, "Symbol/PinFunctionData"))
}
