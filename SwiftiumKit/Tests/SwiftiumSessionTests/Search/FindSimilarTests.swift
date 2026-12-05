import AltiumFormats
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumSession

@Suite struct FindSimilarTests {
    @Test func selectedLibrarySchemaMatchesAllInDrawingOrder() async throws {
        let archive = try await EditableLibraryArchive.newLibrary(kind: .schematic)
        var library = archive.original
        let item = library.order[0]
        for index in 0..<200 {
            var pin = SchematicNode.altiumDefault(.pin); pin.location.x = Int64(index) * 100_000
            library = try LibraryEdit.insertObject(item, .node(pin)).apply(to: library)
        }
        let ids = try #require(library.items[item]?.schematic?.drawingOrder.dropFirst().map(LibraryObjectID.node))
        let selected: Set<LibraryObjectID> = [ids[150], ids[4]]
        let start = ContinuousClock.now
        let all = FindSimilar.objects(in: library, path: "L.SchLib", item: item)
        let allTime = start.duration(to: .now), next = ContinuousClock.now
        let subset = FindSimilar.objects(in: library, path: "L.SchLib", item: item, selected: selected)
        let selectedTime = next.duration(to: .now), expected = all.filter { selected.contains($0.match.id) }
        #expect(subset.map(\.match) == expected.map(\.match) && subset.map(\.rules) == expected.map(\.rules))
        #expect(subset.map(\.match.id) == [ids[4], ids[150]])
        #expect(FindSimilar.objects(in: library, path: "L.SchLib", selected: []).isEmpty)
        print("Find Similar library schema (200 pins, Debug): all \(allTime), selected2 \(selectedTime)")
    }
    private func sheet() throws -> Schematic {
        try SchematicDocument(data: schematicFixture([
            "|RECORD=31",
            "|RECORD=1|LIBREFERENCE=R|PARTCOUNT=2|CURRENTPARTID=1", "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=10k",
            "|RECORD=1|LIBREFERENCE=R|PARTCOUNT=2|CURRENTPARTID=1|LOCATION.X=100", "|RECORD=41|OWNERINDEX=3|NAME=Comment|TEXT=10k",
            "|RECORD=1|LIBREFERENCE=C|PARTCOUNT=2|CURRENTPARTID=1|LOCATION.X=200", "|RECORD=41|OWNERINDEX=5|NAME=Comment|TEXT=1n",
            "|RECORD=25|TEXT=A", "|RECORD=25|TEXT=B",
            "|RECORD=27|LINEWIDTH=0|LOCATIONCOUNT=2|X1=0|Y1=100|X2=100|Y2=100",
            "|RECORD=27|LINEWIDTH=1|LOCATIONCOUNT=2|X1=0|Y1=200|X2=100|Y2=200",
            "|RECORD=27|LINEWIDTH=3|LOCATIONCOUNT=2|X1=0|Y1=300|X2=100|Y2=300"
        ])).schematic
    }
    @Test func selectedSchemaPreparationAvoidsUnrelatedComponents() throws {
        var records = ["|RECORD=31"]
        for index in 0..<200 {
            let owner = records.count
            records += ["|RECORD=1|LIBREFERENCE=R|PARTCOUNT=2|CURRENTPARTID=1|LOCATION.X=\(index)", "|RECORD=41|OWNERINDEX=\(owner)|NAME=Value|TEXT=10k"]
        }
        let sheet = try SchematicDocument(data: schematicFixture(records)).schematic
        let selected = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .component })
        let start = ContinuousClock.now
        let all = FindSimilar.objects(in: sheet, path: "A.SchDoc")
        let allTime = start.duration(to: .now)
        let next = ContinuousClock.now
        let one = FindSimilar.objects(in: sheet, path: "A.SchDoc", selected: [selected])
        let oneTime = next.duration(to: .now)
        #expect(one.count == 1)
        #expect(all.filter { $0.match.kind == "Part" }.count == 200)
        #expect(one.first?.rules == all.first { $0.match.id == .node(selected) }?.rules)
        print("Probe schema preparation (200 components, Debug): all \(allTime), selected \(oneTime)")
    }

    @Test func liveProbeIncludesNonElectricalGeometryAndKeepsDocumentIdentity() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bytes = schematicFixture(["|RECORD=31", "|RECORD=13|LOCATION.X=0|LOCATION.Y=0|CORNER.X=100|CORNER.Y=100"])
        for name in ["A.SchDoc", "B.SchDoc"] { try bytes.write(to: folder.appending(path: name)) }
        let file = folder.appending(path: "P.PrjPcb")
        try Data("[Design]\n[Document1]\nDocumentPath=A.SchDoc\n[Document2]\nDocumentPath=B.SchDoc\n".utf8).write(to: file)
        let project = try await ProjectSession.open(file, store: DocumentStore())
        let rules: [FindSimilar.Rule] = [.init("Kind", mode: .same, value: "Line")]
        let result = try await project.similarProbe(rules)
        #expect(result.matches.count == 2 && result.probe.tiles.count == 2)
        #expect(Set(result.matches.map(\.id)).count == 2)
        #expect(result.probe.tiles.allSatisfy { !$0.bounds.isEmpty && !$0.schematicObjects.isEmpty })
        let first = try await project.similarProbe(rules, paths: [folder.appending(path: "A.SchDoc").path])
        #expect(first.matches.count == 1 && first.probe.tiles.count == 1 && first.probe.tiles.first?.sheet == "A.SchDoc")
        #expect(first.snapshot == result.snapshot)
        let empty = try await project.similarProbe([.init("Kind", mode: .same, value: "Absent")])
        #expect(empty.matches.isEmpty && empty.probe.tiles.isEmpty)
        let task = Task { try await project.similarProbe(rules) }; task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        await project.close()
    }

    @Test func probeScenesUseDocumentAndInstanceBeforeSameBasename() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (directory, x) in [("A", 100), ("B", 400)] {
            let path = folder.appending(path: directory)
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            try schematicFixture(["|RECORD=31", "|RECORD=13|LOCATION.X=\(x)|LOCATION.Y=0|CORNER.X=\(x + 100)|CORNER.Y=100"])
                .write(to: path.appending(path: "Same.SchDoc"))
        }
        let file = folder.appending(path: "P.PrjPcb")
        try Data("[Design]\n[Document1]\nDocumentPath=A/Same.SchDoc\n[Document2]\nDocumentPath=B/Same.SchDoc\n".utf8).write(to: file)
        let project = try await ProjectSession.open(file, store: DocumentStore())
        let result = try await project.similarProbe([.init("Kind", mode: .same, value: "Line")])
        try #require(result.probe.tiles.count == 2)
        var rendered = Set<DocumentID>()
        for tile in result.probe.tiles {
            let scene = try await project.scene(for: tile, variant: nil)
            let expected = try #require(tile.schematicObjects.first?.document)
            let documents = Set(scene.scene.objects.compactMap { $0.identity.schematic?.document })
            #expect(documents == [expected]); rendered.formUnion(documents)
        }
        #expect(rendered.count == 2)
        let legacy = try JSONDecoder().decode(NetProbe.Tile.self, from: JSONEncoder().encode(result.probe.tiles[1]))
        #expect(legacy.schematicObjects.isEmpty)
        let legacyScene = try await project.scene(for: legacy, variant: nil)
        let expected = try #require(result.probe.tiles[1].schematicObjects.first?.document)
        #expect(Set(legacyScene.scene.objects.compactMap { $0.identity.schematic?.document }) == [expected])
        var mismatch = result.probe.tiles[1]
        mismatch.schematicObjects = result.probe.tiles[0].schematicObjects
        let wrongDocument = mismatch
        await #expect(throws: (any Error).self) { try await project.scene(for: wrongDocument, variant: nil) }
        mismatch = result.probe.tiles[1]; mismatch.instance = 999
        let wrongInstance = mismatch
        await #expect(throws: ProbeSearch.Error.staleSnapshot) { try await project.scene(for: wrongInstance, variant: nil) }
        mismatch = result.probe.tiles[1]; mismatch.instance = nil; mismatch.copy = "not-a-channel"
        let wrongCopy = mismatch
        await #expect(throws: ProbeSearch.Error.staleSnapshot) { try await project.scene(for: wrongCopy, variant: nil) }
        await project.close()
    }

    @Test func componentPresetMatchesExistingMultiUnitVariantProbeAndKeepsPropertyFilters() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=U1AAAAAA|LIBREFERENCE=Dual|PARTCOUNT=3|CURRENTPARTID=1",
            "|RECORD=34|OWNERINDEX=1|TEXT=U1", "|RECORD=13|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|CORNER.X=100|CORNER.Y=100",
            "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=10k", "|RECORD=1|UNIQUEID=R2AAAAAA|LIBREFERENCE=R|PARTCOUNT=2|CURRENTPARTID=1",
            "|RECORD=34|OWNERINDEX=5|TEXT=R2", "|RECORD=13|OWNERINDEX=5|LOCATION.X=200|LOCATION.Y=0|CORNER.X=300|CORNER.Y=100",
            "|RECORD=41|OWNERINDEX=5|NAME=Comment|TEXT=22k"]).write(to: folder.appending(path: "A.SchDoc"))
        try schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=U1BBBBBB|LIBREFERENCE=Dual|PARTCOUNT=3|CURRENTPARTID=2",
            "|RECORD=34|OWNERINDEX=1|TEXT=U1", "|RECORD=13|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|CORNER.X=100|CORNER.Y=100",
            "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=10k"]).write(to: folder.appending(path: "B.SchDoc"))
        let file = folder.appending(path: "P.PrjPcb")
        let document = try ProjectDocument.newProject().addingDocument(path: "A.SchDoc").addingDocument(path: "B.SchDoc").creatingVariant("Lite")
        try document.originalData.write(to: file)
        let editor = ProjectParameterEditingSession.openProject(at: file, document: document)
        _ = try await editor.editVariant(.unfit("Lite", designator: "U1", path: "\\U1AAAAAA"), base: await editor.current.token)
        try await editor.save()
        let project = try await ProjectSession.open(file, store: DocumentStore())
        let rules: [FindSimilar.Rule] = [.init("Kind", mode: .same, value: "Part")]
        let same = try await project.similarProbe(rules, variant: "Lite", components: .init(references: ["U1"]))
        let expected = try #require(try await project.snapshot(variant: "Lite").compiled.probe(parts: ["U1"]))
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        #expect(try encoder.encode(same.probe) == encoder.encode(expected))
        #expect(same.matches.count == 2 && same.probe.sheets == 2)
        let different = try await project.similarProbe(rules, variant: "Lite", components: .init(references: ["U1"], mode: .different))
        #expect(different.probe.components == ["R2"])
        let filtered = rules + [.init("Comment", mode: .same, value: "22k")]
        let any = try await project.similarProbe(filtered, variant: "Lite", components: .init(references: ["U1"], mode: .any))
        #expect(any.matches.count == 1 && any.probe.tiles.first?.members == 1)
        let none = try await project.similarProbe(filtered, variant: "Lite", components: .init(references: ["U1"], mode: .same))
        #expect(none.matches.isEmpty && none.probe.tiles.isEmpty)
        await #expect(throws: CommandError.self) { try await project.similarProbe(rules, components: .init(references: ["U1"], mode: .range)) }
        await project.close()
    }

    @Test func effectiveVariantPropertiesMatchOnlyTheirPhysicalChannel() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try schematicFixture(["|RECORD=31", "|RECORD=15|UNIQUEID=REPEATSS", "|RECORD=32|OWNERINDEX=1|TEXT=Repeat(M,1,2)",
            "|RECORD=33|OWNERINDEX=1|TEXT=M.SchDoc"]).write(to: folder.appending(path: "Top.SchDoc"))
        let source = schematicFixture(["|RECORD=31", "|RECORD=1|UNIQUEID=PART0001|LIBREFERENCE=R|PARTCOUNT=2|CURRENTPARTID=1",
            "|RECORD=34|OWNERINDEX=1|TEXT=R1", "|RECORD=41|OWNERINDEX=1|NAME=Comment|TEXT=Base",
            "|RECORD=41|OWNERINDEX=1|NAME=Value|TEXT=BaseValue",
            "|RECORD=13|OWNERINDEX=1|LOCATION.X=0|LOCATION.Y=0|CORNER.X=100|CORNER.Y=100"])
        try source.write(to: folder.appending(path: "M.SchDoc"))
        let file = folder.appending(path: "P.PrjPcb")
        let base = try ProjectDocument(data: Data("[Design]\nHierarchyMode=2\nChannelDesignatorFormatString=$ChannelIndex$Component\n[Document1]\nDocumentPath=Top.SchDoc\n[Document2]\nDocumentPath=M.SchDoc\n".utf8)).creatingVariant("Lite")
        try base.originalData.write(to: file)
        let initial = try await ProjectSession.open(file, store: DocumentStore())
        let initialSnapshot = try await initial.snapshot()
        let path = try #require(initialSnapshot.compiled.components.first { $0.reference == "1R1" }?.uniqueIDPath)
        await initial.close()
        let editor = ProjectParameterEditingSession.openProject(at: file, document: base)
        _ = try await editor.editVariant(.parameters("Lite", designator: "1R1", values: [.init(name: "Comment", value: "Changed"), .init(name: "Value", value: "10k")], path: path), base: await editor.current.token)
        try await editor.save()
        let project = try await ProjectSession.open(file, store: DocumentStore())
        let snapshot = try await project.snapshot(variant: "Lite")
        let first = try #require(snapshot.compiled.components.first { $0.reference == "1R1" })
        let second = try #require(snapshot.compiled.components.first { $0.reference == "2R1" })
        #expect(first.id == second.id && first.comment == "Changed" && second.comment == "Base")
        let schemas = try await project.similarProbeObjects(for: snapshot)
        let selectedSchemas = try await project.similarProbeObjects(for: snapshot, components: ["1r1"])
        #expect(selectedSchemas.count == 1 && selectedSchemas.first?.match.instance == first.instance)
        let seed = try #require(schemas.first { $0.match.instance == first.instance && $0.match.kind == "Part" })
        #expect(selectedSchemas.first?.rules == seed.rules)
        #expect(seed.properties.first { $0.key == "Comment" }?.value == "Changed")
        #expect(seed.properties.first { $0.key == "Parameter: Value" }?.value == "10k")
        let kind = FindSimilar.Rule("Kind", mode: .same, value: "Part")
        for (key, value) in [("Comment", "Changed"), ("Parameter: Value", "10k")] {
            let result = try await project.similarProbe([kind, .init(key, mode: .same, value: value)], variant: "Lite", components: .init(references: ["1R1"], mode: .any))
            #expect(result.matches.count == 1 && result.matches.first?.instance == first.instance)
            #expect(result.probe.tiles.filter { $0.kind == .sheet }.map(\.instance) == [first.instance])
        }
        let baseMatches = try await project.similarProbe([kind, .init("Comment", mode: .same, value: "Base")], variant: "Lite")
        #expect(baseMatches.probe.tiles.filter { $0.kind == .sheet }.map(\.instance) == [second.instance])
        let excluded = try await project.similarProbe([kind, .init("Comment", mode: .same, value: "Changed")], variant: "Lite", components: .init(references: ["1R1"], mode: .different))
        #expect(excluded.matches.isEmpty && excluded.probe.tiles.isEmpty)
        #expect(try Data(contentsOf: folder.appending(path: "M.SchDoc")) == source)
        await project.close()
    }

    @Test func sameKindAndPartValueAnyNetLabelAndWireWidthRange() throws {
        let sheet = try sheet(), objects = FindSimilar.objects(in: sheet, path: "Sheet.SchDoc")
        let part = try #require(objects.first { $0.match.kind == "Part" })
        var rules = part.rules
        let value = try #require(rules.firstIndex { $0.key == "Comment" }); rules[value].mode = .same
        let matches = try FindSimilar.matches(objects, rules: rules)
        #expect(matches.map(\.id) == [LibraryObjectID.node(sheet.drawingOrder[1]), .node(sheet.drawingOrder[3])])
        rules[value].mode = .different
        #expect(try FindSimilar.matches(objects, rules: rules).map(\.id) == [.node(sheet.drawingOrder[5])])
        let label = try #require(objects.first { $0.match.kind == "Net Label" })
        #expect(label.rules.contains { $0.key == "Text" && $0.mode == .any })
        #expect(try FindSimilar.matches(objects, rules: label.rules).count == 2)
        let wires = try FindSimilar.matches(objects, rules: [.init("Kind", mode: .same, value: "Wire"), .init("Line width", mode: .range, minimum: 1, maximum: 2)])
        #expect(wires.map(\.id) == [.node(sheet.drawingOrder[10])])
        #expect(throws: CommandError.self) { try FindSimilar.matches(objects, rules: [.init("Line width", mode: .range, minimum: 3, maximum: 1)]) }
        #expect(throws: CommandError.self) { try FindSimilar.matches(objects, rules: [.init("X", mode: .range)]) }
        #expect(try FindSimilar.matches(objects, rules: [.init("Missing", mode: .different, value: "x")]).isEmpty)
    }
    @Test func exactNumbersAndLibraryScopeUsePropertyAssembly() async throws {
        let archive = try await EditableLibraryArchive(data: LibraryFixture.pcb(stackPads: true), kind: .pcb)
        var library = archive.original
        let item = library.order[0]
        var other = library.items[item]!; other.name = "Other"; other.storage = "Other"
        library.order.append(library.items.append(other))
        let objects = FindSimilar.objects(in: library, path: "Library.PcbLib", item: item)
        #expect(objects.contains { $0.match.kind == "Pad" && $0.properties.contains { $0.key == "Hole shape" } })
        let pads: [FindSimilar.Rule] = [.init("Kind", mode: .same, value: "Pad")]
        #expect(try FindSimilar.matches(objects, rules: pads).count == 2)
        let all = try FindSimilar.matches(FindSimilar.objects(in: library, path: "Library.PcbLib"), rules: pads)
        #expect(all.count == 4 && Set(all.compactMap(\.item)).count == 2)
        let track = try #require(objects.first { $0.match.kind == "Track" })
        let width = try #require(track.properties.first { $0.key == "Width" })
        let n = try #require(FindSimilar.number(width))
        #expect(try FindSimilar.matches(objects, rules: [.init("Kind", mode: .same, value: "Track"), .init("Width", mode: .range, minimum: n, maximum: n)]).contains(track.match))
    }
    @Test func schLibKindAnySearchesPrimitivesWithoutRootsOrModelMetadata() async throws {
        let archive = try await EditableLibraryArchive(data: LibraryFixture.schematic(), kind: .schematic)
        var library = archive.original
        let itemID = library.order[0]
        var item = library.items[itemID]!, sheet = item.schematic!
        let root = sheet.drawingOrder[0], primitives = Array(sheet.drawingOrder[1...4])
        for record: SchematicRecord in [.sheet, .template, .implementationList, .implementation, .mapDefinerList, .mapDefiner, .implementationParameters, .objectDefinition] {
            var node = SchematicNode(recordKind: record.rawValue, content: .container); node.parent = root
            let id = sheet.nodes.append(node); sheet.drawingOrder.append(id)
            if record == .implementationParameters {
                var parameter = SchematicNode(recordKind: SchematicRecord.parameter.rawValue, content: .text("Model metadata"))
                parameter.parent = id
                sheet.drawingOrder.append(sheet.nodes.append(parameter))
            }
        }
        item.schematic = sheet; try library.items.update(itemID, to: item)
        let objects = FindSimilar.objects(in: library, path: "L.SchLib")
        let seed = try #require(objects.first)
        var rules = seed.rules; rules[0].mode = .any
        let matches = try FindSimilar.matches(objects, rules: rules)
        let ids = matches.map(\.id)
        #expect(ids == primitives.map(LibraryObjectID.node))
        let rotated = try LibraryEdit.rotate(itemID, ids, quarterTurns: 1, pivot: .init()).apply(to: library)
        #expect(rotated.items[itemID]?.schematic?.nodes[root] == sheet.nodes[root])
        let deleted = try LibraryEdit.delete(itemID, Array(ids.reversed())).apply(to: library)
        #expect(deleted.items[itemID]?.schematic?.nodes[root] == sheet.nodes[root])
        #expect(primitives.allSatisfy { deleted.items[itemID]?.schematic?.nodes[$0] == nil })
    }
    @Test func fractionalRegionsSearchExactOutlineAndHolesAcrossLibrary() async throws {
        let bytes = LibraryFixture.pcb(fractionalRegions: true)
        let archive = try await EditableLibraryArchive(data: bytes, kind: .pcb)
        let library = archive.original
        let itemID = library.order[0], item = try #require(library.items[itemID]), board = try #require(item.board)
        let ids = Array(board.regions.ids)
        #expect(ids.count == 2)
        let first = try #require(ids.first), region = try #require(board.regions[first])
        #expect(board.contours[region.contours.lowerBound].first?.x == FractionalCoord(exactly: 0.25))
        #expect(LibraryInteraction.primitive(.region(first), in: item) == nil)
        let objects = FindSimilar.objects(in: library, path: "L.PcbLib", item: itemID)
        let seed = try #require(objects.first { $0.match.id == .region(first) })
        #expect(FindSimilar.objects(in: library, path: "L.PcbLib", item: itemID, selected: [.region(first)]).first?.rules == seed.rules)
        #expect(try FindSimilar.matches(objects, rules: seed.rules).map(\.id) == ids.map(LibraryObjectID.region))
        for key in ["Outline", "Holes"] {
            let field = try #require(seed.properties.first { $0.key == key })
            let other = try #require(objects.first { $0.match.id == .region(ids[1]) }?.properties.first { $0.key == key })
            #expect(!field.editable && field.value == other.value && field.comparison != other.comparison)
            let rules: [FindSimilar.Rule] = [.init("Kind", mode: .same, value: "Region"), .init(key, mode: .same, value: try #require(field.comparison))]
            #expect(try FindSimilar.matches(objects, rules: rules).map(\.id) == [.region(first)])
            var copy = item; copy.name = "Other"; copy.storage = "Other"
            var whole = library; whole.order.append(whole.items.append(copy))
            #expect(try FindSimilar.matches(FindSimilar.objects(in: whole, path: "L.PcbLib"), rules: rules).count == 2)
        }
        #expect(library.items[itemID]?.board?.contours[region.contours.lowerBound].first?.x == FractionalCoord(exactly: 0.25))
        #expect(try archive.preservingData(library) == bytes)
        let reopened = try await EditableLibraryArchive(data: bytes, kind: .pcb)
        #expect(FindSimilar.objects(in: reopened.original, path: "L.PcbLib").filter { $0.match.kind == "Region" }.count == 2)
    }
    @Test func projectScopeReadsSeveralSheetsAndUnsavedVersions() async throws {
        let folder = Corpus.package.appending(path: ".build/i3a-session/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "P.PrjPcb"), a = folder.appending(path: "A.SchDoc"), b = folder.appending(path: "B.SchDoc")
        let bytes = schematicFixture(["|RECORD=31", "|RECORD=25|TEXT=A"])
        try bytes.write(to: a); try bytes.write(to: b)
        var project = try await ProjectFile.create(at: file)
        project = try await ProjectFile.add(a, to: file, document: project)
        _ = try await ProjectFile.add(b, to: file, document: project)
        let session = try await ProjectSession.open(file, store: DocumentStore())
        let rules: [FindSimilar.Rule] = [.init("Kind", mode: .same, value: "Net Label"), .init("Text", mode: .same, value: "A")]
        #expect(try await session.findSimilar(rules).count == 2)
        #expect(try await session.findSimilar(rules, paths: []).isEmpty)
        await #expect(throws: CommandError.self) { try await session.findSimilar(rules, paths: [folder.appending(path: "Unknown.SchDoc").path]) }
        #expect(try await session.findSimilar(rules, paths: [DocumentStore.locator(a.path)]).map(\.path) == [a.path])
        let editor = try await session.sheetEditor(at: b.path), current = await editor.current
        let id = current.document.schematic.drawingOrder[1]
        var node = current.document.schematic.nodes[id]!; node.content = .text("B")
        _ = try await editor.apply([.replace(id, node)], base: current.token)
        #expect(try await session.findSimilar(rules).map(\.path) == [a.path])
        #expect(try Data(contentsOf: b) == bytes)
        await session.close()
        try FileManager.default.removeItem(at: b)
        let missing = try await ProjectSession.open(file, store: DocumentStore())
        await #expect(throws: CommandError.self) { try await missing.findSimilar(rules) }
        #expect(try await missing.findSimilar(rules, paths: [DocumentStore.locator(a.path)]).count == 1)
        await missing.close()
    }
    @Test(arguments: [false, true]) func wholePadDragKeepsAttachedTrackUnlessDetached(detached: Bool) async throws {
        var board = Board()
        let header = PrimitiveHeader(layer: .init(0x0100_0001))
        let pad = board.pads.append(.init(header: header, designator: "1", x: 0, y: 0, top: .init(shape: 1, sizeX: 200_000, sizeY: 200_000), middle: .init(shape: 1, sizeX: 200_000, sizeY: 200_000), bottom: .init(shape: 1, sizeX: 200_000, sizeY: 200_000), holeSize: 0, rotation: 0, plated: true, stackMode: 0))
        let track = board.tracks.append(.init(header: header, startX: 0, startY: 0, endX: 2_000_000, endY: 0, width: 100_000))
        var library = EditableLibrary(kind: .pcb)
        let item = library.items.append(.init(name: "Test", storage: "Test", board: board)); library.order = [item]
        let edits = try LibraryInteraction.drag(item, objects: [.pad(pad)], from: .init(), to: .init(y: 1_000_000), board: board, detached: detached)
        for edit in edits { library = try edit.apply(to: library) }
        let result = try #require(library.items[item]?.board)
        #expect(result.pads[pad]?.y == 1_000_000)
        if detached { #expect(result.tracks[track] == board.tracks[track]) }
        else { #expect(result.tracks.ids.contains { result.tracks[$0]?.startY == 1_000_000 || result.tracks[$0]?.endY == 1_000_000 }) }
    }
    @Test func unchangedUnknownStackShapesSurviveAnUnrelatedEdit() async throws {
        let archive = try await EditableLibraryArchive(data: LibraryFixture.pcb(stackPads: true), kind: .pcb)
        var library = archive.original
        let id = library.order[0]
        var item = library.items[id]!, board = item.board!
        let pad = board.pads.ids.first { _ in true }!, index = Int(board.pads[pad]!.stack!)
        board.padStacks[index].holeShape = 255; board.padStacks[index].innerShape[0] = 254
        board.padStacks[index].alternativeShape[0] = 253; board.padStacks[index].entries[0].shape = 252
        item.board = board; try library.items.update(id, to: item)
        var stack = board.padStacks[index]; stack.offsetX[0] += 10_000
        let edited = try LibraryEdit.replacePadStack(id, pad, stack).apply(to: library)
        let result = edited.items[id]!.board!, saved = result.padStacks[Int(result.pads[pad]!.stack!)]
        #expect(saved == stack && saved.holeShape == 255 && saved.entries[0].shape == 252)
    }
    @Test func invalidFlagsLeaveHistoryAndBytesUntouched() async throws {
        let folder = Corpus.package.appending(path: ".build/i3a-flags/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "L.PcbLib"), bytes = LibraryFixture.pcb(stackPads: true)
        try bytes.write(to: file)
        let store = DocumentStore(), owner = DocumentStore.Owner.make(), editor = try await store.library(at: file, for: owner)
        let current = await editor.current, item = current.document.items[current.document.order[0]]!, board = item.board!
        let pad = board.pads[board.pads.ids.first { _ in true }!]!
        var object = LibraryObject(.pad(pad), stack: board.padStacks[Int(pad.stack!)])
        #expect(throws: CommandError.self) { try LibraryProperties.set("Plated", "true", in: &object, LibraryProperties.context(.mil, board: board)) }
        #expect(await editor.current.token == current.token)
        #expect(await editor.state().undoCount == 0)
        try await editor.save(); #expect(try Data(contentsOf: file) == bytes)
        await store.releaseLibraryOwner(owner)
    }
}
