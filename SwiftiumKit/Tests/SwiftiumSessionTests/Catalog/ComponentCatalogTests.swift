import Foundation
import Testing
import SwiftiumModel
import AltiumFormats
@testable import SwiftiumSession
import SwiftiumDerived
import SwiftiumTestSupport

@Test func catalogPreservesIdentityTypesMappingsAndSearch() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let session = try await CatalogSession.open(url)
    let a = await session.definition()
    let rows = try await session.search("")
    #expect(rows.count == 3)
    let inspected = rows[0]
    #expect(inspected.record.key.row == 7)
    #expect(inspected.mapped.contains { $0.column == "Unmapped" && $0.isImplicit && $0.value == .text("") })
    #expect(inspected.mapped[0].options.last == ["Unknown", "retained=x"])
    #expect(inspected.references.count == 3)
    #expect(inspected.references[1].item == "FP")
    #expect(inspected.references[2].item == "ALT")
    #expect(inspected.diagnostics.contains { $0.contains("Duplicate natural key") })
    #expect(try await session.search("cafe").isEmpty)
    // Q5: folding is ASCII case only on Local SQLite, not the accent.
    #expect(try await session.search("cafe", mode: .unicodeFolded).isEmpty)
    #expect(try await session.search("CAF", mode: .unicodeFolded).count == 1)
    #expect(try await session.search("%").isEmpty)
    #expect(try await session.search("001").count == 1)
    #expect(rows[1].record.cells[8] == .null)
    #expect(rows[2].record.cells[8] == .integer(0))
    #expect(rows[2].diagnostics.contains { $0.contains("Natural key is missing") })
    try CatalogFixture.execute(url, sql: "UPDATE Parts SET Value='changed' WHERE __swiftium_id=7;")
    let reopened = try await CatalogSession.open(url)
    #expect(await reopened.definition().document != a.document)
    #expect(try await reopened.inspect(inspected.record.key).record.cells[1] == .text("changed"))
}

@Test(arguments: [
    "UPDATE __swiftium_metadata SET value='2' WHERE key='format'",
    "UPDATE __swiftium_metadata SET value='\"not-a-uuid\"' WHERE key='catalog_id'",
    "DELETE FROM __swiftium_metadata WHERE key='tables'",
    "CREATE VIEW attack AS SELECT load_extension('no')",
    "CREATE TRIGGER attack AFTER INSERT ON Parts BEGIN SELECT 1; END",
    "CREATE VIRTUAL TABLE attack USING fts5(x)",
    "ALTER TABLE Parts ADD COLUMN extra TEXT",
    "CREATE TABLE extra(x)",
]) func catalogRefusesUntrustedShapeAndValues(sql: String) throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try CatalogFixture.execute(url, sql: sql)
    #expect(throws: CatalogError.self) { try ComponentCatalogReader.read(url) }
}

/// Row values are checked where rows are read: the backend's page refuses a bad identity or an out-of-range integer.
@Test(arguments: ["UPDATE Parts SET __swiftium_id=-1 WHERE __swiftium_id=7", "UPDATE Parts SET Stock=2147483648 WHERE __swiftium_id=7"])
func catalogRowsRefuseUntrustedValues(sql: String) async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try CatalogFixture.execute(url, sql: sql)
    let backend = try SQLiteCatalogBackend(url: url)
    await #expect(throws: CatalogError.self) { try await backend.rows(CatalogRowRequest(schema: "dbo", table: "Parts", limit: 10)) }
}

@Test func catalogBoundsAndCancellation() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    var limits = ComponentCatalogReader.Limits(); limits.fileBytes = 16
    #expect(throws: CatalogError.self) { try ComponentCatalogReader.read(url, limits: limits) }
    limits = .init(); limits.decodedBytes = 16
    #expect(throws: CatalogError.self) { try ComponentCatalogReader.read(url, limits: limits) }
    limits = .init(); limits.instructions = 1
    #expect(throws: CatalogError.self) { try ComponentCatalogReader.read(url, limits: limits) }
    let (start, gate) = AsyncStream<Void>.makeStream()
    let task = Task { for await _ in start { break }; return try await CatalogSession.open(url) }
    task.cancel(); gate.finish()
    do { _ = try await task.value; Issue.record("Cancelled catalog open succeeded") } catch is CancellationError {} catch { Issue.record("Expected cancellation, got \(error)") }
}

