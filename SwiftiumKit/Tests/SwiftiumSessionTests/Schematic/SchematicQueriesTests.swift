import Foundation
import Testing
import SwiftiumSession
import AltiumFormats
import SwiftiumDerived
import SwiftiumModel

@Test func objectInfoCanBeConstructedOutsideSessionModule() {
    let info = ObjectInfo(kind: "BOM lines", title: "2 lines", subtitle: "R1, R2")
    #expect(info.kind == "BOM lines" && info.title == "2 lines" && info.subtitle == "R1, R2")
    #expect(info.notes.isEmpty && info.properties.isEmpty && info.parameters.isEmpty && info.links.isEmpty && info.childSheet == nil)
}

@Test func schematicSelectionInfoClassifiesPlacedSubtypes() throws {
    var document = try SchematicDocument.newSheet()
    let tools: [PlacementTool] = [.powerPort, .offSheet, .parameterSet, .differentialPair]
    let kinds = ["Power port", "Off Sheet Connector", "Parameter set", "Differential Pair"]
    for (index, tool) in tools.enumerated() {
        let placement = try #require(try SheetPlacement.placement(.init(tool: tool, sheet: document.schematic),
            [.init(x: Int64(index + 1) * 10_000_000, y: 10_000_000)]))
        for edit in placement.edits { document = try edit.apply(to: document) }
    }
    let reopened = try SchematicDocument(data: document.preservingData(document.schematic)).schematic
    let ids = reopened.drawingOrder.filter { [.powerPort, .parameterSet].contains(reopened.nodes[$0]?.record) }
    #expect(ids.count == 4)
    for (id, kind) in zip(ids, kinds) {
        let info = try #require(ObjectInfo.schematicSelection([id], in: reopened, sheetName: "Placed"))
        #expect(info.kind == kind)
        #expect(info == ObjectInfo.schematic(id, in: reopened, sheetName: "Placed"))
    }
    let summary = try #require(ObjectInfo.schematicSelection(Set(ids), in: reopened, sheetName: "Placed"))
    #expect(summary.subtitle == "1 Differential Pair · 1 Off Sheet Connector · 1 Parameter set · 1 Power port")
}

@Test func schematicQueriesReturnTypedNodesAndDiagnostics() throws {
    let document = try SchematicDocument(data:Data("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n|RECORD=4|LOCATION.X=12|TEXT=Label\n".utf8))
    let stats = SchematicStatsQuery().run(on:document)
    #expect(stats.ascii && stats.counts["record4"] == 1 && stats.problems.isEmpty)
    let dump = SchematicDumpQuery(limit:2).run(on:document)
    #expect(dump.count == 2 && dump[1].location.x == 1200000 && dump[1].properties["TEXT"] == "Label")
    #expect(SchematicDumpQuery(limit:0).run(on:document).isEmpty)
}

@Test func schematicSheetHierarchyFollowsSheetSymbols() throws {
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n"
    func sheet(_ children: [String]) throws -> SchematicDocument {
        let symbols = children.enumerated().map { "|RECORD=15\n|RECORD=33|OWNERINDEX=\($0.offset * 2 + 1)|TEXT=\($0.element)\n" }.joined()
        return try SchematicDocument(data: Data((header + symbols).utf8))
    }
    let sheets = [(URL(filePath: "/p/Top.SchDoc"), try sheet(["a.schdoc", "Gone.SchDoc"])),
                  (URL(filePath: "/p/A.SchDoc"), try sheet(["B.SchDoc"])),
                  (URL(filePath: "/p/B.SchDoc"), try sheet(["A.SchDoc"])),
                  (URL(filePath: "/p/Free.SchDoc"), try sheet([]))]
    let graph = SheetInstanceGraph(sheets: sheets.map { ($0.0.lastPathComponent, SchematicObjects($0.1.schematic).sheetSymbols) }, options: .init())
    let tree = SchematicSheetNode.hierarchy(graph, files: sheets.map(\.0))
    #expect(tree.map(\.name) == ["Top.SchDoc", "Free.SchDoc"])
    #expect(tree[0].children.map(\.name) == ["A.SchDoc", "Gone.SchDoc"] && tree[0].children[1].path == nil)
    // A > B > A stops at the repeated ancestor.
    #expect(tree[0].children[0].children[0].children.map(\.name) == ["A.SchDoc"] && tree[0].children[0].children[0].children[0].children.isEmpty)
}

