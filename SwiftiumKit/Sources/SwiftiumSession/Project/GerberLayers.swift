import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel

extension ProjectSession {
    /// Available native export layers for each selected project PCB. No Gerber geometry is generated.
    public func gerberLayerCatalogue(sources: [String]? = nil) async throws -> [GerberBoardLayers] {
        let requested = sources.map { Set($0.map(DocumentStore.locator)) }
        let boards = references.filter { $0.kind == "pcbdoc" }
        let paths = boards.compactMap { $0.candidates.first }
        if let requested, !requested.isSubset(of: Set(paths.map(DocumentStore.locator))) { throw CommandError.invalidArgument("Unknown PCB source for Gerber layers") }
        if requested == nil, boards.contains(where: { $0.status != .found }) { throw CommandError.refused(reason: "Resolve the project's PCB references before selecting Gerber layers") }
        var result: [GerberBoardLayers] = [], seen = Set<String>()
        for path in paths where requested?.contains(DocumentStore.locator(path)) ?? true {
            guard seen.insert(DocumentStore.locator(path)).inserted else { continue }
            try Task.checkCancellation()
            let editor = try await pcb(at: path), version = await editor.current
            let layers = try await cancellableDetached { GerberLayers.available(in: version.document.board) }
            guard await editor.current.token == version.token else { throw CommandError.refused(reason: "PCB changed while reading Gerber layers") }
            result.append(.init(board: OutputGenerationSettings.relativePath(URL(filePath: path), to: url), layers: layers))
        }
        return result
    }
}