private func symbolLibrary(_ name: String) -> Data {
    func props(_ s: String) -> [UInt8] {
        let payload = Array((s + "\0").utf8); var bytes: [UInt8] = []
        let n = UInt32(payload.count); for i in 0..<4 { bytes.append(UInt8(truncatingIfNeeded: n >> (8 * i))) }; return bytes + payload
    }
    return Data(TestCFB([
        ("FileHeader", props("|HEADER=Protel for Windows - Schematic Library Editor Binary File Version 5.0|COMPCOUNT=1|LIBREF0=\(name)|")),
        ("\(name)/Data", props("|RECORD=1|LIBREFERENCE=\(name)|PARTCOUNT=2|DISPLAYMODECOUNT=1|") + props("|RECORD=41|OWNERINDEX=0|NAME=Value|TEXT=default|") + props("|RECORD=4|OWNERINDEX=0|TEXT==Value|LOCATION.X=0|LOCATION.Y=0|")),
    ]).bytes)
}

@Test func catalogResolverChecksRootItemsAmbiguityAndPreviews() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let library = root.appending(path: "part.SchLib")
    try symbolLibrary("S").write(to: library)
    let resolver = try CatalogReferenceResolver(root: root)
    let ref = CatalogLibraryReference(kind: .symbol, path: "part.SchLib", item: "S")
    let found = try await resolver.resolve(ref)
    #expect(found.status == .found)
    let entry = try #require(found.candidates.first)
    let preview = try await resolver.preview(entry, parameters: ["Value": "mapped"])
    #expect(preview.scene.objects.contains { if case let .text(t) = $0.geometry { t.text == "mapped" } else { false } })
    #expect(try SchematicLibrary(contentsOf: library).symbol(named: "S").schematic.nodes.count == 3)
    #expect(try await resolver.resolve(.init(kind: .symbol, path: "part.SchLib", item: "OTHER")).status == .missing)
    #expect(try await resolver.resolve(.init(kind: .symbol, path: "../outside.SchLib", item: "S")).status == .outsideRoot)
    #expect(try await resolver.resolve(.init(kind: .symbol, path: "x.exe", item: "S")).status == .unsupported)
    let nested = root.appending(path: "nested"); try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    try symbolLibrary("S").write(to: nested.appending(path: "part.SchLib"))
    let fresh = try CatalogReferenceResolver(root: root)
    #expect(try await fresh.resolve(.init(kind: .symbol, path: "missing/part.SchLib", item: "S")).status == .ambiguous)
    let outside = root.deletingLastPathComponent().appending(path: "outside-\(UUID().uuidString).SchLib")
    try symbolLibrary("S").write(to: outside); defer { try? FileManager.default.removeItem(at: outside) }
    try FileManager.default.createSymbolicLink(at: root.appending(path: "escape.SchLib"), withDestinationURL: outside)
    #expect(try await fresh.resolve(.init(kind: .symbol, path: "escape.SchLib", item: "S")).status == .outsideRoot)
    var bound = CatalogReferenceResolver.Limits(); bound.indexedEntries = 1
    let bounded = try CatalogReferenceResolver(root: root, limits: bound)
    #expect(try await bounded.resolve(.init(kind: .symbol, path: "missing.SchLib", item: "S")).status == .limit)
}

