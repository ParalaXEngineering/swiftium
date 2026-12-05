#if os(macOS)
import Foundation
import PDFKit
import Testing
import SwiftiumTestSupport

private final class BoardOutputCLIMarker {}
private let goomba = Corpus.root.appending(path: "goomba-sb0041b/design")

@Suite struct BoardOutputCLITests {
    /// `pcb assembly-pdf` writes Top and Bottom pages, `pcb fab-pdf` one page; both are vector pages with selectable text.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: goomba.path)))
    func assemblyAndFabricationPDFs() throws {
        let folder = Corpus.package.appending(path: ".build/boardout/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let binary = Bundle(for: BoardOutputCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        for (verb, pages, text) in [("assembly-pdf", 2, "Assembly drawing - Top"), ("fab-pdf", 1, "Drill table")] {
            let output = folder.appending(path: verb + ".pdf")
            let run = try TestProcess.run(binary, ["pcb", verb, goomba.appending(path: "SB0041B.PCBDOC").path, "--project",
                                                   goomba.appending(path: "SB0040B.PrjPCB").path, "--output", output.path], mergeStandardError: true)
            #expect(run.status == 0, "\(run.out)")
            let pdf = try #require(PDFDocument(url: output))
            #expect(pdf.pageCount == pages)
            #expect(pdf.page(at: 0)?.string?.contains(text) == true)
            #expect(pdf.page(at: 0)?.string?.contains("SB0040B") == true)
        }
    }

    /// `pcb export-step` writes an AP214 file (counts as JSON) and refuses to overwrite; the geometry is checked by re-reading
    /// in `BoardSTEPExportTests`.
    @Test(.enabled(if: FileManager.default.fileExists(atPath: goomba.path)))
    func exportSTEP() throws {
        let folder = Corpus.package.appending(path: ".build/boardout/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let binary = Bundle(for: BoardOutputCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        let output = folder.appending(path: "board.step")
        let arguments = ["pcb", "export-step", goomba.appending(path: "SB0041B.PCBDOC").path, "--output", output.path, "--json"]
        let run = try TestProcess.run(binary, arguments, mergeStandardError: true)
        #expect(run.status == 0, "\(run.out)")
        #expect(run.out.contains("\"models\":\"39\"") && run.out.contains("\"holes\":\"89\""), "\(run.out)")
        #expect(try String(contentsOf: output, encoding: .utf8).contains("AUTOMOTIVE_DESIGN"))
        #expect(try TestProcess.run(binary, arguments, mergeStandardError: true).status != 0)
    }
}
#endif
