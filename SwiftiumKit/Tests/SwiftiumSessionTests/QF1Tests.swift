import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

@Suite struct QF1Tests {
    private func folder() throws -> URL {
        let url = Corpus.package.appending(path: ".build/qf1/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test(arguments: ["J.OutJob", "OutputJobs/J.OutJob"], ["save", "discard", "cancel"])
    func outJobCloseFollowsProjectReferencesAndReleasesLastEditor(_ relative: String, _ decision: String) async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appending(path: "P.PrjPcb"), job = folder.appending(path: relative)
        let otherProject = folder.appending(path: "Other/P.PrjPcb")
        let bytes = Data("[OutputJobFile]\r\nVersion=1.0\r\n[OutputGroup1]\r\nOutputMedium1=PDF\r\nOutputType1=Print\r\nOutputEnabled1=1\r\nOutputEnabled1_OutputMedium1=3\r\n".utf8)
        try FileManager.default.createDirectory(at: job.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: job)
        try ProjectDocument.newProject().addingDocument(path: relative.replacingOccurrences(of: "/", with: "\\")).originalData.write(to: project)
        let session = try await ProjectSession.open(project)
        #expect(session.outputJobs == [job])
        let store = DocumentStore(), first = DocumentStore.Owner.make(), second = DocumentStore.Owner.make()
        await store.retainProjectEditor(at: project, for: first, outputJobs: session.outputJobs)
        await store.retainProjectEditor(at: project, for: second, outputJobs: session.outputJobs)
        await store.retainProjectEditor(at: otherProject, for: first)
        let editor = try await store.outputJobEditor(at: job)
        _ = try await editor.apply([.init(.setEnabled(output: 1, false))], base: await editor.current.token)
        #expect(await store.projectEditorsClosing(owners: [first], urls: [project]).isEmpty)
        #expect(await store.projectEditorsClosing(owners: [first, second], urls: [otherProject]).isEmpty)
        let sibling = folder.appending(path: "Sibling.PrjPcb")
        await store.retainProjectEditor(at: sibling, for: first)
        #expect(await store.projectEditorsClosing(owners: [first, second], urls: [project]).count == 1)
        await store.retainProjectEditor(at: sibling, for: first, outputJobs: session.outputJobs)
        #expect(await store.projectEditorsClosing(owners: [first, second], urls: [project]).isEmpty)
        await store.releaseProjectEditors(for: first, at: sibling)
        let both = await store.projectEditorsClosing(owners: [first, second], urls: [project])
        #expect(both.count == 1 && both.first === editor)
        #expect(await both.first?.closeDirty == true)
        #expect(try await store.reserveProjectEditorClose(editor, owners: [first]) == nil)
        let token = try #require(try await store.reserveProjectEditorClose(editor, owners: [first, second]))
        await #expect(throws: (any Error).self) { _ = try await editor.undo() }
        await store.cancelProjectEditorClose(editor, token: token)
        await store.releaseProjectEditors(for: first, at: project)
        #expect(try await store.outputJobEditor(at: job) === editor)
        let closing = await store.projectEditorsClosing(owners: [second], urls: [project])
        #expect(closing.first === editor)
        let close = try #require(try await store.reserveProjectEditorClose(editor, owners: [second]))
        if decision == "cancel" {
            await store.cancelProjectEditorClose(editor, token: close)
            #expect(await editor.state().dirty)
            #expect(try await store.outputJobEditor(at: job) === editor)
            let discard = try #require(try await store.reserveProjectEditorClose(editor, owners: [second]))
            _ = try await editor.discardClose(discard)
            await store.cancelProjectEditorClose(editor, token: discard)
        } else {
            if decision == "save" { try await editor.saveClose(close) }
            else { _ = try await editor.discardClose(close) }
            await store.cancelProjectEditorClose(editor, token: close)
        }
        let expected = decision == "save" ? Data(String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "OutputEnabled1=1", with: "OutputEnabled1=0").utf8) : bytes
        #expect(try Data(contentsOf: job) == expected)
        await store.releaseProjectEditors(for: second, at: project)
        #expect(await store.projectEditorsClosing(owners: [second]).isEmpty)
        let reopened = try await store.outputJobEditor(at: job)
        #expect(reopened !== editor)
        await store.releaseProjectEditors(for: first, at: project)
        #expect(try await store.outputJobEditor(at: job) === reopened)
        #expect(try await reopened.outputJob().groups[0].outputs[0].enabled == (decision != "save"))
        await session.close()
    }

