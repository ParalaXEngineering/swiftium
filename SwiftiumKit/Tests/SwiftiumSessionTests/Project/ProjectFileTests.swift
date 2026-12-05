import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

@Suite struct ProjectFileTests {
    @Test func createAddRemoveReopenAndConflict() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Generated.PrjPcb")
        let initial = try await ProjectFile.create(at: url)
        await #expect(throws: (any Error).self) { try await ProjectFile.create(at: url) }
        let file = folder.appendingPathComponent("Parts.OutJob")
        try Data([1,2,3]).write(to: file)
        let added = try await ProjectFile.add(file, to: url, document: initial)
        let opened = try await ProjectSession.open(url)
        #expect(opened.references.count == 1)
        #expect(opened.references.first?.status == .found)
        #expect(try Data(contentsOf: file) == Data([1,2,3]))
        await #expect(throws: (any Error).self) { try await ProjectFile.add(file, to: url, document: initial) }
        let removed = try await ProjectFile.remove(section: "Document1", from: url, document: added)
        #expect(removed.preservingData() == initial.preservingData())
        #expect(try ProjectDocument(contentsOf: url).preservingData() == initial.preservingData())
        await opened.close()
    }
    /// B1819: Rename moves the sheet file and rewrites only its DocumentPath; a taken or invalid name is refused unchanged, a
    /// case-only rename moves the file; the sheet symbol edits rename every `;` part naming it (folder kept, others untouched).
    @Test func renameSheetMovesTheFileAndRewritesItsDocumentPathOnly() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Test.PrjPcb"), sheet = folder.appendingPathComponent("Power.SchDoc"), other = folder.appendingPathComponent("Top.SchDoc")
        try await SheetFile.create(at: sheet); try await SheetFile.create(at: other)
        var project = try await ProjectFile.add(sheet, to: url, document: try await ProjectFile.create(at: url))
        project = try await ProjectFile.add(other, to: url, document: project)
        let bytes = try Data(contentsOf: url), sheetBytes = try Data(contentsOf: sheet)
        for bad in ["", "a/b", "Top", "x;y", ".hidden"] {
            await #expect(throws: (any Error).self, "\(bad)") { try await ProjectFile.renameSheet(section: "Document1", to: bad, in: url, document: project) }
        }
        let unchanged = try Data(contentsOf: url)
        #expect(unchanged == bytes && FileManager.default.fileExists(atPath: sheet.path))
        let renamed = try await ProjectFile.renameSheet(section: "Document1", to: "Supply", in: url, document: project)
        let moved = try Data(contentsOf: renamed.file)
        #expect(renamed.file.lastPathComponent == "Supply.SchDoc" && !FileManager.default.fileExists(atPath: sheet.path) && moved == sheetBytes)
        let reopened = try ProjectDocument(contentsOf: url)
        #expect(reopened.sections.first { $0.name == "Document1" }?.value("DocumentPath") == "Supply.SchDoc")
        let expected = try ProjectDocument(data: bytes).renamingDocument(section: "Document1", to: "Supply.SchDoc")
        #expect(reopened.preservingData() == expected.preservingData())
        let cased = try await ProjectFile.renameSheet(section: "Document1", to: "SUPPLY.SchDoc", in: url, document: reopened)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(names.contains("SUPPLY.SchDoc") && cased.document.sections.first { $0.name == "Document1" }?.value("DocumentPath") == "SUPPLY.SchDoc")
        // Sheet symbol file names.
        var top = Schematic()
        for text in ["Power.SchDoc", "sub\\power.schdoc;Other.SchDoc", "Other.SchDoc"] {
            var node = SchematicNode.altiumDefault(.sheetFileName); node.content = .text(text); node.properties["TEXT"] = text
            top.drawingOrder.append(top.nodes.append(node))
        }
        let edits = ProjectFile.sheetSymbolEdits(in: top, renaming: "Power.SchDoc", to: "Supply.SchDoc")
        let texts = edits.compactMap { if case let .replace(_, node, _) = $0, case let .text(t) = node.content, node.properties["TEXT"] == t { t } else { nil } }
        #expect(texts == ["Supply.SchDoc", "sub\\Supply.SchDoc;Other.SchDoc"])
    }
    /// B1852: two project sheets with the same file name in different folders: renaming either is refused (symbols name a file only).
    @Test func renameSheetIsRefusedWhenAnotherSheetHasTheSameFileName() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sub = folder.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Test.PrjPcb"), a = folder.appendingPathComponent("Power.SchDoc"), b = sub.appendingPathComponent("Power.SchDoc")
        try await SheetFile.create(at: a); try await SheetFile.create(at: b)
        var project = try await ProjectFile.add(a, to: url, document: try await ProjectFile.create(at: url))
        project = try await ProjectFile.add(b, to: url, document: project)
        await #expect(throws: (any Error).self) { try await ProjectFile.renameSheet(section: "Document1", to: "Supply", in: url, document: project) }
        #expect(FileManager.default.fileExists(atPath: a.path))
    }
    @Test func addedSheetUsesFileHeaderIdentityWithoutChangingTheSheet() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Test.PrjPcb"), sheet = folder.appendingPathComponent("Sheet.SchDoc")
        let bytes = Data(TestCFB([("FileHeader", schBlock("|HEADER=Protel for Windows - Schematic Capture Binary File Version 5.0|UNIQUEID=ABCDEFGH|WEIGHT=1") + schBlock("|RECORD=31"))]).bytes)
        try bytes.write(to: sheet)
        let initial = try await ProjectFile.create(at: url)
        _ = try await ProjectFile.add(sheet, to: url, document: initial)
        let project = try ProjectDocument(contentsOf: url)
        #expect(project.sections.first { $0.name == "Document1" }?.value("DocumentUniqueId") == "ABCDEFGH")
        #expect(try Data(contentsOf: sheet) == bytes)
        // A differently spelled lexical route to the same file is still a duplicate.
        await #expect(throws: (any Error).self) { try await ProjectFile.add(folder.appendingPathComponent("./Sheet.SchDoc"), to: url, document: project) }
    }

}