@Test func catalogResolverTrimsPaddedPathsAndItems() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root.appending(path: "Symbols"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: root.appending(path: "Footprints"), withIntermediateDirectories: true)
    try symbolLibrary("OSC").write(to: root.appending(path: "Symbols/IC_OSC.SchLib"))
    try LibraryFixture.pcb().write(to: root.appending(path: "Footprints/IC_OSC.PcbLib"))
    let resolver = try CatalogReferenceResolver(root: root)
    for (kind, path, item) in [(CatalogLibraryReference.Kind.symbol,"Symbols\\IC_OSC.SchLib ", "OSC"), (.symbol, "Symbols\\IC_OSC.SchLib\r\n", "OSC "),
                               (.symbol, "Symbols\\IC_OSC.SchLib.", "\tOSC"), (.symbol, "Symbols\\IC_OSC.SchLib\u{a0}", "OSC\r\n"),
                               (.footprint, "Footprints\\IC_OSC.PcbLib\t", "Footprint "), (.footprint, "Footprints\\IC_OSC.PcbLib. ", "Footprint")] {
        let resolved = try await resolver.resolve(.init(kind: kind, path: path, item: item))
        #expect(resolved.status == .found, "\(path.debugDescription) \(item.debugDescription)")
        #expect(resolved.reference.path == path && resolved.reference.item == item)
    }
}

/// A folder-only or bare-name path (no library file named) resolves like Altium's library search path: the item's own
/// `<item>.SchLib` / `<item>.PcbLib` anywhere under the root (Swiftium convention), even when the folder is the wrong one.
@Test func catalogResolverFindsItemNamedLibraryForFolderPaths() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root.appending(path: "Symbols/IC"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: root.appending(path: "Footprints/DFN"), withIntermediateDirectories: true)
    try symbolLibrary("OSC").write(to: root.appending(path: "Symbols/IC/OSC.SchLib"))
    try LibraryFixture.pcb().write(to: root.appending(path: "Footprints/DFN/Footprint.PcbLib"))
    let resolver = try CatalogReferenceResolver(root: root)
    for (kind, path, item) in [(CatalogLibraryReference.Kind.symbol, "Symbols/IC/", "OSC"), (.symbol, "Symbols\\IC\\ ", "osc"), (.symbol, "OSC", "OSC"), (.symbol, "Libs/Altium 1.0/", "OSC"),
                               (.footprint, "Symbols/", "Footprint"), (.footprint, "Footprints", "Footprint")] {
        let resolved = try await resolver.resolve(.init(kind: kind, path: path, item: item))
        #expect(resolved.status == .foundByFallback, "\(path.debugDescription) \(item.debugDescription)")
    }
    #expect(try await resolver.resolve(.init(kind: .symbol, path: "Symbols/IC/", item: "NONE")).status == .missing)
    #expect(try await resolver.resolve(.init(kind: .footprint, path: "Symbols/IC/", item: "OSC")).status == .missing)
    #expect(try await resolver.resolve(.init(kind: .symbol, path: "Symbols/IC/OSC.SchDoc", item: "OSC")).status == .unsupported)
}

@Test func catalogIntLibKeepsDuplicateNamesAndEmbeddedProvenance() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    func le(_ n: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: n >> (8 * $0)) } }
    func name(_ s: String) -> [UInt8] { le(s.utf8.count + 1) + [UInt8(s.utf8.count)] + Array(s.utf8) }
    var xref = le(2)
    for index in 0..<2 { xref += name("S") + name(":\\SchLib\\\(index).schlib") + le(1) + name("fixture") + name("original.SchLib") + le(0) }
    let file = root.appending(path: "two.IntLib")
    try Data(TestCFB([
        ("Version.Txt", [0, 2, 0, 0, 0]), ("LibCrossRef.Txt", [0] + xref), ("Parameters   .bin", [0]),
        ("SchLib/0.schlib", [0] + Array(symbolLibrary("S"))), ("SchLib/1.schlib", [0] + Array(symbolLibrary("S"))),
    ]).bytes).write(to: file)
    let resolver = try CatalogReferenceResolver(root: root)
    let listing = try await resolver.list(file)
    #expect(listing.integratedComponents?.count == 2)
    #expect(listing.entries.count == 2)
    #expect(Set(listing.entries.compactMap(\.embeddedPath)).count == 2)
    #expect(try await resolver.resolve(.init(kind: .symbol, path: "two.IntLib", item: "S")).status == .ambiguous)
    let preview = try await resolver.preview(listing.entries[1], parameters: ["Value": "embedded"])
    let fileOnly = try CatalogReferenceResolver(file: file)
    let confined = try await fileOnly.list(file)
    #expect(confined.entries.count == 2)
    #expect(try await fileOnly.preview(confined.entries[1]).entry.embeddedPath == "SchLib/1.schlib")
    try symbolLibrary("DECOY").write(to: root.appending(path: "decoy.SchLib"))
    await #expect(throws: CatalogError.self) { try await fileOnly.list(root.appending(path: "decoy.SchLib")) }
    #expect(preview.entry.embeddedPath == "SchLib/1.schlib")
    #expect(preview.scene.objects.contains { if case let .text(t) = $0.geometry { t.text == "embedded" } else { false } })
}

