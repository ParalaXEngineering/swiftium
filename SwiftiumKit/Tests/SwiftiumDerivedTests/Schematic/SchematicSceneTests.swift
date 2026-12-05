import Foundation
import Testing
import CoreText
import SwiftiumModel
import AltiumFormats
import SwiftiumTestSupport
@testable import SwiftiumDerived

@Test func schematicTextFramesUseFontMetricsAndSourceAppearance() throws {
    let content = "iiiiiiiiiiiiiiiiiiiiiiiiiiiiiiii"
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial
    |RECORD=28|LOCATION.X=10|LOCATION.Y=10|CORNER.X=100|CORNER.Y=22|TEXT=\(content)|FONTID=1|TEXTCOLOR=255|ALIGNMENT=1|WORDWRAP=T|CLIPTORECT=T|TEXTMARGIN_FRAC=5
    |RECORD=28|LOCATION.X=110|LOCATION.Y=10|CORNER.X=210|CORNER.Y=60|TEXT=first~1second|FONTID=1|ALIGNMENT=2|SHOWBORDER=T|TEXTMARGIN=5
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    let ids = Array(doc.schematic.nodes.ids)
    let first = scene.objects.filter { $0.identity == .schematic(ids[1]) }
    #expect(first.count == 1)
    let object = try #require(first.first)
    guard case let .text(text) = object.geometry else { Issue.record("Expected frame text without border"); return }
    #expect(text.text == content)
    #expect(text.anchor.x == 1000005 && text.anchor.y == 2199995)
    #expect(text.justification == 6 && text.clipBounds != nil)
    #expect(object.color == SceneColor(red:1,green:0,blue:0))
    let second = scene.objects.filter { $0.identity == .schematic(ids[2]) }
    #expect(second.count == 6)
    let lines = second.compactMap { if case let .text(t) = $0.geometry { t } else { nil } }
    #expect(lines.map(\.text) == ["first","second"])
    #expect(lines.allSatisfy { $0.anchor.x == 20500000 && $0.justification == 8 && $0.clipBounds == nil })
    #expect(!scene.issues.contains { $0.message.contains("clipping applied") })
}

@Test func schematicTextFramesWrapWideGlyphsAndKeepUnclippedOverflow() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial
    |RECORD=28|CORNER.X=20|CORNER.Y=10|TEXT=WWWWWWWWWWWW|FONTID=1|ALIGNMENT=1|WORDWRAP=T
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    let lines = scene.objects.compactMap { if case let .text(t) = $0.geometry { t } else { nil } }
    #expect(lines.map(\.text).joined() == "WWWWWWWWWWWW")
    #expect(lines.count >= 6)
    #expect(lines.allSatisfy { CTLineGetTypographicBounds($0.coreTextLine(pixelHeight:$0.height),nil,nil,nil) <= 2000000 })
}

@Test func schematicTextFrameFitsThreeSourceHeightLines() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial|BOLD1=T
    |RECORD=28|CORNER.X=100|CORNER.Y=30|TEXT=one~1two~1three|FONTID=1|ALIGNMENT=1|WORDWRAP=T|CLIPTORECT=T
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    let lines = scene.objects.compactMap { if case let .text(t) = $0.geometry { t } else { nil } }
    #expect(lines.map(\.text) == ["one","two","three"])
    #expect(!scene.issues.contains { $0.message.contains("source clipping applied") })
    for text in lines {
        var ascent:CGFloat = 0, descent:CGFloat = 0
        _ = CTLineGetTypographicBounds(text.coreTextLine(pixelHeight:text.height),&ascent,&descent,nil)
        #expect(text.anchor.y-ascent-descent >= -0.00001)
    }
}

@Test func schematicMultipartDesignatorsUsePlacedPartSuffix() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=1|PARTCOUNT=21|CURRENTPARTID=19
    |RECORD=34|OWNERINDEX=1|TEXT=U1
    |RECORD=1|PARTCOUNT=21|CURRENTPARTID=15
    |RECORD=34|OWNERINDEX=3|TEXT=U1
    |RECORD=1|PARTCOUNT=2|CURRENTPARTID=1
    |RECORD=34|OWNERINDEX=5|TEXT=R1
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    let labels = scene.objects.compactMap { if case let .text(t) = $0.geometry { t.text } else { nil } }
    #expect(labels == ["U1S","U1O","R1"])
}

@Test func schematicInvalidFontIndexUsesSubstituteWithoutOverflow() throws {
    let document = try SchematicDocument(data:Data("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0\n|RECORD=31\n|RECORD=4|TEXT=Label|FONTID=\(Int.min)|ORIENTATION=2|JUSTIFICATION=\(Int.min)\n|RECORD=28|TEXT=Frame|FONTID=\(Int.min)|CORNER.X=100|CORNER.Y=100\n".utf8))
    let scene = SchematicSceneBuilder.build(document.schematic)
    #expect(scene.objects.contains { if case .text(let text) = $0.geometry { text.text == "Label" } else { false } })
    #expect(scene.issues.contains { $0.message.contains("Invalid font index") })
    #expect(scene.issues.contains { $0.message.contains("Invalid text justification") })
}

