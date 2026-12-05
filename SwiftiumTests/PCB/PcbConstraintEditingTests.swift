import Foundation
import SwiftiumEditorWorkspace
import SwiftiumEditorPCB
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import SwiftUI
import Testing
@testable import SwiftiumApp
#if os(macOS)
import AppKit
#endif
import SwiftiumEditor
import SwiftiumEditorLibrary

@MainActor private func until(_ ready: () -> Bool, seconds: Int = 30, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    try #require(ready(), sourceLocation: sourceLocation)
}

/// The board's project with its Layer Stack tab open, its editor loaded.
/// `folder` and `store`: another window of an opened project.
@MainActor private func openBoard(_ bytes: [UInt8] = EditableBoard.bytes, folder: URL? = nil, store: DocumentStore = DocumentStore()) async throws -> (model: BoardViewModel, folder: URL, pcb: DocumentTab, tab: DocumentTab, board: PcbConstraintsModel) {
    let folder = try folder ?? pcbProject(bytes).folder
    let url = folder.appending(path: "P.PrjPcb")
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: store)
    await model.openProject(url)
    let pcb = try #require(model.projects.first?.references.compactMap { DocumentTab(project: url, reference: $0) }.first { $0.kind == .pcb })
    let tab = DocumentTab(stackupOf: pcb)
    model.open(tab)
    let board = try #require(model.pcbConstraints(for: tab))
    try await until { board.editor != nil && board.stackup != nil }
    return (model, folder, pcb, tab, board)
}

/// Closes the window, discarding unsaved board edits (a dirty board's close asks).
@MainActor private func closeDiscarding(_ model: BoardViewModel) async -> Bool {
    let answering = Task { while !Task.isCancelled { model.closePrompt?.finish(.discard); model.closePrompt = nil; try? await Task.sleep(for: .milliseconds(20)) } }
    defer { answering.cancel() }
    return await model.closeAll()
}