@Test func catalogPreviewRejectsSameSizeSameDateReplacement() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "part.SchLib"), original = symbolLibrary("S")
    try original.write(to: file)
    let date = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    let resolver = try CatalogReferenceResolver(root: root)
    let listing = try await resolver.list(file)
    var replaced = original
    let range = try #require(replaced.range(of: Data("default".utf8)))
    replaced.replaceSubrange(range, with: Data("changed".utf8))
    #expect(replaced.count == original.count)
    try replaced.write(to: file)
    if let date { try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path) }
    do { _ = try await resolver.preview(listing.entries[0]); Issue.record("Stale source preview succeeded") }
    catch is CatalogError {} catch { Issue.record("Expected stale-source catalog error: \(error)") }
    let fresh = try await resolver.list(file)
    #expect(fresh.sourceFingerprint != listing.sourceFingerprint)
}

@Test func catalogAllowsQuotedKeywordColumnsAndSourceOrdinalGaps() throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try CatalogFixture.execute(url, sql: "ALTER TABLE Parts RENAME COLUMN Unmapped TO \"Default\"; UPDATE __swiftium_metadata SET value=replace(replace(value,'\"name\":\"Unmapped\"','\"name\":\"Default\"'),'\"ordinal\":10','\"ordinal\":12') WHERE key='tables';")
    let catalog = try ComponentCatalogReader.read(url)
    #expect(catalog.tables[0].columns.last?.name == "Default")
    #expect(catalog.tables[0].columns.last?.ordinal == 12)
}

@Test func catalogRefusesAnIdentityThatCanBeReused() throws {
    let url = try CatalogFixture.make(autoIncrement: false)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    #expect(throws: CatalogError.self) { try ComponentCatalogReader.read(url) }
}

@Test func catalogSearchDistinguishesNullFromLiteralNull() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    var session = try await CatalogSession.open(url)
    #expect(try await session.search("NULL").isEmpty)
    #expect(try await session.search("nul", mode: .unicodeFolded).isEmpty)
    try CatalogFixture.execute(url, sql: "UPDATE Parts SET Unmapped='NULL' WHERE __swiftium_id=7")
    session = try await CatalogSession.open(url)
    let found = try await session.search("NULL")
    #expect(found.count == 1)
    #expect(found.first?.record.key.row == 7)
}

@Test func catalogKeyCountsAreCountedByTheBackendWithoutApproximateWarnings() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try CatalogFixture.execute(url, sql: "UPDATE Parts SET MPN='abc' WHERE __swiftium_id=7; UPDATE Parts SET MPN='ÁBC ' WHERE __swiftium_id=11;")
    let session = try await CatalogSession.open(url)
    let first = try await session.search("")[0]
    #expect(!first.diagnostics.contains { $0.hasPrefix("Duplicate natural key") })
    // Q13: the folded natural-key collision diagnostic is gone.
    #expect(!first.diagnostics.contains { $0.contains("approximate case/accent/trailing-space") })
    #expect(!first.diagnostics.contains { $0.contains("not implemented") })
    #expect(!(await session.definition().capabilities.isEmpty))
    #expect(await session.summary().counts == [3])
    try CatalogFixture.execute(url, sql: "UPDATE Parts SET MPN='other' WHERE __swiftium_id=11;")
    #expect(try await CatalogSession.open(url).inspect(first.record.key).diagnostics.isEmpty)
}

