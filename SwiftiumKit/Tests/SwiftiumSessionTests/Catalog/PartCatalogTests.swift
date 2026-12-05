import Foundation
import AltiumFormats
import SwiftiumModel
import SwiftiumDerived
import SwiftiumSession
import SwiftiumTestSupport
import Testing

@Test(arguments: ["dblib", "sqlite"])
func placePartRealParalaXLibraryResolvesThroughPersistedSettings(kind: String) async throws {
    let corpus = Corpus.libraries
    guard FileManager.default.fileExists(atPath: corpus.path) else { try Test.cancel("libraries corpus missing") }
    let root = corpus.appending(path: "ParalaX", directoryHint: .isDirectory)
    let catalog = root.appending(path: "Swiftium/import-2026-10-17/catalog.sqlite")
    let source = kind == "dblib" ? root.appending(path: "SQL.DbLib") : catalog
    let symbol = root.appending(path: "Symbols/Passives/RESC.SchLib")
    let originals = try [source, catalog, symbol].map { try Data(contentsOf: $0) }
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let config = folder.appending(path: "libraries.json"), registry = try LibraryRegistry(url: config)
    let entry = try #require(try await registry.add([source]).first)
    if kind == "dblib" { try await registry.setLocation(entry.id, role: .catalog, url: catalog) }
    try await registry.setLocation(entry.id, role: .libraryRoot, url: root)
    try await registry.setEnabled(entry.id, enabled: false)
    try await registry.setEnabled(entry.id, enabled: true)
    let reopened = try LibraryRegistry(url: config)
    #expect(await reopened.libraries(enabledOnly: true).map(\.id) == [entry.id])
    let locations = try await reopened.resolveLocations(entry.id)
    #expect(locations.unavailable.isEmpty)
    #expect(locations.library.locations[.libraryRoot] == root.path)
    let store = DocumentStore(), owner = DocumentStore.Owner.make()
    let loaded = try await PartCatalog.load(try #require(locations.urls[.source]), catalog: locations.urls[.catalog],
                                            root: locations.urls[.libraryRoot], store: store, owner: owner)
    #expect(loaded.issues.isEmpty)
    // This common resistor value and its symbol path are present in the owner's snapshot.
    let results = try await PartCatalog.search("383K", in: [loaded.source])
    #expect(!results.isEmpty)
    let row = try #require(results.first { $0.description == "RES SMD 383K OHM 1% 1/4W 1206" })
    let choice = try await PartCatalog.prepare(row)
    #expect(choice.item.name == "RESC" && choice.database?.record.key.table == "PAS_RESC")
    let reference = try #require(choice.database?.references.first { $0.kind == .symbol })
    #expect(reference.path == "Symbols/Passives/RESC.SchLib" && reference.item == choice.item.name)
    let resolver = try CatalogReferenceResolver(root: try #require(locations.urls[.libraryRoot]))
    let resolved = try await resolver.resolve(reference)
    #expect(resolved.status == .found && resolved.candidates.count == 1)
    #expect(resolved.candidates.first?.source == symbol.resolvingSymlinksInPath())
    #expect(await store.releaseCatalog(owner))
    #expect(try [source, catalog, symbol].map { try Data(contentsOf: $0) } == originals)
}

@Test func placePartMissingCatalogHasNoAppSettingsHint() async throws {
    let store = DocumentStore(), owner = DocumentStore.Owner.make()
    do {
        _ = try await PartCatalog.load(URL(filePath: "Missing.DbLib"), store: store, owner: owner)
        Issue.record("Missing DbLib must be refused")
    } catch {
        let message = String(describing: error)
        #expect(error is DatabaseConnectionError)
        #expect(!message.contains("Settings"))
    }
}

@Test func placePartSourceLoadingKeepsRowsWhenGeometryAccessFails() async throws {
    let catalog = try CatalogFixture.make(), folder = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: folder) }
    let source = try CatalogFixture.makeDbLib(for: catalog)
    let original = try Data(contentsOf: source), catalogBytes = try Data(contentsOf: catalog)
    let store = DocumentStore(), owner = DocumentStore.Owner.make()
    for url in [source, catalog] {
        let loaded = try await PartCatalog.load(url, catalog: catalog, root: catalog, store: store, owner: owner)
        #expect(loaded.source.url == url && loaded.issues.count == 1)
        #expect(loaded.issues[0].contains("Library folder access needs relinking"))
        #expect(!loaded.issues[0].contains("Settings"))
        let rows = try await PartCatalog.search("CAF", in: [loaded.source])
        #expect(rows.count == 1 && rows[0].name == "DUP")
        // Browsing cannot bypass the geometry grant required for placement.
        await #expect(throws: (any Error).self) { try await PartCatalog.prepare(rows[0]) }
    }
    #expect(await store.releaseCatalog(owner))
    #expect(try Data(contentsOf: source) == original && Data(contentsOf: catalog) == catalogBytes)
}