/// Navigator rows are keyed by `id`: two sheet files with one name in different folders are two roots, never one id.
@Test func sheetHierarchyIdsStayUniqueForOneFileNameInTwoFolders() throws {
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n"
    let document = try SchematicDocument(data: Data(header.utf8))
    let files = [URL(filePath: "/p/a/S.SchDoc"), URL(filePath: "/p/b/S.SchDoc")]
    let graph = SheetInstanceGraph(sheets: files.map { ($0.lastPathComponent, SchematicObjects(document.schematic).sheetSymbols) }, options: .init())
    let tree = SchematicSheetNode.hierarchy(graph, files: files)
    #expect(tree.count == 2 && Set(tree.map(\.id)).count == 2)
}

@Test func datasheetLinksAreDetected() {
    #expect(ObjectInfo.link(name: "ComponentLink1URL", value: "http://www.tdk.co.jp/tefe02/e412_c.pdf")?.isPDF == true)
    #expect(ObjectInfo.link(name: "Notes", value: "C:\\Docs\\part.PDF")?.isPDF == true)
    #expect(ObjectInfo.link(name: "Datasheet", value: "https://example.com/ds?id=4")?.isPDF == true)
    #expect(ObjectInfo.link(name: "HelpURL", value: "https://example.com/part")?.isPDF == false)
    #expect(ObjectInfo.link(name: "Value", value: "4.7uF") == nil && ObjectInfo.link(name: "Datasheet", value: "*") == nil)
}

/// The Variants tab and BOM read the compiled project: one row per part per channel copy with its physical designator, its
/// fitting per variant (hierarchical Not Fitted paths included), and BOM designators and quantities per copy.
@Test func variantMatrixAndBomReadTheCompiledProjectPerCopy() throws {
    let header = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=2\n|RECORD=31\n"
    func sheet(_ body: String) throws -> SheetConnectivity { SheetConnectivity(try SchematicDocument(data: Data((header + body).utf8)).schematic) }
    func symbol(_ uid: String, _ name: String, owner: Int) -> String {
        "|RECORD=15|UNIQUEID=\(uid)\n|RECORD=32|OWNERINDEX=\(owner)|TEXT=\(name)\n|RECORD=33|OWNERINDEX=\(owner)|TEXT=Ch.SchDoc\n"
    }
    let top = try sheet(symbol("SSSSSSS1", "CH1", owner: 1) + symbol("SSSSSSS2", "CH2", owner: 4))
    let ch = try sheet("|RECORD=1|UNIQUEID=RRRRRRRR|SOURCELIBRARYNAME=Lib.SchLib|DESIGNITEMID=R1K\n|RECORD=34|OWNERINDEX=1|TEXT=R1\n"
        + "|RECORD=1|UNIQUEID=GGGGGGGG|COMPONENTKIND=2\n")
    let project = try ProjectDocument(data: Data("""
        [Design]
        [ProjectVariant1]
        Description=Lite
        VariationCount=2
        Variation1=Designator=R1|UniqueId=\\SSSSSSS2\\RRRRRRRR|Kind=1
        Variation2=Designator=R9|UniqueId=\\ZZZZZZZZ|Kind=1
        ParamVariationCount=3
        [ProjectVariant2]
        Description=Broken
        VariationCount=x
        """.utf8))
    let variants = project.variantNames.compactMap { try? project.variant(named: $0) }.map { CompiledProject.Variant(name: $0.name, notFitted: $0.notFittedPaths) }
    let compiled = CompiledProject(sheets: [("Top.SchDoc", top), ("Ch.SchDoc", ch)], options: .init(), variants: variants)
    let matrix = VariantMatrix(variants: VariantMatrix.parse(project), compiled: compiled)
    #expect(matrix.components.map(\.designator) == ["R1_CH1", "R1_CH2"] && matrix.components.map(\.sheet) == ["Ch.SchDoc (A)", "Ch.SchDoc (B)"])
    #expect(matrix.components.map(\.fitting) == [[.fitted, .unknown], [.notFitted, .unknown]])
    let lite = matrix.variants[0]
    #expect(lite.fitted == 1 && lite.notFitted == 1 && lite.unmatched == 1 && lite.variations == 2 && lite.parameterVariations == 3)
    #expect(!lite.issues.contains { $0.contains("hierarchical") } && lite.parsed && !matrix.variants[1].parsed)
    let bom = BomTable(bom: ActiveBom(text: "|RECORD=BOM|VERSION=2\n|RECORD=CatalogItem|UNIQUEID=Lib.SchLib\\R1K|DESIGNITEMID=R1K\n"), parts: matrix)
    #expect(bom.lines.first?.designators == ["R1_CH1", "R1_CH2"] && bom.lines.first?.variantQuantities == [1, 2] && bom.unmatched.isEmpty)
    let ids = Set(bom.lines.map(\.id))
    #expect(bom.designSelection(ids, in: compiled).sheets.first?.partsByInstance.count == 2)
    #expect(bom.designSelection(ids, in: compiled, firstOnly: true).sheets.first?.partsByInstance.count == 1)
}