@Test func catalogRefusesWalSidecarsAndInvalidUtf8() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let sidecar = URL(filePath: url.path + "-wal")
    try Data().write(to: sidecar)
    #expect(throws: CatalogError.self) { try ComponentCatalogReader.read(url) }
    try FileManager.default.removeItem(at: sidecar)
    try CatalogFixture.execute(url, sql: "PRAGMA journal_mode=WAL")
    #expect(throws: CatalogError.self) { try ComponentCatalogReader.read(url) }
    try CatalogFixture.execute(url, sql: "PRAGMA journal_mode=DELETE; UPDATE Parts SET Value=CAST(x'80' AS TEXT) WHERE __swiftium_id=7")
    let backend = try SQLiteCatalogBackend(url: url)
    await #expect(throws: CatalogError.self) { try await backend.rows(CatalogRowRequest(schema: "dbo", table: "Parts", limit: 10)) }
}

@Test(arguments: [false, true]) func catalogRefusesNonStrictAndDefaultTables(hasDefault: Bool) throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let original = try ComponentCatalogReader.read(url)
    let columns = original.tables[0].columns.map { column in
        "\"" + column.name + "\" " + (column.type == "int" ? "INTEGER" : "TEXT") + (hasDefault ? " DEFAULT NULL" : "")
    }.joined(separator: ",")
    try CatalogFixture.execute(url, sql: "DROP TABLE Parts; CREATE TABLE Parts(__swiftium_id INTEGER PRIMARY KEY AUTOINCREMENT," + columns + ")" + (hasDefault ? " STRICT" : ""))
    #expect(throws: CatalogError.self) { try ComponentCatalogReader.read(url) }
}

@Test func catalogFallbackAndDuplicateItemPreviewsStayExplicit() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "part.SchLib")
    try symbolLibrary("S").write(to: file)
    let resolver = try CatalogReferenceResolver(root: root)
    let reference = CatalogLibraryReference(kind: .symbol, path: "absent/part.SchLib", item: "S")
    let found = try await resolver.resolve(reference)
    #expect(found.status == .foundByFallback)
    #expect(found.reference.path == "absent/part.SchLib")
    func props(_ text: String) -> [UInt8] {
        let payload = Array(text.utf8) + [0]
        return (0..<4).map { UInt8(truncatingIfNeeded: payload.count >> (8 * $0)) } + payload
    }
    try Data(TestCFB([
        ("FileHeader", props("|HEADER=Protel for Windows - Schematic Library Editor Binary File Version 5.0|COMPCOUNT=2|LIBREF0=S|LIBREF1=s|")),
        ("S/Data", props("|RECORD=1|LIBREFERENCE=S|PARTCOUNT=2|DISPLAYMODECOUNT=1|")),
    ]).bytes).write(to: file)
    let listing = try await resolver.list(file)
    #expect(listing.entries.count == 2)
    for entry in listing.entries {
        do { _ = try await resolver.preview(entry); Issue.record("Ambiguous item preview succeeded") }
        catch is CatalogError {} catch { Issue.record("Expected explicit catalog ambiguity: \(error)") }
    }
}

@Test func catalogPagesEnumerateBeyondTenThousandAndRejectStaleSnapshots() async throws {
    let url = try CatalogFixture.make(extraRows: 10020)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let session = try await CatalogSession.open(url)
    let first = try await session.page("", limit: 10000)
    #expect(first.total == 10023)
    #expect(first.shown == 10000)
    #expect(first.nextOffset == 10000)
    let second = try await session.page("", offset: first.nextOffset!, limit: 10000, expectedSnapshot: first.snapshot)
    #expect(second.shown == 23)
    #expect(second.nextOffset == nil)
    #expect(first.snapshot == second.snapshot)
    #expect(Set((first.rows + second.rows).map { $0.record.key }).count == first.total)
    let end = try await session.page("", offset: Int.max, expectedSnapshot: first.snapshot)
    #expect(end.rows.isEmpty && end.nextOffset == nil)
    let reopened = try await CatalogSession.open(url)
    do { _ = try await reopened.page("", offset: 10000, expectedSnapshot: first.snapshot); Issue.record("Stale snapshot accepted") }
    catch is CatalogError {} catch { Issue.record("Expected stale page error") }
    let summary = await session.summary()
    #expect(summary.counts == [10023])
    #expect(summary.snapshot == first.snapshot)
}

