import Foundation
import SwiftiumDerived
import SwiftiumModel

extension ProjectSession {
    /// Current unsaved sheet versions, in project reference order. A missing sheet refuses the whole output.
    /// `sheet` selects one project path; nil includes every schematic. Theme and variant match the displayed project.
    /// `copy` applies to the selected sheet only; all-sheet output draws each source file once.
    public func schematicOutput(sheet: String? = nil, variant: String? = nil, copy: String? = nil) async throws -> [SchematicOutputPage] {
        let paths: [URL]
        if let sheet {
            guard let found = sheets.first(where: { DocumentStore.locator($0.path) == DocumentStore.locator(sheet) }) else {
                throw CommandError.invalidArgument("Sheet is not a resolved member of this project: \(sheet)")
            }
            paths = [found]
        } else {
            guard !references.contains(where: { $0.kind == "schdoc" && $0.status != .found }) else {
                throw CommandError.invalidArgument("Resolve every project schematic before exporting all sheets")
            }
            paths = sheets
        }
        guard !paths.isEmpty else { throw CommandError.invalidArgument("No schematic sheets to export") }
        var pages: [SchematicOutputPage] = []
        for path in paths {
            try Task.checkCancellation()
            let built = try await sheetScene(at: path.path, variant: variant, copy: sheet == nil ? nil : copy, priority: .userInitiated, currentCompile: true)
            if let issue = built.issue { throw CommandError.invalidArgument(issue) }
            guard let size = built.schematic.drawingOrder.compactMap({ built.schematic.nodes[$0] }).first(where: { $0.record == .sheet }),
                  case let .sheet(width, height, _) = size.content, width > 0, height > 0 else {
                throw CommandError.invalidArgument("Invalid schematic page size: \(path.lastPathComponent)")
            }
            pages.append(.init(name: path.lastPathComponent, width: width, height: height, scene: built.scene))
        }
        return pages
    }
}
