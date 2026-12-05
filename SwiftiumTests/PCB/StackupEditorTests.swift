import AltiumFormats
import SwiftiumEditorWorkspace
import SwiftiumEditor
import SwiftiumEditorLibrary
import SwiftiumEditorPCB
import Foundation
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

/// A project of one board (`bytes`) with its Layer Stack tab open and loaded.
@MainActor private func openStackup(_ bytes: [UInt8]) async throws -> (model: BoardViewModel, folder: URL, pcb: DocumentTab, content: StackupContent) {
    let (folder, _) = try pcbProject(bytes)
    let url = folder.appending(path: "P.PrjPcb")
    let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
    await model.openProject(url)
    let pcb = try #require(model.projects.first?.references.compactMap { DocumentTab(project: url, reference: $0) }.first { $0.kind == .pcb })
    let tab = DocumentTab(stackupOf: pcb)
    model.open(tab)
    let deadline = ContinuousClock.now + .seconds(60)
    while model.stackups[tab].flatMap({ $0 }) == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    let content = try #require(model.stackups[tab].flatMap { $0 }.flatMap { try? $0.get() }, "Layer stack did not load: \(String(describing: model.stackups[tab]))")
    return (model, folder, pcb, content)
}

@MainActor @Suite struct StackupEditorTests {
    /// The view wiring (iPad and Mac): a board without impedance profiles shows the empty state. (Profile cards sit in a ScrollView,
    /// which the iPad accessibility tree does not expose.)
    @Test(.hostedWindow) func emptyBoardsSayNoProfiles() async throws {
        let (root, layout, close) = try host(StackupTestHost(state: .success(.init(stack: PcbLayerStack(properties: [:]), profileRules: [])), selection: StackupTestSelection()))
        defer { close() }
        try await until(layout) { bomElement("no-impedance-profiles", in: root) != nil }
    }

    /// Screenshots (SWIFTIUM_SHOTS=1): Layers, Impedances on a differential profile and Drill Pairs, with the selection bar and
    /// its cluster, on Urukul when the corpus is present (else the generated board).
    @Test(.isolatedSettings, .hostedWindow) func screenshots() async throws {
        guard shotsEnabled else { return }
        let url = Corpus.root.appending(path: "urukul/design/PCB/Urukul.PcbDoc")
        let urukul = FileManager.default.fileExists(atPath: url.path)
        let (model, folder, pcb, content) = try await openStackup(urukul ? Array(try Data(contentsOf: url)) : profileBoard())
        defer { try? FileManager.default.removeItem(at: folder) }
        let facts = ImpedanceFacts(stack: content.stack, rules: content.profileRules)
        let differential = content.stack.impedanceProfiles.firstIndex { $0.isDifferential == true } ?? 0
        model.selectStackupProfile(differential, in: DocumentTab(stackupOf: pcb))
        for (page, name) in [(StackupEditor.Page.layers, "layers"), (.impedances, "impedances"), (.drills, "drills")] {
            let selection = StackupTestSelection()
            selection.page = page; selection.profile = differential
            selection.layer = page == .layers ? content.stack.layers.first { $0.kind == .signal }?.id : nil
            var info: ObjectInfo?
            if page == .impedances, !content.stack.impedanceProfiles.isEmpty { info = facts.info(content.stack.impedanceProfiles[differential]) }
            if page == .layers, let index = content.stack.layers.firstIndex(where: { $0.id == selection.layer }) {
                info = ObjectInfo.stackLayer(content.stack.layers[index], position: index + 1)
            }
            let context = selection.context(model)
            let view = VStack(spacing: 0) {
                StackupTestHost(state: .success(content), selection: selection)
                Divider()
                SelectionBar(info: info, actions: EditorCommand.cluster(context), context: context).frame(height: SelectionBar.height)
            }
            try await shot(view, size: CGSize(width: 1240, height: 860), name: "Q7S-ui-\(shotPlatform)-\(name)", folder: "Q7S-ui-shots")
            if page == .impedances {
                #expect(EditorCommand.cluster(context).map(\.id) == (facts.rules(using: content.stack.impedanceProfiles[differential]).isEmpty ? [] : ["profile.constraints"]))
                try await shot(view, size: CGSize(width: 1240, height: 860), name: "Q13b-\(shotPlatform)-stackup", folder: "Q13b-shots")
            }
            // iPad portrait beside the navigator: about 700 points for the tab.
            if page == .layers { try await shot(view, size: CGSize(width: 700, height: 900), name: "Q7S-ui-\(shotPlatform)-layers-narrow", folder: "Q7S-ui-shots") }
        }
        #expect(await model.closeAll())
    }

}

@Observable @MainActor private final class StackupTestSelection {
    let shell: ShellState = { let shell = ShellState(); shell.stackPage = .impedances; return shell }()
    var page: StackupEditor.Page { get { shell.stackPage } set { shell.stackPage = newValue } }
    var layer: Int?
    var profile: Int?
    var constraints: ConstraintsState { get { shell.constraints } set { shell.constraints = newValue } }
    /// The shell's context for the cluster: this page and a Constraint Manager state.
    func context(_ model: BoardViewModel) -> CommandContext { CommandContext(model: model, shell: shell) }
}

private struct StackupTestHost: View {
    let state: Result<StackupContent, Error>
    let selection: StackupTestSelection
    var body: some View {
        StackupEditor(state: state, page: Binding { selection.page } set: { selection.page = $0 },
                      selection: Binding { selection.layer } set: { selection.layer = $0 },
                      profile: Binding { selection.profile } set: { selection.profile = $0 })
    }
}