@Test func catalogSortsAllMatchesByTypedValuesBeforeSlicing() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try CatalogFixture.execute(url, sql: "UPDATE Parts SET Stock=20,Value='é' WHERE __swiftium_id=7; UPDATE Parts SET Stock=3,Value='e' WHERE __swiftium_id=11; UPDATE Parts SET Stock=NULL,Value='A' WHERE __swiftium_id=15;")
    let session = try await CatalogSession.open(url)
    let numeric = try await session.page("", sort: CatalogSort(column: "Stock"), offset: 1, limit: 1)
    #expect(numeric.total == 3 && numeric.rows.first?.record.key.row == 11)
    let descending = try await session.page("", sort: CatalogSort(column: "Stock", direction: .descending))
    #expect(descending.rows.map { $0.record.key.row } == [7,11,15])
    let literal = try await session.page("", sort: CatalogSort(column: "Value"))
    #expect(literal.rows.map { $0.record.key.row } == [15,11,7])
    let folded = try await session.page("", sort: CatalogSort(column: "Value", mode: .unicodeFolded))
    #expect(folded.rows.map { $0.record.key.row } == [15,11,7]) // Q5: e and é are different values now.
    let descendingTie = try await session.page("", sort: CatalogSort(column: "Value", direction: .descending, mode: .unicodeFolded))
    #expect(descendingTie.rows.map { $0.record.key.row } == [7,11,15])
    let filtered = try await session.page("e", mode: .unicodeFolded, sort: CatalogSort(column: "Stock"), limit: 1)
    #expect(filtered.total == 1 && filtered.rows.first?.record.key.row == 11)
    do { _ = try await session.page("", sort: CatalogSort(column: "absent")); Issue.record("Unknown sort accepted") } catch is CatalogError {}
}

@Test func catalogWalHeaderRefusalDoesNotCreateSidecars() throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = try FileHandle(forWritingTo: url)
    try file.seek(toOffset: 18); try file.write(contentsOf: Data([2,2])); try file.close()
    let before = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
    #expect(throws: CatalogError.self) { try ComponentCatalogReader.read(url) }
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == before)
}
@Test func catalogUnknownFiltersDifferFromRealEmptyTables() async throws {
    let url = try CatalogFixture.make()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    try CatalogFixture.execute(url, sql: "DELETE FROM Parts")
    let session = try await CatalogSession.open(url)
    #expect(try await session.page("", schema: "dbo", table: "Parts").total == 0)
    #expect(try await session.search("", table: "Parts").isEmpty)
    await #expect(throws: CatalogError.self) { try await session.page("", table: "Partz") }
    await #expect(throws: CatalogError.self) { try await session.page("", schema: "typo") }
    await #expect(throws: CatalogError.self) { try await session.search("", schema: "dbo", table: "Partz") }
}

