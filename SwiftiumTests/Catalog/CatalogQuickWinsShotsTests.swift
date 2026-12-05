import Foundation
import SwiftiumEditorLibrary
import SwiftiumEditor
import SwiftiumModel
@testable import SwiftiumSession
import SwiftiumTestSupport
import SwiftUI
import Testing
@testable import SwiftiumApp
import SwiftiumEditorWorkspace

/// library-qw screenshots (SWIFTIUM_SHOTS=1, iPad): the shell with a record selected (no bottom bar, Q11) and
/// the DbLib Home field mapping (the footprint-check modal went with D2). Prints `QW-SHOT <path>`; files in `<tmp>/library-qw-shots/`.
@MainActor @Test(.hostedWindow, .enabled(if: shotsEnabled, "screenshots: run with SWIFTIUM_SHOTS=1")) func catalogQuickWinsShots() async throws {
    let size = CGSize(width: 1180, height: 820), folder = "library-qw-shots"
    func take(_ view: some View, _ name: String) async throws {
        try await shot(view, size: size, name: name, folder: folder)
        print("QW-SHOT " + FileManager.default.temporaryDirectory.appending(path: folder).appending(path: name + ".png").path)
    }

    // 1. bottom-bar: full shell, local catalog, a record selected, library root granted.
    let url = try CatalogFixture.make(), root = url.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    try await checkLibrary(root.appending(path: "part.SchLib"), [("S", [("1", "A"), ("2", "B"), ("3", "C")]), ("T", [("1", "X"), ("2", "Y")]), ("U", [("1", "A"), ("2", "B"), ("4", "D")])])
    try await checkLibrary(root.appending(path: "part.PcbLib"), [("FP3", [("1", ""), ("2", ""), ("3", "")]), ("FP4", [("1", ""), ("2", ""), ("4", "")])])
    try CatalogFixture.execute(url, sql: """
    DELETE FROM Parts;
    INSERT INTO Parts VALUES
      (1,'OK','','part.SchLib','S','part.PcbLib','FP3','','',0,''),
      (2,'REV','','part.SchLib','T','part.PcbLib','FP3','','',0,''),
      (3,'ERR','','part.SchLib','U','part.PcbLib','FP3','','',0,'');
    """)
    let model = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
    let browser = try #require(await model.openCatalog(url))
    #expect(try await timingWait { browser.page?.rows.count == 3 && !browser.isSearching })
    await browser.grantRoot(root)
    let key = try #require(browser.page?.rows.first { CatalogViewModel.recordKey($0) == "OK" }).record.key
    browser.selection = key
    #expect(try await timingWait { browser.selected?.record.key == key && !browser.isResolving })
    try await take(EditorShell(model: model), "bottom-bar")
    #expect(await model.closeAll())

    // 2. mapping-all-columns: DbLib Home bound to the Local SQLite snapshot.
    let catalog = try CatalogFixture.make(), source = try CatalogFixture.makeDbLib(for: catalog), dbRoot = catalog.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: dbRoot) }
    let dbModel = BoardViewModel(scopes: SecurityScopes(), store: DocumentStore())
    let home = try #require(await dbModel.openCatalog(source, backingCatalog: catalog))
    #expect(try await timingWait { home.page != nil && !home.isSearching && home.visiblePage == .home })
    try await take(EditorShell(model: dbModel), "mapping-all-columns")
    #expect(await dbModel.closeAll())
}

/// A generated library: each item with its pins (designator, name) or pads (designator), as `CatalogCompatibilityTests`.
private func checkLibrary(_ url: URL, _ items: [(String, [(String, String)])]) async throws {
    try await LibraryFile.create(at: url)
    let store = DocumentStore(), owner = DocumentStore.Owner.make()
    let editor = try await store.library(at: url, for: owner)
    for (name, objects) in items {
        _ = try await editor.apply([.add(try await editor.newItemDraft(named: name))], base: await editor.current.token)
        let current = await editor.current, id = try #require(current.document.order.last)
        let primitives: [LibraryPrimitive] = objects.map { designator, pin in
            if url.pathExtension == "SchLib" {
                return .node(SchematicNode(recordKind: 2, content: .pin(length: 1_000_000, conglomerate: 0x18, name: pin, designator: designator), properties: ["ELECTRICAL": "4"]))
            }
            let shape = PadShape(shape: 1, sizeX: 600_000, sizeY: 600_000)
            return .pad(Pad(header: .init(layer: PcbLayer(0x01000001)), designator: designator, x: 0, y: 0, top: shape, middle: shape, bottom: shape, holeSize: 0, rotation: 0, plated: true, stackMode: 0, mask: PCBMaskSettings()))
        }
        _ = try await editor.apply(primitives.map { .insertObject(id, $0) }, base: current.token)
    }
    try await editor.save()
    await store.releaseLibraryOwner(owner)
}
