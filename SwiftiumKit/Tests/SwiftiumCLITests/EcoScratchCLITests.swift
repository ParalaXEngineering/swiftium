#if os(macOS)
import Foundation
import SwiftiumTestSupport
import Testing

private final class EcoScratchCLIMarker {}

/// `swiftium eco-scratch` (owner 2026-11-30): a new board, Update PCB, save, reopen, compared with the project's own board.
@Suite struct EcoScratchCLITests {
    private struct Result: Decodable {
        struct Refusal: Decodable { var kind: String; var reason: String; var count: Int }
        var error: String?
        var originalLines: Int
        var lines: Int
        var refused: [Refusal]
        var componentsOriginal: Int
        var componentsUpdated: Int
        var missingComponents: [String]
        var classDifferences: [String]
        var applied: [String: Int]
        var padsCompared: Int
        var netDifferences: [NetMove]
        struct NetMove: Decodable { var original: String; var updated: String; var pads: Int }
        var footprintsFromBoard: Int
        var footprintsUncut: [String]
        var notInLibraries: Int
        var libraryFootprints: Int
    }

    private func check(_ project: String) throws -> Result {
        let prj = Corpus.root.appending(path: project)
        guard FileManager.default.fileExists(atPath: prj.path) else { try Test.cancel("\(project) unavailable (SWIFTIUM_CORPUS)") }
        let work = FileManager.default.temporaryDirectory.appending(path: "eco-scratch-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: work) }
        let binary = Bundle(for: EcoScratchCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        let original = try Data(contentsOf: prj)
        let run = try TestProcess.run(binary, ["eco-scratch", prj.path, "--work", work.path, "--json"])
        #expect(run.status == 0, "\(run.err)")
        let result = try JSONDecoder().decode(Result.self, from: Data(run.out.split(separator: "\n").last.map(String.init)?.utf8 ?? "".utf8))
        // The corpus project is never written: only the copy under --work gets the new board.
        #expect(try Data(contentsOf: prj) == original)
        return result
    }

    /// via2: one part (Q1), two nets, one sheet class; its board is in sync and the project ships no PcbLib, so Q1's footprint is
    /// cut from the board (its pads come back to their place: no uncut footprint), counted as not in the project libraries. With
    /// the first placement (t21-ecofirst gate, on for this check only) every line applies and the new board equals the original.
    @Test func via2FromScratch() throws {
        let r = try check("fixtures/design/thesourcerer8_altium2kicad/via2.PrjPcb")
        #expect(r.error == nil)
        #expect(r.originalLines == 0)
        #expect(r.componentsOriginal == 1 && r.componentsUpdated == 1 && r.missingComponents.isEmpty)
        #expect(r.footprintsFromBoard == 1 && r.footprintsUncut.isEmpty && r.libraryFootprints == 0 && r.notInLibraries == 1)
        #expect(r.lines == 4 && r.applied == ["netAdded": 2, "componentAdded": 1, "componentClass": 1] && r.refused.isEmpty)
        #expect(r.padsCompared == 2 && r.netDifferences.isEmpty && r.classDifferences.isEmpty)
    }
}
#endif
