#if os(macOS)
import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

private final class CompileCompletenessCLIMarker {}
@Suite struct CompileCompletenessCLITests {
    @Test func compileReportsCrossSheetPinConflictsAndHonoursProjectMatrix() async throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "P.PrjPcb")
        let project = "[Design]\nHierarchyMode=1\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n"
        try Data(project.utf8).write(to: url)
        for (name, type) in [("A", 2), ("B", 7)] {
            try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART000\(name)", "|RECORD=34|OWNERINDEX=1|TEXT=U\(name)",
                "|RECORD=2|OWNERINDEX=1|DESIGNATOR=1|ELECTRICAL=\(type)|LOCATION.X=90|LOCATION.Y=100|PINLENGTH=10",
                "|RECORD=18|NAME=SIGNAL|LOCATION.X=100|LOCATION.Y=100|WIDTH=0"]).write(to: folder.appending(path: name + ".SchDoc"))
        }
        func findings() throws -> [[String: Any]] {
            let result = try run(["compile", url.path, "--json"])
            try #require(result.0 == 0, "\(String(decoding: result.1, as: UTF8.self))")
            let object = try #require(JSONSerialization.jsonObject(with: result.1) as? [String: Any])
            return try #require((object["project"] as? [String: Any])?["violations"] as? [[String: Any]])
        }
        // This regression checks merged pin pairs; I6 also reports local pin/port matrix warnings.
        let conflicts = try findings().filter { ($0["message"] as? String)?.hasPrefix("Output pins [") == true }
        #expect(conflicts.count == 1 && conflicts[0]["severity"] as? String == "error")
        #expect(String(decoding: try run(["compile", url.path]).1, as: UTF8.self).contains("erc error: Output pins [UA-1] conflicts with power pins [UB-1]"))
        let missing = try run(["compile", url.path, "--library-settings", folder.appending(path: "none.json").path])
        #expect(missing.0 != 0 && String(decoding: missing.1, as: UTF8.self).contains("no such file"))
        let otherSheet = folder.appending(path: "B.SchDoc")
        let originalSheet = try Data(contentsOf: otherSheet)
        let originalRecords = ["|RECORD=31", "|RECORD=1|UNIQUEID=PART000B", "|RECORD=34|OWNERINDEX=1|TEXT=UB",
            "|RECORD=2|OWNERINDEX=1|DESIGNATOR=1|ELECTRICAL=7|LOCATION.X=90|LOCATION.Y=100|PINLENGTH=10",
            "|RECORD=18|NAME=SIGNAL|LOCATION.X=100|LOCATION.Y=100|WIDTH=0"]
        for (marker, expected) in [("", 0), ("|SUPPRESSALL=F|CONNECTIONPAIRSTOSUPPRESS=SEU_UNC", 1), ("|ISACTIVE=F", 1)] {
            try schematicFixture(originalRecords + ["|RECORD=22|LOCATION.X=100|LOCATION.Y=100" + marker]).write(to: otherSheet)
            #expect(try findings().filter { ($0["message"] as? String)?.hasPrefix("Output pins [") == true }.count == expected)
        }
        try originalSheet.write(to: otherSheet)
        let matrix = "[ERC Connection Matrix]\n" + (1...17).map { "L\($0)=" + String(repeating: "N", count: 17) + "\n" }.joined()
        try Data((project + matrix).utf8).write(to: url)
        #expect(try findings().allSatisfy { ($0["message"] as? String)?.contains("conflicts with") != true })
        let session = try await ProjectSession.open(url, store: DocumentStore())
        #expect(session.compileOptions.ercConnectionMatrix?.count == 17)
        #expect(try await session.compiled().violations.allSatisfy { !$0.message.contains("conflicts with") })
        await session.close()
    }

    @Test func annotateKeepsLocksCompletesPackagesAndReopensNativeRecords() throws {
        let folder = try directory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sheet = folder.appending(path: "A.SchDoc"), project = folder.appending(path: "P.PrjPcb")
        let records = ["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|DESIGNATORLOCKED=T|PARTCOUNT=3|CURRENTPARTID=1|LIBREFERENCE=DUAL",
                       "|RECORD=34|OWNERINDEX=1|TEXT=U09", "|RECORD=1|UNIQUEID=PART0002|PARTCOUNT=3|CURRENTPARTID=2|LIBREFERENCE=DUAL",
                       "|RECORD=34|OWNERINDEX=3|TEXT=U?"]
        let original = schematicFixture(records)
        try original.write(to: sheet)
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n".utf8).write(to: project)
        let preview = try run(["annotate", project.path, "--preview", "--reset", "--json"])
        try #require(preview.0 == 0)
        let proposal = try #require(JSONSerialization.jsonObject(with: preview.1) as? [[String: String]])
        #expect(proposal.map { $0["proposed"] } == ["U09"])
        #expect(try Data(contentsOf: sheet) == original)
        try #require(run(["annotate", project.path, "--reset", "--save", "--json"]).0 == 0)
        let reopened = try SchematicDocument(contentsOf: sheet)
        #expect(SchematicObjects(reopened.schematic).components.map(\.reference) == ["U09", "U09"])
        #expect(reopened.problems.isEmpty)
        #expect(reopened.streams.first?.data == (try SchematicDocument(data: schematicFixture(Array(records.dropLast()) + ["|RECORD=34|OWNERINDEX=3|TEXT=U09"]))).streams.first?.data)
        try #require(run(["annotate", project.path, "--reset-only", "--save", "--json"]).0 == 0)
        #expect(try SchematicObjects(SchematicDocument(contentsOf: sheet).schematic).components.map(\.reference) == ["U09", "U09"])
    }

    private func directory() throws -> URL {
        let root = Corpus.package
        let folder = root.appending(path: ".build/b3-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    private func run(_ args: [String]) throws -> (Int32, Data) {
        let process = try TestProcess.run(Bundle(for: CompileCompletenessCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            args, mergeStandardError: true)
        let bytes = Data(process.out.utf8)
        return (process.status, bytes)
    }
}
#endif
