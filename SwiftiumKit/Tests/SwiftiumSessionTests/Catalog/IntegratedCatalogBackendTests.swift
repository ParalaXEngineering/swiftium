import Foundation
import AltiumFormats
import SwiftiumModel
import SwiftiumTestSupport
import Testing
@testable import SwiftiumSession

/// intlib-catalog U1: an IntLib's components as one read-only table, mapped as a DbLib maps one.
@Test func integratedBackendMapsEachComponentToOneRow() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = try IntegratedCatalogFixture.make(in: root)
    let read = IntegratedCatalogBackend.table(try IntegratedLibrary(contentsOf: url), fileName: "Parts.IntLib")
    // Two PCBLIB models: a second footprint slot; the parameters in first-seen order, Description left out (a column already).
    #expect(read.table.columns.map(\.name) == ["Name", "Description", "Library Ref", "Library Path", "Footprint Ref", "Footprint Path",
                                               "Footprint Ref 2", "Footprint Path 2", "Models", "Manufacturer", "Value", "Datasheet"])
    #expect(read.rows[0] == [.text("Symbol"), .text("Resistor"), .text("Symbol"), .text("Parts.IntLib"), .text("Footprint"), .text("Parts.IntLib"),
                             .text("Spare"), .text("Parts.IntLib"), .text("PCBLIB Footprint, PCBLIB Spare, SIM R"), .text("Yageo"), .text("10k"), .null])
    // No model: NULL footprints; absent parameters NULL.
    #expect(read.rows[1] == [.text("Other"), .text("Second"), .text("Other"), .text("Parts.IntLib"), .null, .null, .null, .null, .text(""), .null, .text("1u"),
                             .text("http://example.com/c.pdf")])

    let session = try await CatalogSession.integrated(url)
    let page = try await session.page("", schema: "main", table: "Components", mode: .unicodeFolded, limit: .max)
    #expect(page.rows.count == 2 && page.total == 2)
    let first = try #require(page.rows.first)
    // A DbLib's mapping: Name the key, the reserved links, every other column by its own name.
    #expect(first.mapped.filter(\.isKey).map(\.column) == ["Name"] && first.diagnostics.isEmpty)
    #expect(first.references.map(\.kind) == [.symbol, .footprint, .footprint] && first.references.map(\.item) == ["Symbol", "Footprint", "Spare"])
    #expect(first.references.allSatisfy { $0.path == "Parts.IntLib" && $0.diagnostics.isEmpty })
    #expect(CatalogRoles.bindings(first.mapped).map(\.role).contains(.manufacturer))
    #expect(try await session.page("yageo", schema: "main", table: "Components", mode: .unicodeFolded, limit: .max).rows.map { $0.record.cells[0] } == [.text("Symbol")])
    // Read-only: an edit refuses and the file is unchanged.
    let before = try Data(contentsOf: url)
    await #expect(throws: (any Error).self) { _ = try await session.apply([.delete(key: first.record.key, prior: first.record.cells)], base: await session.summary().snapshot) }
    #expect(try Data(contentsOf: url) == before)
    let backend = IntegratedCatalogBackend(url: url)
    _ = try await backend.schema()
    await #expect(throws: (any Error).self) { _ = try await backend.commit([], metadata: [:]) }
    await #expect(throws: (any Error).self) { try await backend.addColumn(schema: "main", table: "Components", column: read.table.columns[0]) }

    // The tab's file-only resolver finds the embedded entries of a reference to its own file; another file stays outside the grant.
    let resolver = try CatalogReferenceResolver(file: url)
    let found = try await resolver.resolve(first.references)
    #expect(found.map(\.status) == [.found, .found, .missing] && found[1].candidates.first?.embeddedPath == "PCBLib/0.pcblib")
    #expect(try await resolver.resolve(CatalogLibraryReference(kind: .symbol, path: "Other.IntLib", item: "Symbol")).status == .outsideRoot)
}
