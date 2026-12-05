import AltiumFormats
import Foundation
import Dispatch
import Synchronization
import SwiftiumDerived
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumSession

private actor L2Gate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var entry: CheckedContinuation<Void, Never>?
    private var entered = false
    private var released = false
    func pause() async {
        entered = true; entry?.resume(); entry = nil
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func waitUntilEntered() async {
        if entered || released { return }
        await withCheckedContinuation { entry = $0 }
    }
    func resume() {
        released = true
        entry?.resume(); entry = nil
        continuation?.resume(); continuation = nil
    }
}

private final class L2QueryExecutor: TaskExecutor {
    private let queue = DispatchQueue(label: "L2QueryExecutor")
    let suspended = L2Gate()
    let started = Mutex(false)
    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job), executor = asUnownedTaskExecutor()
        queue.async {
            job.runSynchronously(on: executor)
            if self.started.withLock({ $0 }) { Task { await self.suspended.resume() } }
        }
    }
}

private extension DocumentSession where Document == Int {
    func heldQuery(_ key: DerivedKey<Int>, executor: L2QueryExecutor) -> Task<(version: VersionToken, value: Int), any Error> {
        Task(executorPreference: executor) {
            executor.started.withLock { $0 = true }
            // ponytail: this same-actor path first suspends in wait(for:); revisit if it gains an earlier suspension.
            return try await self.derived(key) { $0 }
        }
    }
}

@Suite(.timeLimit(.minutes(2))) struct L2SessionTests {
    private func folder() throws -> URL {
        let folder = Corpus.package.appending(path: ".build/l2/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test(arguments: [false, true]) func savedSheetEvictionKeepsCompilePublicationTokensForEveryVariant(lateSave: Bool) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let sheet = folder.appending(path: "Sheet.SchDoc"), file = folder.appending(path: "Project.PrjPcb")
        try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=AAAAAAAA", "|RECORD=34|OWNERINDEX=1|TEXT=R1",
                              "|RECORD=2|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|PINLENGTH=100|DESIGNATOR=1",
                              "|RECORD=25|TEXT=Old|LOCATION.X=100|LOCATION.Y=0"]).write(to: sheet)
        try Data("[Design]\n[Document1]\nDocumentPath=Sheet.SchDoc\n[ProjectVariant1]\nDescription=V1\n[ProjectVariant2]\nDescription=V2\n".utf8).write(to: file)
        let project = try await ProjectSession.open(file, store: DocumentStore())
        let variants: [String?] = [nil, "V1", "V2"]
        for variant in variants { #expect(try await project.snapshot(variant: variant).compiled.net(ofPin: "R1.1")?.name == "Old") }
        let editor = try await project.sheetEditor(at: sheet.path), current = await editor.current
        let id = try #require(current.document.schematic.nodes.ids.first { current.document.schematic.nodes[$0]?.record == .netLabel })
        var node = try #require(current.document.schematic.nodes[id]); node.content = .text("New")
        _ = try await editor.apply([.replace(id, node)], base: current.token)
        try await editor.save()
        if lateSave {
            await project.onCheckpoint { point in
                guard point.hasPrefix("evict ") else { return }
                let current = await editor.current
                var node = current.document.schematic.nodes[id]!; node.content = .text("Newest")
                do { _ = try await editor.apply([.replace(id, node)], base: current.token); try await editor.save() }
                catch { Issue.record(error) }
            }
        }
        await project.evict(keeping: [])
        let token = await editor.current.token, expected = lateSave ? "Newest" : "New"
        #expect(!(await project.isOpen(sheet.path)))
        for variant in variants {
            let snapshot = try await project.snapshot(variant: variant)
            #expect(snapshot.compiled.net(ofPin: "R1.1")?.name == expected)
            #expect(snapshot.sheets.first?.version == token)
            #expect(snapshot.sheets.first?.document == current.document.schematic.document)
        }
        #expect(try SchematicDocument(contentsOf: sheet).schematic.all(SchematicNetLabel.init).map(\.text) == [expected])
        await project.close()
    }

    @Test func projectWorkflowsShareCanonicalControlAuthority() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Project.PrjPcb"), alias = folder.appending(path: "Alias.PrjPcb")
        let document = try await ProjectFile.create(at: file)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file)
        let editor = ProjectParameterEditingSession.openProject(at: alias, document: document)
        let other = ProjectParameterEditingSession.openProject(at: file, document: document)
        let membership = try await ProjectFile.acquireControl(at: file, client: "membership")
        for client in ["parameters", "variants", "ERC"] {
            await #expect(throws: CommandError.controlHeld(client: "membership")) { try await editor.acquireControl(client: client) }
        }
        await #expect(throws: CommandError.controlHeld(client: "membership")) {
            try await editor.apply([.set(name: "Title", value: "Refused")], base: editor.current.token)
        }
        try await ProjectFile.releaseControl(membership, at: alias)
        let parameters = try await editor.acquireControl(client: "parameters")
        await #expect(throws: CommandError.controlHeld(client: "parameters")) { try await ProjectFile.acquireControl(at: alias, client: "membership") }
        await #expect(throws: CommandError.controlHeld(client: "parameters")) { try await other.acquireControl(client: "other store") }
        await ProjectFile.revokeControl(at: file)
        await #expect(throws: CommandError.controlRevoked) {
            try await editor.apply([.set(name: "Title", value: "Refused")], base: editor.current.token, as: parameters)
        }
        #expect(try Data(contentsOf: file) == document.originalData)
    }

    @Test func revokedLeaseRefusesStagedSheetSave() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Sheet.SchDoc"), original = schematicFixture(["|RECORD=31"])
        try original.write(to: file)
        let project = try await ProjectSession.open(document: file, store: DocumentStore())
        let editor = try await project.sheetEditor(at: file.path), lease = try await editor.acquireControl(client: "writer")
        _ = try await editor.apply([.size(.a3)], base: editor.current.token, as: lease)
        let gate = L2Gate()
        let save = Task {
            defer { Task { await gate.resume() } }
            try await editor.save(as: lease) { await gate.pause() }
        }
        await withTaskCancellationHandler {
            await gate.waitUntilEntered()
            await editor.session.revokeControl()
            await gate.resume()
            await #expect(throws: CommandError.controlRevoked) { try await save.value }
        } onCancel: {
            save.cancel()
            Task { await gate.resume() }
        }
        #expect(try Data(contentsOf: file) == original)
        #expect(await editor.state().dirty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Sheet.SchDoc"])
        await project.close()
    }

    @Test func cancelledDerivedWaitEndsBeforeSharedBuildFinishes() async throws {
        let session = DocumentSession(1), gate = L2Gate(), key = DerivedKey<Int>("L2")
        let executor = L2QueryExecutor()
        await session.derive(key) { value in await gate.pause(); return value * 2 }
        try await withTaskCancellationHandler {
            await gate.waitUntilEntered()
            let cancelled = await session.heldQuery(key, executor: executor)
            let other = Task { try await session.derived(key) { $0 } }
            await executor.suspended.waitUntilEntered()
            cancelled.cancel()
            _ = await cancelled.result
            await gate.resume()
            await #expect(throws: CommandError.self) { try await cancelled.value }
            let result = try await other.value
            #expect(result.value == 2 && result.version == VersionToken(1))
        } onCancel: {
            Task { await gate.resume(); await executor.suspended.resume() }
        }
    }
}
