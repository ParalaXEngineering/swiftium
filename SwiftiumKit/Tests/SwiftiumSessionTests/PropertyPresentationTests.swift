import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumSession

@Test func propertyPresentationUsesOneSchemaAndKeepsUnknownKeysOut() throws {
    var document = try SchematicDocument.newSheet()
    let records: [SchematicRecord] = [.pin, .label, .line, .polyline, .polygon, .bezier, .arc, .ellipticalArc, .ellipse, .pie, .rectangle, .roundRectangle, .textFrame, .note, .wire, .bus, .busEntry, .netLabel, .powerPort, .port, .junction, .noERC, .sheetSymbol, .sheetEntry, .harnessConnector, .harnessEntry, .signalHarness, .parameterSet, .blanket, .parameter, .designator]
    for record in records {
        var node = SchematicNode.altiumDefault(record)
        node.properties["INTERNAL_SECRET_KEY"] = "rawEnumValue"
        let id = document.schematic.nodes.append(node)
        document.schematic.drawingOrder.append(id)
        guard let info = ObjectInfo.schematic(id, in: document.schematic, sheetName: "Generated") else { continue }
        let root = document.schematic.drawingOrder[0]
        guard case let .sheet(_, _, fonts)? = document.schematic.nodes[root]?.content else { Issue.record("Missing fonts"); return }
        var context = LibraryPropertyContext(unit: .mil, fonts: fonts)
        context.schematicDetails = info.properties.filter { ["Harness", "Harness type", "Entries", "File", "Sheet"].contains($0.name) }
        let schema = LibraryProperties.fields(.init(.node(node)), context)
        #expect(info.properties.filter { $0.name != "Net" }.map { [$0.name, $0.value] } == schema.map { [$0.key, $0.value] }, "\(record)")
        #expect(info.parameters.isEmpty)
        #expect(!info.properties.contains { $0.name == "INTERNAL_SECRET_KEY" || $0.value == "rawEnumValue" })
        #expect(info.properties.contains { $0.name == "Sheet" && $0.value == "Generated" })
        if record == .noERC {
            for (name, value) in [("Active", "Yes"), ("Suppress", "All violations"), ("Symbol", "Thin Cross"), ("Suppressed violations", ""), ("Connection pairs", ""), ("Orientation", "90°")] {
                #expect(info.properties.contains { $0.name == name && $0.value == value }, "\(name)")
            }
        }
        if record == .sheetSymbol { #expect(info.properties.contains { $0.name == "File name" && $0.value.isEmpty }) }
    }
}

@Test func propertyPresentationSheetSymbolUsesOwnedTextsAndContainingSheet() throws {
    let document = try SchematicDocument(data: schematicFixture(["|RECORD=31", "|RECORD=15|XSIZE=100|YSIZE=100",
        "|RECORD=32|OWNERINDEX=1|TEXT=Child", "|RECORD=33|OWNERINDEX=1|TEXT=Child.SchDoc"]))
    let sheet = document.schematic, id = sheet.drawingOrder[1]
    let info = try #require(ObjectInfo.schematic(id, in: sheet, sheetName: "Parent.SchDoc"))
    #expect(info.title == "Child" && info.childSheet == "Child.SchDoc")
    for (name, value) in [("Designator", "Child"), ("File name", "Child.SchDoc"), ("Sheet", "Parent.SchDoc")] {
        #expect(info.properties.contains { $0.name == name && $0.value == value })
    }
    #expect(!info.properties.contains { $0.name == "File" })
}

@Test func propertyPresentationHasReadableFontsNineJustificationsAndUnsupportedValues() throws {
    var node = SchematicNode.altiumDefault(.label)
    let context = LibraryPropertyContext(unit: .mm, locale: Locale(identifier: "en_US_POSIX"), fonts: [.init(name: "Arial"), .init(name: "Arial", bold: true), .init(name: "Arial", italic: true)])
    var object = LibraryObject(.node(node))
    var fields = LibraryProperties.fields(object, context)
    // One font row (editor-ux J5): an existing combination is found, a new one appended to the context's additions.
    #expect(fields.first { $0.key == "Font" }?.value == "Arial 10")
    try LibraryProperties.set("Font", "Arial 10 Bold", in: &object, context)
    #expect(LibraryProperties.fields(object, context).first { $0.key == "Font" }?.value == "Arial 10 Bold" && context.added.fonts.isEmpty)
    try LibraryProperties.set("Font", "Arial 10 Bold Italic", in: &object, context)
    #expect(LibraryProperties.fields(object, context).first { $0.key == "Font" }?.value == "Arial 10 Bold Italic" && context.added.fonts == [.init(name: "Arial", bold: true, italic: true)])
    #expect(throws: CommandError.self) { try LibraryProperties.set("Font", "Arial", in: &object, context) }
    guard case let .choice(points)? = fields.first(where: { $0.key == "Justification" })?.kind else { Issue.record("Missing justification"); return }
    #expect(points.count == 9 && points[0] == "Bottom Left" && points[8] == "Top Right")
    for point in points {
        try LibraryProperties.set("Justification", point, in: &object, context)
        #expect(LibraryProperties.fields(object, context).first { $0.key == "Justification" }?.value == point)
    }
    node.justification = 900; node.font = 900
    fields = LibraryProperties.fields(.init(.node(node)), context)
    #expect(fields.first { $0.key == "Justification" }?.value == "Unsupported justification")
    #expect(fields.first { $0.key == "Font" }?.value == "Unavailable font")
    #expect(!fields.contains { $0.value.contains("900") })
}

@Test func propertyPresentationNoERCKeepsKnownSettingsAndDefaults() throws {
    var document = try SchematicDocument.newSheet()
    for active in [nil, "T", "F", "TRUE", "FALSE"] as [String?] {
        var node = SchematicNode.altiumDefault(.noERC)
        node.parent = document.schematic.drawingOrder[0]
        node.properties["ISACTIVE"] = active; node.properties["SUPPRESSALL"] = active
        node.properties["SYMBOL"] = "Checkbox"
        node.properties["ERRORKINDSETTOSUPPRESS"] = "\"Nets with no driving source\",\"Unconnected pins\""
        node.properties["CONNECTIONPAIRSTOSUPPRESS"] = "SEU_UNC,UNKNOWN_PAIR"
        node.properties["INTERNAL_SECRET_KEY"] = "rawEnumValue"
        let id = document.schematic.nodes.append(node); document.schematic.drawingOrder.append(id)
        let marker = try #require(SchematicNoERC(id, node))
        let info = try #require(ObjectInfo.schematic(id, in: document.schematic, sheetName: "Generated"))
        let expected = ["Active": marker.isActive ? "Yes" : "No", "Suppress": marker.suppressAll ? "All violations" : "Specific violations",
                        "Symbol": "Checkbox", "Suppressed violations": "Nets with no driving source",
                        "Connection pairs": "SEU_UNC", "Other stored suppressions": "\"Unconnected pins\",UNKNOWN_PAIR", "Sheet": "Generated"]
        for (name, value) in expected { #expect(info.properties.contains { $0.name == name && $0.value == value }, "\(name), \(active ?? "missing")") }
        #expect(!info.properties.contains { $0.name.contains("_") || $0.value == "rawEnumValue" })
    }
    let bytes = try document.preservingData(document.schematic)
    let reopened = try SchematicDocument(data: bytes).schematic
    let markers = reopened.drawingOrder.compactMap { id in SchematicNoERC(id, reopened.nodes[id]!) }
    #expect(markers.map(\.isActive) == [true, true, false, true, false])
    #expect(markers.map(\.suppressAll) == [true, true, false, true, false])
}

@Test func propertyPresentationPortAndSheetSymbolParametersUseExistingTransactions() async throws {
    for record in [SchematicRecord.port, .sheetSymbol] {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Owned.SchDoc")
        try schematicFixture(["|RECORD=31", "|RECORD=\(record.rawValue)|LOCATION.X=10|LOCATION.Y=20|NAME=Signal|WIDTH=50|HEIGHT=10|XSIZE=50|YSIZE=10",
                              "|RECORD=41|OWNERINDEX=1|NAME=A|TEXT=first|ISHIDDEN=T|LOCATION.X=11|LOCATION.Y=21|CUSTOM=keep",
                              "|RECORD=41|OWNERINDEX=1|NAME=B|TEXT=remove"]).write(to: url)
        let project = try await ProjectSession.open(document: url, store: DocumentStore())
        let editor = try await project.sheetEditor(at: url.path), before = await editor.current
        let sheet = before.document.schematic, owner = sheet.drawingOrder[1], retained = sheet.drawingOrder[2], removed = sheet.drawingOrder[3]
        let original = try #require(sheet.nodes[retained])
        var edited = original; edited.content = .text("edited"); edited.hidden = false
        var added = SchematicNode.altiumDefault(.parameter)
        added.parent = owner; added.properties["NAME"] = "C"; added.content = .text("added"); added.hidden = true
        _ = try await editor.apply([.replace(retained, edited), .remove([removed]), .add(added)], base: before.token)
        #expect(await editor.state().undoCount == 1)
        try await editor.save()
        let reopened = try SchematicDocument(contentsOf: url).schematic
        let savedOwner = try #require(reopened.nodes.ids.first { reopened.nodes[$0]?.record == record })
        let parameters = reopened.drawingOrder.compactMap { reopened.nodes[$0] }.filter { $0.parent == savedOwner && $0.record == .parameter }
        #expect(parameters.map { $0.properties["NAME"] } == ["A", "C"])
        #expect(parameters[0].location == original.location && parameters[0].properties["CUSTOM"] == "keep" && parameters[0].content == .text("edited") && !parameters[0].hidden)
        #expect(parameters[1].content == .text("added") && parameters[1].hidden)
        _ = try await editor.undo()
        #expect(await editor.current.document.schematic.nodes[retained] == original)
        #expect(await editor.current.document.schematic.nodes[removed] != nil)
        await project.close()
    }
}

@Test func propertyPresentationBottomPartAndDrawingFactsAreCompact() {
    let part = ObjectInfo(kind: "Part", title: "R1", subtitle: "10k", notes: ["Library", "Description"],
                          properties: [.init("Location", "10,20"), .init("Orientation", "90°"), .init("Pin 1", "GND"), .init("Unique ID", "ABC"), .init("Footprint", "0603")],
                          parameters: [.init("Comment", "10k"), .init("Tolerance", "1%"), .init("Datasheet", "https://example.com/a.pdf")],
                          links: [ObjectInfo.link(name: "Datasheet", value: "https://example.com/a.pdf")!])
    let compact = LibraryProperties.compact(part)
    #expect(compact.title == "R1" && compact.subtitle == "10k" && compact.notes.isEmpty)
    #expect(compact.properties.map(\.name) == ["Footprint"] && compact.parameters.map(\.name) == ["Tolerance"] && compact.links == part.links)
    for kind in ["Wire", "Net label"] {
        let full = ObjectInfo(kind: kind, title: "Signal", properties: [.init("Net", "Signal"), .init("Text", "Signal"), .init("Length", "100 mil"), .init("Location", "0")])
        #expect(LibraryProperties.compact(full).properties.map(\.name) == ["Net"])
    }
    #expect(LibraryProperties.compact(.init(kind: "Text", title: "Hello", properties: [.init("Text", "Hello"), .init("Font name", "Arial")])).properties.map(\.name) == ["Text"])
}

@Test func propertyPresentationCorpusKindsNeverExposeSourceKeys() throws {
    let urls = [Corpus.root.appending(path: "openrex-v1i1/design/[03] - CPU - DDR3, DDR3 MEM.SchDoc"), Corpus.root.appending(path: "urukul/design/PCB/Urukul.schdoc")]
    var kinds = Set<String>(), inspected = 0, markers = 0
    for url in urls where FileManager.default.fileExists(atPath: url.path) {
        let sheet = try SchematicDocument(contentsOf: url).schematic, objects = SchematicObjects(sheet)
        for id in sheet.drawingOrder {
            guard let info = ObjectInfo.schematic(id, in: sheet, sheetName: url.lastPathComponent, objects: objects) else { continue }
            inspected += 1; kinds.insert(info.kind)
            if info.kind != "Part" {
                #expect(info.parameters.isEmpty)
                #expect(info.properties.allSatisfy { !$0.name.contains("_") && $0.name != $0.name.uppercased() || ["X", "Y", "X1", "Y1", "X2", "Y2", "IO type"].contains($0.name) })
            }
            if let node = sheet.nodes[id], let marker = SchematicNoERC(id, node) {
                markers += 1
                let expected = ["Active": marker.isActive ? "Yes" : "No", "Suppress": marker.suppressAll ? "All violations" : "Specific violations", "Symbol": node.properties["SYMBOL"] ?? "Thin Cross", "Sheet": url.lastPathComponent]
                for (name, value) in expected { #expect(info.properties.contains { $0.name == name && $0.value == value }, "\(name)") }
                #expect(info.properties.contains { $0.name == "Suppressed violations" })
                #expect(info.properties.contains { $0.name == "Connection pairs" })
            }
        }
    }
    guard inspected > 0 else { try Test.cancel("Native schematic corpus missing") }
    #expect(kinds.contains("Part") && kinds.contains("Wire") && markers > 0)
    print("K6 native property presentation: \(inspected) records, \(markers) No ERC markers, \(kinds.sorted())")
}

@Test func propertyPresentationNativePCBKindsUseTheEditingSchema() async throws {
    let url = try Corpus.file(.r2)
    let board = try await PcbDocument(contentsOf: url).board
    var checked = Set<PrimitiveKind>()
    for (offset, primitive) in board.primitiveTables.enumerated() {
        let kind = PrimitiveKind(rawValue: UInt8(offset))!
        guard let index = (0..<primitive.table.slotCount).first(where: { primitive.table.isLive($0) }) else { continue }
        let ref = PrimitiveRef(kind, UInt32(index))
        guard let info = ObjectInfo.pcb(ref, in: board, layerName: { _ in "Layer" }) else { Issue.record("Missing PCB info"); continue }
        checked.insert(kind)
        #expect(info.properties.allSatisfy { !$0.name.contains("_") && !$0.value.contains("0x") })
    }
    #expect(checked.contains(.tracks) && checked.contains(.pads) && checked.contains(.vias) && checked.contains(.texts))
}

@Test func propertyPresentationComponentModelsHaveUniqueKeysAndMissingTextCanBeAdded() throws {
    let component = SchematicNode(recordKind: SchematicRecord.component.rawValue, content: .component(currentPart: 1, displayMode: 0, reference: "R"))
    var context = LibraryPropertyContext(unit: .mil)
    context.editingComponent = true
    context.componentDetails = [.init("Footprint", "0603"), .init("Footprint", "0805"), .init("Source library", "R.SchLib")]
    var object = LibraryObject(.node(component))
    let fields = LibraryProperties.fields(object, context)
    #expect(Set(fields.map(\.key)).count == fields.count)
    #expect(fields.first { $0.key == "Footprint" }?.value == "0603, 0805")
    try LibraryProperties.set(["Designator": "R1", "Comment": "10k"], in: &object, context)
    #expect(object.designator == "R1" && object.comment == "10k" && object.parameters.count == 2)
}

@Test func propertyPresentationNativeDesignatorsKeepTheirName() throws {
    let url = Corpus.root.appending(path: "openrex-v1i1/design/[03] - CPU - DDR3, DDR3 MEM.SchDoc")
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Native schematic corpus missing") }
    let document = try SchematicDocument(contentsOf: url)
    let designators = document.schematic.drawingOrder.compactMap { document.schematic.nodes[$0] }.filter { $0.record == .designator }
    #expect(designators.count == 132)
    #expect(designators.allSatisfy { $0.properties["NAME"] == "Designator" })
    print("K6 native DDR3: \(designators.count) designators retain NAME=Designator")
}
