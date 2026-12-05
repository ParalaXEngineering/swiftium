import Foundation
import Testing
import CoreText
import AltiumFormats
import SwiftiumModel
@testable import SwiftiumDerived

@Test func schematicOverbarsDecodeMixedRunsAndPreserveLiteralSlashes() {
    let mixed = SchematicOverbar.decode("A12/B\\C\\ / R\\E\\SET")
    #expect(mixed.text == "A12/BC / RESET")
    #expect(mixed.ranges == [4..<6,9..<11])
    #expect(SchematicOverbar.decode("\\RESET").text == "\\RESET")
    #expect(SchematicOverbar.decode("A\\\\B").text == "A\\\\B")
    #expect(SchematicOverbar.decode("😀\\A\\").ranges == [0..<3])
}

@Test func schematicOverbarsUseMeasuredAdvanceAndTextTransform() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Times New Roman
    |RECORD=2|PINCONGLOMERATE=8|PINLENGTH=30|NAME=A12/B\\C\\|DESIGNATOR=1
    |RECORD=4|TEXT=C:\\source\\sheet|FONTID=1
    |RECORD=41|TEXT=C:\\source\\sheet|FONTID=1
    """
    let data = Data(input.utf8), document = try SchematicDocument(data:data)
    let scene = SchematicSceneBuilder.build(document.schematic), ids = Array(document.schematic.nodes.ids)
    let pin = scene.objects.filter { $0.identity == .schematic(ids[1]) }
    let label = try #require(pin.compactMap { if case let .text(t) = $0.geometry { t } else { nil } }.first)
    #expect(label.text == "A12/BC")
    #expect(document.schematic.nodes[ids[1]]?.properties["NAME"] == "A12/B\\C\\")
    #expect(document.originalData == data)
    #expect(scene.objects.filter { if case let .text(t) = $0.geometry { t.text == "C:\\source\\sheet" } else { false } }.count == 2)
    let line = label.coreTextLine(pixelHeight:label.height)
    let expected = CTLineGetOffsetForStringIndex(line,6,nil)-CTLineGetOffsetForStringIndex(line,4,nil)
    for rotation in [0.0,90,180,270] {
        for mirrored in [false,true] {
            var transformed = label; transformed.rotation = rotation; transformed.mirrored = mirrored
            let bar = try #require(SchematicOverbar.geometry(transformed,ranges:[4..<6]).first)
            guard case let .track(a,b,_) = bar else { Issue.record("Expected overbar track"); return }
            #expect(abs(hypot(b.x-a.x,b.y-a.y)-expected)<0.000001)
            #expect(abs((b.x-a.x)-expected*cos(rotation * .pi/180)*(mirrored ? -1:1))<0.000001)
            #expect(abs((b.y-a.y)-expected*sin(rotation * .pi/180)*(mirrored ? -1:1))<0.000001)
        }
    }
}

@Test func schematicBidirectionalPinsKeepBubbleAndTwoTrianglesInEveryOrientation() throws {
    for orientation in 0..<4 {
        let input = """
        |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
        |RECORD=31
        |RECORD=2|PINCONGLOMERATE=\(orientation)|PINLENGTH=30|SYMBOL_OUTEREDGE=1|ELECTRICAL=1
        |RECORD=2|PINCONGLOMERATE=\(orientation)|PINLENGTH=30|ELECTRICAL=1
        """
        let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic)
        let ids = Array(doc.schematic.nodes.ids), angle = Double(orientation) * .pi/2
        for (index,offset) in [(1,6.0),(2,0.0)] {
            let objects = scene.objects.filter { $0.identity == .schematic(ids[index]) }
            let triangles = objects.compactMap { if case let .polygon(contours,_) = $0.geometry { contours[0] } else { nil } }
            #expect(triangles.count == 2)
            for (triangle,xs) in zip(triangles,[[offset,offset+6,offset+6],[offset+7,offset+13,offset+7]]) {
                for (point,x) in zip(triangle,xs) { #expect(abs(point.x*cos(angle)+point.y*sin(angle)-x*100000)<0.000001) }
            }
            let circles = objects.filter { if case .arc = $0.geometry { true } else { false } }
            #expect(circles.count == (index == 1 ? 1:0))
        }
    }
}

/// Editor-ux F6: a pin's custom name and designator settings place, turn, size and colour its texts.
@Test func schematicPinCustomTextUsesItsPositionFontAndColour() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31|FONTIDCOUNT=2|SIZE1=10|FONTNAME1=Times New Roman|SIZE2=8|FONTNAME2=Courier New
    |RECORD=2|PINCONGLOMERATE=24|PINLENGTH=30|LOCATION.X=100|LOCATION.Y=200|NAME=EN|DESIGNATOR=7|PINNAME_POSITIONCONGLOMERATE=17|NAME_CUSTOMPOSITION_MARGIN=5|NAME_CUSTOMFONTID=2|NAME_CUSTOMCOLOR=255|PINDESIGNATOR_POSITIONCONGLOMERATE=5|DESIGNATOR_CUSTOMPOSITION_MARGIN=10
    |RECORD=2|PINCONGLOMERATE=24|PINLENGTH=30|LOCATION.X=100|LOCATION.Y=300|NAME=EN|DESIGNATOR=7
    |RECORD=2|PINCONGLOMERATE=27|PINLENGTH=20|LOCATION.X=100|LOCATION.Y=400|NAME=EN|DESIGNATOR=7
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic), ids = Array(doc.schematic.nodes.ids)
    func texts(_ index: Int) -> [String: (SceneText, SceneColor?)] {
        Dictionary(uniqueKeysWithValues: scene.objects.filter { $0.identity == .schematic(ids[index]) }.compactMap { object in
            if case let .text(t) = object.geometry { (t.text, (t, object.color)) } else { nil } })
    }
    let custom = texts(1), standard = texts(2), down = texts(3)
    let name = try #require(custom["EN"]), designator = try #require(custom["7"])
    // The name: 5 units into the body, ending there, in font 2 (8 units) and red.
    #expect(name.0.anchor == ScenePoint(x:95*100_000,y:200*100_000) && name.0.justification == 5 && name.0.rotation == 0)
    #expect(name.0.font == "Courier New" && name.0.height == 8*100_000 && name.1?.red == 1 && name.1?.blue == 0)
    // The designator: 10 units out along the pin, a quarter turn from it, running away from the body; standard font and colour.
    #expect(designator.0.anchor == ScenePoint(x:110*100_000,y:200*100_000) && designator.0.rotation == 90 && designator.0.justification == 7)
    #expect(designator.0.height == 10*100_000 && designator.1 == standard["7"]?.1)
    // Without custom settings, Altium's PDF placement: the name 7 units into the body, centred on the pin line; the
    // designator from 8 units out, its cell bottom on the line, whatever the pin length; both in font 1 (10 units).
    #expect(standard["EN"]?.0.anchor == ScenePoint(x:93*100_000,y:300*100_000) && standard["EN"]?.0.justification == 5 && standard["EN"]?.0.height == 10*100_000)
    #expect(standard["7"]?.0.anchor == ScenePoint(x:108*100_000,y:300*100_000) && standard["7"]?.0.justification == 0 && standard["7"]?.0.rotation == 0)
    // A pin pointing down: both texts read upwards, the designator ending 8 units below the body edge, left of the pin.
    #expect(down["EN"]?.0.anchor == ScenePoint(x:100*100_000,y:407*100_000) && down["EN"]?.0.justification == 3 && down["EN"]?.0.rotation == 90)
    #expect(down["7"]?.0.anchor == ScenePoint(x:100*100_000,y:392*100_000) && down["7"]?.0.justification == 2 && down["7"]?.0.rotation == 90)
}

/// Editor-ux F6 review: the decorations the SchLib properties offer are drawn: a pin's inside, outside edge and outside IEEE
/// glyphs, polyline end shapes and a rectangle's line style.
@Test func schematicOfferedPinGlyphsLineEndsAndRectangleStylesAreDrawn() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31
    |RECORD=2|PINCONGLOMERATE=0|PINLENGTH=30|LOCATION.X=100|LOCATION.Y=200|SYMBOL_INSIDE=10|SYMBOL_OUTEREDGE=4|SYMBOL_OUTSIDE=6
    |RECORD=6|LOCATIONCOUNT=2|X1=0|Y1=0|X2=100|Y2=0|STARTLINESHAPE=5|ENDLINESHAPE=2|LINESHAPESIZE=1
    |RECORD=14|LOCATION.X=0|LOCATION.Y=0|CORNER.X=100|CORNER.Y=50|LINESTYLEEXT=1
    """
    let doc = try SchematicDocument(data:Data(input.utf8)), scene = SchematicSceneBuilder.build(doc.schematic), ids = Array(doc.schematic.nodes.ids)
    let issues = scene.issues.filter { $0.object != nil }
    #expect(issues.isEmpty, "\(issues.map(\.message))")
    func objects(_ index: Int) -> [SceneGeometry] { scene.objects.filter { $0.identity == .schematic(ids[index]) }.map(\.geometry) }
    func tracks(_ index: Int) -> [[ScenePoint]] { objects(index).compactMap { if case let .track(a,b,_) = $0 { [a,b] } else { nil } } }
    func at(_ x: Double,_ y: Double) -> ScenePoint { .init(x:x*100_000,y:y*100_000) }
    // HiZ: a triangle inside the body; active low input on the edge; not-logic cross outside, all in pin units from (100, 200).
    for edge in [[at(94.5,201.5),at(98.5,201.5)],[at(98.5,201.5),at(96.5,198.5)],[at(100,200),at(100,202)],[at(100,202),at(106,200)],[at(101,198),at(105,202)]] {
        #expect(tracks(1).contains(edge), "\(edge)")
    }
    // A solid arrow 5 units long (2 per size step plus the 1 unit line width) at the end, a circle at the start.
    let polygons = objects(2).compactMap { if case let .polygon(contours,_) = $0 { contours[0] } else { nil } }
    #expect(polygons == [[at(95,2.5),at(100,0),at(95,-2.5)]])
    #expect(objects(2).contains { if case let .pad(center,size,_,1,_) = $0 { center == at(0,0) && size == at(5,5) } else { false } })
    // Dashed: 40 mil dashes every 80 mil round the 300 unit outline (a dash across the last corner in two pieces).
    #expect(tracks(3).count == 39 && tracks(3).allSatisfy { hypot($0[1].x-$0[0].x,$0[1].y-$0[0].y) <= 400_000.5 })
}

