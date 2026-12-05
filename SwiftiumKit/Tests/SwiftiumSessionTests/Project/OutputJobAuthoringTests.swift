import AltiumFormats
import Foundation
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumSession

@Suite struct OutputJobAuthoringTests {
    @Test func draftUsesRunnerSourcePrecedenceWithoutRepairingAnUneditedEnvelope() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "J.OutJob")
        let text = try OutputJobText.newJob(.init(name: "Job")).replacing(.addOutput(generator: .gerberX2, name: "Copper", source: "A.PcbDoc", medium: nil))
        let raw = String(decoding: text.originalData, as: UTF8.self).replacingOccurrences(of: "Configuration1_Item1=Record=GerberX2View|DocumentPath=A.PcbDoc", with: "Configuration1_Item1=Record=GerberX2View|DocumentPath=B.PcbDoc")
        try Data(raw.utf8).write(to: file)
        let editor = try await OutputJobEditingSession.open(at: file), base = await editor.current.token
        let draft = try await editor.outputJobDraft(base: base)
        #expect(draft.sources[1] == "B.PcbDoc" && draft.job.groups[0].outputs[0].documentPath == "A.PcbDoc")
        let renamed = try await draft.applying([.renameOutput(output: 1, "Renamed")], variantNames: nil)
        #expect(renamed.sources[1] == "B.PcbDoc")
        _ = try await editor.apply(renamed.commands, base: renamed.base)
        #expect(await editor.current.document.originalData == Data(raw.replacingOccurrences(of: "OutputName1=Copper", with: "OutputName1=Renamed").utf8))
        #expect(try Data(contentsOf: file) == Data(raw.utf8))
    }
    @Test func draftPreparationIsPrivateAndCommitsOnceWithItsCapturedBase() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "J.OutJob"), editor = try await OutputJobFile.create(at: file, store: DocumentStore())
        let original = try Data(contentsOf: file), base = await editor.current.token
        let draft = try await editor.outputJobDraft(base: base)
            .applying([.addOutput(generator: .bom, name: "BOM", source: nil, medium: nil), .addGeneratedFilesMedium(name: "Assembly", folder: "assembly"), .setMediumOutputs(medium: 2, outputs: [1])], variantNames: nil)
        #expect(draft.job.groups[0].outputs.count == 1 && draft.commands.count == 3)
        #expect(await editor.current.document.originalData == original)
        #expect(await editor.state().dirty == false)
        _ = try await editor.apply(draft.commands, base: draft.base, label: "Structure")
        #expect(await editor.state().undoCount == 1)
        _ = try await editor.undo()
        #expect(await editor.current.document.originalData == original)
        await #expect(throws: (any Error).self) { try await editor.apply(draft.commands, base: draft.base) }
        #expect(try Data(contentsOf: file) == original)
    }
    @Test func moveInMediumIsOneTransactionAndUndoRestoresTheBytes() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "J.OutJob"), editor = try await OutputJobFile.create(at: file, store: DocumentStore())
        _ = try await editor.apply([OutputJobCommand(.addOutput(generator: .bom, name: "A", source: nil, medium: nil)), OutputJobCommand(.addOutput(generator: .bom, name: "B", source: nil, medium: nil))], base: await editor.current.token)
        let before = await editor.current.document.originalData, undo = await editor.state().undoCount
        _ = try await editor.apply([OutputJobCommand(.moveInMedium(output: 2, medium: 1, to: 1))], base: await editor.current.token)
        let moved = try await editor.outputJob().groups[0].outputs.map { $0.mediumPositions?[1] }
        let after = await editor.state().undoCount
        #expect(moved == [2, 1] && after == undo + 1)
        _ = try await editor.undo()
        #expect(await editor.current.document.originalData == before)
        await #expect(throws: (any Error).self) { try await editor.apply([OutputJobCommand(.moveInMedium(output: 2, medium: 1, to: 5))], base: await editor.current.token) }
        #expect(await editor.current.document.originalData == before)
    }
    private func folder() throws -> URL {
        let url = Corpus.package.appending(path: ".build/outjob-authoring/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    @Test func exclusiveCreateCanonicalPoolAttachAndAttachmentFailureKeepTheFile() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "real"), alias = root.appending(path: "alias")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory)
        let project = root.appending(path: "P.PrjPcb"), initial = try await ProjectFile.create(at: project)
        let file = directory.appending(path: "New.OutJob"), store = DocumentStore()
        let editor = try await OutputJobFile.create(at: alias.appending(path: "New.OutJob"), store: store)
        #expect(try await store.outputJobEditor(at: file) === editor)
        #expect(await editor.outputJobAuthoringIssue() == nil)
        #expect(await editor.state().dirty == false)
        let created = try Data(contentsOf: file)
        await #expect(throws: (any Error).self) { try await OutputJobFile.create(at: file, store: store) }
        await #expect(throws: (any Error).self) { try await OutputJobFile.create(at: file, store: DocumentStore()) }
        #expect(try Data(contentsOf: file) == created)
        _ = try await ProjectFile.add(file, to: project, document: initial)
        let opened = try await ProjectSession.open(project, store: store)
        #expect(opened.references.count == 1 && opened.references[0].status == .found)
        #expect(try await store.outputJobEditor(at: URL(filePath: opened.references[0].candidates[0])) === editor)
        await opened.close()
        let unattached = root.appending(path: "Unattached.OutJob")
        _ = try await OutputJobFile.create(at: unattached, store: store)
        await #expect(throws: (any Error).self) { try await ProjectFile.add(unattached, to: project, document: initial) }
        #expect(try OutputJob(contentsOf: unattached).groups.count == 1)
        #expect(try ProjectDocument(contentsOf: project).sections.filter { $0.name.hasPrefix("Document") }.count == 1)
        for name in ["CON.OutJob", "Bad?.OutJob", "Other.PcbDoc"] {
            let url = root.appending(path: name)
            await #expect(throws: (any Error).self) { try await OutputJobFile.create(at: url, store: store) }
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
        let source = root.appending(path: "source.OutJob"), link = root.appending(path: "link.OutJob")
        try Data("Source bytes".utf8).write(to: source)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        await #expect(throws: (any Error).self) { try await OutputJobFile.create(at: link, store: store) }
        #expect(try Data(contentsOf: source) == Data("Source bytes".utf8))
    }
    @Test func structuralHistoryRecoveryAndStaleIndicesRefuseAtomically() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "J.OutJob"), recoveryURL = root.appending(path: "recovery")
        let recovery = RecoveryStore(directory: recoveryURL, delay: .seconds(3600)), store = DocumentStore(recovery: recovery)
        let editor = try await OutputJobFile.create(at: file, store: store), original = try Data(contentsOf: file)
        let lease = try await editor.acquireControl(client: "Authoring")
        _ = try await editor.apply([.init(.addOutput(generator: .bom, name: "A", source: nil, medium: nil)), .init(.addOutput(generator: .wirelist, name: "B", source: nil, medium: nil))], base: await editor.current.token, as: lease)
        let queuedBase = await editor.current.token
        _ = try await editor.apply([.init(.deleteOutput(1))], base: queuedBase, as: lease)
        let changed = await editor.current.document.originalData
        for edit in [OutputJobEdit.renameOutput(output: 1, "Wrong occupant"), .deleteOutput(1)] {
            await #expect(throws: (any Error).self) { try await editor.apply([.init(edit)], base: queuedBase, as: lease) }
        }
        #expect(await editor.current.document.originalData == changed)
        #expect(try await editor.outputJob().groups[0].outputs.map(\.name) == ["B"])
        await #expect(throws: (any Error).self) { try await editor.apply([.init(.renameOutput(output: 1, "No lease"))], base: await editor.current.token) }
        try await store.snapshotUnsavedWork()
        #expect(try Data(contentsOf: file) == original)
        #expect(try await recovery.candidates().count == 1)
        let relaunched = DocumentStore(recovery: RecoveryStore(directory: recoveryURL, delay: .seconds(3600)))
        try await relaunched.recover(at: file)
        let restored = try await relaunched.outputJobEditor(at: file)
        #expect(await restored.current.document.originalData == changed)
        #expect(await restored.state().dirty)
        _ = try await restored.undo()
        #expect(await restored.current.document.originalData == original)
        #expect(await restored.state().dirty == false)
        _ = try await restored.redo(); try await restored.save()
        #expect(try Data(contentsOf: file) == changed)
        #expect(try await OutputJobEditingSession.open(at: file).outputJob().groups[0].outputs.map(\.name) == ["B"])
        try await editor.releaseControl(lease)
    }
    @Test func exactProjectSourcesAndRenumberingInvalidateGenerationCache() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "Project")
        try OutputJobFixture.create(at: directory)
        let project = try await ProjectSession.open(directory.appending(path: "P.PrjPcb"), store: DocumentStore())
        #expect(project.outputJobSourceChoices(for: .gerberX2) == ["B.PcbDoc"])
        #expect(project.outputJobSourceChoices(for: .schematicPDF) == ["[Project Physical Documents]", "A.SchDoc"])
        #expect(try project.outputJobSource(nil, for: .bom) == "[Project]")
        #expect(throws: (any Error).self) { try project.outputJobSource("B.PcbDoc", for: .bom) }
        #expect(throws: (any Error).self) { try project.outputJobSource(directory.appending(path: "B.PcbDoc").path, for: .gerberX2) }
        let url = directory.appending(path: "New.OutJob"), editor = try await OutputJobFile.create(at: url, store: project.store)
        _ = try await editor.apply([.init(.addOutput(generator: .bom, name: "A", source: nil, medium: nil)), .init(.addOutput(generator: .bom, name: "B", source: nil, medium: nil))], base: await editor.current.token)
        let run = OutputJobRun(job: try await editor.outputJob(), url: url, project: project, pdf: { _ in Data() }), cache = root.appending(path: "cache.json")
        var written = 0
        for await event in run.run(cacheURL: cache) { if event.phase == .written { written += 1 }; #expect(event.phase != .failed, "\(event.error ?? "")") }
        #expect(written == 2)
        #expect(try await run.status(cacheURL: cache).values.allSatisfy { $0 == .upToDate })
        _ = try await editor.apply([.init(.deleteOutput(1))], base: await editor.current.token)
        let updated = OutputJobRun(job: try await editor.outputJob(), url: url, project: project, pdf: { _ in Data() })
        if case .stale? = try await updated.status(cacheURL: cache)[1] {} else { Issue.record("Structural edit reused a prior generation fingerprint") }
        await project.close()
    }
}
