import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumSession

@Suite struct VariantEditingTests {
    private func folder() throws -> URL {
        let folder = Corpus.package.appending(path: ".build/i5-tests/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    @Test func pickerAlternateParametersAndCurrentFootprintSurviveSaveReopenAndBOM() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb"), library = folder.appending(path: "Parts.SchLib")
        try LibraryFixture.schematicAlternate().write(to: library)
        try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|LIBREFERENCE=Base|PARTCOUNT=2|CURRENTPARTID=1",
            "|RECORD=34|OWNERINDEX=1|TEXT=C1", "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT==Capacitance",
            "|RECORD=41|OWNERINDEX=1|NAME=Capacitance|TEXT=100uF"]).write(to: folder.appending(path: "S.SchDoc"))
        let original = try ProjectDocument.newProject().addingDocument(path: "S.SchDoc").creatingVariant("Lite")
        try original.originalData.write(to: file)
        let store = DocumentStore(), owner = DocumentStore.Owner.make()
        let source = try await PartCatalog.load(library, store: store, owner: owner)
        let choice = try #require(try await PartCatalog.search("Alternate", in: [source.source]).first)
        let alternate = try VariantAlternate(await PartCatalog.prepare(choice))
        #expect(alternate.comment == "=Capacitance" && alternate.footprint == "B")
        #expect(alternate.parameters == [.init(name: "Comment", value: "=Capacitance"), .init(name: "Capacitance", value: "120uF")])
        let editor = ProjectParameterEditingSession.openProject(at: file, document: original)
        _ = try await editor.editVariant(.alternate("Lite", designator: "C1", path: "\\PART0001", part: alternate), base: await editor.current.token)
        #expect(await editor.state().undoCount == 1)
        let edited = await editor.current.document.originalData
        _ = try await editor.undo()
        #expect(await editor.current.document.originalData == original.originalData)
        _ = try await editor.redo()
        #expect(await editor.current.document.originalData == edited)
        try await editor.save()
        let reopened = try ProjectDocument(contentsOf: file), variant = try reopened.variant(named: "Lite")
        #expect(reopened.originalData == edited)
        #expect(variant.alternates["\\PART0001"]?.footprint == "B")
        #expect(variant.parameterVariations["C1"] == ["Comment": "=Capacitance", "Capacitance": "120uF"])
        let section = try #require(reopened.sections.first { $0.name == "ProjectVariant1" })
        #expect(section.value("ParamVariation1") == "ParameterName=Comment|VariantValue==Capacitance")
        #expect(section.value("ParamVariation2") == "ParameterName=Capacitance|VariantValue=120uF")
        #expect(section.value("ParamDesignator1") == "C1" && section.value("ParamDesignator2") == "C1")
        let project = try await ProjectSession.open(file, store: store)
        #expect(try await project.billOfMaterials().lines.first?.comment == "100uF")
        let bom = try await project.billOfMaterials(variant: "Lite")
        #expect(bom.lines.count == 1 && bom.lines[0].quantity == 1)
        #expect(bom.lines[0].comment == "120uF" && bom.lines[0].footprint == "B")
        #expect(bom.lines[0].parameters["Capacitance"] == ["120uF"])
        let context = try await project.schematicContext(variant: "Lite", sheet: folder.appending(path: "S.SchDoc").path)
        #expect(context.variant?.parameters.values.contains { $0["Comment"] == "120uF" } == true)
        await project.close(); await store.releaseLibraryOwner(owner)
    }
    @Test func explicitAlternateCommentWinsThroughHistorySaveBOMAndSheetText() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb"), sheet = folder.appending(path: "S.SchDoc")
        try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|LIBREFERENCE=R|PARTCOUNT=2|CURRENTPARTID=1",
            "|RECORD=34|OWNERINDEX=1|TEXT=R1", "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=10k"]).write(to: sheet)
        let original = try ProjectDocument.newProject().addingDocument(path: "S.SchDoc").creatingVariant("Lite")
        try original.originalData.write(to: file)
        let editor = ProjectParameterEditingSession.openProject(at: file, document: original)
        _ = try await editor.editVariant(.alternate("Lite", designator: "R1", path: "\\PART0001",
            part: .init(comment: "20k", symbol: "R", library: "L.SchLib")), base: await editor.current.token)
        let alternate = await editor.current.document.originalData
        _ = try await editor.editVariant(.parameter("Lite", designator: "R1", name: "Comment", value: "47k", path: "\\PART0001"), base: await editor.current.token)
        let edited = await editor.current.document.originalData
        _ = try await editor.undo(); #expect(await editor.current.document.originalData == alternate)
        _ = try await editor.redo(); #expect(await editor.current.document.originalData == edited)
        try await editor.save()
        #expect(try ProjectDocument(contentsOf: file).originalData == edited)
        let project = try await ProjectSession.open(file, store: DocumentStore())
        #expect(try await project.billOfMaterials(variant: "Lite").lines.first?.comment == "47k")
        let context = try await project.schematicContext(variant: "Lite", sheet: sheet.path)
        #expect(context.variant?.parameters.values.contains { $0["Comment"] == "47k" } == true)
        await project.close()
    }
    @Test func parameterIdentityMismatchRefusesWithoutBytesOrHistory() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb")
        try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|LIBREFERENCE=R|PARTCOUNT=2|CURRENTPARTID=1",
            "|RECORD=34|OWNERINDEX=1|TEXT=R1", "|RECORD=1|UNIQUEID=PART0002|LIBREFERENCE=R|PARTCOUNT=2|CURRENTPARTID=1",
            "|RECORD=34|OWNERINDEX=3|TEXT=R2"]).write(to: folder.appending(path: "S.SchDoc"))
        let original = try ProjectDocument.newProject().addingDocument(path: "S.SchDoc").creatingVariant("Lite")
        try original.originalData.write(to: file)
        let editor = ProjectParameterEditingSession.openProject(at: file, document: original)
        for edit in [VariantEdit.parameter("Lite", designator: "R1", name: "Comment", value: "47k", path: "\\PART0002"),
                     .parameters("Lite", designator: "R1", values: [.init(name: "Comment", value: "47k")], path: "\\PART0002")] {
            await #expect(throws: CommandError.self) { try await editor.editVariant(edit, base: await editor.current.token) }
            #expect(await editor.current.document.originalData == original.originalData)
            #expect(await editor.state().undoCount == 0)
            #expect(await editor.state().redoCount == 0)
            #expect(try Data(contentsOf: file) == original.originalData)
        }
    }
    @Test func alternateParameterFailurePublishesNothingAndKeepsExistingOverrides() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb")
        let original = try ProjectDocument.newProject().creatingVariant("Lite")
            .varyingParameter("Lite", designator: "C1", parameter: "Rating", value: "50V", path: "\\PART0001")
            .varyingParameter("Lite", designator: "C1", parameter: "Capacitance", value: "110uF")
        try original.originalData.write(to: file)
        let editor = ProjectParameterEditingSession.openProject(at: file, document: original)
        var part = VariantAlternate(comment: "=Capacitance", symbol: "Alternate", library: "L.SchLib",
            parameters: [.init(name: "Capacitance", value: "120uF"), .init(name: "Comment", value: "bad|value")])
        await #expect(throws: (any Error).self) {
            try await editor.editVariant(.alternate("Lite", designator: "C1", path: "\\PART0001", part: part), base: await editor.current.token)
        }
        #expect(await editor.current.document.originalData == original.originalData)
        #expect(await editor.state().undoCount == 0)
        part.parameters.removeLast()
        _ = try await editor.editVariant(.alternate("Lite", designator: "C1", path: "\\PART0001", part: part), base: await editor.current.token)
        #expect(try await editor.current.document.variant(named: "Lite").parameterVariations["C1"] == ["Rating": "50V", "Capacitance": "120uF"])
    }
    @Test func alternateParametersRestoreAltiumCorpusBytes() throws {
        let file = try Corpus.removed("odriverobotics_ODriveHardware/v3/two_ax_PCB.PrjPcb")
        let source = try ProjectDocument(contentsOf: file)
        let native = try #require(source.sections.first { $0.name == "ProjectVariant1" })
        let count = native.entries.prefix { $0.key != "Variation2" }.count { $0.key.hasPrefix("ParamDesignator") }
        let text = try #require(String(data: source.originalData, encoding: .windowsCP1252))
        let start = try #require(text.range(of: "[ProjectVariant1]")), end = try #require(text.range(of: "\r\nVariation2="))
        // Isolate the native C11 block so the byte oracle does not repeatedly rewrite all 45 alternates.
        let block = String(text[start.lowerBound..<end.lowerBound])
            .replacingOccurrences(of: "\r\nVariationCount=45\r\n", with: "\r\nVariationCount=1\r\n")
        let bytes = try #require(("[Design]\r\n" + block + "\r\nParamVariationCount=\(count)\r\n").data(using: .windowsCP1252))
        let project = try ProjectDocument(data: bytes), variant = try project.variant(named: "48V")
        let section = try #require(project.sections.first { $0.name == "ProjectVariant1" })
        let alternate = try #require(variant.alternates["\\PPLLJTWG"])
        var removed = project, parameters: [ProjectParameter] = []
        for i in 1...variant.parameterVariationCount where section.value("ParamDesignator\(i)") == "C11" {
            let raw = try #require(section.value("ParamVariation\(i)"))
            let fields = raw.components(separatedBy: "|VariantValue=")
            let name = String(fields[0].dropFirst("ParameterName=".count))
            parameters.append(.init(name: name, value: fields[1]))
            removed = try removed.varyingParameter("48V", designator: "C11", parameter: name, value: nil)
        }
        #expect(parameters.contains(.init(name: "Capacitance", value: "120uF")))
        let restored = try VariantEdit.alternate("48V", designator: "C11", path: "\\PPLLJTWG", part: .init(
            comment: alternate.comment, symbol: alternate.libraryReference, library: alternate.sourceLibrary, footprint: alternate.footprint,
            designItemID: alternate.designItemID, databaseTable: alternate.databaseTable, itemGUID: alternate.itemGUID,
            revisionGUID: alternate.revisionGUID, parameters: parameters)).apply(to: removed)
        #expect(restored.originalData == project.originalData)
        #expect(try ProjectDocument(data: restored.originalData).variant(named: "48V").parameterVariations == variant.parameterVariations)
    }
    @Test func operationsHistoryDirtySaveRecoveryAndConflict() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb"), original = try await ProjectFile.create(at: file)
        let recovery = RecoveryStore(directory: folder.appending(path: "Recovery"), delay: .seconds(3600))
        let editor = await DocumentStore(recovery: recovery).projectParameterEditor(at: file, document: original)
        func apply(_ edit: VariantEdit) async throws { _ = try await editor.editVariant(edit, base: await editor.current.token) }
        try await apply(.create("Lite"))
        try await apply(.rename("Lite", to: "Reduced"))
        try await apply(.duplicate("Reduced", as: "Copy"))
        try await apply(.delete("Copy"))
        try await apply(.unfit("Reduced", designator: "R1_CH2", path: "\\2CHANNEL1\\PART0001"))
        #expect(try await editor.current.document.variant(named: "Reduced").notFittedPaths == ["\\2CHANNEL1\\PART0001"])
        try await apply(.fit("Reduced", designator: "R1_CH2", path: "\\2CHANNEL1\\PART0001"))
        try await apply(.alternate("Reduced", designator: "R1_CH2", path: "\\2CHANNEL1\\PART0001", part: .init(comment: "20k", symbol: "R", library: "Parts.SchLib", footprint: "0603")))
        #expect(try await editor.current.document.variant(named: "Reduced").alternates["\\2CHANNEL1\\PART0001"]?.comment == "20k")
        try await apply(.parameter("Reduced", designator: "R1_CH2", name: "Comment", value: "22k"))
        try await apply(.parameter("Reduced", designator: "R1_CH2", name: "Comment", value: "33k"))
        try await apply(.parameter("Reduced", designator: "R1_CH2", name: "Comment", value: nil))
        try await apply(.parameters("Reduced", designator: "R1_CH2", values: [.init(name: "Comment", value: "47k"), .init(name: "Voltage", value: "50V")]))
        let draft = try await editor.variantParameterDraft("Reduced", designator: "R1_CH2")
        #expect(draft.rows.map(\.name) == ["Comment", "Voltage"])
        _ = try await editor.editVariant(.parameters("Reduced", designator: "R1_CH2", values: draft.rows), base: draft.version)
        let state = await editor.state()
        #expect(state.dirty && state.undoCount == 11)
        #expect(try Data(contentsOf: file) == original.originalData)
        try await recovery.flush()
        #expect(try await recovery.candidates().count == 1)
        let recovered = ProjectParameterEditingSession.openProject(at: file, document: original)
        try await recovered.recover(from: RecoveryStore(directory: folder.appending(path: "Recovery")))
        #expect(await recovered.current.document.originalData == editor.current.document.originalData)
        #expect(await recovered.state().dirty)
        _ = try await recovered.undo()
        #expect(await recovered.current.document.originalData == original.originalData)
        for _ in 0..<11 { _ = try await editor.undo() }
        #expect(!(await editor.state().dirty))
        #expect(await editor.current.document.originalData == original.originalData)
        for _ in 0..<11 { _ = try await editor.redo() }
        try await editor.save()
        #expect(!(await editor.state().dirty))
        #expect(try await recovery.candidates().isEmpty)
        #expect(try ProjectDocument(contentsOf: file).variant(named: "Reduced").parameterVariations["R1_CH2"] == ["Comment": "47k", "Voltage": "50V"])
        let lease = try await editor.acquireControl(client: "test")
        await #expect(throws: CommandError.self) { try await apply(.create("Blocked")) }
        try await editor.releaseControl(lease)
        let before = await editor.current
        await #expect(throws: CommandError.self) { try await editor.editVariant(.parameters("Reduced", designator: "R1_CH2", values: []), base: draft.version) }
        await #expect(throws: (any Error).self) { try await apply(.parameter("Reduced", designator: "R1", name: "Bad", value: "a|b")) }
        #expect(await editor.current.token == before.token)
        try await apply(.create("Unsaved"))
        let external = Data("[Design]\n; external\n".utf8); try external.write(to: file)
        await #expect(throws: (any Error).self) { try await editor.save() }
        #expect(try Data(contentsOf: file) == external)
        #expect(await editor.state().dirty)
    }
    @Test func projectOwnersPreserveSharedHistoryAndSavedAuthority() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb"), original = try await ProjectFile.create(at: file)
        let store = DocumentStore(), first = DocumentStore.Owner.make(), second = DocumentStore.Owner.make()
        await store.retainProjectEditor(at: file, for: first); await store.retainProjectEditor(at: file, for: second)
        let editor = await store.projectParameterEditor(at: file, document: original)
        _ = try await editor.editVariant(.create("Lite"), base: await editor.current.token)
        #expect(await store.projectEditorsClosing(owners: [first]).isEmpty)
        #expect(await editor.state().undoCount == 1)
        try await editor.save()
        #expect(await store.projectParameterEditor(at: file, document: original) === editor)
        #expect(await editor.current.document.variantNames == ["Lite"])
        await store.releaseProjectEditors(for: first)
        let closing = await store.projectEditorsClosing(owners: [second])
        #expect(closing.count == 1 && closing.first === editor)
        #expect(await editor.state().undoCount == 1)
        await store.releaseProjectEditors(for: second)
    }
    @Test func projectCloseReservesOnlyTheLastOwnersAndReleasesOnCancel() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb"), document = try await ProjectFile.create(at: file)
        let store = DocumentStore(), first = DocumentStore.Owner.make(), second = DocumentStore.Owner.make()
        await store.retainProjectEditor(at: file, for: first); await store.retainProjectEditor(at: file, for: second)
        let editor = await store.projectParameterEditor(at: file, document: document)
        #expect(try await store.reserveProjectEditorClose(editor, owners: [first]) == nil)
        let token = try #require(try await store.reserveProjectEditorClose(editor, owners: [first, second]))
        await #expect(throws: CommandError.self) { try await store.reserveProjectEditorClose(editor, owners: [first, second]) }
        await #expect(throws: CommandError.self) { try await editor.editVariant(.create("Blocked"), base: await editor.current.token) }
        await store.cancelProjectEditorClose(editor, token: token)
        _ = try await editor.editVariant(.create("Allowed"), base: await editor.current.token)
        #expect(await editor.current.document.variantNames == ["Allowed"])
    }
    @Test func multipartFittingAndAlternatesEditWholePackageInOneTransaction() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb"), sheet = folder.appending(path: "S.SchDoc")
        var records = ["|RECORD=31"]
        for unit in 1...2 {
            let owner = records.count
            records += ["|RECORD=1|UNIQUEID=PART000\(unit)|LIBREFERENCE=DUAL|PARTCOUNT=3|CURRENTPARTID=\(unit)",
                "|RECORD=34|OWNERINDEX=\(owner)|TEXT=U1", "|RECORD=41|OWNERINDEX=\(owner)|NAME=Comment|TEXT=Base"]
        }
        try schematicFixture(records).write(to: sheet)
        let original = try await ProjectFile.create(at: file)
        let document = try await ProjectFile.add(sheet, to: file, document: original)
        let editor = ProjectParameterEditingSession.openProject(at: file, document: document)
        _ = try await editor.editVariant(.create("Lite"), base: await editor.current.token)
        let baseline = await editor.current.document.originalData
        for edit in [VariantEdit.unfit("Lite", designator: "U1", path: "\\PART0001"), .fit("Lite", designator: "U1", path: "\\PART0002"),
            .alternate("Lite", designator: "U1", path: "\\PART0001", part: .init(comment: "Alt", symbol: "Other", library: "L.SchLib", footprint: "FP"))] {
            _ = try await editor.editVariant(edit, base: await editor.current.token)
            #expect(await editor.state().undoCount == 2)
            let project = try await ProjectSession.open(file, document: await editor.current.document, store: DocumentStore())
            let compiled = try await project.compiled(variant: "Lite")
            #expect(compiled.components.count == 2)
            #expect(Set(compiled.components.map(\.fitted)).count == 1)
            #expect(Set(compiled.components.map(\.libraryReference)).count == 1)
            let bom = try await project.billOfMaterials(variant: "Lite")
            #expect(bom.lines.count == 1 && bom.lines[0].quantity == 1)
            if case .unfit = edit { #expect(!bom.lines[0].fitted) }
            if case .alternate = edit { #expect(bom.lines[0].comment == "Alt") }
            await project.close()
            _ = try await editor.undo()
            #expect(await editor.current.document.originalData == baseline)
        }
    }
    @Test func editedSnapshotUpdatesAppearanceBOMAndParameters() async throws {
        let folder = try folder(); defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb"), sheet = folder.appending(path: "S.SchDoc")
        try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|LIBREFERENCE=R|PARTCOUNT=2|CURRENTPARTID=1",
            "|RECORD=34|OWNERINDEX=1|TEXT=R1", "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=10k",
            "|RECORD=14|OWNERINDEX=1|LOCATION.X=0|CORNER.X=100|CORNER.Y=100"]).write(to: sheet)
        let original = try await ProjectFile.create(at: file)
        let document = try await ProjectFile.add(sheet, to: file, document: original)
        let editor = ProjectParameterEditingSession.openProject(at: file, document: document)
        _ = try await editor.editVariant(.create("Lite"), base: await editor.current.token)
        _ = try await editor.editVariant(.unfit("Lite", designator: "R1", path: "\\PART0001"), base: await editor.current.token)
        let project = try await ProjectSession.open(file, document: await editor.current.document, store: DocumentStore())
        #expect(try await project.billOfMaterials(variant: "Lite").lines.first?.fitted == false)
        let context = try await project.schematicContext(variant: "Lite", sheet: sheet.path)
        #expect(context.variant != nil)
        let compiled = try await project.compiled(variant: "Lite")
        #expect(compiled.components.count == 1 && !compiled.components[0].fitted)
        let renamed = try await ProjectSession.open(file, document: VariantEdit.rename("Lite", to: "Small").apply(to: await editor.current.document), store: DocumentStore())
        #expect(renamed.retainedVariant("Lite", from: project) == "Small")
        #expect(project.retainedVariant("Small", from: renamed) == "Lite")
        let deleted = try await ProjectSession.open(file, document: VariantEdit.delete("Lite").apply(to: await editor.current.document), store: DocumentStore())
        #expect(deleted.retainedVariant("Lite", from: project) == nil)
        await renamed.close(); await deleted.close(); await project.close()
    }
}
