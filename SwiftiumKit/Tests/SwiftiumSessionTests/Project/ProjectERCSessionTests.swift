import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

@Suite struct ProjectERCSessionTests {
    @Test func lowercaseERCMatrixEditsTwicePreserveSpellingAndUndoBytes() async throws {
        let folder = Corpus.package.appending(path: ".build/l3-erc/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb")
        let rows = ProjectERCOptions.defaultMatrix.enumerated().map { "l\($0.offset + 1)=\($0.element)\r\n" }.joined()
        let data = Data(("[Design]\r\n[ERC Connection Matrix]\r\n" + rows + "\r\n[Opaque]\r\nKeep=yes\r\n").utf8)
        let document = try ProjectDocument(data: data)
        try data.write(to: file)
        let editor = ProjectParameterEditingSession.openProject(at: file, document: document)
        for level: Character in ["E", "F"] {
            var options = await editor.current.document.ercOptions
            let changed = options.setConnectionLevel(level, row: 0, column: 0); #expect(changed)
            _ = try await editor.apply([.erc(options)], base: await editor.current.token)
            try await editor.save()
            let reopened = try ProjectDocument(contentsOf: file)
            #expect(reopened.ercOptions == options)
            #expect(reopened.sections.first { $0.name == "ERC Connection Matrix" }?.entries.map(\.key) == (1...17).map { "l\($0)" })
            let expected = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "l1=\(ProjectERCOptions.defaultMatrix[0])", with: "l1=\(options.matrix[0])")
            #expect(reopened.originalData == Data(expected.utf8))
        }
        _ = try await editor.undo(); _ = try await editor.undo()
        #expect(await editor.current.document.originalData == data)
        try await editor.save()
        #expect(try Data(contentsOf: file) == data)
    }

    @Test func matrixEditChangesCompileSeverityWithHistoryAndSavedReopen() async throws {
        let folder = Corpus.package.appending(path: ".build/i6-session/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb")
        try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001", "|RECORD=34|OWNERINDEX=1|TEXT=U1",
            "|RECORD=2|OWNERINDEX=1|DESIGNATOR=1|ELECTRICAL=1|LOCATION.X=90|LOCATION.Y=100|PINLENGTH=10",
            "|RECORD=1|UNIQUEID=PART0002", "|RECORD=34|OWNERINDEX=4|TEXT=U2",
            "|RECORD=2|OWNERINDEX=4|DESIGNATOR=1|ELECTRICAL=2|LOCATION.X=90|LOCATION.Y=100|PINLENGTH=10"]).write(to: folder.appending(path: "S.SchDoc"))
        let document = try ProjectDocument.newProject().addingDocument(path: "S.SchDoc")
        try document.originalData.write(to: file)
        let original = try await ProjectSession.open(file, store: DocumentStore())
        #expect(try await original.compiled().violations.first { $0.message.contains("conflicts with") }?.severity == .warning)
        let editor = ProjectParameterEditingSession.openProject(at: file, document: document)
        var options = document.ercOptions
        let changed = options.setConnectionLevel("E", row: 1, column: 2); #expect(changed)
        var invalid = options; invalid.matrix[0] = "invalid"
        await #expect(throws: CommandError.self) {
            try await editor.apply([.properties([.init(name: "MustNotPublish", value: "bad options")], invalid)], base: await editor.current.token)
        }
        #expect(await editor.current.document.originalData == document.originalData)
        #expect(await editor.state().undoCount == 0)
        _ = try await editor.apply([.properties(document.parameterRows, options)], base: await editor.current.token)
        #expect(await editor.state().undoCount == 1)
        _ = try await editor.undo(); #expect(await editor.current.document.originalData == document.originalData)
        _ = try await editor.redo(); try await editor.save()
        let reopened = try await ProjectSession.open(file, store: DocumentStore())
        #expect(try await reopened.compiled().violations.first { $0.message.contains("conflicts with") }?.severity == .error)
        await original.close(); await reopened.close()
        for level: Character in ["W", "N", "F"] {
            let changed = options.setConnectionLevel(level, row: 2, column: 1); #expect(changed)
            #expect(Array(options.matrix[1])[2] == level && Array(options.matrix[2])[1] == level)
            _ = try await editor.saveParameters(.edit(.erc(options)), base: await editor.current.token)
            let project = try await ProjectSession.open(file, store: DocumentStore())
            let conflicts = try await project.compiled().violations.filter { $0.message.contains("conflicts with") }
            #expect(conflicts.count == (level == "N" ? 0 : 1))
            if level != "N" { #expect(conflicts.first?.severity == (level == "F" ? .fatal : .warning)) }
            await project.close()
        }
    }
    @Test func draftingLevelsUseNativeKeysDefaultsHistoryAndSavedReopen() async throws {
        let folder = Corpus.package.appending(path: ".build/i6-levels/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb")
        try schematicFixture(["|RECORD=31", "|RECORD=27|LOCATIONCOUNT=2|X1=100|Y1=100|X2=300|Y2=100",
            "|RECORD=25|TEXT=A|LOCATION.X=100|LOCATION.Y=100", "|RECORD=25|TEXT=B|LOCATION.X=300|LOCATION.Y=100"])
            .write(to: folder.appending(path: "S.SchDoc"))
        let document = try ProjectDocument.newProject().addingDocument(path: "S.SchDoc")
        try document.originalData.write(to: file)
        let editor = ProjectParameterEditingSession.openProject(at: file, document: document)
        #expect(document.ercOptions.levels.isEmpty)
        #expect(document.ercOptions.level(for: "Nets with multiple names") == 1)
        for level in [1, 0, 3, 2] {
            // The first save creates the full 165-key section, so each edit starts from the current document, as the app's draft does.
            var options = await editor.current.document.ercOptions
            options.levels["Type14"] = level
            _ = try await editor.apply([.erc(options)], base: await editor.current.token)
            _ = try await editor.undo()
            _ = try await editor.redo()
            try await editor.save()
            let project = try await ProjectSession.open(file, store: DocumentStore())
            let findings = try await project.compiled().violations.filter { $0.kind == "Nets with multiple names" }
            #expect(findings.count == (level == 0 ? 0 : 1))
            if level != 0 { #expect(findings.first?.severity.rawValue == [1: "warning", 2: "error", 3: "fatal"][level]) }
            let saved = try ProjectDocument(contentsOf: file).ercOptions
            #expect(saved.levels["Type14"] == level && saved.levels.count == 165 && saved.matrix == options.matrix)
            await project.close()
        }
    }
    @Test func legacyDraftingLevelsDisableAndEscalateAfterSaveReopen() async throws {
        let folder = Corpus.package.appending(path: ".build/i6-levels/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb")
        try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001", "|RECORD=34|OWNERINDEX=1|TEXT=R1",
            "|RECORD=1|UNIQUEID=PART0002", "|RECORD=34|OWNERINDEX=3|TEXT=R1",
            "|RECORD=1|UNIQUEID=PART0003", "|RECORD=34|OWNERINDEX=5|TEXT=R2",
            "|RECORD=2|OWNERINDEX=5|DESIGNATOR=1|ELECTRICAL=4|LOCATION.X=100|LOCATION.Y=200|PINLENGTH=100",
            "|RECORD=27|LOCATIONCOUNT=2|X1=200|Y1=200|X2=400|Y2=200",
            "|RECORD=25|TEXT=FLOAT|LOCATION.X=100|LOCATION.Y=100",
            "|RECORD=17|TEXT=VCC|LOCATION.X=300|LOCATION.Y=100"])
            .write(to: folder.appending(path: "S.SchDoc"))
        let document = try ProjectDocument.newProject().addingDocument(path: "S.SchDoc")
        try document.originalData.write(to: file)
        let rules = [("Type32", "Duplicate Part Designators", 2, CompiledProject.Violation.Severity.error),
                     ("Type57", "Floating net labels", 1, .warning), ("Type58", "Floating power objects", 1, .warning),
                     ("Type59", "Nets with only one pin", 1, .warning)]
        let original = try await ProjectSession.open(file, store: DocumentStore())
        let defaults = try await original.compiled().violations
        for (key, kind, count, severity) in rules {
            #expect(defaults.count { $0.kind == kind } == count)
            #expect(defaults.filter { $0.kind == kind }.allSatisfy { $0.severity == severity })
        }
        await original.close()
        let editor = ProjectParameterEditingSession.openProject(at: file, document: document)
        for level in [0, 3] {
            var options = await editor.current.document.ercOptions
            for (key, _, _, _) in rules { options.levels[key] = level }
            _ = try await editor.apply([.erc(options)], base: await editor.current.token)
            _ = try await editor.undo(); _ = try await editor.redo(); try await editor.save()
            let saved = try ProjectDocument(contentsOf: file).ercOptions
            #expect(rules.allSatisfy { saved.levels[$0.0] == level } && saved.matrix == options.matrix)
            let project = try await ProjectSession.open(file, store: DocumentStore())
            let findings = try await project.compiled().violations
            for (_, kind, count, _) in rules {
                let named = findings.filter { $0.kind == kind }
                #expect(named.count == (level == 0 ? 0 : count), "\(kind), level \(level)")
                #expect(named.allSatisfy { $0.severity == .fatal })
            }
            await project.close()
        }
    }
    @Test func nativeHarnessTypeLevelDisablesAndEscalatesAfterSaveReopen() async throws {
        let folder = Corpus.package.appending(path: ".build/i8-erc/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb")
        try schematicFixture(["|RECORD=31", "|RECORD=218|LOCATIONCOUNT=2|X1=100|Y1=100|X2=300|Y2=100",
            "|RECORD=18|LOCATION.X=100|LOCATION.Y=100|WIDTH=0|NAME=BUS|HARNESSTYPE=SPI",
            "|RECORD=18|LOCATION.X=300|LOCATION.Y=100|WIDTH=0|NAME=BUS|HARNESSTYPE=I2C"])
            .write(to: folder.appending(path: "S.SchDoc"))
        let document = try ProjectDocument.newProject().addingDocument(path: "S.SchDoc")
        try document.originalData.write(to: file)
        let editor = ProjectParameterEditingSession.openProject(at: file, document: document)
        for level in [1, 0, 3] {
            var options = await editor.current.document.ercOptions; options.levels["Type90"] = level
            _ = try await editor.apply([.erc(options)], base: await editor.current.token)
            _ = try await editor.undo(); _ = try await editor.redo(); try await editor.save()
            let project = try await ProjectSession.open(file, store: DocumentStore())
            let findings = try await project.compiled().violations.filter { $0.kind == "Multiple Harness Types on Harness" }
            #expect(findings.isEmpty == (level == 0))
            #expect(findings.allSatisfy { $0.severity == (level == 3 ? .fatal : .warning) })
            #expect(try ProjectDocument(contentsOf: file).ercOptions.level(for: "Multiple Harness Types on Harness") == level)
            await project.close()
        }
    }

    @Test func nativeDM3370HarnessTypesInheritWithoutFalseMismatches() async throws {
        let file = Corpus.root.appending(path: "oak-dm3370-rae/design/PCB/DM3370.PrjPcb")
        guard FileManager.default.isReadableFile(atPath: file.path) else { try Test.cancel("DM3370 corpus unavailable") }
        let project = try await ProjectSession.open(file, store: DocumentStore())
        let compiled = try await project.compiled()
        #expect(compiled.instances.contains { $0.sheet == "TopLevel.SchDoc" })
        let top = try #require(project.sheets.first { $0.lastPathComponent == "TopLevel.SchDoc" })
        let sheet = try SchematicDocument(contentsOf: top).schematic
        let inherited = Set(sheet.nodes.ids.filter { id in
            sheet.nodes[id]?.record == .sheetEntry && (sheet.nodes[id]?.properties["HARNESSTYPE"] ?? "").isEmpty
        }.map(\.slot))
        #expect(sheet.nodes.ids.contains { inherited.contains($0.slot) && sheet.nodes[$0]?.properties["NAME"] == "BMS" })
        #expect(compiled.violations.allSatisfy { $0.kind != "Multiple Harness Types on Harness" || compiled.instances[$0.instance].sheet != "TopLevel.SchDoc" || !inherited.contains($0.id.slot) })
        await project.close()
    }
    @Test func membershipRefreshRetainsSharedEditorAndRejectsObsoleteSnapshot() async throws {
        let folder = Corpus.package.appending(path: ".build/i6-membership/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb"), a = folder.appending(path: "A.SchLib"), b = folder.appending(path: "B.PcbLib")
        let original = try await ProjectFile.create(at: file), store = DocumentStore()
        let editor = await store.projectParameterEditor(at: file, document: original)
        try await LibraryFile.create(at: a); try await LibraryFile.create(at: b)
        let snapshot = await editor.current
        let first = try await ProjectFile.add(a, to: file, document: original)
        #expect(!(await editor.isCurrentProjectVersion(snapshot.token)))
        #expect(await store.projectParameterEditor(at: file, document: first) === editor)
        let second = try await ProjectFile.add(b, to: file, document: first)
        #expect(await store.projectParameterEditor(at: file, document: second) === editor)
        #expect(await store.projectParameterEditor(at: file, document: original) === editor)
        #expect(await editor.current.document.originalData == second.originalData)
        #expect(!(await editor.isCurrentProjectVersion(snapshot.token)))
        _ = try await editor.apply([.set(name: "After", value: "membership")], base: await editor.current.token)
        try await editor.save()
        #expect(try ProjectDocument(contentsOf: file).resolveDocuments(relativeTo: folder).count == 2)
    }
    /// Altium 26.1.1 on goomba with its saved levels (`o`): one net with multiple names (labels BOOT_ENTRY and
    /// ISP0 on one net) and one floating power object (a GND port at 19750,16100 mil touching no wire or pin), both Warning.
    @Test func goombaERCCountsMatchAltium() async throws {
        let file = Corpus.root.appending(path: "goomba-sb0041b/design/SB0040B.PrjPCB")
        guard FileManager.default.fileExists(atPath: file.path) else { try Test.cancel("goomba missing under SWIFTIUM_CORPUS: \(file.path)") }
        let project = try await ProjectSession.open(file, store: DocumentStore())
        let violations = try await project.compiled().violations
        await project.close()
        for (kind, count) in [("Nets with multiple names", 1), ("Floating power objects", 1), ("Object not completely within sheet boundaries", 2),
                            ("Unconnected objects in net", 0), ("Nets containing multiple similar objects", 0)] {
            let found = violations.filter { $0.kind == kind }
            #expect(found.count == count, "\(kind)")
            #expect(found.allSatisfy { $0.severity == .warning }, "\(kind)")
        }
        #expect(violations.contains { $0.message == "Nets with multiple names: BOOT_ENTRY, ISP0" })
    }
    /// DF-1380 smoke: goomba and Urukul compile; the counts of the three driving-source and model checks go to the test log only.
    @Test(arguments: ["goomba-sb0041b/design/SB0040B.PrjPCB", "urukul/design/PCB/Urukul.PrjPCB"])
    func drivingSourceAndModelCountsCompile(path: String) async throws {
        let file = Corpus.root.appending(path: path)
        guard FileManager.default.fileExists(atPath: file.path) else { try Test.cancel("\(path) missing under SWIFTIUM_CORPUS") }
        let project = try await ProjectSession.open(file, store: DocumentStore())
        let violations = try await project.compiled().violations
        await project.close()
        for kind in ["Nets containing floating input pins", "Nets with no driving source", "Missing Component Models"] {
            print("DF-1380 \(file.lastPathComponent) \(kind): \(violations.count { $0.kind == kind })")
        }
    }
    /// Urukul's PNO_PTB markers silence every Output Pin vs Bidirectional Port finding (Altium reports none).
    @Test func urukulPinOutputBidirectionalPortFindingsAreMarked() async throws {
        let file = Corpus.root.appending(path: "urukul/design/PCB/Urukul.PrjPCB")
        guard FileManager.default.fileExists(atPath: file.path) else { try Test.cancel("Urukul missing under SWIFTIUM_CORPUS: \(file.path)") }
        let project = try await ProjectSession.open(file, store: DocumentStore())
        let violations = try await project.compiled().violations
        await project.close()
        #expect(violations.count { $0.message.contains("Output Pin") && $0.message.contains("Bidirectional Port") } == 0)
    }
    /// `e` (every level one step up): Altium lists "Unconnected objects in net" x4 at Warning, its name for a matrix finding
    /// against the Unconnected column (Passive-Unconnected is N in goomba's saved matrix, W in `e`): the four bare passive pins J1-M,
    /// U2-3, J3-6 and U6-20. J3-6 and U6-20 carry suppress-all No ERC markers, which Swiftium honours, so it reports 2. Assumed: the
    /// script's DM_Violations lists findings No ERC hides (Urukul agrees: its 31 are all under markers).
    @Test func goombaUnconnectedObjectsInNetMatchAltium() throws {
        let found = try goombaRaised().filter { $0.kind == "Unconnected objects in net" }
        #expect(found.map(\.message).sorted() == ["Unconnected pin J1-M", "Unconnected pin U2-3"])
        #expect(found.allSatisfy { $0.severity == .warning })
    }
    /// `e`: Altium lists "Nets containing multiple similar objects" x36 at Warning, one per diagonal (same-type) matrix
    /// pairing in a net; goomba's saved matrix leaves those cells N. Every goomba pin is passive, so Swiftium's 36 are its
    /// 36 nets with two or more passive pins (one per net and one per net and type agree here).
    @Test func goombaMultipleSimilarObjectsMatchAltium() throws {
        let found = try goombaRaised().filter { $0.kind == "Nets containing multiple similar objects" }
        #expect(found.count == 36)
        #expect(found.contains { $0.message == "Net +VIN contains multiple Passive Pins (D1-1, J1-4, J1-5)" })
        #expect(found.allSatisfy { $0.severity == .warning })
    }
    /// Goomba's sheet compiled with `e`'s connection matrix (every cell one step up).
    private func goombaRaised() throws -> [CompiledProject.Violation] {
        let file = Corpus.root.appending(path: "goomba-sb0041b/design/TOP_LEVEL.SCHDOC")
        guard FileManager.default.fileExists(atPath: file.path) else { try Test.cancel("goomba missing under SWIFTIUM_CORPUS: \(file.path)") }
        var options = CompiledProject.Options()
        options.ercConnectionMatrix = ["WWWWWWWWWWWEWWWEE", "WWEWWWWEEEWEWEWEW", "WEFFWFFFFWFEWFFEW", "WWFWWWEFFWWEWFWEW", "WWWWWWWWWWWWWWWWW", "WWFWWWWFFWWEWFWEW",
                                       "WWFEWWEFFWWEWFWEW", "WEFFWFFWFFFWWFFWW", "WEFFWFFFFWFEWFFEE", "WEWWWWWFWWFEWWFEW", "WWFWWWWFFFWEWFWEW", "EEEEWEEWEEEWEEEWW",
                                       "WWWWWWWWWWWEWWWEE", "WEFFWFFFFWFEWFFEE", "WWFWWWWFFFWEWFWEE", "EEEEWEEWEEEWEEEWE", "EWWWWWWWEWWWEEEEW"]
        let sheet = SheetConnectivity(try SchematicDocument(contentsOf: file).schematic)
        return CompiledProject(sheets: [("TOP_LEVEL.SCHDOC", sheet)], options: options).violations
    }
}
