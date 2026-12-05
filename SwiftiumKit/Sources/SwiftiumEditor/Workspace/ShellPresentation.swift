import Foundation

/// The editor shell's view-free presentation: navigator document groups and their icons, disclosure keys and the Problems list.
public enum ShellPresentation {
    /// A project's navigator document group, by file extension.
    public enum DocumentKind: String, CaseIterable, Identifiable, Sendable {
        case schematics = "Schematics", pcbs = "PCBs", bom = "BOM", libraries = "Libraries", other = "Other"
        public var id: Self { self }
        public init(_ ext: String) {
            switch ext {
            case "schdoc": self = .schematics
            case "pcbdoc": self = .pcbs
            case "bomdoc": self = .bom
            case "schlib", "pcblib", "intlib", "pcb3dlib": self = .libraries
            default: self = .other
            }
        }
        public var symbol: String {
            switch self {
            case .schematics: DocumentTab.Kind.schematic.symbol
            case .pcbs: DocumentTab.Kind.pcb.symbol
            case .bom: DocumentTab.Kind.bom.symbol
            case .libraries: "books.vertical"
            case .other: "doc"
            }
        }
    }

    public static func groupSymbol(_ title: String) -> String {
        if let kind = DocumentKind(rawValue: title) { return kind.symbol }
        switch title {
        case "Variants": return "sw.variant"
        case "Nets", "Named nets": return "sw.net-label"
        case "Buses": return "sw.bus"
        case "Harnesses": return "sw.harness"
        case "Power ports": return "sw.eda-power-port"
        default: return "square.stack.3d.up"
        }
    }

    /// Length-prefixed segments keep project, board and saved names independent, even with delimiter characters.
    public static func netNavigatorKey(project: URL, board: DocumentTab? = nil, parts: [String] = []) -> String {
        ([project.path, board?.path ?? ""] + parts).map { "\($0.utf8.count):\($0)" }.joined()
    }

    /// The tab's own problems, each once (I6): a scene repeats a message per object (every ellipse, every unresolved text).
    public static func listed(_ problems: [String]) -> [String] { var seen = Set<String>(); return problems.filter { seen.insert($0).inserted } }
}
