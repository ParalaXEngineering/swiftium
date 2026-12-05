#if os(macOS)
import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumTestSupport

private final class AnnotationDefaultCLIMarker {}
@Test func annotationCLIHelpMatchesNoOptionAcrossThenDown() throws {
    let directory = Corpus.package.appending(path: ".build/annotation-default-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let input = directory.appending(path: "Grid.SchDoc")
    // Drawing order differs from both scan orders; coordinates follow the 100 mil grid.
    let records = ["|RECORD=31",
        "|RECORD=1|UNIQUEID=AAAAAAAA|LOCATION.X=100|LOCATION.Y=0", "|RECORD=34|OWNERINDEX=1|TEXT=R?",
        "|RECORD=1|UNIQUEID=BBBBBBBB|LOCATION.X=0|LOCATION.Y=100", "|RECORD=34|OWNERINDEX=3|TEXT=R?",
        "|RECORD=1|UNIQUEID=CCCCCCCC|LOCATION.X=0|LOCATION.Y=0", "|RECORD=34|OWNERINDEX=5|TEXT=R?",
        "|RECORD=1|UNIQUEID=DDDDDDDD|LOCATION.X=100|LOCATION.Y=100", "|RECORD=34|OWNERINDEX=7|TEXT=R?"]
    let original = schematicFixture(records)
    try original.write(to: input)
    func run(_ args: [String]) throws -> (Int32, Data) {
        let process = try TestProcess.run(Bundle(for: AnnotationDefaultCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            args, mergeStandardError: true)
        let data = Data(process.out.utf8)
        return (process.status, data)
    }
    let help = try run([])
    #expect(help.0 == 64)
    let text = String(decoding: help.1, as: UTF8.self)
    #expect(text.contains("\"Across then down\" (default)"))
    #expect(text.contains("left to right then top to bottom"))
    let annotated = try run(["annotate", input.path, "--save", "--json"])
    #expect(annotated.0 == 0, "\(String(decoding: annotated.1, as: UTF8.self))")
    let sheet = try SchematicDocument(contentsOf: input).schematic
    #expect(SchematicObjects(sheet).components.map(\.reference) == ["R4", "R1", "R3", "R2"])
}
#endif