/// A port on a bus or signal harness shows the compiled bus name or harness type as its net, not one member net.
@Test func portsOnABusOrHarnessShowItsCompiledName() throws {
    let records = ["|RECORD=31",
        "|RECORD=1|UNIQUEID=AAAAAAAA", "|RECORD=34|OWNERINDEX=1|TEXT=R1", "|RECORD=2|OWNERINDEX=1|LOCATION.X=90|LOCATION.Y=100|PINLENGTH=10|DESIGNATOR=1",
        "|RECORD=1|UNIQUEID=BBBBBBBB", "|RECORD=34|OWNERINDEX=4|TEXT=R2", "|RECORD=2|OWNERINDEX=4|LOCATION.X=90|LOCATION.Y=200|PINLENGTH=10|DESIGNATOR=1",
        "|RECORD=27|LOCATIONCOUNT=2|X1=100|Y1=100|X2=150|Y2=100", "|RECORD=25|TEXT=D0|LOCATION.X=120|LOCATION.Y=100",
        "|RECORD=27|LOCATIONCOUNT=2|X1=100|Y1=200|X2=150|Y2=200", "|RECORD=25|TEXT=D1|LOCATION.X=120|LOCATION.Y=200",
        "|RECORD=26|LOCATIONCOUNT=2|X1=300|Y1=100|X2=300|Y2=300", "|RECORD=25|TEXT=D[0..1]|LOCATION.X=300|LOCATION.Y=150",
        "|RECORD=18|NAME=D[0..1]|LOCATION.X=250|LOCATION.Y=100|WIDTH=50",
        "|RECORD=218|LOCATIONCOUNT=2|X1=500|Y1=500|X2=600|Y2=500", "|RECORD=18|NAME=USB_IN|HARNESSTYPE=USB|LOCATION.X=450|LOCATION.Y=500|WIDTH=50"]
    let text = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=\(records.count - 1)\n" + records.joined(separator: "\n") + "\n"
    let sheet = try SchematicDocument(data: Data(text.utf8)).schematic
    let compiled = CompiledProject(sheets: [("A.SchDoc", SheetConnectivity(sheet))], options: .init())
    let ports = sheet.all(SchematicPort.init)
    func net(_ name: String) -> String? {
        guard let port = ports.first(where: { $0.name == name }),
              let info = ObjectInfo.schematic(port.id, in: sheet, sheetName: "A.SchDoc", compiled: compiled, file: "A.SchDoc") else { return nil }
        return info.properties.first { $0.name == "Net" }?.value
    }
    #expect(compiled.groups["D[0..1]"]?.count == 2 && net("D[0..1]") == "D[0..1]" && net("USB_IN") == "USB")
}

