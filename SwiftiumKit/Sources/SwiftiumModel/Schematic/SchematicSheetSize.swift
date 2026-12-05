import Foundation

/// The standard Altium sheet styles (dimensions in ten-mil units, format 12 §5.2).
public enum SchematicSheetSize: String, CaseIterable, Codable, Sendable {
    case a4 = "A4", a3 = "A3", a2 = "A2", a1 = "A1", a0 = "A0"
    case a = "A", b = "B", c = "C", d = "D", e = "E", letter = "Letter", legal = "Legal", tabloid = "Tabloid"
    case orcadA = "OrCAD A", orcadB = "OrCAD B", orcadC = "OrCAD C", orcadD = "OrCAD D", orcadE = "OrCAD E"
    public var style: Int { Self.allCases.firstIndex(of: self)! }
    public var dimensions: (width: Int64, height: Int64) {
        let sizes: [(Int64,Int64)] = [(1150,760),(1550,1110),(2230,1570),(3150,2230),(4460,3150),(950,750),(1500,950),(2000,1500),(3200,2000),(4200,3200),(1100,850),(1400,850),(1700,1100),(990,790),(1540,990),(2060,1560),(3260,2060),(4280,3280)]
        let size = sizes[style]; return (size.0 * 100000, size.1 * 100000)
    }
}

