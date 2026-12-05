import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel

extension ProjectSession {
    public enum BoardDrawingKind: String, Sendable, CaseIterable { case assembly, fabrication }
    /// Assembly (Top and Bottom pages) or fabrication drawing pages of the board's current version (unsaved edits included), for the
    /// injected PDF renderer. Title block: project name, `Revision` project parameter (else `PRJ_Revision`), today's date.
    /// `notes`: fab notes, one per line; empty takes `BoardDrawing.defaultNotes`.
    public func boardDrawing(at path: String, kind: BoardDrawingKind, notes: [String] = [], variant: String? = nil) async throws -> [SchematicOutputPage] {
        let document = try await pcb(at: path).current.document
        let parameters = self.parameters(variant: variant)
        let revision = parameters.first { $0.key.caseInsensitiveCompare("Revision") == .orderedSame }?.value
            ?? parameters.first { $0.key.caseInsensitiveCompare("PRJ_Revision") == .orderedSame }?.value ?? ""
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd"
        let title = BoardDrawing.Title(project: url.deletingPathExtension().lastPathComponent, board: URL(filePath: path).lastPathComponent,
                                       revision: revision, date: formatter.string(from: Date()))
        let notFitted = try await notFittedSlots(document.board, variant: variant)
        return try await cancellableDetached {
            let preview = document.preview3DParameters()
            guard let rings = PCB3DScene.boardRings(preview) else { throw CommandError.invalidArgument("Board drawing needs a valid board outline") }
            switch kind {
            case .assembly: return try BoardDrawing.assembly(board: document.board, rings: rings, title: title, skipping: notFitted)
            case .fabrication:
                let origin = try document.fabricationOrigin()
                let drills = BoardDrawing.drillTable(try PCBFabrication.drillTools(document.board, origin: .init(x: Double(origin.x), y: Double(origin.y))))
                return try BoardDrawing.fabrication(rings: rings, drills: drills, stack: preview.stack, notes: notes, title: title)
            }
        }
    }

    /// The OutJob ExportSTEP output's input: the board's current 3D input and the component slots a variant marks Not Fitted.
    public func stepExportInput(at path: String, variant: String? = nil) async throws -> (input: PCB3DInput, notFitted: Set<UInt32>) {
        let input = try await input3D(at: path).input
        return (input, try await notFittedSlots(input.board, variant: variant))
    }

    /// A variant output omits the parts it marks Not Fitted (same match as Pick and Place).
    private func notFittedSlots(_ board: Board, variant: String?) async throws -> Set<UInt32> {
        guard let variant else { return [] }
        try requireOutputSheets()
        return PickPlace.notFittedSlots(board: board, compiled: try await outputCompilation(variant: variant), variant: variant)
    }
}
