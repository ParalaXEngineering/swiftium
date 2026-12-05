import Foundation
import SwiftiumEditor
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import SwiftiumEditorWorkspace
@testable import SwiftiumApp

@MainActor private func catalogWait(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(8)
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition())
}

private func catalogSymbol(_ name: String) -> Data {
    func props(_ s: String) -> [UInt8] {
        let bytes = Array((s + "\0").utf8), count = UInt32(bytes.count)
        return (0..<4).map { UInt8(truncatingIfNeeded: count >> ($0 * 8)) } + bytes
    }
    return Data(TestCFB([
        ("FileHeader", props("|HEADER=Protel for Windows - Schematic Library Editor Binary File Version 5.0|COMPCOUNT=1|LIBREF0=\(name)|")),
        ("\(name)/Data", props("|RECORD=1|LIBREFERENCE=\(name)|PARTCOUNT=2|DISPLAYMODECOUNT=1|") + props("|RECORD=41|OWNERINDEX=0|NAME=Value|TEXT=default|") + props("|RECORD=4|OWNERINDEX=0|TEXT==Value|LOCATION.X=0|LOCATION.Y=0|")),
    ]).bytes)
}

/// B94: a DbLib tab opens on Home; a bound Local SQLite adds a reachable Records page and Home stays the default; mapping rows tint key/symbol/footprint.
@MainActor @Test func dbLibTabOpensOnHomeWithRecordsReachableAndStructuralMappingTints() async throws {
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), root = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DocumentStore(), scopes = SecurityScopes()
    let unbound = CatalogViewModel(url: source, store: store, scopes: scopes)
    await unbound.load()
    #expect(unbound.dbLib != nil && unbound.session == nil)
    #expect(unbound.browserPages == [.home] && unbound.visiblePage == .home)
    unbound.browserPage = .records
    #expect(unbound.visiblePage == .home)
    #expect(await unbound.close())

    let model = BoardViewModel(scopes: scopes, store: store)
    let browser = try #require(await model.openCatalog(source, backingCatalog: catalog)), context = CommandContext(model: model)
    #expect(browser.tableIndex == nil) // A DbLib opens with no table (fd54af66); pick the first.
    browser.tableIndex = 0
    try await catalogWait { browser.page != nil && !browser.isSearching }
    #expect(browser.session != nil && browser.browserPages == [.home, .records] && browser.visiblePage == .home)
    // R3: the record table's headers come from the DbLib definition and the table schema.
    #expect(browser.tableColumns.map(\.title) == ["Value", "Stock", "Unmapped"])
    let definition = try #require(browser.dbLib)
    #expect(browser.recordCount(table: try #require(definition.tables.first)) == 3 && browser.dbLibRecordCount == 3)
    // No library folder granted: links are not checked; the reference counts are page-scoped and distinct.
    #expect(browser.pageBrokenLinks?.symbols == nil)
    #expect(browser.pageReferenceCounts?.symbols == 2 && browser.pageReferenceCounts?.footprints == 2)
    // The record commands (and their toolbar group) exist on Records only.
    let ids = ["catalog.add", "catalog.edit", "catalog.duplicate", "catalog.delete"], recordCommands = EditorCommand.all.filter { ids.contains($0.id) }
    #expect(recordCommands.count == 4 && recordCommands.allSatisfy { !$0.isAvailable(context) })
    browser.browserPage = .records
    #expect(browser.visiblePage == .records && recordCommands.allSatisfy { $0.isAvailable(context) })
    browser.browserPage = .home
    #expect(browser.visiblePage == .home && !browser.showingPreview)
    // Granted root: part.SchLib holds S, part.PcbLib is absent. Each failed link counts; row 15's empty footprints are not links.
    try catalogSymbol("S").write(to: root.appending(path: "part.SchLib"))
    await browser.grantRoot(root)
    try await catalogWait { browser.pageResolutions.count == browser.page?.rows.count }
    let broken = try #require(browser.pageBrokenLinks)
    #expect(broken.symbols == 1 && broken.footprints == 4 && broken.firstKey == "DUP")

    // Home's table follows tableIndex (sidebar, Records); an index outside the DbLib's tables shows none.
    #expect(browser.homeTableOffset == 0)
    browser.tableIndex = 1
    #expect(browser.homeTableOffset == nil)
    browser.selectHomeTable(0)
    #expect(browser.tableIndex == 0 && browser.homeTableOffset == 0)
    // Owner rule: an empty footprint is never broken (BOM-only part), even with diagnostics; an empty symbol and a filled-in footprint are.
    #expect(!CatalogViewModel.isBrokenLink(CatalogLibraryReference(kind: .footprint, index: 2, path: "", item: "")))
    #expect(!CatalogViewModel.isBrokenLink(CatalogLibraryReference(kind: .footprint, index: 3, path: nil, item: nil, diagnostics: ["Missing path mapping"])))
    #expect(CatalogViewModel.isBrokenLink(CatalogLibraryReference(kind: .symbol, path: nil, item: nil)))
    #expect(CatalogViewModel.isBrokenLink(CatalogLibraryReference(kind: .footprint, path: "part.PcbLib", item: "FP")))

    let rows = CatalogViewModel.mappingRows(definition, table: definition.tables.first, snapshot: browser.snapshotTable)
    #expect(rows.map(\.field) == ["MPN", "Value", "SymbolPath", "Symbol", "FootprintPath", "Footprint", "AlternatePath", "Alternate"])
    #expect(rows.map(\.role) == [.key, nil, nil, .symbolRef, nil, .footprintRef(1), nil, .footprintRef(2)])
    #expect(rows.map { $0.role?.title } == ["Key", nil, nil, "Symbol Ref", nil, "Footprint Ref 1", nil, "Footprint Ref 2"])
    #expect(rows.allSatisfy { $0.type == "varchar" && $0.unknownFieldType == nil && $0.visibleOnAdd == nil })
    // Q-L5: every snapshot column in table order; Stock and Unmapped have no field map, so they are implicit lines.
    let lines = DbLibMappingLine.lines(rows, columns: browser.snapshotTable(try #require(definition.tables.first))?.columns)
    #expect(lines.count == 10 && lines.prefix(8).allSatisfy { if case .mapped = $0 { true } else { false } })
    #expect(lines.suffix(2).map { if case let .implicit(c) = $0 { c.name } else { "" } } == ["Stock", "Unmapped"])
    #expect(DbLibMappingLine.lines(rows, columns: nil).count == 8)
    #expect(CatalogViewModel.mappingRows(definition, table: DbLibDefinition.Section(name: "table9", options: [["tablename", "Absent"]])).isEmpty)
    #expect(CatalogViewModel.mappingRows(definition, table: nil).first?.type == nil)
    #expect(DbLibMappingRow.Role.footprintRef(0).title == "Footprint Ref")
    #expect(DbLibHome.title(try #require(definition.tables.first)) == "dbo.Parts" && DbLibHome.title(DbLibDefinition.Section(name: "table2", options: [["tablename", "Parts"]])) == "Parts")
    #expect(DbLibHome.visible(nil) == "No" && DbLibHome.visible("True") == "Yes" && DbLibHome.visible("2") == "2")
    #expect(DbLibHome.enabled("False") == "Disabled" && DbLibHome.enabled(nil) == "Enabled" && DbLibHome.enabled("x") == "Enabled=x")
    #expect(await model.closeAll())
}
