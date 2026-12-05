import Foundation
import SwiftiumModel
import Testing
@testable import SwiftiumDerived

/// What a colour override paints (wires, buses, junctions, bus entries on them) and the objects of a bus by name.
struct ColourOverrideTests {
    @Test func aColourPaintsOnlyLinesJunctionsAndEntriesOnThem() throws {
        var sheet = TestSheet()
        sheet.part("J1", "TOPPART1", pins: [("1", 0, 0)])
        sheet.wire((0, 0), (100, 0))
        sheet.wire((0, 100), (100, 100), record: 26)
        sheet.add("|RECORD=29|LOCATION.X=50|LOCATION.Y=0")
        sheet.add("|RECORD=25|TEXT=SIG|LOCATION.X=10|LOCATION.Y=0")
        sheet.add("|RECORD=18|NAME=SIG|LOCATION.X=100|LOCATION.Y=0|WIDTH=20")
        sheet.add("|RECORD=37|LOCATION.X=90|LOCATION.Y=90|CORNER.X=100|CORNER.Y=100")   // on the bus
        sheet.add("|RECORD=37|LOCATION.X=500|LOCATION.Y=500|CORNER.X=510|CORNER.Y=510") // on nothing
        let schematic = try sheet.schematic()
        func ids(_ record: SchematicRecord) -> [SchematicNodeID] { schematic.nodes.ids.filter { schematic.nodes[$0]?.record == record } }
        let (wire, bus, junction, label, port, pin, entries) = (ids(.wire), ids(.bus), ids(.junction), ids(.netLabel), ids(.port), ids(.pin), ids(.busEntry))
        #expect([wire, bus, junction, label, port, pin].allSatisfy { $0.count == 1 } && entries.count == 2)
        let everything = Set(schematic.nodes.ids).subtracting(entries)
        #expect(SheetConnectivity.coloured(everything, in: schematic) == Set(wire + bus + junction + [entries[0]]))
        // Entries follow the kept lines: none without them.
        #expect(SheetConnectivity.coloured(Set(label + port + pin), in: schematic).isEmpty)
        #expect(SheetConnectivity.coloured(Set(wire), in: schematic) == Set(wire))
    }

    @Test func aGroupHoldsItsOwnSheetsLines() throws {
        var top = TestSheet(), other = TestSheet()
        for i in 0..<2 {
            var sheet = i == 0 ? top : other
            sheet.wire((0, 100), (100, 100), record: 26); sheet.add("|RECORD=25|TEXT=D[0..1]|LOCATION.X=50|LOCATION.Y=100")
            sheet.part("R\(i)", "PART000\(i)", pins: [("1", 0, 200), ("2", 0, 300)])
            sheet.wire((0, 200), (40, 200)); sheet.add("|RECORD=25|TEXT=D0|LOCATION.X=20|LOCATION.Y=200")
            sheet.wire((0, 300), (40, 300)); sheet.add("|RECORD=25|TEXT=D1|LOCATION.X=20|LOCATION.Y=300")
            if i == 0 { top = sheet } else { other = sheet }
        }
        let topSheet = try top.connectivity()
        let project = CompiledProject(sheets: [("Top.SchDoc", topSheet), ("Other.SchDoc", try other.connectivity())], options: .init())
        let line = try #require(topSheet.groups.first { $0.layer == .bus }?.wires.first)
        #expect(project.objects(ofGroup: "d[0..1]", onSheet: "Top.SchDoc").contains(line))
        #expect(project.objects(ofGroup: "D[0..1]", onSheet: "Other.SchDoc").isDisjoint(with: project.objects(ofGroup: "D[0..1]", onSheet: "Top.SchDoc")))
        #expect(project.objects(ofGroup: "NOPE", onSheet: "Top.SchDoc").isEmpty)
        #expect(project.probe(group: "D[0..1]")?.group == "D[0..1]")
    }
}
