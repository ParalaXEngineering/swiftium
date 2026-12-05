import AltiumFormats
import Foundation
import SwiftiumModel
import Testing
@testable import SwiftiumDerived

/// A sheet (node 0) with parameters, a part (node 7) with its own `Value`, a label owned by the part (node 9) and a free
/// label (node 10). Nodes in file order.
private func sheet() throws -> (objects: SchematicObjects, ids: [SchematicNodeID]) {
    let schematic = try SchematicDocument(data: Data("""
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=41|NAME=SheetNumber|TEXT=3
    |RECORD=41|NAME=SheetTotal|TEXT=7
    |RECORD=41|NAME=Title|TEXT=Sheet title
    |RECORD=41|NAME=Engineer|TEXT=*
    |RECORD=41|NAME=Value|TEXT=sheet value
    |RECORD=41|NAME=VariantName|TEXT=*
    |RECORD=1|UNIQUEID=ABCDEFGH|CURRENTPARTID=1
    |RECORD=41|OWNERINDEX=7|NAME=Value|TEXT=10k
    |RECORD=4|OWNERINDEX=7|TEXT==Value
    |RECORD=4|TEXT==Value
    """.utf8)).schematic
    return (SchematicObjects(schematic), Array(schematic.nodes.ids))
}

@Suite struct TextResolverTests {
@Test func textResolverTakesTheNearestOwnersParameter() throws {
    let (objects, ids) = try sheet(), text = TextResolver(projectParameters: ["Value": "project value"])
    #expect(text.resolve("=Value", owner: ids[7], in: objects) == "10k")  // the part's own parameter
    #expect(text.resolve("=Value", owner: ids[0], in: objects) == "sheet value")  // a free text: the sheet's
    #expect(text.resolve("= value ", owner: ids[7], in: objects) == "10k")  // name trimmed, any case
    #expect(text.resolve("10k", owner: ids[7], in: objects) == "10k" && text.resolve("=Missing", owner: ids[7], in: objects) == "")
}

@Test func textResolverKeepsAnUnknownNameLiteralForALibrarySymbol() throws {
    let (objects, ids) = try sheet()
    var text = TextResolver(); text.keepsUnknownLiteral = true
    #expect(text.resolve("=Manufacturer Part Number", owner: ids[7], in: objects) == nil)  // the scene draws it literally
    #expect(text.resolve("=Value", owner: ids[7], in: objects) == "10k")
}

/// A library scene draws an unknown name literally and reports no problem for it (a record without that column).
@Test func librarySceneDrawsAnUnknownNameLiterallyWithoutAProblem() throws {
    let sheet = try SchematicDocument(data: Data("""
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=1|UNIQUEID=ABCDEFGH|CURRENTPARTID=1
    |RECORD=4|OWNERINDEX=1|TEXT==Manufacturer Part Number
    """.utf8)).schematic
    var text = TextResolver(); text.keepsUnknownLiteral = true
    let scene = SchematicSceneBuilder.build(sheet, text: text)
    let texts = scene.objects.compactMap { o -> String? in if case let .text(t) = o.geometry { t.text } else { nil } }
    #expect(texts.contains("=Manufacturer Part Number"), "\(texts)")
    #expect(!scene.issues.contains { $0.message.hasPrefix("Unresolved parameter text") }, "\(scene.issues.map(\.message))")
}

@Test func textResolverTreatsAStarAsUnsetAndFallsBackToTheProject() throws {
    let (objects, ids) = try sheet()
    #expect(TextResolver(projectParameters: ["ENGINEER": "Ada"]).resolve("=Engineer", owner: ids[0], in: objects) == "Ada")
    #expect(TextResolver().resolve("=Engineer", owner: ids[0], in: objects) == "*")  // nothing else names it
}

@Test func textResolverUsesProjectParametersAfterSheetParameters() throws {
    let (objects, ids) = try sheet(), text = TextResolver(projectParameters: ["company": "ParalaX", "Title": "Project title"])
    #expect(text.resolve("=Company", owner: ids[0], in: objects) == "ParalaX")
    #expect(text.resolve("=Title", owner: ids[0], in: objects) == "Sheet title")
    #expect(text.field("Title", sheet: ids[0], in: objects) == "Sheet title" && text.field("Company", sheet: ids[0], in: objects) == "ParalaX")
}

@Test func textResolverUsesProjectParametersBeforeSystemVariant() throws {
    let (objects, ids) = try sheet()
    #expect(TextResolver().resolve("=VariantName", owner: ids[0], in: objects) == "[No Variations]")
    #expect(TextResolver(projectParameters: ["VariantName": "stale"], variant: "Production").resolve("=VariantName", owner: ids[0], in: objects) == "stale")
}

@Test func textResolverFillsInTheDocumentName() throws {
    let (objects, ids) = try sheet()
    #expect(TextResolver().resolve("=DocumentName", owner: ids[0], in: objects, document: "Power.SchDoc") == "Power.SchDoc")
    #expect(TextResolver(projectParameters: ["DocumentName": "Named"]).resolve("=DocumentName", owner: ids[0], in: objects, document: "Power.SchDoc") == "Named")
    #expect(TextResolver().resolve("=DocumentName", owner: ids[0], in: objects) == "")
}

@Test func textResolverReadsSheetNumberAndTotalFromTheSheet() throws {
    let (objects, ids) = try sheet(), text = TextResolver(projectParameters: ["SheetNumber": "99"])
    // A free label's owner chain reaches the sheet, whose numbering wins over a project parameter.
    #expect(text.resolve("=SheetNumber", owner: ids[10], in: objects) == "3" && text.resolve("=SheetTotal", owner: ids[0], in: objects) == "7")
}

@Test func textResolverDatesWithTheInjectedClock() throws {
    let (objects, ids) = try sheet(), now = Date(timeIntervalSince1970: 1_000_000_000)
    let text = TextResolver(now: now)
    #expect(text.resolve("=CurrentDate", owner: ids[0], in: objects) == now.formatted(date: .numeric, time: .omitted))
    #expect(text.resolve("=CurrentTime", owner: ids[0], in: objects) == now.formatted(date: .omitted, time: .shortened))
}

@Test func textResolverFillsProjectNameFromTheSession() throws {
    let (objects, ids) = try sheet()
    #expect(TextResolver(projectName: "Board7.PrjPcb").resolve("=ProjectName", owner: ids[0], in: objects) == "Board7.PrjPcb")
    #expect(TextResolver(projectParameters: ["ProjectName": "Urukul"]).resolve("=ProjectName", owner: ids[0], in: objects) == "Urukul")
}

@Test func textResolverGoesOnPastAStarToTheSheetThenTheProject() throws {
    let schematic = try SchematicDocument(data: Data("""
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=41|NAME=Value|TEXT=sheet
    |RECORD=41|NAME=Other|TEXT=*
    |RECORD=1|UNIQUEID=ABCDEFGH|CURRENTPARTID=1
    |RECORD=41|OWNERINDEX=3|NAME=Value|TEXT=*
    |RECORD=41|OWNERINDEX=3|NAME=Other|TEXT=*
    """.utf8)).schematic
    let objects = SchematicObjects(schematic), part = Array(schematic.nodes.ids)[3]
    #expect(TextResolver(projectParameters: ["Value": "project"]).resolve("=Value", owner: part, in: objects) == "sheet")
    #expect(TextResolver(projectParameters: ["Other": "project"]).resolve("=Other", owner: part, in: objects) == "project")
    #expect(TextResolver().resolve("=Other", owner: part, in: objects) == "*")  // only stars: shown as is
}

@Test func textResolverMatchesCaseExpressionsAndMissingNames() throws {
    let (objects, ids) = try sheet()
    var text = TextResolver(projectParameters: ["prj_Revision": "1.2", "PRJ_Status": "Freeze", "Manufacturer Part Number": "ABC",
                                                "Alias": "=prj_revision", "Cycle": "=Cycle", "Maker's part": "XYZ"])
    for name in ["PRJ_REVISION", "prj_revision", "PrJ_ReViSiOn"] {
        #expect(text.resolve("=" + name, owner: ids[10], in: objects) == "1.2")
    }
    #expect(text.resolve("=sheetnumber", owner: nil, in: objects) == "3")
    #expect(text.resolve("= PRJ_Version + ' ' + prj_revision", owner: ids[0], in: objects) == " 1.2")
    #expect(text.resolve("=PRJ_STATUS+' + '+prj_revision", owner: ids[0], in: objects) == "Freeze + 1.2")
    #expect(text.resolve("='It''s '+Manufacturer Part Number", owner: ids[0], in: objects) == "It's ABC")
    #expect(text.resolve("=\"PRJ_Revision\"", owner: ids[0], in: objects) == "1.2")
    #expect(text.resolve("='Revision: '+\"prj_revision\"", owner: ids[0], in: objects) == "Revision: 1.2")
    #expect(text.resolve("=\"Manufacturer Part Number\"", owner: ids[0], in: objects) == "ABC")
    #expect(text.resolve("=\"Missing\"", owner: ids[0], in: objects) == "")
    #expect(text.resolve("=Value+' '+SheetNumber", owner: ids[7], in: objects) == "10k 3")
    #expect(text.resolve("=Alias", owner: ids[0], in: objects) == "1.2")
    #expect(text.resolve("=Maker's part", owner: ids[0], in: objects) == "XYZ")
    #expect(text.resolve("=CheckedBy", owner: ids[0], in: objects) == "")
    for expression in ["=Cycle", "=\"Cycle\"", "=PRJ_Revision+", "=PRJ_Revision+  ", "='unclosed", "=\"unclosed", "='a' 'b'", "=+PRJ_Revision"] {
        #expect(text.resolve(expression, owner: ids[0], in: objects) == nil)
    }
    text.parameterOverrides = ["vAlUe": "preview"]
    #expect(text.resolve("=value+' '+PRJ_Status", owner: ids[7], in: objects) == "preview Freeze")
}

@Test func textResolverKeepsSheetThenProjectThenSystemPrecedence() throws {
    let (objects, ids) = try sheet()
    let text = TextResolver(projectParameters: ["SheetNumber": "99", "CURRENTDATE": "Project date", "VariantName": "Project variant",
                                                "DocumentName": "Project document", "ProjectName": "Project name"],
                            variant: "Production", projectName: "System.PrjPcb", documentPath: "/Project/Power.SchDoc")
    #expect(text.resolve("=sheetnumber", owner: ids[10], in: objects) == "3")
    #expect(text.resolve("=currentdate", owner: ids[0], in: objects) == "Project date")
    #expect(text.resolve("=variantname", owner: ids[0], in: objects) == "Project variant")
    #expect(text.resolve("=documentname", owner: ids[0], in: objects, document: "Power.SchDoc") == "Project document")
    #expect(text.resolve("=projectname", owner: ids[0], in: objects) == "Project name")
    #expect(text.resolve("=documentfullpathandname", owner: ids[0], in: objects) == "/Project/Power.SchDoc")
    let unset = TextResolver(projectParameters: ["CurrentDate": "*", "ProjectName": "*", "DocumentName": "*", "VariantName": "*"],
                             variant: "Production", projectName: "System.PrjPcb")
    #expect(unset.resolve("=ProjectName", owner: nil, in: objects) == "System.PrjPcb")
    #expect(unset.resolve("=DocumentName", owner: nil, in: objects, document: "Power.SchDoc") == "Power.SchDoc")
    #expect(unset.resolve("=VariantName", owner: nil, in: objects) == "Production")
    #expect(unset.resolve("=CurrentDate", owner: nil, in: objects) == Date.now.formatted(date: .numeric, time: .omitted))
}

@Test func textResolverBoundsRecursiveExpansion() throws {
    let (objects, ids) = try sheet()
    var parameters = ["P0": "X"]
    for index in 1...21 { parameters["P\(index)"] = "=P\(index - 1)+P\(index - 1)" }
    #expect(TextResolver(projectParameters: parameters).resolve("=P21", owner: ids[0], in: objects) == nil)
    for index in 1...33 { parameters["P\(index)"] = "=P\(index - 1)" }
    #expect(TextResolver(projectParameters: parameters).resolve("=P33", owner: ids[0], in: objects) == nil)
}


@Test func pcbTextResolverUsesCasePrecedenceAliasesAndBoundedCycles() {
    var board = Board()
    let component = board.components.append(.init(layer: PcbLayer(0x01000001), x: 0, y: 0, rotation: 0, designator: "R1", pattern: "R"))
    board.componentParameters[component.slot] = ["Value": "10k", "Comment": ".Value", "Revision": "*", "Loop": ".Loop"]
    _ = board.layers.append(.init(layer: PcbLayer(0x01000001), name: "Top Layer"))
    var text = PcbText(header: .init(layer: PcbLayer(0x01000001), component: component), x: 0, y: 0, height: 100_000,
        strokeWidth: 10_000, rotation: 0, mirrored: false, kind: 0, font: "Arial", text: "")
    let resolver = TextResolver(projectParameters: ["VALUE": "project", "Revision": "A"])
    for (raw, value) in [(".cOmMeNt", "10k"), (".Revision", "A"), (".Designator", "R1"), (".Layer_Name", "Top Layer"),
                         (".Missing", ""), ("Plain text", "Plain text"), ("=Comment+' resistor'", "10k resistor"), ("Title\r\n.Value \r\n.Revision", "Title\n10k\nA")] {
        text.text = raw; #expect(resolver.resolve(text, in: board) == value)
    }
    text.text = ".Loop"; #expect(resolver.resolve(text, in: board) == nil)
}

@Test func leadingDotValueIsLiteralOnPcbAndSchematic() throws {
    var board = Board()
    let component = board.components.append(.init(layer: PcbLayer(0x01000001), x: 0, y: 0, rotation: 0, designator: "C1", pattern: "C"))
    board.componentParameters[component.slot] = ["Value": ".1uF"]
    var text = PcbText(header: .init(layer: PcbLayer(0x01000001), component: component), x: 0, y: 0, height: 100_000,
        strokeWidth: 10_000, rotation: 0, mirrored: false, kind: 0, font: "Arial", text: "")
    let resolver = TextResolver()
    for (raw, value) in [("=Value", ".1uF"), (".Value", ".1uF"), (".Designator", "C1"), (".1uF", ".1uF"), ("'.Value'", ".1uF")] {
        text.text = raw
        #expect(resolver.resolve(text, in: board) == value)
        #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == value)
    }
    let (objects, ids) = try sheet()
    #expect(TextResolver(projectParameters: ["Cap": ".1uF"]).resolve("=Cap", owner: ids[0], in: objects) == ".1uF")
}

@Test func pcbQuotedDesignatorUsesItsOwnerAndResolvesWholeQuotedDotFormsAndRejectsMalformedOnes() throws {
    var board = Board()
    let layer = PcbLayer(0x01020005)
    let component = board.components.append(.init(layer: layer, x: 0, y: 0, rotation: 0, designator: "C21", pattern: "C"))
    board.componentParameters[component.slot] = ["Designator": "wrong", "Comment": "10nF"]
    var text = PcbText(header: .init(layer: layer, flags: 0x000C, component: component), x: 0, y: 0,
        height: 275_591, strokeWidth: 50_000, rotation: 360, mirrored: false, kind: 1, font: "Arial", text: "'.Designator'")
    let resolver = TextResolver(projectParameters: ["Designator": "project"])
    for source in ["'.Designator'", "'.dEsIgNaToR'", "Label\r\n'.Designator'"] {
        text.text = source
        #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == (source.hasPrefix("Label") ? "Label\nC21" : "C21"))
    }
    var unnamed = board.components[component]!
    unnamed.designator = "*"; try board.components.update(component, to: unnamed)
    text.text = "'.Designator'"
    #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == "*")
    for source in ["'.Designator", "'.Designator'+'.Comment'", "'.1uF'", "'.Comment\""] {
        text.text = source
        #expect(resolver.resolve(text, in: board) == nil)
        #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == nil)
    }
    // DF-183: a whole quoted `.Name` resolves like the unquoted one; double quotes stay around the value (B289, native).
    for (source, expected) in [("'.Comment'", "10nF"), ("\".Comment\"", "\"10nF\""), ("'.Layer_Name'", "0x01020005"), ("\".Layer_Name\"", "\"0x01020005\""), ("\".Designator\"", "\"project\"")] { // owner designator "*" is unset: project fallback, as for unquoted
        text.text = source
        #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == expected)
    }
    text.text = "'.Missing'"
    #expect(resolver.resolve(text, in: board) == "")
    #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == nil)
    text.text = "'.Designator'"
    #expect(resolver.resolve(text, in: Board()) == nil) // Imported dangling owner.
    text.header.component = nil
    #expect(resolver.resolve(text, in: board) == nil)
    for (source, expected) in [("'x'", "'x'"), ("='.Designator'", ".Designator"),
                               ("Isolator-rev.'.PCB_Revision'", "Isolator-rev.'.PCB_Revision'")] {
        text.text = source
        #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == expected)
    }
    let (objects, ids) = try sheet()
    #expect(resolver.resolve("'.Designator'", owner: ids[0], in: objects) == "'.Designator'")
}

@Test func pcbTextResolverUsesBoardFileNameWithoutInventingProjectOrRunPathContext() throws {
    var board = Board()
    let layer = PcbLayer(0x01020001)
    _ = board.layers.append(.init(layer: layer, name: "Mechanical 1"))
    var text = PcbText(header: .init(layer: layer), x: 0, y: 0, height: 600_000,
        strokeWidth: 100_000, rotation: 0, mirrored: false, kind: 1, font: "Arial", text: ".Pcb_File_Name_No_Path")
    let name = "P-MT3620EXMSTLP-2-0.PcbDoc", resolver = TextResolver()
    for path in [name, "/work/" + name, "C:\\af\\altium-checks-fab\\FAZURE\\" + name] {
        #expect(resolver.resolve(text, in: board, boardName: path, requireKnownParameters: true) == name)
    }
    for literal in [".hidden.PcbDoc", "=Board.PcbDoc", "O'Brien+sensor.PcbDoc"] {
        #expect(resolver.resolve(text, in: board, boardName: literal, requireKnownParameters: true) == literal)
    }
    for missing in [nil, "", "/work/"] as [String?] {
        #expect(resolver.resolve(text, in: board, boardName: missing, requireKnownParameters: true) == nil)
    }
    text.text = "=pcb_file_name_no_path+' / '+Layer_Name"
    #expect(resolver.resolve(text, in: board, boardName: name, requireKnownParameters: true) == name + " / Mechanical 1")
    text.text = "Board\r\n.PCB_FILE_NAME_NO_PATH"
    #expect(resolver.resolve(text, in: board, boardName: name, requireKnownParameters: true) == "Board\n" + name)
    for raw in [".Pcb_File_Name", ".Pcb_File_Name_With_Path", ".Project_Title", ".Revision", ".project_title  .revision", ".Unknown"] {
        text.text = raw
        #expect(resolver.resolve(text, in: board, boardName: name, requireKnownParameters: true) == nil)
    }
    // PCB-only aliases must not change the accepted schematic resolver.
    let (objects, ids) = try sheet()
    #expect(resolver.resolve("=Pcb_File_Name_No_Path", owner: ids[0], in: objects, document: name) == "")
}

@Test func pcbFileNameFlowsThroughSceneAndFabricationWithMissingContextLiteralWarning() throws {
    var board = Board()
    let layer = PcbLayer(0x01030006), name = "Board.PcbDoc"
    _ = board.layers.append(.init(layer: layer, name: "Top Overlay"))
    _ = board.texts.append(.init(header: .init(layer: layer), x: 0, y: 0, height: 100_000,
        strokeWidth: 10_000, rotation: 0, mirrored: false, kind: 0, font: "", text: ".Pcb_File_Name_No_Path"))
    let context = PCBTextContext(boardName: name), scene = PCBScene(board, text: context)
    #expect(!scene.issues.contains { $0.message.contains("malformed expression or cycle") })
    #expect(plotsText(scene, board, name))
    let outline: [ShapeVertex] = [.init(x: -1_000_000, y: -1_000_000), .init(x: 1_000_000, y: -1_000_000),
        .init(x: 1_000_000, y: 1_000_000), .init(x: -1_000_000, y: 1_000_000)]
    let output = try PCBFabrication(board: board, outline: outline, origin: .init(x: 0, y: 0), name: "test", text: context)
    #expect(output.files.contains { $0.function == "Legend,Top" && !$0.data.isEmpty })
    let missing = try PCBFabrication(board: board, outline: outline, origin: .init(x: 0, y: 0), name: "test")
    #expect(missing.warnings.contains { $0.hasPrefix("Special string unresolved: PcbText(0)") && $0.contains(".Pcb_File_Name_No_Path") })
}

@Test func pcbComponentCommentsMatchIndividualResolution() {
    var board = Board()
    let layer = PcbLayer(0x01000001)
    for i in 0..<5 {
        let id = board.components.append(.init(layer: layer, x: 0, y: 0, rotation: 0, designator: "R\(i)", pattern: "R"))
        if i == 0 { board.componentParameters[id.slot] = ["cOmMeNt": ".Value", "Value": "10k"] }
        if i == 1 { board.componentParameters[id.slot] = ["Comment": "*", "Value": "100k"] }
        if i == 3 { board.componentParameters[id.slot] = ["Comment": ".Comment"] }
        if i < 3 {
            board.texts.append(.init(header: .init(layer: layer, component: id), x: 0, y: 0, height: 100_000,
                strokeWidth: 10_000, rotation: 0, mirrored: false, kind: 0, font: "", text: ".Comment", isComment: true))
            board.texts.append(.init(header: .init(layer: layer, component: id), x: 0, y: 0, height: 100_000,
                strokeWidth: 10_000, rotation: 0, mirrored: false, kind: 0, font: "", text: "Owned 10k", isComment: true))
        }
    }
    for resolver in [TextResolver(), TextResolver(projectParameters: ["Comment": "Project comment"])] {
        let comments = resolver.componentComments(in: board)
        for id in board.components.ids {
            let text = PcbText(header: .init(layer: layer, component: id), x: 0, y: 0, height: 0,
                strokeWidth: 0, rotation: 0, mirrored: false, kind: 0, font: "", text: ".Comment")
            #expect(comments[id.slot] == resolver.resolve(text, in: board))
        }
    }
}

@Test func pcbTextResolverDistinguishesNativeDrillNotesAndLegendFromMissingParameters() {
    let board = Board(), resolver = TextResolver()
    var text = PcbText(header: .init(layer: PcbLayer(0x0103000E)), x: 0, y: 0, height: 100_000,
        strokeWidth: 10_000, rotation: 0, mirrored: false, kind: 0, font: "", text: "")
    for value in ["= Calculated from tool start centre position to tool end centre position.", ".LEGEND", ".legend"] {
        text.text = value
        #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == value)
        text.header.layer = PcbLayer(0x01030006)
        #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == nil)
        text.header.layer = PcbLayer(0x0103000E)
    }
    for value in [".Project_Title", "=Project_Title", "=Project_Title+", ".LEGEND.Unknown"] {
        text.text = value
        #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == nil)
    }
    text.text = ".Project_Title"
    #expect(TextResolver(projectParameters: ["Project_Title": ""]).resolve(text, in: board, requireKnownParameters: true) == "")
    text.text = "Heading\r\n.LEGEND\r\n= Calculated from tool start centre position to tool end centre position."
    #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == text.text.replacingOccurrences(of: "\r\n", with: "\n"))
}
@Test func pcbNativeFFASTInlineCountsUseLivePrimitivesAndDimensionChildren() throws {
    var board = Board()
    let copper = PcbLayer(0x01000001), mechanical = PcbLayer(0x01020020), multi = PcbLayer(0x0103000F)
    for i in 0..<157 {
        _ = board.components.append(.init(layer: copper, x: 0, y: 0, rotation: 0, designator: "U\(i)", pattern: ""))
    }
    for i in 0..<67 { _ = board.nets.append(.init(name: "N\(i)")) }
    let owner = board.components.ids.first { _ in true }!
    for i in 0..<3661 {
        _ = board.tracks.append(.init(header: .init(layer: i % 2 == 0 ? copper : mechanical, flags: 0x000C,
            component: i < 1922 ? owner : nil), startX: 0, startY: 0, endX: 1, endY: 0, width: 1))
    }
    let land = PadShape(shape: 1, sizeX: 10, sizeY: 10)
    for i in 0..<468 {
        _ = board.pads.append(.init(header: .init(layer: i < 71 ? multi : copper, component: owner), designator: "1",
            x: 0, y: 0, top: land, middle: land, bottom: land, holeSize: i < 71 ? 5 : 0, rotation: 0, plated: true, stackMode: 0))
    }
    for _ in 0..<321 {
        _ = board.vias.append(.init(header: .init(layer: multi), x: 0, y: 0, diameter: 10, holeSize: 5,
            startLayer: copper, endLayer: PcbLayer(0x0100FFFF)))
    }
    let line = PCBDimension.Line(start: .init(x: 0, y: 0), end: .init(x: 10, y: 0), width: 1)
    board.dimensions = (0..<2).map { _ in .init(layer: mechanical, lines: Array(repeating: line, count: 8), text: "40.000",
        textPosition: .init(x: 0, y: 0), textHeight: 10, textWidth: 1, textAngle: 0, mirrored: false) }
    var text = PcbText(header: .init(layer: mechanical, flags: 0x000C), x: 10098424, y: 7194963, height: 590551,
        strokeWidth: 98425, rotation: 0, mirrored: false, kind: 0, font: "", text: "", strokeFont: 1)
    let resolver = TextResolver(projectParameters: ["Track_Count": "wrong", "Arc_Count": "88"])
    // Native GM32 source/value pairs, including Hole_Count and Net_Count, with no leading expression marker.
    for (source, expected) in [("Component Count=.Component_Count", "Component Count=157"), ("Pad_Count=.Pad_Count", "Pad_Count=468"),
                               ("Track_Count=.Track_Count", "Track_Count=3677"), ("Net_Count=.Net_Count", "Net_Count=67"),
                               ("Hole_Count=.Hole_Count", "Hole_Count=392"), (".pAd_CoUnT", "468"), ("='Tracks: '+Track_Count", "Tracks: 3677"),
                               ("Isolator-rev.'.PCB_Revision'", "Isolator-rev.'.PCB_Revision'")] {
        text.text = source
        #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == expected)
    }
    let viaID = board.vias.ids.first { _ in true }!, throughVia = board.vias[board.vias.ids.first { _ in true }!]!
    var blindVia = throughVia; blindVia.endLayer = PcbLayer(0x01000002)
    try board.vias.update(viaID, to: blindVia)
    text.text = "Hole_Count=.Hole_Count"
    #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == nil)
    try board.vias.update(viaID, to: throughVia)
    try board.tracks.remove(board.tracks.ids.first { _ in true }!)
    text.text = "Track_Count=.Track_Count"
    #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == "Track_Count=3676")
    board.dimensionIssues = ["Unsupported dimension"]
    #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == nil)
    #expect(resolver.resolve(text, in: board) != nil) // Scene emits the unresolved warning, retaining the entire source.
    board.dimensionIssues = []
    board.dimensions = [.init(layer: mechanical, lines: [line], text: "Leader", textPosition: .init(x: 0, y: 0),
        textHeight: 10, textWidth: 1, textAngle: 0, mirrored: false)]
    #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == nil)
    text.text = "Arc_Count=.Arc_Count"
    #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == nil)
    text.text = "Via_Count=.Via_Count"
    #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == nil)
    for source in ["Track_Count=.Pad_Count", "'Track_Count=.Track_Count", "Track_Count=.Track_Count+1"] {
        text.text = source
        #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == nil)
        #expect(resolver.resolve(text, in: board) == nil)
    }
    board.componentParameters[owner.slot] = ["Widget_Count": "owned"]
    text.header.component = owner
    text.text = ".Widget_Count"
    #expect(TextResolver(projectParameters: ["Widget_Count": "project"]).resolve(text, in: board, requireKnownParameters: true) == "owned")
    text.header.component = nil
    #expect(TextResolver(projectParameters: ["Widget_Count": "project"]).resolve(text, in: board, requireKnownParameters: true) == "project")
    var free = board.pads[board.pads.ids.first { _ in true }!]!
    free.header.component = nil
    let freeID = board.pads.append(free)
    text.text = "Pad_Count=.Pad_Count"
    #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == nil)
    #expect(resolver.resolve(text, in: board) != nil)
    text.text = "Hole_Count=.Hole_Count"
    #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == nil)
    try board.pads.remove(freeID)
    text.text = "Pad_Count=.Pad_Count"
    #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == "Pad_Count=468")
    free.header.component = owner
    free.header.layer = mechanical
    _ = board.pads.append(free)
    text.text = "Hole_Count=.Hole_Count"
    #expect(resolver.resolve(text, in: board, requireKnownParameters: true) == nil)
}

}