@Test func schematicSceneKeepsIdentityOrderAndPartVisibility() throws {
    let text = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=8
    |RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial
    |RECORD=1|CURRENTPARTID=2
    |RECORD=13|OWNERINDEX=1|OWNERPARTID=1|LOCATION.X=10|CORNER.X=20
    |RECORD=13|OWNERINDEX=1|OWNERPARTID=2|LOCATION.X=30|CORNER.X=40|COLOR=255
    |RECORD=41|OWNERINDEX=1|ISHIDDEN=T|TEXT=Secret
    |RECORD=41|OWNERINDEX=1|NAME=Value|TEXT=10k
    |RECORD=4|OWNERINDEX=1|TEXT==Value
    |RECORD=2|OWNERINDEX=1|PINCONGLOMERATE=58|PINLENGTH=20|NAME=IN|DESIGNATOR=1
    """
    let document = try SchematicDocument(data:Data(text.utf8)), scene = SchematicSceneBuilder.build(document.schematic)
    let ids = Array(document.schematic.nodes.ids)
    #expect(scene.layers == [.schematic])
    #expect(!scene.objects.contains { $0.identity == .schematic(ids[2]) })
    #expect(!scene.objects.contains { $0.identity == .schematic(ids[4]) })
    #expect(scene.objects.filter { $0.identity == .schematic(ids[3]) }.count == 1)
    #expect(scene.objects.contains { if case .text(let t) = $0.geometry { t.text == "10k" } else { false } })
    #expect(scene.objects.allSatisfy { $0.identity.pcb == nil })
    let pin = scene.objects.first { $0.identity == .schematic(ids[7]) }!
    if case let .track(start,end,_) = pin.geometry { #expect(start.x == 0 && end.x == -2000000) } else { Issue.record("Expected pin line") }
}
@Test func schematicWholeCorpusLoadsAndHasFiniteScenes() throws {
    let files = Corpus.files()
    var urls:[URL] = []
    for url in files where url.pathExtension.lowercased() == "schdoc" { urls.append(url) }
    guard !urls.isEmpty else { try Test.cancel("Schematic corpus missing") }
    var nodes = 0, objects = 0, diagnostics = 0, failed = 0
    for url in urls.sorted(by:{$0.path<$1.path}) {
        do {
            let document = try SchematicDocument(contentsOf:url), scene = SchematicSceneBuilder.build(document.schematic)
            nodes += document.schematic.nodes.count; objects += scene.objects.count; diagnostics += document.problems.count
            #expect(!scene.objects.isEmpty, "Empty \(url.lastPathComponent)")
            #expect(scene.bounds.minX.isFinite && scene.bounds.maxX.isFinite && scene.bounds.minY.isFinite && scene.bounds.maxY.isFinite)
            #expect(document.originalData == (try Data(contentsOf:url)))
            if !document.problems.isEmpty { print("SCH \(url.lastPathComponent): \(document.problems.map(\.message).prefix(4))") }
        } catch { failed += 1; Issue.record("\(url.path): \(error)") }
    }
    print("SCHEMATIC CORPUS files=\(urls.count) nodes=\(nodes) objects=\(objects) importDiagnostics=\(diagnostics) failed=\(failed)")
}

@Test func openRexPowerOrientationAndDocumentName() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31|SHEETSTYLE=2|BORDERON=T
    |RECORD=17|STYLE=2|ORIENTATION=1|TEXT=VCC|SHOWNETNAME=T
    |RECORD=17|STYLE=4|ORIENTATION=3|LOCATION.X=100|SHOWNETNAME=F
    |RECORD=41|NAME=DocumentName|TEXT=*|ISHIDDEN=T
    |RECORD=4|TEXT==DocumentName
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic,sourceName:"power.SchDoc")
    let ids = Array(doc.schematic.nodes.ids)
    let up = try #require(scene.objects.first { $0.identity == .schematic(ids[1]) })
    if case let .track(start,end,_) = up.geometry { #expect(abs(end.x-start.x)<1);#expect(end.y>start.y) }
    else { Issue.record("Expected power stem") }
    let down = try #require(scene.objects.first { $0.identity == .schematic(ids[2]) })
    if case let .track(start,end,_) = down.geometry { #expect(abs(end.x-start.x)<1);#expect(end.y<start.y) }
    else { Issue.record("Expected ground stem") }
    let labels = scene.objects.compactMap { if case .text(let t) = $0.geometry { t } else { nil } }
    #expect(labels.contains { $0.text == "VCC" && $0.rotation == 0 && $0.justification == 1 })
    #expect(labels.contains { $0.text == "power.SchDoc" })
    #expect(labels.filter { $0.text == "8" }.count == 2)
    #expect(!labels.contains { $0.text == "E" })
}

@Test func schematicGraphicsCrossAndStyledPathsKeepSourceGeometry() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=22|LOCATION.X=20|LOCATION.Y=30|SYMBOL=Thin Cross|COLOR=255
    |RECORD=6|LINESTYLE=2|LOCATIONCOUNT=3|X1=0|Y1=0|X2=3|Y2=0|X3=3|Y3=3
    |RECORD=6|LINESTYLE=1|LOCATIONCOUNT=3|X1=0|Y1=10|X2=6|Y2=10|X3=6|Y3=16
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    let ids = Array(doc.schematic.nodes.ids)
    let crosses = scene.objects.filter { $0.identity == .schematic(ids[1]) }
    #expect(crosses.count == 2)
    guard case let .track(a,b,w) = try #require(crosses.first).geometry else { Issue.record("Missing cross");return }
    #expect(a == .init(x:1600000,y:2600000) && b == .init(x:2400000,y:3400000) && w == 10000)
    let dots = scene.objects.filter { $0.identity == .schematic(ids[2]) }.compactMap { object -> ScenePoint? in
        if case let .pad(center,size,_,_,_) = object.geometry { #expect(size.x == 10000);return center };return nil
    }
    #expect(dots == [.init(x:0,y:0),.init(x:200000,y:0),.init(x:300000,y:100000)])
    let dashes = scene.objects.filter { $0.identity == .schematic(ids[3]) }
    #expect(dashes.count == 2)
    guard case let .track(c,d,_) = try #require(dashes.last).geometry else { Issue.record("Missing dash");return }
    #expect(c == .init(x:600000,y:1200000) && d == .init(x:600000,y:1600000))
}

@Test func schematicPortsKeepRectangleAlignmentAndTextColor() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=18|STYLE=1|WIDTH=70|HEIGHT=10|ALIGNMENT=1|NAME=Left|TEXTCOLOR=255
    |RECORD=18|STYLE=2|WIDTH=70|HEIGHT=10|ALIGNMENT=2|NAME=Right
    |RECORD=18|STYLE=0|WIDTH=70|HEIGHT=10|NAME=Hidden|PORTNAMEISHIDDEN=T
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    let ids = Array(doc.schematic.nodes.ids)
    let labels = scene.objects.filter { if case .text = $0.geometry { true } else { false } }
    #expect(labels.count == 2)
    for (i,object) in labels.enumerated() {
        guard case let .text(label) = object.geometry else { continue }
        #expect(label.anchor == .init(x:i == 0 ? 1000000:6000000,y:0))
        #expect(label.justification == (i == 0 ? 3:5))
        if i == 0 { #expect(object.color == .init(red:1,green:0,blue:0)) }
    }
    guard case let .polygon(contours,_) = try #require(scene.objects.first { $0.identity == .schematic(ids[1]) }).geometry else { Issue.record("Missing port");return }
    #expect(!contours[0].contains(.init(x:0,y:0)))
    #expect(contours[0].contains(.init(x:7000000,y:500000)))
    #expect(!contours[0].contains(.init(x:6500000,y:500000)))
}

@Test func schematicPinAndDirectiveMarksRotateWithTheirOwner() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=2|PINCONGLOMERATE=1|PINLENGTH=30|SYMBOL_OUTER=2|SYMBOL_INNEREDGE=3|SYMBOL_OUTEREDGE=1
    |RECORD=43|NAME=DIFFPAIR|ORIENTATION=1
    |RECORD=43|NAME=Net Class|ORIENTATION=3
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    let ids = Array(doc.schematic.nodes.ids)
    let pin = scene.objects.filter { $0.identity == .schematic(ids[1]) }
    let circles = pin.compactMap { object -> ScenePoint? in if case let .arc(center,_,_,_,_) = object.geometry {center}else{nil} }
    #expect(circles.count == 1)
    #expect(abs(circles[0].x) < 0.000001 && circles[0].y == 300000)
    let diff = scene.objects.filter { $0.identity == .schematic(ids[2]) }
    #expect(diff.count == 11)
    guard case let .track(_,end,_) = try #require(diff.first).geometry else { Issue.record("Missing directive");return }
    #expect(abs(end.x+500000) < 0.000001 && abs(end.y-500000) < 0.000001)
    let info = scene.objects.filter { $0.identity == .schematic(ids[3]) }
    #expect(info.count == 3)
    #expect(!scene.issues.contains { $0.message.contains("decorations unsupported") })
}

@Test func schematicGraphicsRejectExcessiveDashesAndInvalidPorts() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=6|LINESTYLE=2|LOCATIONCOUNT=2|X1=0|X2=10000000
    |RECORD=18|WIDTH=-1|HEIGHT=10|NAME=Invalid
    |RECORD=2|PINLENGTH=30|SYMBOL_OUTER=35
    |RECORD=43|STYLE=99
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    #expect(scene.issues.contains { $0.message.contains("segment budget") })
    #expect(scene.issues.contains { $0.message.contains("Invalid port") })
    #expect(scene.issues.contains { $0.message.contains("Additional pin decorations") })
    #expect(scene.issues.contains { $0.message.contains("Directive style 99 unsupported") })
}

@Test func schematicTransparentFillsKeepSourceColorAndDarkenInk() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31|AREACOLOR=16317695
    |RECORD=14|CORNER.X=100|CORNER.Y=100|ISSOLID=T|TRANSPARENT=T|AREACOLOR=11599871
    |RECORD=14|LOCATION.X=110|CORNER.X=210|CORNER.Y=100|ISSOLID=T|AREACOLOR=11599871
    """
    let doc = try SchematicDocument(data:Data(input.utf8))
    let fills = SchematicSceneBuilder.build(doc.schematic).objects.filter { if case .polygon = $0.geometry { true } else { false } }
    #expect(fills.count == 3)
    #expect(fills[1].color == .init(red:1,green:1,blue:176.0/255))
    #expect(fills[1].blendMode == .darken)
    #expect(fills[2].blendMode == .normal)
}