extension ProjectFileTests {
    @Test func concurrentWritesThroughAliasRefuseTheStaleSnapshot() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Test.PrjPcb"), alias = folder.appendingPathComponent("Alias.PrjPcb")
        let initial = try await ProjectFile.create(at: url)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: url)
        let first = try initial.addingDocument(path: "First.OutJob"), second = try initial.addingDocument(path: "Second.OutJob")
        let gate = ProjectWriteGate()
        let task = Task { try await ProjectFile.write(first, to: url, expected: initial.originalData) { await gate.pause() } }
        await gate.entered()
        let other = Task { try await ProjectFile.write(second, to: alias, expected: initial.originalData) }
        let deadline = ContinuousClock.now + .seconds(5)
        while await ProjectFile.queuedWrites(for: url) == 0, ContinuousClock.now < deadline { await Task.yield() }
        #expect(await ProjectFile.queuedWrites(for: url) == 1)
        await gate.resume()
        try await task.value
        await #expect(throws: (any Error).self) { try await other.value }
        #expect(try Data(contentsOf: url) == first.preservingData())
    }

    @Test func nativeCorpusMembershipIdentitiesSurviveAddAndReopen() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("Identity.PrjPcb")
        var generated = try await ProjectFile.create(at: target), checked = Set<String>()
        for root in [Corpus.root, Corpus.refs, Corpus.libraries] {
            for projectURL in nativeProjectFiles(in: root) {
                let native = try ProjectDocument(contentsOf: projectURL)
                for section in native.sections {
                    guard let path = section.value("DocumentPath"), let identity = section.value("DocumentUniqueId"), !identity.isEmpty else { continue }
                    let file = projectURL.deletingLastPathComponent().appendingPathComponent(path.replacingOccurrences(of: "\\", with: "/"))
                    let ext = file.pathExtension.lowercased()
                    guard ["pcbdoc", "schlib", "pcblib"].contains(ext), !checked.contains(ext), FileManager.default.fileExists(atPath: file.path) else { continue }
                    let before = try Data(contentsOf: file)
                    #expect(try ProjectDocument.documentUniqueID(contentsOf: file) == identity)
                    generated = try await ProjectFile.add(file, to: target, document: generated)
                    #expect(try ProjectDocument(contentsOf: target).sections.last { $0.name.hasPrefix("Document") }?.value("DocumentUniqueId") == identity)
                    #expect(try Data(contentsOf: file) == before)
                    checked.insert(ext)
                }
                if checked.count == 3 { break }
            }
        }
        if checked.count < 3 { try Test.cancel("Native project membership corpus missing for \(Set(["pcbdoc", "schlib", "pcblib"]).subtracting(checked))") }
        #expect(checked == ["pcbdoc", "schlib", "pcblib"])
    }
}