    @Test func referencedOutJobReservationBlocksNewProjectOwner() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appending(path: "P.PrjPcb"), other = folder.appending(path: "Other/P.PrjPcb")
        let job = folder.appending(path: "OutputJobs/J.OutJob"), alias = folder.appending(path: "Alias.OutJob")
        try FileManager.default.createDirectory(at: job.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("[OutputJobFile]\nVersion=1.0\n".utf8).write(to: job)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: job)
        let store = DocumentStore(), first = DocumentStore.Owner.make(), second = DocumentStore.Owner.make()
        await store.retainProjectEditor(at: project, for: first, outputJobs: [job])
        let editor = try await store.outputJobEditor(at: job)
        let token = try #require(try await store.reserveProjectEditorClose(editor, owners: [first]))
        let retaining = Task { await store.retainProjectEditor(at: other, for: second, outputJobs: [alias]) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(await store.projectEditorsClosing(owners: [first], urls: [project]).first === editor)
        await #expect(throws: CommandError.self) { try await store.reserveProjectEditorClose(editor, owners: [first, second]) }
        await store.cancelProjectEditorClose(editor, token: token)
        await retaining.value
        #expect(await store.projectEditorsClosing(owners: [first], urls: [project]).isEmpty)
        await store.releaseProjectEditors(for: first, at: project)
        #expect(try await store.outputJobEditor(at: job) === editor)
        #expect(await store.projectEditorsClosing(owners: [second], urls: [other]).first === editor)
        await store.releaseProjectEditors(for: second, at: other)
        #expect(try await store.outputJobEditor(at: job) !== editor)
    }