@Test func schematicVariantGreysAndCrossesNotFittedTintsAlternatesAndKeepsSheetText() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31|FONTIDCOUNT=1|SIZE1=20|FONTNAME1=Times New Roman|BOLD1=T|AREACOLOR=16317695
    |RECORD=1|UNIQUEID=ABCDEFGH|CURRENTPARTID=1
    |RECORD=13|OWNERINDEX=1|LOCATION.X=10|LOCATION.Y=10|CORNER.X=30|CORNER.Y=30|COLOR=16711680
    |RECORD=2|OWNERINDEX=1|LOCATION.X=10|LOCATION.Y=20|PINLENGTH=10|COLOR=16711680
    |RECORD=34|OWNERINDEX=1|TEXT=R1|COLOR=16711680
    |RECORD=1|UNIQUEID=IJKLMNOP|CURRENTPARTID=1
    |RECORD=13|OWNERINDEX=5|LOCATION.X=50|CORNER.X=70|CORNER.Y=30|COLOR=16711680
    |RECORD=4|TEXT==NotFitted|COLOR=255
    |RECORD=4|TEXT=NF|COLOR=255
    |RECORD=4|TEXT==NotFittedExtra|COLOR=255
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), ids = Array(doc.schematic.nodes.ids)
    let base = SchematicSceneBuilder.build(doc.schematic,text:TextResolver(projectParameters:["NotFitted":"NF"]))
    let variant = SchematicSceneBuilder.build(doc.schematic,text:TextResolver(projectParameters:["NotFitted":"NF"]),
        variant:.init(name:"Build",notFittedUniqueIDs:["ABCDEFGH"],alternateUniqueIDs:["IJKLMNOP"]))
    // Sheet text, the "=NotFitted" parameter text included, is identical in Base and the variant: same font, place, colour.
    func texts(_ scene: SemanticScene) -> [String] {
        scene.objects.filter { if case .text = $0.geometry { [ids[7],ids[8],ids[9]].contains($0.identity.schematic!) } else { false } }.map { "\($0.geometry) \(String(describing: $0.color))" }
    }
    #expect(texts(base).count == 3 && texts(variant) == texts(base))
    #expect(base.objects.filter { if case let .text(t) = $0.geometry { t.text == "NF" && t.font == "Times New Roman" } else { false } }.count == 2)
    #expect(!variant.objects.contains { if case let .text(t) = $0.geometry { t.font == "Arial" } else { false } })
    let mask = SceneColor(red:0.75,green:(0.5+252.0/255)/2,blue:(0.5+248.0/255)/2)
    for id in [ids[2],ids[3],ids[4]] {
        #expect(variant.objects.filter { $0.identity == .schematic(id) }.allSatisfy { $0.color == mask })
    }
    // Not Fitted: a red cross over the body; alternate: drawn green.
    let cross = variant.objects.filter { $0.identity == .schematic(ids[1]) }
    #expect(cross.count == 2 && cross.allSatisfy { if case .track = $0.geometry { $0.color == .init(red:1,green:0,blue:0) } else { false } })
    #expect(variant.objects.first { $0.identity == .schematic(ids[6]) }?.color == .init(red:0,green:0.6,blue:0))
    #expect(base.objects.first { $0.identity == .schematic(ids[6]) }?.color == .init(red:0,green:0,blue:1))
    #expect(doc.originalData == Data(input.utf8))
}

@Test func schematicTextStaysReadableWhenRotatedOrMirrored() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=4|TEXT=A|ORIENTATION=2|JUSTIFICATION=0
    |RECORD=4|TEXT=B|ORIENTATION=3|JUSTIFICATION=3
    |RECORD=4|TEXT=C|ORIENTATION=1|JUSTIFICATION=2|ISMIRRORED=T
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    let texts = scene.objects.compactMap { if case let .text(t) = $0.geometry { t } else { nil } }
    #expect(texts.map(\.text) == ["A","B","C"])
    #expect(texts.map(\.rotation) == [0,90,90])
    #expect(texts.map(\.justification) == [8,5,2])
    #expect(texts.allSatisfy { !$0.mirrored })
}

@Test func schematicDirectiveRuleParametersStayOffTheSheet() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=43|NAME=Parameter Set|STYLE=1
    |RECORD=41|OWNERINDEX=1|NAME=Rule|TEXT=UNIONINDEX=0~1RULEKIND=MatchedLengths
    |RECORD=41|OWNERINDEX=1|NAME=ClassName|TEXT=Shown
    |RECORD=41|OWNERINDEX=1|NAME=Other|TEXT=Hidden|ISHIDDEN=T
    |RECORD=41|NAME=Rule|TEXT=SheetLevel
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    let texts = scene.objects.compactMap { if case let .text(t) = $0.geometry { t.text } else { nil } }
    #expect(texts == ["Shown","SheetLevel"])
}