/// The selection bar of a multi-selection: "N objects", kinds counted, only the properties every object shows alike; picked
/// objects resolve by their typed, document-qualified ID only on their own board.
@Test func selectionSummaryKeepsCommonProperties() throws {
    var board = Board()
    let top = PcbLayer(0x0100_0001), gnd = board.nets.append(Net(name: "GND"))
    board.tracks.append(Track(header: .init(layer: top, net: gnd), startX: 0, startY: 0, endX: 100, endY: 0, width: 10))
    board.tracks.append(Track(header: .init(layer: top, net: gnd), startX: 0, startY: 50, endX: 300, endY: 50, width: 10))
    let shape = PadShape(shape: 2, sizeX: 100, sizeY: 100)
    board.pads.append(Pad(header: .init(layer: top, net: gnd), designator: "1", x: 0, y: 0, top: shape, middle: shape, bottom: shape,
                          holeSize: 0, rotation: 0, plated: false, stackMode: 0))
    let objects: [ObjectRef] = [.primitive(board.document, PrimitiveRef(.tracks, 0)), .primitive(board.document, PrimitiveRef(.tracks, 1)),
                                .primitive(board.document, PrimitiveRef(.pads, 0))]
    let infos = objects.compactMap { ObjectInfo.pcb($0, in: board) { $0 == top ? "L1" : "Other" } }
    let tracks = try #require(ObjectInfo.summary(Array(infos.prefix(2))))
    #expect(tracks.kind == "Selection" && tracks.title == "2 objects" && tracks.subtitle == "2 Track")
    #expect(tracks.properties.map(\.name) == ["Net", "Kind", "Locked", "Keepout", "Layer", "Width", "Start X"])
    let all = try #require(ObjectInfo.summary(infos))
    #expect(all.subtitle == "2 Track · 1 Pad" && all.properties.map(\.name) == ["Net", "Locked", "Keepout", "Layer"] && all.properties.map(\.value) == ["GND", "No", "No", "L1"])
    #expect(ObjectInfo.summary([infos[2]]) == infos[2] && ObjectInfo.summary([]) == nil)
    // Several components keep the parameters they all share (the PCB multi-selection Properties sheet).
    let r1 = ObjectInfo(kind: "Component", title: "R1", parameters: [.init("Value", "10k"), .init("Tolerance", "1%")])
    let r2 = ObjectInfo(kind: "Component", title: "R2", parameters: [.init("Value", "10k"), .init("Tolerance", "5%")])
    #expect(ObjectInfo.summary([r1, r2])?.parameters == [.init("Value", "10k")])
    #expect(ObjectInfo.pcb(.primitive(DocumentID(), PrimitiveRef(.tracks, 0)), in: board) { _ in "L1" } == nil)
}

/// Measurements follow the given locale: the app passes the user's, the CLI `en_US_POSIX`.
@Test func objectInfoMeasurementsFollowTheGivenLocale() throws {
    var board = Board()
    board.tracks.append(Track(header: .init(layer: PcbLayer(0x0100_0001)), startX: 0, startY: 0, endX: 0, endY: 0, width: 10_000))
    func width(_ locale: String) -> String? {
        ObjectInfo.pcb(PrimitiveRef(.tracks, 0), in: board, locale: Locale(identifier: locale)) { _ in "L1" }?.properties.first { $0.name == "Width" }?.value
    }
    #expect(width("en_US_POSIX") == "0.0254 mm" && width("fr_BE") == "0,0254 mm")
    var sheet = Schematic()
    var node = SchematicNode(recordKind: 27, properties: [:]); node.content = .path([.init(x: 0, y: 0), .init(x: 1500, y: 0)], closed: false)
    let wire = sheet.nodes.append(node)
    func length(_ locale: String) -> String? {
        ObjectInfo.schematic(wire, in: sheet, sheetName: "A.SchDoc", locale: Locale(identifier: locale))?.properties.first { $0.name == "Length" }?.value
    }
    #expect(length("en_US_POSIX") == "0.15 mil" && length("fr_BE") == "0,15 mil")
}


