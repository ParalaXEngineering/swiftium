import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import Testing

/// DF-213: `SchematicPicker.candidates` through the grid index equals the linear scan (order included) on a sheet with
/// overlapping parts, a note, text and wires, for points on, near and far from shapes and several tolerances.
@Test func indexedCandidatesEqualTheLinearScan() throws {
    var lines = [
        "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0",
        "|RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial",
        "|RECORD=1|LOCATION.X=100|LOCATION.Y=100|UNIQUEID=AAAAAAAA",
        "|RECORD=14|OWNERINDEX=1|LOCATION.X=100|LOCATION.Y=100|CORNER.X=200|CORNER.Y=200",
        "|RECORD=14|OWNERINDEX=1|LOCATION.X=150|LOCATION.Y=150|CORNER.X=250|CORNER.Y=250",
        "|RECORD=209|LOCATION.X=300|LOCATION.Y=300|CORNER.X=380|CORNER.Y=360|TEXT=note",
        "|RECORD=27|LOCATIONCOUNT=2|X1=0|Y1=500|X2=900|Y2=500",
    ]
    for i in 0..<40 {
        lines.append("|RECORD=25|LOCATION.X=\(20 * i)|LOCATION.Y=\(40 + 7 * i % 90)|TEXT=N\(i)")
        lines.append("|RECORD=27|LOCATIONCOUNT=2|X1=\(15 * i)|Y1=\(10 * i)|X2=\(15 * i + 60)|Y2=\(10 * i)")
    }
    let sheet = try SchematicDocument(data: Data(lines.joined(separator: "\n").utf8)).schematic
    let scene = SchematicSceneBuilder.build(sheet), index = SchematicPicker.Index(scene)
    var checked = 0
    for tolerance in [0.0, 1_000, 10_000, 400_000, 5_000_000] {
        for x in stride(from: -50.0, through: 1000, by: 25) {
            for y in stride(from: -50.0, through: 600, by: 25) {
                let point = ScenePoint(x: x * 100_000, y: y * 100_000)
                #expect(SchematicPicker.candidates(scene, sheet: sheet, at: point, tolerance: tolerance, index: index)
                        == SchematicPicker.candidates(scene, sheet: sheet, at: point, tolerance: tolerance))
                checked += 1
            }
        }
    }
    #expect(checked > 1000 && !SchematicPicker.candidates(scene, sheet: sheet, at: .init(x: 15_000_000, y: 15_000_000), tolerance: 10_000, index: index).isEmpty)
    // An empty scene has an index too.
    let none = SchematicSceneBuilder.build(Schematic())
    #expect(SchematicPicker.candidates(none, sheet: Schematic(), at: .init(x: 0, y: 0), tolerance: 1, index: .init(none)).isEmpty)
}

private func pickingSheet() throws -> (Schematic, PCBScene) {
    let lines = [
        "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0",
        "|RECORD=31|FONTIDCOUNT=1|SIZE1=10|FONTNAME1=Arial",
        "|RECORD=1|LOCATION.X=100|LOCATION.Y=100|UNIQUEID=AAAAAAAA",
        "|RECORD=14|OWNERINDEX=1|LOCATION.X=100|LOCATION.Y=100|CORNER.X=200|CORNER.Y=200",
    ]
    let sheet = try SchematicDocument(data: Data(lines.joined(separator: "\n").utf8)).schematic
    return (sheet, SchematicSceneBuilder.build(sheet))
}

private func clone(_ o: PCBSceneObject, _ g: SceneGeometry) -> PCBSceneObject { var c = o; c.geometry = g; return c }

/// DF-213 review: a box ending just below a cell edge is found from a query that starts in the next cell.
@Test func indexedCandidatesSurviveCellEdgeRounding() throws {
    let (sheet, base) = try pickingSheet()
    let o = try #require(base.objects.first { $0.identity.schematic != nil })
    var scene = base
    scene.objects = [clone(o, .track(start: .init(x: 0.2, y: 0.5), end: .init(x: 1.0.nextDown, y: 0.5), width: 0)),
                     clone(o, .track(start: .init(x: 20, y: 20), end: .init(x: 30, y: 30), width: 0))]
    let index = SchematicPicker.Index(scene)
    for x in [1.0, 1.0.nextUp, 2.0, 2.0.nextDown] {
        let point = ScenePoint(x: x, y: 0.5)
        #expect(SchematicPicker.candidates(scene, sheet: sheet, at: point, tolerance: 1, index: index)
                == SchematicPicker.candidates(scene, sheet: sheet, at: point, tolerance: 1))
    }
}

/// DF-213 review: an object with a non-finite box builds an index without trapping and queries still equal the linear scan.
@Test func indexWithNonFiniteBoxesEqualsTheLinearScan() throws {
    let (sheet, base) = try pickingSheet()
    let o = try #require(base.objects.first { $0.identity.schematic != nil })
    var scene = base
    scene.objects = [clone(o, .track(start: .init(x: 0, y: 0), end: .init(x: 10, y: 10), width: 0)),
                     clone(o, .track(start: .init(x: 0, y: 0), end: .init(x: .infinity, y: 5), width: 0)),
                     clone(o, .track(start: .init(x: .nan, y: 0), end: .init(x: 3, y: 3), width: 0)),
                     clone(o, .track(start: .init(x: -1e308, y: 0), end: .init(x: 1e308, y: 5), width: 0))]
    let index = SchematicPicker.Index(scene)
    for point in [ScenePoint(x: 5, y: 5), .init(x: 100, y: 100), .init(x: 0, y: 0)] {
        #expect(SchematicPicker.candidates(scene, sheet: sheet, at: point, tolerance: 1, index: index)
                == SchematicPicker.candidates(scene, sheet: sheet, at: point, tolerance: 1))
    }
}
