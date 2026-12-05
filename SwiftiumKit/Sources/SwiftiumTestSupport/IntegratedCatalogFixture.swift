import Foundation

/// An IntLib of two components (intlib-catalog U1): "Symbol" (`LibraryFixture.schematic`'s symbol) with two PCBLIB models ("Footprint"
/// is in the embedded `LibraryFixture.pcb`, "Spare" is not) and a SIM model; "Other" with no model and a symbol the SchLib lacks.
public enum IntegratedCatalogFixture {
    /// `root`/Parts.IntLib (the folder is created).
    public static func make(in root: URL) throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        func le(_ n: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) } }
        func name(_ s: String) -> [UInt8] { le(s.utf8.count + 1) + [UInt8(s.utf8.count)] + Array(s.utf8) }
        func record(_ s: String) -> [UInt8] { let bytes = Array(s.utf8) + [0]; return le(bytes.count) + bytes }
        func model(_ item: String, _ type: String, _ path: String?) -> [UInt8] {
            name(item) + name(type) + le(path == nil ? 0 : 1) + (path.map { name($0) + name("C:\\src\\Pads.PcbLib") } ?? [])
        }
        let xref = le(2)
            + name("Symbol") + name(":\\SchLib\\0.schlib") + le(1) + name("Resistor") + name("C:\\src\\Parts.SchLib") + le(3)
            + model("Footprint", "PCBLIB", ":\\PCBLib\\0.pcblib") + model("Spare", "PCBLIB", ":\\PCBLib\\0.pcblib") + model("R", "SIM", nil)
            + name("Other") + name(":\\SchLib\\0.schlib") + le(1) + name("Second") + name("C:\\src\\Parts.SchLib") + le(0)
        // Each component's record, then one per model entry, then the footprint tail.
        let parameters = record("Description=Resistor|Manufacturer=Yageo|Value=10k") + record("Pad Count=2") + record("") + record("")
            + record("Datasheet=http://example.com/c.pdf|Value=1u") + record("Pad Count=2")
        let url = root.appending(path: "Parts.IntLib")
        try Data(TestCFB([("Version.Txt", [0, 2, 0, 0, 0]), ("LibCrossRef.Txt", [0] + xref), ("Parameters   .bin", [0] + parameters),
                          ("SchLib/0.schlib", [0] + Array(LibraryFixture.schematic())), ("PCBLib/0.pcblib", [0] + Array(LibraryFixture.pcb()))]).bytes).write(to: url)
        return url
    }
}
