import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived
import SwiftiumTestSupport
@testable import SwiftiumSession

private let conversionPairs: [(SchematicRecord, SchematicRecord)] = [
    (.rectangle, .roundRectangle), (.roundRectangle, .rectangle), (.arc, .ellipticalArc), (.ellipticalArc, .arc),
    (.arc, .ellipse), (.arc, .pie), (.polyline, .polygon), (.polygon, .polyline), (.polyline, .bezier), (.bezier, .polyline),
    (.line, .polyline), (.polyline, .line), (.ellipse, .arc), (.pie, .ellipse)
]
private func conversionNode(_ record: SchematicRecord) -> SchematicNode {
    var node = SchematicNode.altiumDefault(record)
    switch record {
    case .rectangle, .roundRectangle: node.content = .rectangle(.init(x: 20_000_000, y: 10_000_000))
    case .arc, .pie: node.content = .arc(radiusX: 3_000_000, radiusY: 3_000_000, start: 30, end: 270)
    case .ellipticalArc: node.content = .arc(radiusX: 3_000_000, radiusY: 6_000_000, start: 30, end: 270)
    case .ellipse: node.content = .ellipse(radiusX: 3_000_000, radiusY: 6_000_000)
    case .bezier: node.content = .path([.init(), .init(x: 1_000_000, y: 2_000_000), .init(x: 2_000_000, y: 2_000_000), .init(x: 3_000_000)], closed: false)
    case .line: node.content = .path([.init(), .init(x: 3_000_000)], closed: false)
    default: node.content = .path([.init(), .init(x: 3_000_000), .init(x: 3_000_000, y: 3_000_000)], closed: record == .polygon)
    }
    node.color = 128; node.areaColor = 11599871; node.lineWidth = 2
    node.lineStyle = [.arc, .pie, .bezier].contains(record) ? 0 : 2
    node.solid = true; node.transparent = true
    node.part = 1; node.displayMode = 1
    node.properties["UNIQUEID"] = "SHAPEUID"; node.properties["PRIVATEFACT"] = "retained"
    return node
}
private func conversionFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Test(arguments: conversionPairs)
func shapeConversionSheetSavesReopensAndUndoes(_ pair: (SchematicRecord, SchematicRecord)) async throws {
    let (source, target) = pair
    let folder = try conversionFolder(); defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "Shape.SchDoc")
    let empty = try SchematicDocument.newSheet()
    var sheet = empty.schematic, node = conversionNode(source)
    // A two-point polyline is the only path convertible to a single line.
    if target == .line { node.content = .path([.init(), .init(x: 3_000_000)], closed: false) }
    node.parent = sheet.drawingOrder[0]
    let shape = sheet.nodes.append(node); sheet.drawingOrder.append(shape)
    var tail = SchematicNode.altiumDefault(.label); tail.content = .text("After")
    tail.parent = node.parent; sheet.drawingOrder.append(sheet.nodes.append(tail))
    let original = try empty.preservingData(sheet); try original.write(to: url)
    let project = try await ProjectSession.open(document: url, store: DocumentStore()), editor = try await project.sheetEditor(at: url.path)
    let before = await editor.current, oldSheet = before.document.schematic, oldID = oldSheet.drawingOrder[1]
    let old = try #require(oldSheet.nodes[oldID]), draft = try old.converted(to: target)
    let result = try await editor.apply([.convert(oldID, draft)], base: before.token)
    let after = await editor.current.document.schematic, newID = after.drawingOrder[1]
    #expect(newID != oldID && after.nodes[oldID] == nil && after.drawingOrder[2] == oldSheet.drawingOrder[2])
    #expect(result.changes.added.map(\.slot) == [newID.slot] && result.changes.removed.map(\.slot) == [oldID.slot])
    #expect(after.nodes[newID]?.parent == old.parent && after.nodes[newID]?.part == old.part && after.nodes[newID]?.displayMode == old.displayMode)
    #expect(await editor.state().undoCount == 1)
    try await editor.save()
    let saved = try SchematicDocument(contentsOf: url), reopened = saved.schematic.nodes[saved.schematic.drawingOrder[1]]!
    expectConverted(reopened, draft: draft)
    _ = try await editor.undo(); #expect(await editor.current.document.schematic.nodes[oldID] == old)
    try await editor.save(); #expect(try Data(contentsOf: url) == original)
    await project.close()
}