@Test func schematicPortsPointByIOTypeAndWiredEnd() throws {
    // Output and input wired at the location end, input wired at the far end, bidirectional, unspecified rectangle.
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=18|STYLE=1|IOTYPE=1|WIDTH=70|HEIGHT=10|LOCATION.Y=0|NAME=Out
    |RECORD=18|STYLE=3|IOTYPE=2|WIDTH=70|HEIGHT=10|LOCATION.Y=100|NAME=In
    |RECORD=18|IOTYPE=2|WIDTH=70|HEIGHT=10|LOCATION.Y=200|NAME=FarIn
    |RECORD=18|IOTYPE=3|WIDTH=70|HEIGHT=10|LOCATION.Y=300|NAME=Both
    |RECORD=18|STYLE=2|WIDTH=70|HEIGHT=10|LOCATION.Y=400|NAME=Plain
    |RECORD=27|LOCATIONCOUNT=2|X1=-50|Y1=0|X2=0|Y2=0
    |RECORD=27|LOCATIONCOUNT=2|X1=-50|Y1=100|X2=0|Y2=100
    |RECORD=27|LOCATIONCOUNT=2|X1=70|Y1=200|X2=120|Y2=200
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    let ids = Array(doc.schematic.nodes.ids)
    func tips(_ i:Int) throws -> (start:Bool,end:Bool) {
        guard case let .polygon(contours,_) = try #require(scene.objects.first { $0.identity == .schematic(ids[i]) }).geometry else { throw CancellationError() }
        let y = Double(i-1)*10000000
        return (contours[0].contains(.init(x:0,y:y)),contours[0].contains(.init(x:7000000,y:y)))
    }
    #expect(try tips(1) == (false,true))
    #expect(try tips(2) == (true,false))
    #expect(try tips(3) == (false,true))
    #expect(try tips(4) == (true,true))
    #expect(try tips(5) == (false,false))
}

@Test func schematicSheetEntriesDrawPointedOutlineAndNameInsideTheSymbol() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial
    |RECORD=15|LOCATION.X=100|LOCATION.Y=200|XSIZE=150|YSIZE=100
    |RECORD=16|OWNERINDEX=1|SIDE=1|DISTANCEFROMTOP=2|NAME=IN_R|IOTYPE=2|TEXTFONTID=1|TEXTCOLOR=255
    |RECORD=16|OWNERINDEX=1|DISTANCEFROMTOP=3|NAME=OUT_L|IOTYPE=1|TEXTFONTID=1
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    let ids = Array(doc.schematic.nodes.ids)
    #expect(!scene.issues.contains { $0.message.contains("Record 16") })
    func parts(_ i:Int) throws -> (outline:[ScenePoint],label:SceneText,color:SceneColor?) {
        let objects = scene.objects.filter { $0.identity == .schematic(ids[i]) }
        guard case let .polygon(contours,_) = try #require(objects.first).geometry,
              let text = objects.first(where: { if case .text = $0.geometry { true } else { false } }),
              case let .text(label) = text.geometry else { throw CancellationError() }
        return (contours[0],label,text.color)
    }
    // Right side, input: flat at the edge (x 250), pointed inside at x 240; name right-justified further in.
    let right = try parts(2)
    #expect(right.outline.contains(.init(x:24000000,y:18000000)) && !right.outline.contains(.init(x:25000000,y:18000000)))
    #expect(right.label.text == "IN_R" && right.label.justification == 5 && right.label.anchor == .init(x:23800000,y:18000000))
    #expect(right.color == SceneColor(red:1,green:0,blue:0))
    // Left side, output: pointed at the edge (x 100), flat inside; name left-justified.
    let left = try parts(3)
    #expect(left.outline.contains(.init(x:10000000,y:17000000)) && !left.outline.contains(.init(x:11000000,y:17000000)))
    #expect(left.label.text == "OUT_L" && left.label.justification == 3)
}

@Test func schematicHarnessConnectorsPointABracketAtTheirPrimaryConnection() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=215|LOCATION.X=100|LOCATION.Y=200|XSIZE=20|YSIZE=30|AREACOLOR=255|PRIMARYCONNECTIONPOSITION=20|HARNESSCONNECTORSIDE=1
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    let connector = try #require(scene.objects.first { $0.identity == .schematic(Array(doc.schematic.nodes.ids)[1]) })
    guard case let .polygon(contours,_) = connector.geometry else { Issue.record("Missing connector fill");return }
    #expect(connector.color == SceneColor(red:1,green:0,blue:0))
    // Right side harness: the tip on the right edge 20 units down, the right corners set 5 units in, the left side square.
    #expect(Set(contours[0]) == [.init(x:11500000,y:20000000),.init(x:10000000,y:20000000),.init(x:10000000,y:17000000),
                                 .init(x:11500000,y:17000000),.init(x:12000000,y:18000000)])
}

/// Whether the outline of node `i` (its first polygon) contains each point, in schematic units.
private func outlineHas(_ scene:SemanticScene,_ doc:SchematicDocument,_ i:Int,_ points:[(Double,Double)]) throws -> [Bool] {
    let id = Array(doc.schematic.nodes.ids)[i]
    let polygon = scene.objects.first { if $0.identity == .schematic(id), case .polygon = $0.geometry { true } else { false } }
    guard case let .polygon(contours,_) = try #require(polygon).geometry else { return [] }
    return points.map { contours[0].contains(.init(x:$0.0*100000,y:$0.1*100000)) }
}

@Test func schematicPortsFindWiresOnSegmentsConnectorsAndShownPinsOnly() throws {
    // Inputs whose far end touches: a wire's middle, a harness connector's primary point, a pin of a part not shown, a
    // shown pin. Then a vertical output wired at its location and an unspecified vertical one.
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=18|IOTYPE=2|WIDTH=70|HEIGHT=10|LOCATION.Y=0|NAME=Mid
    |RECORD=27|LOCATIONCOUNT=2|X1=70|Y1=-10|X2=70|Y2=10
    |RECORD=18|IOTYPE=2|WIDTH=70|HEIGHT=10|LOCATION.Y=100|NAME=Harness
    |RECORD=215|LOCATION.X=70|LOCATION.Y=120|XSIZE=20|YSIZE=40|PRIMARYCONNECTIONPOSITION=20
    |RECORD=18|IOTYPE=2|WIDTH=70|HEIGHT=10|LOCATION.Y=200|NAME=OtherPart
    |RECORD=1|PARTCOUNT=3|CURRENTPARTID=1
    |RECORD=2|OWNERINDEX=6|OWNERPARTID=2|LOCATION.X=80|LOCATION.Y=200|PINLENGTH=10|PINCONGLOMERATE=2
    |RECORD=2|OWNERINDEX=6|OWNERPARTID=1|LOCATION.X=80|LOCATION.Y=300|PINLENGTH=10|PINCONGLOMERATE=2
    |RECORD=18|IOTYPE=2|WIDTH=70|HEIGHT=10|LOCATION.Y=300|NAME=ShownPart
    |RECORD=18|IOTYPE=1|STYLE=4|WIDTH=70|HEIGHT=10|LOCATION.X=500|LOCATION.Y=500|NAME=Down
    |RECORD=27|LOCATIONCOUNT=2|X1=500|Y1=500|X2=500|Y2=550
    |RECORD=18|STYLE=4|WIDTH=70|HEIGHT=10|LOCATION.X=600|LOCATION.Y=500|NAME=Vertical
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    #expect(try outlineHas(scene,doc,1,[(0,0),(70,0)]) == [false,true])
    #expect(try outlineHas(scene,doc,3,[(0,100),(70,100)]) == [false,true])
    #expect(try outlineHas(scene,doc,5,[(0,200),(70,200)]) == [true,false])
    #expect(try outlineHas(scene,doc,9,[(0,300),(70,300)]) == [false,true])
    // Vertical ports extend down: the output points away from its wire, the unspecified one is rectangular.
    #expect(try outlineHas(scene,doc,10,[(500,500),(500,430)]) == [false,true])
    #expect(try outlineHas(scene,doc,12,[(600,500),(600,430)]) == [false,false])
}