@Test func fileOnlyCatalogResolverRefusesSiblingAndFolderAuthority() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let picked = root.appending(path: "picked.SchLib"), decoy = root.appending(path: "decoy.SchLib")
    try symbolLibrary("S").write(to: picked)
    try symbolLibrary("DECOY").write(to: decoy)
    let resolver = try CatalogReferenceResolver(file: picked)
    let listing = try await resolver.list(picked)
    #expect(listing.entries.map(\.name) == ["S"])
    #expect(try await resolver.preview(listing.entries[0]).entry.source == picked)
    await #expect(throws: CatalogError.self) { try await resolver.list(decoy) }
    #expect(try await resolver.resolve(.init(kind: .symbol, path: "decoy.SchLib", item: "DECOY")).status == .outsideRoot)
    #expect(try await resolver.resolve(.init(kind: .symbol, path: "missing/picked.SchLib", item: "S")).status == .outsideRoot)
    for excluded in [".refs", ".git", "History"] {
        // These paths are refused lexically; no excluded directory is created or read.
        #expect(throws: CatalogError.self) { try CatalogReferenceResolver(file: root.appending(path: excluded + "/picked.IntLib")) }
        #expect(throws: CatalogError.self) { try CatalogReferenceResolver(root: root.appending(path: excluded)) }
    }
    await #expect(throws: CatalogError.self) { try await resolver.preview(listing.entries[0], parameters: ["Value": "A", "value": "B"]) }
}

@Test func catalogRolesBindMappedParametersCaseInsensitively() async throws {
    let url = try CatalogFixture.makePartQuery()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let section: [String: Any] = ["name": "FieldMap10", "options": [["Options", "FieldName=Parts.Stock|TableNameOnly=Parts|FieldNameOnly=Stock|FieldType=1|ParameterName=MANUFACTURER 1|"]]]
    let json = String(decoding: try JSONSerialization.data(withJSONObject: section), as: UTF8.self)
    try CatalogFixture.execute(url, sql: "UPDATE __swiftium_metadata SET value=json_insert(value,'$.sections[#]',json('\(json)')) WHERE key='dblib';")
    // An implicit `Manufacturer` column (higher-priority name) still loses to the explicit `Manufacturer 1` mapping.
    let column: [String: Any] = ["name": "Manufacturer", "ordinal": 11, "type": "varchar", "max_length": 255, "nullable": true, "collation": "SQL_Latin1_General_CP1_CI_AI", "codepage": 1252]
    let columnJSON = String(decoding: try JSONSerialization.data(withJSONObject: column), as: UTF8.self)
    try CatalogFixture.execute(url, sql: "ALTER TABLE Parts ADD COLUMN \"Manufacturer\" TEXT; UPDATE __swiftium_metadata SET value=json_insert(value,'$[0].columns[#]',json('\(columnJSON)')) WHERE key='tables';")
    let session = try await CatalogSession.open(url)
    let row = try #require(try await session.page("", table: "Parts", offset: 0, limit: 1).rows.first)
    let bindings = CatalogRoles.bindings(row.mapped)
    #expect(bindings.map(\.role) == [.manufacturer, .manufacturerPartNumber, .description, .value])
    #expect(bindings.map(\.column) == ["Stock", "MPN", "Unmapped", "Value"])
    #expect(row.mapped.contains { $0.column == "Manufacturer" && $0.isImplicit })
    #expect(bindings.first { $0.role == .description }?.parameter == "[Description]")
    #expect(bindings.first { $0.role == .value }?.value(in: row) == row.mapped.first { $0.column == "Value" }?.value)
    // Lifecycle/datasheet have no mapped parameter: unbound, not guessed from other columns.
    #expect(!bindings.contains { [.lifecycle, .datasheet].contains($0.role) })
}

@Test func sqlServerAddColumnsQuotesNamesAndTypesTheLifecycleColumns() throws {
    #expect(try CatalogRoles.sqlServerAddColumns(schema: "dbo", table: "Parts]x", columns: ["Lifecycle", "lifecycle checked", "Odd]Name"])
        == "ALTER TABLE [dbo].[Parts]]x] ADD [Lifecycle] NVARCHAR(32) NULL, [lifecycle checked] DATE NULL, [Odd]]Name] NVARCHAR(255) NULL;")
    // No schema: the table stays unqualified (the connecting user's default schema).
    #expect(try CatalogRoles.sqlServerAddColumns(table: "Parts", columns: ["Lifecycle"]) == "ALTER TABLE [Parts] ADD [Lifecycle] NVARCHAR(32) NULL;")
    #expect(try CatalogRoles.sqlServerAddColumns(schema: "", table: "Parts", columns: ["Lifecycle"]) == "ALTER TABLE [Parts] ADD [Lifecycle] NVARCHAR(32) NULL;")
    #expect(throws: (any Error).self) { try CatalogRoles.sqlServerAddColumns(schema: "dbo", table: "Parts", columns: []) }
    #expect(throws: (any Error).self) { try CatalogRoles.sqlServerAddColumns(schema: "dbo", table: "Parts", columns: ["a\nb"]) }
}