@Test(arguments: conversionPairs)
func shapeConversionLibrarySavesReopensAndUndoes(_ pair: (SchematicRecord, SchematicRecord)) async throws {
    let (source, target) = pair
    let folder = try conversionFolder(); defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "Shape.SchLib"), archive = try await EditableLibraryArchive(data: LibraryFixture.schematic(), kind: .schematic)
    let item = archive.original.order[0]
    var node = conversionNode(source)
    if target == .line { node.content = .path([.init(), .init(x: 3_000_000)], closed: false) }
    var initial = try LibraryEdit.insertObject(item, .node(node)).apply(to: archive.original)
    var tail = SchematicNode.altiumDefault(.label); tail.content = .text("After")
    initial = try LibraryEdit.insertObject(item, .node(tail)).apply(to: initial)
    let original = try archive.preservingData(initial); try original.write(to: url)
    let store = DocumentStore(), owner = DocumentStore.Owner.make(), editor = try await store.library(at: url, for: owner)
    let before = await editor.current, itemID = before.document.order[0], sheet = before.document.items[itemID]!.schematic!
    let index = sheet.drawingOrder.count - 3, oldID = sheet.drawingOrder[index], old = sheet.nodes[oldID]!
    let draft = try old.converted(to: target)
    _ = try await editor.apply([.convertObject(itemID, oldID, draft)], base: before.token)
    let after = await editor.current.document.items[itemID]!.schematic!, newID = after.drawingOrder[index]
    #expect(newID != oldID && after.nodes[oldID] == nil && after.drawingOrder.enumerated().allSatisfy { $0.offset == index || $0.element == sheet.drawingOrder[$0.offset] })
    #expect(after.nodes[newID]?.parent == old.parent && after.nodes[newID]?.part == old.part && after.nodes[newID]?.displayMode == old.displayMode)
    #expect(await editor.state().undoCount == 1)
    try await editor.save()
    let saved = try SchematicLibrary(contentsOf: url).symbol(named: "Symbol", preservingRoot: true).schematic
    expectConverted(saved.nodes[saved.drawingOrder[index]]!, draft: draft)
    _ = try await editor.undo(); #expect(await editor.current.document.hasSameContent(as: before.document))
    try await editor.save(); #expect(try Data(contentsOf: url) == original)
    await store.releaseLibraryOwner(owner)
}
private func expectConverted(_ node: SchematicNode, draft: SchematicNode) {
    #expect(node.recordKind == draft.recordKind && node.content == draft.content && node.uniqueID == "SHAPEUID")
    #expect(node.color == draft.color && node.areaColor == draft.areaColor && node.lineWidth == draft.lineWidth && node.lineStyle == draft.lineStyle)
    #expect(node.solid == draft.solid && node.transparent == draft.transparent && node.properties["PRIVATEFACT"] == "retained")
    if node.record == .roundRectangle { #expect(node[coordinate: "CORNERXRADIUS"] == draft[coordinate: "CORNERXRADIUS"]) }
}

@Test func shapeConversionDefaultsAndGeometry() throws {
    let rectangle = conversionNode(.rectangle)
    let round = try rectangle.converted(to: .roundRectangle)
    #expect(round[coordinate: "CORNERXRADIUS"] == 1_000_000 && round[coordinate: "CORNERYRADIUS"] == 1_000_000)
    #expect(try rectangle.converted(to: .roundRectangle, grid: 600_000)[coordinate: "CORNERXRADIUS"] == 1_200_000)
    #expect(try round.converted(to: .rectangle).properties["CORNERXRADIUS"] == nil)
    #expect(try conversionNode(.ellipticalArc).converted(to: .arc).content == .arc(radiusX: 3_000_000, radiusY: 3_000_000, start: 30, end: 270))
    #expect(try conversionNode(.arc).converted(to: .ellipse).content == .ellipse(radiusX: 3_000_000, radiusY: 3_000_000))
    let bezier = try conversionNode(.polyline).converted(to: .bezier)
    guard case let .path(p, false) = bezier.content else { Issue.record("Missing cubic"); return }
    #expect(p == [.init(), .init(x: 1_000_000), .init(x: 2_000_000), .init(x: 3_000_000), .init(x: 3_000_000, y: 1_000_000), .init(x: 3_000_000, y: 2_000_000), .init(x: 3_000_000, y: 3_000_000)])
    #expect(try bezier.converted(to: .polyline).content == conversionNode(.polyline).content)
    #expect(try conversionNode(.bezier).converted(to: .polyline).content == .path([.init(), .init(x: 3_000_000)], closed: false))
    var line = conversionNode(.polyline); line.properties["STARTLINESHAPE"] = "2"; line.properties["ENDLINESHAPE"] = "4"
    let polygon = try line.converted(to: .polygon)
    #expect(polygon.solid && polygon.transparent && polygon.properties["STARTLINESHAPE"] == nil && polygon.properties["ENDLINESHAPE"] == nil)
    #expect(try polygon.converted(to: .polyline).solid == false)
    #expect(try line.converted(to: .bezier).lineStyle == 0)
    #expect(try conversionNode(.ellipticalArc).converted(to: .arc).lineStyle == 0)
}

@Test func shapeConversionRefusesUnsafeChangesBeforeSaving() async throws {
    var sheet = try SchematicDocument.newSheet().schematic, node = conversionNode(.rectangle)
    node.parent = sheet.drawingOrder[0]
    let id = sheet.nodes.append(node); sheet.drawingOrder.append(id)
    #expect(throws: CommandError.refused(reason: "Shape conversion must stay within the rectangle, arc or path family")) { try node.converted(to: .arc) }
    #expect(throws: CommandError.self) { try SchematicEdit.replace(id, node.converted(to: .roundRectangle)).apply(to: sheet) }
    #expect(throws: CommandError.self) { try SchematicEdit.convert(id, conversionNode(.arc)).apply(to: sheet) }
    var child = SchematicNode.altiumDefault(.parameter); child.parent = id
    sheet.drawingOrder.append(sheet.nodes.append(child))
    #expect(throws: CommandError.refused(reason: "A shape with owned children cannot be converted")) { try SchematicEdit.convert(id, node.converted(to: .roundRectangle)).apply(to: sheet) }
    let archive = try await EditableLibraryArchive(data: LibraryFixture.schematic(), kind: .schematic), item = archive.original.order[0]
    let root = archive.original.items[item]!.schematic!.drawingOrder[0]
    #expect(throws: CommandError.self) { try LibraryEdit.convertObject(item, root, node).apply(to: archive.original) }
    var short = conversionNode(.line)
    #expect(throws: CommandError.self) { try short.converted(to: .polygon) }
    short.recordKind = SchematicRecord.bezier.rawValue
    #expect(throws: CommandError.self) { try short.converted(to: .polyline) }
    #expect(throws: CommandError.self) { try node.converted(to: .roundRectangle, grid: 0) }
    var malformed = node; malformed.content = .ellipse(radiusX: 1, radiusY: 1)
    #expect(throws: CommandError.self) { try malformed.converted(to: .roundRectangle) }
    var styledArc = conversionNode(.arc); styledArc.lineStyle = 2
    #expect(throws: (any Error).self) { try symbolProperties(styledArc) }
}

@Test func shapeConversionKeepsIdentityAndExplicitGraphicDefaults() throws {
    let document = try SchematicDocument.newSheet()
    var sheet = document.schematic, old = conversionNode(.rectangle)
    old.parent = sheet.drawingOrder[0]
    old.properties["LINESTYLE"] = "0"; old.properties["LINESTYLEEXT"] = "0"; old.lineStyle = 0
    let id = sheet.nodes.append(old); sheet.drawingOrder.append(id)
    // New graphic encoding must keep explicit fields that are not synthesized by the typed encoder.
    _ = try SchematicDocument(data: document.preservingData(sheet))
    var draft = try old.converted(to: .roundRectangle)
    draft.parent = nil; draft.part = -1; draft.displayMode = 0; draft.properties["UNIQUEID"] = "CHANGEDX"
    let added = try sheet.convert(id, to: draft), stored = sheet.nodes[added]!
    #expect(stored.parent == old.parent && stored.part == 1 && stored.displayMode == 1 && stored.uniqueID == old.uniqueID)
    #expect(stored.color == old.color && stored.areaColor == old.areaColor && stored.lineWidth == old.lineWidth)
    #expect(stored.solid == old.solid && stored.transparent == old.transparent)
    _ = try SchematicDocument(data: document.preservingData(sheet))
}

@Test func shapeConversionPreviewKeepsPainterOrderAndLiveSlots() throws {
    var sheet = try SchematicDocument.newSheet().schematic
    for _ in 0..<24 {
        var node = conversionNode(.rectangle); node.parent = sheet.drawingOrder[0]; node.part = -1; node.displayMode = 0
        sheet.drawingOrder.append(sheet.nodes.append(node))
    }
    let id = sheet.drawingOrder[1], keep = sheet.drawingOrder[2], slots = sheet.nodes.slotCount
    let edit = SchematicEdit.convert(id, try sheet.nodes[id]!.converted(to: .roundRectangle))
    let shown = try SheetPreview(sheet).build([edit], keep: [keep])
    let identities = shown.objects.compactMap { $0.identity.schematic }
    #expect(identities.first != keep && identities.last == keep && shown.touched.contains(id))
    #expect(sheet.nodes.slotCount == slots && sheet.nodes[id]?.record == .rectangle)
    let repeated = try SheetPreview(sheet).build([edit], keep: [keep])
    #expect(shown.objects.compactMap { $0.identity.schematic } == repeated.objects.compactMap { $0.identity.schematic })
}
