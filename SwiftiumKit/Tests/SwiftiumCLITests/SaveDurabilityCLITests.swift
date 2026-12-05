#if os(macOS)
import AltiumFormats
import CoreGraphics
import Foundation
import ImageIO
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
@testable import swiftium

private final class SaveDurabilityCLIMarker {}
@Suite struct SaveDurabilityCLITests {
    private func comparisonFixture(_ folder: URL) throws -> [String] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let sheet = folder.appending(path: "Sheet.SchDoc"), pdf = folder.appending(path: "Sheet.pdf")
        try schematicFixture(["|RECORD=31|USECUSTOMSHEET=T|CUSTOMX=100|CUSTOMY=100"]).write(to: sheet)
        let data = NSMutableData(), consumer = try #require(CGDataConsumer(data: data))
        var box = CGRect(x: 0, y: 0, width: 10, height: 10)
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        context.beginPDFPage(nil); context.endPDFPage(); context.closePDF()
        try (data as Data).write(to: pdf)
        return [sheet.path, "--pdf", pdf.path, "--page", "1", "--output", folder.appending(path: "Comparison").path]
    }

    @Test(arguments: ["ours-0-0.png", "reference-0-0.png"], SafeWrite.Step.allCases)
    func comparisonPNGFailureLeavesNoPartialTileOrTemporaryFile(name: String, step: SafeWrite.Step) throws {
        let folder = Corpus.package.appending(path: ".build/i1-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: name)
        let context = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        SafeWrite.$checkpoint.withValue({ at, target in
            if target == file && at == step { throw POSIXError(.EIO) }
        }) {
            #expect(throws: POSIXError(.EIO)) { try saveComparisonPNG(image, to: file) }
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func comparisonCLIPublishesReadablePNGTilesAndReport() throws {
        let folder = Corpus.package.appending(path: ".build/i1-cli/" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let arguments = try comparisonFixture(folder), output = folder.appending(path: "Comparison")
        let process = try TestProcess.run(Bundle(for: SaveDurabilityCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            ["compare-schematic-pdf"] + arguments, mergeStandardError: true)
        let log = Data(process.out.utf8)
        try #require(process.status == 0, "\(String(decoding: log, as: UTF8.self))")
        let report = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: output.appending(path: "native.json"))) as? [String: Any])
        #expect(try FileManager.default.contentsOfDirectory(atPath: output.path).sorted() == ["native.json", "ours-0-0.png", "reference-0-0.png"])
        for name in ["ours-0-0.png", "reference-0-0.png"] {
            let data = try Data(contentsOf: output.appending(path: name))
            let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(image.width == report["width"] as? Int && image.height == report["height"] as? Int)
        }
    }

    @Test func sheetScriptSaveMatchesWriterAndRemovesSupersededSnapshot() async throws {
        let folder = Corpus.package.appending(path: ".build/i1-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Sheet.SchDoc"), script = folder.appending(path: "script.json"), recovery = folder.appending(path: "Recovery")
        let original = schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=Unchanged|LOCATION.X=10|LOCATION.Y=10"])
        try original.write(to: file)
        try Data(#"[{"action":"size","size":"A3"},{"action":"snapshot"},{"action":"save"}]"#.utf8).write(to: script)
        let process = try TestProcess.run(Bundle(for: SaveDurabilityCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            ["sheet-script", file.path, "--script", script.path, "--recovery-dir", recovery.path, "--json"], mergeStandardError: true)
        let output = Data(process.out.utf8)
        try #require(process.status == 0, "\(String(decoding: output, as: UTF8.self))")
        let source = try SchematicDocument(data: original)
        let edited = try SchematicEdit.size(.a3).apply(to: source)
        let expected = try source.preservingData(edited.schematic)
        let bytes = try Data(contentsOf: file)
        #expect(bytes == expected)
        #expect(try SchematicDocument(data: bytes).schematic.all(SchematicNetLabel.init).map(\.text) == ["Unchanged"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: recovery.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["Recovery", "Sheet.SchDoc", "script.json"])
    }

    /// DF-134: `recover-save` applies the user's choice for a file an interrupted file-only save left torn.
    @Test(arguments: [true, false])
    func recoverSaveRestoresTheBackupOrKeepsTheFile(restore: Bool) async throws {
        let folder = Corpus.package.appending(path: ".build/df134-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Doc.SchDoc"), live = folder.appending(path: "Live"), crashed = folder.appending(path: "Crashed")
        let original = Data("original bytes".utf8), torn = Data("savednal bytes".utf8)
        try original.write(to: file)
        SafeWrite.$backupDirectory.withValue(live) {
            SafeWrite.$checkpoint.withValue({ at, target in
                if target == file, at == .createTemporary { throw POSIXError(.EACCES) }
                if target == file, at == .directorySync { try FileManager.default.copyItem(at: live, to: crashed); throw POSIXError(.EIO) }
            }) { #expect(throws: POSIXError(.EIO)) { try SafeWrite.write(Data("saved".utf8), to: file) } }
        }
        try torn.write(to: file)
        try await SafeWrite.$backupDirectory.withValue(crashed) {
            let refusal = try #require(await #expect(throws: InterruptedSave.self) { try await CatalogSession.open(file) })
            #expect("swiftium: \(refusal)" == "swiftium: An interrupted save left Doc.SchDoc different from its backup. Restore the backup or keep the file as it is.")
            try await recoverSaveCommand([file.path, restore ? "--restore-backup" : "--keep-file", "--json"])
        }
        #expect(try Data(contentsOf: file) == (restore ? original : torn))
        #expect(try FileManager.default.contentsOfDirectory(atPath: crashed.path).isEmpty)
    }

    /// DF-134: a CLI project edit refuses on a pending decision and points to `recover-save`.
    @Test func projectEditRefusesAPendingDecision() async throws {
        let folder = Corpus.package.appending(path: ".build/df134-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Project.PrjPcb"), live = folder.appending(path: "Live"), crashed = folder.appending(path: "Crashed")
        _ = try await ProjectFile.create(at: file)
        let original = try Data(contentsOf: file)
        SafeWrite.$backupDirectory.withValue(live) {
            SafeWrite.$checkpoint.withValue({ at, target in
                if target == file, at == .createTemporary { throw POSIXError(.EACCES) }
                if target == file, at == .directorySync { try FileManager.default.copyItem(at: live, to: crashed); throw POSIXError(.EIO) }
            }) { #expect(throws: POSIXError(.EIO)) { try SafeWrite.write(Data("[Design]\r\nSaved".utf8), to: file) } }
        }
        try (Data("[Design]\r\nTorn".utf8) + original.dropFirst(14)).write(to: file)
        await SafeWrite.$backupDirectory.withValue(crashed) {
            let refusal = await #expect(throws: CommandError.self) { try await projectEdit(["param", "set", file.path, "--name", "A", "--value", "1"]) }
            #expect("\(String(describing: refusal))".contains("recover-save"))
        }
        #expect(try Data(contentsOf: file) != original)
    }

    /// DF-134 (owner decision): a successful checked load clears the CLI's journal, backup and stage for the file.
    @Test(arguments: [true, false])
    func successfulLoadClearsWhatTheCLIOwns(fileHoldsNewBytes: Bool) async throws {
        let folder = Corpus.package.appending(path: ".build/df134-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Doc.SchDoc"), live = folder.appending(path: "Live"), planted = folder.appending(path: "Planted")
        let original = Data("original bytes".utf8)
        try original.write(to: file)
        SafeWrite.$backupDirectory.withValue(live) {
            SafeWrite.$checkpoint.withValue({ at, target in
                if target == file, at == .createTemporary { throw POSIXError(.EACCES) }
                if target == file, at == .directorySync { try FileManager.default.copyItem(at: live, to: planted); throw POSIXError(.EIO) }
            }) { #expect(throws: POSIXError(.EIO)) { try SafeWrite.write(Data("saved".utf8), to: file) } }
        }
        try #require(try FileManager.default.contentsOfDirectory(atPath: planted.path).count == 3)
        if !fileHoldsNewBytes { try original.write(to: file) }
        try SafeWrite.$backupDirectory.withValue(planted) { _ = try SafeWrite.readChecked(file) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: planted.path).isEmpty)
    }

    /// DF-134 (owner decision): the CLI never saves in place; a folder it cannot write refuses.
    @Test func cliSaveIntoReadOnlyFolderRefusesAndLeavesNoBackup() throws {
        let folder = Corpus.package.appending(path: ".build/df134-cli/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path); try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Sheet.SchDoc"), script = folder.appending(path: "script.json")
        let original = schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=Unchanged|LOCATION.X=10|LOCATION.Y=10"])
        try original.write(to: file)
        try Data(#"[{"action":"size","size":"A3"},{"action":"save"}]"#.utf8).write(to: script)
        let recovery = FileManager.default.temporaryDirectory.appending(path: "df134-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: recovery) }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        let process = try TestProcess.run(Bundle(for: SaveDurabilityCLIMarker.self).bundleURL.deletingLastPathComponent().appending(path: "swiftium"),
            ["sheet-script", file.path, "--script", script.path, "--recovery-dir", recovery.path, "--json"], mergeStandardError: true)
        #expect(process.status != 0)
        #expect(process.out.contains("the command line does not save in place"))
        #expect(try Data(contentsOf: file) == original)
        // The process never reached its private folder (default location, nothing journaled).
        #expect(!process.out.contains("SaveBackups"))
    }
}
#endif
