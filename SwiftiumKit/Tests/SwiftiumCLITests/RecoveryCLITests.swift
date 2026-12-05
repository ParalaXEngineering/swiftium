#if os(macOS)
import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

private final class RecoveryCLIMarker {}
@Suite struct RecoveryCLITests {
    private func run(_ arguments: [String], separateErrors: Bool = false) throws -> (Int32, Data, String) {
        let process = try TestProcess.run(Bundle(for: RecoveryCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            arguments + ["--json"], mergeStandardError: !separateErrors)
        return (process.status, Data(process.out.utf8), process.err)
    }
    @Test func recoveryListKeepsValidDocumentsAndReportsDamagedSnapshots() async throws {
        let root = Corpus.package
        let folder = root.appending(path: ".build/c4-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Project.PrjPcb"), directory = folder.appending(path: "Recovery")
        let bytes = Data("[Design]\r\nVersion=1.0\r\n".utf8)
        try bytes.write(to: file)
        let editor = ProjectParameterEditingSession.openProject(at: file, document: try ProjectDocument(data: bytes))
        let recovery = RecoveryStore(directory: directory, delay: .seconds(3600))
        await editor.enableRecovery(recovery)
        _ = try await editor.apply([.set(name: "Title", value: "Recovered")], base: await editor.current.token)
        try await recovery.flush()
        let damaged = directory.appending(path: "damaged.recovery"), corrupt = Data("corrupt snapshot".utf8)
        try corrupt.write(to: damaged)
        let result = try run(["recovery", "--directory", directory.path, "--action", "list"], separateErrors: true)
        #expect(result.0 == 0)
        let candidates = try #require(JSONSerialization.jsonObject(with: result.1) as? [[String: Any]])
        #expect(candidates.count == 2)
        #expect(candidates.contains { $0["path"] as? String == DocumentStore.locator(file.path) && $0["damaged"] as? Bool == false })
        let diagnostic = result.2
        #expect(diagnostic.contains("Cannot read recovery snapshot") && diagnostic.contains(damaged.path))
        #expect(try Data(contentsOf: damaged) == corrupt && Data(contentsOf: file) == bytes)
        let bad = try #require(candidates.first { $0["damaged"] as? Bool == true }?["path"] as? String)
        #expect(try run(["recovery", bad, "--directory", directory.path, "--action", "discard"]).0 == 0)
        let archived = try #require(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first { $0.pathExtension == "damaged" })
        #expect(try Data(contentsOf: archived) == corrupt)
        #expect(try await recovery.candidates().count == 1)
        let own = try #require(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first { $0.pathExtension == "recovery" })
        try corrupt.write(to: own)
        let ownList = try run(["recovery", "--directory", directory.path, "--action", "list"], separateErrors: true)
        let ownCandidates = try #require(JSONSerialization.jsonObject(with: ownList.1) as? [[String: Any]])
        #expect(ownCandidates.count == 1 && ownCandidates[0]["damaged"] as? Bool == true)
        #expect(try run(["recovery", file.path, "--directory", directory.path, "--action", "discard"]).0 == 0)
        #expect(!FileManager.default.fileExists(atPath: own.path))
        _ = try await editor.apply([.set(name: "Title", value: "After damaged discard")], base: await editor.current.token)
        try await recovery.flush()
        #expect(try await recovery.candidates().first?.damaged == false)
    }
    @Test func scriptsSnapshotRecoverUndoSaveAndDiscardPerDocument() async throws {
        let root = Corpus.package
        let folder = root.appending(path: ".build/c4-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Sheet.SchDoc"), directory = folder.appending(path: "Recovery"), script = folder.appending(path: "steps.json")
        let original = schematicFixture(["|RECORD=31"])
        try original.write(to: file)
        let flags = ["--script", script.path, "--recovery-dir", directory.path]
        try Data("[{\"action\":\"place\",\"record\":\"netLabel\",\"text\":\"Recovered\",\"points\":[{\"x\":1000000,\"y\":1000000}]},{\"action\":\"snapshot\"}]".utf8).write(to: script)
        let edit = try run(["sheet-script", file.path] + flags)
        try #require(edit.0 == 0, "\(String(decoding: edit.1, as: UTF8.self))")
        #expect(try Data(contentsOf: file) == original)
        let list = try run(["recovery", "--directory", directory.path, "--action", "list"])
        let candidates = try #require(JSONSerialization.jsonObject(with: list.1) as? [[String: Any]])
        #expect(candidates.count == 1 && candidates[0]["externalChange"] as? Bool == false)
        #expect(candidates[0]["bookmark"] == nil)
        #expect(try run(["sheet-script", file.path] + flags).0 != 0)
        #expect(try Data(contentsOf: file) == original)
        try Data("[{\"action\":\"undo\"},{\"action\":\"redo\"},{\"action\":\"save\"}]".utf8).write(to: script)
        let recovered = try run(["sheet-script", file.path, "--recover"] + flags)
        try #require(recovered.0 == 0, "\("\(String(decoding: recovered.1, as: UTF8.self))")")
        #expect(try SchematicDocument(contentsOf: file).schematic.all(SchematicNetLabel.init).map(\.text) == ["Recovered"])
        #expect(try await RecoveryStore(directory: directory).candidates().isEmpty)
        // Library scripts use the same recovery operations, including explicit discard.
        for ext in ["SchLib", "PcbLib"] {
            let library = folder.appending(path: "Library." + ext)
            try await LibraryFile.create(at: library)
            try Data("[{\"action\":\"add-item\",\"name\":\"Recovered item\"},{\"action\":\"snapshot\"}]".utf8).write(to: script)
            let edited = try run(["library-script", library.path] + flags)
            try #require(edited.0 == 0, "\(String(decoding: edited.1, as: UTF8.self))")
            try Data("[{\"action\":\"save\"}]".utf8).write(to: script)
            let saved = try run(["library-script", library.path, "--recover"] + flags)
            try #require(saved.0 == 0, "\(String(decoding: saved.1, as: UTF8.self))")
            #expect(try await RecoveryStore(directory: directory).candidates().isEmpty)
        }
    }
    @Test func projectRecoveryExportsVerifiedCopy() async throws {
        let root = Corpus.package
        let folder = root.appending(path: ".build/c4-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Project.PrjPcb"), output = folder.appending(path: "Recovered.PrjPcb"), directory = folder.appending(path: "Recovery")
        let bytes = Data("[Design]\r\nVersion=1.0\r\n".utf8)
        try bytes.write(to: file)
        let editor = ProjectParameterEditingSession.openProject(at: file, document: try ProjectDocument(data: bytes))
        let recovery = RecoveryStore(directory: directory, delay: .seconds(3600))
        await editor.enableRecovery(recovery)
        _ = try await editor.apply([.set(name: "Title", value: "Recovered")], base: await editor.current.token)
        try await recovery.flush()
        let result = try run(["recovery", file.path, "--directory", directory.path, "--action", "recover", "--output", output.path])
        try #require(result.0 == 0, "\(String(decoding: result.1, as: UTF8.self))")
        #expect(try ProjectDocument(data: Data(contentsOf: output)).parameters["TITLE"] == "Recovered")
        #expect(try Data(contentsOf: file) == bytes)
        #expect(try run(["recovery", file.path, "--directory", directory.path, "--action", "recover", "--output", file.path]).0 != 0)
        #expect(try Data(contentsOf: file) == bytes)
    }
    @Test(arguments: [false, true]) func mixedSymbolImagesRecoverSaveAndReopenThroughCLI(embeddedFirst: Bool) async throws {
        let folder = Corpus.package.appending(path: ".build/i9-recovery-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // Public two-pixel PNG; embedded form is a BMP in the library Storage stream.
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAADklEQVR4nGP4z8AAQv8BD/kD/YURmXYAAAAASUVORK5CYII="))
        let imageFile = folder.appending(path: "Logo.png"), file = folder.appending(path: "Mixed.SchLib")
        try png.write(to: imageFile)
        let expected = try SheetImage(data: png, filename: "Logo.png")
        let archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
        let initial = try LibraryEdit.add(archive.newItem(named: "Second", in: archive.original)).apply(to: archive.original)
        let original = try archive.preservingData(initial); try original.write(to: file)
        let directory = folder.appending(path: "Recovery"), script = folder.appending(path: "steps.json")
        var steps: [[String: Any]] = initial.order.enumerated().map { index, item in
            ["action": "image", "item": initial.items[item]!.name, "file": imageFile.path,
             "embedded": index == 0 ? embeddedFirst : !embeddedFirst,
             "points": [["x": 1_000_000, "y": 1_000_000], ["x": 3_000_000, "y": 2_000_000]]]
        }
        steps.append(["action": "snapshot"])
        try JSONSerialization.data(withJSONObject: steps).write(to: script)
        let flags = ["--script", script.path, "--recovery-dir", directory.path]
        let snapshot = try run(["library-script", file.path] + flags)
        try #require(snapshot.0 == 0, "\(String(decoding: snapshot.1, as: UTF8.self))")
        #expect(try Data(contentsOf: file) == original)
        try JSONSerialization.data(withJSONObject: [["action": "save"]]).write(to: script)
        let recovered = try run(["library-script", file.path, "--recover"] + flags)
        try #require(recovered.0 == 0, "\(String(decoding: recovered.1, as: UTF8.self))")
        let saved = try await EditableLibraryArchive(data: Data(contentsOf: file), kind: .schematic, sourceURL: file).original
        for (index, item) in saved.order.enumerated() {
            let sheet = try #require(saved.items[item]?.schematic), embedded = index == 0 ? embeddedFirst : !embeddedFirst
            #expect(sheet.embeddedImages == (embedded ? ["Logo.png": expected.data.bitmap] : [:]))
            #expect(sheet.imageAssets["Logo.png"] == (embedded ? expected.data.bitmap : png))
            #expect(sheet.imageProblems.isEmpty)
        }
        #expect(try Data(contentsOf: imageFile) == png)
    }

    @Test func externalChangeRefusesCLIRecoveryAndDiscardKeepsFile() throws {
        let root = Corpus.package
        let folder = root.appending(path: ".build/c4-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Sheet.SchDoc"), directory = folder.appending(path: "Recovery"), script = folder.appending(path: "steps.json")
        try schematicFixture(["|RECORD=31"]).write(to: file)
        try Data("[{\"action\":\"parameters\",\"parameters\":[[\"Title\",\"Recovered\"]]},{\"action\":\"snapshot\"}]".utf8).write(to: script)
        let flags = ["--script", script.path, "--recovery-dir", directory.path]
        let edited = try run(["sheet-script", file.path] + flags)
        try #require(edited.0 == 0, "\(String(decoding: edited.1, as: UTF8.self))")
        let external = schematicFixture(["|RECORD=31|CUSTOMX=2000"])
        try external.write(to: file)
        try Data("[]".utf8).write(to: script)
        let recover = try run(["sheet-script", file.path, "--recover"] + flags)
        #expect(recover.0 != 0 && String(decoding: recover.1, as: UTF8.self).contains("changed"))
        #expect(try Data(contentsOf: file) == external)
        #expect(try run(["recovery", file.path, "--directory", directory.path, "--action", "discard"]).0 == 0)
        #expect(try Data(contentsOf: file) == external)
    }
}
#endif
