import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

@Suite struct OutputJobEditingTests {
    @Test func nativeStructuralRoundTripKeepsOpaqueRecordsThroughHistoryAndReopen() async throws {
        guard FileManager.default.fileExists(atPath: Corpus.root.path) else { try Test.cancel("Native OutJob corpus unavailable") }
        let files = Corpus.files(under: Corpus.root.resolvingSymlinksInPath()).filter { $0.pathExtension.lowercased() == "outjob" }
        guard !files.isEmpty else { try Test.cancel("Native OutJob corpus unavailable") }
        let folder = Corpus.package.appending(path: ".build/outjob-native-structure/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var eligible = 0
        for url in files {
            let bytes = try Data(contentsOf: url), source = try OutputJobText(data: bytes)
            if let issue = source.authoringIssue() { print("OutJob structural read-only: \(url.lastPathComponent): \(issue)"); continue }
            eligible += 1
            let count = try OutputJob(data: bytes).groups[0].outputs.count
            let file = folder.appending(path: UUID().uuidString + ".OutJob")
            try bytes.write(to: file)
            let editor = try await OutputJobEditingSession.open(at: file)
            let addition = OutputJobCommand(.addOutput(generator: .drill, name: "Release Drill", source: "boards/Native.PcbDoc", medium: nil))
            _ = try await editor.apply([addition], base: await editor.current.token)
            let appended = await editor.current.document.originalData
            _ = try await editor.apply([.init(.moveOutput(output: count + 1, to: 1)), .init(.moveOutput(output: 1, to: count + 1))], base: await editor.current.token)
            #expect(await editor.current.document.originalData == appended, "\(url.path)")
            _ = try await editor.apply([.init(.deleteOutput(count + 1))], base: await editor.current.token)
            #expect(await editor.current.document.originalData == bytes, "\(url.path)")
            #expect(await editor.state().dirty == false)
            _ = try await editor.undo(); try await editor.save()
            #expect(try Data(contentsOf: file) == appended)
            let reopened = try await OutputJobEditingSession.open(at: file)
            #expect(await reopened.current.document.originalData == appended)
            _ = try await editor.redo(); try await editor.save()
            #expect(try Data(contentsOf: file) == bytes)
        }
        #expect(eligible > 0, "Every native job refused structural authoring")
        print("OutJob structural native fixtures: \(eligible)/\(files.count) strict layouts exercised")
    }
    @Test(arguments: [String.Encoding.utf8, .windowsCP1252])
    func sharedStoreFlushAndRecoverRestoresExactBytes(_ encoding: String.Encoding) async throws {
        let folder = Corpus.package.appending(path: ".build/q8b-recovery/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "J.OutJob"), directory = folder.appending(path: "Recovery")
        let text = "[OutputJobFile]\r\nVersion=1.0\r\n[OutputGroup1]\r\nVariantName = Old  \r\nOutputMedium1=PDF\r\nOutputType1=Print\r\nOutputName1=90°\r\nOutputVariantName1=\r\nOutputEnabled1=1\r\nOutputEnabled1_OutputMedium1=3"
        let bom = encoding == .utf8 ? Data([0xEF, 0xBB, 0xBF]) : Data()
        let original = bom + (try #require(text.data(using: encoding)))
        let expected = bom + (try #require(text.replacingOccurrences(of: "VariantName = Old  \r\n", with: "VariantName = Production  \r\nVariantScope=1\r\n")
            .replacingOccurrences(of: "OutputEnabled1=1", with: "OutputEnabled1=0").data(using: encoding)))
        try original.write(to: file)
        let recovery = RecoveryStore(directory: directory, delay: .seconds(3600)), store = DocumentStore(recovery: recovery)
        let editor = try await store.outputJobEditor(at: file)
        _ = try await editor.apply([.init(.setEnabled(output: 1, false)), .init(.setGroupVariant("Production"))], base: await editor.current.token)
        try await store.snapshotUnsavedWork()
        let candidates = try await recovery.candidates()
        #expect(candidates.count == 1 && candidates.first?.path == file.resolvingSymlinksInPath().path)
        #expect(candidates.first?.externalChange == false && candidates.first?.damaged == false)
        #expect(try Data(contentsOf: file) == original)

        let relaunched = RecoveryStore(directory: directory, delay: .seconds(3600)), fresh = DocumentStore(recovery: relaunched)
        try await fresh.recover(at: file)
        let restored = try await fresh.outputJobEditor(at: file)
        #expect(await restored.current.document.originalData == expected)
        #expect(await restored.state().dirty)
        #expect(try await restored.outputJob().groups[0].variantName == "Production")
        #expect(try Data(contentsOf: file) == original)
        _ = try await restored.undo()
        #expect(await restored.current.document.originalData == original)
        #expect(await restored.state().dirty == false)
        _ = try await restored.redo()
        #expect(await restored.current.document.originalData == expected)
        try await restored.save()
        #expect(try Data(contentsOf: file) == expected)
        #expect(try await relaunched.candidates().isEmpty)
    }

    @Test func sharedSessionHistorySaveAndConflict() async throws {
        let folder = Corpus.package.appending(path: ".build/q8b-session/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "J.OutJob"), alias = folder.appending(path: "Alias.OutJob")
        let original = Data("[OutputJobFile]\nVersion=1.0\n[OutputGroup1]\nVariantName=\nOutputMedium1=PDF\nOutputType1=Print\nOutputVariantName1=\nOutputEnabled1=1\nOutputEnabled1_OutputMedium1=3\n".utf8)
        try original.write(to: file)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
        let project = try ProjectDocument(data: Data("[Design]\n[ProjectVariant1]\nDescription=Production\n".utf8))
        let store = DocumentStore(), editor = try await store.outputJobEditor(at: file, variantNames: project.variantNames)
        #expect(try await store.outputJobEditor(at: alias, variantNames: project.variantNames) === editor)
        let other = try ProjectDocument(data: Data("[Design]\n[ProjectVariant1]\nDescription=Other\n".utf8))
        // A project whose variants changed shares the same editor; its commands carry the new names.
        #expect(try await store.outputJobEditor(at: file, variantNames: other.variantNames) === editor)
        try await editor.save()
        #expect(try Data(contentsOf: file) == original)
        let base = await editor.current.token, lease = try await editor.acquireControl(client: "Q8b")
        await #expect(throws: (any Error).self) { _ = try await editor.apply([.init(.setEnabled(output: 1, false))], base: base) }
        await #expect(throws: (any Error).self) { _ = try await editor.apply([.init(.setEnabled(output: 1, false)), .init(.setGroupVariant("Unknown"))], base: base, as: lease) }
        #expect(await editor.current.document.originalData == original)
        #expect(await editor.state().dirty == false)
        _ = try await editor.apply([.init(.setEnabled(output: 1, false)), .init(.setGroupVariant("Production"))], base: base, as: lease)
        #expect(await editor.state().dirty)
        let changed = await editor.current.document.originalData
        _ = try await editor.undo(as: lease)
        #expect(await editor.current.document.originalData == original)
        #expect(await editor.state().dirty == false)
        _ = try await editor.redo(as: lease)
        #expect(await editor.current.document.originalData == changed)
        try await editor.save(as: lease)
        #expect(await editor.state().dirty == false)
        #expect(try Data(contentsOf: file) == changed)
        #expect(try await editor.outputJob().groups[0].variantName == "Production")
        _ = try await editor.undo(as: lease)
        try await editor.save(as: lease)
        #expect(try Data(contentsOf: file) == original)
        _ = try await editor.redo(as: lease)
        let external = original + Data(";external\n".utf8)
        try external.write(to: file)
        await #expect(throws: (any Error).self) { try await editor.save(as: lease) }
        #expect(try Data(contentsOf: file) == external)
        try await editor.releaseControl(lease)
    }
    /// B1938 (noj01 r2): a job without outputs gets its variant first, outputs after; the scope is written with the variant, so the
    /// output added later follows the job's variant as Altium runs it.
    @Test func variantSetOnAnEmptyJobScopesTheOutputsAddedLater() async throws {
        let folder = Corpus.package.appending(path: ".build/noj01-empty/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "J.OutJob")
        try Data("[OutputJobFile]\r\nVersion=1.0\r\n[OutputGroup1]\r\nVariantName=[No Variations]\r\n".utf8).write(to: file)
        let editor = try await OutputJobEditingSession.open(at: file, variantNames: ["A"])
        _ = try await editor.apply([.init(.setGroupVariant("A"), variantNames: ["A"])], base: await editor.current.token)
        _ = try await editor.apply([.init(.addOutput(generator: .drill, name: "D", source: "boards/Native.PcbDoc", medium: nil))], base: await editor.current.token)
        try await editor.save()
        let group = try OutputJob(contentsOf: file).groups[0]
        #expect(group.variantScope == 1 && group.variantName == "A" && group.appliedVariant(group.outputs[0]) == "A")
    }
    /// Q8-ui: a project variant created or renamed after the editor opened is accepted through the command's names, with the
    /// pending edit, its history and the bytes kept; the opening names still refuse it.
    @Test func variantChangesKeepTheSharedEditor() async throws {
        let folder = Corpus.package.appending(path: ".build/q8ui-variants/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "J.OutJob")
        let original = Data("[OutputJobFile]\r\nVersion=1.0\r\n[OutputGroup1]\r\nVariantName=\r\nOutputMedium1=PDF\r\nOutputType1=Print\r\nOutputVariantName1=\r\nOutputEnabled1=1\r\nOutputEnabled1_OutputMedium1=1\r\n".utf8)
        try original.write(to: file)
        let store = DocumentStore(), editor = try await store.outputJobEditor(at: file, variantNames: ["Production"])
        _ = try await editor.apply([.init(.setEnabled(output: 1, false))], base: await editor.current.token)
        let disabled = await editor.current.document.originalData
        // Renamed Production to Lite: the store keeps the editor and its pending edit.
        #expect(try await store.outputJobEditor(at: file, variantNames: ["Lite"]) === editor)
        await #expect(throws: (any Error).self) { _ = try await editor.apply([.init(.setGroupVariant("Lite"))], base: await editor.current.token) }
        await #expect(throws: (any Error).self) {
            _ = try await editor.apply([.init(.setGroupVariant("Production"), variantNames: ["Lite"])], base: await editor.current.token)
        }
        _ = try await editor.apply([.init(.setGroupVariant("Lite"), variantNames: ["Lite"])], base: await editor.current.token)
        #expect(try await editor.outputJob().groups[0].variantName == "Lite")
        #expect(await editor.current.document.originalData == Data(String(decoding: disabled, as: UTF8.self).replacingOccurrences(of: "VariantName=\r\nOutputMedium1", with: "VariantName=Lite\r\nVariantScope=1\r\nOutputMedium1").utf8))
        _ = try await editor.undo()
        #expect(await editor.current.document.originalData == disabled)
        _ = try await editor.undo()
        #expect(await editor.current.document.originalData == original)
        #expect(await editor.state().dirty == false)
    }
    @Test func corpusPreservesEveryByteAndOnlyPatchesExpectedLines() async throws {
        // contentsOfDirectory follows the corpus symlink without following unrelated implementation trees.
        func files(_ directory: URL) throws -> [URL] {
            var result: [URL] = []
            for url in try FileManager.default.contentsOfDirectory(at: directory.resolvingSymlinksInPath(), includingPropertiesForKeys: [.isDirectoryKey]) {
                if try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true { result += try files(url) }
                else if url.pathExtension.lowercased() == "outjob" { result.append(url) }
            }
            return result
        }
        guard FileManager.default.fileExists(atPath: Corpus.root.path) else { try Test.cancel("OutJob corpus unavailable") }
        // The folders the former single corpus held: public boards, templates and specimens, and the private test boards.
        let urls = try ([Corpus.root, Corpus.templates] + Corpus.privateTestBoards.map { Corpus.privateBoards.appending(path: $0) })
            .filter { FileManager.default.fileExists(atPath: $0.path) }.flatMap { try files($0) }
        guard !urls.isEmpty else { try Test.cancel("OutJob corpus unavailable") }
        let folder = Corpus.package.appending(path: ".build/q8b-corpus/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var sawCRLF = false, sawCP1252 = false
        for url in urls {
            let bytes = try Data(contentsOf: url), original = try OutputJobText(data: bytes), job = try OutputJob(data: bytes)
            let destination = folder.appending(path: UUID().uuidString + ".OutJob")
            try bytes.write(to: destination)
            let editor = try await OutputJobEditingSession.open(at: destination)
            try await editor.save()
            #expect(try Data(contentsOf: destination) == bytes)
            #expect(original.originalData == bytes, "\(url.lastPathComponent)")
            sawCRLF = sawCRLF || bytes.range(of: Data([13, 10])) != nil
            sawCP1252 = sawCP1252 || String(data: bytes, encoding: .utf8) == nil
            let group = try #require(job.groups.first)
            let output = try #require(group.outputs.first { !$0.media.isEmpty } ?? group.outputs.first)
            let key = "OutputEnabled\(output.index)"
            let changed = try original.replacing(.setEnabled(output: output.index, !output.enabled), group: group.index)
            let encoding: String.Encoding = String(data: bytes, encoding: .utf8) == nil ? .windowsCP1252 : .utf8
            let before = try #require(String(data: bytes, encoding: encoding)).components(separatedBy: "\n")
            let after = try #require(String(data: changed.originalData, encoding: encoding)).components(separatedBy: "\n")
            #expect(before.count == after.count)
            let differences = zip(before, after).filter { $0 != $1 }
            var expectedKeys = Set([key])
            // B212: the enable medium's position follows the enable state (disable zeroes it, enable takes a slot).
            let home = group.enableMedium(for: output.type)
            if output.enabled, let home, output.mediumPositions?[home] != nil { expectedKeys.insert(key + "_OutputMedium" + String(home)) }
            if !output.enabled && (home.map { output.mediumPositions?[$0] == nil } ?? output.media.isEmpty) {
                let medium = try #require(home ?? (group.media.first { $0.name == group.targetMedium } ?? group.media.first { $0.index == 1 })?.index)
                expectedKeys.insert(key + "_OutputMedium" + String(medium))
            }
            #expect(differences.count == expectedKeys.count)
            #expect(Set(differences.map { String($0.0.prefix { $0 != "=" }) }) == expectedKeys)
            #expect(Set(differences.map { String($0.1.prefix { $0 != "=" }) }) == expectedKeys)
            #expect(try OutputJob(data: changed.originalData).groups[0].outputs.first { $0.index == output.index }?.enabled == !output.enabled)
            if !output.media.isEmpty {
                #expect(try changed.replacing(.setEnabled(output: output.index, output.enabled), group: group.index).originalData == bytes)
            }
            _ = try await editor.apply([.init(.setEnabled(output: output.index, !output.enabled), group: group.index)], base: await editor.current.token)
            try await editor.save()
            #expect(try Data(contentsOf: destination) == changed.originalData)
            _ = try await editor.undo()
            try await editor.save()
            #expect(try Data(contentsOf: destination) == bytes)
            let variants = try original.replacing(.setGroupVariant("Q8b")).replacing(.setOutputVariant(output: output.index, "Q8b"))
            let switched = try #require(OutputJob(data: variants.originalData).groups.first)
            #expect(switched.variantName == "Q8b" && switched.ownVariant(switched.outputs.first { $0.index == output.index }!) == "Q8b")
            let restored = try variants.replacing(.setGroupVariant(group.variantName)).replacing(.setOutputVariant(output: output.index, output.variantName))
            // Following the job under VariantScope=0 writes the job's name: an empty one runs no variant there (B1937).
            let restoredName = output.variantName.isEmpty ? group.variantName : output.variantName
            let reread = try #require(OutputJob(data: restored.originalData).groups.first)
            let restoredLines = try #require(String(data: restored.originalData, encoding: encoding)).components(separatedBy: "\n")
            let changes = Set(restoredLines).subtracting(before).map { String($0.prefix { $0 != "\r" }) }
            #expect(reread.outputs.first { $0.index == output.index }?.variantName == restoredName, "\(url.lastPathComponent)")
            if group.variantScope != 0 {
                // B1894/B1937: an own output variant under VariantScope=1 (one variant for every output; Altium keeps the outputs'
                // stale names there, TI Job1, OpenRex) or none switches the job to per-output variants: VariantScope=0, every other
                // output's applied variant (Q8b, the job's then) written out. Undoing the names keeps that switch; every other line
                // keeps its bytes.
                #expect(reread.variantScope == 0 && reread.variantName == group.variantName, "\(url.lastPathComponent)")
                for other in reread.outputs where other.index != output.index {
                    let own = group.ownVariant(group.outputs.first { $0.index == other.index }!)
                    #expect(other.variantName == (own.isEmpty ? "Q8b" : own), "\(url.lastPathComponent) \(other.index)")
                }
                #expect(changes.allSatisfy { $0.hasPrefix("VariantScope=") || $0.hasPrefix("OutputVariantName") }, "\(url.lastPathComponent): \(changes)")
            } else if restoredName == output.variantName {
                #expect(restored.originalData == bytes, "\(url.lastPathComponent)")
            } else {
                #expect(before.count == restoredLines.count && changes == ["OutputVariantName\(output.index)=\(restoredName)"], "\(url.lastPathComponent): \(changes)")
            }
        }
        #expect(urls.count >= 24)
        #expect(sawCRLF && sawCP1252)
    }
}

#if DEBUG
/// A tracking store's OutJob editor counts its open's parse and each edit's writer check (`savedData`'s re-parse) on the job's ID.
@Test func aTrackingStoresOutputJobEditorCountsItsParseAndVerifies() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "J.OutJob")
    try Data("[OutputJobFile]\nVersion=1.0\n[OutputGroup1]\nOutputMedium1=PDF\nOutputType1=Print\nOutputName1=P\nOutputEnabled1=1\n".utf8).write(to: file)
    let store = DocumentStore()
    await store.trackWork()
    let editor = try await store.outputJobEditor(at: file)
    let document = await editor.current.document.document
    #expect(WorkCount.count(.parse, document) == 1 && WorkCount.count(.verify, document) == 0)
    _ = try await editor.apply([.init(.setEnabled(output: 1, false))], base: await editor.current.token)
    #expect(await editor.current.document.document == document)
    #expect(WorkCount.count(.parse, document) == 1 && WorkCount.count(.verify, document) >= 1)
    await store.untrackWork()
}
#endif