private actor ProjectWriteGate {
    private var arrived = false
    private var arrival: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?
    func pause() async {
        arrived = true; arrival?.resume(); arrival = nil
        await withCheckedContinuation { release = $0 }
    }
    func entered() async {
        if arrived { return }
        await withCheckedContinuation { arrival = $0 }
    }
    func resume() { release?.resume(); release = nil }
}


extension ProjectFileTests {
    @Test func asciiBoardMembershipKeepsItsNativeIdentity() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Test.PrjPcb"), board = folder.appendingPathComponent("Board.PcbDoc")
        let bytes = Data("|RECORD=Board|KIND=Protel_Advanced_PCB|UNIQUEID=ABCDEFGH|\r\n".utf8)
        try bytes.write(to: board)
        let initial = try await ProjectFile.create(at: url)
        _ = try await ProjectFile.add(board, to: url, document: initial)
        #expect(try ProjectDocument(contentsOf: url).sections.first { $0.name == "Document1" }?.value("DocumentUniqueId") == "ABCDEFGH")
        #expect(try Data(contentsOf: board) == bytes)
    }
}


private func nativeProjectFiles(in root: URL) -> [URL] {
    return Corpus.files(under: root.resolvingSymlinksInPath()).filter { $0.pathExtension.lowercased() == "prjpcb" }
}

extension ProjectFileTests {
    @Test func backslashesInActualPathComponentsRefuseWithoutWriting() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Test.PrjPcb")
        let initial = try await ProjectFile.create(at: url)
        for path in ["Control\\Top.OutJob", "Control\\Boards/Top.OutJob"] {
            let file = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let bytes = Data("[Output]\r\nKeep=1\r\n".utf8)
            try bytes.write(to: file)
            await #expect(throws: (any Error).self) { try await ProjectFile.add(file, to: url, document: initial) }
            #expect(try Data(contentsOf: url) == initial.preservingData())
            #expect(try Data(contentsOf: file) == bytes)
        }
    }

    @Test func nativeDraftsmanMembershipRemoveReaddPreservesIdentityAndBytes() async throws {
        let file = Corpus.root.appendingPathComponent("urukul/design/PCB/Urukul.PCBDwf").resolvingSymlinksInPath()
        let source = Corpus.root.appendingPathComponent("urukul/design/PCB/Urukul.PrjPCB")
        guard FileManager.default.fileExists(atPath: file.path), FileManager.default.fileExists(atPath: source.path) else { try Test.cancel("Native Urukul Draftsman/project corpus missing") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let projectBytes = try Data(contentsOf: source), fileBytes = try Data(contentsOf: file)
        let native = try ProjectDocument(data: projectBytes)
        let section = try #require(native.sections.first { $0.value("DocumentPath")?.lowercased().hasSuffix("urukul.pcbdwf") == true })
        #expect(section.value("DocumentUniqueId") == "HKQUQIGI")
        #expect(try ProjectDocument.documentUniqueID(contentsOf: file) == "HKQUQIGI")
        let url = folder.appendingPathComponent("Membership.PrjPcb")
        // Only a disposable project is changed; the private native source and drawing stay in place.
        try projectBytes.write(to: url)
        let removed = try await ProjectFile.remove(section: section.name, from: url, document: native)
        let added = try await ProjectFile.add(file, to: url, document: removed)
        #expect(added.preservingData().range(of: Data("DocumentUniqueId=HKQUQIGI\r\n".utf8)) != nil)
        let opened = try await ProjectSession.open(url)
        let drawing = try #require(opened.references.first { $0.kind == "pcbdwf" })
        #expect(drawing.status == .found, "\(drawing)")
        #expect(drawing.candidates.contains { DocumentStore.locator($0) == DocumentStore.locator(file.path) }, "\(drawing)")
        #expect(try Data(contentsOf: file) == fileBytes)
        #expect(try Data(contentsOf: source) == projectBytes)
        await opened.close()
    }
}

extension ProjectFileTests {
    @Test func exclusiveCreationPreservesFileAppearingDuringStaging() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Race.PrjPcb"), external = Data("External owner data".utf8)
        let document = try ProjectDocument.newProject()
        await #expect(throws: (any Error).self) {
            try await ProjectFile.write(document, to: url, expected: nil) { try? external.write(to: url) }
        }
        #expect(try Data(contentsOf: url) == external)
    }
}
