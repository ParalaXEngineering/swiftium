import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumTestSupport
import Testing

/// Two sheet-local nets named D0 probed one after the other never share a cached tile image.
@Test func sameNamedNetsGetTheirOwnTileImages() throws {
    func sheet(_ uid: String) throws -> SheetConnectivity {
        let records = ["|RECORD=31", "|RECORD=1|UNIQUEID=\(uid)", "|RECORD=34|OWNERINDEX=1|TEXT=R1",
                       "|RECORD=2|OWNERINDEX=1|LOCATION.X=90|LOCATION.Y=100|PINLENGTH=10|DESIGNATOR=1",
                       "|RECORD=27|LOCATIONCOUNT=2|X1=100|Y1=100|X2=150|Y2=100", "|RECORD=25|TEXT=D0|LOCATION.X=120|LOCATION.Y=100"]
        let text = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=\(records.count - 1)\n" + records.joined(separator: "\n") + "\n"
        return SheetConnectivity(try SchematicDocument(data: Data(text.utf8)).schematic)
    }
    var options = CompiledProject.Options(); options.scope = .hierarchical
    let project = CompiledProject(sheets: [("A.SchDoc", try sheet("AAAAAAAA")), ("B.SchDoc", try sheet("BBBBBBBB"))], options: options)
    let probes = project.nets.indices.filter { project.nets[$0].name == "D0" }.compactMap { project.probe(net: project.netKey($0)) }
    #expect(probes.count == 2 && probes[0].key != probes[1].key)
    let keys = probes.map { $0.tileKey(scene: "pcb", tile: "layer:1", width: 100, height: 100) }
    #expect(keys[0] != keys[1])
}
