import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import Testing

@Suite struct ProjectParameterSessionTests {
    @Test func releaseOneProjectEditorLeavesOtherProjectsAndOwners() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let store = DocumentStore(), owner = DocumentStore.Owner.make(), other = DocumentStore.Owner.make()
        let a = root.appending(path: "A.PrjPcb"), b = root.appending(path: "B.PrjPcb")
        for url in [a, b] {
            let document = try await ProjectFile.create(at: url, parameters: [])
            _ = await store.projectParameterEditor(at: url, document: document)
            await store.retainProjectEditor(at: url, for: owner)
        }
        await store.retainProjectEditor(at: a, for: other)
        await store.releaseProjectEditors(for: owner, at: a)
        let remaining = await store.projectEditorsClosing(owners: [owner])
        #expect(remaining.count == 1)
        #expect(await remaining.first?.url == b)
        let shared = await store.projectEditorsClosing(owners: [other])
        #expect(shared.count == 1)
        #expect(await shared.first?.url == a)
        await store.releaseProjectEditors(for: owner)
        #expect(await store.projectEditorsClosing(owners: [owner]).isEmpty)
        await store.releaseProjectEditors(for: other)
    }
    private func folder() throws -> URL {
        let url = Corpus.package.appending(path: ".build/a1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    @Test func sheetScenesRefreshProjectParametersWithoutChangingTheSheet() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Parameters.PrjPcb"), sheetURL = root.appending(path: "Sheet.SchDoc")
        try schematicFixture([
            "|RECORD=31", "|RECORD=41|OWNERINDEX=0|NAME=Title|TEXT=Sheet title",
            "|RECORD=41|OWNERINDEX=0|NAME=Revision|TEXT=*",
            "|RECORD=4|TEXT==Title", "|RECORD=4|TEXT==Revision",
            "|RECORD=4|TEXT==ProjectName", "|RECORD=4|TEXT==Custom"
        ]).write(to: sheetURL)
        var document = try await ProjectFile.create(at: url, parameters: [])
        document = try await ProjectFile.add(sheetURL, to: url, document: document)
        let store = DocumentStore(), free = try await ProjectSession.open(document: sheetURL, store: store)
        let before = try await ProjectSession.open(url, store: store)
        let initial = try await before.sheetScene(at: sheetURL.path, variant: nil)
        let editor = ProjectParameterEditingSession.openProject(at: url, document: document)
        let rows = [ProjectParameter(name: "Title", value: "Project title"), .init(name: "Revision", value: "A"),
                    .init(name: "ProjectName", value: "Test project"), .init(name: "Custom", value: "Custom value")]
        let saved = try await editor.saveParameters(.edit(.replace(rows)), base: await editor.current.token)
        let loaded = try await ProjectSession.open(url, document: saved, store: store)
        let first = try await loaded.sheetScene(at: sheetURL.path, variant: nil)
        func texts(_ scene: ProjectSession.SheetScene) -> [String] {
            scene.scene.objects.compactMap { if case let .text(t) = $0.geometry { t.text } else { nil } }
        }
        #expect(first.version == initial.version && first.key != initial.key)
        #expect(texts(first).contains("Sheet title") && !texts(first).contains("Project title"))
        for value in ["A", "Test project", "Custom value"] { #expect(texts(first).contains(value)) }
        #expect(try await loaded.sheetScene(at: sheetURL.path, variant: nil).key == first.key)
        let updated = try await editor.saveParameters(.edit(.set(name: "Revision", value: "B")), base: await editor.current.token)
        let changed = try await ProjectSession.open(url, document: updated, store: store)
        let second = try await changed.sheetScene(at: sheetURL.path, variant: nil)
        #expect(second.version == first.version && second.key != first.key)
        #expect(texts(second).contains("B") && !texts(second).contains("A"))
        #expect(try ProjectDocument(contentsOf: url).parameters["REVISION"] == "B")
        // A free document shares the sheet session, never the project's parameter context.
        let standalone = try await free.sheetScene(at: sheetURL.path, variant: nil)
        #expect(!texts(standalone).contains("=Custom") && !texts(standalone).contains("Custom value"))
        #expect(standalone.key != second.key)
        for project in [before, loaded, changed, free] { await project.close() }
    }
    /// DF-354: Project Properties' reopened session adopts the sheet scenes; a parameter no text reads keeps the scene and its
    /// key, a read one rebuilds it, and each equals the scene a session without adopted scenes builds.
    @Test func adoptedSheetScenesRebuildOnlyForParametersTheirTextsRead() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Adopt.PrjPcb"), sheetURL = root.appending(path: "Sheet.SchDoc")
        try schematicFixture(["|RECORD=31", "|RECORD=4|TEXT==Revision"]).write(to: sheetURL)
        var document = try await ProjectFile.create(at: url, parameters: [.init(name: "Revision", value: "A")])
        document = try await ProjectFile.add(sheetURL, to: url, document: document)
        let store = DocumentStore(), editor = ProjectParameterEditingSession.openProject(at: url, document: document)
        func texts(_ scene: ProjectSession.SheetScene) -> [String] {
            scene.scene.objects.compactMap { if case let .text(t) = $0.geometry { t.text } else { nil } }
        }
        func reopen(_ old: ProjectSession, _ action: ProjectParameterEdit) async throws -> (ProjectSession, ProjectSession.SheetScene) {
            let saved = try await editor.saveParameters(.edit(action), base: await editor.current.token)
            let session = try await ProjectSession.open(url, document: saved, store: store)
            await session.adoptScenes(from: old)
            // As the app: the new session holds the sheet before the old one closes.
            let scene = try await session.sheetScene(at: sheetURL.path, variant: nil)
            await old.close()
            let fresh = try await ProjectSession.open(url, document: saved, store: store)
            #expect(texts(scene) == texts(try await fresh.sheetScene(at: sheetURL.path, variant: nil)))
            await fresh.close()
            return (session, scene)
        }
        let first = try await ProjectSession.open(url, document: document, store: store)
        let initial = try await first.sheetScene(at: sheetURL.path, variant: nil)
        #expect(texts(initial).contains("A"))
        let (unread, kept) = try await reopen(first, .set(name: "Unused", value: "1"))
        #expect(kept.key == initial.key && kept.context.parameters.contains { $0.key.uppercased() == "UNUSED" && $0.value == "1" })
        let (read, rebuilt) = try await reopen(unread, .set(name: "Revision", value: "B"))
        #expect(rebuilt.key != kept.key && texts(rebuilt).contains("B") && !texts(rebuilt).contains("A"))
        await read.close()
    }
    #if DEBUG  // reads WorkCount, which counts only in Debug
    /// DF-354, the board: its document session survives Project Properties' reopened session; a parameter no board text reads
    /// keeps the scene and its key without a build, also after a patched edit, and a read one rebuilds it as a fresh build shows it.
    @Test func boardSceneRebuildsOnlyForParametersItsTextsRead() async throws {
        struct MoveFirstText: Command {
            func apply(to document: PcbDocument) throws(CommandError) -> PcbDocument {
                var result = document
                guard let id = result.board.texts.ids.first(where: { _ in true }), var text = result.board.texts[id] else { throw .invalidArgument("No text") }
                text.x += 10_000
                do { try result.board.texts.update(id, to: text) } catch { throw .refused(reason: "\(error)") }
                return result
            }
        }
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Board.PrjPcb"), boardURL = root.appending(path: "B.PcbDoc")
        try PCBViewerFixture.board().write(to: boardURL)
        var document = try await ProjectFile.create(at: url, parameters: [.init(name: "Revision", value: "A")])
        document = try await ProjectFile.add(boardURL, to: url, document: document)
        let store = DocumentStore(), editor = ProjectParameterEditingSession.openProject(at: url, document: document)
        func texts(_ scene: PCBScene) -> [String] { scene.textLines.map(\.text) }
        func reopen(_ old: ProjectSession, _ action: ProjectParameterEdit) async throws -> (ProjectSession, (key: String, scene: PCBScene), builds: Int) {
            let saved = try await editor.saveParameters(.edit(action), base: await editor.current.token)
            let session = try await ProjectSession.open(url, document: saved, store: store)
            let board = try await session.pcb(at: boardURL.path), id = await board.current.document.board.document
            WorkCount.track(id); defer { WorkCount.untrack(id) }
            // As the app: the new session holds the board before the old one closes.
            let shown = try await session.pcbScene(at: boardURL.path)
            await old.close()
            let builds = WorkCount.count(.scene, id)
            // The scene shows what a full build with the new session's parameters shows; the picker shares it.
            let picker = try await session.pcbPicker(at: boardURL.path).value
            #expect(texts(shown.scene) == texts(PCBScene(picker.board, text: session.pcbTextContext(at: boardURL.path))))
            #expect(texts(picker.scene) == texts(shown.scene))
            return (session, shown, builds)
        }
        let first = try await ProjectSession.open(url, document: document, store: store)
        let initial = try await first.pcbScene(at: boardURL.path)
        #expect(texts(initial.scene).contains("A") && initial.scene.textReads.contains("REVISION"))
        let (unread, kept, keptBuilds) = try await reopen(first, .set(name: "Unused", value: "1"))
        #expect(kept.key == initial.key && keptBuilds == 0 && kept.scene.textContext == initial.scene.textContext)
        // A patched version of the kept context: still that context, with the reads of every text.
        let board = try await unread.pcb(at: boardURL.path)
        _ = try await board.apply(Transaction("Move", base: await board.current.token, commands: [MoveFirstText()]))
        let patched = try await unread.pcbScene(at: boardURL.path)
        #expect(patched.key != kept.key && patched.scene.textContext == initial.scene.textContext && patched.scene.textReads.contains("REVISION"))
        let (read, rebuilt, rebuiltBuilds) = try await reopen(unread, .set(name: "Revision", value: "B"))
        #expect(rebuilt.key != patched.key && rebuiltBuilds == 1 && texts(rebuilt.scene).contains("B") && !texts(rebuilt.scene).contains("A"))
        await read.close()
    }
    #endif
    @Test func defaultsAndSingleTransactionUndoRedoSaveReopenAndConflict() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Project.PrjPcb")
        let document = try await ProjectFile.create(at: url)
        #expect(document.parameterRows.map(\.name) == ProjectParameter.defaults.map(\.name))
        let editor = ProjectParameterEditingSession.openProject(at: url, document: document)
        var rows = document.parameterRows
        rows[0].name = "Revision"; rows[0].value = "A"; rows.removeLast(); rows.append(.init(name: "Custom", value: "value"))
        let result = try await editor.apply([.init(rows)], base: await editor.current.token)
        #expect(result.changes.categories == ["projectParameters"])
        #expect(await editor.state().undoCount == 1)
        #expect(await editor.state().dirty)
        _ = try await editor.undo()
        #expect(!(await editor.state().dirty))
        #expect(await editor.current.document.originalData == document.originalData)
        _ = try await editor.redo(); try await editor.save()
        #expect(try ProjectDocument(contentsOf: url).parameters["REVISION"] == "A")
        #expect(!(await editor.state().dirty))
        _ = try await editor.undo(); try await editor.save()
        #expect(try Data(contentsOf: url) == document.originalData)
        let lease = try await editor.acquireControl(client: "test")
        await #expect(throws: CommandError.self) { try await editor.apply([.init([])], base: await editor.current.token) }
        _ = try await editor.redo(as: lease)
        let external = document.originalData + Data("; external edit\n".utf8)
        try external.write(to: url)
        await #expect(throws: (any Error).self) { try await editor.save(as: lease) }
        #expect(try Data(contentsOf: url) == external)
        try await editor.releaseControl(lease)
    }
    @Test func customAndEmptyDefaultsAreHonoured() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let custom = try await ProjectFile.create(at: root.appending(path: "Custom.PrjPcb"), parameters: [.init(name: "Author", value: "Ada")])
        #expect(custom.parameters == ["AUTHOR": "Ada"])
        let empty = try await ProjectFile.create(at: root.appending(path: "Empty.PrjPcb"), parameters: [])
        #expect(empty.parameters.isEmpty)
    }
    @Test func ownerTemplateCartoucheResolvesProjectValues() async throws {
        let template = Corpus.libraries.appending(path: "ParalaX/Templates/A4ParalaX.SchDot")
        guard FileManager.default.fileExists(atPath: template.path) else { try Test.cancel("Owner A4ParalaX template missing") }
        let before = try Data(contentsOf: template)
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let projectURL = root.appending(path: "Template.PrjPcb"), sheetURL = root.appending(path: "Sheet.SchDoc")
        let defaults = ProjectParameter.defaults.map { ProjectParameter(name: $0.name, value: "Project " + $0.name) }
        var document = try await ProjectFile.create(at: projectURL, parameters: defaults)
        try await SheetFile.create(at: sheetURL, template: template)
        document = try await ProjectFile.add(sheetURL, to: projectURL, document: document)
        let project = try await ProjectSession.open(projectURL)
        let sheet = try SchematicDocument(contentsOf: sheetURL).schematic, objects = SchematicObjects(sheet)
        let context = try await project.schematicContext(variant: nil, sheet: sheetURL.path)
        let specialTexts = Set(sheet.nodes.ids.compactMap { id -> String? in
            guard case let .text(text) = sheet.nodes[id]?.content, text.hasPrefix("=") else { return nil }
            return text.dropFirst().uppercased()
        })
        for row in defaults {
            #expect(specialTexts.contains(row.name.uppercased()))
            #expect(context.text.resolve("=" + row.name, owner: nil, in: objects) == row.value)
        }
        let built = try await project.sheetScene(at: sheetURL.path, variant: nil)
        for row in defaults { #expect(built.scene.objects.contains { object in if case let .text(text) = object.geometry { return text.text == row.value }; return false }) }
        let labels = built.schematic.drawingOrder.filter { if case let .text(text) = built.schematic.nodes[$0]?.content { text.hasPrefix("=") } else { false } }
        let preview = try SheetPreview(built.schematic).build([], keep: Set(labels), context: built.context)
        for row in defaults { #expect(preview.objects.contains { object in if case let .text(text) = object.geometry { return text.text == row.value }; return false }) }
        #expect(try Data(contentsOf: template) == before)
        await project.close()
    }
}

extension ProjectParameterSessionTests {
    @Test(arguments: [false, true]) func concurrentParameterSavesRefuseStaleDraft(useAlias: Bool) async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Concurrent.PrjPcb"), alias = root.appending(path: "Alias.PrjPcb")
        let document = try await ProjectFile.create(at: url)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: url)
        let first = ProjectParameterEditingSession.openProject(at: url, document: document)
        let second = ProjectParameterEditingSession.openProject(at: useAlias ? alias : url, document: document)
        _ = try await first.apply([.set(name: "Author", value: "First")], base: await first.current.token)
        _ = try await second.apply([.set(name: "Author", value: "Second")], base: await second.current.token)
        let gate = ParameterWriteGate()
        let task = Task { try await first.save(checkpoint: { await gate.pause() }) }
        await gate.entered()
        let other = Task { try await second.save(to: useAlias ? alias : url) }
        await expectQueuedProjectWrite(url)
        await gate.resume()
        try await task.value
        await #expect(throws: (any Error).self) { try await other.value }
        #expect(try ProjectDocument(contentsOf: url).parameters["AUTHOR"] == "First")
        #expect(!(await first.state().dirty))
        #expect(await second.state().dirty)
        #expect(await second.state().undoCount == 1)
        #expect(await second.current.document.parameters["AUTHOR"] == "Second")
        #expect(!(await second.state().saving))
    }

    @Test(arguments: [false, true]) func concurrentParameterAndMembershipSavesShareAliasLock(parametersFirst: Bool) async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Concurrent.PrjPcb"), alias = root.appending(path: "Alias.PrjPcb")
        let document = try await ProjectFile.create(at: url)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: url)
        let editor = ProjectParameterEditingSession.openProject(at: alias, document: document)
        _ = try await editor.apply([.set(name: "Author", value: "Edited")], base: await editor.current.token)
        let membership = try document.addingDocument(path: "Added.OutJob")
        let gate = ParameterWriteGate()
        let first = Task {
            if parametersFirst { try await editor.save(checkpoint: { await gate.pause() }) }
            else { try await ProjectFile.write(membership, to: url, expected: document.originalData) { await gate.pause() } }
        }
        await gate.entered()
        // Exercise reserved-close saves as well as direct and explicit-destination saves.
        let close = parametersFirst ? nil : try await editor.reserveClose()
        let second = Task {
            if let close { try await editor.saveClose(close) }
            else { try await ProjectFile.write(membership, to: url, expected: document.originalData) }
        }
        await expectQueuedProjectWrite(url)
        await gate.resume()
        try await first.value
        await #expect(throws: (any Error).self) { try await second.value }
        let expected = parametersFirst ? await editor.current.document.originalData : membership.originalData
        #expect(try Data(contentsOf: url) == expected)
        #expect(await editor.state().dirty == !parametersFirst)
        #expect(await editor.state().undoCount == 1)
        #expect(!(await editor.state().saving))
        if let close { await editor.cancelClose(close) }
    }

    @Test func namedCommandsRefuseAmbiguousParameters() throws {
        let document = try ProjectDocument(data: Data("[Design]\n[Parameter1]\nName=Author\nValue=Ada\n[Parameter2]\nName=author\nValue=Grace\n".utf8))
        #expect(throws: CommandError.self) { try ProjectParameterEdit.set(name: "AUTHOR", value: "x").apply(to: document) }
        #expect(throws: CommandError.self) { try ProjectParameterEdit.remove(name: "AUTHOR").apply(to: document) }
    }
    @Test func savedParameterActionsKeepFailedDraftsAndRefuseStaleHistory() async throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "Actions.PrjPcb"), document = try await ProjectFile.create(at: url)
        let editor = ProjectParameterEditingSession.openProject(at: url, document: document)
        let initial = await editor.current.token
        let first = try await editor.saveParameters(.edit(.set(name: "Author", value: "Ada")), base: initial)
        #expect(first.parameters["AUTHOR"] == "Ada")
        await #expect(throws: CommandError.self) { try await editor.saveParameters(.undo, base: initial) }
        let baseline = try Data(contentsOf: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        await #expect(throws: (any Error).self) {
            try await editor.saveParameters(.edit(.remove(name: "Author")), base: await editor.current.token)
        }
        #expect(try Data(contentsOf: url) == baseline)
        #expect(await editor.state().dirty)
        #expect(await editor.state().undoCount == 2)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        // A retry of the same table saves the pending transaction without a second undo entry.
        let rows = await editor.current.document.parameterRows
        _ = try await editor.saveParameters(.edit(.replace(rows)), base: await editor.current.token)
        #expect(await editor.state().undoCount == 2)
        #expect(!(await editor.state().dirty))
        #expect(try ProjectDocument(contentsOf: url).parameters["AUTHOR"] == nil)
        _ = try await editor.saveParameters(.undo, base: await editor.current.token)
        #expect(try Data(contentsOf: url) == baseline)
        _ = try await editor.saveParameters(.redo, base: await editor.current.token)
        #expect(try ProjectDocument(contentsOf: url).parameters["AUTHOR"] == nil)
    }
}

private func expectQueuedProjectWrite(_ url: URL) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while await ProjectFile.queuedWrites(for: url) == 0, ContinuousClock.now < deadline { await Task.yield() }
    #expect(await ProjectFile.queuedWrites(for: url) == 1)
}

private actor ParameterWriteGate {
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
