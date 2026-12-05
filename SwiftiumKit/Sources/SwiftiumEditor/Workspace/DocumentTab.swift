import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession

/// Typed, document-qualified tab identity: project, view kind and the file it views. Content is derived from it, never stored.
/// Later views (stackup and rules of a PCB, BOM, variants) add a kind; `path` stays the document they belong to.
public struct DocumentTab: Hashable, Sendable, Identifiable, Codable {
    public enum Kind: String, Hashable, Sendable, Codable {
        // Raw values are saved with the session's tabs; `title` is what the tab shows.
        case schematic = "Schematic", pcb = "PCB", variants = "Variants", stackup = "Layer Stack", rules = "Design Rules", bom = "BOM"
        case outjob = "Output Job", library = "Library", catalog = "Component Database", integratedLibrary = "Integrated Library"
        case template = "Project Template"
        public var title: String { self == .rules ? "Constraint Manager" : rawValue }
        /// An SF Symbol or an `sw.` icon (`SwiftiumIcon`).
        public var symbol: String {
            switch self {
            case .schematic: "sw.schematic-sheet"; case .pcb: "sw.pcb-document"; case .variants: "sw.variant"; case .stackup: "sw.stackup"
            case .rules: "sw.design-rule"; case .bom: "sw.bom"; case .outjob: "sw.fabrication-outputs"; case .library: "books.vertical"; case .catalog: "sw.sql-database"; case .integratedLibrary: "sw.shared-symbol"
            case .template: "sw.project"
            }
        }
    }
    public let project: URL
    public let kind: Kind
    public let path: String
    /// A sheet tab's channel copy; nil for the sheet file itself.
    public private(set) var copy: SheetCopy?
    public var id: Self { self }
    /// The document's file name.
    public var file: String { URL(filePath: path).lastPathComponent }
    /// `DDS_channel.SchDoc (B)` for a channel copy, as Net Probe titles its tile.
    public var name: String { [.schematic, .pcb, .bom, .outjob, .library, .catalog, .integratedLibrary, .template].contains(kind) ? file + (copy.map { " (\($0.letter))" } ?? "") : kind.title }

    public init(catalog url: URL, integrated: Bool) {
        project = url; path = url.path; kind = integrated ? .integratedLibrary : .catalog
    }

    /// A project template folder's tab (start-page D7); like a catalog, its own `project`.
    public init(template url: URL) { project = url; path = url.path; kind = .template }

    /// A channel copy of a sheet tab.
    public init(copy: SheetCopy, of sheet: DocumentTab) { project = sheet.project; kind = .schematic; path = sheet.path; self.copy = copy }

    /// The project-level variant table; `path` is the project file.
    public init(variantsOf project: URL) { self.project = project; kind = .variants; path = project.path }

    /// The layer stack of a PCB tab's document.
    public init(stackupOf pcb: DocumentTab) { project = pcb.project; kind = .stackup; path = pcb.path }

    /// The Constraint Manager (design rules) of a PCB tab's document.
    public init(rulesOf pcb: DocumentTab) { project = pcb.project; kind = .rules; path = pcb.path }

    /// The PCB tab of a Layer Stack or Constraint Manager tab's board.
    public init(pcbOf tab: DocumentTab) { project = tab.project; kind = .pcb; path = tab.path }

    /// The board a PCB, Layer Stack or Constraint Manager tab shows: its constraints editor's key (the board's Layer Stack tab).
    public var boardKey: DocumentTab? { [.pcb, .stackup, .rules].contains(kind) ? DocumentTab(stackupOf: self) : nil }

    /// A tab for a found schematic or PCB reference; nil for anything without a viewer.
    public init?(project: URL, reference: ProjectReference) {
        guard reference.status == .found, let path = reference.candidates.first else { return nil }
        switch reference.kind {
        case "schdoc": kind = .schematic
        case "pcbdoc": kind = .pcb
        case "bomdoc": kind = .bom
        case "outjob": kind = .outjob
        case "schlib", "pcblib": kind = .library
        case "dblib", "intlib":
            let url = URL(filePath: DocumentStore.locator(path))
            self.project = url; self.path = url.path; kind = reference.kind == "intlib" ? .integratedLibrary : .catalog
            return
        default: return nil
        }
        self.project = project; self.path = path
    }
}
