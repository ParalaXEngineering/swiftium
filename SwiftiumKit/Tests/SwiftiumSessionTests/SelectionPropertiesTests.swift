import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumSession

@Suite struct SelectionPropertiesTests {
    @Test func sharedReadOnlyReasonSurvivesTheSetMerge() throws {
        let reason = "A region keeps its layer when saved"
        let row = LibraryProperty(key: "Layer", group: "General", kind: .text, editable: false, value: "Top", reason: reason)
        let shared = try #require(LibraryProperties.common([[row], [row]]).first)
        #expect(!shared.editable && shared.reason == reason)
        var editable = row; editable.editable = true; editable.reason = nil
        for rows in [[[row], [editable]], [[editable], [row]], [[row], []]] {
            let merged = try #require(LibraryProperties.common(rows).first)
            #expect(!merged.editable && merged.reason == "Not editable for every selected object")
        }
    }

    private func folder() throws -> URL {
        let url = Corpus.package.appending(path: ".build/i3b-session/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func context(_ sheet: Schematic) -> LibraryPropertyContext {
        var context = LibraryProperties.sheetContext(sheet, selected: nil, info: nil, context: .init(unit: .mil))
        context.locale = Locale(identifier: "en_US_POSIX")
        return context
    }
    @Test func wireAppearanceKeepsIdentitiesVerticesAndUnselectedNeighborWithOneUndo() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "W.SchDoc")
        let bytes = schematicFixture(["|RECORD=31",
            "|RECORD=27|UNIQUEID=AAAAAAAB|COLOR=255|LOCATIONCOUNT=2|X1=0|Y1=0|X2=100|Y2=0",
            "|RECORD=27|UNIQUEID=AAAAAAAC|COLOR=65535|LOCATIONCOUNT=2|X1=100|Y1=0|X2=200|Y2=0",
            "|RECORD=27|UNIQUEID=AAAAAAAD|COLOR=16711680|LOCATIONCOUNT=2|X1=200|Y1=0|X2=300|Y2=0"])
        try bytes.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.sheetEditor(at: file.path), current = await editor.current, sheet = current.document.schematic
        let ids = Array(sheet.drawingOrder[1...2]), neighbor = sheet.drawingOrder[3]
        let edits = try SheetInteraction.properties(ids, in: sheet, fields: ["Color": "#0000FF"], context: context(sheet))
        _ = try await editor.apply(edits, base: current.token)
        let after = await editor.current.document.schematic
        #expect(after.drawingOrder == sheet.drawingOrder && Array(after.nodes.ids) == Array(sheet.nodes.ids))
        for id in ids {
            var original = sheet.nodes[id]!; original.color = 0xFF0000
            #expect(after.nodes[id] == original)
        }
        #expect(after.nodes[neighbor] == sheet.nodes[neighbor])
        #expect(await editor.state().undoCount == 1)
        let saved = folder.appending(path: "Changed.SchDoc"); try await editor.save(to: saved)
        let reopened = try SchematicDocument(contentsOf: saved).schematic
        #expect(reopened.drawingOrder.count == 4)
        #expect(reopened.drawingOrder.dropFirst().map { reopened.nodes[$0]!.content } == sheet.drawingOrder.dropFirst().map { sheet.nodes[$0]!.content })
        _ = try await editor.undo()
        let restored = folder.appending(path: "Undo.SchDoc"); try await editor.save(to: restored)
        #expect(try Data(contentsOf: restored) == bytes)
        await project.close()
    }
    @Test func setEditTouchesOnlyFontOnThreeLabelsAndUndoesOnce() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "S.SchDoc")
        let bytes = schematicFixture(["|RECORD=31|SYSTEMFONT=2|FONTIDCOUNT=2|SIZE1=10.1256|FONTNAME1=Arial|SIZE2=12|FONTNAME2=Courier New|BOLD2=T",
            "|RECORD=25|TEXT=A|LOCATION.X=100|FONTID=0|COLOR=255",
            "|RECORD=25|TEXT=B|LOCATION.X=200|FONTID=2|ORIENTATION=1",
            "|RECORD=25|TEXT=C|LOCATION.X=300|FONTID=1"])
        try bytes.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.sheetEditor(at: file.path), current = await editor.current, sheet = current.document.schematic
        let ids = Array(sheet.drawingOrder.dropFirst()), context = context(sheet)
        let values = try ids.map { try SheetInteraction.propertyObject($0, in: sheet) }
        #expect(LibraryProperties.shared(values, context).first { $0.key == "Font" }?.mixed == true)
        #expect(throws: CommandError.self) { try SheetInteraction.properties(ids, in: sheet, fields: ["Font size": "-1"], context: context) }
        #expect(throws: CommandError.self) { try SheetInteraction.properties(ids, in: sheet, fields: ["Font bold": "true"], context: context) }
        #expect(throws: CommandError.self) { try SheetInteraction.properties(ids, in: sheet, fields: ["Font": "Arial 18", "Font size": "20"], context: context) }
        #expect(await editor.state().undoCount == 0)
        let componentContext = self.context(sheet)
        let components = try LibraryProperties.setting(["Font family": "Courier New", "Font italic": "Yes", "Font bold": "No"], in: values, componentContext)
        for (original, changed) in zip(values, components) {
            guard case let .node(before) = original.primitive, case let .node(after) = changed.primitive else { Issue.record("Expected label"); continue }
            let font = try #require(componentContext.font(after.font))
            #expect(font.name == "Courier New" && font.italic && !font.bold && font.size == componentContext.font(before.font)?.size)
        }
        let edits = try SheetInteraction.properties(ids, in: sheet, fields: ["Font size": "18"], context: context)
        _ = try await editor.apply(edits, base: current.token, label: "Edit labels")
        let changed = await editor.current.document.schematic
        #expect(await editor.state().undoCount == 1)
        for id in ids {
            var before = try #require(sheet.nodes[id]), after = try #require(changed.nodes[id])
            before.font = after.font
            #expect(before == after)
        }
        let copy = folder.appending(path: "Copy.SchDoc"); try await editor.save(to: copy)
        let reopened = try SchematicDocument(contentsOf: copy).schematic, reopenedContext = self.context(reopened)
        for (old, new) in zip(ids, reopened.drawingOrder.dropFirst()) {
            let savedFont = try #require(reopenedContext.font(reopened.nodes[new]!.font)), originalFont = try #require(context.font(sheet.nodes[old]!.font))
            #expect(savedFont.size == 18 && savedFont.name == originalFont.name && savedFont.bold == originalFont.bold)
        }
        _ = try await editor.undo()
        #expect(await editor.state().undoCount == 0)
        #expect(await editor.current.document.schematic.hasSameContent(as: sheet))
        let undo = folder.appending(path: "Undo.SchDoc"); try await editor.save(to: undo)
        #expect(try Data(contentsOf: undo) == bytes && Data(contentsOf: file) == bytes)
        await project.close()
    }
    @Test func sharedFieldsUseEachObjectsInspectionFacts() throws {
        let objects = [LibraryObject](repeating: .init(.node(.altiumDefault(.component))), count: 2)
        let contexts = ["R0603", "C0805"].map { footprint in
            var context = LibraryPropertyContext(unit: .mil)
            context.editingComponent = true
            context.componentDetails = [.init("Footprint", footprint), .init("Source library", "Parts.SchLib")]
            return context
        }
        let schema = LibraryProperties.shared(objects, context: { contexts[$0] })
        let footprint = try #require(schema.first { $0.key == "Footprint" })
        #expect(footprint.mixed && !footprint.editable && footprint.reason != nil)
        let library = try #require(schema.first { $0.key == "Source library" })
        #expect(!library.mixed && library.value == "Parts.SchLib")
    }
    @Test func systemFontReferencesStayZeroUntilTheirFontChanges() throws {
        let sheet = try SchematicDocument(data: schematicFixture([
            "|RECORD=31|SYSTEMFONT=2|FONTIDCOUNT=2|SIZE1=10|FONTNAME1=Arial|SIZE2=12|FONTNAME2=Courier New|BOLD2=T",
            "|RECORD=25|TEXT=A|FONTID=0", "|RECORD=25|TEXT=B|FONTID=2"
        ])).schematic
        let context = context(sheet), values = try sheet.drawingOrder.dropFirst().map { try SheetInteraction.propertyObject($0, in: sheet) }
        #expect(context.font(0) == context.font(2))
        #expect(LibraryProperties.shared(values, context).first { $0.key == "Font" }?.mixed == false)
        #expect(try LibraryProperties.setting(["Font size": "12"], in: values, context) == values)
        let textOnly = try LibraryProperties.setting(["Text": "Changed"], in: values, context)
        for (before, after) in zip(values, textOnly) {
            guard case let .node(original) = before.primitive, case let .node(changed) = after.primitive else { Issue.record("Expected label"); continue }
            #expect(changed.font == original.font && changed.properties["FONTID"] == original.properties["FONTID"])
        }
        #expect(context.added.fonts.isEmpty)
        var fallback = context; fallback.systemFont = 99
        #expect(fallback.font(0) == context.font(1))
        fallback.fonts = []
        #expect(fallback.font(0) == SchematicFont())
        #expect(fallback.font(99) == nil && fallback.font(-1) == nil)
    }
    @Test func mixedKindsExposeOnlySharedKeysAndRefuseReadOnlyOrInvalidFields() throws {
        let sheet = try SchematicDocument(data: schematicFixture(["|RECORD=31", "|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=100|X2=100|Y2=100", "|RECORD=25|TEXT=A|COLOR=255"])).schematic
        let ids = Array(sheet.drawingOrder.dropFirst()), context = context(sheet)
        let values = try ids.map { try SheetInteraction.propertyObject($0, in: sheet) }
        let schema = LibraryProperties.shared(values, context)
        #expect(schema.contains { $0.key == "Color" && $0.mixed && $0.editable })
        #expect(!schema.contains { ["Vertices", "Text", "Font", "Length"].contains($0.key) })
        let edits = try SheetInteraction.properties(ids, in: sheet, fields: ["Color": "#123456"], context: context)
        #expect(edits.count == 2)
        #expect(throws: CommandError.self) { try SheetInteraction.properties(ids, in: sheet, fields: ["Text": "Lost wire"], context: context) }
        #expect(throws: CommandError.self) { try SheetInteraction.properties(ids, in: sheet, fields: ["Font size": "18"], context: context) }
        #expect(throws: CommandError.self) { try SheetInteraction.properties(ids, in: sheet, fields: ["Color": "invalid"], context: context) }
        #expect(throws: CommandError.self) { try SheetInteraction.properties([], in: sheet, fields: [:], context: context) }
        let line = LibraryObject(.node(.altiumDefault(.line)))
        let readonly = LibraryProperties.shared([line, line], context).first { $0.key == "Length" }
        #expect(readonly?.editable == false && readonly?.reason != nil)
        var pin = SchematicNode.altiumDefault(.pin)
        let plain = pin
        pin.properties["PINNAME_POSITIONCONGLOMERATE"] = "16"; pin.properties["NAME_CUSTOMFONTID"] = "1"
        let pins = [LibraryObject(.node(pin)), LibraryObject(.node(plain))]
        let custom = try #require(LibraryProperties.shared(pins, context).first { $0.key == "Name font" })
        #expect(!custom.editable && custom.reason != nil)
        #expect(throws: CommandError.self) { try LibraryProperties.setting(["Name font size": "18"], in: pins, context) }
    }
    @Test(arguments: [true, false]) func librarySetEditsPreserveOtherFieldsAndUndoBytes(schematic: Bool) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let bytes = schematic ? LibraryFixture.schematic() : LibraryFixture.pcb(stackPads: true)
        let file = folder.appending(path: schematic ? "L.SchLib" : "L.PcbLib"); try bytes.write(to: file)
        let store = DocumentStore(), owner = DocumentStore.Owner.make(), editor = try await store.library(at: file, for: owner)
        let current = await editor.current, itemID = current.document.order[0], item = current.document.items[itemID]!
        let context = LibraryProperties.context(.mil, fonts: item.fonts, board: item.board)
        let ids: [LibraryObjectID]
        let fields: [String: String]
        if let sheet = item.schematic {
            ids = Array(sheet.drawingOrder.filter { sheet.nodes[$0]?.record == .pin || sheet.nodes[$0]?.record == .line }.prefix(2)).map(LibraryObjectID.node)
            fields = ["Color": "#123456"]
        } else { ids = item.board!.pads.ids.map(LibraryObjectID.pad); fields = ["Size X": "70 mil"] }
        #expect(ids.count == 2)
        let edits = try LibraryInteraction.properties(ids, item: itemID, in: item, fields: fields, context: context)
        _ = try await editor.apply(edits, base: current.token)
        #expect(await editor.state().undoCount == 1)
        let changed = await editor.current.document.items[itemID]!
        for id in ids {
            let value = try LibraryInteraction.propertyObject(id, in: changed)
            #expect(LibraryProperties.fields(value, context).first { $0.key == fields.keys.first! }?.value == (schematic ? "#123456" : "70 mil"))
        }
        let output = folder.appending(path: schematic ? "Copy.SchLib" : "Copy.PcbLib"); try await editor.save(to: output)
        let reopened = try await EditableLibraryArchive(data: Data(contentsOf: output), kind: schematic ? .schematic : .pcb)
        #expect(reopened.original.items[reopened.original.order[0]]?.name == item.name)
        _ = try await editor.undo()
        let undo = folder.appending(path: schematic ? "Undo.SchLib" : "Undo.PcbLib"); try await editor.save(to: undo)
        #expect(try Data(contentsOf: undo) == bytes && Data(contentsOf: file) == bytes)
        await store.releaseLibraryOwner(owner)
    }
    @Test func nativeSetEditKeepsRecordKeysOrderEncodingAndUntouchedBytes() async throws {
        let source = Corpus.root.appending(path: "openrex-v1i1/design/[03] - CPU - DDR3, DDR3 MEM.SchDoc")
        guard FileManager.default.fileExists(atPath: source.path) else { try Test.cancel("Native DDR3 sheet unavailable") }
        let bytes = try Data(contentsOf: source), folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Native.SchDoc"); try bytes.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.sheetEditor(at: file.path), current = await editor.current, document = current.document, sheet = document.schematic
        let ids = Array(sheet.drawingOrder.filter { sheet.nodes[$0]?.record == .netLabel }.prefix(3))
        #expect(ids.count == 3)
        let edits = try SheetInteraction.properties(ids, in: sheet, fields: ["Color": "#123456"], context: context(sheet))
        _ = try await editor.apply(edits, base: current.token)
        let output = folder.appending(path: "Edited.SchDoc"); try await editor.save(to: output)
        let saved = try SchematicDocument(contentsOf: output)
        func raw(_ document: SchematicDocument, _ id: SchematicNodeID) -> Data {
            let ref = document.schematic.nodes.source(of: id)!
            return Data(document.streams[Int(ref.stream)].data[ref.range])
        }
        func tokens(_ data: Data) -> [Data] { data.dropFirst(4).dropLast().split(separator: 124).map(Data.init) }
        for (old, new) in zip(sheet.drawingOrder, saved.schematic.drawingOrder) {
            if ids.contains(old) {
                func unchanged(_ data: Data) -> [Data] { tokens(data).filter { String(decoding: $0.prefix { $0 != 61 }, as: UTF8.self).uppercased() != "COLOR" } }
                #expect(unchanged(raw(document, old)) == unchanged(raw(saved, new)))
                #expect(saved.schematic.nodes[new]?.color == 0x563412)
            } else { #expect(raw(document, old) == raw(saved, new)) }
        }
        #expect(try Data(contentsOf: source) == bytes)
        await project.close()
    }
    @Test func disabledExactHitDoesNotHideAnEnabledNearbyWire() throws {
        var sheet = Schematic()
        let wire = sheet.nodes.append(.altiumDefault(.wire)), bus = sheet.nodes.append(.altiumDefault(.bus))
        let objects = [(wire, 4.0), (bus, 0.0)].map { id, y in
            PCBSceneObject(identity: .schematic(id), layer: .schematic, geometry: .track(start: .init(x: 0, y: y), end: .init(x: 100, y: y), width: 1))
        }
        let scene = PCBScene(objects: objects, layers: [], bounds: .init(minX: 0, minY: 0, maxX: 100, maxY: 4), document: sheet.document)
        let filter = SelectionFilter(disabled: ["Bus"])
        #expect(filter.allows("Wire") && !filter.allows("Bus"))
        #expect(SchematicPicker.candidates(scene, sheet: sheet, at: .init(x: 50, y: 0), tolerance: 5) == [bus])
        let found = SchematicPicker.candidates(scene, sheet: sheet, at: .init(x: 50, y: 0), tolerance: 5, allowing: { filter.allows(SelectionFilter.kind($0, in: sheet)) })
        #expect(found == [wire])
    }
    @Test func ownedTextKindsCanBePickedAndRectangleSelectedIndependently() throws {
        let sheet = try SchematicDocument(data: schematicFixture([
            "|RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial",
            "|RECORD=15|LOCATION.X=0|LOCATION.Y=0|XSIZE=100|YSIZE=100",
            "|RECORD=32|OWNERINDEX=1|TEXT=MMMM|LOCATION.X=100|LOCATION.Y=100|FONTID=1",
            "|RECORD=33|OWNERINDEX=1|TEXT=MMMM|LOCATION.X=100|LOCATION.Y=100|FONTID=1",
            "|RECORD=215|LOCATION.X=300|LOCATION.Y=0|XSIZE=100|YSIZE=100",
            "|RECORD=217|OWNERINDEX=4|TEXT=MMMM|LOCATION.X=100|LOCATION.Y=100|FONTID=1"
        ])).schematic
        let scene = SchematicSceneBuilder.build(sheet, fonts: [.init(name: "Arial", size: 10)])
        let records: [SchematicRecord] = [.sheetName, .sheetFileName, .harnessType]
        let ids = sheet.drawingOrder.filter { sheet.nodes[$0]?.record.map(records.contains) == true }
        #expect(ids.count == 3)
        let kinds = ids.map { SelectionFilter.kind($0, in: sheet) }
        #expect(kinds == ["Sheet Name", "File Name", "Harness Type"])
        let item = EditableLibraryItem(name: "Texts", storage: "Texts", schematic: sheet)
        #expect(ids.map { SelectionFilter.kind(.node($0), in: item) } == kinds)
        let text = try #require(scene.objects.first { $0.identity == .schematic(ids[0]) })
        var textBounds = SceneBounds.empty
        for point in text.geometry.boundsCorners(textAdvance: 0.62) { textBounds.include(point) }
        let point = textBounds.center
        #expect(Set(SchematicPicker.candidates(scene, sheet: sheet, at: point, tolerance: 100_000)).isSuperset(of: ids))
        for (id, kind) in zip(ids, kinds) {
            let filter = SelectionFilter(disabled: Set(sheet.drawingOrder.map { SelectionFilter.kind($0, in: sheet) }).subtracting([kind]))
            let found = SchematicPicker.candidates(scene, sheet: sheet, at: point, tolerance: 100_000, allowing: { filter.allows(SelectionFilter.kind($0, in: sheet)) })
            #expect(found == [id])
            for enclosing in [true, false] {
                let selected = SchematicPicker.rectangle(scene, sheet: sheet, bounds: scene.bounds, enclosing: enclosing).filter { filter.allows(SelectionFilter.kind($0, in: sheet)) }
                #expect(selected == [id])
            }
        }
    }
}