@Test func catalogReferenceUsesGroupEveryRecordByStoredReference() async throws {
    let url = try CatalogFixture.make(extraRows: 2)
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let session = try await CatalogSession.open(url), uses = try await session.referenceUses()
    // A cancelled caller stops the scan.
    let cancelled = Task { withUnsafeCurrentTask { $0?.cancel() }; return try await session.referenceUses() }
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    // By reference column in table order, then by value; generated rows 16-17 and row 15's empty footprints have no reference; a NULL key reads "".
    #expect(uses.map { "\($0.kind.rawValue) \($0.path) \($0.item)" } == ["symbol missing.SchLib missing", "symbol part.SchLib S", "footprint part.PcbLib FP", "footprint part.PcbLib ALT"])
    #expect(uses.map(\.count) == [1, 2, 2, 2])
    // `only` limits the scan to one table (an unknown table has no uses).
    let onlyParts = try await session.referenceUses(only: ("dbo", "Parts")), onlyNone = try await session.referenceUses(only: ("dbo", "Nope"))
    #expect(onlyParts.count == uses.count && onlyNone.isEmpty)
    let first = try await session.referenceRecords(kind: uses[1].kind, path: uses[1].path, item: uses[1].item)
    #expect(first.map(\.id.row) == [7, 11] && first.map(\.key) == ["DUP", "DUP"] && first.map(\.mpn) == ["DUP", "DUP"])
    let last = try await session.referenceRecords(kind: uses[0].kind, path: uses[0].path, item: uses[0].item)
    #expect(last.map(\.id.row) == [15] && last[0].key == "" && last[0].mpn == nil)
}

@Test func catalogBatchResolutionListsEachLibraryOnce() async throws {
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try symbolLibrary("S").write(to: root.appending(path: "part.SchLib"))
    for folder in ["a", "b"] {
        try FileManager.default.createDirectory(at: root.appending(path: folder), withIntermediateDirectories: true)
        try symbolLibrary("D").write(to: root.appending(path: folder + "/dup.SchLib"))
    }
    var limits = CatalogReferenceResolver.Limits(); limits.cachedLibraries = 1 // The cache thrashes: only the batch memo dedupes.
    let resolver = try CatalogReferenceResolver(root: root, limits: limits)
    let found = CatalogLibraryReference(kind: .symbol, path: "part.SchLib", item: "s"), dup = CatalogLibraryReference(kind: .symbol, path: "dup.SchLib", item: "D")
    let references = [found, dup, found, .init(kind: .symbol, path: "part.SchLib", item: "OTHER"), .init(kind: .symbol, path: "gone.SchLib", item: "S"),
                      dup, .init(kind: .symbol, path: "part.SchLib", item: "S", diagnostics: ["bad mapping"])]
    let results = try await resolver.resolve(references)
    #expect(results.map(\.status) == [.found, .ambiguous, .found, .missing, .missing, .ambiguous, .invalid])
    #expect(results.map(\.itemName) == ["S", "D", "S", "OTHER", "S", "D", "S"])
    #expect(await resolver.listingReads == 3) // part, a/dup, b/dup
    for _ in 0..<2 { _ = try await resolver.resolve([found, dup]) }
    #expect(await resolver.listingReads == 9) // Separate batches share nothing beyond the one-entry cache.
    // Over the catalog byte bound nothing is held, so the batch lists again rather than growing.
    var tiny = CatalogReferenceResolver.Limits(); tiny.cachedCatalogBytes = 1
    let bounded = try CatalogReferenceResolver(root: root, limits: tiny)
    _ = try await bounded.resolve([found, found, found])
    #expect(await bounded.listingReads == 3)
}
