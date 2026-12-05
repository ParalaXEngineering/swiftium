import Foundation

/// Q6-ui: two-part U1 (part A on A.SchDoc with R2 and net label CLK, part B on B.SchDoc), a BomDoc storing both, and a PCB
/// with U1 on the top side and R2 on the bottom, each owning one track.
public func writeProbeProject() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    func sheet(_ records: [String]) -> Data {
        Data(("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=\(records.count - 1)\n" + records.joined(separator: "\n") + "\n").utf8)
    }
    try sheet(["|RECORD=31",
               "|RECORD=1|UNIQUEID=U1AAAAAA|PARTCOUNT=3|CURRENTPARTID=1|SOURCELIBRARYNAME=L.SchLib|DESIGNITEMID=DUAL|LOCATION.X=100|LOCATION.Y=100",
               "|RECORD=34|OWNERINDEX=1|TEXT=U1|LOCATION.X=100|LOCATION.Y=120",
               "|RECORD=1|UNIQUEID=R2AAAAAA|SOURCELIBRARYNAME=L.SchLib|DESIGNITEMID=R|LOCATION.X=400|LOCATION.Y=100",
               "|RECORD=34|OWNERINDEX=3|TEXT=R2|LOCATION.X=400|LOCATION.Y=120",
               "|RECORD=25|TEXT=CLK|LOCATION.X=250|LOCATION.Y=300"]).write(to: folder.appending(path: "A.SchDoc"))
    try sheet(["|RECORD=31",
               "|RECORD=1|UNIQUEID=U1BBBBBB|PARTCOUNT=3|CURRENTPARTID=2|SOURCELIBRARYNAME=L.SchLib|DESIGNITEMID=DUAL|LOCATION.X=200|LOCATION.Y=200",
               "|RECORD=34|OWNERINDEX=1|TEXT=U1|LOCATION.X=200|LOCATION.Y=220"]).write(to: folder.appending(path: "B.SchDoc"))
    func le(_ value: Int, _ count: Int = 4) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }
    func props(_ text: String) -> [UInt8] { le(text.utf8.count + 1) + Array(text.utf8) + [0] }
    func track(layer: UInt8, component: Int, x: Int) -> [UInt8] {
        let payload = [layer] + le(12, 2) + le(65535, 2) + le(65535, 2) + le(component, 2) + le(-1) + [x, 0, x + 1_000_000, 0, 100_000].flatMap { le($0) }
        return [4] + le(payload.count) + payload
    }
    try Data(TestCFB([
        ("Board6/Data", props("|LAYER1NAME=Top Layer")),
        ("Tracks6/Data", track(layer: 1, component: 0, x: 0) + track(layer: 32, component: 1, x: 2_000_000)),
        ("Components6/Data", props("|LAYER=TOP|X=0mil|Y=0mil|PATTERN=SOIC|SOURCEDESIGNATOR=U1|UNIQUEID=PCBU1|SOURCEUNIQUEID=\\U1AAAAAA")
            + props("|LAYER=BOTTOM|X=200mil|Y=0mil|PATTERN=R|SOURCEDESIGNATOR=R2|UNIQUEID=PCBR2|SOURCEUNIQUEID=\\R2AAAAAA")),
    ]).bytes).write(to: folder.appending(path: "P.PcbDoc"))
    try Data(("|RECORD=BOM|VERSION=2\n|RECORD=CatalogItem|UNIQUEID=L.SchLib\\DUAL\n|RECORD=CatalogItem|UNIQUEID=L.SchLib\\R\n").utf8)
        .write(to: folder.appending(path: "P.BomDoc"))
    try Data(("[Design]\n" + ["A.SchDoc", "B.SchDoc", "P.PcbDoc", "P.BomDoc"].enumerated().map { "[Document\($0.offset + 1)]\nDocumentPath=\($0.element)\n" }.joined()).utf8)
        .write(to: folder.appending(path: "P.PrjPcb"))
    return folder
}
