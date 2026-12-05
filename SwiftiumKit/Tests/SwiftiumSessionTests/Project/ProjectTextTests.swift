import Foundation
import Testing
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived
import SwiftiumTestSupport
@testable import SwiftiumSession

@Suite struct ProjectTextTests {
    @Test(arguments: [SchematicRecord.textFrame, .note]) func replacementRefusesLineBreakTokensFormedAcrossBoundaries(_ record: SchematicRecord) async throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let project = try await fixture(folder), path = project.sheets[0]
        let editor = try await project.sheetEditor(at: path.path)
        for (stored, text, replacement) in [("~2~1Second line", "2", "1"), ("21~1Second line", "2", "~"), ("~X1~1Second line", "X", "")] {
            var frame = SchematicNode.altiumDefault(record); frame.properties["TEXT"] = stored
            let current = await editor.current
            _ = try await editor.apply([.add(frame)], base: current.token)
            try await editor.save()
            let version = await editor.current.token, before = try Data(contentsOf: path)
            await #expect(throws: CommandError.invalidArgument("Replacement cannot create the reserved line-break token ~1")) {
                try await project.replacementPlan(.init(text: text), with: replacement)
            }
            #expect(await editor.current.token == version)
            #expect(try Data(contentsOf: path) == before)
            let reopened = try SchematicDocument(contentsOf: path).schematic
            #expect(reopened.drawingOrder.contains { reopened.nodes[$0]?.record == record && reopened.nodes[$0]?.properties["TEXT"] == stored })
        }
        await project.close()
    }

    @Test(arguments: [SchematicRecord.textFrame, .note]) func replacementPreservesEncodedFrameLineBreaks(_ record: SchematicRecord) async throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let project = try await fixture(folder)
        let editor = try await project.sheetEditor(at: project.sheets[0].path), current = await editor.current
        var frame = SchematicNode.altiumDefault(record); frame.properties["TEXT"] = "line1~1line2"
        _ = try await editor.apply([.add(frame)], base: current.token)
        let plan = try await project.replacementPlan(.init(text: "1"), with: "X")
        try await project.apply(plan)
        let sheet = await editor.current.document.schematic
        #expect(sheet.drawingOrder.contains { sheet.nodes[$0]?.properties["TEXT"] == "lineX~1line2" })
        await #expect(throws: (any Error).self) { try await project.replacementPlan(.init(text: "line"), with: "~1") }
        try await editor.save()
        let reopened = try SchematicDocument(contentsOf: project.sheets[0]).schematic
        #expect(reopened.drawingOrder.contains { reopened.nodes[$0]?.properties["TEXT"] == "lineX~1line2" })
        await project.close()
    }

    @Test func savePreflightRefusesReadOnlyLaterSheetBeforeAnyWrite() async throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let project = try await fixture(folder), paths = project.sheets
        let before = try paths.map { try Data(contentsOf: $0) }
        let plan = try await project.replacementPlan(.init(text: "signal"), with: "Ready")
        try await project.apply(plan)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: paths[1].path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: paths[1].path) }
        await #expect(throws: (any Error).self) { try await project.saveTextPlan(plan) }
        for (index, path) in paths.enumerated() { #expect(try Data(contentsOf: path) == before[index]) }
        await project.close()
    }

    @Test func laterSaveFailureReportsSavedAndUnsavedSheets() async throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let project = try await fixture(folder)
        let plan = try await project.replacementPlan(.init(text: "signal"), with: "Ready")
        try await project.apply(plan)
        let later = plan.paths[1]
        do {
            try await project.saveTextPlan(plan, beforeSave: { path in
                if path == later { throw CommandError.refused(reason: "injected failure") }
            })
            Issue.record("Expected a partial save failure")
        } catch {
            let message = String(describing: error)
            #expect(message.contains("Saved sheets: " + plan.paths[0]))
            #expect(message.contains("Unsaved sheets: " + later))
        }
        #expect(try await project.sheetEditor(at: plan.paths[0]).state().dirty == false)
        #expect(try await project.sheetEditor(at: later).state().dirty)
        await project.close()
    }

    @Test func findScopesKindsCaseAndWholeWords() async throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let project = try await fixture(folder)
        var options = ProjectFindOptions(text: "signal")
        let all = try await project.find(options)
        #expect(all.count == 16)
        #expect(Set(all.map(\.kind)) == Set(ProjectTextKind.allCases).subtracting([.designator]))
        options.sheet = folder.appending(path: "A.SchDoc").path; options.kinds = [.text]; options.wholeWord = true
        #expect(try await project.find(options).map(\.occurrences) == [2, 1, 1])
        options.matchCase = true
        #expect(try await project.find(options).map(\.occurrences) == [1])
        options.text = "U1"; options.kinds = [.designator]
        #expect(try await project.find(options).count == 1)
        options.text = ""; await #expect(throws: (any Error).self) { try await project.find(options) }
        await project.close()
    }

    @Test func replacePreviewOneUndoPerSheetAndStaleRefusal() async throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let project = try await fixture(folder), paths = project.sheets.map(\.path)
        let originals = try paths.map { try Data(contentsOf: URL(filePath: $0)) }
        let options = ProjectFindOptions(text: "signal"), plan = try await project.replacementPlan(options, with: "µReady")
        #expect(plan.changes.count == 16 && plan.paths.count == 2)
        for path in paths { #expect(try await project.sheetEditor(at: path).state().undoCount == 0) }
        try await project.apply(plan)
        #expect(try await project.find(options).isEmpty)
        #expect(try await project.find(.init(text: "µReady")).count == 16)
        for (index, path) in paths.enumerated() {
            let editor = try await project.sheetEditor(at: path)
            #expect(await editor.state().undoCount == 1)
            try await editor.save()
            let reopened = try SchematicDocument(contentsOf: URL(filePath: path))
            #expect(reopened.problems.isEmpty)
            _ = try await editor.undo()
            #expect(await editor.state().dirty) // The saved baseline is the replacement.
            try await editor.save()
            #expect(try Data(contentsOf: URL(filePath: path)) == originals[index])
        }
        let stale = try await project.replacementPlan(options, with: "other")
        let editor = try await project.sheetEditor(at: paths[0]), version = await editor.current
        var node = version.document.schematic.nodes[version.document.schematic.drawingOrder[0]]!
        node.properties["B2_TEST"] = "changed"
        _ = try await editor.apply([.replace(version.document.schematic.drawingOrder[0], node)], base: version.token)
        await #expect(throws: (any Error).self) { try await project.apply(stale) }
        #expect(try await project.find(options).count == 16)
        #expect(try await project.sheetEditor(at: paths[1]).state().undoCount == 0)
        await project.close()
    }

    @Test func parameterBulkRoundTripFilterSortAndUndo() async throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let project = try await fixture(folder), table = try await project.parameterTable()
        #expect(table.parts.map(\.designator) == ["U1", "U2"])
        #expect(table.names == ["Comment", "Note"])
        #expect(table.rows(filter: "U1").map(\.designator) == ["U1"])
        #expect(table.rows(sort: "Designator", ascending: false).map(\.designator) == ["U2", "U1"])
        #expect(table.rows(filter: "signal", sort: "Comment").count == 2)
        let plan = try await project.parameterPlan([
            .init(.set, parts: table.parts, name: "Note", value: "µΩ quoted \"value\""),
            .init(.add, parts: table.parts, name: "Voltage", value: "3.3V"),
            .init(.remove, parts: table.parts, name: "Comment")
        ], in: table)
        #expect(plan.changes.count == 6)
        try await project.apply(plan)
        let after = try await project.parameterTable()
        #expect(after.parts.allSatisfy { $0.parameters == ["Note": "µΩ quoted \"value\"", "Voltage": "3.3V"] })
        for url in project.sheets {
            let editor = try await project.sheetEditor(at: url.path)
            #expect(await editor.state().undoCount == 1)
            try await editor.save()
            let sheet = try SchematicDocument(contentsOf: url).schematic
            #expect(!sheet.nodes.ids.contains { sheet.nodes[$0]?.record == .parameter && sheet.nodes[$0]?.properties["NAME"] == "Comment" })
            #expect(sheet.nodes.ids.contains { sheet.nodes[$0]?.record == .parameter && sheet.nodes[$0]?.properties["NAME"] == "Voltage" && sheet.nodes[$0]?.content == .text("3.3V") })
            _ = try await editor.undo()
        }
        #expect(try await project.parameterTable().parts.map(\.parameters) == table.parts.map(\.parameters))
        await #expect(throws: (any Error).self) { try await project.parameterPlan([.init(.set, parts: table.parts, name: "Note", value: "stale")], in: table) }
        await project.close()
    }

    @Test func validationBeforeAnyPublicationAndLeasedApply() async throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let project = try await fixture(folder), table = try await project.parameterTable()
        let edits = [PartParameterEdit(.set, parts: table.parts, name: "Bad|Name", value: "value")]
        await #expect(throws: (any Error).self) { try await project.parameterPlan(edits, in: table) }
        let duplicate = PartParameterEdit(.set, parts: table.parts, name: "note", value: "x")
        await #expect(throws: (any Error).self) { try await project.parameterPlan([duplicate, duplicate], in: table) }
        let plan = try await project.parameterPlan([.init(.add, parts: table.parts, name: "Extra", value: "new")], in: table)
        let editor = try await project.sheetEditor(at: project.sheets[1].path), lease = try await editor.acquireControl(client: "test")
        await #expect(throws: (any Error).self) { try await project.apply(plan) }
        #expect(try await project.sheetEditor(at: project.sheets[0].path).state().undoCount == 0)
        try await project.apply(plan, as: [project.sheets[1].path: lease])
        try await editor.releaseControl(lease)
        let changed = try await project.parameterTable()
        #expect(try await project.parameterPlan([.init(.add, parts: changed.parts, name: "Extra", value: "kept")], in: changed).changes.isEmpty)
        await project.close()
        let missing = folder.appending(path: "Missing.PrjPcb")
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=Lost.SchDoc\n".utf8).write(to: missing)
        let incomplete = try await ProjectSession.open(missing, store: DocumentStore())
        await #expect(throws: (any Error).self) { try await incomplete.find(.init(text: "signal")) }
        await #expect(throws: (any Error).self) { try await incomplete.parameterTable() }
        var options = ProjectFindOptions(text: "signal"); options.sheet = folder.appending(path: "A.SchDoc").path
        #expect(try await incomplete.find(options).count == 8)
        await incomplete.close()
    }

    @Test func duplicateParametersAndReadOnlySheetsRefuseBulkEdits() async throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Duplicate.SchDoc")
        let bytes = schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|LIBREFERENCE=Test", "|RECORD=34|OWNERINDEX=1|TEXT=U1",
            "|RECORD=41|OWNERINDEX=1|NAME=Note|TEXT=one", "|RECORD=41|OWNERINDEX=1|NAME=note|TEXT=two"])
        try bytes.write(to: url)
        let duplicate = try await ProjectSession.open(document: url, store: DocumentStore())
        await #expect(throws: (any Error).self) { try await duplicate.parameterTable() }
        #expect(try Data(contentsOf: url) == bytes)
        await duplicate.close()
        let ascii = folder.appending(path: "ASCII.SchDoc")
        let text = Data("|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0\n|RECORD=31\n|RECORD=4|TEXT=Signal\n".utf8)
        try text.write(to: ascii)
        let readOnly = try await ProjectSession.open(document: ascii, store: DocumentStore())
        #expect(try await readOnly.find(.init(text: "Signal")).count == 1)
        await #expect(throws: (any Error).self) { try await readOnly.replacementPlan(.init(text: "Signal"), with: "Ready") }
        #expect(try Data(contentsOf: ascii) == text)
        await readOnly.close()
    }

    @Test(arguments: [0, 1, 2, 3]) func parameterValueLocksRefuseBeforeAnySheetPublishes(_ state: Int) async throws {
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let project = try await fixture(folder, readOnlyState: state), table = try await project.parameterTable()
        let originals = try project.sheets.map { try Data(contentsOf: $0) }, locked = state & 2 != 0
        for kind in [ProjectTextKind.parameter, .comment, .designator] {
            var options = ProjectFindOptions(text: kind == .designator ? "U" : "signal"); options.kinds = [kind]
            #expect(try await project.find(options).count == 2)
            if locked {
                await #expect(throws: (any Error).self) { try await project.replacementPlan(options, with: "Changed") }
            } else {
                let plan = try await project.replacementPlan(options, with: "Changed")
                #expect(plan.changes.count == 2); try await project.apply(plan)
                for url in project.sheets { _ = try await project.sheetEditor(at: url.path).undo() }
            }
        }
        let fresh = try await project.parameterTable()
        for action in [PartParameterEdit.Action.set, .remove] {
            let edits = [PartParameterEdit(action, parts: fresh.parts, name: "Note", value: "Changed")]
            if locked {
                await #expect(throws: (any Error).self) { try await project.parameterPlan(edits, in: fresh) }
            } else {
                let current = try await project.parameterTable(), plan = try await project.parameterPlan(edits, in: current)
                #expect(plan.changes.count == 2); try await project.apply(plan)
                for url in project.sheets { _ = try await project.sheetEditor(at: url.path).undo() }
            }
        }
        let current = try await project.parameterTable()
        #expect(current.parts == table.parts)
        #expect(try await project.parameterPlan([.init(.set, parts: current.parts, name: "Note", value: "signal")], in: current).changes.isEmpty)
        #expect(try await project.parameterPlan([.init(.add, parts: current.parts, name: "Note", value: "Ignored")], in: current).changes.isEmpty)
        for (index, url) in project.sheets.enumerated() {
            let editor = try await project.sheetEditor(at: url.path), editing = await editor.state()
            #expect(!editing.dirty && editing.undoCount == 0)
            try await editor.save()
            #expect(try Data(contentsOf: url) == originals[index])
        }
        await project.close()
    }

    @Test func nativeParametersPreserveTokensAndNewRecordSchema() async throws {
        let sourceURL = Corpus.root.appending(path: "openrex-v1i1/design/[26] - PWR PMIC.SchDoc")
        guard FileManager.default.fileExists(atPath: sourceURL.path) else { try Test.cancel("Native sheet missing") }
        let source = try Data(contentsOf: sourceURL), sourceDocument = try SchematicDocument(data: source)
        let folder = try directory(); defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "Native.SchDoc"); try source.write(to: url)
        let project = try await ProjectSession.open(document: url, store: DocumentStore()), table = try await project.parameterTable()
        let part = try #require(table.parts.first { !$0.parameters.isEmpty })
        let name = try #require(part.parameters.keys.sorted().first), value = "µNative replacement"
        let plan = try await project.parameterPlan([.init(.set, parts: [part], name: name, value: value)], in: table)
        try await project.apply(plan)
        let editor = try await project.sheetEditor(at: url.path); try await editor.save()
        let reopened = try SchematicDocument(contentsOf: url)
        #expect(try await project.parameterTable().parts.first { $0.id == part.id }?.parameters[name] == value)
        var changed = 0
        for (oldStream, newStream) in zip(sourceDocument.streams, reopened.streams) {
            #expect(oldStream.path == newStream.path && oldStream.records.count == newStream.records.count)
            if oldStream.records.isEmpty { #expect(oldStream.data == newStream.data) }
            for (oldRange, newRange) in zip(oldStream.records, newStream.records) {
                let old = Data(oldStream.data[oldRange]), new = Data(newStream.data[newRange])
                if old == new { continue }; changed += 1
                func otherTokens(_ record: Data) -> [Data] {
                    let body = Data(record.dropFirst(4)).prefix { $0 != 0 }
                    return body.split(separator: 124, omittingEmptySubsequences: false).map(Data.init).filter {
                        !$0.starts(with: Data("TEXT=".utf8)) && !$0.starts(with: Data("%UTF8%TEXT=".utf8))
                    }
                }
                #expect(otherTokens(old) == otherTokens(new))
            }
        }
        #expect(changed == 1)
        let fresh = try await project.parameterTable()
        let added = try await project.parameterPlan([.init(.add, parts: [fresh.parts.first { $0.id == part.id }!], name: "B2_Test", value: "µTest")], in: fresh)
        try await project.apply(added); try await editor.save()
        let saved = try SchematicDocument(contentsOf: url)
        let newID = try #require(saved.schematic.nodes.ids.first { saved.schematic.nodes[$0]?.properties["NAME"] == "B2_Test" })
        let node = try #require(saved.schematic.nodes[newID])
        #expect(node.record == .parameter && node.parent != nil && node.hidden && node.content == .text("µTest"))
        #expect(node.properties["UNIQUEID"]?.count == 8)
        func raw(_ id: SchematicNodeID, _ document: SchematicDocument) throws -> Data {
            let source = try #require(document.schematic.nodes.source(of: id))
            return Data(document.streams[Int(source.stream)].data[source.range])
        }
        let nativeID = try #require(sourceDocument.schematic.drawingOrder.first { sourceDocument.schematic.nodes[$0]?.record == .parameter && sourceDocument.schematic.nodes[$0]?.parent.flatMap { sourceDocument.schematic.nodes[$0]?.record } == .component })
        let native = try raw(nativeID, sourceDocument), emitted = try raw(newID, saved)
        // The same text propblock framing and common component-parameter fields as native records; no binary pin block.
        #expect(emitted[3] == native[3] && emitted.last == native.last && emitted[3] == 0 && emitted.last == 0)
        let length = emitted.prefix(4).enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * $1.offset) }
        #expect(Int(length) == emitted.count - 4)
        for key in ["RECORD", "OWNERINDEX", "OWNERPARTID", "TEXT", "NAME"] {
            func has(_ block: Data) -> Bool {
                block.dropFirst(4).split(separator: 124).contains { $0.starts(with: Data((key + "=").utf8)) }
            }
            #expect(has(native) && has(emitted))
        }
        #expect(emitted.range(of: Data([124] + Array("TEXT=".utf8) + [0xB5] + Array("Test".utf8))) != nil)
        #expect(try Data(contentsOf: sourceURL) == source)
        await project.close()
    }

    @Test func nativeValueLockedParametersRefuseWithoutChangingBytes() async throws {
        let url = Corpus.root.appending(path: "openrex-v1i1/design/[26] - PWR PMIC.SchDoc")
        guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Native sheet missing") }
        let bytes = try Data(contentsOf: url), sheet = try SchematicDocument(data: bytes).schematic
        let id = try #require(sheet.nodes.ids.first {
            guard let node = sheet.nodes[$0] else { return false }
            return node.record == .parameter && (Int(node.properties["READONLYSTATE"] ?? "0") ?? 0) & 2 != 0
                && node.parent.flatMap { sheet.nodes[$0]?.record } == .component
        })
        let node = try #require(sheet.nodes[id]), name = try #require(node.properties["NAME"])
        guard case let .text(value) = node.content else { Issue.record("Native parameter has no text"); return }
        let project = try await ProjectSession.open(document: url, store: DocumentStore()), table = try await project.parameterTable()
        let part = try #require(table.parts.first { $0.parameters[name] == value })
        await #expect(throws: (any Error).self) {
            try await project.parameterPlan([.init(.set, parts: [part], name: name, value: "Changed")], in: table)
        }
        await #expect(throws: (any Error).self) { try await project.replacementPlan(.init(text: value), with: "Changed") }
        #expect(try await project.sheetEditor(at: url.path).state().undoCount == 0)
        #expect(try Data(contentsOf: url) == bytes)
        await project.close()
    }

    private func directory() throws -> URL {
        let folder = Corpus.package.appending(path: ".build/b2-tests/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    private func fixture(_ folder: URL, readOnlyState: Int? = nil) async throws -> ProjectSession {
        let project = folder.appending(path: "P.PrjPcb")
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n".utf8).write(to: project)
        for (name, designator) in [("A", "U1"), ("B", "U2")] {
            let lock = name == "B" ? readOnlyState.map { "|READONLYSTATE=\($0)" } ?? "" : ""
            try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART000\(name)|LIBREFERENCE=Test|PARTCOUNT=2|CURRENTPARTID=1",
                "|RECORD=34|OWNERINDEX=1|TEXT=\(designator)\(lock)", "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=Signal\(lock)",
                "|RECORD=41|OWNERINDEX=1|NAME=Note|TEXT=signal\(lock)", "|RECORD=4|TEXT=Signal signal SIGNALish",
                "|RECORD=28|TEXT=Signal", "|RECORD=209|TEXT=Signal", "|RECORD=25|TEXT=Signal", "|RECORD=18|NAME=Signal|WIDTH=100", "|RECORD=17|TEXT=Signal"])
                .write(to: folder.appending(path: name + ".SchDoc"))
        }
        return try await ProjectSession.open(project, store: DocumentStore())
    }
}
