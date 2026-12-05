import Foundation
import Testing
import SwiftiumModel
import SwiftiumTestSupport
import AltiumFormats

private func ownershipBlock(_ text: String) -> [UInt8] {
    let bytes = Array(text.utf8) + [0]
    return (0..<4).map { UInt8(truncatingIfNeeded: bytes.count >> (8 * $0)) } + bytes
}
private func ownershipFixture(_ parents: [Int], library: Bool) throws -> (Schematic, [SchematicProblem]) {
    let records = parents.map { "|RECORD=39|OWNERINDEX=\($0)" }
    if library {
        let data = Data(TestCFB([
            ("FileHeader", ownershipBlock("|HEADER=Protel for Windows - Schematic Library Editor Binary File Version 5.0|COMPCOUNT=1|LIBREF0=Foo")),
            ("Foo/Data", (["|RECORD=1|LIBREFERENCE=Foo|PARTCOUNT=2"] + records).flatMap(ownershipBlock))
        ]).bytes)
        let symbol = try SchematicLibrary(data:data).symbol(named:"Foo")
        return (symbol.schematic,symbol.problems)
    }
    let data = Data(([
        "|HEADER=Protel for Windows - Schematic Capture ASCII File Version 5.0",
        "|RECORD=31"
    ] + records).joined(separator:"\n").utf8)
    let document = try SchematicDocument(data:data)
    #expect(document.preservingData() == data)
    return (document.schematic,document.problems)
}

@Test(arguments: [false,true]) func ownershipLongChainsAndCycles(library: Bool) throws {
    let count = library ? 1_500 : 20_000 // TestCFB has one FAT sector.
    for forward in [false,true] {
        let parents = (1...count).map { forward ? ($0 == count ? 0 : $0+1) : $0-1 }
        let (schematic,problems) = try ownershipFixture(parents,library:library)
        #expect(problems.isEmpty)
        #expect(schematic.nodes.count == count+1)
        for i in [1,count/2,count] {
            #expect(schematic.nodes[ID(schematic.document,UInt32(i))!]?.parent?.slot == UInt32(parents[i-1]))
        }
    }
    // A tail enters a cycle, another component has its own cycle, and a sibling joins the repaired chain.
    let (schematic,problems) = try ownershipFixture([2,3,2,5,4,1],library:library)
    #expect(problems.count == 2)
    #expect(problems.allSatisfy { $0.message.contains("Owner cycle removed") })
    for (index,parent) in [1:2,3:2,5:4,6:1] {
        #expect(schematic.nodes[ID(schematic.document,UInt32(index))!]?.parent?.slot == UInt32(parent))
    }
    for index in [2,4] { #expect(schematic.nodes[ID(schematic.document,UInt32(index))!]?.parent == nil) }
}