@Test func placePartSearchKeepsLibraryIdentityAndWorkingEdits() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let first = folder.appending(path: "First.SchLib"), second = folder.appending(path: "Second.SchLib")
    try LibraryFixture.schematic(unknown: false).write(to: first)
    try LibraryFixture.schematic(unknown: false).write(to: second)
    let store = DocumentStore(), owner = DocumentStore.Owner.make()
    let a = try await store.library(at: first, for: owner), b = try await store.library(at: second, for: owner)
    let sources: [PartCatalogSource] = [.library(first, a), .library(second, b)]
    let results = try await PartCatalog.search("symbol", in: sources)
    #expect(results.count == 2 && Set(results.map(\.id)).count == 2)
    #expect(try await PartCatalog.search("SECOND", in: sources).map(\.library) == ["Second.SchLib"])
    let firstID = try #require(await a.current.document.order.first)
    var described = try #require(await a.current.document.items[firstID]); described.description = "Découpling capacitor"
    _ = try await a.apply([.replace(firstID, described)], base: await a.current.token)
    #expect(try await PartCatalog.search("decoupling", in: sources).map(\.library) == ["First.SchLib"])
    let chosen = try await PartCatalog.prepare(results[1])
    #expect(chosen.library == "Second.SchLib")
    let itemID = try #require(await b.current.document.order.first)
    _ = try await b.apply([.rename(itemID, "Renamed")], base: await b.current.token)
    await #expect(throws: (any Error).self) { try await PartCatalog.prepare(results[1]) }
    #expect(try await PartCatalog.search("renamed", in: sources).count == 1)
    _ = try await b.undo()
    _ = try await a.undo()
    await store.releaseLibraryOwner(owner)
}

@Test func placePartSearchBoundsCatalogPageAndKeepsExactDuplicateRow() async throws {
    let url = try CatalogFixture.make(extraRows: 225), folder = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: folder) }
    let symbol = folder.appending(path: "part.SchLib")
    try LibraryFixture.schematic(unknown: false).write(to: symbol)
    // Fixture's symbol reference names the generated library item.
    try CatalogFixture.execute(url, sql: "UPDATE Parts SET Symbol='Symbol' WHERE __swiftium_id IN (7,11)")
    let store = DocumentStore(), owner = DocumentStore.Owner.make()
    let session = try await store.catalog(at: url, for: owner), resolver = try CatalogReferenceResolver(root: folder)
    let sources: [PartCatalogSource] = [.database(url, session, resolver)]
    let page = try await PartCatalog.search("", in: sources)
    #expect(page.count == 200 && Set(page.map(\.id)).count == 200)
    #expect(try await PartCatalog.search("CAF", in: sources).count == 1)
    let duplicates = try await PartCatalog.search("DUP", in: sources)
    #expect(duplicates.count == 2 && duplicates[0].id != duplicates[1].id)
    await #expect(throws: (any Error).self) { try await PartCatalog.prepare(duplicates[1]) }
    let duplicate = try await session.inspect(.init(catalog: UUID(uuidString: CatalogFixture.catalogID)!, schema: "dbo", table: "Parts", row: 11))
    var cells = duplicate.record.cells; cells[0] = .text("UNIQUE")
    _ = try await session.apply([.edit(key: duplicate.record.key, prior: duplicate.record.cells, cells: cells)])
    let choice = try await PartCatalog.prepare(duplicates[1])
    #expect(choice.database?.record.key.row == 11)
    let before = try SchematicDocument.newSheet()
    let placed = try choice.edit(at: .init()).apply(to: before.schematic)
    let reopened = try SchematicDocument(data: before.preservingData(placed)).schematic
    #expect(SchematicObjects(reopened).components.first?.implementations.map(\.modelName) == ["FP", "ALT"])
    #expect(SchematicObjects(reopened).components.first?.parameters.first { $0.name == "Value" }?.value == "second")
    let component = try #require(SchematicObjects(placed).components.first)
    #expect(component.parameters.first { $0.name == "Value" }?.value == "second")
    #expect(component.implementations.filter { $0.modelType.uppercased() == "PCBLIB" }.map(\.modelName) == ["FP", "ALT"])
    #expect(component.libraryReference == "Symbol")
    #expect(PartCatalog.placedKeys(compiled: nil, sheet: SchematicObjects(placed)) == [PartProjectKey(table: "Parts", designItemID: "UNIQUE")])
    await #expect(throws: (any Error).self) { try await PartCatalog.prepare(try await PartCatalog.search("DUP", in: [.database(url, session, nil)])[0]) }
    _ = try await session.undo()
    #expect(await store.releaseCatalog(owner))
}