@MainActor private func stack(_ board: PcbConstraintsModel) throws -> PcbLayerStack { try #require(try board.stackup?.get()).stack }
@MainActor private func layer(_ board: PcbConstraintsModel, _ name: String) -> PcbLayerStack.Layer? { (try? stack(board))?.layers.first { $0.name == name } }

@Observable @MainActor private final class ShotSelection {
    var page: StackupEditor.Page
    var layer: Int?
    var profile: Int? = 0
    init(page: StackupEditor.Page, layer: Int?) { self.page = page; self.layer = layer }
}

@MainActor @Suite struct PcbConstraintEditingTests {

    /// Screenshots (SWIFTIUM_SHOTS=1): the editable Layers table, Impedances with Swiftium's estimate after Solve Width, and a
    /// rule's dialog with its fields.
    @Test(.isolatedSettings, .hostedWindow) func screenshots() async throws {
        guard shotsEnabled else { return }
        let (model, folder, pcb, _, board) = try await openBoard()
        defer { try? FileManager.default.removeItem(at: folder) }
        board.showsRules = true
        await board.solveWidth(profile: 0, layer: EditableBoard.top)
        try await until { board.estimates.contains { $0.inputsChanged } && board.constraints != nil }
        let content = try #require(try board.stackup?.get())
        for (page, name) in [(StackupEditor.Page.layers, "layers"), (.impedances, "impedances")] {
            let shown = ShotSelection(page: page, layer: content.stack.layers.first { $0.name == "Core" }?.id)
            let view = StackupEditor(state: .success(content), page: Binding { shown.page } set: { shown.page = $0 }, selection: Binding { shown.layer } set: { shown.layer = $0 },
                                     profile: Binding { shown.profile } set: { shown.profile = $0 }, editor: board)
            try await shot(view, size: CGSize(width: 1240, height: 820), name: "P4-\(shotPlatform)-\(name)", folder: "P4-ui-shots")
        }
        // PE5/PE7 after the one-bar change (owner 2026-10-28): each page above the selection bar, which shows the strip's facts
        // and the icon cluster.
        let tab = DocumentTab(stackupOf: pcb), wide = CGSize(width: 1376, height: 900)
        let gnd = content.stack.layers.first { $0.name == "GND" }?.id, pwr = content.stack.layers.first { $0.layerID == EditableBoard.pwr }?.id
        let top = content.stack.layers.first { $0.layerID == EditableBoard.top }?.id
        for (page, index, row, mode, scheme, size, name) in [(StackupEditor.Page.layers, 0, gnd, "3D", ColorScheme.light, wide, "layers-3d"),
                                                             (.layers, 0, gnd, "Section", .dark, wide, "layers-section-dark"),
                                                             (.impedances, 1, top, "3D", .light, wide, "d100-3d"), (.impedances, 0, pwr, "3D", .dark, wide, "s50-3d-dark"),
                                                             (.impedances, 1, top, "3D", .light, CGSize(width: 760, height: 1000), "d100-760"),
                                                             (.layers, 0, gnd, "3D", .light, CGSize(width: 400, height: 1000), "layers-400")] {
            try await stackShot(model, board, content, tab, page: page, profile: index, layer: row, mode: mode, scheme: scheme, size: size, name: "S3-\(shotPlatform)-after-\(name)")
        }
        _ = pcb
        #expect(await closeDiscarding(model))
    }

    /// Screenshots (SWIFTIUM_SHOTS=1): PE6 in the Layers page, before and after Add Layer Below, the sheet, a refused delete,
    /// light and dark.
    @Test(.isolatedSettings, .hostedWindow) func layerEditScreenshots() async throws {
        guard shotsEnabled else { return }
        let fixture = StackFixture()
        let track = [UInt8(4)] + [45, 0, 0, 0] + [2, 0x0C, 0] + [UInt8](repeating: 0xFF, count: 6) + [UInt8](repeating: 0, count: 36)
        let (model, folder, pcb, tab, board) = try await openBoard(Array(fixture.data(fixture.boardText, streams: [("Tracks6/Data", track)])))
        defer { try? FileManager.default.removeItem(at: folder) }
        let wide = CGSize(width: 1376, height: 900)
        var content = try #require(try board.stackup?.get())
        let mid = try #require(content.stack.layers.first { $0.name == "Mid-Layer 1" })
        for scheme in [ColorScheme.light, .dark] {
            try await stackShot(model, board, content, tab, page: .layers, profile: 0, layer: mid.id, mode: "3D", scheme: scheme, size: wide,
                                name: "S5-\(shotPlatform)-before\(scheme == .dark ? "-dark" : "")", folder: "S5-shots")
        }
        let request = PcbConstraintsModel.AddLayerRequest(layer: mid, below: true, title: "Add Layer Below L2 · Mid-Layer 1", signal: true, plane: true)
        for scheme in [ColorScheme.light, .dark] {
            try await shot(AddLayerSheet(request: request, editor: board) { _ in }, size: CGSize(width: 480, height: 420),
                           name: "S5-\(shotPlatform)-sheet\(scheme == .dark ? "-dark" : "")", folder: "S5-shots", scheme: scheme)
        }
        let guid = try #require(await board.addLayer(mid, below: true, plane: true, name: "PWR2"))
        content = try #require(try board.stackup?.get())
        let added = try #require(content.stack.layers.first { $0.guid == guid })
        for scheme in [ColorScheme.light, .dark] {
            try await stackShot(model, board, content, tab, page: .layers, profile: 0, layer: added.id, mode: "3D", scheme: scheme, size: wide,
                                name: "S5-\(shotPlatform)-after\(scheme == .dark ? "-dark" : "")", folder: "S5-shots")
        }
        let used = try #require(content.stack.layers.first { $0.name == "Mid-Layer 1" })
        _ = await board.deleteLayer(used)
        let reason = try #require(board.error)
        for scheme in [ColorScheme.light, .dark] {
            try await stackShot(model, board, content, tab, page: .layers, profile: 0, layer: used.id, mode: "Section", scheme: scheme, size: wide,
                                name: "S5-\(shotPlatform)-refusal\(scheme == .dark ? "-dark" : "")", folder: "S5-shots", banner: reason)
        }
        _ = pcb
        #expect(await closeDiscarding(model))
    }

    /// Screenshots (SWIFTIUM_SHOTS=1): Drills with each via type selected, 3D, Section and 1:1, light, dark and narrow.
    @Test(.isolatedSettings, .hostedWindow) func drillsScreenshots() async throws {
        guard shotsEnabled else { return }
        let (model, folder, pcb, tab, board) = try await openBoard(EditableBoard.drillBytes)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await until { board.viaGroups != nil }
        let content = try #require(try board.stackup?.get()), ids = try #require(board.viaGroups).map(\.id)
        let wide = CGSize(width: 1376, height: 900)
        for (via, mode, scheme, size, name) in [(0, "3D", ColorScheme.light, wide, "through-3d"), (1, "3D", .dark, wide, "blind-3d-dark"),
                                               (2, "Section", .light, wide, "buried-section"), (1, "1:1", .light, wide, "blind-scale"),
                                               (2, "3D", .light, CGSize(width: 760, height: 1000), "buried-760"),
                                               (0, "3D", .dark, CGSize(width: 400, height: 1000), "through-dark-400")] {
            board.selectedVia = ids[via]
            try await stackShot(model, board, content, tab, page: .drills, profile: 0, layer: nil, mode: mode, scheme: scheme, size: size, name: "S3-\(shotPlatform)-drills-\(name)")
        }
        _ = pcb
        #expect(await closeDiscarding(model))
    }
}

/// A Layer Stack page above the window's selection bar (its facts and cluster), as the shell shows them, into `folder`; `banner`:
/// the window's error line above the bar (a refusal).
@MainActor private func stackShot(_ model: BoardViewModel, _ board: PcbConstraintsModel, _ content: StackupContent, _ tab: DocumentTab, page: StackupEditor.Page,
                                  profile: Int, layer: Int?, mode: String, scheme: ColorScheme, size: CGSize, name: String, folder: String = "S3-shots",
                                  banner: String? = nil) async throws {
    let shell = ShellState()
    shell.stackPage = page; board.selectLayer(layer)
    if !content.stack.impedanceProfiles.isEmpty { model.selectStackupProfile(profile, in: tab) }
    EditorSettings.store.set(mode, forKey: "stackupView")
    defer { EditorSettings.store.set(nil, forKey: "stackupView") }
    let context = CommandContext(model: model, shell: shell)
    let view = VStack(spacing: 0) {
        StackupEditor(state: .success(content), page: Bindable(shell).stackPage, selection: Binding { board.selectedLayer } set: { board.selectLayer($0) },
                      profile: Binding { model.stackupProfileIndex(tab) } set: { model.selectStackupProfile($0, in: tab) }, editor: board)
        if let banner { Text(banner).font(.caption).foregroundStyle(.red).padding(.horizontal, 10).padding(.vertical, 4).frame(maxWidth: .infinity, alignment: .leading) }
        Divider()
        SelectionBar(info: context.stackInfo, actions: EditorCommand.cluster(context), context: context).frame(height: SelectionBar.height)
    }
    try await shot(view, size: size, name: name, folder: folder, scheme: scheme)
}
