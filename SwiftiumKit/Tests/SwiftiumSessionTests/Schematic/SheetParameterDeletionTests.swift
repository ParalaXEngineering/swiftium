import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumTestSupport
@testable import SwiftiumSession

@Suite struct SheetParameterDeletionTests {
    private func fixture(owner: Int = 1, visibility: String = "|ISHIDDEN=F") -> Data {
        let owners = owner == 2 ? ["|RECORD=1|UNIQUEID=AAAAAAAA", "|RECORD=2|OWNERINDEX=1|PINLENGTH=10|DESIGNATOR=1"] : ["|RECORD=\(owner)|UNIQUEID=AAAAAAAA"]
        return schematicFixture(["|RECORD=31"] + owners + [
            "|RECORD=41|OWNERINDEX=\(owners.count)|NAME=Value|TEXT=10k\(visibility)|SHOWNAME=T|UNKNOWN=kept",
            "|RECORD=27|LOCATIONCOUNT=2|X1=100|Y1=100|X2=200|Y2=100"])
    }

    @Test(arguments: [1, 2, 15, 215], ["", "|ISHIDDEN=F"])
    func ownedParameterHidesSavesAndUndoesExactly(owner: Int, visibility: String) async throws {
        let folder = Corpus.package.appending(path: ".build/qb2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "Input.SchDoc"), output = folder.appending(path: "Output.SchDoc"), original = fixture(owner: owner, visibility: visibility)
        try original.write(to: input)
        let project = try await ProjectSession.open(document: input, store: DocumentStore())
        let editor = try await project.sheetEditor(at: input.path), before = await editor.current.document
        let id = try #require(before.schematic.nodes.ids.first { before.schematic.nodes[$0]?.record == .parameter })
        let result = try await editor.apply([.delete([id])], base: await editor.current.token, label: "Delete")
        var expected = before.schematic.nodes[id]!; expected.hidden = true
        #expect(await editor.current.document.schematic.nodes[id] == expected)
        #expect(result.changes.changed.map(\.slot) == [id.slot] && result.changes.removed.isEmpty)
        let editedState = await editor.state()
        #expect(editedState.undoCount == 1 && editedState.dirty)
        #expect(await editor.session.undoHistory.map(\.label) == ["Delete"])
        _ = try await editor.undo()
        let undoneState = await editor.state()
        #expect(!undoneState.dirty && undoneState.undoCount == 0)
        let undone = await editor.current.document
        #expect(try undone.preservingData(undone.schematic) == original)
        _ = try await editor.redo()
        try await editor.save(to: output)
        let reopened = try SchematicDocument(contentsOf: output)
        let parameter = try #require(reopened.schematic.nodes.ids.compactMap { reopened.schematic.nodes[$0] }.first { $0.record == .parameter })
        #expect(parameter.hidden && parameter.properties["ISHIDDEN"] == "T")
        #expect(parameter.content == .text("10k") && parameter.properties["NAME"] == "Value")
        #expect(parameter.properties["UNKNOWN"] == "kept" && parameter.parent != nil)
        #expect(reopened.schematic.nodes.count == before.schematic.nodes.count)
        #expect(try Data(contentsOf: input) == original)
        await project.close()
    }

    @Test func mixedSelectionDeletesWireAndHidesParameter() throws {
        let before = try SchematicDocument(data: fixture()), ids = before.schematic.drawingOrder
        let after = try SchematicEdit.delete([ids[2], ids[3]]).apply(to: before)
        #expect(after.schematic.nodes[ids[2]]?.hidden == true)
        #expect(after.schematic.nodes[ids[3]] == nil)
        let reopened = try SchematicDocument(data: after.preservingData(after.schematic))
        #expect(reopened.schematic.all(SchematicParameter.init).map(\.hidden) == [true])
        #expect(!reopened.schematic.nodes.ids.contains { reopened.schematic.nodes[$0]?.record == .wire })
    }

    @Test(arguments: [1, 2, 15, 215], ["|ISHIDDEN=F", "|ISHIDDEN=T"])
    func permanentRemovalSavesAndUndoesExactly(owner: Int, visibility: String) async throws {
        let folder = Corpus.package.appending(path: ".build/qb2-remove-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appending(path: "Input.SchDoc"), output = folder.appending(path: "Output.SchDoc")
        let original = fixture(owner: owner, visibility: visibility)
        try original.write(to: input)
        let project = try await ProjectSession.open(document: input, store: DocumentStore())
        let editor = try await project.sheetEditor(at: input.path), before = await editor.current
        let id = try #require(before.document.schematic.nodes.ids.first { before.document.schematic.nodes[$0]?.record == .parameter })
        let result = try await editor.apply([.remove([id])], base: before.token, label: "Remove parameter")
        #expect(result.changes.removed.map(\.slot) == [id.slot] && result.changes.changed.isEmpty)
        #expect(await editor.state().undoCount == 1)
        _ = try await editor.undo()
        let undone = await editor.current.document
        #expect(undone.schematic.hasSameContent(as: before.document.schematic))
        #expect(try undone.preservingData(undone.schematic) == original)
        #expect(await editor.state().dirty == false)
        _ = try await editor.redo()
        #expect(await editor.current.document.schematic.nodes[id] == nil)
        try await editor.save(to: output)
        let reopened = try SchematicDocument(contentsOf: output).schematic
        #expect(reopened.all(SchematicParameter.init).isEmpty && reopened.nodes.count == before.document.schematic.nodes.count - 1)
        #expect(try Data(contentsOf: input) == original)
        await project.close()
    }

    @Test(arguments: [-1, 0]) func sheetParameterStillDeletes(owner: Int) throws {
        let before = try SchematicDocument(data: schematicFixture(["|RECORD=31", "|RECORD=41|OWNERINDEX=\(owner)|NAME=Title|TEXT=Example"]))
        let id = before.schematic.drawingOrder[1], after = try SchematicEdit.delete([id]).apply(to: before)
        #expect(after.schematic.nodes[id] == nil)
        #expect(try SchematicDocument(data: after.preservingData(after.schematic)).schematic.all(SchematicParameter.init).isEmpty)
    }

    @Test(arguments: [1, 2, 15, 215], [false, true]) func selectedOwnerDeletesItsParameter(owner: Int, parameterFirst: Bool) throws {
        let before = try SchematicDocument(data: fixture(owner: owner)), ids = before.schematic.drawingOrder
        let parameter = ids[ids.count - 2]
        let after = try SchematicEdit.delete(parameterFirst ? [parameter, ids[1]] : [ids[1], parameter]).apply(to: before)
        #expect(after.schematic.nodes[ids[1]] == nil && after.schematic.nodes[parameter] == nil)
        let reopened = try SchematicDocument(data: after.preservingData(after.schematic))
        #expect(reopened.schematic.all(SchematicParameter.init).isEmpty)
    }

    @Test(arguments: [16, 216]) func ownedEntriesStillDelete(record: Int) throws {
        let before = try SchematicDocument(data: schematicFixture(["|RECORD=31", "|RECORD=\(record == 16 ? 15 : 215)", "|RECORD=\(record)|OWNERINDEX=1|NAME=Entry"]))
        let id = before.schematic.drawingOrder[2], after = try SchematicEdit.delete([id]).apply(to: before)
        #expect(after.schematic.nodes[id] == nil && after.schematic.nodes.count == 2)
        #expect(try SchematicDocument(data: after.preservingData(after.schematic)).schematic.nodes.count == 2)
    }

    @Test func corpusParameterDeletePatchesOnlyNativeHiddenToken() throws {
        let url = Corpus.root.appending(path: "einsy-rambo/design/Motor-X.SchDoc")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Corpus sheet missing: \(url.path)") }
        let original = try Data(contentsOf: url), before = try SchematicDocument(data: original)
        let id = try #require(before.schematic.nodes.ids.first {
            guard let node = before.schematic.nodes[$0] else { return false }
            return node.record == .parameter && !node.hidden && before.schematic.ownedAlone(node, selected: [])
        })
        #expect(before.schematic.all(SchematicParameter.init).contains { $0.hidden && before.schematic.nodes[$0.id]?.properties["ISHIDDEN"] == "T" })
        let after = try SchematicEdit.delete([id]).apply(to: before)
        let reopened = try SchematicDocument(data: after.preservingData(after.schematic))
        var changed = 0
        for stream in before.streams {
            let saved = try #require(reopened.streams.first { $0.path == stream.path })
            #expect(stream.records.count == saved.records.count)
            if stream.data == saved.data { continue }
            for (oldRange, newRange) in zip(stream.records, saved.records) {
                let old = Data(stream.data[oldRange]), new = Data(saved.data[newRange])
                if old == new { continue }
                changed += 1
                if let flag = old.range(of: Data("|ISHIDDEN=F".utf8)) {
                    var expected = old; expected.replaceSubrange(flag, with: Data("|ISHIDDEN=T".utf8))
                    #expect(new == expected)
                } else {
                    var body = Data(new.dropFirst(4))
                    let flag = try #require(body.range(of: Data("|ISHIDDEN=T".utf8)))
                    body.removeSubrange(flag)
                    #expect(body == Data(old.dropFirst(4)))
                }
            }
        }
        #expect(changed == 1)
        #expect(reopened.schematic.all(SchematicParameter.init).filter(\.hidden).count == before.schematic.all(SchematicParameter.init).filter(\.hidden).count + 1)
        #expect(try Data(contentsOf: url) == original)
    }
}
