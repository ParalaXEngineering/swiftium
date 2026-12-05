import Foundation
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import SwiftUI
import Testing
import SwiftiumEditor
@testable import SwiftiumApp
import SwiftiumEditorWorkspace

@MainActor private func until(_ ready: () -> Bool, seconds: Int = 30, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    try #require(ready(), sourceLocation: sourceLocation)
}

/// The board's project with its Constraint Manager tab open and its editor loaded.
@MainActor private func openRules() async throws -> (model: BoardViewModel, folder: URL, tab: DocumentTab, board: PcbConstraintsModel) {
    let (folder, _) = try pcbProject(RuleEditorBoard.bytes)
    let url = folder.appending(path: "P.PrjPcb")
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
    await model.openProject(url)
    let pcb = try #require(model.projects.first?.references.compactMap { DocumentTab(project: url, reference: $0) }.first { $0.kind == .pcb })
    let tab = DocumentTab(rulesOf: pcb)
    model.open(tab)
    let board = try #require(model.pcbConstraints(for: tab))
    try await until { board.editor != nil && board.constraints != nil }
    return (model, folder, tab, board)
}

@MainActor private func entry(_ board: PcbConstraintsModel, _ name: String) throws -> PcbConstraintView.RuleEntry {
    try #require(try board.constraints?.get().index.entries.values.first { $0.rule.name == name })
}

@MainActor private func closeDiscarding(_ model: BoardViewModel) async -> Bool {
    let answering = Task { while !Task.isCancelled { model.closePrompt?.finish(.discard); model.closePrompt = nil; try? await Task.sleep(for: .milliseconds(20)) } }
    defer { answering.cancel() }
    return await model.closeAll()
}

@Suite struct RuleQueryPaneTests {
    /// The SwiftUI adapters of the pane's focus and list-key rules (the rules themselves: `RuleQueryTextTests`).
    @Test func focusSelectionAndListKeys() {
        let d = "IsVia"
        #expect(RuleQueryPane.focusSelection(nil, in: d) && RuleQueryPane.focusSelection(TextSelection(range: d.startIndex..<d.endIndex), in: d))
        #expect(!RuleQueryPane.focusSelection(TextSelection(insertionPoint: d.startIndex), in: d))
        #expect(!RuleQueryPane.focusSelection(TextSelection(range: d.index(before: d.endIndex)..<d.endIndex), in: d))
        #expect(RuleQueryPane.listTakes([]) && !RuleQueryPane.listTakes(.shift) && !RuleQueryPane.listTakes([.command]) && !RuleQueryPane.listTakes(.option))
    }
}

@MainActor @Suite struct RuleEditorTests {

    /// Screenshots (SWIFTIUM_SHOTS=1): the binary Clearance rule (light and dark), its Function menu, net finder and matrix,
    /// and the unary Width rule.
    @Test(.isolatedSettings, .hostedWindow) func screenshots() async throws {
        guard shotsEnabled else { return }
        let (model, folder, _, board) = try await openRules()
        defer { try? FileManager.default.removeItem(at: folder) }
        let size = CGSize(width: 1260, height: 820)
        let clearance = try entry(board, "USB_Power_Clearance"), width = try entry(board, "Width_Power")
        for (menu, name, rule, scheme) in [(nil, "clearance", clearance, ColorScheme.light), (nil, "clearance-dark", clearance, .dark),
                                           ("functions", "functions", clearance, .light), ("netFinder", "net-finder", clearance, .light),
                                           ("matrix", "matrix", clearance, .light), ("matrix", "matrix-dark", clearance, .dark),
                                           (nil, "width", width, .light), (nil, "width-dark", width, .dark), ("test", "clearance-test", clearance, .light),
                                           ("type:inn", "autocomplete", clearance, .light), ("type:InNet('V", "autocomplete-names", clearance, .light)] {
            let typing = menu?.hasPrefix("type:") == true ? String(menu!.dropFirst(5)) : nil
            EditorSettings.store.set(menu == "test" || typing != nil ? nil : menu, forKey: "ruleMenu")
            EditorSettings.store.set(menu == "test" ? "YES" : nil, forKey: "ruleTest")
            EditorSettings.store.set(typing, forKey: "ruleType")
            try await shot(RuleEditor(entry: rule, unit: .mm, editor: board, show: { _, _ in }, mark: { _, _ in }), size: size,
                           name: "PER-\(shotPlatform)-rule-\(name)", folder: "PER-P4-shots", scheme: scheme)
        }
        #expect(await closeDiscarding(model))
    }
}