/// The read-only PCB Properties modal shows every primitive kind from this one query (the CLI `info` reads it too).
@Test func objectInfoCoversEveryPcbObjectKind() throws {
    var board = Board()
    let top = PcbLayer(0x0100_0001), us = Locale(identifier: "en_US_POSIX")
    let gnd = board.nets.append(Net(name: "GND"))
    let shape = PadShape(shape: 1, sizeX: 600_000, sizeY: 600_000)
    board.pads.append(Pad(header: .init(layer: top, net: gnd), designator: "1", x: 0, y: 0, top: shape, middle: shape, bottom: shape,
                          holeSize: 300_000, rotation: 90, plated: true, stackMode: 0))
    board.vias.append(Via(header: .init(layer: top, net: gnd), x: 0, y: 0, diameter: 500_000, holeSize: 250_000, startLayer: top, endLayer: PcbLayer(0x0100_FFFF)))
    board.arcs.append(Arc(header: .init(layer: top), centerX: 0, centerY: 0, radius: 100_000, startAngle: 0, endAngle: 90, width: 10_000))
    board.fills.append(Fill(header: .init(layer: top, net: gnd), x1: 0, y1: 0, x2: 200_000, y2: 100_000, rotation: 0))
    // 393 700 ticks (10 000 per mil) are 1 mm.
    let side: Int64 = 393_700
    let outline = board.contours.append(outline: [ContourPoint(x: 0, y: 0), .init(x: side, y: 0), .init(x: side, y: side), .init(x: 0, y: side)])
    board.regions.append(Region(header: .init(layer: top, net: gnd), kind: 0, contours: outline))
    let body = board.contours.append(outline: [ContourPoint(x: 0, y: 0), .init(x: 100, y: 0), .init(x: 100, y: 200)])
    board.bodies.append(ComponentBody(header: .init(layer: top), contours: body, standoffHeight: 10_000, overallHeight: 50_000))
    let component = board.components.append(.init(layer: top, x: 0, y: 0, rotation: 0, designator: "U1", pattern: "SOIC", sourceDescription: "Op amp"))
    func fields(_ info: ObjectInfo) -> [String: String] { Dictionary(info.properties.map { ($0.name, $0.value) }, uniquingKeysWith: { first, _ in first }) }
    func info(_ ref: PrimitiveRef) throws -> [String: String] { fields(try #require(ObjectInfo.pcb(ref, in: board, locale: us) { _ in "Top Layer" })) }
    let pad = try info(PrimitiveRef(.pads, 0)), via = try info(PrimitiveRef(.vias, 0)), arc = try info(PrimitiveRef(.arcs, 0))
    #expect(pad["Net"] == "GND" && pad["Layer"]?.hasPrefix("Top Layer") == true && pad["Rotation"] != nil)
    #expect(pad.keys.contains { $0.localizedCaseInsensitiveContains("hole") } && pad.keys.contains { $0.localizedCaseInsensitiveContains("expansion") })
    #expect(via["Net"] == "GND" && via.keys.contains { $0.localizedCaseInsensitiveContains("diameter") })
    #expect(arc["Radius"] != nil && arc["Start angle"] != nil && arc["End angle"] != nil)
    #expect(try info(PrimitiveRef(.fills, 0))["Width"] != nil)
    let region = try info(PrimitiveRef(.regions, 0))
    #expect(region["Net"] == "GND" && region["Layer"] == "Top Layer" && region["Vertices"] == "4" && region["Locked"] == "No")
    #expect(region["Outline area"] == "1 mm\u{B2}" && region["Bounds"]?.contains(" to ") == true)
    // A shape-based region: four corners stored as five vertices count 4; one with an arc vertex shows no bounds.
    let square = board.shapeOutlines.append([ShapeVertex(x: 0, y: 0), .init(x: 100, y: 0), .init(x: 100, y: 100), .init(x: 0, y: 100), .init(x: 0, y: 0)])
    board.shapeBasedRegions.append(ShapeBasedRegion(header: .init(layer: top), kind: 0, outline: square, holes: 0..<0))
    let round = board.shapeOutlines.append([ShapeVertex(x: 0, y: 0), .init(x: 100, y: 0, isArc: true, centerX: 50, centerY: 0, radius: 50, startAngle: 0, endAngle: 180), .init(x: 0, y: 0)])
    board.shapeBasedRegions.append(ShapeBasedRegion(header: .init(layer: top), kind: 0, outline: round, holes: 0..<0))
    let shaped = try info(PrimitiveRef(.shapeBasedRegions, 0)), curved = try info(PrimitiveRef(.shapeBasedRegions, 1))
    #expect(shaped["Vertices"] == "4" && shaped["Width"] != nil)
    #expect(curved["Bounds"] == nil && curved["Height"] == nil && curved["Outline area"] == nil)
    // Layer is in General like every primitive's, so a region and an arc keep a common layer in a selection.
    let regionInfo = try #require(ObjectInfo.pcb(PrimitiveRef(.regions, 0), in: board, locale: us) { _ in "Top Layer" })
    let arcInfo = try #require(ObjectInfo.pcb(PrimitiveRef(.arcs, 0), in: board, locale: us) { _ in "Top Layer" })
    #expect(regionInfo.properties.first { $0.name == "Layer" }?.group == "General")
    #expect(arcInfo.properties.first { $0.name == "Layer" }?.group == regionInfo.properties.first { $0.name == "Layer" }?.group)
    let bodyInfo = try info(PrimitiveRef(.bodies, 0))
    #expect(bodyInfo["Vertices"] == "3" && bodyInfo["Standoff height"] != nil && bodyInfo["Overall height"] != nil)
    let part = try #require(ObjectInfo.pcb(.component(component), in: board, locale: us) { _ in "Top Layer" })
    #expect(part.title == "U1" && fields(part)["Footprint"] == "SOIC" && fields(part)["Description"] == "Op amp" && fields(part)["In BOM"] == "Yes" && fields(part)["Net tie"] == "No")
    // A pour of two pieces; the picker's once-per-version facts (layer menus, piece counts) answer as the board scans do.
    let pourOutline = board.shapeOutlines.append([ShapeVertex(x: 0, y: 0), .init(x: side, y: 0), .init(x: side, y: side), .init(x: 0, y: 0)])
    let pour = board.polygons.append(.init(layer: top, net: gnd, name: "GND", isSplitPlane: false, hatchStyle: "Solid", trackWidth: 0, shelved: false, outline: pourOutline))
    for _ in 0..<2 { board.regions.append(Region(header: .init(layer: top, net: gnd, polygon: pour), kind: 0, contours: outline)) }
    let picker = PCBPicker(scene: PCBScene(board), board: board, index: SpatialIndex(board))
    #expect(fields(try #require(ObjectInfo.pcb(.polygon(pour), in: picker, locale: us) { _ in "Top Layer" }))["Pieces"] == "2")
    let objects = PrimitiveKind.allCases.flatMap { kind in (0..<4).map { ObjectRef.primitive(board.document, PrimitiveRef(kind, UInt32($0))) } }
        + [.polygon(pour), .component(component)]
    for object in objects {
        #expect(ObjectInfo.pcb(object, in: picker, locale: us) { _ in "Top Layer" } == ObjectInfo.pcb(object, in: board, locale: us) { _ in "Top Layer" })
    }
}