    @Test(arguments: [SchematicRecord.bezier, .polygon, .line, .polyline, .wire, .bus])
    func vertexCountsRefuseInvalidShapesAndLeaveOriginalUntouched(_ record: SchematicRecord) throws {
        let original = LibraryObject(.node(.altiumDefault(record)))
        let context = LibraryPropertyContext(unit: .mil)
        for count in 0...8 {
            let text = (0..<count).map { "\($0 * 100), 0" }.joined(separator: "; ")
            var value = original
            let valid = record == .bezier ? count >= 4 && (count - 1) % 3 == 0 : record == .polygon ? count >= 3 : record == .line ? count == 2 : count >= 2
            if valid {
                try LibraryProperties.set("Vertices", text, in: &value, context)
                if case let .node(node) = value.primitive, case let .path(points, _) = node.content { #expect(points.count == count) }
            } else {
                #expect(throws: CommandError.self) { try LibraryProperties.set("Vertices", text, in: &value, context) }
                #expect(value == original)
            }
        }
    }

    @Test func rootPropertiesPreserveParametersOmittedBySchema() async throws {
        let archive = try await EditableLibraryArchive(data: LibraryFixture.schematicAlternate(), kind: .schematic)
        let library = archive.original, itemID = library.order[0], item = try #require(library.items[itemID]), sheet = try #require(item.schematic)
        let root = sheet.drawingOrder[0], original = try LibraryInteraction.propertyObject(.node(root), in: item)
        #expect(original.parameters.isEmpty && LibraryProperties.ownedParameters(root, in: sheet).count == 2)
        #expect(try LibraryInteraction.propertyEdits(original, original: original, id: .node(root), item: itemID, in: item, fonts: item.fonts).isEmpty)
    }

    @Test func ownedParameterRemovalUsesSharedPropertiesAndUndoRestoresBytes() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "L.SchLib"), output = folder.appending(path: "Edited.SchLib")
        let bytes = LibraryFixture.schematic(); try bytes.write(to: file)
        let store = DocumentStore(), owner = DocumentStore.Owner.make(), editor = try await store.library(at: file, for: owner)
        let current = await editor.current, itemID = current.document.order[0], item = try #require(current.document.items[itemID])
        let sheet = try #require(item.schematic), pin = sheet.drawingOrder[1]
        let original = try LibraryInteraction.propertyObject(.node(pin), in: item)
        #expect(original.parameters.count == 1)
        var value = original; value.parameters = []
        #expect(throws: CommandError.self) { try LibraryInteraction.propertyEdits(original, original: original, id: .node(pin), item: itemID, in: item, fonts: item.fonts, parameterIndices: [99]) }
        let edits = try LibraryInteraction.propertyEdits(value, original: original, id: .node(pin), item: itemID, in: item, fonts: item.fonts, parameterIndices: [])
        #expect(edits.count == 1)
        _ = try await editor.apply(edits, base: current.token)
        let changed = try #require(await editor.current.document.items[itemID]?.schematic)
        #expect(changed.nodes[pin] == sheet.nodes[pin])
        #expect(LibraryProperties.ownedParameters(pin, in: changed).isEmpty)
        #expect(changed.drawingOrder.count == sheet.drawingOrder.count - 1)
        try await editor.save(to: output)
        let archive = try await EditableLibraryArchive(data: Data(contentsOf: output), kind: .schematic)
        let saved = try #require(archive.original.items[archive.original.order[0]]?.schematic)
        #expect(LibraryProperties.ownedParameters(saved.drawingOrder[1], in: saved).isEmpty)
        _ = try await editor.undo()
        let undo = folder.appending(path: "Undo.SchLib"); try await editor.save(to: undo)
        #expect(try Data(contentsOf: undo) == bytes)
        await store.releaseLibraryOwner(owner)
    }

    @Test func duplicateOwnedParameterIdentitiesRefuseWithoutChangingContentOrHistory() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "L.SchLib"), saved = folder.appending(path: "Saved.SchLib")
        let bytes = LibraryFixture.schematic(); try bytes.write(to: file)
        let store = DocumentStore(), owner = DocumentStore.Owner.make(), editor = try await store.library(at: file, for: owner)
        let initial = await editor.current, itemID = initial.document.order[0], item = try #require(initial.document.items[itemID])
        let pin = try #require(item.schematic?.drawingOrder[1]), original = try LibraryInteraction.propertyObject(.node(pin), in: item)
        var added = try #require(original.parameters.first); added.properties["NAME"] = "Second"
        let edits = try LibraryInteraction.properties([.node(pin)], item: itemID, in: item, fields: [:], context: .init(unit: .mil),
            parameters: original.parameters + [added], parameterIndices: [0, nil])
        _ = try await editor.apply(edits, base: initial.token)
        try await editor.save(to: saved)
        let baseline = try Data(contentsOf: saved)
        _ = try await editor.apply([.rename(itemID, "Renamed")], base: await editor.current.token)
        _ = try await editor.undo()
        let current = await editor.current, before = await editor.state(), changedItem = try #require(current.document.items[itemID])
        let sheet = try #require(changedItem.schematic), value = try LibraryInteraction.propertyObject(.node(pin), in: changedItem)
        #expect(value.parameters.count == 2 && before.undoCount == 1 && before.redoCount == 1)
        var reordered = value; reordered.parameters.reverse()
        #expect(try LibraryInteraction.propertyEdits(reordered, original: value, id: .node(pin), item: itemID, in: changedItem,
            fonts: changedItem.fonts, parameterIndices: [1, 0]).isEmpty)
        var extended = value; extended.parameters += value.parameters
        #expect(try LibraryInteraction.propertyEdits(extended, original: value, id: .node(pin), item: itemID, in: changedItem,
            fonts: changedItem.fonts, parameterIndices: [0, 1, nil, nil]).count == 2)
        #expect(try SheetInteraction.propertyEdits(extended, original: value, id: pin, in: sheet,
            fonts: changedItem.fonts, parameterIndices: [0, 1, nil, nil]).count == 2)
        for indices in [[0, 0], [1, 1]] as [[Int?]] {
            await #expect(throws: CommandError.invalidArgument("Duplicate owned parameter identities")) {
                let edits = try LibraryInteraction.properties([.node(pin)], item: itemID, in: changedItem, fields: ["Name": "Changed"],
                    context: .init(unit: .mil), parameters: value.parameters, parameterIndices: indices)
                _ = try await editor.apply(edits, base: current.token)
            }
            #expect(throws: CommandError.invalidArgument("Duplicate owned parameter identities")) {
                try SheetInteraction.propertyEdits(value, original: value, id: pin, in: sheet, fonts: changedItem.fonts, parameterIndices: indices)
            }
        }
        let after = await editor.state()
        #expect(after.version == before.version && after.sequence == before.sequence && after.dirty == before.dirty)
        #expect(after.undoCount == before.undoCount && after.redoCount == before.redoCount && after.historyBytes == before.historyBytes)
        #expect(await editor.current.document.hasSameContent(as: current.document))
        let unchanged = folder.appending(path: "Unchanged.SchLib"); try await editor.save(to: unchanged)
        #expect(try Data(contentsOf: unchanged) == baseline)
        let reopened = try await EditableLibraryArchive(data: baseline, kind: .schematic)
        let reopenedSheet = try #require(reopened.original.items[reopened.original.order[0]]?.schematic)
        #expect(LibraryProperties.ownedParameters(reopenedSheet.drawingOrder[1], in: reopenedSheet).count == 2)
        _ = try await editor.redo()
        #expect(await editor.current.document.items[itemID]?.name == "Renamed")
        _ = try await editor.undo()
        #expect(await editor.current.document.hasSameContent(as: current.document))
        _ = try await editor.undo()
        let undo = folder.appending(path: "Undo.SchLib"); try await editor.save(to: undo)
        #expect(try Data(contentsOf: undo) == bytes && Data(contentsOf: file) == bytes)
        await store.releaseLibraryOwner(owner)
    }
}
