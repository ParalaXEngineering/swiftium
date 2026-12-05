import Foundation
import Testing
import SwiftiumModel
import SwiftiumTestSupport
@testable import AltiumFormats

private func le(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> ($0*8)) } }
private func prop(_ t: String) -> [UInt8] { let b = Array(t.data(using: .windowsCP1252)!)+[0]; return le(b.count)+b }
private func nameBlock(_ t: String) -> [UInt8] { let b = Array(t.data(using: .windowsCP1252)!); return le(b.count+1)+[UInt8(b.count)]+b }

private func schLib(refs: [String], storages: [String]) -> Data {
    let header = "|HEADER=Protel for Windows - Schematic Library Editor Binary File Version 5.0|COMPCOUNT=\(refs.count)"
        + refs.enumerated().map { "|LIBREF\($0)=\($1)|COMPDESCR\($0)=d" }.joined()
    return Data(TestCFB([("FileHeader",prop(header))] + storages.map { ($0+"/Data",prop("|RECORD=1|LIBREFERENCE=\($0)")) }).bytes)
}
private func pcbLib(names: [String], storages: [String]) -> Data {
    var streams: [(path: String, bytes: [UInt8])] = [("FileHeader",le(27)+[27]+Array("PCB 6.0 Binary Library File".utf8)),
        ("Library/Data",prop("|KIND=Protel_Advanced_PCB_Library")+le(names.count)+names.flatMap(nameBlock))]
    for s in storages { streams += [(s+"/Data",nameBlock(s)),(s+"/Parameters",prop("|PATTERN=\(s)|DESCRIPTION=d"))] }
    return Data(TestCFB(streams).bytes)
}

@Test func libraryListingStorageMatchingIsCaseInsensitiveAndFlagsAmbiguity() throws {
    let sch = try SchematicLibrary(data: schLib(refs: ["RÉSISTANCE","ABC","ONLY"], storages: ["Résistance","abc","ABC","only"]))
    #expect(sch.items[0].storage == "Résistance")
    #expect(sch.items[1].storage == nil); #expect(sch.items[1].issue != nil)
    #expect(sch.items[2].storage == "only")
    let pcb = try PcbLibrary(data: pcbLib(names: ["RÉSISTANCE","ABC"], storages: ["Résistance","abc","ABC"]))
    #expect(pcb.items[0].storage == "Résistance")
    #expect(pcb.items[1].storage == nil); #expect(pcb.items[1].issue == "Ambiguous footprint storage")
}

@Test func libraryListingScalesLinearlyWith2000Items() throws {
    let n = 2000, names = (0..<n).map { "Item\($0)" }
    let schData = schLib(refs: names, storages: names), pcbData = pcbLib(names: names, storages: names)
    let clock = ContinuousClock()
    var sch: SchematicLibrary?, pcb: PcbLibrary?
    let s = try clock.measure { sch = try SchematicLibrary(data: schData) }
    let p = try clock.measure { pcb = try PcbLibrary(data: pcbData) }
    func ms(_ d: Duration) -> Int { Int(d.components.seconds*1000 + d.components.attoseconds/1_000_000_000_000_000) }
    print("LISTING-TIMING schlib=\(ms(s)) pcblib=\(ms(p)) items=\(n)")
    #expect(sch?.items.count == n); #expect(sch?.items.allSatisfy { $0.storage != nil } == true)
    #expect(s < .seconds(2)); #expect(p < .seconds(2))
    #expect(pcb?.items.count == n); #expect(pcb?.items.allSatisfy { $0.storage != nil } == true)
}
