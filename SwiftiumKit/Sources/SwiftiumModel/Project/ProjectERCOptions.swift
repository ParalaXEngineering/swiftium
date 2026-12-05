import Foundation

/// Native PrjPcb ERC settings; absent keys use Altium's defaults without adding bytes to the project.
public struct ProjectERCOptions: Codable, Sendable, Equatable {
    public var levels: [String: Int]
    public var matrix: [String]
    public init(levels: [String: Int] = [:], matrix: [String] = Self.defaultMatrix) { self.levels = levels; self.matrix = matrix }
    public struct ViolationType: Sendable {
        public let name, key: String
        public let defaultLevel: Int
    }
    /// One-based TErrorKind order from Altium's Workspace Manager API; defaults agree with native corpus projects.
    public static let violations: [ViolationType] = [
        .init(name: "Object not completely within sheet boundaries", key: "Type2", defaultLevel: 1),
        .init(name: "Missing child sheet for sheet symbol", key: "Type3", defaultLevel: 2),
        .init(name: "Port not linked to parent sheet symbol", key: "Type5", defaultLevel: 2),
        .init(name: "Sheet Entry not linked to child sheet", key: "Type6", defaultLevel: 2),
        .init(name: "Nets with no driving source", key: "Type10", defaultLevel: 1),
        .init(name: "Nets containing floating input pins", key: "Type11", defaultLevel: 2),
        .init(name: "Nets with multiple names", key: "Type14", defaultLevel: 1),
        .init(name: "Bus indices out of range", key: "Type24", defaultLevel: 1),
        .init(name: "Bus range syntax errors", key: "Type25", defaultLevel: 2),
        .init(name: "Illegal bus range values", key: "Type27", defaultLevel: 2),
        .init(name: "Mismatched bus widths", key: "Type28", defaultLevel: 1),
        .init(name: "Duplicate Part Designators", key: "Type32", defaultLevel: 2),
        .init(name: "Missing Component Models", key: "Type43", defaultLevel: 1),
        .init(name: "Mismatched Bus/Wire object on Wire/Bus", key: "Type56", defaultLevel: 2),
        .init(name: "Floating net labels", key: "Type57", defaultLevel: 1),
        .init(name: "Floating power objects", key: "Type58", defaultLevel: 1),
        .init(name: "Nets with only one pin", key: "Type59", defaultLevel: 1),
        .init(name: "Multiple Harness Types on Harness", key: "Type90", defaultLevel: 1),
        .init(name: "Sheet Names Clash", key: "Type100", defaultLevel: 2),
        .init(name: "Unconnected Harness Entry", key: "Type152", defaultLevel: 1)
    ]
    public func level(for name: String) -> Int {
        // ponytail: newer checks without a published native enum mapping retain Warning until a native toggle diff exists.
        guard let rule = Self.violations.first(where: { $0.name == name }) else { return 1 }
        let value = levels.first { $0.key.caseInsensitiveCompare(rule.key) == .orderedSame }?.value ?? rule.defaultLevel
        return (0...3).contains(value) ? value : rule.defaultLevel
    }
    /// The worse of the pair (row, column) and (column, row) in NWEF order, as the checker reads it; "N" on a malformed matrix.
    public func connectionLevel(row: Int, column: Int) -> Character {
        guard (0..<17).contains(row), (0..<17).contains(column), matrix.count == 17,
              matrix.allSatisfy({ $0.count == 17 && $0.allSatisfy { "NWEF".contains($0) } }) else { return "N" }
        let order = Array("NWEF"), a = Array(matrix[row])[column], b = Array(matrix[column])[row]
        return order[max(order.firstIndex(of: a)!, order.firstIndex(of: b)!)]
    }
    /// Altium stores asymmetric defaults, but an edited rule controls both directions of the effective pair.
    @discardableResult public mutating func setConnectionLevel(_ level: Character, row: Int, column: Int) -> Bool {
        guard (0..<17).contains(row), (0..<17).contains(column), "NWEF".contains(level),
              matrix.count == 17, matrix.allSatisfy({ $0.count == 17 && $0.allSatisfy { "NWEF".contains($0) } }) else { return false }
        var cells = Array(matrix[row]); cells[column] = level; matrix[row] = String(cells)
        cells = Array(matrix[column]); cells[row] = level; matrix[column] = String(cells)
        return true
    }
    /// Identical in 21 corpus projects.
    public static let defaultMatrix = ["NNNNNNNNNNNWNNNWW", "NNWNNNNWWWNWNWNWN", "NWEENEEEENEWNEEWN", "NNENNNWEENNWNENWN",
        "NNNNNNNNNNNNNNNNN", "NNENNNNEENNWNENWN", "NNEWNNWEENNWNENWN", "NWEENEENEEENNEENN", "NWEENEEEENEWNEEWW",
        "NWNNNNNENNEWNNEWN", "NNENNNNEEENWNENWN", "WWWWNWWNWWWNWWWNN", "NNNNNNNNNNNWNNNWW", "NWEENEEEENEWNEEWW",
        "NNENNNNEEENWNENWW", "WWWWNWWNWWWNWWWNW", "WNNNNNNNWNNNWWWWN"]
    public static let connectionNames = ["Input Pin", "IO Pin", "Output Pin", "Open Collector Pin", "Passive Pin", "HiZ Pin", "Open Emitter Pin", "Power Pin",
        "Input Port", "Output Port", "Bidirectional Port", "Unspecified Port", "Input Sheet Entry", "Output Sheet Entry", "Bidirectional Sheet Entry", "Unspecified Sheet Entry", "Unconnected"]
    /// The No ERC connection-pair codes Swiftium honours, as indices into `connectionNames`; a pair matches in either order.
    public static let connectionPairCodes: [(code: String, a: Int, b: Int)] = [("PNB_PNR", 1, 4), ("PNO_PTB", 2, 10), ("SEO_UNC", 13, 16), ("SEU_UNC", 15, 16)]
    public static let levelNames = ["No Report", "Warning", "Error", "Fatal"]
}
