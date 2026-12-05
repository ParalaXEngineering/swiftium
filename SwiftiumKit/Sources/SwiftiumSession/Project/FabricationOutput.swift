import SwiftiumFileIO
import AltiumFormats
import Darwin
import Foundation
import SwiftiumDerived
import SwiftiumModel

extension ProjectSession {
    /// Captures the current PCB version, using the same fallback mask expansions as its viewer.
    public func fabricationOutput(at path: String, absoluteOrigin: Bool = false, includeUnconnectedMidLayerPads: Bool = true) async throws -> PCBFabrication {
        let document = try await pcb(at: path).current.document
        let defaults = maskDefaults, text = pcbTextContext(at: path)
        return try await cancellableDetached {
            try Task.checkCancellation()
            // Only a problem in a stream fabrication reads can change artwork; a link problem has no stream and blocks.
            func stream(_ problem: RecordProblem) -> String { String(problem.path.split(separator: "/").first ?? "") }
            let (skipped, blocking) = document.problems.reduce(into: (Set<String>(), Set<String>())) { result, problem in
                // An approximation (a per-layer via drawn at its scalar diameter) is drawn and warned through the scene.
                if case .approximation = problem.reason { return }
                if Self.fabricationUnreadStreams.contains(stream(problem).lowercased()) { result.0.insert(stream(problem)) }
                else { result.1.insert(stream(problem).isEmpty ? "record links" : stream(problem)) }
            }
            guard blocking.isEmpty else {
                throw CommandError.invalidArgument("Resolve PCB import problems in \(blocking.sorted().joined(separator: ", ")) before fabrication export")
            }
            let notDrawn = try document.validateFabrication()
            let origin = try document.fabricationOrigin()
            let board = document.board.withMaskDefaults(solder: defaults.solder, paste: defaults.paste)
            let parameters = document.preview3DParameters()
            // Profile contours come from Regions6 and BoardRegions holes (Pcb3DParameters), as the 3D board shape draws them.
            var output = try PCBFabrication(board: board, outline: parameters.outline, cutouts: parameters.cutouts,
                                            origin: .init(x: absoluteOrigin ? 0 : Double(origin.x), y: absoluteOrigin ? 0 : Double(origin.y)), name: "Board", text: text,
                                            includeUnconnectedMidLayerPads: includeUnconnectedMidLayerPads)
            output.warnings += notDrawn + parameters.issues.filter { $0.hasPrefix("Board cutout:") }.map { "Board cutout not drawn: " + $0.dropFirst(14) }
            for id in document.needsRepour {
                output.warnings.append("Pour \(PcbRepour.name(id, in: document.board)) needs a repour: copper next to it changed since the file was opened; its copper is exported as last poured")
            }
            if !skipped.isEmpty { output.warnings.append("Skipped unreadable \(skipped.sorted().joined(separator: ", ")) records; fabrication does not use them") }
            return output
        }
    }

    /// Streams Gerber/drill generation never reads (lowercased): pad/via library caches and the drill-manager table
    /// (drills come from pads and vias), version info, 3D bodies and models, textures and waivers. Board6 and every
    /// primitive stream still block (G1 R3: a real board's PadViaLibraryCache and DrillManager overruns).
    static let fabricationUnreadStreams: Set<String> = ["padvialibrary", "padvialibrarycache", "padvialibrarylinks", "drillmanager",
        "fileversioninfo", "models", "componentbodies6", "textures", "waivedviolations"]
}

extension PCBFabrication {
    /// Stage a complete set beside the destination; exclusive publication refuses existing files, folders and symlinks.
    public func write(to directory: URL) throws {
        let stage = directory.deletingLastPathComponent().appending(path: ".swiftium-fabrication-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stage) }
        for file in files {
            try Task.checkCancellation()
            let url = stage.appending(path: file.name)
            try SafeWrite.write(file.data, to: url, replacing: false)
            guard try Data(contentsOf: url) == file.data else { throw CommandError.invalidArgument("Fabrication output verification failed") }
        }
        try Task.checkCancellation()
        try SafeWrite.publishDirectory(stage, to: directory)
    }
}
