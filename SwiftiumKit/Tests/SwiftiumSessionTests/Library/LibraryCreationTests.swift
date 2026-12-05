import AltiumContainer
import AltiumFormats
import Foundation
import SwiftiumModel
import Testing
@testable import SwiftiumSession

@Suite struct LibraryCreationTests {
    @Test func refusesUnsupportedExtensionsAndExistingSymlinks() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let invalid = folder.appendingPathComponent("New.SchDoc")
        await #expect(throws: (any Error).self) { try await LibraryFile.create(at: invalid) }
        #expect(!FileManager.default.fileExists(atPath: invalid.path))
        let target = folder.appendingPathComponent("Missing.PcbLib"), link = folder.appendingPathComponent("Alias.PcbLib")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        await #expect(throws: (any Error).self) { try await LibraryFile.create(at: link) }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path)
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    @Test func refusesWindowsIncompatibleNamesBeforeWriting() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appendingPathComponent("Design.PrjPcb")
        _ = try await ProjectFile.create(at: project)
        let original = try Data(contentsOf: project)
        let reserved = ["con", "PrN", "AUX", "nul"]
            + ["COM", "LPT"].flatMap { prefix in (1...9).map { prefix + String($0) } + ["¹", "²", "³"].map { prefix + $0 } }
        let invalid = reserved.flatMap { [$0 + ".SchLib", $0 + ".extra.PcbLib", $0 + " .SchLib"] }
            + ["bad<.SchLib", "bad>.SchLib", "bad:.SchLib", "bad\".SchLib", "bad\\.SchLib",
               "bad|.SchLib", "bad?.SchLib", "bad*.SchLib", "bad.PcbLib ", "bad.SchLib."]
            + (Array(0...31) + [127, 128, 159]).map { "bad" + String(UnicodeScalar($0)!) + ".SchLib" }
        for name in invalid {
            await #expect(throws: (any Error).self) { try await LibraryFile.create(at: folder.appendingPathComponent(name)) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Design.PrjPcb"])
            #expect(try Data(contentsOf: project) == original)
        }
        let existing = folder.appendingPathComponent("NUL.SchLib")
        try Data("untouched".utf8).write(to: existing)
        await #expect(throws: (any Error).self) { try await LibraryFile.create(at: existing) }
        #expect(try Data(contentsOf: existing) == Data("untouched".utf8))
    }

    @Test func concurrentCreationPublishesExactlyOneCompleteLibrary() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("Shared.PcbLib")
        let successes = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    do { try await LibraryFile.create(at: url); return true }
                    catch { return false }
                }
            }
            var count = 0
            for await succeeded in group where succeeded { count += 1 }
            return count
        }
        #expect(successes == 1)
        let archive = try await EditableLibraryArchive(data: Data(contentsOf: url), kind: .pcb)
        #expect(archive.original.order.count == 1)
        #expect(archive.original.items[archive.original.order[0]]?.issue == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["Shared.PcbLib"])
    }

    @Test(arguments: ["SchLib", "PcbLib"])
    func newLibrariesSaveReopenAndKeepEditing(_ ext: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("New." + ext)
        try await LibraryFile.create(at: url)
        let firstBytes = try Data(contentsOf: url)
        await #expect(throws: (any Error).self) { try await LibraryFile.create(at: url) }
        #expect(try Data(contentsOf: url) == firstBytes)
        let kind: EditableLibrary.Kind = ext == "SchLib" ? .schematic : .pcb
        let initial = try await EditableLibraryArchive(data: firstBytes, kind: kind)
        #expect(initial.original.order.count == 1)
        #expect(initial.original.items[initial.original.order[0]]?.name == (kind == .schematic ? "COMPONENT_1" : "PCBComponent_1"))
        let store = DocumentStore(), owner = DocumentStore.Owner.make()
        let editor = try await store.library(at: url, for: owner)
        let draft = try await editor.newItemDraft(named: "Second item with a name longer than thirty one units")
        _ = try await editor.apply([.add(draft)], base: await editor.current.token)
        let current = await editor.current, item = current.document.order[1]
        let primitive: LibraryPrimitive
        if kind == .schematic {
            primitive = .node(SchematicNode(recordKind: 2, content: .pin(length: 1_000_000, conglomerate: 0x18, name: "IN", designator: "1")))
        } else {
            let shape = PadShape(shape: 1, sizeX: 600_000, sizeY: 600_000)
            primitive = .pad(Pad(header: .init(layer: PcbLayer(0x01000001)), designator: "1", x: 0, y: 0, top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 0, mask: PCBMaskSettings()))
        }
        _ = try await editor.apply([.insertObject(current.document.order[0], primitive), .insertObject(item, primitive)], base: current.token)
        try await editor.save()
        await store.releaseLibraryOwner(owner)
        let reopened = try await EditableLibraryArchive(data: Data(contentsOf: url), kind: kind)
        #expect(reopened.original.order.count == 2)
        let first = try #require(reopened.original.items[reopened.original.order[0]])
        #expect(first.issue == nil)
        #expect(first.problems.isEmpty)
        #expect(kind == .schematic ? first.schematic?.nodes.count == 5 : first.board?.pads.count == 1)
        let second = try #require(reopened.original.items[reopened.original.order[1]])
        #expect(second.issue == nil)
        #expect(second.problems.isEmpty)
        #expect(kind == .schematic ? second.schematic?.nodes.count == 3 : second.board?.pads.count == 1)
        #expect(reopened.container.stream("SectionKeys") != nil)
        #expect(try reopened.preservingData(reopened.original) == Data(contentsOf: url))
    }
}

@Test func newLibraryFootprintModelsRefuseInvalidOwnershipAndUnknownSchema() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "Links.SchLib")
    try await LibraryFile.create(at: url)
    let bytes = try Data(contentsOf: url), store = DocumentStore(), owner = DocumentStore.Owner.make()
    let editor = try await store.library(at: url, for: owner)
    let current = await editor.current, item = current.document.order[0]
    let sheet = current.document.items[item]!.schematic!
    let list = try #require(sheet.drawingOrder.first { sheet.nodes[$0]?.record == .implementationList })
    var model = SchematicNode(recordKind: 45, content: .container, properties: ["MODELTYPE":"PCBLIB", "MODELNAME":"F", "DATAFILECOUNT":"1", "MODELDATAFILEKIND0":"PCBLib", "MODELDATAFILEENTITY0":"F"])
    // With no explicit owner, insertObject attaches to the component rather than its implementation list.
    await #expect(throws: CommandError.self) { try await editor.apply([.insertObject(item, .node(model))], base: current.token) }
    model.parent = list; model.properties["MODELTYPE"] = "UNKNOWN"
    let unknown = model
    await #expect(throws: CommandError.self) { try await editor.apply([.insertObject(item, .node(unknown))], base: current.token) }
    model.properties["MODELTYPE"] = "PCBLIB"; model.properties["UNSUPPORTED_FIELD"] = "refuse"
    let unsupported = model
    await #expect(throws: CommandError.self) { try await editor.apply([.insertObject(item, .node(unsupported))], base: current.token) }
    #expect(await !editor.state().dirty)
    #expect(try Data(contentsOf: url) == bytes)
    await store.releaseLibraryOwner(owner)
}
