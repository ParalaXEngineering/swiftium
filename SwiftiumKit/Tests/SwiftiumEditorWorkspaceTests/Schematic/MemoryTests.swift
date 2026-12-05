import CoreGraphics
import Foundation
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import Testing
import SwiftiumEditor
import SwiftiumEditorWorkspace
import SwiftiumEditorSchematic

/// A project of `sheets` sheets; sheet `s` holds `nets` resistors, each pin 1 on its own power port `N<s>_<i>`.
private func writeSheets(_ sheets: Int, nets: Int = 1) throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for s in 0..<sheets {
        var records = ["|RECORD=31"]
        for i in 0..<nets {
            let owner = records.count, x = i * 100
            records += ["|RECORD=1|UNIQUEID=\(String(format: "%04d%04d", s, i))", "|RECORD=34|OWNERINDEX=\(owner)|TEXT=R\(i + 1)",
                        "|RECORD=2|OWNERINDEX=\(owner)|LOCATION.X=\(x)|LOCATION.Y=0|PINLENGTH=10|DESIGNATOR=1",
                        "|RECORD=17|TEXT=N\(s)_\(i)|LOCATION.X=\(x + 10)|LOCATION.Y=0"]
        }
        let text = "|HEADER=Protel for Windows - Schematic Capture Ascii File Version 5.0|WEIGHT=\(records.count - 1)\n" + records.joined(separator: "\n") + "\n"
        try Data(text.utf8).write(to: folder.appending(path: "S\(s).SchDoc"))
    }
    try Data(("[Design]\n" + (0..<sheets).map { "[Document\($0 + 1)]\nDocumentPath=S\($0).SchDoc\n" }.joined()).utf8).write(to: folder.appending(path: "P.PrjPcb"))
    return folder
}

@MainActor private func until(_ done: () -> Bool) async -> Bool {
    for _ in 0..<400 where !done() { try? await Task.sleep(for: .milliseconds(25)) }
    return done()
}

@MainActor private func open(_ folder: URL) async throws -> (BoardViewModel, BoardViewModel.OpenProject) {
    let model = BoardViewModel()
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    let project = try #require(model.projects.first)
    #expect(await until { model.projects.first?.compiled != nil })
    return (model, project)
}

private func tabs(of project: BoardViewModel.OpenProject) -> [DocumentTab] {
    project.references.compactMap { DocumentTab(project: project.url, reference: $0) }
}

/// A closed tab's document is evicted once the grace period passes (the shown one stays); opening the tab again reads the
/// document again and draws it.
@MainActor @Test func aClosedTabsDocumentIsEvictedAndReopensTransparently() async throws {
    let folder = try writeSheets(2)
    defer { try? FileManager.default.removeItem(at: folder) }
    let (model, project) = try await open(folder)
    model.evictionGrace = .milliseconds(50)
    let sheets = tabs(of: project)
    for tab in sheets { model.open(tab) }
    #expect(await until { sheets.allSatisfy { model.viewers[$0]?.scene != nil } })
    model.closeTab(sheets[0])
    var evicted = false
    for _ in 0..<200 where !evicted { try await Task.sleep(for: .milliseconds(25)); evicted = !(await project.session.isOpen(sheets[0].path)) }
    #expect(evicted)
    #expect(await project.session.isOpen(sheets[1].path))
    model.open(sheets[0])
    #expect(await until { model.viewers[sheets[0]]?.scene?.objects.isEmpty == false })
    #expect(await project.session.isOpen(sheets[0].path))
}

/// Two windows with the same project open hold one session per document (the app-wide store): a closed window's projects
/// leave the store, and the other window keeps the session.
@MainActor @Test func twoWindowsShareOneSessionPerDocument() async throws {
    let folder = try writeSheets(1)
    defer { try? FileManager.default.removeItem(at: folder) }
    var first: BoardViewModel? = BoardViewModel()
    await first!.openProject(folder.appending(path: "P.PrjPcb"))
    let second = BoardViewModel()
    await second.openProject(folder.appending(path: "P.PrjPcb"))
    let a = try #require(first!.projects.first).session, b = try #require(second.projects.first).session
    let path = try #require(a.sheets.first).path
    #expect(a !== b && a.store === b.store)
    let session = try await a.schematic(at: path)
    #expect(try await b.schematic(at: path) === session)
    first = nil
    try await Task.sleep(for: .milliseconds(100))
    #expect(await b.isOpen(path))
    #expect(try await b.schematic(at: path) === session)
}

/// Probing 20 nets keeps the tile images within the cache's byte limit, most recent first.
@MainActor @Test func tileImagesStayUnderTheirByteLimitAfterProbing20Nets() async throws {
    installTestTileRenderer()
    let folder = try writeSheets(1, nets: 20)
    defer { try? FileManager.default.removeItem(at: folder) }
    let (model, project) = try await open(folder)
    let size = (width: 64, height: 40), tileBytes = size.width * size.height * 4
    model.tileLimit = 3 * tileBytes + tileBytes / 2
    var drawn = 0
    for i in 0..<20 {
        model.probe(net: "N0_\(i)", in: project.url)
        await model.background.wait(for: "probe-open")
        let state = try #require(model.probe)
        for tile in state.probe.tiles where await model.image(for: tile, of: state, width: size.width, height: size.height) != nil {
            drawn += 1
            #expect(model.tileImages.bytes <= model.tileLimit)
        }
    }
    #expect(drawn >= 20 && model.tileImages.count == 3 && model.tileImages.bytes <= model.tileLimit)
}

/// An open probe's tile asked again after a theme change (its task restarts) is drawn in the new theme, even before
/// `display(_:)` reaches the session.
@MainActor @Test(.isolatedSettings) func aProbeTileRedrawnAfterAThemeChangeUsesTheNewTheme() async throws {
    installTestTileRenderer()
    let defaults = EditorSettings.store
    defer { defaults.removeObject(forKey: DisplaySettings.themeKey) }
    defaults.set(SchematicTheme.altium.rawValue, forKey: DisplaySettings.themeKey)
    let folder = try writeSheets(1)
    defer { try? FileManager.default.removeItem(at: folder) }
    let (model, project) = try await open(folder)
    model.probe(net: "N0_0", in: project.url)
    await model.background.wait(for: "probe-open")
    let state = try #require(model.probe), tile = try #require(state.probe.tiles.first { $0.kind == .sheet })
    let altium = try #require(await model.image(for: tile, of: state, width: 64, height: 40))
    defaults.set(SchematicTheme.swiftium.rawValue, forKey: DisplaySettings.themeKey)
    let swiftium = try #require(await model.image(for: tile, of: state, width: 64, height: 40))
    #expect(altium.dataProvider?.data != swiftium.dataProvider?.data)
}