@Test func schematicUnspecifiedPortsAreRectangularAndEntriesKeepTheirStyle() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=18|WIDTH=70|HEIGHT=10|LOCATION.Y=0|NAME=NoStyle
    |RECORD=18|STYLE=0|WIDTH=70|HEIGHT=10|LOCATION.Y=100|NAME=StyleZero
    |RECORD=18|STYLE=1|WIDTH=70|HEIGHT=10|LOCATION.Y=200|NAME=StyleLeft
    |RECORD=15|LOCATION.X=100|LOCATION.Y=500|XSIZE=150|YSIZE=100
    |RECORD=16|OWNERINDEX=4|DISTANCEFROMTOP=1|NAME=E
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    #expect(try outlineHas(scene,doc,1,[(0,0),(70,0)]) == [false,false])
    #expect(try outlineHas(scene,doc,2,[(0,100),(70,100)]) == [false,false])
    #expect(try outlineHas(scene,doc,3,[(0,200),(70,200)]) == [false,false])
    #expect(try outlineHas(scene,doc,5,[(100,490),(110,490)]) == [true,true])
}

@Test func schematicPortsAtTheCoordinateLimitsSnapWithoutOverflow() throws {
    let limit = Int64.max/4
    #expect(SchematicSegmentIndex.snapped(.init(x:.max,y:.min)) == .init(x:(limit/1000+1)*1000,y:-(limit/1000+1)*1000))
    #expect(SchematicSegmentIndex.snapped(.init(x:1499,y:-1500)) == .init(x:1000,y:-2000))
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=18|IOTYPE=2|WIDTH=70|HEIGHT=10|LOCATION.X=92233720368547|LOCATION.X_FRAC=75807|LOCATION.Y=92233720368547|LOCATION.Y_FRAC=75807|NAME=Max
    |RECORD=18|IOTYPE=2|WIDTH=70|HEIGHT=10|LOCATION.X=-92233720368547|LOCATION.X_FRAC=-75808|LOCATION.Y=-92233720368547|LOCATION.Y_FRAC=-75808|NAME=Min
    |RECORD=27|LOCATIONCOUNT=2|X1=-92233720368547|X1_FRAC=-75808|Y1=-92233720368547|Y1_FRAC=-75808|X2=-92233720368547|Y2=-92233720368547
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    let ids = Array(doc.schematic.nodes.ids)
    for i in [1,2] { #expect(scene.objects.contains { $0.identity == .schematic(ids[i]) }) }
}

@Test func schematicSheetEntriesOnTopAndBottomPointByIOType() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial
    |RECORD=15|LOCATION.X=100|LOCATION.Y=200|XSIZE=150|YSIZE=100
    |RECORD=16|OWNERINDEX=1|SIDE=2|DISTANCEFROMTOP=5|NAME=T|IOTYPE=1|TEXTFONTID=1
    |RECORD=16|OWNERINDEX=1|SIDE=3|DISTANCEFROMTOP=10|NAME=B|IOTYPE=2|TEXTFONTID=1
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    let ids = Array(doc.schematic.nodes.ids)
    func label(_ i:Int) -> SceneText? { scene.objects.lazy.compactMap { if $0.identity == .schematic(ids[i]), case let .text(t) = $0.geometry { t } else { nil } }.first }
    // Top output: pointed at the edge (y 200), flat inside (y 190); name reads upwards, right-justified below it.
    #expect(try outlineHas(scene,doc,2,[(150,200),(150,190)]) == [true,false])
    #expect(label(2).map { [$0.rotation,Double($0.justification ?? -1),$0.anchor.x,$0.anchor.y] } == [90,5,15000000,18800000])
    // Bottom input: flat at the edge (y 100), pointed inside (y 110); name left-justified above it.
    #expect(try outlineHas(scene,doc,3,[(200,100),(200,110)]) == [false,true])
    #expect(label(3).map { [$0.rotation,Double($0.justification ?? -1),$0.anchor.x,$0.anchor.y] } == [90,3,20000000,11200000])
}

@Test func schematicSheetEntriesHonourTheirArrowKind() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial
    |RECORD=15|LOCATION.X=100|LOCATION.Y=200|XSIZE=150|YSIZE=100
    |RECORD=16|OWNERINDEX=1|DISTANCEFROMTOP=1|NAME=Tri|IOTYPE=2|ARROWKIND=Triangle|TEXTFONTID=1
    |RECORD=16|OWNERINDEX=1|DISTANCEFROMTOP=2|NAME=Arr|IOTYPE=2|ARROWKIND=Arrow|TEXTFONTID=1
    |RECORD=16|OWNERINDEX=1|DISTANCEFROMTOP=3|NAME=Tail|IOTYPE=2|ARROWKIND=Arrow Tail|TEXTFONTID=1
    |RECORD=16|OWNERINDEX=1|DISTANCEFROMTOP=4|NAME=Block|IOTYPE=2|ARROWKIND=Block & Triangle|TEXTFONTID=1
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    let ids = Array(doc.schematic.nodes.ids)
    func shapes(_ i:Int) -> (polygon:[ScenePoint]?,tracks:Int) {
        let objects = scene.objects.filter { $0.identity == .schematic(ids[i]) }
        let polygon = objects.lazy.compactMap { if case let .polygon(c,_) = $0.geometry { c[0] } else { nil } }.first
        return (polygon,objects.filter { if case .track = $0.geometry { true } else { false } }.count)
    }
    // Left side input pointing into the symbol (x 110): a triangle with its base on the edge.
    #expect(shapes(2).polygon.map(Set.init) == [.init(x:10000000,y:19300000),.init(x:10000000,y:18700000),.init(x:11000000,y:19000000)])
    // Arrow: shaft and one open head, no fill; Arrow Tail adds a tail mark; the default keeps the filled block.
    #expect(shapes(3).polygon == nil && shapes(3).tracks == 3)
    #expect(shapes(4).polygon == nil && shapes(4).tracks == 5)
    #expect(shapes(5).polygon?.count == 5)
}

