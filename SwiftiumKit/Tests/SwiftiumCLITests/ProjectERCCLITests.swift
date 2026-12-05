#if os(macOS)
import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing

private final class ProjectERCCLIMarker {}
@Suite struct ProjectERCCLITests {
    @Test func nativeOptionsCLIReopensAndRefusesUnmappedNames() throws {
        let folder = Corpus.package.appending(path: ".build/i6-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb")
        try ProjectDocument.newProject().originalData.write(to: file)
        let original = try Data(contentsOf: file)
        #expect(String(decoding: try run(["list", file.path]).1, as: UTF8.self).contains("Type14\t1\tNets with multiple names"))
        #expect(try Data(contentsOf: file) == original)
        #expect(String(decoding: try run(["list", file.path]).1, as: UTF8.self).contains("Type90\t1\tMultiple Harness Types on Harness"))
        #expect(try run(["set", file.path, "--key", "Type1", "--level", "2", "--json"]).0 == 0)
        let result = try run(["matrix", file.path, "--row", "1", "--column", "1", "--level", "F", "--json"])
        try #require(result.0 == 0, "\(String(decoding: result.1, as: UTF8.self))")
        let options = try JSONDecoder().decode(ProjectERCOptions.self, from: result.1)
        #expect(options.levels["Type1"] == 2 && options.matrix[0].first == "F")
        #expect(try ProjectDocument(contentsOf: file).ercOptions == options)
        let before = try Data(contentsOf: file)
        #expect(try run(["set", file.path, "--key", "Nets with multiple names", "--level", "2", "--json"]).0 != 0)
        #expect(try run(["matrix", file.path, "--row", "18", "--column", "1", "--level", "E"]).0 != 0)
        #expect(try Data(contentsOf: file) == before)
        #expect(try run(["list", file.path, "--json"]).0 == 0)
    }
    @Test func draftingLevelsAndLoweredMatrixRulesReachCLICompile() throws {
        let folder = Corpus.package.appending(path: ".build/i6-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb")
        try ProjectDocument.newProject().addingDocument(path: "S.SchDoc").originalData.write(to: file)
        try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001", "|RECORD=34|OWNERINDEX=1|TEXT=U1",
            "|RECORD=2|OWNERINDEX=1|DESIGNATOR=1|ELECTRICAL=1|LOCATION.X=90|LOCATION.Y=100|PINLENGTH=10",
            "|RECORD=1|UNIQUEID=PART0002", "|RECORD=34|OWNERINDEX=4|TEXT=U2",
            "|RECORD=2|OWNERINDEX=4|DESIGNATOR=1|ELECTRICAL=2|LOCATION.X=290|LOCATION.Y=100|PINLENGTH=10",
            "|RECORD=27|LOCATIONCOUNT=2|X1=100|Y1=100|X2=300|Y2=100",
            "|RECORD=25|TEXT=A|LOCATION.X=100|LOCATION.Y=100", "|RECORD=25|TEXT=B|LOCATION.X=300|LOCATION.Y=100",
            "|RECORD=25|TEXT=FLOAT|LOCATION.X=500|LOCATION.Y=100"])
            .write(to: folder.appending(path: "S.SchDoc"))
        func findings() throws -> [[String: Any]] {
            let result = try run([file.path, "--json"], command: ["compile"])
            try #require(result.0 == 0, "\(String(decoding: result.1, as: UTF8.self))")
            let object = try #require(JSONSerialization.jsonObject(with: result.1) as? [String: Any])
            return try #require((object["project"] as? [String: Any])?["violations"] as? [[String: Any]])
        }
        #expect(try findings().first { $0["kind"] as? String == "Nets with multiple names" }?["severity"] as? String == "warning")
        #expect(try findings().first { $0["kind"] as? String == "Floating net labels" }?["severity"] as? String == "warning")
        for (level, severity) in [("3", "fatal"), ("2", "error"), ("0", "")] {
            for (key, kind) in [("Type14", "Nets with multiple names"), ("Type57", "Floating net labels")] {
                try #require(run(["set", file.path, "--key", key, "--level", level]).0 == 0)
                let named = try findings().filter { $0["kind"] as? String == kind }
                #expect(named.count == (level == "0" ? 0 : 1))
                if level != "0" { #expect(named.first?["severity"] as? String == severity) }
            }
        }
        for (level, severity) in [("E", "error"), ("W", "warning"), ("N", "")] {
            try #require(run(["matrix", file.path, "--row", "2", "--column", "3", "--level", level]).0 == 0)
            let options = try ProjectDocument(contentsOf: file).ercOptions
            #expect(String(Array(options.matrix[1])[2]) == level && String(Array(options.matrix[2])[1]) == level)
            let conflicts = try findings().filter { ($0["message"] as? String)?.contains("conflicts with") == true }
            #expect(conflicts.count == (level == "N" ? 0 : 1))
            if level != "N" { #expect(conflicts.first?["severity"] as? String == severity) }
        }
    }
    private func run(_ arguments: [String], command: [String] = ["project", "erc"]) throws -> (Int32, Data) {
        let process = try TestProcess.run(Bundle(for: ProjectERCCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            command + arguments, mergeStandardError: true)
        let data = Data(process.out.utf8)
        return (process.status, data)
    }
}
#endif