@Test func placePartIntegratedChoiceKeepsExactEmbeddedStream() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    func le(_ n: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) } }
    func name(_ s: String) -> [UInt8] { le(s.utf8.count + 1) + [UInt8(s.utf8.count)] + Array(s.utf8) }
    var xref = le(2)
    for index in 0..<2 { xref += name("Symbol") + name(":\\SchLib\\\(index).schlib") + le(1) + name("fixture") + name("original.SchLib") + le(0) }
    let file = root.appending(path: "Two.IntLib")
    let first = LibraryFixture.schematic(unknown: false)
    // The second embedded library keeps a distinct root property with the same symbol name.
    let archive = try await EditableLibraryArchive(data: first, kind: .schematic)
    var second = archive.original
    let id = try #require(second.order.first), nodeID = try #require(second.items[id]?.schematic?.drawingOrder.first)
    var item = try #require(second.items[id]), sheet = try #require(item.schematic), node = try #require(sheet.nodes[nodeID])
    node.properties["COMPONENTDESCRIPTION"] = "Second embedded symbol"
    try sheet.nodes.update(nodeID, to: node); item.schematic = sheet; try second.items.update(id, to: item)
    let secondBytes = try archive.preservingData(second)
    try Data(TestCFB([
        ("Version.Txt", [0, 2, 0, 0, 0]), ("LibCrossRef.Txt", [0] + xref), ("Parameters   .bin", [0]),
        ("SchLib/0.schlib", [0] + Array(first)), ("SchLib/1.schlib", [0] + Array(secondBytes)),
    ]).bytes).write(to: file)
    let resolver = try CatalogReferenceResolver(file: file)
    let results = try await PartCatalog.search("symbol", in: [.integrated(file, resolver)])
    #expect(results.count == 2 && results[0].id != results[1].id)
    let chosen = try await PartCatalog.prepare(results[1])
    let component = try #require(chosen.item.schematic?.drawingOrder.first.flatMap { chosen.item.schematic?.nodes[$0] })
    #expect(component.properties["COMPONENTDESCRIPTION"] == "Second embedded symbol")
}

@Test func placePartSelectedUnitBPreservesPinsAndCurrentPartAfterReopen() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "Units.SchLib")
    try LibraryFixture.schematic(unknown: false).write(to: url)
    let store = DocumentStore(), owner = DocumentStore.Owner.make()
    let session = try await store.library(at: url, for: owner)
    let result = try #require(try await PartCatalog.search("", in: [.library(url, session)]).first)
    let choice = try await PartCatalog.prepare(result, part: 2)
    #expect(choice.part == 2)
    let base = try SchematicDocument.newSheet()
    let placed = try choice.edit(at: .init()).apply(to: base.schematic)
    let reopened = try SchematicDocument(data: base.preservingData(placed)).schematic
    let component = try #require(SchematicObjects(reopened).components.first)
    #expect(component.currentPart == 2 && component.partCount == 2)
    #expect(reopened.nodes[component.id]?.properties["CURRENTPARTID"] == "2")
    let pins = reopened.drawingOrder.compactMap { id in reopened.nodes[id].flatMap { SchematicPin(id, $0) } }.filter { $0.part == -1 || $0.part == 2 }
    #expect(pins.map(\.designator) == ["2"] && pins.map(\.name) == ["B"])
    await #expect(throws: (any Error).self) { try await PartCatalog.prepare(result, part: 3) }
    await store.releaseLibraryOwner(owner)
}