@Test func schematicHarnessConnectorsBracketOnLeftTopAndBottomSides() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=215|LOCATION.X=100|LOCATION.Y=200|XSIZE=20|YSIZE=30|PRIMARYCONNECTIONPOSITION=10
    |RECORD=215|LOCATION.X=100|LOCATION.Y=200|XSIZE=20|YSIZE=30|PRIMARYCONNECTIONPOSITION=10|HARNESSCONNECTORSIDE=2
    |RECORD=215|LOCATION.X=100|LOCATION.Y=200|XSIZE=20|YSIZE=30|PRIMARYCONNECTIONPOSITION=10|HARNESSCONNECTORSIDE=3
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    let ids = Array(doc.schematic.nodes.ids)
    func outline(_ i:Int) -> Set<ScenePoint>? {
        scene.objects.lazy.compactMap { if $0.identity == .schematic(ids[i]), case let .polygon(c,_) = $0.geometry { Set(c[0]) } else { nil } }.first
    }
    func points(_ ps:[(Double,Double)]) -> Set<ScenePoint> { Set(ps.map { ScenePoint(x:$0.0*100000,y:$0.1*100000) }) }
    #expect(outline(1) == points([(105,200),(120,200),(120,170),(105,170),(100,190)]))
    #expect(outline(2) == points([(100,195),(100,170),(120,170),(120,195),(110,200)]))
    #expect(outline(3) == points([(100,175),(100,200),(120,200),(120,175),(110,170)]))
}

@Test func schematicRepeatSheetSymbolsDrawTheirEntries() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial
    |RECORD=15|LOCATION.X=100|LOCATION.Y=200|XSIZE=150|YSIZE=100
    |RECORD=32|OWNERINDEX=1|TEXT=Repeat(CH,1,4)|LOCATION.X=100|LOCATION.Y=205|FONTID=1
    |RECORD=16|OWNERINDEX=1|SIDE=1|DISTANCEFROMTOP=2|NAME=Repeat(DATA)|IOTYPE=1|TEXTFONTID=1
    |RECORD=16|OWNERINDEX=1|DISTANCEFROMTOP=3|NAME=CLK|IOTYPE=2|TEXTFONTID=1
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    #expect(!scene.issues.contains { $0.message.contains("Record 16") })
    let texts = scene.objects.compactMap { if case let .text(t) = $0.geometry { t.text } else { nil } }
    #expect(texts == ["Repeat(CH,1,4)","Repeat(DATA)","CLK"])
    #expect(try outlineHas(scene,doc,3,[(250,180),(240,180)]) == [true,false])
}

@Test func schematicMirroredTextKeepsItsAnchorAwayFromTheOrigin() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=4|TEXT=M|LOCATION.X=50|LOCATION.Y=60|JUSTIFICATION=2|ISMIRRORED=T
    |RECORD=4|TEXT=R|LOCATION.X=-30|LOCATION.Y=40|ORIENTATION=2|JUSTIFICATION=0|ISMIRRORED=T
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    let texts = scene.objects.compactMap { if case let .text(t) = $0.geometry { t } else { nil } }
    #expect(texts.map(\.anchor) == [.init(x:5000000,y:6000000),.init(x:-3000000,y:4000000)])
    #expect(texts.map(\.justification) == [2,8] && texts.map(\.rotation) == [0,0] && texts.allSatisfy { !$0.mirrored })
}

@Test func schematicPowerPortsDrawAltiumSymbolsTurnedByOrientation() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=17|STYLE=4|ORIENTATION=3|LOCATION.X=100|LOCATION.Y=100|TEXT=GND|SHOWNETNAME=T
    |RECORD=17|STYLE=1|ORIENTATION=0|LOCATION.X=100|LOCATION.Y=100|TEXT=5V|SHOWNETNAME=T
    |RECORD=17|ORIENTATION=1|LOCATION.X=100|LOCATION.Y=100|TEXT=VDD|SHOWNETNAME=T
    |RECORD=17|STYLE=6|ORIENTATION=2|LOCATION.X=100|LOCATION.Y=100|TEXT=FGND|SHOWNETNAME=T
    |RECORD=17|STYLE=5|ORIENTATION=3|LOCATION.X=100|LOCATION.Y=100|TEXT=AGND|SHOWNETNAME=F
    |RECORD=17|STYLE=3|ORIENTATION=1|LOCATION.X=100|LOCATION.Y=100|TEXT=AC|SHOWNETNAME=T
    |RECORD=17|STYLE=3|ORIENTATION=0|LOCATION.X=100|LOCATION.Y=100|TEXT=AC|SHOWNETNAME=T
    |RECORD=17|STYLE=8|ORIENTATION=3|LOCATION.X=100|LOCATION.Y=100|TEXT=GND|SHOWNETNAME=F
    |RECORD=17|STYLE=42|ORIENTATION=1|LOCATION.X=100|LOCATION.Y=100|TEXT=X|SHOWNETNAME=F
    |RECORD=17|ISCROSSSHEETCONNECTOR=T|ORIENTATION=2|LOCATION.X=100|LOCATION.Y=100|TEXT=NET|SHOWNETNAME=T
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    let ids = Array(doc.schematic.nodes.ids)
    func units(_ p:ScenePoint) -> [Int] { [Int((p.x/100000).rounded()),Int((p.y/100000).rounded())] }
    // Segments as endpoint pairs in units, either direction.
    func segments(_ s:[[Int]]) -> Set<[Int]> { Set(s.map { $0[0...1].lexicographicallyPrecedes($0[2...3]) ? $0 : Array($0[2...3]+$0[0...1]) }) }
    func tracks(_ i:Int) -> Set<[Int]> {
        segments(scene.objects.compactMap { if $0.identity == .schematic(ids[i]), case let .track(a,b,w) = $0.geometry, w == 100000 { units(a)+units(b) } else { nil } })
    }
    func label(_ i:Int) -> SceneText? { scene.objects.lazy.compactMap { if $0.identity == .schematic(ids[i]), case let .text(t) = $0.geometry { t } else { nil } }.first }
    func issues(_ i:Int) -> [String] { scene.issues.filter { $0.object == .schematic(ids[i]) }.map(\.message) }
    func arcs(_ i:Int) -> Int { scene.objects.filter { if $0.identity == .schematic(ids[i]), case .arc = $0.geometry { true } else { false } }.count }
    #expect((1...5).allSatisfy { issues($0).isEmpty })
    #expect([1,2,3,4,6,7,10].allSatisfy { label($0)?.rotation == 0 })
    // Power ground pointing down: 10 unit stem, four bars 3 units apart narrowing 20/14/8/2; name under its 20 unit extent.
    #expect(tracks(1) == segments([[100,100,100,90],[90,90,110,90],[93,87,107,87],[96,84,104,84],[99,81,101,81]]))
    #expect(label(1).map { (units($0.anchor),$0.justification) } ?? ([],nil) == ([100,80],7))
    // Arrow pointing right: 4 unit stem, an open triangle 6 wide reaching 10; name 2 units beyond it.
    #expect(tracks(2) == segments([[100,100,104,100],[104,103,104,97],[104,97,110,100],[110,100,104,103]]))
    #expect(label(2).map { (units($0.anchor),$0.justification) } ?? ([],nil) == ([112,100],3))
    // Circle (no STYLE) pointing up: 4 unit stem and a radius 3 circle centred 7 units out in the thinnest pen.
    #expect(tracks(3) == segments([[100,100,100,104]]))
    #expect(scene.objects.contains { if $0.identity == .schematic(ids[3]), case let .arc(c,r,start,end,w) = $0.geometry {
        units(c) == [100,107] && r == 300000 && w == 10000 && start == 0 && end == 360 } else { false } })
    #expect(label(3).map { (units($0.anchor),$0.justification) } ?? ([],nil) == ([100,110],1))
    // Earth pointing left: bar across the stem end, hatches turned with the symbol (Einsy PDF, pointing down: they lean to -x).
    #expect(tracks(4) == segments([[100,100,90,100],[90,110,90,90],[90,90,80,95],[90,100,80,105],[90,110,80,115]]))
    #expect(label(4).map { (units($0.anchor),$0.justification) } ?? ([],nil) == ([78,100],5))
    // Signal ground: a closed triangle 20 wide down to 20 units, name hidden.
    #expect(tracks(5) == segments([[100,100,100,90],[90,90,110,90],[110,90,100,80],[100,80,90,90]]))
    #expect(label(5) == nil)
    // Wave (estimate): its crest 11.5 units out decides where the name goes, above it or 2 units clear beside it.
    #expect(abs((label(6)?.anchor.y ?? 0)-11150000) < 1 && label(6)?.justification == 1)
    #expect(abs((label(7)?.anchor.x ?? 0)-11350000) < 1 && label(7)?.justification == 3)
    #expect(issues(6).isEmpty)
    // GOST power ground draws as power ground (not reported: an accepted approximation); an unknown style as a bar, reported.
    #expect(tracks(8) == tracks(1))
    #expect(issues(8).isEmpty)
    #expect(tracks(9) == segments([[100,100,100,110],[95,110,105,110]]))
    #expect(issues(9) == ["Power style 42 uses disclosed bar approximation"])
    // A cross-sheet connector (no STYLE) is not a circle: two chevrons pointing away, its name beyond them.
    #expect(arcs(10) == 0)
    #expect(tracks(10) == segments([[100,104,96,100],[96,100,100,96],[96,104,92,100],[92,100,96,96]]))
    #expect(label(10).map { (units($0.anchor),$0.justification) } ?? ([],nil) == ([90,100],5))
    #expect(issues(10).isEmpty)
}

