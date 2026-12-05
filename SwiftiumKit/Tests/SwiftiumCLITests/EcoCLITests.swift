#if os(macOS)
import Foundation
import SwiftiumTestSupport
import Testing

private final class EcoCLIMarker {}

/// `swiftium eco --apply --output` (eco-sync E2) on a corpus project copy: a new file is saved, never the board in place.
@Suite struct EcoCLITests {
    private func run(_ args: [String]) throws -> TestProcess.Result {
        try TestProcess.run(Bundle(for: EcoCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"), args)
    }

    @Test func applySavesANewFileOnly() throws {
        let source = Corpus.root.appending(path: "ti-tmds62levm/design")
        guard FileManager.default.fileExists(atPath: source.path) else { try Test.cancel("ti-tmds62levm unavailable (SWIFTIUM_CORPUS)") }
        let dir = FileManager.default.temporaryDirectory.appending(path: "eco-cli-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let folder = dir.appending(path: "design")
        try FileManager.default.copyItem(at: source, to: folder)
        let prj = folder.appending(path: "PROC181E1-1_SCH_With_Design_Updates..Notes_V1.0.PrjPcb").path
        let board = folder.appending(path: "PROC181E1-1_BRD_11_3.pcbdoc")
        let original = try Data(contentsOf: board)
        let output = dir.appending(path: "Updated.PcbDoc")
        // The process runs with the save gate off: only ungated lines (comments, relinks of the same length) apply.
        let applied = try run(["eco", prj, "--apply", "--output", output.path, "--json"])
        #expect(applied.status == 0, "\(applied.err)")
        #expect(applied.out.contains("\"applied\""))
        #expect(FileManager.default.fileExists(atPath: output.path))
        #expect(try Data(contentsOf: board) == original)
        // An existing file, or the board itself, is refused.
        #expect(try run(["eco", prj, "--apply", "--output", output.path]).status != 0)
        #expect(try run(["eco", prj, "--apply", "--output", board.path]).status != 0)
        #expect(try run(["eco", prj, "--output", dir.appending(path: "x.PcbDoc").path]).status != 0)
        #expect(try Data(contentsOf: board) == original)
    }
}
#endif
