import AltiumFormats
import CoreGraphics
import Foundation
import SwiftiumDerived
import SwiftiumEditor
import SwiftiumEditorLibrary
@testable import SwiftiumEditorPCB
import SwiftiumEditorWorkspace
import SwiftiumModel
import SwiftiumSession
import SwiftiumTestSupport
import Testing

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

@Observable @MainActor private final class StackupTestSelection {
    let shell: ShellState = { let shell = ShellState(); shell.stackPage = .impedances; return shell }()
    var page: StackupPage { get { shell.stackPage } set { shell.stackPage = newValue } }
    var layer: Int?
    var profile: Int?
    var constraints: ConstraintsState { get { shell.constraints } set { shell.constraints = newValue } }
    /// The shell's context for the cluster: this page and a Constraint Manager state.
    func context(_ model: BoardViewModel) -> CommandContext { CommandContext(model: model, shell: shell) }
}

@MainActor @Suite struct BoardViewModelStackupTests {
    /// Two boards' Layer Stack tabs keep their own profile selection.
    @Test(.isolatedSettings) func eachBoardKeepsItsOwnProfileSelection() async throws {
        func props(_ text: String) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: (text.utf8.count + 1) >> ($0 * 8)) } + Array(text.utf8) + [0] }
        let board = "|V9_STACK_LAYER0_NAME=Top|V9_STACK_LAYER0_LAYERID=16777217|V9_STACK_LAYER0_COPTHICK=1.4mil"
            + "|V9_IMPEDANCEPROFILE0_ID={P0}|V9_IMPEDANCEPROFILE0_DISPLAY_NAME=S50|V9_IMPEDANCEPROFILE1_ID={P1}|V9_IMPEDANCEPROFILE1_DISPLAY_NAME=D90"
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["A", "B"] { try Data(TestCFB([("Board6/Data", props(board))]).bytes).write(to: folder.appending(path: "\(name).PcbDoc")) }
        let url = folder.appending(path: "P.PrjPcb")
        try Data("[Design]\n[Document1]\nDocumentPath=A.PcbDoc\n[Document2]\nDocumentPath=B.PcbDoc\n".utf8).write(to: url)
        let model = BoardViewModel(scopes: SecurityScopes(), librarySettings: LibrarySettingsModel(url: folder.appending(path: "libraries.json")), store: DocumentStore())
        await model.openProject(url)
        let project = try #require(model.projects.first)
        let tabs = project.references.compactMap { DocumentTab(project: url, reference: $0) }.filter { $0.kind == .pcb }.map(DocumentTab.init(stackupOf:))
        try #require(tabs.count == 2)
        for tab in tabs { model.open(tab) }
        let deadline = ContinuousClock.now + .seconds(30)
        while tabs.contains(where: { model.stackupProfileIndex($0) == nil }), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(tabs.map(model.stackupProfileIndex) == [0, 0])
        model.selectStackupProfile(1, in: tabs[1])
        #expect(tabs.map(model.stackupProfileIndex) == [0, 1])
        #expect(model.stackupProfiles[tabs[1].path] == .id("p1"))
        model.selectStackupProfile(1, in: tabs[0]); model.selectStackupProfile(0, in: tabs[1])
        #expect(tabs.map(model.stackupProfileIndex) == [1, 0])
    }

    /// The tab's loader reads the stack and the profile-linked rules of a generated PcbDoc through the shared board session.
    /// The Impedances cluster (Q13) has Constraints, which opens the profile's rule in the Constraint Manager's By Rule.
    @Test(.isolatedSettings) func layerStackTabLoadsProfilesAndLinkedRules() async throws {
        let (model, folder, pcb, content) = try await openStackup(profileBoard())
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(content.stack.impedanceProfiles.map(\.displayName) == ["S50"])
        #expect(content.profileRules.map(\.name) == ["W50"])
        #expect(ImpedanceFacts(stack: content.stack, rules: content.profileRules).info(content.stack.impedanceProfiles[0]).subtitle == "Profile · used by 1 rule")
        let selection = StackupTestSelection(), context = selection.context(model)
        // No routable row selected: Rules and the page's Add / Remove Profile (PE7's Solve and Next Layer need a row).
        #expect(EditorCommand.cluster(context).map(\.label) == ["Rules", "Add Profile", "Remove Profile"])
        selection.page = .layers
        // No row selected: the stack's Symmetry alone.
        #expect(EditorCommand.cluster(context).map(\.id) == ["stack.symmetry"])
        selection.page = .impedances
        try #require(EditorCommand.cluster(context).first).run(context)
        #expect(model.selectedTab == DocumentTab(rulesOf: pcb))
        #expect(selection.constraints.page == .byRule && selection.constraints.rule == content.profileRules.first?.id)
        #expect(await model.closeAll())
    }

    /// A profile driving several rules: Rules is a menu of them, each opening its rule in the Constraint Manager.
    @Test(.isolatedSettings) func rulesIsAMenuForSeveralDrivenRules() async throws {
        let (model, folder, pcb, content) = try await openStackup(profileBoard(secondRule: true))
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(content.profileRules.map(\.name) == ["W50", "W50_Inner"])
        let selection = StackupTestSelection(), context = selection.context(model)
        selection.page = .impedances
        let rules = try #require(EditorCommand.cluster(context).first { $0.id == "profile.constraints" })
        let items = try #require(rules.items)
        #expect(rules.label == "Rules" && items.map(\.title) == ["W50", "W50_Inner"])
        items[1].run(context)
        #expect(model.selectedTab == DocumentTab(rulesOf: pcb) && selection.constraints.rule == content.profileRules[1].id)
        #expect(await model.closeAll())
    }
}