/// Editor-ux F6 review: an ellipse draws its line style, and a parameter with SHOWNAME draws `Name: Value`.
@Test func schematicEllipseLineStyleAndParameterShowName() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=8|LOCATION.X=0|LOCATION.Y=0|RADIUS=10|SECONDARYRADIUS=5
    |RECORD=8|LOCATION.X=0|LOCATION.Y=0|RADIUS=10|SECONDARYRADIUS=5|LINESTYLE=2
    |RECORD=41|NAME=Value|TEXT=10k|SHOWNAME=T
    |RECORD=41|NAME=Value|TEXT=10k
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic), ids = Array(doc.schematic.nodes.ids)
    func objects(_ i:Int) -> [SceneGeometry] { scene.objects.filter { $0.identity == .schematic(ids[i]) }.map(\.geometry) }
    #expect(objects(1).allSatisfy { if case .track = $0 { true } else { false } } && objects(1).count == 96)
    #expect(!objects(2).isEmpty && objects(2).allSatisfy { if case .pad = $0 { true } else { false } })
    #expect(!scene.issues.contains { $0.message.contains("rendered solid") })
    #expect(objects(3).compactMap { if case let .text(t) = $0 { t.text } else { nil } } == ["Value: 10k"])
    #expect(objects(4).compactMap { if case let .text(t) = $0 { t.text } else { nil } } == ["10k"])
}

@Test func schematicEveryPortIOAndStyleKeepsItsDirection() throws {
    for style in 0...7 {
        for io in 0...3 {
            for far in [false, true] {
                let vertical = style >= 4
                let contact = far ? (vertical ? "|X1=0|Y1=-70|X2=0|Y2=-100" : "|X1=70|Y1=0|X2=100|Y2=0") : "|X1=-30|Y1=0|X2=0|Y2=0"
                let doc = try SchematicDocument(data: Data("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0\n|RECORD=31\n|RECORD=18|STYLE=\(style)|IOTYPE=\(io)|WIDTH=70|HEIGHT=10|NAME=P\n|RECORD=27|LOCATIONCOUNT=2\(contact)\n".utf8))
                let scene = SchematicSceneBuilder.build(doc.schematic)
                let ends: [(Double, Double)] = vertical ? [(0,0),(0,-70)] : [(0,0),(70,0)]
                let expected = [[false,false],[far,!far],[!far,far],[true,true]][io]
                #expect(try outlineHas(scene,doc,1,ends) == expected, "STYLE=\(style), IOTYPE=\(io), far=\(far)")
                let id = try #require(Array(doc.schematic.nodes.ids).dropFirst().first)
                guard case let .polygon(contours, _) = try #require(scene.objects.first { $0.identity == .schematic(id) }).geometry else { throw CancellationError() }
                #expect(contours[0].count == (io == 0 ? 4 : io == 3 ? 6 : 5))
            }
        }
    }
}

@Test func schematicNativeUnspecifiedPortsUseRectangles() throws {
    let url = Corpus.root.appending(path: "urukul/design/PCB/CTRL_LOGIC.SchDoc")
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Urukul schematic corpus missing") }
    let doc = try SchematicDocument(data: Data(contentsOf: url))
    let scene = SchematicSceneBuilder.build(doc.schematic)
    let contacts = SchematicContacts(doc.schematic, objects: SchematicObjects(doc.schematic))
    var checked = 0
    for id in doc.schematic.nodes.ids {
        guard let node = doc.schematic.nodes[id], node.record == .port,
              Int(node.properties["IOTYPE"] ?? "0") == 0 else { continue }
        guard case let .polygon(contours, _) = try #require(scene.objects.first { $0.identity == .schematic(id) }).geometry else { throw CancellationError() }
        // A port on a signal harness is drawn bidirectional whatever its I/O type (owner 2026-11-13).
        let harness = [node.location, SchematicPort(id, node)?.otherEnd ?? node.location].contains { contacts.harnessColor(at: $0, in: doc.schematic) != nil }
        #expect(contours[0].count == (harness ? 6 : 4))
        checked += 1
    }
    #expect(checked > 0)
}