@Test func pinParameterDrawsOnlyWhenVisible() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Times New Roman
    |RECORD=2|PINCONGLOMERATE=0|PINLENGTH=30|LOCATION.X=100|LOCATION.Y=200
    |RECORD=41|OWNERINDEX=1|NAME=Shown|TEXT=PINSHOWN|LOCATION.X=120|LOCATION.Y=210|FONTID=1
    |RECORD=41|OWNERINDEX=1|NAME=Hidden|TEXT=PINHIDDEN|ISHIDDEN=T|LOCATION.X=120|LOCATION.Y=220|FONTID=1
    """
    let scene = SchematicSceneBuilder.build(try SchematicDocument(data:Data(input.utf8)).schematic)
    let texts = scene.objects.compactMap { if case let .text(t) = $0.geometry { t.text } else { nil } }
    #expect(texts.contains("PINSHOWN"))
    #expect(!texts.contains("PINHIDDEN"))
    // A visible parameter on a hidden pin (PINCONGLOMERATE bit 4) is not drawn either.
    let hiddenPin = input.replacingOccurrences(of: "PINCONGLOMERATE=0", with: "PINCONGLOMERATE=4")
    let hidden = SchematicSceneBuilder.build(try SchematicDocument(data:Data(hiddenPin.utf8)).schematic)
    #expect(!hidden.objects.contains { if case let .text(t) = $0.geometry { t.text == "PINSHOWN" } else { false } })
}
