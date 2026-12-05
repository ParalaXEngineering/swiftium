import Foundation
import Testing
import SwiftiumModel
import AltiumFormats
@testable import SwiftiumDerived

private func close(_ a: ScenePoint, _ b: ScenePoint) -> Bool { abs(a.x - b.x) < 1e-6 && abs(a.y - b.y) < 1e-6 }

@Test func curvesPassThroughTheirDefiningPoints() {
    let chain = SchematicCurves.bezier([.init(x: 0, y: 0), .init(x: 1, y: 3), .init(x: 4, y: 3), .init(x: 5, y: 0), .init(x: 6, y: -3), .init(x: 9, y: -3), .init(x: 10, y: 0), .init(x: 12, y: 0)])
    // Two cubics of 16 lines each, then the leftover point joined straight.
    #expect(chain.count == 34 && close(chain[16], .init(x: 5, y: 0)) && close(chain[32], .init(x: 10, y: 0)) && close(chain[33], .init(x: 12, y: 0)))
    #expect(close(chain[8], .init(x: 2.5, y: 2.25))) // t = 0.5: (a + 3b + 3c + d) / 8
    // The geometric angle is measured on the ellipse: 45 degrees lies on the diagonal.
    let p = SchematicCurves.ellipsePoint(center: .init(x: 0, y: 0), radiusX: 200, radiusY: 100, degrees: 45)
    #expect(abs(p.x - p.y) < 1e-9 && abs(p.x * p.x / 40_000 + p.y * p.y / 10_000 - 1) < 1e-9)
    let arc = SchematicCurves.ellipticalArc(center: .init(x: 0, y: 0), radiusX: 200, radiusY: 100, start: 270, end: 90)
    #expect(close(arc.first!, .init(x: 0, y: -100)) && close(arc.last!, .init(x: 0, y: 100)) && arc.allSatisfy { $0.x >= -1e-9 })
    let round = SchematicCurves.roundedRectangle(.init(x: 10, y: 6), .init(x: 0, y: 0), radiusX: 2, radiusY: 50)
    #expect(round.count == 36 && round.allSatisfy { (0...10).contains($0.x) && (0...6).contains($0.y) } && round.contains { close($0, .init(x: 8, y: 0)) })
}

@Test func drawingRecordsRenderWithoutIssues() throws {
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial
    |RECORD=5|LOCATIONCOUNT=4|X1=0|Y1=0|X2=10|Y2=30|X3=40|Y3=30|X4=50|Y4=0|COLOR=255
    |RECORD=9|LOCATION.X=100|LOCATION.Y=100|RADIUS=20|STARTANGLE=0|ENDANGLE=90|ISSOLID=T|AREACOLOR=128|COLOR=128
    |RECORD=10|LOCATION.X=0|LOCATION.Y=100|CORNER.X=60|CORNER.Y=140|CORNERXRADIUS=20|CORNERYRADIUS=20|ISSOLID=T
    |RECORD=11|LOCATION.X=200|LOCATION.Y=0|RADIUS=40|SECONDARYRADIUS=20|STARTANGLE=0|ENDANGLE=180
    """
    let sheet = try SchematicDocument(data: Data(input.utf8)).schematic, built = SchematicSceneBuilder.build(sheet)
    #expect(!built.issues.contains { $0.object != nil }, "\(built.issues.map(\.message))")
    for id in sheet.drawingOrder.dropFirst() {
        let mine = built.objects.filter { $0.identity == .schematic(id) }
        #expect(!mine.isEmpty, "\(sheet.nodes[id]!.recordKind) draws nothing")
        if [9, 10].contains(sheet.nodes[id]!.recordKind) { #expect(mine.contains { if case .polygon = $0.geometry { true } else { false } }) }
    }
}

@Test func extremeFiniteAnglesStayFinite() throws {
    let arc = SchematicCurves.ellipticalArc(center: .init(x: 0, y: 0), radiusX: 200, radiusY: 100, start: -1e308, end: 1e308)
    #expect(!arc.isEmpty && arc.allSatisfy { $0.x.isFinite && $0.y.isFinite })
    #expect(SchematicCurves.ellipticalArc(center: .init(x: 0, y: 0), radiusX: 1, radiusY: 1, start: .nan, end: 90).isEmpty)
    let input = """
    |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
    |RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial
    |RECORD=9|LOCATION.X=100|LOCATION.Y=100|RADIUS=20|STARTANGLE=-1E308|ENDANGLE=1E308|ISSOLID=T
    |RECORD=11|LOCATION.X=200|LOCATION.Y=0|RADIUS=40|SECONDARYRADIUS=20|STARTANGLE=-1E308|ENDANGLE=1E308
    """
    let built = SchematicSceneBuilder.build(try SchematicDocument(data: Data(input.utf8)).schematic)
    #expect(built.objects.count >= 2)
}