/// A scene patched from the previous version's (a part dragged, a wire moved off a port's end, a Comment edited) equals the
/// full build of the new version; a sheet parameter edit builds it whole.
@Test func schematicScenePatchEqualsFullBuild() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial
    |RECORD=1|CURRENTPARTID=1|LOCATION.X=100|LOCATION.Y=100
    |RECORD=34|OWNERINDEX=1|TEXT=R1|LOCATION.X=100|LOCATION.Y=120
    |RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=10k|LOCATION.X=100|LOCATION.Y=80
    |RECORD=4|OWNERINDEX=1|TEXT==Comment|LOCATION.X=100|LOCATION.Y=60
    |RECORD=2|OWNERINDEX=1|PINCONGLOMERATE=58|PINLENGTH=20|NAME=IN|DESIGNATOR=1|LOCATION.X=100|LOCATION.Y=100
    |RECORD=1|CURRENTPARTID=1|LOCATION.X=300
    |RECORD=34|OWNERINDEX=6|TEXT=R2|LOCATION.X=300
    |RECORD=18|IOTYPE=2|STYLE=3|WIDTH=70|HEIGHT=10|LOCATION.Y=600|NAME=In
    |RECORD=27|LOCATIONCOUNT=2|X1=-50|Y1=600|X2=0|Y2=600
    |RECORD=41|NAME=Title|TEXT=Board
    |RECORD=4|TEXT==Title|LOCATION.Y=900
    |RECORD=30|OWNERINDEX=6|LOCATION.X=100|LOCATION.Y=100|CORNER.X=110|CORNER.Y=110
    """
    let before = try SchematicDocument(data: Data(input.utf8)).schematic, ids = Array(before.nodes.ids), old = SchematicSceneBuilder.build(before)
    func edited(_ slots: [Int], _ change: (inout SchematicNode) throws -> Void) throws -> Schematic {
        var after = before
        for i in slots { var node = try #require(after.nodes[ids[i]]); try change(&node); try after.nodes.update(ids[i], to: node) }
        return after
    }
    func text(_ value: String) -> (inout SchematicNode) throws -> Void {
        { node in if case .text = node.content { node.content = .text(value) } else { node.properties["TEXT"] = value } }
    }
    for (after, patches) in [(try edited([1, 2, 3, 4, 5]) { try $0.transform(.move(dx: 1_000_000, dy: 0)) }, true),
                             (try edited([9]) { try $0.transform(.move(dx: 0, dy: 1_000_000)) }, true),
                             (try edited([3], text("22k")), true),
                             (try edited([10], text("Other")), false),
                             (try edited([7], text("R9")), false)] {  // slot 7 is in the part that owns the image: full build
        let changed = try #require(SchematicSceneBuilder.changedRecords(from: before, to: after))
        let objects = SchematicObjects(before).updating(to: after, touched: changed)
        #expect((SchematicSceneBuilder.Reuse(old, from: before, to: after, changed: changed, objects: objects) != nil) == patches)
        #if DEBUG
        WorkCount.track(before.document); defer { WorkCount.untrack(before.document) }
        #endif
        let patched = SchematicSceneBuilder.build(after, objects: objects, patching: (old, before, changed)), full = SchematicSceneBuilder.build(after)
        #if DEBUG
        #expect(WorkCount.count(.scenePatch, before.document) == (patches ? 1 : 0))
        #expect(WorkCount.count(.scene, before.document) == (patches ? 1 : 2))
        #endif
        #expect(full.objects != old.objects)
        #expect(patched.objects == full.objects)
        #expect(patched.issues.map(\.message) == full.issues.map(\.message))
        #expect(patched.issues.map(\.object) == full.issues.map(\.object))
        #expect(patched.bounds == full.bounds)
    }
}

/// Colours of every object drawn for a record; ids follow the record order below (the sheet is 0).
private func colors(_ scene: SemanticScene, _ doc: SchematicDocument, _ index: Int) throws -> Set<SceneColor> {
    let id = Array(doc.schematic.nodes.ids)[index]
    // Fill and border only; the label text keeps its own colour.
    return Set(scene.objects.filter { o in
        if case .text = o.geometry { return false }
        return o.identity == .schematic(id)
    }.compactMap(\.color))
}

@Test func schematicPortsTakeTheColourOfAHarnessTouchingEitherEnd() throws {
    let blue = SceneColor(red:0,green:0,blue:1,alpha:1), red = SceneColor(red:1,green:0,blue:0,alpha:1)
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=18|IOTYPE=2|WIDTH=70|HEIGHT=10|LOCATION.Y=0|AREACOLOR=255|COLOR=255|NAME=AtLocation
    |RECORD=218|LINEWIDTH=2|COLOR=16711680|LOCATIONCOUNT=2|X1=0|Y1=-10|X2=0|Y2=10
    |RECORD=18|IOTYPE=2|WIDTH=70|HEIGHT=10|LOCATION.Y=100|AREACOLOR=255|COLOR=255|NAME=AtOther
    |RECORD=218|LINEWIDTH=2|COLOR=16711680|LOCATIONCOUNT=2|X1=70|Y1=90|X2=70|Y2=110
    |RECORD=18|IOTYPE=2|WIDTH=70|HEIGHT=10|LOCATION.Y=200|AREACOLOR=255|COLOR=255|NAME=Plain
    |RECORD=27|COLOR=16711680|LOCATIONCOUNT=2|X1=0|Y1=190|X2=0|Y2=210
    |RECORD=18|IOTYPE=2|WIDTH=70|HEIGHT=10|LOCATION.Y=300|AREACOLOR=255|COLOR=255|HARNESSTYPE=Power|NAME=Unconnected
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    #expect(try colors(scene,doc,1) == [blue], "harness at the location end")
    #expect(try colors(scene,doc,3) == [blue], "harness at the other end")
    #expect(try colors(scene,doc,5) == [red], "a plain wire keeps stored colours")
    // A harness port touching no harness line takes Altium's default harness colour.
    let unconnected = try colors(scene,doc,7)
    #expect(unconnected.count == 1 && unconnected != [red] && unconnected != [blue], "\(unconnected)")
}

@Test func schematicHarnessLinesAreHalfAsFatAsBusesAndAPortFollowsAColourEdit() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=27|LINEWIDTH=2|LOCATIONCOUNT=2|X1=0|Y1=0|X2=100|Y2=0
    |RECORD=26|LINEWIDTH=2|LOCATIONCOUNT=2|X1=0|Y1=100|X2=100|Y2=100
    |RECORD=218|LINEWIDTH=2|COLOR=16711680|LOCATIONCOUNT=2|X1=0|Y1=200|X2=100|Y2=200
    |RECORD=18|IOTYPE=2|WIDTH=70|HEIGHT=10|LOCATION.Y=200|AREACOLOR=255|COLOR=255|NAME=P
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
    func width(_ i: Int) throws -> Double {
        let id = Array(doc.schematic.nodes.ids)[i]
        let o = try #require(scene.objects.first { $0.identity == .schematic(id) })
        guard case let .track(_,_,w) = o.geometry else { Issue.record("not a track"); return 0 }
        return w
    }
    let wire = try width(1)
    #expect(try width(2) == wire*4 && width(3) == wire*2)
    // A plain colour edit of the harness: the patched scene equals a full build and the port shows the new colour.
    var edited = doc.schematic, id = Array(edited.nodes.ids)[3]
    var node = try #require(edited.nodes[id]); node.color = 65280
    edited.nodes = edited.nodes.forked(); try edited.nodes.update(id, to: node)
    let full = SchematicSceneBuilder.build(edited)
    let patched = SchematicSceneBuilder.build(edited, patching: (scene, doc.schematic, [id]))
    #expect(patched.objects == full.objects)
    let green = SceneColor(red:0,green:1,blue:0,alpha:1)
    #expect(try colors(full,doc,4) == [green])
}
