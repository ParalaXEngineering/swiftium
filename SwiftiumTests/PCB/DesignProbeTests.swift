import Foundation
import SwiftiumEditor
import AltiumFormats
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import SwiftiumEditorWorkspace
import SwiftiumEditorSchematic
import ParalaXSwiftUI
@testable import SwiftiumApp

@MainActor private func until(_ done: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + .seconds(20)
    while !done(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    try #require(done(), sourceLocation: sourceLocation)
}

/// The opened project with its BOM table loaded (both lines joined to their parts).
@MainActor private func openProbeProject(_ folder: URL) async throws -> (model: BoardViewModel, bom: DocumentTab, table: BomTable) {
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
    await model.openProject(folder.appending(path: "P.PrjPcb"))
    let project = try #require(model.projects.first)
    let bom = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.kind == .bom })
    model.open(bom)
    try await until {
        guard model.projects.first?.compiled != nil, case .success(let table)?? = model.boms[bom] else { return false }
        return table.totalQuantity == 2
    }
    return (model, bom, try #require(model.boms[bom].flatMap { try? $0?.get() }))
}

/// BOM Show in Design… opens one modal with a tile per sheet instance and per PCB side; tiles show their places; Go to Design
/// still jumps.
@MainActor @Test(.isolatedSettings) func bomShowInDesignOpensSheetAndSideTilesThatShowTheirPlace() async throws {
    let folder = try writeProbeProject()
    defer { try? FileManager.default.removeItem(at: folder) }
    let (model, bom, table) = try await openProbeProject(folder)
    let u1 = try #require(table.lines.first { $0.designators == ["U1"] }), r2 = try #require(table.lines.first { $0.designators == ["R2"] })

    model.revealBOM([u1.id], in: bom, action: .probe)
    await model.background.wait(for: "probe-open")
    let state = try #require(model.probe)
    #expect(state.probe.components == ["U1"] && state.bomLines == [u1.number])
    #expect(state.probe.tiles.map(NetProbeView.title) == ["A.SchDoc", "B.SchDoc", "PCB Top"])
    #expect(state.probe.tiles.map { NetProbeView.caption($0, parts: true) } == ["1 part", "1 part", "1 component"])
    model.revealBOM([r2.id], in: bom, action: .probe)
    await model.background.wait(for: "probe-open")
    #expect(model.probe?.probe.tiles.map(NetProbeView.title) == ["A.SchDoc", "PCB Bottom"])

    // A sheet tile closes the modal and selects the part on its tab; the side tile selects the component on the PCB.
    let compiled = try #require(model.projects[0].compiled)
    let sheetB = try #require(state.probe.tiles.first { $0.sheet == "B.SchDoc" })
    model.focus(sheetB, of: state)
    #expect(model.probe == nil && model.selectedTab?.file == "B.SchDoc")
    let b = try #require(model.selectedTab.flatMap { model.viewers[$0] })
    try await until { b.scene != nil && !b.selection.isEmpty }
    #expect(b.selection == Set(compiled.components.filter { $0.designator == "U1B" }.map(\.id)))
    let sheetRevision = b.controls.selectionRevision, sheetSelection = b.selection
    b.selection = sheetSelection
    #expect(b.controls.selectionRevision == sheetRevision)
    model.focus(try #require(state.probe.tiles.last), of: state)
    #expect(model.selectedTab?.kind == .pcb)
    let pcb = try #require(model.selectedTab.flatMap { model.pcbViewers[$0] })
    await pcb.waitUntilLoaded()
    let pcbRevision = pcb.controls.selectionRevision, pcbSelection = pcb.selection
    pcb.selection = pcbSelection
    #expect(pcb.controls.selectionRevision == pcbRevision)
    try await until { pcb.model != nil && pcb.selection.count == 1 }

    model.revealBOM([u1.id], in: bom, action: .go)
    #expect(model.probe == nil && model.selectedTab?.file == "A.SchDoc")
    let a = try #require(model.selectedTab.flatMap { model.viewers[$0] })
    try await until { a.scene != nil && a.selection.count == 1 }
    #expect(await model.closeAll())
}

/// The Find column: a designator outlines its two sheet tiles and dims the PCB tile when only sheet kinds are chosen; Return
/// selects the matches on the first match's tab and on tabs already open, and closes the modal.
@MainActor @Test(.isolatedSettings) func probeFindBadgesMatchingTilesAndReturnSelectsThem() async throws {
    let folder = try writeProbeProject()
    defer { try? FileManager.default.removeItem(at: folder) }
    let (model, bom, table) = try await openProbeProject(folder)
    let u1 = try #require(table.lines.first { $0.designators == ["U1"] })
    model.revealBOM([u1.id], in: bom, action: .probe)
    await model.background.wait(for: "probe-open")
    let state = try #require(model.probe)

    let find = ProbeFind()
    find.text = "U1"; find.pcbKinds = []
    find.show(try await model.probeMatches(find.query, of: state), tiles: state.probe.tiles, key: find.key(state.compile))
    let counts = state.probe.tiles.map { find.tiles?[$0.id]?.count ?? -1 }
    #expect(counts[0] > 0 && counts[1] > 0 && counts[2] == 0)
    #expect(find.total == counts[0] + counts[1] && ["Designator", "Designators"].contains { find.summary(find.tiles?[state.probe.tiles[0].id] ?? []).hasSuffix(" " + $0) })
    // QV-B 7: plurals agree with the count.
    #expect(NetProbeView.count(1, "pin") == "1 pin" && NetProbeView.count(37, "Net") == "37 Nets" && NetProbeView.count(0, "Net Label") == "0 Net Labels")
    // The PCB designator kind finds U1's own artwork on its side tile.
    find.pcbKinds = [.designator]
    find.show(try await model.probeMatches(find.query, of: state), tiles: state.probe.tiles, key: find.key(state.compile))
    #expect((find.tiles?[state.probe.tiles[2].id]?.count ?? 0) > 0)
    // Matches outline inside their tile: their bounds map into the tile image.
    for tile in state.probe.tiles {
        let view = BoardViewModel.probeView(tile, width: 640, height: 400)
        for match in find.tiles?[tile.id] ?? [] {
            let p = view.screenPoint(at: .init(x: Double(match.bounds.minX + match.bounds.maxX) / 2, y: Double(match.bounds.minY + match.bounds.maxY) / 2), width: 640, height: 400)
            #expect((0...640).contains(p.x) && (0...400).contains(p.y))
        }
    }

    // B and the PCB open beforehand; A is the first match's tab.
    let tabB = try #require(model.sheetTab(named: "B.SchDoc", in: state.project))
    let pcbTab = try #require(model.projects[0].references.compactMap { DocumentTab(project: state.project, reference: $0) }.first { $0.kind == .pcb })
    model.open(tabB); model.open(pcbTab)
    let pcb = try #require(model.pcbViewers[pcbTab])
    try await until { pcb.model != nil }
    model.probe = state
    let matches = try #require(find.tiles)
    model.selectProbeMatches(matches, of: state)
    #expect(model.probe == nil && model.selectedTab?.file == "A.SchDoc")
    let a = try #require(model.selectedTab.flatMap { model.viewers[$0] }), b = try #require(model.viewers[tabB])
    try await until { a.scene != nil && b.scene != nil && !a.selection.isEmpty && !b.selection.isEmpty }
    #expect(a.selection == Set(matches[state.probe.tiles[0].id]!.compactMap(\.object.schematic)))
    #expect(b.selection == Set(matches[state.probe.tiles[1].id]!.compactMap(\.object.schematic)))
    #expect(pcb.selection.count == 1)
    #expect(await model.closeAll())
}

/// Screenshots (SWIFTIUM_SHOTS=1) on Urukul: a component probe from the BOM, a net probe, and the net probe with Find results.
@MainActor @Test(.isolatedSettings, .hostedWindow, .enabled(if: shotsEnabled)) func designProbeScreenshots() async throws {
    let url = Corpus.root.appending(path: "urukul/design/PCB/Urukul.PrjPCB")
    try #require(FileManager.default.fileExists(atPath: url.path), "Urukul corpus missing")
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: FileManager.default.temporaryDirectory.appending(path: "q6-libraries.json")), store: DocumentStore())
    await model.openProject(url)
    let project = try #require(model.projects.first)
    let bom = try #require(project.references.compactMap { DocumentTab(project: project.url, reference: $0) }.first { $0.kind == .bom })
    model.open(bom)
    let deadline = ContinuousClock.now + .seconds(120)
    while ContinuousClock.now < deadline {
        if model.projects[0].compiled != nil, case .success(let table)?? = model.boms[bom], table.totalQuantity > 0 { break }
        try await Task.sleep(for: .milliseconds(100))
    }
    let compiled = try #require(model.projects[0].compiled)
    let table = try #require(model.boms[bom].flatMap { try? $0?.get() })
    // The line placed on the most sheets (both PCB sides when one is), at most eight tiles.
    let line = try #require(table.lines.max { a, b in
        func score(_ line: BomTable.Line) -> Int {
            guard let p = compiled.probe(parts: table.probeReferences([line.id], in: compiled)), p.tiles.count <= 8 else { return -1 }
            return p.sheets * 2 + p.layers
        }
        return score(a) < score(b)
    })
    model.revealBOM([line.id], in: bom, action: .probe)
    await model.background.wait(for: "probe-open")
    let parts = try #require(model.probe)
    // A net on several sheets with at most eight tiles.
    let netIndex = try #require(compiled.nets.indices.filter { compiled.nets[$0].sheets.count >= 3 }.min { compiled.nets[$0].sheets.count < compiled.nets[$1].sheets.count })
    model.probe(net: compiled.netKey(netIndex), in: project.url)
    await model.background.wait(for: "probe-open")
    let net = try #require(model.probe)
    model.probe = nil
    for (state, name, text) in [(parts, "component", ""), (net, "net", ""), (net, "find", net.probe.aliases.first ?? net.probe.net)] {
        let find = ProbeFind(); find.text = text
        #if os(macOS)
        let window = try await modalWindow(DesignProbeView(model: model, state: state, find: find).modalSizing(.wide), size: CGSize(width: 1440, height: 900))
        try await Task.sleep(for: .seconds(4))
        try modalShot(window, name: "Q6-ui-mac-" + name)
        closeModalWindow(window)
        #else
        let window = try await modalWindow(DesignProbeView(model: model, state: state, find: find).modalSizing(.wide))
        try await Task.sleep(for: .seconds(4))
        try modalShot(window, name: "Q6-ui-ipad-" + name)
        await closeModalWindow(window)
        #endif
    }
    #expect(await model.closeAll())
}