@Test func placePartNativeUnitBMatchesLibraryMetadataAfterReopen() async throws {
    let url = Corpus.root.appending(path: "einsy-rambo/design/libraries/3Delight.SCHLIB")
    guard FileManager.default.fileExists(atPath: url.path) else { try Test.cancel("Native multipart SchLib corpus missing") }
    let bytes = try Data(contentsOf: url), native = try SchematicLibrary(data: bytes)
    let store = DocumentStore(), owner = DocumentStore.Owner.make()
    let session = try await store.library(at: url, for: owner)
    let results = try await PartCatalog.search("", in: [.library(url, session)])
    var checked = false
    for result in results {
        let symbol = try native.symbol(named: result.name, preservingRoot: true)
        guard let root = symbol.schematic.drawingOrder.first.flatMap({ symbol.schematic.nodes[$0] }),
              (Int(root.properties["PARTCOUNT"] ?? "") ?? 2) > 2 else { continue }
        let choice = try await PartCatalog.prepare(result, part: 2)
        let base = try SchematicDocument.newSheet()
        let placed = try choice.edit(at: .init()).apply(to: base.schematic)
        let reopened = try SchematicDocument(data: base.preservingData(placed)).schematic
        let component = try #require(SchematicObjects(reopened).components.first)
        #expect(component.currentPart == 2)
        #expect(reopened.nodes[component.id]?.properties["CURRENTPARTID"] == "2")
        #expect(reopened.nodes[component.id]?.properties["PARTCOUNT"] == root.properties["PARTCOUNT"])
        func pins(_ sheet: Schematic) -> [String] {
            sheet.drawingOrder.compactMap { id in sheet.nodes[id].flatMap { SchematicPin(id, $0) } }
                .filter { $0.part == -1 || $0.part == 2 }.map { "\($0.designator):\($0.name):\($0.part)" }.sorted()
        }
        #expect(!pins(symbol.schematic).isEmpty && pins(reopened) == pins(symbol.schematic))
        checked = true; break
    }
    #expect(checked)
    #expect(try Data(contentsOf: url) == bytes)
    await store.releaseLibraryOwner(owner)
}

@Test func preparedPartPlacementMatchesFreshAcrossOrientations() async throws {
    let archive = try await EditableLibraryArchive(data: LibraryFixture.schematic(unknown: false), kind: .schematic)
    let item = try #require(archive.original.items[archive.original.order[0]])
    let choice = PlacingPart(item: item, library: "Fixture.SchLib")
    for turns in 0..<4 { for mirrored in [false, true] {
        let prepared = try choice.prepared(quarterTurns: turns, mirrored: mirrored)
        for point in [SchematicPoint(), .init(x: 1_234_567, y: -765_432)] {
            guard case let .insert(cached, fonts) = try prepared.translatedPlacement(to: point),
                  case let .insert(fresh, freshFonts) = try choice.edit(at: point, quarterTurns: turns, mirrored: mirrored) else { Issue.record("Missing fragment"); return }
            #expect(fonts == freshFonts)
            let base = try SchematicDocument.newSheet()
            func placedBytes(_ fragment: Schematic, _ fonts: [SchematicFont]) throws -> Data {
                var input = base.schematic; input.nodes = input.nodes.forked()
                var placed = try SchematicEdit.insert(fragment, fonts: fonts).apply(to: input)
                // Placement intentionally allocates fresh identities; normalize only those for a byte-for-byte geometry oracle.
                for (index, id) in placed.drawingOrder.enumerated() {
                    var node = placed.nodes[id]!
                    node.properties["UNIQUEID"] = "AA" + String(repeating: "A", count: 5) + String(UnicodeScalar(65 + index)!)
                    try placed.nodes.update(id, to: node)
                }
                return try base.preservingData(placed)
            }
            #expect(try placedBytes(cached, fonts) == placedBytes(fresh, freshFonts))
            #expect(cached.drawingOrder.count == fresh.drawingOrder.count)
            for (a, b) in zip(cached.drawingOrder, fresh.drawingOrder) {
                #expect(cached.nodes[a]?.location == fresh.nodes[b]?.location)
                #expect(cached.nodes[a]?.content == fresh.nodes[b]?.content)
                #expect(cached.nodes[a]?.properties == fresh.nodes[b]?.properties)
            }
            #expect(SchematicSceneBuilder.build(cached).objects.map { $0.geometry.boundsCorners } == SchematicSceneBuilder.build(fresh).objects.map { $0.geometry.boundsCorners })
        }
    } }
}
