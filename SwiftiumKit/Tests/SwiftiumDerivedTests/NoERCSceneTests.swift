import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumDerived
import Testing

@Suite struct NoERCSceneTests {
    @Test(arguments: ["Thin Cross", "Small Cross", "Thick Cross", "Checkbox", "Triangle", "Unknown"])
    func symbolsProduceColoredPaths(symbol: String) throws {
        let document = try SchematicDocument(data: Data(("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0\n|RECORD=31\n|RECORD=22|LOCATION.X=100|LOCATION.Y=100|COLOR=197121|SYMBOL=" + symbol + "\n").utf8))
        let scene = SchematicSceneBuilder.build(document.schematic), id = document.schematic.drawingOrder[1]
        let objects = scene.objects.filter { $0.identity.schematic == id }
        #expect(!objects.isEmpty)
        #expect(objects.allSatisfy {
            guard case let .track(start, end, width) = $0.geometry else { return false }
            return start != end && width == (symbol == "Thick Cross" ? 40000 : 10000)
        })
        #expect(objects.allSatisfy { $0.color == .init(red: 1.0/255, green: 2.0/255, blue: 3.0/255) })
        let bounds = objects.reduce(SceneBounds.empty) { partial, object in
            var result = partial
            if case let .track(start, end, _) = object.geometry { result.include(start); result.include(end) }
            return result
        }
        #expect(bounds.width == (symbol == "Small Cross" ? 400000 : 800000))
        #expect(objects.count == (symbol == "Checkbox" ? 6 : symbol == "Triangle" ? 3 : 2))
    }
    @Test(arguments: ["Checkbox", "Triangle"], [0, 1, 2, 3])
    func asymmetricSymbolsFollowOrientation(symbol: String, orientation: Int) throws {
        let input = """
        |HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0
        |RECORD=31
        |RECORD=22|LOCATION.X=100|LOCATION.Y=200|SYMBOL=\(symbol)|ORIENTATION=\(orientation)
        """
        let document = try SchematicDocument(data: Data(input.utf8)), id = document.schematic.drawingOrder[1]
        let objects = SchematicSceneBuilder.build(document.schematic).objects.filter { $0.identity.schematic == id }
        let vertices = objects.flatMap { object -> [ScenePoint] in
            guard case let .track(start, end, _) = object.geometry else { return [] }
            return [start, end]
        }
        let local: [(Double, Double)] = symbol == "Triangle"
            ? [(-4,-4),(4,-4),(4,-4),(0,4),(0,4),(-4,-4)]
            : [(-4,-4),(4,-4),(4,-4),(4,4),(4,4),(-4,4),(-4,4),(-4,-4),(-3,0),(-1,-2),(-1,-2),(3,3)]
        #expect(vertices.count == local.count)
        for (vertex, (x, y)) in zip(vertices, local) {
            let (dx, dy): (Double, Double) = switch orientation {
            case 1: (-y, x)
            case 2: (-x, -y)
            case 3: (y, -x)
            default: (x, y)
            }
            #expect(abs(vertex.x - (100+dx)*100000) < 0.000001)
            #expect(abs(vertex.y - (200+dy)*100000) < 0.000001)
        }
    }
    @Test func singlePinNetSuppressionByName() throws {
        var sheet = TestSheet(); sheet.part("R1", "AAAAAAAA", pins: [("1", 100, 100)])
        sheet.wire((100, 100), (200, 100))
        var options = CompiledProject.Options(); options.ercErrorLevels["Type59"] = 1
        func compile(_ sheet: TestSheet) throws -> CompiledProject { CompiledProject(sheets: [("S", try sheet.connectivity())], options: options) }
        #expect(try compile(sheet).violations.contains { $0.kind == "Nets with only one pin" && $0.severity == .warning })
        sheet.add("|RECORD=22|LOCATION.X=100|LOCATION.Y=100|SUPPRESSALL=F|ERRORKINDSETTOSUPPRESS=\"Nets with only one pin\"")
        #expect(try compile(sheet).violations.allSatisfy { $0.kind != "Nets with only one pin" })
    }
}
