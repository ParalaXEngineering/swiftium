#if os(macOS)
import AltiumFormats
import Foundation
import SwiftiumTestSupport
import Testing

private final class ProjectCloseCLIMarker {}
@Suite struct ProjectCloseCLITests {
    @Test func closesOnlyItsHeadlessSessionWithoutWriting() throws {
        let folder = Corpus.package.appending(path: ".build/n2-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb"), original = try ProjectDocument.newProject().originalData
        try original.write(to: file)
        let executable = Bundle(for: ProjectCloseCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium")
        let result = try TestProcess.run(executable, ["project", "close", file.path, "--json"], mergeStandardError: true)
        try #require(result.status == 0, "\(result.out)")
        #expect(try JSONDecoder().decode([String: Bool].self, from: Data(result.out.utf8)) == ["closed": true])
        #expect(try Data(contentsOf: file) == original)
        #expect(try ProjectDocument(contentsOf: file).originalData == original)
        #expect(try TestProcess.run(executable, ["project", "close", folder.appending(path: "Missing.PrjPcb").path], mergeStandardError: true).status != 0)
    }
}
#endif