@MainActor @Suite struct DesignProbePresetTests {
    @Test func compactModesKeepActualAnySameDifferentMeanings() {
        #expect(MatchModeControl.next(.any) == .same)
        #expect(MatchModeControl.next(.same) == .different)
        #expect(MatchModeControl.next(.different) == .any && MatchModeControl.next(.range) == .any)
    }
    @Test(.hostedWindow, .enabled(if: shotsEnabled)) func compactPresetAndNetFallbackScreenshots() async throws {
        let folder = try writeProbeProject()
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, bom, table) = try await openProbeProject(folder)
        let line = try #require(table.lines.first { $0.designators == ["U1"] })
        model.revealBOM([line.id], in: bom, action: .probe)
        await model.background.wait(for: "probe-open")
        let part = try #require(model.probe), workspace = DesignProbeWorkspace(state: part)
        await workspace.prepare(model); await workspace.refresh(model)
        try await shot(DesignProbeView(model: model, workspace: workspace), size: .init(width: 1100, height: 760), name: "probe-same-part-compact")
        model.probe(net: "CLK", in: model.projects[0].url)
        await model.background.wait(for: "probe-open")
        let net = try #require(model.probe)
        try await shot(DesignProbeView(model: model, state: net), size: .init(width: 1100, height: 760), name: "probe-net-no-criteria")
        model.probe = nil; #expect(await model.closeAll())
    }
}

